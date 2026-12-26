using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Management;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

internal static partial class CodexNativeQuotaPatch
{
    #region Launch decisions
    private sealed class CodexProcessInfo
    {
        public int ProcessId;
        public string CreationDate;
        public string Identity { get { return ProcessId + "|" + CreationDate; } }
        public string ExecutablePath;
        public string CommandLine;
    }

    private static void LaunchCodex()
    {
        var processes = FindCodexRootProcesses();
        if (processes.Count > 0)
        {
            FocusCodexWindow(processes[0].ProcessId);
            return;
        }

        var appId = FindInstalledCodexAppId();
        LaunchWithDebugging(appId, FindAvailableLoopbackPort());
    }

    private static uint LaunchWithDebugging(string appId, int port)
    {
        var portText = port.ToString(CultureInfo.InvariantCulture);
        return LaunchRegisteredApp(appId,
            "--remote-debugging-address=127.0.0.1 --remote-debugging-port=" + portText +
            " --remote-allow-origins=http://127.0.0.1:" + portText);
    }

    private static bool CanRelaunch(LoginSession login)
    {
        return !login.Dormant && CurrentLogin == login && DesktopLogin == login;
    }

    private static bool RelaunchWithRemoteDebugging(CodexProcessInfo expected, LoginSession login)
    {
        var current = FindMatchingCodexRoot(expected);
        if (!CanRelaunch(login) || current == null || HasRemoteDebuggingPort(current.CommandLine)) return false;
        // MSIX registration can time out during an update. Retry once before touching the client.
        string appId;
        try { appId = FindInstalledCodexAppId(); }
        catch (TimeoutException)
        {
            if (!CanRelaunch(login)) return false;
            current = FindMatchingCodexRoot(expected);
            if (current == null || HasRemoteDebuggingPort(current.CommandLine)) return false;
            LogStartup("package-query-retry", current.ProcessId);
            appId = FindInstalledCodexAppId();
            current = FindMatchingCodexRoot(expected);
            if (current == null || HasRemoteDebuggingPort(current.CommandLine)) return false;
        }
        if (!CanRelaunch(login)) return false;
        var port = FindAvailableLoopbackPort();
        using (var process = Process.GetProcessById(current.ProcessId))
        {
            if (process.Handle == IntPtr.Zero) throw new InvalidOperationException("Codex process handle is unavailable");
            var expectedTicks = ManagementDateTimeConverter.ToDateTime(current.CreationDate).ToUniversalTime().Ticks;
            // Hold the handle and reject PID reuse; WMI has microsecond precision.
            if (process.StartTime.ToUniversalTime().Ticks / 10 != expectedTicks / 10 ||
                !String.Equals(Path.GetFullPath(process.MainModule.FileName), Path.GetFullPath(current.ExecutablePath), StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("Codex process identity changed before relaunch");
            lock (LoginGate)
            {
                if (!CanRelaunch(login)) return false;
                process.Kill();
            }
            if (!process.WaitForExit(5000)) throw new TimeoutException("Codex did not exit before debug relaunch");
        }
        // A concurrent root may only be a short-lived single-instance forwarder.
        // Always submit the replacement launch after exit; Codex owns its instance lock.
        LaunchWithDebugging(appId, port);
        return true;
    }

    private static CodexProcessInfo FindMatchingCodexRoot(CodexProcessInfo expected)
    {
        foreach (var current in FindCodexRootProcesses())
            if (current.Identity == expected.Identity && String.Equals(current.ExecutablePath, expected.ExecutablePath, StringComparison.OrdinalIgnoreCase))
                return current;
        return null;
    }

    private static bool IsCodexRootProcess(string executablePath, string commandLine)
    {
        if (String.IsNullOrWhiteSpace(executablePath) || String.IsNullOrWhiteSpace(commandLine) ||
            !String.Equals(Path.GetFileName(executablePath), "ChatGPT.exe", StringComparison.OrdinalIgnoreCase) ||
            Regex.IsMatch(commandLine, "(?:^|\\s)--(?:type=|open-skydive(?:\\s|$))", RegexOptions.IgnoreCase)) return false;
        var appDirectory = Path.GetDirectoryName(executablePath);
        var packageDirectory = Path.GetDirectoryName(appDirectory);
        if (String.IsNullOrWhiteSpace(appDirectory) || String.IsNullOrWhiteSpace(packageDirectory)) return false;
        return String.Equals(Path.GetFileName(appDirectory), "app", StringComparison.OrdinalIgnoreCase) &&
            Path.GetFileName(packageDirectory).StartsWith("OpenAI.Codex_", StringComparison.OrdinalIgnoreCase);
    }

    private static bool HasRemoteDebuggingPort(string commandLine)
    {
        return Regex.IsMatch(commandLine ?? "", "(?:^|\\s)--remote-debugging-port(?:=|\\s)", RegexOptions.IgnoreCase);
    }

    private static int FindAvailableLoopbackPort()
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        try
        {
            listener.Start();
            return ((IPEndPoint)listener.LocalEndpoint).Port;
        }
        finally
        {
            listener.Stop();
        }
    }

    private static bool IsDebuggableCodexRunning()
    {
        foreach (var process in FindCodexRootProcesses())
            if (HasRemoteDebuggingPort(process.CommandLine)) return true;
        return false;
    }

    private static bool InspectCodexStartup()
    {
        var login = CurrentLogin;
        // End the old hook if it woke while no desktop session was active.
        if (!CanRelaunch(login)) return true;
        var roots = FindCodexRootProcesses();
        foreach (var root in roots)
            if (HasRemoteDebuggingPort(root.CommandLine)) return true;
        foreach (var root in roots)
        {
            lock (LoginGate)
                if (ObservedCodexRoots.Contains(root.Identity)) continue;
            WithLauncherLock(() =>
            {
                // Claim each new identity once, and only after obtaining the launcher lock.
                lock (LoginGate)
                {
                    if (!CanRelaunch(login)) return;
                    if (!ObservedCodexRoots.Add(root.Identity)) return;
                }
                LogStartup("relaunch-requested", root.ProcessId);
                try
                {
                    if (!RelaunchWithRemoteDebugging(root, login))
                    {
                        // Invalidation precedes reading the new credentials. Only the
                        // same scope can retry, and only after desktop reactivation.
                        lock (LoginGate)
                        {
                            var next = CurrentLogin;
                            if (next != login && !next.Dormant && next.Scope == login.Scope)
                                ObservedCodexRoots.Remove(root.Identity);
                        }
                        return;
                    }
                    LogStartup("relaunch-returned", root.ProcessId);
                }
                catch (Exception error)
                {
                    LogStartup("relaunch-failed", root.ProcessId, error);
                    throw;
                }
            });
        }
        return CurrentLogin != login || IsDebuggableCodexRunning();
    }
    #endregion

    private static string FindInstalledCodexAppId()
    {
        // The Skydive entry shares ChatGPT.exe but supplies its own startup parameters.
        var command = "$ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.Encoding]::UTF8; " +
            "$package=Get-AppxPackage -Name OpenAI.Codex | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1; " +
            "if (-not $package) { throw 'Codex is not installed for the current user' }; " +
            "$apps=@((Get-AppxPackageManifest -Package $package.PackageFullName).Package.Applications.Application | " +
            "Where-Object { $_.Executable -and -not $_.Parameters -and $_.Executable.Replace([char]92,[char]47) -ieq 'app/ChatGPT.exe' }); " +
            "if ($apps.Count -ne 1) { throw 'Registered Codex application is ambiguous' }; " +
            "[Console]::Write($package.PackageFamilyName + '!' + $apps[0].Id)";
        var startInfo = new ProcessStartInfo {
            FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"),
            Arguments = "-NoProfile -NonInteractive -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(command)),
            UseShellExecute = false, CreateNoWindow = true, WindowStyle = ProcessWindowStyle.Hidden,
            RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8
        };
        using (var query = Process.Start(startInfo))
        {
            if (query == null) throw new InvalidOperationException("Package query failed");
            var output = query.StandardOutput.ReadToEndAsync();
            query.ErrorDataReceived += (sender, line) => { }; // Only the package location is consumed.
            query.BeginErrorReadLine();
            if (!query.WaitForExit(15000))
            {
                query.Kill();
                throw new TimeoutException("Package query timed out");
            }
            if (query.ExitCode != 0) throw new InvalidOperationException("Package query failed");
            var appId = output.GetAwaiter().GetResult().Trim();
            if (!Regex.IsMatch(appId, @"\AOpenAI\.Codex_[A-Za-z0-9]+![A-Za-z0-9._-]+\z"))
                throw new InvalidOperationException("Invalid registered Codex application ID");
            return appId;
        }
    }

    private static void FocusCodexWindow(int processId)
    {
        using (var process = Process.GetProcessById(processId))
        {
            var window = process.MainWindowHandle;
            if (window == IntPtr.Zero) return;
            if (IsIconic(window)) ShowWindowAsync(window, 9);
            SetForegroundWindow(window);
        }
    }

    private static List<CodexProcessInfo> FindCodexRootProcesses()
    {
        var processes = new List<CodexProcessInfo>();
        using (var searcher = new ManagementObjectSearcher(
            "SELECT ProcessId, CreationDate, ExecutablePath, CommandLine FROM Win32_Process WHERE Name='ChatGPT.exe' AND SessionId=" + Process.GetCurrentProcess().SessionId))
        using (var matches = searcher.Get())
        {
            foreach (ManagementObject match in matches)
            {
                var executablePath = Convert.ToString(match["ExecutablePath"]);
                var commandLine = Convert.ToString(match["CommandLine"]);
                var creationDate = Convert.ToString(match["CreationDate"]);
                if (match["ProcessId"] == null || String.IsNullOrWhiteSpace(creationDate) ||
                    !IsCodexRootProcess(executablePath, commandLine)) continue;
                var processId = Convert.ToInt32(match["ProcessId"]);
                processes.Add(new CodexProcessInfo
                {
                    ProcessId = processId,
                    CreationDate = creationDate,
                    ExecutablePath = executablePath,
                    CommandLine = commandLine
                });
            }
        }
        return processes;
    }

    private static uint LaunchRegisteredApp(string appId, string arguments)
    {
        // MSIX activation supplies package identity; raw CreateProcess with an Explorer parent does not.
        var initialized = CoInitializeEx(IntPtr.Zero, 0); // COINIT_MULTITHREADED
        if (initialized < 0 && initialized != unchecked((int)0x80010106)) // RPC_E_CHANGED_MODE: already initialized.
            Marshal.ThrowExceptionForHR(initialized);
        IApplicationActivationManager activation = null;
        try
        {
            var classId = new Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C");
            var interfaceId = typeof(IApplicationActivationManager).GUID;
            // The out-of-process server keeps activation arguments alive after a short-lived --launch exits.
            Marshal.ThrowExceptionForHR(CoCreateInstance(ref classId, IntPtr.Zero, 4, ref interfaceId, out activation)); // CLSCTX_LOCAL_SERVER
            uint processId;
            Marshal.ThrowExceptionForHR(activation.ActivateApplication(appId, arguments, 0, out processId)); // AO_NONE
            if (processId == 0) throw new InvalidOperationException("Codex activation returned no process");
            LogStartup("activation-returned", checked((int)processId));
            return processId;
        }
        finally
        {
            if (activation != null) Marshal.ReleaseComObject(activation);
            if (initialized >= 0) CoUninitialize();
        }
    }

    [ComImport, Guid("2E941141-7F97-4756-BA1D-9DECDE894A3D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IApplicationActivationManager
    {
        [PreserveSig]
        int ActivateApplication([MarshalAs(UnmanagedType.LPWStr)] string appId,
            [MarshalAs(UnmanagedType.LPWStr)] string arguments, uint options, out uint processId);
    }

    [DllImport("ole32.dll")]
    private static extern int CoInitializeEx(IntPtr reserved, uint options);

    [DllImport("ole32.dll")]
    private static extern void CoUninitialize();

    [DllImport("ole32.dll")]
    private static extern int CoCreateInstance(ref Guid classId, IntPtr outer, uint context,
        ref Guid interfaceId, [MarshalAs(UnmanagedType.Interface)] out IApplicationActivationManager activation);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsIconic(IntPtr window);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShowWindowAsync(IntPtr window, int command);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(IntPtr window);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBox(IntPtr window, string text, string caption, uint type);
}
