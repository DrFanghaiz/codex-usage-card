# Behavioral regressions for billing phase decoupling (Credits vs Limit reached vs Plan),
# real --usage-worker SQLite ledger + RecentUsage restart, v3 peer paidRanges correction/revocation,
# and lightweight ~60s panel evidence refresh checks without extra official requests or full scans.
# Uses only disposable temp directories, synthetic logs/samples, and a local loopback relay.
param([string]$CompilerPath, [string]$HelperExe)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')

if (-not $CompilerPath) {
    $CompilerPath = Resolve-RoslynCsc
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('card-billing-phase-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

$harnessCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

public static class BillingPhaseRefreshHarness
{
    private static readonly BindingFlags StaticAny = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
    private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer { MaxJsonLength = 80 * 1024 * 1024 }; } }
    private static int checks;

    private static void Assert(bool ok, string message)
    {
        if (!ok) throw new Exception("ASSERT FAILED: " + message);
        checks++;
    }

    private static string AccountHash(string key)
    {
        return key.Replace('+', '-').Replace('/', '_').TrimEnd('=');
    }

    private static long SumModels(object modelsObj)
    {
        long total = 0;
        var list = modelsObj as System.Collections.IEnumerable;
        if (list == null) return 0;
        foreach (Map row in list)
            total += Convert.ToInt64(row["totalTokens"]);
        return total;
    }

    private static Map InvokeWorkerExe(string exePath, string codexHome, Map request)
    {
        var req = new Map(request);
        req["ledger"] = true;
        var psi = new ProcessStartInfo {
            FileName = exePath,
            Arguments = "--usage-worker",
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            StandardOutputEncoding = Utf8
        };
        psi.EnvironmentVariables["CODEX_HOME"] = codexHome;
        using (var proc = Process.Start(psi))
        {
            using (var writer = new StreamWriter(proc.StandardInput.BaseStream, Utf8, 65536))
            {
                writer.WriteLine(Json.Serialize(req));
                writer.WriteLine("-");
                writer.WriteLine("-");
                writer.Flush();
            }
            var stdout = proc.StandardOutput.ReadToEndAsync();
            if (!proc.WaitForExit(30000)) { try { proc.Kill(); } catch { } throw new Exception("Worker timed out"); }
            var text = stdout.Result;
            var lines = text.Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
            int idx = 0;
            while (idx < lines.Length && lines[idx] == "progress") idx++;
            if (proc.ExitCode != 0 || idx >= lines.Length || String.IsNullOrEmpty(lines[idx]))
                throw new Exception("Worker failed exit=" + proc.ExitCode + " out=" + text);
            return (Map)Json.DeserializeObject(lines[idx]);
        }
    }

    private static string TokenEventLine(DateTimeOffset at, long totalIn, long lastIn, double weekUsed, long weekReset, double shortUsed, long shortReset, object balance, bool hasCredits = true, bool unlimited = false)
    {
        var credits = new Dictionary<string, object> { { "has_credits", hasCredits }, { "unlimited", unlimited } };
        if (balance != null) credits["balance"] = balance;
        var rl = new Dictionary<string, object> {
            { "limit_id", "codex" },
            { "plan_type", "pro" },
            { "credits", credits },
            { "primary", new Dictionary<string, object> { { "used_percent", shortUsed }, { "window_minutes", 300 }, { "resets_at", shortReset } } },
            { "secondary", new Dictionary<string, object> { { "used_percent", weekUsed }, { "window_minutes", 10080 }, { "resets_at", weekReset } } }
        };
        var payload = new Dictionary<string, object> {
            { "type", "token_count" },
            { "info", new Dictionary<string, object> {
                { "total_token_usage", new Dictionary<string, object> { { "input_tokens", totalIn }, { "cached_input_tokens", 0 }, { "output_tokens", 0 }, { "total_tokens", totalIn } } },
                { "last_token_usage", new Dictionary<string, object> { { "input_tokens", lastIn }, { "cached_input_tokens", 0 }, { "output_tokens", 0 }, { "total_tokens", lastIn } } }
            } },
            { "rate_limits", rl }
        };
        return Json.Serialize(new Dictionary<string, object> { { "type", "event_msg" }, { "timestamp", at.ToString("o", CultureInfo.InvariantCulture) }, { "payload", payload } });
    }

    private static string SessionHeader(string accountId, string sessionId, string model = "gpt-6.3-astra")
    {
        var meta = Json.Serialize(new Dictionary<string, object> {
            { "type", "session_meta" },
            { "payload", new Dictionary<string, object> { { "creator_account_id", accountId }, { "account_scoped", true }, { "id", sessionId }, { "model_provider", "openai" } } }
        });
        var turn = Json.Serialize(new Dictionary<string, object> {
            { "type", "turn_context" },
            { "payload", new Dictionary<string, object> { { "model", model } } }
        });
        return meta + "\n" + turn + "\n";
    }

    private static Dictionary<string, object> OfficialQuotaPayload(double weekUsed, long weekReset, double? shortUsed = null, long shortReset = 0)
    {
        var windows = new List<object> {
            new Dictionary<string, object> { { "label", "Weekly" }, { "usedPercent", weekUsed }, { "resetAt", (double)weekReset } }
        };
        if (shortUsed.HasValue)
            windows.Add(new Dictionary<string, object> { { "label", "5h" }, { "usedPercent", shortUsed.Value }, { "resetAt", (double)shortReset } });
        return new Dictionary<string, object> { { "planName", "pro" }, { "windows", windows } };
    }

    public static int Main(string[] args)
    {
        try { return Run(args); }
        catch (Exception ex) { Console.Error.WriteLine(ex.ToString()); return 1; }
    }

    private static int Run(string[] args)
    {
        var stage = args[0];
        var workerExe = args[1];
        var relayUrl = args[2];
        var adminSecret = args[3];

        var helperType = typeof(CodexNativeQuotaPatch);
        var localUsageType = helperType.GetNestedType("LocalUsage", BindingFlags.NonPublic | BindingFlags.Public);
        var billingType = localUsageType.GetNestedType("Billing", BindingFlags.Public | BindingFlags.NonPublic);
        var sampleType = localUsageType.GetNestedType("WeeklyLogSample", BindingFlags.Public | BindingFlags.NonPublic);
        var recentUsageType = helperType.GetNestedType("RecentUsage", BindingFlags.NonPublic | BindingFlags.Public);
        var usageSyncType = helperType.GetNestedType("UsageSync", BindingFlags.NonPublic | BindingFlags.Public);
        var peerViewType = usageSyncType.GetNestedType("PeerView", BindingFlags.Public | BindingFlags.NonPublic);

        Func<string, string> accountFingerprint = id => (string)helperType.GetMethod("AccountFingerprint", StaticAny).Invoke(null, new object[] { id });
        Action<object, long, double, double, double, double, bool, bool, bool> addPoint = (bill, ticks, used, reset, shortReset, bal, official, peerOnly, noCredits) => {
            var s = Activator.CreateInstance(sampleType);
            sampleType.GetField("UtcTicks").SetValue(s, ticks);
            sampleType.GetField("Used").SetValue(s, used);
            sampleType.GetField("Reset").SetValue(s, reset);
            sampleType.GetField("ShortReset").SetValue(s, shortReset);
            sampleType.GetField("Balance").SetValue(s, bal);
            sampleType.GetField("Official").SetValue(s, official);
            sampleType.GetField("PeerOnly").SetValue(s, peerOnly);
            sampleType.GetField("NoCredits").SetValue(s, noCredits);
            var list = billingType.GetField("Points").GetValue(bill);
            list.GetType().GetMethod("Add").Invoke(list, new[] { s });
        };
        Func<object, long, long, int> phaseOf = (bill, a, b) => (int)billingType.GetMethod("Phase").Invoke(bill, new object[] { a, b });
        Func<object, long[][]> confirmedOf = bill => (long[][])billingType.GetMethod("ConfirmedRanges").Invoke(bill, new object[] { 0L, long.MaxValue });
        Func<object, Map> summaryOf = bill => (Map)billingType.GetField("Summary").GetValue(bill);
        Action<object, DateTimeOffset, DateTimeOffset> resolveOf = (bill, a, b) => billingType.GetMethod("Resolve").Invoke(bill, new object[] { a, b });
        Action<object, DateTimeOffset, double, double, double> observeOf = (bill, at, u, r, sr) => billingType.GetMethod("Observe").Invoke(bill, new object[] { at, u, r, sr });
        Action<object, DateTimeOffset, double, double> observePeerOf = (bill, at, u, r) => billingType.GetMethod("ObservePeer").Invoke(bill, new object[] { at, u, r });
        Action<object, long, long, bool> observePaidOf = (bill, s, e, veto) => billingType.GetMethod("ObservePaid").Invoke(bill, new object[] { s, e, veto });
        Action<object, DateTimeOffset, bool> observeLimitOf = (bill, at, reached) => billingType.GetMethod("ObserveLimit").Invoke(bill, new object[] { at, reached });

        // =========================================================================
        // 1. Real-world observed scenario: 18:45:46 confirmed credits, 18:45:56 balance-less official cap.
        // =========================================================================
        var t0 = new DateTimeOffset(2026, 12, 24, 18, 36, 0, TimeSpan.FromHours(8));
        var t1 = new DateTimeOffset(2026, 12, 24, 18, 42, 0, TimeSpan.FromHours(8));
        var t2 = new DateTimeOffset(2026, 12, 24, 18, 44, 0, TimeSpan.FromHours(8));
        var t3 = new DateTimeOffset(2026, 12, 24, 18, 45, 46, TimeSpan.FromHours(8));
        var t4 = new DateTimeOffset(2026, 12, 24, 18, 45, 56, TimeSpan.FromHours(8));
        var t5 = new DateTimeOffset(2026, 12, 24, 18, 46, 0, TimeSpan.FromHours(8));
        var t6 = new DateTimeOffset(2026, 12, 24, 18, 46, 10, TimeSpan.FromHours(8));
        long weekReset = t0.AddDays(3).ToUnixTimeSeconds();
        long shortReset = t0.AddHours(3).ToUnixTimeSeconds();

        var realDir = Path.Combine(stage, "real-scenario");
        var realSessions = Path.Combine(realDir, "sessions");
        Directory.CreateDirectory(realSessions);
        var acctKey = accountFingerprint("acct-real");
        var logFile = Path.Combine(realSessions, "s1.jsonl");
        File.WriteAllText(logFile,
            SessionHeader("acct-real", "s1") +
            TokenEventLine(t1, 1000000, 1000000, 100, weekReset, 100, shortReset, 500.0) + "\n" +
            TokenEventLine(t2, 3000000, 2000000, 100, weekReset, 100, shortReset, 480.0) + "\n" +
            TokenEventLine(t3, 6491238, 3491238, 100, weekReset, 100, shortReset, 450.0) + "\n" +
            TokenEventLine(t4.AddSeconds(-2), 8015951, 1524713, 100, weekReset, 100, shortReset, null) + "\n", Utf8);

        // Query over [t1+1s? No, exact 10m window where t1 is opening before credits; let's place baseline at t1 before window or include exact 7,015,951]:
        // Tokens in (t1, t5]: t2=2,000,000 + t3=3,491,238 = 5,491,238 (credits), t4-2s=1,524,713 (pending), total = 7,015,951!
        var bill1 = Activator.CreateInstance(billingType);
        observeOf(bill1, t4, 100, weekReset, shortReset); // 18:45:56 official cap with NO balance!
        var readMethod = localUsageType.GetMethods(StaticAny).Single(m => m.Name == "Read" && m.GetParameters().Length == 16);
        var useLedgerProp = localUsageType.GetProperty("UseLedger", StaticAny);
        useLedgerProp.SetValue(null, false);
        var res1 = (Map)readMethod.Invoke(null, new object[] {
            realDir, "2026-12-24", "2026-12-24", t5, t1.ToString("o", CultureInfo.InvariantCulture), t5.ToString("o", CultureInfo.InvariantCulture),
            null, null, false, "Asia/Shanghai", false, acctKey, bill1, null, null, null
        });
        var iv1 = (Map)res1["interval"];
        var sum1 = (Map)iv1["billing"];
        Assert((string)sum1["state"] == "credits", "18:45:56 balance-less official cap after 18:45:46 confirmed credits must keep badge=credits, got=" + sum1["state"]);
        Assert(phaseOf(bill1, t3.UtcTicks, t3.UtcTicks) == 1, "18:45:46 remains confirmed credits phase=1");
        Assert(phaseOf(bill1, t4.AddSeconds(-2).UtcTicks, t4.AddSeconds(-2).UtcTicks) == 2, "18:45:54 pending event must NOT be extended to phase=1");
        Assert(phaseOf(bill1, t4.UtcTicks, t4.UtcTicks) == 2, "18:45:56 official sample must NOT be extended to phase=1");
        var ranges1 = confirmedOf(bill1);
        Assert(ranges1.Length == 1 && ranges1[0][0] == t2.ToUnixTimeSeconds() && ranges1[0][1] == t3.ToUnixTimeSeconds(),
            "PaidRanges must remain [18:44:00, 18:45:46], never extended to 18:45:56");
        Assert(SumModels(sum1["included"]) == 0 && SumModels(sum1["credits"]) == 5491238 && SumModels(sum1["unknown"]) == 1524713,
            "Split tokens must equal included=0, credits=5491238, unknown=1524713");
        Assert(SumModels(((Map)iv1["local"])["models"]) == 7015951, "Total local tokens must equal 7015951");
        Assert(Math.Abs(Convert.ToDouble(sum1["balanceDrop"]) - 50.0) < 1e-6, "balanceDrop reflects selected endpoints [t1..t3]=50 (500->450)");

        // Now later balance drop arrives at 18:46:10 confirming the remaining batch:
        File.AppendAllText(logFile, TokenEventLine(t6, 8015951, 0, 100, weekReset, 100, shortReset, 430.0) + "\n", Utf8);
        var bill2 = Activator.CreateInstance(billingType);
        observeOf(bill2, t4, 100, weekReset, shortReset);
        var res2 = (Map)readMethod.Invoke(null, new object[] {
            realDir, "2026-12-24", "2026-12-24", t6, t1.ToString("o", CultureInfo.InvariantCulture), t6.ToString("o", CultureInfo.InvariantCulture),
            null, null, false, "Asia/Shanghai", false, acctKey, bill2, null, null, null
        });
        var sum2 = (Map)((Map)res2["interval"])["billing"];
        Assert((string)sum2["state"] == "credits", "After balance confirmation badge remains credits");
        Assert(SumModels(sum2["credits"]) == 7015951 && SumModels(sum2["unknown"]) == 0,
            "After 18:46:10 balance arrives, entire 7,015,951 batch moves to credits with 0 pending");
        var ranges2 = confirmedOf(bill2);
        Assert(ranges2.Length == 1 && ranges2[0][1] == t6.ToUnixTimeSeconds(), "Confirmed range extends only after real balance drop");

        // =========================================================================
        // 2. MaxGap=10m boundary, no renewal by balance-less official / flat / peer weekly readings,
        //    top-up != plan recovery, sustained lows, peer paidRanges carry-over.
        // =========================================================================
        Func<int, DateTimeOffset> min = m => t0.AddMinutes(m);
        // 2a. Balance-less official samples at +4m, +8m, +10m MUST NOT renew MaxGap past paidEnd+10m!
        foreach (bool pastGap in new[] { false, true })
        {
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(0).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b, min(1).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            addPoint(b, min(2).UtcTicks, 100, weekReset, 0, 90, false, false, false); // paidEnd = min(2)
            observeOf(b, min(6), 100, weekReset, 0);
            observeOf(b, min(10), 100, weekReset, 0);
            observeOf(b, min(12), 100, weekReset, 0);
            var endAt = pastGap ? min(12).AddSeconds(1) : min(12);
            resolveOf(b, min(0), endAt);
            Assert((string)summaryOf(b)["state"] == (pastGap ? "capped" : "credits"),
                "Official balance-less samples cannot renew MaxGap past paidEnd+10m (pastGap=" + pastGap + ", got=" + summaryOf(b)["state"] + ")");
            Assert(phaseOf(b, min(6).UtcTicks, min(6).UtcTicks) == 2 && confirmedOf(b).Single()[1] == min(2).ToUnixTimeSeconds(),
                "Official sample never extends Phase or PaidRanges");
        }

        // 2b. Flat balance samples within 10m keep credits badge (without extending Phase), past 10m revert to capped.
        foreach (bool pastGap in new[] { false, true })
        {
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(0).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b, min(1).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            addPoint(b, min(2).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            addPoint(b, min(7).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            addPoint(b, min(12).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            resolveOf(b, min(0), pastGap ? min(12).AddSeconds(1) : min(12));
            Assert((string)summaryOf(b)["state"] == (pastGap ? "capped" : "credits"),
                "Flat tail keeps credits within 10m and expires past 10m (pastGap=" + pastGap + ")");
            Assert(phaseOf(b, min(7).UtcTicks, min(7).UtcTicks) == 2, "Flat tail stays unresolved phase=2");
        }

        // 2c. Non-conflicting peer ordinary weekly reading during 5h cap neither revokes nor renews.
        foreach (bool pastGap in new[] { false, true })
        {
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(0).UtcTicks, 60, weekReset, shortReset, 100, false, false, false);
            addPoint(b, min(1).UtcTicks, 60, weekReset, shortReset, 95, false, false, false);
            addPoint(b, min(2).UtcTicks, 60, weekReset, shortReset, 90, false, false, false);
            observePeerOf(b, min(6), 60, weekReset);
            observePeerOf(b, min(11), 60, weekReset);
            resolveOf(b, min(0), pastGap ? min(12).AddSeconds(1) : min(12));
            Assert((string)summaryOf(b)["state"] == (pastGap ? "unknown" : "credits"),
                "Peer weekly-only readings neither revoke nor renew 5h credits (pastGap=" + pastGap + ", got=" + summaryOf(b)["state"] + ")");
        }

        // 2d. Peer weekly=100% reading cannot renew paidEnd past MaxGap.
        {
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(0).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b, min(1).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            addPoint(b, min(2).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            observePeerOf(b, min(8), 100, weekReset);
            resolveOf(b, min(0), min(13));
            Assert((string)summaryOf(b)["state"] == "capped", "Peer weekly=100% reading must not renew credits past paidEnd+10m");
        }

        // 2e. Peer confirmed paidRange (non-veto) + local balance-less official cap within 10m -> credits; veto-only -> capped!
        foreach (bool vetoOnly in new[] { false, true })
        {
            var b = Activator.CreateInstance(billingType);
            observePaidOf(b, min(2).ToUnixTimeSeconds(), min(4).ToUnixTimeSeconds(), vetoOnly);
            observeOf(b, min(6), 100, weekReset, 0);
            resolveOf(b, min(0), min(8));
            Assert((string)summaryOf(b)["state"] == (vetoOnly ? "capped" : "credits"),
                "Non-veto peer paidRange carries to official cap within 10m, veto-only must stay capped (vetoOnly=" + vetoOnly + ")");
        }

        // 2f. Top-up is NOT plan recovery!
        {
            // Top-up with no prior paid span while capped -> capped (never included, never credits).
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(0).UtcTicks, 100, weekReset, 0, 50, false, false, false);
            addPoint(b, min(2).UtcTicks, 100, weekReset, 0, 250, false, false, false);
            resolveOf(b, min(0), min(3));
            Assert((string)summaryOf(b)["state"] == "capped", "Top-up without prior spend while capped stays capped, not included or credits");

            // Top-up after confirmed spend while still capped -> NOT included, phase on top-up stays 2, net gain balanceDrop=-110.
            var b2 = Activator.CreateInstance(billingType);
            addPoint(b2, min(0).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b2, min(1).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            addPoint(b2, min(2).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            addPoint(b2, min(3).UtcTicks, 100, weekReset, 0, 210, false, false, false);
            resolveOf(b2, min(0), min(4));
            Assert((string)summaryOf(b2)["state"] == "credits" && phaseOf(b2, min(3).UtcTicks, min(3).UtcTicks) == 2 &&
                Math.Abs(Convert.ToDouble(summaryOf(b2)["balanceDrop"]) - (-110.0)) < 1e-6,
                "Top-up while capped after recent confirmed credits is not plan recovery and keeps phase=2 on top-up");

            // Exhaustion (0) then top-up -> MUST invalidate prior credits -> capped!
            var b3 = Activator.CreateInstance(billingType);
            addPoint(b3, min(0).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b3, min(1).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            addPoint(b3, min(2).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            addPoint(b3, min(3).UtcTicks, 100, weekReset, 0, 0, false, false, false);
            addPoint(b3, min(4).UtcTicks, 100, weekReset, 0, 200, false, false, false);
            resolveOf(b3, min(0), min(5));
            Assert((string)summaryOf(b3)["state"] == "capped", "Balance exhaustion before top-up must invalidate prior credits");
        }

        // =========================================================================
        // 3. Negative cases & ALL invalidation rules.
        // =========================================================================
        // 3a. Single decline + official cap -> capped (never credits).
        {
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(0).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b, min(1).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            observeOf(b, min(2), 100, weekReset, 0);
            resolveOf(b, min(0), min(3));
            Assert((string)summaryOf(b)["state"] == "capped" && confirmedOf(b).Length == 0, "Single decline never produces credits");
        }
        // 3b. Revoked hold (full rebound inside or after selection) + official cap -> capped.
        {
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(0).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b, min(1).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            addPoint(b, min(2).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            observeOf(b, min(3), 100, weekReset, 0);
            addPoint(b, min(5).UtcTicks, 100, weekReset, 0, 100, false, false, false); // future exact rebound
            resolveOf(b, min(0), min(4));
            Assert((string)summaryOf(b)["state"] == "capped" && confirmedOf(b).Length == 0, "Future exact rebound revokes carried credits");
        }
        // 3c. Future paid span strictly after end must not pollute historical selection.
        {
            var b = Activator.CreateInstance(billingType);
            addPoint(b, min(1).UtcTicks, 100, weekReset, 0, 100, false, false, false);
            addPoint(b, min(5).UtcTicks, 100, weekReset, 0, 95, false, false, false);
            addPoint(b, min(6).UtcTicks, 100, weekReset, 0, 90, false, false, false);
            resolveOf(b, min(0), min(3));
            Assert((string)summaryOf(b)["state"] == "capped", "Future paid span after end must not pollute earlier range");
        }
        // A reset in milliseconds instead of seconds must not take down the entire panel.
        {
            var b = Activator.CreateInstance(billingType);
            observeOf(b, min(1), 100, weekReset * 1000.0, 0);
            resolveOf(b, min(0), min(2));
            Assert((string)summaryOf(b)["state"] == "unknown", "Out-of-range deadline cannot support a current badge");
        }
        // 3d. All invalidations after confirmed paid span [1, 2], even when followed by a balance-less official cap at min(4):
        //     exhausted(0), noCredits, balanceConflict, limitConflict, planRecovery, 5hReset, weekReset, sameDeadlineWeekReset(5h still capped), clockRollback
        foreach (var reason in new[] { "zero", "noCredits", "balanceConflict", "limitConflict", "planRecovery", "5hReset", "weekReset", "sameDeadlineWeekReset", "clockChanged" })
        {
            var b = Activator.CreateInstance(billingType);
            bool is5h = reason == "5hReset" || reason == "sameDeadlineWeekReset";
            long sr = is5h ? shortReset : 0;
            double wu = is5h ? 80 : 100;
            addPoint(b, min(0).UtcTicks, wu, weekReset, sr, 100, false, false, false);
            addPoint(b, min(1).UtcTicks, wu, weekReset, sr, 95, false, false, false);
            addPoint(b, min(2).UtcTicks, wu, weekReset, sr, 90, false, false, false);
            if (reason == "zero") {
                addPoint(b, min(3).UtcTicks, 100, weekReset, 0, 0, false, false, false);
                observeOf(b, min(4), 100, weekReset, 0);
            } else if (reason == "noCredits") {
                addPoint(b, min(3).UtcTicks, 100, weekReset, 0, Double.NaN, false, false, true);
                observeOf(b, min(4), 100, weekReset, 0);
            } else if (reason == "balanceConflict") {
                addPoint(b, min(3).UtcTicks, 100, weekReset, 0, 88, false, false, false);
                addPoint(b, min(3).UtcTicks, 100, weekReset, 0, 85, false, false, false);
                observeOf(b, min(4), 100, weekReset, 0);
            } else if (reason == "limitConflict") {
                observeOf(b, min(3), 100, weekReset, 0);
                observeLimitOf(b, min(3), false);
                observeOf(b, min(4), 100, weekReset, 0);
            } else if (reason == "planRecovery") {
                observeOf(b, min(3), 50, weekReset, -shortReset);
                observeOf(b, min(4), 100, weekReset, 0);
            } else if (reason == "5hReset") {
                observeOf(b, min(4), 80, weekReset, shortReset + 18000);
            } else if (reason == "weekReset") {
                observeOf(b, min(4), 100, weekReset + 604800, 0);
            } else if (reason == "sameDeadlineWeekReset") {
                // Same deadline weekReset, weekly progress dropped 80 -> 0 while 5h cap STILL active!
                observeOf(b, min(3), 0, weekReset, shortReset);
                observeOf(b, min(4), 0, weekReset, shortReset);
            } else if (reason == "clockChanged") {
                billingType.GetProperty("ClockChanged").SetValue(b, true);
            }
            resolveOf(b, min(0), min(5));
            var st = (string)summaryOf(b)["state"];
            Assert(st != "credits", "Invalidation reason '" + reason + "' must revoke carried credits, got=" + st);
            Assert(reason == "clockChanged" ? st == "unknown" : st == "capped",
                "Invalidation reason '" + reason + "' expected " + (reason == "clockChanged" ? "unknown" : "capped") + ", got=" + st);
        }

        // 3e. Account isolation: Account B capped with no drops cannot see Account A's credits.
        {
            var acctB = accountFingerprint("acct-other");
            File.WriteAllText(Path.Combine(realSessions, "b1.jsonl"),
                SessionHeader("acct-other", "b1") +
                TokenEventLine(t2, 500000, 500000, 100, weekReset, 100, shortReset, null) + "\n", Utf8);
            var billB = Activator.CreateInstance(billingType);
            observeOf(billB, t4, 100, weekReset, shortReset);
            var resB = (Map)readMethod.Invoke(null, new object[] {
                realDir, "2026-12-24", "2026-12-24", t5, t1.ToString("o", CultureInfo.InvariantCulture), t5.ToString("o", CultureInfo.InvariantCulture),
                null, null, false, "Asia/Shanghai", false, acctB, billB, null, null, null
            });
            var sumB = (Map)((Map)resB["interval"])["billing"];
            Assert((string)sumB["state"] == "capped" && SumModels(sumB["credits"]) == 0 && SumModels(sumB["unknown"]) == 500000,
                "Account B must remain isolated from Account A's credits");
        }

        // =========================================================================
        // 4. Real --usage-worker + SQLite Ledger + Restart + RecentUsage + v3 Sync + CheckCachedInterval!
        // =========================================================================
        var checkMethod = helperType.GetMethod("CheckCachedInterval", StaticAny);
        Assert(checkMethod != null, "PageSessions.CheckCachedInterval helper must exist for lightweight 60s evidence refresh");
        var localRevMethod = helperType.GetMethod("LocalEvidenceRevision", StaticAny);
        Assert(localRevMethod != null, "PageSessions.LocalEvidenceRevision helper must exist");

        // Setup isolated worker + host root.
        var hostBase = AppDomain.CurrentDomain.BaseDirectory;
        var workerRoot = Path.Combine(stage, "worker-home");
        var workerSessions = Path.Combine(workerRoot, "sessions");
        Directory.CreateDirectory(workerSessions);
        var wIdentity = "worker-acct";
        var wKey = accountFingerprint(wIdentity);
        File.WriteAllText(Path.Combine(workerRoot, "auth.json"), "{\"tokens\":{\"account_id\":\"" + wIdentity + "\",\"access_token\":\"fixture\"}}", Utf8);

        // Copy real shipped exe into hostBase so the worker writes the EXACT machine-usage.*.v1.sqlite in hostBase!
        var workerCopy = Path.Combine(hostBase, "worker-under-test.exe");
        File.Copy(workerExe, workerCopy, true);

        var wStart = new DateTimeOffset(2026, 12, 24, 10, 36, 0, TimeSpan.Zero);
        var w1 = wStart.AddMinutes(6);            // 10:42:00
        var w2 = wStart.AddMinutes(8);            // 10:44:00
        var w3 = wStart.AddMinutes(9).AddSeconds(46); // 10:45:46
        var w4 = wStart.AddMinutes(9).AddSeconds(56); // 10:45:56
        var w5 = wStart.AddMinutes(10);           // 10:46:00
        var w6 = wStart.AddMinutes(10).AddSeconds(10); // 10:46:10
        long wWeekReset = wStart.AddDays(3).ToUnixTimeSeconds();
        long wShortReset = wStart.AddHours(3).ToUnixTimeSeconds();

        var wLog = Path.Combine(workerSessions, "w1.jsonl");
        File.WriteAllText(wLog,
            SessionHeader(wIdentity, "w1") +
            TokenEventLine(w1, 1000000, 1000000, 100, wWeekReset, 100, wShortReset, 500.0) + "\n" +
            TokenEventLine(w2, 3000000, 2000000, 100, wWeekReset, 100, wShortReset, 480.0) + "\n" +
            TokenEventLine(w3, 6491238, 3491238, 100, wWeekReset, 100, wShortReset, 450.0) + "\n" +
            TokenEventLine(w4.AddSeconds(-2), 8015951, 1524713, 100, wWeekReset, 100, wShortReset, null) + "\n", Utf8);

        // Record opening official observation at wStart (establishes account login continuity for MachineLedger)
        // and the 10:45:56 balance-less official capped sample in RecentUsage:
        var recordMethod = recentUsageType.GetMethod("Record", StaticAny);
        Assert((string)recordMethod.Invoke(null, new object[] {
            hostBase, wKey, "scope-w", OfficialQuotaPayload(100, wWeekReset, 100, wShortReset), wStart, false, (bool?)true
        }) == "saved", "RecentUsage.Record saved opening official sample");
        var recStatus = (string)recordMethod.Invoke(null, new object[] {
            hostBase, wKey, "scope-w", OfficialQuotaPayload(100, wWeekReset, 100, wShortReset), w4, false, (bool?)true
        });
        Assert(recStatus == "saved", "RecentUsage.Record saved official sample");

        // Run REAL --usage-worker scan #1 -> commits SQLite ledger rev=1!
        var scan1 = InvokeWorkerExe(workerCopy, workerRoot, new Map { { "kind", "scan" }, { "key", wKey } });
        Assert((bool)scan1["complete"] && (bool)scan1["ledger"], "Real worker scan #1 completed with ledger=true");

        // Read in Host with UseLedger=true + LoadBilling:
        useLedgerProp.SetValue(null, true);
        var loadBillingMethod = usageSyncType.GetMethod("LoadBilling", StaticAny);
        var closeLedgerMethod = localUsageType.GetMethod("CloseLedgerQuery", StaticAny);
        var refRevMethod = helperType.GetMethod("ReferenceRevision", StaticAny);

        Func<DateTimeOffset, DateTimeOffset, Map, Map> buildSaved = (fromAt, toAt, intervalOut) => {
            var peers = Activator.CreateInstance(peerViewType, new object[] { hostBase, wKey });
            var histFrom = fromAt.AddDays(-1);
            var histToLimit = toAt.AddDays(1);
            var localRev = (string)localRevMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, histFrom, histToLimit, toAt });
            var billing = Activator.CreateInstance(billingType);
            billingType.GetField("LoadHistory").SetValue(billing, (Action<DateTimeOffset, DateTimeOffset>)((a, b) => {
                loadBillingMethod.Invoke(null, new object[] { hostBase, wKey, peers, billing, a, b, toAt });
            }));
            var read = (Map)readMethod.Invoke(null, new object[] {
                workerRoot, fromAt.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), toAt.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                toAt, fromAt.ToString("o", CultureInfo.InvariantCulture), toAt.ToString("o", CultureInfo.InvariantCulture),
                null, null, false, "UTC", false, wKey, billing, null, null, null
            });
            var iv = (Map)read["interval"];
            foreach (var kv in iv) intervalOut[kv.Key] = kv.Value;
            var local = (Map)iv["local"];
            return new Map {
                { "start", fromAt.ToString("o", CultureInfo.InvariantCulture) },
                { "end", toAt.ToString("o", CultureInfo.InvariantCulture) },
                { "timeline", billing },
                { "revision", peerViewType.GetField("Revision").GetValue(peers) },
                { "refRevision", refRevMethod.Invoke(null, null) },
                { "localRevision", localRev },
                { "histFrom", histFrom },
                { "histToLimit", histToLimit },
                { "local", new Map { { "models", local["models"] }, { "eventCount", local["eventCount"] }, { "partial", local["partial"] } } }
            };
        };

        var ivWorker1 = new Map();
        var saved1 = buildSaved(w1, w5, ivWorker1);
        var bWorker1 = (Map)ivWorker1["billing"];
        Assert((string)bWorker1["state"] == "credits" && SumModels(bWorker1["credits"]) == 5491238 && SumModels(bWorker1["unknown"]) == 1524713,
            "Real worker SQLite ledger + RecentUsage yields state=credits, credits=5491238, unknown=1524713; got state=" + bWorker1["state"] +
            " inc=" + SumModels(bWorker1["included"]) + " cr=" + SumModels(bWorker1["credits"]) + " unk=" + SumModels(bWorker1["unknown"]) +
            " local=" + SumModels(((Map)ivWorker1["local"])["models"]) + " bal=" + bWorker1["balanceDrop"]);

        // Simulate Helper restart (close ledger query & re-read from disk):
        closeLedgerMethod.Invoke(null, null);
        var ivRestart = new Map();
        var savedRestart = buildSaved(w1, w5, ivRestart);
        var bRestart = (Map)ivRestart["billing"];
        Assert((string)bRestart["state"] == "credits" && SumModels(bRestart["credits"]) == 5491238 && SumModels(bRestart["unknown"]) == 1524713 &&
            Math.Abs(Convert.ToDouble(bRestart["balanceDrop"]) - 50.0) < 1e-6,
            "Restart preserves ledger + RecentUsage credits state, split and balanceDrop");

        // CheckCachedInterval at SAME revision (both membersOpen=false and membersOpen=true) -> MUST NOT refresh!
        Func<bool> activeTrue = () => true;
        var chkSameClosed = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, saved1, false, activeTrue });
        Assert(!chkSameClosed.ContainsKey("refreshInterval") && Object.Equals(chkSameClosed["unchanged"], true),
            "Same revision with members collapsed must return unchanged=true without refreshInterval");
        var chkSameOpen = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, saved1, true, activeTrue });
        Assert(!chkSameOpen.ContainsKey("refreshInterval") && chkSameOpen.ContainsKey("interval"),
            "Same revision with members open must return interval without refreshInterval");

        // Multi-window check: Window B holds an older custom range [wStart-3d, wStart-2d] -> histToLimit is in the past.
        var oldFrom = wStart.AddDays(-3);
        var oldTo = wStart.AddDays(-2);
        var ivOld = new Map();
        var savedOld = buildSaved(oldFrom, oldTo, ivOld);

        // Confirming balance-less official observation at w6+1s arrives first; ledger has not yet seen w6 balance.
        Assert((string)recordMethod.Invoke(null, new object[] {
            hostBase, wKey, "scope-w", OfficialQuotaPayload(100, wWeekReset, 100, wShortReset), w6.AddSeconds(1), false, (bool?)true
        }) == "saved", "RecentUsage.Record saved w6+1s confirming official sample");
        var ivBeforeLedger = new Map();
        var savedBeforeLedger = buildSaved(w1, w6, ivBeforeLedger);
        var bBeforeLedger = (Map)ivBeforeLedger["billing"];
        Assert((string)bBeforeLedger["state"] == "credits" && SumModels(bBeforeLedger["credits"]) == 5491238 && SumModels(bBeforeLedger["unknown"]) == 1524713,
            "Before w6 balance arrives in ledger, 10:46:10 still carries credits and keeps 1,524,713 pending");

        // Append new local balance evidence at 10:46:10 + run REAL --usage-worker scan #2 (RecentUsage unchanged from savedBeforeLedger)!
        File.AppendAllText(wLog, TokenEventLine(w6, 8015951, 0, 100, wWeekReset, 100, wShortReset, 430.0) + "\n", Utf8);
        var scan2 = InvokeWorkerExe(workerCopy, workerRoot, new Map { { "kind", "scan" }, { "key", wKey } });
        Assert((bool)scan2["complete"], "Real worker scan #2 completed");

        // Even with members COLLAPSED (membersOpen=false), NO sync enabled, and unchanged RecentUsage, CheckCachedInterval detects new SQLite ledger rev!
        var chkLedger = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, savedBeforeLedger, false, activeTrue });
        Assert(Object.Equals(chkLedger["refreshInterval"], true),
            "New SQLite ledger balance evidence must trigger refreshInterval=true even with members collapsed");

        // Recompute at w6 confirms entire 7,015,951 batch is now Credits, 0 pending, balanceDrop=70:
        var ivWorker2 = new Map();
        var saved2 = buildSaved(w1, w6, ivWorker2);
        var bWorker2 = (Map)ivWorker2["billing"];
        Assert((string)bWorker2["state"] == "credits" && SumModels(bWorker2["credits"]) == 7015951 && SumModels(bWorker2["unknown"]) == 0 &&
            Math.Abs(Convert.ToDouble(bWorker2["balanceDrop"]) - 70.0) < 1e-6,
            "After ledger refresh all 7,015,951 tokens are confirmed Credits; got state=" + bWorker2["state"] +
            " cr=" + SumModels(bWorker2["credits"]) + " unk=" + SumModels(bWorker2["unknown"]) + " bal=" + bWorker2["balanceDrop"]);

        // Repeat CheckCachedInterval at new revision -> stable again!
        var chkStable2 = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, saved2, false, activeTrue });
        Assert(!chkStable2.ContainsKey("refreshInterval") && Object.Equals(chkStable2["unchanged"], true),
            "Repeated check after refresh stays stable at new ledger revision");

        // Record a new official reset in RecentUsage (same-deadline weekly progress reset 100 -> 0, 5h recovered!):
        var wResetAt = w6.AddSeconds(30);
        var recReset = (string)recordMethod.Invoke(null, new object[] {
            hostBase, wKey, "scope-w", OfficialQuotaPayload(0, wWeekReset, 0, wShortReset), wResetAt, false, (bool?)false
        });
        Assert(recReset == "saved", "RecentUsage.Record saved same-deadline reset");

        // CheckCachedInterval detects RecentUsage change on live window (saved2), WITHOUT affecting old historical window (savedOld after its ledger rev)!
        var ivOld2 = new Map();
        var savedOldAfterLedger = buildSaved(oldFrom, oldTo, ivOld2);
        // Record one more official sample at wResetAt+5s:
        recordMethod.Invoke(null, new object[] {
            hostBase, wKey, "scope-w", OfficialQuotaPayload(1, wWeekReset, 1, wShortReset), wResetAt.AddSeconds(5), false, (bool?)false
        });
        var chkLiveReset = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, saved2, false, activeTrue });
        Assert(Object.Equals(chkLiveReset["refreshInterval"], true), "RecentUsage official reset must trigger refreshInterval=true on live window");
        var chkOldIgnored = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, savedOldAfterLedger, false, activeTrue });
        Assert(!chkOldIgnored.ContainsKey("refreshInterval") && Object.Equals(chkOldIgnored["unchanged"], true),
            "Old historical custom window (>24h ago) ignores unrelated new RecentUsage sample on today");

        // Recompute live window after reset -> state becomes included!
        var ivAfterReset = new Map();
        var saved3 = buildSaved(w1, wResetAt.AddSeconds(10), ivAfterReset);
        Assert((string)((Map)ivAfterReset["billing"])["state"] == "included", "After same-deadline official reset, state transitions to included");

        // Account switch / inactive cancellation returns null cleanly:
        var chkInactive = checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, saved3, false, (Func<bool>)(() => false) });
        Assert(chkInactive == null, "Inactive login returns null from CheckCachedInterval");

        // Auto period state expiry (MaxGap / deadline passed with no new files) triggers refreshInterval=true;
        // custom period (stateExpiresTicks=0) stays fixed and does NOT trigger.
        var savedAutoExpired = new Map(saved3);
        savedAutoExpired["stateExpiresTicks"] = DateTimeOffset.UtcNow.AddSeconds(-1).UtcTicks;
        var chkExpiredAuto = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, savedAutoExpired, false, activeTrue });
        Assert(Object.Equals(chkExpiredAuto["refreshInterval"], true),
            "Auto period whose Credits/cap expiry passed must trigger refreshInterval=true even without new files");
        var savedCustomNoExpire = new Map(saved3);
        savedCustomNoExpire["stateExpiresTicks"] = 0L;
        var chkCustomFixed = (Map)checkMethod.Invoke(null, new object[] { hostBase, workerRoot, wKey, savedCustomNoExpire, false, activeTrue });
        Assert(!chkCustomFixed.ContainsKey("refreshInterval") && Object.Equals(chkCustomFixed["unchanged"], true),
            "Fixed custom period (stateExpiresTicks=0) must NOT expire by wall clock");

        // =========================================================================
        // 5. Real v3 sync via loopback relay: presence-only 304 vs paidRanges correction & revocation!
        // =========================================================================
        var syncKey = accountFingerprint("sync-acct");
        var hostSyncRoot = Path.Combine(stage, "sync-host");
        var peerSyncRoot = Path.Combine(stage, "sync-peer");
        var hostLogs = Path.Combine(stage, "sync-host-logs");
        var peerLogs = Path.Combine(stage, "sync-peer-logs");
        Directory.CreateDirectory(Path.Combine(hostLogs, "sessions"));
        Directory.CreateDirectory(Path.Combine(peerLogs, "sessions"));
        Directory.CreateDirectory(hostSyncRoot);
        Directory.CreateDirectory(peerSyncRoot);
        useLedgerProp.SetValue(null, false);

        var handleAction = usageSyncType.GetMethod("Handle", StaticAny);
        var nowSync = DateTimeOffset.UtcNow;
        var sBase = nowSync.AddMinutes(-8);
        long sWeekReset = nowSync.AddDays(3).ToUnixTimeSeconds();
        // Host has capped official sample (no balance):
        recordMethod.Invoke(null, new object[] {
            hostSyncRoot, syncKey, "scope-sync", OfficialQuotaPayload(100, sWeekReset), sBase.AddMinutes(5), false, (bool?)true
        });
        // Peer has two balance drops at sBase+2m, sBase+3m -> confirmed paid range [sBase+2m, sBase+3m]:
        var peerFile = Path.Combine(peerLogs, "sessions", "p1.jsonl");
        File.WriteAllText(peerFile,
            SessionHeader("sync-acct", "p1") +
            TokenEventLine(sBase.AddMinutes(1), 100000, 100000, 100, sWeekReset, 0, 0, 200.0) + "\n" +
            TokenEventLine(sBase.AddMinutes(2), 200000, 100000, 100, sWeekReset, 0, 0, 190.0) + "\n" +
            TokenEventLine(sBase.AddMinutes(3), 300000, 100000, 100, sWeekReset, 0, 0, 180.0) + "\n", Utf8);

        // Create sync group on Host, invite Peer, join Peer:
        var created = (Map)handleAction.Invoke(null, new object[] {
            hostSyncRoot, hostLogs, syncKey, new Map { { "action", "create_group" }, { "relayUrl", relayUrl }, { "adminSecret", adminSecret }, { "nickname", "Host" } }, activeTrue
        });
        Assert(!created.ContainsKey("errorCode"), "Host created local sync group");
        var invited = (Map)handleAction.Invoke(null, new object[] {
            hostSyncRoot, hostLogs, syncKey, new Map { { "action", "create_invite" }, { "label", "Peer" } }, activeTrue
        });
        Assert(!invited.ContainsKey("errorCode") && invited.ContainsKey("inviteCode"), "Host invited Peer");
        var joined = (Map)handleAction.Invoke(null, new object[] {
            peerSyncRoot, peerLogs, syncKey, new Map { { "action", "join_invite" }, { "inviteCode", invited["inviteCode"] }, { "nickname", "Peer" } }, activeTrue
        });
        Assert(!joined.ContainsKey("errorCode"), "Peer joined local sync group");

        // Initial Host view BEFORE pulling Peer's paidRanges (actually Host hasn't pulled since Peer joined!):
        var peerView0 = Activator.CreateInstance(peerViewType, new object[] { hostSyncRoot, syncKey });
        var histFromS = sBase.AddDays(-1);
        var histToS = nowSync.AddDays(1);
        var localRevS = (string)localRevMethod.Invoke(null, new object[] { hostSyncRoot, hostLogs, syncKey, histFromS, histToS, nowSync });
        var billS0 = Activator.CreateInstance(billingType);
        loadBillingMethod.Invoke(null, new object[] { hostSyncRoot, syncKey, peerView0, billS0, sBase, nowSync, nowSync });
        resolveOf(billS0, sBase, nowSync);
        Assert((string)summaryOf(billS0)["state"] == "capped", "Before pulling peer v3 paidRanges, host state is capped");

        // Clear panel pull cooldown timestamps in host cache so immediate cacheOnly pulls from loopback relay:
        var cachePathMethod = usageSyncType.GetMethod("CachePath", StaticAny);
        var hostCachePath = (string)cachePathMethod.Invoke(null, new object[] { hostSyncRoot, AccountHash(syncKey) });
        Action clearCooldown = () => {
            var c = (Map)Json.DeserializeObject(File.ReadAllText(hostCachePath, Utf8));
            c.Remove("lastPanelAttemptAt");
            c.Remove("lastSyncAt");
            File.WriteAllText(hostCachePath, Json.Serialize(c), Utf8);
            var cachesField = usageSyncType.GetField("Caches", StaticAny);
            if (cachesField != null) ((System.Collections.IDictionary)cachesField.GetValue(null)).Remove(hostCachePath);
        };

        var savedSync0 = new Map {
            { "start", sBase.ToString("o", CultureInfo.InvariantCulture) },
            { "end", nowSync.ToString("o", CultureInfo.InvariantCulture) },
            { "timeline", billS0 },
            { "revision", peerViewType.GetField("Revision").GetValue(peerView0) },
            { "refRevision", refRevMethod.Invoke(null, null) },
            { "localRevision", localRevS },
            { "histFrom", histFromS },
            { "histToLimit", histToS },
            { "local", new Map { { "models", new object[0] }, { "eventCount", 0 }, { "partial", false } } }
        };

        // 5a. Host CheckCachedInterval (even with membersOpen=false!) pulls Peer's v3 paidRanges -> refreshInterval=true!
        clearCooldown();
        var chkSyncPull = (Map)checkMethod.Invoke(null, new object[] { hostSyncRoot, hostLogs, syncKey, savedSync0, false, activeTrue });
        Assert(Object.Equals(chkSyncPull["refreshInterval"], true),
            "v3 peer paidRanges arrival must trigger refreshInterval=true even when members are collapsed");

        // Recompute Host billing with updated PeerView -> now state == credits!
        var peerView1 = Activator.CreateInstance(peerViewType, new object[] { hostSyncRoot, syncKey });
        var billS1 = Activator.CreateInstance(billingType);
        loadBillingMethod.Invoke(null, new object[] { hostSyncRoot, syncKey, peerView1, billS1, sBase, nowSync, nowSync });
        resolveOf(billS1, sBase, nowSync);
        Assert((string)summaryOf(billS1)["state"] == "credits",
            "After pulling peer v3 paidRanges, host state becomes credits");

        var savedSync1 = new Map(savedSync0);
        savedSync1["timeline"] = billS1;
        savedSync1["revision"] = peerViewType.GetField("Revision").GetValue(peerView1);

        // 5b. Presence-only 304 heartbeat -> MUST NOT trigger refreshInterval=true (both collapsed & open)!
        clearCooldown();
        var chkHeartbeatClosed = (Map)checkMethod.Invoke(null, new object[] { hostSyncRoot, hostLogs, syncKey, savedSync1, false, activeTrue });
        Assert(!chkHeartbeatClosed.ContainsKey("refreshInterval") && Object.Equals(chkHeartbeatClosed["unchanged"], true),
            "Presence-only 304 heartbeat with members collapsed must NOT trigger full recompute");
        clearCooldown();
        var chkHeartbeatOpen = (Map)checkMethod.Invoke(null, new object[] { hostSyncRoot, hostLogs, syncKey, savedSync1, true, activeTrue });
        Assert(!chkHeartbeatOpen.ContainsKey("refreshInterval") && chkHeartbeatOpen.ContainsKey("interval"),
            "Presence-only 304 heartbeat with members open updates members without full recompute");

        // 5c. Peer experiences a full rebound -> revokes paidRanges (same buckets, paidRanges -> []) and syncs!
        File.AppendAllText(peerFile, TokenEventLine(sBase.AddMinutes(4), 300000, 0, 100, sWeekReset, 0, 0, 200.0) + "\n", Utf8);
        var peerResync = (Map)handleAction.Invoke(null, new object[] {
            peerSyncRoot, peerLogs, syncKey, new Map { { "action", "sync_now" } }, activeTrue
        });
        Assert(!peerResync.ContainsKey("errorCode"), "Peer uploaded revoked paidRanges");

        // Host CheckCachedInterval pulls Peer's v3 revocation -> refreshInterval=true!
        clearCooldown();
        var chkRevoke = (Map)checkMethod.Invoke(null, new object[] { hostSyncRoot, hostLogs, syncKey, savedSync1, false, activeTrue });
        Assert(Object.Equals(chkRevoke["refreshInterval"], true),
            "v3 peer paidRanges revocation must trigger refreshInterval=true");

        // Recompute Host billing -> state returns to capped!
        var peerView2 = Activator.CreateInstance(peerViewType, new object[] { hostSyncRoot, syncKey });
        var billS2 = Activator.CreateInstance(billingType);
        loadBillingMethod.Invoke(null, new object[] { hostSyncRoot, syncKey, peerView2, billS2, sBase, nowSync, nowSync });
        resolveOf(billS2, sBase, nowSync);
        Assert((string)summaryOf(billS2)["state"] == "capped" && confirmedOf(billS2).Length == 0,
            "After peer v3 revocation, host state returns to capped with 0 paidRanges");

        // =====================================================================
        // 6. Unified weekly cycle baseline in Billing.Resolve:
        //    - Real incident (+2s isolated peer drift while 100% capped + Credits active)
        //      must NOT break Credits or reset weekDeadline.
        //    - Unconfirmed +2s tail must NOT break prior confirmed Credits, and MUST NOT
        //      infer NEW payment from a balance drop on the unconfirmed tail.
        //    - Non-continuous conflict (e.g. cap contradiction on +2s) MUST break Credits
        //      and MUST NOT infer payment across the conflict.
        // =====================================================================
        var cstOffset = TimeSpan.FromHours(8);
        var incWeekReset = new DateTimeOffset(2026, 12, 27, 7, 30, 34, cstOffset).ToUniversalTime().ToUnixTimeSeconds();
        var incT0 = new DateTimeOffset(2026, 12, 24, 18, 57, 9, cstOffset).ToUniversalTime();
        var incT1 = new DateTimeOffset(2026, 12, 24, 18, 59, 14, cstOffset).ToUniversalTime();
        var incT2 = new DateTimeOffset(2026, 12, 24, 19, 1, 10, cstOffset).ToUniversalTime();
        var incT3Drift = new DateTimeOffset(2026, 12, 24, 19, 2, 37, cstOffset).ToUniversalTime();
        var incT4Recover = new DateTimeOffset(2026, 12, 24, 19, 2, 47, cstOffset).ToUniversalTime();
        var incT5 = new DateTimeOffset(2026, 12, 24, 19, 4, 28, cstOffset).ToUniversalTime();

        // 6a. Real incident with Peer C +2s drift in the middle of active Credits spending
        var billDrift = Activator.CreateInstance(billingType);
        observeOf(billDrift, incT0, 100, incWeekReset, 0);
        addPoint(billDrift, incT0.UtcTicks, 100, incWeekReset, 0, 100.0, false, false, false);
        addPoint(billDrift, incT1.UtcTicks, 100, incWeekReset, 0, 99.0, false, false, false);
        addPoint(billDrift, incT2.UtcTicks, 100, incWeekReset, 0, 98.0, false, false, false);
        // Peer C isolated +2s drift at 19:02:37, followed by Peer A recovery at 19:02:47 & local spend at 19:04:28
        observePeerOf(billDrift, incT3Drift, 100d, (double)(incWeekReset + 2));
        observePeerOf(billDrift, incT4Recover, 100d, (double)incWeekReset);
        addPoint(billDrift, incT5.UtcTicks, 100, incWeekReset, 0, 97.0, false, false, false);
        resolveOf(billDrift, incT0, incT5);
        var driftRanges = confirmedOf(billDrift);
        Assert((string)summaryOf(billDrift)["state"] == "credits" &&
            driftRanges.Length == 1 && driftRanges[0][0] == incT1.ToUnixTimeSeconds() &&
            driftRanges[0][1] == incT5.ToUnixTimeSeconds(),
            "Isolated +2s peer drift bracketed by confirmed cycle must not break Credits or split paid span");

        // 6b. Unconfirmed +2s tail after confirmed Credits must preserve Credits without extending paid across tail
        var billTailPreserve = Activator.CreateInstance(billingType);
        addPoint(billTailPreserve, incT0.UtcTicks, 100, incWeekReset, 0, 100.0, false, false, false);
        addPoint(billTailPreserve, incT1.UtcTicks, 100, incWeekReset, 0, 99.0, false, false, false);
        addPoint(billTailPreserve, incT2.UtcTicks, 100, incWeekReset, 0, 98.0, false, false, false);
        addPoint(billTailPreserve, incT3Drift.UtcTicks, 100, incWeekReset + 2, 0, 97.0, false, false, false);
        resolveOf(billTailPreserve, incT0, incT3Drift);
        var tailPreserveRanges = confirmedOf(billTailPreserve);
        Assert((string)summaryOf(billTailPreserve)["state"] == "credits" &&
            tailPreserveRanges.Length == 1 && tailPreserveRanges[0][1] == incT2.ToUnixTimeSeconds(),
            "Unconfirmed +2s tail must preserve prior confirmed Credits without extending paid span onto disputed tail");

        // 6c. Unconfirmed +2s tail as the 2nd debit must NOT infer new payment from the disputed tail
        var billTailNoInfer = Activator.CreateInstance(billingType);
        addPoint(billTailNoInfer, incT0.UtcTicks, 100, incWeekReset, 0, 100.0, false, false, false);
        addPoint(billTailNoInfer, incT1.UtcTicks, 100, incWeekReset, 0, 99.0, false, false, false);
        addPoint(billTailNoInfer, incT3Drift.UtcTicks, 100, incWeekReset + 2, 0, 98.0, false, false, false);
        resolveOf(billTailNoInfer, incT0, incT3Drift);
        Assert((string)summaryOf(billTailNoInfer)["state"] == "capped" && confirmedOf(billTailNoInfer).Length == 0,
            "Unconfirmed +2s tail must not establish a new paid span");

        // 6d. Real conflict (+2s drift contradicting cap state 100 -> 50) MUST break Credits and NOT infer payment across it
        var billConflict = Activator.CreateInstance(billingType);
        addPoint(billConflict, incT0.UtcTicks, 100, incWeekReset, 0, 100.0, false, false, false);
        addPoint(billConflict, incT1.UtcTicks, 100, incWeekReset, 0, 99.0, false, false, false);
        addPoint(billConflict, incT2.UtcTicks, 100, incWeekReset, 0, 98.0, false, false, false);
        addPoint(billConflict, incT3Drift.UtcTicks, 50, incWeekReset + 2, 0, 97.0, false, false, false);
        addPoint(billConflict, incT4Recover.UtcTicks, 100, incWeekReset, 0, 96.0, false, false, false);
        resolveOf(billConflict, incT0, incT4Recover);
        Assert((string)summaryOf(billConflict)["state"] == "capped",
            "Contradictory +2s conflict (100% -> 50%) must break Credits and not infer payment across dispute");

        Console.WriteLine("PASS billing_phase_refresh_regressions (" + checks + " checks)");
        return 0;
    }
}
'@

$relay = $null
try {
    $harnessPath = Join-Path $tmp 'BillingPhaseRefreshHarness.cs'
    $exePath = Join-Path $tmp 'BillingPhaseRefreshHarness.exe'
    [IO.File]::WriteAllText($harnessPath, $harnessCode, [Text.UTF8Encoding]::new($false))

    $helperModules = @(Get-ChildItem -LiteralPath (Join-Path $projectRoot 'native-patch/helper') -Filter '*.cs' -File | Sort-Object Name | ForEach-Object { $_.FullName })
    $framework = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319'
    $refs = 'System.dll', 'System.Core.dll', 'System.Management.dll', 'System.Net.Http.dll', 'System.Web.Extensions.dll', 'System.Security.dll', 'System.Runtime.Serialization.dll', 'System.Xml.dll' |
        ForEach-Object { '/reference:' + (Join-Path $framework $_) }
    $options = '/nologo', '/noconfig', '/codepage:65001', '/target:exe', '/main:BillingPhaseRefreshHarness', "/out:$exePath"
    & $CompilerPath $options $refs $helperModules $harnessPath
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        throw 'Failed to compile BillingPhaseRefreshHarness.exe'
    }

    if (-not $HelperExe) {
        $workerBuild = Join-Path $tmp 'CodexNativeQuotaPatch.candidate.exe'
        $workerOpts = '/nologo', '/noconfig', '/codepage:65001', '/target:winexe', '/optimize+', "/out:$workerBuild"
        & $CompilerPath $workerOpts $refs $helperModules
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $workerBuild -PathType Leaf)) {
            throw 'Failed to compile candidate helper executable for worker tests'
        }
        $HelperExe = $workerBuild
    }

    $secret = 'billing-phase-test-secret'
    $relayFixture = Join-Path $tmp 'relay.mjs'
    [IO.File]::WriteAllText($relayFixture, @'
import { pathToFileURL } from 'node:url';
const { startRelayServer } = await import(pathToFileURL('sync-relay/src/node-server.mjs'));
const server = await startRelayServer({ host: '127.0.0.1', port: 0, adminSecret: process.argv[2], dataFile: process.argv[3] });
console.log('Relay listening on 127.0.0.1 port ' + server.address().port);
'@, [Text.UTF8Encoding]::new($false))
    $psi = [Diagnostics.ProcessStartInfo]::new('node', ('"' + $relayFixture + '" ' + $secret + ' "' + (Join-Path $tmp 'relay-data.json') + '"'))
    $psi.WorkingDirectory = $projectRoot
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $relay = [Diagnostics.Process]::Start($psi)
    $ready = $relay.StandardOutput.ReadLineAsync()
    if (-not $ready.Wait(10000) -or $ready.Result -notmatch '^Relay listening on 127\.0\.0\.1 port (\d+)$') {
        throw 'Local loopback sync relay failed to start'
    }
    $relayUrl = "http://127.0.0.1:$($Matches[1])"

    & $exePath $tmp $HelperExe $relayUrl $secret
    if ($LASTEXITCODE -ne 0) { throw "BillingPhaseRefreshHarness failed with exit code $LASTEXITCODE" }
} finally {
    if ($relay) {
        try { if (-not $relay.HasExited) { $relay.Kill() } } catch {}
        $relay.Dispose()
    }
    if (Test-Path -LiteralPath $tmp) {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
