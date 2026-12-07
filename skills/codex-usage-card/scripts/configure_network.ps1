[CmdletBinding(DefaultParameterSetName='Set')]
param(
  [string]$InstallRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexUsageCard'),
  [Parameter(Mandatory=$true,ParameterSetName='Set')][ValidateSet('System', 'Proxy')][string]$Mode,
  [Parameter(ParameterSetName='Set')][string]$ProxyUri,
  [Parameter(ParameterSetName='Set')][PSCredential]$Credential,
  [Parameter(Mandatory=$true,ParameterSetName='Status')][switch]$Status,
  [Parameter(Mandatory=$true,ParameterSetName='Test')][switch]$Test
)

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Codex Usage Card supports Windows only.' }
$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
$directory = Join-Path $InstallRoot 'native-patch'
if (-not (Test-Path -LiteralPath (Join-Path $directory 'CodexNativeQuotaPatch.next.exe') -PathType Leaf)) {
  throw 'The requested Codex Usage Card installation was not found.'
}
$path = Join-Path $directory 'network-settings.json'
if ($Status -or $Test) {
  if (-not [IO.File]::Exists($path)) { throw 'Network settings have not been created yet.' }
  $settings = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $sources = 'default','explicit','legacy-process-https','legacy-user-https','legacy-process-http','legacy-user-http','legacy-file','legacy-default'
  if ($settings.version -ne 1 -or $settings.mode -cnotin 'system','proxy' -or $settings.source -cnotin $sources) { throw 'Invalid network settings.' }
  $Mode = $settings.mode
  if ($Mode -eq 'Proxy') {
    Add-Type -AssemblyName System.Security
    $plain = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($settings.proxyProtected), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    try { $ProxyUri = [Text.Encoding]::UTF8.GetString($plain) }
    finally { [Array]::Clear($plain, 0, $plain.Length) }
  }
} else {
  $settings = [ordered]@{version=1; mode=$Mode.ToLowerInvariant(); source='explicit'}
}
$endpoint = $null
if ($Mode -eq 'Proxy') {
  $uri = $null
  if ([String]::IsNullOrWhiteSpace($ProxyUri) -or -not [Uri]::TryCreate($ProxyUri, [UriKind]::Absolute, [ref]$uri) -or
      $uri.Scheme -ne 'http' -or -not $uri.Host -or $uri.Port -le 0 -or $uri.AbsolutePath -ne '/' -or $uri.Query -or $uri.Fragment) {
    throw 'Specify an http:// proxy URI without a path, query or fragment. HTTPS destinations still use an encrypted CONNECT tunnel.'
  }
  if ($Credential) {
    if ($uri.UserInfo) { throw 'Use a proxy address without credentials when passing -Credential.' }
    $authenticated = [UriBuilder]::new($uri)
    $authenticated.UserName = [Uri]::EscapeDataString($Credential.UserName)
    $authenticated.Password = [Uri]::EscapeDataString($Credential.GetNetworkCredential().Password)
    $ProxyUri = $authenticated.Uri.AbsoluteUri
  }
  if (-not ($Status -or $Test)) {
    Add-Type -AssemblyName System.Security
    $plain = [Text.Encoding]::UTF8.GetBytes($ProxyUri)
    try {
      $settings.proxyProtected = [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($plain, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser))
    } finally { [Array]::Clear($plain, 0, $plain.Length) }
  }
  $endpoint = '{0}://{1}:{2}' -f $uri.Scheme, $uri.DnsSafeHost, $uri.Port
  if ($uri.HostNameType -eq [UriHostNameType]::IPv6) { $endpoint = '{0}://[{1}]:{2}' -f $uri.Scheme, $uri.DnsSafeHost.Trim('[',']'), $uri.Port }
} elseif ($PSBoundParameters.ContainsKey('ProxyUri') -or $Credential) {
  throw 'System mode does not accept proxy settings.'
}
if ($Status -or $Test) {
  $result = [ordered]@{NetworkMode=$settings.mode; ProxySource=$settings.source; ProxyEndpoint=$endpoint}
  if ($Test) {
    $request = [Net.HttpWebRequest][Net.WebRequest]::Create('https://chatgpt.com/')
    $request.Method = 'HEAD'
    $request.AllowAutoRedirect = $false
    $request.Timeout = 8000
    if ($endpoint) {
      $request.Proxy = [Net.WebProxy]::new($endpoint)
      if ($uri.UserInfo) {
        $user,$password = $uri.UserInfo -split ':',2
        $request.Proxy.Credentials = [Net.NetworkCredential]::new([Uri]::UnescapeDataString($user),[Uri]::UnescapeDataString([string]$password))
      }
    }
    try { $response = $request.GetResponse() }
    catch [Net.WebException] { $response = $_.Exception.Response; if (-not $response) { throw } }
    try {
      $result.HttpStatus = [int]$response.StatusCode
      $result.ConnectionSucceeded = $response.StatusCode -ne [Net.HttpStatusCode]::ProxyAuthenticationRequired
    } finally { $response.Dispose() }
  }
  [pscustomobject]$result
  return
}
$temporary = $path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
$backup = $null
try {
  [IO.File]::WriteAllText($temporary, ($settings | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
  if ([IO.File]::Exists($path)) {
    $backupDirectory = Join-Path $InstallRoot ('backups\network-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($backupDirectory)
    $backup = Join-Path $backupDirectory 'network-settings.json'
    [IO.File]::Replace($temporary, $path, $backup)
  } else {
    [IO.File]::Move($temporary, $path)
  }
} finally {
  if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
}
$maintenance = Join-Path $PSScriptRoot 'official_shortcuts.ps1'
if ($backup -and [IO.File]::Exists($maintenance)) {
  . $maintenance
  if (Get-Command Limit-CodexBackups -ErrorAction SilentlyContinue) {
    try { Limit-CodexBackups -InstallRoot $InstallRoot }
    catch { Write-Warning ('Older network backups retained. ' + $_.Exception.Message) }
  }
}
[pscustomobject]@{
  NetworkMode = $settings.mode
  ProxySource = $settings.source
  ProxyEndpoint = $endpoint
  AppliesOn = 'Next quota request (running Helpers can resume after local network errors; server retry limits still apply)'
  BackupPath = $backup
}
