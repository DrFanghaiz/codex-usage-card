[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'
$repo = 'DrFanghaiz/codex-usage-card'
$marker = 'codex-usage-card.required-update.txt'
$releaseJson = & gh api "repos/$repo/releases/latest"
if ($LASTEXITCODE -ne 0) { throw 'Could not read the latest GitHub release.' }
$release = $releaseJson | ConvertFrom-Json
$tag = $release.tag_name
$releaseUrl = "https://github.com/$repo/releases/tag/$tag"
if ($tag -cnotmatch '\Av(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z' -or
    $release.draft -ne $false -or $release.prerelease -ne $false -or $release.html_url -cne $releaseUrl) {
  throw 'The latest release is not a recognized stable version.'
}
$uploaded = @($release.assets | Where-Object state -CEQ 'uploaded' | ForEach-Object { $_.name })
if ($uploaded -cnotcontains 'codex-usage-card.skill.zip') { throw 'The release package is missing.' }
if ($uploaded -ccontains $marker) {
  Write-Output "$tag is already marked for automatic installation. $releaseUrl"
  return
}
if (-not $PSCmdlet.ShouldProcess($releaseUrl, 'Require automatic installation on supported clients')) { return }

$stage = Join-Path ([IO.Path]::GetTempPath()) ('codex-usage-card-required-' + [guid]::NewGuid().ToString('N'))
$path = Join-Path $stage $marker
[IO.Directory]::CreateDirectory($stage) | Out-Null
try {
  [IO.File]::WriteAllText($path, "$tag`n")
  & gh release upload $tag $path --repo $repo
  if ($LASTEXITCODE -ne 0) { throw 'Could not mark the release for automatic installation.' }
  Write-Output "$tag is marked for automatic installation. $releaseUrl"
} finally {
  if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
  [IO.Directory]::Delete($stage)
}
