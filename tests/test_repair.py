import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import websocket

from codex_quota.page_injector import PageInjectionError, _evaluate
from codex_quota.repair import (
    RepairMatchError,
    discover_latest_package,
    inspect_package,
    repair_once,
    wait_for_repair,
    watch,
)


class RepairTests(unittest.TestCase):
    def _package(self, name="OpenAI.Codex", version="26.715.10079.0", parent=None):
        folder = Path(tempfile.mkdtemp(prefix=f"OpenAI.Codex_{version}_", dir=parent))
        (folder / "app").mkdir()
        (folder / "app" / "ChatGPT.exe").write_bytes(b"test")
        (folder / "AppxManifest.xml").write_text(
            f'<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10">'
            f'<Identity Name="{name}" Version="{version}" /></Package>',
            encoding="utf-8",
        )
        return folder

    def test_matches_known_structure(self):
        match = inspect_package(self._package())
        self.assertEqual(match.package_name, "OpenAI.Codex")

    def test_rejects_other_package(self):
        with self.assertRaises(RepairMatchError):
            inspect_package(self._package(name="Other.App"))

    def test_discovers_highest_manifest_version(self):
        parent = Path(tempfile.mkdtemp())
        self._package(version="26.715.10079.0", parent=parent)
        newer = self._package(version="26.716.10000.0", parent=parent)
        match = discover_latest_package(parent)
        self.assertEqual(match.version, "26.716.10000.0")
        self.assertEqual(match.root, str(newer))

    def test_rejects_duplicate_latest_version(self):
        parent = Path(tempfile.mkdtemp())
        self._package(version="26.716.10000.0", parent=parent)
        self._package(version="26.716.10000.0", parent=parent)
        with self.assertRaises(RepairMatchError):
            discover_latest_package(parent)

    def test_detects_registered_package_without_opening_installed_manifest(self):
        records = [
            {"root": r"C:\Packages\Old", "name": "OpenAI.Codex", "version": "26.900.1.0"},
            {"root": r"C:\Packages\New", "name": "OpenAI.Codex", "version": "26.1027.6604.0"},
        ]
        with patch("codex_quota.repair.os.name", "nt"), \
             patch.dict("codex_quota.repair.os.environ", {"CODEX_PACKAGE_PARENT": ""}), \
             patch("codex_quota.repair.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout=json.dumps(records))), \
             patch("codex_quota.repair.inspect_package") as inspect:
            match = discover_latest_package()
        inspect.assert_not_called()
        self.assertEqual(match.version, "26.1027.6604.0")

    def test_repair_validates_before_injecting(self):
        package = self._package()
        with patch("codex_quota.repair.inject") as inject:
            with self.assertRaises(RepairMatchError):
                repair_once(package_root=package / "missing", port=9222)
            inject.assert_not_called()
            match = repair_once(package_root=package, port=9222)
        inject.assert_called_once_with(9222)
        self.assertEqual(match.version, "26.715.10079.0")

    def test_watch_repairs_when_card_is_missing(self):
        package = self._package()
        target = {"id": "1", "url": "app://-/index.html", "title": "Codex", "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/1"}
        messages = []
        with patch("codex_quota.repair.discover_latest_package", return_value=inspect_package(package)), \
             patch("codex_quota.repair._main_page_targets", return_value=[target]), \
             patch("codex_quota.repair._connect", return_value=MagicMock()), \
             patch("codex_quota.repair._patch_connection") as patch_connection:
            watch(port=9222, interval=1, max_cycles=1, write=messages.append)
        patch_connection.assert_called_once()
        self.assertIn('"repaired": true', messages[0])

    def test_watch_keeps_connection_when_native_patch_is_present(self):
        package = self._package()
        target = {"id": "1", "url": "app://-/index.html", "title": "Codex", "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/1"}
        messages = []
        with patch("codex_quota.repair.discover_latest_package", return_value=inspect_package(package)), \
             patch("codex_quota.repair._main_page_targets", return_value=[target]), \
             patch("codex_quota.repair._connect", return_value=MagicMock()), \
             patch("codex_quota.repair._patch_connection") as patch_connection, \
             patch("codex_quota.repair._evaluate", return_value=True):
            watch(port=9222, interval=1, refresh_interval=60, max_cycles=2, sleep=lambda _: None, write=messages.append)
        patch_connection.assert_called_once()
        self.assertIn('"reason": "restore"', messages[0])

    def test_wait_retries_a_disconnected_renderer(self):
        package = inspect_package(self._package())
        disconnected = MagicMock()
        disconnected.recv.side_effect = websocket.WebSocketConnectionClosedException("closed")
        attempts = iter([disconnected, None])

        def repair(**_):
            connection = next(attempts)
            if connection is not None:
                _evaluate(connection, "true", 1)
            return package

        with patch("codex_quota.repair.repair_once", side_effect=repair) as repair_once_mock, \
             patch("codex_quota.repair.time.sleep"):
            self.assertEqual(wait_for_repair(timeout=1), package)
        self.assertEqual(repair_once_mock.call_count, 2)

    def test_watch_closes_and_reconnects_after_transport_failure(self):
        package = inspect_package(self._package())
        disconnected, replacement = MagicMock(), MagicMock()
        disconnected.recv.side_effect = websocket.WebSocketConnectionClosedException("closed")
        replacement.recv.return_value = '{"id": 1, "result": {"result": {"value": true}}}'
        with patch("codex_quota.repair.discover_latest_package", return_value=package), \
             patch("codex_quota.repair._main_page_targets", return_value=[{"webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/1"}]), \
             patch("codex_quota.repair._connect", side_effect=[disconnected, replacement]) as connect, \
             patch("codex_quota.repair._patch_connection", side_effect=lambda connection, **_: _evaluate(connection, "true", 1)):
            watch(port=9222, max_cycles=2, sleep=lambda _: None, write=lambda _: None)
        self.assertEqual(connect.call_count, 2)
        disconnected.close.assert_called_once_with()
        replacement.close.assert_called_once_with()

    def test_title_change_keeps_the_existing_injection_session(self):
        package = inspect_package(self._package())
        first = {"id": "1", "url": "app://-/index.html", "title": "First chat", "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/1"}
        second = {**first, "title": "Second chat"}
        with patch("codex_quota.repair.discover_latest_package", return_value=package), \
             patch("codex_quota.repair._main_page_targets", side_effect=[[first], [second]]), \
             patch("codex_quota.repair._connect", return_value=MagicMock()) as connect, \
             patch("codex_quota.repair._patch_connection") as install, \
             patch("codex_quota.repair._evaluate", return_value=True):
            watch(port=9222, max_cycles=2, sleep=lambda _: None, write=lambda _: None)
        connect.assert_called_once()
        install.assert_called_once()

    def test_watch_keeps_other_renderers_when_one_disconnects(self):
        package = inspect_package(self._package())
        targets = [{"webSocketDebuggerUrl": f"ws://127.0.0.1:9222/devtools/page/{i}"} for i in range(2)]
        stable, retired, replacement = MagicMock(), MagicMock(), MagicMock()

        def evaluate(connection, *_):
            if connection is retired:
                raise PageInjectionError("renderer disconnected")
            return True

        with patch("codex_quota.repair.discover_latest_package", return_value=package) as discover, \
             patch("codex_quota.repair._main_page_targets", return_value=targets), \
             patch("codex_quota.repair._connect", side_effect=[stable, retired, replacement]) as connect, \
             patch("codex_quota.repair._patch_connection"), \
             patch("codex_quota.repair._evaluate", side_effect=evaluate):
            watch(port=9222, max_cycles=3, sleep=lambda _: None, write=lambda _: None)
        self.assertEqual([call.args[0] for call in connect.call_args_list], [targets[0], targets[1], targets[1]])
        discover.assert_called_once()
        for connection in (stable, retired, replacement):
            connection.close.assert_called_once_with()

    def test_unreadable_manifest_is_a_reportable_package_error(self):
        package = self._package()
        error = PermissionError("synthetic manifest access denied")
        with patch("codex_quota.repair.ET.parse", side_effect=error):
            with self.assertRaises(RepairMatchError) as raised:
                inspect_package(package)
        self.assertIs(raised.exception.__cause__, error)
