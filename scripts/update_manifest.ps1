[CmdletBinding(SupportsShouldProcess)]
param(
  [Parameter(Mandatory)]
  [ValidateSet('Generate', 'Sign', 'Verify', 'Publish', 'Withdraw')]
  [string]$Action,

  [string]$Repo = 'DrFanghaiz/codex-usage-card',
  [string]$Branch = 'update-manifest',
  [string]$PolicyTag = 'required-policy',

  # Generate parameters
  [string]$LatestVersion,
  [string]$LatestArchivePath,
  [string]$LatestInstallerPath,
  [string]$LatestArchiveSha256,
  [string]$LatestInstallerSha256,
  [switch]$LatestRequired,
  [string]$MinimumVersion,
  [string]$MinimumArchivePath,
  [string]$MinimumInstallerPath,
  [string]$MinimumArchiveSha256,
  [string]$MinimumInstallerSha256,
  [long]$Revision = 0,
  [string]$PreviousManifestPath,
  [int]$ValidDays = 30,

  # Sign / Verify / Publish / Withdraw parameters
  [string]$ManifestPath,
  [string]$SignedManifestPath,
  [string]$PrivateKeyPath,
  [string]$KeyId,
  [switch]$AppendSignature,
  [string[]]$PublicKeySpkiBase64,
  [string[]]$RevokedKeyIds,
  [long]$MinRevision = 0,
  [string]$Tag,
  [string]$OutputPath
)

$ErrorActionPreference = 'Stop'

$EnvelopeSchema = 'codex-usage-card.signed-manifest.v1'
$PayloadSchema = 'codex-usage-card.update-manifest.v1'
$AlgorithmName = 'ECDSA-P256-SHA256'
$MarkerAsset = 'codex-usage-card.required-update.txt'
$ManifestAsset = 'codex-usage-card.update-manifest.json'
$ManifestBranchPath = 'update-manifest.json'
$P256SpkiPrefix = [byte[]]@(
  0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
  0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04
)
$EccPublicHeader = [byte[]]@(0x45, 0x43, 0x53, 0x31, 0x20, 0x00, 0x00, 0x00)
$Utf8NoBom = [Text.UTF8Encoding]::new($false)

function Assert-ValidVersion([string]$raw) {
  $clean = if ($raw) { $raw -creplace '^v', '' } else { '' }
  $v = $null
  if ($clean.Length -gt 32 -or $clean -cnotmatch '\A(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z' -or
      -not [version]::TryParse($clean, [ref]$v)) {
    throw "Invalid semantic version: $raw"
  }
  return $clean
}

function Assert-ValidSha256([string]$raw, [string]$label) {
  if (-not $raw -or $raw -cnotmatch '\A[0-9a-fA-F]{64}\z') {
    throw "Invalid SHA-256 for ${label}: $raw"
  }
  return $raw.ToUpperInvariant()
}

function Get-BytesSha256([byte[]]$bytes) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return ([BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')) }
  finally { $sha.Dispose() }
}

function Parse-InstallerPins([string]$scriptText, [string]$expectedTag) {
  $tagMatches = [regex]::Matches($scriptText, '^[ \t]*\$releaseTag[ \t]*=.*$', [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::Multiline)
  $pinMatches = [regex]::Matches($scriptText, '^[ \t]*\$expectedSha256[ \t]*=.*$', [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::Multiline)
  if ($tagMatches.Count -ne 1 -or $pinMatches.Count -ne 1) {
    throw "install.ps1 must contain exactly one `$releaseTag and one `$expectedSha256 pin."
  }
  $tagVal = [regex]::Match($tagMatches[0].Value, '=[ \t]*([''"])([^''"\r\n]+)\1[ \t]*\r?$')
  $pinVal = [regex]::Match($pinMatches[0].Value, '=[ \t]*([''"])([0-9a-fA-F]{64})\1[ \t]*\r?$')
  if (-not $tagVal.Success -or $tagVal.Groups[2].Value -cne $expectedTag) {
    throw "install.ps1 `$releaseTag pin ($($tagVal.Groups[2].Value)) does not match $expectedTag."
  }
  if (-not $pinVal.Success) {
    throw "install.ps1 `$expectedSha256 pin is invalid."
  }
  return $pinVal.Groups[2].Value.ToUpperInvariant()
}

function Resolve-ReleaseEntry([string]$verRaw, [string]$archivePath, [string]$installerPath, [string]$archiveSha, [string]$installerSha, [bool]$includeRequired, [bool]$isRequired) {
  $ver = Assert-ValidVersion $verRaw
  $expectedTag = "v$ver"
  $resolvedArchiveSha = if ($archiveSha) { Assert-ValidSha256 $archiveSha "$expectedTag archiveSha256" } else { $null }
  $resolvedInstallerSha = if ($installerSha) { Assert-ValidSha256 $installerSha "$expectedTag installerSha256" } else { $null }

  if ($archivePath) {
    if (-not [IO.File]::Exists($archivePath)) { throw "Archive file not found: $archivePath" }
    $actualArchiveSha = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($resolvedArchiveSha -and $resolvedArchiveSha -cne $actualArchiveSha) {
      throw "Archive SHA-256 mismatch for ${expectedTag}: actual $actualArchiveSha vs supplied $resolvedArchiveSha"
    }
    $resolvedArchiveSha = $actualArchiveSha
  }

  if ($installerPath) {
    if (-not [IO.File]::Exists($installerPath)) { throw "Installer script not found: $installerPath" }
    $instBytes = [IO.File]::ReadAllBytes($installerPath)
    $actualInstallerSha = Get-BytesSha256 $instBytes
    if ($resolvedInstallerSha -and $resolvedInstallerSha -cne $actualInstallerSha) {
      throw "Installer SHA-256 mismatch for ${expectedTag}: actual $actualInstallerSha vs supplied $resolvedInstallerSha"
    }
    $resolvedInstallerSha = $actualInstallerSha
    $scriptText = [Text.Encoding]::UTF8.GetString($instBytes)
    $pinnedArchiveSha = Parse-InstallerPins $scriptText $expectedTag
    if ($resolvedArchiveSha -and $resolvedArchiveSha -cne $pinnedArchiveSha) {
      throw "Three-way integrity mismatch for ${expectedTag}: install.ps1 expectedSha256 ($pinnedArchiveSha) != archive SHA-256 ($resolvedArchiveSha)"
    }
    $resolvedArchiveSha = $pinnedArchiveSha
  }

  if (-not $resolvedArchiveSha) { throw "Missing archiveSha256 (or ArchivePath/InstallerPath) for $expectedTag." }
  if (-not $resolvedInstallerSha) { throw "Missing installerSha256 (or InstallerPath) for $expectedTag." }

  $entry = [ordered]@{
    version = $ver
    releaseUrl = "https://github.com/$Repo/releases/tag/$expectedTag"
    archiveSha256 = $resolvedArchiveSha
    installerSha256 = $resolvedInstallerSha
  }
  if ($includeRequired) { $entry.required = $isRequired }
  return $entry
}

function Read-ManifestRevision([string]$path) {
  if (-not [IO.File]::Exists($path)) { throw "Previous manifest not found: $path" }
  $doc = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8))
  if ($doc.schema -ceq $EnvelopeSchema -and $doc.payloadBase64) {
    $payloadText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$doc.payloadBase64))
    $doc = ConvertFrom-Json -InputObject $payloadText
  }
  if ($doc.schema -cne $PayloadSchema -or -not ($doc.revision -is [int] -or $doc.revision -is [long]) -or [long]$doc.revision -lt 1) {
    throw "Invalid previous manifest at $path"
  }
  return [long]$doc.revision
}

function Read-PrivateKeyPkcs8([string]$path) {
  if (-not [IO.File]::Exists($path)) { throw "Private key file not found: $path" }
  if ([IO.Path]::GetExtension($path) -eq '.dpapi') {
    Add-Type -AssemblyName System.Security
    return ,([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($path),$null,[Security.Cryptography.DataProtectionScope]::CurrentUser))
  }
  $raw = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8).Trim()
  if ($raw -match '-----BEGIN PRIVATE KEY-----') {
    $inner = ($raw -replace '-----BEGIN PRIVATE KEY-----', '' -replace '-----END PRIVATE KEY-----', '' -replace '\s+', '')
    return ,([Convert]::FromBase64String($inner))
  }
  return ,([Convert]::FromBase64String(($raw -replace '\s+', '')))
}

function Sign-P256Sha256([byte[]]$pkcs8Der, [byte[]]$payloadBytes) {
  if ($PSVersionTable.PSVersion.Major -ge 7) {
    $ec = [Security.Cryptography.ECDsa]::Create()
    try {
      $read = 0
      $ec.ImportPkcs8PrivateKey($pkcs8Der, [ref]$read)
      return ,($ec.SignData($payloadBytes, [Security.Cryptography.HashAlgorithmName]::SHA256))
    } finally { $ec.Dispose() }
  } else {
    Add-Type -AssemblyName System.Core
    $key = [Security.Cryptography.CngKey]::Import($pkcs8Der, [Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob)
    try {
      $ec = New-Object Security.Cryptography.ECDsaCng($key)
      try {
        $ec.HashAlgorithm = [Security.Cryptography.CngAlgorithm]::Sha256
        return ,($ec.SignData($payloadBytes))
      } finally { $ec.Dispose() }
    } finally { $key.Dispose() }
  }
}

function Verify-P256Sha256([string]$spkiB64, [byte[]]$payloadBytes, [byte[]]$sigBytes) {
  if (-not $spkiB64 -or $sigBytes.Length -ne 64) { return $false }
  $clean = ($spkiB64 -replace '-----BEGIN PUBLIC KEY-----', '' -replace '-----END PUBLIC KEY-----', '' -replace '\s+', '')
  $spki = [Convert]::FromBase64String($clean)
  if ($spki.Length -ne ($P256SpkiPrefix.Length + 64)) { return $false }
  for ($i = 0; $i -lt $P256SpkiPrefix.Length; $i++) {
    if ($spki[$i] -ne $P256SpkiPrefix[$i]) { return $false }
  }
  if ($PSVersionTable.PSVersion.Major -ge 7) {
    $ec = [Security.Cryptography.ECDsa]::Create()
    try {
      $read = 0
      $ec.ImportSubjectPublicKeyInfo($spki, [ref]$read)
      return $ec.VerifyData($payloadBytes, $sigBytes, [Security.Cryptography.HashAlgorithmName]::SHA256)
    } finally { $ec.Dispose() }
  } else {
    Add-Type -AssemblyName System.Core
    $blob = [byte[]]::new($EccPublicHeader.Length + 64)
    [Buffer]::BlockCopy($EccPublicHeader, 0, $blob, 0, $EccPublicHeader.Length)
    [Buffer]::BlockCopy($spki, $P256SpkiPrefix.Length, $blob, $EccPublicHeader.Length, 64)
    $key = [Security.Cryptography.CngKey]::Import($blob, [Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob)
    try {
      $ec = New-Object Security.Cryptography.ECDsaCng($key)
      try {
        $ec.HashAlgorithm = [Security.Cryptography.CngAlgorithm]::Sha256
        return $ec.VerifyData($payloadBytes, $sigBytes)
      } finally { $ec.Dispose() }
    } finally { $key.Dispose() }
  }
}

function Verify-SignedManifestFile([string]$path, [string[]]$pubKeys, [string[]]$revoked, [long]$minRev) {
  if (-not $pubKeys -or $pubKeys.Count -eq 0) { throw 'A trusted -PublicKeySpkiBase64 is required to verify a signed manifest.' }
  if (-not [IO.File]::Exists($path)) { throw "Signed manifest not found: $path" }
  $rawBytes = [IO.File]::ReadAllBytes($path)
  if ($rawBytes.Length -eq 0 -or $rawBytes.Length -gt 65536) { throw "Signed manifest size out of bounds ($($rawBytes.Length) bytes)." }
  $rawText = [Text.Encoding]::UTF8.GetString($rawBytes)
  $env = ConvertFrom-Json -InputObject $rawText
  if ($env.schema -cne $EnvelopeSchema -or -not $env.payloadBase64 -or -not $env.signatures) {
    throw 'Invalid signed manifest envelope.'
  }
  $payloadBytes = [Convert]::FromBase64String([string]$env.payloadBase64)
  $sigs = @($env.signatures)
  if ($sigs.Count -lt 1 -or $sigs.Count -gt 8) { throw 'Invalid signature count.' }

  $matchedKeyId = $null
  if ($pubKeys -and $pubKeys.Count -gt 0) {
    foreach ($sig in $sigs) {
      if ($sig.algorithm -cne $AlgorithmName) { continue }
      if ($revoked -and ($revoked -ccontains [string]$sig.keyId)) { continue }
      $sigBytes = [Convert]::FromBase64String([string]$sig.signatureBase64)
      foreach ($pk in $pubKeys) {
        if (Verify-P256Sha256 $pk $payloadBytes $sigBytes) {
          $matchedKeyId = [string]$sig.keyId
          break
        }
      }
      if ($matchedKeyId) { break }
    }
    if (-not $matchedKeyId) { throw 'Manifest signature verification failed against supplied public key(s).' }
  }

  $jsonOptions = @{}
  if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOptions.DateKind = 'String' }
  $payload = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($payloadBytes)) @jsonOptions
  if ($payload.schema -cne $PayloadSchema -or $payload.schemaVersion -ne 1) { throw 'Invalid manifest payload schema.' }
  $rev = [long]$payload.revision
  if ($rev -lt 1 -or ($minRev -gt 0 -and $rev -lt $minRev)) {
    throw "Manifest revision $rev violates minimum revision $minRev."
  }
  $now = [DateTimeOffset]::UtcNow
  # Older PowerShell 7 may materialize a local DateTime. Casting it to text first would discard its offset.
  $notBefore = if ($payload.notBefore -is [datetime]) { [DateTimeOffset]$payload.notBefore } else {
    [DateTimeOffset]::Parse([string]$payload.notBefore, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
  }
  $expiresAt = if ($payload.expiresAt -is [datetime]) { [DateTimeOffset]$payload.expiresAt } else {
    [DateTimeOffset]::Parse([string]$payload.expiresAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
  }
  if ($notBefore -gt $expiresAt -or ($expiresAt - $notBefore).TotalDays -gt 90) { throw 'Invalid manifest validity window.' }
  if ($now -lt $notBefore -or $now -gt $expiresAt) { throw "Manifest is outside its validity window ($($payload.notBefore) .. $($payload.expiresAt))." }
  if ($expiresAt -le $now.AddDays(7)) {
    Write-Warning "Update manifest expires at $($expiresAt.UtcDateTime.ToString('u')). Renew with a higher revision and the original release assets."
  }

  $latestVer = Assert-ValidVersion ([string]$payload.latest.version)
  if ([string]$payload.latest.releaseUrl -cne "https://github.com/$Repo/releases/tag/v$latestVer") { throw 'Invalid latest.releaseUrl.' }
  [void](Assert-ValidSha256 ([string]$payload.latest.archiveSha256) 'latest.archiveSha256')
  [void](Assert-ValidSha256 ([string]$payload.latest.installerSha256) 'latest.installerSha256')
  if ($payload.latest.required -isnot [bool]) { throw 'latest.required must be boolean.' }

  $minVer = $null
  if ($null -ne $payload.minimumRequired) {
    $minVer = Assert-ValidVersion ([string]$payload.minimumRequired.version)
    if ([string]$payload.minimumRequired.releaseUrl -cne "https://github.com/$Repo/releases/tag/v$minVer") { throw 'Invalid minimumRequired.releaseUrl.' }
    $minZip = Assert-ValidSha256 ([string]$payload.minimumRequired.archiveSha256) 'minimumRequired.archiveSha256'
    $minInst = Assert-ValidSha256 ([string]$payload.minimumRequired.installerSha256) 'minimumRequired.installerSha256'
    if ([version]$minVer -gt [version]$latestVer) { throw 'minimumRequired.version exceeds latest.version.' }
    if ($minVer -ceq $latestVer -and ($minZip -cne $payload.latest.archiveSha256.ToUpperInvariant() -or $minInst -cne $payload.latest.installerSha256.ToUpperInvariant())) {
      throw 'minimumRequired digests conflict with latest digests.'
    }
  }

  return [pscustomobject]@{
    Schema = $payload.schema
    Revision = $rev
    LatestVersion = $latestVer
    LatestRequired = [bool]$payload.latest.required
    MinimumRequiredVersion = $minVer
    VerifiedKeyId = $matchedKeyId
    SignatureCount = $sigs.Count
    EnvelopeSha256 = Get-BytesSha256 $rawBytes
    Payload = $payload
  }
}

function Publish-DualRoute([string]$signedPath, [string]$repoName, [string]$branchName, [string]$policyTagName, $verified) {
  $localBytes = [IO.File]::ReadAllBytes($signedPath)
  $expectedSha = Get-BytesSha256 $localBytes
  if ($verified.EnvelopeSha256 -cne $expectedSha) { throw 'Signed manifest changed after verification.' }
  $contentB64 = [Convert]::ToBase64String($localBytes)

  # Check the exact bytes published at each tag, not a local checkout or line-normalized stdout.
  foreach ($entry in @($verified.Payload.latest, $verified.Payload.minimumRequired)) {
    if ($null -eq $entry) { continue }
    $releaseTag = "v$($entry.version)"
    $meta = & gh api "repos/$repoName/releases/tags/$releaseTag"
    if ($LASTEXITCODE -ne 0) { throw "Could not verify release $releaseTag." }
    $release = $meta | ConvertFrom-Json
    $packages = @($release.assets | Where-Object { $_.name -ceq 'codex-usage-card.skill.zip' -and $_.state -ceq 'uploaded' })
    if ($release.tag_name -cne $releaseTag -or $release.draft -or $release.prerelease -or $packages.Count -ne 1 -or
        $packages[0].digest -ine "sha256:$($entry.archiveSha256)") { throw "Manifest does not match release $releaseTag." }
    $file = & gh api "repos/$repoName/contents/install.ps1?ref=$releaseTag"
    if ($LASTEXITCODE -ne 0) { throw "Could not verify installer for $releaseTag." }
    $installerBytes = [Convert]::FromBase64String([string]($file | ConvertFrom-Json).content)
    if ((Get-BytesSha256 $installerBytes) -ine $entry.installerSha256 -or
        (Parse-InstallerPins ($Utf8NoBom.GetString($installerBytes)) $releaseTag) -ine $entry.archiveSha256) {
      throw "Signed installer digest or pin mismatch for $releaseTag."
    }
  }

  # 1. Ensure dedicated update branch exists, then PUT update-manifest.json on that branch.
  $branchExists = $false
  $existingSha = $null
  $existingCheck = & gh api "repos/$repoName/contents/${ManifestBranchPath}?ref=$branchName" 2>$null
  if ($LASTEXITCODE -eq 0 -and $existingCheck) {
    $branchExists = $true
    $existingObj = $existingCheck | ConvertFrom-Json
    $existingSha = [string]$existingObj.sha
    $prior = $Utf8NoBom.GetString([Convert]::FromBase64String([string]$existingObj.content)) | ConvertFrom-Json
    $oldPayload = $Utf8NoBom.GetString([Convert]::FromBase64String([string]$prior.payloadBase64)) | ConvertFrom-Json
    if ($verified.Revision -lt [long]$oldPayload.revision -or
        ($verified.Revision -eq [long]$oldPayload.revision -and $prior.payloadBase64 -cne ($Utf8NoBom.GetString($localBytes) | ConvertFrom-Json).payloadBase64)) {
      throw 'Refusing to replace a newer or conflicting published revision.'
    }
  } else {
    $refCheck = & gh api "repos/$repoName/git/ref/heads/$branchName" 2>$null
    if ($LASTEXITCODE -eq 0 -and $refCheck) {
      $branchExists = $true
    }
  }

  $stage = Join-Path ([IO.Path]::GetTempPath()) ('codex-manifest-pub-' + [Guid]::NewGuid().ToString('N'))
  [IO.Directory]::CreateDirectory($stage) | Out-Null
  try {
    if (-not $branchExists) {
      $repoInfo = (& gh api "repos/$repoName") | ConvertFrom-Json
      if ($LASTEXITCODE -ne 0) { throw "Could not query repository $repoName." }
      $defaultBranch = [string]$repoInfo.default_branch
      $headRef = (& gh api "repos/$repoName/git/ref/heads/$defaultBranch") | ConvertFrom-Json
      if ($LASTEXITCODE -ne 0) { throw "Could not resolve default branch $defaultBranch." }
      $refBodyFile = Join-Path $stage 'create-ref.json'
      [IO.File]::WriteAllText($refBodyFile, (@{ ref = "refs/heads/$branchName"; sha = [string]$headRef.object.sha } | ConvertTo-Json -Compress), $Utf8NoBom)
      & gh api --method POST "repos/$repoName/git/refs" --input $refBodyFile | Out-Null
      if ($LASTEXITCODE -ne 0) { throw "Could not create update manifest branch $branchName." }
    }

    $putPayload = [ordered]@{
      message = "Publish signed update manifest"
      content = $contentB64
      branch = $branchName
    }
    if ($existingSha) { $putPayload.sha = $existingSha }
    $putBodyFile = Join-Path $stage 'put-manifest.json'
    [IO.File]::WriteAllText($putBodyFile, ($putPayload | ConvertTo-Json -Compress), $Utf8NoBom)
    & gh api --method PUT "repos/$repoName/contents/$ManifestBranchPath" --input $putBodyFile | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not publish $ManifestBranchPath to branch $branchName." }

    # 2. Upload the exact same signed manifest to required-policy fixed asset.
    $assetFile = Join-Path $stage $ManifestAsset
    [IO.File]::WriteAllBytes($assetFile, $localBytes)
    $tags = & gh release list --repo $repoName --limit 1000 --json tagName --jq '.[].tagName'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect releases for policy tag.' }
    if ($tags -ccontains $policyTagName) {
      & gh release upload $policyTagName $assetFile --repo $repoName --clobber
    } else {
      & gh release create $policyTagName $assetFile --repo $repoName --prerelease --latest=false --title 'Required update policy' --notes 'Update policy and signed manifest for Codex Usage Card. Not an installer.'
    }
    if ($LASTEXITCODE -ne 0) { throw "Could not upload $ManifestAsset to release $policyTagName." }

    # 3. Dual-route readback verification (Official Raw branch + Official Releases policy asset).
    $rawLines = & gh api "repos/$repoName/contents/${ManifestBranchPath}?ref=$branchName" -H 'Accept: application/vnd.github.raw+json'
    if ($LASTEXITCODE -ne 0) { throw "Raw branch readback failed for $branchName/$ManifestBranchPath." }
    $rawReadText = if ($rawLines -is [array]) { $rawLines -join "`n" } else { [string]$rawLines }
    $rawReadSha = Get-BytesSha256 ($Utf8NoBom.GetBytes($rawReadText.TrimEnd("`r", "`n")))
    $localTrimSha = Get-BytesSha256 ($Utf8NoBom.GetBytes(($Utf8NoBom.GetString($localBytes)).TrimEnd("`r", "`n")))
    if ($rawReadSha -cne $localTrimSha) {
      throw "Raw branch readback SHA-256 mismatch ($rawReadSha != $localTrimSha)."
    }

    $verifyDir = Join-Path $stage 'readback'
    [IO.Directory]::CreateDirectory($verifyDir) | Out-Null
    & gh release download $policyTagName --repo $repoName --pattern $ManifestAsset --dir $verifyDir
    if ($LASTEXITCODE -ne 0) { throw "Release policy asset readback failed for $policyTagName/$ManifestAsset." }
    $downloaded = Join-Path $verifyDir $ManifestAsset
    if (-not [IO.File]::Exists($downloaded)) { throw 'Downloaded policy manifest asset missing.' }
    $assetReadSha = Get-BytesSha256 ([IO.File]::ReadAllBytes($downloaded))
    if ($assetReadSha -cne $expectedSha) {
      throw "Release policy asset readback SHA-256 mismatch ($assetReadSha != $expectedSha)."
    }

    return [pscustomobject]@{
      Published = $true
      Branch = $branchName
      PolicyTag = $policyTagName
      EnvelopeSha256 = $expectedSha
      RawReadbackVerified = $true
      ReleaseAssetReadbackVerified = $true
    }
  } finally {
    if ([IO.Directory]::Exists($stage)) { Remove-Item -LiteralPath $stage -Recurse -Force }
  }
}

switch ($Action) {
  'Generate' {
    if (-not $OutputPath) { throw '-OutputPath is required for Generate.' }
    if ($ValidDays -lt 1 -or $ValidDays -gt 90) { throw '-ValidDays must be between 1 and 90.' }
    $prevRev = 0L
    if ($PreviousManifestPath) { $prevRev = Read-ManifestRevision $PreviousManifestPath }
    $nextRev = if ($Revision -gt 0) { $Revision } else { $prevRev + 1L }
    if ($prevRev -gt 0 -and $nextRev -le $prevRev) {
      throw "Revision $nextRev must be strictly greater than previous revision $prevRev."
    }

    $latest = Resolve-ReleaseEntry $LatestVersion $LatestArchivePath $LatestInstallerPath $LatestArchiveSha256 $LatestInstallerSha256 $true ([bool]$LatestRequired)
    $minimum = $null
    if ($MinimumVersion) {
      $minimum = Resolve-ReleaseEntry $MinimumVersion $MinimumArchivePath $MinimumInstallerPath $MinimumArchiveSha256 $MinimumInstallerSha256 $false $false
      if ([version]$minimum.version -gt [version]$latest.version) {
        throw "MinimumVersion ($($minimum.version)) cannot exceed LatestVersion ($($latest.version))."
      }
      if ($minimum.version -ceq $latest.version -and
          ($minimum.archiveSha256 -cne $latest.archiveSha256 -or $minimum.installerSha256 -cne $latest.installerSha256)) {
        throw 'MinimumVersion digests disagree with LatestVersion digests.'
      }
    }

    $now = [DateTimeOffset]::UtcNow
    $payload = [ordered]@{
      schema = $PayloadSchema
      schemaVersion = 1
      revision = $nextRev
      publishedAt = $now.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
      notBefore = $now.AddMinutes(-5).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
      expiresAt = $now.AddMinutes(-5).AddDays($ValidDays).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
      latest = $latest
      minimumRequired = $minimum
    }
    $json = $payload | ConvertTo-Json -Depth 6 -Compress
    $outDir = Split-Path -Parent ([IO.Path]::GetFullPath($OutputPath))
    if ($outDir -and -not [IO.Directory]::Exists($outDir)) { [IO.Directory]::CreateDirectory($outDir) | Out-Null }
    [IO.File]::WriteAllText($OutputPath, $json, $Utf8NoBom)
    [pscustomobject]@{
      Action = 'Generate'
      OutputPath = [IO.Path]::GetFullPath($OutputPath)
      Revision = $nextRev
      LatestVersion = $latest.version
      MinimumRequiredVersion = if ($minimum) { $minimum.version } else { $null }
    }
  }

  'Sign' {
    if (-not $ManifestPath) { throw '-ManifestPath is required for Sign.' }
    if (-not $PrivateKeyPath) { throw '-PrivateKeyPath is required for Sign.' }
    if (-not $KeyId -or $KeyId.Length -gt 64) { throw 'A valid -KeyId (1..64 chars) is required for Sign.' }
    if (-not $OutputPath) { throw '-OutputPath is required for Sign.' }
    if (-not [IO.File]::Exists($ManifestPath)) { throw "Manifest file not found: $ManifestPath" }

    $signatures = New-Object System.Collections.Generic.List[object]
    $payloadBytes = $null
    $payloadBase64 = $null

    if ($AppendSignature) {
      $existingEnv = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($ManifestPath, [Text.Encoding]::UTF8))
      if ($existingEnv.schema -cne $EnvelopeSchema -or -not $existingEnv.payloadBase64) {
        throw '-AppendSignature requires an existing signed manifest envelope.'
      }
      $payloadBase64 = [string]$existingEnv.payloadBase64
      $payloadBytes = [Convert]::FromBase64String($payloadBase64)
      foreach ($s in @($existingEnv.signatures)) {
        if ([string]$s.keyId -cne $KeyId) {
          $signatures.Add([ordered]@{ keyId = [string]$s.keyId; algorithm = [string]$s.algorithm; signatureBase64 = [string]$s.signatureBase64 })
        }
      }
    } else {
      $payloadBytes = [IO.File]::ReadAllBytes($ManifestPath)
      $checkObj = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($payloadBytes))
      if ($checkObj.schema -cne $PayloadSchema -or $checkObj.schemaVersion -ne 1) {
        throw 'Input manifest must have schema codex-usage-card.update-manifest.v1.'
      }
      $payloadBase64 = [Convert]::ToBase64String($payloadBytes)
    }

    $pkcs8 = Read-PrivateKeyPkcs8 $PrivateKeyPath
    try { $sigBytes = Sign-P256Sha256 $pkcs8 $payloadBytes }
    finally { [Array]::Clear($pkcs8,0,$pkcs8.Length) }
    $signatures.Add([ordered]@{
      keyId = $KeyId
      algorithm = $AlgorithmName
      signatureBase64 = [Convert]::ToBase64String($sigBytes)
    })

    $envelope = [ordered]@{
      schema = $EnvelopeSchema
      payloadBase64 = $payloadBase64
      signatures = $signatures.ToArray()
    }
    $outJson = $envelope | ConvertTo-Json -Depth 6 -Compress
    $outDir = Split-Path -Parent ([IO.Path]::GetFullPath($OutputPath))
    if ($outDir -and -not [IO.Directory]::Exists($outDir)) { [IO.Directory]::CreateDirectory($outDir) | Out-Null }
    [IO.File]::WriteAllText($OutputPath, $outJson, $Utf8NoBom)
    [pscustomobject]@{
      Action = 'Sign'
      OutputPath = [IO.Path]::GetFullPath($OutputPath)
      KeyId = $KeyId
      SignatureCount = $signatures.Count
      EnvelopeSha256 = Get-BytesSha256 ($Utf8NoBom.GetBytes($outJson))
    }
  }

  'Verify' {
    $path = if ($SignedManifestPath) { $SignedManifestPath } else { $ManifestPath }
    if (-not $path) { throw '-SignedManifestPath is required for Verify.' }
    Verify-SignedManifestFile $path $PublicKeySpkiBase64 $RevokedKeyIds $MinRevision
  }

  'Publish' {
    if (-not $SignedManifestPath) { throw '-SignedManifestPath is required for Publish.' }
    $verified = Verify-SignedManifestFile $SignedManifestPath $PublicKeySpkiBase64 $RevokedKeyIds $MinRevision
    if (-not $PSCmdlet.ShouldProcess("$Repo ($Branch + $PolicyTag)", "Publish signed manifest rev $($verified.Revision) (latest v$($verified.LatestVersion))")) {
      return
    }
    Publish-DualRoute $SignedManifestPath $Repo $Branch $PolicyTag $verified
  }

  'Withdraw' {
    if (-not $Tag -or $Tag -cnotmatch '\Av(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z') {
      throw '-Tag (e.g. v3.7.15) is required for Withdraw.'
    }
    $verified = $null
    if ($SignedManifestPath) {
      $verified = Verify-SignedManifestFile $SignedManifestPath $PublicKeySpkiBase64 $RevokedKeyIds $MinRevision
      if ($verified.LatestRequired -or $null -ne $verified.MinimumRequiredVersion) {
        throw 'Withdrawal manifest must set latest.required=false and minimumRequired=null.'
      }
    }
    if (-not $PSCmdlet.ShouldProcess("$Repo ($Tag + $PolicyTag)", "Withdraw required update for $Tag")) {
      return
    }

    # 1. Remove marker from target formal release tag first so direct verification immediately stops auto-install.
    $relJson = & gh api "repos/$Repo/releases/tags/$Tag"
    if ($LASTEXITCODE -ne 0) { throw "Could not inspect release tag $Tag." }
    $relAssets = @(($relJson | ConvertFrom-Json).assets | Where-Object { $_.name -ceq $MarkerAsset })
    if ($relAssets.Count -gt 0) {
      & gh release delete-asset $Tag $MarkerAsset --repo $Repo --yes
      if ($LASTEXITCODE -ne 0) { throw "Could not delete $MarkerAsset from $Tag." }
    }

    # 2. Remove legacy pointer from required-policy release to stop relay/public-hint nudges.
    $polJson = & gh api "repos/$Repo/releases/tags/$PolicyTag" 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $polJson) { throw 'Could not confirm required-policy state after marker removal.' }
    if ($polJson) {
      $polAssets = @(($polJson | ConvertFrom-Json).assets | Where-Object { $_.name -ceq $MarkerAsset })
      if ($polAssets.Count -and ($polAssets.Count -ne 1 -or $polAssets[0].label -cne $Tag)) {
        throw 'Policy points to another release. Its pointer and signed manifest were left intact.'
      }
      if ($polAssets.Count -gt 0) {
        & gh release delete-asset $PolicyTag $MarkerAsset --repo $Repo --yes
        if ($LASTEXITCODE -ne 0) { throw "Could not delete $MarkerAsset from $PolicyTag." }
      }
    }

    # 3. Publish higher-revision withdrawn manifest to both fallback routes if provided.
    $pubResult = $null
    if ($SignedManifestPath) {
      $pubResult = Publish-DualRoute $SignedManifestPath $Repo $Branch $PolicyTag $verified
    }

    [pscustomobject]@{
      Action = 'Withdraw'
      Tag = $Tag
      MarkerRemoved = $true
      PolicyPointerRemoved = $true
      ManifestPublished = ($null -ne $pubResult)
      ManifestRevision = if ($verified) { $verified.Revision } else { $null }
    }
  }
}
