using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static class SelfUpdates
    {
        private const string StatusName = "self-update-status.json";
        private const string StagingPrefix = "codex-usage-card-self-update-";
        private const string InstallerMutex = @"Local\CodexUsageCard.SelfUpdateInstaller";
        private const string Repository = "/DrFanghaiz/codex-usage-card";
        private const string ArchiveName = "codex-usage-card.skill.zip";
        private static int running;
        private static readonly object StatusGate = new object();
        private static Map activeStatus;
        private static long activeSeq;
        private static string activeTaskId;
        public static Action<Map> OnStatusChanged { get; set; }

        private sealed class Rejected : Exception
        {
            public Rejected(string code) : base(code) { }
        }

        private static string CurrentTaskId()
        {
            lock (StatusGate) return activeTaskId;
        }

        private static void RecordStatus(Map payload, Action<Map> publish)
        {
            Map copy;
            lock (StatusGate)
            {
                activeSeq++;
                copy = new Map(payload);
                copy["seq"] = activeSeq;
                copy["updatedAt"] = DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture);
                activeStatus = new Map(copy);
            }
            if (publish != null) publish(new Map(copy));
            var broadcast = OnStatusChanged;
            if (broadcast != null) broadcast(new Map(copy));
        }

        public static void QueueRequired(string runtime, string target, Func<Map> fetch,
            Func<IWebProxy> readProxy, Action<string, string, string, Action<Map>> install, Uri loopback = null,
            System.Collections.Generic.List<Uri> proxyOverrides = null, Func<string, Map> readTag = null,
            ReleaseUpdates.CheckOptions checkOptions = null)
        {
            if (Interlocked.CompareExchange(ref running, 1, 0) != 0) return;
            var taskId = Guid.NewGuid().ToString("N");
            lock (StatusGate) { activeTaskId = taskId; }
            RecordStatus(Progress(target, "checking", taskId: taskId), null);
            Task.Run(() => RunClaimed(runtime, target, taskId, null, fetch, readProxy, install, loopback, false, proxyOverrides, readTag, true, checkOptions));
        }

        public static void Run(string runtime, string target, Action<Map> publish, Func<Map> fetch,
            Func<IWebProxy> readProxy, Action<string, string, string, Action<Map>> install, Uri loopback = null, bool retry = false,
            System.Collections.Generic.List<Uri> proxyOverrides = null, Func<string, Map> readTag = null,
            ReleaseUpdates.CheckOptions checkOptions = null)
        {
            if (Interlocked.CompareExchange(ref running, 1, 0) != 0)
            {
                publish(Failure(target, "SELF_UPDATE_IN_PROGRESS", CurrentTaskId()));
                return;
            }

            var taskId = Guid.NewGuid().ToString("N");
            lock (StatusGate) { activeTaskId = taskId; }
            RunClaimed(runtime, target, taskId, publish, fetch, readProxy, install, loopback, retry, proxyOverrides, readTag, false, checkOptions);
        }

        private static string ComputeSha256(string filePath)
        {
            using (var hash = SHA256.Create())
            using (var stream = File.OpenRead(filePath))
                return BitConverter.ToString(hash.ComputeHash(stream)).Replace("-", "");
        }

        private static void DeleteIfExists(string path)
        {
            try { if (File.Exists(path)) File.Delete(path); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        private static void RunClaimed(string runtime, string target, string taskId, Action<Map> publish, Func<Map> fetch,
            Func<IWebProxy> readProxy, Action<string, string, string, Action<Map>> install, Uri loopback, bool retry = false,
            System.Collections.Generic.List<Uri> proxyOverrides = null, Func<string, Map> readTag = null,
            bool isRequired = false, ReleaseUpdates.CheckOptions checkOptions = null)
        {
            string staging = null;
            var failureCode = "SELF_UPDATE_DOWNLOAD_FAILED";
            Action<Map> emit = payload =>
            {
                if (payload != null && !payload.ContainsKey("taskId")) payload["taskId"] = taskId;
                RecordStatus(payload, publish);
            };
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
                if (!ReleaseUpdates.IsStateWritable(runtime))
                    throw new Rejected("SELF_UPDATE_STATE_UNWRITABLE");
                if (ReleaseUpdates.InstallationBlocked(runtime))
                    throw new Rejected("SELF_UPDATE_UNCONFIRMED_RELEASE");
                if (InstallerRunning()) throw new Rejected("SELF_UPDATE_IN_PROGRESS");

                emit(Progress(target, "checking", taskId: taskId));
                string apiDigest = null;
                string expectedInstallerDigest = null;
                string authSource = null;
                try
                {
                    bool confirmed;
                    if (retry || isRequired)
                    {
                        confirmed = ReleaseUpdates.ConfirmRetry(target, fetch, out apiDigest, out expectedInstallerDigest, out authSource, readTag, checkOptions, isRequired, runtime);
                    }
                    else if (ReleaseUpdates.IsConfirmed(runtime, target, out apiDigest, out expectedInstallerDigest, out authSource) &&
                        !String.IsNullOrEmpty(ReleaseUpdates.ValidSha256(apiDigest)))
                    {
                        confirmed = true;
                    }
                    else
                    {
                        confirmed = ReleaseUpdates.ConfirmRetry(target, fetch, out apiDigest, out expectedInstallerDigest, out authSource, readTag, checkOptions, isRequired, runtime);
                    }
                    if (!confirmed) throw new Rejected("SELF_UPDATE_UNCONFIRMED_RELEASE");
                }
                catch (InvalidDataException) { throw new Rejected("SELF_UPDATE_UNCONFIRMED_RELEASE"); }
                apiDigest = ReleaseUpdates.ValidSha256(apiDigest);
                expectedInstallerDigest = ReleaseUpdates.ValidSha256(expectedInstallerDigest);
                if (String.IsNullOrEmpty(apiDigest)) throw new Rejected("SELF_UPDATE_HASH_MISMATCH");

                var proxy = readProxy();
                var updateSettings = ReleaseUpdates.ReadSettings(runtime);
                var route = StringValue(updateSettings, "route");
                staging = Path.Combine(Path.GetTempPath(), StagingPrefix + Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(staging);
                var installer = Path.Combine(staging, "install.ps1");
                var archive = Path.Combine(staging, ArchiveName);
                emit(Progress(target, "downloading", taskId: taskId, attempt: 1));

                // Never execute an installer script fetched through an untrusted third-party proxy.
                // Fetch install.ps1 directly from GitHub (raw.githubusercontent.com or api.github.com).
                var rawInstallerUri = new Uri("https://raw.githubusercontent.com" + Repository + "/v" + target + "/install.ps1");
                var apiInstallerUri = new Uri("https://api.github.com/repos" + Repository + "/contents/install.ps1?ref=v" + target);
                var firstIsApi = route == "proxy";
                var firstUri = firstIsApi ? apiInstallerUri : rawInstallerUri;
                var secondUri = firstIsApi ? rawInstallerUri : apiInstallerUri;
                var secondIsApi = !firstIsApi;
                try
                {
                    Download(firstUri, installer, 256 * 1024, IoDeadlineMilliseconds, 0, proxy, loopback,
                        accept: firstIsApi ? "application/vnd.github.raw+json" : null, allowApi: firstIsApi);
                }
                catch (Exception firstError) when (firstError is WebException || firstError is IOException ||
                    (firstError is Rejected && firstError.Message == "SELF_UPDATE_DOWNLOAD_FAILED"))
                {
                    var webErr = firstError as WebException;
                    if (webErr != null && webErr.Response != null) webErr.Response.Dispose();
                    DeleteIfExists(installer);
                    Download(secondUri, installer, 256 * 1024, IoDeadlineMilliseconds, 0, proxy, loopback,
                        accept: secondIsApi ? "application/vnd.github.raw+json" : null, allowApi: secondIsApi);
                }

                if (!String.IsNullOrEmpty(expectedInstallerDigest) &&
                    !String.Equals(ComputeSha256(installer), expectedInstallerDigest, StringComparison.OrdinalIgnoreCase))
                    throw new Rejected("SELF_UPDATE_INVALID_INSTALLER");

                var script = File.ReadAllText(installer, Encoding.UTF8);
                var digest = ReleaseUpdates.ValidSha256(Pin(script, "expectedSha256"));
                if (Pin(script, "releaseTag") != "v" + target || digest == null)
                    throw new Rejected("SELF_UPDATE_INVALID_INSTALLER");
                if (!String.Equals(digest, apiDigest, StringComparison.OrdinalIgnoreCase))
                    throw new Rejected("SELF_UPDATE_HASH_MISMATCH");

                var archiveTarget = new Uri("https://github.com" + Repository + "/releases/download/v" + target + "/" + ArchiveName);
                var candidates = loopback != null && proxyOverrides == null
                    ? new System.Collections.Generic.List<System.Collections.Generic.KeyValuePair<Uri, Uri>> {
                        new System.Collections.Generic.KeyValuePair<Uri, Uri>(archiveTarget, null)
                      }
                    : ReleaseUpdates.RouteCandidates(archiveTarget, updateSettings, proxyOverrides);
                if (candidates.Count == 0)
                    candidates.Add(new System.Collections.Generic.KeyValuePair<Uri, Uri>(archiveTarget, null));

                Func<bool> allowMirror = () => ReleaseUpdates.MirrorsStillAllowed(runtime, updateSettings);
                if (candidates.Count == 1)
                {
                    var only = candidates[0];
                    Action<long, long, bool> progressReport = (received, total, finished) =>
                    {
                        var percent = finished ? 75 : total > 0 ? 15 + (int)(60 * received / total) : 15;
                        emit(Progress(target, "downloading", percent, received, total, taskId, 1));
                    };
                    Download(only.Key, archive, 50 * 1024 * 1024, 90000, 5, proxy, loopback, progressReport, proxyBase: only.Value, allowMirror: allowMirror);
                    emit(Progress(target, "verifying", taskId: taskId));
                    if (!String.Equals(ComputeSha256(archive), digest, StringComparison.OrdinalIgnoreCase))
                        throw new Rejected("SELF_UPDATE_HASH_MISMATCH");
                }
                else
                {
                    Exception lastError = null;
                    var sawHashMismatch = false;
                    var verified = false;
                    var budget = Stopwatch.StartNew();
                    const int totalBudgetMs = 115000;
                    for (int i = 0; i < candidates.Count; i++)
                    {
                        var remaining = totalBudgetMs - (int)budget.ElapsedMilliseconds;
                        if (remaining <= 2000) break;
                        var candidate = candidates[i];
                        var attempt = i + 1;
                        var isLast = i == candidates.Count - 1;
                        var attemptTimeout = isLast ? Math.Min(remaining, 90000) : Math.Min(remaining, 35000);
                        DeleteIfExists(archive);
                        if (i > 0) emit(Progress(target, "downloading", 12, 0, 0, taskId, attempt));
                        Action<long, long, bool> progressReport = (received, total, finished) =>
                        {
                            var percent = finished ? 75 : total > 0 ? 15 + (int)(60 * received / total) : 15;
                            emit(Progress(target, "downloading", percent, received, total, taskId, attempt));
                        };
                        try
                        {
                            Download(candidate.Key, archive, 50 * 1024 * 1024, attemptTimeout, 5, proxy, loopback, progressReport, proxyBase: candidate.Value, allowMirror: allowMirror);
                            if (String.Equals(ComputeSha256(archive), digest, StringComparison.OrdinalIgnoreCase))
                            {
                                emit(Progress(target, "verifying", taskId: taskId));
                                verified = true;
                                break;
                            }
                            sawHashMismatch = true;
                            lastError = new Rejected("SELF_UPDATE_HASH_MISMATCH");
                        }
                        catch (Exception error) when (error is Rejected || error is WebException || error is IOException)
                        {
                            var webErr = error as WebException;
                            if (webErr != null && webErr.Response != null) webErr.Response.Dispose();
                            lastError = error;
                        }
                    }
                    if (!verified)
                    {
                        if (sawHashMismatch) throw new Rejected("SELF_UPDATE_HASH_MISMATCH");
                        throw lastError ?? new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                    }
                }

                failureCode = "SELF_UPDATE_INSTALL_FAILED";
                emit(Progress(target, "installing", taskId: taskId));
                install(staging, root.FullName, target, emit);
            }
            catch (Rejected error) { emit(Failure(target, error.Message, taskId)); }
            catch (Exception error) when (error is WebException || error is IOException || error is UnauthorizedAccessException ||
                error is CryptographicException || error is NetworkConfigurationException || error is System.Security.SecurityException ||
                error is ArgumentException || error is FormatException || error is InvalidOperationException)
            {
                var webError = error as WebException;
                if (webError != null && webError.Response != null) webError.Response.Dispose();
                emit(Failure(target, failureCode, taskId));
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
            if (uri.UserInfo.Length != 0 || uri.HostNameType == UriHostNameType.IPv6) return false;
            if (loopback != null)
                return uri.IsLoopback && uri.GetLeftPart(UriPartial.Authority) == loopback.GetLeftPart(UriPartial.Authority);
            var host = uri.IdnHost;
            return uri.Scheme == Uri.UriSchemeHttps && uri.IsDefaultPort &&
                (host == "github.com" || host == "raw.githubusercontent.com" || host.EndsWith(".githubusercontent.com", StringComparison.Ordinal));
        }

        private static bool TrustedDownload(Uri uri, Uri proxyBase, Uri loopback, bool allowApi)
        {
            if (uri.UserInfo.Length != 0 || uri.HostNameType == UriHostNameType.IPv6) return false;
            if (loopback != null)
            {
                if (proxyBase != null && proxyBase.IsLoopback &&
                    String.Equals(uri.GetLeftPart(UriPartial.Authority), proxyBase.GetLeftPart(UriPartial.Authority), StringComparison.OrdinalIgnoreCase))
                    return true;
                return Trusted(uri, loopback);
            }
            if (uri.Scheme != Uri.UriSchemeHttps) return false;
            if (proxyBase != null)
            {
                if (String.Equals(uri.GetLeftPart(UriPartial.Authority), proxyBase.GetLeftPart(UriPartial.Authority), StringComparison.OrdinalIgnoreCase))
                    return true;
                return Trusted(uri, null);
            }
            if (allowApi && uri.IsDefaultPort && uri.IdnHost == "api.github.com") return true;
            return Trusted(uri, null);
        }

        private static void Download(Uri uri, string path, int limit, int timeout, int redirects, IWebProxy proxy, Uri loopback,
            Action<long, long, bool> report = null, Uri proxyBase = null, string accept = null, bool allowApi = false, Func<bool> allowMirror = null)
        {
            if (loopback != null && proxyBase == null) uri = new Uri(loopback, uri.PathAndQuery);
            using (var deadline = new CancellationTokenSource(timeout))
            {
                for (int hop = 0; ; hop++)
                {
                    if (!TrustedDownload(uri, proxyBase, loopback, allowApi)) throw new Rejected("SELF_UPDATE_UNTRUSTED_HOST");
                    if (proxyBase != null && (allowMirror == null || !allowMirror())) throw new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                    var request = (HttpWebRequest)WebRequest.Create(uri);
                    request.AllowAutoRedirect = false;
                    request.Proxy = proxy;
                    request.UserAgent = "CodexUsageCard/" + ProductVersion;
                    if (!String.IsNullOrEmpty(accept)) request.Accept = accept;
                    if (allowApi) request.Headers["X-GitHub-Api-Version"] = "2022-11-28";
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
                            if (String.IsNullOrWhiteSpace(location) || !Uri.TryCreate(uri, location, out next) ||
                                !TrustedDownload(next, proxyBase, loopback, allowApi))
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

        private static Map Progress(string target, string stage, int? progress = null, long? receivedBytes = null, long totalBytes = 0,
            string taskId = null, int? attempt = null)
        {
            var percent = progress ?? (stage == "checking" ? 8 : stage == "downloading" ? 12 : stage == "verifying" ? 82 : 90);
            var payload = new Map { { "status", stage }, { "stage", stage }, { "targetVersion", target }, { "progress", percent } };
            if (!String.IsNullOrEmpty(taskId)) payload["taskId"] = taskId;
            if (attempt.HasValue && attempt.Value > 0) payload["attempt"] = attempt.Value;
            if (receivedBytes.HasValue) payload["receivedBytes"] = receivedBytes.Value;
            if (totalBytes > 0) payload["totalBytes"] = totalBytes;
            return payload;
        }

        private static Map Failure(string target, string code, string taskId = null)
        {
            var payload = new Map { { "status", "failed" }, { "targetVersion", target }, { "errorCode", code },
                { "completedAt", DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture) } };
            if (!String.IsNullOrEmpty(taskId)) payload["taskId"] = taskId;
            return payload;
        }

        private static Map ReadDiskStatus(string runtime)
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
                var taskId = StringValue(saved, "taskId");
                if (!ReleaseUpdates.ValidVersion(target)) return null;
                DateTimeOffset completed;
                var timestamp = StringValue(saved, status == "installing" ? "startedAt" : "completedAt");
                if (!DateTimeOffset.TryParseExact(timestamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out completed)) return null;
                if (status == "installing" && (Volatile.Read(ref running) != 0 || InstallerRunning()))
                    return Progress(target, "installing", taskId: taskId);
                if (status != "succeeded" && status != "failed" && status != "installing") return null;
                var result = new Map { { "status", status == "succeeded" ? status : "failed" }, { "targetVersion", target },
                    { "completedAt", timestamp }, { "errorCode", status == "succeeded" ? null : "SELF_UPDATE_INSTALL_FAILED" } };
                if (!String.IsNullOrEmpty(taskId)) result["taskId"] = taskId;
                if (status == "succeeded") result["progress"] = 100;
                return result;
            }
            catch (Exception error) when (error is IOException || error is UnauthorizedAccessException ||
                error is ArgumentException || error is InvalidOperationException) { return null; }
        }

        public static Map ReadStatus(string runtime, bool includeRequired = true)
        {
            Map pending = null;
            if (includeRequired)
            {
                lock (StatusGate) if (activeStatus != null) pending = new Map(activeStatus);
            }
            var disk = ReadDiskStatus(runtime);
            if (!includeRequired) return disk;
            if (pending == null) return disk;
            if (disk == null) return pending;
            var diskStatus = StringValue(disk, "status");
            DateTimeOffset diskAt, memAt;
            var diskStamp = StringValue(disk, "completedAt");
            // The installer may leave its previous result on disk during the next download.
            // StringValue returns an empty string for absent fields in the real Helper.
            var memStamp = StringValue(pending, pending.ContainsKey("completedAt") ? "completedAt" : "updatedAt");
            var diskTask = StringValue(disk, "taskId");
            if (!String.IsNullOrEmpty(diskTask) && diskTask != StringValue(pending, "taskId")) return pending;
            if ((diskStatus == "succeeded" || diskStatus == "failed") &&
                DateTimeOffset.TryParseExact(diskStamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out diskAt) &&
                (!DateTimeOffset.TryParseExact(memStamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out memAt) || diskAt >= memAt))
                return disk;
            if (Volatile.Read(ref running) != 0) return pending;
            if (diskStatus == "installing") return disk;
            return pending;
        }

        public static void Launch(string staging, string root, string target, Action<Map> publish)
        {
            var runtime = Path.Combine(root, "native-patch");
            var path = Path.Combine(runtime, StatusName);
            var runner = Path.Combine(staging, "run-update.ps1");
            var taskId = CurrentTaskId();
            try
            {
                using (var self = Process.GetCurrentProcess())
                    File.WriteAllText(runner, "$installRoot = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" +
                        Convert.ToBase64String(Encoding.UTF8.GetBytes(root)) + "'))\r\n$target = '" + target +
                        "'\r\n$taskId = '" + (taskId ?? "") +
                        "'\r\n$ownerId = " + self.Id.ToString(CultureInfo.InvariantCulture) +
                        "\r\n$ownerTicks = " + self.StartTime.ToUniversalTime().Ticks.ToString(CultureInfo.InvariantCulture) + "\r\n" + Runner,
                        new UTF8Encoding(true));
                var pending = Progress(target, "installing", taskId: taskId);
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
                    var status = ReadStatus(runtime, includeRequired: false);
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
            var failed = Failure(target, "SELF_UPDATE_INSTALL_FAILED", taskId);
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
$ownerStoppedByRunner = $false
$rollbackFailed = $false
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
      $ownerStoppedByRunner = $true
    }
  }
  $install = @{ ArchivePath = (Join-Path $staging 'codex-usage-card.skill.zip'); InstallRoot = $installRoot; SkipTaskRegistration = (-not $registered) }
  & (Join-Path $staging 'install.ps1') @install | Out-Null
  if (-not $registered) { Start-Process -FilePath $helper -WorkingDirectory $runtime -WindowStyle Hidden }
  $status = 'succeeded'
} catch {
  $rollbackFailed = $_.Exception.Message -like '*Rollback also failed*'
  throw
} finally {
  try {
    if ($created) {
      $errorCode = if ($status -eq 'failed') { 'SELF_UPDATE_INSTALL_FAILED' }
      $message = if ($errorCode) { 'Installation failed.' } else { 'Update installed.' }
      $result = @{
        status = $status; targetVersion = $target; completedAt = [DateTimeOffset]::UtcNow.ToString('o')
        errorCode = $errorCode; message = $message
      }
      if ($taskId) { $result.taskId = $taskId }
      $temporary = $statusPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
      try {
        [IO.File]::WriteAllText($temporary, ($result | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($statusPath)) { [IO.File]::Replace($temporary, $statusPath, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $statusPath) }
      } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
    }
  } finally {
    try {
      if ($ownerStoppedByRunner -and -not $rollbackFailed -and $status -eq 'failed' -and [IO.File]::Exists($helper)) {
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
}
