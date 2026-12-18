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
    internal const string ProductVersion = "3.2.26";

    private static readonly HashSet<string> ObservedCodexRoots = new HashSet<string>();

    #region Entry point
    private static void Main(string[] args)
    {
        var launchRequested = args.Length == 1 && args[0] == "--launch";
        try
        {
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
                ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
                NativeScript = File.ReadAllText(
                    Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "native_patch.js"),
                    Encoding.UTF8);
                Task.Run(() => ModelDialReferences.RunAsync(AppDomain.CurrentDomain.BaseDirectory));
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
            else LogStartup("helper-fatal " + error.GetType().Name + " HRESULT=0x" + error.HResult.ToString("X8"), 0);
            Environment.ExitCode = 1;
        }
    }
    #endregion

    private static async Task MainAsync()
    {
        #region Existing clients
        // Preserve clients already open when the helper starts, as in v1.9.
        foreach (var process in FindCodexRootProcesses())
            ObservedCodexRoots.Add(process.Identity);
        #endregion
        var retrySeconds = 1;
        while (true)
        {
            try
            {
                if (!TryLoadLoginConfiguration(true))
                {
                    if (IsDebuggableCodexRunning())
                    {
                        foreach (var target in await FindTargetsAsync())
                        using (var socket = new CdpSocket(target.WebSocketDebuggerUrl))
                        {
                            socket.Connect();
                            ResetPageSession(socket);
                        }
                    }
                    await WaitForLoginConfigurationChangeAsync();
                    continue;
                }
                var login = CurrentLogin;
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
        System.Net.NetworkInformation.NetworkAddressChangedEventHandler networkChanged =
            (sender, args) => { var pending = Volatile.Read(ref wake); if (pending != null) pending.TrySetResult(true); };
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += networkChanged;
        try
        {
            while (!changed.IsCompleted && CurrentLogin == login)
            {
                var signal = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                Volatile.Write(ref wake, signal);
                var watchers = new List<FileSystemWatcher>();
                try
                {
                    LocalUsage.Prewarm(root, login.AccountKey == null);
                    var now = DateTimeOffset.UtcNow;
                    var last = LocalUsage.LastActivity(login.AccountKey, now);
                    if (last <= now.AddMinutes(-10))
                    {
                        if (scheduler != null) { scheduler.Dispose(); scheduler = null; }
                        ModelDialReferences.Paused = true;
                        Volatile.Write(ref wake, null);
                        // Arm before releasing the index, then close the scan-to-watch gap.
                        foreach (var path in LocalUsage.ActivityRoots(root))
                        {
                            var watcher = new FileSystemWatcher(path, "*.jsonl") {
                                IncludeSubdirectories = true, NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.FileName
                            };
                            watchers.Add(watcher);
                            FileSystemEventHandler written = (sender, e) => {
                                if (path != root || e.Name.StartsWith("sessions" + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
                                    e.Name.StartsWith("archived_sessions" + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                                    signal.TrySetResult(true);
                            };
                            watcher.Created += written;
                            watcher.Changed += written;
                            watcher.Renamed += (sender, e) => written(sender, e);
                            watcher.Error += (sender, e) => signal.TrySetResult(true);
                            watcher.EnableRaisingEvents = true;
                        }
                        LocalUsage.Prewarm(root, login.AccountKey == null);
                        if (LocalUsage.LastActivity(login.AccountKey, DateTimeOffset.UtcNow) > now.AddMinutes(-10)) continue;
                        LocalUsage.ReleaseIdle();
                        LogStartup("usage-idle", 0);
                        if (last > now.AddMinutes(-30))
                            await Task.WhenAny(changed, signal.Task, Task.Delay(last.AddMinutes(30) - now));
                        if (!changed.IsCompleted && !signal.Task.IsCompleted)
                        {
                            LocalUsage.ReleaseIdle(); // A manual statistics query may have rebuilt the index.
                            LogStartup("usage-sleep", 0);
                            await Task.WhenAny(changed, signal.Task);
                        }
                        if (!changed.IsCompleted) await Task.WhenAny(changed, Task.Delay(1500));
                        continue;
                    }
                    if (changed.IsCompleted || CurrentLogin != login) break;
                    var online = System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable();
                    if (!online && scheduler != null) { scheduler.Dispose(); scheduler = null; }
                    if (online && ModelDialReferences.Paused) { ModelDialReferences.Paused = false; ModelDialReferences.Wake(); }
                    if (!online) ModelDialReferences.Paused = true;
                    if (online && login.AccountKey != null)
                    {
                        if (scheduler == null)
                            scheduler = UsageSync.StartScheduler(folder, root, login.AccountKey, () => CurrentLogin == login);
                        var payload = SharedPayload(login.Scope, login.Generation, true);
                        var code = StringValue(payload, "errorCode");
                        if (code != "") LogStartup("background-quota-" + code, 0);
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

    // A pending native window hook survives login changes. Only one desktop loop runs at a time.
    private static Task WaitingForWindow;
    private static async Task RunDesktopAsync(Task changed)
    {
        var retrySeconds = 1;
        while (!changed.IsCompleted)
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
                    foreach (var target in targets) sessions.Start(target);
                    if (await Task.WhenAny(sessions.Ready.Task, changed) == changed) return;
                    if (await sessions.Ready.Task) retrySeconds = 1;
                    if (await Task.WhenAny(sessions.Completion.Task, changed) == changed) return;
                    await sessions.Completion.Task;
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
