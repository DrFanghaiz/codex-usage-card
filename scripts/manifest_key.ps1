#Requires -Version 7.4
using namespace System.Security.Cryptography
[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidateSet('Initialize','TestBackup','ShowRecoveryCode','Restore')][string]$Action,
  [Parameter(Mandatory)][ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')][string]$KeyId,
  [string]$BackupPath,
  [string]$ExpectedPublicKey,
  [securestring]$RecoveryCode
)
$ErrorActionPreference = 'Stop'
if (!$IsWindows) { throw 'This key store requires Windows DPAPI.' }
$store = Join-Path $env:LOCALAPPDATA "CodexUsageCard-Signing/$KeyId"
$private = Join-Path $store 'private.dpapi'
$recovery = Join-Path $store 'recovery.dpapi'
$pubFile = Join-Path $store 'public.txt'
$scope = [DataProtectionScope]::CurrentUser
function Write-NewBytes([string]$Path,[byte[]]$Data) {
  $file = [IO.File]::Open($Path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
  try { $file.Write($Data,0,$Data.Length); $file.Flush($true) } finally { $file.Dispose() }
}
if ($Action -eq 'ShowRecoveryCode') {
  if ([Console]::IsOutputRedirected -or [Console]::IsInputRedirected) { throw 'Use an interactive local console.' }
  $bytes = [ProtectedData]::Unprotect([IO.File]::ReadAllBytes($recovery),$null,$scope)
  try { [Console]::WriteLine([Text.Encoding]::UTF8.GetString($bytes)) } finally { [Array]::Clear($bytes) }
  return
}
if (!$BackupPath) { throw 'Specify -BackupPath for the encrypted PKCS#8 backup.' }
$backup = [IO.Path]::GetFullPath($BackupPath)
$repo = [IO.Path]::GetFullPath("$PSScriptRoot/..").TrimEnd('\') + '\'
if ($backup.StartsWith($repo,[StringComparison]::OrdinalIgnoreCase) -or
    $store.StartsWith($repo,[StringComparison]::OrdinalIgnoreCase)) { throw 'Keep key material outside the repository.' }
if ($Action -ne 'TestBackup' -and (Test-Path -LiteralPath $store)) { throw 'Key directory already exists. Refusing replacement.' }
$ec = [ECDsa]::Create([ECCurve+NamedCurves]::nistP256)
$copy = [ECDsa]::Create()
$secret = $null
$password = $null
try {
  if ($Action -eq 'Initialize') {
    if (Test-Path -LiteralPath $backup) { throw 'Refusing to overwrite an existing backup.' }
    $password = [Text.Encoding]::UTF8.GetBytes([Convert]::ToBase64String([RandomNumberGenerator]::GetBytes(32)))
    $pbe = [PbeParameters]::new([PbeEncryptionAlgorithm]::Aes256Cbc,[HashAlgorithmName]::SHA256,600000)
    $protected = $ec.ExportEncryptedPkcs8PrivateKey($password,$pbe)
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($backup))
    Write-NewBytes $backup $protected
    $ExpectedPublicKey = [Convert]::ToBase64String($ec.ExportSubjectPublicKeyInfo())
  } elseif ($Action -eq 'Restore') {
    if (!$ExpectedPublicKey) { throw 'Supply the trusted SPKI public key from the released Helper.' }
    if (!$RecoveryCode) { $RecoveryCode = Read-Host 'Recovery code' -AsSecureString }
    $password = [Text.Encoding]::UTF8.GetBytes([Net.NetworkCredential]::new('', $RecoveryCode).Password)
  } else {
    $password = [ProtectedData]::Unprotect([IO.File]::ReadAllBytes($recovery),$null,$scope)
    $ExpectedPublicKey = [IO.File]::ReadAllText($pubFile).Trim()
  }
  $encoded = [IO.File]::ReadAllBytes($backup)
  $read = 0
  $copy.ImportEncryptedPkcs8PrivateKey($password,$encoded,[ref]$read)
  $spki = $copy.ExportSubjectPublicKeyInfo()
  $public = [Convert]::ToBase64String($spki)
  if ($read -ne $encoded.Length -or $public -cne $ExpectedPublicKey -or
      $copy.ExportParameters($false).Curve.Oid.Value -ne '1.2.840.10045.3.1.7') { throw 'Backup does not match the expected P-256 key.' }
  if ($Action -ne 'TestBackup') {
    $secret = $copy.ExportPkcs8PrivateKey()
    [void][IO.Directory]::CreateDirectory($store)
    Write-NewBytes $recovery ([ProtectedData]::Protect($password,$null,$scope))
    Write-NewBytes $private ([ProtectedData]::Protect($secret,$null,$scope))
    Write-NewBytes $pubFile ([Text.Encoding]::ASCII.GetBytes($public))
    [Array]::Clear($secret)
  }
  $secret = [ProtectedData]::Unprotect([IO.File]::ReadAllBytes($private),$null,$scope)
  $ec.ImportPkcs8PrivateKey($secret,[ref]$read)
  $nonce = [RandomNumberGenerator]::GetBytes(32)
  $proof = $ec.SignData($nonce,[HashAlgorithmName]::SHA256)
  if (!$copy.VerifyData($nonce,$proof,[HashAlgorithmName]::SHA256)) { throw 'Signing and backup keys do not match.' }
  [pscustomobject]@{KeyId=$KeyId; PublicKey=$public; Fingerprint=[Convert]::ToHexString([SHA256]::HashData($spki)); BackupVerified=$true}
} finally {
  if ($secret) { [Array]::Clear($secret) }
  if ($password) { [Array]::Clear($password) }
  $copy.Dispose()
  $ec.Dispose()
}
