# Behavioral regressions for API-mode dormancy, multi-window teardown, stale callback
# suppression, CC Switch / config / auth.json auto-recovery, and preserved official/logged-out behavior.
# Uses only disposable temp directories and synthetic fixtures; never touches real user state.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')

$login = (Get-HelperModuleBody LoginSession).
    Replace('Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)', 'TestUserProfile')
$network = (Get-HelperModuleBody Network).
    Replace('FetchOfficialPayload(OfficialConfiguration', 'FetchOfficialPayloadReal(OfficialConfiguration').
    Replace('IWebProxy QuotaProxy()', 'IWebProxy QuotaProxyReal()').
    Replace('AppDomain.CurrentDomain.BaseDirectory, AccountFingerprint(official.AccountId)', 'TestWorkRoot, AccountFingerprint(official.AccountId)').
    Replace('AppDomain.CurrentDomain.BaseDirectory', 'TestWorkRoot')
$core = (Get-HelperModuleSection CodexNativeQuotaPatch.Core 'Background refresh','Startup logging').
    Replace('System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()', 'TestOnline').
    Replace('Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData)', 'TestWorkRoot').
    Replace('AppDomain.CurrentDomain.BaseDirectory', 'TestWorkRoot')
$coreFull = Get-HelperModuleBody CodexNativeQuotaPatch.Core
# Extract helper methods between Background refresh and Launcher mutex (preview/followup/cleanup/run-desktop).
$coreHelpersMatch = [regex]::Match($coreFull, '(?ms)^[ \t]*private static readonly object PreloadGate = new object\(\);\r?\n(?<body>.+?)^[ \t]*#region Launcher mutex\r?$')
if (-not $coreHelpersMatch.Success) { throw 'Could not extract Core async helper block' }
$coreHelpers = ('    private static readonly object PreloadGate = new object();' + [Environment]::NewLine + $coreHelpersMatch.Groups['body'].Value).
    Replace('AppDomain.CurrentDomain.BaseDirectory', 'TestWorkRoot')

$pageSessions = (Get-HelperModuleBody PageSessions).
    Replace('AppDomain.CurrentDomain.BaseDirectory', 'TestWorkRoot').
    Replace('System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()', 'TestOnline')

$production = $login + $network + $core + $coreHelpers + $pageSessions +
    (Get-HelperModuleSection JsonHelpers 'Value readers') +
    (Get-HelperModuleSection RecentUsage 'Reference plans','Account history')

$harness = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Xml;
using Map = System.Collections.Generic.Dictionary<string, object>;

public static class ApiModeRegressions
{
    private const string ProductVersion = "3.7.1";
    private const int IoDeadlineMilliseconds = 1500;
    private static string NativeScript = "/* synthetic native_patch.js */";
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer(); } }
    private static string TestUserProfile;
    private static string TestWorkRoot;
    private static bool TestOnline = true;
    private static int FetchCount;
    private static string FetchPlan = "pro";
    private static Action DuringFetch;
    private static int CalibrationCalls;
    private static int PreloadCalls;
    private static int InvalidatePreviewCalls;
    private static int SyncSchedulerStarts;
    private static int SyncSchedulerDisposes;
    private static int SyncHandleCalls;
    private static int LocalUsageReadCalls;
    private static int LocalUsageReleases;
    private static int WorkerScanCalls;
    private static int ModelDialRefreshCalls;
    private static int UpdateSettingsSaveCalls;
    private static bool AllowUpdateSettingsWrite;
    private static bool DebuggableCodexRunning;
    private static List<CdpTarget> SyntheticTargets = new List<CdpTarget>();
    private static HashSet<string> FailingEndpoints = new HashSet<string>(StringComparer.Ordinal);
    private static readonly object SocketLogGate = new object();
    private static readonly List<Tuple<string, string>> EvaluatedExpressions = new List<Tuple<string, string>>();
    private static readonly List<string> InstalledEndpoints = new List<string>();
    private static ManualResetEventSlim BlockCalibrationEnter;
    private static ManualResetEventSlim ReleaseCalibration;

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException("ASSERT FAILED: " + message);
    }

    private sealed class CdpTarget
    {
        public string Title = "", Type = "", Url = "", WebSocketDebuggerUrl;
    }

    private sealed class CdpSocket : IDisposable
    {
        private readonly string endpoint;
        public string Endpoint { get { return endpoint; } }
        public readonly LoginSession Login = CurrentLogin;
        public string Scope { get { return Login.Scope; } }
        public int Generation { get { return Login.Generation; } }
        public Action<string> OnEvent;
        public volatile Map MemberInterval;
        public volatile string LatestUsageRequest;
        public readonly Queue<ConsoleRequest> PendingEvents = new Queue<ConsoleRequest>();
        private readonly ManualResetEventSlim closedSignal = new ManualResetEventSlim();
        public bool Closed;

        public CdpSocket(string url) { endpoint = url; }
        public void Connect()
        {
            if (FailingEndpoints.Contains(endpoint)) throw new IOException("Synthetic window closed: " + endpoint);
        }
        public string ReceiveText()
        {
            closedSignal.Wait();
            throw new IOException("Synthetic socket closed");
        }
        public void Close() { Closed = true; closedSignal.Set(); }
        public void Dispose() { Close(); }
    }

    private static Map SendCommand(CdpSocket socket, string method, Map parameters)
    {
        if (method == "Runtime.evaluate")
        {
            var expr = parameters.ContainsKey("expression") ? parameters["expression"] as string : "";
            lock (SocketLogGate)
            {
                EvaluatedExpressions.Add(Tuple.Create(socket.Endpoint, expr ?? ""));
                if (expr == NativeScript) InstalledEndpoints.Add(socket.Endpoint);
            }
            if (expr != null && expr.Contains("this===this.top"))
                return new Map { { "result", new Map { { "value", "app://-/index.html" } } } };
            return new Map { { "result", new Map { { "value", null } } } };
        }
        return new Map();
    }

    private static Map Evaluate(CdpSocket socket, string expression)
    {
        return SendCommand(socket, "Runtime.evaluate", new Map { { "expression", expression }, { "returnByValue", true } });
    }

    private static CdpTarget TargetFromEvent(string message, string sourceUrl) { return null; }
    private static bool IsCodexPageUrl(string value) { return value != null && value.StartsWith("app://-/index.html", StringComparison.OrdinalIgnoreCase); }
    private static bool IsDebuggableCodexRunning() { return DebuggableCodexRunning; }
    private static Task WaitForCodexStartAsync() { return new TaskCompletionSource<bool>().Task; }
    private static Task<List<CdpTarget>> FindTargetsAsync()
    {
        return Task.FromResult(new List<CdpTarget>(SyntheticTargets));
    }

    private static IWebProxy QuotaProxy() { return null; }

    private static Map FetchOfficialPayload(OfficialConfiguration account)
    {
        Interlocked.Increment(ref FetchCount);
        if (DuringFetch != null) DuringFetch();
        return new Map
        {
            { "planName", FetchPlan },
            { "windows", new List<object> {
                new Map { { "label", "Weekly" }, { "usedPercent", 22d }, { "resetAt", 1900000000d } }
            } }
        };
    }

    private sealed class DisposableToken : IDisposable
    {
        private readonly Action onDispose;
        private int done;
        public DisposableToken(Action onDispose) { this.onDispose = onDispose; }
        public void Dispose() { if (Interlocked.Exchange(ref done, 1) == 0 && onDispose != null) onDispose(); }
    }

    private static class ModelDialReferences
    {
        public static volatile bool Paused = true;
        public static long Revision = 1;
        public static bool HasPlans = true;
        public static void Wake() { }
        public static Map Snapshot(string planName, string tier)
        {
            var selected = planName == "plus" ? "plus" : planName == "pro" && !String.IsNullOrEmpty(tier) ? "pro" + tier : null;
            return new Map { { "selectedPlan", selected }, { "status", selected == null ? "needs_plan" : "ok" } };
        }
        public static Map RefreshNow(string root) { Interlocked.Increment(ref ModelDialRefreshCalls); return new Map { { "plans", new Map() } }; }
        public static Map RefreshIfDue(string root) { Interlocked.Increment(ref ModelDialRefreshCalls); return new Map { { "plans", new Map() } }; }
    }

    private static class ReleaseUpdates
    {
        public static bool ValidVersion(string version) { return !String.IsNullOrEmpty(version); }
        public static Map Fetch() { return new Map(); }
        public static Map ReadSettings(string root)
        {
            return new Map { { "version", 1 }, { "route", "auto" }, { "proxy", "gh-proxy.com" }, { "customProxy", null }, { "revision", 1L } };
        }
        public static Map ReadDiagnosisSnapshot(string root) { return null; }
        public static Map SaveSettings(string root, Map query)
        {
            Interlocked.Increment(ref UpdateSettingsSaveCalls);
            if (!AllowUpdateSettingsWrite)
                throw new InvalidOperationException("Unexpected update settings write in API mode regression");
            return new Map { { "version", 1 }, { "route", StringValue(query, "route") ?? "direct" }, { "proxy", "gh-proxy.com" }, { "customProxy", null }, { "revision", 2L } };
        }
    }

    private static class SelfUpdates
    {
        public static Action<Map> OnStatusChanged { get; set; }
        public static Map ReadStatus(string root) { return null; }
        public static void Run(string root, string version, Action<Map> emit, Func<Map> fetch, Func<IWebProxy> proxy,
            Action<string, string, string, Action<Map>> launch, Uri loopback = null, bool retry = false,
            List<Uri> proxyOverrides = null, Func<string, Map> readTag = null) { }
        public static void Launch(string staging, string root, string target, Action<Map> publish) { }
    }

    private static Map CheckForUpdates(string root, bool force, bool hinted = false)
    {
        return new Map { { "currentVersion", ProductVersion }, { "latestVersion", ProductVersion } };
    }

    private static class UsageWorker
    {
        public static bool Scan(string root, string key, out DateTimeOffset last, out long pending)
        {
            Interlocked.Increment(ref WorkerScanCalls);
            pending = 0;
            last = DateTimeOffset.UtcNow;
            return true;
        }
    }

    private static class LocalUsage
    {
        public sealed class Billing
        {
            public Func<DateTimeOffset, DateTimeOffset, Map> LoadHistory;
            public bool ClockChanged = false;
            public long StateExpiresTicks = 0;
            public void ApplyPlanWindows() { }
        }
        public sealed class RetainedUsage { }
        public static string LedgerRevision(string root) { return "stub:1"; }
        public static string LocalDateString(DateTimeOffset at, string tz) { return at.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture); }
        public static IEnumerable<string> ActivityRoots(string root) { yield break; }
        public static Func<string, bool> ActivityProbe(string root, string key) { return p => false; }
        public static void ReleaseIdle() { Interlocked.Increment(ref LocalUsageReleases); }
        public static Map Read(string root, string start, string end, DateTimeOffset now, string intervalStart = null, string intervalEnd = null,
            string[] turnIds = null, string[] conversationTurnIds = null, bool localOnly = false, string timeZone = null,
            string accountKey = null, Billing billing = null, Func<long, long, RetainedUsage> retained = null)
        {
            Interlocked.Increment(ref LocalUsageReadCalls);
            if (turnIds != null) return new Map { { "turns", new List<Map>() } };
            if (conversationTurnIds != null) return new Map { { "conversation", new Map() } };
            var data = new Map { { "start", start }, { "end", end }, { "daily", new List<object>() }, { "models", new List<object>() }, { "eventCount", 0 }, { "partial", false }, { "issues", new List<object>() } };
            if (intervalStart != null)
            {
                if (billing != null && billing.LoadHistory != null) billing.LoadHistory(now.AddHours(-1), now);
                data["interval"] = new Map { { "local", new Map { { "models", new List<object>() }, { "eventCount", 0 }, { "partial", false } } } };
            }
            return data;
        }
    }

    private static class UsageSync
    {
        public static long CalibrationRevision = 1;
        public sealed class PeerView
        {
            public string Revision = "rev-1";
            public List<object[]> Samples = new List<object[]>();
            public RecentUsage.Timeline History(string root,string key,DateTimeOffset from,DateTimeOffset now)
            { return new RecentUsage.Timeline(root,key,from,now,Samples); }
            public PeerView(string root, string key) { }
            public LocalUsage.RetainedUsage Retained(long from, long to) { return new LocalUsage.RetainedUsage(); }
        }
        public static void InvalidateActivePreview() { Interlocked.Increment(ref InvalidatePreviewCalls); }
        public static bool PreloadActivePreview(string root, string key, string plan, DateTimeOffset now, Func<bool> active, double? reset)
        {
            Interlocked.Increment(ref PreloadCalls);
            if (BlockCalibrationEnter != null) BlockCalibrationEnter.Set();
            if (ReleaseCalibration != null) ReleaseCalibration.Wait(5000);
            return active != null && active();
        }
        public static bool NeedsPreviewQuote(string root, string key, Map source) { return false; }
        public static bool RunWorkerCalibration(string root, string key, Map source, DateTimeOffset now, Func<bool> active)
        {
            if (BlockCalibrationEnter != null) BlockCalibrationEnter.Set();
            if (ReleaseCalibration != null) ReleaseCalibration.Wait(5000);
            if (active != null && !active()) return false;
            Interlocked.Increment(ref CalibrationCalls);
            return true;
        }
        public static Map LoadBilling(string root, string key, PeerView peers, LocalUsage.Billing billing, DateTimeOffset from, DateTimeOffset to, DateTimeOffset now)
        {
            return new Map { { "crossReset", false } };
        }
        public static Map IntervalReference(string root, string logs, string key, Map reference, PeerView peers, DateTimeOffset from, DateTimeOffset to, DateTimeOffset now, Map cycle, LocalUsage.Billing billing, bool crossReset)
        {
            return reference;
        }
        public static void RefreshMembersCache(string root, string logs, string key, Func<bool> active) { }
        public static Task AttachInterval(string root, string logs, string key, Map interval, DateTimeOffset from, DateTimeOffset to, Func<bool> active, bool refresh = false, bool membersOnly = false, LocalUsage.Billing billing = null, PeerView view = null)
        {
            return null;
        }
        public static Map PreviewReference(string root, string key, Map reference, long fromTicks, long toTicks) { return reference; }
        public static void SaveReferencePlan(string root, string key, string plan, Func<bool> active)
        {
            if (!active()) throw new IOException("Inactive login");
            ReferencePlans.Write(root, key, plan);
        }
        public static Map Handle(string root, string logs, string key, Map query, Func<bool> active)
        {
            Interlocked.Increment(ref SyncHandleCalls);
            return new Map { { "ok", true } };
        }
        public static Map DiagnosisSnapshot(string root, string key) { return null; }
        public static bool OfflineCapable;
        public static bool CanSyncOffline(string folder, string key) { return OfflineCapable; }
        public static bool FlushBeforeIdle(string folder, string root, string key, DateTimeOffset last, Func<bool> active, bool online, Action scheduleCheck = null, bool scanComplete = true) { return false; }
        public static IDisposable StartScheduler(string folder, string root, string key, Func<bool> active, bool idle = false, Action onEnabled = null)
        {
            Interlocked.Increment(ref SyncSchedulerStarts);
            return new DisposableToken(() => Interlocked.Increment(ref SyncSchedulerDisposes));
        }
    }

    private static void WriteOfficialAuth(string home, string accountId, string mode = "chatgpt")
    {
        Directory.CreateDirectory(home);
        var payload = new Map {
            { "tokens", new Map { { "access_token", "synthetic-token" }, { "account_id", accountId } } }
        };
        if (mode != null) payload["auth_mode"] = mode;
        File.WriteAllText(Path.Combine(home, "auth.json"), Json.Serialize(payload), new UTF8Encoding(false));
    }

    private static void ClearEvaluations()
    {
        lock (SocketLogGate) { EvaluatedExpressions.Clear(); InstalledEndpoints.Clear(); }
    }

    public static void Run()
    {
        var previousHome = Environment.GetEnvironmentVariable("CODEX_HOME");
        // The PowerShell runner owns and validates the entire temporary build directory.
        TestUserProfile = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "profile");
        TestWorkRoot = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "work");
        Directory.CreateDirectory(TestUserProfile);
        Directory.CreateDirectory(TestWorkRoot);
        var defaultHome = Path.Combine(TestUserProfile, ".codex");
        var customHome = Path.Combine(TestUserProfile, "custom-codex");
        var ccDir = Path.Combine(TestUserProfile, ".cc-switch");
        var ccState = Path.Combine(ccDir, "live-state.json");

        OnPlanConfirmed = SchedulePreviewPreload;
        OnLoginChanged = () => {
            LastPlan = null;
            UsageSync.InvalidateActivePreview();
            lock (PreloadGate) { lastPreloadPlanKey = null; lastPreloadReset = null; }
            lock (FollowUpGate) { followUpKey = null; followUpTask = null; }
        };

        try
        {
            // =========================================================================
            // 1. Initial startup in API mode: all triggers must enter dormant sleep
            // =========================================================================
            Environment.SetEnvironmentVariable("CODEX_HOME", defaultHome);
            Directory.CreateDirectory(defaultHome);

            // 1a. Explicit auth_mode API variants (even with stale official tokens)
            foreach (var mode in new[] { "api", "apikey", "APIKEY", "api_key", "api-key" })
            {
                File.WriteAllText(Path.Combine(defaultHome, "auth.json"), Json.Serialize(new Map {
                    { "auth_mode", mode },
                    { "tokens", new Map { { "access_token", "stale-tok" }, { "account_id", "stale-acct" } } }
                }));
                Check(LoadOfficialConfiguration() == null, "Explicit auth_mode=" + mode + " must not load official credentials");
                Check(!TryLoadLoginConfiguration(true), "Explicit auth_mode=" + mode + " must hibernate instead of entering local mode");
                Check(CurrentLogin.Dormant && CurrentLogin.AccountKey == null, "Explicit auth_mode=" + mode + " must mark CurrentLogin as dormant");
            }

            // 1b. OPENAI_API_KEY only (no auth_mode, no tokens or tokens:null)
            foreach (var json in new[] { "{\"OPENAI_API_KEY\":\"synthetic-only\"}", "{\"OPENAI_API_KEY\":\"synthetic-only\",\"tokens\":null}" })
            {
                File.WriteAllText(Path.Combine(defaultHome, "auth.json"), json);
                Check(LoadOfficialConfiguration() == null, "API-key-only auth.json must not load official credentials");
                Check(!TryLoadLoginConfiguration(true), "API-key-only auth.json must hibernate instead of entering local mode");
                Check(CurrentLogin.Dormant && CurrentLogin.AccountKey == null, "API-key-only auth.json must mark CurrentLogin as dormant");
            }

            // 1c. Custom provider in config.toml (even with valid official auth.json)
            WriteOfficialAuth(defaultHome, "acct-official");
            foreach (var toml in new[] {
                "model_provider = \"proxy\"\n",
                "profile = \"work\"\n[profiles.work]\nmodel_provider = \"relay\"\n",
                "openai_base_url = \"https://relay.example.invalid/v1\"\n",
                "chatgpt_base_url = \"https://relay.example.invalid/backend-api\"\n"
            })
            {
                File.WriteAllText(Path.Combine(defaultHome, "config.toml"), toml);
                Check(LoadOfficialConfiguration() == null, "Custom provider config.toml must disable official login");
                Check(!TryLoadLoginConfiguration(true), "Custom provider config.toml must hibernate instead of entering local mode");
                Check(CurrentLogin.Dormant && CurrentLogin.AccountKey == null, "Custom provider must mark CurrentLogin as dormant");
            }
            File.Delete(Path.Combine(defaultHome, "config.toml"));

            // 1d. CC Switch takeover in default ~/.codex
            Directory.CreateDirectory(ccDir);
            foreach (var ccJson in new[] {
                "{\"apps\":{\"codex\":{\"mode\":\"proxy\"}}}",
                "{\"apps\":{\"codex\":{}}}",
                "{partial-json"
            })
            {
                File.WriteAllText(ccState, ccJson);
                Check(LoadOfficialConfiguration() == null, "CC Switch takeover must disable official login");
                Check(!TryLoadLoginConfiguration(true), "CC Switch takeover must hibernate instead of entering local mode");
                Check(CurrentLogin.Dormant && CurrentLogin.AccountKey == null, "CC Switch takeover must mark CurrentLogin as dormant");
            }
            // Custom CODEX_HOME must NOT be put to sleep by default ~/.cc-switch
            WriteOfficialAuth(customHome, "acct-custom");
            Environment.SetEnvironmentVariable("CODEX_HOME", customHome);
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey != null,
                "Custom CODEX_HOME official login must stay active regardless of default CC Switch state");
            Environment.SetEnvironmentVariable("CODEX_HOME", defaultHome);
            File.WriteAllText(ccState, "{\"apps\":{\"codex\":{\"mode\":\"direct\"}}}");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey != null,
                "CC Switch direct mode must allow official login");
            Console.WriteLine("PASS 1: All API-mode triggers enter dormant sleep and isolate custom CODEX_HOME");

            // =========================================================================
            // 2. Preserved behaviors: Logged-out (not signed in), offline official, legacy mixed auth.json
            // =========================================================================
            File.Delete(Path.Combine(defaultHome, "auth.json"));
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == null,
                "Missing auth.json (not logged in) must preserve local mode");
            foreach (var loggedOutJson in new[] {
                "{}",
                "{\"OPENAI_API_KEY\":null,\"tokens\":null}",
                "{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":null,\"tokens\":null}"
            })
            {
                File.WriteAllText(Path.Combine(defaultHome, "auth.json"), loggedOutJson);
                Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == null,
                    "Logged-out auth.json (" + loggedOutJson + ") must preserve local mode");
                Check(!TryLoadLoginConfiguration(false), "Logged-out auth.json must still require allowLocal");
            }
            // Missing CODEX_HOME directory -> logged out -> preserves local mode
            var missingHome = Path.Combine(TestUserProfile, "nonexistent-codex");
            Environment.SetEnvironmentVariable("CODEX_HOME", missingHome);
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == null,
                "Missing CODEX_HOME directory must preserve logged-out local mode");
            Environment.SetEnvironmentVariable("CODEX_HOME", defaultHome);

            // Legacy auth.json with both OPENAI_API_KEY and valid tokens (no auth_mode) stays Official
            File.WriteAllText(Path.Combine(defaultHome, "auth.json"), Json.Serialize(new Map {
                { "OPENAI_API_KEY", "synthetic-only" },
                { "tokens", new Map { { "access_token", "tok" }, { "account_id", "acct-legacy" } } }
            }));
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == AccountFingerprint("acct-legacy"),
                "Official tokens without API auth_mode must remain active");

            // Official temporary offline still scans local logs and stays non-dormant
            WriteOfficialAuth(defaultHome, "acct-offline");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey != null,
                "Official login must succeed offline");
            TestOnline = false;
            var offlineScansBefore = WorkerScanCalls;
            var offlineFetchesBefore = FetchCount;
            var offlineStarts = SyncSchedulerStarts;
            var offlineStop = new TaskCompletionSource<bool>();
            var offlineBg = RefreshBackgroundAsync(CurrentLogin, offlineStop.Task);
            Check(SpinWait.SpinUntil(() => WorkerScanCalls > offlineScansBefore, 2000), "Offline official session must still scan local usage");
            offlineStop.SetResult(true);
            Check(offlineBg.Wait(2000) && FetchCount == offlineFetchesBefore, "Offline official session must not attempt network quota fetch");
            Check(SyncSchedulerStarts == offlineStarts, "Offline relay does not start network scheduling");
            UsageSync.OfflineCapable = true;
            offlineStop = new TaskCompletionSource<bool>();
            offlineBg = RefreshBackgroundAsync(CurrentLogin, offlineStop.Task);
            Check(SpinWait.SpinUntil(() => SyncSchedulerStarts > offlineStarts, 2000), "A local provider can start while offline");
            offlineStop.SetResult(true);
            Check(offlineBg.Wait(2000) && FetchCount == offlineFetchesBefore && ModelDialReferences.Paused,
                "Offline local sync does not unpause official quota or reference network requests");
            UsageSync.OfflineCapable = false;
            TestOnline = true;
            Console.WriteLine("PASS 2: Logged-out local mode, legacy official auth, and offline official behavior preserved");

            // =========================================================================
            // 3. Switching Official -> API mode -> auto-recovery (auth.json, config.toml, CC Switch)
            // =========================================================================
            WriteOfficialAuth(defaultHome, "acct-pro");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant, "Activate official Pro account");
            var activeLogin = CurrentLogin;
            ReferencePlans.Write(TestWorkRoot, activeLogin.AccountKey, "pro200");
            DesktopLogin = activeLogin;
            var activeStop = new TaskCompletionSource<bool>();
            var schedStartsBefore = SyncSchedulerStarts;
            var schedDisposesBefore = SyncSchedulerDisposes;
            var bgTask = Task.Run(() => RefreshBackgroundAsync(activeLogin, activeStop.Task));
            Check(SpinWait.SpinUntil(() => SyncSchedulerStarts > schedStartsBefore && !ModelDialReferences.Paused, 3000),
                "Active official session must start sync scheduler and unpause ModelDial");
            Check(SpinWait.SpinUntil(() => LastPlan != null && LastPlan["scope"] == activeLogin.Scope && LastPlan["plan"] == "pro", 3000),
                "Active official session populates LastPlan");

            // Keep the prior tier readable, but prevent its replacement. A failed
            // write and a subsequent ordinary request must price the same tier.
            var tierFile = Directory.GetFiles(Path.Combine(TestWorkRoot, "account-reference-plans")).Single();
            using (var window = new CdpSocket("ws://127.0.0.1:9222/devtools/page/plan"))
            {
                Action<string,bool,string> checkTier = (id, save, expected) => {
                    PublishLocalUsage(window, id, new Map { { "start", "2026-12-20" }, { "end", "2026-12-22" },
                        { "referencePlan", "pro100" }, { "saveReferencePlan", save } });
                    Check(SpinWait.SpinUntil(() => {
                        lock (SocketLogGate) return EvaluatedExpressions.Any(e => e.Item1 == window.Endpoint &&
                            e.Item2.Contains(id) && e.Item2.Contains("\"persistedReferencePlan\":\"" + expected + "\"") &&
                            e.Item2.Contains("\"selectedPlan\":\"" + expected + "\"") &&
                            e.Item2.Contains("\"referencePlanSaveError\":true") == (save && expected == "pro200") &&
                            (!save || e.Item2.Contains("\"referencePlanSaved\":" + (expected == "pro100" ? "true" : "false"))));
                    }, 3000), "Page reply did not price the persisted plan for " + id);
                };
                using (File.Open(tierFile, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    checkTier("tier-write-rejected", true, "pro200");
                    checkTier("tier-read-after-rejection", false, "pro200");
                }
                checkTier("tier-retry", true, "pro100");
            }

            // Originating window closes during PublishUpdateSettings -> remaining window MUST still receive broadcast!
            using (var sessions = new PageSessions())
            {
                ActivePageSessions = sessions;
                ClearEvaluations();
                FailingEndpoints.Clear();
                sessions.Start(new CdpTarget { WebSocketDebuggerUrl = "ws://127.0.0.1:9222/devtools/page/origin-closed" }, false);
                sessions.Start(new CdpTarget { WebSocketDebuggerUrl = "ws://127.0.0.1:9222/devtools/page/peer-open" }, false);
                Check(SpinWait.SpinUntil(() => InstalledEndpoints.Contains("ws://127.0.0.1:9222/devtools/page/peer-open"), 3000),
                    "Peer window connected for broadcast check");
                FailingEndpoints.Add("ws://127.0.0.1:9222/devtools/page/origin-closed");
                ClearEvaluations();
                AllowUpdateSettingsWrite = true;
                using (var closedOrigin = new CdpSocket("ws://127.0.0.1:9222/devtools/page/origin-closed"))
                {
                    PublishUpdateSettings(closedOrigin, "upd-close-1", new Map { { "route", "direct" } });
                    Check(SpinWait.SpinUntil(() => {
                        lock (SocketLogGate) return EvaluatedExpressions.Any(e => e.Item1.EndsWith("/peer-open") && e.Item2.Contains("__codexQuotaUpdateSettingsChanged"));
                    }, 3000), "Broadcast must reach remaining open windows even when originating window closes");
                }
                AllowUpdateSettingsWrite = false;
                UpdateSettingsSaveCalls = 0;
                FailingEndpoints.Clear();
                ActivePageSessions = null;
            }

            // Trigger switch via CC Switch proxy takeover while watchers are live
            var invalidatesBefore = InvalidatePreviewCalls;
            using (var loginWatch = WatchLoginConfiguration(() => activeStop.TrySetResult(true), true))
            using (var switchWatch = WatchSwitchConfiguration(() => activeStop.TrySetResult(true)))
            {
                // Atomic replace simulation for CC Switch
                var tmpCc = ccState + ".tmp";
                File.WriteAllText(tmpCc, "{\"apps\":{\"codex\":{\"mode\":\"proxy\"}}}");
                File.Replace(tmpCc, ccState, null);
                Check(activeStop.Task.Wait(3000), "CC Switch atomic takeover must wake WatchSwitchConfiguration");
            }
            Check(bgTask.Wait(3000), "Background refresh must exit cleanly on switch");
            Check(SyncSchedulerDisposes > schedDisposesBefore && ModelDialReferences.Paused,
                "Exiting background refresh must dispose sync scheduler and pause ModelDial");

            // Helper re-evaluates config -> enters dormant API mode
            Check(!TryLoadLoginConfiguration(true) && CurrentLogin.Dormant && CurrentLogin.AccountKey == null,
                "Helper must enter dormant API mode on CC Switch takeover");
            Check(RunDesktopAsync(new TaskCompletionSource<bool>().Task).Wait(1000),
                "A stale desktop loop cannot start a new window hook after a login change");
            Check(LastPlan == null && InvalidatePreviewCalls > invalidatesBefore,
                "Entering dormant API mode must clear LastPlan and invalidate active preview");

            // Multi-window teardown: 2 windows, first fails/closes, second MUST still be torn down!
            DebuggableCodexRunning = true;
            SyntheticTargets = new List<CdpTarget> {
                new CdpTarget { WebSocketDebuggerUrl = "ws://127.0.0.1:9222/devtools/page/win1" },
                new CdpTarget { WebSocketDebuggerUrl = "ws://127.0.0.1:9222/devtools/page/win2" }
            };
            FailingEndpoints = new HashSet<string> { "ws://127.0.0.1:9222/devtools/page/win1" };
            ClearEvaluations();
            CleanupOpenPagesAsync().GetAwaiter().GetResult();
            Check(EvaluatedExpressions.Any(e => e.Item1.EndsWith("/win2") && e.Item2.Contains("__codexQuotaTurnUsageCleanup")),
                "Multi-window teardown must still clean remaining windows if one window closed");
            FailingEndpoints.Clear();
            ClearEvaluations();
            CleanupOpenPagesAsync().GetAwaiter().GetResult();
            Check(EvaluatedExpressions.Any(e => e.Item1.EndsWith("/win1")) && EvaluatedExpressions.Any(e => e.Item1.EndsWith("/win2")),
                "Multi-window teardown must clean ALL open Codex windows");
            Check(InstalledEndpoints.Count == 0, "Teardown must never inject NativeScript");

            // Auto-recovery #1: WaitForLoginConfigurationChangeAsync(true) wakes on CC Switch returning to direct!
            var waitCc = WaitForLoginConfigurationChangeAsync(true);
            Check(!waitCc.Wait(150), "Waiter must remain asleep while CC Switch takeover is active");
            var tmpDirect = ccState + ".tmp";
            File.WriteAllText(tmpDirect, "{\"apps\":{\"codex\":{\"mode\":\"direct\"}}}");
            File.Replace(tmpDirect, ccState, null);
            Check(waitCc.Wait(3000), "CC Switch returning to direct must wake dormant waiter for auto-recovery");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == AccountFingerprint("acct-pro"),
                "Auto-recovery from CC Switch must restore official account");
            var recoveredScope1 = CurrentLogin.Scope;
            Check(recoveredScope1 != activeLogin.Scope, "Recovered session must have a fresh scope");

            // Auto-recovery #2: Custom provider -> restore config.toml
            File.WriteAllText(Path.Combine(defaultHome, "config.toml"), "model_provider = \"proxy\"\n");
            Check(!TryLoadLoginConfiguration(true) && CurrentLogin.Dormant, "Custom provider enters dormant mode");
            var waitToml = WaitForLoginConfigurationChangeAsync(true);
            Check(!waitToml.Wait(150), "Waiter must stay asleep while custom provider is set");
            File.WriteAllText(Path.Combine(defaultHome, "config.toml"), "model_provider = \"openai\"\n");
            Check(waitToml.Wait(3000), "Restoring config.toml to openai must wake dormant waiter");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == AccountFingerprint("acct-pro"),
                "Auto-recovery from custom provider must restore official account");

            // Auto-recovery #3: Explicit API Key in auth.json -> restore official auth.json
            File.WriteAllText(Path.Combine(defaultHome, "auth.json"), "{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"synthetic-only\"}");
            Check(!TryLoadLoginConfiguration(true) && CurrentLogin.Dormant, "API key login enters dormant mode");
            var waitAuth = WaitForLoginConfigurationChangeAsync(true);
            Check(!waitAuth.Wait(150), "Waiter must stay asleep while API key login is set");
            WriteOfficialAuth(defaultHome, "acct-pro");
            Check(waitAuth.Wait(3000), "Restoring official auth.json must wake dormant waiter");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == AccountFingerprint("acct-pro"),
                "Auto-recovery from API key login must restore official account");

            // Auto-recovery #4: API Key -> deleting auth.json (becoming logged out) wakes waiter and restores local mode
            File.WriteAllText(Path.Combine(defaultHome, "auth.json"), "{\"OPENAI_API_KEY\":\"synthetic-only\"}");
            Check(!TryLoadLoginConfiguration(true) && CurrentLogin.Dormant, "API-only auth.json enters dormant mode");
            var waitLogout = WaitForLoginConfigurationChangeAsync(true);
            Check(!waitLogout.Wait(150), "Waiter must stay asleep while API-only auth.json is set");
            File.Delete(Path.Combine(defaultHome, "auth.json"));
            Check(waitLogout.Wait(3000), "Deleting API auth.json must wake dormant waiter");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant && CurrentLogin.AccountKey == null,
                "Deleting API auth.json must return to logged-out local mode");
            Console.WriteLine("PASS 3: Official -> API dormancy -> multi-window teardown -> auto-recovery across CC Switch/config.toml/auth.json");

            // =========================================================================
            // 4. Stale async callbacks & in-flight responses dropped when switching to API mode
            // =========================================================================
            WriteOfficialAuth(defaultHome, "acct-race");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant, "Activate race-test account");
            var raceLogin = CurrentLogin;
            LastPlan = new Dictionary<string, string> { { "scope", raceLogin.Scope }, { "plan", "pro" } };

            using (var staleSocket = new CdpSocket("ws://127.0.0.1:9222/devtools/page/race"))
            {
                // 4a. In-flight SharedPayload during switch to API mode must throw and never publish
                CachedPayload = null;
                DuringFetch = () => {
                    File.WriteAllText(Path.Combine(defaultHome, "auth.json"), "{\"auth_mode\":\"apikey\"}");
                    TryLoadLoginConfiguration(true);
                };
                var threwOnSwitch = false;
                try { SharedPayload(raceLogin.Scope, raceLogin.Generation); }
                catch (IOException) { threwOnSwitch = true; }
                DuringFetch = null;
                Check(threwOnSwitch && CurrentLogin.Dormant && LastPlan == null,
                    "In-flight SharedPayload during switch to API mode must abort and not leave LastPlan populated");

                // 4b. Stale socket publish calls after switching to API mode must do zero work and zero Evaluate
                ClearEvaluations();
                var readsBefore = LocalUsageReadCalls;
                var syncBefore = SyncHandleCalls;
                var refBefore = ModelDialRefreshCalls;
                PublishOfficialPayload(staleSocket, "stale-1");
                PublishLocalUsage(staleSocket, "stale-2", new Map { { "start", "2026-12-20" }, { "end", "2026-12-22" }, { "refreshReference", true } });
                PublishTurnUsage(staleSocket, "stale-3", new Map { { "turnIds", new object[] { "t1" } } });
                PublishSyncSettings(staleSocket, new ConsoleRequest { Id = "stale-4", Query = new Map() });
                PublishNetworkSettings(staleSocket, "stale-5", new Map());
                PublishRelease(staleSocket, "stale-6", false);
                PublishSelfUpdate(staleSocket, "stale-7", "3.8.0", false);
                PublishSelfUpdateStatus(staleSocket, "stale-7b");
                PublishUpdateSettings(staleSocket, "stale-7c", new Map { { "route", "direct" } });
                PublishDiagnosis(staleSocket, "stale-8");
                InstallForCurrentAndFuturePages(staleSocket);
                Thread.Sleep(150);
                Check(EvaluatedExpressions.Count == 0 && InstalledEndpoints.Count == 0,
                    "Stale socket callbacks after switching to API mode must not evaluate or inject into page");
                Check(LocalUsageReadCalls == readsBefore && SyncHandleCalls == syncBefore && ModelDialRefreshCalls == refBefore && UpdateSettingsSaveCalls == 0,
                    "Stale callbacks after switching to API mode must not scan logs, handle sync, fetch ModelDial, or write update settings");

                // 4c. Dormant socket itself must also refuse all work
                using (var dormantSocket = new CdpSocket("ws://127.0.0.1:9222/devtools/page/dormant"))
                {
                    Check(dormantSocket.Login.Dormant, "Socket created during dormancy captures dormant login");
                    PublishOfficialPayload(dormantSocket, "dorm-1");
                    PublishLocalUsage(dormantSocket, "dorm-2", new Map { { "start", "2026-12-20" }, { "end", "2026-12-22" } });
                    PublishTurnUsage(dormantSocket, "dorm-3", new Map { { "turnIds", new object[] { "t1" } } });
                    PublishSyncSettings(dormantSocket, new ConsoleRequest { Id = "dorm-4", Query = new Map() });
                    PublishUpdateSettings(dormantSocket, "dorm-5", new Map { { "route", "direct" } });
                    PublishSelfUpdateStatus(dormantSocket, "dorm-6");
                    InstallForCurrentAndFuturePages(dormantSocket);
                    Thread.Sleep(150);
                    Check(EvaluatedExpressions.Count == 0 && LocalUsageReadCalls == readsBefore && SyncHandleCalls == syncBefore && UpdateSettingsSaveCalls == 0,
                        "Dormant session must suppress all page publishes, scans, injections, and settings writes");
                }
            }

            // 4d. Controllable pause point: in-flight calibration / preview preload aborted when switching to API mode
            WriteOfficialAuth(defaultHome, "acct-calib");
            Check(TryLoadLoginConfiguration(true) && !CurrentLogin.Dormant, "Activate calibration-race account");
            var calibLogin = CurrentLogin;
            ReferencePlans.Write(TestWorkRoot, calibLogin.AccountKey, "pro200");
            LastPlan = new Dictionary<string, string> { { "scope", calibLogin.Scope }, { "plan", "pro" } };
            BlockCalibrationEnter = new ManualResetEventSlim(false);
            ReleaseCalibration = new ManualResetEventSlim(false);
            var calibBefore = CalibrationCalls;
            var followUp = RunFollowUpCalibrationAsync(TestWorkRoot, calibLogin, "pro", "200");
            Check(BlockCalibrationEnter.Wait(3000), "Calibration task must reach controllable pause point");
            File.WriteAllText(Path.Combine(defaultHome, "auth.json"), "{\"auth_mode\":\"apikey\"}");
            Check(!TryLoadLoginConfiguration(true) && CurrentLogin.Dormant, "Switch to API mode while calibration is in flight");
            ReleaseCalibration.Set();
            Check(!followUp.GetAwaiter().GetResult() && CalibrationCalls == calibBefore,
                "In-flight calibration must abort without committing when switched to API mode");
            BlockCalibrationEnter = null;
            ReleaseCalibration = null;

            // 4e. Late OnModelDialFirstSuccess / SchedulePreviewPreload / CalibrateActiveAccount during dormancy must no-op
            var preloadBefore = PreloadCalls;
            OnModelDialFirstSuccess(TestWorkRoot);
            SchedulePreviewPreload(CurrentLogin, "pro", 1900000000d);
            CalibrateActiveAccount(TestWorkRoot, defaultHome, AccountFingerprint("acct-calib"), "pro");
            Thread.Sleep(100);
            Check(PreloadCalls == preloadBefore && CalibrationCalls == calibBefore,
                "Late preview preload, ModelDial first-success, and calibration callbacks must no-op during API dormancy");

            // 4f. Mid-write corrupt auth.json while dormant stays dormant (never flashes UI)
            File.WriteAllText(Path.Combine(defaultHome, "auth.json"), "{truncated");
            Check(!TryLoadLoginConfiguration(true) && CurrentLogin.Dormant,
                "Mid-write truncated auth.json during API dormancy must stay dormant");
            Console.WriteLine("PASS 4: All stale callbacks, in-flight calibration/preview, and mid-write races cleanly suppressed");
        }
        finally
        {
            Environment.SetEnvironmentVariable("CODEX_HOME", previousHome);
        }
    }

    public static int Main(string[] args)
    {
        try
        {
            Run();
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex.ToString());
            return 1;
        }
    }
__PRODUCTION__
}
'@

$csc = Resolve-RoslynCsc
$stage = Join-Path ([IO.Path]::GetTempPath()) ('codex-api-mode-build-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage -Force | Out-Null
try {
    $csPath = Join-Path $stage 'ApiModeRegressions.cs'
    $exePath = Join-Path $stage 'ApiModeRegressions.exe'
    [IO.File]::WriteAllText($csPath, $harness.Replace('__PRODUCTION__', $production), [Text.UTF8Encoding]::new($false))
    & $csc /nologo /codepage:65001 /target:exe "/out:$exePath" /reference:System.dll /reference:System.Core.dll /reference:System.Security.dll /reference:System.Web.Extensions.dll /reference:System.Runtime.Serialization.dll /reference:System.Xml.dll $csPath
    if ($LASTEXITCODE -ne 0) { throw 'API mode regression harness compilation failed' }
    & $exePath
    if ($LASTEXITCODE -ne 0) { throw 'API mode regressions failed' }
} finally {
    $resolved = [IO.Path]::GetFullPath($stage)
    if ([IO.Path]::GetDirectoryName($resolved) -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        [IO.Path]::GetFileName($resolved) -notmatch '^codex-api-mode-build-[0-9a-f]{32}$') { throw 'Unsafe cleanup path' }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
'API mode regressions: 4 groups passed, 0 failed'
