# Run the packaging script on a disposable project. No real pins, tags or installs.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$workspace = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).ProviderPath
$scratch = Join-Path $workspace '.runtime-test'
$root = Join-Path $scratch ('package-' + [guid]::NewGuid().ToString('N'))
$skill = Join-Path $root 'skills\codex-usage-card'
$dist = Join-Path $root 'output'
$script = Join-Path $root 'scripts\release.ps1'
$zip = Join-Path $dist 'codex-usage-card.skill.zip'
$files = @('SKILL.md','agents/openai.yaml','scripts/install.ps1','scripts/doctor.ps1','scripts/configure_network.ps1',
  'scripts/official_shortcuts.ps1','scripts/uninstall.ps1','assets/native-patch/CodexNativeQuotaPatch.cs',
  'assets/native-patch/CodexNativeQuotaPatch.next.exe','assets/native-patch/native_patch.js')
try {
  foreach ($folder in @('scripts','native-patch\helper','docs\releases','output')) {
    [void][IO.Directory]::CreateDirectory((Join-Path $root $folder))
  }
  foreach ($file in @('install.ps1','README.md','PRODUCT.md','scripts\release.ps1','native-patch\helper\CodexNativeQuotaPatch.Core.cs')) {
    Copy-Item -LiteralPath (Join-Path $workspace $file) -Destination (Join-Path $root $file)
  }
  # Compilation is covered separately. Use the actual bytes from the checked mirrors.
  [IO.File]::WriteAllText((Join-Path $root 'scripts\sync_and_verify.ps1'),'$global:LASTEXITCODE = 0')
  foreach ($file in $files) {
    $path = Join-Path $skill $file
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    Copy-Item -LiteralPath (Join-Path $workspace ('skills\codex-usage-card\' + $file)) -Destination $path
  }
  foreach ($extra in @('backups\old\SKILL.md','assets\native-patch\sync-config.json','scripts\debug.log')) {
    $path = Join-Path $skill $extra
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path,'synthetic, never ship')
  }
  $bad = @()
  $rejected = $false
  try { & $script -Version 'v0.0.1' -OutputDir $dist | Out-Null } catch { $rejected = $_.Exception.Message -like '*UpdatePins*' }
  if (-not $rejected -or [IO.File]::Exists($zip)) { $bad += 'mismatched version accepted' }
  & $script -OutputDir $dist -UpdatePins | Out-Null
  $archive = [IO.Compression.ZipFile]::OpenRead($zip)
  try {
    $names = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\','/') })
    $expected = @($files | ForEach-Object { 'codex-usage-card/' + $_ })
    if (Compare-Object $expected $names -CaseSensitive) { $bad += 'ZIP differs from the install manifest' }
    foreach ($entry in $archive.Entries) {
      $name = $entry.FullName.Replace('\','/')
      if ($name -cnotin $expected) { continue }
      $stream = $entry.Open()
      try { $actual = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash } finally { $stream.Dispose() }
      $original = Join-Path $root ('skills/' + $name)
      if ($actual -cne (Get-FileHash -LiteralPath $original).Hash) { $bad += "Changed bytes for $name" }
    }
  } finally { $archive.Dispose() }
  $digest = (Get-FileHash -LiteralPath $zip).Hash
  if (-not [IO.File]::ReadAllText((Join-Path $root 'install.ps1')).Contains($digest)) { $bad += 'archive pin mismatch' }
  $core = Join-Path $root 'native-patch\helper\CodexNativeQuotaPatch.Core.cs'
  $sourceHash = (Get-FileHash -LiteralPath $core).Hash
  foreach ($invalid in 'v3.7.012','v3.7.2147483648','v65536.7.1','v3.65536.1','v3.7.65536') {
    $rejected = $false
    try { & $script -Version $invalid -UpdatePins -OutputDir $dist | Out-Null }
    catch { $rejected = $_.Exception.Message -like '*Invalid semantic version*' }
    if (-not $rejected -or (Get-FileHash -LiteralPath $core).Hash -cne $sourceHash -or (Get-FileHash -LiteralPath $zip).Hash -cne $digest) {
      throw "Unsupported client or file version $invalid was not rejected before writing"
    }
  }
  # Rebuild the same draft from another directory, using a relative output path.
  $notes = (Get-ChildItem -LiteralPath (Join-Path $root 'docs\releases') -Filter '*.md').FullName
  [IO.File]::AppendAllText($notes, "`nKeep this change log entry.`n")
  [IO.File]::AppendAllText((Join-Path $skill 'SKILL.md'), "`nRevised draft`n")
  Push-Location -LiteralPath $scratch
  try { & $script -OutputDir (Join-Path (Split-Path -Leaf $root) 'output') -UpdatePins | Out-Null }
  finally { Pop-Location }
  $previous = $digest
  $digest = (Get-FileHash -LiteralPath $zip).Hash
  $updatedNotes = [IO.File]::ReadAllText($notes)
  if ($previous -eq $digest -or -not $updatedNotes.Contains($digest) -or
      -not $updatedNotes.Contains("($((Get-Item -LiteralPath $zip).Length) bytes)") -or
      -not $updatedNotes.Contains('Keep this change log entry.')) { $bad += 'stale draft after repackaging' }

  # Both installation stages run with disposable paths. No task or process access.
  function Get-CimInstance { param([string]$ClassName) if ($ClassName -ne 'Win32_Process') { throw $ClassName } }
  $deployed = Join-Path $root 'isolated runtime'
  $extracted = Join-Path $root 'isolated skill'
  & (Join-Path $root 'install.ps1') -ArchivePath $zip -SkillRoot $extracted -InstallRoot $deployed -SkipTaskRegistration | Out-Null
  foreach ($file in $files) {
    if ((Get-FileHash -LiteralPath (Join-Path $skill $file)).Hash -cne (Get-FileHash -LiteralPath (Join-Path $extracted $file)).Hash) {
      $bad += "Unexpected offline installation bytes for $file"
    }
  }
  $exe = 'native-patch\CodexNativeQuotaPatch.next.exe'
  if ((Get-FileHash -LiteralPath (Join-Path $deployed $exe)).Hash -cne (Get-FileHash -LiteralPath (Join-Path $skill ('assets\' + $exe))).Hash) {
    $bad += 'offline installation did not deploy the packaged Helper'
  }
  [IO.File]::Delete((Join-Path $skill 'scripts\doctor.ps1'))
  $rejected = $false
  try { & $script -OutputDir $dist | Out-Null } catch { $rejected = $true }
  if (-not $rejected -or -not [IO.File]::Exists($zip) -or (Get-FileHash -LiteralPath $zip).Hash -cne $digest) {
    $bad += 'incomplete build replaced a known-good archive'
  }
  if ($bad.Count) { throw ($bad -join ', ') }
  Write-Output "Release package passed: version, $($files.Count) files, exact bytes, pins, repackaging, offline install and failure recovery."
} finally {
  $resolved = (Resolve-Path -LiteralPath $root).ProviderPath
  if ($resolved -ne $root -or [IO.Path]::GetDirectoryName($resolved) -ne $scratch) { throw 'Unexpected package test path' }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
