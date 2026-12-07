import argparse
import json
import os
import re
import subprocess
import time
import xml.etree.ElementTree as ET
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Callable

from .page_injector import (
    PageInjectionError,
    NATIVE_PATCH_READY_SCRIPT,
    _connect,
    _evaluate,
    _main_page_targets,
    _patch_connection,
    inject,
    resolve_port,
)


class RepairMatchError(RuntimeError):
    pass


@dataclass(frozen=True)
class PackageMatch:
    root: str
    package_name: str
    version: str
    executable: str


def _version_key(version: str) -> tuple[int, int, int, int]:
    values = tuple(int(part) for part in version.split("."))
    if len(values) != 4:
        raise RepairMatchError("invalid package version")
    return values


def inspect_package(root: str | Path) -> PackageMatch:
    package_root = Path(root)
    if any(part.casefold() == "windowsapps" for part in package_root.resolve().parts):
        raise RepairMatchError("use registered package metadata for WindowsApps")
    manifest_path = package_root / "AppxManifest.xml"
    executable = package_root / "app" / "ChatGPT.exe"
    if not manifest_path.is_file():
        raise RepairMatchError("AppxManifest.xml not found")
    if not executable.is_file():
        raise RepairMatchError("app/ChatGPT.exe not found")
    try:
        document = ET.parse(manifest_path)
        identity = next(element for element in document.getroot() if element.tag.endswith("Identity"))
    except (OSError, ET.ParseError, StopIteration) as exc:
        raise RepairMatchError("could not read a valid AppxManifest.xml") from exc
    name = identity.attrib.get("Name")
    version = identity.attrib.get("Version")
    if name != "OpenAI.Codex":
        raise RepairMatchError("unexpected package name")
    if not version or not re.fullmatch(r"\d+\.\d+\.\d+\.\d+", version):
        raise RepairMatchError("invalid package version")
    return PackageMatch(str(package_root), name, version, "app/ChatGPT.exe")


def _matches_in_parent(parent: Path) -> list[PackageMatch]:
    if any(part.casefold() == "windowsapps" for part in parent.resolve().parts):
        raise RepairMatchError("use registered package metadata for WindowsApps")
    if not parent.is_dir():
        raise RepairMatchError("Codex package directory not found")
    try:
        candidates = [
            child
            for child in parent.iterdir()
            if child.is_dir() and child.name.startswith("OpenAI.Codex_")
        ]
    except OSError as exc:
        raise RepairMatchError("Codex package directory cannot be read") from exc
    matches: list[PackageMatch] = []
    for candidate in candidates:
        try:
            matches.append(inspect_package(candidate))
        except RepairMatchError:
            continue
    return matches


def _registered_packages() -> list[PackageMatch]:
    if os.name != "nt":
        return []
    command = (
        "$ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.Encoding]::UTF8; "
        "$matches=@(Get-AppxPackage -Name 'OpenAI.Codex' | ForEach-Object { "
        "$package=$_; $apps=@((Get-AppxPackageManifest -Package $package.PackageFullName).Package.Applications.Application | "
        "Where-Object { $_.Executable -and $_.Executable.Replace([char]92,[char]47) -ieq 'app/ChatGPT.exe' }); "
        "if ($apps.Count -eq 1) { [pscustomobject]@{ root=$package.InstallLocation; name=$package.Name; version=[string]$package.Version } } "
        "}); ConvertTo-Json -InputObject $matches -Compress"
    )
    try:
        result = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command],
            capture_output=True,
            encoding="utf-8",
            timeout=8,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    if result.returncode != 0:
        return []
    try:
        rows = json.loads(result.stdout.lstrip("\ufeff"))
    except json.JSONDecodeError as exc:
        raise RepairMatchError("invalid registered package metadata") from exc
    if not isinstance(rows, list):
        raise RepairMatchError("invalid registered package list")
    return [
        PackageMatch(row["root"], row["name"], row["version"], "app/ChatGPT.exe")
        for row in rows
        if isinstance(row, dict) and row.get("name") == "OpenAI.Codex"
        and isinstance(row.get("root"), str) and Path(row["root"]).is_absolute()
        and isinstance(row.get("version"), str) and re.fullmatch(r"[0-9]+(?:\.[0-9]+){3}", row["version"])
    ]


def _select_latest(matches: list[PackageMatch]) -> PackageMatch:
    if not matches:
        raise RepairMatchError("OpenAI.Codex package was not found")
    latest_key = max(_version_key(match.version) for match in matches)
    latest = [match for match in matches if _version_key(match.version) == latest_key]
    if len(latest) != 1:
        raise RepairMatchError("multiple OpenAI.Codex packages have the same version")
    return latest[0]


def discover_latest_package(parent: str | Path | None = None) -> PackageMatch:
    """Find the highest manifest version using an exact package contract."""
    if parent is not None:
        return _select_latest(_matches_in_parent(Path(parent)))

    configured_parent = os.environ.get("CODEX_PACKAGE_PARENT")
    if configured_parent:
        try:
            matches = _matches_in_parent(Path(configured_parent))
        except RepairMatchError:
            matches = []
        if matches:
            return _select_latest(matches)
    return _select_latest(_registered_packages())


def repair_once(
    package_root: str | Path | None = None,
    package_parent: str | Path | None = None,
    port: int | None = None,
) -> PackageMatch:
    """Validate the package and enable the client's native quota alert once."""
    actual_port = resolve_port(port)
    match = inspect_package(package_root) if package_root is not None else discover_latest_package(package_parent)
    inject(actual_port)
    return match


def wait_for_repair(
    package_parent: str | Path | None = None,
    port: int | None = None,
    timeout: float = 120.0,
    interval: float = 1.0,
) -> PackageMatch:
    """Wait for Codex's page endpoint, then patch once and exit."""
    if timeout <= 0:
        raise ValueError("timeout must be positive")
    if interval <= 0:
        raise ValueError("interval must be positive")
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            return repair_once(package_parent=package_parent, port=port)
        except (PageInjectionError, RepairMatchError) as exc:
            last_error = exc
            time.sleep(interval)
    if last_error is not None:
        raise last_error
    raise RepairMatchError("Codex did not become ready before timeout")


def watch(
    package_parent: str | Path | None = None,
    port: int | None = None,
    interval: float = 2.0,
    refresh_interval: float = 60.0,
    max_cycles: int | None = None,
    sleep: Callable[[float], None] = time.sleep,
    write: Callable[[str], None] = print,
) -> None:
    """Keep the native alert patch restored when the package or page changes."""
    if interval <= 0:
        raise ValueError("interval must be positive")
    if refresh_interval <= 0:
        raise ValueError("refresh_interval must be positive")
    observed_package: PackageMatch | None = None
    package_check_at = 0.0
    actual_port: int | None = None
    connections = {}
    cycle = 0
    try:
        while max_cycles is None or cycle < max_cycles:
            cycle += 1
            try:
                if actual_port is None:
                    actual_port = resolve_port(port)
                targets = {target["webSocketDebuggerUrl"]: target for target in _main_page_targets(actual_port)}
                if not targets:
                    raise PageInjectionError("no Codex page targets found")
            except PageInjectionError as exc:
                write(str(exc))
                targets = {}
                actual_port = None
            for address in connections.keys() - targets.keys():
                connections.pop(address).close()
            if targets and (observed_package is None or time.monotonic() >= package_check_at):
                try:
                    observed_package = discover_latest_package(package_parent)
                    package_check_at = time.monotonic() + refresh_interval
                except RepairMatchError as exc:
                    write(str(exc))
                    observed_package = None
            if observed_package is not None:
                for address, target in targets.items():
                    try:
                        if address not in connections:
                            connection = _connect(target)
                            connections[address] = connection
                            _patch_connection(connection, persist=True)
                            write(json.dumps({"repaired": True, "reason": "restore", **asdict(observed_package)}, ensure_ascii=True))
                        elif _evaluate(connections[address], NATIVE_PATCH_READY_SCRIPT, 5) is not True:
                            _patch_connection(connections[address], persist=False)
                    except PageInjectionError as exc:
                        write(str(exc))
                        failed = connections.pop(address, None)
                        if failed is not None:
                            failed.close()
            if max_cycles is None or cycle < max_cycles:
                sleep(interval)
    finally:
        for connection in connections.values():
            connection.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="Inspect or restore the Codex quota card")
    parser.add_argument("package_root", nargs="?", type=Path)
    parser.add_argument("--package-parent", type=Path)
    parser.add_argument("--port", type=int, default=None, help="CDP port; omitted means detect it from ChatGPT.exe")
    parser.add_argument("--repair", action="store_true", help="restore the card once")
    parser.add_argument("--wait", action="store_true", help="wait for Codex to become ready, then patch once")
    parser.add_argument("--watch", action="store_true", help="restore after package/page changes")
    parser.add_argument("--interval", type=float, default=2.0)
    parser.add_argument("--timeout", type=float, default=120.0, help="startup wait timeout in seconds")
    args = parser.parse_args()
    if args.package_root is not None and args.package_parent is not None:
        parser.error("package_root and --package-parent cannot be used together")
    if sum(bool(value) for value in (args.repair, args.wait, args.watch)) > 1:
        parser.error("--repair, --wait and --watch are mutually exclusive")
    if args.watch and args.package_root is not None:
        parser.error("--watch discovers the latest package and does not accept package_root")
    try:
        if args.watch:
            watch(args.package_parent, args.port, args.interval, 60.0)
            return 0
        if args.wait:
            match = wait_for_repair(args.package_parent, args.port, args.timeout, args.interval)
            print(json.dumps({"repaired": True, **asdict(match)}, ensure_ascii=True))
            return 0
        if args.repair:
            match = repair_once(args.package_root, args.package_parent, args.port)
            print(json.dumps({"repaired": True, **asdict(match)}, ensure_ascii=True))
            return 0
        match = inspect_package(args.package_root) if args.package_root else discover_latest_package(args.package_parent)
    except (PageInjectionError, RepairMatchError, ValueError) as exc:
        print(str(exc))
        return 2
    print(json.dumps({"matched": True, **asdict(match)}, ensure_ascii=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
