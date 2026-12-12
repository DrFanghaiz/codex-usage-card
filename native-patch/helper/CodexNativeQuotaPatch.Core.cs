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
    internal const string ProductVersion = "3.2.19";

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
                Task.Run(() => LocalUsage.Prewarm(ConfigurationRoot()));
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
                if (!IsDebuggableCodexRunning())
                {
                    await WaitForCodexStartAsync();
                    continue;
                }
                var targets = await FindTargetsAsync();
                if (!TryLoadLoginConfiguration(true))
                {
                    foreach (var target in targets)
                    using (var socket = new CdpSocket(target.WebSocketDebuggerUrl))
                    {
                        socket.Connect();
                        ResetPageSession(socket);
                    }
                    await WaitForLoginConfigurationChangeAsync();
                    continue;
                }
                var login = CurrentLogin;
                using (var sessions = new PageSessions())
                using (var loginWatcher = WatchLoginConfiguration(sessions.Close, true))
                using (var networkWatcher = WatchNetworkConfiguration(sessions.NetworkChanged))
                using (var syncScheduler = UsageSync.StartScheduler(AppDomain.CurrentDomain.BaseDirectory, ConfigurationRoot(), login.AccountKey, () => CurrentLogin == login))
                {
                    foreach (var target in targets) sessions.Start(target);
                    if (await sessions.Ready.Task) retrySeconds = 1;
                    await sessions.Completion.Task;
                }
            }
            catch
            {
                // Retry only after an exceptional failure; normal idle states use event watchers.
                await Task.Delay(TimeSpan.FromSeconds(retrySeconds));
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
