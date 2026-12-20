using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

internal static partial class CodexNativeQuotaPatch
{
    private static class ReleaseUpdates
    {
        private const string ReleaseRoot = "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v";
        private const string Endpoint = "https://api.github.com/repos/DrFanghaiz/codex-usage-card/releases/latest";
        private const string Tags = "https://api.github.com/repos/DrFanghaiz/codex-usage-card/releases/tags/";
        public static readonly TimeSpan HintInterval = TimeSpan.FromMinutes(5);
        private static string confirmedMinimum;
        private const int MaximumResponse = 262144;
        private const string RequiredUpdateAsset = "codex-usage-card.required-update.txt";
        private const string ArchiveAsset = "codex-usage-card.skill.zip";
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

        private static Dictionary<string, object> Load(string path, DateTimeOffset now, bool refreshInstalled = false)
        {
            var state = Empty();
            if (!File.Exists(path)) return state;
            if (new FileInfo(path).Length > MaximumResponse) return state;
            Dictionary<string, object> saved;
            try { saved = Json.DeserializeObject(File.ReadAllText(path, Encoding.UTF8)) as Dictionary<string, object>; }
            catch (ArgumentException) { return state; }
            catch (InvalidOperationException) { return state; }
            if (saved == null) return state;
            foreach (var key in new[] { "lastAttemptAt", "lastSuccessAt", "lastHintAt" })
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
            if (refreshInstalled && StringValue(saved, "currentVersion") != ProductVersion && state["lastAttemptAt"] != null)
                Save(path, state);
            return state;
        }

        private static TimeSpan RetryDelay(Dictionary<string, object> state)
        {
            return TimeSpan.FromMinutes(StringValue(state, "errorCode") == "UPDATE_OFFLINE" ? 15 : 60);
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
            object rawAssets;
            var required = false;
            if (release.TryGetValue("assets", out rawAssets) && rawAssets is object[])
            {
                var hasMarker = false;
                var hasArchive = false;
                foreach (var raw in (object[])rawAssets)
                {
                    var asset = raw as Dictionary<string, object>;
                    if (asset == null || StringValue(asset, "state") != "uploaded") continue;
                    var name = StringValue(asset, "name");
                    hasMarker |= name == RequiredUpdateAsset;
                    hasArchive |= name == ArchiveAsset;
                }
                required = hasMarker && hasArchive;
            }
            return new Dictionary<string, object> { { "latestVersion", version }, { "releaseUrl", ReleaseRoot + version },
                { "requiredUpdate", required } };
        }

        public static Dictionary<string, object> Fetch()
        {
            return ReadRelease(Endpoint);
        }

        public static string PublicHint()
        {
            var data = ReadJson("https://codex-bar-sync-relay.xiangzilu888.workers.dev/v1/update", true);
            return data == null ? null : StringValue(data, "requiredVersion");
        }

        private static Dictionary<string, object> ReadRelease(string url)
        {
            return ReadJson(url, false);
        }

        private static Dictionary<string, object> ReadJson(string url, bool hint)
        {
            var request = (HttpWebRequest)WebRequest.Create(url);
            request.Method = "GET"; request.AllowAutoRedirect = false;
            request.Proxy = SettingsProxy(ReadNetworkSettings(), null);
            request.Timeout = 10000; request.ReadWriteTimeout = 10000;
            request.UserAgent = hint ? "CodexUsageCard" : "CodexUsageCard/" + ProductVersion;
            request.Accept = hint ? "application/json" : "application/vnd.github+json";
            if (!hint) request.Headers["X-GitHub-Api-Version"] = "2022-11-28";
            request.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            using (var deadline = new CancellationTokenSource(hint ? 5000 : IoDeadlineMilliseconds))
            using (deadline.Token.Register(request.Abort))
            {
                var text = new StringBuilder();
                try
                {
                    using (var response = (HttpWebResponse)request.GetResponse())
                    using (var reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
                    {
                        if (response.StatusCode != HttpStatusCode.OK) throw new InvalidDataException("Release request failed");
                        var buffer = new char[4096]; int count;
                        while ((count = reader.Read(buffer, 0, buffer.Length)) > 0)
                        {
                            if (text.Length + count > (hint ? 256 : MaximumResponse)) throw new InvalidDataException("Release response too large");
                            text.Append(buffer, 0, count);
                        }
                    }
                }
                catch (IOException error)
                {
                    // An aborted response stream can surface as an I/O error instead of a WebException.
                    throw new WebException("Release response interrupted", error,
                        deadline.IsCancellationRequested ? WebExceptionStatus.Timeout : WebExceptionStatus.ReceiveFailure, null);
                }
                if (deadline.IsCancellationRequested) throw new WebException("Release request timed out", WebExceptionStatus.Timeout);
                return Json.DeserializeObject(text.ToString()) as Dictionary<string, object>;
            }
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch)
        {
            return Check(root, now, fetch, false);
        }

        public static bool IsConfirmed(string root, string version)
        {
            lock (Gate)
                return (confirmedMinimum != null && confirmedMinimum == version) ||
                    StringValue(Load(Path.Combine(root, "release-state.json"), DateTimeOffset.UtcNow), "latestVersion") == version;
        }

        public static bool ConfirmRetry(string target, Func<Dictionary<string, object>> fetch,
            Func<string, Dictionary<string, object>> readTag = null)
        {
            var release = Parse(fetch());
            var latest = (string)release["latestVersion"];
            if (target == latest) return true;
            return new Version(target) < new Version(latest) && !(bool)release["requiredUpdate"] &&
                Minimum(latest, readTag ?? ReadRelease) == target;
        }

        // The policy only points to a release. The stable tag itself must still
        // carry both uploaded assets, so removing its marker revokes the order.
        private static string Minimum(string latest, Func<string, Dictionary<string, object>> read)
        {
            try
            {
                var policy = read(Tags + "required-policy");
                object assets;
                if (policy == null || StringValue(policy,"tag_name") != "required-policy" ||
                    !policy.TryGetValue("assets",out assets) || !(assets is object[])) return null;
                foreach (var item in (object[])assets)
                {
                    var asset = item as Dictionary<string, object>;
                    if (asset == null || StringValue(asset,"name") != RequiredUpdateAsset ||
                        StringValue(asset,"state") != "uploaded") continue;
                    var tag = StringValue(asset,"label");
                    var minimum = tag != null && tag.StartsWith("v",StringComparison.Ordinal) ? tag.Substring(1) : null;
                    if (!ValidVersion(minimum) || new Version(minimum) <= new Version(ProductVersion) ||
                        new Version(minimum) >= new Version(latest)) return null;
                    var target = Parse(read(Tags + tag));
                    return (string)target["latestVersion"] == minimum && (bool)target["requiredUpdate"] ? minimum : null;
                }
                return null;
            }
            catch (WebException error)
            {
                var response = error.Response as HttpWebResponse;
                if (response == null || response.StatusCode != HttpStatusCode.NotFound) throw;
                response.Dispose();
                return null;
            }
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch, bool force)
        {
            string ignored;
            return Check(root, now, fetch, force, out ignored);
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch,
            bool force, out string requiredTarget, bool hinted = false, Func<string, Dictionary<string, object>> readTag = null)
        {
            requiredTarget = null;
            lock (Gate)
            {
                var path = Path.Combine(root, "release-state.json");
                var state = Empty();
                try
                {
                    state = Load(path, now, true);
                    var attempt = Stamp(state["lastAttemptAt"], now);
                    // Rate-limit all relay hints together across groups, restarts and
                    // changing version strings. A newer hint may retry a failed check
                    // once per polling interval. Ordinary checks retain their backoff.
                    var lastHint = Stamp(StringValue(state, "lastHintAt"), now);
                    var expedite = hinted && (!lastHint.HasValue || now - lastHint.Value >= HintInterval);
                    if (!attempt.HasValue || now >= attempt.Value + (force || expedite ? TimeSpan.FromSeconds(10) : RetryDelay(state)))
                    {
                        state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                        if (hinted) state["lastHintAt"] = state["lastAttemptAt"];
                        state["errorCode"] = "UPDATE_CHECK_FAILED";
                        // Persist the attempt before HTTP so restarts respect the release check deadline.
                        Save(path, state);
                        string version = null, target = null;
                        try
                        {
                            confirmedMinimum = null;
                            var release = Parse(fetch());
                            // The latest release is independently verified even if policy lookup fails.
                            version = (string)release["latestVersion"];
                            state["latestVersion"] = version;
                            state["releaseUrl"] = release["releaseUrl"];
                            state["lastSuccessAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                            if (new Version(version) > new Version(ProductVersion))
                                target = (bool)release["requiredUpdate"] ? version : Minimum(version, readTag ?? ReadRelease);
                            state["errorCode"] = null;
                        }
                        catch (WebException error)
                        {
                            if (error.Response != null) { error.Response.Dispose(); throw; }
                            switch (error.Status)
                            {
                                case WebExceptionStatus.NameResolutionFailure:
                                case WebExceptionStatus.ProxyNameResolutionFailure:
                                case WebExceptionStatus.ConnectFailure:
                                case WebExceptionStatus.ConnectionClosed:
                                case WebExceptionStatus.SendFailure:
                                case WebExceptionStatus.ReceiveFailure:
                                case WebExceptionStatus.Timeout:
                                case WebExceptionStatus.RequestCanceled:
                                    break;
                                default: throw;
                            }
                            state["errorCode"] = "UPDATE_OFFLINE";
                        }
                        finally
                        {
                            if (version != null || (string)state["errorCode"] == "UPDATE_OFFLINE") Save(path, state);
                        }
                        requiredTarget = target;
                        if (target != version) confirmedMinimum = target;
                    }
                    else if (force) state["cachedCheck"] = true;
                }
                catch (Exception error)
                {
                    if (!(error is WebException || error is IOException || error is InvalidDataException || error is UnauthorizedAccessException ||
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
}
