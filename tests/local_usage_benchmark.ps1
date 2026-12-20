[CmdletBinding(DefaultParameterSetName='Legacy')]
param(
    [Parameter(ParameterSetName='Legacy', Position=0)]
    [string]$LogRoot = $(if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }),
    [Parameter(ParameterSetName='Ledger', Mandatory)]
    [switch]$Ledger
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$code = (Get-HelperUsings) + 'public static class Bench { private static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = Int32.MaxValue };' +
    (Get-HelperModuleBody LocalUsage,LocalUsageIndex,LocalUsageScanner,LedgerSqlite,MachineLedger) +
    (Get-HelperModuleSection JsonHelpers 'Value readers') + @'
    // Process counters include SQLite journalling. Do not count writes by the fixture generator.
    [System.Runtime.InteropServices.DllImport("kernel32.dll",SetLastError=true)]
    private static extern bool GetProcessIoCounters(IntPtr handle,
        [System.Runtime.InteropServices.Out] ulong[] values);

    private static void Report(string name, double[] ms, ulong bytesRead, ulong bytesWritten) {
        Array.Sort(ms);
        Console.WriteLine("{0} n={1} medianMs={2:F3} p95Ms={3:F3} readBytes={4} writeBytes={5}",
            name,ms.Length,(ms[ms.Length/2-1]+ms[ms.Length/2])/2,ms[(int)Math.Ceiling(ms.Length*.95)-1],
            bytesRead,bytesWritten);
    }

    private static void LedgerBenchmark(string mode, DateTimeOffset now) {
        LocalUsage.UseLedger=true;
        var root=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"fixture");
        var from=now.AddMinutes(-20);
        var first=from.ToLocalTime().ToString("yyyy-MM-dd");
        var last=now.ToLocalTime().ToString("yyyy-MM-dd");
        var a=AccountFingerprint("bench-a");
        var b=AccountFingerprint("bench-b");
        var sessions=Path.Combine(root,"sessions");
        var path=Path.Combine(sessions,"a.jsonl");
        Func<bool,long> reset=isA=>now.AddDays(isA?3:5).ToUnixTimeSeconds();
        Func<int,int,object> usage=(n,input)=>new {input_tokens=input*n,cached_input_tokens=40*n,
            output_tokens=5*n,total_tokens=(input+5)*n,reasoning_output_tokens=0};
        Func<bool,int,int,string> point=(isA,number,second)=>Json.Serialize(new {type="event_msg",
            timestamp=from.AddSeconds(second).ToString("o"),payload=new {type="token_count",
                info=new {total_token_usage=usage(number,isA?100:200),last_token_usage=usage(1,isA?100:200)},
                rate_limits=new {limit_id="codex",plan_type=isA?"pro":"plus",
                    secondary=new {used_percent=10,window_minutes=10080,resets_at=reset(isA)}}}})+"\n";
        if (mode=="seed") {
            Directory.CreateDirectory(sessions);
            foreach (var isA in new[]{true,false}) {
                var history=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"account-usage-history",
                    (isA?a:b).TrimEnd('=').Replace('+','-').Replace('/','_'));
                Directory.CreateDirectory(history);
                // Surround A, B, then A's appended events with authenticated observations.
                foreach(var second in isA?new[]{0,513,1039,1141}:new[]{519,1033}) {
                    var at=from.AddSeconds(second);
                    File.AppendAllText(Path.Combine(history,at.ToString("yyyy-MM-dd")+".jsonl"),
                        Json.Serialize(new {at=at.ToString("o"),used=10,reset=reset(isA),segment="fixture"})+"\n");
                }
                using(var file=new StreamWriter(isA?path:Path.Combine(sessions,"b.jsonl"))) {
                    file.WriteLine(Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",
                        id=isA?"thread-a":"thread-b",creator_account_id=isA?"bench-a":"bench-b",account_scoped=true}}));
                    file.WriteLine(Json.Serialize(new {type="turn_context",payload=new {model="gpt-6.1-sol"}}));
                    for(int i=1;i<=512;i++) file.Write(point(isA,i,(isA?0:520)+i));
                }
            }
        }
        var watch=new Stopwatch();
        Func<string,int,double> read=(key,appends)=>{
            var result=LocalUsage.Read(root,first,last,now,from.ToString("o"),now.ToString("o"),
                localOnly:key==null,accountKey:key);
            watch.Stop();
            var interval=(Dictionary<string,object>)result["interval"];
            var local=(Dictionary<string,object>)interval["local"];
            var models=(List<Dictionary<string,object>>)local["models"];
            var na=key==b?0:512+appends;
            var nb=key==a?0:512;
            var total=models.Sum(row=>(long)row["totalTokens"]);
            if ((int)local["eventCount"]!=na+nb || total!=na*105+nb*205 ||
                models.Sum(row=>(long)row["outputTokens"])!=5*(na+nb) ||
                models.Sum(row=>(long)row["cachedInputTokens"])!=40*(na+nb))
                throw new InvalidDataException("Unexpected "+(key==a?"A":key==b?"B":"machine")+" total "+total+
                    ", expected "+(na*105+nb*205));
            return watch.Elapsed.TotalMilliseconds;
        };
        if (mode=="indexedCold") {
            // One process per sample. No prewarm, setup scan, or process startup in this timer.
            watch.Restart();
            Console.WriteLine(read(a,0).ToString("R",CultureInfo.InvariantCulture));
            return;
        }
        if (mode=="seed") {
            watch.Restart();
            if (!LocalUsage.Prewarm(root,false)) throw new IOException("Incomplete initial scan");
            Console.WriteLine("ledger synthetic sessions=2 events=1024 buildAndFirstReadMs={0:F3}",read(a,0));
            read(b,0);
            read(null,0);
        } else using (var process=Process.GetCurrentProcess()) {
            var samples=new double[100];
            var before=new ulong[6];
            var after=new ulong[6];
            read(a,0);
            foreach (var test in new[]{"warm","switch","unchangedScanAndRead","appendScanAndRead"}) {
                var append=test=="appendScanAndRead";
                var scan=append || test=="unchangedScanAndRead";
                ulong bytesRead=0, bytesWritten=0;
                for(int i=0;i<samples.Length;i++) {
                    if (append) File.AppendAllText(path,point(true,513+i,1040+i));
                    if (!GetProcessIoCounters(process.Handle,before)) throw new System.ComponentModel.Win32Exception();
                    watch.Restart();
                    if (scan && !LocalUsage.Prewarm(root,false)) throw new IOException("Incomplete incremental scan");
                    samples[i]=read(test=="switch" && i%2==0?b:a,append?i+1:0);
                    if (!GetProcessIoCounters(process.Handle,after)) throw new System.ComponentModel.Win32Exception();
                    bytesRead+=after[3]-before[3];
                    bytesWritten+=after[4]-before[4];
                }
                Report(test,samples,bytesRead,bytesWritten);
            }
            read(b,samples.Length);
            read(null,samples.Length);
            if (!GetProcessIoCounters(process.Handle,before)) throw new System.ComponentModel.Win32Exception();
            watch.Restart();
            LocalUsage.CloseLedgerQuery();
            watch.Stop();
            if (!GetProcessIoCounters(process.Handle,after)) throw new System.ComponentModel.Win32Exception();
            Console.WriteLine("close ms={0:F3} readBytes={1} writeBytes={2}",watch.Elapsed.TotalMilliseconds,after[3]-before[3],after[4]-before[4]);
        }
        using (var p=Process.GetCurrentProcess()) {
            Console.WriteLine("{0} cpuMs={1:F1} privateMiB={2:F2} workingSetMiB={3:F2} peakWorkingSetMiB={4:F2}",
                mode,p.TotalProcessorTime.TotalMilliseconds,p.PrivateMemorySize64/1048576.0,
                p.WorkingSet64/1048576.0,p.PeakWorkingSet64/1048576.0);
        }
    }

    public static void Main(string[] args) {
        if (args.Length==3) {
            CultureInfo.CurrentCulture=CultureInfo.InvariantCulture;
            LedgerBenchmark(args[1],new DateTimeOffset(long.Parse(args[2]),TimeSpan.Zero));
            return;
        }
        var root = args[0];
        var now = DateTimeOffset.UtcNow;
        var today = now.ToLocalTime().ToString("yyyy-MM-dd");
        Action read = () => LocalUsage.Read(root,today,today,now,now.AddHours(-6).ToString("o"),now.ToString("o"),localOnly:false);
        var watch = Stopwatch.StartNew(); read(); var cold = watch.ElapsedMilliseconds;
        if (args[1] == "indexedCold") { Console.WriteLine("indexedCold=" + cold); return; }
        watch.Restart(); read(); var warm = watch.ElapsedMilliseconds;
        watch.Restart(); LocalUsage.ReadSyncBuckets(root,now); var sync = watch.ElapsedMilliseconds;
        watch.Restart(); read(); var after = watch.ElapsedMilliseconds;
        Console.WriteLine("trueCold={0} warm={1} syncBuckets={2} afterSyncFlip={3}", cold, warm, sync, after);
        var index = Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"local-usage-index.v1.bin");
        if (!SpinWait.SpinUntil(() => File.Exists(index), 10000)) throw new IOException("Benchmark index was not saved.");
    }
}
'@
$stage = Join-Path ([IO.Path]::GetTempPath()) ('quota-benchmark-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    $exe = Join-Path $stage 'bench.exe'
    $cs = Join-Path $stage 'bench.cs'
    [IO.File]::WriteAllText($cs,$code,(New-Object Text.UTF8Encoding $false))
    $compiler = Resolve-RoslynCsc
    & $compiler /nologo /optimize+ /codepage:65001 /r:System.Web.Extensions.dll "/out:$exe" $cs
    if ($LASTEXITCODE) { throw 'Benchmark compilation failed.' }
    if ($Ledger) {
        $ticks = [DateTimeOffset]::UtcNow.UtcTicks
        & $exe $stage seed $ticks
        if ($LASTEXITCODE) { throw 'Ledger build failed.' }
        $cold = foreach ($i in 1..20) {
            $ms = & $exe $stage indexedCold $ticks
            if ($LASTEXITCODE) { throw "Ledger cold read $i failed." }
            [double]::Parse($ms, [Globalization.CultureInfo]::InvariantCulture)
        }
        $ordered = $cold | Sort-Object
        'indexedCold n=20 medianMs={0:F3} p95Ms={1:F3}' -f (($ordered[9]+$ordered[10])/2), $ordered[18]
        & $exe $stage hot $ticks
        if ($LASTEXITCODE) { throw 'Ledger queries or incremental scans failed.' }
        Get-ChildItem -LiteralPath $stage -Recurse -File -Filter '*.sqlite*' | ForEach-Object {
            '{0} bytes={1}' -f $_.Name, $_.Length
        }
    } else {
        foreach ($mode in 'trueCold','indexedCold') {
            & $exe $LogRoot $mode
            if ($LASTEXITCODE) { throw "Benchmark failed in $mode." }
        }
    }
} finally {
    $resolved = [IO.Path]::GetFullPath($stage)
    if ([IO.Path]::GetDirectoryName($resolved) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Path]::GetFileName($resolved) -like 'quota-benchmark-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
