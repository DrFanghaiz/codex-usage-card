#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$keys = Join-Path $PSScriptRoot '../scripts/manifest_key.ps1'
$tool = Join-Path $PSScriptRoot '../scripts/update_manifest.ps1'
$temp = [IO.Directory]::CreateTempSubdirectory('usage-card-signing-').FullName
$previous = $env:LOCALAPPDATA
try {
  $env:LOCALAPPDATA = $temp
  $name = 'isolated-key'
  $backup = Join-Path $temp 'recovery.p8'
  $created = & $keys -Action Initialize -KeyId $name -BackupPath $backup
  $local = Join-Path $temp "CodexUsageCard-Signing/$name"
  $before = (Get-FileHash -LiteralPath "$local/private.dpapi").Hash
  $refused = $false
  try { & $keys -Action Initialize -KeyId $name -BackupPath $backup } catch { $refused = $true }
  if (!$refused -or (Get-FileHash -LiteralPath "$local/private.dpapi").Hash -cne $before) { throw 'Existing key was replaced' }
  $tested = & $keys -Action TestBackup -KeyId $name -BackupPath $backup
  if (!$created.PublicKey -or $tested.PublicKey -cne $created.PublicKey) { throw 'Backup does not match signing key' }
  $raw = "$temp/payload.json"
  $signed = "$temp/envelope.json"
  & $tool -Action Generate -LatestVersion '9.9.9' -LatestArchiveSha256 ('A'*64) -LatestInstallerSha256 ('B'*64) -ValidDays 1 -OutputPath $raw | Out-Null
  & $tool -Action Sign -ManifestPath $raw -PrivateKeyPath "$local/private.dpapi" -KeyId $name -OutputPath $signed | Out-Null
  $verified = & $tool -Action Verify -SignedManifestPath $signed -PublicKeySpkiBase64 $created.PublicKey -WarningVariable expiry -WarningAction SilentlyContinue
  if ("$expiry" -notmatch 'manifest expires') { throw 'Missing expiry warning' }
  if ($verified.VerifiedKeyId -cne $name) { throw 'Local signing failed' }
  $code = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes("$local/recovery.dpapi"),$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
  $recovery = ConvertTo-SecureString -String ([Text.Encoding]::UTF8.GetString($code)) -AsPlainText -Force
  [Array]::Clear($code)
  $env:LOCALAPPDATA = Join-Path $temp 'restored'
  $restored = & $keys -Action Restore -KeyId $name -BackupPath $backup -ExpectedPublicKey $created.PublicKey -RecoveryCode $recovery
  if ($restored.Fingerprint -cne $created.Fingerprint) { throw 'Backup did not restore the same key' }
  # Package with the restored test key and the real verifier compiled with only that public key.
  . (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
  $repo = Split-Path -Parent $PSScriptRoot
  $project = Join-Path $temp 'fixture'
  $skill = Join-Path $project 'skills/codex-usage-card'
  foreach ($sub in @('scripts','native-patch/helper','docs/releases','skills/codex-usage-card/assets/native-patch')) {
    [void][IO.Directory]::CreateDirectory((Join-Path $project $sub))
  }
  foreach ($item in @('scripts/release.ps1','scripts/update_manifest.ps1','scripts/verify_manifest_helper.ps1','native-patch/helper/CodexNativeQuotaPatch.Core.cs')) {
    Copy-Item -LiteralPath (Join-Path $repo $item) -Destination (Join-Path $project $item)
  }
  [IO.File]::WriteAllText("$project/scripts/sync_and_verify.ps1",'$global:LASTEXITCODE=0')
  [IO.File]::WriteAllText("$project/README.md",'fixture')
  [IO.File]::WriteAllText("$project/install.ps1",('$relativeFiles = @("assets\native-patch\CodexNativeQuotaPatch.next.exe")' + [Environment]::NewLine +
    "`$releaseTag = 'v0.0.0'`n`$expectedSha256 = '$('0'*64)'`n"))
  $source = [IO.File]::ReadAllText("$repo/native-patch/CodexNativeQuotaPatch.cs")
  $fixtureKeys = "new[] { new TrustedManifestKey(`"$name`", ManifestAlgorithm, `"$($created.PublicKey)`", DateTimeOffset.MinValue, DateTimeOffset.MaxValue, false) };"
  $source = $source -creplace '(?s)(private static readonly TrustedManifestKey\[\] TrustedManifestKeys\s*=\s*).*?;', ('$1' + $fixtureKeys)
  [IO.File]::WriteAllText("$project/test.cs",$source)
  $compiler = Resolve-RoslynCsc
  $refs = 'System','System.Core','System.Management','System.Net.Http','System.Web.Extensions','System.Security','System.Runtime.Serialization','System.Xml' |
    ForEach-Object { "/reference:$env:WINDIR/Microsoft.NET/Framework64/v4.0.30319/$_.dll" }
  $exe = "$skill/assets/native-patch/CodexNativeQuotaPatch.next.exe"
  & $compiler /nologo /noconfig /codepage:65001 /target:winexe $refs "/out:$exe" "$project/test.cs"
  if ($LASTEXITCODE) { throw 'Test Helper build failed' }
  $dist = Join-Path $project 'dist'
  & "$project/scripts/release.ps1" -OutputDir $dist -UpdatePins -SignManifest -SigningKeyId $name -ManifestRequired | Out-Null
  $result = & $tool -Action Verify -SignedManifestPath "$dist/codex-usage-card.update-manifest.json" -PublicKeySpkiBase64 $created.PublicKey
  if (!$result.LatestRequired -or $result.Payload.latest.archiveSha256 -cne (Get-FileHash "$dist/codex-usage-card.skill.zip").Hash) {
    throw 'The signed policy must be bound to the actual package'
  }
  [IO.File]::WriteAllBytes($backup,[byte[]](1,2,3))
  $rejected = $false
  try { & $keys -Action TestBackup -KeyId $name -BackupPath $backup } catch { $rejected = $true }
  if (!$rejected) { throw 'Corrupt backup accepted' }
  Write-Output 'PASS DPAPI signing, no replacement, independent restore and damaged backup rejection'
} finally {
  $env:LOCALAPPDATA = $previous
  $root = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
  if ([IO.Path]::GetDirectoryName($temp) -eq $root.TrimEnd('\') -and [IO.Path]::GetFileName($temp) -like 'usage-card-signing-*') {
    [IO.Directory]::Delete($temp,$true)
  }
}
