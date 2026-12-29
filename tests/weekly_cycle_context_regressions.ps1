# Fixed UTC+08 replay, shifted 28 days. The included row is an independent
# pricing input. No token events are inferred from official percentages.
param(
    [string]$Assets = "$PSScriptRoot\..\skills\codex-usage-card\assets\native-patch",
    [string]$Reload,
    [string]$WorkRoot
)
$ErrorActionPreference = 'Stop'
$desktop = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    $extra = @()
    if ($WorkRoot) { $extra = @('-WorkRoot', $WorkRoot) }
    & $desktop -NoProfile -File $PSCommandPath -Assets $Assets @extra
    if ($LASTEXITCODE) { throw 'Weekly cycle context replay failed' }
    return
}
Add-Type -AssemblyName System.Web.Extensions
$codec = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$fixture = $codec.DeserializeObject([IO.File]::ReadAllText("$PSScriptRoot\fixtures\weekly-context.json"))
$now = [DateTimeOffset]::Parse($fixture.now)
$today = [DateTimeOffset]::new($now.Date,$now.Offset)
$start = [DateTimeOffset]::Parse($fixture.start)
$reset = $fixture.reset
$id = $start.ToUnixTimeSeconds()
$flags = [Reflection.BindingFlags]'Static,NonPublic'
$binary = "$Assets\CodexNativeQuotaPatch.next.exe"
$parent = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($binary)).GetType('CodexNativeQuotaPatch')
$recent = $parent.GetNestedType('RecentUsage','NonPublic')
$sync = $parent.GetNestedType('UsageSync','NonPublic')
$local = $parent.GetNestedType('LocalUsage','NonPublic')
$local.GetField('ReadOnlyIndex').SetValue($null,$true)
$key = $parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('weekly-fixture'))
$hash = $key.Replace('+','-').Replace('/','_').TrimEnd('=')
$model = $fixture.included.model
$entry = [Activator]::CreateInstance($local.GetNestedType('Entry','NonPublic'))
$entry.At = $now.AddMinutes(-4)
$entry.Model = $model
$entry.Usage = [Activator]::CreateInstance($local.GetNestedType('Counts','NonPublic'))
$entry.Usage.Input = $fixture.included.inputTokens
$entry.Usage.Cached = $fixture.included.cachedInputTokens
$entry.Usage.Output = $fixture.included.outputTokens
$bucket = [Activator]::CreateInstance($local.GetNestedType('Bucket','NonPublic'))
$bucket.Add($entry,1,$false)
$payload = $bucket.Payload()

# Redirect only child startup. The packaged process reads its own isolated
# auth, ledger and history, then the normal host code commits its deferred writes.
$compute = $sync.GetField('Compute')
$compute.SetValue($null,([scriptblock]{
    param($r,$logs,$request,$previous)
    $psi = [Diagnostics.ProcessStartInfo]::new("$r\CodexNativeQuotaPatch.next.exe",'--usage-worker')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.WorkingDirectory = $r
    $psi.EnvironmentVariables['CODEX_HOME'] = "$r\home"
    $child = [Diagnostics.Process]::Start($psi)
    try {
        $request['ledger'] = $true
        $child.StandardInput.WriteLine($codec.Serialize($request))
        $child.StandardInput.WriteLine('-')
        $child.StandardInput.WriteLine('-')
        $child.StandardInput.Close()
        $read = $child.StandardOutput.ReadToEndAsync()
        if (!$child.WaitForExit(30000)) { $child.Kill(); throw 'Calibration timed out' }
        if ($child.ExitCode) { throw "Calibration worker exit $($child.ExitCode)" }
        $reply = $codec.DeserializeObject(($read.Result -split '\r?\n')[0])
        if (!$reply.complete -or !$reply.ledger) { throw 'Worker did not finish the isolated ledger scan' }
        return $reply
    } finally { $child.Dispose() }
} -as $compute.FieldType))

function Add-OfflinePeer {
    $cfg = $codec.DeserializeObject('{"enabled":true,"role":"admin","groupId":"fixture","memberId":"owner","nickname":"owner","shareSamples":true}')
    $sync.GetMethod('SaveConfig',$flags).Invoke($null,@($root,$hash,$cfg,$null))
    $snapshot = $codec.DeserializeObject('{"format":"codex-bar-sync","v":3,"memberId":"peer","nickname":"peer","bucketSeconds":300,"retentionDays":90,"partialDays":[],"phases":"0"}')
    $snapshot['accountHash'] = $hash
    $snapshot['models'] = @($model)
    $snapshot['buckets'] = ,@($now.AddMinutes(-7).ToUnixTimeSeconds(),0,1234,0,0,1,0,1,0)
    $snapshot['accountSamples'] = $recent::SharedSamples($root,$key,$now)
    $k = [byte[]](1..32)
    $wire = $sync.GetMethod('UploadBody',$flags).Invoke($null,@($snapshot,$now.ToUnixTimeSeconds(),$k,'fixture','peer',$null,$false))
    $peer = $sync.GetMethod('Decrypt',$flags).Invoke($null,@($wire.blob,$k,'fixture','peer',$hash))
    $sync.GetMethod('AttachPaid',$flags).Invoke($null,@($peer,$wire.blob,$wire.paidBlob,$k,'fixture','peer'))
    $peer['relayUpdatedAt'] = $now.ToString('o')
    $cache = $codec.DeserializeObject('{"groupId":"fixture","memberId":"owner","etag":"context"}')
    $cache['lastSyncAt'] = $now.ToString('o')
    $cache['peers'] = @($peer)
    $sync.GetMethod('SaveCache',$flags).Invoke($null,@("$root\sync-cache\$hash.json",$cache))
}

function Assert-CurrentPreview([string]$stage) {
    # The inferred cycle starts before the conflict. Its first confirmed
    # reading is later, so even a preview wholly in the first second is unsafe.
    $early = $sync::PreviewReference($root,$key,$source,$start.UtcTicks,$start.AddSeconds(1).UtcTicks)
    if ($early.basis -ne 'unverified') { throw "$name $stage priced the disputed opening interval" }
    $live = $sync::PreviewReference($root,$key,$source,$entry.At.UtcTicks,$now.UtcTicks)
    if ($live.basis -ne 'cycle' -or $live.selectedPlan -ne $plan -or $live.apiModels[$model] -ne 52.8) {
        throw "$name $stage lost the confirmed price"
    }
    if (($live.estimateMode -eq 'modeldial') -eq $team) { throw "$name $stage confused solo and owner policies" }
}

function Test-WeeklyContext([string]$series,[string]$mode) {
    $name = "$series-$mode"
    $root = "$workspace\$name"
    $env:CODEX_HOME = "$root\home"
    $team = $mode -eq 'sync'
    $plan = $mode
    if ($team) { $plan = 'pro200' }
    # Hold the input price constant across tiers to isolate the cycle decision.
    $source = $codec.DeserializeObject($codec.Serialize($fixture.reference))
    $source['selectedPlan'] = $plan
    if ($plan -ne 'plus') { $source['planName'] = 'pro' }
    $cal = "$root\account-calibration\$hash\$plan"
    $pin = "$cal\early-$id.json"
    if ($Reload) {
        $source.apiModels[$model] = 99
        if (!$sync::PreloadActivePreview($root,$key,$plan,$now,$null,$reset)) { throw "$name failed to reload the active pin" }
        Assert-CurrentPreview 'restarted preview'
        return
    }
    $null = [IO.Directory]::CreateDirectory("$root\home\sessions")
    $null = [IO.Directory]::CreateDirectory("$root\account-usage-history\$hash")
    Copy-Item -LiteralPath $binary -Destination $root
    [IO.File]::WriteAllText("$root\home\auth.json",'{"tokens":{"account_id":"weekly-fixture","access_token":"fixture"}}')
    if ($plan -ne 'plus') { $sync.GetMethod('SaveReferencePlan',$flags).Invoke($null,@($root,$key,$plan,$null)) }
    $file = "$root\account-usage-history\$hash\$($now.UtcDateTime.ToString('yyyy-MM-dd')).jsonl"
    foreach ($row in $fixture[$series]) {
        $at = $today.Add([TimeSpan]::Parse($row[0],[Globalization.CultureInfo]::InvariantCulture))
        $deadline = $today.AddDays(7).Add([TimeSpan]::Parse($row[2]))
        $line = @{at=$at.ToString('o'); used=$row[1]; reset=$deadline.ToUnixTimeSeconds(); segment='fixture'}
        if ($row.Length -eq 4) { $line.shortReset=$row[3]; $line.limitReached=$false }
        [IO.File]::AppendAllText($file,$codec.Serialize($line)+[char]10)
    }
    $rows = $recent.GetMethod('ReadFile',$flags).Invoke($null,@($file,$null))
    $classes = $recent.GetMethod('AnalyzeSamples',$flags).Invoke($null,@($rows,[DateTimeOffset]::FromUnixTimeSeconds(0)))
    $minimal = $series -eq 'minimal'
    $conflict = if ($minimal) { 1 } else { 9 }
    if ($rows.Count -ne @{minimal=4;day=25}[$series] -or $classes[$conflict].Status -ne 'Conflict' -or
        $classes[$conflict+1].Transition -ne 'EarlyReset' -or $classes[$conflict+1].ConfirmedReset -ne $reset) {
        throw "$name invalid long-context classification"
    }
    if ($team) { Add-OfflinePeer }
    $view = [Activator]::CreateInstance($sync.GetNestedType('PeerView'),@($root,$key))
    if (!$view.Complete -or $view.Error -or ($team -and (!$view.Samples.Length -or $view.Members.Length -ne 1))) {
        throw "$name invalid peer view"
    }
    $cycle = $recent::CurrentCycle($root,$key,$now,$null,$view.Samples)
    if ($cycle.kind -ne 'early' -or [DateTimeOffset]::Parse($cycle.startAt) -ne $start -or $cycle.resetAt -ne $reset) {
        throw "$name wrong current cycle"
    }
    if ($team) {
        # The encrypted v3 snapshot echoes these same samples at whole seconds,
        # including 10:32:29.857 with its normalized weekly deadline. A window
        # around just one reading cannot acquire a measured zero from that echo.
        $timeline = $view.History($root,$key,$today,$now)
        for ($i=$conflict+1; $i -lt $rows.Count-1; $i++) {
            $single = $timeline.Measure($rows[$i-1].At.AddTicks(1),$rows[$i+1].At.AddTicks(-1),$true)
            if ($null -ne $single.usedPercent -or $single.sampledStartAt -ne $single.sampledEndAt -or
                [DateTimeOffset]::Parse($single.sampledStartAt) -ne $rows[$i].At) {
                throw "$name extra measurement near reading $i from a normalized v3 copy"
            }
        }
    }
    $gaps = [Collections.Generic.List[long]]::new()
    $disputed = [Action[long]]{ param($at) $gaps.Add($at) }
    $history = $recent::Read($root,$key,$start,$now,$null,$null,$null,$null,$disputed)
    $cold = $sync::PreviewReference($root,$key,$source,$entry.At.UtcTicks,$now.UtcTicks)
    if ($cold.basis -ne 'unverified' -or $sync::PreloadActivePreview($root,$key,$plan,$now,$null,$reset)) {
        throw "$name invented a preview before calibration"
    }
    $committed = $sync.GetMethod('RunWorkerCalibration',$flags).Invoke($null,@($root,$key,$source,$now,$null))
    $database = Get-ChildItem -LiteralPath $root -Filter 'machine-usage.*.sqlite'
    if (!$database.Length) { throw "$name worker did not write its ledger" }
    if ($history.crossReset -or !$history.hasGaps -or $gaps.Count -ne 1 -or $gaps[0] -ne $rows[$conflict].At.UtcTicks -or
        $history.usedPercent -ne 2 -or [DateTimeOffset]::Parse($history.sampledStartAt) -ne $rows[$conflict+1].At -or !$committed) {
        throw "$name lost conflict at 10:10:24.781. Cycle crossReset=$($history.crossReset), gaps=$($gaps.Count), official=$($history.usedPercent), Worker committed=$committed"
    }
    $stored = $codec.DeserializeObject([IO.File]::ReadAllText($pin))
    $prices = $codec.DeserializeObject([IO.File]::ReadAllText("$cal\prices-$id.json"))
    if (($prices.estimateMode -eq 'modeldial') -eq $team -or
        ($prices.days[-1].estimateMode -eq 'modeldial') -eq $team) { throw "$name wrong committed daily policy" }
    $book = $codec.DeserializeObject([IO.File]::ReadAllText("$cal\rolling-v1.json"))
    Assert-CurrentPreview 'published preview'
    if ($book.CycleStart -ne $id -or $book.CycleReset -ne $reset) { throw "$name incorrect rolling cycle" }
    foreach ($sample in $book.Days + $book.Holdouts) {
        if ($sample.First -lt $rows[$conflict+1].At.UtcTicks -or $sample.Reset -ne $reset) {
            throw "$name calibration crossed the disputed interval"
        }
    }
    if ($stored.start -ne $id -or $stored.reset -ne $reset -or $stored.reference.selectedPlan -ne $plan -or
        $prices.days[0].from -ne $id -or $prices.days[0].apiModels[$model] -ne 52.8) { throw "$name missing current-cycle quote" }
    if ($team) {
        $offer = $codec.DeserializeObject([IO.File]::ReadAllText("$root\account-calibration\$hash\team-rates.json"))
        if ($offer.owner -ne 'owner' -or $offer.plan -ne $plan -or $codec.Serialize($offer.days) -cne $codec.Serialize($prices.days) -or
            $offer.priceWindows[0].from -ne $rows[$conflict+1].At.UtcTicks -or
            $codec.Serialize($offer.priceWindows) -cne $codec.Serialize($prices.priceWindows)) {
            throw "$name mismatched owner offer, expected $($rows[$conflict+1].At.UtcTicks), received $($codec.Serialize($offer.priceWindows))"
        }
    }

    $pages = [ordered]@{recent=$now.AddMinutes(-10); today=$today; cycle=$start; last24h=$now.AddHours(-24)}
    foreach ($page in $pages.Keys) {
        $from = $pages[$page]
        $billing = [Activator]::CreateInstance($local.GetNestedType('Billing'))
        $account = $sync::LoadBilling($root,$key,$view,$billing,$from,$now,$now)
        $expected = if ($page -ne 'recent') { 2 } elseif (!$minimal) { 1 }
        if ($account.historyError -or $account.clockChanged -or $account.crossReset -ne ($from -lt $start) -or
            $account.usedPercent -ne $expected -or ($null -eq $expected -and ($account.status -ne 'insufficient_history' -or
            [DateTimeOffset]::Parse($account.sampledStartAt) -ne $rows[-1].At -or $account.sampledStartAt -ne $account.sampledEndAt))) {
            throw "$name/$page incorrect official history $($codec.Serialize($account))"
        }
        $billing.Resolve($from,$now)
        if ($minimal -and $billing.Summary.state -ne 'included') { throw "$name/$page wrong billing status" }
        if (!$billing.Conflicts.Contains($rows[$conflict].At.UtcTicks)) {
            throw "$name/$page moved the conflicting reading into confirmed billing"
        }
        if ($minimal -and $team) {
            $rounded=[DateTimeOffset]::FromUnixTimeSeconds($rows[$conflict+1].At.ToUnixTimeSeconds())
            if ($billing.Conflicts.Contains($rounded.UtcTicks) -or $billing.WeeklyOnly.Contains($rounded.UtcTicks)) {
                throw "$name/$page used a whole-second copy as an independent billing observation"
            }
        }
        $billing.GetType().GetField('PlanEvents','Instance,NonPublic').GetValue($billing).Add($entry)
        $billing.FirstIncluded = $entry.At.UtcTicks
        $billing.Summary['included'] = $payload.models
        $billing.Summary['credits'] = $billing.Summary['unknown'] = @()
        $selected = $null
        if ($page -eq 'cycle') { $selected = $cycle }
        $reference = $sync::IntervalReference($root,"$root\home",$key,$source,$view,$from,$now,$now,$selected,$billing,$account.crossReset)
        $billing.ApplyPlanWindows()
        $slices = $billing.Summary.planSlices
        if ($slices.Length -ne 1 -or $slices[0].models[0].totalTokens -ne 997000 -or $slices[0].plan -ne $plan -or
            $slices[0].reference.apiModels[$model] -ne 52.8 -or $billing.Summary.unpricedTokens -or
            $billing.PlanWindow($rows[$conflict].At.UtcTicks,1) -ge 0) { throw "$name/$page missing or overextended price" }
        $results.Add(@{name="$name/$page";billing=$billing.Summary;reference=$reference})
        if ($team) {
            $group = $sync.GetMethod('BuildGroupPayload',$flags).Invoke($null,@($view.ConfigData,$view.CacheData,$payload,$from,$now,$null,$null,$billing))
            $remote = $group.members[1].billing.planSlices
            if ($remote.Length -ne 1 -or $remote[0].models[0].totalTokens -ne 1234 -or
                $remote[0].reference.apiModels[$model] -ne 52.8 -or $group.combined.models[0].totalTokens -ne 998234) {
                throw "$name/$page missing v3 peer price or wrong combined tokens"
            }
        }
    }
    Assert-CurrentPreview 'preview after reading all four pages'
}

$results = [Collections.Generic.List[object]]::new()
$originalHome = $env:CODEX_HOME
$originalTmp = $env:TMP
$originalTemp = $env:TEMP
if ($Reload) {
    $workspace = $Reload
} else {
    # Budget for the longest atomic price write, including WriteText's GUID.
    # PS 5.1 and the packaged worker can have different long-path support.
    $leaf = 'wc-' + [IO.Path]::GetRandomFileName()
    $priceFile = "\minimal-pro200\account-calibration\$hash\pro200\prices-$id.json.$('0'*32).tmp"
    $maxParent = 259 - $priceFile.Length - $leaf.Length - 1
    $parents = if ($WorkRoot) {
        (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
    } else {
        [IO.Path]::GetTempPath()
        $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
        if ($localAppData) { [IO.Path]::Combine($localAppData,'Temp') }
    }
    $scratchParent = $null
    foreach ($dir in $parents) {
        if ($dir.TrimEnd('\').Length -le $maxParent -and [IO.Directory]::Exists($dir)) {
            $scratchParent = $dir
            break
        }
    }
    if (!$scratchParent) { throw "Use -WorkRoot with an existing writable folder of at most $maxParent characters for the weekly replay." }
    $workspace = [IO.Path]::Combine($scratchParent,$leaf)
    $null = New-Item -ItemType Directory -Path $workspace
}
try {
    $env:TMP = $env:TEMP = $workspace
    if (!$Reload) { Write-Host "Weekly replay longest price path: $($workspace.Length + $priceFile.Length) chars" }
    foreach ($series in 'minimal','day') {
        foreach ($mode in 'plus','pro100','pro200','pro500','sync') { Test-WeeklyContext $series $mode }
    }
    if ($Reload) { Write-Host 'PASS isolated process restarted and restored all 10 locked previews'; return }
    [IO.File]::WriteAllText("$workspace\pages.json",$codec.Serialize($results))
    & node "$PSScriptRoot\lib\WeeklyContextPricing.cjs" "$Assets\native_patch.js" "$workspace\pages.json"
    if ($LASTEXITCODE) { throw 'Packaged pricing contract failed' }
    & $desktop -NoProfile -File $PSCommandPath -Assets $Assets -Reload $workspace
    if ($LASTEXITCODE) { throw 'Restarted preview failed' }
    Write-Host 'PASS 4 and 25 samples, four intervals, Plus, all Pro tiers, v3 owner and peer, isolated calibration Workers'
} finally {
    $env:CODEX_HOME = $originalHome
    $env:TMP = $originalTmp
    $env:TEMP = $originalTemp
    if (!$Reload) {
        $owned = (Resolve-Path -LiteralPath $workspace).ProviderPath
        if ($owned -ne $workspace -or [IO.Path]::GetDirectoryName($owned).TrimEnd('\') -ne $scratchParent.TrimEnd('\') -or
            [IO.Path]::GetFileName($owned) -ne $leaf) { throw 'Unexpected weekly replay directory during cleanup' }
        Remove-Item -LiteralPath $owned -Recurse -Force
    }
}
