using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class UsageSync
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
        private static readonly Dictionary<string, Task> Background = new Dictionary<string, Task>();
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
            var snapshot = OpenEnvelope(blob, key, group, member);
            ValidateSnapshot(snapshot, account, member);
            return snapshot;
        }
        private static Map OpenEnvelope(string blob, byte[] key, string group, string member)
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
                return Json.DeserializeObject(Utf8.GetString(ReadBounded(gzip, MaxPlaintext))) as Map;
            }
        }
        // Bind the optional encrypted time ranges to this exact snapshot. Legacy clients still read v3.
        internal static void AttachPaid(Map peer, string blob, string paidBlob, byte[] key, string group, string member)
        {
            if (paidBlob == null) return;
            if (paidBlob.Length > 131072 || paidBlob.Length + blob.Length > 524288) throw new InvalidDataException();
            var extra = OpenEnvelope(paidBlob, key, group, member);
            if (extra == null || Str(extra, "snapshot") != B64(DigestBlob(blob)) || !(Field(extra,"ranges") is object[]))
                throw new InvalidDataException();
            var ranges = ArrayField(extra,"ranges");
            if (ranges.Length > 2000) throw new InvalidDataException();
            long updated = Count(peer["updatedAt"]), previous = updated - 14 * 86400L;
            foreach (var item in ranges)
            {
                var pair = item as object[];
                if (pair == null || pair.Length != 2 || Count(pair[0]) < previous ||
                    Count(pair[0]) >= Count(pair[1]) || Count(pair[1]) > updated) throw new InvalidDataException();
                previous = Count(pair[1]);
            }
            peer["paidRanges"] = ranges;
        }
        internal static byte[] DigestBlob(string blob)
        {
            using (var sha = SHA256.Create()) return sha.ComputeHash(Utf8.GetBytes(blob));
        }
        private static long Count(object value)
        {
            if (!(value is int || value is long)) throw new InvalidDataException("Invalid integer");
            var count = Convert.ToInt64(value);
            if (count < 0 || count > MaxCount) throw new InvalidDataException("Invalid count");
            return count;
        }
        private const int AccountScopedSnapshotVersion = 2;
        private const int TierAwareSnapshotVersion = 3;
        private static long SnapshotVersion(Map snapshot)
        {
            var version = Field(snapshot, "v");
            if (version is int) return (int)version;
            if (version is long) return (long)version;
            return 0;
        }
        private static bool AccountScopedSnapshot(Map snapshot)
        {
            var version = SnapshotVersion(snapshot);
            return version == AccountScopedSnapshotVersion || version == TierAwareSnapshotVersion;
        }
        private static void ValidateSnapshot(Map s, string account, string member)
        {
            var version = Count(Field(s, "v"));
            if (Str(s, "format") != "codex-bar-sync" || !(version == 1 || version == AccountScopedSnapshotVersion || version == TierAwareSnapshotVersion) || Str(s, "accountHash") != account ||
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
            var expectedColumns = version == TierAwareSnapshotVersion ? 9 : 8;
            foreach (var raw in ArrayField(s, "buckets"))
            {
                var row = raw as object[];
                if (row == null || row.Length != expectedColumns) throw new InvalidDataException();
                var values = row.Select(Count).ToArray();
                if (values[0] + 300 <= updated - 90 * 86400L || values[0] > updated + 300 || values[0] % 300 != 0 ||
                    values[1] >= models.Length || values[3] > values[2] ||
                    values[4] > values[2] - values[3] || values[5] > 1 || values[7] == 0 ||
                    (expectedColumns == 9 && values[8] > 2)) throw new InvalidDataException();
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
                catch (IOException) { throw new SyncError(deadline.IsCancellationRequested ? "REQUEST_TIMEOUT" : "SYNC_NETWORK_ERROR"); }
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
            cache["presenceReceivedAt"] = receivedAt.ToString("o", CultureInfo.InvariantCulture);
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
        private static bool PresenceFresh(Map cfg, Map cache, DateTimeOffset now)
        {
            // A failed local scan can still have a successful relay GET and fresh peer presence.
            var error = Str(cache, "lastError");
            return object.Equals(Field(cfg, "enabled"), true) && (error == null || error == "LOCAL_USAGE_UNAVAILABLE") &&
                !Due(cache, "presenceReceivedAt", now, 720) &&
                System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable();
        }
        private static void AttachPresence(Map item, Map cache, bool isLocal, bool localActive, DateTimeOffset now, bool fresh)
        {
            var id = Str(item, "memberId");
            var map = Field(cache, "presence") as Map;
            if (map == null && !isLocal) return;
            var entry = id == null ? null : Field(map, id) as Map;
            var seen = Str(entry, "lastSeenAt");
            item["lastSeenAt"] = seen;
            if (!fresh || (isLocal && seen == null))
            {
                item["presence"] = "unknown";
                return;
            }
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
                item["presence"] = (isLocal ? localActive : Str(entry, "activity") == "active" && ageSeconds <= 420)
                    ? "active" : "online";
            else
                item["presence"] = "offline";
        }
        private static Map Status(string action, Map cfg, Map cache, string logs = null, string accountKey = null)
        {
            var members = new Dictionary<string, Map>(StringComparer.Ordinal);
            if (cfg != null)
            {
                var now = DateTimeOffset.UtcNow;
                var fresh = PresenceFresh(cfg, cache, now);
                var localActive = fresh && LocalUsage.IsRecentlyActive(logs, now, accountKey);
                var local = Str(cfg, "memberId");
                foreach (Map m in ArrayField(cache, "roster"))
                {
                    var copy = new Map(m);
                    if (Field(copy, "revokedAt") == null) AttachPresence(copy, cache, Str(copy, "memberId") == local, localActive, now, fresh);
                    members[Str(copy, "memberId")] = copy;
                }
                foreach (var p in Peers(cache))
                {
                    var peerItem = Member(Str(p, "memberId"), Str(p, "nickname"), false, p["relayUpdatedAt"]);
                    AttachPresence(peerItem, cache, false, localActive, now, fresh);
                    members[Str(p, "memberId")] = peerItem;
                }
                var selfItem = Member(local, Str(cfg, "nickname"), true, Field(cache, "lastUploadAt"));
                AttachPresence(selfItem, cache, true, localActive, now, fresh);
                members[local] = selfItem;
            }
            return new Map { { "ok", true }, { "action", action }, { "configured", cfg != null }, { "enabled", object.Equals(Field(cfg, "enabled"), true) },
                { "role", Str(cfg,"role") }, { "relayUrl", Str(cfg,"relayUrl") }, { "groupId", Str(cfg,"groupId") }, { "memberId", Str(cfg,"memberId") },
                { "nickname", Str(cfg,"nickname") }, { "shareSamples", cfg != null },
                { "syncIntervalMinutes", SyncIntervalMinutes(cfg) },
                { "lastSyncAt", Field(cache,"lastSyncAt") }, { "lastError", Str(cache,"lastError") },
                { "historyError", Str(cache,"historyError") }, { "members", members.Values.ToArray() } };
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
                            { "nickname", nick }, { "enabled", true }, { "shareSamples", true },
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
                            if (query.ContainsKey("enabled")) { if (!(query["enabled"] is bool)) throw new InvalidDataException(); cfg["enabled"] = query["enabled"]; }
                            if (query.ContainsKey("shareSamples") && !(query["shareSamples"] is bool)) throw new InvalidDataException();
                            cfg["shareSamples"] = true;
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
                                if (hasPresenceField) StorePresence(cache, presence, Field(list, "serverTime"), DateTimeOffset.UtcNow);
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
        private static string ContentHash(Map snapshot)
        {
            using (var sha = SHA256.Create())
                return BitConverter.ToString(sha.ComputeHash(Utf8.GetBytes(Json.Serialize(snapshot)))).Replace("-", "").ToLowerInvariant();
        }
        private static void Sync(string root, string logs, string accountKey, string account, string path, Map cfg, Map cache, bool manual, Func<bool> active,
            bool scheduled = false, bool waking = false, bool membersOnly = false, bool idle = false, Map buckets = null, string bucketHash = null)
        {
            if (!manual && Str(cache, "lastError") == "SYNC_AUTH_FAILED") return;
            var now = DateTimeOffset.UtcNow;
            var intervalSeconds = SyncIntervalMinutes(cfg) * 60;
            var attemptCooldown = manual ? 0 : (scheduled && intervalSeconds > 0 ? Math.Max(30, intervalSeconds - 5) : 60);
            var uploadCooldown = manual ? 0 : (scheduled && intervalSeconds > 0 ? Math.Min(115, Math.Max(30, intervalSeconds - 5)) : 120);
            // Activity is detectable for three minutes. Probe every two without moving the upload deadline.
            var heartbeat = !manual && !Due(cache, "lastAttemptAt", now, attemptCooldown);
            if (membersOnly)
            {
                if (!Due(cache, "lastPanelAttemptAt", now, 60) || !Due(cache, "lastSyncAt", now, 60)) return;
                cache["lastPanelAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
            }
            else if (!idle)
            {
                if (heartbeat && !waking && (!scheduled || intervalSeconds <= 120 || !Due(cache, "lastProbeAt", now, 115))) return;
                if (!heartbeat) cache["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                cache["lastProbeAt"] = now.ToString("o", CultureInfo.InvariantCulture);
            }
            var persist = false;
            try
            {
                CheckLogin(active);
                var group = Str(cfg, "groupId"); var member = Str(cfg, "memberId");
                var url = GroupsUrl(cfg); var token = Secret(cfg, "memberToken");
                string presenceHeader;
                if (idle)
                {
                    // A wildcard touches presence without downloading snapshots or advancing lastSyncAt.
                    Request(url + "/snapshots", "GET", token, null, "*", "idle", out presenceHeader);
                    ApplyPresenceFromHeader(cache, presenceHeader, DateTimeOffset.UtcNow);
                    if (Str(cache, "lastError") != null && Str(cache, "lastError") != "LOCAL_USAGE_UNAVAILABLE")
                    { cache["lastError"] = null; persist = true; }
                    return;
                }
                var key = Un64(Secret(cfg, "groupKey"));
                var scan = !membersOnly && !heartbeat && (manual || Due(cache, cache.ContainsKey("lastUploadAttemptAt") ? "lastUploadAttemptAt" : "lastUploadAt", now, uploadCooldown));
                // A missing activity header would keep renewing an old "active" state on every panel pull.
                var recentlyActive = membersOnly ? LocalUsage.IsRecentlyActive(logs, now, accountKey)
                    : !scan && LocalUsage.RefreshActivity(logs, now, accountKey);
                var localActivity = recentlyActive ? "active" : "idle";
                // A snapshot replaces all previous buckets. A failed scan must still allow
                // peer downloads, but cannot establish a new local upload checkpoint.
                var snapshot = buckets;
                var unavailable = false;
                if (scan && snapshot == null)
                {
                    try { snapshot = LocalUsage.ReadSyncBuckets(logs, now, accountKey); }
                    catch (IOException error)
                    {
                        // A newly joined device may have no Codex directory yet.
                        unavailable = !(error is DirectoryNotFoundException) || Str(cache, "lastUploadHash") != null;
                    }
                }
                if (snapshot != null)
                {
                    bucketHash = bucketHash ?? ContentHash(snapshot);
                    if (LocalUsage.IsRecentlyActive(logs, now, accountKey)) localActivity = "active";
                    snapshot["format"] = "codex-bar-sync"; snapshot["v"] = TierAwareSnapshotVersion;
                    snapshot["accountHash"] = account; snapshot["memberId"] = member; snapshot["nickname"] = cfg["nickname"];
                    snapshot["bucketSeconds"] = 300; snapshot["retentionDays"] = 90;
                    // Official quota samples are independent of token counts. Never send guessed
                    // or partial samples, or block a complete token upload on unreadable history.
                    string historyError = null;
                    var paidTimeline = new LocalUsage.Billing();
                    try { snapshot["accountSamples"] = RecentUsage.SharedSamples(root, accountKey, now,
                        paidTimeline.Observe, paidTimeline.ObserveLimit, paidTimeline.ObserveBoundary); }
                    catch (Exception error) when (error is IOException || error is UnauthorizedAccessException || error is System.Security.SecurityException)
                    {
                        historyError = error.Message == "HISTORY_CORRUPT" ? "HISTORY_CORRUPT" : "HISTORY_READ_FAILED";
                        snapshot["accountSamples"] = new object[0][];
                    }
                    if (historyError != Str(cache, "historyError"))
                    {
                        cache["historyError"] = historyError;
                        persist = true;
                    }
                    // Compare content independently of upload time and the random encryption IV.
                    var paid = historyError == null ? LocalUsage.PaidRanges(accountKey, now, paidTimeline) : new long[0][];
                    if (paid.Length != 0) snapshot["paidRanges"] = paid;
                    var hash = ContentHash(snapshot);
                    snapshot.Remove("paidRanges");
                    if (hash != Str(cache, "lastUploadHash"))
                    {
                        snapshot["updatedAt"] = (long)(now - Epoch).TotalSeconds;
                        var blob = Encrypt(Json.Serialize(snapshot), key, group, member);
                        var body = new Map { { "contentHash", hash }, { "blob", blob } };
                        if (paid.Length != 0)
                        {
                            var extra = new Map { { "snapshot", B64(DigestBlob(blob)) }, { "ranges", paid } };
                            var paidBlob = Encrypt(Json.Serialize(extra), key, group, member);
                            if (blob.Length + paidBlob.Length <= 524288) body["paidBlob"] = paidBlob;
                        }
                        CheckLogin(active);
                        cache["lastUploadAttemptAt"] = DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture);
                        var sent = Request(url + "/snapshot", "PUT", token, body, null, localActivity);
                        if (Str(sent, "groupId") != group || Str(sent, "memberId") != member || Str(sent, "contentHash") != hash ||
                            Stamp(sent["updatedAt"]) == null) throw new InvalidDataException();
                        cache["lastUploadHash"] = hash; cache["lastUploadAt"] = Stamp(sent["updatedAt"]);
                        persist = true;
                    }
                    if (bucketHash != Str(cache, "lastBucketHash")) persist = true;
                    cache["lastBucketHash"] = bucketHash;
                    cache["lastScannedAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                }
                CheckLogin(active);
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
                        AttachPaid(peer, Str(row,"blob"), Str(row,"paidBlob"), key, group, id);
                        peer["relayUpdatedAt"] = Stamp(row["updatedAt"]);
                        peers.Add(peer);
                    }
                    var removed = new HashSet<string>(Peers(cache).Select(p => Str(p, "memberId")).Where(id => !ids.Contains(id)));
                    cache["roster"] = ArrayField(cache, "roster").Cast<Map>().Where(m => !removed.Contains(Str(m, "memberId"))).ToArray();
                    cache["peers"] = peers.ToArray(); cache["etag"] = etag;
                    ApplyPresenceFromBody(cache, pulled, receivedAt);
                    persist = true;
                }
                else
                {
                    ApplyPresenceFromHeader(cache, presenceHeader, receivedAt);
                }
                if (unavailable) throw new SyncError("LOCAL_USAGE_UNAVAILABLE");
                cache["lastSyncAt"] = receivedAt.ToString("o", CultureInfo.InvariantCulture);
                if (scan || Str(cache, "lastError") != "LOCAL_USAGE_UNAVAILABLE")
                {
                    if (Str(cache, "lastError") != null) persist = true;
                    cache["lastError"] = null;
                }
            }
            catch (Exception e)
            {
                var code = ErrorCode(e);
                if (Str(cache, "lastError") != code) persist = true;
                cache["lastError"] = code;
                if (code == "SYNC_AUTH_FAILED")
                {
                    cache.Remove("peers"); cache.Remove("roster"); cache.Remove("etag");
                    cache.Remove("presence"); cache.Remove("presenceReceivedAt"); cache.Remove("presenceSkewSeconds");
                }
                throw;
            }
            finally
            {
                // Presence and timing changes on 304 only need to live for this process.
                if (persist) SaveCache(path, cache);
                else lock (StoreGate) Caches[path] = new Map(cache);
            }
        }
        public static bool FlushBeforeIdle(string root, string logs, string key, DateTimeOffset last, Func<bool> active, bool online)
        {
            if (String.IsNullOrEmpty(key) || last == DateTimeOffset.MinValue || !active()) return false;
            var account = AccountHash(key);
            var path = CachePath(root, account);
            lock (Operation(path))
            {
                var cfg = Config(root, account);
                if (cfg == null || !active() || !object.Equals(cfg["enabled"], true) || SyncIntervalMinutes(cfg) <= 0) return false;
                var cache = Cache(path, cfg);
                if (Str(cache, "lastError") == "SYNC_AUTH_FAILED") return false;
                DateTimeOffset scanned;
                Map buckets = null;
                string bucketHash = null;
                if (DateTimeOffset.TryParseExact(Str(cache, "lastScannedAt") ?? Str(cache, "lastUploadAt"), "o",
                    CultureInfo.InvariantCulture, DateTimeStyles.None, out scanned))
                {
                    if (last <= scanned)
                    {
                        // Old events can arrive late or be recovered by a parser upgrade.
                        try { buckets = LocalUsage.ReadSyncBuckets(logs, DateTimeOffset.UtcNow, key); }
                        catch (IOException error)
                        {
                            LogStartup("usage-sync-idle-read-failed", 0, error);
                            return true;
                        }
                        bucketHash = ContentHash(buckets);
                        if (bucketHash == Str(cache, "lastBucketHash") && Str(cache, "lastError") != "LOCAL_USAGE_UNAVAILABLE" &&
                            Str(cache, "historyError") == null) return false;
                    }
                }
                else if (last < DateTimeOffset.UtcNow.AddDays(-1)) return false;
                if (!online) return true;
                try
                {
                    Sync(root, logs, key, account, path, cfg, cache, true, active, buckets: buckets, bucketHash: bucketHash);
                    return false;
                }
                catch (SyncError e)
                {
                    LogStartup("usage-sync-idle-failed", 0, e);
                    return e.Code == "SYNC_NETWORK_ERROR" || e.Code == "REQUEST_TIMEOUT" || e.Code == "LOCAL_USAGE_UNAVAILABLE";
                }
            }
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
            private readonly bool idle;
            private readonly int? testIntervalMs;
            private readonly object gate = new object();
            private readonly Timer timer;
            private readonly Action reschedule;
            private volatile bool disposed;
            private int networkFailures;
            private bool waking;

            public SyncScheduler(string root, string logs, string key, string account, Func<bool> active, int initialGraceMs, int? testIntervalMs, bool idle)
            {
                this.root = root; this.logs = logs; this.key = key; this.account = account;
                this.path = CachePath(root, account);
                this.active = active;
                this.initialGraceMs = Math.Max(10, initialGraceMs);
                this.testIntervalMs = testIntervalMs;
                this.idle = idle;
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
                    Map cache;
                    try { cache = Cache(path, cfg); }
                    catch { timer.Change(testIntervalMs ?? 120000, Timeout.Infinite); return; }
                    if (Str(cache, "lastError") == "SYNC_AUTH_FAILED") { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    if (idle)
                    {
                        var delay = initial ? initialGraceMs : (testIntervalMs ?? (networkFailures > 0 ? 600000 : 300000));
                        timer.Change(delay, Timeout.Infinite);
                        return;
                    }
                    var intervalMs = testIntervalMs ?? (minutes * 60 * 1000);
                    var now = DateTimeOffset.UtcNow;
                    var delayMs = initial ? Math.Min(initialGraceMs, intervalMs) : intervalMs;
                    try
                    {
                        DateTimeOffset last;
                        if (DateTimeOffset.TryParseExact(Str(cache, "lastAttemptAt"), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out last) && last <= now)
                        {
                            var remaining = intervalMs - (long)(now - last).TotalMilliseconds;
                            delayMs = remaining <= 0 ? (initial ? Math.Min(initialGraceMs, intervalMs) : (testIntervalMs ?? 1000))
                                : (int)Math.Min(int.MaxValue, remaining);
                        }
                        if (minutes > 2 && !testIntervalMs.HasValue)
                        {
                            var heartbeatMs = initial ? initialGraceMs : 1000;
                            if (DateTimeOffset.TryParseExact(Str(cache, "lastProbeAt"), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out last) && last <= now)
                                heartbeatMs = (int)Math.Max(heartbeatMs, 120000 - (now - last).TotalMilliseconds);
                            delayMs = Math.Min(delayMs, heartbeatMs);
                        }
                        // A short session after sleep can finish before the next scheduled upload.
                        if (initial && Str(Field(Field(cache, "presence") as Map, Str(cfg, "memberId")) as Map, "activity") == "idle")
                        {
                            waking = true;
                            delayMs = Math.Min(delayMs, initialGraceMs);
                        }
                        if (!initial && Str(cache, "lastError") != null)
                            delayMs = Math.Max(delayMs, testIntervalMs ?? Math.Max(Math.Min(intervalMs, 300000),
                                Math.Min(900000, 120000 << Math.Max(0, networkFailures - 1))));
                    }
                    catch { delayMs = Math.Max(delayMs, testIntervalMs ?? (initial ? initialGraceMs : 120000)); }
                    timer.Change(Math.Max(10, delayMs), Timeout.Infinite);
                }
            }

            private void Tick(object state)
            {
                lock (gate) { if (disposed || !active()) return; }
                if (idle)
                {
                    try
                    {
                        if (!System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()) return;
                        lock (Operation(path))
                        {
                            var cfg = Config(root, account);
                            if (disposed || !active() || cfg == null || !object.Equals(cfg["enabled"], true) || SyncIntervalMinutes(cfg) <= 0) return;
                            Sync(root, logs, key, account, path, cfg, Cache(path, cfg), false, active, idle: true);
                            networkFailures = 0;
                        }
                    }
                    catch (Exception error)
                    {
                        if (networkFailures++ == 0) LogStartup("usage-idle-heartbeat-failed", 0, error);
                    }
                    finally { Arm(false); }
                    return;
                }
                var finished = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                lock (StoreGate)
                {
                    if (!Background.ContainsKey(path)) Background.Add(path, finished.Task);
                    else finished = null;
                }
                if (finished == null) { Arm(false); return; }
                try
                {
                    lock (Operation(path))
                    {
                        var current = Config(root, account);
                        if (!disposed && current != null && active() && object.Equals(current["enabled"], true) && SyncIntervalMinutes(current) > 0)
                        {
                            var announce = waking;
                            waking = false;
                            Sync(root, logs, key, account, path, current, Cache(path, current), false, active, scheduled: true, waking: announce);
                            networkFailures = 0;
                        }
                    }
                }
                catch (Exception e)
                {
                    var code = ErrorCode(e);
                    if (code == "SYNC_NETWORK_ERROR" || code == "REQUEST_TIMEOUT")
                        networkFailures = Math.Min(4, networkFailures + 1);
                    LogStartup("usage-sync-scheduled-failed", 0, e);
                }
                finally
                {
                    lock (StoreGate) Background.Remove(path);
                    finished.SetResult(true);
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
        public static IDisposable StartScheduler(string root, string logs, string key, Func<bool> active, int initialGraceMs = 15000, int? testIntervalMs = null, bool idle = false)
        {
            if (String.IsNullOrWhiteSpace(key)) return NoopDisposable.Instance;
            return new SyncScheduler(root, logs, key, AccountHash(key), active, initialGraceMs, testIntervalMs, idle);
        }
        private static Task TriggerBackgroundSync(string root, string logs, string key, string account, string path, Map cfg, Map cache, Func<bool> active)
        {
            lock (StoreGate)
            {
                Task pending;
                if (Background.TryGetValue(path, out pending)) return pending;
                if (Str(cache, "lastError") == "SYNC_AUTH_FAILED" || !Due(cache, "lastAttemptAt", DateTimeOffset.UtcNow, 60)) return null;
                pending = Task.Run(() => {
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
                Background.Add(path, pending);
                return pending;
            }
        }
        public static Task AttachInterval(string root, string logs, string key, Map interval, DateTimeOffset start, DateTimeOffset end, Func<bool> active, bool refresh = true, bool membersOnly = false, LocalUsage.Billing billing = null, PeerView view = null)
        {
            Task pending = null;
            try
            {
                var account = AccountHash(key);
                if (view != null && view.Error != null)
                {
                    interval["group"] = new Map { { "enabled", true }, { "lastError", view.Error } };
                    return null;
                }
                var cfg = view == null ? Config(root, account) : view.ConfigData;
                if (cfg == null || !object.Equals(cfg["enabled"], true)) return null;
                var path = CachePath(root, account);
                var cache = view == null ? Cache(path, cfg) : view.CacheData;
                if (refresh && membersOnly && System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable())
                {
                    lock (Operation(path))
                    {
                        cfg = Config(root, account);
                        if (cfg == null || !object.Equals(cfg["enabled"], true) || !active()) return null;
                        cache = Cache(path, cfg);
                        try { Sync(root, logs, key, account, path, cfg, cache, false, active, membersOnly: true); }
                        catch (Exception e) { LogStartup("usage-members-pull-failed", 0, e); }
                    }
                }
                else if (refresh && !membersOnly) pending = TriggerBackgroundSync(root, logs, key, account, path, cfg, cache, active);
                interval["group"] = BuildGroupPayload(cfg, cache, (Map)interval["local"], start, end, logs, key, billing);
                if (membersOnly) return pending;
                var local = (Map)interval["account"];
                if (Str(local,"status") == "partial" || Str(local,"status") == "insufficient_history" || Str(local,"status") == "reset")
                {
                    var points = Peers(cache).SelectMany(p => ArrayField(p,"accountSamples")).Cast<object[]>().ToArray();
                    if (points.Length == 0) return pending;
                    var merged = RecentUsage.Read(root, key, start, end, points);
                    if (merged["usedPercent"] != null && (local["usedPercent"] == null ||
                        (double)merged["coveredSeconds"] > (double)local["coveredSeconds"] || (bool)merged["fullWindow"] && !(bool)local["fullWindow"]))
                    { merged["mergedFromSync"] = true; interval["account"] = merged; }
                }
            }
            catch (Exception e) { interval["group"] = new Map { { "enabled", true }, { "lastError", ErrorCode(e) } }; }
            return pending;
        }
        private sealed class Totals
        {
            private sealed class ModelTotals
            {
                public readonly long[] Total = new long[] { 0, 0, 0, 1, 0 };
                public long[][] ByTier;
                public LocalUsage.PromoUltrafast Promo;
                public void Add(long input, long cached, long written, bool known, long output, int tier)
                {
                    Total[0] += input; Total[1] += cached; Total[2] += written; Total[3] &= known ? 1 : 0; Total[4] += output;
                    if (tier < 0 || tier > 2) tier = 0;
                    if (ByTier == null) ByTier = new long[3][];
                    var bucket = ByTier[tier];
                    if (bucket == null) ByTier[tier] = bucket = new long[] { 0, 0, 0, 1, 0 };
                    bucket[0] += input; bucket[1] += cached; bucket[2] += written; bucket[3] &= known ? 1 : 0; bucket[4] += output;
                }
            }
            private readonly SortedDictionary<string, ModelTotals> models = new SortedDictionary<string, ModelTotals>(StringComparer.Ordinal);
            private long events;
            private long total;
            private bool partial;
            private static string TierName(int tier) { return tier == 1 ? "fast" : tier == 2 ? "ultrafast" : "default"; }
            private static int TierCode(string tier) { return tier == "fast" ? 1 : tier == "ultrafast" ? 2 : 0; }
            private static Map CountsMap(long[] v)
            {
                return new Map { { "inputTokens", v[0] }, { "cachedInputTokens", v[1] }, { "cacheWriteInputTokens", v[2] },
                    { "cacheWriteKnown", v[3] == 1 }, { "outputTokens", v[4] }, { "totalTokens", v[0] + v[4] } };
            }
            public void AddModel(string model, long input, long cached, long written, bool known, long output, int tier, long? bucketTicks = null)
            {
                ModelTotals row;
                if (!models.TryGetValue(model, out row)) models[model] = row = new ModelTotals();
                row.Add(input, cached, written, known, output, tier);
                if (tier == 2 && bucketTicks < LocalUsage.PromoUltrafast.EndTicks)
                    row.Promo.Add(input, cached, output);
                total += input + output;
                if (total > MaxCount) throw new InvalidDataException();
            }
            public void AddModelRow(Map row)
            {
                var model = Str(row, "model");
                var tiers = Field(row, "tiers") as Map;
                if (tiers != null && tiers.Count > 0)
                {
                    foreach (var pair in tiers)
                    {
                        var sub = pair.Value as Map;
                        if (sub == null) continue;
                        AddModel(model, Count(sub["inputTokens"]), Count(sub["cachedInputTokens"]), Count(sub["cacheWriteInputTokens"]),
                            (bool)sub["cacheWriteKnown"], Count(sub["outputTokens"]), TierCode(pair.Key));
                    }
                    var promo = Field(row, "promoUltrafast") as Map;
                    if (promo != null) models[model].Promo.Add(Count(promo["inputTokens"]), Count(promo["cachedInputTokens"]), Count(promo["outputTokens"]));
                    return;
                }
                AddModel(model, Count(row["inputTokens"]), Count(row["cachedInputTokens"]), Count(row["cacheWriteInputTokens"]),
                    (bool)row["cacheWriteKnown"], Count(row["outputTokens"]), 0);
            }
            public void AddEvents(long value, bool incomplete)
            {
                events += value; partial |= incomplete;
                if (events > MaxCount) throw new InvalidDataException();
            }
            public Map Payload()
            {
                var list = new List<Map>();
                foreach (var m in models)
                {
                    var item = CountsMap(m.Value.Total);
                    item["model"] = m.Key;
                    if (m.Value.ByTier != null && (m.Value.ByTier[1] != null || m.Value.ByTier[2] != null))
                    {
                        var tiers = new Map();
                        for (int t = 0; t < m.Value.ByTier.Length; t++)
                            if (m.Value.ByTier[t] != null) tiers[TierName(t)] = CountsMap(m.Value.ByTier[t]);
                        item["tiers"] = tiers;
                        if (m.Value.ByTier[2] != null) m.Value.Promo.Attach(item, m.Key);
                    }
                    list.Add(item);
                }
                return new Map { { "models", list.ToArray() }, { "eventCount", events }, { "partial", partial } };
            }
        }
        private static bool IsStale(string stamp, DateTimeOffset end, DateTimeOffset now)
        {
            DateTimeOffset at;
            return end <= now && (!DateTimeOffset.TryParseExact(stamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ||
                at < end.AddMinutes(-10));
        }
        internal static Map BuildGroupPayload(Map cfg, Map cache, Map local, DateTimeOffset start, DateTimeOffset end, string logs = null, string accountKey = null, LocalUsage.Billing billing = null)
        {
            var now = DateTimeOffset.UtcNow;
            var fresh = PresenceFresh(cfg, cache, now);
            var localActive = fresh && LocalUsage.IsRecentlyActive(logs, now, accountKey);
            var self = Member(Str(cfg,"memberId"), Str(cfg,"nickname"), true, Field(cache,"lastUploadAt"));
            AttachPresence(self, cache, true, localActive, now, fresh);
            self["stale"] = false;
            foreach (var key in new[] { "models","eventCount","partial" }) self[key] = local[key];
            if (billing != null) self["billing"] = new Map { { "included", billing.Summary["included"] },
                { "credits", billing.Summary["credits"] }, { "unknown", billing.Summary["unknown"] } };
            var members = new List<Map> { self };
            const long bucketTicks = 300 * TimeSpan.TicksPerSecond;
            foreach (var peer in Peers(cache))
            {
                var id = Str(peer,"memberId");
                var stats = new Totals();
                var split = billing == null ? null : new[] { new Totals(), new Totals(), new Totals() };
                var scoped = AccountScopedSnapshot(peer);
                var partial = !scoped || start.ToUnixTimeSeconds() < Count(peer["updatedAt"]) - 90 * 86400L;
                var names = ArrayField(peer,"models");
                // Legacy peers may have uploaded mixed-account totals. Their member identity and official samples remain usable.
                if (scoped) foreach (object[] row in ArrayField(peer,"buckets"))
                {
                    var ticks = Epoch.UtcTicks + Count(row[0]) * TimeSpan.TicksPerSecond;
                    if (ticks + bucketTicks <= start.UtcTicks || ticks >= end.UtcTicks) continue;
                    // Assign a bucket only to the interval containing its start. Both
                    // sides of a cut are approximate, including the side that omits it.
                    if (ticks < start.UtcTicks) { partial = true; continue; }
                    if (ticks + bucketTicks > end.UtcTicks) partial = true;
                    var tier = row.Length >= 9 ? (int)Count(row[8]) : 0;
                    var model = (string)names[Count(row[1])];
                    var input = Count(row[2]); var cached = Count(row[3]); var written = Count(row[4]);
                    var writeKnown = Count(row[5]) == 1; var output = Count(row[6]);
                    stats.AddModel(model, input, cached, written, writeKnown, output, tier, ticks);
                    if (billing != null)
                    {
                        var phase = billing.Phase(ticks, ticks + bucketTicks - 1);
                        split[phase].AddModel(model, input, cached, written, writeKnown, output, tier, ticks);
                    }
                    stats.AddEvents(Count(row[7]), false);
                }
                foreach (string day in ArrayField(peer,"partialDays"))
                {
                    var midnight = DateTimeOffset.ParseExact(day,"yyyy-MM-dd",CultureInfo.InvariantCulture,DateTimeStyles.AssumeUniversal);
                    if (midnight.AddDays(1) > start && midnight < end) { partial = true; break; }
                }
                stats.AddEvents(0, partial);
                var item = stats.Payload();
                if (billing != null) item["billing"] = new Map { { "included", split[0].Payload()["models"] },
                    { "credits", split[1].Payload()["models"] }, { "unknown", split[2].Payload()["models"] } };
                item["memberId"] = id; item["nickname"] = peer["nickname"]; item["isLocal"] = false;
                item["updatedAt"] = peer["relayUpdatedAt"];
                item["stale"] = IsStale(Str(peer,"relayUpdatedAt"), end, now);
                AttachPresence(item, cache, false, localActive, now, fresh);
                members.Add(item);
            }
            var known = new HashSet<string>(members.Select(m => Str(m, "memberId")));
            foreach (Map m in ArrayField(cache,"roster"))
            {
                if (m["revokedAt"] != null || !known.Add(Str(m,"memberId"))) continue;
                var waiting = new Map(m);
                waiting["stale"] = IsStale(Str(m,"updatedAt"), end, now);
                waiting["partial"] = true; waiting["eventCount"] = 0; waiting["models"] = new Map[0];
                AttachPresence(waiting, cache, false, localActive, now, fresh);
                members.Add(waiting);
            }
            var combined = new Totals();
            foreach (var m in members)
            {
                foreach (Map row in (IEnumerable<Map>)m["models"])
                    combined.AddModelRow(row);
                combined.AddEvents(Count(m["eventCount"]), (bool)m["partial"] || (bool)m["stale"]);
            }
            var totals = combined.Payload();
            totals["staleMembers"] = members.Count(m => (bool)m["stale"]);
            return new Map { { "enabled", true }, { "groupId", cfg["groupId"] }, { "selfMemberId", cfg["memberId"] },
                { "lastSyncAt", Field(cache,"lastSyncAt") }, { "lastError", Str(cache,"lastError") },
                { "historyError", Str(cache,"historyError") }, { "bucketSeconds", 300 },
                { "members", members }, { "combined", totals } };
        }
    }
}
