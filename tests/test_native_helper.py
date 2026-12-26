import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
NATIVE_SOURCE = (ROOT / "native-patch" / "CodexNativeQuotaPatch.cs").read_text(encoding="utf-8")
SKILL_NATIVE_SOURCE = (
    ROOT / "skills" / "codex-usage-card" / "assets" / "native-patch" / "CodexNativeQuotaPatch.cs"
).read_text(encoding="utf-8")
REGISTER_SCRIPT = (ROOT / "scripts" / "register_usage_card_task.ps1").read_text(encoding="utf-8")
SKILL_INSTALL_SCRIPT = (
    ROOT / "skills" / "codex-usage-card" / "scripts" / "install.ps1"
).read_text(encoding="utf-8")
ROOT_INSTALL_SCRIPT = (ROOT / "install.ps1").read_text(encoding="utf-8")


class NativeHelperTests(unittest.TestCase):
    def test_codex_update_recovery_is_version_independent(self):
        self.assertNotIn("WindowsApps", NATIVE_SOURCE.replace(r'Microsoft\WindowsApps\pwsh.exe', ''))
        self.assertNotIn("^(ChatGPT|Codex)$", NATIVE_SOURCE)
        self.assertIn("foreach (var process in FindCodexRootProcesses()) processIds.Add(process.ProcessId)", NATIVE_SOURCE)
        self.assertIn("FindListeningPortsAsync(processIds)", NATIVE_SOURCE)
        self.assertIn("IsCodexPageUrl(target.Url)", NATIVE_SOURCE)

    def test_codex_restart_wait_is_event_driven(self):
        self.assertIn("SetWinEventHook", NATIVE_SOURCE)
        self.assertIn("GetMessage(out message", NATIVE_SOURCE)
        self.assertNotIn("Win32_ProcessStartTrace", NATIVE_SOURCE)
        self.assertIn("if (InspectCodexStartup()) return", NATIVE_SOURCE)

    def test_legacy_startup_restarts_only_new_unconnected_roots(self):
        self.assertIn("ObservedCodexRoots.Add(process.Identity)", NATIVE_SOURCE)
        self.assertIn("if (ObservedCodexRoots.Contains(root.Identity)) continue", NATIVE_SOURCE)
        self.assertIn("if (!ObservedCodexRoots.Add(root.Identity)) return", NATIVE_SOURCE)
        self.assertIn("RelaunchWithRemoteDebugging(root, login)", NATIVE_SOURCE)
        self.assertIn('StartsWith("OpenAI.Codex_", StringComparison.OrdinalIgnoreCase)', NATIVE_SOURCE)
        self.assertIn(r'Regex.IsMatch(commandLine, "(?:^|\\s)--(?:type=|open-skydive(?:\\s|$))"', NATIVE_SOURCE)
        self.assertIn('args[0] == "--launch"', NATIVE_SOURCE)
        self.assertLess(NATIVE_SOURCE.index("if (launchRequested)"), NATIVE_SOURCE.index('Local\\CodexUsageCard.Helper'))
        self.assertIn("--remote-debugging-address=127.0.0.1", NATIVE_SOURCE)
        self.assertIn("--remote-debugging-port=", NATIVE_SOURCE)
        self.assertIn("--remote-allow-origins=http://127.0.0.1:", NATIVE_SOURCE)
        self.assertIn("activation.ActivateApplication(appId, arguments, 0, out processId)", NATIVE_SOURCE)
        self.assertIn("CoCreateInstance(ref classId, IntPtr.Zero, 4, ref interfaceId, out activation)", NATIVE_SOURCE)
        self.assertIn("Get-AppxPackageManifest", NATIVE_SOURCE)
        self.assertNotIn("ProcThreadAttributeParentProcess", NATIVE_SOURCE)
        self.assertNotIn("using (var replacement = Process.Start(startInfo))", NATIVE_SOURCE)
        launch = NATIVE_SOURCE[NATIVE_SOURCE.index("private static void LaunchCodex()"):NATIVE_SOURCE.index("private static string FindInstalledCodexAppId()")]
        self.assertIn("process.Kill()", launch)
        self.assertIn("process.WaitForExit(5000)", launch)
        self.assertIn("process.StartTime.ToUniversalTime().Ticks / 10 != expectedTicks / 10", launch)
        self.assertNotIn("StartupPromptPanel.Show", NATIVE_SOURCE)
        self.assertNotIn("CloseMainWindow()", launch)
        self.assertIn("Get-AppxPackage -Name OpenAI.Codex", NATIVE_SOURCE)

    def test_official_usage_is_fetched_by_the_helper_and_only_payload_enters_the_page(self):
        self.assertIn("https://chatgpt.com/backend-api/wham/usage", NATIVE_SOURCE)
        self.assertIn('request.Headers["ChatGPT-Account-ID"]', NATIVE_SOURCE)
        self.assertIn("__codexQuotaOfficialRequest__", NATIVE_SOURCE)
        self.assertIn("__codexQuotaUpdateOfficial", NATIVE_SOURCE)
        self.assertIn('"usedPercent"', NATIVE_SOURCE)
        self.assertIn('"resetAt"', NATIVE_SOURCE)
        self.assertNotIn("Console.WriteLine", NATIVE_SOURCE)

    def test_official_requests_require_an_account_and_have_no_api_key_path(self):
        self.assertIn("ResolveLoginConfiguration(out account)", NATIVE_SOURCE)
        self.assertIn("if (socket.Login.AccountKey == null || socket.Login.Dormant", NATIVE_SOURCE)
        for removed in ("LoadApiConfiguration", "FetchApiPayload", "ApiConfiguration", "__codexQuotaUpdateApi", "__codexQuotaApiRequest__"):
            self.assertNotIn(removed, NATIVE_SOURCE)
        self.assertIn('String.Equals(mode, "apikey", StringComparison.OrdinalIgnoreCase)', NATIVE_SOURCE)
        # The field type distinguishes legacy API login. Its value must be skipped.
        self.assertEqual(NATIVE_SOURCE.count('OPENAI_API_KEY'), 1)
        self.assertRegex(NATIVE_SOURCE, r'if \(reader.LocalName == "OPENAI_API_KEY"\)\s*\{\s*(?://[^\n]+\s*)?if \(reader.GetAttribute\("type"\) == "string"\) hasApiKey = true;\s*reader.Skip\(\);')
        self.assertIn('if (reader.LocalName != "tokens") { reader.Skip(); continue; }', NATIVE_SOURCE)
        self.assertIn('if (type == "null") return hasApiKey ? LoginMode.ApiDormant : LoginMode.LoggedOut;', NATIVE_SOURCE)
        self.assertIn('if (name != "account_id" && name != "access_token") { reader.Skip(); continue; }', NATIVE_SOURCE)
        self.assertIn('if (!hasTokenFields) return hasApiKey ? LoginMode.ApiDormant : LoginMode.LoggedOut;', NATIVE_SOURCE)
        self.assertIn(
            """        if (String.IsNullOrWhiteSpace(accessToken) || String.IsNullOrWhiteSpace(accountId))
            throw new InvalidOperationException();""",
            NATIVE_SOURCE,
        )

    def test_page_error_payloads_are_stable_codes_without_raw_messages(self):
        self.assertIn('"NETWORK_ERROR"', NATIVE_SOURCE)
        self.assertIn('{ "errorCode", "INVALID_RESPONSE" }', NATIVE_SOURCE)
        self.assertIn('"AUTH_REQUIRED"', NATIVE_SOURCE)
        self.assertIn('"RATE_LIMITED"', NATIVE_SOURCE)
        self.assertIn('WebErrorPayload(exception)', NATIVE_SOURCE)
        self.assertNotIn("usage network request failed", NATIVE_SOURCE)
        self.assertNotIn("usage response is invalid", NATIVE_SOURCE)
        self.assertNotIn("exception.Message", NATIVE_SOURCE)

    def test_graphical_doctor_uses_required_powershell_7_without_a_console(self):
        self.assertIn('@"PowerShell\\7\\pwsh.exe"', NATIVE_SOURCE)
        self.assertIn('CreateNoWindow = true', NATIVE_SOURCE)
        self.assertIn('WindowStyle = ProcessWindowStyle.Hidden', NATIVE_SOURCE)
        self.assertIn('SanitizeDiagnosis(', NATIVE_SOURCE)

    def test_skill_helper_source_matches_the_project_source(self):
        self.assertEqual(NATIVE_SOURCE, SKILL_NATIVE_SOURCE)

    def test_scheduled_task_uses_the_current_project_helper(self):
        self.assertIn("Split-Path -Parent $PSScriptRoot", REGISTER_SCRIPT)
        self.assertIn("Codex Usage Card", REGISTER_SCRIPT)
        self.assertIn("native-patch\\CodexNativeQuotaPatch.next.exe", REGISTER_SCRIPT)
        self.assertIn("-MultipleInstances IgnoreNew", REGISTER_SCRIPT)
        self.assertIn("-RestartCount 3", REGISTER_SCRIPT)

    def test_renamed_installer_migrates_only_the_exact_legacy_task(self):
        self.assertIn("[string]$TaskName = 'Codex Usage Card'", SKILL_INSTALL_SCRIPT)
        self.assertIn("'CodexUsageCard'", SKILL_INSTALL_SCRIPT)
        self.assertIn("$legacyTaskName = 'Codex Quota Card Repair'", SKILL_INSTALL_SCRIPT)
        self.assertIn("'CodexBar'", SKILL_INSTALL_SCRIPT)
        self.assertIn("The legacy task action does not match", SKILL_INSTALL_SCRIPT)
        self.assertIn("$taskActionMatches $legacyTask $legacyExecutable", SKILL_INSTALL_SCRIPT)
        self.assertIn("Unregister-ScheduledTask", SKILL_INSTALL_SCRIPT)
        self.assertIn("WaitForExit(5000)", SKILL_INSTALL_SCRIPT)
        self.assertLess(
            SKILL_INSTALL_SCRIPT.index("Start-ScheduledTask -TaskPath '\\' -TaskName $TaskName"),
            SKILL_INSTALL_SCRIPT.index(
                "Unregister-ScheduledTask -TaskPath '\\' -TaskName $legacyTaskName"
            ),
        )
        self.assertIn("$archiveName = 'codex-usage-card.skill.zip'", ROOT_INSTALL_SCRIPT)
        self.assertIn("'scripts\\doctor.ps1'", ROOT_INSTALL_SCRIPT)
        self.assertIn("'scripts\\official_shortcuts.ps1'", ROOT_INSTALL_SCRIPT)

    def test_release_metadata_matches_documented_installation(self):
        tag = re.search(r"\$releaseTag = '(v\d+\.\d+\.\d+)(-dev)?'", ROOT_INSTALL_SCRIPT)
        digest = re.search(r"\$expectedSha256 = '([A-F0-9]{64})'", ROOT_INSTALL_SCRIPT)
        self.assertIsNotNone(tag)
        self.assertIsNotNone(digest)
        self.assertIn(f"/{tag[1]}/install.ps1", (ROOT / 'README.md').read_text(encoding='utf-8'))
        version = tag[1] + (tag[2] or '')
        notes = (ROOT / 'docs' / 'releases' / f'{version}.md').read_text(encoding='utf-8')
        self.assertIn(f"/{version}/install.ps1", notes)
        self.assertIn(digest[1], notes)


if __name__ == "__main__":
    unittest.main()
