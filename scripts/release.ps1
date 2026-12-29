[CmdletBinding()]
param(
  [string]$Version,
  [string]$OutputDir,
  [switch]$UpdatePins,
  [switch]$Check,
  [string]$CompilerPath,
  [string]$ManifestOut,
  [long]$ManifestRevision = 0,
  [string]$PreviousManifestPath,
  [switch]$ManifestRequired,
  [switch]$SignManifest,
  [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')][string]$SigningKeyId = 'release-key-2026-01'
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
if ($SignManifest) {
  if ($Check -or !$UpdatePins) { throw 'Signed packaging requires -UpdatePins and cannot run with -Check.' }
  $signingStore = Join-Path $env:LOCALAPPDATA "CodexUsageCard-Signing/$SigningKeyId"
  $keyPath = Join-Path $signingStore 'private.dpapi'
  $publicKey = [IO.File]::ReadAllText((Join-Path $signingStore 'public.txt')).Trim()
  if (![IO.File]::Exists($keyPath)) { throw 'Signing key not configured for the current user.' }
  if (!$PreviousManifestPath -and !$ManifestRevision) {
    $ManifestRevision = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  }
}
$helperCore = Join-Path $projectRoot 'native-patch\helper\CodexNativeQuotaPatch.Core.cs'
$helperSingle = Join-Path $projectRoot 'native-patch\CodexNativeQuotaPatch.cs'
$versionSource = if (Test-Path -LiteralPath $helperCore -PathType Leaf) { $helperCore } else { $helperSingle }

function Read-ProductVersion([string]$path) {
  $m = [regex]::Match([IO.File]::ReadAllText($path), '\bconst string ProductVersion = "(\d+\.\d+\.\d+)";')
  if (-not $m.Success) { throw "Missing ProductVersion in $path" }
  return $m.Groups[1].Value
}

$currentVersion = Read-ProductVersion $versionSource
$targetVersion = if ($Version) { $Version -creplace '^v', '' } else { $currentVersion }
$parsedVersion = $null
# AssemblyFileVersion appends ".0" and stores four unsigned 16-bit fields.
if ($targetVersion.Length -gt 32 -or $targetVersion -cnotmatch '\A(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z' -or
    -not [version]::TryParse($targetVersion, [ref]$parsedVersion) -or $parsedVersion.Major -gt 65535 -or
    $parsedVersion.Minor -gt 65535 -or $parsedVersion.Build -gt 65535) {
  throw "Invalid semantic version: $targetVersion (expected X.Y.Z with each field from 0 to 65535)"
}
if ($targetVersion -cne $currentVersion -and ($Check -or -not $UpdatePins)) {
  throw "Requested v$targetVersion differs from Helper v$currentVersion. Use -UpdatePins to change the version before packaging."
}

if ($Check) {
  Push-Location -LiteralPath $projectRoot
  try {
    $syncArgs = @{ Check = $true }
    if ($CompilerPath) { $syncArgs.CompilerPath = $CompilerPath }
    & (Join-Path $projectRoot 'scripts\sync_and_verify.ps1') @syncArgs
    if ($LASTEXITCODE -ne 0) { throw 'sync_and_verify -Check failed.' }
    & npm run test:mirrors
    if ($LASTEXITCODE -ne 0) { throw 'test:mirrors failed.' }
    & npm run test:release-pins
    if ($LASTEXITCODE -ne 0) { throw 'test:release-pins failed.' }
    Write-Output ("Release check passed for v{0}." -f (Read-ProductVersion $versionSource))
  } finally {
    Pop-Location
  }
  return
}

if (-not $OutputDir) {
  $OutputDir = Join-Path ([IO.Path]::GetTempPath()) ("codex-usage-card-release-v" + $targetVersion)
}
$OutputDir = (New-Item -ItemType Directory -Path $OutputDir -Force).FullName
if ($SignManifest) {
  if (!$ManifestOut) { $ManifestOut = Join-Path $OutputDir 'codex-usage-card.update-manifest.json' }
  $ManifestOut = [IO.Path]::GetFullPath($ManifestOut)
  if (Test-Path -LiteralPath $ManifestOut) { throw 'Choose a fresh manifest output path. The existing signed file was preserved.' }
}

# Read the standalone installer's literal file list without executing the installer.
$installerPath = Join-Path $projectRoot 'install.ps1'
$parseErrors = $null
$installer = [Management.Automation.Language.Parser]::ParseFile($installerPath, [ref]$null, [ref]$parseErrors)
$manifest = $installer.FindAll({
  param($node)
  $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$relativeFiles'
}, $true)
if ($parseErrors.Count -or $manifest.Count -ne 1) { throw 'Cannot identify the file manifest in install.ps1.' }
$files = $manifest[0].Right.Expression.SafeGetValue()
if (-not $files -or ($files | Group-Object | Where-Object Count -gt 1)) { throw 'Empty or duplicate install manifest.' }

Push-Location -LiteralPath $projectRoot
try {
  if ($UpdatePins -and $targetVersion -cne $currentVersion) {
    $text = [IO.File]::ReadAllText($versionSource)
    $updated = [regex]::Replace(
      $text,
      '\bconst string ProductVersion = "\d+\.\d+\.\d+";',
      ('const string ProductVersion = "{0}";' -f $targetVersion),
      1
    )
    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($versionSource, $updated, $utf8NoBom)
    Write-Output ("Updated ProductVersion in {0} -> {1}" -f $versionSource, $targetVersion)
  }

  $syncArgs = @{}
  if ($CompilerPath) { $syncArgs.CompilerPath = $CompilerPath }
  & (Join-Path $projectRoot 'scripts\sync_and_verify.ps1') @syncArgs
  if ($LASTEXITCODE -ne 0) { throw 'sync_and_verify failed.' }

  $zipPath = Join-Path $OutputDir 'codex-usage-card.skill.zip'
  $skillSource = Join-Path $projectRoot 'skills\codex-usage-card'
  $candidate = Join-Path $OutputDir ([guid]::NewGuid().ToString('N') + '.tmp')
  Add-Type -AssemblyName System.IO.Compression,System.IO.Compression.FileSystem
  try {
    $archive = [IO.Compression.ZipFile]::Open($candidate, [IO.Compression.ZipArchiveMode]::Create)
    try {
      foreach ($relative in $files) {
        if ($relative -cnotmatch '\A(?:[A-Za-z0-9_][A-Za-z0-9_.-]*\\)*[A-Za-z0-9_][A-Za-z0-9_.-]*\z') {
          throw "Invalid install path: $relative"
        }
        $entry = 'codex-usage-card/' + $relative.Replace('\','/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, (Join-Path $skillSource $relative), $entry, [IO.Compression.CompressionLevel]::Optimal)
      }
    } finally { $archive.Dispose() }
    if ([IO.File]::Exists($zipPath)) {
      [IO.File]::Replace($candidate, $zipPath, [Management.Automation.Language.NullString]::Value)
    } else {
      [IO.File]::Move($candidate, $zipPath)
    }
  } finally {
    if ([IO.File]::Exists($candidate)) { [IO.File]::Delete($candidate) }
  }
  $zipInfo = Get-Item -LiteralPath $zipPath
  $zipSha = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToUpperInvariant()
  $helperSha = (Get-FileHash -LiteralPath (Join-Path $projectRoot 'skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe') -Algorithm SHA256).Hash.ToUpperInvariant()

  if ($UpdatePins) {
    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    $installerText = [IO.File]::ReadAllText($installerPath)
    $installerText = [regex]::Replace($installerText, "\`$releaseTag = 'v[^']+'", ("`$releaseTag = 'v{0}'" -f $targetVersion), 1)
    $installerText = [regex]::Replace($installerText, "\`$expectedSha256 = '[0-9A-Fa-f]{64}'", ("`$expectedSha256 = '{0}'" -f $zipSha), 1)
    [IO.File]::WriteAllText($installerPath, $installerText, $utf8NoBom)

    $readmePath = Join-Path $projectRoot 'README.md'
    $readmeText = [IO.File]::ReadAllText($readmePath)
    $readmeText = [regex]::Replace($readmeText, '以下安装命令对应 v\d+\.\d+\.\d+', ("以下安装命令对应 v{0}" -f $targetVersion), 1)
    $readmeText = [regex]::Replace(
      $readmeText,
      'raw\.githubusercontent\.com/DrFanghaiz/codex-usage-card/v\d+\.\d+\.\d+/install\.ps1',
      ("raw.githubusercontent.com/DrFanghaiz/codex-usage-card/v{0}/install.ps1" -f $targetVersion)
    )
    $readmeText = [regex]::Replace($readmeText, "--ref 'v\d+\.\d+\.\d+'", ("--ref 'v{0}'" -f $targetVersion), 1)
    [IO.File]::WriteAllText($readmePath, $readmeText, $utf8NoBom)

    $productPath = Join-Path $projectRoot 'PRODUCT.md'
    if (Test-Path -LiteralPath $productPath -PathType Leaf) {
      $productText = [IO.File]::ReadAllText($productPath)
      $productText = [regex]::Replace($productText, '当前发布版本为 v\d+\.\d+\.\d+', ("当前发布版本为 v{0}" -f $targetVersion), 1)
      $productText = [regex]::Replace($productText, 'docs/releases/v\d+\.\d+\.\d+\.md', ("docs/releases/v{0}.md" -f $targetVersion), 1)
      [IO.File]::WriteAllText($productPath, $productText, $utf8NoBom)
    }

    $releaseDocPath = Join-Path $projectRoot ("docs\releases\v{0}.md" -f $targetVersion)
    if (-not (Test-Path -LiteralPath $releaseDocPath -PathType Leaf)) {
      $template = @(
        ("# Codex Usage Card v{0}" -f $targetVersion),
        "",
        "## 更新内容",
        "",
        "- TODO: 补充本次发布说明。",
        "",
        "## 安装命令",
        "",
        '```powershell',
        ("`$installer = Join-Path `$env:TEMP 'install-codex-usage-card.ps1'; Invoke-WebRequest -UseBasicParsing 'https://raw.githubusercontent.com/DrFanghaiz/codex-usage-card/v{0}/install.ps1' -OutFile `$installer; Unblock-File -LiteralPath `$installer; & `$installer" -f $targetVersion),
        '```',
        "",
        "## 发布包校验",
        "",
        ("- Archive: ``codex-usage-card.skill.zip`` ({0} bytes)" -f $zipInfo.Length),
        ("- Archive SHA-256: ``{0}``" -f $zipSha),
        ("- Helper SHA-256: ``{0}``" -f $helperSha),
        ""
      ) -join "`n"
      [IO.File]::WriteAllText($releaseDocPath, $template, $utf8NoBom)
      Write-Output ("Created release notes scaffold: {0}" -f $releaseDocPath)
    } else {
      # A draft can be rebuilt after its change log has been edited. Only touch
      # the generated fields or their published Chinese equivalents.
      $notes = [IO.File]::ReadAllText($releaseDocPath)
      $notes = [regex]::Replace($notes, '(?m)^(- (?:Archive SHA-256:|安装包 SHA-256) `)[a-fA-F0-9]{64}(?=`)', ('${1}' + $zipSha))
      $notes = [regex]::Replace($notes, '(?m)^(- (?:Helper SHA-256:|后台助手 SHA-256) `)[a-fA-F0-9]{64}(?=`)', ('${1}' + $helperSha))
      $notes = [regex]::Replace($notes, '(?m)^(- Archive: `codex-usage-card\.skill\.zip` \()[0-9]+(?= bytes\))', ('${1}' + $zipInfo.Length))
      $notes = [regex]::Replace($notes, '(?m)^(- 安装包 `codex-usage-card\.skill\.zip` *（)[0-9,]+(?= 字节）)', ('${1}' + $zipInfo.Length.ToString('N0', [CultureInfo]::InvariantCulture)))
      [IO.File]::WriteAllText($releaseDocPath, $notes, $utf8NoBom)
    }
  }

  $installerSha = (Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash.ToUpperInvariant()

  if ($ManifestOut) {
    $manifestTool = Join-Path $projectRoot 'scripts\update_manifest.ps1'
    $genArgs = @{
      Action = 'Generate'
      LatestVersion = $targetVersion
      LatestArchivePath = $zipPath
      LatestInstallerPath = $installerPath
      OutputPath = $ManifestOut
    }
    if ($ManifestRevision -gt 0) { $genArgs.Revision = $ManifestRevision }
    if ($PreviousManifestPath) { $genArgs.PreviousManifestPath = $PreviousManifestPath }
    if ($ManifestRequired) { $genArgs.LatestRequired = $true }
    if (!$SignManifest) {
      & $manifestTool @genArgs | Out-Null
    } else {
      $stage = Join-Path $OutputDir ([guid]::NewGuid().ToString('N'))
      $unsigned = "$stage.unsigned.json"
      $signed = "$stage.signed.json"
      try {
        $genArgs.OutputPath = $unsigned
        & $manifestTool @genArgs | Out-Null
        & $manifestTool -Action Sign -ManifestPath $unsigned -PrivateKeyPath $keyPath -KeyId $SigningKeyId -OutputPath $signed | Out-Null
        $verified = & $manifestTool -Action Verify -SignedManifestPath $signed -PublicKeySpkiBase64 $publicKey
        if ($verified.LatestVersion -cne $targetVersion -or $verified.VerifiedKeyId -cne $SigningKeyId -or
            $verified.Payload.latest.archiveSha256 -cne $zipSha -or $verified.Payload.latest.installerSha256 -cne $installerSha) {
          throw 'Signed manifest does not match release files.'
        }
        $verifier = Join-Path $PSScriptRoot 'verify_manifest_helper.ps1'
        $helper = Join-Path $skillSource 'assets\native-patch\CodexNativeQuotaPatch.next.exe'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verifier -Helper $helper -Manifest $signed
        if ($LASTEXITCODE -ne 0) { throw 'The release Helper rejected this manifest.' }
        [IO.File]::Copy($signed, $ManifestOut, $false)
        Write-Output "Manifest signed by $SigningKeyId, revision $($verified.Revision), expires $($verified.Payload.expiresAt)"
      } finally {
        [IO.File]::Delete($unsigned)
        [IO.File]::Delete($signed)
      }
    }
  }

  [PSCustomObject]@{
    Version      = $targetVersion
    ArchivePath  = $zipPath
    ArchiveBytes = $zipInfo.Length
    ArchiveSha   = $zipSha
    InstallerSha = $installerSha
    HelperSha    = $helperSha
    PinsUpdated  = [bool]$UpdatePins
    ManifestOut  = if ($ManifestOut) { [IO.Path]::GetFullPath($ManifestOut) } else { $null }
  } | Format-List
} finally {
  Pop-Location
}
