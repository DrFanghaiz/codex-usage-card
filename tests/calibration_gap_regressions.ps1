# Run with Windows PowerShell against the packaged Helper. Synthetic cache only.
param([string]$Helper = (Join-Path $PSScriptRoot '../skills/codex-usage-card/assets/native-patch/CodexNativeQuotaPatch.next.exe'))
$ErrorActionPreference = 'Stop'
$type = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Resolve-Path $Helper).Path)).GetType('CodexNativeQuotaPatch+UsageSync', $true)
$fromCache = $type.GetMethod('CalibrationGaps', [Reflection.BindingFlags]'Static,NonPublic')
$missing = $type.GetMethod('MissingUsage', [Reflection.BindingFlags]'Static,NonPublic')
$cache = [Collections.Generic.Dictionary[string,object]]::new()
$at = [DateTimeOffset]::Parse('2026-12-15T15:55:00Z')
$cache['heldDays'] = [object[]]@('2026-12-15')
$cache['heldSlots'] = [object[]]@($at.ToUnixTimeSeconds())
$argsForCache = [object[]]::new(1)
$argsForCache[0] = $cache
$gaps = $fromCache.Invoke($null, $argsForCache)
function Test-CalibratedInterval([int]$Start, [int]$End, [bool]$Blocked) {
    $query = [object[]]::new(3)
    $query[0] = $gaps
    $query[1] = $at.AddSeconds($Start).UtcTicks
    $query[2] = $at.AddSeconds($End).UtcTicks
    if ($missing.Invoke($null, $query) -ne $Blocked) { throw "Wrong coverage for ($Start,$End]" }
}
Test-CalibratedInterval -600 -1 $false
Test-CalibratedInterval -600 0 $true
Test-CalibratedInterval 299 301 $true
Test-CalibratedInterval 300 600 $false
# A peer's day-level gap on the same UTC date still blocks the entire day.
[void]$gaps.Add('2026-12-15')
Test-CalibratedInterval 300 600 $true
[void]$cache.Remove('heldSlots')
$gaps = $fromCache.Invoke($null, $argsForCache)
Test-CalibratedInterval -600 -1 $true
Test-CalibratedInterval 30000 30500 $false
Write-Output 'Calibration coverage: 7 checks passed.'
