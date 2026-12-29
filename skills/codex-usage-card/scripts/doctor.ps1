[CmdletBinding()]
param(
  [string]$TaskName = 'Codex Usage Card',
  [string]$InstallRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexUsageCard'),
  [string]$SyncSnapshot
)

$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') {
  throw 'Codex Usage Card supports Windows only.'
}

Add-Type -AssemblyName System.Net.Http

$jsonReadOptions = @{}
if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
  $jsonReadOptions.DateKind = 'String'
}

function Select-NetworkDiagnosis($Current, $Candidate) {
  $sources = @('default', 'explicit', 'legacy-process-https', 'legacy-user-https', 'legacy-process-http', 'legacy-user-http', 'legacy-file', 'legacy-default', 'unknown')
  $errors = @('NETWORK_CONFIG_INVALID', 'NETWORK_CONFIG_UNREADABLE', 'PROXY_CONNECTION_FAILED', 'PROXY_AUTH_REQUIRED', 'CONNECTION_FAILED', 'DNS_FAILED', 'TLS_FAILED', 'ACCESS_DENIED', 'REQUEST_TIMEOUT', 'AUTH_REQUIRED', 'RATE_LIMITED', 'NETWORK_ERROR', 'INVALID_RESPONSE')
  if ($null -eq $Candidate -or $Candidate.NetworkMode -isnot [string] -or @('system', 'proxy', 'unknown') -cnotcontains $Candidate.NetworkMode -or
      $Candidate.ProxySource -isnot [string] -or $sources -cnotcontains $Candidate.ProxySource -or
      ($null -ne $Candidate.LastRequestError -and ($Candidate.LastRequestError -isnot [string] -or $errors -cnotcontains $Candidate.LastRequestError)) -or
      $Candidate.NetworkCheckedAt -isnot [string] -or
      $Candidate.NetworkCheckedAt -cnotmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|\+00:00)$') { return $Current }
  $checkedAt = [DateTimeOffset]::MinValue
  if (-not [DateTimeOffset]::TryParse($Candidate.NetworkCheckedAt, [Globalization.CultureInfo]::InvariantCulture,
      [Globalization.DateTimeStyles]::None, [ref]$checkedAt)) { return $Current }
  $endpoint = $null
  if ($Candidate.NetworkMode -ceq 'proxy') {
    if ($Candidate.PSObject.Properties.Name -cnotcontains 'ProxyEndpoint') { return $Current }
    if ($null -ne $Candidate.ProxyEndpoint) {
      $endpointUri = $null
      if ($Candidate.ProxyEndpoint -isnot [string] -or
          -not [Uri]::TryCreate($Candidate.ProxyEndpoint, [UriKind]::Absolute, [ref]$endpointUri) -or
          $endpointUri.Scheme -cne 'http' -or [string]::IsNullOrEmpty($endpointUri.Host) -or
          $endpointUri.HostNameType -eq [UriHostNameType]::IPv6) { return $Current }
      $endpoint = '{0}://{1}:{2}' -f $endpointUri.Scheme, $endpointUri.Host, $endpointUri.Port
    }
  }
  if ($Current.NetworkCheckedAt -and $checkedAt -le [DateTimeOffset]::Parse($Current.NetworkCheckedAt, [Globalization.CultureInfo]::InvariantCulture)) { return $Current }
  [pscustomobject]@{
    NetworkMode = $Candidate.NetworkMode
    ProxySource = $Candidate.ProxySource
    ProxyEndpoint = $endpoint
    LastRequestError = $Candidate.LastRequestError
    NetworkCheckedAt = $checkedAt.UtcDateTime.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
  }
}

function Get-CodexUnreportedPorts([int[]]$ProcessIds) {
  try {
    $rows = @(Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName 'MSFT_NetTCPConnection' -OperationTimeoutSec 2 -Filter '(State = 0 OR State = 2) AND RemotePort = 0' -ErrorAction Stop)
  } catch { return } # This optional source must not break ordinary netstat discovery.
  foreach ($row in $rows) {
    $state = -1; $remotePort = -1; $localPort = -1; $owner = -1
    if (-not [int]::TryParse([string]$row.State, [ref]$state) -or $state -notin 0,2 -or
        -not [int]::TryParse([string]$row.RemotePort, [ref]$remotePort) -or $remotePort -ne 0 -or
        -not [int]::TryParse([string]$row.LocalPort, [ref]$localPort) -or $localPort -lt 1 -or $localPort -gt 65535 -or
        -not [int]::TryParse([string]$row.OwningProcess, [ref]$owner) -or $owner -notin $ProcessIds) { continue }
    $localAddress = $null; $remoteAddress = $null
    if (-not [Net.IPAddress]::TryParse([string]$row.LocalAddress, [ref]$localAddress) -or
        -not [Net.IPAddress]::TryParse([string]$row.RemoteAddress, [ref]$remoteAddress)) { continue }
    if ($localAddress.Equals([Net.IPAddress]::Loopback) -and $remoteAddress.Equals([Net.IPAddress]::Any)) { "127.0.0.1:${localPort}" }
  }
}

function Test-CodexLoopbackWebSocket([string]$Url, [int]$Port, [string]$ExpectedHost) {
  $uri = $null
  $address = $null
  [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -and $uri.Scheme -ceq 'ws' -and
    [Net.IPAddress]::TryParse($uri.DnsSafeHost, [ref]$address) -and
    $address.Equals([Net.IPAddress]::Loopback) -and
    $uri.Port -eq $Port -and (-not $ExpectedHost -or $uri.DnsSafeHost -eq $ExpectedHost) -and [string]::IsNullOrEmpty($uri.UserInfo)
}

function Test-CodexMainPage([string]$Url) {
  if ($Url -notmatch '^app://-/index\.html(?:[?#]|$)') { return $false }
  foreach ($route in [regex]::Matches($Url, '[?&]initialRoute=([^&#]*)', 'IgnoreCase')) {
    if ([Uri]::UnescapeDataString($route.Groups[1].Value) -match '(?:^|[/\-])overlay(?:/|$)') { return $false }
  }
  return $true
}

function Test-StartupPromptWindow([int]$ProcessId) {
  if (-not ('CodexUsageCard.DoctorWindowProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
namespace CodexUsageCard {
  public static class DoctorWindowProbe {
    private delegate bool EnumWindowProc(IntPtr window, IntPtr parameter);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EnumWindows(EnumWindowProc callback, IntPtr parameter);
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr window, StringBuilder text, int maximum);
    public static bool HasStartupPrompt(int processId) {
      bool found = false;
      if (!EnumWindows(delegate(IntPtr window, IntPtr parameter) {
        uint ownerProcessId;
        GetWindowThreadProcessId(window, out ownerProcessId);
        if (ownerProcessId == processId && IsWindowVisible(window)) {
          var title = new StringBuilder(128);
          GetWindowText(window, title, title.Capacity);
          found |= title.ToString() == "\u52a0\u8f7d Codex \u989d\u5ea6\u5361";
        }
        return true;
      }, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception();
      return found;
    }
  }
}
'@
  }
  [CodexUsageCard.DoctorWindowProbe]::HasStartupPrompt($ProcessId)
}

$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
$installDirectory = Join-Path $InstallRoot 'native-patch'
$executable = Join-Path $installDirectory 'CodexNativeQuotaPatch.next.exe'
$stageCodes = @()
$taskFound = $false
$taskActionMatches = $null
$taskState = $null
$helperFilePresent = Test-Path -LiteralPath $executable -PathType Leaf
$helperProcessCount = $null
$helperWindowless = $null
$helperStartupPromptVisible = $false
$startupPromptVisible = $false
$codexRunning = $false
$cdpEndpointFound = $false
$mainPageFound = $false
$cardVisible = $null
$cardKind = $null
$windowCount = 0
$visibleCardCount = 0
$uninspectedWindowCount = 0
$inspectedWindowCount = 0
$cardKinds = @()
$inspectionFailed = $false
$taskInspectionFailed = $false
$codexInspectionFailed = $false
$networkDiagnosis = [pscustomobject]@{ NetworkMode = 'unknown'; ProxySource = 'unknown'; ProxyEndpoint = $null; LastRequestError = $null; NetworkCheckedAt = $null }

try {
  $task = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
  if ($task) {
    $taskFound = $true
    $taskState = [string]$task.State
    if ($task.Actions.Count -eq 1) {
      $action = $task.Actions[0]
      $actualExecutable = [IO.Path]::GetFullPath($action.Execute)
      $actualWorkingDirectory = if ([String]::IsNullOrWhiteSpace($action.WorkingDirectory)) {
        $null
      } else {
        [IO.Path]::GetFullPath($action.WorkingDirectory)
      }
      $taskActionMatches =
        [String]::Equals($actualExecutable, $executable, [StringComparison]::OrdinalIgnoreCase) -and
        [String]::Equals($actualWorkingDirectory, $installDirectory, [StringComparison]::OrdinalIgnoreCase) -and
        [String]::IsNullOrWhiteSpace($action.Arguments)
    } else {
      $taskActionMatches = $false
    }
  }
} catch {
  $inspectionFailed = $true
  $taskInspectionFailed = $true
  $stageCodes += 'TASK_INSPECTION_FAILED'
}

if (-not $taskInspectionFailed -and -not $taskFound) {
  $stageCodes += 'TASK_NOT_FOUND'
} elseif (-not $taskInspectionFailed -and $taskActionMatches -ne $true) {
  $stageCodes += 'TASK_ACTION_MISMATCH'
} elseif (-not $taskInspectionFailed -and $taskState -ne 'Running') {
  $stageCodes += 'TASK_NOT_RUNNING'
}
if (-not $helperFilePresent) {
  $stageCodes += 'HELPER_FILE_NOT_FOUND'
}

try {
  $matchingProcesses = @(Get-CimInstance Win32_Process | Where-Object {
    $_.ExecutablePath -and
    [String]::Equals(
      [IO.Path]::GetFullPath($_.ExecutablePath),
      $executable,
      [StringComparison]::OrdinalIgnoreCase)
  })
  $launcherProcesses = @($matchingProcesses | Where-Object { $_.CommandLine -cmatch '(?:^|\s)(?:--launch|"--launch")\s*\z' })
  $helperProcesses = @($matchingProcesses | Where-Object { $_.CommandLine -cnotmatch '(?:^|\s)(?:--launch|"--launch"|--usage-worker|"--usage-worker")\s*\z' })
  $helperProcessCount = $helperProcesses.Count
  if ($helperProcessCount -eq 1) {
    $helperProcess = $null
    try {
      $helperProcess = Get-Process -Id $helperProcesses[0].ProcessId -ErrorAction Stop
    } catch {
      $helperProcessCount = 0
      $helperWindowless = $null
    }
    if ($helperProcess) {
      $helperWindowless = $helperProcess.MainWindowHandle -eq 0
      $helperStartupPromptVisible = -not $helperWindowless -and $helperProcess.MainWindowTitle -cmatch '\A\u52a0\u8f7d Codex \u989d\u5ea6\u5361\z'
      if ($helperWindowless -and (Test-StartupPromptWindow $helperProcesses[0].ProcessId)) {
        $helperWindowless = $false
        $helperStartupPromptVisible = $true
      }
      $startupPromptVisible = $helperStartupPromptVisible
    }
  }
  foreach ($launcher in $launcherProcesses) {
    try {
      $launcherProcess = Get-Process -Id $launcher.ProcessId -ErrorAction Stop
    } catch { continue } # The explicit launcher may exit during this read-only inspection.
    if (($launcherProcess.MainWindowHandle -ne 0 -and $launcherProcess.MainWindowTitle -cmatch '\A\u52a0\u8f7d Codex \u989d\u5ea6\u5361\z') -or
        (Test-StartupPromptWindow $launcher.ProcessId)) {
      $startupPromptVisible = $true
    }
  }
} catch {
  $inspectionFailed = $true
  $stageCodes += 'HELPER_INSPECTION_FAILED'
}

if ($helperProcessCount -eq 0) {
  $stageCodes += 'HELPER_NOT_RUNNING'
} elseif ($helperProcessCount -gt 1) {
  $stageCodes += 'HELPER_MULTIPLE_PROCESSES'
} elseif ($helperWindowless -eq $false -and -not $helperStartupPromptVisible) {
  $stageCodes += 'HELPER_WINDOW_VISIBLE'
} elseif ($startupPromptVisible) {
  $stageCodes += 'STARTUP_CONFIRMATION_PENDING'
}

$codexProcessIds = @()
try {
  $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
  $codexProcesses = @(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue)
  $codexProcessIds = @($codexProcesses | Where-Object {
    $_.SessionId -eq $sessionId -and $_.Path -match '(?i)[\\/]OpenAI\.Codex_[^\\/]+[\\/]app[\\/]ChatGPT\.exe\z'
  } | ForEach-Object { $_.Id })
  $codexRunning = $codexProcessIds.Count -gt 0
} catch {
  $inspectionFailed = $true
  $codexInspectionFailed = $true
  $stageCodes += 'CODEX_INSPECTION_FAILED'
}

if (-not $codexInspectionFailed -and -not $codexRunning) {
  $stageCodes += 'CODEX_NOT_RUNNING'
} elseif (-not $codexInspectionFailed) {
  try {
    # Prefer the bounded listener listing. The optional CIM provider can stall
    # beyond the in-app diagnosis deadline on busy Windows hosts.
    $ports = @()
    try {
      $startInfo = [Diagnostics.ProcessStartInfo]::new((Join-Path ([Environment]::GetFolderPath('System')) 'netstat.exe'), '-ano -p tcp')
      $startInfo.UseShellExecute = $false
      $startInfo.CreateNoWindow = $true
      $startInfo.RedirectStandardOutput = $true
      $startInfo.RedirectStandardError = $true
      $netstat = [Diagnostics.Process]::Start($startInfo)
      try {
        $stdout = $netstat.StandardOutput.ReadToEndAsync()
        $stderr = $netstat.StandardError.ReadToEndAsync()
        if (-not $netstat.WaitForExit(3000)) { $netstat.Kill(); throw 'Local TCP listener discovery timed out.' }
        [void]$stderr.GetAwaiter().GetResult()
        if ($netstat.ExitCode -ne 0) { throw 'Unable to inspect local TCP listeners.' }
        $ports = @($stdout.GetAwaiter().GetResult() -split '\r?\n' | ForEach-Object {
          $parts = $_.Trim() -split '\s+'
          if ($parts.Count -ge 5 -and $parts[0] -eq 'TCP' -and $parts[4] -match '^\d+$' -and
              [int]$parts[4] -in $codexProcessIds -and $parts[1] -match '^127\.0\.0\.1:(\d{1,5})$' -and
              [int]$Matches[1] -ge 1 -and [int]$Matches[1] -le 65535) {
            if ($parts[2] -eq '0.0.0.0:0') { $parts[1] }
          }
        } | Select-Object -Unique)
      } finally { $netstat.Dispose() }
    } catch { $ports = @() }
    if ($ports.Count -eq 0) {
      $ports = @(Get-CodexUnreportedPorts $codexProcessIds | Select-Object -Unique)
    }
    if ($ports.Count -eq 0) {
      $stageCodes += 'CDP_PORT_UNAVAILABLE'
    } else {
      $targets = @()
      $handler = [System.Net.Http.HttpClientHandler]::new()
      $handler.UseProxy = $false
      $handler.AllowAutoRedirect = $false
      $client = [System.Net.Http.HttpClient]::new($handler)
      $client.Timeout = [TimeSpan]::FromSeconds(2)
      try {
        foreach ($endpoint in $ports) {
          try {
            $uri = [Uri]('http://{0}/json/list' -f $endpoint)
            $json = $client.GetStringAsync($uri).GetAwaiter().GetResult()
            $items = ConvertFrom-Json -InputObject $json
            $cdpEndpointFound = $true
            foreach ($item in $items) {
              if ($item.type -eq 'page' -and
                  (Test-CodexMainPage $item.url) -and
                  (Test-CodexLoopbackWebSocket $item.webSocketDebuggerUrl $uri.Port $uri.DnsSafeHost)) {
                $targets += [pscustomobject]@{
                  WebSocketDebuggerUrl = [string]$item.webSocketDebuggerUrl
                }
              }
            }
          } catch {
            # Other loopback listeners owned by Electron are not CDP endpoints.
          }
        }
      } finally {
        $client.Dispose()
        $handler.Dispose()
      }

      if (-not $cdpEndpointFound) {
        $stageCodes += 'CDP_ENDPOINT_UNAVAILABLE'
      } elseif ($targets.Count -eq 0) {
        $stageCodes += 'CDP_MAIN_PAGE_UNAVAILABLE'
      } else {
        $mainPageFound = $true
        $targets = @($targets | Sort-Object WebSocketDebuggerUrl -Unique)
        $windowCount = $targets.Count
        $expression = @'
(() => {
  const result = (visible, kind) => ({visible, kind, network: globalThis.__codexQuotaNetworkDiagnosis || null});
  const trigger = document.getElementById('codex-quota-trigger');
  const triggerVisible = (element) => {
    if (!element.isConnected) return false;
    const rect = element.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return false;
    let left = Math.max(0, rect.left), right = Math.min(innerWidth, rect.right);
    let top = Math.max(0, rect.top), bottom = Math.min(innerHeight, rect.bottom);
    for (let ancestor = element; ancestor instanceof HTMLElement; ancestor = ancestor.parentElement) {
      const style = getComputedStyle(ancestor);
      if (ancestor.hidden || ancestor.inert || style.display === 'none' ||
          style.visibility === 'hidden' || style.visibility === 'collapse' ||
          Number(style.opacity) === 0) return false;
      if (ancestor !== element && style.display !== 'contents') {
        const clipX = /^(hidden|clip|scroll|auto)$/.test(style.overflowX);
        const clipY = /^(hidden|clip|scroll|auto)$/.test(style.overflowY);
        if (clipX || clipY) {
          const box = ancestor.getBoundingClientRect();
          const scaleX = ancestor.offsetWidth ? box.width / ancestor.offsetWidth : 1;
          const scaleY = ancestor.offsetHeight ? box.height / ancestor.offsetHeight : 1;
          if (clipX) {
            const edge = box.left + ancestor.clientLeft * scaleX;
            left = Math.max(left, edge);
            right = Math.min(right, edge + ancestor.clientWidth * scaleX);
          }
          if (clipY) {
            const edge = box.top + ancestor.clientTop * scaleY;
            top = Math.max(top, edge);
            bottom = Math.min(bottom, edge + ancestor.clientHeight * scaleY);
          }
        }
      }
      if (right <= left || bottom <= top) return false;
    }
    // A positive subpixel sliver is not a visible quota entry.
    return right - left >= 1 && bottom - top >= 1;
  };
  if (trigger && trigger instanceof HTMLButtonElement &&
      trigger.getAttribute('aria-controls') === 'codex-quota-popover' &&
      ['local', 'official'].includes(trigger.getAttribute('data-cq-kind')) && triggerVisible(trigger)) {
    const popover = document.getElementById('codex-quota-popover');
    if (popover instanceof HTMLElement && popover.isConnected) {
      return result(true, trigger.getAttribute('data-cq-kind') === 'local' ? 'Local' : 'Official');
    }
  }
  if (trigger) return result(false, null);
  const visible = (element) => element instanceof HTMLElement && !element.hidden && element.offsetParent !== null;
  const fallback = document.getElementById('codex-official-usage-host');
  if (visible(fallback) && fallback.querySelector('[data-cq-layout="thread-v2"], [data-cq-layout="thread-v2-fallback"], .cq-compact-fallback')) {
    return result(true, 'Official');
  }
  const compact = [...document.querySelectorAll('.codex-native-compact-usage')].find((card) =>
    visible(card) && card.querySelector('[data-cq-layout="thread-v2"]'));
  if (compact) {
    return result(true, 'Official');
  }
  const nativeCards = [...document.querySelectorAll('[role="status"]')].filter((card) =>
    visible(card) &&
    card.classList.contains('rounded-2xl') &&
    Boolean(card.querySelector('progress[max="100"]')) &&
    ((card.classList.contains('border') && card.classList.contains('bg-token-main-surface-primary')) ||
      (card.classList.contains('ring-border') && card.classList.contains('bg-surface/80'))));
  return nativeCards.length === 1
    ? result(true, 'Official')
    : result(false, null);
})()
'@
        foreach ($target in $targets) {
          $socket = [System.Net.WebSockets.ClientWebSocket]::new()
          $socket.Options.Proxy = $null
          $cancellation = [Threading.CancellationTokenSource]::new()
          $cancellation.CancelAfter(3000)
          try {
            [void]$socket.ConnectAsync(
              [Uri]$target.WebSocketDebuggerUrl,
              $cancellation.Token).GetAwaiter().GetResult()
            $requestId = 1
            $request = @{
              id = $requestId
              method = 'Runtime.evaluate'
              params = @{
                expression = $expression
                returnByValue = $true
              }
            } | ConvertTo-Json -Compress -Depth 4
            $requestBytes = [Text.Encoding]::UTF8.GetBytes($request)
            [void]$socket.SendAsync(
              [ArraySegment[byte]]::new($requestBytes),
              [System.Net.WebSockets.WebSocketMessageType]::Text,
              $true,
              $cancellation.Token).GetAwaiter().GetResult()

            $message = $null
            while ($null -eq $message) {
              $stream = [IO.MemoryStream]::new()
              try {
                do {
                  $buffer = [byte[]]::new(16384)
                  $result = $socket.ReceiveAsync(
                    [ArraySegment[byte]]::new($buffer),
                    $cancellation.Token).GetAwaiter().GetResult()
                  if ($result.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                    throw 'CDP WebSocket closed before the diagnostic response.'
                  }
                  $stream.Write($buffer, 0, $result.Count)
                } while (-not $result.EndOfMessage)
                $candidate = ConvertFrom-Json @jsonReadOptions -InputObject ([Text.Encoding]::UTF8.GetString($stream.ToArray()))
                if ($candidate.id -eq $requestId) {
                  $message = $candidate
                }
              } finally {
                $stream.Dispose()
              }
            }

            if ($message.error -or $message.result.exceptionDetails) {
              throw 'CDP Runtime.evaluate failed.'
            }
            $value = $message.result.result.value
            if ($value.visible -isnot [bool]) {
              throw 'CDP diagnostic response is invalid.'
            }
            $inspectedWindowCount++
            $networkDiagnosis = Select-NetworkDiagnosis $networkDiagnosis $value.network
            if ($value.visible) {
              $visibleCardCount++
              $cardKinds += [string]$value.kind
            } else {
              $stageCodes += 'CARD_NOT_VISIBLE'
            }
          } catch {
            $uninspectedWindowCount++
            $inspectionFailed = $true
            $stageCodes += 'CARD_INSPECTION_FAILED'
          } finally {
            $socket.Dispose()
            $cancellation.Dispose()
          }
        }
      }
    }
  } catch {
    $inspectionFailed = $true
    $uninspectedWindowCount = $windowCount - $inspectedWindowCount
    $stageCodes += 'CDP_INSPECTION_FAILED'
  }
}

if ($windowCount -gt 0) {
  $cardVisible = if ($visibleCardCount + $uninspectedWindowCount -lt $windowCount) {
    $false
  } elseif ($uninspectedWindowCount -gt 0) {
    $null
  } else {
    $true
  }
  $kinds = @($cardKinds | Select-Object -Unique)
  $cardKind = if ($kinds.Count -eq 1) { $kinds[0] } elseif ($kinds.Count -gt 1) { 'Mixed' } else { $null }
}

$installed = $helperFilePresent -and $taskFound -and $taskActionMatches -eq $true
$activationState = if ($inspectionFailed) {
  'InspectionFailed'
} elseif (-not $taskFound) {
  'NotInstalled'
} elseif ($taskActionMatches -ne $true) {
  'TaskActionMismatch'
} elseif (-not $helperFilePresent) {
  'HelperMissing'
} elseif ($taskState -ne 'Running') {
  'TaskNotRunning'
} elseif ($helperProcessCount -eq 0) {
  'HelperNotRunning'
} elseif ($helperProcessCount -gt 1) {
  'HelperMultipleProcesses'
} elseif ($helperWindowless -eq $false -and -not $helperStartupPromptVisible) {
  'HelperWindowVisible'
} elseif ($startupPromptVisible) {
  'AwaitingStartupDecision'
} elseif (-not $codexRunning) {
  'InstalledWaitingForCodex'
} elseif (-not $cdpEndpointFound) {
  'InstalledWaitingForDebugPort'
} elseif (-not $mainPageFound) {
  'InstalledWaitingForMainPage'
} elseif ($cardVisible -eq $true) {
  'Active'
} else {
  'InstalledCardMissing'
}

# The helper can provide its current heartbeat observations over stdin.
function Get-SyncDiagnosis($Directory, $Live) {
  $now = [DateTimeOffset]::UtcNow
  function AgeMinutes($Stamp) {
    if ($null -ne $Stamp) { return [Math]::Floor(($now - [DateTimeOffset]$Stamp).TotalMinutes) } else { return $null }
  }
  function SafeCode($Value) {
    if (!$Value) { return $null }
    if ($Value -is [string] -and $Value -cin @('READ','HISTORY','CONFLICT','NETWORK','TIMEOUT','AUTH','OTHER',
        'LOCAL_USAGE_UNAVAILABLE','UPLOAD_PENDING','SYNC_AUTH_FAILED','SYNC_NETWORK_ERROR','REQUEST_TIMEOUT','SYNC_ACCOUNT_MISMATCH',
        'SYNC_ACCOUNT_REQUIRED','SYNC_RELAY_URL_INVALID','HISTORY_READ_FAILED','HISTORY_CORRUPT')) { return $Value }
    return 'UNKNOWN'
  }
  $file = Join-Path $Directory 'sync-config.json'
  if (![IO.File]::Exists($file)) { return [pscustomobject]@{ State = 'NotConfigured' } }
  try {
    $doc = ConvertFrom-Json @jsonReadOptions -InputObject ([IO.File]::ReadAllText($file))
    if ($doc.version -ne 1 -or $doc.accounts -isnot [pscustomobject]) { throw 'Invalid configuration' }
    $accounts = @($doc.accounts.PSObject.Properties | Where-Object MemberType -eq NoteProperty)
  } catch { return [pscustomobject]@{ State = 'ConfigUnreadable' } }
  if (!$accounts.Count) { return [pscustomobject]@{ State = 'NotConfigured' } }
  $number = 0
  foreach ($entry in $accounts) {
    $number++
    $cfg = $entry.Value
    if ($entry.Name -cnotmatch '\A[A-Za-z0-9_-]{43}\z' -or !$cfg.groupId -or !$cfg.memberId -or $cfg.enabled -isnot [bool]) {
      [pscustomobject]@{ Account = $number; State = 'ConfigInvalid' }
      continue
    }
    # Only the shipped relay can use an unscoped v1 cache. Never report another
    # provider's old disk or in-memory data when this version cannot read its config.
    if (($null -ne $cfg.PSObject.Properties['provider'] -and ($cfg.provider -isnot [string] -or $cfg.provider -cne 'relay')) -or
        $null -ne $cfg.PSObject.Properties['remoteGroupId'] -or $cfg.groupId -cnotmatch '\A[A-Za-z0-9_-]{1,128}\z') {
      [pscustomobject]@{ Account = $number; State = 'SYNC_PROVIDER_UNSUPPORTED' }
      continue
    }
    if (!$cfg.enabled) { [pscustomobject]@{ Account = $number; State = 'Disabled' }; continue }
    $path = Join-Path $Directory ('sync-cache\' + $entry.Name + '.json')
    $useLive = $Live.account -ceq $entry.Name -and $Live.groupId -ceq $cfg.groupId -and $Live.memberId -ceq $cfg.memberId
    if (!$useLive -and ![IO.File]::Exists($path)) { [pscustomobject]@{ Account = $number; State = 'NoCache' }; continue }
    try {
      $cache = if ($useLive) { $Live } else { ConvertFrom-Json @jsonReadOptions -InputObject ([IO.File]::ReadAllText($path)) }
      if ($cache.groupId -cne $cfg.groupId -or $cache.memberId -cne $cfg.memberId) {
        [pscustomobject]@{ Account = $number; State = 'CacheMismatch' }
        continue
      }
      $warnings = @()
      $quality = @{}
      foreach ($key in 'accountEvents','accountTokens','sourceEvents','sourceTokens','partialDays','compressedFiles','heldSlots','deferredEvents','deferredTokens','openBaselineGaps','boundedBaselineGaps') {
        $value = $cache.usageQuality.$key
        if (($value -is [int] -or $value -is [long]) -and $value -ge 0) { $quality[$key] = $value }
      }
      # Diagnostic labels are public. Never echo arbitrary keys, file names or account data.
      $allowedCounts = @{
        pendingReasons = 'no-confirmation','no-history','no-reset','unseen-reset','ambiguous-reset','login-mismatch','blocked','aggregate','account','source'
        gapReasons = 'account-unconfirmed','source-unconfirmed','baseline-zero-last','baseline-open','baseline-bounded','invalid-token','invalid-timestamp','counter-reset','malformed-line','other'
        pagination = 'unrecognizedFiles','missingPredecessor','coordinateMismatch','copyConflict','bounded','reconciled'
      }
      foreach ($category in $allowedCounts.Keys) {
        $counts = @{}
        foreach ($key in $allowedCounts[$category]) {
          $value = $cache.usageQuality.$category.$key
          if (($value -is [int] -or $value -is [long]) -and $value -ge 0 -and ($value -gt 0 -or $category -eq 'pagination')) {
            $counts[$key] = $value
          }
        }
        if ($counts.Count) { $quality[$category] = $counts }
      }
      if ($quality.deferredEvents -gt 0) { $warnings += 'HISTORY_DEFERRED' }
      if ($quality.accountEvents -gt 0) { $warnings += 'ACCOUNT_UNCONFIRMED' }
      if ($quality.sourceEvents -gt 0) { $warnings += 'SOURCE_UNCONFIRMED' }
      $syncError = SafeCode $cache.lastError
      if ($syncError) { $warnings += $syncError }
      if ($cache.localIncomplete) { $warnings += 'SCAN_INCOMPLETE' }
      if ($cache.uploadPending) { $warnings += 'UPLOAD_PENDING' }
      if ($cache.heldDays) { $warnings += 'HISTORY_HELD' }
      if ($cache.historyError) { $warnings += SafeCode $cache.historyError }
      if ($cache.billingOmitted -or $cache.priorIncomplete) { $warnings += 'BILLING_PARTIAL' }
      $received = AgeMinutes $cache.presenceReceivedAt
      $fresh = $null -ne $received -and $received -ge 0 -and $received -lt 12 -and (!$syncError -or $syncError -in 'LOCAL_USAGE_UNAVAILABLE','UPLOAD_PENDING')
      $peers = @{}
      foreach ($peer in $cache.peers) { $peers[$peer.memberId] = $peer }
      $remote = @()
      foreach ($row in $cache.presence.PSObject.Properties) {
        if ($row.Name -ceq $cfg.memberId -or !$row.Value.lastSeenAt) { continue }
        $status = $row.Value
        $peer = $peers[$row.Name]
        $seen = AgeMinutes ([DateTimeOffset]$status.lastSeenAt).AddSeconds(-[double]$cache.presenceSkewSeconds)
        $online = $fresh -and $seen -ge -5 -and $seen -lt 12
        # Only authenticated scan claims extend coverage. Diagnostic timestamps never do.
        $through = 0L
        if ($peer.relayUpdatedAt) {
          $through = [Math]::Min([long]$peer.updatedAt, ([DateTimeOffset]$peer.relayUpdatedAt).ToUnixTimeSeconds())
          if ($peer.scanClaim) { $through = [Math]::Max($through,[long]$peer.scannedThrough) }
        }
        $age = if ($through) { AgeMinutes ([DateTimeOffset]::FromUnixTimeSeconds($through)) } else { $null }
        $limit = if ($peer.scanClaim -and $status.activity -ceq 'idle') { 70 } else { 10 }
        $problem = SafeCode $status.syncError
        if ($online -and $problem) { $warnings += 'PEER_ERROR' }
        if ($online -and (!$through -or $age -gt $limit)) { $warnings += 'PEER_COVERAGE_STALE' }
        $remote += [pscustomobject]@{
          SeenMinutes = $seen
          Online = $(if ($fresh) { $online } else { $null })
          Version = $(if ($status.clientVersion -is [string] -and $status.clientVersion -cmatch '\A[0-9]{1,10}(\.[0-9]{1,10}){2}\z') { $status.clientVersion } else { $null })
          Error = $problem
          ReportedScanMinutes = $(if ($status.scannedAt) { AgeMinutes ([DateTimeOffset]::FromUnixTimeSeconds($status.scannedAt)) } else { $null })
          CoverageMinutes = $age
        }
      }
      [pscustomobject]@{
        Account = $number
        Source = $(if ($useLive) { 'Helper' } else { 'Disk' })
        State = $(if ($warnings) { 'Attention' } elseif ($cfg.syncIntervalMinutes -eq 0) { 'Manual' } elseif (!$fresh) { 'NoRecentPresence' } else { 'RecentPresence' })
        Warnings = @($warnings | Select-Object -Unique)
        Detail = SafeCode $cache.syncDetail
        LastSyncMinutes = AgeMinutes $cache.lastSyncAt
        LastScanMinutes = AgeMinutes $cache.lastScannedAt
        LastUploadMinutes = AgeMinutes $cache.lastUploadAt
        UsageQuality = $quality
        HeldDays = @($cache.heldDays | Where-Object { $_ }).Count
        ConditionalWrites = $cache.conditionalWrites -is [bool] -and $cache.conditionalWrites
        Peers = $remote
      }
    } catch { [pscustomobject]@{ Account = $number; State = 'CacheUnreadable' } }
  }
}

function Get-CalibrationDiagnosis($Directory, $Account) {
  $base = Join-Path $Directory 'account-calibration'
  if (![IO.Directory]::Exists($base)) { return }
  $now = [datetimeoffset]::Now
  $today = [int]($now.Date.Ticks / [timespan]::TicksPerDay)
  foreach ($folder in Get-ChildItem -LiteralPath $base -Directory) {
    if ($folder.Name -cnotmatch '\A[A-Za-z0-9_-]{43}\z' -or ($Account -and $folder.Name -cne $Account)) { continue }
    foreach ($plan in 'plus','pro100','pro200','pro500') {
      $file = Join-Path $folder.FullName "$plan/rolling-v1.json"
      if (![IO.File]::Exists($file)) { continue }
      try {
        $book = ConvertFrom-Json @jsonReadOptions -InputObject ([IO.File]::ReadAllText($file))
        $counts = @{}
        foreach ($reason in 'small','partial','conflict','invalid','empty','mixed','edge','paid','unattributed') {
          $n = $book.Rejections.$reason
          if ($n -is [int] -or $n -is [long]) { if ($n -gt 0) { $counts[$reason] = $n } }
        }
        $days = @($book.Days | Where-Object { $_.Day -ge ($today-28) -and $_.Day -lt $today })
        # Match RollingSelection and SameCycle. A date alone cannot identify an early reset.
        $start = [long]$book.CycleStart
        $reset = [long]$book.CycleReset
        $forecasts = @()
        if ($start -gt 0 -and $start -le $now.ToUnixTimeSeconds() -and $reset -gt $now.ToUnixTimeSeconds() -and
            $book.Zone -ceq [TimeZoneInfo]::Local.Id) {
          $firstTick = [datetimeoffset]::FromUnixTimeSeconds($start).UtcTicks
          $forecasts = @($book.Forecasts | Where-Object {
            $_.Day -le $today -and $_.Model -cmatch '\Agpt-\d(?:\.\d)?-(astra|sol|terra|luna)\z' -and
            [Math]::Abs([long]$_.Reset - $reset) -le 1 -and
            $(if ($_.Start) { [Math]::Abs([long]$_.Start - $start) -le 1 } else { $_.At -ge $firstTick })
          })
        }
        $models = foreach ($group in $forecasts | Group-Object Model) {
          $f = $group.Group[-1]
          $valid = @($days | Where-Object Model -CEQ $f.Model | Select-Object -ExpandProperty Day -Unique).Count
          # A warning blocks the external quote, but not a calibrated account fit.
          $quote = if (!$f.Days -and $f.Day -eq $book.QuoteDay) { $book.QuoteOverrides.($f.Model) }
          $blocked = !$f.Days -and ($book.Suspect -ccontains $f.Model -or $quote -eq $false)
          if (!$blocked -and !$valid -and !$f.Days -and !$quote -and !($f.Weekly -gt 0 -and $f.DialWeight -gt 0)) { continue }
          $usable = !$blocked -and ($quote -or $f.Weekly -gt 0)
          [pscustomobject]@{
            Model = $f.Model
            ValidDays = $valid
            CarriedDays = $(if ($usable -and $f.Days) { $today - [int]$f.Day } else { 0 })
            FitDays = $(if ($usable) { [int]$f.Days } else { 0 })
            Recent = $(if ($usable) { [int](100 * $f.RecentWeight) } else { 0 })
            History = $(if ($usable) { [int](100 * $f.HistoryWeight) } else { 0 })
            ModelDial = $(if (!$usable) { 0 } elseif ($quote) { 100 } else { [int](100 * $f.DialWeight) })
          }
        }
        $study = $book.TokenExperiment
        $rates = foreach ($r in $study.Rates) {
          if ($r.Model -cnotmatch '\Agpt-\d(?:\.\d)?-(astra|sol|terra|luna)\z' -or $r.Tier -notin 0,1,2) { continue }
          [pscustomobject]@{
            Model = $r.Model
            Tier = [int]$r.Tier
            Points = [math]::Round([double]$r.Points,2)
            State = $(if ($r.Points -ge 20) { 'Ready' } elseif ($r.Points -ge 10) { 'Candidate' } else { 'Insufficient' })
            TokensPerPoint = $(if ($r.PerPoint -gt 0) { [long]$r.PerPoint } else { $null })
            FirstUtc = [datetime]::new([long]$r.First,[DateTimeKind]::Utc)
            LastUtc = [datetime]::new([long]$r.Last,[DateTimeKind]::Utc)
          }
        }
        $experiment = if ($study) {
          [pscustomobject]@{
            Rates = @($rates)
            PairedRuns = [int]$study.Pairs
            TokenMAE = $(if ($study.Pairs -gt 0) { [math]::Round([double]$study.TokenMAE,3) } else { $null })
            ApiMAE = $(if ($study.Pairs -gt 0) { [math]::Round([double]$study.ApiMAE,3) } else { $null })
          }
        }
        $report = @{ Plan = $plan; Models = @($models); Rejections = $counts }
        if ($study) { $report.TokenExperiment = $experiment }
        [pscustomobject]$report
      } catch { [pscustomobject]@{ Plan = $plan; Error = 'Unreadable' } }
    }
  }
}

function Get-LedgerDiagnosis($Directory) {
  $ledgerReport = Join-Path $Directory 'ledger-shadow.json'
  if (![IO.File]::Exists($ledgerReport)) { return $null }
  try {
    $summary = ConvertFrom-Json @jsonReadOptions -InputObject ([IO.File]::ReadAllText($ledgerReport))
    if ($summary.complete -ne $true) { throw 'Incomplete shadow scan' }
    $report = [ordered]@{ State='Shadow'; LastChangeUtc=[IO.File]::GetLastWriteTimeUtc($ledgerReport) }
    foreach ($name in 'Revision','Sources','Archives','Gaps','Transfers','ChangedSlots','Events','Tokens','PendingEvents','PendingTokens') {
      if ($null -eq $summary.$name -or [long]$summary.$name -lt 0) { throw 'Invalid shadow report' }
      $report[$name] = [long]$summary.$name
    }
    return [pscustomobject]$report
  } catch { return [pscustomobject]@{ State='Incomplete' } }
}

function Get-UpdateDiagnosis($Directory) {
  function SafeVer($v) {
    if ($v -is [string] -and $v -cmatch '\A(?:0|[1-9][0-9]{0,9})(?:\.(?:0|[1-9][0-9]{0,9})){2}\z') { return $v }
    return $null
  }
  function SafeIso($v) {
    if ($v -isnot [string] -or $v.Length -gt 40) { return $null }
    $dt = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($v, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dt)) {
      return $dt.UtcDateTime.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    }
    return $null
  }
  function ReadJsonBounded($path) {
    if (![IO.File]::Exists($path)) { return $null }
    try {
      if ((Get-Item -LiteralPath $path).Length -gt 262144) { return $null }
      return ConvertFrom-Json @jsonReadOptions -InputObject ([IO.File]::ReadAllText($path))
    } catch { return $null }
  }
  $success = ReadJsonBounded (Join-Path $Directory 'release-state.json')
  $failure = ReadJsonBounded (Join-Path $Directory 'update-failure.json')
  $policy = ReadJsonBounded (Join-Path $Directory 'update-policy.json')
  $settings = ReadJsonBounded (Join-Path $Directory 'update-settings.json')
  $selfUp = ReadJsonBounded (Join-Path $Directory 'self-update-status.json')

  $route = if ($settings -and $settings.route -in @('auto','direct','proxy')) { $settings.route } else { $null }
  $proxy = if ($settings -and $settings.proxy -in @('gh-proxy.com','gh-proxy.org','ghfast.top','custom')) { $settings.proxy } else { $null }
  $diag = if ($failure -and $failure.diagnosis) { $failure.diagnosis } else { $null }
  $allowedStages = @('idle','github_api','policy_api','tag_api','manifest_raw','manifest_release','required_reverify','local_state','installer_download','archive_download','verify','install')
  $allowedCats = @('OK','DNS_FAILED','TLS_FAILED','TIMEOUT','CONNECTION_FAILED','PROXY_ERROR','RATE_LIMITED','INVALID_RESPONSE','MANIFEST_SIGNATURE_INVALID','LOCAL_IO_ERROR','REQUIRED_REVERIFY_FAILED')
  $allowedSources = @('github-api','github-raw-manifest','github-release-manifest','cache','none')
  $allowedDetails = @('MANIFEST_TRUST_UNCONFIGURED','MANIFEST_SIGNATURE_INVALID','MANIFEST_KEY_REVOKED','MANIFEST_KEY_EXPIRED','MANIFEST_ROLLBACK','MANIFEST_EXPIRED','MANIFEST_CONFLICT','MANIFEST_INVALID','SOURCE_CONFLICT','REQUIRED_WITHDRAWN','REQUIRED_REVERIFY_FAILED','UPDATE_STATE_UNWRITABLE','PROXY_AUTH_REQUIRED','PROXY_DNS_FAILED','NETWORK_CONFIG_INVALID')
  function SafeDetail($d) {
    if ($d -isnot [string]) { return $null }
    if ($allowedDetails -ccontains $d -or $d -cmatch '\AHTTP_[1-5][0-9]{2}\z') { return $d }
    return $null
  }
  $source = if ($success -and $allowedSources -ccontains $success.source) { $success.source } elseif ($diag -and $allowedSources -ccontains $diag.source) { $diag.source } else { $null }
  $errSource = if ($failure) { $failure } else { $success }
  $errCode = if ($errSource -and $errSource.errorCode -in @('UPDATE_CHECK_FAILED','UPDATE_OFFLINE')) { $errSource.errorCode } else { $null }
  $failures = if ($failure -and ($failure.consecutiveFailures -is [int] -or $failure.consecutiveFailures -is [long]) -and $failure.consecutiveFailures -ge 0 -and $failure.consecutiveFailures -le 100) { [int]$failure.consecutiveFailures } else { 0 }
  $httpStatus = if ($diag -and ($diag.httpStatus -is [int] -or $diag.httpStatus -is [long]) -and $diag.httpStatus -ge 100 -and $diag.httpStatus -le 599) { [int]$diag.httpStatus } else { $null }
  $durationMs = if ($diag -and ($diag.durationMs -is [int] -or $diag.durationMs -is [long]) -and $diag.durationMs -ge 0 -and $diag.durationMs -le 600000) { [int]$diag.durationMs } else { $null }
  $manifestRev = if ($policy -and ($policy.manifestRevision -is [int] -or $policy.manifestRevision -is [long]) -and $policy.manifestRevision -gt 0) { [long]$policy.manifestRevision } else { $null }
  $suStatus = if ($selfUp -and $selfUp.status -in @('checking','downloading','verifying','installing','succeeded','failed')) { $selfUp.status } else { $null }
  $suErr = if ($selfUp -and $selfUp.errorCode -is [string] -and $selfUp.errorCode -cmatch '\ASELF_UPDATE_[A-Z_]{3,40}\z') { $selfUp.errorCode } else { $null }
  $out = [ordered]@{
    CurrentVersion = SafeVer $(if ($success) { $success.currentVersion } else { $null })
    LatestVersion = SafeVer $(if ($success) { $success.latestVersion } else { $null })
    MinimumRequiredVersion = SafeVer $(if ($policy) { $policy.minimumRequiredVersion } else { $null })
    LastSuccessAt = SafeIso $(if ($success) { $success.lastSuccessAt } else { $null })
    LastAttemptAt = SafeIso $(if ($errSource) { $errSource.lastAttemptAt } else { $null })
    NextCheckAt = SafeIso $(if ($failure) { $failure.nextCheckAt } else { $null })
    Source = $source
    Route = $route
    Proxy = $proxy
    StateWritable = if ($diag -and $diag.stateWritable -is [bool]) { $diag.stateWritable } else { $null }
    ManifestTrustConfigured = if ($diag -and $diag.manifestTrustConfigured -is [bool]) { $diag.manifestTrustConfigured } else { $null }
    ManifestRevision = $manifestRev
    ErrorCode = $errCode
    ConsecutiveFailures = $failures
    Stage = if ($diag -and $allowedStages -ccontains $diag.stage) { $diag.stage } else { $null }
    Category = if ($diag -and $allowedCats -ccontains $diag.category) { $diag.category } else { $null }
    DetailCode = if ($diag) { SafeDetail $diag.detailCode } else { $null }
    HttpStatus = $httpStatus
    DurationMs = $durationMs
    SelfUpdateStatus = $suStatus
    SelfUpdateErrorCode = $suErr
  }
  return [pscustomobject]$out
}

$liveSnapshot = if ($SyncSnapshot) { ConvertFrom-Json @jsonReadOptions -InputObject $SyncSnapshot }
$syncDiagnostics = @(Get-SyncDiagnosis $installDirectory $liveSnapshot)
$calibration = @(if (!$SyncSnapshot -or $liveSnapshot.account) { Get-CalibrationDiagnosis $installDirectory $liveSnapshot.account })
$helperVersion = if ([IO.File]::Exists($executable)) { [Diagnostics.FileVersionInfo]::GetVersionInfo($executable).ProductVersion }
$ledgerStatus = if ($helperVersion -and [version]$helperVersion -ge [version]'3.6.0') {
  try {
    $log = Join-Path $InstallRoot 'startup.log'
    # Report successful computations for this process, not a relay acknowledgement.
    $observed = if ($helperProcessCount -eq 1 -and [IO.File]::Exists($log)) {
      $started = $helperProcess.StartTime.ToUniversalTime()
      foreach ($line in [IO.File]::ReadLines($log)) {
        if ($line -cmatch "^([^ ]+) ledger-(scan|calibrate|upload) pid=$($helperProcess.Id)$" -and
            [DateTimeOffset]::Parse($Matches[1]).UtcDateTime -ge $started) { $Matches[2] }
      }
    }
    [pscustomobject]@{ ObservedWorkers = @($observed | Select-Object -Unique) }
  } catch { [pscustomobject]@{ State = 'Unreadable' } }
}

[pscustomobject]@{
  Installed = $installed
  HelperVersion = $helperVersion
  LedgerShadow = Get-LedgerDiagnosis $installDirectory
  Ledger = $ledgerStatus
  UpdateDiagnostics = Get-UpdateDiagnosis $installDirectory
  SyncDiagnostics = $syncDiagnostics
  Calibration = $calibration
  ActivationState = $activationState
  StageCodes = [string[]]@($stageCodes | Select-Object -Unique)
  TaskFound = $taskFound
  TaskActionMatches = $taskActionMatches
  TaskState = $taskState
  HelperFilePresent = $helperFilePresent
  HelperProcessCount = $helperProcessCount
  HelperWindowless = $helperWindowless
  StartupPromptVisible = $startupPromptVisible
  CodexRunning = $codexRunning
  CdpEndpointFound = $cdpEndpointFound
  MainPageFound = $mainPageFound
  CardVisible = $cardVisible
  CardKind = $cardKind
  NetworkMode = $networkDiagnosis.NetworkMode
  ProxySource = $networkDiagnosis.ProxySource
  ProxyEndpoint = $networkDiagnosis.ProxyEndpoint
  LastRequestError = $networkDiagnosis.LastRequestError
  NetworkCheckedAt = $networkDiagnosis.NetworkCheckedAt
  WindowCount = $windowCount
  VisibleCardCount = $visibleCardCount
  UninspectedWindowCount = $uninspectedWindowCount
}
