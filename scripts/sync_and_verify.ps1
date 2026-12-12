[CmdletBinding()]
param(
  [switch]$Check,
  [switch]$CiCheck,
  [string]$CompilerPath
)

$ErrorActionPreference = 'Stop'
if ($CiCheck) { $Check = $true }
$projectRoot = Split-Path -Parent $PSScriptRoot
$helperSource = Join-Path $projectRoot 'native-patch/CodexNativeQuotaPatch.cs'
$assembler = Join-Path $projectRoot 'scripts/assemble_helper.mjs'
$helperName = 'CodexNativeQuotaPatch.next.exe'
$skill = 'skills/codex-usage-card'
$mirrors = [ordered]@{
  "$skill/assets/native-patch/CodexNativeQuotaPatch.cs" = $helperSource
  "$skill/scripts/doctor.ps1" = (Join-Path $projectRoot 'scripts/doctor_usage_card.ps1')
  "$skill/scripts/configure_network.ps1" = (Join-Path $projectRoot 'scripts/configure_network.ps1')
  "$skill/scripts/official_shortcuts.ps1" = (Join-Path $projectRoot 'scripts/official_shortcuts.ps1')
}

$binaryPaths = @("native-patch/$helperName", "$skill/assets/native-patch/$helperName")
if (-not $Check) {
  $targets = $binaryPaths | ForEach-Object { [IO.Path]::GetFullPath((Join-Path $projectRoot $_)) }
  $active = Get-Process -Name 'CodexNativeQuotaPatch.next' -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -in $targets }
  if ($active) { throw 'A Helper uses this checkout. Build in a separate worktree.' }
  & node $assembler
  if ($LASTEXITCODE -ne 0) { throw 'Helper source assembly failed.' }
}
& node $assembler --check
if ($LASTEXITCODE -ne 0) { throw 'Generated Helper sources do not match the modules.' }

if (-not $CompilerPath) {
  $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
  if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
    $CompilerPath = & $vswhere -latest -products '*' -find 'MSBuild/Current/Bin/Roslyn/csc.exe' | Select-Object -First 1
  }
}
if (-not $CompilerPath -or -not (Test-Path -LiteralPath $CompilerPath -PathType Leaf)) {
  throw 'Visual Studio Roslyn csc.exe was not found. Pass its path with -CompilerPath.'
}
$CompilerPath = (Resolve-Path -LiteralPath $CompilerPath).Path
$framework = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319'
$references = 'System.dll', 'System.Core.dll', 'System.Management.dll', 'System.Net.Http.dll', 'System.Web.Extensions.dll', 'System.Security.dll', 'System.Runtime.Serialization.dll', 'System.Xml.dll' |
  ForEach-Object { '/reference:' + (Join-Path $framework $_) }

$staging = Join-Path ([IO.Path]::GetTempPath()) ('codex-usage-card-build-' + [Guid]::NewGuid().ToString('N'))
$candidate = Join-Path $staging $helperName
$modular = Join-Path $staging 'modular.exe'
New-Item -ItemType Directory -Path $staging | Out-Null
Push-Location -LiteralPath $projectRoot
try {
  $options = '/nologo', '/noconfig', '/deterministic+', '/codepage:65001', '/target:winexe', '/optimize+', '/warnaserror+'
  $modules = @(Get-ChildItem -LiteralPath 'native-patch/helper' -Filter '*.cs' -File -Force | Sort-Object Name | ForEach-Object { $_.FullName })
  & $CompilerPath $options $references "/out:$modular" $modules
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $modular -PathType Leaf)) { throw 'Modular Helper compilation failed.' }

  # The distributed executable must be reproducible from the single source in the Skill.
  & $CompilerPath $options $references "/out:$candidate" $helperSource
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { throw 'Helper compilation failed.' }

  function Assert-HelperBinary([string]$Path, [string]$ExpectedVersion) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Missing Helper binary: $Path" }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $pe = [BitConverter]::ToInt32($bytes, 0x3c)
    if ([BitConverter]::ToUInt16($bytes, $pe + 92) -ne 2) { throw "Expected a windowless Windows executable: $Path" }
    $binaryVersion = (Get-Item -LiteralPath $Path).VersionInfo
    if (-not $ExpectedVersion -or $binaryVersion.ProductVersion -cne $ExpectedVersion -or $binaryVersion.FileVersion -cne ($ExpectedVersion + '.0')) {
      throw "Helper file metadata does not match the source version: $Path"
    }
  }

  $version = [regex]::Match([IO.File]::ReadAllText($helperSource), '\bconst string ProductVersion = "(\d+\.\d+\.\d+)";').Groups[1].Value
  Assert-HelperBinary $candidate $version
  if ($CiCheck) {
    Assert-HelperBinary "$skill/assets/native-patch/$helperName" $version
  } else {
    foreach ($path in $binaryPaths) { $mirrors[$path] = $candidate }
  }

  if (-not $Check) {
    npm run build
    if ($LASTEXITCODE -ne 0) { throw 'UI build failed.' }
    foreach ($path in $mirrors.Keys) { Copy-Item -LiteralPath $mirrors[$path] -Destination $path -Force }
  }
  npm run build:check
  if ($LASTEXITCODE -ne 0) { throw 'UI bundles do not match the source.' }
  foreach ($path in $mirrors.Keys) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or
      (Get-FileHash -LiteralPath $path).Hash -ne (Get-FileHash -LiteralPath $mirrors[$path]).Hash) {
      throw "Out of date: $path"
    }
  }
  Write-Output ('Verified Helper and bundle mirrors. Helper SHA-256 ' + (Get-FileHash -LiteralPath $candidate).Hash)
} finally {
  Pop-Location
  if (Test-Path -LiteralPath $modular) { Remove-Item -LiteralPath $modular }
  if (Test-Path -LiteralPath $candidate) { Remove-Item -LiteralPath $candidate }
  Remove-Item -LiteralPath $staging
}
