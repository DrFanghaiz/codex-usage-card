[CmdletBinding(SupportsShouldProcess)]
param([string]$ExistingTag)

$ErrorActionPreference = 'Stop'
$repo = 'DrFanghaiz/codex-usage-card'
$marker = 'codex-usage-card.required-update.txt'
$policy = 'required-policy'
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
$tags = & gh release list --repo $repo --limit 1000 --json tagName --jq '.[].tagName'
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the minimum-version policy.' }
if (-not $PSCmdlet.ShouldProcess($releaseUrl, "Set the minimum required version to $tag")) { return }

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
  if ($tags -ccontains $policy) {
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
