[CmdletBinding()]
param(
  [string]$TaskName = 'Codex Usage Card',
  [string]$InstallRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexUsageCard'),
  [string]$ShortcutPath = (Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) ('Codex' + [char]0xff08 + [char]0x989d + [char]0x5ea6 + [char]0x5361 + [char]0xff09 + '.lnk')),
  [switch]$SkipTaskRegistration
)

$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') {
  throw 'Codex Usage Card supports Windows only.'
}

$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
$skillRoot = Split-Path -Parent $PSScriptRoot
$sourceDirectory = Join-Path $skillRoot 'assets\native-patch'
$installDirectory = Join-Path $InstallRoot 'native-patch'
$executable = Join-Path $installDirectory 'CodexNativeQuotaPatch.next.exe'
$legacyTaskName = 'Codex Quota Card Repair'
$legacyInstallRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexBar'
$legacyInstallDirectory = Join-Path $legacyInstallRoot 'native-patch'
$legacyExecutable = Join-Path $legacyInstallDirectory 'CodexNativeQuotaPatch.next.exe'
if ([String]::Equals($TaskName, $legacyTaskName, [StringComparison]::OrdinalIgnoreCase)) {
  throw ('The task name is reserved for migration: {0}' -f $legacyTaskName)
}
$fileNames = @(
  'CodexNativeQuotaPatch.cs',
  'CodexNativeQuotaPatch.next.exe',
  'native_patch.js'
)

$deploymentFiles = @($fileNames | ForEach-Object {
  @{ Source = (Join-Path $sourceDirectory $_); Relative = ('native-patch\' + $_) }
}) + @(
  @{ Source = (Join-Path $PSScriptRoot 'doctor.ps1'); Relative = 'scripts\doctor.ps1' }
  @{ Source = (Join-Path $PSScriptRoot 'configure_network.ps1'); Relative = 'scripts\configure_network.ps1' }
  @{ Source = (Join-Path $PSScriptRoot 'official_shortcuts.ps1'); Relative = 'scripts\official_shortcuts.ps1' }
)
foreach ($file in $deploymentFiles) {
  if (-not (Test-Path -LiteralPath $file.Source -PathType Leaf)) {
    throw ('Skill asset is missing: {0}' -f $file.Relative)
  }
}

$stopExactProcesses = {
  param([string]$Path)
  for ($pass = 0; $pass -lt 4; $pass++) {
    $matchingProcesses = @(Get-CimInstance Win32_Process | Where-Object {
      $_.ExecutablePath -and
      [String]::Equals([IO.Path]::GetFullPath($_.ExecutablePath), $Path, [StringComparison]::OrdinalIgnoreCase)
    } | Sort-Object {
      if ($_.CommandLine -cmatch '(?:^|\s)(?:--usage-worker|"--usage-worker"|--launch|"--launch")\s*\z') { 1 } else { 0 }
    })
    if ($matchingProcesses.Count -eq 0) { return }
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
            -not [String]::Equals([IO.Path]::GetFullPath($nativeProcess.MainModule.FileName), $Path, [StringComparison]::OrdinalIgnoreCase)) {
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
  }
  $remaining = @(Get-CimInstance Win32_Process | Where-Object {
    $_.ExecutablePath -and
    [String]::Equals([IO.Path]::GetFullPath($_.ExecutablePath), $Path, [StringComparison]::OrdinalIgnoreCase)
  })
  if ($remaining.Count -ne 0) {
    throw ('Helper process still owns the executable: {0}' -f $Path)
  }
}

# A short-lived reader can still hold the helper image after the process exits.
# Retry only Windows sharing and lock violations, for at most two seconds.
$copyDeploymentFile = {
  param([string]$SourcePath, [string]$DestinationPath)
  for ($attempt = 0; ; $attempt++) {
    try {
      Copy-Item -LiteralPath $SourcePath -Destination $DestinationPath -Force
      return
    } catch {
      $cause = $_.Exception.GetBaseException()
      if ($DestinationPath -ine $executable -or $attempt -ge 20 -or
          $cause -isnot [IO.IOException] -or ($cause.HResult -band 0xffff) -notin 32, 33) { throw }
      Start-Sleep -Milliseconds 100
    }
  }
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

$existingTask = $null
$legacyTask = $null
$shortcutMatches = {
  param($Shortcut, [string]$ExpectedExecutable)
  return -not [String]::IsNullOrWhiteSpace($Shortcut.TargetPath) -and
    -not [String]::IsNullOrWhiteSpace($Shortcut.WorkingDirectory) -and
    [String]::Equals([IO.Path]::GetFullPath($Shortcut.TargetPath), $ExpectedExecutable, [StringComparison]::OrdinalIgnoreCase) -and
    [String]::Equals([IO.Path]::GetFullPath($Shortcut.WorkingDirectory), (Split-Path -Parent $ExpectedExecutable), [StringComparison]::OrdinalIgnoreCase) -and
    $Shortcut.Arguments -ceq '--launch'
}
if (-not $SkipTaskRegistration) {
  . (Join-Path $PSScriptRoot 'official_shortcuts.ps1')
  $ShortcutPath = [IO.Path]::GetFullPath($ShortcutPath)
  if ([IO.Path]::GetExtension($ShortcutPath) -ine '.lnk') { throw 'ShortcutPath must be a .lnk file.' }
  $existingTask = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
  if ($existingTask) {
    if ($existingTask.Actions.Count -ne 1) {
      throw 'The existing task has an unexpected number of actions.'
    }
    $actualExecutable = [IO.Path]::GetFullPath($existingTask.Actions[0].Execute)
    if (-not (& $taskActionMatches $existingTask $executable)) {
      throw ('The existing task action does not match the expected executable, working directory and empty arguments: {0}' -f $actualExecutable)
    }
  }

  $legacyTask = Get-ScheduledTask -TaskPath '\' -TaskName $legacyTaskName -ErrorAction SilentlyContinue
  if ($legacyTask) {
    if ($legacyTask.Actions.Count -ne 1) {
      throw 'The legacy task has an unexpected number of actions.'
    }
    $actualLegacyExecutable = [IO.Path]::GetFullPath($legacyTask.Actions[0].Execute)
    if (-not (& $taskActionMatches $legacyTask $legacyExecutable)) {
      throw ('The legacy task action does not match the expected executable, working directory and empty arguments: {0}' -f $actualLegacyExecutable)
    }
  }
}

$backupDirectory = Join-Path $InstallRoot ('backups\' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $backupDirectory -Force | Out-Null
foreach ($file in $deploymentFiles) {
  $installedPath = Join-Path $InstallRoot $file.Relative
  if (Test-Path -LiteralPath $installedPath -PathType Leaf) {
    $savedPath = Join-Path $backupDirectory $file.Relative
    New-Item -ItemType Directory -Path (Split-Path -Parent $savedPath) -Force | Out-Null
    Copy-Item -LiteralPath $installedPath -Destination $savedPath
  }
}
$previousTaskXml = if ($existingTask) { Export-ScheduledTask -TaskPath '\' -TaskName $TaskName } else { $null }
if ($previousTaskXml) {
  Set-Content -LiteralPath (Join-Path $backupDirectory 'task.xml') -Value $previousTaskXml -Encoding UTF8
}
$legacyTaskXml = if ($legacyTask) { Export-ScheduledTask -TaskPath '\' -TaskName $legacyTaskName } else { $null }
if ($legacyTaskXml) {
  Set-Content -LiteralPath (Join-Path $backupDirectory 'legacy-task.xml') -Value $legacyTaskXml -Encoding UTF8
}
$ledgerFilePattern = '^machine-usage\.[A-Za-z0-9_-]{43}\.v[1-9][0-9]*\.sqlite(?:-wal|-shm|-journal)?$'
$ledgerShmPattern = '-shm$'
$ledgerSidecarPattern = '-(?:wal|shm|journal)$'

$testReparsePath = {
  param([string]$Path)
  for ($current = [IO.Path]::GetFullPath($Path); $current; $current = [IO.Path]::GetDirectoryName($current)) {
    if (([IO.File]::Exists($current) -or [IO.Directory]::Exists($current)) -and
        ([IO.File]::GetAttributes($current) -band [IO.FileAttributes]::ReparsePoint)) { return $true }
  }
  return $false
}

$computeFileHash = {
  param([string]$Path)
  $sha = [Security.Cryptography.SHA256]::Create()
  $stream = $null
  try {
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '')
  } finally {
    if ($stream) { $stream.Dispose() }
    $sha.Dispose()
  }
}

$copyStreamWithHash = {
  param([IO.Stream]$SourceStream, [string]$DestinationPath)
  $sha = [Security.Cryptography.SHA256]::Create()
  $dest = $null
  try {
    $dest = [IO.FileStream]::new($DestinationPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $buffer = [byte[]]::new(65536)
    [long]$totalBytes = 0
    while (($read = $SourceStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
      [void]$sha.TransformBlock($buffer, 0, $read, $null, 0)
      $dest.Write($buffer, 0, $read)
      $totalBytes += $read
    }
    [void]$sha.TransformFinalBlock($buffer, 0, 0)
    $dest.Flush($true)
    return @{
      Sha256 = [BitConverter]::ToString($sha.Hash).Replace('-', '')
      Length = $totalBytes
    }
  } finally {
    if ($dest) { $dest.Dispose() }
    $sha.Dispose()
  }
}

$formatLedgerError = {
  param($ErrorRecord, [string]$Phase)
  $base = $ErrorRecord.Exception.GetBaseException()
  if ($base -is [IO.IOException]) {
    $hr = $base.HResult
    if ($hr -eq -2147024864 -or $hr -eq -2147024863) { return ("A usage ledger file is still in use during $Phase.") }
    if ($hr -eq -2147024784 -or $hr -eq -2147024857) { return ("Insufficient disk space during usage ledger $Phase.") }
    return ("Usage ledger I/O error during $Phase (HRESULT=0x{0:X8})." -f $hr)
  }
  if ($base -is [UnauthorizedAccessException]) {
    return ("Access denied to a usage ledger file during $Phase.")
  }
  return $base.Message
}

$getOwnedLedgerEntries = {
  param([string]$Directory)
  if (-not [IO.Directory]::Exists($Directory)) { return @() }
  if (& $testReparsePath $Directory) { throw 'The runtime data directory is linked.' }
  $entries = [Collections.Generic.List[object]]::new()
  foreach ($item in [IO.DirectoryInfo]::new($Directory).EnumerateFileSystemInfos()) {
    if ($item.Name -cnotmatch $ledgerFilePattern) { continue }
    if ($item -is [IO.DirectoryInfo]) { throw 'Unexpected directory matching a usage ledger file.' }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'A usage ledger file is linked.' }
    $entries.Add($item)
  }
  return @($entries.ToArray() | Sort-Object Name)
}

# The first scan after a rules upgrade can rewrite the sample book, cycle
# references and group offer before startup verification finishes.
$calibrationRoot = Join-Path $installDirectory 'account-calibration'
$calibrationBackup = Join-Path $backupDirectory 'account-calibration'
$calibrationHashes = @{}
$originalPlanDirectories = @{}
$getCalibrationFiles = {
  param([hashtable]$PlanDirectories, [switch]$Rollback)
  if (-not [IO.Directory]::Exists($calibrationRoot)) { return }
  if (& $testReparsePath $calibrationRoot) { throw 'Calibration directory is linked.' }
  foreach ($account in [IO.DirectoryInfo]::new($calibrationRoot).EnumerateDirectories()) {
    if ($account.Name -cnotmatch '^[A-Za-z0-9_-]{43}$') { continue }
    if (& $testReparsePath $account.FullName) { throw 'Calibration account is linked.' }
    foreach ($plan in @('', 'plus', 'pro100', 'pro200', 'pro500')) {
      $dir = [IO.Path]::Combine($account.FullName, $plan)
      if (-not [IO.Directory]::Exists($dir)) { continue }
      if (& $testReparsePath $dir) { throw 'Calibration plan is linked.' }
      if ($plan) { $PlanDirectories[$dir] = $true }
      # A stopped Worker can leave an interrupted atomic write. Only include
      # its exact temporary names in plan folders created by this startup.
      $newPlan = $Rollback -and $plan -and -not $originalPlanDirectories.ContainsKey($dir)
      foreach ($item in [IO.DirectoryInfo]::new($dir).EnumerateFiles()) {
        if ($plan) {
          $name = if ($newPlan) { $item.Name -creplace '\.[0-9a-f]{32}\.(?:tmp|bak)$', '' } else { $item.Name }
          if ($name -cnotmatch '^(?:rolling(?:-legacy)?-v1|(?:weekly|early|in_cycle|prices)-[0-9]+)\.json$') { continue }
        } elseif ($item.Name -cnotin @('team-rates.json', 'plan-changes.json')) { continue }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Calibration file is linked.' }
        $item.FullName.Substring($calibrationRoot.Length + 1)
      }
    }
  }
}

$backupLedgers = {
  param([string]$RuntimeDirectory, [string]$BackupRoot)
  $openLocks = [Collections.Generic.List[object]]::new()
  $savedEntries = [Collections.Generic.List[object]]::new()
  try {
    $files = @(& $getOwnedLedgerEntries $RuntimeDirectory)
    if ($files.Count -eq 0) { return @() }
    $ledgerBackupDir = Join-Path $BackupRoot 'ledger'
    # Hold exclusive handles on every ledger database and sidecar simultaneously before copying.
    foreach ($file in $files) {
      $stream = [IO.FileStream]::new($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
      $openLocks.Add([pscustomobject]@{ File = $file; Stream = $stream })
    }
    $afterFiles = @(& $getOwnedLedgerEntries $RuntimeDirectory)
    $beforeNames = @($files | ForEach-Object { $_.Name }) -join "`n"
    $afterNames = @($afterFiles | ForEach-Object { $_.Name }) -join "`n"
    if ($beforeNames -cne $afterNames) {
      throw 'Usage ledger files changed while preparing backup.'
    }
    New-Item -ItemType Directory -Path $ledgerBackupDir -Force | Out-Null
    foreach ($locked in $openLocks) {
      # Locking -shm proves no SQLite connection is active; never back up or restore a stale -shm.
      if ($locked.File.Name -cmatch $ledgerShmPattern) { continue }
      $savedPath = Join-Path $ledgerBackupDir $locked.File.Name
      $copied = & $copyStreamWithHash $locked.Stream $savedPath
      if ([IO.FileInfo]::new($savedPath).Length -ne $copied.Length -or (& $computeFileHash $savedPath) -cne $copied.Sha256) {
        throw 'Usage ledger backup verification failed.'
      }
      $savedEntries.Add([pscustomobject]@{
        Name = $locked.File.Name
        BackupPath = $savedPath
        Sha256 = $copied.Sha256
        Length = $copied.Length
      })
    }
    return @($savedEntries.ToArray())
  } catch {
    throw ('Usage ledger backup failed; installation aborted without modifying installed files. ' + (& $formatLedgerError $_ 'backup'))
  } finally {
    foreach ($locked in $openLocks) {
      try { $locked.Stream.Dispose() } catch {}
    }
  }
}

$restoreLedgers = {
  param([string]$RuntimeDirectory, [object[]]$BackedUpEntries)
  $stagedRestores = [Collections.Generic.List[object]]::new()
  try {
    $backedUp = @($BackedUpEntries)
    $backedUpByName = @{}
    foreach ($entry in $backedUp) {
      if (-not [IO.File]::Exists($entry.BackupPath) -or (& $testReparsePath $entry.BackupPath)) {
        throw 'Usage ledger backup file is missing or linked.'
      }
      if ([IO.FileInfo]::new($entry.BackupPath).Length -ne $entry.Length -or
          (& $computeFileHash $entry.BackupPath) -cne $entry.Sha256) {
        throw 'Usage ledger backup integrity check failed.'
      }
      $backedUpByName[$entry.Name] = $entry
    }

    $currentFiles = @(& $getOwnedLedgerEntries $RuntimeDirectory)
    if ($currentFiles.Count -eq 0 -and $backedUp.Count -eq 0) { return }

    # Confirm no writer or reader still holds any current ledger file or sidecar open.
    $probeLocks = [Collections.Generic.List[object]]::new()
    try {
      foreach ($file in $currentFiles) {
        $probeLocks.Add([IO.FileStream]::new($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None))
      }
    } finally {
      foreach ($stream in $probeLocks) {
        try { $stream.Dispose() } catch {}
      }
    }

    # Stage and verify all replacement files on the destination volume before mutating live files.
    if ($backedUp.Count -gt 0 -and -not [IO.Directory]::Exists($RuntimeDirectory)) {
      New-Item -ItemType Directory -Path $RuntimeDirectory -Force | Out-Null
    }
    $orderedRestore = @($backedUp | Sort-Object { if ($_.Name -cmatch $ledgerSidecarPattern) { 1 } else { 0 } }, Name)
    foreach ($entry in $orderedRestore) {
      $tempPath = Join-Path $RuntimeDirectory ('.ledger-restore-' + [Guid]::NewGuid().ToString('N') + '.tmp')
      $stagedRestores.Add([pscustomobject]@{ Entry = $entry; TempPath = $tempPath; TargetPath = (Join-Path $RuntimeDirectory $entry.Name) })
      $src = [IO.FileStream]::new($entry.BackupPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
      try {
        $copied = & $copyStreamWithHash $src $tempPath
      } finally {
        $src.Dispose()
      }
      if ($copied.Length -ne $entry.Length -or $copied.Sha256 -cne $entry.Sha256 -or
          (& $computeFileHash $tempPath) -cne $entry.Sha256) {
        throw 'Usage ledger restore staging verification failed.'
      }
    }

    # Remove all current sidecars (-shm, -wal, -journal) first so no stale sidecar can survive.
    foreach ($file in $currentFiles) {
      if ($file.Name -cmatch $ledgerSidecarPattern) {
        [IO.File]::Delete($file.FullName)
      }
    }

    # Remove any newly created owned ledger databases that did not exist before installation.
    foreach ($file in $currentFiles) {
      if ($file.Name -cnotmatch $ledgerSidecarPattern -and -not $backedUpByName.ContainsKey($file.Name)) {
        [IO.File]::Delete($file.FullName)
      }
    }

    # Atomically move/replace every staged ledger file into place.
    foreach ($staged in $stagedRestores) {
      if ([IO.File]::Exists($staged.TargetPath)) {
        [IO.File]::Replace($staged.TempPath, $staged.TargetPath, [NullString]::Value)
      } else {
        [IO.File]::Move($staged.TempPath, $staged.TargetPath)
      }
    }

    # Verify the final set of ledger files matches the pre-install backup exactly with zero stale sidecars.
    $finalFiles = @(& $getOwnedLedgerEntries $RuntimeDirectory)
    if ($finalFiles.Count -ne $backedUp.Count) {
      throw 'Usage ledger rollback left an unexpected set of database files.'
    }
    foreach ($file in $finalFiles) {
      if (-not $backedUpByName.ContainsKey($file.Name)) {
        throw 'Usage ledger rollback left an unexpected ledger file.'
      }
      $expected = $backedUpByName[$file.Name]
      if ([IO.FileInfo]::new($file.FullName).Length -ne $expected.Length -or
          (& $computeFileHash $file.FullName) -cne $expected.Sha256) {
        throw 'Usage ledger rollback verification failed.'
      }
    }
  } catch {
    throw ('Usage ledger rollback failed. ' + (& $formatLedgerError $_ 'rollback'))
  } finally {
    foreach ($staged in $stagedRestores) {
      if ([IO.File]::Exists($staged.TempPath)) {
        try { [IO.File]::Delete($staged.TempPath) } catch {}
      }
    }
  }
}

$taskChanged = $false
$legacyChanged = $false
$processesStopped = $false
$filesChanged = $false
$ledgerBackedUp = $false
$ledgerBackupEntries = @()
$launcherBackup = $null
$officialShortcutTransaction = $null
$networkPath = Join-Path $installDirectory 'network-settings.json'
$legacyProxyPath = Join-Path $installDirectory 'api-proxy.dat'
$hadHelperBefore = Test-Path -LiteralPath $executable
$freshNetwork = -not $hadHelperBefore -and -not $legacyTask
$createdNetworkFiles = @{}
$maintenanceMutex = $null
$maintenanceLocked = $false
try {
  if (-not $SkipTaskRegistration) {
    $processesStopped = $true
    if ($existingTask) { Stop-ScheduledTask -TaskPath '\' -TaskName $TaskName }
    & $stopExactProcesses $executable
    $maintenanceMutex = [Threading.Mutex]::new($false, 'Local\CodexUsageCard.OfficialShortcuts')
    try { $maintenanceLocked = $maintenanceMutex.WaitOne(30000) }
    catch [Threading.AbandonedMutexException] { $maintenanceLocked = $true }
    if (-not $maintenanceLocked) { throw 'Timed out waiting for official shortcut maintenance.' }
  } else {
    & $stopExactProcesses $executable
  }
  $ledgerBackupEntries = @(& $backupLedgers $installDirectory $backupDirectory)
  foreach ($relative in (& $getCalibrationFiles $originalPlanDirectories)) {
    $original = Join-Path $calibrationRoot $relative
    $saved = Join-Path $calibrationBackup $relative
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($saved))
    $hash = & $computeFileHash $original
    [IO.File]::Copy($original, $saved)
    if ((& $computeFileHash $saved) -cne $hash) { throw 'Calibration backup verification failed.' }
    $calibrationHashes[$relative] = $hash
  }
  $ledgerBackedUp = $true
  New-Item -ItemType Directory -Path $installDirectory -Force | Out-Null
  $filesChanged = $true
  foreach ($file in $deploymentFiles) {
    $installedPath = Join-Path $InstallRoot $file.Relative
    New-Item -ItemType Directory -Path (Split-Path -Parent $installedPath) -Force | Out-Null
    & $copyDeploymentFile $file.Source $installedPath
  }

  if (-not (Test-Path -LiteralPath $networkPath)) {
    $oldProxyPath = Join-Path $legacyInstallDirectory 'api-proxy.dat'
    if (-not $hadHelperBefore -and $legacyTask -and -not (Test-Path -LiteralPath $legacyProxyPath) -and (Test-Path -LiteralPath $oldProxyPath -PathType Leaf)) {
      # Keep the old precedence: the Helper migrates its own environment before this encrypted file.
      [IO.File]::Copy($oldProxyPath, $legacyProxyPath, $false)
      $createdNetworkFiles[$legacyProxyPath] = (Get-FileHash -LiteralPath $legacyProxyPath -Algorithm SHA256).Hash
    }
    if ($freshNetwork -and -not (Test-Path -LiteralPath $legacyProxyPath)) {
      $temporaryNetwork = $networkPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
      try {
        [IO.File]::WriteAllText($temporaryNetwork, '{"version":1,"mode":"system","source":"default"}', [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporaryNetwork, $networkPath)
        $createdNetworkFiles[$networkPath] = (Get-FileHash -LiteralPath $networkPath -Algorithm SHA256).Hash
      } finally { if ([IO.File]::Exists($temporaryNetwork)) { [IO.File]::Delete($temporaryNetwork) } }
    }
  }

  if ($SkipTaskRegistration) {
    . (Join-Path $PSScriptRoot 'official_shortcuts.ps1')
    if (Get-Command Limit-CodexBackups -ErrorAction SilentlyContinue) {
      try {
        [IO.File]::WriteAllText((Join-Path $backupDirectory '.complete'), '')
        Limit-CodexBackups -InstallRoot $InstallRoot
      }
      catch { Write-Warning ('Older backups retained. ' + $_.Exception.Message) }
    }
    [pscustomobject]@{
      Installed = $true
      InstallRoot = $InstallRoot
      TaskRegistered = $false
    } | Format-List
    return
  }

  $officialShortcutTransaction = Install-CodexOfficialShortcuts -InstallRoot $InstallRoot -BackupDirectory $backupDirectory
  if ($officialShortcutTransaction.Status -in @('NotFound', 'PackageNotFound')) {
    Write-Warning ('Official shortcut arguments were not configured ({0}). Existing native package shortcuts are required; virtual Start menu entries cannot store these arguments.' -f $officialShortcutTransaction.Status)
  }
  $maintenanceMutex.ReleaseMutex()
  $maintenanceLocked = $false

  $userId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
  $action = New-ScheduledTaskAction -Execute $executable -WorkingDirectory $installDirectory
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
  $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
  $settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero)

  $taskChanged = $true
  Register-ScheduledTask `
    -TaskPath '\' `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings `
    -Description 'Runs Codex Usage Card without a console window.' `
    -Force | Out-Null

  Start-ScheduledTask -TaskPath '\' -TaskName $TaskName

  $task = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop
  if ($task.Actions.Count -ne 1) {
    throw 'The registered task has an unexpected number of actions.'
  }
  $actualExecutable = [IO.Path]::GetFullPath($task.Actions[0].Execute)
  if (-not (& $taskActionMatches $task $executable)) {
    throw ('Registered task action is incorrect: {0}' -f $actualExecutable)
  }
  $startupClock = [Diagnostics.Stopwatch]::StartNew()
  do {
    $running = @(Get-CimInstance Win32_Process | Where-Object {
      $_.ExecutablePath -and
      $_.CommandLine -cnotmatch '(?:^|\s)(?:--launch|"--launch"|--usage-worker|"--usage-worker")\s*\z' -and
      [String]::Equals([IO.Path]::GetFullPath($_.ExecutablePath), $executable, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($running.Count -ne 0 -or $startupClock.ElapsedMilliseconds -ge 5000) { break }
    Start-Sleep -Milliseconds 150
  } while ($true)
  if ($running.Count -ne 1) {
    throw ('Expected one helper process, found {0}.' -f $running.Count)
  }
  $helperProcess = Get-Process -Id $running[0].ProcessId
  try {
    $windowHandle = $helperProcess.MainWindowHandle
    $startupPromptVisible = $windowHandle -ne 0 -and $helperProcess.MainWindowTitle -cmatch '\A\u52a0\u8f7d Codex \u989d\u5ea6\u5361\z'
    if ($windowHandle -ne 0 -and -not $startupPromptVisible) {
      throw 'The helper unexpectedly created a window.'
    }
  } finally {
    $helperProcess.Dispose()
  }
  $diagnosis = & (Join-Path $PSScriptRoot 'doctor.ps1') -TaskName $TaskName -InstallRoot $InstallRoot
  # A process may exit after the first startup check. Host windows and CDP can
  # legitimately be absent, but the task and the background Helper must be healthy.
  if (-not $diagnosis.ActivationState) { throw 'Doctor returned no startup diagnosis.' }
  $startupErrors = @($diagnosis.StageCodes | Where-Object { $_ -cmatch '^(TASK_|HELPER_)' })
  if ($startupErrors.Count) { throw ('Doctor reported a startup failure: ' + ($startupErrors -join ', ')) }
  if ($legacyTask) {
    $legacyChanged = $true
    Stop-ScheduledTask -TaskPath '\' -TaskName $legacyTaskName
    & $stopExactProcesses $legacyExecutable
    Unregister-ScheduledTask -TaskPath '\' -TaskName $legacyTaskName -Confirm:$false
    # Retain the legacy files alongside the saved task XML for recovery.
  }
  # Move the old launcher only after the upgraded Helper has started and migration has succeeded.
  if (Test-Path -LiteralPath $ShortcutPath -PathType Leaf) {
    $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($ShortcutPath)
    if ((& $shortcutMatches $shortcut $executable) -or ($legacyTask -and (& $shortcutMatches $shortcut $legacyExecutable))) {
      $launcherBackup = Join-Path $backupDirectory 'launch-shortcut.lnk'
      Move-Item -LiteralPath $ShortcutPath -Destination $launcherBackup
    }
  }
} catch {
  $installFailure = $_
  $officialShortcutRollbackFailure = $null
  $networkRollbackFailure = $null
  try {
    if ($taskChanged) {
      $rollbackTask = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
      if ($rollbackTask) {
        if (-not (& $taskActionMatches $rollbackTask $executable)) {
          throw 'Task identity changed during installation; refusing to overwrite it during rollback.'
        }
        Stop-ScheduledTask -TaskPath '\' -TaskName $TaskName
      }
    }
    if ($taskChanged -or $filesChanged) {
      & $stopExactProcesses $executable
    }
    # Prevent the new monitor from reapplying arguments while rollback restores them.
    if ($officialShortcutTransaction) {
      try { Undo-CodexOfficialShortcutInstall -Transaction $officialShortcutTransaction }
      catch { $officialShortcutRollbackFailure = $_ }
    }
    try {
      foreach ($createdPath in $createdNetworkFiles.Keys) {
        if (Test-Path -LiteralPath $createdPath -PathType Leaf) {
          if ((Get-FileHash -LiteralPath $createdPath -Algorithm SHA256).Hash -cne $createdNetworkFiles[$createdPath]) {
            throw 'Network settings changed during installation; preserving them during rollback.'
          }
          Remove-Item -LiteralPath $createdPath -Force
        }
      }
    } catch { $networkRollbackFailure = $_ }
    if ($filesChanged) {
      foreach ($file in $deploymentFiles) {
        $savedPath = Join-Path $backupDirectory $file.Relative
        $installedPath = Join-Path $InstallRoot $file.Relative
        if (Test-Path -LiteralPath $savedPath -PathType Leaf) {
          & $copyDeploymentFile $savedPath $installedPath
        } elseif (Test-Path -LiteralPath $installedPath -PathType Leaf) {
          Remove-Item -LiteralPath $installedPath -Force
        }
      }
    }
    if ($ledgerBackedUp -and ($filesChanged -or $taskChanged)) {
      & $restoreLedgers $installDirectory $ledgerBackupEntries
      foreach ($relative in $calibrationHashes.Keys) {
        $saved = Join-Path $calibrationBackup $relative
        $original = Join-Path $calibrationRoot $relative
        if ((& $testReparsePath $saved) -or (& $testReparsePath $original) -or
            (& $computeFileHash $saved) -cne $calibrationHashes[$relative]) { throw 'Calibration backup integrity check failed.' }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($original))
        [IO.File]::Copy($saved, $original, $true)
        if ((& $computeFileHash $original) -cne $calibrationHashes[$relative]) { throw 'Calibration restore verification failed.' }
      }
      # Quarantine only files first created by this failed startup.
      $currentPlanDirectories = @{}
      foreach ($relative in (& $getCalibrationFiles $currentPlanDirectories -Rollback)) {
        if ($calibrationHashes.ContainsKey($relative)) { continue }
        $failed = Join-Path $backupDirectory ('failed-calibration\' + $relative)
        if (& $testReparsePath $failed) { throw 'Calibration rollback directory is linked.' }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($failed))
        [IO.File]::Move((Join-Path $calibrationRoot $relative), $failed)
      }
      # With no saved history the previous version infers the plan from folder
      # names. Preserve existing folders and never recurse into a newly created one.
      foreach ($dir in $currentPlanDirectories.Keys) {
        if ($originalPlanDirectories.ContainsKey($dir)) { continue }
        if (& $testReparsePath $dir) { throw 'Calibration rollback directory is linked.' }
        if ([IO.Directory]::GetFileSystemEntries($dir).Length -eq 0) { [IO.Directory]::Delete($dir, $false) }
      }
    }
    if ($taskChanged) {
      if ($previousTaskXml) {
        Register-ScheduledTask -TaskPath '\' -TaskName $TaskName -Xml $previousTaskXml -Force | Out-Null
      } else {
        Unregister-ScheduledTask -TaskPath '\' -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
      }
    }
    if ($maintenanceLocked) {
      $maintenanceMutex.ReleaseMutex()
      $maintenanceLocked = $false
    }
    if ($processesStopped -and $existingTask -and $existingTask.State -eq 'Running') {
      Start-ScheduledTask -TaskPath '\' -TaskName $TaskName
    }
    if ($legacyChanged) {
      $rollbackLegacyTask = Get-ScheduledTask -TaskPath '\' -TaskName $legacyTaskName -ErrorAction SilentlyContinue
      if ($rollbackLegacyTask -and -not (& $taskActionMatches $rollbackLegacyTask $legacyExecutable)) {
        throw 'Legacy task identity changed during installation; refusing to overwrite it during rollback.'
      }
      Register-ScheduledTask -TaskPath '\' -TaskName $legacyTaskName -Xml $legacyTaskXml -Force | Out-Null
      if ($legacyTask.State -eq 'Running') { Start-ScheduledTask -TaskPath '\' -TaskName $legacyTaskName }
    }
  } catch {
    throw ('Installation failed: {0}. Rollback also failed: {1}. Official shortcut rollback: {2}. Network rollback: {3}. Backup retained at {4}' -f $installFailure, $_, $officialShortcutRollbackFailure, $networkRollbackFailure, $backupDirectory)
  }
  if ($officialShortcutRollbackFailure) {
    throw ('Installation failed: {0}. Files and task restored, but official shortcut rollback failed: {1}. Backup: {2}' -f $installFailure, $officialShortcutRollbackFailure, $backupDirectory)
  }
  if ($networkRollbackFailure) {
    throw ('Installation failed: {0}. Files and task restored, but network settings were preserved: {1}. Backup: {2}' -f $installFailure, $networkRollbackFailure, $backupDirectory)
  }
  throw ('Installation failed; previous files and task restored: {0}. Backup: {1}' -f $installFailure, $backupDirectory)
} finally {
  if ($maintenanceLocked) { $maintenanceMutex.ReleaseMutex() }
  if ($maintenanceMutex) { $maintenanceMutex.Dispose() }
}

if (Get-Command Limit-CodexBackups -ErrorAction SilentlyContinue) {
  try {
    [IO.File]::WriteAllText((Join-Path $backupDirectory '.complete'), '')
    Limit-CodexBackups -InstallRoot $InstallRoot
  }
  catch { Write-Warning ('Older backups retained. ' + $_.Exception.Message) }
}

[pscustomobject]@{
  Installed = $true
  InstallRoot = $InstallRoot
  LegacyLauncherBackup = $launcherBackup
  OfficialShortcutStatus = $officialShortcutTransaction.Status
  OfficialShortcutsConfigured = $officialShortcutTransaction.ConfiguredCount
  OfficialShortcutsAlreadyConfigured = $officialShortcutTransaction.AlreadyConfiguredCount
  OfficialShortcutPaths = $officialShortcutTransaction.Paths
  TaskName = $TaskName
  TaskState = $task.State
  ProcessId = $running[0].ProcessId
  MainWindowHandle = $windowHandle
  BackupDirectory = $backupDirectory
  ActivationState = $diagnosis.ActivationState
  StageCodes = $diagnosis.StageCodes
  TaskActionMatches = $diagnosis.TaskActionMatches
  HelperProcessCount = $diagnosis.HelperProcessCount
  HelperWindowless = $diagnosis.HelperWindowless
  StartupPromptVisible = $diagnosis.StartupPromptVisible
  CodexRunning = $diagnosis.CodexRunning
  CdpEndpointFound = $diagnosis.CdpEndpointFound
  MainPageFound = $diagnosis.MainPageFound
  CardVisible = $diagnosis.CardVisible
  CardKind = $diagnosis.CardKind
} | Format-List
