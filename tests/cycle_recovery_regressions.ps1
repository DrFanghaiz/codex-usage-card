# Offline owner and three v3 senders. The host must repair an already persisted
# false early reset, including its team offer, without repricing the original day.
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'card-cycle-' + [guid]::NewGuid())
try {
    $null = New-Item -ItemType Directory -Path "$root\home\sessions" -Force
    $exe = (Copy-Item -LiteralPath "$PSScriptRoot\..\skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe" -Destination $root -PassThru).FullName
    Add-Type -AssemblyName System.Web.Extensions
    $codec = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $flags = [Reflection.BindingFlags]'Static,NonPublic'
    $parent = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe)).GetType('CodexNativeQuotaPatch')
    $sync = $parent.GetNestedType('UsageSync','NonPublic')
    $key = $parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('cycle-fixture'))
    $hash = $key.Replace('+','-').Replace('/','_').TrimEnd('=')
    [IO.File]::WriteAllText("$root\home\auth.json",'{"tokens":{"account_id":"cycle-fixture","access_token":"fixture"}}')
    $sync.GetMethod('SaveReferencePlan',$flags).Invoke($null,@($root,$key,'pro200',$null))
    $cfg = $codec.DeserializeObject('{"groupId":"cycle-group","memberId":"owner","enabled":true,"role":"admin","shareSamples":true}')
    $sync.GetMethod('SaveConfig',$flags).Invoke($null,@($root,$hash,$cfg,$null))
    $source = $codec.DeserializeObject('{"planName":"pro","selectedPlan":"pro200","referenceKind":"current","status":"ok","apiModels":{"gpt-6-astra":1800}}')
    $start = [DateTimeOffset]::Parse('2026-12-20T07:30:34+08:00')
    $reset = $start.AddDays(7).ToUnixTimeSeconds()
    $second = [DateTimeOffset]::Parse('2026-12-24T19:02:37+08:00')
    $falseStart = $second.AddSeconds(10).ToUnixTimeSeconds()
    $now = $second.AddMinutes(10)
    $history = "$root\account-usage-history\$hash"
    $cal = "$root\account-calibration\$hash\pro200"
    $null = New-Item -ItemType Directory -Path $history,$cal -Force
    function Add-OfficialReading([DateTimeOffset]$at,[int]$used,[long]$deadline) {
        $line = @{at=$at.ToString('o');used=$used;reset=$deadline;segment='one'} | ConvertTo-Json -Compress
        [IO.File]::AppendAllText("$history\$($at.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",$line+[char]10)
    }
    Add-OfficialReading $start.AddHours(-1) 90 ($reset - 5*86400)
    Add-OfficialReading $start.AddHours(2) 0 $reset
    Add-OfficialReading $second.AddSeconds(-328) 100 $reset
    Add-OfficialReading $second.AddSeconds(213) 100 $reset
    $groupKey = [byte[]](1..32)
    function New-ReceivedPeer([string]$name,[int[]]$offsets) {
        $rows = foreach ($offset in $offsets) {
            $deadline = if ($offset -eq 0) { $reset+2 } else { $reset }
            ,@($second.AddSeconds($offset).ToUnixTimeSeconds(),100,$deadline)
        }
        $json = @{format='codex-bar-sync';v=3;accountHash=$hash;memberId=$name;nickname=$name
            bucketSeconds=300;updatedAt=$now.ToUnixTimeSeconds();retentionDays=90
            models=@();buckets=@();partialDays=@();accountSamples=@($rows)} | ConvertTo-Json -Depth 6 -Compress
        $blob = $sync.GetMethod('Encrypt',$flags).Invoke($null,@([string]$json,$groupKey,'cycle-group',$name))
        $peer = $sync.GetMethod('Decrypt',$flags).Invoke($null,@($blob,$groupKey,'cycle-group',$name,$hash))
        $peer['relayUpdatedAt'] = $now.ToString('o')
        return $peer
    }
    $cache = $codec.DeserializeObject('{"groupId":"cycle-group","memberId":"owner","etag":"cycle-test"}')
    $cache['lastSyncAt'] = $now.ToString('o')
    $cache['uploadPending'] = $true
    $cache['peers'] = @((New-ReceivedPeer 'a' @(-368,10,316)),(New-ReceivedPeer 'b' @(-203,111)),(New-ReceivedPeer 'c' @(-303,0,302)))
    $sync.GetMethod('SaveCache',$flags).Invoke($null,@("$root\sync-cache\$hash.json",$cache))
    $original = $start.ToUnixTimeSeconds()
    foreach ($id in @($original,$falseStart)) {
        $pin = @{start=$id;reset=$reset;evidenceVersion=2;reference=$source;evidence=@{};suspect=@();suspended=@();trialHistory=@()}
        [IO.File]::WriteAllText("$cal\early-$id.json",($pin | ConvertTo-Json -Depth 8))
    }
    $dated = $second.AddHours(-8)
    $forecast = @{Day=[int][Math]::Floor($dated.LocalDateTime.Ticks/[TimeSpan]::TicksPerDay);Days=3
        At=$dated.UtcTicks;Start=$original;Reset=$reset;Model='gpt-6-astra';Weekly=1525}
    # A valid measurement starts with the first usable sample, later than the
    # week boundary. Without full sync data we cannot reconstruct it on disk.
    $measurement = @{Day=$forecast.Day;Start=$original+6740;Reset=$reset;First=$dated.AddHours(-1).UtcTicks
        Last=$dated.UtcTicks;Model='gpt-6-astra';Points=3;Cost=50}
    $old = @{Zone=[TimeZoneInfo]::Local.Id;CycleStart=$falseStart;CycleReset=$reset;Forecasts=@($forecast)
        Days=@($measurement);Holdouts=@($measurement)}
    $bookFile = "$cal\rolling-v1.json"
    [IO.File]::WriteAllText($bookFile,($old | ConvertTo-Json -Depth 5))
    $offerFile = "$root\account-calibration\$hash\team-rates.json"
    $offer = @{account=$hash;group='cycle-group';reset=$reset;plan='pro200';days=@(@{from=$falseStart;to=$reset})}
    [IO.File]::WriteAllText($offerFile,($offer | ConvertTo-Json -Depth 5))

    # Keep real child computation, deferred writes, host publication and preview.
    # Route the worker to the disposable copy instead of the PowerShell host.
    $compute = $sync.GetField('Compute')
    $compute.SetValue($null,([scriptblock]{
        param($r,$logs,$request,$previous)
        $psi = [Diagnostics.ProcessStartInfo]::new($exe,'--usage-worker')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.EnvironmentVariables['CODEX_HOME'] = "$root\home"
        $child = [Diagnostics.Process]::Start($psi)
        try {
            $request['ledger'] = $true
            $child.StandardInput.WriteLine($codec.Serialize($request))
            $child.StandardInput.WriteLine('-')
            $child.StandardInput.WriteLine('-')
            $child.StandardInput.Close()
            $read = $child.StandardOutput.ReadToEndAsync()
            if (!$child.WaitForExit(20000)) { $child.Kill(); throw 'Cycle worker timeout' }
            if ($child.ExitCode) { throw "Cycle worker exit $($child.ExitCode)" }
            return $codec.DeserializeObject(($read.Result -split '\r?\n')[0])
        } finally { $child.Dispose() }
    } -as $compute.FieldType))
    # A blocked offer replacement must not publish a half-recovered book or preview.
    $before = [IO.File]::ReadAllText($bookFile)
    $priceFile = "$cal\prices-$original.json"
    $blocked = [IO.File]::Open($offerFile,'Open','Read','Read')
    $rejected = $false
    try {
        $rejected = !$sync.GetMethod('RunWorkerCalibration',$flags).Invoke($null,@($root,$key,$source,$now,$null))
    } catch [IO.IOException] { $rejected = $true }
    finally { $blocked.Dispose() }
    $prior = $sync.GetMethod('PreviewReference').Invoke($null,@($root,$key,$source,$dated.UtcTicks,$now.UtcTicks))
    if (!$rejected -or [IO.File]::Exists($priceFile) -or [IO.File]::ReadAllText($bookFile) -cne $before -or $prior.basis -ne 'unverified') {
        throw 'Failed offer replacement leaked a partially committed calibration'
    }
    foreach ($iteration in 1..2) {
        $ok = $sync.GetMethod('RunWorkerCalibration',$flags).Invoke($null,@($root,$key,$source,$now,$null))
        if (!$ok) { throw 'Worker failed to commit' }
        $book = $codec.DeserializeObject([IO.File]::ReadAllText($bookFile))
        $rates = $codec.DeserializeObject([IO.File]::ReadAllText($offerFile))
        $prices = $codec.DeserializeObject([IO.File]::ReadAllText($priceFile))
        if ($prices.owner -ne 'owner' -or $prices.group -ne 'cycle-group' -or
            $prices.reset -ne $reset -or $codec.Serialize($prices.days) -cne $codec.Serialize($rates.days) -or
            [IO.File]::Exists("$cal\prices-$falseStart.json")) {
            throw 'Display archive did not preserve the recovered daily prices and scope'
        }
        if ($book.CycleStart -ne $original -or $book.CycleReset -ne $reset -or $rates.days[0].from -ne $original) {
            throw "Incorrect recovered cycle or offer start: $($book.CycleStart) / $($rates.days[0].from), expected $original"
        }
        if ($book.Days.Length -ne 1 -or $book.Holdouts.Length -ne 1 -or
            $book.Days[0].Start -ne $measurement.Start -or $book.Holdouts[0].Last -ne $dated.UtcTicks) {
            throw 'Cycle repair deleted or rewrote a valid measurement starting after the week boundary'
        }
        if ($book.Forecasts.Length -ne 1 -or $book.Forecasts[0].At -ne $dated.UtcTicks -or $book.Forecasts[0].Weekly -ne 1525 -or
            $rates.days[0].apiModels.'gpt-6-astra' -ne 1800 -or $rates.days[-1].apiModels.'gpt-6-astra' -ne 1525) {
            throw 'Original dated price or historical daily rate was lost'
        }
        for ($i=1; $i -lt $rates.days.Length; $i++) {
            if ($rates.days[$i].from -ne $rates.days[$i-1].to) { throw 'Non-contiguous team offer' }
        }
        $sync.GetMethod('InvalidateActivePreview',$flags).Invoke($null,$null)
        if (!$sync.GetMethod('PreloadActivePreview').Invoke($null,@($root,$key,'pro200',$now,$null,[double]$reset))) { throw 'Preload failed' }
        $preview = $sync.GetMethod('PreviewReference').Invoke($null,@($root,$key,$source,$dated.UtcTicks,$now.UtcTicks))
        if ($preview.apiModels.'gpt-6-astra' -ne 1525 -or @(Get-ChildItem -LiteralPath $cal -Filter 'early-*.json').Count -ne 2) {
            throw 'Cold preview failed or cycle pins changed'
        }
    }
    # Peer jitter can neither interrupt a confirmed debit nor turn a later
    # balance-less cap into an additional charge, even while the badge is lit.
    $local = $parent.GetNestedType('LocalUsage','NonPublic')
    foreach ($skew in -5,-3,-2,-1,1,2,3,5) {
        foreach ($offset in -40,0) {
            $billing = [Activator]::CreateInstance($local.GetNestedType('Billing'))
            foreach ($delta in -90,-60,-20) {
                $point = [Activator]::CreateInstance($local.GetNestedType('WeeklyLogSample'))
                $point.UtcTicks = $second.AddSeconds($delta).UtcTicks
                $point.Used = 100
                $point.Reset = $reset
                $point.Balance = 500 - $delta
                $billing.Points.Add($point)
            }
            $billing.ObservePeer($second.AddSeconds($offset),100,$reset+$skew)
            $billing.Observe($second.AddSeconds(40),100,$reset,0)
            $billing.Resolve($second.AddMinutes(-3),$second.AddMinutes(3))
            if ($billing.Summary.state -ne 'credits' -or
                $billing.Phase($second.AddSeconds(-60).UtcTicks,$second.AddSeconds(-20).UtcTicks) -ne 1 -or
                $billing.Phase($second.UtcTicks,$second.UtcTicks) -ne 2) {
                throw "Weekly drift changed the badge or the paid interval ($offset, $skew)"
            }
        }
    }
    # A pending reading still has to interrupt inference and remote ranges.
    # Only the badge may carry over, until the original expiry.
    foreach ($mode in 'peer-range','short-only','recovered') {
        $billing = [Activator]::CreateInstance($local.GetNestedType('Billing'))
        foreach ($delta in -90,-60,-20,0) {
            $point = [Activator]::CreateInstance($local.GetNestedType('WeeklyLogSample'))
            $point.UtcTicks = $second.AddSeconds($delta).UtcTicks
            $point.Used = 100
            $point.Reset = if ($delta -eq 0) { $reset+2 } else { $reset }
            $point.Balance = 500 - $delta
            $billing.Points.Add($point)
        }
        if ($mode -eq 'short-only') {
            $point = [Activator]::CreateInstance($local.GetNestedType('WeeklyLogSample'))
            $point.UtcTicks = $second.AddSeconds(10).UtcTicks
            $point.ShortReset = $second.AddHours(1).ToUnixTimeSeconds()
            $point.Balance = 490
            $billing.Points.Add($point)
        } else {
            $billing.ObservePaid($second.AddSeconds(-40).ToUnixTimeSeconds(),$second.AddSeconds(10).ToUnixTimeSeconds(),$false)
            if ($mode -eq 'recovered') { $billing.Observe($second.AddSeconds(10),100,$reset,0) }
        }
        $billing.Resolve($second.AddMinutes(-3),$second.AddMinutes(1))
        $phase = if ($mode -eq 'recovered') { 1 } else { 2 }
        if ($billing.Summary.state -ne 'credits' -or
            $billing.Phase($second.AddSeconds(-60).UtcTicks,$second.AddSeconds(-20).UtcTicks) -ne 1 -or
            $billing.Phase($second.UtcTicks,$second.UtcTicks) -ne $phase) {
            throw "Disputed weekly deadline was not respected by $mode"
        }
    }
    # A new confirmed cycle supersedes the live offer. Its attachment must
    # retain the actual earlier prices without carrying the false early cycle.
    $boundary=$now.AddMinutes(5)
    $nextReset=$boundary.AddDays(7).ToUnixTimeSeconds()
    Add-OfficialReading $boundary.AddSeconds(12) 0 $nextReset
    Add-OfficialReading $boundary.AddMinutes(3) 1 $nextReset
    $frozen=[IO.File]::ReadAllText($priceFile)
    foreach ($i in 1..2) {
        if (!$sync.GetMethod('RunWorkerCalibration',$flags).Invoke($null,@($root,$key,$source,$boundary.AddMinutes(4),$null))) {
            throw 'Closing a cycle failed to publish the replacement offer'
        }
        $next=$codec.DeserializeObject([IO.File]::ReadAllText($offerFile))
        if ($next.reset -ne $nextReset -or $next.history.Length -ne 1 -or
            $next.history[0].days[0].from -ne $original -or $next.history[0].days[-1].apiModels.'gpt-6-astra' -ne 1525 -or
            $frozen -cne [IO.File]::ReadAllText($priceFile)) {
            throw 'A repeated Worker rollover lost or repriced the previous offer'
        }
    }
    Write-Host 'PASS v3 cycle recovery, write rollback, Worker restarts, archived prices, team prices, previews and Credits'
} finally {
    if ((Test-Path -LiteralPath $root) -and (Resolve-Path -LiteralPath $root).Path -eq $root -and
        (Split-Path $root -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and (Split-Path $root -Leaf) -like 'card-cycle-*') {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
