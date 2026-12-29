# Standalone Plus, synthetic R2 reproduction. Exercise the gap consumer using
# the shipped ledger codec, actual child processes and normal host commits.
param(
    [string]$Assets = "$PSScriptRoot\..\skills\codex-usage-card\assets\native-patch",
    [string]$WorkRoot
)
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    $extra = @()
    if ($WorkRoot) { $extra = @('-WorkRoot', $WorkRoot) }
    & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File $PSCommandPath -Assets $Assets @extra
    if ($LASTEXITCODE) { throw 'Standalone Plus recovery failed' }
    return
}

Add-Type -AssemblyName System.Web.Extensions
$codec = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$fixture = $codec.DeserializeObject([IO.File]::ReadAllText("$PSScriptRoot\fixtures\rule24-plus.json"))
$now = [DateTimeOffset]::Parse($fixture.now)
$model = $fixture.model
$source = $codec.DeserializeObject('{"planName":"plus","selectedPlan":"plus","referenceKind":"current","status":"ok","apiModels":{}}')
$source.apiModels[$model] = $fixture.dial
$binary = (Resolve-Path -LiteralPath "$Assets\CodexNativeQuotaPatch.next.exe").ProviderPath
$parent = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($binary)).GetType('CodexNativeQuotaPatch')
$local = $parent.GetNestedType('LocalUsage','NonPublic')
$sync = $parent.GetNestedType('UsageSync','NonPublic')
$flags = [Reflection.BindingFlags]'Static,NonPublic'
$key = $parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('gap-fixture'))
$hash = $key.Replace('+','-').Replace('/','_').TrimEnd('=')
$ledgerDb = $local.GetNestedType('LedgerDb','NonPublic')
$encode = $local.GetMethod('LedgerBytes',$flags)
$local.GetField('ReadOnlyIndex').SetValue($null,$true)

function Invoke-OfflineWorker($request) {
    $psi = [Diagnostics.ProcessStartInfo]::new("$root\CodexNativeQuotaPatch.next.exe",'--usage-worker')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $psi.RedirectStandardOutput = $true
    $psi.WorkingDirectory = $root
    $child = [Diagnostics.Process]::Start($psi)
    try {
        $request['ledger'] = $true
        $child.StandardInput.WriteLine($codec.Serialize($request))
        $child.StandardInput.WriteLine('-')
        $child.StandardInput.WriteLine('-')
        $child.StandardInput.Close()
        $read = $child.StandardOutput.ReadToEndAsync()
        if (!$child.WaitForExit(30000)) { $child.Kill(); throw 'Worker timeout' }
        if ($child.ExitCode) { throw "Worker exit $($child.ExitCode)" }
        $reply = $codec.DeserializeObject(($read.Result -split '\r?\n')[0])
        if (!$reply.complete -or !$reply.ledger) { throw 'Isolated ledger scan did not finish' }
        return $reply
    } finally { $child.Dispose() }
}

# Redirect only startup to the helper copy in this case's temporary directory.
$compute = $sync.GetField('Compute')
$compute.SetValue($null,([scriptblock]{
    param($dir,$logs,$request,$previous)
    if ($dir -ne $root -or $logs -ne $env:CODEX_HOME) { throw 'Worker left fixture scope' }
    Invoke-OfflineWorker $request
} -as $compute.FieldType))

function Initialize-PlusFixture {
    $env:CODEX_HOME = "$root\home"
    $null = [IO.Directory]::CreateDirectory("$root\home\sessions")
    $null = [IO.Directory]::CreateDirectory("$root\account-usage-history\$hash")
    [IO.File]::Copy($binary,"$root\CodexNativeQuotaPatch.next.exe")
    [IO.File]::WriteAllText("$root\home\auth.json",'{"tokens":{"account_id":"gap-fixture","access_token":"fixture"}}')
    foreach ($row in $fixture.officialSamples) {
        $date = $row.at.Substring(0,10)
        [IO.File]::AppendAllText("$root\account-usage-history\$hash\$date.jsonl",$codec.Serialize($row)+[char]10)
    }
    $null = Invoke-OfflineWorker @{kind='scan';key=$key;at=$now.UtcTicks}
    $path = (Get-ChildItem -LiteralPath $root -Filter 'machine-usage.*.v1.sqlite').FullName
    $db = [Activator]::CreateInstance($ledgerDb,@($path,$false))
    try {
        $put = $db.Prepare("INSERT INTO events (k,family,at,origin,owner,reason,input,cached,output,model,tier,payload) VALUES (?,'events',?,1,?,'cycle',?,0,0,?,0,?)")
        try {
            foreach ($row in $fixture.ledgerEvents) {
                $e = [Activator]::CreateInstance($local.GetNestedType('Entry','NonPublic'))
                $e.Key = $row.event
                $e.At = [DateTimeOffset]::Parse($row.at)
                $e.ObservedAt = $e.At.UtcTicks
                $e.Origin = 1
                $e.Model = $model
                $e.Reset = $row.reset
                $e.HasBaseline = $true
                $e.Usage = [Activator]::CreateInstance($local.GetNestedType('Counts','NonPublic'))
                $e.Usage.Input = $row.count
                $raw = $encode.Invoke($null,@($null,$e,$null,$false))
                $put.Run([object[]]@($e.Key,$e.At.UtcTicks,$key,$e.Usage.Input,$model,$raw))
            }
        } finally { $put.Dispose() }
        $db.Exec('UPDATE meta SET rev=rev+1')
    } finally { $db.Dispose() }
    return $path
}

function Set-PlusGap([string]$family,[int]$daysBack,[switch]$Bounded) {
    $issue = [Activator]::CreateInstance($local.GetNestedType('Issue','NonPublic'))
    $issue.Code = 'BASELINE_MISSING'
    $issue.Key = $family
    $issue.At = [DateTimeOffset]::Parse($fixture.gapAt).AddDays(-$daysBack)
    $issue.Day = $issue.At.UtcDateTime.Date
    $issue.Before = $issue.NeedsBaseline = $true
    $sql = 'INSERT INTO gaps (family,at,untilAt,scope,payload) VALUES (?,0,?,NULL,?)'
    if ($Bounded) {
        $issue.Since = $issue.At.AddHours(-1)
        $sql = 'UPDATE gaps SET at=?,payload=? WHERE family=?'
    }
    $raw = $encode.Invoke($null,@($null,$null,$issue,$false))
    $db = [Activator]::CreateInstance($ledgerDb,@($database,$false))
    try {
        $st = $db.Prepare($sql)
        try {
            if ($Bounded) { $st.Run([object[]]@($issue.Since.UtcTicks,$raw,$family)) }
            else { $st.Run([object[]]@($family,$issue.At.UtcTicks,$raw)) }
        } finally { $st.Dispose() }
        $db.Exec('UPDATE meta SET rev=rev+1')
    } finally { $db.Dispose() }
}

function Test-AccountCoverage([string]$case,[int]$count) {
    # Two 10pp steps, then one unrelated, correctly priced 4pp step.
    $fixture = $codec.DeserializeObject($codec.Serialize($fixture))
    $fixture.officialSamples = @($fixture.officialSamples[-4..-1])
    $fixture.ledgerEvents = @($fixture.ledgerEvents[-1])
    $fixture.officialSamples[1].used = 10
    $fixture.officialSamples[2].used = 20
    $fixture.officialSamples[3].used = 24
    if ($case -eq 'extra') {
        # The 02:59 charge is visible locally while the official meter is
        # still flat. It accounts for the next 4pp increase at 03:00.
        $lag=$codec.DeserializeObject($codec.Serialize($fixture.officialSamples[2]))
        $lag.at=$now.UtcDateTime.Date.AddHours(2).AddMinutes(59.5).ToString('o')
        $fixture.officialSamples=@($fixture.officialSamples[0..2]) + @($lag,$fixture.officialSamples[3])
    }
    foreach ($minute in 52,50) {
        $opening=$codec.DeserializeObject($codec.Serialize($fixture.officialSamples[0]))
        $opening.at=$now.UtcDateTime.Date.AddHours(2).AddMinutes($minute).ToString('o')
        $fixture.officialSamples=@($opening)+$fixture.officialSamples
    }
    if ($count) {
        foreach ($minute in 55,57) {
            $fixture.ledgerEvents += @{ event="test-$minute"; count=$count; reset=$fixture.officialSamples[0].reset
                at=$now.UtcDateTime.Date.AddHours(2).AddMinutes($minute).ToString('o') }
        }
    }
    $root = "$workspace\$case"
    $cal = "$root\account-calibration\$hash\plus"
    $null = Initialize-PlusFixture
    $run = $sync.GetMethod('RunWorkerCalibration',$flags)
    if (!$run.Invoke($null,@($root,$key,$source,$now.AddMinutes(-9),$null))) { throw "$case no prior forecast" }
    foreach ($pass in 1,2) {
        if (!$run.Invoke($null,@($root,$key,$source,$now,$null))) {
            throw "$case did not commit"
        }
        $book = $codec.DeserializeObject([IO.File]::ReadAllText("$cal\rolling-v1.json"))
        $price = $codec.DeserializeObject([IO.File]::ReadAllText("$cal\prices-$($book.CycleStart).json")).days[-1]
        $preview = $sync::PreviewReference($root,$key,$source,$now.AddMinutes(-3).UtcTicks,$now.UtcTicks)
        foreach ($quote in $price,$preview) {
            if (($quote.suspect -contains $model) -ne ($case -eq 'over') -or $quote.apiModels[$model] -ne $fixture.dial) {
                throw "$case incorrectly blocked or replaced the locked website price"
            }
        }
        if ($case -ne 'over' -and ($book.Days.Count -ne 1 -or $book.Days[0].Points -ne 4 -or
            $book.Holdouts.Count -ne 1 -or $book.Holdouts[0].Points -ne 4 -or !$book.Rejections['unattributed'] -or
            @($book.TokenExperiment.Runs | Where-Object { $_.Points -gt 4 }).Count)) {
            throw "$case trained on unexplained account movement or lost the clean part"
        }
    }
    if ($case -eq 'extra') {
        # The same two steps would appear ordinary under a different week's price.
        $later=$now.AddDays(7)
        $next=$codec.DeserializeObject($codec.Serialize($source))
        $next.apiModels[$model]=20
        $history="$root\account-usage-history\$hash\$($later.UtcDateTime.ToString('yyyy-MM-dd')).jsonl"
        foreach ($t in $later.AddMinutes(-4),$later.AddMinutes(-2),$later) {
            $row=@{ at=$t.UtcDateTime.ToString('o'); used=0; reset=$fixture.officialSamples[0].reset+604800
                    shortReset=-$t.AddHours(3).ToUnixTimeSeconds(); segment='fixture'; limitReached=$false }
            [IO.File]::AppendAllText($history,$codec.Serialize($row)+[char]10)
        }
        if (!$run.Invoke($null,@($root,$key,$next,$later,$null))) { throw 'No next week price' }
        $closed=$codec.DeserializeObject([IO.File]::ReadAllText("$cal\rolling-v1.json"))
        if ($closed.CycleReset -le $book.CycleReset -or $closed.Days.Count -ne 1 -or $closed.Days[0].Points -ne 4 -or
            $closed.Holdouts.Count -ne 1 -or $closed.Holdouts[0].Points -ne 4 -or !$closed.ClosedRejections['unattributed']) {
            throw 'Closed scan changed which account movements qualify'
        }
        $archive=Get-ChildItem -LiteralPath $cal | Where-Object {
            $_.Name -match '^(early|weekly|in_cycle)-' -and
                $codec.DeserializeObject([IO.File]::ReadAllText($_.FullName)).reset -eq $book.CycleReset
        } | Select-Object -First 1
        [IO.File]::WriteAllText($archive.FullName,'{bad')
        if (!$run.Invoke($null,@($root,$key,$next,$later.AddSeconds(2),$null))) {
            throw 'A damaged historical reference blocked the active quote'
        }
        $preview=$sync::PreviewReference($root,$key,$next,$later.AddMinutes(-1).UtcTicks,$later.UtcTicks)
        if ($preview.apiModels[$model] -ne 20 -or $preview.estimateMode -ne 'modeldial') { throw 'Lost active price' }
        Write-Host 'PASS same training and holdout boundaries after rollover, corrupt archive isolated'
    }
    Write-Host "PASS $case repeated Worker and preview"
}

function Test-PlusQuote([string]$stage,[bool]$ready) {
    $committed = $sync.GetMethod('RunWorkerCalibration',$flags).Invoke($null,@($root,$key,$source,$now,$null))
    if (!$committed) { throw "$stage did not commit calibration" }
    $book = $codec.DeserializeObject([IO.File]::ReadAllText("$cal\rolling-v1.json"))
    $prices = $codec.DeserializeObject([IO.File]::ReadAllText("$cal\prices-$($book.CycleStart).json"))
    $preview = $sync::PreviewReference($root,$key,$source,$now.AddMinutes(-3).UtcTicks,$now.UtcTicks)
    $f = @($book.Forecasts | Where-Object { $_.Model -eq $model -and $_.Reset -eq $book.CycleReset })
    # Only the more recent two days of the four-day history contribute to this fit.
    if ($ready) { $active, $fitDays, $points, $expected = 4, 2, 8, $fixture.rolling }
    else { $active, $fitDays, $points, $expected = 0, 0, 0, $fixture.dial }
    if ($book.Days.Count -ne $active -or $book.SuspendedDays.Count -ne (4-$active) -or
        $f.Count -ne 1 -or $f[0].Days -ne $fitDays -or $f[0].Points -ne $points) {
        throw "$stage got $($book.Days.Count) active / $($book.SuspendedDays.Count) paused / $($f.Count) forecasts"
    }
    foreach ($row in $book.Days) {
        if ($row.PauseReason) { throw "$stage retained an obsolete pause reason" }
        if (!$row.Proof.OfficialHash -or $row.Proof.MemberHashes.Count -ne 1) { throw "$stage missing standalone evidence" }
    }
    foreach ($row in $book.SuspendedDays) {
        if ($row.PauseReason -ne 'hard-gap') { throw "$stage did not identify the blocking gap" }
        if ($row.Proof) { throw "$stage invented a proof while the historical interval was blocked" }
    }
    foreach ($row in $originalDays) {
        $same = @($book.Days + $book.SuspendedDays | Where-Object {
            $_.First -eq $row.First -and $_.Last -eq $row.Last -and $_.Model -eq $row.Model -and
            $_.Points -eq $row.Points -and $_.Cost -eq $row.Cost
        })
        if ($same.Count -ne 1) { throw "$stage changed or duplicated historical usage" }
    }
    foreach ($quote in $preview,$prices.days[-1]) {
        if ($quote.basis -ne 'cycle' -or $quote.estimateMode -ne 'modeldial' -or
            [math]::Abs($quote.apiModels[$model]-$fixture.dial) -gt 1e-9) { throw "$stage solo preview or price used the background forecast" }
    }
    if ([math]::Abs($f[0].Weekly-$expected) -gt 1e-9) { throw "$stage wrong weekly forecast" }
    Write-Host "PASS $stage ($active active days, forecast $expected, displayed $($fixture.dial))"
    return $book
}

$leaf = 'r24-' + [IO.Path]::GetRandomFileName()
$max = 259 - "$leaf\replay\account-calibration\$hash\plus\prices-0000000000.json.$('0'*32).tmp".Length - 1
$max = [math]::Min(97,$max)
$roots = if ($WorkRoot) { (Resolve-Path -LiteralPath $WorkRoot).ProviderPath } else {
    [IO.Path]::GetTempPath()
    [IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'),'Temp')
}
$scratch = $roots | Where-Object { $_.TrimEnd('\').Length -le $max -and [IO.Directory]::Exists($_) } | Select-Object -First 1
if (!$scratch) { throw "Use -WorkRoot with an existing folder of at most $max characters" }
$workspace = [IO.Path]::Combine($scratch,$leaf)
$null = New-Item -ItemType Directory -Path $workspace
$oldHome = $env:CODEX_HOME
$oldTmp = $env:TMP
$oldTemp = $env:TEMP
try {
    $env:TMP = $env:TEMP = $workspace
    Test-AccountCoverage 'extra' 1000000
    Test-AccountCoverage 'empty' 0
    Test-AccountCoverage 'over' 5000000
    $root = "$workspace\clean"
    $cal = "$root\account-calibration\$hash\plus"
    $null = Initialize-PlusFixture
    $originalDays = @()
    $seed = Test-PlusQuote 'clean' $true
    # The very same pinned cycle may subsequently be used by an owner or a
    # temporarily paused member. Neither is a newly independent account.
    $save = $sync.GetMethod('SaveConfig',$flags)
    $cfg = $codec.DeserializeObject('{"enabled":true,"role":"admin","groupId":"synthetic","memberId":"me","shareSamples":true}')
    foreach ($role in 'admin','member','paused') {
        if ($role -eq 'paused') { $cfg.enabled=$false } else { $cfg.role=$role }
        $save.Invoke($null,@($root,$hash,$cfg,$null))
        if (!$sync.GetMethod('RunWorkerCalibration',$flags).Invoke($null,@($root,$key,$source,$now,$null))) { throw "$role worker" }
        $live=$sync::PreviewReference($root,$key,$source,$now.AddMinutes(-3).UtcTicks,$now.UtcTicks)
        if ($live.estimateMode -eq 'modeldial' -or $live.standalone) { throw "Unexpected solo mode for $role" }
        if ($role -eq 'paused') {
            $prices=$codec.DeserializeObject([IO.File]::ReadAllText("$cal\prices-$($seed.CycleStart).json"))
            if ($prices.estimateMode -eq 'modeldial' -or $null -ne $prices.owner -or $null -ne $prices.group) {
                throw 'Paused group wrote an incorrectly scoped local price'
            }
        }
    }
    $save.Invoke($null,@($root,$hash,$null,$null))
    # A pre-upgrade pin has no solo selection. Keep its rolling display.
    $oldPin=Get-ChildItem -LiteralPath $cal | Where-Object { $_.Name -match '^(early|weekly|in_cycle)-' } | Select-Object -First 1
    $pin=$codec.DeserializeObject([IO.File]::ReadAllText($oldPin.FullName))
    $null=$pin.reference.Remove('standalone')
    [IO.File]::WriteAllText($oldPin.FullName,$codec.Serialize($pin))
    if (!$sync.GetMethod('RunWorkerCalibration',$flags).Invoke($null,@($root,$key,$source,$now,$null))) { throw 'Old pin reload failed' }
    $live=$sync::PreviewReference($root,$key,$source,$now.AddMinutes(-3).UtcTicks,$now.UtcTicks)
    if ($live.basis -ne 'account' -or [math]::Abs($live.apiModels[$model]-$fixture.rolling) -gt 1e-9) { throw 'Repriced old solo pin' }
    Write-Host 'PASS membership changes, paused group, pre-upgrade rolling price'

    # Independent upgrade with the old rows but no same-cycle forecasts or proofs.
    $root = "$workspace\replay"
    $cal = "$root\account-calibration\$hash\plus"
    $database = Initialize-PlusFixture
    $null = [IO.Directory]::CreateDirectory($cal)
    $seed.Forecasts = @()
    $originalDays = $seed.Days
    foreach ($row in $originalDays) { $row.Proof = $null }
    $bookPath = "$cal\rolling-v1.json"
    [IO.File]::WriteAllText($bookPath,$codec.Serialize($seed))
    Set-PlusGap 'later' 0
    $null = Test-PlusQuote 'one unbounded gap' $false
    Set-PlusGap 'earlier' 2
    $null = Test-PlusQuote 'two unbounded gaps' $false
    Set-PlusGap 'later' 0 -Bounded
    $null = Test-PlusQuote 'only later gap bounded' $false
    Set-PlusGap 'earlier' 2 -Bounded
    $null = Test-PlusQuote 'both gaps bounded' $true
    $before = [IO.File]::ReadAllText($bookPath)
    $restored = Test-PlusQuote 'new worker after recovery' $true
    if ([IO.File]::ReadAllText($bookPath) -cne $before) { throw 'Repeat changed recovered evidence' }
    # A fresh assembly cannot reuse the publishing host's in-memory preview.
    $fresh = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($binary)).GetType('CodexNativeQuotaPatch').GetNestedType('UsageSync','NonPublic')
    $source.apiModels[$model] = 99
    if (!$fresh::PreloadActivePreview($root,$key,'plus',$now,$null,$restored.CycleReset)) { throw 'No recovered preview on disk' }
    $cold = $fresh::PreviewReference($root,$key,$source,$now.AddMinutes(-3).UtcTicks,$now.UtcTicks)
    if ($cold.basis -ne 'cycle' -or $cold.estimateMode -ne 'modeldial' -or [math]::Abs($cold.apiModels[$model]-$fixture.dial) -gt 1e-9) {
        throw 'Restart lost recovered estimate'
    }
    $db = [Activator]::CreateInstance($ledgerDb,@($database,$true))
    try {
        $check = $db.Prepare('SELECT count(*),sum(input),(SELECT count(*) FROM gaps WHERE at>0 AND at<untilAt) FROM events')
        try {
            if (!$check.Step() -or $check.Int(0) -ne 9 -or $check.Int(1) -ne 4837000 -or $check.Int(2) -ne 2) {
                throw 'Recovery changed usage or discarded the two bounded gaps'
            }
        } finally { $check.Dispose() }
    } finally { $db.Dispose() }
    Write-Host 'PASS cold preview, nine ledger events and both bounded gaps preserved'

    # Run the distributable tool against a standalone backup. The test writes
    # an explicit copy, never the worker's active database or the profile.
    $snap = "$workspace\snap"
    $null = [IO.Directory]::CreateDirectory($snap)
    Copy-Item -LiteralPath "$root\account-usage-history","$root\account-calibration" -Destination $snap -Recurse
    $backup = Join-Path $snap (Split-Path $database -Leaf)
    & python -c 'import sqlite3,sys; a,b=map(sqlite3.connect,sys.argv[1:]); a.backup(b); a.close(); b.close()' $database $backup
    if ($LASTEXITCODE) { throw 'Snapshot backup failed' }
    $beforeHash = (Get-FileHash -LiteralPath $backup).Hash
    $plans = @{}
    $api = @{}
    foreach ($tier in 'plus','100','200','500') {
        $plans[$tier] = @{$model=268020304.57;'gpt-6.3-astra'=123456}
        $api[$tier] = @{$model=$fixture.dial;'gpt-6.3-astra'=100}
    }
    $state = @{plans=$plans;apiPlans=$api;lastSuccessAt=$now.AddDays(-1).ToString('o')}
    [IO.File]::WriteAllText("$snap\modeldial-state.json",$codec.Serialize($state))
    $probe = "$PSScriptRoot\..\scripts\diagnostics\diagnose_plus.py"
    # Preserve the fixture instant while satisfying the offline probe's local-offset check on UTC runners.
    $probeTime = $now.ToLocalTime().ToString('o')
    $text = (& python $probe --snapshot $snap --assets $Assets --at $probeTime --work-root $scratch) -join [Environment]::NewLine
    if ($LASTEXITCODE -or $text.Contains($key) -or $text.Contains($hash) -or $text.Contains('gap-fixture')) {
        throw 'The offline report failed or disclosed a synthetic account identifier'
    }
    $report = $codec.DeserializeObject($text)
    if ($report.after.rules -ne 24 -or !$report.sameLoginEvidence -or $report.added -or $report.removed -or $report.changed -or
        $report.usage.day.basis -ne 'modeldial' -or $report.usage.day.tokens.plan -ne 997000 -or
        $report.usage.measuredIntervals.Length -ne 1 -or $report.usage.measuredIntervals[0].tokens.plan -ne 997000 -or
        [math]::Abs($report.usage.day.estimatePct[0]-(1.994 / $fixture.dial * 100)) -gt 1e-9 -or
        (Get-FileHash -LiteralPath $backup).Hash -ne $beforeHash) {
        throw 'Snapshot integrity, attribution, matched interval or candidate JS amount changed'
    }
    Write-Host 'PASS offline Plus report, input unchanged, aligned interval and packaged pricing'
} finally {
    $env:CODEX_HOME = $oldHome
    $env:TMP = $oldTmp
    $env:TEMP = $oldTemp
    $owned = (Resolve-Path -LiteralPath $workspace).ProviderPath
    if ($owned -ne $workspace -or [IO.Path]::GetDirectoryName($owned).TrimEnd('\') -ne $scratch.TrimEnd('\') -or
        [IO.Path]::GetFileName($owned) -ne $leaf) { throw 'Unexpected recovery fixture path' }
    Remove-Item -LiteralPath $owned -Recurse -Force
}
