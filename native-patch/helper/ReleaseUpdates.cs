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
        private const string LatestMarkerUrl = "https://github.com/DrFanghaiz/codex-usage-card/releases/latest/download/" + RequiredUpdateAsset;
        private const string MinimumMarkerUrl = "https://github.com/DrFanghaiz/codex-usage-card/releases/download/required-policy/" + RequiredUpdateAsset;
        private const string SettingsName = "update-settings.json";
        private const string SettingsStateName = "update-settings.state.json";
        public static readonly string[] BuiltinProxies = { "gh-proxy.com", "gh-proxy.org", "ghfast.top" };
        public static readonly TimeSpan HintInterval = TimeSpan.FromMinutes(5);
        private const int PublicHintRoundBudgetMs = 12000;
        private const int PublicHintRequestTimeoutMs = 5000;
        private static string confirmedMinimum;
        private static string confirmedMinimumDigest;
        private const int MaximumResponse = 262144;
        private const int MaximumMarkerBytes = 36;
        private const string RequiredUpdateAsset = "codex-usage-card.required-update.txt";
        private const string ArchiveAsset = "codex-usage-card.skill.zip";
        private static readonly object Gate = new object();
        private static readonly object SettingsGate = new object();
        private static readonly Dictionary<string, Dictionary<string, object>> SettingsCache =
            new Dictionary<string, Dictionary<string, object>>(StringComparer.OrdinalIgnoreCase);

        public static bool ValidVersion(string text)
        {
            Version version;
            return text != null && text.Length <= 32 && Regex.IsMatch(text, @"\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z") &&
                Version.TryParse(text, out version) && version.Revision == -1;
        }

        public static string ValidSha256(string text)
        {
            return text != null && Regex.IsMatch(text, @"\A[0-9a-fA-F]{64}\z") ? text.ToUpperInvariant() : null;
        }

        public static void ResetSettingsCache()
        {
            lock (SettingsGate) SettingsCache.Clear();
        }

        public static string NormalizeCustomProxy(string raw)
        {
            if (String.IsNullOrWhiteSpace(raw)) return null;
            var value = raw.Trim();
            if (value.Length > 256 || value.IndexOfAny(new[] { '?', '#', '\\' }) >= 0) return null;
            for (int i = 0; i < value.Length; i++) if (Char.IsControl(value[i])) return null;
            Uri uri;
            if (!Uri.TryCreate(value, UriKind.Absolute, out uri) || uri.Scheme != Uri.UriSchemeHttps ||
                String.IsNullOrEmpty(uri.IdnHost) || uri.HostNameType == UriHostNameType.IPv6 ||
                uri.UserInfo.Length != 0 || uri.Port <= 0) return null;
            var parts = value.Split('/');
            for (int i = 0; i < parts.Length && i < 3; i++) if (parts[i].IndexOf('@') >= 0) return null;
            return value.TrimEnd('/');
        }

        public static Dictionary<string, object> DefaultSettings()
        {
            return new Dictionary<string, object> { { "version", 1 }, { "route", "auto" }, { "proxy", BuiltinProxies[0] }, { "customProxy", null }, { "revision", 1L } };
        }

        private static Dictionary<string, object> ParseSettings(string text)
        {
            var saved = Json.DeserializeObject(text) as Dictionary<string, object>;
            if (saved == null) return null;
            object raw;
            if (!saved.TryGetValue("version", out raw) || !Object.Equals(raw, 1)) return null;
            foreach (var key in saved.Keys)
                if (key != "version" && key != "route" && key != "proxy" && key != "customProxy" && key != "revision") return null;
            var route = StringValue(saved, "route");
            var proxy = StringValue(saved, "proxy");
            if (route != "auto" && route != "direct" && route != "proxy") return null;
            if (proxy != "custom" && Array.IndexOf(BuiltinProxies, proxy) < 0) return null;
            string custom = null;
            if (saved.TryGetValue("customProxy", out raw) && raw != null)
            {
                if (!(raw is string)) return null;
                if (!String.IsNullOrWhiteSpace((string)raw))
                {
                    custom = NormalizeCustomProxy((string)raw);
                    if (custom == null) return null;
                }
            }
            if (proxy == "custom" && custom == null) return null;
            saved["customProxy"] = custom;
            long revision = 1;
            if (saved.TryGetValue("revision", out raw))
            {
                if (!(raw is int || raw is long)) return null;
                revision = Convert.ToInt64(raw, CultureInfo.InvariantCulture);
                if (revision < 1 || revision > 9007199254740991L) return null;
            }
            saved["revision"] = revision;
            return saved;
        }

        // A marker only records that setup has run. A second copy of the route can lag
        // a successful opt-out and must never authorize a mirror after a restart.
        private static void MarkInitialized(string root)
        {
            var path = Path.Combine(root, SettingsStateName);
            if (!File.Exists(path)) Save(path, new Dictionary<string, object> { { "initialized", true } });
        }

        private static Dictionary<string, object> ReadSettingsLocked(string root, bool initialize)
        {
            var path = Path.Combine(root, SettingsName);
            Dictionary<string, object> last;
            SettingsCache.TryGetValue(path, out last);
            var error = "UPDATE_SETTINGS_INVALID";
            try
            {
                Dictionary<string, object> current = null;
                try
                {
                    using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                    {
                        if (stream.Length <= 4096)
                            using (var reader = new StreamReader(stream, new UTF8Encoding(false, true), false))
                                current = ParseSettings(reader.ReadToEnd());
                    }
                }
                catch (FileNotFoundException)
                {
                    error = "UPDATE_SETTINGS_MISSING";
                    if (last == null && !File.Exists(Path.Combine(root, SettingsStateName)))
                    {
                        current = DefaultSettings();
                        if (!initialize) { current["revision"] = 0L; return current; }
                        MarkInitialized(root);
                        Save(path, current);
                    }
                }
                if (current != null)
                {
                    MarkInitialized(root);
                    if (last == null || (long)current["revision"] >= (long)last["revision"])
                    {
                        SettingsCache[path] = current;
                        return new Dictionary<string, object>(current);
                    }
                }
            }
            catch (Exception e)
            {
                if (e is IOException || e is UnauthorizedAccessException || e is System.Security.SecurityException)
                    error = "UPDATE_SETTINGS_UNREADABLE";
                else if (!(e is ArgumentException || e is InvalidOperationException || e is FormatException || e is OverflowException)) throw;
            }
            var fallback = last == null ? DefaultSettings() : new Dictionary<string, object>(last);
            if (last == null)
            {
                fallback["route"] = "direct";
                fallback["revision"] = 0L;
                fallback["fallbackDirect"] = true;
            }
            else fallback["trustedFallback"] = true;
            fallback["warningCode"] = error;
            return fallback;
        }

        public static Dictionary<string, object> ReadSettings(string root)
        {
            if (String.IsNullOrWhiteSpace(root))
                return new Dictionary<string, object> { { "route", "direct" }, { "fallbackDirect", true }, { "warningCode", "UPDATE_SETTINGS_UNREADABLE" } };
            lock (SettingsGate) return ReadSettingsLocked(Path.GetFullPath(root), true);
        }

        public static Dictionary<string, object> SaveSettings(string root, Dictionary<string, object> query)
        {
            if (String.IsNullOrWhiteSpace(root) || query == null) throw new ArgumentException("UPDATE_SETTINGS_INVALID");
            foreach (var key in query.Keys)
                if (key != "route" && key != "proxy" && key != "customProxy") throw new ArgumentException("UPDATE_SETTINGS_INVALID");
            lock (SettingsGate)
            {
                root = Path.GetFullPath(root);
                var current = ReadSettingsLocked(root, false);
                var route = query.ContainsKey("route") ? StringValue(query, "route") : StringValue(current, "route");
                if (route != "auto" && route != "direct" && route != "proxy") throw new ArgumentException("UPDATE_SETTINGS_INVALID");
                var proxy = query.ContainsKey("proxy") ? StringValue(query, "proxy") : StringValue(current, "proxy");
                if (proxy != "custom" && Array.IndexOf(BuiltinProxies, proxy) < 0) throw new ArgumentException("UPDATE_SETTINGS_INVALID");
                var custom = current["customProxy"] as string;
                object raw;
                if (query.TryGetValue("customProxy", out raw))
                {
                    if (raw != null && !(raw is string)) throw new ArgumentException("UPDATE_PROXY_INVALID");
                    custom = NormalizeCustomProxy((string)raw);
                    if (custom == null && !String.IsNullOrWhiteSpace((string)raw)) throw new ArgumentException("UPDATE_PROXY_INVALID");
                }
                if (proxy == "custom" && custom == null) throw new ArgumentException("UPDATE_PROXY_INVALID");
                var revision = (long)current["revision"] + 1L;
                if (revision > 9007199254740991L) throw new ArgumentException("UPDATE_SETTINGS_INVALID");
                var next = new Dictionary<string, object> {
                    { "version", 1 }, { "route", route }, { "proxy", proxy }, { "customProxy", custom }, { "revision", revision }
                };
                MarkInitialized(root);
                var path = Path.Combine(root, SettingsName);
                Save(path, next);
                SettingsCache[path] = next;
                return new Dictionary<string, object>(next);
            }
        }

        // An in-flight check or download may outlive a change of route in another window.
        public static bool MirrorsStillAllowed(string root, Dictionary<string, object> original)
        {
            var current = ReadSettings(root);
            var route = StringValue(current, "route");
            return (route == "auto" || route == "proxy") && route == StringValue(original, "route") &&
                StringValue(current, "proxy") == StringValue(original, "proxy") &&
                StringValue(current, "customProxy") == StringValue(original, "customProxy");
        }

        public static List<Uri> ProxyBases(Dictionary<string, object> settings)
        {
            var list = new List<Uri>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var route = settings == null ? "direct" : StringValue(settings, "route");
            if (route != "auto" && route != "proxy") return list;
            Action<string> add = raw => {
                var clean = NormalizeCustomProxy(raw);
                if (clean != null && seen.Add(clean)) list.Add(new Uri(clean));
            };
            var proxy = settings == null ? BuiltinProxies[0] : StringValue(settings, "proxy");
            if (proxy == "custom") add(StringValue(settings, "customProxy"));
            else if (Array.IndexOf(BuiltinProxies, proxy) >= 0) add("https://" + proxy);
            foreach (var preset in BuiltinProxies) add("https://" + preset);
            return list;
        }

        public static Uri ProxiedUri(Uri proxyBase, Uri target)
        {
            return new Uri(proxyBase.AbsoluteUri.TrimEnd('/') + "/" + target.AbsoluteUri);
        }

        public static List<KeyValuePair<Uri, Uri>> RouteCandidates(Uri target, Dictionary<string, object> settings, List<Uri> proxyOverrides = null)
        {
            var route = settings == null ? "direct" : StringValue(settings, "route");
            if (route != "auto" && route != "direct" && route != "proxy") route = "direct";
            var candidates = new List<KeyValuePair<Uri, Uri>>();
            if (route == "direct" || route == "auto") candidates.Add(new KeyValuePair<Uri, Uri>(target, null));
            if (route == "auto" || route == "proxy")
            {
                var proxies = proxyOverrides ?? ProxyBases(settings);
                foreach (var proxyBase in proxies)
                    candidates.Add(new KeyValuePair<Uri, Uri>(ProxiedUri(proxyBase, target), proxyBase));
            }
            return candidates;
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
                var digest = ValidSha256(StringValue(saved, "archiveSha256"));
                if (digest != null) state["archiveSha256"] = digest;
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
            string archiveSha256 = null;
            var archiveDigestInvalid = false;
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
                    if (name == ArchiveAsset)
                    {
                        hasArchive = true;
                        object rawDigestObj;
                        if (asset.TryGetValue("digest", out rawDigestObj) && rawDigestObj != null)
                        {
                            var rawDigest = rawDigestObj as string;
                            string validDigest = rawDigest != null && rawDigest.StartsWith("sha256:", StringComparison.OrdinalIgnoreCase)
                                ? ValidSha256(rawDigest.Substring("sha256:".Length))
                                : null;
                            if (validDigest == null) archiveDigestInvalid = true;
                            else if (archiveSha256 != null && !String.Equals(archiveSha256, validDigest, StringComparison.OrdinalIgnoreCase))
                                archiveDigestInvalid = true;
                            else archiveSha256 = validDigest;
                        }
                    }
                }
                required = hasMarker && hasArchive;
            }
            var parsed = new Dictionary<string, object> { { "latestVersion", version }, { "releaseUrl", ReleaseRoot + version },
                { "requiredUpdate", required } };
            if (archiveDigestInvalid) parsed["archiveDigestInvalid"] = true;
            else if (archiveSha256 != null) parsed["archiveSha256"] = archiveSha256;
            return parsed;
        }

        public static Dictionary<string, object> Fetch()
        {
            return ReadRelease(Endpoint);
        }

        private static bool TrustedMarkerUri(Uri uri, Uri proxyBase, bool allowLoopback)
        {
            if (uri == null || uri.UserInfo.Length != 0 || uri.HostNameType == UriHostNameType.IPv6) return false;
            if (allowLoopback && uri.IsLoopback)
            {
                IPAddress ip;
                return uri.Scheme == Uri.UriSchemeHttp && IPAddress.TryParse(uri.DnsSafeHost, out ip) && IPAddress.Loopback.Equals(ip);
            }
            if (uri.Scheme != Uri.UriSchemeHttps) return false;
            if (proxyBase != null && String.Equals(uri.GetLeftPart(UriPartial.Authority), proxyBase.GetLeftPart(UriPartial.Authority), StringComparison.OrdinalIgnoreCase))
                return true;
            var host = uri.IdnHost;
            return uri.IsDefaultPort && (host == "github.com" || host == "raw.githubusercontent.com" ||
                host.EndsWith(".githubusercontent.com", StringComparison.Ordinal));
        }

        private static string ParseMarkerVersion(string text)
        {
            if (text == null) return null;
            var trimmed = text.Trim();
            if (!Regex.IsMatch(trimmed, @"\Av(?:0|[1-9][0-9]{0,9})(?:\.(?:0|[1-9][0-9]{0,9})){2}\z")) return null;
            var version = trimmed.Substring(1);
            return ValidVersion(version) ? version : null;
        }

        private static bool TryReadMarker(Uri startUri, Uri proxyBase, IWebProxy webProxy, bool allowLoopback, Func<bool> allowMirror, int timeoutMs, out string version, out bool notFound)
        {
            version = null;
            notFound = false;
            if (timeoutMs <= 0) return false;
            var uri = startUri;
            using (var deadline = new CancellationTokenSource(timeoutMs))
            {
                for (int hop = 0; hop <= 5; hop++)
                {
                    if (!TrustedMarkerUri(uri, proxyBase, allowLoopback)) return false;
                    if (proxyBase != null && !allowMirror()) return false;
                    var request = (HttpWebRequest)WebRequest.Create(uri);
                    request.Method = "GET";
                    request.AllowAutoRedirect = false;
                    request.Proxy = webProxy;
                    request.Timeout = timeoutMs;
                    request.ReadWriteTimeout = timeoutMs;
                    request.UserAgent = "CodexUsageCard";
                    request.Accept = "text/plain, application/octet-stream";
                    request.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
                    try
                    {
                        using (deadline.Token.Register(request.Abort))
                        using (var response = (HttpWebResponse)request.GetResponse())
                        {
                            var status = (int)response.StatusCode;
                            if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308)
                            {
                                var location = response.Headers["Location"];
                                Uri next;
                                if (hop >= 5 || String.IsNullOrWhiteSpace(location) || !Uri.TryCreate(uri, location, out next) ||
                                    !TrustedMarkerUri(next, proxyBase, allowLoopback)) return false;
                                uri = next;
                                continue;
                            }
                            if (status != 200) return false;
                            if (String.IsNullOrEmpty(response.ContentEncoding) && response.ContentLength > MaximumMarkerBytes) return false;
                            using (var stream = response.GetResponseStream())
                            {
                                var raw = new byte[MaximumMarkerBytes + 1];
                                int total = 0, count;
                                while ((count = stream.Read(raw, total, raw.Length - total)) > 0)
                                {
                                    total += count;
                                    if (total > MaximumMarkerBytes) return false;
                                }
                                if (deadline.IsCancellationRequested || total == 0) return false;
                                string decoded;
                                try { decoded = new UTF8Encoding(false, true).GetString(raw, 0, total); }
                                catch (DecoderFallbackException) { return false; }
                                version = ParseMarkerVersion(decoded);
                                return version != null;
                            }
                        }
                    }
                    catch (WebException error)
                    {
                        var http = error.Response as HttpWebResponse;
                        if (http != null)
                        {
                            var is404 = http.StatusCode == HttpStatusCode.NotFound;
                            http.Dispose();
                            if (is404) { notFound = true; return false; }
                        }
                        else if (error.Response != null) error.Response.Dispose();
                        return false;
                    }
                    catch (Exception error)
                    {
                        if (!(error is IOException || error is InvalidOperationException || error is ArgumentException)) throw;
                        return false;
                    }
                }
            }
            return false;
        }

        public static string PublicHint(string root = null, Uri latestOverride = null, Uri minimumOverride = null, List<Uri> proxyOverrides = null,
            int roundBudgetMs = PublicHintRoundBudgetMs, int requestTimeoutMs = PublicHintRequestTimeoutMs)
        {
            var settings = ReadSettings(root);
            Func<bool> allowMirror = () => MirrorsStillAllowed(root, settings);
            var route = StringValue(settings, "route");
            if (route != "auto" && route != "direct" && route != "proxy") route = "direct";
            var legs = new List<Uri>();
            if (route == "direct" || route == "auto") legs.Add(null);
            if (route == "auto" || route == "proxy")
            {
                var proxies = proxyOverrides ?? ProxyBases(settings);
                foreach (var p in proxies) legs.Add(p);
            }
            var latest = latestOverride ?? new Uri(LatestMarkerUrl);
            var minimum = minimumOverride ?? new Uri(MinimumMarkerUrl);
            var allowLoopback = latestOverride != null || minimumOverride != null || proxyOverrides != null;
            var webProxy = SettingsProxy(ReadNetworkSettings(), null);
            var installed = new Version(ProductVersion);
            var roundClock = System.Diagnostics.Stopwatch.StartNew();
            string staleVersion = null;
            foreach (var proxyBase in legs)
            {
                var remaining = roundBudgetMs - (int)roundClock.ElapsedMilliseconds;
                if (remaining <= 0) break;
                var latestUri = proxyBase == null ? latest : ProxiedUri(proxyBase, latest);
                string version;
                bool notFound;
                if (TryReadMarker(latestUri, proxyBase, webProxy, allowLoopback, allowMirror, Math.Min(requestTimeoutMs, remaining), out version, out notFound))
                {
                    if (new Version(version) > installed) return version;
                    if (proxyBase == null) return version;
                    if (staleVersion == null) staleVersion = version;
                    // A third-party proxy may serve a stale latest marker; check minimum and other allowed proxies.
                    remaining = roundBudgetMs - (int)roundClock.ElapsedMilliseconds;
                    if (remaining <= 0) break;
                    var proxyMinUri = ProxiedUri(proxyBase, minimum);
                    if (TryReadMarker(proxyMinUri, proxyBase, webProxy, allowLoopback, allowMirror, Math.Min(requestTimeoutMs, remaining), out version, out notFound) &&
                        new Version(version) > installed)
                        return version;
                    continue;
                }
                if (notFound)
                {
                    remaining = roundBudgetMs - (int)roundClock.ElapsedMilliseconds;
                    if (remaining <= 0) break;
                    var minimumUri = proxyBase == null ? minimum : ProxiedUri(proxyBase, minimum);
                    if (TryReadMarker(minimumUri, proxyBase, webProxy, allowLoopback, allowMirror, Math.Min(requestTimeoutMs, remaining), out version, out notFound))
                    {
                        if (new Version(version) > installed) return version;
                        if (proxyBase == null) return version;
                        if (staleVersion == null) staleVersion = version;
                    }
                    else if (notFound && proxyBase == null)
                    {
                        return null;
                    }
                }
            }
            return staleVersion;
        }

        private static Dictionary<string, object> ReadRelease(string url)
        {
            var request = (HttpWebRequest)WebRequest.Create(url);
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
            string ignored;
            return IsConfirmed(root, version, out ignored);
        }

        public static bool IsConfirmed(string root, string version, out string archiveDigest)
        {
            archiveDigest = null;
            lock (Gate)
            {
                if (confirmedMinimum != null && confirmedMinimum == version)
                {
                    archiveDigest = confirmedMinimumDigest;
                    return true;
                }
                var state = Load(Path.Combine(root, "release-state.json"), DateTimeOffset.UtcNow);
                if (StringValue(state, "latestVersion") == version)
                {
                    archiveDigest = ValidSha256(StringValue(state, "archiveSha256"));
                    return true;
                }
                return false;
            }
        }

        public static bool ConfirmRetry(string target, Func<Dictionary<string, object>> fetch,
            Func<string, Dictionary<string, object>> readTag = null)
        {
            string ignored;
            return ConfirmRetry(target, fetch, out ignored, readTag);
        }

        public static bool ConfirmRetry(string target, Func<Dictionary<string, object>> fetch,
            out string archiveDigest, Func<string, Dictionary<string, object>> readTag = null)
        {
            archiveDigest = null;
            var release = Parse(fetch());
            var latest = (string)release["latestVersion"];
            if (target == latest)
            {
                archiveDigest = release.ContainsKey("archiveDigestInvalid") ? null : ValidSha256(StringValue(release, "archiveSha256"));
                return true;
            }
            string minimumDigest;
            if (new Version(target) < new Version(latest) && !(bool)release["requiredUpdate"] &&
                Minimum(latest, readTag ?? ReadRelease, out minimumDigest) == target)
            {
                archiveDigest = minimumDigest;
                return true;
            }
            return false;
        }

        // The policy only points to a release. The stable tag itself must still
        // carry both uploaded assets, so removing its marker revokes the order.
        private static string Minimum(string latest, Func<string, Dictionary<string, object>> read, out string minimumDigest)
        {
            minimumDigest = null;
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
                    if ((string)target["latestVersion"] == minimum && (bool)target["requiredUpdate"])
                    {
                        minimumDigest = target.ContainsKey("archiveDigestInvalid") ? null : ValidSha256(StringValue(target, "archiveSha256"));
                        return minimum;
                    }
                    return null;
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
                    // Rate-limit all hints together across groups, restarts and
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
                        string version = null, target = null, minimumDigest = null;
                        try
                        {
                            confirmedMinimum = null;
                            confirmedMinimumDigest = null;
                            var release = Parse(fetch());
                            // The latest release is independently verified even if policy lookup fails.
                            version = (string)release["latestVersion"];
                            state["latestVersion"] = version;
                            state["releaseUrl"] = release["releaseUrl"];
                            var digest = ValidSha256(StringValue(release, "archiveSha256"));
                            if (digest != null) state["archiveSha256"] = digest;
                            else state.Remove("archiveSha256");
                            state["lastSuccessAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                            if (new Version(version) > new Version(ProductVersion))
                                target = (bool)release["requiredUpdate"] ? version : Minimum(version, readTag ?? ReadRelease, out minimumDigest);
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
                        if (target != version)
                        {
                            confirmedMinimum = target;
                            confirmedMinimumDigest = minimumDigest;
                        }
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
