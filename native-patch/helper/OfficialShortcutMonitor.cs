using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;

internal static partial class CodexNativeQuotaPatch
{
    #region Shortcut monitor
    private sealed class OfficialShortcutMonitor : IDisposable
    {
        private readonly object gate = new object();
        private readonly List<FileSystemWatcher> watchers = new List<FileSystemWatcher>();
        private readonly Timer timer;
        private bool disposed, running, pending, retryPending;
        private int retryIndex;
        private static readonly int[] RetryDelays = { 2000, 10000, 30000 };

        public OfficialShortcutMonitor()
        {
            timer = new Timer(Scan, null, Timeout.Infinite, Timeout.Infinite);
            var locations = new[] {
                Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
                Environment.GetFolderPath(Environment.SpecialFolder.Programs),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                    @"Microsoft\Internet Explorer\Quick Launch")
            };
            foreach (var location in locations)
            {
                if (String.IsNullOrWhiteSpace(location) || !Directory.Exists(location)) continue;
                try
                {
                    var watcher = new FileSystemWatcher(location) {
                        IncludeSubdirectories = location != locations[0],
                        NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size,
                    };
                    FileSystemEventHandler changed = (sender, change) => {
                        if (String.Equals(Path.GetExtension(change.FullPath), ".lnk", StringComparison.OrdinalIgnoreCase) ||
                            Directory.Exists(change.FullPath)) Schedule();
                    };
                    watcher.Changed += changed;
                    watcher.Created += changed;
                    watcher.Deleted += changed;
                    watcher.Renamed += (sender, change) => {
                        if (String.Equals(Path.GetExtension(change.OldFullPath), ".lnk", StringComparison.OrdinalIgnoreCase)) Schedule();
                        else changed(sender, change);
                    };
                    watcher.Error += (sender, error) => Schedule();
                    watchers.Add(watcher);
                    watcher.EnableRaisingEvents = true;
                }
                catch (IOException error) { LogStartup("shortcut-watch-failed", 0, error); }
                catch (UnauthorizedAccessException error) { LogStartup("shortcut-watch-failed", 0, error); }
            }
            Schedule();
        }

        private void Schedule()
        {
            lock (gate)
            {
                if (disposed) return;
                pending = true;
                if (running || retryPending) return;
                retryIndex = 0;
                timer.Change(1000, Timeout.Infinite);
            }
        }

        private void Scan(object unused)
        {
            lock (gate)
            {
                if (disposed || running) return;
                running = true;
                pending = false;
                retryPending = false;
            }
            var retry = false;
            try { retry = RepairOfficialShortcuts(); }
            catch (Exception error) { retry = true; LogStartup("shortcut-repair-failed", 0, error); }
            finally
            {
                lock (gate)
                {
                    running = false;
                    if (!disposed)
                    {
                        // Failed writes/rollback can emit our own events; they must not reset the retry budget.
                        if (retry) {
                            pending = false;
                            if (retryIndex < RetryDelays.Length) {
                                retryPending = true;
                                timer.Change(RetryDelays[retryIndex++], Timeout.Infinite);
                            }
                        } else if (pending) {
                            retryIndex = 0;
                            timer.Change(1000, Timeout.Infinite);
                        }
                    }
                }
            }
        }

        public void Dispose()
        {
            lock (gate) { disposed = true; timer.Dispose(); }
            foreach (var watcher in watchers) watcher.Dispose();
            // An in-flight repair holds the shared maintenance lock; never kill it mid-transaction.
        }
    }
    #endregion

    #region Shortcut repair
    private static bool RepairOfficialShortcuts()
    {
        var root = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, ".."));
        var script = Path.Combine(root, "scripts", "official_shortcuts.ps1");
        if (!File.Exists(script)) throw new FileNotFoundException("Official shortcut maintenance module is missing.");
        int helperId;
        long helperStart;
        using (var helper = Process.GetCurrentProcess()) { helperId = helper.Id; helperStart = helper.StartTime.ToUniversalTime().Ticks; }
        var command = "$ErrorActionPreference='Stop'; $WarningPreference='SilentlyContinue'; $ProgressPreference='SilentlyContinue'; " +
            "[Console]::OutputEncoding=[Text.Encoding]::UTF8; . '" + script.Replace("'", "''") + "'; " +
            "$result=Repair-CodexOfficialShortcuts -InstallRoot '" + root.Replace("'", "''") +
            "' -HelperProcessId " + helperId.ToString(CultureInfo.InvariantCulture) +
            " -HelperStartTicks " + helperStart.ToString(CultureInfo.InvariantCulture) + "; " +
            "[Console]::Write(($result | ConvertTo-Json -Compress -Depth 4))";
        var startInfo = new ProcessStartInfo {
            FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"),
            Arguments = "-NoProfile -NonInteractive -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(command)),
            UseShellExecute = false, CreateNoWindow = true, WindowStyle = ProcessWindowStyle.Hidden,
            RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8
        };
        using (var process = Process.Start(startInfo))
        {
            if (process == null) throw new InvalidOperationException("Could not start shortcut maintenance.");
            var output = process.StandardOutput.ReadToEndAsync();
            var errors = process.StandardError.ReadToEndAsync();
            if (!process.WaitForExit(30000)) {
                LogStartup("shortcut-repair-slow", helperId);
                // Keep one worker until it finishes; aborting a file transaction can break restoration.
                process.WaitForExit();
            }
            errors.GetAwaiter().GetResult();
            if (process.ExitCode != 0) throw new InvalidOperationException("Official shortcut maintenance failed (exit " + process.ExitCode.ToString(CultureInfo.InvariantCulture) + ").");
            var result = Json.Deserialize<Dictionary<string, object>>(output.GetAwaiter().GetResult());
            if (result == null || !result.ContainsKey("Status")) throw new InvalidDataException("Invalid shortcut maintenance result.");
            var retry = result.ContainsKey("RetryNeeded") && result["RetryNeeded"] is bool && (bool)result["RetryNeeded"];
            object configuredCount;
            var changed = result.TryGetValue("ConfiguredCount", out configuredCount) && configuredCount is int && (int)configuredCount > 0;
            var stage = changed ? "official-shortcuts-repaired" :
                retry || (string)result["Status"] == "InvalidState" || (string)result["Status"] == "UnsafeStatePath" ? "official-shortcuts-incomplete" : "official-shortcuts-checked";
            LogStartup(stage, helperId);
            return retry;
        }
    }
    #endregion
}
