[CmdletBinding(DefaultParameterSetName='Download')]
param(
  [string]$SkillRoot,
  [string]$InstallRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexUsageCard'),
  [switch]$SkipTaskRegistration,
  [Parameter(ParameterSetName='Download')][uri]$Proxy,
  [Parameter(ParameterSetName='Offline',Mandatory=$true)][string]$ArchivePath
)

$ErrorActionPreference = 'Stop'
$releaseTag = 'v3.2.8-dev'
$archiveName = 'codex-usage-card.skill.zip'
$expectedSha256 = 'AD717820DA97012F2949D2D837E80B07E0B69E70C55A34A03390C248FE78FEDD'
$archiveUrl = 'https://github.com/DrFanghaiz/codex-usage-card/releases/download/{0}/{1}' -f $releaseTag, $archiveName

if ($env:OS -ne 'Windows_NT') {
  throw 'Codex Usage Card supports Windows only.'
}

$legacySkillRoot = $null
if ([String]::IsNullOrWhiteSpace($SkillRoot)) {
  $codexHome = if ([String]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
    Join-Path ([Environment]::GetFolderPath('UserProfile')) '.codex'
  } else {
    $env:CODEX_HOME
  }
  $SkillRoot = Join-Path $codexHome 'skills\codex-usage-card'
  $legacySkillRoot = Join-Path $codexHome 'skills\codex-quota-card-repair'
}

$SkillRoot = [IO.Path]::GetFullPath($SkillRoot)
$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
if (-not $SkipTaskRegistration -and -not $PSBoundParameters.ContainsKey('InstallRoot')) {
  $installedTask = Get-ScheduledTask -TaskPath '\' -TaskName 'Codex Usage Card' -ErrorAction SilentlyContinue
  if ($installedTask) {
    if ($installedTask.Actions.Count -ne 1) { throw 'Unexpected task actions. Specify the current -InstallRoot explicitly.' }
    $action = $installedTask.Actions[0]
    if (-not [IO.Path]::IsPathRooted($action.Execute) -or -not [IO.Path]::IsPathRooted($action.WorkingDirectory) -or
        -not [string]::IsNullOrWhiteSpace($action.Arguments)) { throw 'Unexpected Helper task. Specify the current -InstallRoot explicitly.' }
    $helper = [IO.Path]::GetFullPath($action.Execute)
    $runtime = Split-Path -Parent $helper
    if ((Split-Path -Leaf $runtime) -ine 'native-patch' -or (Split-Path -Leaf $helper) -ine 'CodexNativeQuotaPatch.next.exe' -or
        $runtime -ine [IO.Path]::GetFullPath($action.WorkingDirectory) -or -not [IO.File]::Exists($helper)) {
      throw 'Unexpected Helper task. Specify the current -InstallRoot explicitly.'
    }
    $InstallRoot = Split-Path -Parent $runtime
  }
}
$stagingRoot = Join-Path ([IO.Path]::GetTempPath()) ('codex-usage-card-' + [Guid]::NewGuid().ToString('N'))
$stagedArchive = Join-Path $stagingRoot $archiveName
$extractRoot = Join-Path $stagingRoot 'expanded'
$backupRoot = Join-Path $SkillRoot ('backups\' + [Guid]::NewGuid().ToString('N'))
$filesChanged = $false
$installed = $false
$relativeFiles = @(
  'SKILL.md',
  'agents\openai.yaml',
  'scripts\install.ps1',
  'scripts\doctor.ps1',
  'scripts\configure_network.ps1',
  'scripts\official_shortcuts.ps1',
  'scripts\uninstall.ps1',
  'assets\native-patch\CodexNativeQuotaPatch.cs',
  'assets\native-patch\CodexNativeQuotaPatch.next.exe',
  'assets\native-patch\native_patch.js'
)

try {
  New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null
  if ($PSCmdlet.ParameterSetName -eq 'Offline') {
    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) { throw 'Offline release archive was not found.' }
    Copy-Item -LiteralPath $ArchivePath -Destination $stagedArchive
  } else {
    $download = @{Uri=$archiveUrl; OutFile=$stagedArchive; UseBasicParsing=$true; TimeoutSec=30}
    if ($Proxy) { $download.Proxy = $Proxy }
    for ($attempt=1; $attempt -le 3; $attempt++) {
      try { Invoke-WebRequest @download; break }
      catch [Net.WebException], [Net.Http.HttpRequestException] {
        if ($attempt -eq 3) { throw }
        Start-Sleep -Milliseconds (500*$attempt)
      }
    }
  }

  $actualSha256 = (Get-FileHash -LiteralPath $stagedArchive -Algorithm SHA256).Hash
  if (-not [String]::Equals($actualSha256, $expectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
    throw ('Release archive hash mismatch. Expected {0}, received {1}.' -f $expectedSha256, $actualSha256)
  }

  Expand-Archive -LiteralPath $stagedArchive -DestinationPath $extractRoot
  $sourceRoot = Join-Path $extractRoot 'codex-usage-card'
  foreach ($relativePath in $relativeFiles) {
    $sourcePath = Join-Path $sourceRoot $relativePath
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
      throw ('Release archive is missing: {0}' -f $relativePath)
    }
  }

  foreach ($relativePath in $relativeFiles) {
    $destinationPath = Join-Path $SkillRoot $relativePath
    if (Test-Path -LiteralPath $destinationPath -PathType Leaf) {
      $savedPath = Join-Path $backupRoot $relativePath
      New-Item -ItemType Directory -Path (Split-Path -Parent $savedPath) -Force | Out-Null
      Copy-Item -LiteralPath $destinationPath -Destination $savedPath
    }
  }
  $filesChanged = $true
  foreach ($relativePath in $relativeFiles) {
    $sourcePath = Join-Path $sourceRoot $relativePath
    $destinationPath = Join-Path $SkillRoot $relativePath
    New-Item -ItemType Directory -Path (Split-Path -Parent $destinationPath) -Force | Out-Null
    Unblock-File -LiteralPath $sourcePath
    Copy-Item -LiteralPath $sourcePath -Destination $destinationPath -Force
  }

  & (Join-Path $SkillRoot 'scripts\install.ps1') `
    -InstallRoot $InstallRoot `
    -SkipTaskRegistration:$SkipTaskRegistration
  $installed = $true
  $backupModule = Join-Path $sourceRoot 'scripts\official_shortcuts.ps1'
  if ([IO.File]::ReadAllText($backupModule) -match '(?m)^function Limit-CodexBackups\s*\{') {
    . $backupModule
    try {
      if ([IO.Directory]::Exists($backupRoot)) { [IO.File]::WriteAllText((Join-Path $backupRoot '.complete'), '') }
      Limit-CodexBackups -InstallRoot $SkillRoot
    }
    catch { Write-Warning ('Older skill backups retained. ' + $_.Exception.Message) }
  }

  if ($legacySkillRoot -and (Test-Path -LiteralPath $legacySkillRoot -PathType Container)) {
    $legacyManifest = Join-Path $legacySkillRoot 'SKILL.md'
    if (Test-Path -LiteralPath $legacyManifest -PathType Leaf) {
      $legacyText = Get-Content -LiteralPath $legacyManifest -Raw
      if ($legacyText -notmatch '(?m)^name:\s*codex-quota-card-repair\s*$') {
        throw ('Legacy skill identity is unexpected: {0}' -f $legacySkillRoot)
      }
      foreach ($relativePath in $relativeFiles) {
        $legacyPath = Join-Path $legacySkillRoot $relativePath
        if (Test-Path -LiteralPath $legacyPath -PathType Leaf) {
          Remove-Item -LiteralPath $legacyPath -Force
        }
      }
      foreach ($relativeDirectory in @('assets\native-patch', 'assets', 'agents', 'scripts', '')) {
        $legacyDirectory = if ($relativeDirectory) {
          Join-Path $legacySkillRoot $relativeDirectory
        } else {
          $legacySkillRoot
        }
        if ((Test-Path -LiteralPath $legacyDirectory -PathType Container) -and
            @(Get-ChildItem -LiteralPath $legacyDirectory -Force).Count -eq 0) {
          Remove-Item -LiteralPath $legacyDirectory -Force
        }
      }
    }
  }
} catch {
  $installFailure = $_
  if ($filesChanged -and -not $installed) {
    try {
      foreach ($relativePath in $relativeFiles) {
        $savedPath = Join-Path $backupRoot $relativePath
        $destinationPath = Join-Path $SkillRoot $relativePath
        if (Test-Path -LiteralPath $savedPath -PathType Leaf) {
          Copy-Item -LiteralPath $savedPath -Destination $destinationPath -Force
        } elseif (Test-Path -LiteralPath $destinationPath -PathType Leaf) {
          Remove-Item -LiteralPath $destinationPath -Force
        }
      }
    } catch {
      throw ('Installation failed: {0}. Skill rollback also failed: {1}. Backup retained at {2}' -f $installFailure, $_, $backupRoot)
    }
  }
  throw $installFailure
} finally {
  if (Test-Path -LiteralPath $stagingRoot -PathType Container) {
    $resolvedTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $resolvedStaging = [IO.Path]::GetFullPath($stagingRoot)
    if (-not $resolvedStaging.StartsWith($resolvedTemp, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Refusing to remove a staging directory outside the system temp directory.'
    }
    Remove-Item -LiteralPath $resolvedStaging -Recurse -Force
  }
}
