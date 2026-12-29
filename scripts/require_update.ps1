[CmdletBinding(SupportsShouldProcess)]
param(
  [string]$ExistingTag,
  [string]$SignedManifestPath,
  [string[]]$PublicKeySpkiBase64,
  [switch]$Withdraw
)

$ErrorActionPreference = 'Stop'
$repo = 'DrFanghaiz/codex-usage-card'
$marker = 'codex-usage-card.required-update.txt'
$policy = 'required-policy'
$manifestTool = Join-Path $PSScriptRoot 'update_manifest.ps1'

if ($Withdraw) {
  $withdrawTag = $ExistingTag
  if (-not $withdrawTag) {
    $latestJson = & gh api "repos/$repo/releases/latest"
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the latest GitHub release.' }
    $withdrawTag = [string]($latestJson | ConvertFrom-Json).tag_name
  }
  $wArgs = @{ Action = 'Withdraw'; Tag = $withdrawTag; Repo = $repo; WhatIf = [bool]$WhatIfPreference }
  if ($SignedManifestPath) { $wArgs.SignedManifestPath = $SignedManifestPath }
  if ($PublicKeySpkiBase64) { $wArgs.PublicKeySpkiBase64 = $PublicKeySpkiBase64 }
  & $manifestTool @wArgs
  return
}

$endpoint = 'latest'
if ($ExistingTag) {
  if ($ExistingTag -cnotmatch '\Av[0-9]+\.[0-9]+\.[0-9]+\z') { throw 'Invalid existing tag.' }
  $endpoint = "tags/$ExistingTag"
}
$releaseJson = & gh api "repos/$repo/releases/$endpoint"
if ($LASTEXITCODE -ne 0) { throw 'Could not read the latest GitHub release.' }
$release = $releaseJson | ConvertFrom-Json
$tag = $release.tag_name
$releaseUrl = "https://github.com/$repo/releases/tag/$tag"
if (($ExistingTag -and $ExistingTag -cne $tag) -or $tag -cnotmatch '\Av(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z' -or
    $release.draft -ne $false -or $release.prerelease -ne $false -or $release.html_url -cne $releaseUrl) {
  throw 'The latest release is not a recognized stable version.'
}
$uploaded = @($release.assets | Where-Object state -CEQ 'uploaded' | ForEach-Object { $_.name })
if ($uploaded -cnotcontains 'codex-usage-card.skill.zip') { throw 'The release package is missing.' }
if ($ExistingTag -and $uploaded -cnotcontains $marker) { throw 'Only a previously marked release may be restored.' }

# Verify three-way integrity before marking required:
# 1) GitHub release asset API sha256 digest
# 2) Tag install.ps1 $releaseTag and $expectedSha256 pins
# 3) Actual downloaded codex-usage-card.skill.zip SHA-256
$zipAssets = @($release.assets | Where-Object { $_.state -ceq 'uploaded' -and $_.name -ceq 'codex-usage-card.skill.zip' })
if ($zipAssets.Count -ne 1) { throw 'Expected exactly one uploaded codex-usage-card.skill.zip asset.' }
$rawDigest = [string]$zipAssets[0].digest
if ($rawDigest -cnotmatch '\Asha256:([0-9a-fA-F]{64})\z') {
  throw 'The release archive asset is missing a valid GitHub API sha256 digest.'
}
$apiSha256 = $Matches[1].ToUpperInvariant()

$installerLines = & gh api "repos/$repo/contents/install.ps1?ref=$tag" -H 'Accept: application/vnd.github.raw+json'
if ($LASTEXITCODE -ne 0) { throw "Could not read install.ps1 for tag $tag." }
$installerScript = if ($installerLines -is [array]) { $installerLines -join "`n" } else { [string]$installerLines }
$tagMatches = [regex]::Matches($installerScript, '^[ \t]*\$releaseTag[ \t]*=.*$', [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::Multiline)
$pinMatches = [regex]::Matches($installerScript, '^[ \t]*\$expectedSha256[ \t]*=.*$', [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::Multiline)
if ($tagMatches.Count -ne 1 -or $pinMatches.Count -ne 1) {
  throw "install.ps1 at tag $tag must contain exactly one `$releaseTag and one `$expectedSha256 pin."
}
$tagVal = [regex]::Match($tagMatches[0].Value, '=[ \t]*([''"])([^''"\r\n]+)\1[ \t]*\r?$')
$pinVal = [regex]::Match($pinMatches[0].Value, '=[ \t]*([''"])([0-9a-fA-F]{64})\1[ \t]*\r?$')
if (-not $tagVal.Success -or $tagVal.Groups[2].Value -cne $tag) {
  throw "install.ps1 `$releaseTag pin does not match $tag."
}
if (-not $pinVal.Success) {
  throw "install.ps1 `$expectedSha256 pin at tag $tag is invalid."
}
$scriptSha256 = $pinVal.Groups[2].Value.ToUpperInvariant()
if ($scriptSha256 -cne $apiSha256) {
  throw "install.ps1 `$expectedSha256 ($scriptSha256) disagrees with GitHub API archive digest ($apiSha256)."
}

$verifyStage = Join-Path ([IO.Path]::GetTempPath()) ('codex-usage-card-verify-' + [guid]::NewGuid().ToString('N'))
$downloadedZip = Join-Path $verifyStage 'codex-usage-card.skill.zip'
[IO.Directory]::CreateDirectory($verifyStage) | Out-Null
try {
  & gh release download $tag --repo $repo --pattern 'codex-usage-card.skill.zip' --dir $verifyStage
  if ($LASTEXITCODE -ne 0) { throw "Could not download codex-usage-card.skill.zip for tag $tag." }
  if (-not [IO.File]::Exists($downloadedZip)) { throw 'Downloaded release package was not found.' }
  $actualSha256 = (Get-FileHash -LiteralPath $downloadedZip -Algorithm SHA256).Hash.ToUpperInvariant()
  if ($actualSha256 -cne $scriptSha256 -or $actualSha256 -cne $apiSha256) {
    throw "Downloaded release archive SHA-256 ($actualSha256) disagrees with pinned digest ($scriptSha256)."
  }
} finally {
  [IO.File]::Delete($downloadedZip)
  [IO.Directory]::Delete($verifyStage)
}

if ($SignedManifestPath) {
  $verifyArgs = @{ Action = 'Verify'; SignedManifestPath = $SignedManifestPath; Repo = $repo }
  if ($PublicKeySpkiBase64) { $verifyArgs.PublicKeySpkiBase64 = $PublicKeySpkiBase64 }
  $verifiedManifest = & $manifestTool @verifyArgs
  $verNoV = $tag -creplace '^v', ''
  $manifestMatches =
    ($verifiedManifest.LatestVersion -ceq $verNoV -and $verifiedManifest.LatestRequired -and
      [string]$verifiedManifest.Payload.latest.archiveSha256 -ceq $actualSha256) -or
    ($verifiedManifest.MinimumRequiredVersion -ceq $verNoV -and
      [string]$verifiedManifest.Payload.minimumRequired.archiveSha256 -ceq $actualSha256)
  if (-not $manifestMatches) {
    throw "Signed manifest at $SignedManifestPath does not authorize $tag with archive SHA-256 $actualSha256."
  }
}

$tags = & gh release list --repo $repo --limit 1000 --json tagName --jq '.[].tagName'
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the minimum-version policy.' }
if (-not $PSCmdlet.ShouldProcess($releaseUrl, "Set the minimum required version to $tag")) { return }

# Publish and read back both signed routes before exposing a mandatory marker to older clients.
if ($SignedManifestPath) {
  $pubArgs = @{ Action = 'Publish'; SignedManifestPath = $SignedManifestPath; Repo = $repo; PublicKeySpkiBase64 = $PublicKeySpkiBase64 }
  $published = & $manifestTool @pubArgs
  if (-not $published.RawReadbackVerified -or -not $published.ReleaseAssetReadbackVerified -or
      (Get-FileHash -LiteralPath $SignedManifestPath -Algorithm SHA256).Hash -cne $verifiedManifest.EnvelopeSha256) {
    throw 'The verified signed policy was not confirmed on both routes.'
  }
}

$stage = Join-Path ([IO.Path]::GetTempPath()) ('codex-usage-card-required-' + [guid]::NewGuid().ToString('N'))
$path = Join-Path $stage $marker
[IO.Directory]::CreateDirectory($stage) | Out-Null
try {
  [IO.File]::WriteAllText($path, "$tag`n")
  if ($uploaded -cnotcontains $marker) {
    & gh release upload $tag $path --repo $repo
    if ($LASTEXITCODE -ne 0) { throw 'Could not mark the release for automatic installation.' }
  }
  # Clients read the asset label via the API, while the relay reads only the tiny public file.
  $asset = "$path#$tag"
  if ($SignedManifestPath -or $tags -ccontains $policy) {
    & gh release upload $policy $asset --repo $repo --clobber
  } else {
    & gh release create $policy $asset --repo $repo --prerelease --latest=false --title 'Required update policy' --notes 'Minimum version pointer for Codex Usage Card. Not an installer.'
  }
  if ($LASTEXITCODE -ne 0) { throw 'The release is marked but the minimum-version policy could not be published. Retry this script.' }
  $check = & gh api "repos/$repo/releases/tags/$policy"
  if ($LASTEXITCODE -ne 0) { throw 'Could not verify the minimum-version policy.' }
  $saved = @(($check | ConvertFrom-Json).assets | Where-Object { $_.name -ceq $marker -and $_.state -ceq 'uploaded' })
  if ($saved.Count -ne 1 -or $saved[0].label -cne $tag) { throw 'Minimum-version pointer does not match.' }
  Write-Output "$tag is marked and published as the minimum required version. $releaseUrl"
} finally {
  if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
  [IO.Directory]::Delete($stage)
}
