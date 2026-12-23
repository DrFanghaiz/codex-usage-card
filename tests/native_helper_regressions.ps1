# Run with Windows PowerShell 5.1 to test the helper's .NET Framework runtime.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$source = Get-HelperModuleBody CodexNativeQuotaPatch.Core

# Keep real credential parsing separate from the synthetic login used by the watchers.
$login = (Get-HelperModuleBody LoginSession).
    Replace('Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)', 'TestUserProfile').
    Replace('LoadOfficialConfiguration()', 'LoadOfficialConfigurationReal()').
    Replace('bool TryLoadLoginConfiguration(', 'bool TryLoadLoginConfigurationReal(').
    Replace('var root = ConfigurationRoot();', 'var root = TestRoot;').
    Replace('new FileSystemWatcher(watchPath)', 'LastWatcher = new FileSystemWatcher(watchPath)')

# Exercise real HTTP against loopback, but let the cache tests supply a fake fetch.
$network = (Get-HelperModuleBody Network).
    Replace('FetchOfficialPayload(OfficialConfiguration', 'FetchOfficialPayloadReal(OfficialConfiguration').
    Replace('IWebProxy QuotaProxy()', 'IWebProxy QuotaProxyReal()').
    Replace('AppDomain.CurrentDomain.BaseDirectory, AccountFingerprint(official.AccountId)', 'TestRoot, AccountFingerprint(official.AccountId)').
    Replace('AppDomain.CurrentDomain.BaseDirectory', 'TestNetworkRoot')
$logging = (Get-HelperModuleSection CodexNativeQuotaPatch.Core 'Startup logging').
    Replace('Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData)', 'TestRoot')
$production = $login + $network + $logging +
    (Get-HelperModuleSection CodexNativeQuotaPatch.Core 'Background refresh').Replace('System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()', 'TestOnline').
        Replace('Task.Delay(TimeSpan.FromMinutes(15))', 'Task.Delay(100)') +
    (Get-HelperModuleSection JsonHelpers 'Value readers') +
    (Get-HelperModuleSection CdpClient 'Target discovery','Page URL','Command transport') +
    (Get-HelperModuleSection PageSessions 'Page sessions','Reply queue','Console requests','Quota and network replies','Diagnosis payload') +
    (Get-HelperModuleBody RecentUsage)
if ($source -notmatch 'private const int IoDeadlineMilliseconds = 15000;') { throw 'Production I/O deadline changed; review test timing.' }
$backoff = [regex]::Match($source, 'retrySeconds = Math\.Min\(retrySeconds \* 2, \d+\);').Value
if (-not $backoff -or $source -notmatch 'if \(await sessions\.Ready\.Task\) retrySeconds = 1;') {
    throw 'Missing bounded backoff or successful-connect reset.'
}

$harness = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Globalization;
using System.Management;
using System.Net;
using System.Net.Sockets;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Xml;

public static class NativeHelperRegressions
{
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer(); } }
    private static int NextCommandId;
    private static int IoDeadlineMilliseconds = 150;
    private static readonly IOException LoginError = new IOException("Synthetic configuration read failure");
    private static string TestRoot, TestUserProfile;
    private static readonly string TestNetworkRoot = Path.Combine(Path.GetTempPath(), "codex-retry-network-" + Guid.NewGuid().ToString("N"));
    private static FileSystemWatcher LastWatcher;
    private static bool ThrowLoginError = true, LoginAvailable;
    private static int TestPort;
    private static bool TestUseFallback;
    private static string SessionScope
    {
        get { return CurrentLogin.Scope; }
        set { CurrentLogin = new LoginSession(value, CurrentLogin.AccountKey, CurrentLogin.Generation); }
    }
    private static string LoginFingerprint
    {
        set { CurrentLogin = new LoginSession(CurrentLogin.Scope, value, CurrentLogin.Generation); }
    }
    private static int SessionGeneration
    {
        get { return CurrentLogin.Generation; }
        set { CurrentLogin = new LoginSession(CurrentLogin.Scope, CurrentLogin.AccountKey, value); }
    }
    private static int FetchCount;
    private static bool TestOnline = true;
    private static int calibrations;
    private static void CalibrateActiveAccount(string folder,string logs,string key,string plan) { calibrations++; }
    private static class UsageSync
    {
        public static bool FlushBeforeIdle(string folder, string root, string key, DateTimeOffset last, Func<bool> active, bool online, Action scheduleCheck = null, bool scanComplete = true) { return false; }
        public static int IdleSchedulers;
        public static IDisposable StartScheduler(string folder, string root, string key, Func<bool> active, bool idle = false, Action onEnabled = null)
        {
            if (idle) IdleSchedulers++;
            return new MemoryStream();
        }
    }
    private static class UsageWorker {
        public static bool Scan(string root,string key,out DateTimeOffset last,out long pending) {
            pending=0;
            bool ok=LocalUsage.Prewarm(root,key==null);
            last=LocalUsage.LastActivity(key,DateTimeOffset.UtcNow);
            return ok;
        }
    }
    private static class LocalUsage
    {
        public static int Scans;
        public static bool Idle;
        public static int Releases;
        public static int Probes;
        public static Func<string, bool> ActivityProbe(string root, string key) { return path => { var active = !Idle; Interlocked.Increment(ref Probes); return active; }; }
        public static DateTimeOffset LastActivity(string key, DateTimeOffset now) { return Idle ? now.AddHours(-1) : now; }
        public static IEnumerable<string> ActivityRoots(string root) { yield return TestNetworkRoot; }
        public static void ReleaseIdle() { Releases++; }
        public static bool Blocked;
        public static bool Prewarm(string root, bool localOnly) { Scans++; return !Blocked; }
    }
    private static bool FetchLimited;
    private static string FetchError;
    private static int FetchStatus;
    private static string FetchRetryAfter;
    private static bool LoginMissing;
    private static string CurrentAccountId = "account-a";
    private static Action DuringFetch;
    private static OfficialConfiguration LoadOfficialConfiguration() { return LoginMissing ? null : new OfficialConfiguration { AccountId = CurrentAccountId }; }
    private static Dictionary<string, object> FetchOfficialPayload(OfficialConfiguration ignored)
    {
        Interlocked.Increment(ref FetchCount);
        if (DuringFetch != null) DuringFetch();
        Thread.Sleep(50);
        if (FetchStatus != 0) return HttpErrorPayload(FetchStatus, FetchRetryAfter, DateTimeOffset.UtcNow);
        if (FetchError != null) return new Dictionary<string, object> { { "errorCode", FetchError } };
        return FetchLimited
            ? new Dictionary<string, object> { { "errorCode", "RATE_LIMITED" }, { "retryAfterSeconds", 60 } }
            : new Dictionary<string, object> { { "value", 42 }, { "planName", "pro" } };
    }
    private static readonly ManualResetEventSlim ReleasePages = new ManualResetEventSlim();
    private static readonly ManualResetEventSlim BothPages = new ManualResetEventSlim();
    private static readonly ManualResetEventSlim EndSecondPage = new ManualResetEventSlim();
    private static int ConnectedPages;
    private sealed class CdpSocket : IDisposable
    {
        public readonly string Url;
        public string Endpoint { get { return Url; } }
        public string RequestEvent;
        public readonly LoginSession Login = CurrentLogin;
        public string Scope { get { return Login.Scope; } }
        public int Generation { get { return Login.Generation; } }
        public Dictionary<string, object> PageState;
        public string LastExpression;
        public bool Stall;
        public bool Closed;
        private readonly ManualResetEventSlim closedSignal = new ManualResetEventSlim();
        public readonly Queue<ConsoleRequest> PendingEvents = new Queue<ConsoleRequest>();
        private readonly Queue<string> replies = new Queue<string>();
        public void SendText(string request)
        {
            var value = Json.DeserializeObject(request) as Dictionary<string, object>;
            if (RequestEvent != null) replies.Enqueue(RequestEvent);
            replies.Enqueue(Json.Serialize(new Dictionary<string, object> { { "id", value["id"] } }));
        }
        public string ReceiveText() { if (Stall) { closedSignal.Wait(); throw new IOException("Synthetic command timeout"); } return replies.Dequeue(); }
        public Action<string> OnEvent;
        public CdpSocket(string url) { Url = url; }
        public void Connect() { if (Interlocked.Increment(ref ConnectedPages) == 2) BothPages.Set(); }
        public void Close() { Closed = true; closedSignal.Set(); ReleasePages.Set(); }
        public void Dispose() { }
    }
    private static void ResetPageSession(CdpSocket socket) { }
    private static bool TryConsoleRequest(string message, string name, out string requestId)
    {
        var request = ReadConsoleRequest(Json.DeserializeObject(message) as Dictionary<string, object>);
        requestId = request == null ? null : request.Id;
        return request != null && request.Name == name;
    }
    private static bool IsConsoleRequest(string message, string name)
    {
        string requestId;
        return TryConsoleRequest(message, name, out requestId);
    }
    private static void InstallForCurrentAndFuturePages(CdpSocket socket) { }
    private static Dictionary<string, object> Evaluate(CdpSocket socket, string expression)
    {
        socket.LastExpression = expression;
        return new Dictionary<string, object> { { "result", new Dictionary<string, object> { { "value", socket.PageState } } } };
    }
    private static IWebProxy QuotaProxy() { return null; }
    private static void CheckSlowBody()
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var url = "http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port;
        var server = Task.Run(() => {
            try { using (var peer = listener.AcceptTcpClient()) {
                var stream = peer.GetStream();
                var headers = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n");
                stream.Write(headers, 0, headers.Length);
                for (var i = 0; i < 30; i++) { Thread.Sleep(20); stream.WriteByte(32); stream.Flush(); }
            } } catch (IOException) { }
        });
        var clock = Stopwatch.StartNew();
        try {
            try {
                FetchOfficialPayloadReal(new OfficialConfiguration { Url = url, AccessToken = "synthetic", AccountId = "synthetic" });
                throw new Exception("Slow response did not time out");
            } catch (WebException error) {
                Check((string)WebErrorPayload(error)["errorCode"] == "REQUEST_TIMEOUT", "Elapsed body deadline must report a retryable timeout");
            }
            Check(clock.ElapsedMilliseconds >= 100 && clock.ElapsedMilliseconds < 1000, "Whole-body deadline must bound drip-fed responses");
        } finally { server.GetAwaiter().GetResult(); listener.Stop(); }
    }
    private static void CheckOfficialPlanTypes()
    {
        // Shape validation is not a timing probe; allow local server startup under load.
        IoDeadlineMilliseconds = 1500;
        try { foreach (var plan in new object[] { "plus", 42, true })
        {
            var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start();
            var url = "http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port;
            var body = Json.Serialize(new Dictionary<string, object> {
                { "plan_type", plan }, { "rate_limit", new Dictionary<string, object> {
                    { "allowed", true }, { "limit_reached", false },
                    { "primary_window", new Dictionary<string, object> {
                        { "used_percent", 12 }, { "limit_window_seconds", 604800 }, { "reset_at", 1900000000 }
                    } }
                } }
            });
            var server = Task.Run(() => {
                using (var peer = listener.AcceptTcpClient()) {
                    var reader = new StreamReader(peer.GetStream());
                    while (!String.IsNullOrEmpty(reader.ReadLine())) { }
                    var bytes = Encoding.UTF8.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: " + Encoding.UTF8.GetByteCount(body) + "\r\nConnection: close\r\n\r\n" + body);
                    peer.GetStream().Write(bytes, 0, bytes.Length);
                }
            });
            try {
                Dictionary<string, object> payload = null;
                try { payload = FetchOfficialPayloadReal(new OfficialConfiguration { Url = url, AccessToken = "synthetic", AccountId = "synthetic" }); }
                catch (InvalidOperationException) { if (plan is string) throw; }
                Check(plan is string ? payload != null && (string)payload["planName"] == "plus" : payload == null,
                    "Non-string plan type must not become a displayed membership label");
            }
            finally { server.GetAwaiter().GetResult(); listener.Stop(); }
        } } finally { IoDeadlineMilliseconds = 150; }
    }
    private static void KeepSessionOpen(CdpSocket socket)
    {
        if (socket.Url.EndsWith("/first"))
        {
            var created = Json.Serialize(new Dictionary<string, object> {
                { "method", "Target.targetCreated" },
                { "params", new Dictionary<string, object> { { "targetInfo", new Dictionary<string, object> {
                    { "targetId", "second" }, { "title", "Codex" }, { "type", "page" }, { "url", "app://-/index.html" }
                } } } }
            });
            socket.OnEvent(created);
            socket.OnEvent(created);
        }
        if (socket.Url.EndsWith("/second") && WaitHandle.WaitAny(new[] { EndSecondPage.WaitHandle, ReleasePages.WaitHandle }) == 0)
            throw new IOException("Synthetic second window closed");
        ReleasePages.Wait();
    }
    private sealed class CdpTarget { public string Type, Title, Url, WebSocketDebuggerUrl; }
    private static class ModelDialReferences { public static bool Paused; public static void Wake() { } }
    private sealed class CodexProcessInfo { public int ProcessId; }
    private static CodexProcessInfo[] FindCodexRootProcesses() { return new[] { new CodexProcessInfo { ProcessId = 42 } }; }
    private static string TestListener { get { return (TestIPv6 ? "[::1]:" : "127.0.0.1:") + TestPort; } }
    private static bool TestIPv6;
    private static Task<HashSet<string>> FindListeningPortsAsync(HashSet<int> ignored)
    {
        return Task.FromResult(TestUseFallback ? new HashSet<string>() : new HashSet<string> { TestListener });
    }
    private static HashSet<string> FindUnreportedPorts(HashSet<int> ignored)
    {
        return TestUseFallback ? new HashSet<string> { TestListener } : new HashSet<string>();
    }
    private static bool TryLoadLoginConfiguration(bool allowLocal = false)
    {
        if (ThrowLoginError) throw LoginError;
        return LoginAvailable;
    }
    private static void Check(bool value, string message)
    {
        if (!value) throw new InvalidOperationException(message);
    }
    private static void CheckConfigurationRoot()
    {
        var previous = Environment.GetEnvironmentVariable("CODEX_HOME");
        TestUserProfile = TestRoot;
        var fallback = Path.Combine(TestRoot, ".codex");
        var configured = Path.Combine(TestRoot, "custom-home");
        try
        {
            foreach (var path in new[] { fallback, configured })
            {
                Directory.CreateDirectory(path);
                var name = path == fallback ? "default-account" : "configured-account";
                File.WriteAllText(Path.Combine(path, "auth.json"), Json.Serialize(new Dictionary<string, object> {
                    { "OPENAI_API_KEY", "synthetic-only" }, { "tokens", new Dictionary<string, object> {
                        { "access_token", "synthetic-only" }, { "account_id", name }
                    } }
                }));
                File.WriteAllText(Path.Combine(path, "config.toml"), "model_provider=\"synthetic\"\n[model_providers.synthetic]\nbase_url=\"https://" + name + ".example.invalid\"\n");
                Environment.SetEnvironmentVariable("CODEX_HOME", path);
                Check(LoadOfficialConfigurationReal() == null, "Custom providers must not revive retained official tokens");
                File.WriteAllText(Path.Combine(path, "config.toml"), "profile='work'\n[profiles.work]\nmodel_provider = 'proxy'\n");
                Check(LoadOfficialConfigurationReal() == null, "Selected proxy profile disables official requests");
                File.WriteAllText(Path.Combine(path, "config.toml"), "model_provider='openai'\n[profiles.unused]\nmodel_provider='proxy'\n");
            }
            foreach (var path in new[] { configured, configured + Path.DirectorySeparatorChar })
            {
                Environment.SetEnvironmentVariable("CODEX_HOME", path);
                Check(ConfigurationRoot() == configured, "Configured root must normalize its trailing separator");
                Check(LoadOfficialConfigurationReal().AccountId == "configured-account", "Official credentials must honor CODEX_HOME");
            }
            Environment.SetEnvironmentVariable("CODEX_HOME", configured);
            var authPath = Path.Combine(configured, "auth.json");
            File.WriteAllText(authPath, "{\"OPENAI_API_KEY\":\"synthetic-only\"}");
            var requestsBefore = FetchCount;
            Check(!TryLoadLoginConfigurationReal(), "API-only login must wait instead of creating a quota session");
            Check(!TryLoadLoginConfigurationReal(true) && CurrentLogin.Dormant && CurrentLogin.AccountKey == null,
                "API-only login must not open local statistics");
            using (var local = new CdpSocket("synthetic")) {
                PublishOfficialPayload(local,"api-only");
                Check(local.LastExpression == null, "Local-only sessions must have no official request or callback");
            }
            File.WriteAllText(authPath, "{\"tokens\":{\"access_token\":\"synthetic-only\"}}");
            Check(!TryLoadLoginConfigurationReal(), "Partial official tokens must wait");
            foreach (var mode in new[] { "api", "apikey", "APIKEY", "api_key", "api-key" })
            {
                File.WriteAllText(authPath, Json.Serialize(new Dictionary<string, object> {
                    { "tokens", new Dictionary<string, object> {
                        { "access_token", "synthetic-only" }, { "account_id", "old-account" }
                    } }, { "auth_mode", mode }
                }));
                Check(!TryLoadLoginConfigurationReal(), "Explicit API login must not revive stale official tokens");
            }
            Check(FetchCount == requestsBefore, "Unsupported login must not fetch quota");
            foreach (var account in new[] { "account-a", "account-b" })
            {
                File.WriteAllText(authPath, Json.Serialize(new Dictionary<string, object> {
                    { "auth_mode", "chatgpt" }, { "tokens", new Dictionary<string, object> {
                        { "access_token", "synthetic-only" }, { "account_id", account }
                    } }
                }));
                var previousScope = SessionScope;
                Check(TryLoadLoginConfigurationReal(), "Complete official login remains supported");
                if (account == "account-b") Check(SessionScope != previousScope, "Changed official account must rotate the session scope");
            }
            Environment.SetEnvironmentVariable("CODEX_HOME", Path.Combine(TestRoot, "missing-home"));
            Check(LoadOfficialConfigurationReal() == null,
                "A missing configured root must not read the default account");
            foreach (var empty in new[] { null, "", "   " })
            {
                Environment.SetEnvironmentVariable("CODEX_HOME", empty);
                Check(ConfigurationRoot() == fallback && LoadOfficialConfigurationReal().AccountId == "default-account",
                    "Unset or blank CODEX_HOME must retain the default root");
            }
            var cc = Directory.CreateDirectory(Path.Combine(TestRoot, ".cc-switch")).FullName;
            var state = Path.Combine(cc, "live-state.json");
            try
            {
                File.WriteAllText(state, "{\"apps\":{\"codex\":{\"mode\":\"direct\"}}}");
                Check(LoadOfficialConfigurationReal() != null, "Direct mode accepts official login");
                ThrowLoginError = false;
                LoginAvailable = true;
                using (var signal = new ManualResetEventSlim())
                using (var watcher = WatchSwitchConfiguration(() => signal.Set()))
                {
                    File.WriteAllText(state, "{\"apps\":{\"codex\":{\"mode\":\"proxy\"}}}");
                    Check(signal.Wait(2000) && LoadOfficialConfigurationReal() == null, "Takeover wakes watcher and suppresses stale credentials");
                }
                Environment.SetEnvironmentVariable("CODEX_HOME", configured);
                Check(LoadOfficialConfigurationReal() != null, "Custom homes are independent of default CC Switch state");
            }
            finally
            {
                ThrowLoginError = true;
                File.Delete(state);
                Directory.Delete(cc);
            }
        }
        finally
        {
            Environment.SetEnvironmentVariable("CODEX_HOME", previous);
            foreach (var path in new[] { fallback, configured })
            {
                File.Delete(Path.Combine(path, "auth.json"));
                File.Delete(Path.Combine(path, "config.toml"));
                Directory.Delete(path);
            }
        }
        var parent = TestRoot;
        ThrowLoginError = false;
        LoginAvailable = false;
        try
        {
            foreach (var rename in new[] { false, true })
            {
                TestRoot = Path.Combine(parent, "custom-home");
                var other = Path.Combine(parent, "unrelated-home");
                var waiting = WaitForLoginConfigurationChangeAsync();
                Directory.CreateDirectory(other);
                Check(!waiting.Wait(100), "Unrelated directory creation must not wake the login waiter");
                if (rename) Directory.Move(other, TestRoot);
                else Directory.CreateDirectory(TestRoot);
                Check(waiting.Wait(2000), "Custom root creation and rename must wake the login waiter");
                Directory.Delete(TestRoot);
                if (Directory.Exists(other)) Directory.Delete(other);
            }
        }
        finally { TestRoot = parent; ThrowLoginError = true; }
    }
    private static void CheckLoginRenames()
    {
        ThrowLoginError = false;
        foreach (var active in new[] { true, false })
        foreach (var names in new[] {
            new[] { "auth.json", "auth.backup" }, new[] { "auth.backup", "auth.json" },
            new[] { "config.toml", "config.backup" }, new[] { "config.backup", "config.toml" },
            new[] { "auth.json", "config.toml" }, new[] { "unrelated.tmp", "unrelated.backup" }
        })
        {
            var oldPath = Path.Combine(TestRoot, names[0]);
            var newPath = Path.Combine(TestRoot, names[1]);
            File.WriteAllText(oldPath, "synthetic");
            var unrelated = Array.IndexOf(names, "auth.json") < 0 && Array.IndexOf(names, "config.toml") < 0;
            var calls = 0;
            var generation = SessionGeneration;
            LoginAvailable = active;
            using (var signaled = new ManualResetEventSlim())
            using (var watcher = active ? WatchLoginConfiguration(() => { Interlocked.Increment(ref calls); signaled.Set(); }) : null)
            {
                var waiting = active ? null : WaitForLoginConfigurationChangeAsync();
                File.Move(oldPath, newPath);
                if (unrelated)
                {
                    Check(active ? !signaled.Wait(100) : !waiting.Wait(100), "Unrelated renames must not invalidate login");
                    File.Move(newPath, oldPath = Path.Combine(TestRoot, "auth.json"));
                }
                Check(active ? signaled.Wait(2000) : waiting.Wait(2000), "Both sides of a login rename must wake the helper");
                if (active)
                {
                    Thread.Sleep(30);
                    Check(calls == 1 && SessionGeneration == generation + 1, "A rename involving auth.json invalidates the session once");
                }
            }
            if (File.Exists(oldPath)) File.Delete(oldPath);
            if (File.Exists(newPath)) File.Delete(newPath);
        }
        ThrowLoginError = true;
    }
    private static int NextRetry(int retrySeconds) { __BACKOFF__ return retrySeconds; }

    private static void CheckDiscovery(string mode)
    {
        TestIPv6 = mode == "ipv6";
        var listener = new TcpListener(TestIPv6 ? IPAddress.IPv6Loopback : IPAddress.Loopback, 0);
        var release = new ManualResetEventSlim();
        listener.Start();
        TestPort = ((IPEndPoint)listener.LocalEndpoint).Port;
        if (TestIPv6)
        {
            try
            {
                using (var probe = new TcpClient(AddressFamily.InterNetworkV6)) probe.Connect(IPAddress.IPv6Loopback, TestPort);
                using (listener.AcceptTcpClient()) { }
            }
            catch (SocketException error)
            {
                listener.Stop();
                if (error.SocketErrorCode != SocketError.AccessDenied) throw;
                TestIPv6 = false;
                release.Dispose();
                Console.WriteLine("SKIP IPv6 HTTP fixture: Windows denied the IPv6 loopback connection");
                return;
            }
        }
        TestUseFallback = mode == "fallback" || TestIPv6;
        var expectSuccess = mode == "success" || mode == "multiple" || TestUseFallback;
        var server = Task.Run(() =>
        {
            using (var peer = listener.AcceptTcpClient())
            {
                if (mode != "headers")
                {
                    var body = mode == "body" || mode == "drip" ? "[" :
                        "[{\"type\":\"page\",\"title\":\"Task title changed\",\"url\":\"app://-/index.html?test#route\",\"webSocketDebuggerUrl\":\"ws://" + TestListener + "/test\"}]";
                    if (mode == "multiple") body = body.Substring(0, body.Length - 1) + "," + body.Substring(1).Replace("/test", "/second");
                    if (mode != "body" && mode != "drip") body = body.Substring(0, body.Length - 1) +
                        ",{\"type\":\"page\",\"title\":\"Codex\",\"url\":\"app://-/index.html?initialRoute=overlay\",\"webSocketDebuggerUrl\":\"ws://127.0.0.1/overlay\"}," +
                        "{\"type\":\"page\",\"title\":\"Codex\",\"url\":\"app://-/detached-window.html?initialRoute=task\",\"webSocketDebuggerUrl\":\"ws://127.0.0.1/detached\"}]";
                    var length = mode == "body" || mode == "drip" ? 999 : Encoding.UTF8.GetByteCount(body);
                    var bytes = Encoding.UTF8.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: " + length + "\r\nConnection: close\r\n\r\n" + body);
                    peer.GetStream().Write(bytes, 0, bytes.Length);
                    if (mode == "drip") {
                        try { while (!release.Wait(100)) { peer.GetStream().WriteByte(32); peer.GetStream().Flush(); } }
                        catch (IOException) { }
                    }
                }
                release.Wait();
            }
        });
        var timer = Stopwatch.StartNew();
        var discovery = Task.Run(() => FindTargetsAsync());
        try
        {
            Task.WhenAny(discovery, Task.Delay(7000)).GetAwaiter().GetResult();
            Check(discovery.IsCompleted, mode + ": discovery did not time out");
            try
            {
                var target = discovery.GetAwaiter().GetResult();
                Check(expectSuccess && target[0].Title == "Task title changed", mode + ": unexpected success");
                Check(target.Count == (mode == "multiple" ? 2 : 1), "All Codex windows must be discovered");
            }
            catch (InvalidOperationException error)
            {
                Check(!expectSuccess && error.Message == "Codex page target is unavailable", mode + ": wrong failure");
                Check(timer.ElapsedMilliseconds >= 2500 && timer.ElapsedMilliseconds < 6500, mode + ": wrong timeout");
            }
        }
        finally
        {
            release.Set();
            listener.Stop();
            try { server.GetAwaiter().GetResult(); }
            catch (SocketException) { }
            release.Dispose();
            TestUseFallback = false;
            TestIPv6 = false;
        }
    }

    public static void Run()
    {
        var window = new Dictionary<string, object> { { "used_percent", 12 }, { "limit_window_seconds", 604800 }, { "reset_at", 1900000000 } };
        var limits = new Dictionary<string, object> { { "primary_window", window }, { "secondary_window", null } };
        foreach (var field in new[] { "used_percent", "limit_window_seconds", "reset_at" }) {
            var original = window[field];
            foreach (var invalid in new object[] { true, "12", Double.NaN, Double.PositiveInfinity }) {
                window[field] = invalid;
                try { OfficialWindowPayload(limits, "primary_window", true); throw new Exception("Invalid quota numeric type accepted: " + field); }
                catch (InvalidOperationException) { }
            }
            window[field] = original;
        }
        foreach (var number in new object[] { 0, 12L, 12.5m, 12.5d }) {
            window["used_percent"] = number;
            Check((double)OfficialWindowPayload(limits, "primary_window", true)["usedPercent"] == Convert.ToDouble(number), "Finite JSON numbers stay supported");
        }
        Check(OfficialWindowPayload(limits, "secondary_window", false) == null, "Absent optional window remains valid");
        foreach (var invalid in new object[] { false, "bad", new object[0] }) {
            limits["secondary_window"] = invalid;
            try { OfficialWindowPayload(limits, "secondary_window", false); throw new Exception("Malformed secondary window accepted"); }
            catch (InvalidOperationException) { }
        }
        var now = new DateTimeOffset(2026, 9, 8, 0, 0, 0, TimeSpan.Zero);
        Check((string)HttpErrorPayload(401, null, now)["errorCode"] == "AUTH_REQUIRED", "401 must require login");
        Check((string)HttpErrorPayload(403, null, now)["errorCode"] == "ACCESS_DENIED", "403 must not masquerade as expired login");
        Check((string)HttpErrorPayload(407, null, now)["errorCode"] == "PROXY_AUTH_REQUIRED", "407 requires proxy credentials");
        Check((string)HttpErrorPayload(500, "30", now)["errorCode"] == "NETWORK_ERROR", "500 classification");
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.Timeout))["errorCode"] == "REQUEST_TIMEOUT", "Transport timeout classification");
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.RequestCanceled))["errorCode"] == "NETWORK_ERROR", "Unrelated cancellation is not a timeout");
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.ConnectFailure))["errorCode"] == "CONNECTION_FAILED", "Unknown system route cannot be blamed on a proxy");
        CurrentNetworkDiagnosis = new Dictionary<string, object> { { "NetworkMode", "proxy" } };
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.ConnectFailure))["errorCode"] == "PROXY_CONNECTION_FAILED", "Explicit proxy connection failure");
        CurrentNetworkDiagnosis = null;
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.ProxyNameResolutionFailure))["errorCode"] == "PROXY_CONNECTION_FAILED", "Proxy DNS failure");
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.NameResolutionFailure))["errorCode"] == "DNS_FAILED", "Target DNS failure");
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.TrustFailure))["errorCode"] == "TLS_FAILED", "Certificate validation failure");
        Check((string)WebErrorPayload(new WebException("synthetic", WebExceptionStatus.SecureChannelFailure))["errorCode"] == "TLS_FAILED", "TLS negotiation failure");
        Check((int)HttpErrorPayload(429, "30", now)["retryAfterSeconds"] == 30, "Retry-After seconds");
        Check((int)HttpErrorPayload(503, "90", now)["retryAfterSeconds"] == 90, "503 Retry-After seconds");
        Check((int)HttpErrorPayload(503, now.AddSeconds(180).ToString("r"), now)["retryAfterSeconds"] == 180, "503 Retry-After date");
        Check(!HttpErrorPayload(503, "-1", now).ContainsKey("retryAfterSeconds"), "503 invalid Retry-After rejected");
        Check((int)HttpErrorPayload(429, now.AddSeconds(45).ToString("r"), now)["retryAfterSeconds"] == 45, "Retry-After date");
        Check((int)HttpErrorPayload(429, "0", now)["retryAfterSeconds"] == 1, "Retry-After zero must not spin");
        Check(!HttpErrorPayload(429, "-9", now).ContainsKey("retryAfterSeconds"), "Negative retry rejected");
        Check(!HttpErrorPayload(429, "secret", now).ContainsKey("retryAfterSeconds"), "Invalid retry rejected");
        Check(!HttpErrorPayload(429, now.AddSeconds(-1).ToString("r"), now).ContainsKey("retryAfterSeconds"), "Past retry date rejected");
        var consoleEvent = "{\"method\":\"Runtime.consoleAPICalled\",\"params\":{\"args\":[{\"type\":\"string\",\"value\":\"__codexQuotaDoctorRequest__\"}]}}";
        Check(IsConsoleRequest(consoleEvent, "__codexQuotaDoctorRequest__"), "Doctor request recognized");
        Check(!IsConsoleRequest(consoleEvent.Replace("Runtime.consoleAPICalled", "Runtime.exceptionThrown"), "__codexQuotaDoctorRequest__"), "Only console events trigger diagnosis");
        Check(!IsConsoleRequest(consoleEvent.Replace("__codexQuotaDoctorRequest__", "prefix__codexQuotaDoctorRequest__"), "__codexQuotaDoctorRequest__"), "Exact console marker required");
        using (var replay = new CdpSocket("synthetic"))
        {
            replay.RequestEvent = consoleEvent;
            SendCommand(replay, "Runtime.enable", new Dictionary<string, object>());
            Check(replay.PendingEvents.Count == 0, "Runtime.enable must not replay historical requests");
            SendCommand(replay, "Runtime.evaluate", new Dictionary<string, object>());
            Check(replay.PendingEvents.Count == 1 && replay.PendingEvents.Dequeue().Name == "__codexQuotaDoctorRequest__",
                "Live requests during commands must remain queued");
        }
        string requestId;
        var quotaEvent = consoleEvent.Replace("__codexQuotaDoctorRequest__", "__codexQuotaOfficialRequest__");
        var correlated = quotaEvent.Replace("}]", "},{\"type\":\"string\",\"value\":\"nonce-7\"}]");
        Check(TryConsoleRequest(correlated, "__codexQuotaOfficialRequest__", out requestId) && requestId == "nonce-7", "Quota event preserves original request ID");
        foreach (var invalid in new[] { "", "unsafe_id", "nonce-7\n", new string('a', 81) })
            Check(!TryConsoleRequest(correlated.Replace("nonce-7", invalid.Replace("\n", "\\n")), "__codexQuotaOfficialRequest__", out requestId), "Invalid request ID rejected");
        Check(TryConsoleRequest(correlated.Replace("__codexQuotaOfficialRequest__", "__codexQuotaDoctorRequest__"), "__codexQuotaDoctorRequest__", out requestId) && requestId == "nonce-7", "Doctor retains its request ID");
        var localEvent = correlated.Replace("__codexQuotaOfficialRequest__", "__codexQuotaLocalUsageRequest__");
        Check(!TryConsoleRequest(localEvent, "__codexQuotaLocalUsageRequest__", out requestId), "Local usage requires an inline query");
        var localRoot = Json.DeserializeObject(localEvent.Replace("}]", "},{\"type\":\"string\",\"value\":\"{\\\"referencePlan\\\":\\\"pro200\\\"}\"}]")) as Dictionary<string, object>;
        var localRequest = ReadConsoleRequest(localRoot);
        Check(localRequest != null && localRequest.Id == "nonce-7" && StringValue(localRequest.Query, "referencePlan") == "pro200",
            "Local usage arguments travel beside their original request ID");
        var sparkbarEvent = localEvent.Replace("__codexQuotaLocalUsageRequest__", "__codexQuotaSparkbarRequest__").Replace("nonce-7", "sparkbar-8");
        Check(!TryConsoleRequest(sparkbarEvent, "__codexQuotaSparkbarRequest__", out requestId), "Sparkbar reads require an inline query");
        var sparkbarRoot = Json.DeserializeObject(sparkbarEvent.Replace("}]", "},{\"type\":\"string\",\"value\":\"{\\\"start\\\":\\\"2026-10-31\\\",\\\"end\\\":\\\"2026-11-04\\\",\\\"timeZone\\\":\\\"UTC\\\"}\"}]")) as Dictionary<string, object>;
        var sparkbar = ReadConsoleRequest(sparkbarRoot);
        Check(sparkbar != null && sparkbar.Name == "__codexQuotaSparkbarRequest__" && sparkbar.Id == "sparkbar-8" &&
            StringValue(sparkbar.Query, "start") == "2026-10-31" && StringValue(sparkbar.Query, "end") == "2026-11-04" &&
            StringValue(sparkbar.Query, "timeZone") == "UTC" && !sparkbar.Query.ContainsKey("intervalStart"),
            "Sparkbar requests keep calendar bounds and timezone with their own ID");
        Check(TryConsoleRequest(quotaEvent, "__codexQuotaOfficialRequest__", out requestId) && requestId == null, "Legacy marker remains supported");
        var releaseEvent = correlated.Replace("__codexQuotaOfficialRequest__", "__codexQuotaReleaseRequest__");
        Check(TryConsoleRequest(releaseEvent, "__codexQuotaReleaseRequest__", out requestId) && requestId == "nonce-7", "Release event retains its request ID");
        Check(!TryConsoleRequest(quotaEvent.Replace("__codexQuotaOfficialRequest__", "__codexQuotaReleaseRequest__"), "__codexQuotaReleaseRequest__", out requestId), "Release requests require a nonce");
        using (var releaseQueue = new CdpSocket("synthetic") { RequestEvent = releaseEvent }) {
            SendCommand(releaseQueue, "Runtime.evaluate", new Dictionary<string, object>());
            Check(releaseQueue.PendingEvents.Count == 1 && releaseQueue.PendingEvents.Dequeue().Id == "nonce-7", "Release events survive active CDP commands");
        }
        var apiEvent = quotaEvent.Replace("__codexQuotaOfficialRequest__", "__codexQuotaApiRequest__");
        Check(!TryConsoleRequest(apiEvent, "__codexQuotaApiRequest__", out requestId), "Removed API request marker must be rejected");
        using (var ignoredApi = new CdpSocket("synthetic") { RequestEvent = apiEvent }) {
            SendCommand(ignoredApi, "Runtime.evaluate", new Dictionary<string, object>());
            Check(ignoredApi.PendingEvents.Count == 0, "API requests must not enter the session queue");
        }
        var diagnosis = new Dictionary<string, object> {
            { "Installed", true }, { "TaskFound", true }, { "TaskActionMatches", true }, { "HelperFilePresent", true },
            { "HelperWindowless", true }, { "CodexRunning", true }, { "CdpEndpointFound", true }, { "MainPageFound", true },
            { "CardVisible", true }, { "HelperProcessCount", 1 }, { "ActivationState", "Active" }, { "CardKind", "Api" },
            { "TaskState", "Running" }, { "WindowCount", 2 }, { "VisibleCardCount", 1 }, { "UninspectedWindowCount", 0 }, { "StageCodes", new object[] { "CARD_NOT_VISIBLE", "secret" } }, { "token", "secret" }
        };
        diagnosis["SyncDiagnostics"]=new object[]{new Dictionary<string,object>{
            {"State","Attention"},{"Detail","secret"},{"Warnings",new object[]{"PEER_COVERAGE_STALE","secret"}},
            {"Peers",new object[]{"secret"}}}};
        diagnosis["Calibration"]=new object[]{new Dictionary<string,object>{
            {"Plan","pro200"},{"Rejections",new Dictionary<string,object>{{"invalid",4},{"secret",7}}},
            {"Models",new object[]{new Dictionary<string,object>{{"Model","gpt-6.3-astra"},{"ValidDays",2},{"FitDays",2},
                {"Recent",95},{"History",0},{"ModelDial",5},{"CarriedDays",1},{"secret","secret"}},new Dictionary<string,object>{{"Model","secret"}}}}}};
        var safe = SanitizeDiagnosis(diagnosis);
        Check(Json.Serialize(safe).Contains("gpt-6.3-astra") && Json.Serialize(safe).Contains("invalid") &&
            Json.Serialize(safe).Contains("\"CarriedDays\":1"), "Doctor passes calibration summary and age only");
        Check(Json.Serialize(safe).Contains("PEER_COVERAGE_STALE"), "Doctor returns safe sync health warnings");
        Check((string)safe["ActivationState"] == "Active" && (int)safe["HelperProcessCount"] == 1, "Doctor valid values preserved");
        Check(!Json.Serialize(safe).Contains("secret"), "Doctor must not expose arbitrary values");
        diagnosis["CardKind"] = "Local";
        Check((string)SanitizeDiagnosis(diagnosis)["CardKind"] == "Local", "Local statistics entry remains a healthy installed component");
        diagnosis["NetworkMode"] = "proxy";
        diagnosis["ProxySource"] = "explicit";
        diagnosis["ProxyEndpoint"] = "http://127.0.0.1:7890";
        diagnosis["LastRequestError"] = "PROXY_AUTH_REQUIRED";
        diagnosis["NetworkCheckedAt"] = "2026-10-22T10:00:00.0000000Z";
        safe = SanitizeDiagnosis(diagnosis);
        Check((string)safe["ProxyEndpoint"] == "http://127.0.0.1:7890" && (string)safe["LastRequestError"] == "PROXY_AUTH_REQUIRED" &&
            (string)safe["NetworkCheckedAt"] == "2026-10-22T10:00:00.0000000Z", "Network diagnosis safe fields survive");
        diagnosis["ProxyEndpoint"] = "http://user:secret@127.0.0.1:7890";
        diagnosis["LastRequestError"] = "secret";
        diagnosis["NetworkCheckedAt"] = "secret";
        Check(!Json.Serialize(SanitizeDiagnosis(diagnosis)).Contains("secret"), "Network diagnosis strips credentials and arbitrary errors");
        diagnosis["StartupPromptVisible"] = true;
        diagnosis["ActivationState"] = "AwaitingStartupDecision";
        diagnosis["StageCodes"] = new object[] { "STARTUP_CONFIRMATION_PENDING", "secret" };
        safe = SanitizeDiagnosis(diagnosis);
        Check((bool)safe["StartupPromptVisible"] && (string)safe["ActivationState"] == "AwaitingStartupDecision" &&
            Json.Serialize(safe["StageCodes"]) == "[\"STARTUP_CONFIRMATION_PENDING\"]", "Expected startup interaction survives diagnosis sanitization");
        diagnosis["StartupPromptVisible"] = "secret";
        try { SanitizeDiagnosis(diagnosis); throw new Exception("Non-boolean startup prompt accepted"); }
        catch (InvalidOperationException) { }
        diagnosis.Remove("StartupPromptVisible");
        diagnosis["ActivationState"] = "secret";
        diagnosis["CardKind"] = "secret";
        Check(!Json.Serialize(SanitizeDiagnosis(diagnosis)).Contains("secret"), "Doctor string fields are allowlisted");
        var buildHash = new string('a', 64);
        var bundle = "// UI build: 3.2.0 " + buildHash + "\n";
        var activeBuild = new Dictionary<string, object> { { "version", "3.2.0" }, { "hash", buildHash } };
        safe = SanitizeDiagnosis(diagnosis);
        DescribeUiBuild(safe, bundle, activeBuild, "3.2.0");
        Check((string)safe["HelperVersion"] == "3.2.0" && (string)safe["UiVersion"] == "3.2.0" &&
            (bool)safe["UiBuildMatches"], "Doctor verified the actual renderer build");
        activeBuild["hash"] = new string('b', 64);
        DescribeUiBuild(safe, bundle, activeBuild, "3.2.0");
        Check(!(bool)safe["UiBuildMatches"] && ((List<string>)safe["StageCodes"]).Contains("UI_BUILD_MISMATCH"), "Same-version mismatches are reported");
        activeBuild["version"] = "3.1.2";
        DescribeUiBuild(safe, bundle, activeBuild, "3.2.0");
        Check((string)safe["UiVersion"] == "3.1.2" && !(bool)safe["UiBuildMatches"], "Older renderer differs from the helper");
        activeBuild["version"] = "secret";
        DescribeUiBuild(safe, bundle, activeBuild, "3.2.0");
        Check(safe["UiVersion"] == null && safe["UiBuildMatches"] == null &&
            ((List<string>)safe["StageCodes"]).Contains("UI_BUILD_UNVERIFIED") && !Json.Serialize(safe).Contains("secret"),
            "Unverified metadata stays unverified and cannot leak arbitrary renderer data");
        diagnosis["Installed"] = "secret";
        try { SanitizeDiagnosis(diagnosis); throw new Exception("Non-boolean diagnosis accepted"); }
        catch (InvalidOperationException) { }
        var targetEvent = "{\"method\":\"Target.targetCreated\",\"params\":{\"targetInfo\":{\"targetId\":\"ABC123\",\"type\":\"page\",\"title\":\"Task title changed\",\"url\":\"app://-/index.html\"}}}";
        Check(TargetFromEvent(targetEvent, "ws://127.0.0.1:123/devtools/page/first").WebSocketDebuggerUrl == "ws://127.0.0.1:123/devtools/page/ABC123", "New Codex window event");
        Check(TargetFromEvent(targetEvent.Replace("app://-/index.html", "app://-/index.html?initialRoute=overlay"), "ws://127.0.0.1:123/devtools/page/first") == null, "Overlay target ignored");
        Check(!IsCodexPageUrl("app://-/index.html?initialRoute=%2Favatar-overlay"), "Encoded avatar overlay is excluded");
        Check(TargetFromEvent(targetEvent.Replace("app://-/index.html", "app://-/detached-window.html?initialRoute=task"), "ws://127.0.0.1:123/devtools/page/first") == null, "Detached target ignored");
        Check(TargetFromEvent(targetEvent.Replace("app://-/index.html", "https://example.com"), "ws://127.0.0.1:123/devtools/page/first") == null, "Unrelated target ignored");
        Check(TargetFromEvent(targetEvent.Replace("ABC123", "../unsafe"), "ws://127.0.0.1:123/devtools/page/first") == null, "Unsafe target ID ignored");
        LoginFingerprint = AccountFingerprint(LoadOfficialConfiguration().AccountId);
        TestRoot = TestUserProfile = TestNetworkRoot;
        var stop = new TaskCompletionSource<bool>();
        var background = RefreshBackgroundAsync(CurrentLogin, stop.Task);
        Check(LocalUsage.Scans == 1 && FetchCount == 1 && calibrations == 1, "No desktop: scan, fetch quota and calibrate");
        stop.SetResult(true);
        Check(background.Wait(2000), "Login changes interrupt the background delay");
        CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddMinutes(-2);
        SharedPayload(SessionScope, SessionGeneration, true);
        Check(FetchCount == 1, "Background reuses a recent desktop sample");
        CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddMinutes(-5);
        SharedPayload(SessionScope, SessionGeneration, true);
        Check(FetchCount == 2, "Stale desktop sample cannot suppress background history");
        FetchCount = 1;
        TestOnline = false;
        CachedPayloadExpiresAt = DateTimeOffset.MinValue;
        stop = new TaskCompletionSource<bool>();
        background = RefreshBackgroundAsync(CurrentLogin, stop.Task);
        stop.SetResult(true);
        Check(background.Wait(2000) && LocalUsage.Scans == 2 && FetchCount == 1, "Offline still scans without quota requests");
        TestOnline = true;
        Directory.CreateDirectory(TestNetworkRoot);
        using (var stream = new FileStream(Path.Combine(TestNetworkRoot, "wake.jsonl"), FileMode.CreateNew, FileAccess.Write, FileShare.ReadWrite))
        {
            LocalUsage.Idle = true;
            stop = new TaskCompletionSource<bool>();
            background = RefreshBackgroundAsync(CurrentLogin, stop.Task);
            Check(LocalUsage.Releases >= 1 && FetchCount == 1 && UsageSync.IdleSchedulers == 1, "Sleeping releases cache and suspends quota");
            var scans = LocalUsage.Scans;
            stream.WriteByte(10);
            stream.Flush(true);
            Check(SpinWait.SpinUntil(() => LocalUsage.Probes > 0, 5000) && LocalUsage.Scans == scans && FetchCount == 1,
                "Unrelated append probes only the changed file without reloading history");
            LocalUsage.Idle = false;
            stream.WriteByte(10);
            stream.Flush(true);
            Check(SpinWait.SpinUntil(() => FetchCount == 2, 5000), "Append to an open session wakes background quota");
            stop.SetResult(true);
            Check(background.Wait(2000), "Woken service exits on login change");
        }
        LocalUsage.Idle = LocalUsage.Blocked = true;
        TestOnline = false;
        stop = new TaskCompletionSource<bool>();
        var initialScans = LocalUsage.Scans;
        background = RefreshBackgroundAsync(CurrentLogin, stop.Task);
        LocalUsage.Blocked = false;
        Check(SpinWait.SpinUntil(() => LocalUsage.Scans >= initialScans + 4, 3000),
            "Unreadable history is rechecked without a file change or network connection");
        stop.SetResult(true);
        Check(background.Wait(2000), "Offline scan retry respects login cancellation");
        LocalUsage.Idle = false;
        TestOnline = true;
        File.Delete(Path.Combine(TestNetworkRoot, "wake.jsonl"));
        File.Delete(Path.Combine(TestNetworkRoot, "CodexUsageCard", "startup.log"));
        Directory.Delete(Path.Combine(TestNetworkRoot, "CodexUsageCard"));
        CachedPayloadExpiresAt = DateTimeOffset.MinValue;
        FetchCount = 0;
        var fetches = new List<Task>();
        for (int i = 0; i < 8; i++) fetches.Add(Task.Run(() => Check((int)SharedPayload(SessionScope, SessionGeneration)["value"] == 42, "Shared fetch result")));
        Task.WaitAll(fetches.ToArray());
        Check(FetchCount == 1, "Concurrent windows must share one HTTP request");
        Check(LastPlan["scope"] == SessionScope && LastPlan["plan"] == "pro", "Reference plan comes from the successful scoped official reply");
        SessionScope = "new-login";
        SharedPayload(SessionScope, SessionGeneration);
        Check(FetchCount == 2, "Login scope invalidates cached quota");
        try { SharedPayload("previous-login", SessionGeneration); throw new Exception("Old session fetched with new scope"); }
        catch (IOException) { }
        SessionGeneration++;
        try { SharedPayload(SessionScope, SessionGeneration - 1); throw new Exception("Stale generation fetched quota"); }
        catch (IOException) { }
        FetchLimited = true;
        SessionScope = "rate-limited-login";
        SharedPayload(SessionScope, SessionGeneration);
        CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(30);
        var retry = SharedPayload(SessionScope, SessionGeneration);
        Check(FetchCount == 3 && (int)retry["retryAfterSeconds"] <= 30, "Shared cooldown must not refetch or extend Retry-After");
        SessionGeneration++;
        retry = SharedPayload(SessionScope, SessionGeneration);
        Check(FetchCount == 3 && (int)retry["retryAfterSeconds"] <= 30,
            "Same-account configuration changes must preserve active Retry-After");
        FetchLimited = false;
        CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(-1);
        SharedPayload(SessionScope, SessionGeneration);
        SessionGeneration++;
        SharedPayload(SessionScope, SessionGeneration);
        Check(FetchCount == 5, "Successful payloads must remain generation-isolated");
        CachedPayload = null;
        var beforeAccountChange = FetchCount;
        CurrentAccountId = "account-b";
        Check((string)SharedPayload(SessionScope, SessionGeneration)["errorCode"] == "INVALID_RESPONSE" && FetchCount == beforeAccountChange,
            "Config changed before watcher dispatch must not fetch a different account under the old scope");
        CurrentAccountId = "account-a";
        CachedPayload = null;
        DuringFetch = InvalidateLogin;
        try { SharedPayload(SessionScope, SessionGeneration); throw new Exception("Stale in-flight response was published"); }
        catch (IOException) { }
        DuringFetch = null;
        var afterStaleSuccess = FetchCount;
        SharedPayload(SessionScope, SessionGeneration);
        Check(FetchCount == afterStaleSuccess + 1, "New session must not reuse a stale in-flight success");
        CachedPayload = null;
        FetchLimited = true;
        DuringFetch = InvalidateLogin;
        try { SharedPayload(SessionScope, SessionGeneration); throw new Exception("Stale in-flight cooldown was published"); }
        catch (IOException) { }
        DuringFetch = null;
        var afterStaleLimit = FetchCount;
        Check((string)SharedPayload(SessionScope, SessionGeneration)["errorCode"] == "RATE_LIMITED" && FetchCount == afterStaleLimit,
            "Same-account token rewrite during request must preserve Retry-After without another fetch");
        FetchLimited = false;
        CachedPayload = null;
        LoginMissing = true;
        var unavailable = SharedPayload(SessionScope, SessionGeneration);
        var network = (Dictionary<string, object>)unavailable["network"];
        Check((string)unavailable["errorCode"] == "AUTH_REQUIRED" && (string)network["NetworkMode"] == "unknown" &&
            (string)network["LastRequestError"] == "AUTH_REQUIRED" && ((string)network["NetworkCheckedAt"]).EndsWith("Z"),
            "Missing login exposes safe attempt diagnostics without inventing a selected route");
        var cachedNetwork = (Dictionary<string, object>)SharedPayload(SessionScope, SessionGeneration)["network"];
        Check((string)cachedNetwork["NetworkCheckedAt"] == (string)network["NetworkCheckedAt"], "Cached responses preserve original network attempt time");
        LoginMissing = false;
        CachedPayload = null;
        CheckFailureCooldowns();
        using (var pages = new PageSessions())
        {
            pages.Start(new CdpTarget { WebSocketDebuggerUrl = "ws://127.0.0.1:123/devtools/page/first" });
            Check(pages.Ready.Task.Wait(3000), "Initial page must attach");
            Check(BothPages.Wait(3000), "Created page must attach without polling");
            Check(ConnectedPages == 2, "Repeated target events must not duplicate connections");
            EndSecondPage.Set();
            Check(!ReleasePages.Wait(200), "A secondary disconnect must keep the first page connected");
            pages.Close();
            try { pages.Completion.Task.GetAwaiter().GetResult(); throw new Exception("Closed page group did not trigger rediscovery"); }
            catch (IOException) { }
        }
        var delay = 1;
        foreach (var expected in new[] { 2, 4, 8, 15, 15, 15 })
        {
            delay = NextRetry(delay);
            Check(delay == expected, "Retry backoff is not bounded");
        }
        TestRoot = Path.Combine(Path.GetTempPath(), "codex-native-regression-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(TestRoot);
        try
        {
            try { WatchLoginConfiguration(() => { }); throw new Exception("Login error was swallowed"); }
            catch (IOException error) { Check(Object.ReferenceEquals(error, LoginError), "Login error was replaced"); }
            try { LastWatcher.EnableRaisingEvents = true; throw new Exception("Watcher was not disposed"); }
            catch (ObjectDisposedException) { }
            CheckLoginRenames();
            CheckConfigurationRoot();
            var parentRoot = TestRoot;
            TestRoot = Path.Combine(parentRoot, "removed-before-watch");
            var closedWithoutRoot = false;
            using (var absent = WatchLoginConfiguration(() => closedWithoutRoot = true))
                Check(absent == null && closedWithoutRoot, "Removed config directory during watcher setup must close the unwatched session");
            TestRoot = parentRoot;
        }
        finally
        {
            if (LastWatcher != null) LastWatcher.Dispose();
            Directory.Delete(TestRoot);
        }
        using (var socket = new CdpSocket("synthetic")) {
            socket.PageState = new Dictionary<string, object> { { "needsData", true }, { "id", "nonce-7" } };
            Check(PageDataRequested(socket, out requestId) && requestId == "nonce-7", "Bootstrap preserves pending ID");
            socket.PageState["id"] = "nonce-8";
            PublishOfficialPayload(socket, requestId);
            Check(socket.LastExpression.EndsWith(",\"nonce-7\")"), "Late official reply must echo original ID");
            socket.PageState["id"] = "invalid_id";
            Check(!PageDataRequested(socket, out requestId), "Bootstrap rejects malformed ID");
            socket.PageState["id"] = null;
            Check(PageDataRequested(socket, out requestId) && requestId == null, "Legacy bootstrap supported");
            SendCommand(socket, "Runtime.evaluate", new Dictionary<string, object>());
            Thread.Sleep(IoDeadlineMilliseconds * 2);
            Check(!socket.Closed, "Completed command must cancel deadline");
            socket.Stall = true;
            var clock = Stopwatch.StartNew();
            try { SendCommand(socket, "Runtime.evaluate", new Dictionary<string, object>()); throw new Exception("Stalled command succeeded"); }
            catch (IOException) { }
            Check(socket.Closed && clock.ElapsedMilliseconds >= 100 && clock.ElapsedMilliseconds < 1000, "Stalled command closes socket within deadline");
        }
        CheckOfficialPlanTypes();
        CheckSlowBody();
        CheckDiscovery("success");
        CheckDiscovery("multiple");
        CheckDiscovery("fallback");
        CheckDiscovery("ipv6");
        Check(IsLocalCdpWebSocket("ws://127.0.0.1:1234/devtools/page/test", 1234) &&
            IsLocalCdpWebSocket("ws://[::1]:1234/devtools/page/test", 1234) &&
            !IsLocalCdpWebSocket("ws://127.0.0.1:1235/devtools/page/test", 1234) &&
            !IsLocalCdpWebSocket("ws://localhost:1234/devtools/page/test", 1234) &&
            !IsLocalCdpWebSocket("ws://127.0.0.2:1234/devtools/page/test", 1234) &&
            !IsLocalCdpWebSocket("ws://user@127.0.0.1:1234/devtools/page/test", 1234) &&
            !IsLocalCdpWebSocket("wss://127.0.0.1:1234/devtools/page/test", 1234),
            "Only the verified loopback endpoint may serve the page WebSocket");
        CheckDiscovery("headers");
        CheckDiscovery("body");
        CheckDiscovery("drip");
    }
    private static DateTimeOffset CheckRetry(Dictionary<string, object> reply, int seconds, string label)
    {
        var text = (string)reply["retryAt"];
        var at = DateTimeOffset.Parse(text, CultureInfo.InvariantCulture);
        var remaining = (int)reply["retryAfterSeconds"];
        Check(text.EndsWith("Z") && at == CachedPayloadExpiresAt, label + ": absolute UTC cutoff");
        Check(remaining >= seconds - 1 && remaining <= seconds, label + ": rounded remaining seconds");
        return at;
    }
    private static void CheckFailureCooldowns()
    {
        Directory.CreateDirectory(TestNetworkRoot);
        var configuration = Path.Combine(TestNetworkRoot, NetworkSettingsName);
        File.WriteAllText(configuration, "{\"version\":1,\"mode\":\"system\",\"source\":\"default\"}");
        SessionScope = "failure-backoff"; CurrentAccountId = "account-a";
        LoginFingerprint = AccountFingerprint(LoadOfficialConfiguration().AccountId);
        FetchError = "DNS_FAILED"; FetchLimited = false; FetchStatus = 0; CachedPayload = null;
        var before = FetchCount;
        var shared = new List<Task>();
        for (int i = 0; i < 8; i++) shared.Add(Task.Run(() => CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "Concurrent failure")));
        Task.WaitAll(shared.ToArray());
        Check(FetchCount == before + 1, "Concurrent failed windows share one HTTP request");
        foreach (var seconds in new[] { 120, 240, 480, 900, 900 })
        {
            CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(-1);
            CheckRetry(SharedPayload(SessionScope, SessionGeneration), seconds, "Consecutive transient failure");
        }
        var cutoff = DateTimeOffset.UtcNow.AddSeconds(23.4); CachedPayloadExpiresAt = cutoff;
        before = FetchCount;
        var replay = SharedPayload(SessionScope, SessionGeneration);
        Check(CheckRetry(replay, 24, "Remaining cooldown") == cutoff && FetchCount == before,
            "Cached failure neither fetches nor extends its deadline");
        Console.WriteLine("PASS shared failed requests, bounded 60/120/240/480/900 backoff and unchanged replay deadline");
        var previousGeneration = NetworkGeneration;
        var notified = 0;
        using (var change = new ManualResetEvent(false))
        using (var watcher = WatchNetworkConfiguration(generation => {
            if (generation > previousGeneration && Interlocked.Exchange(ref notified,1)==0) change.Set();
        }))
        {
            var replacement = configuration + ".tmp";
            File.WriteAllText(replacement, "{\"version\":1,\"mode\":\"system\",\"source\":\"explicit\"}");
            File.Replace(replacement, configuration, null);
            Check(change.WaitOne(3000), "Atomic configuration replacement wakes the live network watcher");
        }
        before = FetchCount;
        var reconfigured = SharedPayload(SessionScope, SessionGeneration);
        CheckRetry(reconfigured, 60, "Network change restarts local failure schedule");
        Check(FetchCount == before+1 && (int)reconfigured["networkGeneration"] == previousGeneration+1, "Changed settings immediately recover ordinary backoff exactly once");
        before = FetchCount;
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "Unchanged network settings");
        Check(FetchCount == before, "An unchanged settings stamp never makes a second request");

        CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(-1); FetchError = null;
        var success = SharedPayload(SessionScope, SessionGeneration);
        Check(!success.ContainsKey("retryAt") && !success.ContainsKey("retryAfterSeconds") && ConsecutivePayloadFailures == 0,
            "Success clears failed-request state");
        Check((CachedPayloadExpiresAt - DateTimeOffset.UtcNow).TotalSeconds <= 5 &&
            (CachedPayloadExpiresAt - DateTimeOffset.UtcNow).TotalSeconds > 4, "Success keeps five-second shared cache");
        before = FetchCount; SharedPayload(SessionScope, SessionGeneration);
        Check(FetchCount == before, "Warm success still shares HTTP");
        CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(-1); FetchError = "REQUEST_TIMEOUT";
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "First failure after success");
        Console.WriteLine("PASS success resets backoff and preserves five-second successful cache");

        CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(-1);
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 120, "Failure before credential repair");
        SessionGeneration++; before = FetchCount;
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "Same-account credential generation repair");
        Check(FetchCount == before + 1, "Credential repair releases ordinary failure cache");
        SessionScope = "failure-other-account"; CurrentAccountId = "account-b";
        LoginFingerprint = AccountFingerprint(LoadOfficialConfiguration().AccountId); before = FetchCount;
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "Another account");
        Check(FetchCount == before + 1, "Another account cannot inherit a failed request or backoff");
        Console.WriteLine("PASS ordinary failure recovery after credential generation and account isolation");

        foreach (var code in new[] { "AUTH_REQUIRED", "ACCESS_DENIED", "PROXY_AUTH_REQUIRED", "NETWORK_CONFIG_INVALID", "INVALID_RESPONSE" })
        {
            FetchError = code; CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(-1);
            CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "Nontransient failure " + code);
        }
        Console.WriteLine("PASS all nontransient failures also enforce the minimum shared cooldown");

        FetchError = null; FetchStatus = 429; FetchRetryAfter = "1"; SessionScope = "short-429";
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "Short server cooldown");
        cutoff = CachedPayloadExpiresAt; before = FetchCount; SessionGeneration++;
        Check(CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "Server cooldown after token rewrite") == cutoff && FetchCount == before,
            "Token repair cannot bypass or extend confirmed server cooldown");
        SessionScope = "default-429"; FetchRetryAfter = null;
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "429 without Retry-After");
        Console.WriteLine("PASS short/default 429 cooldowns and token rewrites retain the absolute cutoff");

        SessionScope = "seconds-503"; FetchStatus = 503; FetchRetryAfter = "180";
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 180, "503 seconds");
        cutoff = CachedPayloadExpiresAt; before = FetchCount; SessionGeneration++;
        Check(CheckRetry(SharedPayload(SessionScope, SessionGeneration), 180, "503 token rewrite") == cutoff && FetchCount == before,
            "503 confirmed server cutoff survives token rewrites");
        SessionScope = "date-503"; FetchRetryAfter = DateTimeOffset.UtcNow.AddMinutes(4).ToString("r");
        var date = DateTimeOffset.Parse(FetchRetryAfter, CultureInfo.InvariantCulture);
        var dated = SharedPayload(SessionScope, SessionGeneration);
        Check(Math.Abs((CheckRetry(dated, 240, "503 HTTP date") - date).TotalSeconds) < 1,
            "503 HTTP-date cutoff stays within rounding precision");
        File.WriteAllText(configuration, "{\"version\":1,\"mode\":\"system\",\"source\":\"default\"}");
        before = FetchCount;
        var preserved = SharedPayload(SessionScope, SessionGeneration);
        Check((string)dated["retryAt"] == (string)preserved["retryAt"] && FetchCount == before,
            "A changed network configuration preserves a confirmed 503 Retry-After deadline");
        File.Delete(configuration);
        Directory.Delete(TestNetworkRoot);
        SessionScope = "short-503"; FetchRetryAfter = "1";
        CheckRetry(SharedPayload(SessionScope, SessionGeneration), 60, "503 short server header");
        Console.WriteLine("PASS 503 seconds/date Retry-After, minimum delay and generation-preserved server cutoff");
        FetchStatus = 0; FetchRetryAfter = null; CachedPayload = null;
    }
__PRODUCTION__
}
'@
$harness = $harness.Replace('__BACKOFF__', $backoff).Replace('__PRODUCTION__', $production)
Add-Type -TypeDefinition $harness -ReferencedAssemblies System.dll, System.Core.dll, System.Management.dll, System.Security.dll, System.Web.Extensions.dll, System.Runtime.Serialization.dll, System.Xml.dll
[NativeHelperRegressions]::Run()
'Native helper regressions: 30 groups passed, 0 failed (bounded shared failure backoff, absolute deadlines, credential recovery, 429/503 server cooldown, watcher cleanup, login rename boundaries, CODEX_HOME isolation and directory events, official-only login and obsolete API markers, 6 discovery cases and loopback WebSocket validation, HTTP errors, console requests, diagnosis sanitization, invalid diagnosis, new window events, shared fetch/cache/cooldown, account change race and in-flight invalidation, strict quota number/window types, page session scheduling, console history replay, request IDs, bootstrap and reply correlation, CDP deadline, HTTP whole-body deadlines)'
