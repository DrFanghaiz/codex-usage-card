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
                            if (text.Length + count > MaximumResponse) throw new InvalidDataException("Release response too large");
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
            return StringValue(Load(Path.Combine(root, "release-state.json"), DateTimeOffset.UtcNow), "latestVersion") == version;
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch, bool force)
        {
            string ignored;
            return Check(root, now, fetch, force, out ignored);
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch,
            bool force, out string requiredTarget, bool hinted = false)
        {
            requiredTarget = null;
            lock (Gate)
            {
                var path = Path.Combine(root, "release-state.json");
                var state = Empty();
                try
                {
                    state = Load(path, now);
                    var attempt = Stamp(state["lastAttemptAt"], now);
                    // Rate-limit all relay hints together across groups, restarts and
                    // changing version strings. Respect offline backoff and manual checks.
                    var lastHint = Stamp(StringValue(state, "lastHintAt"), now);
                    var expedite = hinted && state["errorCode"] == null &&
                        (!lastHint.HasValue || now - lastHint.Value >= TimeSpan.FromMinutes(15));
                    if (!attempt.HasValue || now >= attempt.Value + (force || expedite ? TimeSpan.FromSeconds(10) : RetryDelay(state)))
                    {
                        state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                        if (hinted) state["lastHintAt"] = state["lastAttemptAt"];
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
                            var version = (string)release["latestVersion"];
                            // A withdrawn marker must not trigger an installation from stale or offline cache.
                            if (object.Equals(release["requiredUpdate"], true) && new Version(version) > new Version(ProductVersion))
                                requiredTarget = version;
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
                            var offline = new Dictionary<string, object>(state);
                            offline["errorCode"] = "UPDATE_OFFLINE";
                            Save(path, offline); state = offline;
                        }
                    }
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
