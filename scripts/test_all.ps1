[CmdletBinding()]
param(
  [switch]$Quick,
  [switch]$SkipPlaywright,
  [switch]$SkipHelperBuild,
  [switch]$SkipWindowsRegressions,
  [switch]$CiWindowsOnly,
  [string]$RollbackHelper,
  [string[]]$Only
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot

function Resolve-PlaywrightNodePath {
  if ($env:NODE_PATH) { return $env:NODE_PATH }
  foreach ($pkg in @('playwright-core', 'playwright')) {
    if (Test-Path -LiteralPath (Join-Path $projectRoot ("node_modules\" + $pkg)) -PathType Container) { return $null }
  }
  try {
    $commonGit = (git -C $projectRoot rev-parse --path-format=absolute --git-common-dir 2>$null | Select-Object -First 1)
    if ($commonGit) {
      $mainRoot = Split-Path -Parent $commonGit.Trim()
      $candidate = Join-Path $mainRoot 'node_modules'
      foreach ($pkg in @('playwright-core', 'playwright')) {
        if (Test-Path -LiteralPath (Join-Path $candidate $pkg) -PathType Container) {
          return $candidate
        }
      }
    }
  } catch {}
  return $null
}

$results = New-Object System.Collections.Generic.List[object]
$matchedPatterns = @{}

function Invoke-Suite {
  param(
    [string]$Name,
    [scriptblock]$Action
  )
  if ($Only -and $Only.Count -gt 0) {
    $matched = $false
    foreach ($pattern in $Only) {
      if ($Name -like "*$pattern*") {
        $matched = $true
        $matchedPatterns[$pattern] = $true
      }
    }
    if (-not $matched) { return }
  }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  Write-Host ("==> {0}" -f $Name) -ForegroundColor Cyan
  $ok = $true
  $errText = $null
  try {
    & $Action
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
      $ok = $false
      $errText = "Exit code $LASTEXITCODE"
    }
  } catch {
    $ok = $false
    $errText = $_.Exception.Message
  }
  $sw.Stop()
  $status = if ($ok) { 'PASS' } else { 'FAIL' }
  $color = if ($ok) { 'Green' } else { 'Red' }
  Write-Host ("    [{0}] {1} ({2:N1}s){3}" -f $status, $Name, $sw.Elapsed.TotalSeconds, $(if ($errText) { " - $errText" } else { "" })) -ForegroundColor $color
  $results.Add([PSCustomObject]@{
    Suite    = $Name
    Status   = $status
    Seconds  = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    Error    = $errText
  })
}

$windowsRegressions = @(
  'api_mode_regressions.ps1',
  'cdp_port_discovery_regressions.ps1',
  'developer_task_regressions.ps1',
  'installer_regressions.ps1',
  'launcher_regressions.ps1',
  'ledger_rollback_regressions.ps1',
  'ledger_sqlite_regressions.ps1',
  'local_usage_regressions.ps1',
  'machine_ledger_regressions.ps1',
  'modeldial_reference_regressions.ps1',
  'native_helper_regressions.ps1',
  'network_configuration_regressions.ps1',
  'network_helper_regressions.ps1',
  'official_shortcut_regressions.ps1',
  'recent_usage_regressions.ps1',
  'reference_plan_regressions.ps1',
  'release_package_regressions.ps1',
  'release_update_regressions.ps1',
  'self_update_regressions.ps1',
  'update_manifest_and_diagnostics_regressions.ps1',
  'shortcut_monitor_regressions.ps1',
  'startup_window_regressions.ps1',
  'calibration_gap_regressions.ps1',
  'calibration_concurrency_regressions.ps1',
  'cycle_recovery_regressions.ps1',
  'weekly_cycle_context_regressions.ps1',
  'weekly_cycle_path_regressions.ps1',
  'rule24_calibration_regressions.ps1',
  'usage_sync_regressions.ps1',
  'usage_worker_regressions.ps1',
  'billing_phase_refresh_regressions.ps1'
)

$previousNodePath = $env:NODE_PATH
$resolvedNodePath = Resolve-PlaywrightNodePath
if ($resolvedNodePath) { $env:NODE_PATH = $resolvedNodePath }

Push-Location -LiteralPath $projectRoot
try {
  if (-not $CiWindowsOnly) {
    Invoke-Suite 'build:check' {
      $global:LASTEXITCODE = 0
      & npm run build:check
    }
    Invoke-Suite 'test:mirrors' {
      $global:LASTEXITCODE = 0
      & npm run test:mirrors
    }
    Invoke-Suite 'test:release-pins' {
      $global:LASTEXITCODE = 0
      & npm run test:release-pins
    }
    Invoke-Suite 'test:doc-links' {
      $global:LASTEXITCODE = 0
      & npm run test:doc-links
    }
    Invoke-Suite 'test:sync-relay' {
      $global:LASTEXITCODE = 0
      & npm run test:sync-relay
    }
    if (Get-Command python -ErrorAction SilentlyContinue) {
      Invoke-Suite 'python:unittest' {
        $global:LASTEXITCODE = 0
        & python -m unittest discover -s tests -p 'test_*.py'
      }
    }
    if (-not $Quick -and -not $SkipPlaywright) {
      Invoke-Suite 'test:runtime (Playwright)' {
        $global:LASTEXITCODE = 0
        $runtimeDir = Join-Path $projectRoot 'tests\runtime'
        $runtimeFiles = if (Test-Path -LiteralPath $runtimeDir -PathType Container) {
          @(Get-ChildItem -LiteralPath $runtimeDir -Filter '*.test.cjs' | Sort-Object Name | ForEach-Object { $_.FullName })
        } else { @() }
        if ($runtimeFiles.Count -gt 0) {
          & node --test @runtimeFiles
        } else {
          & node --test (Join-Path $projectRoot 'tests\native_patch_runtime.cjs')
        }
      }
    }
  }

  $isWindowsHost = ($env:OS -eq 'Windows_NT')
  if ($isWindowsHost -and -not $Quick -and -not $SkipHelperBuild) {
    Invoke-Suite 'helper:sync_and_verify -Check' {
      $global:LASTEXITCODE = 0
      & (Join-Path $projectRoot 'scripts\sync_and_verify.ps1') -Check
    }
  }

  if ($isWindowsHost -and -not $Quick -and -not $SkipWindowsRegressions) {
    Invoke-Suite 'ps7:manifest_local_key' {
      $global:LASTEXITCODE = 0
      $testPath = Join-Path $projectRoot 'tests\manifest_local_key.ps1'
      if ($PSVersionTable.PSVersion.Major -ge 7) { & $testPath }
      else { & pwsh.exe -NoProfile -ExecutionPolicy Bypass -File $testPath }
    }
    Invoke-Suite 'ps7:ledger_host_login_transitions' {
      $global:LASTEXITCODE = 0
      $hostTest = Join-Path $projectRoot 'tests\ledger_host_benchmark.ps1'
      if ($PSVersionTable.PSVersion.Major -ge 7) {
        & $hostTest -EventsPerAccount 12 -IdleSeconds 1 -LoginTransitions
      } else {
        & pwsh.exe -NoProfile -File $hostTest -EventsPerAccount 12 -IdleSeconds 1 -LoginTransitions
      }
    }
    $unregistered = Get-ChildItem -LiteralPath (Join-Path $projectRoot 'tests') -File -Filter '*_regressions.ps1' |
      Where-Object { $_.Name -notin $windowsRegressions }
    if ($unregistered) { throw "Register Windows regression suites in test_all.ps1: $($unregistered.Name -join ', ')" }
    $ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $ps51 -PathType Leaf)) {
      throw 'Windows PowerShell 5.1 was not found.'
    }
    $isServerOs = $false
    try { $isServerOs = ((Get-CimInstance Win32_OperatingSystem).ProductType -ne 1) } catch {}
    foreach ($scriptName in $windowsRegressions) {
      $scriptPath = Join-Path $projectRoot ("tests\" + $scriptName)
      if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw "Missing Windows regression suite: $scriptName" }
      if ($CiWindowsOnly -and $isServerOs -and $scriptName -eq 'official_shortcut_regressions.ps1') {
        Write-Host ("    [SKIP] ps51:{0} - Windows Desktop AppsFolder shell namespace required" -f $scriptName) -ForegroundColor Yellow
        $results.Add([PSCustomObject]@{
          Suite   = ("ps51:" + $scriptName)
          Status  = 'SKIP'
          Seconds = 0.0
          Error   = 'Windows Server lacks Desktop AppsFolder shell namespace'
        })
        continue
      }
      Invoke-Suite ("ps51:" + $scriptName) {
        $global:LASTEXITCODE = 0
        $extra = @()
        if ($scriptName -eq 'ledger_rollback_regressions.ps1' -and $RollbackHelper) {
          $extra = @('-PreviousHelper', (Resolve-Path -LiteralPath $RollbackHelper).Path)
        }
        & $ps51 -NoProfile -ExecutionPolicy Bypass -File $scriptPath @extra
      }
    }
  }
} finally {
  Pop-Location
  $env:NODE_PATH = $previousNodePath
}

Write-Host ""
Write-Host "================ TEST SUMMARY ================" -ForegroundColor White
$results | Format-Table -AutoSize
if ($Only) {
  $missing = $Only | Where-Object { -not $matchedPatterns.ContainsKey($_) }
  if ($missing) { throw "No executed suite matched: $($missing -join ', ')" }
}
$passed = @($results | Where-Object { $_.Status -eq 'PASS' }).Count
$skipped = @($results | Where-Object { $_.Status -eq 'SKIP' }).Count
$failed = @($results | Where-Object { $_.Status -eq 'FAIL' }).Count
$totalSec = [math]::Round((($results | Measure-Object -Property Seconds -Sum).Sum), 1)
Write-Host ("Total: {0} suites | Passed: {1} | Skipped: {2} | Failed: {3} | Time: {4:N1}s" -f $results.Count, $passed, $skipped, $failed, $totalSec) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
if ($failed -gt 0) { exit 1 }
