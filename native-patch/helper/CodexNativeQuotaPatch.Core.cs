using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

[assembly: System.Reflection.AssemblyInformationalVersion(CodexNativeQuotaPatch.ProductVersion)]
[assembly: System.Reflection.AssemblyFileVersion(CodexNativeQuotaPatch.ProductVersion + ".0")]

internal static partial class CodexNativeQuotaPatch
{
    private static string NativeScript;

    private const int IoDeadlineMilliseconds = 15000;
    internal const string ProductVersion = "3.7.16";

    private static readonly HashSet<string> ObservedCodexRoots = new HashSet<string>();

    #region Entry point
    private static void Main(string[] args)
    {
        var launchRequested = args.Length == 1 && args[0] == "--launch";
        try
        {
            if (args.Length==1 && args[0]=="--usage-worker") { UsageWorker.Run(); return; }
            if (launchRequested)
            {
                if (!WithLauncherLock(LaunchCodex))
                {
                    // A concurrent launcher must not block bringing the existing client back.
                    var roots = FindCodexRootProcesses();
                    if (roots.Count > 0) FocusCodexWindow(roots[0].ProcessId);
                }
                return;
            }
            if (args.Length != 0) { Environment.ExitCode = 2; return; }
            bool firstInstance;
            using (var instance = new Mutex(true, @"Local\CodexUsageCard.Helper", out firstInstance))
            {
                if (!firstInstance) return;
                UsageWorker.Enable();
                ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
                NativeScript = File.ReadAllText(
                    Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "native_patch.js"),
                    Encoding.UTF8);
                Task.Run(() => ModelDialReferences.RunAsync(AppDomain.CurrentDomain.BaseDirectory));
                Task.Run(() => RunUpdateChecksAsync(AppDomain.CurrentDomain.BaseDirectory));
                using (var shortcuts = new OfficialShortcutMonitor())
                    MainAsync().GetAwaiter().GetResult();
            }
        }
        catch (Exception error)
        {
            // Background retries stay silent; explicit startup errors are shown to the user.
            if (launchRequested)
            {
                LogStartup("manual-launch-failed", 0, error);
                MessageBox(IntPtr.Zero, "无法启动 Codex。请确认当前用户已安装 Codex，并可从原入口正常打开。", "Codex（额度卡）", 0x10);
            }
            else LogStartup((args.Length==1 && args[0]=="--usage-worker" ? "usage-worker-failed " : "helper-fatal ") + error.GetType().Name + " HRESULT=0x" + error.HResult.ToString("X8"), 0);
            Environment.ExitCode = 1;
        }
    }
    #endregion

    #region Update checks
    private static readonly SemaphoreSlim UpdateDeadlineChanged = new SemaphoreSlim(0);
    private static int updateHintPending;
    private static int updateNetworkRecoveryPending;
    private static long nextHintTicks;

    // A relay may wake the update loop. It cannot select an installer or authorize
    // installation. Keep network and disk work out of the sync critical section.
    private static void NotifyUpdateHint(string version)
    {
        if (!ReleaseUpdates.ValidVersion(version) || new Version(version) <= new Version(ProductVersion) ||
            DateTimeOffset.UtcNow.UtcTicks < Interlocked.Read(ref nextHintTicks)) return;
        if (Interlocked.Exchange(ref updateHintPending, 1) == 0) UpdateDeadlineChanged.Release();
    }

    // Trigger at most one expedited check when connectivity or network configuration recovers
    // after a transport failure (never bypassing server rate-limit cooldowns).
    private static void NotifyUpdateNetworkRecovered()
    {
        if (!System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()) return;
        if (!ReleaseUpdates.ShouldTriggerNetworkRecovery(DateTimeOffset.UtcNow)) return;
        if (Interlocked.Exchange(ref updateNetworkRecoveryPending, 1) == 0) UpdateDeadlineChanged.Release();
    }

    private static Dictionary<string, object> CheckForUpdates(string root, bool force, bool hinted = false, bool networkRecovered = false)
    {
        string requiredTarget;
        var payload = ReleaseUpdates.Check(root, DateTimeOffset.UtcNow, ReleaseUpdates.Fetch, force, out requiredTarget, hinted, networkRecovered: networkRecovered);
        // A manual check can shorten the persisted retry window even if the page closes.
        if (force) UpdateDeadlineChanged.Release();
        if (requiredTarget != null)
            SelfUpdates.QueueRequired(root, requiredTarget, ReleaseUpdates.Fetch, () => SettingsProxy(ReadNetworkSettings(), null), SelfUpdates.Launch);
        return payload;
    }

    // One loop per Helper process, independent of desktop windows, usage sleep and account changes.
    private static Task RunUpdateChecksAsync(string root)
    {
        return Task.WhenAll(RunGithubChecksAsync(root), RunPublicHintsAsync(root));
    }

    private static async Task RunPublicHintsAsync(string root)
    {
        await Task.Delay(TimeSpan.FromSeconds(30));
        while (true)
        {
            try
            {
                if (System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable())
                    NotifyUpdateHint(ReleaseUpdates.PublicHint(root));
            }
            catch (WebException error)
            {
                if (error.Response != null) error.Response.Dispose();
                // The hourly GitHub check is independent of public marker availability.
            }
            catch (Exception error)
            {
                LogStartup("public-update-hint-failed", 0, error);
            }
            await Task.Delay(ReleaseUpdates.HintInterval);
        }
    }

    private static async Task RunGithubChecksAsync(string root)
    {
        var delay = TimeSpan.FromSeconds(15);
        System.Net.NetworkInformation.NetworkAvailabilityChangedEventHandler availHandler = (sender, args) => {
            if (args != null && args.IsAvailable) NotifyUpdateNetworkRecovered();
        };
        System.Net.NetworkInformation.NetworkAddressChangedEventHandler addrHandler = (sender, args) => {
            NotifyUpdateNetworkRecovered();
        };
        System.Net.NetworkInformation.NetworkChange.NetworkAvailabilityChanged += availHandler;
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += addrHandler;
        try
        {
            while (true)
            {
                await UpdateDeadlineChanged.WaitAsync(delay);
                delay = TimeSpan.FromMinutes(2);
                try
                {
                    if (!System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable())
                    {
                        delay = TimeSpan.FromMinutes(15);
                        continue;
                    }
                    bool hinted = Interlocked.Exchange(ref updateHintPending, 0) != 0;
                    bool recovered = Interlocked.Exchange(ref updateNetworkRecoveryPending, 0) != 0;
                    var state = CheckForUpdates(root, false, hinted, recovered);
                    if (hinted && state.ContainsKey("lastHintAt"))
                    {
                        var last = DateTimeOffset.ParseExact((string)state["lastHintAt"], "o", CultureInfo.InvariantCulture);
                        Interlocked.Exchange(ref nextHintTicks, last.Add(ReleaseUpdates.HintInterval).UtcTicks);
                    }
                    var due = DateTimeOffset.ParseExact((string)state["nextCheckAt"], "o", CultureInfo.InvariantCulture);
                    var remaining = due - DateTimeOffset.UtcNow;
                    // An unwritable state file can leave an expired deadline. Never spin on it.
                    if (remaining > TimeSpan.Zero) delay = remaining > TimeSpan.FromHours(1) ? TimeSpan.FromHours(1) : remaining;
                }
                catch (Exception error)
                {
                    LogStartup("background-update-check-failed", 0, error);
                }
            }
        }
        finally
        {
            System.Net.NetworkInformation.NetworkChange.NetworkAvailabilityChanged -= availHandler;
            System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged -= addrHandler;
        }
    }
    #endregion

    private static async Task MainAsync()
    {
        var baseDir = AppDomain.CurrentDomain.BaseDirectory;
        ModelDialReferences.Warm(baseDir);
        ModelDialReferences.OnFirstSuccess = () => OnModelDialFirstSuccess(baseDir);
        OnPlanConfirmed = SchedulePreviewPreload;
        OnNetworkConfigChanged = NotifyUpdateNetworkRecovered;
        SelfUpdates.OnStatusChanged = status => {
            var sessions = ActivePageSessions;
            if (sessions != null) sessions.SelfUpdateStatusChanged(status);
        };
        OnLoginChanged = () => {
            if (CurrentLogin.Dormant) DesktopLogin = null;
            LastPlan = null;
            UsageSync.InvalidateActivePreview();
            lock (PreloadGate) { lastPreloadPlanKey = null; lastPreloadReset = null; }
            lock (FollowUpGate) { followUpKey = null; followUpTask = null; }
        };
        var retrySeconds = 1;
        while (true)
        {
            try
            {
                if (!TryLoadLoginConfiguration(true))
                {
                    DesktopLogin = null;
                    if (CurrentLogin.Dormant)
                    {
                        ModelDialReferences.Paused = true;
                        LocalUsage.ReleaseIdle();
                    }
                    await CleanupOpenPagesAsync();
                    retrySeconds = 1;
                    await WaitForLoginConfigurationChangeAsync(true);
                    continue;
                }
                var login = CurrentLogin;
                // A new account or return from API mode inherits open clients.
                // A credential refresh keeps the same scope and pending startups.
                var previousDesktop = DesktopLogin;
                if (previousDesktop == null || previousDesktop.Scope != login.Scope)
                {
                    #region Existing clients
                    var existing = FindCodexRootProcesses();
                    lock (LoginGate)
                        foreach (var process in existing) ObservedCodexRoots.Add(process.Identity);
                    #endregion
                }
                lock (LoginGate)
                {
                    if (CurrentLogin != login || login.Dormant) continue;
                    DesktopLogin = login;
                }
                var changed = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                using (var loginWatcher = WatchLoginConfiguration(() => changed.TrySetResult(true), true))
                using (var switchWatcher = WatchSwitchConfiguration(() => changed.TrySetResult(true)))
                {
                    retrySeconds = 1;
                    await Task.WhenAll(Task.Run(() => RefreshBackgroundAsync(login, changed.Task)),
                        RunDesktopAsync(changed.Task));
                }
            }
            catch (Exception error)
            {
                LogStartup("background-session-failed", 0, error);
                await Task.Delay(TimeSpan.FromSeconds(retrySeconds));
                retrySeconds = Math.Min(retrySeconds * 2, 15);
            }
        }
    }

    #region Background refresh
    private static async Task RefreshBackgroundAsync(LoginSession login, Task changed)
    {
        var root = ConfigurationRoot();
        var folder = AppDomain.CurrentDomain.BaseDirectory;
        IDisposable scheduler = null;
        TaskCompletionSource<bool> wake = null;
        long attemptedSample=0;
        System.Net.NetworkInformation.NetworkAddressChangedEventHandler networkChanged =
            (sender, args) => { var pending = Volatile.Read(ref wake); if (pending != null) pending.TrySetResult(true); };
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += networkChanged;
        try
        {
            while (!changed.IsCompleted && CurrentLogin == login && !login.Dormant)
            {
                var signal = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                Volatile.Write(ref wake, signal);
                var watchers = new List<FileSystemWatcher>();
                try
                {
                    DateTimeOffset last;
                    long pending;
                    bool readyForCalibration = UsageWorker.Scan(root,login.AccountKey,out last,out pending);
                    var now = DateTimeOffset.UtcNow;
                    if (last <= now.AddMinutes(-10))
                    {
                        if (scheduler != null) { scheduler.Dispose(); scheduler = null; }
                        ModelDialReferences.Paused = true;
                        var dirty = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                        var files = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                        Action<string> enqueue = name => {
                            lock (dirty) { dirty.Add(name); files.TrySetResult(true); }
                        };
                        // Arm before releasing the index, then close the scan-to-watch gap.
                        foreach (var path in LocalUsage.ActivityRoots(root))
                        {
                            var watcher = new FileSystemWatcher(path, "*.jsonl*") {
                                // CLI clients can append for hours without closing the log or updating LastWrite.
                                IncludeSubdirectories = true, NotifyFilter = NotifyFilters.Size | NotifyFilters.LastWrite | NotifyFilters.FileName
                            };
                            watchers.Add(watcher);
                            FileSystemEventHandler written = (sender, e) => {
                                if (!e.Name.EndsWith(".jsonl", StringComparison.OrdinalIgnoreCase) &&
                                    !e.Name.EndsWith(".jsonl.zst", StringComparison.OrdinalIgnoreCase)) return;
                                if (path != root || e.Name.StartsWith("sessions" + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
                                    e.Name.StartsWith("archived_sessions" + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                                    enqueue(e.Name.EndsWith(".zst", StringComparison.OrdinalIgnoreCase) ? null : e.FullPath);
                            };
                            watcher.Created += written;
                            watcher.Changed += written;
                            watcher.Renamed += (sender, e) => written(sender, e);
                            watcher.Error += (sender, e) => enqueue(null);
                            watcher.EnableRaisingEvents = true;
                        }
                        var probe = LocalUsage.ActivityProbe(root, login.AccountKey);
                        var scanComplete = UsageWorker.Scan(root,login.AccountKey,out last,out pending);
                        var checkedAt = DateTimeOffset.UtcNow;
                        if (last > checkedAt.AddMinutes(-10)) continue;
                        var connected = System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable();
                        // A new unassigned subscription call may be waiting for
                        // the next authenticated sample. Respect the normal cache
                        // and retry window and do not reuse this as presence.
                        bool needsSample=scanComplete && login.AccountKey!=null && pending>attemptedSample;
                        var retrySample=TimeSpan.Zero;
                        if (needsSample && connected && CurrentLogin==login)
                        {
                            lock (PayloadGate)
                            {
                                if (CachedPayload!=null && CachedPayloadScope==login.Scope &&
                                    (CachedPayloadGeneration==login.Generation || CachedServerCooldown))
                                {
                                    var due=CachedPayloadExpiresAt;
                                    if (StringValue(CachedPayload,"errorCode")=="") due=due.AddSeconds(295);
                                    retrySample=due-DateTimeOffset.UtcNow;
                                }
                            }
                            if (retrySample<=TimeSpan.Zero)
                            {
                                var observation=SharedPayload(login.Scope,login.Generation,true);
                                if (StringValue(observation,"errorCode")=="")
                                {
                                    attemptedSample=pending;
                                    continue;
                                }
                                var reason=StringValue(observation,"retryReason");
                                if (reason=="network" || reason=="server")
                                    retrySample=TimeSpan.FromSeconds(Convert.ToInt32(observation["retryAfterSeconds"]));
                                else attemptedSample=pending;
                            }
                        }
                        bool pendingUpload, verifyIdle = false;
                        try { pendingUpload = UsageSync.FlushBeforeIdle(folder, root, login.AccountKey, last, () => CurrentLogin == login, connected, () => verifyIdle = true, scanComplete); }
                        catch (Exception error)
                        {
                            LogStartup("usage-sync-idle-failed", 0, error);
                            pendingUpload = true;
                        }
                        var offlineSample=needsSample && !connected;
                        if (!pendingUpload && !offlineSample) Volatile.Write(ref wake, null);
                        LocalUsage.ReleaseIdle();
                        LogStartup("usage-idle", 0);
                        // Closing an exclusive log handle need not raise a watcher event, even offline.
                        var retry = !scanComplete || (pendingUpload && (connected || UsageSync.CanSyncOffline(folder, login.AccountKey))) ? Task.Delay(TimeSpan.FromMinutes(15)) :
                            verifyIdle ? Task.Delay(TimeSpan.FromHours(1)) : changed;
                        if (retrySample>TimeSpan.Zero && retrySample<TimeSpan.FromMinutes(10))
                            retry=Task.WhenAny(retry,Task.Delay(retrySample));
                        var reconnect = pendingUpload || offlineSample ? signal.Task : changed;
                        using (UsageSync.StartScheduler(folder, root, login.AccountKey, () => CurrentLogin == login && !changed.IsCompleted,
                            idle: true, onEnabled: verifyIdle ? null : (Action)(() => enqueue(null))))
                        while (!changed.IsCompleted && CurrentLogin == login && !login.Dormant)
                        {
                            var ready = await Task.WhenAny(changed, files.Task, reconnect, retry);
                            if (ready == changed || ready == reconnect || ready == retry) break;
                            await Task.WhenAny(changed, Task.Delay(1500));
                            if (changed.IsCompleted) break;
                            List<string> batch;
                            lock (dirty)
                            {
                                batch = new List<string>(dirty);
                                dirty.Clear();
                                files = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                            }
                            // Watcher overflow requires a full rescan. Otherwise inspect only changed logs.
                            if (batch.Exists(path => path == null || probe(path))) break;
                        }
                        continue;
                    }
                    if (changed.IsCompleted || CurrentLogin != login) break;
                    var online = System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable();
                    var canSync = login.AccountKey != null && (online || UsageSync.CanSyncOffline(folder, login.AccountKey));
                    if (!canSync && scheduler != null) { scheduler.Dispose(); scheduler = null; }
                    if (canSync && scheduler == null)
                        scheduler = UsageSync.StartScheduler(folder, root, login.AccountKey, () => CurrentLogin == login);
                    if (online && ModelDialReferences.Paused) { ModelDialReferences.Paused = false; ModelDialReferences.Wake(); }
                    if (!online) ModelDialReferences.Paused = true;
                    if (online && login.AccountKey != null)
                    {
                        var payload = SharedPayload(login.Scope, login.Generation, true);
                        var code = StringValue(payload, "errorCode");
                        if (code != "") LogStartup("background-quota-" + code, 0);
                        else if (readyForCalibration && CurrentLogin == login) CalibrateActiveAccount(folder,root,login.AccountKey,StringValue(payload,"planName"));
                    }
                    var untilIdle = last.AddMinutes(10) - now;
                    var interval = TimeSpan.FromMinutes(5);
                    await Task.WhenAny(changed, signal.Task, Task.Delay(untilIdle < interval ? untilIdle : interval));
                    continue;
                }
                catch (Exception error)
                {
                    LogStartup("background-refresh-failed", 0, error);
                }
                finally { foreach (var watcher in watchers) watcher.Dispose(); }
                await Task.WhenAny(changed, Task.Delay(TimeSpan.FromMinutes(1)));
            }
        }
        finally
        {
            System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged -= networkChanged;
            if (scheduler != null) scheduler.Dispose();
            ModelDialReferences.Paused = true;
        }
    }
    #endregion

    private static readonly object PreloadGate = new object();
    private static string lastPreloadPlanKey;
    private static double? lastPreloadReset;
    private static readonly object FollowUpGate = new object();
    private static string followUpKey;
    private static Task<bool> followUpTask;
    private static volatile PageSessions ActivePageSessions;

    private static string ReferenceRevision()
    {
        return ModelDialReferences.Revision.ToString(CultureInfo.InvariantCulture) + "/" +
            UsageSync.CalibrationRevision.ToString(CultureInfo.InvariantCulture);
    }

    private static void NotifyReferenceUpdated(string scope, CdpSocket exclude = null)
    {
        var sessions = ActivePageSessions;
        if (sessions != null && !String.IsNullOrEmpty(scope)) sessions.ReferenceUpdated(scope, exclude);
    }

    private static void NotifyReferenceUpdatedSocket(CdpSocket socket)
    {
        var sessions = ActivePageSessions;
        if (sessions != null && socket != null) sessions.ReferenceUpdatedSocket(socket);
    }

    private static bool IsActivePlanSelection(string folder, LoginSession login, string plan, string tier)
    {
        if (login == null || login.Dormant || login.AccountKey == null || CurrentLogin != login) return false;
        var official = LastPlan;
        if (official == null || official["scope"] != login.Scope || official["plan"] != plan) return false;
        if (plan == "pro" && ReferencePlans.Tier(ReferencePlans.Read(folder, login.AccountKey)) != tier) return false;
        return true;
    }

    private static void SchedulePreviewPreload(LoginSession login, string plan, double? weeklyResetAt)
    {
        if (login == null || login.Dormant || login.AccountKey == null || CurrentLogin != login || String.IsNullOrEmpty(plan)) return;
        var root = AppDomain.CurrentDomain.BaseDirectory;
        var normalized = plan.ToLowerInvariant();
        var tier = normalized == "pro" ? ReferencePlans.Tier(ReferencePlans.Read(root, login.AccountKey)) : "";
        var selectedPlan = normalized == "plus" ? "plus" :
            normalized == "pro" && (tier == "100" || tier == "200" || tier == "500") ? "pro" + tier : null;
        if (selectedPlan == null) return;
        var planKey = login.Scope + "|" + selectedPlan;
        lock (PreloadGate)
        {
            if (lastPreloadPlanKey == planKey && (!weeklyResetAt.HasValue ||
                (lastPreloadReset.HasValue && Math.Abs(lastPreloadReset.Value - weeklyResetAt.Value) <= 1)))
                return;
            lastPreloadPlanKey = planKey;
            lastPreloadReset = weeklyResetAt;
        }
        Task.Run(async () => {
            Func<bool> active = () => IsActivePlanSelection(root, login, normalized, tier);
            if (!active()) return;
            var loaded = UsageSync.PreloadActivePreview(root, login.AccountKey, selectedPlan, DateTimeOffset.UtcNow, active, weeklyResetAt);
            // The catalog may have arrived before the first official plan confirmation.
            if (active() && ModelDialReferences.HasPlans &&
                UsageSync.NeedsPreviewQuote(root, login.AccountKey, ModelDialReferences.Snapshot(normalized, tier)) &&
                await RunFollowUpCalibrationAsync(root, login, normalized, tier)) return;
            if (loaded && active()) NotifyReferenceUpdated(login.Scope);
        });
    }

    private static void InvalidatePreviewForTierChange(LoginSession login, double? weeklyResetAt, bool alreadyInvalidated = false)
    {
        if (!alreadyInvalidated) UsageSync.InvalidateActivePreview();
        lock (PreloadGate) { lastPreloadPlanKey = null; lastPreloadReset = null; }
        if (login == null || login.Dormant || login.AccountKey == null || CurrentLogin != login) return;
        var official = LastPlan;
        if (official != null && official["scope"] == login.Scope && official["plan"] == "pro")
            SchedulePreviewPreload(login, "pro", weeklyResetAt);
    }

    private static Task<bool> RunFollowUpCalibrationAsync(string folder, LoginSession login, string expectedPlan = null, string expectedTier = null, CdpSocket excludeNotify = null)
    {
        if (login == null || login.Dormant || login.AccountKey == null || CurrentLogin != login) return Task.FromResult(false);
        var official = LastPlan;
        var plan = official != null && official["scope"] == login.Scope ? official["plan"] : "";
        if (String.IsNullOrEmpty(plan) || (expectedPlan != null && plan != expectedPlan)) return Task.FromResult(false);
        var tier = plan == "pro" ? ReferencePlans.Tier(ReferencePlans.Read(folder, login.AccountKey)) : "";
        if (expectedTier != null && plan == "pro" && tier != expectedTier) return Task.FromResult(false);
        var source = ModelDialReferences.Snapshot(plan, tier);
        var selectedPlan = StringValue(source, "selectedPlan");
        if (String.IsNullOrEmpty(selectedPlan)) return Task.FromResult(false);
        var key = login.Scope + "|" + selectedPlan + "|" + ModelDialReferences.Revision.ToString(CultureInfo.InvariantCulture);
        lock (FollowUpGate)
        {
            if (followUpTask != null && !followUpTask.IsCompleted && followUpKey == key)
                return followUpTask;
            followUpKey = key;
            followUpTask = Task.Run(() => {
                try
                {
                    Func<bool> active = () => IsActivePlanSelection(folder, login, plan, tier);
                    if (!active()) return false;
                    var updated = UsageSync.RunWorkerCalibration(folder, login.AccountKey, source, DateTimeOffset.UtcNow, active);
                    if (updated && active())
                        NotifyReferenceUpdated(login.Scope, excludeNotify);
                    return updated;
                }
                catch (Exception error)
                {
                    LogStartup("reference-calibration-followup-failed", 0, error);
                    return false;
                }
            });
            return followUpTask;
        }
    }

    private static void OnModelDialFirstSuccess(string folder)
    {
        var login = CurrentLogin;
        if (login == null || login.Dormant || login.AccountKey == null) return;
        Task.Run(async () => {
            var calibrated = await RunFollowUpCalibrationAsync(folder, login);
            if (!calibrated && CurrentLogin == login)
                NotifyReferenceUpdated(login.Scope);
        });
    }

    private static void CalibrateActiveAccount(string folder, string logs, string key, string plan)
    {
        var login = CurrentLogin;
        if (login == null || login.Dormant || login.AccountKey != key) return;
        var normalized = (plan ?? "").ToLowerInvariant();
        var tier = ReferencePlans.Tier(ReferencePlans.Read(folder, key));
        var source = ModelDialReferences.Snapshot(normalized, tier);
        if (source["selectedPlan"] == null) return;
        var now = DateTimeOffset.UtcNow;
        UsageSync.RunWorkerCalibration(folder, key, source, now, () => IsActivePlanSelection(folder, login, normalized, tier));
    }

    private static async Task CleanupOpenPagesAsync()
    {
        if (!IsDebuggableCodexRunning()) return;
        List<CdpTarget> targets;
        try { targets = await FindTargetsAsync(); }
        catch (Exception error)
        {
            LogStartup("page-cleanup-discovery-failed", 0, error);
            return;
        }
        foreach (var target in targets)
        {
            try
            {
                using (var socket = new CdpSocket(target.WebSocketDebuggerUrl))
                {
                    socket.Connect();
                    ResetPageSession(socket);
                }
            }
            catch (Exception error)
            {
                LogStartup("page-cleanup-failed", 0, error);
            }
        }
    }

    // A pending native window hook survives login changes. Only one desktop loop runs at a time.
    private static volatile LoginSession DesktopLogin;
    private static Task WaitingForWindow;
    private static async Task RunDesktopAsync(Task changed)
    {
        var retrySeconds = 1;
        while (!changed.IsCompleted && CurrentLogin == DesktopLogin)
        {
            try
            {
                if (WaitingForWindow == null && !IsDebuggableCodexRunning())
                    WaitingForWindow = WaitForCodexStartAsync();
                if (WaitingForWindow != null)
                {
                    if (await Task.WhenAny(WaitingForWindow, changed) == changed) return;
                    var completed = WaitingForWindow;
                    WaitingForWindow = null;
                    await completed;
                    continue;
                }
                var targets = await FindTargetsAsync();
                if (changed.IsCompleted) return;
                using (var sessions = new PageSessions())
                using (var networkWatcher = WatchNetworkConfiguration(sessions.NetworkChanged))
                {
                    ActivePageSessions = sessions;
                    try
                    {
                        foreach (var target in targets) sessions.Start(target);
                        if (await Task.WhenAny(sessions.Ready.Task, changed) == changed) return;
                        if (await sessions.Ready.Task) retrySeconds = 1;
                        if (await Task.WhenAny(sessions.Completion.Task, changed) == changed) return;
                        await sessions.Completion.Task;
                    }
                    finally
                    {
                        if (ReferenceEquals(ActivePageSessions, sessions)) ActivePageSessions = null;
                    }
                }
            }
            catch
            {
                await Task.WhenAny(changed, Task.Delay(TimeSpan.FromSeconds(retrySeconds)));
                retrySeconds = Math.Min(retrySeconds * 2, 15);
            }
        }
    }

    #region Launcher mutex
    private static bool WithLauncherLock(Action action)
    {
        bool firstLauncher;
        using (var launcher = new Mutex(true, @"Local\CodexUsageCard.Launcher", out firstLauncher))
        {
            if (!firstLauncher) return false;
            try { action(); return true; }
            finally { launcher.ReleaseMutex(); }
        }
    }
    #endregion

    #region Startup logging
    private static readonly object StartupLogGate = new object();

    private static void LogStartup(string stage, int processId, Exception error = null)
    {
        try
        {
            var directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "CodexUsageCard");
            Directory.CreateDirectory(directory);
            var path = Path.Combine(directory, "startup.log");
            // Keep diagnostics bounded and limited to startup; never log account data or command lines.
            var message = DateTimeOffset.Now.ToString("o", CultureInfo.InvariantCulture) + " " + stage + " pid=" + processId;
            if (error != null) message += " " + error.GetType().Name + " HRESULT=0x" + error.HResult.ToString("X8");
            lock (StartupLogGate)
            {
                if (File.Exists(path) && new FileInfo(path).Length > 65536) File.WriteAllText(path, "");
                File.AppendAllText(path, message + Environment.NewLine, Encoding.UTF8);
            }
        }
        catch (IOException) { /* Diagnostic storage must not prevent the user's app from starting. */ }
        catch (UnauthorizedAccessException) { /* The startup error still propagates to its caller. */ }
    }
    #endregion
}
