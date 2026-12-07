import argparse
import ipaddress
import json
import os
import re
import subprocess
import time
from pathlib import Path
from typing import Any
from urllib.parse import parse_qsl, urlsplit
from urllib.request import Request, ProxyHandler, build_opener

import websocket



class PageInjectionError(RuntimeError):
    pass


_UNREPORTED_CDP_PORTS_PS = (
    "try { foreach ($row in @(Get-CimInstance -Namespace 'root/StandardCimv2' "
    "-ClassName 'MSFT_NetTCPConnection' -Filter 'State = 0 AND RemotePort = 0' -ErrorAction Stop)) { "
    "$state=-1; $remotePort=-1; $localPort=-1; $owner=-1; "
    "if (-not [int]::TryParse([string]$row.State,[ref]$state) -or $state -ne 0 -or "
    "-not [int]::TryParse([string]$row.RemotePort,[ref]$remotePort) -or $remotePort -ne 0 -or "
    "-not [int]::TryParse([string]$row.LocalPort,[ref]$localPort) -or $localPort -lt 1 -or $localPort -gt 65535 -or "
    "-not [int]::TryParse([string]$row.OwningProcess,[ref]$owner) -or $ids -notcontains $owner) { continue }; "
    "$localAddress=$null; $remoteAddress=$null; "
    "if (-not [Net.IPAddress]::TryParse([string]$row.LocalAddress,[ref]$localAddress) -or "
    "-not [Net.IPAddress]::TryParse([string]$row.RemoteAddress,[ref]$remoteAddress)) { continue }; "
    "if (($localAddress.Equals([Net.IPAddress]::Loopback) -and $remoteAddress.Equals([Net.IPAddress]::Any)) -or "
    "($localAddress.Equals([Net.IPAddress]::IPv6Loopback) -and $remoteAddress.Equals([Net.IPAddress]::IPv6Any))) { Write-Output $localPort } "
    "} } catch {}; $null=$true"
)


def _is_local_cdp_websocket(value: Any, port: int | None = None) -> bool:
    if not isinstance(value, str):
        return False
    try:
        uri = urlsplit(value)
        return (uri.scheme == "ws" and uri.hostname is not None
                and str(ipaddress.ip_address(uri.hostname)) in {"127.0.0.1", "::1"} and uri.port is not None
                and (port is None or uri.port == port) and uri.username is None and uri.password is None)
    except ValueError:
        return False


def _discover_debug_port() -> int:
    if os.name != "nt":
        raise PageInjectionError("automatic Codex debug-port discovery requires Windows")
    command = (
        "$ErrorActionPreference='Stop'; "
        "$ids=@(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue | "
        "Select-Object -ExpandProperty Id); "
        "if ($ids.Count -eq 0) { exit 0 }; "
        "foreach ($line in (netstat -ano -p tcp)) { "
        "$parts=($line -replace '^\\s+','') -split '\\s+'; "
        "if ($parts.Count -lt 5 -or $parts[0] -ne 'TCP' -or "
        "$parts[3] -ne 'LISTENING' -or $ids -notcontains ([int]$parts[4])) { continue }; "
        "if ($parts[1] -match '^(127\\.0\\.0\\.1|\\[::1\\]):(\\d+)$') { "
        "Write-Output $Matches[2] } }; " + _UNREPORTED_CDP_PORTS_PS
    )
    try:
        result = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command],
            capture_output=True,
            text=True,
            timeout=8,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise PageInjectionError("could not inspect Codex debug port") from exc
    if result.returncode != 0:
        raise PageInjectionError("could not inspect Codex debug port")
    ports = {int(value) for value in result.stdout.split() if value.isdigit()}
    if not ports:
        raise PageInjectionError("no Codex debug port found")
    valid_ports: list[int] = []
    for port in sorted(ports):
        if not 1 <= port <= 65535:
            continue
        try:
            candidates = [
                value
                for value in _targets(port)
                if _is_codex_main_page(value)
            ]
        except PageInjectionError:
            continue
        if any(_is_local_cdp_websocket(candidate.get("webSocketDebuggerUrl"), port) for candidate in candidates):
            valid_ports.append(port)
    if len(valid_ports) != 1:
        raise PageInjectionError(f"expected one Codex debug port, found {len(valid_ports)}")
    return valid_ports[0]


def resolve_port(port: int | None) -> int:
    if port is None:
        return _discover_debug_port()
    if type(port) is not int or not 1 <= port <= 65535:
        raise PageInjectionError("port must be between 1 and 65535")
    return port


def load_native_quota_script() -> str:
    return (Path(__file__).resolve().parents[1] / "native-patch" / "native_patch.js").read_text(encoding="utf-8")


def _targets(port: int) -> list[dict[str, Any]]:
    port = resolve_port(port)
    try:
        request = Request(f"http://127.0.0.1:{port}/json/list", method="GET")
        with build_opener(ProxyHandler({})).open(request, timeout=3) as response:
            values = json.loads(response.read().decode("utf-8"))
    except Exception as exc:
        raise PageInjectionError(f"CDP endpoint unavailable on port {port}") from exc
    if not isinstance(values, list):
        raise PageInjectionError("CDP target list is invalid")
    return [value for value in values if isinstance(value, dict) and value.get("type") == "page"]


def _is_codex_main_page(value: dict[str, Any]) -> bool:
    url = value.get("url")
    if not isinstance(url, str) or not re.match(r"\Aapp://-/index\.html(?:\Z|[?#])", url, re.IGNORECASE):
        return False
    return not any(name.lower() == "initialroute" and re.search(r"(?:^|[/\-])overlay(?:/|\Z)", route, re.IGNORECASE)
                   for name, route in parse_qsl(urlsplit(url).query))


def _main_page_targets(port: int) -> list[dict[str, Any]]:
    return [
        value for value in _targets(port)
        if _is_codex_main_page(value) and _is_local_cdp_websocket(value.get("webSocketDebuggerUrl"), port)
    ]


def target_info(port: int) -> dict[str, Any]:
    candidates = _main_page_targets(port)
    if len(candidates) != 1:
        raise PageInjectionError(f"expected one Codex page target, found {len(candidates)}")
    target = candidates[0]
    if not isinstance(target.get("webSocketDebuggerUrl"), str):
        raise PageInjectionError("target has no WebSocket debugger URL")
    return target


def _connect(target: dict[str, Any]) -> websocket.WebSocket:
    if not _is_local_cdp_websocket(target.get("webSocketDebuggerUrl")):
        raise PageInjectionError("target has an invalid local WebSocket debugger URL")
    try:
        return websocket.create_connection(
            target["webSocketDebuggerUrl"],
            timeout=5,
            http_proxy_host=None,
            http_proxy_port=None,
            http_no_proxy=["127.0.0.1", "::1"],
            suppress_origin=True,
        )
    except Exception as exc:
        raise PageInjectionError("could not connect to Codex renderer") from exc


def _send_command(
    connection: websocket.WebSocket,
    method: str,
    params: dict[str, Any] | None,
    command_id: int,
) -> Any:
    try:
        connection.send(json.dumps({"id": command_id, "method": method, "params": params or {}}))
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            message = json.loads(connection.recv())
            if not isinstance(message, dict):
                raise PageInjectionError(f"invalid CDP response: {method}")
            if message.get("id") != command_id:
                continue
            if "error" in message:
                raise PageInjectionError(f"CDP command failed: {method}")
            result = message.get("result")
            if not isinstance(result, dict):
                raise PageInjectionError(f"invalid CDP result: {method}")
            return result
        raise PageInjectionError(f"CDP command timed out: {method}")
    except (websocket.WebSocketException, OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise PageInjectionError(f"CDP communication failed: {method}") from exc


def _evaluate(connection: websocket.WebSocket, expression: str, command_id: int) -> Any:
    response = _send_command(
        connection,
        "Runtime.evaluate",
        {"expression": expression, "returnByValue": True},
        command_id,
    )
    result = response.get("result")
    if not isinstance(result, dict):
        raise PageInjectionError("invalid page evaluation result")
    if response.get("exceptionDetails") or result.get("subtype") == "error":
        raise PageInjectionError("page injection script failed")
    return result.get("value")


# Installation readiness is independent of sidebar visibility and Statsig flags.
NATIVE_PATCH_READY_SCRIPT = """(() => {
  const trigger = document.getElementById('codex-quota-trigger');
  const popover = document.getElementById('codex-quota-popover');
  return trigger instanceof HTMLButtonElement && trigger.isConnected &&
    ['local', 'official'].includes(trigger.getAttribute('data-cq-kind')) &&
    trigger.getAttribute('aria-controls') === 'codex-quota-popover' &&
    popover instanceof HTMLElement && popover.isConnected &&
    document.querySelectorAll('#codex-quota-trigger').length === 1 &&
    document.querySelectorAll('#codex-quota-popover').length === 1;
})()"""


def native_patch_present(port: int, target: dict[str, Any] | None = None) -> bool:
    connection = _connect(target or target_info(port))
    try:
        value = _evaluate(
            connection,
            NATIVE_PATCH_READY_SCRIPT,
            1,
        )
        return value is True
    finally:
        connection.close()


def _patch_connection(connection: websocket.WebSocket, persist: bool = True, wait_seconds: float = 30.0) -> None:
    if wait_seconds <= 0:
        raise ValueError("wait_seconds must be positive")
    script = load_native_quota_script()
    if persist:
        _send_command(connection, "Page.enable", {}, 1)
        _send_command(
            connection,
            "Page.addScriptToEvaluateOnNewDocument",
            {"source": script},
            2,
        )
    _evaluate(connection, script, 3)
    deadline = time.monotonic() + wait_seconds
    while time.monotonic() < deadline:
        if _evaluate(
            connection,
            NATIVE_PATCH_READY_SCRIPT,
            4,
        ) is True:
            return
        time.sleep(0.25)
    raise PageInjectionError("official quota entry was not installed")


def install_native_patch(port: int, persist: bool = True, wait_seconds: float = 30.0) -> None:
    """Patch each main page over its own CDP session."""
    targets = _main_page_targets(port)
    if not targets:
        raise PageInjectionError("no Codex page targets found")
    for target in targets:
        connection = _connect(target)
        try:
            _patch_connection(connection, persist=persist, wait_seconds=wait_seconds)
        finally:
            connection.close()


def inject(port: int) -> None:
    """Enable the official quota entry."""
    install_native_patch(port)


def card_present(port: int, target: dict[str, Any] | None = None) -> bool:
    """Return whether a local/official plugin entry or supported legacy card is visible."""
    connection = _connect(target or target_info(port))
    try:
        value = _evaluate(
            connection,
            """(() => {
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
                  return true;
                }
              }
              if (trigger) return false;
              const visible = (element) => element instanceof HTMLElement && !element.hidden && element.offsetParent !== null;
              const fallback = document.getElementById('codex-official-usage-host');
              if (visible(fallback) && fallback.querySelector(
                '[data-cq-layout="thread-v2"], [data-cq-layout="thread-v2-fallback"], .cq-compact-fallback'
              )) return true;
              const compact = [...document.querySelectorAll('.codex-native-compact-usage')].find((card) =>
                visible(card) && card.querySelector('[data-cq-layout="thread-v2"]'));
              if (compact) return true;
              return [...document.querySelectorAll("[role='status']")].filter((card) =>
                visible(card) &&
                card.classList.contains("rounded-2xl") &&
                Boolean(card.querySelector("progress[max='100']")) &&
                ((card.classList.contains("border") &&
                  card.classList.contains("bg-token-main-surface-primary")) ||
                 (card.classList.contains("ring-border") &&
                  card.classList.contains("bg-surface/80")))).length === 1;
            })()""",
            1,
        )
        return value is True
    finally:
        connection.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="Inject the quota card into a Codex renderer page")
    parser.add_argument("--port", type=int, default=None, help="CDP port; omitted means detect it from ChatGPT.exe")
    args = parser.parse_args()
    try:
        port = resolve_port(args.port)
    except PageInjectionError as exc:
        print(str(exc))
        return 2
    try:
        target_info(port)
    except PageInjectionError as exc:
        print(str(exc))
        return 2
    try:
        inject(port)
    except PageInjectionError as exc:
        print(str(exc))
        return 2
    print("injected")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
