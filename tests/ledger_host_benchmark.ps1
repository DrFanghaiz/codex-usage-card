#requires -Version 7.0
# Run the offline helper and real --usage-worker process in a disposable home.
# This compiles ONLY the test copy. No CDP, user credentials, update or relay calls.
[CmdletBinding()]
param(
    [ValidateRange(1,86400)][int]$IdleSeconds=15,
    [ValidateRange(1,20000)][int]$EventsPerAccount=512,
    [switch]$DelayedConfirmation,
    [switch]$LoginTransitions
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$stage=Join-Path ([IO.Path]::GetTempPath()) ('card-host-'+[guid]::NewGuid().ToString('N'))
$logs=Join-Path $stage '.codex'
$exe=Join-Path $stage 'host.exe'
$utf8=[Text.UTF8Encoding]::new($false)
$process=$null

function Replace-HostHook([string]$body,[string]$needle,[string]$replacement) {
    if (!$body.Contains($needle)) { throw "Review isolated host hook: $needle" }
    $body.Replace($needle,$replacement)
}
function Set-HostFixtureFile([string]$path,[string]$text) {
    [IO.File]::WriteAllText("$path.new",$text,$utf8)
    [IO.File]::Move("$path.new",$path,$true)
}
function Set-FixtureLogin([string]$name) {
    Set-HostFixtureFile "$logs\auth.json" ('{"tokens":{"account_id":"'+$name+'","access_token":"synthetic"}}')
}
function Write-Anchor([string]$name,[DateTimeOffset]$at) {
    $sha=[Security.Cryptography.SHA256]::HashData($utf8.GetBytes('["account","'+$name+'"]'))
    $id=[Convert]::ToBase64String($sha).TrimEnd('=').Replace('/','_').Replace('+','-')
    $dir=[IO.Directory]::CreateDirectory((Join-Path $stage "account-usage-history/$id"))
    $file=Join-Path $dir.FullName ($at.UtcDateTime.ToString('yyyy-MM-dd')+'.jsonl')
    [IO.File]::AppendAllText($file,('{"at":"'+$at.ToString('o')+'","used":10,"segment":"host-test","reset":'+$resets[$name]+'}'+ "`n"),$utf8)
}
function Add-FixtureCalls([string]$name,[DateTimeOffset]$start,[int]$first,[int]$count) {
    $unit=if ($name -eq 'bench-a') {100} else {200}
    $file=Join-Path $logs "sessions/$name.jsonl"
    $writer=[IO.StreamWriter]::new($file,$true,$utf8)
    try {
        if ($first -eq 1) {
            $writer.WriteLine('{"type":"session_meta","payload":{"model_provider":"openai","creator_account_id":"'+$name+'","id":"t-'+$name+'","account_scoped":true}}')
            $writer.WriteLine('{"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}')
        }
        for ($i=0;$i -lt $count;$i++) {
            $n=$first+$i
            $at=$start.AddMilliseconds($i*10).ToString('o')
            $total='{"input_tokens":'+($unit*$n)+',"cached_input_tokens":'+(40*$n)+',"output_tokens":'+(5*$n)+',"total_tokens":'+(($unit+5)*$n)+'}'
            $last='{"input_tokens":'+$unit+',"cached_input_tokens":40,"output_tokens":5,"total_tokens":'+($unit+5)+'}'
            $writer.WriteLine('{"type":"event_msg","timestamp":"'+$at+'","payload":{"type":"token_count","info":{"total_token_usage":'+$total+',"last_token_usage":'+$last+'},"rate_limits":{"limit_id":"codex","plan_type":"pro","secondary":{"used_percent":10,"window_minutes":10080,"resets_at":'+$resets[$name]+'}}}}')
        }
    } finally { $writer.Dispose() }
}
function Read-HostMarker([string]$marker) {
    $line=$process.StandardOutput.ReadLineAsync()
    if (!$line.Wait(90000)) { throw "Timed out waiting for $marker" }
    if (!$line.Result -or !$line.Result.StartsWith($marker)) { throw "Expected $marker, got $($line.Result)" }
    $line.Result.Substring($marker.Length)
}
function Assert-HostScan([string]$phase,[string]$name,[int]$events) {
    # Only follow the child PID reported by this host, validating its exact path
    # before sampling. Keep the sampler outside both measured processes.
    $worker=[Diagnostics.Process]::GetProcessById([int](Read-HostMarker 'child '))
    try {
        # Process.Start can report the PID before the main module is mapped.
        for ($attempt=0;$attempt -lt 20 -and !$worker.HasExited;$attempt++) {
            if ($worker.MainModule.FileName -eq $exe) { break }
            [Threading.Thread]::Sleep(3)
            $worker.Refresh()
        }
        if ($worker.HasExited -or $worker.MainModule.FileName -ne $exe) { throw 'Worker path not verified' }
        $childHandle=$worker.Handle
        $peakPrivate=0L
        $peakWs=0L
        $samples=0
        $wait=[Diagnostics.Stopwatch]::StartNew()
        while (!$worker.HasExited) {
            $a=[HostBenchmarkCounters]::Memory($process.Handle)
            $b=[HostBenchmarkCounters]::Memory($childHandle)
            if ($a -and $b) {
                $peakPrivate=[Math]::Max($peakPrivate,($a[0]+$b[0]))
                $peakWs=[Math]::Max($peakWs,($a[1]+$b[1]))
                $samples++
            }
            if ($wait.Elapsed.TotalSeconds -gt 90) { throw 'Worker timed out' }
            if ($worker.WaitForExit(10)) { break }
        }
        $io=[HostBenchmarkCounters]::Read($childHandle)
        if ($samples -lt 1) { throw 'No overlapping process samples' }
    } finally { $worker.Dispose() }
    $stats=(Read-HostMarker 'scan ') | ConvertFrom-Json
    $tokens=$events*$(if ($name -eq 'bench-a') {105} else {205})
    if ($stats.name -ne $name -or $stats.events -ne $events -or $stats.tokens -ne $tokens) {
        throw "Unexpected scoped usage $($stats | ConvertTo-Json -Compress)"
    }
    $process.Refresh()
    Write-Host ('{0} name={1} events={2} tokens={3} scanMs={4:F1} queryMs={5:F1} hostPrivateMiB={6:F2} hostWsMiB={7:F2} workerPrivateMiB={8:F2} workerWsMiB={9:F2} workerPeakWsMiB={10:F2} childCpuMs={11:F1}' -f
        $phase,$name,$events,$tokens,$stats.scan,$stats.query,($process.PrivateMemorySize64/1MB),($process.WorkingSet64/1MB),
        ($stats.mem/1MB),($stats.ws/1MB),($stats.peak/1MB),$stats.cpu)
    Write-Host ('  concurrent n={0} peakPrivateMiB={1:F2} peakWsMiB={2:F2} workerReadBytes={3} workerWriteBytes={4}' -f
        $samples,($peakPrivate/1MB),($peakWs/1MB),$io[3],$io[4])
}
function Get-LedgerSnapshot {
    @(Get-ChildItem -LiteralPath $stage -File -Filter 'machine-usage.*.sqlite*' | Sort-Object Name |
        ForEach-Object { "$($_.Name) $($_.Length) $($_.LastWriteTimeUtc.Ticks) $((Get-FileHash -LiteralPath $_.FullName).Hash)" }) -join ';'
}
try {
    [void][IO.Directory]::CreateDirectory((Join-Path $logs 'sessions'))
    $root=Join-Path $PSScriptRoot '../native-patch'
    Copy-Item -LiteralPath (Join-Path $root 'native_patch.js') -Destination $stage
    # Same login watcher, idle decision, FileSystemWatcher debounce and child
    # protocol. Stub only the desktop and online branches in this temporary build.
    $entry=@'
    private static void Main(string[] args)
    {
        if (args.Length==1 && args[0]=="--usage-worker") { UsageWorker.Run(); return; }
        UsageWorker.Enable();
        NativeScript=File.ReadAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"native_patch.js"));
        MainAsync().GetAwaiter().GetResult();
    }
'@
    $query=@'
                reply["last"]=LocalUsage.LastActivity(key,DateTimeOffset.UtcNow).UtcTicks;
                if (!(bool)reply["complete"] || !LocalUsage.UseLedger) throw new InvalidOperationException();
                var watch=Stopwatch.StartNew();
                var now=DateTimeOffset.UtcNow;
                var from=now.AddDays(-2);
                var range=LocalUsage.Read(logs,from.LocalDateTime.ToString("yyyy-MM-dd"),now.LocalDateTime.ToString("yyyy-MM-dd"),
                    now,from.ToString("o"),now.ToString("o"),accountKey:key);
                watch.Stop();
                var local=(Map)((Map)range["interval"])["local"];
                var proc=Process.GetCurrentProcess();
                reply["sample"]=new {
                    name=key==AccountFingerprint("bench-a")?"bench-a":key==AccountFingerprint("bench-b")?"bench-b":"unexpected",
                    events=local["eventCount"],tokens=((List<Map>)local["models"]).Sum(row=>Convert.ToInt64(row["totalTokens"])),
                    scan=reply["scanMs"],query=watch.Elapsed.TotalMilliseconds,mem=proc.PrivateMemorySize64,
                    ws=proc.WorkingSet64,peak=proc.PeakWorkingSet64,cpu=proc.TotalProcessorTime.TotalMilliseconds
                };
'@
    $modules=foreach ($file in Get-ChildItem -LiteralPath (Join-Path $root 'helper') -Filter '*.cs' -File) {
        $body=[IO.File]::ReadAllText($file.FullName)
        $body=$body.Replace('Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData)','AppDomain.CurrentDomain.BaseDirectory')
        $body=$body.Replace('Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)','AppDomain.CurrentDomain.BaseDirectory')
        $body=$body.Replace('System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()','false')
        if ($file.Name -eq 'CodexNativeQuotaPatch.Core.cs') {
            $body=Replace-HostHook $body (Get-HelperModuleSection 'CodexNativeQuotaPatch.Core' 'Entry point') ($entry+[Environment]::NewLine)
            $body=Replace-HostHook $body (Get-HelperModuleSection 'CodexNativeQuotaPatch.Core' 'Existing clients') ''
            $body=Replace-HostHook $body 'await CleanupOpenPagesAsync();' 'Console.WriteLine("suspended");'
            $body=Replace-HostHook $body 'RunDesktopAsync(changed.Task)' 'changed.Task'
            if ($DelayedConfirmation) {
                # Keep the network disabled. Release the pending sample only
                # after the parent has checked both pre-confirmation queries.
                $body=Replace-HostHook $body 'if (needsSample && connected && CurrentLogin==login)' 'if (needsSample && CurrentLogin==login)'
                $body=Replace-HostHook $body 'var observation=SharedPayload(login.Scope,login.Generation,true);' 'Console.WriteLine("sample"); var observation=new Dictionary<string,object>(); if(Console.ReadLine()=="retry") { observation["errorCode"]="NETWORK_ERROR"; observation["retryReason"]="network"; observation["retryAfterSeconds"]=2; }'
            }
            $body=Replace-HostHook $body 'LogStartup("usage-idle", 0);' 'LogStartup("usage-idle", 0); Console.WriteLine("idle");'
            $body=Replace-HostHook $body 'var untilIdle = last.AddMinutes(10) - now;' 'Console.WriteLine("active"); var untilIdle = last.AddMinutes(10) - now;'
            $body=Replace-HostHook $body 'LogStartup("background-refresh-failed", 0, error);' 'Console.WriteLine("refresh failed "+error); throw;'
            $body=Replace-HostHook $body 'LogStartup("background-session-failed", 0, error);' 'Console.WriteLine("session failed "+error); throw;'
        }
        if ($file.Name -eq 'UsageWorker.cs') {
            $body=Replace-HostHook $body 'using (var deadline=new Timer(_=>Stop(child)' 'Console.WriteLine("child "+child.Id); using (var deadline=new Timer(_=>Stop(child)'
            $body=Replace-HostHook $body 'bool complete=LocalUsage.Prewarm(logs,key==null);' 'var scanTimer=Stopwatch.StartNew(); bool complete=LocalUsage.Prewarm(logs,key==null);'
            $body=Replace-HostHook $body 'reply=new Map { {"complete",complete} };' 'reply=new Map { {"complete",complete},{"scanMs",scanTimer.Elapsed.TotalMilliseconds} };'
            $body=Replace-HostHook $body 'reply["last"]=LocalUsage.LastActivity(key,DateTimeOffset.UtcNow).UtcTicks;' $query
            $body=Replace-HostHook $body 'last=new DateTimeOffset(Convert.ToInt64(reply["last"]),TimeSpan.Zero);' 'Console.WriteLine("scan "+Codec.Serialize(reply["sample"])); last=new DateTimeOffset(Convert.ToInt64(reply["last"]),TimeSpan.Zero);'
        }
        $path=Join-Path $stage $file.Name
        [IO.File]::WriteAllText($path,$body)
        $path
    }
    $compiler=Resolve-RoslynCsc
    $refs='System.Management.dll','System.Net.Http.dll','System.Web.Extensions.dll','System.Security.dll','System.Runtime.Serialization.dll' |
        ForEach-Object { '/reference:'+$_ }
    & $compiler /nologo /codepage:65001 /target:exe /optimize+ /nowarn:0162,0429 "/out:$exe" $refs $modules
    if ($LASTEXITCODE) { throw 'Host fixture compilation failed' }
    if (!('HostBenchmarkCounters' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class HostBenchmarkCounters {
    [StructLayout(LayoutKind.Sequential)]
    struct MemoryCounters {
        public uint Size, Faults;
        public UIntPtr PeakWs, Ws, PeakPaged, Paged, PeakPool, Pool, PageFile, PeakPageFile, Private;
    }
    [DllImport("psapi.dll",SetLastError=true)]
    static extern bool GetProcessMemoryInfo(IntPtr handle,ref MemoryCounters counters,uint size);
    public static long[] Memory(IntPtr handle) {
        var c=new MemoryCounters { Size=(uint)Marshal.SizeOf(typeof(MemoryCounters)) };
        if (!GetProcessMemoryInfo(handle,ref c,c.Size)) return null;
        return new[]{(long)c.Private.ToUInt64(),(long)c.Ws.ToUInt64()};
    }
    [DllImport("kernel32.dll",SetLastError=true)]
    static extern bool GetProcessIoCounters(IntPtr handle,[Out] ulong[] values);
    public static ulong[] Read(IntPtr handle) {
        var values=new ulong[6];
        if (!GetProcessIoCounters(handle,values)) throw new System.ComponentModel.Win32Exception();
        return values;
    }
}
'@
    }
    $now=[DateTimeOffset]::UtcNow
    $resets=@{'bench-a'=$now.AddDays(3).ToUnixTimeSeconds();'bench-b'=$now.AddDays(5).ToUnixTimeSeconds()}
    foreach ($name in 'bench-a','bench-b') {
        $first=if ($name -eq 'bench-a') { $now.AddMinutes(-40) } else { $now.AddMinutes(-30) }
        Write-Anchor $name $first.AddSeconds(-1)
        Write-Anchor $name $first.AddMinutes(4)
        Add-FixtureCalls $name $first 1 $EventsPerAccount
    }
    if ($LoginTransitions) {
        [void][IO.Directory]::CreateDirectory((Join-Path $stage '.cc-switch'))
        Set-HostFixtureFile "$logs\auth.json" '{"auth_mode":"apikey"}'
    } else { Set-FixtureLogin 'bench-a' }
    $psi=[Diagnostics.ProcessStartInfo]::new($exe)
    $psi.WorkingDirectory=$stage
    $psi.UseShellExecute=$false
    $psi.CreateNoWindow=$true
    $psi.RedirectStandardOutput=$true
    $psi.RedirectStandardInput=$true
    $psi.Environment['CODEX_HOME']=$logs
    $process=[Diagnostics.Process]::Start($psi)
    if ($LoginTransitions) {
        $null=Read-HostMarker suspended
        if (Get-LedgerSnapshot) { throw 'API startup opened the ledger' }
        Set-FixtureLogin 'bench-a'
    }
    Assert-HostScan build 'bench-a' $EventsPerAccount
    Assert-HostScan recheck 'bench-a' $EventsPerAccount
    $null=Read-HostMarker idle
    $files=Get-LedgerSnapshot
    if (!$files) { throw 'Worker did not create a ledger' }
    $process.Refresh()
    $cpu=$process.TotalProcessorTime
    $before=[HostBenchmarkCounters]::Read($process.Handle)
    Start-Sleep -Seconds $IdleSeconds
    $process.Refresh()
    $after=[HostBenchmarkCounters]::Read($process.Handle)
    Write-Host ('idle seconds={0} cpuMs={1:F1} privateMiB={2:F2} wsMiB={3:F2} readBytes={4} writeBytes={5}' -f
        $IdleSeconds,($process.TotalProcessorTime-$cpu).TotalMilliseconds,($process.PrivateMemorySize64/1MB),
        ($process.WorkingSet64/1MB),($after[3]-$before[3]),($after[4]-$before[4]))
    if ($files -cne (Get-LedgerSnapshot)) { throw 'Ledger changed during the idle window' }
    $point=[DateTimeOffset]::UtcNow.AddSeconds(-3)
    Write-Anchor 'bench-a' $point.AddSeconds(-1)
    if (!$DelayedConfirmation) { Write-Anchor 'bench-a' $point.AddSeconds(1) }
    $timer=[Diagnostics.Stopwatch]::StartNew()
    Add-FixtureCalls 'bench-a' $point ($EventsPerAccount+1) 1
    if ($DelayedConfirmation) {
        Assert-HostScan pending 'bench-a' $EventsPerAccount
        Assert-HostScan pendingRecheck 'bench-a' $EventsPerAccount
        $null=Read-HostMarker sample
        $backoff=[Diagnostics.Stopwatch]::StartNew()
        $process.StandardInput.WriteLine('retry')
        $null=Read-HostMarker idle
        Assert-HostScan retry 'bench-a' $EventsPerAccount
        if ($backoff.ElapsedMilliseconds -lt 2000) { throw 'Sample cooldown was ignored' }
        Assert-HostScan retryRecheck 'bench-a' $EventsPerAccount
        $null=Read-HostMarker sample
        Write-Anchor 'bench-a' $point.AddSeconds(1)
        $process.StandardInput.WriteLine('ok')
    }
    Assert-HostScan append 'bench-a' ($EventsPerAccount+1)
    $null=Read-HostMarker active
    Write-Host "appendToActiveMs=$($timer.ElapsedMilliseconds)"
    $timer.Restart()
    Set-FixtureLogin 'bench-b'
    Assert-HostScan switch 'bench-b' $EventsPerAccount
    Assert-HostScan recheck 'bench-b' $EventsPerAccount
    $null=Read-HostMarker idle
    Write-Host "switchToIdleMs=$($timer.ElapsedMilliseconds)"
    if ($LoginTransitions) {
        # Use atomic replacements and real filesystem watchers. A stray scan would
        # produce a child marker before the expected suspension or account.
        $switch=Join-Path $stage '.cc-switch\live-state.json'
        foreach ($transition in @(
            @("$logs\auth.json",'{"auth_mode":"api_key","tokens":{"account_id":"bench-a","access_token":"synthetic"}}','{"tokens":{"account_id":"bench-b","access_token":"synthetic"}}'),
            @("$logs\config.toml",'model_provider="custom"','model_provider="openai"'),
            @($switch,'{"apps":{"codex":{"mode":"proxy"}}}','{"apps":{"codex":{"mode":"direct"}}}')
        )) {
            $files=Get-LedgerSnapshot
            Set-HostFixtureFile $transition[0] $transition[1]
            $null=Read-HostMarker suspended
            if ($files -cne (Get-LedgerSnapshot)) { throw 'Suspension changed the ledger' }
            Set-HostFixtureFile $transition[0] $transition[2]
            Assert-HostScan resume 'bench-b' $EventsPerAccount
            Assert-HostScan recheck 'bench-b' $EventsPerAccount
            $null=Read-HostMarker idle
        }
        Write-Host 'PASS API startup, official resume, API, provider and CC Switch transitions'
    }
    if (Get-ChildItem -LiteralPath $stage -File -Filter 'local-usage-index*') { throw 'Legacy index was written' }
    Write-Host 'PASS isolated helper, idle ledger, wake, account switch and worker range queries'
} finally {
    if ($process) {
        if (!$process.HasExited) { $process.Kill($true); $process.WaitForExit() }
        $process.Dispose()
    }
    $path=[IO.Path]::GetFullPath($stage)
    if ([IO.Path]::GetDirectoryName($path) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($path) -match '^card-host-[a-f0-9]{32}$' -and (Test-Path -LiteralPath $path)) {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
