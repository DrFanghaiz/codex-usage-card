# Exercise the shipped process and its real stdin/stdout protocol with no user data.
$ErrorActionPreference='Stop'
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('card-worker-'+[guid]::NewGuid())
$dir=New-Item -ItemType Directory -Path "$tmp\home\sessions" -Force
$exe=(Copy-Item "$PSScriptRoot\..\skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe" $tmp -PassThru).FullName
function Invoke-WorkerScan([string]$kind,[bool]$expected,$request=$null) {
    if (!$request) { $request=@{kind=$kind;key=$null;source=@{};at=[DateTimeOffset]::UtcNow.UtcTicks} }
    $psi=[Diagnostics.ProcessStartInfo]::new($exe,'--usage-worker')
    $psi.UseShellExecute=$false
    $psi.CreateNoWindow=$true
    $psi.RedirectStandardInput=$true
    $psi.RedirectStandardOutput=$true
    $psi.EnvironmentVariables['CODEX_HOME']="$tmp\home"
    $p=[Diagnostics.Process]::Start($psi)
    try {
        $p.StandardInput.WriteLine(($request|ConvertTo-Json -Depth 6 -Compress))
        $p.StandardInput.WriteLine('-')
        $p.StandardInput.WriteLine('-')
        $p.StandardInput.Close()
        $reader=$p.StandardOutput.ReadToEndAsync()
        if (!$p.WaitForExit(15000)) { $p.Kill(); throw 'worker timeout' }
        $lines=$reader.Result -split '\r?\n'
        if ($p.ExitCode -ne 0 -or $lines[1] -ne '-' -or $lines[2] -ne '-' -or
            ($lines[0] | ConvertFrom-Json).complete -ne $expected) { throw "$kind reply invalid: $lines" }
        if ($kind -ne 'ledger-scan' -and ($lines[0] | ConvertFrom-Json).ledger -ne [bool]$request.ledger) { throw 'Worker used wrong backend' }
        if ($request.key) { return $codec.DeserializeObject($lines[0]) }
    } finally { $p.Dispose() }
}
try {
    foreach ($i in 1..129) {
        $path=Join-Path $dir.FullName ("rollout-2026-12-20T15-00-00-"+[guid]::NewGuid()+".jsonl")
        [IO.File]::WriteAllText($path,'{"type":"thread_settings_applied","payload":{}}'+[Environment]::NewLine)
    }
    $index="$tmp\local-usage-index.local.v1.bin"
    $handle=[IO.File]::Open($path,'Open','ReadWrite','None')
    try {
        Invoke-WorkerScan scan $false
        if ((Test-Path $index) -or !(Test-Path "$index.resume")) { throw 'Incomplete build published or not checkpointed' }
        $prefix=[IO.File]::ReadAllBytes("$index.resume")
        Invoke-WorkerScan calibrate $false
    } finally { $handle.Dispose() }
    Invoke-WorkerScan scan $true
    $bytes=[IO.File]::ReadAllBytes($index)
    Invoke-WorkerScan ledger-scan $true
    Invoke-WorkerScan scan $true @{kind='scan';key=$null;ledger=$true}
    $shadow=Get-Content -LiteralPath "$tmp/ledger-shadow.json" -Raw | ConvertFrom-Json
    if ($shadow.Sources -ne 129 -or $shadow.Events -ne 0 -or
        (Get-ChildItem -LiteralPath $tmp -Filter 'machine-usage.*.sqlite').Length -le 0 -or
        [Convert]::ToBase64String($bytes) -ne [Convert]::ToBase64String([IO.File]::ReadAllBytes($index))) {
        throw 'Shadow scan changed the production index or failed to persist the ledger'
    }
    if ((Test-Path "$index.resume") -or $prefix.Length -lt 1000 -or $bytes.Length -le $prefix.Length -or
        [Convert]::ToBase64String($prefix) -ne [Convert]::ToBase64String($bytes,0,$prefix.Length)) {
        throw 'Expected resumed build to append the unlocked file'
    }
    Write-Host "Worker scan, incomplete calibration and resume passed ($($prefix.Length) -> $($bytes.Length) bytes)"
    # Two independent static caches share just the temporary calibration directory.
    $assembly=[IO.File]::ReadAllBytes($exe)
    $parent=[Reflection.Assembly]::Load($assembly).GetType('CodexNativeQuotaPatch')
    $parent.GetNestedType('UsageWorker','NonPublic').GetMethod('Enable').Invoke($null,$null)
    if (!$parent.GetNestedType('LocalUsage','NonPublic').GetProperty('UseLedger').GetValue($null,$null)) {
        throw 'The shipped helper must use the ledger without a trial file'
    }
    $sync=$parent.GetNestedType('UsageSync','NonPublic')
    $flags=[Reflection.BindingFlags]'Static,NonPublic'
    $panel=$sync.GetMethod('PlanHistory',$flags)
    $writer=[Reflection.Assembly]::Load($assembly).GetType('CodexNativeQuotaPatch').GetNestedType('UsageSync','NonPublic').GetMethod('PlanHistory',$flags)
    $now=[DateTimeOffset]::UtcNow
    $null=$panel.Invoke($null,@([string]$tmp,'plus',$now))
    $null=$writer.Invoke($null,@([string]$tmp,'plus',$now))
    $null=$writer.Invoke($null,@([string]$tmp,'pro200',$now.AddMinutes(1)))
    $planPath="$tmp\plan-changes.json"
    $saved=[IO.File]::ReadAllText($planPath)
    $null=$panel.Invoke($null,@([string]$tmp,'pro200',$now.AddMinutes(11)))
    if ([IO.File]::ReadAllText($planPath) -ne $saved) { throw 'Panel overwrote plan boundary' }

    Add-Type -AssemblyName System.Web.Extensions
    $codec=New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $source=$codec.DeserializeObject('{"selectedPlan":"pro200","apiModels":{"test":1}}')
    $from=$now.AddHours(-1)
    $reset=$now.AddDays(5).ToUnixTimeSeconds()
    $day=[int][Math]::Floor($now.LocalDateTime.Ticks/[TimeSpan]::TicksPerDay)
    $key=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('fixture'))
    [IO.File]::WriteAllText("$tmp\home\auth.json",'{"tokens":{"account_id":"fixture","access_token":"fixture"}}')
    $windows=[Collections.Generic.List[object]]::new()
    $windows.Add($codec.DeserializeObject(('{"label":"Weekly","usedPercent":12,"resetAt":'+$reset+'}')))
    $quota=$codec.DeserializeObject('{}')
    $quota['windows']=$windows
    $record=$parent.GetNestedType('RecentUsage','NonPublic').GetMethod('Record')
    $null=$record.Invoke($null,@([string]$tmp,$key,'fixture',$quota,$from,$false,$null))
    $reply=Invoke-WorkerScan calibrate $true @{kind='calibrate';key=$key;source=$source;at=$now.UtcTicks}
    if ($reply.reference.apiModels.test -ne 1 -or $reply.reset -ne $reset -or !$reply.preview) {
        throw 'Missing calibration preview on the worker pipe'
    }
    $reply=Invoke-WorkerScan calibrate $true @{kind='calibrate';key=$key;source=$source;at=$now.UtcTicks;ledger=$true}
    if ($reply.reference.apiModels.test -ne 1 -or $reply.reset -ne $reset -or !$reply.preview) {
        throw 'Missing calibration preview on the ledger worker pipe'
    }
    # Add a dated forecast to exercise the typed JSON conversion and as-of lookup.
    $reply['preview']['Forecasts']=$codec.DeserializeObject((@{rows=@(@{Day=$day;Days=3;Start=($reset-604800);Reset=$reset;Model='test';Weekly=52.5})}|ConvertTo-Json -Depth 5)).rows
    $account=$key.Replace('+','-').Replace('/','_').TrimEnd('=')
    $config=@{version=1;accounts=@{$account=@{role='admin';enabled=$true;memberId='owner';groupId='test-group'}}}
    [IO.File]::WriteAllText("$tmp\sync-config.json",($config | ConvertTo-Json -Depth 5))
    $compute=$sync.GetField('Compute')
    $compute.SetValue($null,([scriptblock]{return $reply} -as $compute.FieldType))
    $sync.GetMethod('WorkerCalibration').Invoke($null,@([string]$tmp,$key,$source,$now))
    $offerFile="$tmp\account-calibration\$account\team-rates.json"
    $offer=[IO.File]::ReadAllText($offerFile) | ConvertFrom-Json
    if ($offer.group -ne 'test-group' -or $offer.days[-1].apiModels.test -ne 52.5) {
        throw 'Missing daily team reference after background calibration'
    }
    $changes=$panel.Invoke($null,@([string]$tmp,'pro200',$now.AddMinutes(12)))
    if ($changes[1].At -ne $now.AddMinutes(1).UtcTicks) { throw 'Stale plan cache after calibration' }
    $preview=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$source,$now.UtcTicks,$now.UtcTicks))
    if ($preview['apiModels']['test'] -ne 52.5) { throw 'Worker forecast unavailable before opening panel' }
    Write-Host 'Plan persistence, refresh and preview passed'
} finally {
    if ((Resolve-Path -LiteralPath $tmp).Path -eq $tmp -and (Split-Path $tmp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        (Split-Path $tmp -Leaf) -like 'card-worker-*') { Remove-Item -LiteralPath $tmp -Recurse -Force }
}
