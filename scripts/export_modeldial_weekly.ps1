param(
  [string]$OutputPath = (Join-Path $PSScriptRoot '..\.runtime-test\modeldial-weekly-v1.json'),
  [string]$HelperPath = (Join-Path $PSScriptRoot '..\skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe')
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this exporter with Windows PowerShell 5.1 (powershell.exe).' }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$helper = [Reflection.Assembly]::LoadFile((Resolve-Path -LiteralPath $HelperPath).Path)
$type = $helper.GetType('CodexNativeQuotaPatch+ModelDialReferences', $true)
$fetch = $type.GetMethod('FetchReference')
$read = [Func[string,string]] {
  param($url)
  return $fetch.Invoke($null, [object[]]@($url, [Net.WebRequest]::DefaultWebProxy))
}
$html = $read.Invoke('https://modeldial.com/subscriptions?period=week&view=insights')
$verifiedAt = [DateTimeOffset]::UtcNow
$data = $type.GetMethod('CollectWeekly').Invoke($null, [object[]]@($html, $read, $verifiedAt))
$json = [string](ConvertTo-Json -InputObject $data -Depth 10)
$checked = $type.GetMethod('ReadPublishedSnapshot').Invoke($null, [object[]]@($json, $verifiedAt))
if ($null -eq $checked['plans'] -or $null -eq $checked['legacy']) {
  throw 'ModelDial current or legacy weekly references did not validate. The previous snapshot was retained.'
}

$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
New-Item -ItemType Directory -Path (Split-Path -Parent $output) -Force | Out-Null
$temporary = $output + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
try {
  [IO.File]::WriteAllText($temporary, $json + "`n", [Text.UTF8Encoding]::new($false))
  if ([IO.File]::Exists($output)) { [IO.File]::Replace($temporary, $output, $null) }
  else { [IO.File]::Move($temporary, $output) }
} finally {
  if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
}
[pscustomobject]@{ Path = $output; CheckedAt = $verifiedAt; CurrentTiers = $checked['plans'].Count; LegacyModels = $checked['legacy']['models'].Count }
