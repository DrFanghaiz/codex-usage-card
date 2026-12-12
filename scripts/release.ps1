[CmdletBinding()]
param(
  [string]$Version,
  [string]$OutputDir,
  [switch]$UpdatePins,
  [switch]$Check,
  [string]$CompilerPath
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$helperCore = Join-Path $projectRoot 'native-patch\helper\CodexNativeQuotaPatch.Core.cs'
$helperSingle = Join-Path $projectRoot 'native-patch\CodexNativeQuotaPatch.cs'
$versionSource = if (Test-Path -LiteralPath $helperCore -PathType Leaf) { $helperCore } else { $helperSingle }

function Read-ProductVersion([string]$path) {
  $m = [regex]::Match([IO.File]::ReadAllText($path), '\bconst string ProductVersion = "(\d+\.\d+\.\d+)";')
  if (-not $m.Success) { throw "Missing ProductVersion in $path" }
  return $m.Groups[1].Value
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

$currentVersion = Read-ProductVersion $versionSource
$targetVersion = if ($Version) { $Version.TrimStart('v') } else { $currentVersion }
if ($targetVersion -notmatch '^\d+\.\d+\.\d+$') {
  throw "Invalid semantic version: $targetVersion (expected X.Y.Z)"
}

if (-not $OutputDir) {
  $OutputDir = Join-Path ([IO.Path]::GetTempPath()) ("codex-usage-card-release-v" + $targetVersion)
}
New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null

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
  if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
  $skillSource = Join-Path $projectRoot 'skills\codex-usage-card'
  Compress-Archive -Path $skillSource -DestinationPath $zipPath -CompressionLevel Optimal
  $zipInfo = Get-Item -LiteralPath $zipPath
  $zipSha = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToUpperInvariant()
  $helperSha = (Get-FileHash -LiteralPath (Join-Path $projectRoot 'skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe') -Algorithm SHA256).Hash.ToUpperInvariant()

  if ($UpdatePins) {
    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    $installerPath = Join-Path $projectRoot 'install.ps1'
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
    }
  }

  [PSCustomObject]@{
    Version      = $targetVersion
    ArchivePath  = $zipPath
    ArchiveBytes = $zipInfo.Length
    ArchiveSha   = $zipSha
    HelperSha    = $helperSha
    PinsUpdated  = [bool]$UpdatePins
  } | Format-List
} finally {
  Pop-Location
}
