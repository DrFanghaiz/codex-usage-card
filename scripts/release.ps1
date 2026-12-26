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
