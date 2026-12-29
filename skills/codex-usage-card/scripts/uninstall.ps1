[CmdletBinding(DefaultParameterSetName='Uninstall')]
param(
  [string]$TaskName = 'Codex Usage Card',
  [string]$InstallRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexUsageCard'),
  [string]$ShortcutPath = (Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) ('Codex' + [char]0xff08 + [char]0x989d + [char]0x5ea6 + [char]0x5361 + [char]0xff09 + '.lnk')),
  [Parameter(ParameterSetName='Uninstall')][switch]$RemoveSkill,
  [Parameter(ParameterSetName='Uninstall')][switch]$Purge,
  [Parameter(ParameterSetName='Uninstall')][string]$SkillRoot = (Split-Path -Parent $PSScriptRoot),
  [Parameter(ParameterSetName='History',Mandatory=$true)][datetime]$HistoryBefore
)

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Codex Usage Card supports Windows only.' }
$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
$installDirectory = Join-Path $InstallRoot 'native-patch'
$executable = Join-Path $installDirectory 'CodexNativeQuotaPatch.next.exe'
$maintenanceModule = Join-Path $PSScriptRoot 'official_shortcuts.ps1'
if (-not (Test-Path -LiteralPath $maintenanceModule -PathType Leaf)) {
  $maintenanceModule = Join-Path $InstallRoot 'scripts\official_shortcuts.ps1'
}
if (-not (Test-Path -LiteralPath $maintenanceModule -PathType Leaf)) {
  throw 'Official shortcut maintenance module is missing; installation files were retained. Restore the module and retry uninstall.'
}
. $maintenanceModule

if ($PSCmdlet.ParameterSetName -eq 'History') {
  $cutoff = $HistoryBefore.Date
  if ($cutoff -gt [DateTime]::UtcNow.Date) { throw 'Choose a past or current UTC day.' }
  $history = Join-Path $installDirectory 'account-usage-history'
  $removed = 0
  if ([IO.Directory]::Exists($history)) {
    if (Test-CodexShortcutReparsePath $history) { throw 'The account history directory is linked.' }
    foreach ($account in Get-ChildItem -LiteralPath $history -Directory -Force) {
      if ($account.Name -cnotmatch '\A[A-Za-z0-9_-]{43}\z' -or ($account.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
      $locations = @($account) + @(Get-ChildItem -LiteralPath $account.FullName -Directory -Force | Where-Object {
        $_.Name -cmatch '\Aclock-[0-9]{8}-[0-9]{19}\z' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
      })
      foreach ($directory in $locations) {
        foreach ($file in Get-ChildItem -LiteralPath $directory.FullName -File -Filter '*.jsonl' -Force) {
          $day = [DateTime]::MinValue
          if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not [DateTime]::TryParseExact($file.BaseName, 'yyyy-MM-dd',
              [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$day) -or $day -ge $cutoff) { continue }
          Remove-Item -LiteralPath $file.FullName -Force
          $removed++
        }
      }
    }
  }
  [pscustomobject]@{HistoryBeforeUtc=$cutoff.ToString('yyyy-MM-dd'); RemovedDailyFiles=$removed}
  return
}

$skillFiles = @('SKILL.md','agents\openai.yaml','scripts\install.ps1','scripts\doctor.ps1','scripts\configure_network.ps1',
  'scripts\official_shortcuts.ps1','scripts\uninstall.ps1','assets\native-patch\CodexNativeQuotaPatch.cs',
  'assets\native-patch\CodexNativeQuotaPatch.next.exe','assets\native-patch\native_patch.js')
if ($RemoveSkill) {
  $SkillRoot = [IO.Path]::GetFullPath($SkillRoot)
  $manifest = Join-Path $SkillRoot 'SKILL.md'
  if ((Test-CodexShortcutReparsePath $SkillRoot) -or -not [IO.File]::Exists($manifest) -or
      [IO.File]::ReadAllText($manifest) -cnotmatch '(?m)^name: codex-usage-card\s*$') { throw 'The requested path is not an installed Codex Usage Card skill.' }
  foreach ($name in $skillFiles) {
    if (Test-CodexShortcutReparsePath (Join-Path $SkillRoot $name)) { throw 'A skill file or its parent is linked.' }
  }
}
if ($Purge -and ((Test-CodexShortcutReparsePath $InstallRoot) -or $InstallRoot -eq [IO.Path]::GetPathRoot($InstallRoot))) {
  throw 'The requested installation root is unsafe for data cleanup.'
}
$ShortcutPath = [IO.Path]::GetFullPath($ShortcutPath)
$shortcutMatches = $false
if (Test-Path -LiteralPath $ShortcutPath -PathType Leaf) {
  $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($ShortcutPath)
  $shortcutMatches = -not [String]::IsNullOrWhiteSpace($shortcut.TargetPath) -and
    -not [String]::IsNullOrWhiteSpace($shortcut.WorkingDirectory) -and
    [String]::Equals([IO.Path]::GetFullPath($shortcut.TargetPath), $executable, [StringComparison]::OrdinalIgnoreCase) -and
    [String]::Equals([IO.Path]::GetFullPath($shortcut.WorkingDirectory), $installDirectory, [StringComparison]::OrdinalIgnoreCase) -and
    $shortcut.Arguments -ceq '--launch'
}
$taskActionMatches = {
  param($Task, [string]$ExpectedExecutable)
  if ($Task.Actions.Count -ne 1) { return $false }
  $action = $Task.Actions[0]
  return -not [String]::IsNullOrWhiteSpace($action.Execute) -and
    -not [String]::IsNullOrWhiteSpace($action.WorkingDirectory) -and
    [String]::Equals([IO.Path]::GetFullPath($action.Execute), $ExpectedExecutable, [StringComparison]::OrdinalIgnoreCase) -and
    [String]::Equals([IO.Path]::GetFullPath($action.WorkingDirectory), (Split-Path -Parent $ExpectedExecutable), [StringComparison]::OrdinalIgnoreCase) -and
    [String]::IsNullOrWhiteSpace($action.Arguments)
}

$task = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue

if ($task) {
  if ($task.Actions.Count -ne 1) {
    throw 'The task has an unexpected number of actions and was not removed.'
  }
  $actualExecutable = [IO.Path]::GetFullPath($task.Actions[0].Execute)
  if (-not (& $taskActionMatches $task $executable)) {
    throw ('The task action does not match and was not removed: {0}' -f $actualExecutable)
  }
}

if ($task) { Stop-ScheduledTask -TaskPath '\' -TaskName $TaskName }

$matchingProcesses = @(Get-CimInstance Win32_Process | Where-Object {
  $_.ExecutablePath -and
  [String]::Equals([IO.Path]::GetFullPath($_.ExecutablePath), $executable, [StringComparison]::OrdinalIgnoreCase)
})
foreach ($process in $matchingProcesses) {
  try { $nativeProcess = Get-Process -Id $process.ProcessId -ErrorAction Stop }
  catch {
    if ($_.FullyQualifiedErrorId -like 'NoProcessFoundForGivenId,*') { continue }
    throw
  }
  try {
    if ($nativeProcess.HasExited) { continue }
    # Keep the opened handle and allow 1 ms of variation between the two clocks.
    if ($nativeProcess.Handle -eq [IntPtr]::Zero -or -not $process.CreationDate -or
        [Math]::Abs($nativeProcess.StartTime.ToUniversalTime().Ticks - ([DateTime]$process.CreationDate).ToUniversalTime().Ticks) -ge 10000 -or
        -not [String]::Equals([IO.Path]::GetFullPath($nativeProcess.MainModule.FileName), $executable, [StringComparison]::OrdinalIgnoreCase)) {
      throw ('Helper process identity changed before stopping: {0}' -f $process.ProcessId)
    }
    $nativeProcess.Kill()
    if (-not $nativeProcess.WaitForExit(5000)) {
      throw ('Helper process did not exit: {0}' -f $nativeProcess.Id)
    }
  } catch {
    if (-not $nativeProcess.HasExited) { throw }
  } finally {
    $nativeProcess.Dispose()
  }
}
if (Get-CimInstance Win32_Process | Where-Object {
  $_.ExecutablePath -and
  [String]::Equals([IO.Path]::GetFullPath($_.ExecutablePath), $executable, [StringComparison]::OrdinalIgnoreCase)
}) { throw ('Helper process still owns the executable: {0}' -f $executable) }

# Stop the repair monitor before restoring owned shortcut arguments.
$officialShortcutRestore = $null
# The module checks for state while holding the lock, including a first repair still committing it.
$officialShortcutRestore = Restore-CodexOfficialShortcuts -InstallRoot $InstallRoot
if ($task) { Unregister-ScheduledTask -TaskPath '\' -TaskName $TaskName -Confirm:$false }

if ($shortcutMatches) { Remove-Item -LiteralPath $ShortcutPath -Force }

if ($Purge) {
  if ([IO.Directory]::Exists($installDirectory)) {
    foreach ($file in (Get-ChildItem -LiteralPath $installDirectory -File -Force)) {
      if ($file.Name -cnotmatch '^machine-usage\.[A-Za-z0-9_-]{43}\.v1\.sqlite(?:-wal|-shm|-journal)?$|^ledger-shadow\.json(?:\.[a-f0-9]{32}\.tmp)?$|^ledger-trial\.[0-9]+\.[0-9]+\.[0-9]+$') { continue }
      if (Test-CodexShortcutReparsePath $file.FullName) { throw 'A ledger data file is linked.' }
      Remove-Item -LiteralPath $file.FullName -Force
    }
  }
  foreach ($name in @('account-usage-history','account-reference-plans','account-calibration','sync-cache')) { Remove-CodexDataTree (Join-Path $installDirectory $name) }
  foreach ($name in @('local-usage-index.v1.bin','local-usage-index.local.v1.bin','sync-config.json','network-settings.json','update-settings.json','update-settings.state.json','api-proxy.dat','startup.log','modeldial-state.json','release-state.json','update-policy.json','update-failure.json','self-update-status.json')) {
    $path = Join-Path $installDirectory $name
    if (Test-CodexShortcutReparsePath $path) { throw 'A retained data file is linked.' }
    if ([IO.File]::Exists($path)) { Remove-Item -LiteralPath $path -Force }
  }
  if (-not $officialShortcutRestore -or $officialShortcutRestore.SkippedCount -eq 0) {
    Limit-CodexBackups -InstallRoot $InstallRoot -Keep 0
    Remove-CodexDataTree (Join-Path $InstallRoot 'official-shortcuts')
  }
}

foreach ($fileName in @('CodexNativeQuotaPatch.cs', 'CodexNativeQuotaPatch.next.exe', 'native_patch.js')) {
  $path = Join-Path $installDirectory $fileName
  if (Test-Path -LiteralPath $path -PathType Leaf) {
    Remove-Item -LiteralPath $path -Force
  }
}
if ((Test-Path -LiteralPath $installDirectory -PathType Container) -and
    @(Get-ChildItem -LiteralPath $installDirectory -Force).Count -eq 0) {
  Remove-Item -LiteralPath $installDirectory -Force
}
foreach ($scriptName in @('doctor.ps1', 'configure_network.ps1', 'official_shortcuts.ps1')) {
  $scriptPath = Join-Path $InstallRoot ('scripts\' + $scriptName)
  if (Test-Path -LiteralPath $scriptPath -PathType Leaf) {
    Remove-Item -LiteralPath $scriptPath -Force
  }
}
$scriptsDirectory = Join-Path $InstallRoot 'scripts'
if ((Test-Path -LiteralPath $scriptsDirectory -PathType Container) -and
    @(Get-ChildItem -LiteralPath $scriptsDirectory -Force).Count -eq 0) {
  Remove-Item -LiteralPath $scriptsDirectory -Force
}
if ((Test-Path -LiteralPath $InstallRoot -PathType Container) -and
    @(Get-ChildItem -LiteralPath $InstallRoot -Force).Count -eq 0) {
  Remove-Item -LiteralPath $InstallRoot -Force
}

if ($RemoveSkill) {
  foreach ($name in $skillFiles) {
    $path = Join-Path $SkillRoot $name
    if ([IO.File]::Exists($path)) { Remove-Item -LiteralPath $path -Force }
  }
  if ($Purge) { Limit-CodexBackups -InstallRoot $SkillRoot -Keep 0 }
  foreach ($directory in @('assets\native-patch','assets','agents','scripts','backups','')) {
    $path = if ($directory) { Join-Path $SkillRoot $directory } else { $SkillRoot }
    if ([IO.Directory]::Exists($path) -and @(Get-ChildItem -LiteralPath $path -Force).Count -eq 0) { Remove-Item -LiteralPath $path }
  }
}

[pscustomobject]@{
  Uninstalled = $true
  InstallRoot = $InstallRoot
  TaskName = $TaskName
  SkillRemoved = $RemoveSkill.IsPresent
  PurgeRequested = $Purge.IsPresent
  OfficialShortcutsRestored = $(if ($officialShortcutRestore) { $officialShortcutRestore.RestoredCount } else { 0 })
  OfficialShortcutsPreserved = $(if ($officialShortcutRestore) { $officialShortcutRestore.SkippedCount } else { 0 })
} | Format-List
