using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Globalization;
using System.Linq;
using System.Management;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Xml;
using Map = System.Collections.Generic.Dictionary<string, object>;

[assembly: System.Reflection.AssemblyInformationalVersion(CodexNativeQuotaPatch.ProductVersion)]
[assembly: System.Reflection.AssemblyFileVersion(CodexNativeQuotaPatch.ProductVersion + ".0")]

internal static class CodexNativeQuotaPatch
{
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer { MaxJsonLength = 16 * 1024 * 1024 }; } }
    private static string NativeScript;
    private static int NextCommandId;
    private const int IoDeadlineMilliseconds = 15000;
    internal const string ProductVersion = "3.2.19";
    private sealed class LoginSession
    {
        public readonly string Scope, AccountKey;
        public readonly int Generation;
        public LoginSession(string scope, string accountKey, int generation)
        {
            Scope = scope;
            AccountKey = accountKey;
            Generation = generation;
        }
    }
    private static readonly object LoginGate = new object();
    private static volatile LoginSession CurrentLogin = new LoginSession(Guid.NewGuid().ToString("N"), null, 0);
    private static void InvalidateLogin()
    {
        lock (LoginGate)
        {
            var login = CurrentLogin;
            CurrentLogin = new LoginSession(login.Scope, login.AccountKey, login.Generation + 1);
        }
    }
    private static int CachedPayloadGeneration;
    private static readonly object PayloadGate = new object();
    private static string CachedPayloadScope;
    private static Dictionary<string, object> CachedPayload;
    private static bool CachedServerCooldown;
    private static int ConsecutivePayloadFailures;
    private static string CachedNetworkStamp;
    private static int NetworkGeneration;
    private static volatile Dictionary<string, string> LastPlan;
    private static DateTimeOffset CachedPayloadExpiresAt;
    private static readonly HashSet<string> ObservedCodexRoots = new HashSet<string>();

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

    private static void PublishRelease(CdpSocket socket, string requestId, bool force)
    {
        if (!ValidRequestId(requestId)) return;
        var target = socket.Endpoint;
        var scope = socket.Scope;
        Task.Run(() => {
            var root = AppDomain.CurrentDomain.BaseDirectory;
            var payload = ReleaseUpdates.Check(root, DateTimeOffset.UtcNow, ReleaseUpdates.Fetch, force);
            payload["selfUpdate"] = SelfUpdates.ReadStatus(root);
            if (CurrentLogin != socket.Login) return;
            try
            {
                using (var reply = new CdpSocket(target))
                {
                    reply.Connect();
                    Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                        " && typeof globalThis.__codexQuotaUpdateRelease==='function') globalThis.__codexQuotaUpdateRelease(" +
                        Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
                }
            }
            catch { /* A page may close while the independent release check is running. */ }
        });
    }

    private static class ReleaseUpdates
    {
        private const string ReleaseRoot = "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v";
        private const string Endpoint = "https://api.github.com/repos/DrFanghaiz/codex-usage-card/releases/latest";
        private const int MaximumResponse = 262144;
        private static readonly object Gate = new object();

        public static bool ValidVersion(string text)
        {
            Version version;
            return text != null && text.Length <= 32 && Regex.IsMatch(text, @"\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z") &&
                Version.TryParse(text, out version) && version.Revision == -1;
        }

        private static DateTimeOffset? Stamp(object value, DateTimeOffset now)
        {
            DateTimeOffset stamp;
            return value is string && DateTimeOffset.TryParseExact((string)value, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out stamp) &&
                stamp <= now.AddMinutes(5) ? (DateTimeOffset?)stamp : null;
        }

        private static Dictionary<string, object> Empty()
        {
            return new Dictionary<string, object> { { "currentVersion", ProductVersion }, { "latestVersion", null }, { "releaseUrl", null },
                { "lastSuccessAt", null }, { "lastAttemptAt", null }, { "errorCode", null } };
        }

        private static Dictionary<string, object> Load(string path, DateTimeOffset now)
        {
            var state = Empty();
            if (!File.Exists(path)) return state;
            if (new FileInfo(path).Length > MaximumResponse) return state;
            Dictionary<string, object> saved;
            try { saved = Json.DeserializeObject(File.ReadAllText(path, Encoding.UTF8)) as Dictionary<string, object>; }
            catch (ArgumentException) { return state; }
            catch (InvalidOperationException) { return state; }
            if (saved == null) return state;
            foreach (var key in new[] { "lastAttemptAt", "lastSuccessAt" })
            {
                object raw;
                var stamp = saved.TryGetValue(key, out raw) ? Stamp(raw, now) : null;
                if (stamp.HasValue) state[key] = stamp.Value.ToString("o", CultureInfo.InvariantCulture);
            }
            var version = StringValue(saved, "latestVersion");
            if (state["lastSuccessAt"] != null && ValidVersion(version) && StringValue(saved, "releaseUrl") == ReleaseRoot + version)
            {
                state["latestVersion"] = version; state["releaseUrl"] = ReleaseRoot + version;
            }
            else state["lastSuccessAt"] = null;
            var errorCode = StringValue(saved, "errorCode");
            if (errorCode == "UPDATE_CHECK_FAILED" || errorCode == "UPDATE_OFFLINE") state["errorCode"] = errorCode;
            return state;
        }

        private static TimeSpan RetryDelay(Dictionary<string, object> state)
        {
            return TimeSpan.FromMinutes(StringValue(state, "errorCode") == "UPDATE_OFFLINE" ? 15 : 1440);
        }

        public static void Save(string path, Dictionary<string, object> state)
        {
            var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllText(temporary, Json.Serialize(state), new UTF8Encoding(false));
                if (File.Exists(path)) File.Replace(temporary, path, null); else File.Move(temporary, path);
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
        }

        public static Dictionary<string, object> Parse(Dictionary<string, object> release)
        {
            object draft, prerelease;
            var tag = release == null ? null : StringValue(release, "tag_name");
            var version = tag != null && tag.StartsWith("v", StringComparison.Ordinal) ? tag.Substring(1) : null;
            if (release == null || !release.TryGetValue("draft", out draft) || !(draft is bool) || (bool)draft ||
                !release.TryGetValue("prerelease", out prerelease) || !(prerelease is bool) || (bool)prerelease ||
                !ValidVersion(version) || StringValue(release, "html_url") != ReleaseRoot + version)
                throw new InvalidDataException("Invalid stable release");
            return new Dictionary<string, object> { { "latestVersion", version }, { "releaseUrl", ReleaseRoot + version } };
        }

        public static Dictionary<string, object> Fetch()
        {
            var request = (HttpWebRequest)WebRequest.Create(Endpoint);
            request.Method = "GET"; request.AllowAutoRedirect = false;
            request.Proxy = SettingsProxy(ReadNetworkSettings(), null);
            request.Timeout = 10000; request.ReadWriteTimeout = 10000;
            request.UserAgent = "CodexUsageCard/" + ProductVersion;
            request.Accept = "application/vnd.github+json";
            request.Headers["X-GitHub-Api-Version"] = "2022-11-28";
            request.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
            using (deadline.Token.Register(request.Abort))
            using (var response = (HttpWebResponse)request.GetResponse())
            using (var reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
            {
                if (response.StatusCode != HttpStatusCode.OK) throw new InvalidDataException("Release request failed");
                var buffer = new char[4096]; var text = new StringBuilder(); int count;
                while ((count = reader.Read(buffer, 0, buffer.Length)) > 0)
                {
                    if (text.Length + count > MaximumResponse) throw new InvalidDataException("Release response too large");
                    text.Append(buffer, 0, count);
                }
                return Json.DeserializeObject(text.ToString()) as Dictionary<string, object>;
            }
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch)
        {
            return Check(root, now, fetch, false);
        }

        public static bool IsConfirmed(string root, string version)
        {
            return StringValue(Load(Path.Combine(root, "release-state.json"), DateTimeOffset.UtcNow), "latestVersion") == version;
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch, bool force)
        {
            lock (Gate)
            {
                var path = Path.Combine(root, "release-state.json");
                var state = Empty();
                try
                {
                    state = Load(path, now);
                    var attempt = Stamp(state["lastAttemptAt"], now);
                    if (!attempt.HasValue || now >= attempt.Value + (force ? TimeSpan.FromSeconds(10) : RetryDelay(state)))
                    {
                        state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                        state["errorCode"] = "UPDATE_CHECK_FAILED";
                        // Persist the attempt before HTTP so restarts respect the release check deadline.
                        Save(path, state);
                        try
                        {
                            var release = Parse(fetch());
                            var successful = new Dictionary<string, object>(state);
                            successful["latestVersion"] = release["latestVersion"]; successful["releaseUrl"] = release["releaseUrl"];
                            successful["lastSuccessAt"] = now.ToString("o", CultureInfo.InvariantCulture); successful["errorCode"] = null;
                            Save(path, successful); state = successful;
                        }
                        catch (WebException error)
                        {
                            if (error.Response != null || (error.Status != WebExceptionStatus.NameResolutionFailure &&
                                error.Status != WebExceptionStatus.ConnectFailure && error.Status != WebExceptionStatus.Timeout)) throw;
                            var offline = new Dictionary<string, object>(state);
                            offline["errorCode"] = "UPDATE_OFFLINE";
                            Save(path, offline); state = offline;
                        }
                    }
                }
                catch (Exception error)
                {
                    if (!(error is WebException || error is IOException || error is UnauthorizedAccessException ||
                        error is ArgumentException || error is FormatException || error is InvalidOperationException || error is CryptographicException ||
                        error is System.Security.SecurityException || error is NetworkConfigurationException)) throw;
                    state["errorCode"] = "UPDATE_CHECK_FAILED";
                    if (state["lastAttemptAt"] == null) state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                }
                state["nextCheckAt"] = ((Stamp(state["lastAttemptAt"], now) ?? now) + RetryDelay(state)).ToString("o", CultureInfo.InvariantCulture);
                return state;
            }
        }
    }

    private static void PublishLocalUsage(CdpSocket socket, string requestId, Dictionary<string, object> range, bool sparkbar = false)
    {
        var start = range == null ? null : StringValue(range, "start");
        var end = range == null ? null : StringValue(range, "end");
        if (sparkbar)
        {
            DateTime first, last;
            if (!DateTime.TryParseExact(start, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out first) ||
                !DateTime.TryParseExact(end, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out last) ||
                (last - first).Days != 4) return;
        }
        var intervalStart = !sparkbar && range != null && range.ContainsKey("intervalStart") ? StringValue(range, "intervalStart") : null;
        var intervalEnd = !sparkbar && range != null && range.ContainsKey("intervalEnd") ? StringValue(range, "intervalEnd") : null;
        var timeZone = range != null && range.ContainsKey("timeZone") ? StringValue(range, "timeZone") : null;
        var referencePlan = range == null ? "" : StringValue(range, "referencePlan");
        var proTier = ReferencePlans.Tier(referencePlan);
        var target = socket.Endpoint;
        var scope = socket.Scope;
        var accountKey = socket.Login.AccountKey;
        object saveFlag, refreshFlag;
        var savePlan = !sparkbar && range != null && range.TryGetValue("saveReferencePlan", out saveFlag) && saveFlag is bool && (bool)saveFlag;
        var refreshRef = !sparkbar && range != null && range.TryGetValue("refreshReference", out refreshFlag) && refreshFlag is bool && (bool)refreshFlag;
        var saveFailed = false;
        if (savePlan)
        {
            try
            {
                if (CurrentLogin != socket.Login || accountKey == null) throw new IOException("Login session changed");
                ReferencePlans.Write(AppDomain.CurrentDomain.BaseDirectory, accountKey, referencePlan);
            }
            catch { saveFailed = true; }
        }
        Task.Run(() => {
            Dictionary<string, object> payload;
            try
            {
                if (refreshRef && accountKey != null) ModelDialReferences.RefreshNow(AppDomain.CurrentDomain.BaseDirectory);
                payload = LocalUsage.Read(ConfigurationRoot(), start, end, DateTimeOffset.UtcNow, intervalStart, intervalEnd,
                    localOnly: accountKey == null, timeZone: timeZone, accountKey: accountKey);
                var official = LastPlan;
                var planName = official != null && official["scope"] == scope ? official["plan"] : "";
                if (accountKey != null) payload["reference"] = ModelDialReferences.Snapshot(planName, proTier);
                if (!sparkbar && accountKey != null && payload.ContainsKey("interval"))
                {
                    var interval = (Dictionary<string, object>)payload["interval"];
                    var root = AppDomain.CurrentDomain.BaseDirectory;
                    var from = DateTimeOffset.Parse(intervalStart, CultureInfo.InvariantCulture);
                    var to = DateTimeOffset.Parse(intervalEnd, CultureInfo.InvariantCulture);
                    interval["account"] = RecentUsage.Read(root, accountKey, from, to);
                    if (CurrentLogin == socket.Login)
                        UsageSync.AttachInterval(root, ConfigurationRoot(), accountKey, interval, from, to, () => CurrentLogin == socket.Login);
                }
            }
            catch (ArgumentException) { payload = new Dictionary<string, object> { { "errorCode", "INVALID_RANGE" } }; }
            catch { payload = new Dictionary<string, object> { { "errorCode", "LOCAL_USAGE_UNAVAILABLE" } }; }
            if (savePlan) payload["referencePlanSaved"] = !saveFailed;
            if (saveFailed) payload["referencePlanSaveError"] = true;
            if (CurrentLogin != socket.Login) return;
            try
            {
                // The disk scan and its reply use a separate CDP connection, leaving official requests responsive.
                using (var reply = new CdpSocket(target))
                {
                    reply.Connect();
                    Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                        " && typeof globalThis.__codexQuotaUpdateLocalUsage==='function') globalThis.__codexQuotaUpdateLocalUsage(" +
                        Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
                }
            }
            catch { /* The requesting page may have closed; no disk data or error detail leaves the helper. */ }
        });
    }

    private static void PublishTurnUsage(CdpSocket socket, string requestId, Dictionary<string, object> query)
    {
        object raw;
        var values = query != null && query.TryGetValue("turnIds", out raw) ? raw as object[] : null;
        var ids = values == null ? null : values.Select(value => value as string).ToArray();
        var anchors = query != null && query.TryGetValue("conversationTurnIds", out raw) ? raw as object[] : null;
        var conversationIds = anchors == null ? null : anchors.Select(value => value as string).ToArray();
        var plan = query == null ? "" : StringValue(query, "referencePlan");
        var tier = ReferencePlans.Tier(plan);
        var target = socket.Endpoint; var scope = socket.Scope;
        var localOnly = socket.Login.AccountKey == null;
        Task.Run(() => {
            Dictionary<string, object> payload;
            try
            {
                if ((ids == null) == (conversationIds == null)) throw new ArgumentException("Expected one usage scope");
                payload = LocalUsage.Read(ConfigurationRoot(), "2022-01-01", null, DateTimeOffset.UtcNow, null, null, ids, conversationIds, localOnly);
                var official = LastPlan;
                var planName = official != null && official["scope"] == scope ? official["plan"] : "";
                if (!localOnly) payload["reference"] = ModelDialReferences.Snapshot(planName, tier);
            }
            catch (ArgumentException) { payload = new Dictionary<string, object> { { "errorCode", "INVALID_RANGE" } }; }
            catch { payload = new Dictionary<string, object> { { "errorCode", "LOCAL_USAGE_UNAVAILABLE" } }; }
            if (CurrentLogin != socket.Login) return;
            try
            {
                using (var reply = new CdpSocket(target))
                {
                    reply.Connect();
                    Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                        " && typeof globalThis.__codexQuotaUpdateTurnUsage==='function') globalThis.__codexQuotaUpdateTurnUsage(" +
                        Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
                }
            }
            catch { /* The requesting page may have closed. */ }
        });
    }

    private static void PublishSelfUpdate(CdpSocket socket, string requestId, string version)
    {
        if (!ValidRequestId(requestId) || !ReleaseUpdates.ValidVersion(version)) return;
        void Send(Map payload)
        {
            if (CurrentLogin != socket.Login) return;
            try
            {
                using (var reply = new CdpSocket(socket.Endpoint))
                {
                    reply.Connect();
                    Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
                        " && typeof globalThis.__codexQuotaUpdateSelfUpdate==='function') globalThis.__codexQuotaUpdateSelfUpdate(" +
                        Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
                }
            }
            catch { /* The update continues if the requesting page closes. */ }
        }

        // SelfUpdates emits on a single worker. Queue in order without waiting on CDP in the download loop.
        Task sent = Task.CompletedTask;
        Task.Run(() => SelfUpdates.Run(AppDomain.CurrentDomain.BaseDirectory, version,
            payload => sent = sent.ContinueWith(_ => Send(payload), TaskScheduler.Default),
            ReleaseUpdates.Fetch, () => SettingsProxy(ReadNetworkSettings(), null), SelfUpdates.Launch));
    }

    private static class SelfUpdates
    {
        private const string StatusName = "self-update-status.json";
        private const string StagingPrefix = "codex-usage-card-self-update-";
        private const string InstallerMutex = @"Local\CodexUsageCard.SelfUpdateInstaller";
        private const string Repository = "/DrFanghaiz/codex-usage-card";
        private const string ArchiveName = "codex-usage-card.skill.zip";
        private static int running;

        private sealed class Rejected : Exception
        {
            public Rejected(string code) : base(code) { }
        }

        public static void Run(string runtime, string target, Action<Map> publish, Func<Map> fetch,
            Func<IWebProxy> readProxy, Action<string, string, string, Action<Map>> install, Uri loopback = null)
        {
            if (Interlocked.CompareExchange(ref running, 1, 0) != 0)
            {
                publish(Failure(target, "SELF_UPDATE_IN_PROGRESS"));
                return;
            }

            string staging = null;
            var failureCode = "SELF_UPDATE_DOWNLOAD_FAILED";
            try
            {
                var directory = new DirectoryInfo(runtime.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                var root = directory.Parent;
                if (root == null || !String.Equals(directory.Name, "native-patch", StringComparison.OrdinalIgnoreCase))
                    throw new Rejected("SELF_UPDATE_DEV_CHECKOUT");
                for (var folder = directory; folder != null; folder = folder.Parent)
                {
                    var git = Path.Combine(folder.FullName, ".git");
                    if (File.Exists(git) || Directory.Exists(git)) throw new Rejected("SELF_UPDATE_DEV_CHECKOUT");
                }
                if (!ReleaseUpdates.ValidVersion(target) || new Version(target).CompareTo(new Version(ProductVersion)) <= 0)
                    throw new Rejected("SELF_UPDATE_INVALID_VERSION");
                if (InstallerRunning()) throw new Rejected("SELF_UPDATE_IN_PROGRESS");

                publish(Progress(target, "checking"));
                if (!ReleaseUpdates.IsConfirmed(runtime, target))
                {
                    Map release;
                    try { release = ReleaseUpdates.Parse(fetch()); }
                    catch (InvalidDataException) { throw new Rejected("SELF_UPDATE_UNCONFIRMED_RELEASE"); }
                    if (StringValue(release, "latestVersion") != target) throw new Rejected("SELF_UPDATE_UNCONFIRMED_RELEASE");
                }

                var proxy = readProxy();
                staging = Path.Combine(Path.GetTempPath(), StagingPrefix + Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(staging);
                var installer = Path.Combine(staging, "install.ps1");
                var archive = Path.Combine(staging, ArchiveName);
                publish(Progress(target, "downloading"));
                Download(new Uri("https://raw.githubusercontent.com" + Repository + "/v" + target + "/install.ps1"), installer,
                    256 * 1024, IoDeadlineMilliseconds, 0, proxy, loopback);
                var script = File.ReadAllText(installer, Encoding.UTF8);
                var digest = Pin(script, "expectedSha256");
                if (Pin(script, "releaseTag") != "v" + target || digest == null || !Regex.IsMatch(digest, @"\A[0-9a-fA-F]{64}\z"))
                    throw new Rejected("SELF_UPDATE_INVALID_INSTALLER");

                Download(new Uri("https://github.com" + Repository + "/releases/download/v" + target + "/" + ArchiveName), archive,
                    50 * 1024 * 1024, 90000, 5, proxy, loopback, (received, total, finished) =>
                    {
                        var percent = finished ? 75 : total > 0 ? 15 + (int)(60 * received / total) : 15;
                        publish(Progress(target, "downloading", percent, received, total));
                    });
                publish(Progress(target, "verifying"));
                using (var hash = SHA256.Create())
                using (var stream = File.OpenRead(archive))
                    if (!String.Equals(BitConverter.ToString(hash.ComputeHash(stream)).Replace("-", ""), digest, StringComparison.OrdinalIgnoreCase))
                        throw new Rejected("SELF_UPDATE_HASH_MISMATCH");

                failureCode = "SELF_UPDATE_INSTALL_FAILED";
                publish(Progress(target, "installing"));
                install(staging, root.FullName, target, publish);
            }
            catch (Rejected error) { publish(Failure(target, error.Message)); }
            catch (Exception error) when (error is WebException || error is IOException || error is UnauthorizedAccessException ||
                error is CryptographicException || error is NetworkConfigurationException || error is System.Security.SecurityException ||
                error is ArgumentException || error is FormatException || error is InvalidOperationException)
            {
                var webError = error as WebException;
                if (webError != null && webError.Response != null) webError.Response.Dispose();
                publish(Failure(target, failureCode));
            }
            finally
            {
                try { if (staging != null && Directory.Exists(staging)) Directory.Delete(staging, true); }
                finally { Volatile.Write(ref running, 0); }
            }
        }

        private static string Pin(string script, string name)
        {
            var assignments = Regex.Matches(script, @"^[ \t]*\$" + name + @"[ \t]*=.*$", RegexOptions.IgnoreCase | RegexOptions.Multiline);
            if (assignments.Count != 1) return null;
            var value = Regex.Match(assignments[0].Value, "=[ \\t]*(['\"])([^'\"\\r\\n]+)\\1[ \\t]*\\r?$");
            return value.Success ? value.Groups[2].Value : null;
        }

        private static bool Trusted(Uri uri, Uri loopback)
        {
            if (uri.UserInfo.Length != 0) return false;
            if (loopback != null)
                return uri.IsLoopback && uri.GetLeftPart(UriPartial.Authority) == loopback.GetLeftPart(UriPartial.Authority);
            var host = uri.IdnHost;
            return uri.Scheme == Uri.UriSchemeHttps && uri.IsDefaultPort &&
                (host == "github.com" || host == "raw.githubusercontent.com" || host.EndsWith(".githubusercontent.com", StringComparison.Ordinal));
        }

        private static void Download(Uri uri, string path, int limit, int timeout, int redirects, IWebProxy proxy, Uri loopback,
            Action<long, long, bool> report = null)
        {
            if (loopback != null) uri = new Uri(loopback, uri.PathAndQuery);
            using (var deadline = new CancellationTokenSource(timeout))
            {
                for (int hop = 0; ; hop++)
                {
                    if (!Trusted(uri, loopback)) throw new Rejected("SELF_UPDATE_UNTRUSTED_HOST");
                    var request = (HttpWebRequest)WebRequest.Create(uri);
                    request.AllowAutoRedirect = false;
                    request.Proxy = proxy;
                    request.UserAgent = "CodexUsageCard/" + ProductVersion;
                    request.Timeout = IoDeadlineMilliseconds;
                    request.ReadWriteTimeout = IoDeadlineMilliseconds;
                    using (deadline.Token.Register(request.Abort))
                    using (var response = (HttpWebResponse)request.GetResponse())
                    {
                        var status = (int)response.StatusCode;
                        if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308)
                        {
                            var location = response.Headers["Location"];
                            Uri next;
                            if (String.IsNullOrWhiteSpace(location) || !Uri.TryCreate(uri, location, out next) || !Trusted(next, loopback))
                                throw new Rejected("SELF_UPDATE_UNTRUSTED_HOST");
                            if (hop >= redirects) throw new Rejected(redirects == 0 ? "SELF_UPDATE_INVALID_INSTALLER" : "SELF_UPDATE_DOWNLOAD_FAILED");
                            uri = next;
                            continue;
                        }
                        if (status != 200 || response.ContentLength > limit)
                            throw new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                        using (var source = response.GetResponseStream())
                        using (var output = new FileStream(path, FileMode.CreateNew))
                        {
                            var buffer = new byte[16384];
                            var total = response.ContentLength;
                            long received = 0, last = 0;
                            var elapsed = Stopwatch.StartNew();
                            int count;
                            while ((count = source.Read(buffer, 0, buffer.Length)) != 0)
                            {
                                received += count;
                                if (received > limit) throw new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                                output.Write(buffer, 0, count);
                                if (report != null && received != total && (elapsed.ElapsedMilliseconds >= 120 ||
                                    (total > 0 ? (received - last) * 100 >= total * 15 : last == 0)))
                                {
                                    report(received, total, false);
                                    last = received;
                                    elapsed.Restart();
                                }
                            }
                            if (total >= 0 && received != total) throw new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                            report?.Invoke(received, total, true);
                        }
                        return;
                    }
                }
            }
        }

        private static bool InstallerRunning()
        {
            Mutex mutex;
            if (!Mutex.TryOpenExisting(InstallerMutex, out mutex)) return false;
            mutex.Dispose();
            return true;
        }

        private static Map Progress(string target, string stage, int? progress = null, long? receivedBytes = null, long totalBytes = 0)
        {
            var percent = progress ?? (stage == "checking" ? 8 : stage == "downloading" ? 12 : stage == "verifying" ? 82 : 90);
            var payload = new Map { { "status", stage }, { "stage", stage }, { "targetVersion", target }, { "progress", percent } };
            if (receivedBytes.HasValue) payload["receivedBytes"] = receivedBytes.Value;
            if (totalBytes > 0) payload["totalBytes"] = totalBytes;
            return payload;
        }

        private static Map Failure(string target, string code)
        {
            return new Map { { "status", "failed" }, { "targetVersion", target }, { "errorCode", code },
                { "completedAt", DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture) } };
        }

        public static Map ReadStatus(string runtime)
        {
            var path = Path.Combine(runtime, StatusName);
            try
            {
                Map saved;
                using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                using (var reader = new StreamReader(stream, Encoding.UTF8))
                {
                    if (stream.Length > 4096) return null;
                    saved = Json.DeserializeObject(reader.ReadToEnd()) as Map;
                }
                if (saved == null) return null;
                var target = StringValue(saved, "targetVersion");
                var status = StringValue(saved, "status");
                if (!ReleaseUpdates.ValidVersion(target)) return null;
                DateTimeOffset completed;
                var timestamp = StringValue(saved, status == "installing" ? "startedAt" : "completedAt");
                if (!DateTimeOffset.TryParseExact(timestamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out completed)) return null;
                if (status == "installing" && (Volatile.Read(ref running) != 0 || InstallerRunning())) return Progress(target, "installing");
                if (status != "succeeded" && status != "failed" && status != "installing") return null;
                var result = new Map { { "status", status == "succeeded" ? status : "failed" }, { "targetVersion", target },
                    { "completedAt", timestamp }, { "errorCode", status == "succeeded" ? null : "SELF_UPDATE_INSTALL_FAILED" } };
                if (status == "succeeded") result["progress"] = 100;
                return result;
            }
            catch (Exception error) when (error is IOException || error is UnauthorizedAccessException ||
                error is ArgumentException || error is InvalidOperationException) { return null; }
        }

        public static void Launch(string staging, string root, string target, Action<Map> publish)
        {
            var runtime = Path.Combine(root, "native-patch");
            var path = Path.Combine(runtime, StatusName);
            var runner = Path.Combine(staging, "run-update.ps1");
            try
            {
                using (var self = Process.GetCurrentProcess())
                    File.WriteAllText(runner, "$installRoot = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" +
                        Convert.ToBase64String(Encoding.UTF8.GetBytes(root)) + "'))\r\n$target = '" + target +
                        "'\r\n$ownerId = " + self.Id.ToString(CultureInfo.InvariantCulture) +
                        "\r\n$ownerTicks = " + self.StartTime.ToUniversalTime().Ticks.ToString(CultureInfo.InvariantCulture) + "\r\n" + Runner,
                        new UTF8Encoding(true));
                var pending = Progress(target, "installing");
                pending.Remove("progress"); // Persist the original handoff schema.
                pending["startedAt"] = DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture);
                ReleaseUpdates.Save(path, pending);
                using (var process = Process.Start(new ProcessStartInfo
                {
                    FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"),
                    Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + runner + "\"",
                    WorkingDirectory = root, UseShellExecute = false, CreateNoWindow = true, WindowStyle = ProcessWindowStyle.Hidden
                }))
                {
                    if (!process.WaitForExit(600)) process.WaitForExit();
                    var status = ReadStatus(runtime);
                    if (status != null && StringValue(status, "status") == (process.ExitCode == 0 ? "succeeded" : "failed"))
                    {
                        publish(status);
                        return;
                    }
                }
            }
            catch (Exception error) when (error is IOException || error is UnauthorizedAccessException ||
                error is Win32Exception || error is InvalidOperationException)
            {
                // The terminal code deliberately excludes script output, which can contain paths and proxy settings.
            }
            var failed = Failure(target, "SELF_UPDATE_INSTALL_FAILED");
            failed["message"] = "Installation failed.";
            ReleaseUpdates.Save(path, failed);
            publish(failed);
        }

        private const string Runner = @"
$ErrorActionPreference = 'Stop'
$runtime = Join-Path $installRoot 'native-patch'
$helper = Join-Path $runtime 'CodexNativeQuotaPatch.next.exe'
$statusPath = Join-Path $runtime 'self-update-status.json'
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$staging = [IO.Path]::GetFullPath($PSScriptRoot)
if ([IO.Path]::GetDirectoryName($staging) -ine $temp -or
    [IO.Path]::GetFileName($staging) -cnotmatch '\Acodex-usage-card-self-update-[0-9a-f]{32}\z') { exit 1 }
$created = $false
$mutex = [Threading.Mutex]::new($true, 'Local\CodexUsageCard.SelfUpdateInstaller', [ref]$created)
$status = 'failed'
$owner = $null
try {
  if (-not $created) { throw 'Another installer is running.' }
  $task = Get-ScheduledTask -TaskPath '\' -TaskName 'Codex Usage Card' -ErrorAction SilentlyContinue
  $action = if ($task.Actions.Count -eq 1) { $task.Actions[0] }
  $registered = $action -and $action.Execute -ieq $helper -and
    $action.WorkingDirectory -ieq $runtime -and [string]::IsNullOrWhiteSpace($action.Arguments)
  $owner = Get-Process -Id $ownerId -ErrorAction SilentlyContinue
  if ($owner -and -not $owner.HasExited) {
    if ($owner.Handle -eq [IntPtr]::Zero -or $owner.StartTime.ToUniversalTime().Ticks -ne $ownerTicks -or
        $owner.MainModule.FileName -ine $helper) { throw 'Helper process identity changed.' }
    if (-not $registered) {
      $owner.Kill()
      if (-not $owner.WaitForExit(5000)) { throw 'Helper did not exit.' }
    }
  }
  $install = @{ ArchivePath = (Join-Path $staging 'codex-usage-card.skill.zip'); InstallRoot = $installRoot; SkipTaskRegistration = (-not $registered) }
  & (Join-Path $staging 'install.ps1') @install | Out-Null
  if (-not $registered) { Start-Process -FilePath $helper -WorkingDirectory $runtime -WindowStyle Hidden }
  $status = 'succeeded'
} finally {
  try {
    if ($created) {
      $errorCode = if ($status -eq 'failed') { 'SELF_UPDATE_INSTALL_FAILED' }
      $message = if ($errorCode) { 'Installation failed.' } else { 'Update installed.' }
      $result = @{
        status = $status; targetVersion = $target; completedAt = [DateTimeOffset]::UtcNow.ToString('o')
        errorCode = $errorCode; message = $message
      }
      $temporary = $statusPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
      try {
        [IO.File]::WriteAllText($temporary, ($result | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($statusPath)) { [IO.File]::Replace($temporary, $statusPath, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $statusPath) }
      } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
    }
  } finally {
    try {
      if ($owner -and $owner.HasExited -and $status -eq 'failed' -and [IO.File]::Exists($helper)) {
        Start-Process -FilePath $helper -WorkingDirectory $runtime -WindowStyle Hidden
      }
    } finally {
      if ($owner) { $owner.Dispose() }
      if ($created) { $mutex.ReleaseMutex() }
      $mutex.Dispose()
      Remove-Item -LiteralPath $staging -Recurse -Force
    }
  }
}
";
    }

    private static bool IsRequestFromMainPage(CdpSocket socket, int contextId)
    {
        try
        {
            // The console also receives messages from embedded previews.
            var origin = SendCommand(socket, "Runtime.evaluate", new Map { { "contextId", contextId },
                { "expression", "this===this.top?this.location.href:null" }, { "returnByValue", true } });
            object remote;
            return origin.TryGetValue("result", out remote) && remote is Map && IsCodexPageUrl(StringValue((Map)remote, "value"));
        }
        catch (InvalidOperationException) { return false; }
    }

    private static bool ReadSyncQuery(CdpSocket socket, ConsoleRequest request)
    {
        try
        {
            if (!IsRequestFromMainPage(socket, request.ContextId)) return false;
            object remote;
            var read = SendCommand(socket, "Runtime.evaluate", new Map { { "contextId", request.ContextId },
                { "expression", "globalThis.__codexQuotaTakeSyncRequest?.(" + Json.Serialize(request.Id) + ")" }, { "returnByValue", true } });
            var text = read.TryGetValue("result", out remote) && remote is Map ? StringValue((Map)remote, "value") : null;
            if (text == null || text.Length > 512 * 1024) return false;
            request.Query = Json.DeserializeObject(text) as Map;
            return request.Query != null;
        }
        catch (InvalidOperationException) { return false; }
        catch (ArgumentException) { return false; }
    }

    private static void PublishSyncSettings(CdpSocket socket, ConsoleRequest request)
    {
        var login = socket.Login;
        if (CurrentLogin != login) return;
        var result = UsageSync.Handle(AppDomain.CurrentDomain.BaseDirectory, ConfigurationRoot(), login.AccountKey, request.Query, () => CurrentLogin == login);
        if (CurrentLogin == login)
            Evaluate(socket, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(login.Scope) +
                ")globalThis.__codexQuotaUpdateSync?.(" + Json.Serialize(result) + "," + Json.Serialize(request.Id) + ")");
    }

    private static class UsageSync
    {
        private const string InvitePrefix = "codexbar-sync://v1/";
        private const int MaxPlaintext = 2 * 1024 * 1024;
        private const long MaxCount = 9007199254740991L;
        private const int DefaultSyncIntervalMinutes = 5;
        private static readonly int[] AllowedSyncIntervals = new[] { 0, 2, 5, 15, 30 };
        private static readonly DateTimeOffset Epoch = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
        private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
        private static readonly object StoreGate = new object();
        private static readonly Dictionary<string, object> Operations = new Dictionary<string, object>();
        private static readonly HashSet<string> Background = new HashSet<string>();
        private static readonly Dictionary<string, Map> Caches = new Dictionary<string, Map>();
        private static readonly Dictionary<string, Action> Schedulers = new Dictionary<string, Action>(StringComparer.Ordinal);

        private sealed class SyncError : Exception
        {
            public readonly string Code;
            public SyncError(string code) { Code = code; }
        }
        private static string ErrorCode(Exception error)
        {
            return error is SyncError ? ((SyncError)error).Code : "SYNC_NETWORK_ERROR";
        }
        private static object Field(Map map, string name)
        {
            object value;
            return map != null && map.TryGetValue(name, out value) ? value : null;
        }
        private static string Str(Map map, string name) { return Field(map, name) as string; }
        private static object[] ArrayField(Map map, string name) { return Field(map, name) as object[] ?? new object[0]; }
        private static string AccountHash(string key)
        {
            if (key == null || !Regex.IsMatch(key, @"\A[A-Za-z0-9+/]{43}=\z")) throw new SyncError("SYNC_ACCOUNT_REQUIRED");
            return key.Replace('+', '-').Replace('/', '_').TrimEnd('=');
        }
        private static bool SafeId(string id) { return id != null && Regex.IsMatch(id, @"\A[A-Za-z0-9_-]{1,128}\z"); }
        private static string Label(string label)
        {
            if (label == null || label.Length > 64 || label.Any(Char.IsControl) || label.Count(c => !Char.IsLowSurrogate(c)) > 32)
                throw new InvalidDataException("Invalid nickname");
            return label;
        }
        internal static string RelayUrl(string raw)
        {
            Uri uri;
            if (String.IsNullOrEmpty(raw) || raw.Length > 256 || raw.Trim() != raw || raw.Any(Char.IsControl) ||
                raw.IndexOfAny(new[] { '?', '#', '\\' }) >= 0 || !Uri.TryCreate(raw, UriKind.Absolute, out uri) ||
                uri.Host.Length == 0 || uri.UserInfo.Length != 0 || raw.Split('/').Take(3).Any(part => part.Contains("@")) ||
                !(uri.Scheme == "https" || (uri.Scheme == "http" &&
                    Regex.IsMatch(raw, @"\Ahttp://(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]+)?(?:/|\z)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant))))
                throw new SyncError("SYNC_RELAY_URL_INVALID");
            return raw.TrimEnd('/');
        }
        private static string B64(byte[] value) { return Convert.ToBase64String(value).TrimEnd('=').Replace('+', '-').Replace('/', '_'); }
        private static byte[] Un64(string value)
        {
            if (String.IsNullOrEmpty(value) || !Regex.IsMatch(value, @"\A[A-Za-z0-9_-]+\z")) throw new FormatException();
            var bytes = Convert.FromBase64String(value.Replace('-', '+').Replace('_', '/').PadRight((value.Length + 3) / 4 * 4, '='));
            if (B64(bytes) != value) throw new FormatException();
            return bytes;
        }
        private static byte[] RandomBytes(int length)
        {
            var bytes = new byte[length];
            using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(bytes);
            return bytes;
        }
        private static byte[] Derive(byte[] key, string purpose)
        {
            if (key.Length != 32) throw new CryptographicException();
            using (var hash = SHA256.Create()) return hash.ComputeHash(Utf8.GetBytes("codex-bar-sync-" + purpose + "-v1:").Concat(key).ToArray());
        }
        private static byte[] Mac(byte[] key, string group, string member, byte[] iv, byte[] cipher)
        {
            using (var mac = new HMACSHA256(Derive(key, "mac")))
                return mac.ComputeHash(Utf8.GetBytes("v1|" + group + "|" + member + "|").Concat(iv).Concat(cipher).ToArray());
        }
        private static AesManaged Aes(byte[] key, byte[] iv)
        {
            return new AesManaged { KeySize = 256, BlockSize = 128, Mode = CipherMode.CBC, Padding = PaddingMode.PKCS7,
                Key = Derive(key, "enc"), IV = iv };
        }
        internal static string Encrypt(string json, byte[] key, string group, string member)
        {
            var bytes = Utf8.GetBytes(json);
            if (bytes.Length > MaxPlaintext) throw new InvalidDataException("Sync snapshot too large");
            var iv = RandomBytes(16);
            using (var packed = new MemoryStream())
            using (var aes = Aes(key, iv))
            using (var encrypt = aes.CreateEncryptor())
            {
                using (var gzip = new System.IO.Compression.GZipStream(packed, System.IO.Compression.CompressionMode.Compress, true))
                    gzip.Write(bytes, 0, bytes.Length);
                var cipher = encrypt.TransformFinalBlock(packed.GetBuffer(), 0, checked((int)packed.Length));
                return "e1." + B64(iv) + "." + B64(cipher) + "." + B64(Mac(key, group, member, iv, cipher));
            }
        }
        private static byte[] ReadBounded(Stream input, int limit)
        {
            using (var output = new MemoryStream())
            {
                var buffer = new byte[8192];
                int count;
                while ((count = input.Read(buffer, 0, buffer.Length)) > 0)
                {
                    if (output.Length + count > limit) throw new InvalidDataException("Sync response too large");
                    output.Write(buffer, 0, count);
                }
                return output.ToArray();
            }
        }
        internal static Map Decrypt(string blob, byte[] key, string group, string member, string account)
        {
            if (blob == null || blob.Length > 524288) throw new InvalidDataException();
            var parts = blob.Split('.');
            if (parts.Length != 4 || parts[0] != "e1") throw new InvalidDataException();
            var iv = Un64(parts[1]); var cipher = Un64(parts[2]); var supplied = Un64(parts[3]);
            if (iv.Length != 16 || cipher.Length == 0 || cipher.Length % 16 != 0 || supplied.Length != 32) throw new InvalidDataException();
            var expected = Mac(key, group, member, iv, cipher);
            int difference = 0;
            for (int i = 0; i < expected.Length; i++) difference |= expected[i] ^ supplied[i];
            if (difference != 0) throw new CryptographicException();
            using (var aes = Aes(key, iv))
            using (var decrypt = aes.CreateDecryptor())
            using (var stream = new MemoryStream(decrypt.TransformFinalBlock(cipher, 0, cipher.Length)))
            using (var gzip = new System.IO.Compression.GZipStream(stream, System.IO.Compression.CompressionMode.Decompress))
            {
                var snapshot = Json.DeserializeObject(Utf8.GetString(ReadBounded(gzip, MaxPlaintext))) as Map;
                ValidateSnapshot(snapshot, account, member);
                return snapshot;
            }
        }
        private static long Count(object value)
        {
            if (!(value is int || value is long)) throw new InvalidDataException("Invalid integer");
            var count = Convert.ToInt64(value);
            if (count < 0 || count > MaxCount) throw new InvalidDataException("Invalid count");
            return count;
        }
        private const int AccountScopedSnapshotVersion = 2;
        private static bool AccountScopedSnapshot(Map snapshot)
        {
            var version = Field(snapshot, "v");
            return version is int && (int)version == AccountScopedSnapshotVersion ||
                version is long && (long)version == AccountScopedSnapshotVersion;
        }
        private static void ValidateSnapshot(Map s, string account, string member)
        {
            if (Str(s, "format") != "codex-bar-sync" || !(Count(Field(s, "v")) == 1 || AccountScopedSnapshot(s)) || Str(s, "accountHash") != account ||
                Str(s, "memberId") != member || Count(Field(s, "bucketSeconds")) != 300 || Count(Field(s, "retentionDays")) != 90 ||
                Count(Field(s, "updatedAt")) > 253402300799L) throw new InvalidDataException();
            Label(Str(s, "nickname"));
            // Never persist unrecognized peer fields, even in an authenticated envelope.
            if (s.Keys.Except(new[] { "format","v","accountHash","memberId","nickname","bucketSeconds","updatedAt","retentionDays",
                "models","buckets","partialDays","accountSamples" }).Any()) throw new InvalidDataException();
            foreach (var name in new[] { "models", "buckets", "partialDays", "accountSamples" })
                if (!(Field(s, name) is object[]) && (name != "accountSamples" || s.ContainsKey(name))) throw new InvalidDataException();
            var models = ArrayField(s, "models");
            if (models.Any(m => !(m is string) || !Regex.IsMatch((string)m, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z")) ||
                models.Distinct().Count() != models.Length) throw new InvalidDataException();
            var updated = Count(s["updatedAt"]);
            long total = 0, events = 0;
            foreach (var raw in ArrayField(s, "buckets"))
            {
                var row = raw as object[];
                if (row == null || row.Length != 8) throw new InvalidDataException();
                var values = row.Select(Count).ToArray();
                if (values[0] + 300 <= updated - 90 * 86400L || values[0] > updated + 300 || values[0] % 300 != 0 ||
                    values[1] >= models.Length || values[3] > values[2] ||
                    values[4] > values[2] - values[3] || values[5] > 1 || values[7] == 0) throw new InvalidDataException();
                total += values[2] + values[6]; events += values[7];
                if (total > MaxCount || events > MaxCount) throw new InvalidDataException();
            }
            DateTime date;
            foreach (var day in ArrayField(s, "partialDays"))
                if (!DateTime.TryParseExact(day as string, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out date))
                    throw new InvalidDataException();
            var points = ArrayField(s, "accountSamples");
            if (points.Length > 2000) throw new InvalidDataException();
            long previous = -300;
            foreach (var raw in points)
            {
                var row = raw as object[];
                if (row == null || row.Length != 3 || Count(row[0]) < updated - 14 * 86400L || Count(row[0]) > updated ||
                    Count(row[2]) > 253402300799L ||
                    Count(row[0]) - previous < 300 || !(row[1] is int || row[1] is long || row[1] is double || row[1] is decimal))
                    throw new InvalidDataException();
                previous = Count(row[0]);
                var used = Convert.ToDouble(row[1]);
                if (!(used >= 0 && used <= 100)) throw new InvalidDataException();
            }
        }
        internal static Map DecodeInvite(string code, string account)
        {
            try
            {
                if (code == null || code.Length > 4096 || !code.StartsWith(InvitePrefix, StringComparison.Ordinal)) throw new FormatException();
                var invite = Json.DeserializeObject(Utf8.GetString(Un64(code.Substring(InvitePrefix.Length)))) as Map;
                if (Count(Field(invite, "v")) != 1 || !SafeId(Str(invite, "g")) || !SafeId(Str(invite, "m")) ||
                    !SafeId(Str(invite, "t")) || !Regex.IsMatch(Str(invite, "a") ?? "", @"\A[A-Za-z0-9_-]{43}\z") ||
                    Un64(Str(invite, "k")).Length != 32 || Str(invite, "u") == null) throw new FormatException();
                Label(Str(invite, "n"));
                invite["u"] = RelayUrl(Str(invite, "u"));
                if (Str(invite, "a") != account) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                return invite;
            }
            catch (SyncError) { throw; }
            catch (Exception e) when (e is ArgumentException || e is IOException || e is InvalidDataException || e is FormatException || e is InvalidOperationException)
            { throw new SyncError("SYNC_INVITE_INVALID"); }
        }
        private static Map Request(string url, string method, string token, Map body = null, string etag = null, string activity = null)
        {
            string unused;
            return Request(url, method, token, body, etag, activity, out unused);
        }
        private static Map Request(string url, string method, string token, Map body, string etag, string activity, out string presenceHeader)
        {
            presenceHeader = null;
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.AllowAutoRedirect = false;
            req.Method = method;
            req.Proxy = SettingsProxy(ReadNetworkSettings(), null);
            req.Timeout = req.ReadWriteTimeout = IoDeadlineMilliseconds;
            req.Headers[HttpRequestHeader.Authorization] = "Bearer " + token;
            if (etag != null) req.Headers[HttpRequestHeader.IfNoneMatch] = etag;
            if (activity == "active" || activity == "idle") req.Headers["X-Codex-Activity"] = activity;
            using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
            using (deadline.Token.Register(req.Abort))
            {
                try
                {
                    if (body != null)
                    {
                        var bytes = Utf8.GetBytes(Json.Serialize(body));
                        req.ContentType = "application/json; charset=utf-8"; req.ContentLength = bytes.Length;
                        using (var stream = req.GetRequestStream()) stream.Write(bytes, 0, bytes.Length);
                    }
                    using (var response = (HttpWebResponse)req.GetResponse())
                    using (var stream = response.GetResponseStream())
                    {
                        presenceHeader = response.Headers["X-Codex-Presence"];
                        if ((int)response.StatusCode == 304 && etag != null) return null;
                        if ((int)response.StatusCode != (method == "POST" ? 201 : 200)) throw new InvalidDataException();
                        var serializer = new JavaScriptSerializer { MaxJsonLength = 17 * 1024 * 1024 };
                        var result = serializer.DeserializeObject(Utf8.GetString(ReadBounded(stream,
                            url.EndsWith("/snapshots", StringComparison.Ordinal) ? serializer.MaxJsonLength : 65536))) as Map;
                        if (!object.Equals(Field(result, "ok"), true)) throw new InvalidDataException();
                        return result;
                    }
                }
                catch (WebException e)
                {
                    using (var response = e.Response as HttpWebResponse)
                    {
                        if (deadline.IsCancellationRequested || e.Status == WebExceptionStatus.Timeout) throw new SyncError("REQUEST_TIMEOUT");
                        var code = response == null ? 0 : (int)response.StatusCode;
                        if (code == 304 && etag != null)
                        {
                            presenceHeader = response.Headers["X-Codex-Presence"];
                            return null;
                        }
                        throw new SyncError(code == 401 || code == 403 ? "SYNC_AUTH_FAILED" : code == 409 ? "SYNC_MEMBER_LIMIT" : "SYNC_NETWORK_ERROR");
                    }
                }
                catch (IOException) when (deadline.IsCancellationRequested) { throw new SyncError("REQUEST_TIMEOUT"); }
            }
        }
        private static string Stamp(object milliseconds)
        {
            return milliseconds == null ? null : Epoch.AddMilliseconds(Count(milliseconds)).ToString("o", CultureInfo.InvariantCulture);
        }
        private static string Protect(string secret)
        {
            return Convert.ToBase64String(ProtectedData.Protect(Utf8.GetBytes(secret), null, DataProtectionScope.CurrentUser));
        }
        private static string Secret(Map cfg, string key)
        {
            return Utf8.GetString(ProtectedData.Unprotect(Convert.FromBase64String((string)cfg[key + "Protected"]), null, DataProtectionScope.CurrentUser));
        }
        private static void Write(string path, Map map)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            var temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                var serializer = new JavaScriptSerializer { MaxJsonLength = 72 * 1024 * 1024 };
                File.WriteAllText(temp, serializer.Serialize(map), Utf8);
                if (File.Exists(path)) File.Replace(temp, path, null); else File.Move(temp, path);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
        private static Map Accounts(string root)
        {
            var path = Path.Combine(root, "sync-config.json");
            if (!File.Exists(path)) return new Map();
            var document = Json.DeserializeObject(File.ReadAllText(path, Utf8)) as Map;
            var accounts = Field(document, "accounts") as Map;
            if (Count(Field(document, "version")) != 1 || accounts == null) throw new InvalidDataException();
            return accounts;
        }
        private static Map Config(string root, string account)
        {
            lock (StoreGate) return Field(Accounts(root), account) as Map;
        }
        private static void SaveConfig(string root, string account, Map cfg)
        {
            lock (StoreGate)
            {
                var accounts = Accounts(root);
                if (cfg == null) accounts.Remove(account); else accounts[account] = cfg;
                Write(Path.Combine(root, "sync-config.json"), new Map { { "version", 1 }, { "accounts", accounts } });
            }
        }
        private static string CachePath(string root, string account) { return Path.Combine(root, "sync-cache", account + ".json"); }
        private static Map Cache(string path, Map cfg)
        {
            lock (StoreGate)
            {
                Map cache;
                if (!Caches.TryGetValue(path, out cache) && File.Exists(path))
                    Caches[path] = cache = new JavaScriptSerializer { MaxJsonLength = 72 * 1024 * 1024 }.DeserializeObject(File.ReadAllText(path, Utf8)) as Map;
                return cache != null && Str(cache, "groupId") == Str(cfg, "groupId") && Str(cache, "memberId") == Str(cfg, "memberId")
                    ? new Map(cache) : new Map { { "groupId", cfg["groupId"] }, { "memberId", cfg["memberId"] } };
            }
        }
        private static void SaveCache(string path, Map cache)
        {
            lock (StoreGate)
            {
                if (cache == null) { if (File.Exists(path)) File.Delete(path); Caches.Remove(path); }
                else { Write(path, cache); Caches[path] = new Map(cache); }
            }
        }
        private static object Operation(string path)
        {
            lock (StoreGate)
            {
                object op;
                if (!Operations.TryGetValue(path, out op)) Operations[path] = op = new object();
                return op;
            }
        }
        private static IEnumerable<Map> Peers(Map cache) { return ArrayField(cache, "peers").Cast<Map>(); }
        private static Map Member(string id, string label, bool local, object at, object revoked = null)
        {
            return new Map { { "memberId", id }, { "nickname", label }, { "isLocal", local }, { "updatedAt", at }, { "revokedAt", revoked } };
        }
        private static int SyncIntervalMinutes(Map cfg)
        {
            var raw = Field(cfg, "syncIntervalMinutes");
            if (raw is int || raw is long)
            {
                var minutes = Convert.ToInt32(raw, CultureInfo.InvariantCulture);
                if (AllowedSyncIntervals.Contains(minutes)) return minutes;
            }
            return DefaultSyncIntervalMinutes;
        }
        private static int ParseSyncIntervalMinutes(object raw)
        {
            if (raw is int || raw is long)
            {
                var minutes = Convert.ToInt32(raw, CultureInfo.InvariantCulture);
                if (AllowedSyncIntervals.Contains(minutes)) return minutes;
            }
            throw new InvalidDataException();
        }
        private static void Reschedule(string account)
        {
            Action arm;
            lock (StoreGate) Schedulers.TryGetValue(account, out arm);
            if (arm != null) arm();
        }
        private static string NormalizeActivity(object value)
        {
            var text = value as string;
            if (text == "active" || text == "a") return "active";
            if (text == "idle" || text == "i") return "idle";
            return null;
        }
        private static void StorePresence(Map cache, Map entries, object serverTimeMs, DateTimeOffset receivedAt)
        {
            if (entries == null) return;
            cache["presence"] = entries;
            if (serverTimeMs != null)
            {
                try
                {
                    var server = Epoch.AddMilliseconds(Count(serverTimeMs));
                    var skew = (server - receivedAt).TotalSeconds;
                    cache["presenceSkewSeconds"] = Math.Abs(skew) < 30 ? 0d : Math.Max(-86400d, Math.Min(86400d, skew));
                }
                catch { }
            }
        }
        private static void ApplyPresenceFromBody(Map cache, Map pulled, DateTimeOffset receivedAt)
        {
            var rows = Field(pulled, "presence") as object[];
            if (rows == null || rows.Length > 32) return;
            var entries = new Map();
            foreach (var item in rows)
            {
                var row = item as Map;
                var id = Str(row, "memberId");
                if (!SafeId(id)) continue;
                string seen = null;
                try { seen = Stamp(Field(row, "lastSeenAt")); } catch { }
                entries[id] = new Map { { "lastSeenAt", seen }, { "activity", NormalizeActivity(Field(row, "activity")) } };
            }
            StorePresence(cache, entries, Field(pulled, "serverTime"), receivedAt);
        }
        private static void ApplyPresenceFromHeader(Map cache, string header, DateTimeOffset receivedAt)
        {
            if (String.IsNullOrEmpty(header) || header.Length > 8192) return;
            try
            {
                var doc = Json.DeserializeObject(Utf8.GetString(Un64(header.Trim()))) as Map;
                var rows = Field(doc, "presence") as object[];
                if (rows == null || rows.Length > 32) return;
                var entries = new Map();
                foreach (var item in rows)
                {
                    var row = item as object[];
                    if (row == null || row.Length < 3) continue;
                    var id = row[0] as string;
                    if (!SafeId(id)) continue;
                    string seen = null;
                    try { seen = Stamp(row[1]); } catch { }
                    entries[id] = new Map { { "lastSeenAt", seen }, { "activity", NormalizeActivity(row[2]) } };
                }
                StorePresence(cache, entries, Field(doc, "serverTime"), receivedAt);
            }
            catch { /* Ignore malformed optional presence headers from third-party proxies or legacy relays. */ }
        }
        private static void AttachPresence(Map item, Map cache, bool isLocal, bool localActive, DateTimeOffset now)
        {
            var id = Str(item, "memberId");
            if (isLocal)
            {
                item["presence"] = localActive ? "active" : "online";
                item["lastSeenAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                return;
            }
            var map = Field(cache, "presence") as Map;
            if (map == null) return;
            var entry = id == null ? null : Field(map, id) as Map;
            var seen = Str(entry, "lastSeenAt");
            item["lastSeenAt"] = seen;
            DateTimeOffset at;
            if (seen == null || !DateTimeOffset.TryParseExact(seen, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at))
            {
                item["presence"] = "offline";
                return;
            }
            double skew = 0;
            if (cache != null) NumberValue(cache, "presenceSkewSeconds", out skew);
            var ageSeconds = (now.AddSeconds(skew) - at).TotalSeconds;
            if (ageSeconds >= -300 && ageSeconds <= 720)
                item["presence"] = Str(entry, "activity") == "active" && ageSeconds <= 420 ? "active" : "online";
            else
                item["presence"] = "offline";
        }
        private static Map Status(string action, Map cfg, Map cache, string logs = null, string accountKey = null)
        {
            var members = new Dictionary<string, Map>(StringComparer.Ordinal);
            if (cfg != null)
            {
                var now = DateTimeOffset.UtcNow;
                var localActive = LocalUsage.IsRecentlyActive(logs, now, accountKey);
                var local = Str(cfg, "memberId");
                foreach (Map m in ArrayField(cache, "roster"))
                {
                    var copy = new Map(m);
                    if (Field(copy, "revokedAt") == null) AttachPresence(copy, cache, Str(copy, "memberId") == local, localActive, now);
                    members[Str(copy, "memberId")] = copy;
                }
                foreach (var p in Peers(cache))
                {
                    var peerItem = Member(Str(p, "memberId"), Str(p, "nickname"), false, p["relayUpdatedAt"]);
                    AttachPresence(peerItem, cache, false, localActive, now);
                    members[Str(p, "memberId")] = peerItem;
                }
                var selfItem = Member(local, Str(cfg, "nickname"), true, Field(cache, "lastUploadAt"));
                AttachPresence(selfItem, cache, true, localActive, now);
                members[local] = selfItem;
            }
            return new Map { { "ok", true }, { "action", action }, { "configured", cfg != null }, { "enabled", object.Equals(Field(cfg, "enabled"), true) },
                { "role", Str(cfg,"role") }, { "relayUrl", Str(cfg,"relayUrl") }, { "groupId", Str(cfg,"groupId") }, { "memberId", Str(cfg,"memberId") },
                { "nickname", Str(cfg,"nickname") }, { "shareSamples", object.Equals(Field(cfg,"shareSamples"), true) },
                { "syncIntervalMinutes", SyncIntervalMinutes(cfg) },
                { "lastSyncAt", Field(cache,"lastSyncAt") }, { "lastError", Str(cache,"lastError") }, { "members", members.Values.ToArray() } };
        }
        private static string GroupsUrl(Map cfg)
        {
            var group = Str(cfg, "groupId");
            if (!SafeId(group)) throw new InvalidDataException();
            return RelayUrl(Str(cfg, "relayUrl")) + "/v1/groups/" + group;
        }
        private static void CheckLogin(Func<bool> active)
        {
            if (!active()) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
        }
        public static Map Handle(string root, string logs, string key, Map query, Func<bool> active)
        {
            var action = Str(query, "action");
            Map cfg = null, cache = null;
            try
            {
                var account = AccountHash(key);
                var path = CachePath(root, account);
                if (action == "status")
                {
                    cfg = Config(root, account);
                    return Status(action, cfg, cfg == null ? null : Cache(path, cfg), logs, key);
                }
                lock (Operation(path))
                {
                    CheckLogin(active);
                    cfg = Config(root, account);
                    if (cfg != null) cache = Cache(path, cfg);
                    string invitation = null, invitedMemberId = null;
                    if (action == "create_group" || action == "join_invite")
                    {
                        if (cfg != null) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                        var admin = action == "create_group";
                        var invite = admin ? null : DecodeInvite(Str(query, "inviteCode"), account);
                        var url = admin ? RelayUrl(Str(query, "relayUrl")) : Str(invite, "u");
                        var requestedNick = Str(query, "nickname");
                        var fallbackNick = admin ? "Owner" : (String.IsNullOrWhiteSpace(Str(invite, "n")) ? "Member" : Str(invite, "n"));
                        var nick = Label(String.IsNullOrWhiteSpace(requestedNick) ? fallbackNick : requestedNick.Trim());
                        var secret = (Str(query, "adminSecret") ?? "").Trim();
                        if (admin && (String.IsNullOrWhiteSpace(secret) || secret.Any(Char.IsWhiteSpace))) throw new SyncError("SYNC_AUTH_FAILED");
                        var receipt = admin ? Request(url + "/v1/groups", "POST", secret, new Map { { "accountHash", account }, { "ownerLabel", nick } }) : null;
                        if (admin && Str(receipt, "accountHash") != account) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                        var group = admin ? Str(receipt, "groupId") : Str(invite, "g");
                        var member = admin ? Str(receipt, "memberId") : Str(invite, "m");
                        var token = admin ? Str(receipt, "memberToken") : Str(invite, "t");
                        if (!SafeId(group) || !SafeId(member) || !SafeId(token)) throw new InvalidDataException();
                        var created = new Map { { "role", admin ? "admin" : "member" }, { "relayUrl", url }, { "groupId", group }, { "memberId", member },
                            { "nickname", nick }, { "enabled", true }, { "shareSamples", object.Equals(Field(query, "shareSamples"), true) },
                            { "syncIntervalMinutes", DefaultSyncIntervalMinutes },
                            { "memberTokenProtected", Protect(token) }, { "groupKeyProtected", Protect(admin ? B64(RandomBytes(32)) : Str(invite, "k")) } };
                        if (admin) created["adminSecretProtected"] = Protect(secret);
                        CheckLogin(active);
                        SaveCache(path, null);
                        SaveConfig(root, account, created); cfg = created;
                        cache = Cache(path, cfg);
                        try { Sync(root, logs, key, account, path, cfg, cache, true, active); }
                        catch { /* Config is already persisted; cache.lastError records any transient initial sync error. */ }
                        Reschedule(account);
                    }
                    else
                    {
                        if (cfg == null) throw new SyncError("SYNC_ACCOUNT_REQUIRED");
                        if (action == "leave_group") { SaveCache(path, null); SaveConfig(root, account, null); cfg = cache = null; Reschedule(account); }
                        else if (action == "update_settings")
                        {
                            foreach (var flag in new[] { "enabled", "shareSamples" })
                                if (query.ContainsKey(flag)) { if (!(query[flag] is bool)) throw new InvalidDataException(); cfg[flag] = query[flag]; }
                            if (query.ContainsKey("nickname")) cfg["nickname"] = Label(Str(query, "nickname"));
                            if (query.ContainsKey("syncIntervalMinutes")) cfg["syncIntervalMinutes"] = ParseSyncIntervalMinutes(query["syncIntervalMinutes"]);
                            SaveConfig(root, account, cfg);
                            Reschedule(account);
                        }
                        else if (action == "sync_now")
                        {
                            if (object.Equals(cfg["enabled"], true))
                            {
                                Sync(root, logs, key, account, path, cfg, cache, true, active);
                                Reschedule(account);
                            }
                            else throw new SyncError("SYNC_DISABLED");
                        }
                        else
                        {
                            if (Str(cfg, "role") != "admin") throw new SyncError("SYNC_AUTH_FAILED");
                            var url = GroupsUrl(cfg) + "/members";
                            var token = Secret(cfg, "adminSecret");
                            if (action == "create_invite")
                            {
                                var label = Label(Str(query, "label") ?? "");
                                var added = Request(url, "POST", token, new Map { { "label", label } });
                                if (Str(added, "groupId") != Str(cfg, "groupId") || !SafeId(Str(added, "memberId")) || !SafeId(Str(added, "memberToken")))
                                    throw new InvalidDataException();
                                invitation = InvitePrefix + B64(Utf8.GetBytes(Json.Serialize(new Map { { "v", 1 }, { "u", cfg["relayUrl"] }, { "g", cfg["groupId"] },
                                    { "a", account }, { "m", added["memberId"] }, { "t", added["memberToken"] }, { "k", Secret(cfg, "groupKey") }, { "n", label } })));
                                invitedMemberId = Str(added, "memberId");
                                cache["roster"] = ArrayField(cache, "roster").Cast<Map>().Concat(new[] { Member(invitedMemberId, label, false, null) }).ToArray();
                            }
                            else if (action == "list_members")
                            {
                                var list = Request(url, "GET", token);
                                if (Str(list, "groupId") != Str(cfg, "groupId") || !(Field(list,"members") is object[])) throw new InvalidDataException();
                                var members = new List<Map>();
                                var presence = new Map();
                                var hasPresenceField = false;
                                foreach (Map m in ArrayField(list, "members"))
                                {
                                    var id = Str(m, "memberId");
                                    if (!SafeId(id)) throw new InvalidDataException();
                                    members.Add(Member(id, Label(Str(m, "label")), id == Str(cfg, "memberId"), Stamp(m["lastSyncedAt"]), Stamp(m["revokedAt"])));
                                    if (m.ContainsKey("lastSeenAt"))
                                    {
                                        hasPresenceField = true;
                                        if (m["revokedAt"] == null)
                                            presence[id] = new Map { { "lastSeenAt", Stamp(Field(m, "lastSeenAt")) }, { "activity", NormalizeActivity(Field(m, "activity")) } };
                                    }
                                }
                                if (hasPresenceField) cache["presence"] = presence;
                                cache["roster"] = members.ToArray();
                                var valid = new HashSet<string>(members.Where(m => m["revokedAt"] == null).Select(m => Str(m, "memberId")));
                                cache["peers"] = Peers(cache).Where(p => valid.Contains(Str(p, "memberId"))).ToArray();
                            }
                            else if (action == "revoke_member")
                            {
                                var id = Str(query, "memberId");
                                if (!SafeId(id) || id == Str(cfg, "memberId")) throw new SyncError("SYNC_AUTH_FAILED");
                                var revoked = Request(url + "/" + id, "DELETE", token);
                                if (Str(revoked, "memberId") != id || Str(revoked, "groupId") != Str(cfg, "groupId") || Stamp(revoked["revokedAt"]) == null)
                                    throw new InvalidDataException();
                                cache["peers"] = Peers(cache).Where(p => Str(p, "memberId") != id).ToArray();
                                cache["roster"] = ArrayField(cache, "roster").Cast<Map>().Where(m => Str(m, "memberId") != id).ToArray();
                                var presenceMap = Field(cache, "presence") as Map;
                                if (presenceMap != null) presenceMap.Remove(id);
                            }
                            else throw new SyncError("SYNC_INVITE_INVALID");
                            SaveCache(path, cache);
                        }
                    }
                    var result = Status(action, cfg, cache, logs, key);
                    if (invitation != null) { result["inviteCode"] = invitation; result["invitedMemberId"] = invitedMemberId; }
                    return result;
                }
            }
            catch (Exception error)
            {
                var result = Status(action, cfg, cache, logs, key);
                result["ok"] = false; result["errorCode"] = ErrorCode(error);
                return result;
            }
        }
        private static bool Due(Map cache, string key, DateTimeOffset now, int seconds)
        {
            DateTimeOffset at;
            return !DateTimeOffset.TryParseExact(Str(cache, key), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ||
                at > now || (now - at).TotalSeconds >= seconds;
        }
        private static void Sync(string root, string logs, string accountKey, string account, string path, Map cfg, Map cache, bool manual, Func<bool> active, bool scheduled = false)
        {
            var now = DateTimeOffset.UtcNow;
            var intervalSeconds = SyncIntervalMinutes(cfg) * 60;
            var attemptCooldown = manual ? 0 : (scheduled && intervalSeconds > 0 ? Math.Max(30, intervalSeconds - 5) : 60);
            var uploadCooldown = manual ? 0 : (scheduled && intervalSeconds > 0 ? Math.Min(115, Math.Max(30, intervalSeconds - 5)) : 120);
            if (!manual && !Due(cache, "lastAttemptAt", now, attemptCooldown)) return;
            cache["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
            try
            {
                CheckLogin(active);
                var group = Str(cfg, "groupId"); var member = Str(cfg, "memberId");
                var url = GroupsUrl(cfg); var token = Secret(cfg, "memberToken");
                var key = Un64(Secret(cfg, "groupKey"));
                var localActivity = LocalUsage.IsRecentlyActive(logs, now, accountKey) ? "active" : "idle";
                if (manual || Due(cache, cache.ContainsKey("lastUploadAttemptAt") ? "lastUploadAttemptAt" : "lastUploadAt", now, uploadCooldown))
                {
                    var snapshot = LocalUsage.ReadSyncBuckets(logs, now, accountKey);
                    if (LocalUsage.IsRecentlyActive(logs, now, accountKey)) localActivity = "active";
                    snapshot["format"] = "codex-bar-sync"; snapshot["v"] = AccountScopedSnapshotVersion;
                    snapshot["accountHash"] = account; snapshot["memberId"] = member; snapshot["nickname"] = cfg["nickname"];
                    snapshot["bucketSeconds"] = 300; snapshot["retentionDays"] = 90;
                    if (object.Equals(cfg["shareSamples"], true)) snapshot["accountSamples"] = RecentUsage.SharedSamples(root, accountKey, now);
                    // Compare content independently of upload time and the random encryption IV.
                    string hash;
                    using (var sha = SHA256.Create())
                        hash = BitConverter.ToString(sha.ComputeHash(Utf8.GetBytes(Json.Serialize(snapshot)))).Replace("-", "").ToLowerInvariant();
                    if (hash != Str(cache, "lastUploadHash"))
                    {
                        snapshot["updatedAt"] = (long)(now - Epoch).TotalSeconds;
                        var blob = Encrypt(Json.Serialize(snapshot), key, group, member);
                        CheckLogin(active);
                        cache["lastUploadAttemptAt"] = DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture);
                        var sent = Request(url + "/snapshot", "PUT", token, new Map { { "contentHash", hash }, { "blob", blob } }, null, localActivity);
                        if (Str(sent, "groupId") != group || Str(sent, "memberId") != member || Str(sent, "contentHash") != hash ||
                            Stamp(sent["updatedAt"]) == null) throw new InvalidDataException();
                        cache["lastUploadHash"] = hash; cache["lastUploadAt"] = Stamp(sent["updatedAt"]);
                    }
                }
                CheckLogin(active);
                string presenceHeader;
                var pulled = Request(url + "/snapshots", "GET", token, null, Str(cache, "etag"), localActivity, out presenceHeader);
                var receivedAt = DateTimeOffset.UtcNow;
                if (pulled != null)
                {
                    var peers = new List<Map>();
                    var ids = new HashSet<string>(StringComparer.Ordinal);
                    var etag = Str(pulled, "etag");
                    if (Str(pulled, "groupId") != group || Stamp(pulled["serverTime"]) == null || !(Field(pulled,"snapshots") is object[]) ||
                        !Regex.IsMatch(etag ?? "", "\\A\"[a-f0-9]{32}\"\\z") || ArrayField(pulled, "snapshots").Length > 32)
                        throw new InvalidDataException();
                    foreach (Map row in ArrayField(pulled, "snapshots"))
                    {
                        var id = Str(row, "memberId");
                        if (!SafeId(id) || !ids.Add(id)) throw new InvalidDataException();
                        if (id == member) continue;
                        var peer = Decrypt(Str(row, "blob"), key, group, id, account);
                        peer["relayUpdatedAt"] = Stamp(row["updatedAt"]);
                        peers.Add(peer);
                    }
                    var removed = new HashSet<string>(Peers(cache).Select(p => Str(p, "memberId")).Where(id => !ids.Contains(id)));
                    cache["roster"] = ArrayField(cache, "roster").Cast<Map>().Where(m => !removed.Contains(Str(m, "memberId"))).ToArray();
                    cache["peers"] = peers.ToArray(); cache["etag"] = etag;
                    ApplyPresenceFromBody(cache, pulled, receivedAt);
                }
                else
                {
                    ApplyPresenceFromHeader(cache, presenceHeader, receivedAt);
                }
                cache["lastSyncAt"] = receivedAt.ToString("o", CultureInfo.InvariantCulture);
                cache["lastError"] = null;
            }
            catch (Exception e)
            {
                cache["lastError"] = ErrorCode(e);
                if (Str(cache, "lastError") == "SYNC_AUTH_FAILED")
                { cache.Remove("peers"); cache.Remove("roster"); cache.Remove("etag"); cache.Remove("presence"); }
                throw;
            }
            finally { SaveCache(path, cache); }
        }
        private sealed class NoopDisposable : IDisposable
        {
            public static readonly NoopDisposable Instance = new NoopDisposable();
            public void Dispose() { }
        }
        private sealed class SyncScheduler : IDisposable
        {
            private readonly string root, logs, key, account, path;
            private readonly Func<bool> active;
            private readonly int initialGraceMs;
            private readonly int? testIntervalMs;
            private readonly object gate = new object();
            private readonly Timer timer;
            private readonly Action reschedule;
            private bool disposed;

            public SyncScheduler(string root, string logs, string key, string account, Func<bool> active, int initialGraceMs, int? testIntervalMs)
            {
                this.root = root; this.logs = logs; this.key = key; this.account = account;
                this.path = CachePath(root, account);
                this.active = active;
                this.initialGraceMs = Math.Max(10, initialGraceMs);
                this.testIntervalMs = testIntervalMs;
                timer = new Timer(Tick, null, Timeout.Infinite, Timeout.Infinite);
                reschedule = () => Arm(false);
                lock (StoreGate) Schedulers[account] = reschedule;
                Arm(true);
            }

            private void Arm(bool initial)
            {
                lock (gate)
                {
                    if (disposed) return;
                    if (!active()) { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    Map cfg;
                    try { cfg = Config(root, account); }
                    catch { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    if (cfg == null || !object.Equals(cfg["enabled"], true)) { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    var minutes = SyncIntervalMinutes(cfg);
                    if (minutes <= 0) { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    var intervalMs = testIntervalMs ?? (minutes * 60 * 1000);
                    var now = DateTimeOffset.UtcNow;
                    var delayMs = initial ? Math.Min(initialGraceMs, intervalMs) : intervalMs;
                    try
                    {
                        var cache = Cache(path, cfg);
                        DateTimeOffset last;
                        if (DateTimeOffset.TryParseExact(Str(cache, "lastAttemptAt"), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out last) && last <= now)
                        {
                            var remaining = intervalMs - (long)(now - last).TotalMilliseconds;
                            delayMs = remaining <= 0 ? (initial ? Math.Min(initialGraceMs, intervalMs) : (testIntervalMs ?? 1000))
                                : (int)Math.Min(int.MaxValue, remaining);
                        }
                        if (!initial && Str(cache, "lastError") != null)
                            delayMs = Math.Max(delayMs, testIntervalMs ?? Math.Max(intervalMs, 120000));
                    }
                    catch { delayMs = Math.Max(delayMs, testIntervalMs ?? (initial ? initialGraceMs : 120000)); }
                    timer.Change(Math.Max(10, delayMs), Timeout.Infinite);
                }
            }

            private void Tick(object state)
            {
                lock (gate) { if (disposed || !active()) return; }
                lock (StoreGate) if (!Background.Add(path)) { Arm(false); return; }
                try
                {
                    lock (Operation(path))
                    {
                        var current = Config(root, account);
                        if (current != null && active() && object.Equals(current["enabled"], true) && SyncIntervalMinutes(current) > 0)
                            Sync(root, logs, key, account, path, current, Cache(path, current), false, active, scheduled: true);
                    }
                }
                catch (Exception e) { LogStartup("usage-sync-scheduled-failed", 0, e); }
                finally
                {
                    lock (StoreGate) Background.Remove(path);
                    Arm(false);
                }
            }

            public void Dispose()
            {
                lock (StoreGate)
                {
                    Action current;
                    if (Schedulers.TryGetValue(account, out current) && ReferenceEquals(current, reschedule))
                        Schedulers.Remove(account);
                }
                lock (gate)
                {
                    if (disposed) return;
                    disposed = true;
                    timer.Dispose();
                }
            }
        }
        public static IDisposable StartScheduler(string root, string logs, string key, Func<bool> active, int initialGraceMs = 15000, int? testIntervalMs = null)
        {
            if (String.IsNullOrWhiteSpace(key)) return NoopDisposable.Instance;
            return new SyncScheduler(root, logs, key, AccountHash(key), active, initialGraceMs, testIntervalMs);
        }
        private static void TriggerBackgroundSync(string root, string logs, string key, string account, string path, Map cfg, Map cache, Func<bool> active)
        {
            if (!Due(cache, "lastAttemptAt", DateTimeOffset.UtcNow, 60)) return;
            lock (StoreGate) if (!Background.Add(path)) return;
            Task.Run(() => {
                try
                {
                    lock (Operation(path))
                    {
                        var current = Config(root, account);
                        if (current != null && active() && object.Equals(current["enabled"], true) && Str(current,"memberId") == Str(cfg,"memberId"))
                            Sync(root, logs, key, account, path, current, Cache(path, current), false, active);
                    }
                }
                catch (Exception e) { LogStartup("usage-sync-failed", 0, e); }
                finally { lock (StoreGate) Background.Remove(path); }
            });
        }
        public static void AttachInterval(string root, string logs, string key, Map interval, DateTimeOffset start, DateTimeOffset end, Func<bool> active)
        {
            try
            {
                var account = AccountHash(key);
                var cfg = Config(root, account);
                if (cfg == null || !object.Equals(cfg["enabled"], true)) return;
                var path = CachePath(root, account);
                var cache = Cache(path, cfg);
                TriggerBackgroundSync(root, logs, key, account, path, cfg, cache, active);
                interval["group"] = BuildGroupPayload(cfg, cache, (Map)interval["local"], start, end, logs, key);
                var local = (Map)interval["account"];
                if (object.Equals(cfg["shareSamples"], true) && (Str(local,"status") == "partial" || Str(local,"status") == "insufficient_history" || Str(local,"status") == "reset"))
                {
                    var points = Peers(cache).SelectMany(p => ArrayField(p,"accountSamples")).Cast<object[]>().ToArray();
                    if (points.Length == 0) return;
                    var merged = RecentUsage.Read(root, key, start, end, points);
                    if (merged["usedPercent"] != null && (local["usedPercent"] == null ||
                        (double)merged["coveredSeconds"] > (double)local["coveredSeconds"] || (bool)merged["fullWindow"] && !(bool)local["fullWindow"]))
                    { merged["mergedFromSync"] = true; interval["account"] = merged; }
                }
            }
            catch (Exception e) { interval["group"] = new Map { { "enabled", true }, { "lastError", ErrorCode(e) } }; }
        }
        private sealed class Totals
        {
            private readonly SortedDictionary<string, long[]> models = new SortedDictionary<string, long[]>(StringComparer.Ordinal);
            private long events;
            private long total;
            private bool partial;
            public void AddModel(string model, long input, long cached, long written, bool known, long output)
            {
                long[] row;
                if (!models.TryGetValue(model, out row)) models[model] = row = new long[] { 0, 0, 0, 1, 0 };
                row[0] += input; row[1] += cached; row[2] += written; row[3] &= known ? 1 : 0; row[4] += output;
                total += input + output;
                if (total > MaxCount) throw new InvalidDataException();
            }
            public void AddEvents(long value, bool incomplete)
            {
                events += value; partial |= incomplete;
                if (events > MaxCount) throw new InvalidDataException();
            }
            public Map Payload()
            {
                return new Map { { "models", models.Select(m => new Map { { "model", m.Key }, { "inputTokens", m.Value[0] }, { "cachedInputTokens", m.Value[1] },
                    { "cacheWriteInputTokens", m.Value[2] }, { "cacheWriteKnown", m.Value[3] == 1 }, { "outputTokens", m.Value[4] },
                    { "totalTokens", m.Value[0] + m.Value[4] } }).ToArray() }, { "eventCount", events }, { "partial", partial } };
            }
        }
        private static bool IsStale(string stamp, DateTimeOffset end, DateTimeOffset now)
        {
            DateTimeOffset at;
            return end <= now && (!DateTimeOffset.TryParseExact(stamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ||
                at < end.AddMinutes(-10));
        }
        internal static Map BuildGroupPayload(Map cfg, Map cache, Map local, DateTimeOffset start, DateTimeOffset end, string logs = null, string accountKey = null)
        {
            var now = DateTimeOffset.UtcNow;
            var localActive = LocalUsage.IsRecentlyActive(logs, now, accountKey);
            var self = Member(Str(cfg,"memberId"), Str(cfg,"nickname"), true, Field(cache,"lastUploadAt"));
            AttachPresence(self, cache, true, localActive, now);
            self["stale"] = false;
            foreach (var key in new[] { "models","eventCount","partial" }) self[key] = local[key];
            var members = new List<Map> { self };
            var from = (start - Epoch).TotalSeconds; var through = (end - Epoch).TotalSeconds;
            foreach (var peer in Peers(cache))
            {
                var id = Str(peer,"memberId");
                var stats = new Totals();
                var scoped = AccountScopedSnapshot(peer);
                var names = ArrayField(peer,"models");
                // Legacy peers may have uploaded mixed-account totals. Their member identity and official samples remain usable.
                if (scoped) foreach (object[] row in ArrayField(peer,"buckets"))
                {
                    var at = Count(row[0]);
                    if (at + 300 <= from || at >= through) continue;
                    stats.AddModel((string)names[Count(row[1])], Count(row[2]), Count(row[3]), Count(row[4]), Count(row[5]) == 1, Count(row[6]));
                    stats.AddEvents(Count(row[7]), false);
                }
                var partial = !scoped || from < Count(peer["updatedAt"]) - 90 * 86400L;
                foreach (string day in ArrayField(peer,"partialDays"))
                {
                    var midnight = DateTimeOffset.ParseExact(day,"yyyy-MM-dd",CultureInfo.InvariantCulture,DateTimeStyles.AssumeUniversal);
                    if (midnight.AddDays(1) > start && midnight <= end) { partial = true; break; }
                }
                stats.AddEvents(0, partial);
                var item = stats.Payload();
                item["memberId"] = id; item["nickname"] = peer["nickname"]; item["isLocal"] = false;
                item["updatedAt"] = peer["relayUpdatedAt"];
                item["stale"] = IsStale(Str(peer,"relayUpdatedAt"), end, now);
                AttachPresence(item, cache, false, localActive, now);
                members.Add(item);
            }
            var known = new HashSet<string>(members.Select(m => Str(m, "memberId")));
            foreach (Map m in ArrayField(cache,"roster"))
            {
                if (m["revokedAt"] != null || !known.Add(Str(m,"memberId"))) continue;
                var waiting = new Map(m);
                waiting["stale"] = IsStale(Str(m,"updatedAt"), end, now);
                waiting["partial"] = true; waiting["eventCount"] = 0; waiting["models"] = new Map[0];
                AttachPresence(waiting, cache, false, localActive, now);
                members.Add(waiting);
            }
            var combined = new Totals();
            foreach (var m in members)
            {
                foreach (Map row in (IEnumerable<Map>)m["models"])
                    combined.AddModel(Str(row,"model"), Count(row["inputTokens"]), Count(row["cachedInputTokens"]), Count(row["cacheWriteInputTokens"]),
                        (bool)row["cacheWriteKnown"], Count(row["outputTokens"]));
                combined.AddEvents(Count(m["eventCount"]), (bool)m["partial"] || (bool)m["stale"]);
            }
            var totals = combined.Payload();
            totals["staleMembers"] = members.Count(m => (bool)m["stale"]);
            return new Map { { "enabled", true }, { "groupId", cfg["groupId"] }, { "selfMemberId", cfg["memberId"] },
                { "lastSyncAt", Field(cache,"lastSyncAt") }, { "lastError", Str(cache,"lastError") }, { "bucketSeconds", 300 },
                { "members", members }, { "combined", totals } };
        }
    }

    private static class LocalUsage
    {
        private sealed class Counts
        {
            public long Input, Cached, Written, Output;
            public bool WriteKnown = true;
            public long Total { get { return checked(Input + Output); } }
            public static Counts Parse(object raw)
            {
                var value = raw as Dictionary<string, object>;
                if (value == null) return null;
                var result = new Counts();
                if (!Counter(value, "input_tokens", out result.Input) || !Counter(value, "cached_input_tokens", out result.Cached) ||
                    !Counter(value, "output_tokens", out result.Output) || result.Cached > result.Input ||
                    result.Input > 9007199254740991L - result.Output) return null;
                result.WriteKnown = value.ContainsKey("cache_write_input_tokens");
                if (result.WriteKnown && (!Counter(value, "cache_write_input_tokens", out result.Written) || result.Written > result.Input - result.Cached)) return null;
                return result;
            }
            private static bool Counter(Dictionary<string, object> value, string key, out long number)
            {
                number = 0;
                object raw;
                if (!value.TryGetValue(key, out raw) || !(raw is int || raw is long || raw is decimal || raw is double)) return false;
                if (raw is int) { number = (int)raw; return number >= 0; }
                if (raw is long) { number = (long)raw; return number >= 0 && number <= 9007199254740991L; }
                return Int64.TryParse(Convert.ToString(raw, CultureInfo.InvariantCulture), NumberStyles.None, CultureInfo.InvariantCulture, out number) &&
                    number >= 0 && number <= 9007199254740991L;
            }
            public static string Fingerprint(object raw, Counts parsed)
            {
                if (parsed == null) return null;
                var data = (Dictionary<string, object>)raw;
                long reported, reasoning;
                if (!Counter(data, "total_tokens", out reported) || reported != parsed.Total ||
                    !Counter(data, "reasoning_output_tokens", out reasoning) || reasoning > parsed.Output) return null;
                return parsed.Key + "/" + (parsed.WriteKnown ? parsed.Written.ToString(CultureInfo.InvariantCulture) : "-") +
                    "/" + reasoning.ToString(CultureInfo.InvariantCulture) + "/" + reported.ToString(CultureInfo.InvariantCulture) + "/";
            }
            public string Key { get { return Input + "/" + Cached + "/" + Output; } }
        }
        private sealed class Entry
        {
            public DateTimeOffset At;
            public string Model, Key, RootTurn, Thread, LastKey;
            public Counts Usage;
            public bool HasBaseline;

            public Entry WithDetailsFrom(Entry other)
            {
                if (Usage.Key != other.Usage.Key) return this;
                var model = Model == "unknown" ? other.Model : Model;
                var usage = !Usage.WriteKnown && other.Usage.WriteKnown ? other.Usage : Usage;
                if (model == Model && usage == Usage) return this;
                var copy = (Entry)MemberwiseClone();
                copy.Model = model;
                copy.Usage = usage;
                return copy;
            }
        }
        private sealed class Snapshot
        {
            public string Session, Thread, Parent, Key, EventKey, HistoryKey, Fingerprint;
            public DateTimeOffset At;
            public bool Startup, ConfirmedConsumption;
        }
        private sealed class Issue
        {
            public DateTime? Day;
            public string Code, Key, Session, BaselineKey, RootTurn;
            public DateTimeOffset At;
            public long? Missing;
            public bool Before, AffectsTotals = true, NeedsBaseline;
            public int Line;
        }
        private sealed class Log
        {
            public long Offset, Length;
            public bool AnchorHashed, Updating;
            public byte[] Anchor;
            public DateTime Written, Created;
            public string Model = "unknown", Provider, Session, Thread, Parent, FileKey, FileId, RootTurn, AccountKey;
            public int HistoryStart;
            public bool Subagent, SeenCounts, NewRequestSeen, CompleteTokenTail;
            public DateTimeOffset? MetadataAt;
            public Counts Previous;
            public int Line;
            public Issue Tail;
            public List<WeeklyLogSample> WeeklySamples;
            public readonly List<Entry> Entries = new List<Entry>();
            public readonly List<Issue> Issues = new List<Issue>();
            public readonly List<Snapshot> Snapshots = new List<Snapshot>();
            public readonly List<TurnRecord> TurnRecords = new List<TurnRecord>();
            public readonly List<Issue> TurnIssues = new List<Issue>();
            public readonly HashSet<string> StartedTurns = new HashSet<string>();
            public readonly HashSet<string> CompletedTurns = new HashSet<string>();
            public readonly HashSet<string> AbortedTurns = new HashSet<string>();
            public readonly Dictionary<string, TurnActivity> TurnActivities = new Dictionary<string, TurnActivity>();
        }
        private struct WeeklyLogSample { public long UtcTicks; public double Used; }
        private sealed class TurnRecord { public string Root, Thread, Response, Key; }
        private struct TurnActivity { public string Root; public bool Active; public DateTimeOffset? At; }
        private sealed class Bucket
        {
            private readonly SortedDictionary<string, Counts> models = new SortedDictionary<string, Counts>(StringComparer.Ordinal);
            private readonly SortedDictionary<string, Dictionary<string, object>> issues = new SortedDictionary<string, Dictionary<string, object>>(StringComparer.Ordinal);
            private int events;
            private bool partial;
            public void Add(Entry entry)
            {
                Counts sum;
                if (!models.TryGetValue(entry.Model, out sum)) { sum = new Counts(); models[entry.Model] = sum; }
                checked { sum.Input += entry.Usage.Input; sum.Cached += entry.Usage.Cached; sum.Written += entry.Usage.Written; sum.Output += entry.Usage.Output; }
                sum.WriteKnown &= entry.Usage.WriteKnown;
                events++;
            }
            public void Add(Issue issue)
            {
                Dictionary<string, object> row;
                if (!issues.TryGetValue(issue.Code, out row))
                {
                    row = new Dictionary<string, object> { { "code", issue.Code }, { "count", 0 }, { "missingTokens", 0L },
                        { "affectsTotals", issue.AffectsTotals }, { "dateUnknown", false } };
                    issues.Add(issue.Code, row);
                }
                row["count"] = (int)row["count"] + 1;
                if (!issue.Missing.HasValue || issue.Before || !issue.Day.HasValue) row["missingTokens"] = null;
                else if (row["missingTokens"] != null) row["missingTokens"] = checked((long)row["missingTokens"] + issue.Missing.Value);
                row["dateUnknown"] = (bool)row["dateUnknown"] || !issue.Day.HasValue || issue.Before;
                partial |= issue.AffectsTotals;
            }
            public Dictionary<string, object> Payload()
            {
                var rows = new List<Dictionary<string, object>>();
                long grandTotal = 0;
                foreach (var model in models)
                {
                    var count = model.Value;
                    checked { grandTotal += count.Total; }
                    if (grandTotal > 9007199254740991L) throw new InvalidDataException("Usage exceeds safe numeric range");
                    rows.Add(new Dictionary<string, object> { { "model", model.Key }, { "inputTokens", count.Input },
                        { "cachedInputTokens", count.Cached }, { "cacheWriteInputTokens", count.Written }, { "cacheWriteKnown", count.WriteKnown },
                        { "outputTokens", count.Output }, { "totalTokens", count.Total } });
                }
                return new Dictionary<string, object> { { "models", rows }, { "eventCount", events }, { "partial", partial },
                    { "issues", new List<Dictionary<string, object>>(issues.Values) } };
            }
        }
        private static Bucket DayBucket(SortedDictionary<DateTime, Bucket> days, DateTime date)
        {
            Bucket bucket;
            if (!days.TryGetValue(date, out bucket)) { bucket = new Bucket(); days[date] = bucket; }
            return bucket;
        }
        private static readonly object Gate = new object();
        private static string Root;
        private static bool LocalOnly;
        private static TimeZoneInfo LocalZone;
        private static readonly Dictionary<string, string> WindowsTimeZones = new Dictionary<string, string>(StringComparer.Ordinal) {
            { "UTC", "UTC" },
            { "Asia/Shanghai", "China Standard Time" },
            { "Asia/Tokyo", "Tokyo Standard Time" },
            { "Asia/Singapore", "Singapore Standard Time" },
            { "Asia/Kolkata", "India Standard Time" },
            { "Europe/London", "GMT Standard Time" },
            { "Europe/Paris", "Romance Standard Time" },
            { "America/New_York", "Eastern Standard Time" },
            { "America/Chicago", "Central Standard Time" },
            { "America/Denver", "Mountain Standard Time" },
            { "America/Phoenix", "US Mountain Standard Time" },
            { "America/Los_Angeles", "Pacific Standard Time" },
            { "Australia/Sydney", "AUS Eastern Standard Time" },
            { "Pacific/Auckland", "New Zealand Standard Time" },
        };
        private static readonly Dictionary<string, Log> Logs = new Dictionary<string, Log>(StringComparer.OrdinalIgnoreCase);
        [ThreadStatic] private static JavaScriptSerializer parser;
        private static JavaScriptSerializer Parser { get { return parser ?? (parser = new JavaScriptSerializer { MaxJsonLength = 16777216 }); } }
        private static readonly System.Threading.Tasks.ParallelOptions ScanOptions = new System.Threading.Tasks.ParallelOptions { MaxDegreeOfParallelism = Math.Min(8, Environment.ProcessorCount) };
        private static long ScanVersion, MergedVersion = -1;
        private static string MergedAccountKey;
        private static Dictionary<string, Entry> Selected;
        private static Dictionary<string, string> History;
        private static HashSet<string> Inherited;
        private static Dictionary<string, DateTimeOffset> Snapshots;
        private static List<Issue> Issues;
        private static Entry[] Timeline;
        private static int BucketStart, BucketEnd;
        private static Dictionary<string, object> BucketRows;

        public static void Prewarm(string root)
        {
            var thread = Thread.CurrentThread;
            var priority = thread.Priority;
            try
            {
                thread.Priority = ThreadPriority.BelowNormal;
                if (Directory.Exists(root)) ReadSyncBuckets(root, DateTimeOffset.UtcNow);
            }
            finally { thread.Priority = priority; }
        }
        private static readonly string IndexPath = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "local-usage-index.v1.bin");
        private static readonly Timer IndexTimer = new Timer(_ => SaveIndex(), null, Timeout.Infinite, Timeout.Infinite);

        // Both directions traverse the same explicit schema. Only identifiers, counters and times belong here.
        private sealed class IndexCodec
        {
            private readonly BinaryReader reader;
            private readonly BinaryWriter writer;
            private readonly Dictionary<string, int> ids = new Dictionary<string, int>(StringComparer.Ordinal);
            private readonly List<string> strings = new List<string>();
            public IndexCodec(BinaryReader input) { reader = input; }
            public IndexCodec(BinaryWriter output) { writer = output; }
            private void Field(ref long v) { if (reader == null) writer.Write(v); else v = reader.ReadInt64(); }
            private void Field(ref int v) { if (reader == null) writer.Write(v); else v = reader.ReadInt32(); }
            private void Field(ref bool v) { if (reader == null) writer.Write(v); else v = reader.ReadBoolean(); }
            private void Field(ref double v) { if (reader == null) writer.Write(v); else v = reader.ReadDouble(); }
            private void Field(ref string v)
            {
                if (reader != null)
                {
                    int id = reader.ReadInt32();
                    if (id == strings.Count) strings.Add(reader.ReadString());
                    if (id < -1 || id >= strings.Count) throw new InvalidDataException();
                    v = id == -1 ? null : strings[id];
                    return;
                }
                if (v == null) { writer.Write(-1); return; }
                int existing;
                if (ids.TryGetValue(v, out existing)) { writer.Write(existing); return; }
                writer.Write(ids.Count);
                ids.Add(v, ids.Count);
                writer.Write(v);
            }
            private void Field(ref DateTimeOffset v)
            {
                var ticks = v.UtcTicks; Field(ref ticks);
                if (reader != null) v = new DateTimeOffset(ticks, TimeSpan.Zero);
            }
            private void Field(ref DateTime v)
            {
                var ticks = v.Ticks; Field(ref ticks);
                if (reader != null) v = new DateTime(ticks, DateTimeKind.Utc);
            }
            private void Field(ref DateTimeOffset? v)
            {
                var value = v.GetValueOrDefault(); var has = v.HasValue; Field(ref has);
                if (has) { Field(ref value); v = value; }
            }
            private void Field(ref DateTime? v)
            {
                var value = v.GetValueOrDefault(); var has = v.HasValue; Field(ref has);
                if (has) { Field(ref value); v = value; }
            }
            private void Field(ref long? v)
            {
                var value = v.GetValueOrDefault(); var has = v.HasValue; Field(ref has);
                if (has) { Field(ref value); v = value; }
            }
            private delegate void Item<T>(ref T value);
            private void Items<T>(ICollection<T> list, Item<T> scan)
            {
                var count = list.Count; Field(ref count);
                if (reader != null)
                {
                    if (count < 0 || count > reader.BaseStream.Length - reader.BaseStream.Position) throw new InvalidDataException();
                    for (int i = 0; i < count; i++) { T row = default(T); scan(ref row); list.Add(row); }
                }
                else foreach (var item in list) { var row = item; scan(ref row); }
            }
            private void Field(ref Counts v)
            {
                var has = v != null; Field(ref has);
                if (!has) return;
                if (reader != null) v = new Counts();
                Field(ref v.Input); Field(ref v.Cached); Field(ref v.Written); Field(ref v.Output); Field(ref v.WriteKnown);
            }
            private void Field(ref Issue v)
            {
                if (reader != null) v = new Issue();
                Field(ref v.Day); Field(ref v.At); Field(ref v.Code); Field(ref v.Key); Field(ref v.Session);
                Field(ref v.BaselineKey); Field(ref v.RootTurn); Field(ref v.Missing); Field(ref v.Line);
                Field(ref v.Before); Field(ref v.AffectsTotals); Field(ref v.NeedsBaseline);
            }
            private void Field(ref Entry v)
            {
                if (reader != null) v = new Entry();
                Field(ref v.At); Field(ref v.Model); Field(ref v.Key); Field(ref v.RootTurn); Field(ref v.Thread);
                Field(ref v.LastKey); Field(ref v.Usage); Field(ref v.HasBaseline);
            }
            private void Field(ref Snapshot v)
            {
                if (reader != null) v = new Snapshot();
                Field(ref v.Session); Field(ref v.Thread); Field(ref v.Parent); Field(ref v.Key); Field(ref v.EventKey);
                Field(ref v.HistoryKey); Field(ref v.Fingerprint); Field(ref v.At); Field(ref v.Startup); Field(ref v.ConfirmedConsumption);
            }
            private void Field(ref TurnRecord v)
            {
                if (reader != null) v = new TurnRecord();
                Field(ref v.Root); Field(ref v.Thread); Field(ref v.Response); Field(ref v.Key);
            }
            private void Field(ref WeeklyLogSample v) { Field(ref v.UtcTicks); Field(ref v.Used); }
            public void FileSummary(Log log)
            {
                Field(ref log.FileId); Field(ref log.Offset); Field(ref log.Length); Field(ref log.Created); Field(ref log.Written);
                // The last 64 bytes can contain chat or a secret. Persist their digest and validate the same bytes after restart.
                if (reader != null) { log.Anchor = reader.ReadBytes(32); log.AnchorHashed = true; }
                else writer.Write(log.AnchorHashed ? log.Anchor : Digest(log.Anchor ?? new byte[0]));
                Field(ref log.Model); Field(ref log.Provider); Field(ref log.Session); Field(ref log.Thread); Field(ref log.Parent);
                Field(ref log.AccountKey); Field(ref log.RootTurn); Field(ref log.HistoryStart); Field(ref log.Line); Field(ref log.Subagent); Field(ref log.SeenCounts);
                Field(ref log.NewRequestSeen); Field(ref log.CompleteTokenTail); Field(ref log.MetadataAt); Field(ref log.Previous);
                var tail = log.Tail != null; Field(ref tail); if (tail) Field(ref log.Tail);
                Items(log.Entries, Field); Items(log.Issues, Field); Items(log.Snapshots, Field); Items(log.TurnRecords, Field);
                Items(log.TurnIssues, Field); Items(log.StartedTurns, Field); Items(log.CompletedTurns, Field); Items(log.AbortedTurns, Field);
                var weekly = log.WeeklySamples != null; Field(ref weekly);
                if (weekly) { if (reader != null) log.WeeklySamples = new List<WeeklyLogSample>(); Items(log.WeeklySamples, Field); }
                var n = log.TurnActivities.Count; Field(ref n);
                if (reader != null)
                {
                    if (n < 0) throw new InvalidDataException();
                    for (int i = 0; i < n; i++) {
                        string key = null; var v = new TurnActivity();
                        Field(ref key); Field(ref v.Root); Field(ref v.Active); Field(ref v.At); log.TurnActivities.Add(key, v);
                    }
                }
                else foreach (var pair in log.TurnActivities) {
                    var key = pair.Key; var v = pair.Value;
                    Field(ref key); Field(ref v.Root); Field(ref v.Active); Field(ref v.At);
                }
            }
        }

        private static string PathId(string path)
        {
            return Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(path.ToUpperInvariant())));
        }
        private static void LoadIndex(Dictionary<string, Log> indexed)
        {
            try
            {
                var bytes = File.ReadAllBytes(IndexPath);
                using (var stream = new MemoryStream(bytes, false))
                using (var r = new BinaryReader(stream))
                {
                    if (r.ReadInt32() != 0x32555143 || r.ReadString() != PathId(Root + (LocalOnly ? "\0local" : "\0account"))) return;
                    var frames = new List<ArraySegment<byte>>();
                    while (stream.Position < stream.Length)
                    {
                        var length = r.ReadInt32();
                        if (length <= 0 || length > stream.Length-stream.Position-32) throw new InvalidDataException();
                        stream.Position += 32;
                        frames.Add(new ArraySegment<byte>(bytes, (int)stream.Position, length));
                        stream.Position += length;
                    }
                    frames.Sort((a,b) => b.Count.CompareTo(a.Count));
                    var hydrated = new Log[frames.Count];
                    System.Threading.Tasks.Parallel.For(0, frames.Count, ScanOptions, i => {
                        var frame = frames[i];
                        var checksum = Hasher.ComputeHash(bytes, frame.Offset, frame.Count);
                        for (int n = 0; n < checksum.Length; n++)
                            if (checksum[n] != bytes[frame.Offset - checksum.Length + n]) throw new InvalidDataException();
                        using (var part = new MemoryStream(frame.Array, frame.Offset, frame.Count, false))
                        using (var input = new BinaryReader(part))
                        {
                            var log = new Log(); new IndexCodec(input).FileSummary(log);
                            if (part.Position != part.Length || log.Offset < 0 || log.Offset > log.Length) throw new InvalidDataException();
                            hydrated[i] = log;
                        }
                    });
                    foreach (var log in hydrated) indexed.Add(log.FileId, log);
                }
            }
            catch (AggregateException error)
            {
                error.Handle(e => e is IOException || e is ArgumentException || e is InvalidDataException || e is FormatException);
                indexed.Clear();
            }
            catch (IOException) { indexed.Clear(); }
            catch (InvalidDataException) { indexed.Clear(); }
            catch (ArgumentException) { indexed.Clear(); }
            catch (FormatException) { indexed.Clear(); }
            catch (UnauthorizedAccessException) { indexed.Clear(); }
        }

        private static readonly object IndexWriteGate = new object();
        private static void SaveIndex()
        {
            lock (IndexWriteGate)
            {
                var tmp = IndexPath + "." + Guid.NewGuid().ToString("N") + ".tmp";
                try
                {
                    string root; bool mode; long version; Log[] logs;
                    lock (Gate) { root = Root; mode = LocalOnly; version = ScanVersion; logs = Logs.Values.ToArray(); }
                    using (var stream = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    using (var w = new BinaryWriter(stream))
                    {
                        w.Write(0x32555143); w.Write(PathId(root + (mode ? "\0local" : "\0account")));
                        using (var frame = new MemoryStream())
                        using (var output = new BinaryWriter(frame))
                        foreach (var log in logs)
                        {
                            lock (Gate)
                            {
                                if (version != ScanVersion || root != Root || mode != LocalOnly) return;
                                if (log.Anchor == null) continue;
                                frame.SetLength(0); new IndexCodec(output).FileSummary(log); output.Flush();
                            }
                            w.Write((int)frame.Length);
                            w.Write(Hasher.ComputeHash(frame.GetBuffer(), 0, (int)frame.Length));
                            w.Write(frame.GetBuffer(), 0, (int)frame.Length);
                        }
                    }
                    if (File.Exists(IndexPath)) File.Replace(tmp, IndexPath, null);
                    else File.Move(tmp, IndexPath);
                }
                catch (IOException) { /* An optional index may live in a read-only or busy installation. */ }
                catch (UnauthorizedAccessException) { }
                finally { try { File.Delete(tmp); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
            }
        }
        private static string OriginalEventKey(Dictionary<string, string> history, string key)
        {
            string parent;
            if (!history.TryGetValue(key, out parent)) return key;
            var visited = new HashSet<string> { key };
            var original = key;
            while (history.TryGetValue(original, out parent))
            {
                if (!visited.Add(parent)) return key;
                original = parent;
            }
            return original;
        }
        private static DateTime Date(string value)
        {
            DateTime result;
            if (value == null || !Regex.IsMatch(value, @"\A\d{4}-\d{2}-\d{2}\z") ||
                !DateTime.TryParseExact(value, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out result))
                throw new ArgumentException("Invalid usage date");
            return result;
        }
        public static Dictionary<string, object> Read(string root, string start, string end)
        {
            return Read(root, start, end, DateTimeOffset.UtcNow);
        }
        public static Dictionary<string, object> Read(string root, string start, string end, DateTimeOffset now, string intervalStart = null,
            string intervalEnd = null, string[] turnIds = null, string[] conversationTurnIds = null, bool localOnly = false, string timeZone = null,
            bool syncBuckets = false, string accountKey = null)
        {
            TimeZoneInfo.ClearCachedData();
            var zone = syncBuckets && LocalZone != null ? LocalZone : TimeZoneInfo.Local;
            if (timeZone != null)
            {
                string windowsId;
                if (!WindowsTimeZones.TryGetValue(timeZone, out windowsId)) throw new ArgumentException("Unknown statistics time zone");
                zone = TimeZoneInfo.FindSystemTimeZoneById(windowsId);
            }
            var requestedIds = turnIds ?? conversationTurnIds;
            if ((turnIds != null && conversationTurnIds != null) || (requestedIds != null &&
                (requestedIds.Length == 0 || requestedIds.Length > 50 || requestedIds.Any(id => !ValidTurnId(id)) || requestedIds.Distinct().Count() != requestedIds.Length)))
                throw new ArgumentException("Invalid turn identifiers");
            var first = Date(start);
            var today = TimeZoneInfo.ConvertTime(now, zone).Date;
            var last = end == null && requestedIds != null ? today : Date(end);
            if (last < first || last > today || first.Year < 2022) throw new ArgumentException("Invalid usage range");
            var hasInterval = intervalStart != null || intervalEnd != null;
            var selectedStart = default(DateTimeOffset);
            var selectedEnd = default(DateTimeOffset);
            var intervalFirst = default(DateTime);
            var intervalLast = default(DateTime);
            if (hasInterval)
            {
                var formats = new[] { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", "yyyy-MM-dd'T'HH:mm:ss'Z'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz", "yyyy-MM-dd'T'HH:mm:sszzz" };
                if (!DateTimeOffset.TryParseExact(intervalStart, formats, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out selectedStart) ||
                    !DateTimeOffset.TryParseExact(intervalEnd, formats, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out selectedEnd) ||
                    selectedStart >= selectedEnd || selectedEnd > now)
                    throw new ArgumentException("Invalid usage interval");
                intervalFirst = TimeZoneInfo.ConvertTime(selectedStart, zone).Date;
                intervalLast = TimeZoneInfo.ConvertTime(selectedEnd, zone).Date;
                if (intervalFirst.Year < 2022) throw new ArgumentException("Invalid usage interval");
            }
            lock (Gate)
            {
                root = Path.GetFullPath(root);
                if (!localOnly && !Directory.Exists(root)) throw new DirectoryNotFoundException();
                var reload = !String.Equals(Root, root, StringComparison.OrdinalIgnoreCase) || LocalOnly != localOnly;
                if (reload) { Logs.Clear(); ScanDirectories = new string[0]; Root = root; LocalOnly = localOnly; MergedVersion = -1; }
                LocalZone = zone;
                var files = new List<FileInfo>();
                var readErrors = new System.Collections.Concurrent.ConcurrentBag<string>();
                var indexed = reload ? new Dictionary<string, Log>(StringComparer.Ordinal) : null;
                if (reload)
                    System.Threading.Tasks.Parallel.Invoke(() => LoadIndex(indexed), () => ListFiles(root, files, readErrors));
                else ListFiles(root, files, readErrors);
                var changed = 0;
                var present = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                files.RemoveAll(file => !present.Add(file.FullName));
                foreach (var file in files)
                {
                    if (Logs.ContainsKey(file.FullName)) continue;
                    var id = PathId(file.FullName);
                    Log log;
                    if (indexed != null && indexed.TryGetValue(id, out log)) indexed.Remove(id);
                    else { log = new Log { FileId = id }; changed = 1; }
                    log.FileKey = file.FullName;
                    Logs.Add(file.FullName, log);
                }
                if (indexed != null && indexed.Count != 0) changed = 1;
                foreach (var removed in Logs.Keys.Where(path => !present.Contains(path)).ToArray())
                { Logs.Remove(removed); changed = 1; }
                System.Threading.Tasks.Parallel.ForEach(files, ScanOptions, file => {
                    var log = Logs[file.FullName];
                    try { if (Update(file, log)) Interlocked.Exchange(ref changed, 1); }
                    catch (IOException) { readErrors.Add(file.FullName); }
                    catch (UnauthorizedAccessException) { readErrors.Add(file.FullName); }
                });
                foreach (var path in readErrors)
                {
                    Log failed;
                    if (Logs.TryGetValue(path, out failed) && failed.Updating)
                    { Logs[path] = new Log { FileKey = path, FileId = failed.FileId }; changed = 1; }
                }
                if (changed != 0) { ScanVersion++; IndexTimer.Change(400, Timeout.Infinite); }
                if (MergedVersion != ScanVersion || MergedAccountKey != accountKey)
                    Merge(present, syncBuckets ? now.AddMinutes(-5) : now, accountKey);
                var selected = Selected;
                var history = History;
                var inherited = Inherited;
                var snapshots = Snapshots;
                var queryIssues = new List<Issue>(Issues);
                foreach (var path in readErrors.OrderBy(path => path, StringComparer.OrdinalIgnoreCase))
                    queryIssues.Add(new Issue { Code = "FILE_UNREADABLE", Key = path });
                var firstObserved = Int64.MaxValue;
                var lastObserved = Int64.MinValue;
                double? lastObservedUsed = null;
                var startTicks = selectedStart.UtcTicks;
                var endTicks = selectedEnd.UtcTicks;
                if (hasInterval) foreach (var log in Logs.Values)
                {
                    if ((accountKey == null || log.AccountKey == accountKey) && log.WeeklySamples != null)
                    {
                        foreach (var sample in log.WeeklySamples)
                        {
                            if (sample.UtcTicks < startTicks || sample.UtcTicks > endTicks) continue;
                            firstObserved = Math.Min(firstObserved, sample.UtcTicks);
                            if (sample.UtcTicks > lastObserved)
                            {
                                lastObserved = sample.UtcTicks;
                                lastObservedUsed = sample.Used;
                            }
                            else if (sample.UtcTicks == lastObserved && lastObservedUsed != sample.Used) lastObservedUsed = null;
                        }
                    }
                }
                if (turnIds != null) return TurnPayload(turnIds, selected, present, queryIssues, history, inherited, snapshots);
                if (conversationTurnIds != null) return ConversationPayload(conversationTurnIds, selected, present, queryIssues, history, inherited, snapshots);
                var overall = new Bucket();
                var intervalBucket = hasInterval ? new Bucket() : null;
                var intervalDays = hasInterval ? new SortedDictionary<DateTime, Bucket>() : null;
                var days = new SortedDictionary<DateTime, Bucket>();
                var earliestDay = first.AddDays(-1).Ticks;
                var latestDay = last.AddDays(2).Ticks;
                var left = hasInterval ? Math.Min(earliestDay, selectedStart.UtcTicks) : earliestDay;
                var right = hasInterval ? Math.Max(latestDay, selectedEnd.UtcTicks + 1) : latestDay;
                if (!syncBuckets) for (int i = LowerBound(left), endIndex = LowerBound(right); i < endIndex; i++)
                {
                    var entry = Timeline[i];
                    var inInterval = hasInterval && entry.At > selectedStart && entry.At <= selectedEnd;
                    var entryDay = TimeZoneInfo.ConvertTime(entry.At, zone).Date;
                    if (inInterval) { intervalBucket.Add(entry); DayBucket(intervalDays, entryDay).Add(entry); }
                    if (!entry.Usage.WriteKnown && (inInterval || (entryDay >= first && entryDay <= last)))
                        queryIssues.Add(new Issue { Code = "CACHE_WRITE_UNRECORDED", Key = entry.Key,
                        Day = entryDay, At = entry.At, Missing = 0, AffectsTotals = false });
                    if (entryDay < first || entryDay > last) continue;
                    overall.Add(entry);
                    DayBucket(days, entryDay).Add(entry);
                }
                var issueKeys = new HashSet<string>();
                var syncPartial = syncBuckets ? new SortedSet<DateTime>() : null;
                foreach (var issue in queryIssues)
                {
                    var issueDay = issue.At != default(DateTimeOffset) ? TimeZoneInfo.ConvertTime(issue.At, zone).Date : issue.Day;
                    if (issueDay.HasValue && (issueDay.Value < first || (!issue.Before && issueDay.Value > last)) &&
                        !(hasInterval && (issue.Before ? issue.At >= selectedStart : issue.At > selectedStart && issue.At <= selectedEnd))) continue;
                    var key = OriginalEventKey(history, issue.Key);
                    if (inherited.Contains(issue.Key) || inherited.Contains(key)) continue;
                    Entry entry;
                    DateTimeOffset predecessor;
                    if (issue.NeedsBaseline && !String.IsNullOrEmpty(issue.Session) && issue.BaselineKey != null &&
                        snapshots.TryGetValue(issue.Session + "/" + issue.BaselineKey, out predecessor) && predecessor < issue.At) continue;
                    if (issue.NeedsBaseline && selected.TryGetValue(key, out entry) && entry.HasBaseline) continue;
                    if (issue.Code == "SOURCE_UNCONFIRMED" && selected.ContainsKey(key)) continue;
                    if (!issueKeys.Add(issue.Code + "/" + key)) continue;
                    if (syncBuckets)
                    {
                        if (issue.AffectsTotals)
                        {
                            var earliest = now.UtcDateTime.AddMinutes(-5).AddDays(-90).Date;
                            var latest = now.UtcDateTime.Date;
                            var lower = !issueDay.HasValue || issue.Before ? earliest : issue.At.UtcDateTime.Date;
                            var upper = issueDay.HasValue && issue.At.UtcDateTime.Date < latest ? issue.At.UtcDateTime.Date : latest;
                            for (var day = lower < earliest ? earliest : lower; day <= upper; day = day.AddDays(1)) syncPartial.Add(day);
                        }
                        continue;
                    }
                    if (hasInterval && (!issueDay.HasValue || (issue.Before ? issue.At >= selectedStart :
                        issue.At > selectedStart && issue.At <= selectedEnd)))
                    {
                        intervalBucket.Add(issue);
                        var affectedFirst = issueDay.HasValue && !issue.Before ? issueDay.Value : intervalFirst;
                        var affectedLast = issueDay.HasValue && issueDay.Value < intervalLast ? issueDay.Value : intervalLast;
                        for (var day = affectedFirst; day <= affectedLast; day = day.AddDays(1)) DayBucket(intervalDays, day).Add(issue);
                    }
                    if (issueDay.HasValue && (issueDay.Value < first || (!issue.Before && issueDay.Value > last))) continue;
                    overall.Add(issue);
                    var issueFirst = issueDay.HasValue && !issue.Before ? issueDay.Value : first;
                    var issueLast = issueDay.HasValue ? (issueDay.Value < last ? issueDay.Value : last) : last;
                    // Unknown dates affect every possibly covered day; issue-only days are never represented as confirmed zeroes.
                    for (var day = issueFirst; day <= issueLast; day = day.AddDays(1)) DayBucket(days, day).Add(issue);
                }
                if (syncBuckets)
                {
                    PrepareBuckets(now.AddMinutes(-5));
                    var result = new Dictionary<string, object>(BucketRows);
                    result["partialDays"] = syncPartial.Select(day => day.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)).ToArray();
                    return result;
                }
                var daily = new List<Dictionary<string, object>>();
                foreach (var day in days)
                {
                    var bucket = day.Value.Payload();
                    bucket["date"] = day.Key.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    daily.Add(bucket);
                }
                var payload = overall.Payload();
                payload["start"] = start;
                payload["end"] = end;
                payload["daily"] = daily;
                payload["hasLogs"] = present.Count > 0;
                payload["scannedAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                if (hasInterval)
                {
                    var local = intervalBucket.Payload();
                    local["start"] = intervalFirst.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    local["end"] = intervalLast.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    var intervalDaily = new List<Dictionary<string, object>>();
                    foreach (var day in intervalDays)
                    {
                        var bucket = day.Value.Payload();
                        bucket["date"] = day.Key.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                        intervalDaily.Add(bucket);
                    }
                    local["daily"] = intervalDaily;
                    local["hasLogs"] = present.Count > 0;
                    var interval = new Dictionary<string, object> { { "start", intervalStart }, { "end", intervalEnd }, { "local", local } };
                    if (lastObserved != Int64.MinValue)
                    {
                        interval["logQuota"] = new Dictionary<string, object> {
                            { "firstAt", new DateTimeOffset(firstObserved, TimeSpan.Zero).ToString("o", CultureInfo.InvariantCulture) },
                            { "lastAt", new DateTimeOffset(lastObserved, TimeSpan.Zero).ToString("o", CultureInfo.InvariantCulture) },
                            { "latestUsedPercent", lastObservedUsed }
                        };
                    }
                    payload["interval"] = interval;
                }
                return payload;
            }
        }
        private static string[] ScanDirectories = new string[0];
        private static void ListFiles(string root, List<FileInfo> files, System.Collections.Concurrent.ConcurrentBag<string> errors)
        {
            var contents = new Dictionary<string, FileSystemInfo[]>(StringComparer.OrdinalIgnoreCase);
            var failures = new System.Collections.Concurrent.ConcurrentDictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            var first = new[] { Path.Combine(root, "sessions"), Path.Combine(root, "archived_sessions") };
            var pending = ScanDirectories.Length == 0 ? first : ScanDirectories;
            var visited = new List<string>();
            var level = new[] { new List<string> { first[0] }, new List<string> { first[1] } };
            var archived = new List<FileInfo>();
            // Both trees are enumerated afresh. Last scan's directory names let independent directories start together.
            while (level[0].Count + level[1].Count != 0)
            {
                var found = new FileSystemInfo[pending.Length][];
                System.Threading.Tasks.Parallel.For(0, pending.Length, ScanOptions, i => {
                    try { found[i] = new DirectoryInfo(pending[i]).GetFileSystemInfos(); }
                    catch (DirectoryNotFoundException) { }
                    catch (IOException) { failures[pending[i]] = true; }
                    catch (UnauthorizedAccessException) { failures[pending[i]] = true; }
                });
                for (int i = 0; i < pending.Length; i++) contents[pending[i]] = found[i];
                var missing = new List<string>();
                for (int tree = 0; tree < level.Length; tree++)
                {
                    var next = new List<string>();
                    foreach (var path in level[tree])
                    {
                        visited.Add(path);
                        var children = contents[path];
                        if (children == null) { if (failures.ContainsKey(path)) errors.Add(path); continue; }
                        foreach (var child in children)
                        {
                            if (child is DirectoryInfo)
                            {
                                next.Add(child.FullName);
                                if (!contents.ContainsKey(child.FullName)) missing.Add(child.FullName);
                            }
                            else if (child.Extension.Equals(".jsonl", StringComparison.OrdinalIgnoreCase))
                                (tree == 0 ? files : archived).Add((FileInfo)child);
                        }
                    }
                    level[tree] = next;
                }
                pending = missing.ToArray();
            }
            ScanDirectories = visited.ToArray();
            files.AddRange(archived);
        }
        private static void Merge(HashSet<string> present, DateTimeOffset now, string accountKey)
        {
            var queryIssues = new List<Issue>();
            var selected = new Dictionary<string, Entry>();
            var entries = new List<Entry>();
            var snapshots = new Dictionary<string, DateTimeOffset>();
            var allSnapshots = new List<Snapshot>();
            foreach (var file in present)
            {
                Log log;
                if (!Logs.TryGetValue(file, out log)) continue;
                allSnapshots.AddRange(log.Snapshots);
                if (accountKey != null && log.AccountKey != accountKey)
                {
                    if (log.AccountKey == null)
                        foreach (var entry in log.Entries)
                            queryIssues.Add(new Issue { Code = "ACCOUNT_UNCONFIRMED", Key = entry.Key, Day = entry.At.UtcDateTime.Date, At = entry.At });
                    continue;
                }
                queryIssues.AddRange(log.Issues);
                if (log.Tail != null) queryIssues.Add(log.Tail);
                entries.AddRange(log.Entries);
            }
            var history = new Dictionary<string, string>();
            var baselines = queryIssues.Where(issue => issue.NeedsBaseline && !String.IsNullOrEmpty(issue.Session) && issue.BaselineKey != null)
                .GroupBy(issue => issue.Session).ToDictionary(group => group.Key, group => new HashSet<string>(group.Select(issue => issue.BaselineKey)));
            foreach (var snapshot in allSnapshots)
            {
                if (snapshot.HistoryKey != null) history[snapshot.EventKey] = snapshot.HistoryKey;
                HashSet<string> keys;
                if (snapshot.Session == null || !baselines.TryGetValue(snapshot.Session, out keys) || !keys.Contains(snapshot.Key)) continue;
                var key = snapshot.Session + "/" + snapshot.Key;
                DateTimeOffset earliest;
                if (!snapshots.TryGetValue(key, out earliest) || snapshot.At < earliest) snapshots[key] = snapshot.At;
            }
            var starts = allSnapshots.Where(snapshot => snapshot.Startup && snapshot.HistoryKey == null && snapshot.Fingerprint != null)
                .ToLookup(snapshot => snapshot.Fingerprint, StringComparer.Ordinal);
            var inherited = new HashSet<string>();
            if (starts.Count != 0) foreach (var prior in allSnapshots)
            {
                if (!prior.ConfirmedConsumption || prior.Startup || prior.Fingerprint == null) continue;
                foreach (var startup in starts[prior.Fingerprint])
                    if (prior.At < startup.At && (prior.Thread == startup.Parent || prior.Parent == startup.Parent))
                        inherited.Add(startup.EventKey);
            }
            foreach (var entry in entries)
            {
                var key = OriginalEventKey(history, entry.Key);
                if (inherited.Contains(entry.Key) || inherited.Contains(key) || (accountKey != null && history.ContainsKey(entry.Key))) continue;
                Entry existing;
                if (!selected.TryGetValue(key, out existing)) selected[key] = entry;
                else selected[key] = !existing.HasBaseline && entry.HasBaseline
                    ? entry.WithDetailsFrom(existing) : existing.WithDetailsFrom(entry);
            }
            Selected = selected; History = history; Inherited = inherited; Snapshots = snapshots; Issues = queryIssues;
            Timeline = selected.Values.ToArray();
            Array.Sort(Timeline, (left, right) => left.At.UtcTicks.CompareTo(right.At.UtcTicks));
            BucketRows = null;
            // A narrow local query may fit even when the shared 90-day totals overflow.
            // A sync read repeats the checked aggregation and surfaces that error to its caller.
            try { PrepareBuckets(now); }
            catch (OverflowException) { BucketRows = null; }
            MergedVersion = ScanVersion;
            MergedAccountKey = accountKey;
        }
        public static bool IsRecentlyActive(string root, DateTimeOffset now, string accountKey)
        {
            if (String.IsNullOrEmpty(root) || !Directory.Exists(root)) return false;
            var cutoffUtc = now.ToUniversalTime().AddMinutes(-3);
            var upperUtc = now.ToUniversalTime().AddMinutes(5);
            lock (Gate)
            {
                if (accountKey != null)
                    return String.Equals(Root, root, StringComparison.OrdinalIgnoreCase) && Logs.Values.Any(log =>
                        log.AccountKey == accountKey && log.Entries.Count != 0 &&
                        log.Entries[log.Entries.Count - 1].At >= cutoffUtc && log.Entries[log.Entries.Count - 1].At <= upperUtc);
            }
            return false;
        }

        public static Dictionary<string, object> ReadSyncBuckets(string root, DateTimeOffset now, string accountKey = null)
        {
            var through = now.ToUniversalTime().AddMinutes(5);
            lock (Gate)
            {
                if (!Directory.Exists(root)) return new Dictionary<string, object> {
                    { "models", new List<string>() }, { "buckets", new List<long[]>() }, { "partialDays", new string[0] } };
                var zone = LocalZone ?? TimeZoneInfo.Local;
                return Read(root, TimeZoneInfo.ConvertTime(now.AddDays(-90), zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                    TimeZoneInfo.ConvertTime(through, zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), through, localOnly: accountKey == null && String.Equals(Root, Path.GetFullPath(root), StringComparison.OrdinalIgnoreCase) && LocalOnly,
                    syncBuckets: true, accountKey: accountKey);
            }
        }

        private static int LowerBound(long utcTicks)
        {
            int low = 0, high = Timeline.Length;
            while (low < high)
            {
                int mid = low + (high-low)/2;
                if (Timeline[mid].At.UtcTicks < utcTicks) low = mid+1; else high = mid;
            }
            return low;
        }
        private static void PrepareBuckets(DateTimeOffset now)
        {
            int first = LowerBound(now.AddDays(-90).UtcTicks), end = LowerBound(now.AddMinutes(5).UtcTicks + 1);
            if (BucketRows != null && first == BucketStart && end == BucketEnd) return;
            var grouped = new SortedDictionary<string, Dictionary<long, long[]>>(StringComparer.Ordinal);
            var byModel = new Dictionary<string, Dictionary<long, long[]>>(StringComparer.Ordinal);
            for (int i = first; i < end; i++)
            {
                var entry = Timeline[i];
                var at = entry.At.ToUnixTimeSeconds() / 300 * 300;
                Dictionary<long, long[]> buckets;
                if (!byModel.TryGetValue(entry.Model, out buckets))
                {
                    // Different private model paths all contribute to the same anonymous model.
                    var model = Regex.IsMatch(entry.Model, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z") ? entry.Model : "unknown";
                    if (!grouped.TryGetValue(model, out buckets)) grouped.Add(model, buckets = new Dictionary<long, long[]>());
                    byModel.Add(entry.Model, buckets);
                }
                long[] row;
                if (!buckets.TryGetValue(at, out row)) buckets.Add(at, row = new long[] { at, 0, 0, 0, 0, 1, 0, 0 });
                checked { row[2] += entry.Usage.Input; row[3] += entry.Usage.Cached; row[4] += entry.Usage.Written;
                    row[5] &= entry.Usage.WriteKnown ? 1 : 0; row[6] += entry.Usage.Output; row[7]++; }
            }
            var models = new List<string>();
            var rows = new List<long[]>();
            foreach (var model in grouped)
            {
                foreach (var row in model.Value.Values) { row[1] = models.Count; rows.Add(row); }
                models.Add(model.Key);
            }
            rows.Sort((left, right) => left[0] == right[0] ? left[1].CompareTo(right[1]) : left[0].CompareTo(right[0]));
            BucketRows = new Dictionary<string, object> { { "models", models }, { "buckets", rows } };
            BucketStart = first; BucketEnd = end;
        }

        private static bool ValidTurnId(string id)
        {
            return !String.IsNullOrEmpty(id) && Regex.IsMatch(id, @"\A[A-Za-z0-9-]{1,80}\z");
        }
        private static void SetTurnActivity(Log log, string root, string operation, string timestamp, bool active)
        {
            var at = default(DateTimeOffset);
            var timed = Regex.IsMatch(timestamp, @"(?:Z|[+-]\d{2}:\d{2})\z", RegexOptions.IgnoreCase) &&
                DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out at);
            log.TurnActivities[root + "/" + operation] = new TurnActivity { Root = root, Active = active,
                At = timed ? (DateTimeOffset?)at : null };
        }
        private static Dictionary<string, object> ConversationPayload(string[] anchors, Dictionary<string, Entry> selected, HashSet<string> present, List<Issue> issues, Dictionary<string, string> history, HashSet<string> inherited, Dictionary<string, DateTimeOffset> snapshots)
        {
            var result = new Dictionary<string, object> { { "conversation", null } };
            var owners = new Dictionary<string, string>();
            var ambiguous = new HashSet<string>();
            var logs = present.Select(file => Logs[file]).ToArray();
            foreach (var log in logs)
            {
                if (log.Subagent || log.Thread == null) continue;
                foreach (var turn in log.StartedTurns)
                {
                    string existing;
                    if (!owners.TryGetValue(turn, out existing)) owners.Add(turn, log.Thread);
                    else if (existing != log.Thread) ambiguous.Add(turn);
                }
            }
            string owner;
            if (!owners.TryGetValue(anchors[0], out owner) || anchors.Any(anchor => ambiguous.Contains(anchor) ||
                !owners.ContainsKey(anchor) || owners[anchor] != owner) || logs.Any(log => log.Thread == owner && log.Subagent)) return result;
            var roots = owners.Where(pair => pair.Value == owner && !ambiguous.Contains(pair.Key)).Select(pair => pair.Key).ToArray();
            var wanted = new HashSet<string>(roots);
            // Child work must share an owned root and an explicit, unambiguous parent chain.
            var children = logs.Where(log => log.Thread != null).GroupBy(log => log.Thread)
                .Where(group => group.First().Parent != null && group.All(log => log.Subagent && log.Parent == group.First().Parent))
                .ToLookup(group => group.First().Parent, group => group.Key);
            var related = new HashSet<string> { owner };
            var pending = new Queue<string>(); pending.Enqueue(owner);
            while (pending.Count > 0)
                foreach (var child in children[pending.Dequeue()]) if (related.Add(child)) pending.Enqueue(child);
            var files = new HashSet<string>(logs.Where(log => related.Contains(log.Thread) &&
                (log.Thread != owner || !log.Subagent)).Select(log => log.FileKey), StringComparer.OrdinalIgnoreCase);
            var incomplete = ambiguous.Overlaps(logs.Where(log => log.Thread == owner && !log.Subagent).SelectMany(log => log.StartedTurns));
            var tracked = new Dictionary<string, Entry>();
            foreach (var pair in selected)
            {
                var entry = pair.Value;
                if (entry.RootTurn == null || !wanted.Contains(entry.RootTurn)) continue;
                if (related.Contains(entry.Thread)) tracked.Add(pair.Key, entry);
                else incomplete = true;
            }
            if (tracked.Count == 0) return result;
            var total = TurnPayload(roots, tracked, files, issues, history, inherited, snapshots, true, incomplete);
            result["conversation"] = total;
            return result;
        }
        private static Dictionary<string, object> TurnPayload(string[] ids, Dictionary<string, Entry> selected, HashSet<string> present, List<Issue> issues, Dictionary<string, string> history, HashSet<string> inherited, Dictionary<string, DateTimeOffset> snapshots, bool summarize = false, bool incomplete = false)
        {
            var wanted = new HashSet<string>(ids);
            var summary = summarize ? new Bucket() : null;
            var counted = summarize ? new HashSet<string>() : null;
            var buckets = summarize ? null : ids.ToDictionary(id => id, id => new Bucket());
            var started = new HashSet<string>();
            var completed = new HashSet<string>();
            var aborted = new HashSet<string>();
            var partial = new HashSet<string>();
            var active = new HashSet<string>();
            var activeOperations = new Dictionary<string, TurnActivity>();
            var endedOperations = new Dictionary<string, DateTimeOffset>();
            var records = new Dictionary<string, int>();
            var responses = new Dictionary<string, string>();
            foreach (var file in present)
            {
                Log log;
                if (!Logs.TryGetValue(file, out log)) continue;
                started.UnionWith(log.StartedTurns.Where(wanted.Contains));
                completed.UnionWith(log.CompletedTurns.Where(wanted.Contains));
                aborted.UnionWith(log.AbortedTurns.Where(wanted.Contains));
                foreach (var pair in log.TurnActivities)
                {
                    var activity = pair.Value;
                    if (!wanted.Contains(activity.Root)) continue;
                    var key = (log.Thread ?? log.FileKey) + "/" + pair.Key;
                    if (activity.Active)
                    {
                        TurnActivity existing;
                        if (!activeOperations.TryGetValue(key, out existing) ||
                            (existing.At.HasValue && (!activity.At.HasValue || activity.At.Value > existing.At.Value)))
                            activeOperations[key] = activity;
                    }
                    else if (activity.At.HasValue)
                    {
                        DateTimeOffset endedAt;
                        if (!endedOperations.TryGetValue(key, out endedAt) || activity.At.Value > endedAt)
                            endedOperations[key] = activity.At.Value;
                    }
                }
                foreach (var record in log.TurnRecords)
                {
                    if (!wanted.Contains(record.Root)) continue;
                    var key = record.Root + "/" + record.Thread + "/" + record.Key;
                    string existing;
                    if (responses.TryGetValue(record.Response, out existing))
                    {
                        if (existing != key) { partial.Add(record.Root); partial.Add(existing.Split('/')[0]); }
                        continue;
                    }
                    responses.Add(record.Response, key);
                    int count; records.TryGetValue(key, out count); records[key] = count + 1;
                }
            }
            // A conflicting active copy is resolved only by a strictly later, timestamped end.
            foreach (var pair in activeOperations)
            {
                DateTimeOffset endedAt;
                if (!pair.Value.At.HasValue || !endedOperations.TryGetValue(pair.Key, out endedAt) || pair.Value.At.Value >= endedAt)
                    active.Add(pair.Value.Root);
            }
            var issueKeys = new HashSet<string>();
            foreach (var issue in issues.Concat(present.SelectMany(file => Logs[file].TurnIssues)))
            {
                var issueKey = OriginalEventKey(history, issue.Key);
                if (inherited.Contains(issue.Key) || inherited.Contains(issueKey)) continue;
                Entry resolved; DateTimeOffset predecessor;
                if (issue.NeedsBaseline && !String.IsNullOrEmpty(issue.Session) && issue.BaselineKey != null &&
                    snapshots.TryGetValue(issue.Session + "/" + issue.BaselineKey, out predecessor) && predecessor < issue.At) continue;
                if (issue.NeedsBaseline && selected.TryGetValue(issueKey, out resolved) && resolved.HasBaseline) continue;
                if (issue.Code == "SOURCE_UNCONFIRMED" && selected.ContainsKey(issueKey)) continue;
                if (!issueKeys.Add(issue.Code + "/" + issueKey)) continue;
                if (issue.Code == "FILE_UNREADABLE") { partial.UnionWith(ids); continue; }
                if (issue.RootTurn != null && wanted.Contains(issue.RootTurn) && issue.AffectsTotals)
                { (summary ?? buckets[issue.RootTurn]).Add(issue); partial.Add(issue.RootTurn); }
            }
            foreach (var entry in selected.Values)
            {
                if (entry.RootTurn == null || !wanted.Contains(entry.RootTurn)) continue;
                (summary ?? buckets[entry.RootTurn]).Add(entry);
                if (counted != null) counted.Add(entry.RootTurn);
                var key = entry.RootTurn + "/" + entry.Thread + "/" + entry.LastKey;
                int count;
                if (entry.LastKey == null || entry.Usage.Key != entry.LastKey || entry.Thread == null || !records.TryGetValue(key, out count) || count == 0)
                    partial.Add(entry.RootTurn);
                else records[key] = count - 1;
            }
            foreach (var pair in records) if (pair.Value > 0) partial.Add(pair.Key.Split('/')[0]);
            if (summary != null)
            {
                var total = summary.Payload();
                total["partial"] = incomplete || (bool)total["partial"] || partial.Count > 0 || aborted.Count > 0 ||
                    active.Count > 0 || counted.Count != wanted.Count || !wanted.IsSubsetOf(completed);
                return total;
            }
            var turns = new List<Dictionary<string, object>>();
            foreach (var id in ids)
            {
                var row = buckets[id].Payload();
                row["turnId"] = id;
                row["partial"] = (bool)row["partial"] || partial.Contains(id) || aborted.Contains(id);
                var running = active.Contains(id) || (started.Contains(id) && !completed.Contains(id) && !aborted.Contains(id));
                row["status"] = running ? "running" : (int)row["eventCount"] == 0 ? "unavailable" :
                    completed.Contains(id) || aborted.Contains(id) ? "complete" : "running";
                if ((started.Contains(id) && !completed.Contains(id)) || active.Contains(id)) row["partial"] = true;
                turns.Add(row);
            }
            return new Dictionary<string, object> { { "turns", turns } };
        }
        private static bool Update(FileInfo file, Log log)
        {
            var path = file.FullName;
            var previousTail = log.Tail;
            var previousOffset = log.Offset;
            var same = log.Length == file.Length && log.Written == file.LastWriteTimeUtc && log.Created == file.CreationTimeUtc;
            // A complete JSON record read at EOF can change if a writer continues that line.
            var reset = file.Length < log.Offset || (log.CompleteTokenTail && file.Length != log.Offset) ||
                !AnchorMatches(path, log) || (log.Offset == file.Length && log.Written != file.LastWriteTimeUtc) ||
                (log.Created != default(DateTime) && log.Created != file.CreationTimeUtc);
            if (same && !reset && log.Anchor != null && log.Offset == file.Length) return false;
            log.Updating = true;
            if (reset)
            {
                log.Offset = 0; log.Anchor = null; log.Entries.Clear(); log.Issues.Clear(); log.Snapshots.Clear(); log.TurnRecords.Clear(); log.TurnIssues.Clear(); log.StartedTurns.Clear(); log.CompletedTurns.Clear(); log.AbortedTurns.Clear(); log.TurnActivities.Clear(); log.Previous = null; log.RootTurn = null;
                log.Model = "unknown"; log.Provider = null; log.Session = null; log.Thread = null; log.Parent = null; log.HistoryStart = 0; log.Subagent = false; log.SeenCounts = false; log.NewRequestSeen = false; log.MetadataAt = null; log.Line = 0;
                log.WeeklySamples = null;
                log.AccountKey = null;
                log.CompleteTokenTail = false;
            }
            log.Tail = null;
            log.Length = file.Length;
            log.Created = file.CreationTimeUtc;
            log.Written = file.LastWriteTimeUtc;
            using (var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                input.Seek(log.Offset, SeekOrigin.Begin);
                var buffer = new byte[65536];
                using (var line = new MemoryStream())
                {
                    int read;
                    long position = log.Offset;
                    var oversized = false;
                    var skipped = false;
                    var inspected = false;
                    var prefix = new byte[512];
                    int held = 0;
                    string oversizedPrefix = null;
                    while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        var index = 0;
                        while (index < read)
                        {
                            var newline = Array.IndexOf(buffer, (byte)10, index, read - index);
                            var count = (newline < 0 ? read : newline) - index;
                            if (!inspected)
                            {
                                var take = Math.Min(count, prefix.Length - held);
                                if (held == 0 && (newline >= 0 || take == prefix.Length))
                                    skipped = ResponsePrefix(buffer, index, take);
                                else
                                {
                                    Buffer.BlockCopy(buffer, index, prefix, held, take);
                                    held += take;
                                    if (newline < 0 && held < prefix.Length) { position += count; break; }
                                    skipped = ResponsePrefix(prefix, 0, held);
                                    if (!skipped) line.Write(prefix, 0, held);
                                    index += take; position += take; count -= take;
                                    held = 0;
                                }
                                inspected = true;
                            }
                            if (!skipped && !oversized && line.Length + count > 16777216)
                            {
                                oversized = true;
                                oversizedPrefix = Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)Math.Min(2048, line.Length)).TrimStart('\uFEFF');
                                line.SetLength(0);
                            }
                            if (!skipped && !oversized) line.Write(buffer, index, count);
                            position += count;
                            if (newline < 0) break;
                            position++;
                            log.Line++;
                            if (oversized)
                            {
                                if (IsTokenLine(oversizedPrefix)) log.Issues.Add(ParseIssue(oversizedPrefix, log, "INVALID_TOKEN_EVENT"));
                            }
                            else if (line.Length > 0)
                                Consume(Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)line.Length).TrimStart('\uFEFF'), log);
                            line.SetLength(0);
                            oversized = false;
                            skipped = false;
                            inspected = false;
                            log.Offset = position;
                            index = newline + 1;
                        }
                    }
                    if (held > 0 && !ResponsePrefix(prefix, 0, held)) line.Write(prefix, 0, held);
                    // Only an unfinished token event affects usage; a chat/tool line cannot change token totals.
                    if (oversized)
                    {
                        if (IsTokenLine(oversizedPrefix)) log.Tail = ParseIssue(oversizedPrefix, log, "INVALID_TOKEN_EVENT");
                    }
                    else if (line.Length != 0)
                    {
                        var text = Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)line.Length).TrimStart('\uFEFF');
                        if (IsTokenLine(text))
                        {
                            Dictionary<string, object> record = null;
                            try { record = Parser.DeserializeObject(text) as Dictionary<string, object>; }
                            catch (ArgumentException) { /* The writer may still be filling the record. */ }
                            if (record == null) log.Tail = ParseIssue(text, log, "INVALID_TOKEN_EVENT");
                            else
                            {
                                log.Line++;
                                Consume(text, log, record);
                                log.Offset = position;
                                log.CompleteTokenTail = true;
                            }
                        }
                    }
                    log.Length = Math.Max(log.Length, position);
                    log.AnchorHashed = false;
                    log.Anchor = new byte[(int)Math.Min(64, log.Offset)];
                    input.Seek(log.Offset - log.Anchor.Length, SeekOrigin.Begin);
                    if (input.Read(log.Anchor, 0, log.Anchor.Length) != log.Anchor.Length) throw new IOException("Usage file changed during scan");
                }
            }
            log.Updating = false;
            return !same || reset || previousOffset != log.Offset || !SameTail(previousTail, log.Tail);
        }
        private static bool AnchorMatches(string path, Log log)
        {
            if (log.Anchor == null || log.Offset == 0) return true;
            using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1))
            {
                if (file.Length < log.Offset) return false;
                var tail = new byte[Math.Min(64, log.Offset)];
                file.Seek(log.Offset - tail.Length, SeekOrigin.Begin);
                if (file.Read(tail, 0, tail.Length) != tail.Length) return false;
                if (!log.AnchorHashed) return tail.SequenceEqual(log.Anchor);
                if (!Digest(tail).SequenceEqual(log.Anchor)) return false;
                log.Anchor = tail;
                log.AnchorHashed = false;
                return true;
            }
        }
        private static bool SameTail(Issue a, Issue b)
        {
            return a == null || b == null ? a == b : a.Key == b.Key && a.Code == b.Code && a.At == b.At && a.RootTurn == b.RootTurn;
        }
        [ThreadStatic] private static System.Security.Cryptography.SHA256 threadHash;
        private static System.Security.Cryptography.SHA256 Hasher
        {
            get { return threadHash ?? (threadHash = new System.Security.Cryptography.SHA256CryptoServiceProvider()); }
        }
        private static byte[] Digest(byte[] value) { return Hasher.ComputeHash(value); }
        // Recognize ordinary rollout headers only. Nested, escaped and reordered forms fall back to the JSON parser.
        private static bool ResponsePrefix(byte[] bytes, int start, int count)
        {
            int i = start, end = i + count;
            if (count >= 3 && bytes[i] == 0xef && bytes[i+1] == 0xbb && bytes[i+2] == 0xbf) i += 3;
            if (!Take(bytes, ref i, end, '{')) return false;
            do
            {
                int key, keyLength;
                if (!StringToken(bytes, ref i, end, out key, out keyLength) || !Take(bytes, ref i, end, ':')) return false;
                if (!Literal(bytes, key, keyLength, "type"))
                {
                    if (!SkipHeaderValue(bytes, ref i, end)) return false;
                    continue;
                }
                int value, size;
                if (!StringToken(bytes, ref i, end, out value, out size)) return false;
                return Literal(bytes, value, size, "response_item");
            } while (Take(bytes, ref i, end, ','));
            return false;
        }
        private static bool SkipHeaderValue(byte[] bytes, ref int i, int end)
        {
            // Rollouts may put numeric sequence IDs or routing metadata before the record type.
            var depth = 0;
            var quoted = false;
            for (; i < end; i++)
            {
                var c = bytes[i];
                if (quoted)
                {
                    if (c == '\\') i++;
                    else if (c == '"') quoted = false;
                }
                else if (c == '"') quoted = true;
                else if (c == '{' || c == '[') depth++;
                else if (c == '}' || c == ']') { if (depth == 0) return false; depth--; }
                else if (c == ',' && depth == 0) return true;
            }
            return false;
        }
        private static bool Take(byte[] bytes, ref int i, int end, char c)
        {
            while (i < end && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\r')) i++;
            if (i == end || bytes[i] != c) return false;
            i++; return true;
        }
        private static bool StringToken(byte[] bytes, ref int i, int end, out int start, out int length)
        {
            start = i; length = 0;
            if (!Take(bytes, ref i, end, '"')) return false;
            start = i;
            while (i < end && bytes[i] != '"' && bytes[i] != '\\') i++;
            length = i - start;
            return i < end && bytes[i++] == '"';
        }
        private static bool Literal(byte[] bytes, int start, int length, string value)
        {
            if (length != value.Length) return false;
            for (int n = 0; n < length; n++) if (bytes[start+n] != value[n]) return false;
            return true;
        }
        private static bool IsTokenLine(string line)
        {
            return line != null && Regex.IsMatch(line, @"\A\s*\{[^\r\n]{0,256}""type""\s*:\s*""event_msg""") &&
                Regex.IsMatch(line, @"""payload""\s*:\s*\{\s*""type""\s*:\s*""token_count""");
        }
        private static DateTime? EventDay(string text)
        {
            DateTimeOffset time;
            return DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.None, out time)
                ? (DateTime?)time.UtcDateTime.Date : null;
        }
        private static Issue ParseIssue(string line, Log log, string code)
        {
            var match = Regex.Match(line ?? "", @"""timestamp""\s*:\s*""([^""]+)""");
            var day = match.Success ? EventDay(match.Groups[1].Value) : null;
            DateTimeOffset at;
            DateTimeOffset.TryParse(match.Success ? match.Groups[1].Value : null, CultureInfo.InvariantCulture, DateTimeStyles.None, out at);
            return new Issue { Code = code, Key = (log.Thread ?? "file:" + log.FileId) + "/" + log.Line.ToString(CultureInfo.InvariantCulture) + "/" + (match.Success ? Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(match.Groups[1].Value))) : "unknown"),
                Day = day, At = at, Line = log.Line, RootTurn = log.RootTurn };
        }
        private static bool OfficialWindow(object raw)
        {
            var window = raw as Dictionary<string, object>;
            if (window == null) return false;
            double used, minutes, reset;
            return Number(window, "used_percent", out used) && used >= 0 && used <= 100 &&
                Number(window, "window_minutes", out minutes) && (minutes == 300 || minutes == 10080) &&
                Number(window, "resets_at", out reset) && reset > 0;
        }
        private static bool Number(Dictionary<string, object> data, string key, out double value)
        {
            value = 0;
            object raw;
            if (!data.TryGetValue(key, out raw) || !(raw is int || raw is long || raw is decimal || raw is double)) return false;
            value = Convert.ToDouble(raw, CultureInfo.InvariantCulture);
            return !Double.IsNaN(value) && !Double.IsInfinity(value);
        }
        private static bool OfficialEvent(Log log, Dictionary<string, object> data, out bool excluded)
        {
            excluded = false;
            if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai") { excluded = true; return false; }
            if (log.Provider != "openai") return false;
            object raw;
            var limits = data.TryGetValue("rate_limits", out raw) ? raw as Dictionary<string, object> : null;
            var plan = limits == null ? "" : StringValue(limits, "plan_type");
            if (plan == "api" || plan == "apikey") { excluded = true; return false; }
            if (IsSubscriptionPlan(plan)) return true;
            // plan_type can be null while the same event still carries an explicit official Codex quota window.
            if (!String.IsNullOrEmpty(plan) || limits == null || StringValue(limits, "limit_id") != "codex") return false;
            return (limits.TryGetValue("primary", out raw) && OfficialWindow(raw)) ||
                (limits.TryGetValue("secondary", out raw) && OfficialWindow(raw));
        }
        private static bool IsSubscriptionPlan(string plan)
        {
            switch (plan)
            {
                case "free": case "go": case "plus": case "pro":
                case "team": case "business": case "enterprise": case "edu":
                    return true;
                default:
                    return false;
            }
        }
        private static bool TryWeeklyLogWindow(Dictionary<string, object> limits, string slot, DateTimeOffset at, out double used)
        {
            used = 0;
            object raw;
            var window = limits.TryGetValue(slot, out raw) ? raw as Dictionary<string, object> : null;
            double minutes, reset;
            return window != null && Number(window, "window_minutes", out minutes) && minutes == 10080 &&
                Number(window, "used_percent", out used) && used >= 0 && used <= 100 &&
                Number(window, "resets_at", out reset) && reset > at.ToUnixTimeSeconds();
        }
        private static void ObserveWeeklyLogQuota(Log log, Dictionary<string, object> data, string timestamp, DateTimeOffset at)
        {
            if (log.Provider != "openai" || (log.Subagent && !log.NewRequestSeen && log.HistoryStart >= log.Line)) return;
            object raw;
            var limits = data.TryGetValue("rate_limits", out raw) ? raw as Dictionary<string, object> : null;
            if (limits == null || StringValue(limits, "limit_id") != "codex") return;
            var plan = StringValue(limits, "plan_type");
            if ((!String.IsNullOrEmpty(plan) && !IsSubscriptionPlan(plan)) ||
                !Regex.IsMatch(timestamp, @"(?:Z|[+-]\d{2}:\d{2})\z", RegexOptions.IgnoreCase)) return;
            double primary, secondary;
            var hasPrimary = TryWeeklyLogWindow(limits, "primary", at, out primary);
            var hasSecondary = TryWeeklyLogWindow(limits, "secondary", at, out secondary);
            if (hasPrimary == hasSecondary) return;
            var sample = new WeeklyLogSample { UtcTicks = at.UtcTicks, Used = hasPrimary ? primary : secondary };
            var samples = log.WeeklySamples ?? (log.WeeklySamples = new List<WeeklyLogSample>());
            if (samples.Count == 0 || samples[samples.Count - 1].UtcTicks != sample.UtcTicks || samples[samples.Count - 1].Used != sample.Used)
                samples.Add(sample);
        }
        private static readonly Regex UsageMarker = new Regex(@"""(?:session_meta|turn_(?:context|started|complete|aborted)|token_(?:count|usage_record)|task_(?:started|complete))""", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static void Consume(string line, Log log, Dictionary<string, object> record = null)
        {
            if (record == null && !UsageMarker.IsMatch(line)) return;
            try
            {
                var root = record ?? Parser.DeserializeObject(line) as Dictionary<string, object>;
                if (root == null) return;
                object raw;
                var data = root.TryGetValue("payload", out raw) ? raw as Dictionary<string, object> : null;
                if (data == null) return;
                var type = StringValue(root, "type");
                if (type == "session_meta")
                {
                    if (log.Line == 1 && data.TryGetValue("account_scoped", out raw) && object.Equals(raw, true))
                    {
                        var creator = StringValue(data, "creator_account_id");
                        if (!String.IsNullOrWhiteSpace(creator)) log.AccountKey = AccountFingerprint(creator);
                    }
                    log.Provider = StringValue(data, "model_provider");
                    if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai") log.Provider = "other";
                    DateTimeOffset created;
                    log.MetadataAt = DateTimeOffset.TryParse(StringValue(data, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.None, out created) ? (DateTimeOffset?)created : null;
                    var session = StringValue(data, "session_id");
                    if (String.IsNullOrEmpty(session)) session = StringValue(data, "id");
                    log.Session = Regex.IsMatch(session, @"\A[A-Za-z0-9-]{1,80}\z") ? session : null;
                    var thread = StringValue(data, "id");
                    log.Thread = Regex.IsMatch(thread, @"\A[A-Za-z0-9-]{1,80}\z") ? thread : log.Session;
                    var parent = StringValue(data, "parent_thread_id");
                    log.Parent = Regex.IsMatch(parent, @"\A[A-Za-z0-9-]{1,80}\z") ? parent : null;
                    var source = data.TryGetValue("source", out raw) ? raw as Dictionary<string, object> : null;
                    log.Subagent = source != null && source.TryGetValue("subagent", out raw) && (raw is string || raw is Dictionary<string, object>);
                    double ordinal;
                    log.HistoryStart = Number(data, "subagent_history_start_ordinal", out ordinal) && ordinal >= 1 && ordinal <= Int32.MaxValue && ordinal == Math.Truncate(ordinal) ? (int)ordinal : 0;
                    return;
                }
                if (type == "turn_context")
                {
                    var model = StringValue(data, "model");
                    log.Model = Regex.IsMatch(model, @"\A[A-Za-z0-9._:/-]{1,100}\z") ? model : "unknown";
                    var rootTurn = StringValue(data, "root_turn_id");
                    if (ValidTurnId(rootTurn)) { log.RootTurn = rootTurn; log.StartedTurns.Add(rootTurn); }
                    return;
                }
                if (type == "event_msg" && (StringValue(data, "type") == "task_started" || StringValue(data, "type") == "turn_started"))
                {
                    var rootTurn = StringValue(data, "root_turn_id");
                    log.RootTurn = ValidTurnId(rootTurn) ? rootTurn : null;
                    if (log.RootTurn != null) {
                        log.StartedTurns.Add(log.RootTurn);
                        var operation = StringValue(data, "turn_id");
                        if (ValidTurnId(operation)) SetTurnActivity(log, log.RootTurn, operation, StringValue(root, "timestamp"), true);
                    }
                    DateTimeOffset started;
                    if (log.MetadataAt.HasValue && DateTimeOffset.TryParse(StringValue(root, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.None, out started) && started >= log.MetadataAt.Value)
                        log.NewRequestSeen = true;
                    return;
                }
                if (type == "event_msg" && (StringValue(data, "type") == "task_complete" || StringValue(data, "type") == "turn_complete" || StringValue(data, "type") == "turn_aborted"))
                {
                    var rootTurn = StringValue(data, "root_turn_id");
                    var operation = StringValue(data, "turn_id");
                    if (ValidTurnId(rootTurn) && ValidTurnId(operation)) SetTurnActivity(log, rootTurn, operation, StringValue(root, "timestamp"), false);
                    if (ValidTurnId(rootTurn) && rootTurn == operation)
                    {
                        if (StringValue(data, "type") == "turn_aborted") log.AbortedTurns.Add(rootTurn);
                        else log.CompletedTurns.Add(rootTurn);
                    }
                    return;
                }
                if (type == "token_usage_record")
                {
                    var rootTurn = StringValue(data, "root_turn_id");
                    var thread = StringValue(data, "thread_id");
                    var response = StringValue(data, "response_id");
                    var usage = Counts.Parse(data.TryGetValue("usage", out raw) ? raw : null);
                    if (ValidTurnId(rootTurn) && ValidTurnId(thread) && !String.IsNullOrEmpty(response) && response.Length <= 200 && usage != null)
                        log.TurnRecords.Add(new TurnRecord { Root = rootTurn, Thread = thread, Response = Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(response))), Key = usage.Key });
                    else if (ValidTurnId(rootTurn)) log.TurnIssues.Add(new Issue { Code = "INVALID_TOKEN_EVENT", Key = log.FileId + "/turn/" + log.Line, RootTurn = rootTurn });
                    return;
                }
                if (type != "event_msg" || StringValue(data, "type") != "token_count") return;
                var timestamp = StringValue(root, "timestamp");
                DateTimeOffset stamp;
                var hasStamp = DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out stamp);
                if (hasStamp && !LocalOnly) ObserveWeeklyLogQuota(log, data, timestamp, stamp);
                var info = data.TryGetValue("info", out raw) ? raw as Dictionary<string, object> : null;
                if (info == null) return; // A limit-only update reports no token consumption.
                var day = hasStamp ? (DateTime?)stamp.UtcDateTime.Date : null;
                var total = Counts.Parse(info.TryGetValue("total_token_usage", out raw) ? raw : null);
                var current = Counts.Parse(info.TryGetValue("last_token_usage", out raw) ? raw : null);
                var previous = log.Previous;
                if (total == null) { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); return; }
                var eventSuffix = (hasStamp ? timestamp : Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(timestamp)))) + "/" + total.Key;
                var eventKey = log.Thread == null ? eventSuffix : log.Thread + "/" + eventSuffix;
                // Only declared history from before the child existed belongs to its parent.
                var historyKey = log.Thread != null && log.Parent != null && log.Thread != log.Parent && log.Subagent &&
                    !log.NewRequestSeen && log.HistoryStart >= log.Line && hasStamp && log.MetadataAt.HasValue && stamp < log.MetadataAt.Value
                    ? log.Parent + "/" + eventSuffix : null;
                var fingerprintTotal = Counts.Fingerprint(info.TryGetValue("total_token_usage", out raw) ? raw : null, total);
                var fingerprintLast = Counts.Fingerprint(info.TryGetValue("last_token_usage", out raw) ? raw : null, current);
                var snapshot = new Snapshot { Session = log.Session, Thread = log.Thread, Parent = log.Parent, Key = total.Key, At = stamp, EventKey = eventKey, HistoryKey = historyKey,
                    Fingerprint = fingerprintTotal != null && fingerprintLast != null ? fingerprintTotal + fingerprintLast : null,
                    Startup = !log.SeenCounts && !log.NewRequestSeen && log.MetadataAt.HasValue && log.Thread != null && log.Parent != null && log.Parent != log.Thread && log.Subagent && log.HistoryStart >= log.Line };
                log.SeenCounts = true;
                if (hasStamp) log.Snapshots.Add(snapshot);
                log.Previous = total;
                if (previous != null && total.Key == previous.Key) return;
                var hasBaseline = previous != null && total.Input >= previous.Input && total.Cached >= previous.Cached && total.Output >= previous.Output;
                Counts delta;
                if (hasBaseline)
                    delta = new Counts { Input = total.Input - previous.Input, Cached = total.Cached - previous.Cached, Output = total.Output - previous.Output,
                        Written = total.WriteKnown && previous.WriteKnown && total.Written >= previous.Written ? total.Written - previous.Written : 0,
                        WriteKnown = total.WriteKnown && previous.WriteKnown && total.Written >= previous.Written };
                else if (current != null) delta = current;
                else { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); return; }
                if (!delta.WriteKnown && current != null && current.WriteKnown && current.Key == delta.Key)
                { delta.Written = current.Written; delta.WriteKnown = true; }
                if (delta.Cached > delta.Input || delta.Written > delta.Input - delta.Cached) { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); return; }
                if (delta.Total == 0) return;
                var key = eventKey;
                bool excluded;
                if (!LocalOnly && !OfficialEvent(log, data, out excluded))
                {
                    if (!excluded) log.Issues.Add(new Issue { Code = "SOURCE_UNCONFIRMED", Key = key, Day = day, At = stamp, Missing = delta.Total, Line = log.Line, RootTurn = log.RootTurn });
                    return;
                }
                if (!day.HasValue) { log.Issues.Add(ParseIssue(line, log, "INVALID_TIMESTAMP")); return; }
                if (!hasBaseline && (current == null || total.Key != current.Key))
                    log.Issues.Add(new Issue { Code = "BASELINE_MISSING", Key = key, Day = day, Before = true, NeedsBaseline = true, Line = log.Line,
                        Missing = current == null ? (long?)null : Math.Max(0, total.Total - current.Total), Session = log.Session, At = stamp, RootTurn = log.RootTurn,
                        BaselineKey = current != null && total.Input >= current.Input && total.Cached >= current.Cached && total.Output >= current.Output ?
                            new Counts { Input = total.Input - current.Input, Cached = total.Cached - current.Cached, Output = total.Output - current.Output }.Key : null });
                snapshot.ConfirmedConsumption = true;
                log.Entries.Add(new Entry { At = stamp.ToUniversalTime(), Model = log.Model, Usage = delta, Key = key, HasBaseline = hasBaseline || (current != null && total.Key == current.Key), RootTurn = log.RootTurn, Thread = log.Thread, LastKey = current == null ? null : current.Key });
            }
            catch (ArgumentException) { if (IsTokenLine(line)) log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); }
            catch (InvalidOperationException) { if (IsTokenLine(line)) log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); }
        }
    }

    private static async Task MainAsync()
    {
        // Preserve clients already open when the helper starts, as in v1.9.
        foreach (var process in FindCodexRootProcesses())
            ObservedCodexRoots.Add(process.Identity);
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

    private static FileSystemWatcher WatchNetworkConfiguration(Action<int> changed)
    {
        var watcher = new FileSystemWatcher(AppDomain.CurrentDomain.BaseDirectory, NetworkSettingsName) {
            NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size
        };
        FileSystemEventHandler change = (sender, args) => {
            int generation;
            lock (PayloadGate)
            {
                ResetNetworkCooldown(NetworkStamp(), DateTimeOffset.UtcNow);
                generation = NetworkGeneration;
            }
            changed(generation);
        };
        watcher.Changed += change;
        watcher.Created += change;
        watcher.Deleted += change;
        watcher.Renamed += (sender, args) => change(sender, args);
        watcher.EnableRaisingEvents = true;
        return watcher;
    }

    private static void InstallForCurrentAndFuturePages(CdpSocket socket)
    {
        // Renderer caches survive Helper upgrades; only the installed version changes here.
        var initialization = "globalThis.__codexQuotaSessionScope=" + Json.Serialize(socket.Scope) +
            ";globalThis.__codexQuotaReferencePlan=" + Json.Serialize(ReferencePlans.Read(AppDomain.CurrentDomain.BaseDirectory, socket.Login.AccountKey)) +
            ";globalThis.__codexQuotaMode=" + Json.Serialize(socket.Login.AccountKey == null ? "local" : "account") +
            ";globalThis.__codexQuotaNetworkGeneration=" + Volatile.Read(ref NetworkGeneration).ToString(CultureInfo.InvariantCulture) +
            ";globalThis.__codexQuotaInstalledVersion=" + Json.Serialize(ProductVersion) +
            ";globalThis.__codexQuotaSelfUpdateStatus=" + Json.Serialize(SelfUpdates.ReadStatus(AppDomain.CurrentDomain.BaseDirectory)) +
            ";if(globalThis.__codexQuotaReleasePayload&&typeof globalThis.__codexQuotaReleasePayload==='object')" +
            "globalThis.__codexQuotaReleasePayload.currentVersion=" + Json.Serialize(ProductVersion) + ";";
        SendCommand(socket, "Page.enable", new Dictionary<string, object>());
        SendCommand(socket, "Runtime.enable", new Dictionary<string, object>());
        // Chromium removes these registrations when the owning CDP session detaches.
        SendCommand(socket, "Page.addScriptToEvaluateOnNewDocument", new Dictionary<string, object>
        {
            { "source", initialization }
        });
        SendCommand(socket, "Page.addScriptToEvaluateOnNewDocument", new Dictionary<string, object>
        {
            { "source", NativeScript }
        });
        Evaluate(socket, initialization);
        Evaluate(socket, NativeScript);
    }

    private static void ResetPageSession(CdpSocket socket)
    {
        Evaluate(socket, @"if (typeof globalThis.__codexQuotaResetSession === 'function') {
            globalThis.__codexQuotaResetSession();
        } else {
            for (const mode of ['Api', 'Official']) {
                for (const suffix of ['Payload', 'Error', 'ErrorCode', 'LastSuccessAt', 'NextAutoAttemptAt',
                    'CooldownUntil', 'UsageFingerprint', 'NeedsData', 'Loaded']) {
                    delete globalThis['__codexQuota' + mode + suffix];
                }
            }
            document.getElementById('codex-api-usage-host')?.remove();
            document.getElementById('codex-official-usage-host')?.remove();
        }");
    }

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

    private static string ConfigurationRoot()
    {
        var configured = Environment.GetEnvironmentVariable("CODEX_HOME");
        var root = Path.GetFullPath(String.IsNullOrWhiteSpace(configured)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex")
            : configured);
        return root.Length > Path.GetPathRoot(root).Length
            ? root.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) : root;
    }

    private static string ConfigurationWatchParent(string root, out string pending)
    {
        pending = root;
        var parent = Path.GetDirectoryName(pending);
        while (parent != null && !Directory.Exists(parent))
        {
            pending = parent;
            parent = Path.GetDirectoryName(parent);
        }
        if (parent == null) throw new DirectoryNotFoundException("Codex configuration volume is unavailable");
        return parent;
    }

    private static async Task WaitForLoginConfigurationChangeAsync()
    {
        var root = ConfigurationRoot();
        var completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!Directory.Exists(root))
        {
            string pending;
            var parent = ConfigurationWatchParent(root, out pending);
            using (var watcher = new FileSystemWatcher(parent))
            {
                watcher.NotifyFilter = NotifyFilters.DirectoryName;
                FileSystemEventHandler created = (sender, change) =>
                {
                    if (String.Equals(Path.GetFileName(change.FullPath), Path.GetFileName(pending), StringComparison.OrdinalIgnoreCase))
                        completion.TrySetResult(true);
                };
                RenamedEventHandler renamed = (sender, change) => created(sender, change);
                watcher.Created += created;
                watcher.Renamed += renamed;
                watcher.Error += (sender, error) => completion.TrySetException(error.GetException() ?? new IOException("Configuration directory watcher failed"));
                watcher.EnableRaisingEvents = true;
                if (Directory.Exists(pending)) return;
                await completion.Task;
                return;
            }
        }
        using (var watcher = new FileSystemWatcher(root))
        {
            watcher.NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size;
            FileSystemEventHandler changed = (sender, change) =>
            {
                if (IsLoginConfigurationChange(change)) completion.TrySetResult(true);
            };
            RenamedEventHandler renamed = (sender, change) => changed(sender, change);
            watcher.Changed += changed;
            watcher.Created += changed;
            watcher.Deleted += changed;
            watcher.Renamed += renamed;
            watcher.Error += (sender, error) => completion.TrySetException(error.GetException() ?? new IOException("Login watcher failed"));
            watcher.EnableRaisingEvents = true;

            // Close the gap between the caller's first check and watcher startup.
            if (TryLoadLoginConfiguration()) return;
            await completion.Task;
        }
    }

    private static bool TryLoadLoginConfiguration(bool allowLocal = false)
    {
        try
        {
            var account = LoadOfficialConfiguration();
            if (account == null && !allowLocal) return false;
            // The credential fingerprint stays in the helper; pages receive only a random scope.
            var fingerprint = account == null ? null : AccountFingerprint(account.AccountId);
            lock (LoginGate)
            {
                var login = CurrentLogin;
                if (login.AccountKey != fingerprint)
                    CurrentLogin = new LoginSession(Guid.NewGuid().ToString("N"), fingerprint, login.Generation + 1);
            }
            return true;
        }
        catch (ArgumentException)
        {
            return false;
        }
        catch (InvalidOperationException)
        {
            return false;
        }
    }

    private static FileSystemWatcher WatchLoginConfiguration(Action close, bool allowLocal = false)
    {
        var login = CurrentLogin;
        var root = ConfigurationRoot();
        string pending = null;
        var watchPath = root;
        if (!Directory.Exists(root))
        {
            if (!allowLocal) { close(); return null; }
            watchPath = ConfigurationWatchParent(root, out pending);
        }
        var watcher = new FileSystemWatcher(watchPath)
        {
            NotifyFilter = pending == null ? NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size : NotifyFilters.DirectoryName,
        };
        FileSystemEventHandler changed = (sender, change) =>
        {
            if (pending == null ? IsLoginConfigurationChange(change) :
                String.Equals(change.FullPath, pending, StringComparison.OrdinalIgnoreCase))
            {
                InvalidateLogin();
                close();
            }
        };
        RenamedEventHandler renamed = (sender, change) => changed(sender, change);
        watcher.Changed += changed;
        watcher.Created += changed;
        watcher.Deleted += changed;
        watcher.Renamed += renamed;
        watcher.Error += (sender, error) => { InvalidateLogin(); close(); };
        try
        {
            watcher.EnableRaisingEvents = true;

            // Recheck after the watcher starts so a config write cannot fall into the setup gap.
            if (!TryLoadLoginConfiguration(allowLocal) || CurrentLogin != login || (pending != null && Directory.Exists(pending)))
            {
                InvalidateLogin();
                close();
            }
            return watcher;
        }
        catch
        {
            watcher.Dispose();
            throw;
        }
    }

    private static bool IsLoginConfigurationChange(FileSystemEventArgs change)
    {
        var renamed = change as RenamedEventArgs;
        foreach (var path in new[] { change.FullPath, renamed == null ? null : renamed.OldFullPath })
        {
            var name = Path.GetFileName(path);
            if (String.Equals(name, "auth.json", StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    private static void KeepSessionOpen(CdpSocket socket)
    {
        while (true)
        {
            // Page events are consumed so they cannot build up in the local socket buffer.
            ConsoleRequest request;
            if (socket.PendingEvents.Count > 0) request = socket.PendingEvents.Dequeue();
            else
            {
                var message = socket.ReceiveText();
                if (socket.OnEvent != null) socket.OnEvent(message);
                if (message.IndexOf("__codexQuota", StringComparison.Ordinal) < 0) continue;
                request = ReadConsoleRequest(Json.DeserializeObject(message) as Dictionary<string, object>);
            }
            if (request == null) continue;
            switch (request.Name)
            {
                case "__codexQuotaDoctorRequest__":
                    QueuePageReply(socket, reply => PublishDiagnosis(reply, request.Id)); break;
                case "__codexQuotaOfficialRequest__":
                    QueuePageReply(socket, reply => PublishOfficialPayload(reply, request.Id)); break;
                case "__codexQuotaLocalUsageRequest__":
                    PublishLocalUsage(socket, request.Id, request.Query); break;
                case "__codexQuotaSparkbarRequest__":
                    PublishLocalUsage(socket, request.Id, request.Query, sparkbar: true); break;
                case "__codexQuotaTurnUsageRequest__":
                    PublishTurnUsage(socket, request.Id, request.Query); break;
                case "__codexQuotaReleaseRequest__":
                    PublishRelease(socket, request.Id, request.Argument == "force"); break;
                case "__codexQuotaSelfUpdateRequest__":
                    if (IsRequestFromMainPage(socket, request.ContextId))
                        PublishSelfUpdate(socket, request.Id, request.Argument);
                    break;
                case "__codexQuotaNetworkRequest__":
                    QueuePageReply(socket, reply => PublishNetworkSettings(reply, request.Id, request.Query)); break;
                case "__codexQuotaSyncRequest__":
                    if (ReadSyncQuery(socket, request))
                        QueuePageReply(socket, reply => PublishSyncSettings(reply, request));
                    break;
            }
        }
    }

    private static void QueuePageReply(CdpSocket socket, Action<CdpSocket> send)
    {
        Task.Run(() => {
            using (var reply = new CdpSocket(socket.Endpoint))
            {
                if (reply.Login != socket.Login) return;
                try { reply.Connect(); send(reply); }
                catch (Exception error) { LogStartup("page-reply-failed", 0, error); }
            }
        });
    }

    private sealed class ConsoleRequest
    {
        public string Name, Id, Argument;
        public int ContextId;
        public Dictionary<string, object> Query;
    }

    private static bool ValidRequestId(string value)
    {
        return value != null && value.Length <= 80 && Regex.IsMatch(value, "\\A[A-Za-z0-9-]+\\z");
    }

    private static ConsoleRequest ReadConsoleRequest(Dictionary<string, object> root)
    {
        if (root == null || StringValue(root, "method") != "Runtime.consoleAPICalled") return null;
        var parameters = root.ContainsKey("params") ? root["params"] as Dictionary<string, object> : null;
        var args = parameters != null && parameters.ContainsKey("args") ? parameters["args"] as object[] : null;
        var argument = args != null && args.Length >= 1 && args.Length <= 3 ? args[0] as Dictionary<string, object> : null;
        if (argument == null || StringValue(argument, "type") != "string") return null;
        var name = StringValue(argument, "value");
        var usageQuery = name == "__codexQuotaLocalUsageRequest__" || name == "__codexQuotaSparkbarRequest__" ||
            name == "__codexQuotaTurnUsageRequest__" || name == "__codexQuotaNetworkRequest__";
        var legacy = name == "__codexQuotaOfficialRequest__" || name == "__codexQuotaDoctorRequest__";
        var release = name == "__codexQuotaReleaseRequest__";
        var selfUpdate = name == "__codexQuotaSelfUpdateRequest__";
        if (!usageQuery && !legacy && !release && !selfUpdate && name != "__codexQuotaSyncRequest__") return null;
        if (args.Length == 1) return legacy ? new ConsoleRequest { Name = name } : null;
        if (args.Length == 2 ? usageQuery || selfUpdate : !(usageQuery || selfUpdate || release)) return null;
        var id = args[1] as Dictionary<string, object>;
        var requestId = id == null ? null : StringValue(id, "value");
        if (id == null || StringValue(id, "type") != "string" || !ValidRequestId(requestId)) return null;
        var request = new ConsoleRequest { Name = name, Id = requestId };
        if (selfUpdate || release && args.Length == 3)
        {
            var option = args[2] as Dictionary<string, object>;
            if (option == null || StringValue(option, "type") != "string") return null;
            request.Argument = StringValue(option, "value");
            if (release && request.Argument != "force" && request.Argument != "") return null;
        }
        if (selfUpdate || name == "__codexQuotaSyncRequest__")
        {
            object context;
            if (!parameters.TryGetValue("executionContextId", out context) || !(context is int) || (int)context <= 0) return null;
            request.ContextId = (int)context;
        }
        if (usageQuery)
        {
            var query = args[2] as Dictionary<string, object>;
            var text = query == null ? null : StringValue(query, "value");
            if (query == null || StringValue(query, "type") != "string" || text == null || text.Length > 512 * 1024) return null;
            try { request.Query = Json.DeserializeObject(text) as Dictionary<string, object>; }
            catch (ArgumentException) { return null; }
            if (request.Query == null) return null;
        }
        return request;
    }

    private static Dictionary<string, object> HttpErrorPayload(int statusCode, string retryAfter, DateTimeOffset now)
    {
        var payload = new Dictionary<string, object> {
            { "errorCode", statusCode == 401 ? "AUTH_REQUIRED" : statusCode == 403 ? "ACCESS_DENIED" :
                statusCode == 407 ? "PROXY_AUTH_REQUIRED" : statusCode == 429 ? "RATE_LIMITED" : "NETWORK_ERROR" }
        };
        if (statusCode == 429 || statusCode == 503)
        {
            int seconds;
            DateTimeOffset date;
            if (Int32.TryParse(retryAfter, NumberStyles.None, CultureInfo.InvariantCulture, out seconds) && seconds >= 0)
                payload["retryAfterSeconds"] = Math.Max(1, seconds);
            else if (DateTimeOffset.TryParseExact(retryAfter, "r", CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal, out date) && date > now)
                payload["retryAfterSeconds"] = (int)Math.Min(Int32.MaxValue, Math.Ceiling((date - now).TotalSeconds));
        }
        return payload;
    }

    private static Dictionary<string, object> WebErrorPayload(WebException exception)
    {
        using (var response = exception.Response as HttpWebResponse)
        {
            if (response != null)
                return HttpErrorPayload((int)response.StatusCode, response.Headers["Retry-After"], DateTimeOffset.UtcNow);
        }
        string code;
        switch (exception.Status)
        {
            case WebExceptionStatus.Timeout: code = "REQUEST_TIMEOUT"; break;
            case WebExceptionStatus.ProxyNameResolutionFailure: code = "PROXY_CONNECTION_FAILED"; break;
            case WebExceptionStatus.ConnectFailure:
                code = CurrentNetworkDiagnosis != null && StringValue(CurrentNetworkDiagnosis, "NetworkMode") == "proxy"
                    ? "PROXY_CONNECTION_FAILED" : "CONNECTION_FAILED";
                break;
            case WebExceptionStatus.NameResolutionFailure: code = "DNS_FAILED"; break;
            case WebExceptionStatus.TrustFailure:
            case WebExceptionStatus.SecureChannelFailure: code = "TLS_FAILED"; break;
            default: code = "NETWORK_ERROR"; break;
        }
        return new Dictionary<string, object> { { "errorCode", code } };
    }

    private static Dictionary<string, object> SanitizeDiagnosis(Dictionary<string, object> raw)
    {
        if (raw == null) throw new InvalidOperationException("Invalid diagnosis");
        var result = new Dictionary<string, object>();
        foreach (var key in new[] { "Installed", "TaskFound", "TaskActionMatches", "HelperFilePresent", "HelperWindowless",
            "CodexRunning", "CdpEndpointFound", "MainPageFound", "CardVisible" })
        {
            object value;
            if (!raw.TryGetValue(key, out value) || (value != null && !(value is bool)))
                throw new InvalidOperationException("Invalid diagnosis status");
            result[key] = value;
        }
        foreach (var key in new[] { "HelperProcessCount", "WindowCount", "VisibleCardCount", "UninspectedWindowCount" })
        {
            object count;
            if (raw.TryGetValue(key, out count) && (count == null || (count is int && (int)count >= 0)))
                result[key] = count;
        }
        object startupPrompt;
        if (raw.TryGetValue("StartupPromptVisible", out startupPrompt))
        {
            if (!(startupPrompt is bool)) throw new InvalidOperationException("Invalid startup prompt status");
            result["StartupPromptVisible"] = startupPrompt;
        }
        foreach (var entry in new[] {
            new[] { "ActivationState", "InspectionFailed", "NotInstalled", "TaskActionMismatch", "HelperMissing", "TaskNotRunning",
                "HelperNotRunning", "HelperMultipleProcesses", "HelperWindowVisible", "InstalledWaitingForCodex",
                "InstalledWaitingForDebugPort", "InstalledWaitingForMainPage", "AwaitingStartupDecision", "Active", "InstalledCardMissing" },
            new[] { "TaskState", "Unknown", "Disabled", "Queued", "Ready", "Running" },
            new[] { "CardKind", "Api", "Official", "Local", "Mixed" }
        })
        {
            var value = StringValue(raw, entry[0]);
            result[entry[0]] = Array.IndexOf(entry, value, 1) >= 1 ? value : null;
        }
        var allowedCodes = new HashSet<string>(new[] { "TASK_INSPECTION_FAILED", "TASK_NOT_FOUND", "TASK_ACTION_MISMATCH",
            "TASK_NOT_RUNNING", "HELPER_FILE_NOT_FOUND", "HELPER_INSPECTION_FAILED", "HELPER_NOT_RUNNING",
            "HELPER_MULTIPLE_PROCESSES", "HELPER_WINDOW_VISIBLE", "CODEX_INSPECTION_FAILED", "CODEX_NOT_RUNNING",
            "CDP_PORT_UNAVAILABLE", "CDP_ENDPOINT_UNAVAILABLE", "CDP_MAIN_PAGE_UNAVAILABLE", "CDP_MAIN_PAGE_AMBIGUOUS",
            "CARD_NOT_VISIBLE", "CARD_INSPECTION_FAILED", "CDP_INSPECTION_FAILED", "STARTUP_CONFIRMATION_PENDING" });
        var codes = raw.ContainsKey("StageCodes") ? raw["StageCodes"] as object[] : null;
        var safeCodes = new List<string>();
        if (codes != null) foreach (var code in codes)
            if (code is string && allowedCodes.Contains((string)code)) safeCodes.Add((string)code);
        result["StageCodes"] = safeCodes;
        foreach (var entry in SanitizeNetworkDiagnosis(raw)) result[entry.Key] = entry.Value;
        return result;
    }

    private static void DescribeUiBuild(Dictionary<string, object> payload, string bundle, Dictionary<string, object> active, string helperVersion)
    {
        var expected = Regex.Match(bundle ?? "", @"(?m)^// UI build: (?<version>[0-9]+(?:\.[0-9]+){2}) (?<hash>[a-f0-9]{64})\r?$");
        var uiVersion = active == null ? null : StringValue(active, "version");
        var uiHash = active == null ? null : StringValue(active, "hash");
        var versionKnown = Regex.IsMatch(uiVersion ?? "", @"\A[0-9]{1,9}(?:\.[0-9]{1,9}){2}\z");
        var hashKnown = Regex.IsMatch(uiHash ?? "", @"\A[a-f0-9]{64}\z");
        bool? matches = null;
        if (versionKnown && uiVersion != helperVersion) matches = false;
        else if (expected.Success && versionKnown && hashKnown)
            matches = expected.Groups["version"].Value == helperVersion && expected.Groups["hash"].Value == uiHash;
        payload["HelperVersion"] = helperVersion;
        payload["UiVersion"] = versionKnown ? uiVersion : null;
        payload["UiBuildMatches"] = matches;
        if (matches != true)
        {
            object raw;
            var codes = payload.TryGetValue("StageCodes", out raw) ? raw as List<string> : null;
            if (codes == null) { codes = new List<string>(); payload["StageCodes"] = codes; }
            codes.Add(matches == false ? "UI_BUILD_MISMATCH" : "UI_BUILD_UNVERIFIED");
        }
    }

    private static void PublishDiagnosis(CdpSocket socket, string requestId)
    {
        Dictionary<string, object> payload;
        try
        {
            var root = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, ".."));
            var script = Path.Combine(root, "scripts", "doctor.ps1");
            if (!File.Exists(script)) script = Path.Combine(root, "scripts", "doctor_usage_card.ps1");
            if (!File.Exists(script)) throw new FileNotFoundException();
            var command = "if ($PSVersionTable.PSVersion.Major -lt 7) { exit 7 }; $ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.Encoding]::UTF8; & '" +
                script.Replace("'", "''") + "' -InstallRoot '" + root.Replace("'", "''") + "' | ConvertTo-Json -Compress -Depth 4";
            var pwsh = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), @"PowerShell\7\pwsh.exe");
            if (!File.Exists(pwsh))
            {
                foreach (var entry in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
                {
                    var directory = entry.Trim().Trim('"');
                    if (!Path.IsPathRooted(directory)) continue;
                    var candidate = Path.Combine(directory, "pwsh.exe");
                    if (File.Exists(candidate)) { pwsh = candidate; break; }
                }
            }
            if (!File.Exists(pwsh)) pwsh = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"Microsoft\WindowsApps\pwsh.exe");
            if (!File.Exists(pwsh)) payload = new Dictionary<string, object> { { "errorCode", "PWSH7_NOT_FOUND" } };
            else using (var process = Process.Start(new ProcessStartInfo {
                FileName = pwsh,
                Arguments = "-NoProfile -NonInteractive -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(command)),
                UseShellExecute = false, CreateNoWindow = true, WindowStyle = ProcessWindowStyle.Hidden,
                RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8
            }))
            {
                if (process == null) throw new InvalidOperationException();
                var output = process.StandardOutput.ReadToEndAsync();
                process.ErrorDataReceived += (sender, line) => { }; // Drain, never log raw diagnostic errors.
                process.BeginErrorReadLine();
                if (!process.WaitForExit(15000))
                {
                    process.Kill();
                    payload = new Dictionary<string, object> { { "errorCode", "DIAGNOSIS_TIMEOUT" } };
                }
                else if (process.ExitCode == 7) payload = new Dictionary<string, object> { { "errorCode", "PWSH7_NOT_FOUND" } };
                else
                {
                    if (process.ExitCode != 0) throw new InvalidOperationException();
                    payload = SanitizeDiagnosis(Json.DeserializeObject(output.GetAwaiter().GetResult()) as Dictionary<string, object>);
                }
            }
        }
        catch
        {
            // Never publish process output, exception messages, file paths, or account data.
            payload = new Dictionary<string, object> { { "errorCode", "DIAGNOSIS_UNAVAILABLE" } };
        }
        var response = Evaluate(socket, "globalThis.__codexQuotaUiBuild ?? null");
        var remote = response.ContainsKey("result") ? response["result"] as Dictionary<string, object> : null;
        var active = remote != null && remote.ContainsKey("value") ? remote["value"] as Dictionary<string, object> : null;
        DescribeUiBuild(payload, NativeScript, active, ProductVersion);
        Evaluate(socket, "globalThis.__codexQuotaUpdateDiagnosis(" + Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
    }

    private static bool PageDataRequested(CdpSocket socket, out string requestId)
    {
        requestId = null;
        const string prefix = "__codexQuotaOfficial";
        var result = Evaluate(socket, "({needsData:globalThis[" + Json.Serialize(prefix + "NeedsData") + "]===true,id:globalThis[" +
            Json.Serialize(prefix + "RequestId") + "]??null})");
        var remote = result.ContainsKey("result") ? result["result"] as Dictionary<string, object> : null;
        var value = remote != null && remote.ContainsKey("value") ? remote["value"] as Dictionary<string, object> : null;
        if (value == null || !value.ContainsKey("needsData") || !(value["needsData"] is bool) || !(bool)value["needsData"]) return false;
        object id;
        if (value.TryGetValue("id", out id) && id != null)
        {
            if (!(id is string) || !ValidRequestId((string)id)) return false;
            requestId = (string)id;
        }
        return true;
    }

    private static void PublishOfficialPayload(CdpSocket socket, string requestId = null)
    {
        if (socket.Login.AccountKey == null) return;
        Evaluate(socket, "globalThis.__codexQuotaUpdateOfficial(" + Json.Serialize(SharedPayload(socket.Scope, socket.Generation)) + "," + Json.Serialize(requestId) + ")");
    }

    private static void PublishNetworkSettings(CdpSocket socket, string requestId, Dictionary<string, object> query)
    {
        Dictionary<string, object> result;
        lock (PayloadGate)
        {
            if (CurrentLogin != socket.Login) return;
            try { result = ChangeNetworkSettings(query); }
            catch (Exception error)
            {
                if (!(error is NetworkConfigurationException || error is ArgumentException || error is FormatException ||
                    error is InvalidOperationException || error is CryptographicException || error is IOException ||
                    error is UnauthorizedAccessException || error is System.Security.SecurityException)) throw;
                result = new Dictionary<string, object> { { "errorCode", "NETWORK_CONFIG_UNAVAILABLE" } };
            }
        }
        if (CurrentLogin == socket.Login)
            Evaluate(socket, "globalThis.__codexQuotaUpdateNetwork?.(" + Json.Serialize(result) + "," + Json.Serialize(requestId) + ")");
    }

    private static Dictionary<string, object> SharedPayload(string scope, int generation)
    {
        // ponytail: one fetch lock per helper; split by account only if concurrent accounts are supported.
        lock (PayloadGate)
        {
            var login = CurrentLogin;
            if (scope != login.Scope || generation != login.Generation) throw new IOException("Login session changed");
            var now = DateTimeOffset.UtcNow;
            var networkStamp = NetworkStamp();
            ResetNetworkCooldown(networkStamp, now);
            if (CachedPayloadScope != scope || CachedPayloadGeneration != generation) ConsecutivePayloadFailures = 0;
            if (!(CachedPayload != null && CachedPayloadScope == scope && now < CachedPayloadExpiresAt &&
                (CachedPayloadGeneration == generation || CachedServerCooldown)))
            {
                Dictionary<string, object> payload;
                CachedNetworkStamp = networkStamp;
                CurrentNetworkDiagnosis = SanitizeNetworkDiagnosis(new Dictionary<string, object>());
                CurrentNetworkDiagnosis["NetworkCheckedAt"] = now.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
                try
                {
                    var account = LoadOfficialConfiguration();
                    // File watcher delivery may lag the credential write; never fetch a new account for an old scope.
                    if (account != null && AccountFingerprint(account.AccountId) != login.AccountKey)
                        throw new InvalidOperationException();
                    payload = account == null
                        ? new Dictionary<string, object> { { "errorCode", "AUTH_REQUIRED" } }
                        : FetchOfficialPayload(account);
                }
                catch (WebException exception) { payload = WebErrorPayload(exception); }
                catch (NetworkConfigurationException exception) { payload = new Dictionary<string, object> { { "errorCode", exception.Code } }; }
                catch { payload = new Dictionary<string, object> { { "errorCode", "INVALID_RESPONSE" } }; }
                var errorCode = StringValue(payload, "errorCode");
                CurrentNetworkDiagnosis["LastRequestError"] = errorCode;
                if (errorCode != "") RecentUsage.Break(scope);
                payload["network"] = SanitizeNetworkDiagnosis(CurrentNetworkDiagnosis);
                if (payload.ContainsKey("planName")) LastPlan = new Dictionary<string, string> { { "scope", scope }, { "plan", StringValue(payload, "planName").ToLowerInvariant() } };
                var transient = errorCode == "NETWORK_ERROR" || errorCode == "REQUEST_TIMEOUT" || errorCode == "CONNECTION_FAILED" ||
                    errorCode == "PROXY_CONNECTION_FAILED" || errorCode == "DNS_FAILED" || errorCode == "TLS_FAILED";
                ConsecutivePayloadFailures = transient ? Math.Min(ConsecutivePayloadFailures + 1, 5) : 0;
                var seconds = transient ? Math.Min(900, 60 * (1 << (ConsecutivePayloadFailures - 1))) : errorCode == "" ? 5 : 60;
                CachedServerCooldown = errorCode == "RATE_LIMITED" || payload.ContainsKey("retryAfterSeconds");
                var networkFailure = transient || errorCode == "PROXY_AUTH_REQUIRED" || errorCode == "NETWORK_CONFIG_INVALID" || errorCode == "NETWORK_CONFIG_UNREADABLE";
                if (errorCode != "") payload["retryReason"] = CachedServerCooldown ? "server" : networkFailure ? "network" : "temporary";
                if (payload.ContainsKey("retryAfterSeconds")) seconds = Math.Max(seconds, (int)payload["retryAfterSeconds"]);
                CachedPayload = payload;
                CachedPayloadScope = scope;
                CachedPayloadGeneration = generation;
                CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(seconds);
            }
            // Keep same-account Retry-After across a token rewrite, but never reply to the stale page session.
            if (CurrentLogin != login)
                throw new IOException("Login session changed");
            var reply = new Dictionary<string, object>(CachedPayload);
            reply["networkGeneration"] = NetworkGeneration;
            if (StringValue(reply, "errorCode") != "")
            {
                reply["retryAt"] = CachedPayloadExpiresAt.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
                reply["retryAfterSeconds"] = Math.Max(1, (int)Math.Min(Int32.MaxValue, Math.Ceiling((CachedPayloadExpiresAt - DateTimeOffset.UtcNow).TotalSeconds)));
            }
            return reply;
        }
    }

    // The caller holds PayloadGate, including when processing a configuration watcher event.
    private static bool ResetNetworkCooldown(string stamp, DateTimeOffset now)
    {
        if (stamp == null || stamp == CachedNetworkStamp || CachedPayload == null || CachedServerCooldown ||
            CachedPayloadScope != CurrentLogin.Scope || StringValue(CachedPayload, "retryReason") != "network" || now >= CachedPayloadExpiresAt) return false;
        CachedNetworkStamp = stamp;
        CachedPayloadExpiresAt = DateTimeOffset.MinValue;
        ConsecutivePayloadFailures = 0;
        NetworkGeneration++;
        ModelDialReferences.Wake();
        return true;
    }

    private static OfficialConfiguration LoadOfficialConfiguration()
    {
        var path = Path.Combine(ConfigurationRoot(), "auth.json");
        if (!File.Exists(path)) return null;
        byte[] bytes;
        using (var file = File.OpenRead(path))
        {
            if (file.Length > 1024 * 1024) throw new InvalidOperationException("Invalid authentication JSON size");
            bytes = new byte[(int)file.Length];
            var read = 0;
            while (read < bytes.Length)
            {
                var count = file.Read(bytes, read, bytes.Length - read);
                if (count == 0) break;
                read += count;
            }
        }
        string accessToken = null, accountId = null;
        bool hasTokenFields = false;
        var quotas = new XmlDictionaryReaderQuotas { MaxDepth = 32, MaxStringContentLength = 1024 * 1024 };
        try
        {
            // Inspect the mode before extracting any OAuth fields, even when tokens precede the mode in the file.
            using (var reader = JsonReaderWriterFactory.CreateJsonReader(bytes, quotas))
            {
                if (reader.MoveToContent() != XmlNodeType.Element || reader.GetAttribute("type") != "object") return null;
                reader.ReadStartElement();
                while (reader.MoveToContent() == XmlNodeType.Element)
                {
                    if (reader.LocalName != "auth_mode" || reader.GetAttribute("type") != "string") { reader.Skip(); continue; }
                    var mode = reader.ReadElementContentAsString();
                    if (String.Equals(mode, "api", StringComparison.OrdinalIgnoreCase) ||
                        String.Equals(mode, "apikey", StringComparison.OrdinalIgnoreCase) ||
                        String.Equals(mode, "api_key", StringComparison.OrdinalIgnoreCase) ||
                        String.Equals(mode, "api-key", StringComparison.OrdinalIgnoreCase)) return null;
                }
            }
            using (var reader = JsonReaderWriterFactory.CreateJsonReader(bytes, quotas))
            {
                reader.MoveToContent();
                reader.ReadStartElement();
                while (reader.MoveToContent() == XmlNodeType.Element)
                {
                    if (reader.LocalName != "tokens") { reader.Skip(); continue; }
                    var type = reader.GetAttribute("type");
                    if (type == "null") return null;
                    if (type != "object") throw new InvalidOperationException("Invalid OAuth token structure");
                    reader.ReadStartElement();
                    while (reader.MoveToContent() == XmlNodeType.Element)
                    {
                        var name = reader.LocalName;
                        if (name != "account_id" && name != "access_token") { reader.Skip(); continue; }
                        hasTokenFields = true;
                        string value = null;
                        if (reader.GetAttribute("type") == "string") value = reader.ReadElementContentAsString();
                        else reader.Skip();
                        if (name == "account_id") accountId = value; else accessToken = value;
                    }
                    break;
                }
            }
        }
        catch (XmlException) { throw new InvalidOperationException("Invalid authentication JSON"); }
        finally { Array.Clear(bytes, 0, bytes.Length); }
        if (!hasTokenFields) return null;
        if (String.IsNullOrWhiteSpace(accessToken) || String.IsNullOrWhiteSpace(accountId))
            throw new InvalidOperationException();
        return new OfficialConfiguration
        {
            Url = "https://chatgpt.com/backend-api/wham/usage",
            AccessToken = accessToken,
            AccountId = accountId,
        };
    }

    private static Dictionary<string, object> FetchOfficialPayload(OfficialConfiguration official)
    {
        var login = CurrentLogin;
        var request = (HttpWebRequest)WebRequest.Create(official.Url);
        request.Method = "GET";
        request.Proxy = QuotaProxy();
        request.Timeout = 10000;
        request.ReadWriteTimeout = 10000;
        request.Accept = "application/json";
        request.Headers[HttpRequestHeader.Authorization] = "Bearer " + official.AccessToken;
        request.Headers["ChatGPT-Account-ID"] = official.AccountId;
        var response = ReadQuotaResponse(request);
        var planName = response != null && response.ContainsKey("plan_type") ? response["plan_type"] as string : null;
        var rateLimit = response != null && response.ContainsKey("rate_limit")
            ? response["rate_limit"] as Dictionary<string, object>
            : null;
        bool allowed, limitReached;
        if (String.IsNullOrWhiteSpace(planName) || rateLimit == null ||
            !BooleanValue(rateLimit, "allowed", out allowed) ||
            !BooleanValue(rateLimit, "limit_reached", out limitReached))
            throw new InvalidOperationException();
        var windows = new List<object>();
        var primary = OfficialWindowPayload(rateLimit, "primary_window", true);
        var secondary = OfficialWindowPayload(rateLimit, "secondary_window", false);
        if (primary != null) windows.Add(primary);
        if (secondary != null) windows.Add(secondary);
        var payload = new Dictionary<string, object> { { "planName", planName }, { "windows", windows } };
        if (CurrentLogin == login) RecentUsage.Record(AppDomain.CurrentDomain.BaseDirectory, AccountFingerprint(official.AccountId), login.Scope, payload, DateTimeOffset.UtcNow, observeClock: true);
        return payload;
    }

    private static class ReferencePlans
    {
        private static readonly object Gate = new object();
        private static string PathFor(string root, string accountKey)
        {
            if (accountKey == null || !Regex.IsMatch(accountKey, @"\A[A-Za-z0-9+/]{43}=\z")) throw new ArgumentException("Invalid account key");
            return Path.Combine(root, "account-reference-plans", accountKey.Replace('+', '-').Replace('/', '_').TrimEnd('=') + ".txt");
        }
        private static string Normalize(string plan) { return plan == "pro200-current" ? "pro200" : plan; }
        private static bool Valid(string plan) { return plan == "" || plan == "pro100" || plan == "pro200" || plan == "pro500"; }
        public static string Tier(string plan) { plan = Normalize(plan); return !String.IsNullOrEmpty(plan) && Valid(plan) ? plan.Substring(3) : ""; }
        public static string Read(string root, string accountKey)
        {
            if (accountKey == null) return "";
            lock (Gate)
            {
                try { var plan = Normalize(File.ReadAllText(PathFor(root, accountKey), Encoding.UTF8).Trim()); return Valid(plan) ? plan : ""; }
                catch (IOException) { return ""; }
                catch (UnauthorizedAccessException) { return ""; }
            }
        }
        public static void Write(string root, string accountKey, string plan)
        {
            plan = Normalize(plan);
            if (!Valid(plan)) throw new ArgumentException("Invalid reference plan");
            lock (Gate)
            {
                var path = PathFor(root, accountKey);
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
                try
                {
                    File.WriteAllText(temporary, plan, new UTF8Encoding(false));
                    if (File.Exists(path)) File.Replace(temporary, path, null); else File.Move(temporary, path);
                }
                finally { if (File.Exists(temporary)) File.Delete(temporary); }
            }
        }
    }

    private static class RecentUsage
    {
        private sealed class Sample
        {
            public DateTimeOffset At;
            public double Used, Reset;
            public string Segment;
        }
        private static readonly object Gate = new object();
        private static readonly Dictionary<string, Sample> Latest = new Dictionary<string, Sample>(StringComparer.OrdinalIgnoreCase);
        private static readonly HashSet<string> WriteFailures = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private static string ActiveScope, Segment = Guid.NewGuid().ToString("N");

        private static string Folder(string root, string accountKey)
        {
            return Path.Combine(root, "account-usage-history", accountKey.Replace('+', '-').Replace('/', '_').TrimEnd('='));
        }

        private static string ClockFolder(string account, long through, out int revision, out long boundary)
        {
            revision = 0;
            boundary = 0;
            var folder = account;
            if (!Directory.Exists(account)) return folder;
            foreach (var candidate in Directory.EnumerateDirectories(account, "clock-*"))
            {
                var parts = Path.GetFileName(candidate).Split('-');
                int ordinal;
                long start;
                if (parts.Length != 3 || parts[0] != "clock" || parts[1].Length != 8 || parts[2].Length != 19 ||
                    !Int32.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out ordinal) || ordinal <= revision ||
                    !Int64.TryParse(parts[2], NumberStyles.None, CultureInfo.InvariantCulture, out start) || start <= 0 || start > through) continue;
                revision = ordinal;
                boundary = start;
                folder = candidate;
            }
            return folder;
        }

        public static void Break(string scope)
        {
            lock (Gate) if (ActiveScope == scope) Segment = Guid.NewGuid().ToString("N");
        }

        private static List<Sample> ReadFile(string path, out string error)
        {
            error = null;
            var samples = new List<Sample>();
            try
            {
                using (var reader = new StreamReader(path, Encoding.UTF8, true))
                {
                    string line;
                    while ((line = reader.ReadLine()) != null)
                    {
                        if (line.Length == 0) { error = "HISTORY_CORRUPT"; continue; }
                        Dictionary<string, object> row = null;
                        try { row = Json.DeserializeObject(line) as Dictionary<string, object>; }
                        catch (ArgumentException) { }
                        catch (InvalidOperationException) { }
                        DateTimeOffset at;
                        double used, reset;
                        var segment = row == null ? "" : StringValue(row, "segment");
                        if (row == null || !DateTimeOffset.TryParseExact(StringValue(row, "at"), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ||
                            at.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) != Path.GetFileNameWithoutExtension(path) ||
                            !NumberValue(row, "used", out used) || used < 0 || used > 100 ||
                            !NumberValue(row, "reset", out reset) || reset < 0 || segment.Length == 0 || segment.Length > 128 ||
                            (samples.Count > 0 && samples[samples.Count - 1].At >= at))
                        { error = "HISTORY_CORRUPT"; continue; }
                        samples.Add(new Sample { At = at, Used = used, Reset = reset, Segment = segment });
                    }
                }
            }
            catch (IOException) { error = "HISTORY_READ_FAILED"; }
            catch (UnauthorizedAccessException) { error = "HISTORY_READ_FAILED"; }
            catch (System.Security.SecurityException) { error = "HISTORY_READ_FAILED"; }
            return samples;
        }

        public static void Record(string root, string accountKey, string scope, Dictionary<string, object> payload, DateTimeOffset now, bool observeClock = false)
        {
            var windows = payload["windows"] as List<object>;
            if (windows == null) return;
            Dictionary<string, object> weekly = null;
            foreach (var raw in windows)
            {
                var window = raw as Dictionary<string, object>;
                if (window != null && StringValue(window, "label") == "Weekly") { weekly = window; break; }
            }
            if (weekly == null) return;
            var account = Folder(root, accountKey);
            lock (Gate)
            {
                if (ActiveScope != scope) { ActiveScope = scope; Segment = Guid.NewGuid().ToString("N"); }
                try
                {
                    int revision;
                    long boundary;
                    var folder = ClockFolder(account, DateTimeOffset.MaxValue.UtcTicks, out revision, out boundary);
                    Sample latest;
                    if (!Latest.TryGetValue(folder, out latest))
                    {
                        if (Directory.Exists(folder))
                        {
                            var files = Directory.GetFiles(folder, "????-??-??.jsonl");
                            Array.Sort(files, StringComparer.Ordinal);
                            for (var index = files.Length - 1; index >= 0 && latest == null; index--)
                            {
                                string ignored;
                                var saved = ReadFile(files[index], out ignored);
                                if (ignored == "HISTORY_READ_FAILED") { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); return; }
                                if (saved.Count > 0) latest = saved[saved.Count - 1];
                            }
                        }
                        Latest[folder] = latest;
                    }
                    if (latest != null && latest.At == now) return;
                    if ((latest != null && latest.At > now) || boundary > now.UtcTicks)
                    {
                        if (!observeClock) return;
                        Latest.Remove(folder);
                        Segment = Guid.NewGuid().ToString("N");
                        folder = Path.Combine(account, String.Format(CultureInfo.InvariantCulture, "clock-{0:D8}-{1:D19}", revision + 1, now.UtcTicks));
                    }
                    var sample = new Sample { At = now.ToUniversalTime(), Used = Convert.ToDouble(weekly["usedPercent"], CultureInfo.InvariantCulture),
                        Reset = Convert.ToDouble(weekly["resetAt"], CultureInfo.InvariantCulture), Segment = Segment };
                    Directory.CreateDirectory(folder);
                    var path = Path.Combine(folder, sample.At.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + ".jsonl");
                    var bytes = new UTF8Encoding(false).GetBytes(Json.Serialize(new Dictionary<string, object> {
                        { "at", sample.At.ToString("o", CultureInfo.InvariantCulture) }, { "used", sample.Used }, { "reset", sample.Reset }, { "segment", sample.Segment } }) + "\n");
                    using (var stream = new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read))
                    {
                        if (stream.Length > 0)
                        {
                            stream.Seek(-1, SeekOrigin.End);
                            if (stream.ReadByte() != 10) stream.WriteByte(10);
                        }
                        stream.Seek(0, SeekOrigin.End);
                        stream.Write(bytes, 0, bytes.Length);
                        stream.Flush(true);
                    }
                    Latest[folder] = sample;
                    WriteFailures.Remove(account);
                }
                catch (IOException) { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); }
                catch (UnauthorizedAccessException) { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); }
                catch (System.Security.SecurityException) { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); }
            }
        }

        private static bool SameDeadline(Sample previous, Sample current, DateTimeOffset epoch)
        {
            var stillActive = previous.Reset > (current.At - epoch).TotalSeconds;
            return current.Reset == previous.Reset || (stillActive && Math.Abs(current.Reset - previous.Reset) <= 1);
        }

        private static bool IsMidCycleReset(Sample previous, Sample current, DateTimeOffset epoch)
        {
            var stillActive = previous.Reset > (current.At - epoch).TotalSeconds;
            return stillActive && SameDeadline(previous, current, epoch) && current.Used < previous.Used &&
                (current.Used == 0 || (previous.Used - current.Used >= 20 && current.Used <= 10));
        }

        public static object[][] SharedSamples(string root, string accountKey, DateTimeOffset now)
        {
            var epoch = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
            var first = now.AddDays(-14);
            var ordered = new List<Sample>();
            lock (Gate)
            {
                int revision;
                long boundary;
                var folder = ClockFolder(Folder(root, accountKey), now.UtcTicks, out revision, out boundary);
                for (var date = first.UtcDateTime.Date; date <= now.UtcDateTime.Date; date = date.AddDays(1))
                {
                    var path = Path.Combine(folder, date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + ".jsonl");
                    if (!File.Exists(path)) continue;
                    string error;
                    var samples = ReadFile(path, out error);
                    if (error != null) throw new IOException(error);
                    foreach (var sample in samples)
                    {
                        if (sample.At < first || sample.At > now || sample.At.UtcTicks < boundary) continue;
                        ordered.Add(sample);
                    }
                }
            }
            var subCycles = new int[ordered.Count];
            var cycle = 0;
            Sample prevActive = null;
            for (int i = 0; i < ordered.Count; i++)
            {
                var sample = ordered[i];
                if (sample.Reset <= (sample.At - epoch).TotalSeconds) { subCycles[i] = -1; continue; }
                if (prevActive != null && (!SameDeadline(prevActive, sample, epoch) || IsMidCycleReset(prevActive, sample, epoch))) cycle++;
                subCycles[i] = cycle;
                prevActive = sample;
            }
            var rows = new List<object[]>();
            var next = (long)(now - epoch).TotalSeconds;
            Sample lastEmitted = null;
            var lastEmittedCycle = -1;
            for (int i = ordered.Count - 1; i >= 0 && rows.Count < 2000; i--)
            {
                var sample = ordered[i];
                var seconds = (long)(sample.At - epoch).TotalSeconds;
                if (seconds > next) continue;
                // Never emit an earlier same-deadline pre-reset sample that would hide an in-cycle reset from peers.
                if (lastEmitted != null && subCycles[i] >= 0 && lastEmittedCycle >= 0 && subCycles[i] != lastEmittedCycle &&
                    SameDeadline(sample, lastEmitted, epoch) && !IsMidCycleReset(sample, lastEmitted, epoch)) continue;
                rows.Add(new object[] { seconds, sample.Used, (long)sample.Reset });
                lastEmitted = sample;
                lastEmittedCycle = subCycles[i];
                next = seconds - 300;
            }
            rows.Reverse();
            return rows.ToArray();
        }

        public static Dictionary<string, object> Read(string root, string accountKey, DateTimeOffset start, DateTimeOffset end,
            IEnumerable<object[]> external = null)
        {
            var result = new Dictionary<string, object> { { "requestedStartAt", start.ToString("o", CultureInfo.InvariantCulture) },
                { "requestedEndAt", end.ToString("o", CultureInfo.InvariantCulture) },
                { "sampledStartAt", null }, { "sampledEndAt", null }, { "usedPercent", null }, { "status", "insufficient_history" },
                { "coveredSeconds", 0d }, { "fullWindow", false }, { "coverageStartAt", null }, { "coverageEndAt", null },
                { "hasGaps", false }, { "historyError", null }, { "crossReset", false }, { "weeklyReset", false }, { "earlyReset", false }, { "resetAdjusted", false }, { "inCycleReset", false }, { "clockChanged", false },
                { "segments", new List<Dictionary<string, object>>() } };
            if (String.IsNullOrEmpty(accountKey)) { result["status"] = "unavailable"; return result; }
            var account = Folder(root, accountKey);
            lock (Gate)
            {
                if (WriteFailures.Contains(account)) { result["historyError"] = "HISTORY_WRITE_FAILED"; result["hasGaps"] = true; result["status"] = "unavailable"; }
                string[] files;
                try
                {
                    int revision;
                    long boundary;
                    // Measurements before and after a backward clock jump cannot share a UTC timeline.
                    var folder = ClockFolder(account, end.UtcTicks, out revision, out boundary);
                    if (boundary > start.UtcTicks) { result["hasGaps"] = true; result["clockChanged"] = true; }
                    files = Directory.GetFiles(folder, "????-??-??.jsonl");
                }
                catch (DirectoryNotFoundException) { files = new string[0]; }
                catch (IOException) { result["historyError"] = "HISTORY_READ_FAILED"; result["status"] = "unavailable"; return result; }
                catch (UnauthorizedAccessException) { result["historyError"] = "HISTORY_READ_FAILED"; result["status"] = "unavailable"; return result; }
                catch (System.Security.SecurityException) { result["historyError"] = "HISTORY_READ_FAILED"; result["status"] = "unavailable"; return result; }
                Array.Sort(files, StringComparer.Ordinal);
                var samples = new List<Sample>();
                var firstDay = start.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                var lastDay = end.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                bool selectedDamaged = false;
                for (int i = 0; i < files.Length; i++)
                {
                    var day = Path.GetFileNameWithoutExtension(files[i]);
                    var selected = String.CompareOrdinal(day, firstDay) >= 0 && String.CompareOrdinal(day, lastDay) <= 0;
                    if (!selected && result["coverageStartAt"] != null && i != files.Length - 1) continue;
                    string error;
                    var saved = ReadFile(files[i], out error);
                    if (error != null && selected)
                    {
                        result["historyError"] = error; result["hasGaps"] = true;
                        selectedDamaged = true;
                    }
                    if (saved.Count > 0)
                    {
                        if (result["coverageStartAt"] == null) result["coverageStartAt"] = saved[0].At.ToString("o", CultureInfo.InvariantCulture);
                        if (i == files.Length - 1) result["coverageEndAt"] = saved[saved.Count - 1].At.ToString("o", CultureInfo.InvariantCulture);
                        if (selected) foreach (var sample in saved) if (sample.At >= start && sample.At <= end) samples.Add(sample);
                    }
                }
                if (result["coverageStartAt"] != null && result["coverageEndAt"] == null)
                {
                    for (var i = files.Length - 2; i >= 0; i--)
                    {
                        string ignored;
                        var saved = ReadFile(files[i], out ignored);
                        if (saved.Count == 0) continue;
                        result["coverageEndAt"] = saved[saved.Count - 1].At.ToString("o", CultureInfo.InvariantCulture);
                        break;
                    }
                }
                if (selectedDamaged) { result["status"] = "unavailable"; return result; }
                if (external != null && !(bool)result["clockChanged"] && result["historyError"] == null)
                {
                    var origin = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
                    var extList = new List<Sample>();
                    foreach (var row in external)
                    {
                        var at = origin.AddSeconds(Convert.ToInt64(row[0]));
                        if (at < start || at > end) continue;
                        extList.Add(new Sample { At = at, Used = Convert.ToDouble(row[1]), Reset = Convert.ToDouble(row[2]) });
                    }
                    extList.Sort((a, b) => a.At.CompareTo(b.At));
                    var localResets = new List<Tuple<Sample, Sample, double>>();
                    Sample lp = null;
                    for (int i = 0; i < samples.Count; i++)
                    {
                        var s = samples[i];
                        if (s.Reset <= (s.At - origin).TotalSeconds) continue;
                        if (lp != null && (!SameDeadline(lp, s, origin) || IsMidCycleReset(lp, s, origin)))
                        {
                            var maxAfter = s.Used;
                            for (int j = i + 1; j < samples.Count; j++)
                            {
                                var sj = samples[j];
                                if (sj.Reset <= (sj.At - origin).TotalSeconds) continue;
                                if (!SameDeadline(s, sj, origin) || IsMidCycleReset(s, sj, origin)) break;
                                if (sj.Used > maxAfter) maxAfter = sj.Used;
                            }
                            localResets.Add(Tuple.Create(lp, s, maxAfter));
                        }
                        lp = s;
                    }
                    var extResets = new List<Tuple<Sample, Sample>>();
                    Sample ep = null;
                    foreach (var s in extList)
                    {
                        if (s.Reset <= (s.At - origin).TotalSeconds) continue;
                        if (ep != null && (!SameDeadline(ep, s, origin) || IsMidCycleReset(ep, s, origin))) extResets.Add(Tuple.Create(ep, s));
                        ep = s;
                    }
                    var resetConflict = false;
                    foreach (var lr in localResets)
                    {
                        var extSawPostReset = false;
                        foreach (var es in extList)
                        {
                            if (es.At < lr.Item2.At || es.Reset <= (es.At - origin).TotalSeconds) continue;
                            if (!SameDeadline(lr.Item2, es, origin) && SameDeadline(lr.Item1, es, origin)) { resetConflict = true; break; }
                            if (SameDeadline(lr.Item2, es, origin))
                            {
                                var afterSec = (es.At - lr.Item2.At).TotalSeconds;
                                if (afterSec < 300 && es.Used > lr.Item2.Used) { resetConflict = true; break; }
                                if (es.Used <= 10 && es.Used < lr.Item1.Used) extSawPostReset = true;
                                else if (!extSawPostReset && es.Used >= lr.Item1.Used && lr.Item3 < es.Used) { resetConflict = true; break; }
                            }
                        }
                        if (resetConflict) break;
                    }
                    if (!resetConflict) foreach (var er in extResets)
                    {
                        foreach (var ls in samples)
                        {
                            if (ls.At < er.Item2.At || ls.Reset <= (ls.At - origin).TotalSeconds) continue;
                            if (!SameDeadline(er.Item2, ls, origin) && SameDeadline(er.Item1, ls, origin)) { resetConflict = true; break; }
                            if (SameDeadline(er.Item2, ls, origin) && (ls.At - er.Item2.At).TotalSeconds < 300 && ls.Used > er.Item2.Used) { resetConflict = true; break; }
                        }
                        if (resetConflict) break;
                    }
                    if (!resetConflict)
                    {
                        var timeline = new SortedDictionary<DateTimeOffset, Sample>();
                        foreach (var sample in samples) timeline.Add(sample.At, sample);
                        foreach (var es in extList)
                        {
                            Sample existing;
                            if (timeline.TryGetValue(es.At, out existing))
                            {
                                if (existing.Used != es.Used || existing.Reset != es.Reset) return result;
                            }
                            else timeline.Add(es.At, es);
                        }
                        samples = new List<Sample>(timeline.Values);
                        string segment = null;
                        foreach (var sample in samples) if (sample.Segment != null) { segment = sample.Segment; break; }
                        foreach (var sample in samples)
                        {
                            if (sample.Segment == null) sample.Segment = segment;
                            else segment = sample.Segment;
                        }
                        if (samples.Count > 0)
                        {
                            var lower = samples[0].At;
                            var upper = samples[samples.Count - 1].At;
                            if (result["coverageStartAt"] == null || lower < DateTimeOffset.Parse((string)result["coverageStartAt"], CultureInfo.InvariantCulture))
                                result["coverageStartAt"] = lower.ToString("o", CultureInfo.InvariantCulture);
                            if (result["coverageEndAt"] == null || upper > DateTimeOffset.Parse((string)result["coverageEndAt"], CultureInfo.InvariantCulture))
                                result["coverageEndAt"] = upper.ToString("o", CultureInfo.InvariantCulture);
                        }
                    }
                }
                if (samples.Count == 0) return result;
                var first = samples[0]; var last = samples[samples.Count - 1];
                result["sampledStartAt"] = first.At.ToString("o", CultureInfo.InvariantCulture);
                result["sampledEndAt"] = last.At.ToString("o", CultureInfo.InvariantCulture);
                result["coveredSeconds"] = (last.At - first.At).TotalSeconds;
                if (last.At <= first.At) return result;
                var epoch = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
                Sample previous = null, periodStart = null;
                var periods = new List<Tuple<Sample, Sample>>();
                var crossed = false;
                var expired = false;
                foreach (var sample in samples)
                {
                    if (sample.Reset <= (sample.At - epoch).TotalSeconds)
                    {
                        if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                        periodStart = null;
                        expired = true; result["hasGaps"] = true;
                        continue;
                    }
                    if (previous != null)
                    {
                        if (sample.Segment != previous.Segment) result["hasGaps"] = true;
                        var stillActive = previous.Reset > (sample.At - epoch).TotalSeconds;
                        var sameDeadline = SameDeadline(previous, sample, epoch);
                        var midCycleReset = IsMidCycleReset(previous, sample, epoch);
                        var sameCycle = sameDeadline && !midCycleReset;
                        if (!sameCycle)
                        {
                            crossed = true; result["crossReset"] = true;
                            var adjusted = midCycleReset || sample.Reset <= previous.Reset || stillActive;
                            if (adjusted) result["resetAdjusted"] = true;
                            else result["weeklyReset"] = true;
                            if (midCycleReset) result["inCycleReset"] = true;
                            else if (adjusted) result["earlyReset"] = true;
                            if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                            periodStart = null;
                        }
                        else if (sample.Used < previous.Used) { result["status"] = "counter_decreased"; return result; }
                    }
                    if (periodStart == null) periodStart = sample;
                    previous = sample;
                }
                if (crossed || expired)
                {
                    if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                    if (periods.Count == 0)
                    {
                        if (crossed) result["status"] = "reset";
                        return result;
                    }
                    var segments = (List<Dictionary<string, object>>)result["segments"];
                    double observed = 0, seconds = 0;
                    foreach (var period in periods)
                    {
                        var amount = period.Item2.Used - period.Item1.Used;
                        observed += amount; seconds += (period.Item2.At - period.Item1.At).TotalSeconds;
                        segments.Add(new Dictionary<string, object> { { "startAt", period.Item1.At.ToString("o", CultureInfo.InvariantCulture) },
                            { "endAt", period.Item2.At.ToString("o", CultureInfo.InvariantCulture) }, { "usedPercent", amount } });
                    }
                    result["sampledStartAt"] = segments[0]["startAt"]; result["sampledEndAt"] = segments[segments.Count - 1]["endAt"];
                    result["coveredSeconds"] = seconds;
                    result["usedPercent"] = observed; result["status"] = "partial";
                    return result;
                }
                result["usedPercent"] = last.Used - first.Used;
                // Classify coverage at the renderer's timestamp precision after exact sample selection.
                var full = (first.At - start).Ticks < TimeSpan.TicksPerMillisecond && (end - last.At).Ticks < TimeSpan.TicksPerMillisecond &&
                    !(bool)result["hasGaps"] && result["historyError"] == null;
                result["status"] = full ? "ok" : "partial"; result["fullWindow"] = full;
                return result;
            }
        }
    }

    private static Dictionary<string, object> ReadQuotaResponse(HttpWebRequest request)
    {
        using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
        using (deadline.Token.Register(request.Abort))
        {
            try
            {
                using (var http = (HttpWebResponse)request.GetResponse())
                using (var reader = new StreamReader(http.GetResponseStream()))
                {
                    var text = new StringBuilder();
                    var buffer = new char[4096];
                    int count;
                    while ((count = reader.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        if (text.Length + count > 1024 * 1024) throw new InvalidOperationException("Quota response is too large");
                        text.Append(buffer, 0, count);
                    }
                    return Json.DeserializeObject(text.ToString()) as Dictionary<string, object>;
                }
            }
            catch (Exception error)
            {
                // Only our elapsed deadline turns an aborted request/body read into a timeout.
                var webError = error as WebException;
                if (!deadline.IsCancellationRequested || !(error is IOException ||
                    (webError != null && webError.Status == WebExceptionStatus.RequestCanceled))) throw;
                throw new WebException("Quota request timed out", error, WebExceptionStatus.Timeout, null);
            }
        }
    }

    private static Dictionary<string, object> OfficialWindowPayload(
        Dictionary<string, object> rateLimit,
        string name,
        bool required)
    {
        object raw;
        if (!rateLimit.TryGetValue(name, out raw) || raw == null)
        {
            if (required) throw new InvalidOperationException();
            return null;
        }
        var window = raw as Dictionary<string, object>;
        if (window == null) throw new InvalidOperationException();
        double used, seconds, resetAt;
        if (!NumberValue(window, "used_percent", out used) || used < 0 || used > 100 ||
            !NumberValue(window, "limit_window_seconds", out seconds) || seconds <= 0 ||
            !NumberValue(window, "reset_at", out resetAt) || resetAt < 0)
            throw new InvalidOperationException();
        var label = Math.Abs(seconds - 18000) < 0.5
            ? "5h"
            : Math.Abs(seconds - 604800) < 0.5 ? "Weekly" : (seconds / 60).ToString("0") + " min";
        return new Dictionary<string, object>
        {
            { "label", label }, { "usedPercent", used }, { "resetAt", resetAt }
        };
    }

    private static IWebProxy QuotaProxy()
    {
        CurrentNetworkDiagnosis = SanitizeNetworkDiagnosis(new Dictionary<string, object>());
        CurrentNetworkDiagnosis["NetworkCheckedAt"] = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture);
        try
        {
            return SettingsProxy(ReadNetworkSettings(out CachedNetworkStamp), CurrentNetworkDiagnosis);
        }
        catch (NetworkConfigurationException) { throw; }
        catch (UnauthorizedAccessException) { throw new NetworkConfigurationException("NETWORK_CONFIG_UNREADABLE"); }
        catch (IOException) { throw new NetworkConfigurationException("NETWORK_CONFIG_UNREADABLE"); }
        catch (System.Security.SecurityException) { throw new NetworkConfigurationException("NETWORK_CONFIG_UNREADABLE"); }
        catch (CryptographicException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
        catch (ArgumentException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
        catch (FormatException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
        catch (InvalidOperationException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
    }

    private static IWebProxy SettingsProxy(Dictionary<string, object> settings, Dictionary<string, object> diagnosis)
    {
        var mode = StringValue(settings, "mode");
        if (diagnosis != null)
        {
            diagnosis["NetworkMode"] = mode;
            diagnosis["ProxySource"] = StringValue(settings, "source");
        }
        if (mode == "system") return WebRequest.DefaultWebProxy;
        var uri = NetworkProxyUri(DecryptNetworkProxy(StringValue(settings, "proxyProtected")));
        if (diagnosis != null) diagnosis["ProxyEndpoint"] = ProxyEndpoint(uri);
        var proxy = new WebProxy(new Uri(ProxyEndpoint(uri)));
        if (!String.IsNullOrEmpty(uri.UserInfo))
        {
            var credentials = uri.UserInfo.Split(new[] { ':' }, 2);
            proxy.Credentials = new NetworkCredential(Uri.UnescapeDataString(credentials[0]),
                credentials.Length == 2 ? Uri.UnescapeDataString(credentials[1]) : "");
        }
        return proxy;
    }

    // Quota requests and their diagnostic context are serialized by PayloadGate.
    private static Dictionary<string, object> CurrentNetworkDiagnosis;

    private sealed class NetworkConfigurationException : Exception
    {
        internal readonly string Code;
        internal NetworkConfigurationException(string code) : base(code) { Code = code; }
    }

    private static readonly string[] NetworkSources = { "default", "explicit", "legacy-process-https", "legacy-user-https",
        "legacy-process-http", "legacy-user-http", "legacy-file", "legacy-default" };
    private static readonly string[] NetworkErrors = { "REQUEST_TIMEOUT", "PROXY_CONNECTION_FAILED", "CONNECTION_FAILED",
        "DNS_FAILED", "TLS_FAILED", "PROXY_AUTH_REQUIRED", "AUTH_REQUIRED", "ACCESS_DENIED", "RATE_LIMITED", "NETWORK_ERROR",
        "NETWORK_CONFIG_INVALID", "NETWORK_CONFIG_UNREADABLE", "INVALID_RESPONSE" };
    private const string NetworkSettingsName = "network-settings.json";

    private static string NetworkStamp(string text)
    {
        using (var hash = SHA256.Create()) return Convert.ToBase64String(hash.ComputeHash(Encoding.UTF8.GetBytes(text)));
    }

    private static string NetworkStamp()
    {
        var path = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, NetworkSettingsName);
        try { return NetworkStamp(File.ReadAllText(path, Encoding.UTF8)); }
        catch (FileNotFoundException) { return ""; }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
    }

    private static string ProxyEndpoint(Uri uri)
    {
        return uri.Scheme + "://" + uri.Host + ":" + uri.Port.ToString(CultureInfo.InvariantCulture);
    }

    private static Uri NetworkProxyUri(string value)
    {
        Uri uri;
        // .NET Framework HttpWebRequest supports HTTP proxies (including CONNECT for HTTPS targets), not HTTPS proxies.
        if (String.IsNullOrWhiteSpace(value) || !Uri.TryCreate(value.Trim(), UriKind.Absolute, out uri) ||
            uri.Scheme != "http" || String.IsNullOrEmpty(uri.Host) || uri.Port <= 0 ||
            uri.AbsolutePath != "/" || uri.Query.Length != 0 || uri.Fragment.Length != 0)
            throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        return uri;
    }

    private static string DecryptNetworkProxy(string encrypted)
    {
        return new UTF8Encoding(false, true).GetString(ProtectedData.Unprotect(Convert.FromBase64String(encrypted),
            null, DataProtectionScope.CurrentUser));
    }

    private static Dictionary<string, object> ValidateNetworkSettings(string json)
    {
        var settings = Json.DeserializeObject(json) as Dictionary<string, object>;
        object version;
        if (settings == null || !settings.TryGetValue("version", out version) || !(version is int) || (int)version != 1)
            throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        var mode = StringValue(settings, "mode");
        var source = StringValue(settings, "source");
        if (Array.IndexOf(NetworkSources, source) < 0 ||
            (mode != "system" && mode != "proxy") ||
            (mode == "system" && source != "default" && source != "explicit" && source != "legacy-default") ||
            (mode == "proxy" && (source == "default" || source == "legacy-default")))
            throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        if (mode == "proxy") NetworkProxyUri(DecryptNetworkProxy(StringValue(settings, "proxyProtected")));
        else if (settings.ContainsKey("proxyProtected")) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        return settings;
    }

    private static Dictionary<string, object> ReadNetworkSettings()
    {
        string stamp;
        return ReadNetworkSettings(out stamp);
    }

    private static Dictionary<string, object> ReadNetworkSettings(out string stamp)
    {
        stamp = null;
        var path = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, NetworkSettingsName);
        try
        {
            var json = File.ReadAllText(path, Encoding.UTF8);
            stamp = NetworkStamp(json);
            return ValidateNetworkSettings(json);
        }
        catch (FileNotFoundException) { }
        // Missing settings is an existing installation: preserve its previous selection once, then stop consulting it.
        var settings = MigrateNetworkSettings();
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            var json = Json.Serialize(settings);
            File.WriteAllText(temporary, json, new UTF8Encoding(false));
            try { File.Move(temporary, path); }
            catch (IOException)
            {
                // Another helper or explicit configuration may have won the race. Its valid settings take precedence.
                json = File.ReadAllText(path, Encoding.UTF8);
                stamp = NetworkStamp(json);
                return ValidateNetworkSettings(json);
            }
            stamp = NetworkStamp(json);
        }
        finally
        {
            try { File.Delete(temporary); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
        return settings;
    }

    private static Dictionary<string, object> ChangeNetworkSettings(Dictionary<string, object> query)
    {
        if (query == null) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        var mode = StringValue(query, "mode");
        var address = StringValue(query, "endpoint");
        if (mode == "" && query.Count != 0 || mode == "system" && (query.Count != 1 || address != "") ||
            mode == "proxy" && (query.Count != 2 || address.Length > 512) ||
            (mode != "" && mode != "system" && mode != "proxy")) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        var endpoint = mode == "proxy" ? NetworkProxyUri(address) : null;
        if (endpoint != null && endpoint.UserInfo.Length != 0) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        Dictionary<string, object> config = null;
        var status = new Dictionary<string, object>();
        try { config = ReadNetworkSettings(); SettingsProxy(config, status); }
        catch (Exception error)
        {
            if (mode == "" || !(error is ArgumentException || error is FormatException || error is InvalidOperationException ||
                error is NetworkConfigurationException || error is CryptographicException)) throw;
            config = null; // An explicit selection can replace malformed settings without losing the old backup.
        }
        if (mode == "" || (config != null && StringValue(status, "NetworkMode") == mode &&
            (endpoint == null || new Uri(StringValue(status, "ProxyEndpoint")) == new Uri(ProxyEndpoint(endpoint))))) return status;
        config = new Dictionary<string, object> { { "version", 1 }, { "mode", mode }, { "source", "explicit" } };
        if (endpoint != null)
            config["proxyProtected"] = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(endpoint.AbsoluteUri), null, DataProtectionScope.CurrentUser));
        var root = AppDomain.CurrentDomain.BaseDirectory;
        var path = Path.Combine(root, NetworkSettingsName);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllText(temporary, Json.Serialize(config), new UTF8Encoding(false));
            if (File.Exists(path))
            {
                var backups = new DirectoryInfo(Path.Combine(root, "..", "backups"));
                if (backups.Exists && (backups.Attributes & FileAttributes.ReparsePoint) != 0) throw new IOException("Network backups are linked");
                var backup = backups.CreateSubdirectory("network-" + Guid.NewGuid().ToString("N")).FullName;
                File.Replace(temporary, path, Path.Combine(backup, NetworkSettingsName));
                try
                {
                    var previous = backups.GetDirectories("network-*").Where(directory => {
                        Guid id;
                        return (directory.Attributes & FileAttributes.ReparsePoint) == 0 &&
                            Guid.TryParseExact(directory.Name.Substring("network-".Length), "N", out id) &&
                            File.Exists(Path.Combine(directory.FullName, NetworkSettingsName));
                    }).OrderByDescending(directory => directory.CreationTimeUtc).ThenByDescending(directory => directory.Name).Skip(5);
                    foreach (var older in previous)
                    {
                        var files = older.GetFileSystemInfos();
                        if (files.Length != 1 || files[0].Name != NetworkSettingsName || !(files[0] is FileInfo) ||
                            (files[0].Attributes & FileAttributes.ReparsePoint) != 0) continue;
                        files[0].Delete();
                        older.Delete();
                    }
                }
                catch (IOException error) { LogStartup("network-backup-retained", 0, error); }
                catch (UnauthorizedAccessException error) { LogStartup("network-backup-retained", 0, error); }
            }
            else File.Move(temporary, path);
        }
        finally { File.Delete(temporary); }
        status.Clear();
        SettingsProxy(config, status);
        return status;
    }

    private static Dictionary<string, object> MigrateNetworkSettings()
    {
        string value = null, source = "legacy-default";
        foreach (var variable in new[] { "HTTPS_PROXY", "HTTP_PROXY" })
        {
            foreach (var target in new[] { EnvironmentVariableTarget.Process, EnvironmentVariableTarget.User })
            {
                var candidate = Environment.GetEnvironmentVariable(variable, target);
                if (String.IsNullOrWhiteSpace(candidate)) continue;
                try { NetworkProxyUri(candidate); }
                catch (NetworkConfigurationException) { LogStartup("legacy-proxy-unsupported", 0); continue; }
                value = candidate;
                source = "legacy-" + (target == EnvironmentVariableTarget.Process ? "process-" : "user-") +
                    (variable == "HTTPS_PROXY" ? "https" : "http");
                break;
            }
            if (!String.IsNullOrWhiteSpace(value)) break;
        }
        if (String.IsNullOrWhiteSpace(value))
        {
            try
            {
                value = new UTF8Encoding(false, true).GetString(ProtectedData.Unprotect(
                    File.ReadAllBytes(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "api-proxy.dat")),
                    null, DataProtectionScope.CurrentUser));
                if (!String.IsNullOrWhiteSpace(value)) source = "legacy-file";
            }
            catch (FileNotFoundException) { }
        }
        var settings = new Dictionary<string, object> {
            { "version", 1 }, { "mode", String.IsNullOrWhiteSpace(value) ? "system" : "proxy" }, { "source", source }
        };
        if (!String.IsNullOrWhiteSpace(value))
        {
            NetworkProxyUri(value);
            settings["proxyProtected"] = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(value.Trim()),
                null, DataProtectionScope.CurrentUser));
        }
        return settings;
    }

    private static Dictionary<string, object> SanitizeNetworkDiagnosis(Dictionary<string, object> raw)
    {
        var mode = StringValue(raw, "NetworkMode");
        var source = StringValue(raw, "ProxySource");
        var error = StringValue(raw, "LastRequestError");
        string endpoint = null, checkedAt = null;
        Uri uri;
        var rawEndpoint = StringValue(raw, "ProxyEndpoint");
        if (mode == "proxy" && Uri.TryCreate(rawEndpoint, UriKind.Absolute, out uri) && uri.Scheme == "http" &&
            !String.IsNullOrEmpty(uri.Host) && uri.Port > 0 && uri.UserInfo.Length == 0 && uri.AbsolutePath == "/" &&
            uri.Query.Length == 0 && uri.Fragment.Length == 0)
            endpoint = ProxyEndpoint(uri);
        DateTimeOffset date;
        if (DateTimeOffset.TryParseExact(StringValue(raw, "NetworkCheckedAt"),
            new[] { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz" }, CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal, out date) && date.Offset == TimeSpan.Zero)
            checkedAt = date.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
        return new Dictionary<string, object> {
            { "NetworkMode", mode == "system" || mode == "proxy" ? mode : "unknown" },
            { "ProxySource", Array.IndexOf(NetworkSources, source) >= 0 ? source : "unknown" },
            { "ProxyEndpoint", endpoint }, { "LastRequestError", Array.IndexOf(NetworkErrors, error) >= 0 ? error : null },
            { "NetworkCheckedAt", checkedAt }
        };
    }

    private static bool NumberValue(Dictionary<string, object> values, string key, out double value)
    {
        value = 0;
        object raw;
        if (!values.TryGetValue(key, out raw) || !(raw is int || raw is long || raw is decimal || raw is double || raw is float)) return false;
        value = Convert.ToDouble(raw, CultureInfo.InvariantCulture);
        return !Double.IsNaN(value) && !Double.IsInfinity(value);
    }

    private static bool BooleanValue(Dictionary<string, object> values, string key, out bool value)
    {
        value = false;
        if (!values.ContainsKey(key) || !(values[key] is bool)) return false;
        value = (bool)values[key];
        return true;
    }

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

    private static uint LaunchWithDebugging(string appId, int port)
    {
        var portText = port.ToString(CultureInfo.InvariantCulture);
        return LaunchRegisteredApp(appId,
            "--remote-debugging-address=127.0.0.1 --remote-debugging-port=" + portText +
            " --remote-allow-origins=http://127.0.0.1:" + portText);
    }

    private static void RelaunchWithRemoteDebugging(CodexProcessInfo expected)
    {
        var current = FindMatchingCodexRoot(expected);
        if (current == null || HasRemoteDebuggingPort(current.CommandLine)) return;
        // MSIX registration can time out during an update. Retry once before touching the client.
        string appId;
        try { appId = FindInstalledCodexAppId(); }
        catch (TimeoutException)
        {
            current = FindMatchingCodexRoot(expected);
            if (current == null || HasRemoteDebuggingPort(current.CommandLine)) return;
            LogStartup("package-query-retry", current.ProcessId);
            appId = FindInstalledCodexAppId();
            current = FindMatchingCodexRoot(expected);
            if (current == null || HasRemoteDebuggingPort(current.CommandLine)) return;
        }
        var port = FindAvailableLoopbackPort();
        using (var process = Process.GetProcessById(current.ProcessId))
        {
            if (process.Handle == IntPtr.Zero) throw new InvalidOperationException("Codex process handle is unavailable");
            var expectedTicks = ManagementDateTimeConverter.ToDateTime(current.CreationDate).ToUniversalTime().Ticks;
            // Hold the handle and reject PID reuse; WMI has microsecond precision.
            if (process.StartTime.ToUniversalTime().Ticks / 10 != expectedTicks / 10 ||
                !String.Equals(Path.GetFullPath(process.MainModule.FileName), Path.GetFullPath(current.ExecutablePath), StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("Codex process identity changed before relaunch");
            process.Kill();
            if (!process.WaitForExit(5000)) throw new TimeoutException("Codex did not exit before debug relaunch");
        }
        // A concurrent root may only be a short-lived single-instance forwarder.
        // Always submit the replacement launch after exit; Codex owns its instance lock.
        LaunchWithDebugging(appId, port);
    }

    private static CodexProcessInfo FindMatchingCodexRoot(CodexProcessInfo expected)
    {
        foreach (var current in FindCodexRootProcesses())
            if (current.Identity == expected.Identity && String.Equals(current.ExecutablePath, expected.ExecutablePath, StringComparison.OrdinalIgnoreCase))
                return current;
        return null;
    }

    private static string FindInstalledCodexAppId()
    {
        // Resolve the registered app identity, including its manifest application ID.
        var command = "$ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.Encoding]::UTF8; " +
            "$package=Get-AppxPackage -Name OpenAI.Codex | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1; " +
            "if (-not $package) { throw 'Codex is not installed for the current user' }; " +
            "$apps=@((Get-AppxPackageManifest -Package $package.PackageFullName).Package.Applications.Application | " +
            "Where-Object { $_.Executable.Replace([char]92,[char]47) -ieq 'app/ChatGPT.exe' }); " +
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

    private static bool IsCodexRootProcess(string executablePath, string commandLine)
    {
        if (String.IsNullOrWhiteSpace(executablePath) || String.IsNullOrWhiteSpace(commandLine) ||
            !String.Equals(Path.GetFileName(executablePath), "ChatGPT.exe", StringComparison.OrdinalIgnoreCase) ||
            Regex.IsMatch(commandLine, "(?:^|\\s)--type=", RegexOptions.IgnoreCase)) return false;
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

    private static Task WaitForCodexStartAsync()
    {
        return Task.Run(() => WaitForCodexWindow());
    }

    private static void WaitForCodexWindow()
    {
        // Window events work in the limited user session; kernel process-trace subscriptions may not.
        var ownerThread = GetCurrentThreadId();
        NativeMessage message;
        PeekMessage(out message, IntPtr.Zero, 0, 0, 0); // Create the queue before callbacks can post to it.
        var pending = true;
        var startupGrace = false;
        Exception callbackError = null;
        WinEventCallback callback = (hook, kind, window, objectId, childId, thread, time) =>
        {
            try
            {
                if (window == IntPtr.Zero || objectId != 0 || childId != 0 || !IsCodexWindow(window)) return;
                if (!pending)
                {
                    pending = true;
                    startupGrace = true;
                    if (!PostThreadMessage(ownerThread, 0x8001, UIntPtr.Zero, IntPtr.Zero))
                        callbackError = new Win32Exception(Marshal.GetLastWin32Error());
                }
            }
            catch (Exception error)
            {
                // Never throw across the native callback boundary.
                callbackError = error;
                PostThreadMessage(ownerThread, 0x8001, UIntPtr.Zero, IntPtr.Zero);
            }
        };
        var callbackHandle = GCHandle.Alloc(callback);
        var foregroundHook = IntPtr.Zero;
        var shownHook = IntPtr.Zero;
        try
        {
            // WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS: no DLL injection, no self-dialog loop.
            foregroundHook = SetWinEventHook(0x0003, 0x0003, IntPtr.Zero, callback, 0, 0, 2);
            shownHook = SetWinEventHook(0x8002, 0x8002, IntPtr.Zero, callback, 0, 0, 2);
            if (foregroundHook == IntPtr.Zero || shownHook == IntPtr.Zero)
                throw new InvalidOperationException("Codex window observation could not start");
            while (true)
            {
                if (callbackError != null) throw new IOException("Codex window observation failed", callbackError);
                if (pending)
                {
                    pending = false;
                    if (startupGrace) Thread.Sleep(2000); // One coalesced startup delay, before process discovery.
                    startupGrace = false;
                    if (InspectCodexStartup()) return;
                    continue;
                }
                var received = GetMessage(out message, IntPtr.Zero, 0, 0);
                if (received == 0) return;
                if (received < 0) throw new Win32Exception(Marshal.GetLastWin32Error());
                TranslateMessage(ref message);
                DispatchMessage(ref message);
            }
        }
        finally
        {
            if (shownHook != IntPtr.Zero) UnhookWinEvent(shownHook);
            if (foregroundHook != IntPtr.Zero) UnhookWinEvent(foregroundHook);
            callbackHandle.Free();
        }
    }

    private static bool IsCodexWindow(IntPtr window)
    {
        uint processId;
        GetWindowThreadProcessId(window, out processId);
        if (processId == 0) return false;
        try
        {
            using (var process = Process.GetProcessById((int)processId))
                return String.Equals(process.ProcessName, "ChatGPT", StringComparison.OrdinalIgnoreCase);
        }
        catch (ArgumentException) { return false; } // A short-lived window may already have closed.
        catch (InvalidOperationException) { return false; }
        catch (Win32Exception) { return false; }
    }

    private static bool InspectCodexStartup()
    {
        var roots = FindCodexRootProcesses();
        foreach (var root in roots)
            if (HasRemoteDebuggingPort(root.CommandLine)) return true;
        foreach (var root in roots)
        {
            if (ObservedCodexRoots.Contains(root.Identity)) continue;
            WithLauncherLock(() =>
            {
                // Claim each new identity once, and only after obtaining the launcher lock.
                if (!ObservedCodexRoots.Add(root.Identity)) return;
                LogStartup("relaunch-requested", root.ProcessId);
                try
                {
                    RelaunchWithRemoteDebugging(root);
                    LogStartup("relaunch-returned", root.ProcessId);
                }
                catch (Exception error)
                {
                    LogStartup("relaunch-failed", root.ProcessId, error);
                    throw;
                }
            });
        }
        return IsDebuggableCodexRunning();
    }

    private static async Task<List<CdpTarget>> FindTargetsAsync()
    {
        var processIds = new HashSet<int>();
        foreach (var process in FindCodexRootProcesses()) processIds.Add(process.ProcessId);
        if (processIds.Count == 0) throw new InvalidOperationException("Codex is not running");

        HashSet<string> ports;
        try { ports = FindUnreportedPorts(processIds); }
        catch (ManagementException) { ports = new HashSet<string>(); }
        catch (UnauthorizedAccessException) { ports = new HashSet<string>(); }
        var matches = new List<CdpTarget>();
        var attempted = new HashSet<string>();
        for (var pass = 0; pass < 2; pass++)
        {
            if (pass == 1)
            {
                if (matches.Count > 0) break;
                ports = await FindListeningPortsAsync(processIds);
            }
            foreach (var endpoint in ports)
            {
                if (!attempted.Add(endpoint)) continue;
                try
                {
                    var request = (HttpWebRequest)WebRequest.Create("http://" + endpoint + "/json/list");
                    request.Proxy = null;
                    request.AllowAutoRedirect = false;
                    request.Timeout = 3000;
                    request.ReadWriteTimeout = 3000;
                    using (var deadline = new CancellationTokenSource(3000))
                    using (deadline.Token.Register(request.Abort))
                    using (var response = (HttpWebResponse)request.GetResponse())
                    using (var reader = new StreamReader(response.GetResponseStream()))
                    {
                        var values = Json.DeserializeObject(reader.ReadToEnd()) as object[];
                        if (values == null) continue;
                        var pages = new List<CdpTarget>();
                        foreach (var value in values)
                        {
                            var item = value as Dictionary<string, object>;
                            if (item == null) continue;
                            var target = new CdpTarget
                            {
                                Type = StringValue(item, "type"),
                                Title = StringValue(item, "title"),
                                Url = StringValue(item, "url"),
                                WebSocketDebuggerUrl = StringValue(item, "webSocketDebuggerUrl")
                            };
                            if (target.Type == "page" &&
                                IsCodexPageUrl(target.Url) &&
                                IsLocalCdpWebSocket(target.WebSocketDebuggerUrl, request.RequestUri.Port, request.RequestUri.DnsSafeHost))
                            {
                                pages.Add(target);
                            }
                        }
                        matches.AddRange(pages);
                    }
                }
                catch
                {
                    // Ignore unrelated local listeners and ports that are closing.
                }
            }
        }
        if (matches.Count == 0) throw new InvalidOperationException("Codex page target is unavailable");
        return matches;
    }

    private static bool IsCodexPageUrl(string value)
    {
        const string mainPage = "app://-/index.html";
        if (value == null || !value.StartsWith(mainPage, StringComparison.OrdinalIgnoreCase) ||
            (value.Length != mainPage.Length && value[mainPage.Length] != '?' && value[mainPage.Length] != '#')) return false;
        foreach (Match route in Regex.Matches(value, @"[?&]initialRoute=([^&#]*)", RegexOptions.IgnoreCase))
            if (Regex.IsMatch(Uri.UnescapeDataString(route.Groups[1].Value), @"(?:^|[/\-])overlay(?:/|\z)", RegexOptions.IgnoreCase)) return false;
        return true;
    }

    private static bool IsLocalCdpWebSocket(string value, int port, string host = null)
    {
        Uri uri;
        IPAddress address;
        return Uri.TryCreate(value, UriKind.Absolute, out uri) && uri.Scheme == "ws" && uri.Port == port &&
            String.IsNullOrEmpty(uri.UserInfo) && (host == null || uri.DnsSafeHost == host) && IPAddress.TryParse(uri.DnsSafeHost, out address) &&
            (IPAddress.Loopback.Equals(address) || IPAddress.IPv6Loopback.Equals(address));
    }

    private static async Task<HashSet<string>> FindListeningPortsAsync(HashSet<int> processIds)
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "netstat.exe"),
            Arguments = "-ano -p tcp",
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        using (var process = Process.Start(startInfo))
        {
            if (process == null) throw new InvalidOperationException("netstat failed");
            var stdout = process.StandardOutput.ReadToEndAsync();
            var stderr = process.StandardError.ReadToEndAsync();
            if (!process.WaitForExit(3000))
            {
                process.Kill();
                throw new TimeoutException("Local listener discovery timed out");
            }
            await stderr;
            if (process.ExitCode != 0) throw new IOException("Local listener discovery failed");
            var output = await stdout;
            var ports = new HashSet<string>();
            foreach (var line in output.Split('\n'))
            {
                var parts = Regex.Split(line.Trim(), "\\s+");
                if (parts.Length < 5 || parts[0] != "TCP") continue;
                int pid;
                if (!Int32.TryParse(parts[4], out pid) || !processIds.Contains(pid)) continue;
                var match = Regex.Match(parts[1], "^(127\\.0\\.0\\.1|\\[::1\\]):(\\d+)$");
                int port;
                if (!match.Success || !Int32.TryParse(match.Groups[2].Value, out port) || port < 1 || port > 65535) continue;
                var host = match.Groups[1].Value;
                if (parts[2] == (host == "[::1]" ? "[::]:0" : "0.0.0.0:0")) ports.Add(host + ":" + port);
            }
            return ports;
        }
    }

    private static HashSet<string> FindUnreportedPorts(HashSet<int> processIds)
    {
        // Some systems omit a reachable loopback socket from netstat and report state 0 via CIM.
        // Treat it only as a candidate; FindTargetsAsync still verifies the real Codex CDP page.
        var ports = new HashSet<string>();
        using (var searcher = new ManagementObjectSearcher(@"root\StandardCimv2",
            "SELECT LocalAddress, LocalPort, RemoteAddress, RemotePort, State, OwningProcess FROM MSFT_NetTCPConnection WHERE (State = 0 OR State = 2) AND RemotePort = 0"))
        using (var rows = searcher.Get())
        {
            foreach (ManagementObject row in rows)
            using (row)
            {
                if (row["State"] == null || row["LocalPort"] == null || row["RemotePort"] == null || row["OwningProcess"] == null) continue;
                IPAddress local, remote;
                if (!IPAddress.TryParse(Convert.ToString(row["LocalAddress"]), out local) ||
                    !IPAddress.TryParse(Convert.ToString(row["RemoteAddress"]), out remote)) continue;
                var port = Convert.ToInt32(row["LocalPort"]);
                var state = Convert.ToInt32(row["State"]);
                if ((state == 0 || state == 2) && Convert.ToInt32(row["RemotePort"]) == 0 &&
                    processIds.Contains(Convert.ToInt32(row["OwningProcess"])) && port > 0 && port <= 65535 &&
                    (IPAddress.Loopback.Equals(local) && IPAddress.Any.Equals(remote) ||
                     IPAddress.IPv6Loopback.Equals(local) && IPAddress.IPv6Any.Equals(remote)))
                    ports.Add((IPAddress.Loopback.Equals(local) ? "127.0.0.1:" : "[::1]:") + port);
            }
        }
        return ports;
    }

    private static Dictionary<string, object> SendCommand(
        CdpSocket socket,
        string method,
        Dictionary<string, object> parameters)
    {
        var id = Interlocked.Increment(ref NextCommandId);
        var request = new Dictionary<string, object>
        {
            { "id", id },
            { "method", method },
            { "params", parameters }
        };
        // Bound active commands, while idle page event listeners stay blocking and timer-free.
        using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
        using (deadline.Token.Register(socket.Close))
        {
            socket.SendText(Json.Serialize(request));

            while (true)
            {
                var message = socket.ReceiveText();
                var root = Json.DeserializeObject(message) as Dictionary<string, object>;
                if (root == null || !root.ContainsKey("id"))
                {
                    if (socket.OnEvent != null) socket.OnEvent(message);
                    // Runtime.enable replays console history; only queue requests from the live session.
                    var observed = method == "Runtime.enable" ? null : ReadConsoleRequest(root);
                    if (observed != null) socket.PendingEvents.Enqueue(observed);
                    continue;
                }
                if (Convert.ToInt32(root["id"]) != id) continue;
                if (root.ContainsKey("error")) throw new InvalidOperationException("CDP command failed");
                return root.ContainsKey("result")
                    ? root["result"] as Dictionary<string, object> ?? new Dictionary<string, object>()
                    : new Dictionary<string, object>();
            }
        }
    }

    private static Dictionary<string, object> Evaluate(
        CdpSocket socket,
        string expression)
    {
        var result = SendCommand(socket, "Runtime.evaluate", new Dictionary<string, object>
        {
            { "expression", expression },
            { "returnByValue", true }
        });
        var value = result.ContainsKey("result")
            ? result["result"] as Dictionary<string, object>
            : null;
        if (value != null && value.ContainsKey("subtype") && StringValue(value, "subtype") == "error")
            throw new InvalidOperationException("Runtime evaluation failed");
        return result;
    }

    private static class ModelDialReferences
    {
        private const string SourceUrl = "https://modeldial.com/subscriptions?period=week&view=insights";
        private const string SnapshotUrl = "https://raw.githubusercontent.com/DrFanghaiz/codex-usage-card/main/data/modeldial-weekly-v1.json";
        private const int MaximumResponse = 524288;
        private const int MaximumPageResponse = 1048576;
        private const int MaximumScriptResponse = 1572864;
        private const int MaximumAssets = 16;
        private static readonly int[] CheckIntervalsHours = { 24, 1, 3, 6 };
        private static readonly string[] CatalogTiers = { "plus", "100", "200", "500" };
        private static readonly string[] LegacyAnchors = { "gpt-6-astra", "gpt-6.1-sol" };
        private static readonly string[] Gpt62Models = { "gpt-6.2-astra", "gpt-6.2-sol" };
        private static readonly object Gate = new object();
        private static volatile Dictionary<string, object> Current = Empty();
        private static CancellationTokenSource wakeSignal;

        private static Dictionary<string, object> Empty()
        {
            return new Dictionary<string, object> { { "plans", null }, { "apiPlans", null }, { "catalogSourceUrl", null }, { "legacy", null }, { "legacyErrorCode", null }, { "lastAttemptAt", null }, { "lastSuccessAt", null }, { "errorCode", null }, { "failureCount", 0 }, { "parserVersion", null } };
        }

        private static DateTimeOffset? Stamp(object raw, DateTimeOffset now)
        {
            DateTimeOffset stamp;
            return raw is string && DateTimeOffset.TryParseExact((string)raw, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out stamp) && stamp <= now.AddMinutes(5)
                ? (DateTimeOffset?)stamp : null;
        }

        private static bool HasCatalogModels(Dictionary<string, object> models)
        {
            return models.Keys.Any(model => Regex.IsMatch(model, @"\Agpt-6(?:\.[0-9]+)?-astra\z")) &&
                models.Keys.Any(model => Regex.IsMatch(model, @"\Agpt-6(?:\.[0-9]+)?-sol\z"));
        }

        public static Dictionary<string, object> Parse(string html, bool api = false)
        {
            if (html == null || html.Length > MaximumPageResponse || !Regex.IsMatch(html, @"Token\s*(?:单位\s*)?[：:]\s*亿"))
                throw new InvalidDataException("ModelDial token unit missing");
            var plans = new Dictionary<string, object>();
            foreach (var tier in CatalogTiers) plans[tier] = new Dictionary<string, object>();
            foreach (Match anchor in Regex.Matches(html, @"<a\b(?<attrs>[^>]*\bhref\s*=\s*""[^""]*calc_row=[^""]*""[^>]*)>(?<body>[\s\S]*?)</a>", RegexOptions.IgnoreCase))
            {
                var quota = Regex.Match(anchor.Groups["body"].Value, @"<span\b[^>]*class\s*=\s*""[^""]*" + (api ? "apiValue" : "quotaNumber") + @"[^""]*""[^>]*>(?<value>[\s\S]*?)</span>", RegexOptions.IgnoreCase);
                if (!quota.Success) continue;
                var attrs = WebUtility.HtmlDecode(anchor.Groups["attrs"].Value);
                if (!Regex.IsMatch(attrs, @"(?:[?&])period=week(?:&|""|\s)")) continue;
                var id = Regex.Match(attrs, @"(?:[?&])calc_row=(?<id>[^&""\s]+)").Groups["id"].Value;
                var row = Regex.Match(id, @"\Aopenai-(?<tier>plus|pro-5x|pro-100|pro-200|pro-500)-(?<model>gpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol))(?:-[0-9]{8})?\z");
                if (!row.Success) continue;
                var tier = row.Groups["tier"].Value;
                tier = tier == "plus" ? "plus" : tier == "pro-5x" ? "100" : tier.Substring(4);
                var models = (Dictionary<string, object>)plans[tier];
                var model = row.Groups["model"].Value;
                var text = WebUtility.HtmlDecode(Regex.Replace(quota.Groups["value"].Value, "<[^>]*>", "")).Trim();
                decimal tokens;
                var number = api ? Regex.Match(text, @"\AAPI\s*等值\s*≈?\s*\$(?<number>(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]+)?)\z").Groups["number"].Value : text.TrimStart('≈').Trim();
                if (!(api ? number.Length > 0 : Regex.IsMatch(text, @"\A≈?\s*[0-9]+(?:\.[0-9]+)?\z")) ||
                    !Decimal.TryParse(number, NumberStyles.AllowThousands | NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out tokens) || tokens <= 0 || tokens > 100000 || models.ContainsKey(model))
                    throw new InvalidDataException("Invalid or ambiguous ModelDial row");
                models[model] = (double)(api ? tokens : tokens * 100000000m);
            }
            foreach (Dictionary<string, object> models in plans.Values)
                if (!api && !HasCatalogModels(models)) throw new InvalidDataException("Incomplete ModelDial plans");
            return plans;
        }

        private static string RowLiteral(string script, int start)
        {
            int depth = 0;
            bool quoted = false, escaped = false;
            for (var index = start; index < script.Length; index++)
            {
                var value = script[index];
                if (quoted) { if (escaped) escaped = false; else if (value == '\\') escaped = true; else if (value == '"') quoted = false; }
                else if (value == '"') quoted = true;
                else if (value == '{') depth++;
                else if (value == '}' && --depth == 0) return script.Substring(start, index + 1 - start);
            }
            throw new InvalidDataException("Incomplete ModelDial row");
        }

        private static void ReadWeeklyAmounts(Dictionary<string, object> row, out double tokens, out double usd)
        {
            if (!NumberValue(row, "weekly_tokens", out tokens) || tokens <= 0 || tokens > 10000000000000 ||
                !NumberValue(row, "weekly_api_equivalent_usd", out usd) || usd <= 0 || usd > 10000000)
                throw new InvalidDataException("Invalid ModelDial weekly amounts");
        }

        private static void ParseWeeklyCatalog(string script, Dictionary<string, object> result)
        {
            var plans = CatalogTiers.ToDictionary(tier => tier, tier => (object)new Dictionary<string, object>());
            var apiPlans = CatalogTiers.ToDictionary(tier => tier, tier => (object)new Dictionary<string, object>());
            var rows = new Dictionary<string, string>();
            foreach (Match match in Regex.Matches(script, @"\{\s*""id""\s*:\s*""(?<id>openai-(?<tier>plus|pro-100|pro-200|pro-500)-(?<model>gpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol))(?:-[0-9]{8})?)"""))
            {
                var id = match.Groups["id"].Value;
                var literal = RowLiteral(script, match.Index);
                string existing;
                if (rows.TryGetValue(id, out existing))
                {
                    if (existing != literal) throw new InvalidDataException("Conflicting ModelDial catalog row");
                    continue;
                }
                rows.Add(id, literal);
                var row = Json.DeserializeObject(literal) as Dictionary<string, object>;
                if (row == null) throw new InvalidDataException("Invalid ModelDial catalog identity");
                var status = StringValue(row, "record_status");
                if (status == "historical" || Object.Equals(row.ContainsKey("archive") ? row["archive"] : null, true)) continue;
                var key = match.Groups["tier"].Value;
                var tier = key == "plus" ? "plus" : key.Substring(4);
                double price, tokens, usd;
                if (StringValue(row, "provider") != "openai" || StringValue(row, "currency") != "USD" ||
                    StringValue(row, "plan") != (tier == "plus" ? "Plus" : "Pro " + tier) || status != "current" ||
                    !Object.Equals(row.ContainsKey("archive") ? row["archive"] : null, false) || !Object.Equals(row.ContainsKey("conflict") ? row["conflict"] : null, false) ||
                    !NumberValue(row, "monthly_price", out price) || price != (tier == "plus" ? 20 : Int32.Parse(tier, CultureInfo.InvariantCulture)))
                    throw new InvalidDataException("Invalid ModelDial catalog identity");
                if (!NumberValue(row, "weekly_tokens", out tokens) || tokens <= 0 || tokens > 10000000000000)
                    throw new InvalidDataException("Invalid ModelDial weekly tokens");
                var model = match.Groups["model"].Value;
                var tierModels = (Dictionary<string, object>)plans[tier];
                if (tierModels.ContainsKey(model)) throw new InvalidDataException("Conflicting current ModelDial catalog row");
                tierModels[model] = tokens;
                if (NumberValue(row, "weekly_api_equivalent_usd", out usd) && usd > 0 && usd <= 10000000)
                    ((Dictionary<string, object>)apiPlans[tier])[model] = usd;
            }
            if (!plans.Values.Cast<Dictionary<string, object>>().All(HasCatalogModels))
                throw new InvalidDataException("Incomplete ModelDial weekly catalog");
            result["plans"] = plans; result["apiPlans"] = apiPlans;
        }

        public static Dictionary<string, object> ParseLegacy(string script)
        {
            // Read literal row objects only; downloaded JavaScript is never executed.
            if (script == null || script.Length > MaximumScriptResponse) throw new InvalidDataException("ModelDial script too large");
            var models = new Dictionary<string, object>(); var apiModels = new Dictionary<string, object>();
            var migrated = script.Contains("replace(/^openai-pro-20x-(gpt-(?:6(?:\\.1-sol|-astra|-sol)|5\\.6-sol))$/,\"openai-pro-200-$1\")") &&
                Regex.IsMatch(script, @"""OpenAI:Pro 20x""\s*===\s*\w+\s*\?\s*""OpenAI:Pro 200""");
            foreach (var model in LegacyAnchors.Concat(Gpt62Models))
            {
                var matches = Regex.Matches(script, "\\{\\s*\"id\"\\s*:\\s*\"openai-pro-20x-" + Regex.Escape(model) + "\"");
                var canonical = matches.Count == 0;
                // A current Pro 200 row is not evidence of a legacy 6.2 allowance.
                if (canonical && Gpt62Models.Contains(model)) continue;
                if (canonical && migrated) matches = Regex.Matches(script, "\\{\\s*\"id\"\\s*:\\s*\"openai-pro-200-" + Regex.Escape(model) + "\"");
                if (matches.Count == 0 || !canonical && matches.Count != 1) throw new InvalidDataException("Missing or ambiguous legacy reference");
                string literal = null;
                foreach (Match match in matches)
                {
                    var candidate = RowLiteral(script, match.Index);
                    if (literal != null && candidate != literal) throw new InvalidDataException("Conflicting canonical reference");
                    literal = candidate;
                }
                var row = Json.DeserializeObject(literal) as Dictionary<string, object>;
                double tokens, usd, price;
                if (row == null || StringValue(row, "provider") != "openai" || StringValue(row, "currency") != "USD" ||
                    StringValue(row, "plan") != (canonical ? "Pro 200" : "Pro 20x") || StringValue(row, "record_status") != (canonical ? "current" : "historical") ||
                    !NumberValue(row, "monthly_price", out price) || price != 200)
                    throw new InvalidDataException("Invalid legacy weekly reference");
                ReadWeeklyAmounts(row, out tokens, out usd);
                if (canonical)
                {
                    object raw; var calculation = row.TryGetValue("calculation", out raw) ? raw as Dictionary<string, object> : null;
                    double multiplier, previousTokens, previousUsd;
                    if (!row.ContainsKey("archive") || !(row["archive"] is bool) || (bool)row["archive"] ||
                        !row.ContainsKey("conflict") || !(row["conflict"] is bool) || (bool)row["conflict"] || calculation == null ||
                        StringValue(calculation, "previous_record_id") != "openai-pro-200-" + model + "-20261005" ||
                        !NumberValue(calculation, "allowance_multiplier", out multiplier) || multiplier != 2 ||
                        !NumberValue(calculation, "previous_weekly_tokens", out previousTokens) || previousTokens <= 0 ||
                        !NumberValue(calculation, "previous_weekly_api_equivalent_usd", out previousUsd) || previousUsd <= 0 ||
                        // Source JSON rounds the explicit weekly fields independently of the previous-record fields.
                        Math.Abs(tokens - previousTokens * multiplier) > tokens * 1e-14 || Math.Abs(usd - previousUsd * multiplier) > usd * 1e-14)
                        throw new InvalidDataException("Unproven legacy allowance migration");
                }
                models[model] = tokens; apiModels[model] = usd;
            }
            return new Dictionary<string, object> { { "models", models }, { "apiModels", apiModels } };
        }

        public static Tuple<string, string> ReadWeeklyAsset(string html, Func<string, string> fetchAsset)
        {
            if (html == null || html.Length > MaximumPageResponse) throw new InvalidDataException("ModelDial HTML too large");
            if (fetchAsset == null) throw new InvalidDataException("ModelDial asset fetch unavailable");
            const string pathPattern = @"""(?<path>/_next/static/chunks/[A-Za-z0-9_-]+\.js)""";
            var references = Regex.Matches(html.Replace("\\\"", "\""), @"\[(?<assets>[^\[\]]{1,4096})\],""SubscriptionPage""");
            var manifest = references.Cast<Match>().SelectMany(reference => Regex.Matches(reference.Groups["assets"].Value, pathPattern).Cast<Match>());
            var scripts = Regex.Matches(html, @"<script\b[^>]*\bsrc\s*=\s*" + pathPattern, RegexOptions.IgnoreCase).Cast<Match>();
            var paths = manifest.Reverse().Concat(scripts.Reverse()).Select(match => match.Groups["path"].Value).Distinct(StringComparer.Ordinal).Take(MaximumAssets);
            var timer = Stopwatch.StartNew();
            foreach (var path in paths)
            {
                if (timer.ElapsedMilliseconds >= 2 * IoDeadlineMilliseconds) break;
                var url = "https://modeldial.com" + path;
                string script;
                try { script = fetchAsset(url); }
                catch (Exception error) when (error is WebException || error is InvalidDataException) { continue; }
                if (script == null || script.Length > MaximumScriptResponse) continue;
                if (script.Contains("\"weekly_tokens\"") && script.Contains("\"weekly_api_equivalent_usd\"") &&
                    (script.Contains("openai-pro-20x-") || script.Contains("openai-pro-200-")))
                    return Tuple.Create(url, script);
            }
            throw new InvalidDataException("ModelDial weekly data asset unavailable");
        }

        public static Dictionary<string, object> CollectWeekly(string html, Func<string, string> fetchAsset, DateTimeOffset now)
        {
            var collected = new Dictionary<string, object> { { "schemaVersion", 1 }, { "period", "week" }, { "source", "modeldial" } };
            var checkedAt = now.ToString("o", CultureInfo.InvariantCulture);
            Tuple<string, string> asset = null;
            try { asset = ReadWeeklyAsset(html, fetchAsset); }
            catch (InvalidDataException) { }
            if (asset != null)
            {
                try
                {
                    ParseWeeklyCatalog(asset.Item2, collected);
                    collected["catalogSourceUrl"] = asset.Item1;
                    collected["lastSuccessAt"] = checkedAt;
                }
                catch (Exception error) when (error is InvalidDataException || error is ArgumentException || error is InvalidOperationException) { }
                try
                {
                    var legacy = ParseLegacy(asset.Item2);
                    legacy["sourceUrl"] = asset.Item1; legacy["checkedAt"] = checkedAt;
                    collected["legacy"] = legacy;
                }
                catch (Exception error) when (error is InvalidDataException || error is ArgumentException || error is InvalidOperationException) { }
            }
            if (!collected.ContainsKey("plans"))
            {
                try
                {
                    collected["plans"] = Parse(html);
                    collected["catalogSourceUrl"] = SourceUrl;
                    collected["lastSuccessAt"] = checkedAt;
                }
                catch (InvalidDataException) { }
            }
            if (collected.ContainsKey("plans") && !collected.ContainsKey("apiPlans"))
            {
                try { collected["apiPlans"] = Parse(html, true); }
                catch (InvalidDataException) { }
            }
            if (!collected.ContainsKey("plans") && !collected.ContainsKey("legacy")) throw new InvalidDataException("No verified ModelDial weekly references");
            return collected;
        }

        private static Dictionary<string, object> Load(string path, DateTimeOffset now, out bool hadFailureCount)
        {
            hadFailureCount = false;
            if (!File.Exists(path) || new FileInfo(path).Length > MaximumResponse) return Empty();
            Dictionary<string, object> saved;
            try { saved = Json.DeserializeObject(File.ReadAllText(path, Encoding.UTF8)) as Dictionary<string, object>; }
            catch (ArgumentException) { return Empty(); }
            catch (InvalidOperationException) { return Empty(); }
            if (saved != null) hadFailureCount = saved.ContainsKey("failureCount");
            return ValidateState(saved, now);
        }

        private static bool IsSourceAsset(string url)
        {
            return Regex.IsMatch(url ?? "", @"\Ahttps://modeldial\.com/_next/static/chunks/[A-Za-z0-9_-]+\.js\z");
        }

        private static Dictionary<string, object> ValidateState(Dictionary<string, object> saved, DateTimeOffset now)
        {
            var state = Empty();
            if (saved == null) return state;
            foreach (var key in new[] { "lastAttemptAt", "lastSuccessAt" })
            {
                object raw;
                var stamp = saved.TryGetValue(key, out raw) ? Stamp(raw, now) : null;
                if (stamp.HasValue) state[key] = stamp.Value.ToString("o", CultureInfo.InvariantCulture);
            }
            object rawPlans;
            var plans = saved.TryGetValue("plans", out rawPlans) ? rawPlans as Dictionary<string, object> : null;
            if (plans != null && state["lastSuccessAt"] != null)
            {
                var validated = new Dictionary<string, object>();
                foreach (var tier in CatalogTiers)
                {
                    object rawModels;
                    var models = plans.TryGetValue(tier, out rawModels) ? rawModels as Dictionary<string, object> : null;
                    if (models == null || !HasCatalogModels(models)) { validated.Clear(); break; }
                    var values = new Dictionary<string, object>();
                    foreach (var item in models)
                    {
                        double value;
                        if (!Regex.IsMatch(item.Key, @"\Agpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol)\z") || !NumberValue(models, item.Key, out value) || value <= 0 || value > 10000000000000)
                        { values.Clear(); break; }
                        values[item.Key] = value;
                    }
                    if (values.Count != models.Count || values.Count == 0) { validated.Clear(); break; }
                    validated[tier] = values;
                }
                if (validated.Count == 4) state["plans"] = validated;
            }
            if (state["plans"] == null) state["lastSuccessAt"] = null;
            var catalogSource = StringValue(saved, "catalogSourceUrl");
            if (state["plans"] != null && (catalogSource == SourceUrl || IsSourceAsset(catalogSource))) state["catalogSourceUrl"] = catalogSource;
            object rawApiPlans;
            var apiPlans = saved.TryGetValue("apiPlans", out rawApiPlans) ? rawApiPlans as Dictionary<string, object> : null;
            var tokenPlans = state["plans"] as Dictionary<string, object>;
            if (apiPlans != null && tokenPlans != null)
            {
                var validated = new Dictionary<string, object>();
                foreach (var tier in CatalogTiers)
                {
                    object rawModels; var models = apiPlans.TryGetValue(tier, out rawModels) ? rawModels as Dictionary<string, object> : null;
                    if (models == null) { validated.Clear(); break; }
                    var values = new Dictionary<string, object>();
                    foreach (var item in models)
                    {
                        double value;
                        if (!((Dictionary<string, object>)tokenPlans[tier]).ContainsKey(item.Key) || !NumberValue(models, item.Key, out value) || value <= 0 || value > 10000000) { values.Clear(); break; }
                        values[item.Key] = value;
                    }
                    if (values.Count != models.Count) { validated.Clear(); break; }
                    validated[tier] = values;
                }
                if (validated.Count == 4) state["apiPlans"] = validated;
            }
            object rawLegacy;
            var legacy = saved.TryGetValue("legacy", out rawLegacy) ? rawLegacy as Dictionary<string, object> : null;
            if (legacy != null && legacy.ContainsKey("checkedAt") && Stamp(legacy["checkedAt"], now).HasValue &&
                IsSourceAsset(StringValue(legacy, "sourceUrl")))
            {
                bool valid = true; var validated = new Dictionary<string, object>();
                foreach (var key in new[] { "models", "apiModels" })
                {
                    object rawModels; var models = legacy.TryGetValue(key, out rawModels) ? rawModels as Dictionary<string, object> : null;
                    if (models == null || !LegacyAnchors.All(models.ContainsKey)) { valid = false; break; }
                    var values = new Dictionary<string, object>();
                    foreach (var model in models.Keys)
                    {
                        double value;
                        if ((!LegacyAnchors.Contains(model) && !Gpt62Models.Contains(model)) || !NumberValue(models, model, out value) ||
                            value <= 0 || value > (key == "models" ? 10000000000000 : 10000000)) { valid = false; break; }
                        values[model] = value;
                    }
                    if (!valid) break;
                    validated[key] = values;
                }
                if (valid && new HashSet<string>(((Dictionary<string, object>)validated["models"]).Keys)
                    .SetEquals(((Dictionary<string, object>)validated["apiModels"]).Keys))
                {
                    validated["sourceUrl"] = legacy["sourceUrl"]; validated["checkedAt"] = legacy["checkedAt"]; state["legacy"] = validated;
                }
            }
            if (StringValue(saved, "legacyErrorCode") == "REFERENCE_CHECK_FAILED") state["legacyErrorCode"] = "REFERENCE_CHECK_FAILED";
            if (StringValue(saved, "errorCode") == "REFERENCE_CHECK_FAILED") state["errorCode"] = "REFERENCE_CHECK_FAILED";
            var parserVersion = StringValue(saved, "parserVersion");
            if (!String.IsNullOrEmpty(parserVersion) && parserVersion.Length <= 32) state["parserVersion"] = parserVersion;
            object failures;
            state["failureCount"] = saved.TryGetValue("failureCount", out failures) && failures is int && (int)failures >= 0 && (int)failures <= 3
                ? (int)failures : state["errorCode"] != null || state["legacyErrorCode"] != null ? 1 : 0;
            return state;
        }

        private static void Save(string path, Dictionary<string, object> state)
        {
            var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllText(temporary, Json.Serialize(state), new UTF8Encoding(false));
                if (File.Exists(path)) File.Replace(temporary, path, null); else File.Move(temporary, path);
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
        }

        public static Dictionary<string, object> ReadPublishedSnapshot(string json, DateTimeOffset now)
        {
            if (String.IsNullOrEmpty(json) || json.Length > MaximumResponse) throw new InvalidDataException("ModelDial snapshot too large or empty");
            var saved = Json.DeserializeObject(json) as Dictionary<string, object>;
            object version;
            if (saved == null || !saved.TryGetValue("schemaVersion", out version) || !Object.Equals(version, 1) ||
                StringValue(saved, "period") != "week" || StringValue(saved, "source") != "modeldial")
                throw new InvalidDataException("Invalid ModelDial snapshot contract");
            var clean = ValidateState(saved, now);
            if (clean["catalogSourceUrl"] == null)
            {
                clean["plans"] = null; clean["apiPlans"] = null; clean["lastSuccessAt"] = null;
            }
            return clean;
        }

        private static void ApplyWeekly(Dictionary<string, object> state, Dictionary<string, object> incoming, DateTimeOffset now)
        {
            var oldest = now.AddDays(-2);
            var verified = Stamp(incoming["lastSuccessAt"], now);
            if (state["errorCode"] != null && incoming["plans"] != null && verified.HasValue && verified.Value >= oldest &&
                verified.Value >= (Stamp(state["lastSuccessAt"], now) ?? DateTimeOffset.MinValue))
            {
                foreach (var key in new[] { "plans", "apiPlans", "catalogSourceUrl", "lastSuccessAt" }) state[key] = incoming[key];
                state["errorCode"] = null;
            }
            var previous = state["legacy"] as Dictionary<string, object>;
            var legacy = incoming["legacy"] as Dictionary<string, object>;
            if (state["legacyErrorCode"] != null && legacy != null)
            {
                verified = Stamp(legacy["checkedAt"], now);
                if (verified.HasValue && verified.Value >= oldest && (previous == null || verified.Value >= Stamp(previous["checkedAt"], now)))
                {
                    state["legacy"] = legacy; state["legacyErrorCode"] = null;
                }
            }
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<string> fetch, Func<string, string> fetchAsset = null, Func<string> fetchSnapshot = null, bool force = false)
        {
            lock (Gate)
            {
                var path = Path.Combine(root, "modeldial-state.json");
                var state = Empty();
                try
                {
                    bool hadFailureCount;
                    state = Load(path, now, out hadFailureCount);
                    var attempt = Stamp(state["lastAttemptAt"], now);
                    var savedParser = StringValue(state, "parserVersion");
                    var upgradedFailure = (state["errorCode"] != null || state["legacyErrorCode"] != null) &&
                        (!String.IsNullOrEmpty(savedParser) ? savedParser != ProductVersion : hadFailureCount);
                    var due = !attempt.HasValue || upgradedFailure ||
                        (force ? now >= attempt.Value.AddSeconds(10) : now >= attempt.Value.AddHours(CheckIntervalsHours[(int)state["failureCount"]]));
                    if (due)
                    {
                        state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                        state["errorCode"] = "REFERENCE_CHECK_FAILED";
                        state["legacyErrorCode"] = "REFERENCE_CHECK_FAILED";
                        state["parserVersion"] = ProductVersion;
                        state["failureCount"] = Math.Min(3, (upgradedFailure ? 0 : (int)state["failureCount"]) + 1);
                        Save(path, state);
                        if (fetchSnapshot != null)
                        {
                            try { ApplyWeekly(state, ReadPublishedSnapshot(fetchSnapshot(), now), now); }
                            catch (Exception error) when (error is WebException || error is IOException || error is InvalidDataException || error is ArgumentException || error is InvalidOperationException) { }
                        }
                        if (state["errorCode"] != null || state["legacyErrorCode"] != null)
                        {
                            try
                            {
                                var snapshot = CollectWeekly(fetch(), fetchAsset, now);
                                ApplyWeekly(state, ReadPublishedSnapshot(Json.Serialize(snapshot), now), now);
                            }
                            catch (Exception error) when (error is WebException || error is IOException || error is InvalidDataException || error is ArgumentException || error is FormatException || error is InvalidOperationException ||
                                error is CryptographicException || error is System.Security.SecurityException || error is NetworkConfigurationException) { }
                        }
                        if (state["errorCode"] == null) state["failureCount"] = 0;
                        Save(path, state);
                    }
                }
                catch (Exception error)
                {
                    if (!(error is WebException || error is IOException || error is InvalidDataException || error is UnauthorizedAccessException || error is ArgumentException ||
                        error is FormatException || error is InvalidOperationException || error is CryptographicException ||
                        error is System.Security.SecurityException || error is NetworkConfigurationException)) throw;
                    state["errorCode"] = "REFERENCE_CHECK_FAILED";
                    state["legacyErrorCode"] = "REFERENCE_CHECK_FAILED";
                    if ((int)state["failureCount"] == 0) state["failureCount"] = 1;
                    if (state["lastAttemptAt"] == null) state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                }
                state["nextCheckAt"] = (Stamp(state["lastAttemptAt"], now) ?? now).AddHours(CheckIntervalsHours[(int)state["failureCount"]]).ToString("o", CultureInfo.InvariantCulture);
                Current = state;
                return new Dictionary<string, object>(state);
            }
        }

        public static void RefreshNow(string root)
        {
            Check(root, DateTimeOffset.UtcNow, Fetch, FetchPublic, () => FetchPublic(SnapshotUrl), force: true);
        }

        public static void Wake()
        {
            CancellationTokenSource signal;
            lock (Gate) signal = wakeSignal;
            if (signal != null) { try { signal.Cancel(); } catch (ObjectDisposedException) { } }
        }

        public static Dictionary<string, object> Snapshot(string planName, string selectedProTier)
        {
            var state = Current;
            if (selectedProTier == "200-current") selectedProTier = "200";
            var tier = String.Equals(planName, "plus", StringComparison.OrdinalIgnoreCase) ? "plus" :
                String.Equals(planName, "pro", StringComparison.OrdinalIgnoreCase) &&
                    (selectedProTier == "100" || selectedProTier == "200" || selectedProTier == "500") ? selectedProTier : null;
            var plans = state["plans"] as Dictionary<string, object>;
            if (tier == "200" && plans == null)
            {
                // ModelDial's explicit weekly fields, not the insights chart's monthly totals.
                var legacy = state["legacy"] as Dictionary<string, object>;
                return new Dictionary<string, object> { { "planName", planName }, { "selectedPlan", "pro200" },
                    { "models", legacy != null ? legacy["models"] : new Dictionary<string, object> { { "gpt-6-astra", 849560154d }, { "gpt-6.1-sol", 4782528501.084447d } } },
                    { "apiModels", legacy != null ? legacy["apiModels"] : new Dictionary<string, object> { { "gpt-6-astra", 1313.419998084d }, { "gpt-6.1-sol", 942.1581147136362d } } },
                    { "referenceKind", "legacy20x" }, { "referenceSnapshotAt", legacy != null ? ((string)legacy["checkedAt"]).Substring(0, 10) : "2026-10-30" },
                    { "referenceSourceUrl", legacy != null ? legacy["sourceUrl"] : "https://modeldial.com/_next/static/chunks/0yf-t1ygnk8ho.js" },
                    { "status", "snapshot" }, { "referenceCheckFailed", state["legacyErrorCode"] != null }, { "lastSuccessAt", legacy != null ? legacy["checkedAt"] : null },
                    { "lastAttemptAt", state["lastAttemptAt"] }, { "nextCheckAt", state.ContainsKey("nextCheckAt") ? state["nextCheckAt"] : null }, { "sourceUrl", SourceUrl } };
            }
            var apiPlans = state["apiPlans"] as Dictionary<string, object>;
            return new Dictionary<string, object> { { "planName", planName }, { "selectedPlan", tier == null ? null : tier == "plus" ? "plus" : "pro" + tier }, { "models", tier != null && plans != null ? plans[tier] : null },
                { "apiModels", tier != null && apiPlans != null ? apiPlans[tier] : null }, { "referenceKind", "current" }, { "referenceSnapshotAt", state["lastSuccessAt"] != null ? ((string)state["lastSuccessAt"]).Substring(0, 10) : null }, { "referenceSourceUrl", state["catalogSourceUrl"] ?? SourceUrl },
                { "status", tier == null ? String.Equals(planName, "pro", StringComparison.OrdinalIgnoreCase) ? "needs_plan" : "unavailable" : plans == null ? "unavailable" : state["errorCode"] != null ? "stale" : "ok" },
                { "lastSuccessAt", state["lastSuccessAt"] }, { "lastAttemptAt", state["lastAttemptAt"] },
                { "nextCheckAt", state.ContainsKey("nextCheckAt") ? state["nextCheckAt"] : null }, { "sourceUrl", SourceUrl } };
        }

        public static string Fetch()
        {
            return FetchPublic(SourceUrl);
        }

        private static string FetchPublic(string url)
        {
            return FetchReference(url, SettingsProxy(ReadNetworkSettings(), null));
        }

        public static string FetchReference(string url, IWebProxy proxy)
        {
            var origin = new Uri(url);
            if (origin.UserInfo.Length != 0 || origin.Scheme != "https" && !(origin.IsLoopback && origin.Scheme == "http"))
                throw new InvalidDataException("Invalid ModelDial origin");
            var current = origin;
            using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
            {
                for (var hop = 0; hop <= 3; hop++)
                {
                    var request = (HttpWebRequest)WebRequest.Create(current);
                    request.Method = "GET"; request.AllowAutoRedirect = false;
                    request.Proxy = proxy;
                    request.Timeout = 10000; request.ReadWriteTimeout = 10000;
                    request.UserAgent = "Mozilla/5.0 (compatible; CodexUsageCard/" + ProductVersion + ")";
                    request.Accept = url == SnapshotUrl ? "application/json" : "text/html";
                    request.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
                    using (deadline.Token.Register(request.Abort))
                    using (var response = (HttpWebResponse)request.GetResponse())
                    {
                        var code = (int)response.StatusCode;
                        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308)
                        {
                            Uri next;
                            if (hop == 3 || !Uri.TryCreate(current, response.Headers[HttpResponseHeader.Location], out next) ||
                                next.Scheme != origin.Scheme || next.IdnHost != origin.IdnHost || next.Port != origin.Port || next.UserInfo.Length != 0)
                                throw new InvalidDataException("ModelDial redirect outside the verified origin or limit");
                            current = next;
                            continue;
                        }
                        if (response.StatusCode != HttpStatusCode.OK) throw new InvalidDataException("ModelDial request failed");
                        var maximum = url == SnapshotUrl ? MaximumResponse : url == SourceUrl ? MaximumPageResponse : MaximumScriptResponse;
                        using (var reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
                        {
                            var buffer = new char[4096]; var text = new StringBuilder(); int count;
                            while ((count = reader.Read(buffer, 0, buffer.Length)) > 0)
                            {
                                if (text.Length + count > maximum) throw new InvalidDataException("ModelDial response too large");
                                text.Append(buffer, 0, count);
                            }
                            return text.ToString();
                        }
                    }
                }
            }
            throw new InvalidDataException("ModelDial redirect limit exceeded");
        }

        public static async Task RunAsync(string root)
        {
            var forceNext = false;
            while (true)
            {
                try
                {
                    var state = Check(root, DateTimeOffset.UtcNow, Fetch, FetchPublic, () => FetchPublic(SnapshotUrl), force: forceNext);
                    forceNext = false;
                    var next = DateTimeOffset.Parse((string)state["nextCheckAt"], CultureInfo.InvariantCulture);
                    var delay = next - DateTimeOffset.UtcNow;
                    using (var signal = new CancellationTokenSource())
                    {
                        lock (Gate) wakeSignal = signal;
                        try { await Task.Delay(delay > TimeSpan.Zero ? delay : TimeSpan.FromSeconds(1), signal.Token); }
                        catch (TaskCanceledException) { forceNext = Current["errorCode"] != null || Current["legacyErrorCode"] != null; }
                        finally { lock (Gate) if (ReferenceEquals(wakeSignal, signal)) wakeSignal = null; }
                    }
                }
                catch (Exception error)
                {
                    forceNext = false;
                    LogStartup("reference-refresh-failed", 0, error);
                    await Task.Delay(TimeSpan.FromMinutes(1));
                }
            }
        }
    }

    private static string StringValue(Dictionary<string, object> values, string key)
    {
        return values.ContainsKey(key) && values[key] != null ? Convert.ToString(values[key]) : "";
    }

    private static string AccountFingerprint(string accountId)
    {
        using (var hash = SHA256.Create())
            return Convert.ToBase64String(hash.ComputeHash(Encoding.UTF8.GetBytes(
                Json.Serialize(new[] { "account", accountId }))));
    }

    private static CdpTarget TargetFromEvent(string message, string sourceUrl)
    {
        if (message.IndexOf("\"Target.", StringComparison.Ordinal) < 0) return null;
        var root = Json.DeserializeObject(message) as Dictionary<string, object>;
        if (root == null) return null;
        var method = StringValue(root, "method");
        if (method != "Target.targetCreated" && method != "Target.targetInfoChanged") return null;
        var parameters = root.ContainsKey("params") ? root["params"] as Dictionary<string, object> : null;
        var info = parameters != null && parameters.ContainsKey("targetInfo")
            ? parameters["targetInfo"] as Dictionary<string, object> : null;
        if (info == null || StringValue(info, "type") != "page" ||
            !IsCodexPageUrl(StringValue(info, "url"))) return null;
        var id = StringValue(info, "targetId");
        if (!Regex.IsMatch(id, "^[A-Za-z0-9_-]+$")) return null;
        var source = new Uri(sourceUrl);
        return new CdpTarget { Type = "page", Title = StringValue(info, "title"), Url = StringValue(info, "url"),
            WebSocketDebuggerUrl = source.GetLeftPart(UriPartial.Authority) + "/devtools/page/" + id };
    }

    private sealed class PageSessions : IDisposable
    {
        private readonly object gate = new object();
        private readonly Dictionary<string, CdpSocket> sockets = new Dictionary<string, CdpSocket>();
        private bool closed;
        private int notifiedNetworkGeneration;
        public readonly TaskCompletionSource<bool> Ready = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource<bool> Completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        public void Start(CdpTarget target, bool retryOnFailure = true)
        {
            lock (gate)
            {
                if (closed || sockets.ContainsKey(target.WebSocketDebuggerUrl)) return;
                var socket = new CdpSocket(target.WebSocketDebuggerUrl);
                sockets.Add(target.WebSocketDebuggerUrl, socket);
                socket.OnEvent = message => {
                    var created = TargetFromEvent(message, target.WebSocketDebuggerUrl);
                    if (created != null) Start(created);
                };
                Task.Run(async () => {
                    try
                    {
                        using (socket)
                        {
                            socket.Connect();
                            lock (gate) { if (closed) return; }
                            ResetPageSession(socket);
                            SendCommand(socket, "Target.setDiscoverTargets", new Dictionary<string, object> { { "discover", true } });
                            InstallForCurrentAndFuturePages(socket);
                            string requestId;
                            if (PageDataRequested(socket, out requestId))
                                QueuePageReply(socket, reply => PublishOfficialPayload(reply, requestId));
                            Ready.TrySetResult(true);
                            KeepSessionOpen(socket);
                        }
                        return;
                    }
                    catch
                    {
                        lock (gate)
                        {
                            if (closed) return;
                            sockets.Remove(target.WebSocketDebuggerUrl);
                            if (sockets.Count == 0) { Close(); return; }
                        }
                    }
                    if (!retryOnFailure) return;
                    await Task.Delay(1000);
                    lock (gate) { if (closed) return; }
                    try
                    {
                        foreach (var candidate in await FindTargetsAsync())
                            if (candidate.WebSocketDebuggerUrl == target.WebSocketDebuggerUrl) Start(candidate, false);
                    }
                    catch (Exception error) { LogStartup("page-rediscovery-failed", 0, error); }
                });
            }
        }

        public void NetworkChanged(int generation)
        {
            lock (gate)
            {
                if (closed || generation <= notifiedNetworkGeneration) return;
                notifiedNetworkGeneration = generation;
                foreach (var socket in sockets.Values)
                    QueuePageReply(socket, reply => Evaluate(reply, "globalThis.__codexQuotaNetworkChanged?.(" + generation.ToString(CultureInfo.InvariantCulture) + ")"));
            }
        }

        public void Close()
        {
            lock (gate)
            {
                if (closed) return;
                closed = true;
                foreach (var socket in sockets.Values) socket.Close();
                // Restart discovery when all renderers are gone or the login changes.
                Ready.TrySetResult(false);
                Completion.TrySetException(new IOException("Codex page session ended"));
            }
        }

        public void Dispose() { Close(); }
    }

    private sealed class CodexProcessInfo
    {
        public int ProcessId;
        public string CreationDate;
        public string Identity { get { return ProcessId + "|" + CreationDate; } }
        public string ExecutablePath;
        public string CommandLine;
    }

    private sealed class OfficialConfiguration
    {
        public string Url;
        public string AccessToken;
        public string AccountId;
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

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeMessage
    {
        public IntPtr Window;
        public uint Message;
        public UIntPtr WParam;
        public IntPtr LParam;
        public uint Time;
        public int X, Y;
        public uint Private;
    }

    private delegate void WinEventCallback(IntPtr hook, uint kind, IntPtr window, int objectId, int childId, uint thread, uint time);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    private static extern IntPtr SetWinEventHook(uint minimum, uint maximum, IntPtr module, WinEventCallback callback, uint process, uint thread, uint flags);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UnhookWinEvent(IntPtr hook);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int GetMessage(out NativeMessage message, IntPtr window, uint minimum, uint maximum);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PeekMessage(out NativeMessage message, IntPtr window, uint minimum, uint maximum, uint remove);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PostThreadMessage(uint thread, uint message, UIntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TranslateMessage(ref NativeMessage message);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr DispatchMessage(ref NativeMessage message);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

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

    // A small CDP WebSocket client avoids the .NET Framework ClientWebSocket
    // crash that occurs when Electron reloads its renderer.
    private sealed class CdpSocket : IDisposable
    {
        private readonly Uri uri;
        public string Endpoint { get { return uri.ToString(); } }
        public readonly LoginSession Login = CurrentLogin;
        public string Scope { get { return Login.Scope; } }
        public int Generation { get { return Login.Generation; } }
        public Action<string> OnEvent;
        public readonly Queue<ConsoleRequest> PendingEvents = new Queue<ConsoleRequest>();
        private TcpClient client;
        private NetworkStream stream;
        private readonly Random random = new Random();

        public CdpSocket(string url)
        {
            uri = new Uri(url);
        }

        public void Connect()
        {
            var address = IPAddress.Parse(uri.DnsSafeHost);
            client = new TcpClient(address.AddressFamily);
            client.ReceiveTimeout = 5000;
            client.SendTimeout = 5000;
            client.Connect(address, uri.Port);
            stream = client.GetStream();
            stream.ReadTimeout = 5000;
            stream.WriteTimeout = 5000;
            var key = Convert.ToBase64String(Guid.NewGuid().ToByteArray());
            var request =
                "GET " + uri.PathAndQuery + " HTTP/1.1\r\n" +
                "Host: " + uri.Host + ":" + uri.Port + "\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Key: " + key + "\r\n" +
                "Sec-WebSocket-Version: 13\r\n\r\n";
            var bytes = Encoding.ASCII.GetBytes(request);
            stream.Write(bytes, 0, bytes.Length);
            stream.Flush();
            var response = ReadHeaders();
            if (!response.StartsWith("HTTP/1.1 101", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("CDP WebSocket handshake failed");
            client.ReceiveTimeout = 0;
            stream.ReadTimeout = Timeout.Infinite;
        }

        public void SendText(string text)
        {
            SendFrame(0x1, Encoding.UTF8.GetBytes(text));
        }

        public string ReceiveText()
        {
            using (var message = new MemoryStream())
            {
                var started = false;
                while (true)
                {
                    var frame = ReceiveFrame();
                    if (frame.Opcode == 0x8)
                        throw new IOException("CDP WebSocket closed");
                    if (frame.Opcode == 0x9)
                    {
                        SendFrame(0xA, frame.Payload);
                        continue;
                    }
                    if (frame.Opcode == 0x1)
                    {
                        started = true;
                        message.Write(frame.Payload, 0, frame.Payload.Length);
                    }
                    else if (frame.Opcode == 0x0 && started)
                    {
                        message.Write(frame.Payload, 0, frame.Payload.Length);
                    }
                    else
                    {
                        continue;
                    }
                    if (frame.Fin)
                        return Encoding.UTF8.GetString(message.ToArray());
                }
            }
        }

        public void Dispose()
        {
            try { if (stream != null) stream.Close(); } catch { }
            try { if (client != null) client.Close(); } catch { }
        }

        public void Close()
        {
            Dispose();
        }

        private void SendFrame(byte opcode, byte[] payload)
        {
            if (payload.Length > Int32.MaxValue - 16)
                throw new InvalidOperationException("CDP frame is too large");
            var mask = new byte[4];
            random.NextBytes(mask);
            var header = new MemoryStream();
            header.WriteByte((byte)(0x80 | opcode));
            if (payload.Length < 126)
            {
                header.WriteByte((byte)(0x80 | payload.Length));
            }
            else if (payload.Length <= UInt16.MaxValue)
            {
                header.WriteByte(0xFE);
                header.WriteByte((byte)(payload.Length >> 8));
                header.WriteByte((byte)payload.Length);
            }
            else
            {
                header.WriteByte(0xFF);
                var length = (ulong)payload.Length;
                for (var shift = 56; shift >= 0; shift -= 8)
                    header.WriteByte((byte)(length >> shift));
            }
            header.Write(mask, 0, mask.Length);
            var masked = new byte[payload.Length];
            for (var index = 0; index < payload.Length; index++)
                masked[index] = (byte)(payload[index] ^ mask[index % 4]);
            var prefix = header.ToArray();
            stream.Write(prefix, 0, prefix.Length);
            stream.Write(masked, 0, masked.Length);
            stream.Flush();
        }

        private Frame ReceiveFrame()
        {
            var first = ReadByte();
            var second = ReadByte();
            var length = (ulong)(second & 0x7F);
            if (length == 126)
                length = ReadUInt16();
            else if (length == 127)
                length = ReadUInt64();
            if (length > Int32.MaxValue)
                throw new InvalidOperationException("CDP frame is too large");
            var masked = (second & 0x80) != 0;
            var mask = masked ? ReadExact(4) : null;
            var payload = ReadExact((int)length);
            if (masked)
                for (var index = 0; index < payload.Length; index++)
                    payload[index] = (byte)(payload[index] ^ mask[index % 4]);
            return new Frame((byte)(first & 0x0F), (first & 0x80) != 0, payload);
        }

        private string ReadHeaders()
        {
            var bytes = new MemoryStream();
            while (bytes.Length < 32768)
            {
                var value = ReadByte();
                bytes.WriteByte(value);
                var data = bytes.ToArray();
                var count = data.Length;
                if (count >= 4 && data[count - 4] == '\r' && data[count - 3] == '\n' &&
                    data[count - 2] == '\r' && data[count - 1] == '\n')
                    return Encoding.ASCII.GetString(data);
            }
            throw new InvalidOperationException("CDP WebSocket response headers are too large");
        }

        private byte ReadByte()
        {
            var value = stream.ReadByte();
            if (value < 0) throw new EndOfStreamException("CDP WebSocket closed");
            return (byte)value;
        }

        private byte[] ReadExact(int count)
        {
            var result = new byte[count];
            var offset = 0;
            while (offset < count)
            {
                var read = stream.Read(result, offset, count - offset);
                if (read <= 0) throw new EndOfStreamException("CDP WebSocket closed");
                offset += read;
            }
            return result;
        }

        private ushort ReadUInt16()
        {
            var bytes = ReadExact(2);
            return (ushort)((bytes[0] << 8) | bytes[1]);
        }

        private ulong ReadUInt64()
        {
            var bytes = ReadExact(8);
            ulong value = 0;
            for (var index = 0; index < bytes.Length; index++)
                value = (value << 8) | bytes[index];
            return value;
        }

        private sealed class Frame
        {
            public readonly byte Opcode;
            public readonly bool Fin;
            public readonly byte[] Payload;

            public Frame(byte opcode, bool fin, byte[] payload)
            {
                Opcode = opcode;
                Fin = fin;
                Payload = payload;
            }
        }
    }

    private sealed class CdpTarget
    {
        public string Title;
        public string Type;
        public string Url;
        public string WebSocketDebuggerUrl;
    }
}
