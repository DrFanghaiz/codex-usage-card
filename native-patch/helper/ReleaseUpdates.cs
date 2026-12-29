using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

internal static partial class CodexNativeQuotaPatch
{
    private static class ReleaseUpdates
    {
        private const string ReleaseRoot = "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v";
        private const string Endpoint = "https://api.github.com/repos/DrFanghaiz/codex-usage-card/releases/latest";
        private const string Tags = "https://api.github.com/repos/DrFanghaiz/codex-usage-card/releases/tags/";
        private const string LatestMarkerUrl = "https://github.com/DrFanghaiz/codex-usage-card/releases/latest/download/" + RequiredUpdateAsset;
        private const string MinimumMarkerUrl = "https://github.com/DrFanghaiz/codex-usage-card/releases/download/required-policy/" + RequiredUpdateAsset;
        private const string DirectTagMarkerFormat = "https://github.com/DrFanghaiz/codex-usage-card/releases/download/v{0}/" + RequiredUpdateAsset;
        private const string RawManifestUrl = "https://raw.githubusercontent.com/DrFanghaiz/codex-usage-card/update-manifest/update-manifest.json";
        private const string ReleaseManifestUrl = "https://github.com/DrFanghaiz/codex-usage-card/releases/download/required-policy/codex-usage-card.update-manifest.json";
        private const string SuccessStateName = "release-state.json";
        private const string FailureStateName = "update-failure.json";
        private const string PolicyStateName = "update-policy.json";
        private const string SettingsName = "update-settings.json";
        private const string SettingsStateName = "update-settings.state.json";
        private const string SignedEnvelopeSchema = "codex-usage-card.signed-manifest.v1";
        private const string ManifestPayloadSchema = "codex-usage-card.update-manifest.v1";
        private const string ManifestAlgorithm = "ECDSA-P256-SHA256";
        public static readonly string[] BuiltinProxies = { "gh-proxy.com", "gh-proxy.org", "ghfast.top" };
        public static readonly TimeSpan HintInterval = TimeSpan.FromMinutes(5);
        private static readonly int[] FailureBackoffMinutes = { 2, 5, 15, 30 };
        private const int PublicHintRoundBudgetMs = 12000;
        private const int PublicHintRequestTimeoutMs = 5000;
        private const int MetadataRoundBudgetMs = 25000;
        private const int MetadataRequestTimeoutMs = 10000;
        private const int MaximumResponse = 262144;
        private const int MaximumManifestBytes = 65536;
        private const int MaximumMarkerBytes = 36;
        private const string RequiredUpdateAsset = "codex-usage-card.required-update.txt";
        private const string ArchiveAsset = "codex-usage-card.skill.zip";

        private static readonly byte[] P256SpkiPrefix = {
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04
        };
        private static readonly byte[] EccPublicBlobHeader = { 0x45, 0x43, 0x53, 0x31, 0x20, 0x00, 0x00, 0x00 };

        public sealed class TrustedManifestKey
        {
            public readonly string KeyId;
            public readonly string Algorithm;
            public readonly string PublicKeySpkiBase64;
            public readonly DateTimeOffset NotBefore;
            public readonly DateTimeOffset NotAfter;
            public readonly bool Revoked;

            public TrustedManifestKey(string keyId, string algorithm, string publicKeySpkiBase64,
                DateTimeOffset notBefore, DateTimeOffset notAfter, bool revoked)
            {
                KeyId = keyId;
                Algorithm = algorithm;
                PublicKeySpkiBase64 = publicKeySpkiBase64;
                NotBefore = notBefore;
                NotAfter = notAfter;
                Revoked = revoked;
            }
        }

        // Production trust roots are populated explicitly before a signed-manifest release.
        // Never ship test keys, private keys, or accept unverified keys from manifests or disk.
        private static readonly TrustedManifestKey[] TrustedManifestKeys = new[] {
            new TrustedManifestKey(
                "release-key-2026-01", ManifestAlgorithm,
                "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEMO70RBAu/r8L+ySNZLEQ0/xG3/wMmFIhZhwgAZxlID4ReUgP133PWWC3vSJfJLM4KrJJNOKj9kmE/SBy+/+Wcg==",
                new DateTimeOffset(2026, 12, 28, 0, 0, 0, TimeSpan.Zero),
                new DateTimeOffset(2028, 12, 29, 0, 0, 0, TimeSpan.Zero),
                revoked: false)
        };

        public static bool HasTrustedManifestKeys
        {
            get { return TrustedManifestKeys.Length > 0; }
        }

        public sealed class CheckOptions
        {
            public TrustedManifestKey[] TrustedKeysOverride { get; set; }
            public Func<int, string> RawManifestFetcher { get; set; }
            public Func<int, string> ReleaseManifestFetcher { get; set; }
            public Func<string, int, bool> DirectMarkerVerifier { get; set; }
            public Uri RawManifestUriOverride { get; set; }
            public Uri ReleaseManifestUriOverride { get; set; }
            public Func<string, Uri> DirectMarkerUriOverride { get; set; }
            public int RoundBudgetMs { get; set; }
            public int RequestTimeoutMs { get; set; }

            public CheckOptions()
            {
                RoundBudgetMs = MetadataRoundBudgetMs;
                RequestTimeoutMs = MetadataRequestTimeoutMs;
            }
        }

        private sealed class VerifiedManifest
        {
            public long Revision;
            public string Digest;
            public string KeyId;
            public DateTimeOffset PublishedAt;
            public DateTimeOffset NotBefore;
            public DateTimeOffset ExpiresAt;
            public string LatestVersion;
            public string LatestUrl;
            public string LatestArchiveSha256;
            public string LatestInstallerSha256;
            public bool LatestRequired;
            public string MinimumVersion;
            public string MinimumUrl;
            public string MinimumArchiveSha256;
            public string MinimumInstallerSha256;
        }

        private sealed class CheckOutcome
        {
            public Dictionary<string, object> State;
            public string RequiredTarget;
        }

        private sealed class RootRuntimeState
        {
            public bool Unsaved;
            public Dictionary<string, object> Success;
            public Dictionary<string, object> Failure;
            public Dictionary<string, object> Policy;
            public string ConfirmedMinimum;
            public string ConfirmedMinimumDigest;
            public string ConfirmedMinimumInstallerDigest;
            public string ConfirmedMinimumSource;
            public string ConfirmedLatestVersion;
            public string ConfirmedLatestDigest;
            public string ConfirmedLatestInstallerDigest;
            public string ConfirmedLatestSource;
        }

        private static readonly object Gate = new object();
        private static readonly object InFlightGate = new object();
        private static readonly object SettingsGate = new object();
        private static readonly Dictionary<string, Dictionary<string, object>> SettingsCache =
            new Dictionary<string, Dictionary<string, object>>(StringComparer.OrdinalIgnoreCase);
        private static readonly Dictionary<string, RootRuntimeState> RuntimeCache =
            new Dictionary<string, RootRuntimeState>(StringComparer.OrdinalIgnoreCase);
        private static readonly Dictionary<string, Task<CheckOutcome>> InFlightChecks =
            new Dictionary<string, Task<CheckOutcome>>(StringComparer.OrdinalIgnoreCase);

        private static string lastGlobalFailureCategory;
        private static DateTimeOffset lastGlobalServerRetryUntil = DateTimeOffset.MinValue;
        private static bool lastGlobalTransportFailure;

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

        public static void ResetRuntimeCache()
        {
            lock (Gate)
            {
                RuntimeCache.Clear();
                lastGlobalFailureCategory = null;
                lastGlobalServerRetryUntil = DateTimeOffset.MinValue;
                lastGlobalTransportFailure = false;
            }
        }

        public static bool ShouldTriggerNetworkRecovery(DateTimeOffset now)
        {
            lock (Gate)
            {
                if (!lastGlobalTransportFailure) return false;
                if (lastGlobalFailureCategory == "RATE_LIMITED" && now < lastGlobalServerRetryUntil) return false;
                return true;
            }
        }

        private static string NormalizeRoot(string root)
        {
            if (String.IsNullOrWhiteSpace(root)) return "";
            try { return Path.GetFullPath(root); }
            catch (Exception error)
            {
                if (!(error is ArgumentException || error is NotSupportedException || error is PathTooLongException)) throw;
                return root;
            }
        }

        private static RootRuntimeState GetRuntime(string normalizedRoot)
        {
            RootRuntimeState entry;
            if (!RuntimeCache.TryGetValue(normalizedRoot, out entry))
            {
                entry = new RootRuntimeState();
                RuntimeCache[normalizedRoot] = entry;
            }
            return entry;
        }

        public static bool IsStateWritable(string root)
        {
            if (String.IsNullOrWhiteSpace(root)) return false;
            try
            {
                var full = Path.GetFullPath(root);
                if (!Directory.Exists(full)) return false;
                foreach (var name in new[] { SuccessStateName, FailureStateName, PolicyStateName })
                {
                    var path = Path.Combine(full, name);
                    if (Directory.Exists(path)) return false;
                    if (File.Exists(path))
                        using (File.Open(path, FileMode.Open, FileAccess.Write, FileShare.Read)) { }
                }
                var probe = Path.Combine(full, ".update-write-probe." + Guid.NewGuid().ToString("N") + ".tmp");
                try
                {
                    using (var fs = new FileStream(probe, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                        fs.WriteByte(0x20);
                    return true;
                }
                finally
                {
                    try { if (File.Exists(probe)) File.Delete(probe); }
                    catch (IOException) { }
                    catch (UnauthorizedAccessException) { }
                }
            }
            catch (Exception error)
            {
                if (!(error is IOException || error is UnauthorizedAccessException ||
                    error is System.Security.SecurityException || error is ArgumentException || error is NotSupportedException)) throw;
                return false;
            }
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

        private static DateTimeOffset? Stamp(object value, DateTimeOffset now, bool allowFuture = false)
        {
            DateTimeOffset stamp;
            if (!(value is string)) return null;
            if (!DateTimeOffset.TryParseExact((string)value, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out stamp))
                return null;
            if (!allowFuture && stamp > now.AddMinutes(5)) return null;
            return stamp;
        }

        private static DateTimeOffset? StrictIsoUtc(object value)
        {
            if (!(value is string)) return null;
            var s = (string)value;
            if (s.Length > 40) return null;
            DateTimeOffset stamp;
            if (!DateTimeOffset.TryParseExact(s, new[] {
                "yyyy-MM-dd'T'HH:mm:ss'Z'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'",
                "yyyy-MM-dd'T'HH:mm:sszzz", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz"
            }, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out stamp))
                return null;
            return stamp.ToUniversalTime();
        }

        private static bool TryReadLong(Dictionary<string, object> map, string key, out long value)
        {
            value = 0;
            object raw;
            if (map == null || !map.TryGetValue(key, out raw) || raw == null) return false;
            if (raw is int) { value = (int)raw; return true; }
            if (raw is long) { value = (long)raw; return true; }
            return false;
        }

        private static bool TryReadInt(Dictionary<string, object> map, string key, out int value)
        {
            value = 0;
            long raw;
            if (!TryReadLong(map, key, out raw) || raw < Int32.MinValue || raw > Int32.MaxValue) return false;
            value = (int)raw;
            return true;
        }

        private static string ComputeSha256Hex(byte[] data)
        {
            using (var sha = SHA256.Create())
                return BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "");
        }

        private static bool VerifyEcdsaP256Sha256(string spkiBase64, byte[] payloadBytes, byte[] signatureBytes)
        {
            if (String.IsNullOrWhiteSpace(spkiBase64) || payloadBytes == null || signatureBytes == null || signatureBytes.Length != 64)
                return false;
            byte[] spki;
            try { spki = Convert.FromBase64String(spkiBase64); }
            catch (FormatException) { return false; }
            if (spki.Length != P256SpkiPrefix.Length + 64) return false;
            for (int i = 0; i < P256SpkiPrefix.Length; i++)
                if (spki[i] != P256SpkiPrefix[i]) return false;
            var blob = new byte[EccPublicBlobHeader.Length + 64];
            Buffer.BlockCopy(EccPublicBlobHeader, 0, blob, 0, EccPublicBlobHeader.Length);
            Buffer.BlockCopy(spki, P256SpkiPrefix.Length, blob, EccPublicBlobHeader.Length, 64);
            try
            {
                using (var key = CngKey.Import(blob, CngKeyBlobFormat.EccPublicBlob))
                using (var ecdsa = new ECDsaCng(key))
                {
                    ecdsa.HashAlgorithm = CngAlgorithm.Sha256;
                    return ecdsa.VerifyData(payloadBytes, signatureBytes);
                }
            }
            catch (CryptographicException) { return false; }
            catch (PlatformNotSupportedException) { return false; }
        }

        private static bool VerifySignedManifest(string rawJson, DateTimeOffset now, long persistedRevision, string persistedDigest,
            TrustedManifestKey[] trustedKeysOverride, out VerifiedManifest manifest, out string detailCode)
        {
            manifest = null;
            detailCode = "MANIFEST_SIGNATURE_INVALID";
            var keys = trustedKeysOverride ?? TrustedManifestKeys;
            if (keys == null || keys.Length == 0)
            {
                detailCode = "MANIFEST_TRUST_UNCONFIGURED";
                return false;
            }
            if (String.IsNullOrEmpty(rawJson) || Encoding.UTF8.GetByteCount(rawJson) > MaximumManifestBytes)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            Dictionary<string, object> envelope;
            try { envelope = Json.DeserializeObject(rawJson) as Dictionary<string, object>; }
            catch (Exception error)
            {
                if (!(error is ArgumentException || error is InvalidOperationException)) throw;
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            if (envelope == null || StringValue(envelope, "schema") != SignedEnvelopeSchema)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            var payloadBase64 = StringValue(envelope, "payloadBase64");
            object rawSigs;
            if (String.IsNullOrWhiteSpace(payloadBase64) || !envelope.TryGetValue("signatures", out rawSigs) || !(rawSigs is object[]))
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            var sigArray = (object[])rawSigs;
            if (sigArray.Length == 0 || sigArray.Length > 8)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            byte[] payloadBytes;
            try { payloadBytes = Convert.FromBase64String(payloadBase64); }
            catch (FormatException)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            if (payloadBytes.Length == 0 || payloadBytes.Length > MaximumManifestBytes)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }

            string verifiedKeyId = null;
            bool sawRevoked = false;
            bool sawExpiredKey = false;
            foreach (var rawSig in sigArray)
            {
                var sigMap = rawSig as Dictionary<string, object>;
                if (sigMap == null) continue;
                var keyId = StringValue(sigMap, "keyId");
                var alg = StringValue(sigMap, "algorithm");
                var sigB64 = StringValue(sigMap, "signatureBase64");
                if (String.IsNullOrEmpty(keyId) || alg != ManifestAlgorithm || String.IsNullOrWhiteSpace(sigB64)) continue;
                TrustedManifestKey matched = null;
                for (int i = 0; i < keys.Length; i++)
                {
                    if (keys[i] != null && String.Equals(keys[i].KeyId, keyId, StringComparison.Ordinal))
                    {
                        matched = keys[i];
                        break;
                    }
                }
                if (matched == null) continue;
                if (matched.Revoked) { sawRevoked = true; continue; }
                if (matched.Algorithm != ManifestAlgorithm) continue;
                if (now < matched.NotBefore || now > matched.NotAfter) { sawExpiredKey = true; continue; }
                byte[] sigBytes;
                try { sigBytes = Convert.FromBase64String(sigB64); }
                catch (FormatException) { continue; }
                if (VerifyEcdsaP256Sha256(matched.PublicKeySpkiBase64, payloadBytes, sigBytes))
                {
                    verifiedKeyId = matched.KeyId;
                    break;
                }
            }
            if (verifiedKeyId == null)
            {
                detailCode = sawRevoked ? "MANIFEST_KEY_REVOKED" : (sawExpiredKey ? "MANIFEST_KEY_EXPIRED" : "MANIFEST_SIGNATURE_INVALID");
                return false;
            }

            string payloadText;
            try { payloadText = new UTF8Encoding(false, true).GetString(payloadBytes); }
            catch (DecoderFallbackException)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            Dictionary<string, object> doc;
            try { doc = Json.DeserializeObject(payloadText) as Dictionary<string, object>; }
            catch (Exception error)
            {
                if (!(error is ArgumentException || error is InvalidOperationException)) throw;
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            if (doc == null || StringValue(doc, "schema") != ManifestPayloadSchema)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            int schemaVersion;
            long revision;
            if (!TryReadInt(doc, "schemaVersion", out schemaVersion) || schemaVersion != 1 ||
                !TryReadLong(doc, "revision", out revision) || revision < 1)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }

            var payloadDigest = ComputeSha256Hex(payloadBytes);
            if (persistedRevision > 0)
            {
                if (revision < persistedRevision)
                {
                    detailCode = "MANIFEST_ROLLBACK";
                    return false;
                }
                if (revision == persistedRevision && !String.IsNullOrEmpty(persistedDigest) &&
                    !String.Equals(payloadDigest, persistedDigest, StringComparison.OrdinalIgnoreCase))
                {
                    detailCode = "MANIFEST_CONFLICT";
                    return false;
                }
            }

            object rawPublished, rawNotBefore, rawExpires;
            var publishedAt = doc.TryGetValue("publishedAt", out rawPublished) ? StrictIsoUtc(rawPublished) : null;
            var notBefore = doc.TryGetValue("notBefore", out rawNotBefore) ? StrictIsoUtc(rawNotBefore) : null;
            var expiresAt = doc.TryGetValue("expiresAt", out rawExpires) ? StrictIsoUtc(rawExpires) : null;
            if (!publishedAt.HasValue || !notBefore.HasValue || !expiresAt.HasValue ||
                notBefore.Value > expiresAt.Value || (expiresAt.Value - notBefore.Value) > TimeSpan.FromDays(90))
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            if (now < notBefore.Value || now > expiresAt.Value)
            {
                detailCode = "MANIFEST_EXPIRED";
                return false;
            }

            object rawLatest;
            var latestMap = doc.TryGetValue("latest", out rawLatest) ? rawLatest as Dictionary<string, object> : null;
            if (latestMap == null)
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            var latestVersion = StringValue(latestMap, "version");
            var latestUrl = StringValue(latestMap, "releaseUrl");
            var latestArchiveSha = ValidSha256(StringValue(latestMap, "archiveSha256"));
            var latestInstallerSha = ValidSha256(StringValue(latestMap, "installerSha256"));
            object rawLatestRequired;
            if (!ValidVersion(latestVersion) || latestUrl != ReleaseRoot + latestVersion ||
                latestArchiveSha == null || latestInstallerSha == null ||
                !latestMap.TryGetValue("required", out rawLatestRequired) || !(rawLatestRequired is bool))
            {
                detailCode = "MANIFEST_INVALID";
                return false;
            }
            var latestRequired = (bool)rawLatestRequired;

            string minVersion = null, minUrl = null, minArchiveSha = null, minInstallerSha = null;
            object rawMin;
            if (doc.TryGetValue("minimumRequired", out rawMin) && rawMin != null)
            {
                var minMap = rawMin as Dictionary<string, object>;
                if (minMap == null)
                {
                    detailCode = "MANIFEST_INVALID";
                    return false;
                }
                minVersion = StringValue(minMap, "version");
                minUrl = StringValue(minMap, "releaseUrl");
                minArchiveSha = ValidSha256(StringValue(minMap, "archiveSha256"));
                minInstallerSha = ValidSha256(StringValue(minMap, "installerSha256"));
                if (!ValidVersion(minVersion) || minUrl != ReleaseRoot + minVersion ||
                    minArchiveSha == null || minInstallerSha == null)
                {
                    detailCode = "MANIFEST_INVALID";
                    return false;
                }
                var cmp = new Version(minVersion).CompareTo(new Version(latestVersion));
                if (cmp > 0)
                {
                    detailCode = "MANIFEST_CONFLICT";
                    return false;
                }
                if (cmp == 0 && (!String.Equals(minArchiveSha, latestArchiveSha, StringComparison.OrdinalIgnoreCase) ||
                    !String.Equals(minInstallerSha, latestInstallerSha, StringComparison.OrdinalIgnoreCase)))
                {
                    detailCode = "MANIFEST_CONFLICT";
                    return false;
                }
            }

            manifest = new VerifiedManifest {
                Revision = revision,
                Digest = payloadDigest,
                KeyId = verifiedKeyId,
                PublishedAt = publishedAt.Value,
                NotBefore = notBefore.Value,
                ExpiresAt = expiresAt.Value,
                LatestVersion = latestVersion,
                LatestUrl = latestUrl,
                LatestArchiveSha256 = latestArchiveSha,
                LatestInstallerSha256 = latestInstallerSha,
                LatestRequired = latestRequired,
                MinimumVersion = minVersion,
                MinimumUrl = minUrl,
                MinimumArchiveSha256 = minArchiveSha,
                MinimumInstallerSha256 = minInstallerSha
            };
            detailCode = null;
            return true;
        }

        private static Dictionary<string, object> EmptySuccess()
        {
            return new Dictionary<string, object> {
                { "currentVersion", ProductVersion }, { "latestVersion", null }, { "releaseUrl", null },
                { "lastSuccessAt", null }, { "source", null }
            };
        }

        private static Dictionary<string, object> EmptyFailure()
        {
            return new Dictionary<string, object> {
                { "lastAttemptAt", null }, { "lastHintAt", null }, { "lastFailureAt", null },
                { "consecutiveFailures", 0 }, { "errorCode", null }, { "errorCategory", null },
                { "detailCode", null }, { "httpStatus", null }, { "retryAfterUntil", null },
                { "nextCheckAt", null }, { "diagnosis", null }
            };
        }

        private static Dictionary<string, object> EmptyPolicy()
        {
            return new Dictionary<string, object> {
                { "manifestRevision", 0L }, { "manifestDigest", null }, { "manifestKeyId", null },
                { "manifestPublishedAt", null }, { "manifestExpiresAt", null },
                { "minimumRequiredVersion", null }, { "minimumRequiredUrl", null },
                { "minimumRequiredArchiveSha256", null }, { "minimumRequiredInstallerSha256", null },
                { "minimumRequiredSource", null }, { "latestVersion", null }, { "latestArchiveSha256", null },
                { "latestRequired", false }, { "updatedAt", null }
            };
        }

        private static Dictionary<string, object> ReadJsonFile(string path, int maxBytes)
        {
            if (!File.Exists(path)) return null;
            try
            {
                var info = new FileInfo(path);
                if (info.Length > maxBytes) return null;
                return Json.DeserializeObject(File.ReadAllText(path, Encoding.UTF8)) as Dictionary<string, object>;
            }
            catch (Exception error)
            {
                if (!(error is IOException || error is UnauthorizedAccessException ||
                    error is ArgumentException || error is InvalidOperationException)) throw;
                return null;
            }
        }

        private static Dictionary<string, object> LoadSuccess(string root, DateTimeOffset now, bool refreshInstalled, out Dictionary<string, object> legacyRaw)
        {
            var state = EmptySuccess();
            legacyRaw = null;
            var path = Path.Combine(root, SuccessStateName);
            var saved = ReadJsonFile(path, MaximumResponse);
            if (saved == null) return state;
            legacyRaw = saved;
            object rawSuccess;
            var successAt = saved.TryGetValue("lastSuccessAt", out rawSuccess) ? Stamp(rawSuccess, now) : null;
            var version = StringValue(saved, "latestVersion");
            if (successAt.HasValue && ValidVersion(version) && StringValue(saved, "releaseUrl") == ReleaseRoot + version)
            {
                state["latestVersion"] = version;
                state["releaseUrl"] = ReleaseRoot + version;
                state["lastSuccessAt"] = successAt.Value.ToString("o", CultureInfo.InvariantCulture);
                var digest = ValidSha256(StringValue(saved, "archiveSha256"));
                if (digest != null) state["archiveSha256"] = digest;
                var instDigest = ValidSha256(StringValue(saved, "installerSha256"));
                if (instDigest != null) state["installerSha256"] = instDigest;
                var src = StringValue(saved, "source");
                if (src == "github-api" || src == "github-raw-manifest" || src == "github-release-manifest")
                    state["source"] = src;
            }
            if (refreshInstalled && StringValue(saved, "currentVersion") != ProductVersion &&
                (state["lastSuccessAt"] != null || saved.ContainsKey("lastAttemptAt")))
            {
                try { Save(path, state); }
                catch (Exception error)
                {
                    if (!(error is IOException || error is UnauthorizedAccessException || error is System.Security.SecurityException)) throw;
                }
            }
            return state;
        }

        private static Dictionary<string, object> LoadFailure(string root, DateTimeOffset now, Dictionary<string, object> legacyRaw)
        {
            var failure = EmptyFailure();
            var path = Path.Combine(root, FailureStateName);
            var saved = ReadJsonFile(path, MaximumResponse);
            var source = saved ?? legacyRaw;
            if (source == null) return failure;

            foreach (var key in new[] { "lastAttemptAt", "lastHintAt", "lastFailureAt" })
            {
                object raw;
                var stamp = source.TryGetValue(key, out raw) ? Stamp(raw, now) : null;
                if (stamp.HasValue) failure[key] = stamp.Value.ToString("o", CultureInfo.InvariantCulture);
            }
            object rawRetry;
            var retryUntil = source.TryGetValue("retryAfterUntil", out rawRetry) ? Stamp(rawRetry, now, allowFuture: true) : null;
            if (retryUntil.HasValue && retryUntil.Value <= now.AddHours(24))
                failure["retryAfterUntil"] = retryUntil.Value.ToString("o", CultureInfo.InvariantCulture);
            object rawNext;
            var nextAt = source.TryGetValue("nextCheckAt", out rawNext) ? Stamp(rawNext, now, allowFuture: true) : null;
            if (nextAt.HasValue && nextAt.Value <= now.AddHours(24))
                failure["nextCheckAt"] = nextAt.Value.ToString("o", CultureInfo.InvariantCulture);

            int consecutive;
            if (TryReadInt(source, "consecutiveFailures", out consecutive) && consecutive >= 0 && consecutive <= 100)
                failure["consecutiveFailures"] = consecutive;
            var errorCode = StringValue(source, "errorCode");
            if (errorCode == "UPDATE_CHECK_FAILED" || errorCode == "UPDATE_OFFLINE")
            {
                failure["errorCode"] = errorCode;
                if ((int)failure["consecutiveFailures"] == 0) failure["consecutiveFailures"] = 1;
            }
            var category = StringValue(source, "errorCategory");
            if (!String.IsNullOrEmpty(category)) failure["errorCategory"] = category;
            var detail = StringValue(source, "detailCode");
            if (!String.IsNullOrEmpty(detail)) failure["detailCode"] = detail;
            int status;
            if (TryReadInt(source, "httpStatus", out status) && status >= 100 && status <= 599)
                failure["httpStatus"] = status;
            object rawDiag;
            if (source.TryGetValue("diagnosis", out rawDiag) && rawDiag is Dictionary<string, object>)
                failure["diagnosis"] = SanitizeUpdateDiagnosis((Dictionary<string, object>)rawDiag);
            return failure;
        }

        private static Dictionary<string, object> LoadPolicy(string root, DateTimeOffset now)
        {
            var policy = EmptyPolicy();
            var path = Path.Combine(root, PolicyStateName);
            var saved = ReadJsonFile(path, MaximumResponse);
            long rev;
            if (saved == null && !File.Exists(path) && !Directory.Exists(path)) return policy;
            if (saved == null || !TryReadLong(saved, "manifestRevision", out rev) || rev < 0 ||
                (rev > 0 && ValidSha256(StringValue(saved, "manifestDigest")) == null))
            {
                // Never repair an unreadable revision floor by resetting it to zero.
                policy["unreadable"] = true;
                return policy;
            }
            if (rev > 0)
            {
                policy["manifestRevision"] = rev;
                var digest = ValidSha256(StringValue(saved, "manifestDigest"));
                if (digest != null) policy["manifestDigest"] = digest;
                var keyId = StringValue(saved, "manifestKeyId");
                if (!String.IsNullOrEmpty(keyId) && keyId.Length <= 64) policy["manifestKeyId"] = keyId;
            }
            foreach (var key in new[] { "manifestPublishedAt", "updatedAt" })
            {
                object raw;
                var stamp = saved.TryGetValue(key, out raw) ? Stamp(raw, now) : null;
                if (stamp.HasValue) policy[key] = stamp.Value.ToString("o", CultureInfo.InvariantCulture);
            }
            object rawExp;
            var exp = saved.TryGetValue("manifestExpiresAt", out rawExp) ? Stamp(rawExp, now, allowFuture: true) : null;
            if (exp.HasValue) policy["manifestExpiresAt"] = exp.Value.ToString("o", CultureInfo.InvariantCulture);

            var minVer = StringValue(saved, "minimumRequiredVersion");
            if (ValidVersion(minVer) && StringValue(saved, "minimumRequiredUrl") == ReleaseRoot + minVer)
            {
                policy["minimumRequiredVersion"] = minVer;
                policy["minimumRequiredUrl"] = ReleaseRoot + minVer;
                var minZip = ValidSha256(StringValue(saved, "minimumRequiredArchiveSha256"));
                if (minZip != null) policy["minimumRequiredArchiveSha256"] = minZip;
                var minInst = ValidSha256(StringValue(saved, "minimumRequiredInstallerSha256"));
                if (minInst != null) policy["minimumRequiredInstallerSha256"] = minInst;
                var minSrc = StringValue(saved, "minimumRequiredSource");
                if (minSrc == "github-api" || minSrc == "github-raw-manifest" || minSrc == "github-release-manifest")
                    policy["minimumRequiredSource"] = minSrc;
            }
            var latestVer = StringValue(saved, "latestVersion");
            var latestZip = ValidSha256(StringValue(saved, "latestArchiveSha256"));
            if (ValidVersion(latestVer) && latestZip != null)
            {
                policy["latestVersion"] = latestVer;
                policy["latestArchiveSha256"] = latestZip;
            }
            object rawReq;
            if (saved.TryGetValue("latestRequired", out rawReq) && rawReq is bool)
                policy["latestRequired"] = (bool)rawReq;
            return policy;
        }

        private static TimeSpan FailureBackoffDelay(int consecutiveFailures)
        {
            if (consecutiveFailures <= 0) return TimeSpan.FromHours(1);
            var index = Math.Min(consecutiveFailures - 1, FailureBackoffMinutes.Length - 1);
            return TimeSpan.FromMinutes(FailureBackoffMinutes[index]);
        }

        private static DateTimeOffset ComputeNextCheckAt(DateTimeOffset attemptAt, Dictionary<string, object> failure, DateTimeOffset now)
        {
            var errorCode = StringValue(failure, "errorCode");
            int consecutive = 0;
            TryReadInt(failure, "consecutiveFailures", out consecutive);
            var delay = String.IsNullOrEmpty(errorCode) ? TimeSpan.FromHours(1) : FailureBackoffDelay(Math.Max(1, consecutive));
            var next = attemptAt + delay;
            object rawRetry;
            var serverRetry = failure.TryGetValue("retryAfterUntil", out rawRetry) ? Stamp(rawRetry, now, allowFuture: true) : null;
            if (serverRetry.HasValue && serverRetry.Value > next)
            {
                var maxCap = attemptAt.AddHours(24);
                next = serverRetry.Value > maxCap ? maxCap : serverRetry.Value;
            }
            return next;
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

        private static bool TrySave(string path, Dictionary<string, object> state)
        {
            try
            {
                Save(path, state);
                return true;
            }
            catch (Exception error)
            {
                if (!(error is IOException || error is UnauthorizedAccessException ||
                    error is System.Security.SecurityException || error is ArgumentException || error is NotSupportedException)) throw;
                return false;
            }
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

        private static bool TrustedOfficialUri(Uri uri, bool allowLoopback, bool allowApi = false)
        {
            if (uri == null || uri.UserInfo.Length != 0 || uri.HostNameType == UriHostNameType.IPv6) return false;
            if (allowLoopback && uri.IsLoopback)
            {
                IPAddress ip;
                return uri.Scheme == Uri.UriSchemeHttp && IPAddress.TryParse(uri.DnsSafeHost, out ip) && IPAddress.Loopback.Equals(ip);
            }
            if (uri.Scheme != Uri.UriSchemeHttps || !uri.IsDefaultPort) return false;
            var host = uri.IdnHost;
            if (allowApi && host == "api.github.com") return true;
            return host == "github.com" || host == "raw.githubusercontent.com" ||
                host.EndsWith(".githubusercontent.com", StringComparison.Ordinal);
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

        private static string FetchOfficialManifestText(Uri startUri, bool allowLoopback, int timeoutMs)
        {
            if (timeoutMs <= 0) throw new WebException("Manifest deadline exceeded", WebExceptionStatus.Timeout);
            var webProxy = SettingsProxy(ReadNetworkSettings(), null);
            var uri = startUri;
            using (var deadline = new CancellationTokenSource(timeoutMs))
            {
                for (int hop = 0; hop <= 5; hop++)
                {
                    if (!TrustedOfficialUri(uri, allowLoopback, allowApi: false))
                        throw new InvalidDataException("Untrusted manifest host");
                    var request = (HttpWebRequest)WebRequest.Create(uri);
                    request.Method = "GET";
                    request.AllowAutoRedirect = false;
                    request.Proxy = webProxy;
                    request.Timeout = timeoutMs;
                    request.ReadWriteTimeout = timeoutMs;
                    request.UserAgent = "CodexUsageCard/" + ProductVersion;
                    request.Accept = "application/json, text/plain";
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
                                    !TrustedOfficialUri(next, allowLoopback, allowApi: false))
                                    throw new InvalidDataException("Untrusted manifest redirect");
                                uri = next;
                                continue;
                            }
                            if (status != 200) throw new InvalidDataException("Manifest HTTP " + status);
                            if (String.IsNullOrEmpty(response.ContentEncoding) && response.ContentLength > MaximumManifestBytes)
                                throw new InvalidDataException("Manifest too large");
                            using (var stream = response.GetResponseStream())
                            {
                                var raw = new byte[MaximumManifestBytes + 1];
                                int total = 0, count;
                                while ((count = stream.Read(raw, total, raw.Length - total)) > 0)
                                {
                                    total += count;
                                    if (total > MaximumManifestBytes) throw new InvalidDataException("Manifest too large");
                                }
                                if (deadline.IsCancellationRequested)
                                    throw new WebException("Manifest timed out", WebExceptionStatus.Timeout);
                                return new UTF8Encoding(false, true).GetString(raw, 0, total);
                            }
                        }
                    }
                    catch (IOException error)
                    {
                        throw new WebException("Manifest read interrupted", error,
                            deadline.IsCancellationRequested ? WebExceptionStatus.Timeout : WebExceptionStatus.ReceiveFailure, null);
                    }
                }
            }
            throw new InvalidDataException("Too many manifest redirects");
        }

        private static bool VerifyDirectRequiredMarker(string targetVersion, int timeoutMs, CheckOptions options, out bool markerWithdrawn)
        {
            markerWithdrawn = false;
            if (!ValidVersion(targetVersion) || timeoutMs <= 0) return false;
            if (options != null && options.DirectMarkerVerifier != null)
            {
                return options.DirectMarkerVerifier(targetVersion, timeoutMs);
            }
            Uri uri;
            bool allowLoopback = false;
            if (options != null && options.DirectMarkerUriOverride != null)
            {
                uri = options.DirectMarkerUriOverride(targetVersion);
                allowLoopback = true;
            }
            else
            {
                uri = new Uri(String.Format(CultureInfo.InvariantCulture, DirectTagMarkerFormat, targetVersion));
            }
            IWebProxy webProxy;
            try { webProxy = SettingsProxy(ReadNetworkSettings(), null); }
            catch (Exception error)
            {
                if (!(error is NetworkConfigurationException || error is IOException || error is UnauthorizedAccessException || error is CryptographicException || error is FormatException)) throw;
                return false;
            }
            string observed;
            bool notFound;
            // Strictly direct to github.com (proxyBase = null, allowMirror = false).
            var ok = TryReadMarker(uri, null, webProxy, allowLoopback, () => false, timeoutMs, out observed, out notFound);
            markerWithdrawn = notFound;
            return ok && observed == targetVersion;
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
            return ReadReleaseWithTimeout(url, IoDeadlineMilliseconds);
        }

        private static Dictionary<string, object> ReadReleaseWithTimeout(string url, int timeoutMs)
        {
            if (timeoutMs <= 0) throw new WebException("Release deadline exceeded", WebExceptionStatus.Timeout);
            var request = (HttpWebRequest)WebRequest.Create(url);
            request.Method = "GET"; request.AllowAutoRedirect = false;
            request.Proxy = SettingsProxy(ReadNetworkSettings(), null);
            var reqTimeout = Math.Min(timeoutMs, 10000);
            request.Timeout = reqTimeout; request.ReadWriteTimeout = reqTimeout;
            request.UserAgent = "CodexUsageCard/" + ProductVersion;
            request.Accept = "application/vnd.github+json";
            request.Headers["X-GitHub-Api-Version"] = "2022-11-28";
            request.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            using (var deadline = new CancellationTokenSource(timeoutMs))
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

        private static DateTimeOffset? ParseRateLimitRetry(WebHeaderCollection headers, DateTimeOffset now)
        {
            if (headers == null) return null;
            DateTimeOffset? retryAt = null;
            var retryAfter = headers["Retry-After"];
            if (!String.IsNullOrWhiteSpace(retryAfter))
            {
                int seconds;
                DateTimeOffset date;
                if (Int32.TryParse(retryAfter.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out seconds))
                {
                    if (seconds < 1) seconds = 1;
                    if (seconds > 86400) seconds = 86400;
                    retryAt = now.AddSeconds(seconds);
                }
                else if (DateTimeOffset.TryParseExact(retryAfter.Trim(), "r", CultureInfo.InvariantCulture,
                    DateTimeStyles.AssumeUniversal, out date) && date > now)
                {
                    retryAt = date > now.AddHours(24) ? now.AddHours(24) : date;
                }
            }
            var resetHeader = headers["X-RateLimit-Reset"];
            long epoch;
            if (!String.IsNullOrWhiteSpace(resetHeader) && Int64.TryParse(resetHeader.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out epoch) && epoch > 0)
            {
                var resetTime = DateTimeOffset.FromUnixTimeSeconds(epoch);
                if (resetTime > now)
                {
                    if (resetTime > now.AddHours(24)) resetTime = now.AddHours(24);
                    if (!retryAt.HasValue || resetTime > retryAt.Value) retryAt = resetTime;
                }
            }
            return retryAt;
        }

        private static bool IsUsingExplicitProxy()
        {
            try
            {
                var net = ReadNetworkSettings();
                return net != null && StringValue(net, "mode") == "proxy";
            }
            catch { return false; }
        }

        private static void ClassifyError(Exception error, DateTimeOffset now, out string category, out string detailCode,
            out int? httpStatus, out DateTimeOffset? serverRetryAt, out bool isTransport)
        {
            category = "INVALID_RESPONSE";
            detailCode = null;
            httpStatus = null;
            serverRetryAt = null;
            isTransport = false;

            if (error is NetworkConfigurationException)
            {
                category = "PROXY_ERROR";
                detailCode = "NETWORK_CONFIG_INVALID";
                isTransport = true;
                return;
            }
            var web = error as WebException;
            if (web != null)
            {
                var http = web.Response as HttpWebResponse;
                if (http != null)
                {
                    httpStatus = (int)http.StatusCode;
                    var headers = http.Headers;
                    var remaining = headers == null ? null : headers["X-RateLimit-Remaining"];
                    var retryHeader = headers == null ? null : headers["Retry-After"];
                    var parsedRetry = ParseRateLimitRetry(headers, now);
                    http.Dispose();
                    if (httpStatus == 407)
                    {
                        category = "PROXY_ERROR";
                        detailCode = "PROXY_AUTH_REQUIRED";
                        isTransport = true;
                        return;
                    }
                    if (httpStatus == 429 || (httpStatus == 403 && (remaining == "0" || !String.IsNullOrWhiteSpace(retryHeader) || parsedRetry.HasValue)))
                    {
                        category = "RATE_LIMITED";
                        detailCode = "HTTP_" + httpStatus.Value.ToString(CultureInfo.InvariantCulture);
                        serverRetryAt = parsedRetry ?? now.AddMinutes(15);
                        return;
                    }
                    if (httpStatus == 503 && parsedRetry.HasValue)
                    {
                        category = "RATE_LIMITED";
                        detailCode = "HTTP_503";
                        serverRetryAt = parsedRetry;
                        return;
                    }
                    category = "INVALID_RESPONSE";
                    detailCode = "HTTP_" + httpStatus.Value.ToString(CultureInfo.InvariantCulture);
                    return;
                }
                if (web.Response != null) web.Response.Dispose();
                switch (web.Status)
                {
                    case WebExceptionStatus.NameResolutionFailure:
                        category = "DNS_FAILED"; isTransport = true; return;
                    case WebExceptionStatus.ProxyNameResolutionFailure:
                        category = "PROXY_ERROR"; detailCode = "PROXY_DNS_FAILED"; isTransport = true; return;
                    case WebExceptionStatus.TrustFailure:
                    case WebExceptionStatus.SecureChannelFailure:
                        category = "TLS_FAILED"; isTransport = true; return;
                    case WebExceptionStatus.Timeout:
                    case WebExceptionStatus.RequestCanceled:
                        category = "TIMEOUT"; isTransport = true; return;
                    case WebExceptionStatus.ConnectFailure:
                        category = IsUsingExplicitProxy() ? "PROXY_ERROR" : "CONNECTION_FAILED"; isTransport = true; return;
                    case WebExceptionStatus.ConnectionClosed:
                    case WebExceptionStatus.SendFailure:
                    case WebExceptionStatus.ReceiveFailure:
                        category = "CONNECTION_FAILED"; isTransport = true; return;
                    default:
                        category = "INVALID_RESPONSE"; return;
                }
            }
            if (error is IOException || error is UnauthorizedAccessException || error is System.Security.SecurityException)
            {
                category = "LOCAL_IO_ERROR";
                return;
            }
            if (error is CryptographicException || error is FormatException)
            {
                category = "PROXY_ERROR";
                detailCode = "NETWORK_CONFIG_INVALID";
                return;
            }
            category = "INVALID_RESPONSE";
        }

        private static Dictionary<string, object> AttemptRecord(string stage, string route, string category, string detailCode, int? httpStatus, int durationMs)
        {
            var rec = new Dictionary<string, object> {
                { "stage", stage },
                { "route", route },
                { "category", category },
                { "durationMs", Math.Max(0, Math.Min(600000, durationMs)) }
            };
            if (!String.IsNullOrEmpty(detailCode)) rec["detailCode"] = detailCode;
            if (httpStatus.HasValue) rec["httpStatus"] = httpStatus.Value;
            return rec;
        }

        private static readonly HashSet<string> AllowedDiagStages = new HashSet<string>(new[] {
            "idle", "github_api", "policy_api", "tag_api", "manifest_raw", "manifest_release",
            "required_reverify", "local_state", "installer_download", "archive_download", "verify", "install"
        });
        private static readonly HashSet<string> AllowedDiagRoutes = new HashSet<string>(new[] {
            "direct_api", "direct_raw", "direct_release", "direct_github", "proxy_builtin", "proxy_custom", "none"
        });
        private static readonly HashSet<string> AllowedDiagSources = new HashSet<string>(new[] {
            "github-api", "github-raw-manifest", "github-release-manifest", "cache", "none"
        });
        private static readonly HashSet<string> AllowedDiagCategories = new HashSet<string>(new[] {
            "OK", "DNS_FAILED", "TLS_FAILED", "TIMEOUT", "CONNECTION_FAILED", "PROXY_ERROR",
            "RATE_LIMITED", "INVALID_RESPONSE", "MANIFEST_SIGNATURE_INVALID", "LOCAL_IO_ERROR",
            "REQUIRED_REVERIFY_FAILED"
        });
        private static readonly HashSet<string> AllowedDiagDetails = new HashSet<string>(new[] {
            "MANIFEST_TRUST_UNCONFIGURED", "MANIFEST_SIGNATURE_INVALID", "MANIFEST_KEY_REVOKED",
            "MANIFEST_KEY_EXPIRED", "MANIFEST_ROLLBACK", "MANIFEST_EXPIRED", "MANIFEST_CONFLICT",
            "MANIFEST_INVALID", "SOURCE_CONFLICT", "REQUIRED_WITHDRAWN", "REQUIRED_REVERIFY_FAILED",
            "UPDATE_STATE_UNWRITABLE", "PROXY_AUTH_REQUIRED", "PROXY_DNS_FAILED", "NETWORK_CONFIG_INVALID"
        });

        private static string SafeDetailCode(string raw)
        {
            if (String.IsNullOrEmpty(raw)) return null;
            if (AllowedDiagDetails.Contains(raw)) return raw;
            if (Regex.IsMatch(raw, @"\AHTTP_[1-5][0-9]{2}\z")) return raw;
            return null;
        }

        public static Dictionary<string, object> SanitizeUpdateDiagnosis(Dictionary<string, object> raw)
        {
            if (raw == null) return null;
            var stage = StringValue(raw, "stage");
            var route = StringValue(raw, "route");
            var source = StringValue(raw, "source");
            var category = StringValue(raw, "category");
            var detail = SafeDetailCode(StringValue(raw, "detailCode"));
            int httpStatus = 0, durationMs = 0, failures = 0;
            var hasStatus = TryReadInt(raw, "httpStatus", out httpStatus) && httpStatus >= 100 && httpStatus <= 599;
            TryReadInt(raw, "durationMs", out durationMs);
            TryReadInt(raw, "consecutiveFailures", out failures);
            object rawWritable, rawTrust, rawChecked, rawNext, rawAttempts;
            var stateWritable = !raw.TryGetValue("stateWritable", out rawWritable) || Object.Equals(rawWritable, true);
            var trustConfigured = raw.TryGetValue("manifestTrustConfigured", out rawTrust) && Object.Equals(rawTrust, true);
            var checkedAt = raw.TryGetValue("checkedAt", out rawChecked) ? StrictIsoUtc(rawChecked) : null;
            var nextRetryAt = raw.TryGetValue("nextRetryAt", out rawNext) ? StrictIsoUtc(rawNext) : null;
            long manifestRev;
            var hasRev = TryReadLong(raw, "manifestRevision", out manifestRev) && manifestRev > 0;

            var clean = new Dictionary<string, object> {
                { "stage", AllowedDiagStages.Contains(stage) ? stage : "idle" },
                { "route", AllowedDiagRoutes.Contains(route) ? route : "none" },
                { "source", AllowedDiagSources.Contains(source) ? source : "none" },
                { "category", AllowedDiagCategories.Contains(category) ? category : "INVALID_RESPONSE" },
                { "detailCode", detail },
                { "httpStatus", hasStatus ? (object)httpStatus : null },
                { "durationMs", Math.Max(0, Math.Min(600000, durationMs)) },
                { "checkedAt", checkedAt.HasValue ? checkedAt.Value.ToString("o", CultureInfo.InvariantCulture) : null },
                { "nextRetryAt", nextRetryAt.HasValue ? nextRetryAt.Value.ToString("o", CultureInfo.InvariantCulture) : null },
                { "consecutiveFailures", Math.Max(0, Math.Min(100, failures)) },
                { "stateWritable", stateWritable },
                { "manifestTrustConfigured", trustConfigured }
            };
            if (hasRev) clean["manifestRevision"] = manifestRev;
            var safeAttempts = new List<object>();
            if (raw.TryGetValue("attempts", out rawAttempts))
            {
                var list = rawAttempts as System.Collections.IEnumerable;
                if (list != null && !(rawAttempts is string))
                {
                    foreach (var item in list)
                    {
                        if (safeAttempts.Count >= 6) break;
                        var m = item as Dictionary<string, object>;
                        if (m == null) continue;
                        var aStage = StringValue(m, "stage");
                        var aRoute = StringValue(m, "route");
                        var aCat = StringValue(m, "category");
                        var aDetail = SafeDetailCode(StringValue(m, "detailCode"));
                        int aStatus = 0, aDur = 0;
                        var aHasStatus = TryReadInt(m, "httpStatus", out aStatus) && aStatus >= 100 && aStatus <= 599;
                        TryReadInt(m, "durationMs", out aDur);
                        safeAttempts.Add(AttemptRecord(
                            AllowedDiagStages.Contains(aStage) ? aStage : "idle",
                            AllowedDiagRoutes.Contains(aRoute) ? aRoute : "none",
                            AllowedDiagCategories.Contains(aCat) ? aCat : "INVALID_RESPONSE",
                            aDetail, aHasStatus ? (int?)aStatus : null, aDur));
                    }
                }
            }
            clean["attempts"] = safeAttempts;
            return clean;
        }

        public static Dictionary<string, object> ReadDiagnosisSnapshot(string root)
        {
            if (String.IsNullOrWhiteSpace(root)) return null;
            var now = DateTimeOffset.UtcNow;
            var normalized = NormalizeRoot(root);
            Dictionary<string, object> success, failure, policy;
            lock (Gate)
            {
                Dictionary<string, object> legacyRaw;
                success = LoadSuccess(normalized, now, false, out legacyRaw);
                failure = LoadFailure(normalized, now, legacyRaw);
                policy = LoadPolicy(normalized, now);
                RootRuntimeState mem;
                if (RuntimeCache.TryGetValue(normalized, out mem))
                {
                    if ((mem.Unsaved || success["lastSuccessAt"] == null) && mem.Success != null) success = new Dictionary<string, object>(mem.Success);
                    if ((mem.Unsaved || failure["lastAttemptAt"] == null) && mem.Failure != null) failure = new Dictionary<string, object>(mem.Failure);
                    if ((mem.Unsaved || policy["updatedAt"] == null) && mem.Policy != null) policy = new Dictionary<string, object>(mem.Policy);
                }
            }
            var settings = ReadSettings(normalized);
            var route = StringValue(settings, "route");
            var proxy = StringValue(settings, "proxy");
            var diag = failure["diagnosis"] as Dictionary<string, object>;
            var cleanDiag = SanitizeUpdateDiagnosis(diag);
            var snapshot = new Dictionary<string, object> {
                { "CurrentVersion", ProductVersion },
                { "LatestVersion", StringValue(success, "latestVersion") },
                { "MinimumRequiredVersion", StringValue(policy, "minimumRequiredVersion") },
                { "LastSuccessAt", StringValue(success, "lastSuccessAt") },
                { "LastAttemptAt", StringValue(failure, "lastAttemptAt") },
                { "NextCheckAt", StringValue(failure, "nextCheckAt") },
                { "Source", StringValue(success, "source") ?? (cleanDiag != null ? StringValue(cleanDiag, "source") : "none") },
                { "Route", route == "auto" || route == "direct" || route == "proxy" ? route : "direct" },
                { "Proxy", proxy == "custom" || Array.IndexOf(BuiltinProxies, proxy) >= 0 ? proxy : null },
                { "StateWritable", cleanDiag != null && cleanDiag.ContainsKey("stateWritable") ? cleanDiag["stateWritable"] : (object)IsStateWritable(normalized) },
                { "ManifestTrustConfigured", HasTrustedManifestKeys },
                { "ErrorCode", StringValue(failure, "errorCode") },
                { "ConsecutiveFailures", failure["consecutiveFailures"] }
            };
            long rev;
            if (TryReadLong(policy, "manifestRevision", out rev) && rev > 0) snapshot["ManifestRevision"] = rev;
            if (cleanDiag != null)
            {
                snapshot["Stage"] = cleanDiag["stage"];
                snapshot["Category"] = cleanDiag["category"];
                snapshot["DetailCode"] = cleanDiag["detailCode"];
                snapshot["HttpStatus"] = cleanDiag["httpStatus"];
                snapshot["DurationMs"] = cleanDiag["durationMs"];
                snapshot["Attempts"] = cleanDiag["attempts"];
            }
            return snapshot;
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch)
        {
            return Check(root, now, fetch, false);
        }

        private static bool BlocksInstallation(Dictionary<string, object> failure)
        {
            var category = StringValue(failure, "errorCategory");
            return category == "MANIFEST_SIGNATURE_INVALID" || category == "REQUIRED_REVERIFY_FAILED";
        }

        public static bool InstallationBlocked(string root)
        {
            var normalized = NormalizeRoot(root);
            lock (Gate)
            {
                var mem = GetRuntime(normalized);
                return mem.Unsaved || LoadPolicy(normalized, DateTimeOffset.UtcNow).ContainsKey("unreadable") ||
                    BlocksInstallation(LoadFailure(normalized, DateTimeOffset.UtcNow, null));
            }
        }

        public static bool IsConfirmed(string root, string version)
        {
            string ignored;
            return IsConfirmed(root, version, out ignored);
        }

        public static bool IsConfirmed(string root, string version, out string archiveDigest)
        {
            string ignoredInstaller, ignoredSource;
            return IsConfirmed(root, version, out archiveDigest, out ignoredInstaller, out ignoredSource);
        }

        public static bool IsConfirmed(string root, string version, out string archiveDigest, out string installerDigest, out string source)
        {
            archiveDigest = null;
            installerDigest = null;
            source = null;
            if (!ValidVersion(version) || InstallationBlocked(root)) return false;
            var normalized = NormalizeRoot(root);
            lock (Gate)
            {
                RootRuntimeState mem;
                if (RuntimeCache.TryGetValue(normalized, out mem))
                {
                    if (mem.ConfirmedMinimum != null && mem.ConfirmedMinimum == version)
                    {
                        archiveDigest = mem.ConfirmedMinimumDigest;
                        installerDigest = mem.ConfirmedMinimumInstallerDigest;
                        source = mem.ConfirmedMinimumSource;
                        return source == "github-api";
                    }
                    if (mem.ConfirmedLatestVersion != null && mem.ConfirmedLatestVersion == version)
                    {
                        archiveDigest = mem.ConfirmedLatestDigest;
                        installerDigest = mem.ConfirmedLatestInstallerDigest;
                        source = mem.ConfirmedLatestSource;
                        return source == "github-api";
                    }
                }
                Dictionary<string, object> legacyRaw;
                var state = LoadSuccess(normalized, DateTimeOffset.UtcNow, false, out legacyRaw);
                if (StringValue(state, "latestVersion") == version)
                {
                    archiveDigest = ValidSha256(StringValue(state, "archiveSha256"));
                    installerDigest = ValidSha256(StringValue(state, "installerSha256"));
                    source = StringValue(state, "source") ?? "github-api";
                    // A cached manifest is display data only. Revalidate its signature,
                    // revision, expiry and marker before handing off the installer.
                    return source == "github-api";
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
            string ignoredInstaller, ignoredSource;
            return ConfirmRetry(target, fetch, out archiveDigest, out ignoredInstaller, out ignoredSource, readTag, null, false, null);
        }

        public static bool ConfirmRetry(string target, Func<Dictionary<string, object>> fetch,
            out string archiveDigest, out string installerDigest, out string source,
            Func<string, Dictionary<string, object>> readTag = null, CheckOptions options = null,
            bool isRequired = false, string root = null)
        {
            archiveDigest = null;
            installerDigest = null;
            source = null;
            if (!ValidVersion(target)) return false;
            var now = DateTimeOffset.UtcNow;
            long persistedRevision = 0;
            string persistedDigest = null;
            Dictionary<string, object> persistedPolicy = null;
            bool coolingDown = false;
            var budget = System.Diagnostics.Stopwatch.StartNew();
            var roundBudgetMs = options != null ? options.RoundBudgetMs : MetadataRoundBudgetMs;
            var reqTimeoutMs = options != null ? options.RequestTimeoutMs : MetadataRequestTimeoutMs;
            if (!String.IsNullOrWhiteSpace(root))
            {
                lock (Gate)
                {
                    persistedPolicy = LoadPolicy(NormalizeRoot(root), now);
                    if (persistedPolicy.ContainsKey("unreadable")) return false;
                    var failure = LoadFailure(NormalizeRoot(root), now, null);
                    if (BlocksInstallation(failure)) return false;
                    coolingDown = Stamp(failure["retryAfterUntil"], now, true) > now;
                    TryReadLong(persistedPolicy, "manifestRevision", out persistedRevision);
                    persistedDigest = ValidSha256(StringValue(persistedPolicy, "manifestDigest"));
                }
            }

            try
            {
                if (coolingDown) throw new WebException("API cooldown", WebExceptionStatus.RequestCanceled);
                var release = Parse(fetch());
                var latest = (string)release["latestVersion"];
                if (target == latest)
                {
                    var digest = release.ContainsKey("archiveDigestInvalid") ? null : ValidSha256(StringValue(release, "archiveSha256"));
                    if (HasPolicyDigestConflict(persistedPolicy, target, digest)) return false;
                    if (isRequired && !(bool)release["requiredUpdate"]) return false;
                    archiveDigest = digest;
                    source = "github-api";
                    return true;
                }
                string minimumDigest;
                if (new Version(target) < new Version(latest) && !(bool)release["requiredUpdate"] &&
                    Minimum(latest, readTag ?? ReadRelease, out minimumDigest, budget, roundBudgetMs, reqTimeoutMs) == target)
                {
                    if (HasPolicyDigestConflict(persistedPolicy, target, minimumDigest)) return false;
                    archiveDigest = minimumDigest;
                    source = "github-api";
                    return true;
                }
                return false;
            }
            catch (Exception apiError)
            {
                if (!(apiError is WebException || apiError is InvalidDataException || apiError is IOException)) throw;
                var webErr = apiError as WebException;
                if (webErr != null && webErr.Response != null) webErr.Response.Dispose();
                var keys = options != null && options.TrustedKeysOverride != null ? options.TrustedKeysOverride : TrustedManifestKeys;
                if (keys == null || keys.Length == 0)
                {
                    if (apiError is InvalidDataException) throw;
                    return false;
                }
                VerifiedManifest manifest;
                string manifestSource, detail;
                var attempts = new List<object>();
                DateTimeOffset? ignoredRetry;
                if (!TryFetchVerifiedManifestFallback(now, persistedRevision, persistedDigest, options, budget, roundBudgetMs, reqTimeoutMs,
                    attempts, out manifest, out manifestSource, out detail, out ignoredRetry))
                    return false;

                if (HasPolicyDigestConflict(persistedPolicy, manifest.LatestVersion, manifest.LatestArchiveSha256) ||
                    HasPolicyDigestConflict(persistedPolicy, manifest.MinimumVersion, manifest.MinimumArchiveSha256)) return false;
                if (!String.IsNullOrWhiteSpace(root))
                {
                    lock (Gate)
                    {
                        var current = LoadPolicy(root, now);
                        if (current.ContainsKey("unreadable") || !AcceptsRevision(current, manifest.Revision, manifest.Digest))
                            return false;
                        if ((long)current["manifestRevision"] < manifest.Revision)
                        {
                            RememberRevision(current, manifest);
                            if (!TrySave(Path.Combine(root, PolicyStateName), current)) return false;
                        }
                    }
                }
                if (target == manifest.LatestVersion)
                {
                    if (isRequired || manifest.LatestRequired)
                    {
                        if (!manifest.LatestRequired) return false;
                        bool withdrawn;
                        var remaining = roundBudgetMs - (int)budget.ElapsedMilliseconds;
                        if (!VerifyDirectRequiredMarker(target, Math.Min(reqTimeoutMs, remaining), options, out withdrawn))
                            return false;
                    }
                    archiveDigest = manifest.LatestArchiveSha256;
                    installerDigest = manifest.LatestInstallerSha256;
                    source = manifestSource;
                    return true;
                }
                if (manifest.MinimumVersion != null && target == manifest.MinimumVersion)
                {
                    bool withdrawn;
                    var remaining = roundBudgetMs - (int)budget.ElapsedMilliseconds;
                    if (!VerifyDirectRequiredMarker(target, Math.Min(reqTimeoutMs, remaining), options, out withdrawn))
                        return false;
                    archiveDigest = manifest.MinimumArchiveSha256;
                    installerDigest = manifest.MinimumInstallerSha256;
                    source = manifestSource;
                    return true;
                }
                return false;
            }
        }

        private static bool AcceptsRevision(Dictionary<string, object> policy, long revision, string digest)
        {
            var previous = (long)policy["manifestRevision"];
            return revision > previous || (revision == previous && (revision == 0 ||
                String.Equals(StringValue(policy, "manifestDigest"), digest, StringComparison.OrdinalIgnoreCase)));
        }

        private static void RememberRevision(Dictionary<string, object> policy, VerifiedManifest manifest)
        {
            policy["manifestRevision"] = manifest.Revision;
            policy["manifestDigest"] = manifest.Digest;
            policy["manifestKeyId"] = manifest.KeyId;
            policy["manifestPublishedAt"] = manifest.PublishedAt.ToString("o", CultureInfo.InvariantCulture);
            policy["manifestExpiresAt"] = manifest.ExpiresAt.ToString("o", CultureInfo.InvariantCulture);
        }

        private static bool HasPolicyDigestConflict(Dictionary<string, object> policy, string version, string digest)
        {
            if (policy == null || String.IsNullOrEmpty(version) || String.IsNullOrEmpty(digest)) return false;
            var pLatest = StringValue(policy, "latestVersion");
            var pLatestSha = ValidSha256(StringValue(policy, "latestArchiveSha256"));
            if (pLatest == version && pLatestSha != null && !String.Equals(pLatestSha, digest, StringComparison.OrdinalIgnoreCase))
                return true;
            var pMin = StringValue(policy, "minimumRequiredVersion");
            var pMinSha = ValidSha256(StringValue(policy, "minimumRequiredArchiveSha256"));
            if (pMin == version && pMinSha != null && !String.Equals(pMinSha, digest, StringComparison.OrdinalIgnoreCase))
                return true;
            return false;
        }

        // The policy only points to a release. The stable tag itself must still
        // carry both uploaded assets, so removing its marker revokes the order.
        private static string Minimum(string latest, Func<string, Dictionary<string, object>> read, out string minimumDigest,
            System.Diagnostics.Stopwatch clock, int budgetMs, int timeoutMs)
        {
            minimumDigest = null;
            if (read == ReadRelease)
                read = url => ReadReleaseWithTimeout(url, Math.Min(timeoutMs, budgetMs - (int)clock.ElapsedMilliseconds));
            try
            {
                var policy = read(Tags + "required-policy");
                object assets;
                if (policy == null || StringValue(policy, "tag_name") != "required-policy" ||
                    !policy.TryGetValue("assets", out assets) || !(assets is object[])) return null;
                foreach (var item in (object[])assets)
                {
                    var asset = item as Dictionary<string, object>;
                    if (asset == null || StringValue(asset, "name") != RequiredUpdateAsset ||
                        StringValue(asset, "state") != "uploaded") continue;
                    var tag = StringValue(asset, "label");
                    var minimum = tag != null && tag.StartsWith("v", StringComparison.Ordinal) ? tag.Substring(1) : null;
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

        private static bool TryFetchVerifiedManifestFallback(DateTimeOffset now, long persistedRevision, string persistedDigest,
            CheckOptions options, System.Diagnostics.Stopwatch budget, int roundBudgetMs, int requestTimeoutMs,
            List<object> attempts, out VerifiedManifest verified, out string source, out string failDetail, out DateTimeOffset? serverRetryAt)
        {
            verified = null;
            source = null;
            failDetail = null;
            serverRetryAt = null;

            var keys = options != null && options.TrustedKeysOverride != null ? options.TrustedKeysOverride : TrustedManifestKeys;
            bool customFetchers = options != null && (options.RawManifestFetcher != null || options.ReleaseManifestFetcher != null ||
                options.RawManifestUriOverride != null || options.ReleaseManifestUriOverride != null);
            if ((keys == null || keys.Length == 0) && !customFetchers)
            {
                return false;
            }

            var legs = new[] {
                new { Stage = "manifest_raw", Route = "direct_raw", Source = "github-raw-manifest",
                    Fetcher = options != null ? options.RawManifestFetcher : null,
                    UriOverride = options != null ? options.RawManifestUriOverride : null,
                    DefaultUrl = RawManifestUrl },
                new { Stage = "manifest_release", Route = "direct_release", Source = "github-release-manifest",
                    Fetcher = options != null ? options.ReleaseManifestFetcher : null,
                    UriOverride = options != null ? options.ReleaseManifestUriOverride : null,
                    DefaultUrl = ReleaseManifestUrl }
            };

            foreach (var leg in legs)
            {
                var remaining = roundBudgetMs - (int)budget.ElapsedMilliseconds;
                if (remaining <= 0)
                {
                    attempts.Add(AttemptRecord(leg.Stage, leg.Route, "TIMEOUT", null, null, 0));
                    break;
                }
                if (options != null && (options.RawManifestFetcher != null || options.ReleaseManifestFetcher != null) &&
                    leg.Fetcher == null && leg.UriOverride == null)
                {
                    continue;
                }
                var legSw = System.Diagnostics.Stopwatch.StartNew();
                var legTimeout = Math.Min(requestTimeoutMs, remaining);
                try
                {
                    string rawText;
                    if (leg.Fetcher != null) rawText = leg.Fetcher(legTimeout);
                    else rawText = FetchOfficialManifestText(leg.UriOverride ?? new Uri(leg.DefaultUrl), leg.UriOverride != null, legTimeout);
                    legSw.Stop();

                    VerifiedManifest candidate;
                    string detail;
                    if (VerifySignedManifest(rawText, now, persistedRevision, persistedDigest, keys, out candidate, out detail))
                    {
                        attempts.Add(AttemptRecord(leg.Stage, leg.Route, "OK", null, 200, (int)legSw.ElapsedMilliseconds));
                        if (verified != null && candidate.Revision == verified.Revision && candidate.Digest != verified.Digest)
                        {
                            failDetail = "SOURCE_CONFLICT";
                            return false;
                        }
                        if (verified == null || candidate.Revision > verified.Revision)
                        {
                            verified = candidate;
                            source = leg.Source;
                        }
                        failDetail = null;
                        continue;
                    }
                    attempts.Add(AttemptRecord(leg.Stage, leg.Route, "MANIFEST_SIGNATURE_INVALID", detail, 200, (int)legSw.ElapsedMilliseconds));
                    failDetail = detail;
                    if (detail == "MANIFEST_TRUST_UNCONFIGURED" || detail == "MANIFEST_CONFLICT") return false;
                }
                catch (Exception error)
                {
                    if (!(error is WebException || error is InvalidDataException || error is IOException ||
                        error is NetworkConfigurationException || error is CryptographicException || error is FormatException)) throw;
                    legSw.Stop();
                    string cat, det;
                    int? status;
                    DateTimeOffset? retry;
                    bool transport;
                    ClassifyError(error, now, out cat, out det, out status, out retry, out transport);
                    attempts.Add(AttemptRecord(leg.Stage, leg.Route, cat, det, status, (int)legSw.ElapsedMilliseconds));
                    if (retry.HasValue && (!serverRetryAt.HasValue || retry.Value > serverRetryAt.Value))
                        serverRetryAt = retry;
                }
            }
            return verified != null;
        }

        private static Dictionary<string, object> BuildCombinedState(Dictionary<string, object> success, Dictionary<string, object> failure,
            Dictionary<string, object> policy, DateTimeOffset now, bool stateWritable, bool readOnly, bool cachedCheck)
        {
            readOnly |= BlocksInstallation(failure);
            var combined = new Dictionary<string, object> {
                { "currentVersion", ProductVersion },
                { "latestVersion", success["latestVersion"] },
                { "releaseUrl", success["releaseUrl"] },
                { "lastSuccessAt", success["lastSuccessAt"] },
                { "lastAttemptAt", failure["lastAttemptAt"] },
                { "errorCode", failure["errorCode"] },
                { "stateWritable", stateWritable },
                { "readOnly", readOnly }
            };
            if (success.ContainsKey("archiveSha256") && success["archiveSha256"] != null)
                combined["archiveSha256"] = success["archiveSha256"];
            if (success.ContainsKey("installerSha256") && success["installerSha256"] != null)
                combined["installerSha256"] = success["installerSha256"];
            if (success.ContainsKey("source") && success["source"] != null)
                combined["source"] = success["source"];
            if (failure["lastHintAt"] != null) combined["lastHintAt"] = failure["lastHintAt"];
            if (policy != null && policy["minimumRequiredVersion"] != null)
                combined["minimumRequiredVersion"] = policy["minimumRequiredVersion"];
            if (failure["diagnosis"] != null) combined["diagnosis"] = failure["diagnosis"];
            if (!stateWritable) combined["storageWarning"] = "UPDATE_STATE_UNWRITABLE";
            if (cachedCheck) combined["cachedCheck"] = true;

            var attemptStamp = Stamp(failure["lastAttemptAt"], now) ?? now;
            object rawNext;
            var persistedNext = failure.TryGetValue("nextCheckAt", out rawNext) ? Stamp(rawNext, now, allowFuture: true) : null;
            var nextCheck = persistedNext ?? ComputeNextCheckAt(attemptStamp, failure, now);
            combined["nextCheckAt"] = nextCheck.ToString("o", CultureInfo.InvariantCulture);
            return combined;
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch, bool force)
        {
            string ignored;
            return Check(root, now, fetch, force, out ignored);
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<Dictionary<string, object>> fetch,
            bool force, out string requiredTarget, bool hinted = false, Func<string, Dictionary<string, object>> readTag = null,
            CheckOptions options = null, bool networkRecovered = false)
        {
            requiredTarget = null;
            var normalized = NormalizeRoot(root);

            Task<CheckOutcome> joinTask = null;
            TaskCompletionSource<CheckOutcome> ownerTcs = null;

            lock (InFlightGate)
            {
                if (InFlightChecks.TryGetValue(normalized, out joinTask))
                {
                    // Coalesce concurrent callers into the single active network check.
                }
                else
                {
                    // Quick check under Gate to see if cached result can be returned immediately without registering in-flight.
                    lock (Gate)
                    {
                        Dictionary<string, object> legacyRaw;
                        var mem = GetRuntime(normalized);
                        var success = LoadSuccess(normalized, now, true, out legacyRaw);
                        var failure = LoadFailure(normalized, now, legacyRaw);
                        var policy = LoadPolicy(normalized, now);
                        if (mem.Unsaved && mem.Failure != null)
                        {
                            failure = new Dictionary<string, object>(mem.Failure);
                            if (mem.Success != null) success = new Dictionary<string, object>(mem.Success);
                            if (mem.Policy != null) policy = new Dictionary<string, object>(mem.Policy);
                        }

                        var attempt = Stamp(failure["lastAttemptAt"], now);
                        var lastHint = Stamp(failure["lastHintAt"], now);
                        var expediteHint = hinted && (!lastHint.HasValue || now - lastHint.Value >= HintInterval);
                        object rawRetry;
                        var serverRetryUntil = failure.TryGetValue("retryAfterUntil", out rawRetry) ? Stamp(rawRetry, now, allowFuture: true) : null;
                        var inServerCooldown = serverRetryUntil.HasValue && now < serverRetryUntil.Value;
                        var lastCat = StringValue(failure, "errorCategory");
                        var lastWasTransport = lastCat == "DNS_FAILED" || lastCat == "TLS_FAILED" || lastCat == "TIMEOUT" ||
                            lastCat == "CONNECTION_FAILED" || lastCat == "PROXY_ERROR" || StringValue(failure, "errorCode") == "UPDATE_OFFLINE";
                        var expediteRecovery = networkRecovered && lastWasTransport && !inServerCooldown;

                        var due = true;
                        if (attempt.HasValue)
                        {
                            if (force)
                            {
                                due = now >= attempt.Value + TimeSpan.FromSeconds(10) && !inServerCooldown;
                            }
                            else if (expediteHint || expediteRecovery)
                            {
                                due = now >= attempt.Value + TimeSpan.FromSeconds(10) && !inServerCooldown;
                            }
                            else
                            {
                                var scheduledNext = ComputeNextCheckAt(attempt.Value, failure, now);
                                due = now >= scheduledNext;
                            }
                        }

                        if (!due)
                        {
                            var writableNow = !mem.Unsaved && !policy.ContainsKey("unreadable") && IsStateWritable(normalized);
                            var cached = BuildCombinedState(success, failure, policy, now, writableNow, !writableNow, cachedCheck: force);
                            return cached;
                        }
                    }

                    ownerTcs = new TaskCompletionSource<CheckOutcome>(TaskCreationOptions.RunContinuationsAsynchronously);
                    InFlightChecks[normalized] = ownerTcs.Task;
                }
            }

            if (joinTask != null)
            {
                var joined = joinTask.GetAwaiter().GetResult();
                return new Dictionary<string, object>(joined.State);
            }

            try
            {
                var outcome = ExecuteCheck(normalized, now, fetch, force, hinted, readTag, options);
                requiredTarget = outcome.RequiredTarget;
                ownerTcs.TrySetResult(outcome);
                return new Dictionary<string, object>(outcome.State);
            }
            catch (Exception error)
            {
                var fallback = new CheckOutcome {
                    State = new Dictionary<string, object> {
                        { "currentVersion", ProductVersion }, { "latestVersion", null }, { "releaseUrl", null },
                        { "lastSuccessAt", null }, { "lastAttemptAt", now.ToString("o", CultureInfo.InvariantCulture) },
                        { "errorCode", "UPDATE_CHECK_FAILED" },
                        { "nextCheckAt", now.AddMinutes(FailureBackoffMinutes[0]).ToString("o", CultureInfo.InvariantCulture) },
                        { "stateWritable", false }, { "readOnly", true }
                    },
                    RequiredTarget = null
                };
                ownerTcs.TrySetResult(fallback);
                if (error is OutOfMemoryException || error is ThreadAbortException) throw;
                return new Dictionary<string, object>(fallback.State);
            }
            finally
            {
                lock (InFlightGate)
                {
                    Task<CheckOutcome> current;
                    if (InFlightChecks.TryGetValue(normalized, out current) && ReferenceEquals(current, ownerTcs.Task))
                        InFlightChecks.Remove(normalized);
                }
            }
        }

        private static CheckOutcome ExecuteCheck(string normalized, DateTimeOffset now, Func<Dictionary<string, object>> fetch,
            bool force, bool hinted, Func<string, Dictionary<string, object>> readTag, CheckOptions options)
        {
            Dictionary<string, object> success, failure, policy;
            long persistedRevision = 0;
            string persistedDigest = null;
            bool stateWritable = true;
            var attempts = new List<object>();
            var roundSw = System.Diagnostics.Stopwatch.StartNew();
            var roundBudgetMs = options != null ? options.RoundBudgetMs : MetadataRoundBudgetMs;
            var requestTimeoutMs = options != null ? options.RequestTimeoutMs : MetadataRequestTimeoutMs;
            var trustConfigured = (options != null && options.TrustedKeysOverride != null ? options.TrustedKeysOverride.Length : TrustedManifestKeys.Length) > 0;

            lock (Gate)
            {
                Dictionary<string, object> legacyRaw;
                var mem = GetRuntime(normalized);
                success = LoadSuccess(normalized, now, true, out legacyRaw);
                failure = LoadFailure(normalized, now, legacyRaw);
                policy = LoadPolicy(normalized, now);
                if (policy.ContainsKey("unreadable")) stateWritable = false;
                if (mem.Unsaved && mem.Failure != null)
                {
                    failure = new Dictionary<string, object>(mem.Failure);
                    if (mem.Success != null) success = new Dictionary<string, object>(mem.Success);
                    if (mem.Policy != null) policy = new Dictionary<string, object>(mem.Policy);
                }
                TryReadLong(policy, "manifestRevision", out persistedRevision);
                persistedDigest = ValidSha256(StringValue(policy, "manifestDigest"));
                mem.ConfirmedMinimum = null;
                mem.ConfirmedMinimumDigest = null;
                mem.ConfirmedMinimumInstallerDigest = null;
                mem.ConfirmedMinimumSource = null;

                failure["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                if (hinted) failure["lastHintAt"] = failure["lastAttemptAt"];
                // Persist attempt timestamp before HTTP when writable; if unwritable, continue in read-only mode.
                if (!TrySave(Path.Combine(normalized, FailureStateName), failure))
                {
                    stateWritable = false;
                }
            }

            string requiredTarget = null;
            string confirmedMin = null, confirmedMinDigest = null, confirmedMinInst = null, confirmedMinSrc = null;
            string confirmedLatest = null, confirmedLatestDigest = null, confirmedLatestInst = null, confirmedLatestSrc = null;
            string finalStage = "github_api", finalRoute = "direct_api", finalSource = "none";
            string finalCategory = "OK", finalDetail = null;
            int? finalHttpStatus = null;
            DateTimeOffset? serverRetryAt = null;
            bool sawTransportError = false;
            bool checkSucceeded = false;
            bool readOnlyForced = !stateWritable;

            // Step 1: Primary official GitHub API check
            var apiSw = System.Diagnostics.Stopwatch.StartNew();
            try
            {
                var release = Parse(fetch());
                apiSw.Stop();
                var version = (string)release["latestVersion"];
                var digest = release.ContainsKey("archiveDigestInvalid") ? null : ValidSha256(StringValue(release, "archiveSha256"));
                if (HasPolicyDigestConflict(policy, version, digest))
                {
                    attempts.Add(AttemptRecord("github_api", "direct_api", "MANIFEST_SIGNATURE_INVALID", "SOURCE_CONFLICT", 200, (int)apiSw.ElapsedMilliseconds));
                    finalStage = "github_api";
                    finalRoute = "direct_api";
                    finalCategory = "MANIFEST_SIGNATURE_INVALID";
                    finalDetail = "SOURCE_CONFLICT";
                    finalHttpStatus = 200;
                }
                else
                {
                    attempts.Add(AttemptRecord("github_api", "direct_api", "OK", null, 200, (int)apiSw.ElapsedMilliseconds));
                    success["currentVersion"] = ProductVersion;
                    success["latestVersion"] = version;
                    success["releaseUrl"] = release["releaseUrl"];
                    success["lastSuccessAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                    success["source"] = "github-api";
                    if (digest != null) success["archiveSha256"] = digest;
                    else success.Remove("archiveSha256");
                    success.Remove("installerSha256");

                    confirmedLatest = version;
                    confirmedLatestDigest = digest;
                    confirmedLatestSrc = "github-api";
                    finalSource = "github-api";
                    finalHttpStatus = 200;

                    string target = null;
                    string minimumDigest = null;
                    if (new Version(version) > new Version(ProductVersion))
                    {
                        if ((bool)release["requiredUpdate"])
                        {
                            target = version;
                            policy["latestRequired"] = true;
                        }
                        else
                        {
                            policy["latestRequired"] = false;
                            var policySw = System.Diagnostics.Stopwatch.StartNew();
                            try
                            {
                                target = Minimum(version, readTag ?? ReadRelease, out minimumDigest, roundSw, roundBudgetMs, requestTimeoutMs);
                                policySw.Stop();
                                if (target != null && HasPolicyDigestConflict(policy, target, minimumDigest))
                                {
                                    target = null;
                                    minimumDigest = null;
                                    finalCategory = "MANIFEST_SIGNATURE_INVALID";
                                    finalDetail = "SOURCE_CONFLICT";
                                    readOnlyForced = true;
                                }
                                else if (target != null)
                                {
                                    attempts.Add(AttemptRecord("policy_api", "direct_api", "OK", null, 200, (int)policySw.ElapsedMilliseconds));
                                    policy["minimumRequiredVersion"] = target;
                                    policy["minimumRequiredUrl"] = ReleaseRoot + target;
                                    policy["minimumRequiredArchiveSha256"] = minimumDigest;
                                    policy["minimumRequiredInstallerSha256"] = null;
                                    policy["minimumRequiredSource"] = "github-api";
                                }
                                else
                                {
                                    policy["minimumRequiredVersion"] = null;
                                    policy["minimumRequiredUrl"] = null;
                                    policy["minimumRequiredArchiveSha256"] = null;
                                    policy["minimumRequiredInstallerSha256"] = null;
                                    policy["minimumRequiredSource"] = null;
                                }
                            }
                            catch (Exception policyError)
                            {
                                if (!(policyError is WebException || policyError is InvalidDataException ||
                                    policyError is IOException || policyError is NetworkConfigurationException)) throw;
                                policySw.Stop();
                                string pCat, pDet;
                                int? pStatus;
                                DateTimeOffset? pRetry;
                                bool pTransport;
                                ClassifyError(policyError, now, out pCat, out pDet, out pStatus, out pRetry, out pTransport);
                                attempts.Add(AttemptRecord("policy_api", "direct_api", pCat, pDet, pStatus, (int)policySw.ElapsedMilliseconds));
                                finalStage = "policy_api";
                                finalRoute = "direct_api";
                                finalCategory = pCat;
                                finalDetail = pDet;
                                finalHttpStatus = pStatus;
                                serverRetryAt = pRetry;
                                sawTransportError = pTransport;
                                // Latest release was still verified; persist success, record error for policy retry, no auto-install.
                                checkSucceeded = false;
                                target = null;
                                goto FinalizeCheck;
                            }
                        }
                    }
                    else
                    {
                        policy["latestRequired"] = false;
                        policy["minimumRequiredVersion"] = null;
                        policy["minimumRequiredUrl"] = null;
                        policy["minimumRequiredArchiveSha256"] = null;
                        policy["minimumRequiredInstallerSha256"] = null;
                        policy["minimumRequiredSource"] = null;
                    }

                    policy["latestVersion"] = version;
                    policy["latestArchiveSha256"] = digest;
                    policy["updatedAt"] = now.ToString("o", CultureInfo.InvariantCulture);

                    if (target != null && stateWritable && !readOnlyForced)
                    {
                        requiredTarget = target;
                        if (target != version)
                        {
                            confirmedMin = target;
                            confirmedMinDigest = minimumDigest;
                            confirmedMinSrc = "github-api";
                        }
                    }
                    checkSucceeded = true;
                }
            }
            catch (Exception apiError)
            {
                if (!(apiError is WebException || apiError is IOException || apiError is InvalidDataException ||
                    apiError is UnauthorizedAccessException || apiError is ArgumentException || apiError is FormatException ||
                    apiError is InvalidOperationException || apiError is CryptographicException ||
                    apiError is System.Security.SecurityException || apiError is NetworkConfigurationException)) throw;
                apiSw.Stop();
                string apiCat, apiDet;
                int? apiStatus;
                DateTimeOffset? apiRetry;
                bool apiTransport;
                ClassifyError(apiError, now, out apiCat, out apiDet, out apiStatus, out apiRetry, out apiTransport);
                attempts.Add(AttemptRecord("github_api", "direct_api", apiCat, apiDet, apiStatus, (int)apiSw.ElapsedMilliseconds));
                finalStage = "github_api";
                finalRoute = "direct_api";
                finalCategory = apiCat;
                finalDetail = apiDet;
                finalHttpStatus = apiStatus;
                serverRetryAt = apiRetry;
                sawTransportError = apiTransport;

                // Step 2: Signed Manifest fallback (Official Raw dedicated update branch -> Official Releases fixed policy asset)
                VerifiedManifest manifest;
                string manifestSource, manifestFailDetail;
                DateTimeOffset? fbRetry;
                if (TryFetchVerifiedManifestFallback(now, persistedRevision, persistedDigest, options, roundSw, roundBudgetMs, requestTimeoutMs,
                    attempts, out manifest, out manifestSource, out manifestFailDetail, out fbRetry))
                {
                    if (HasPolicyDigestConflict(policy, manifest.LatestVersion, manifest.LatestArchiveSha256) ||
                        HasPolicyDigestConflict(policy, manifest.MinimumVersion, manifest.MinimumArchiveSha256))
                    {
                        finalCategory = "MANIFEST_SIGNATURE_INVALID";
                        finalDetail = "SOURCE_CONFLICT";
                        sawTransportError = false;
                        goto FinalizeCheck;
                    }
                    success["currentVersion"] = ProductVersion;
                    success["latestVersion"] = manifest.LatestVersion;
                    success["releaseUrl"] = manifest.LatestUrl;
                    success["archiveSha256"] = manifest.LatestArchiveSha256;
                    success["installerSha256"] = manifest.LatestInstallerSha256;
                    success["lastSuccessAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                    success["source"] = manifestSource;

                    RememberRevision(policy, manifest);
                    policy["latestVersion"] = manifest.LatestVersion;
                    policy["latestArchiveSha256"] = manifest.LatestArchiveSha256;
                    policy["latestRequired"] = manifest.LatestRequired;
                    policy["updatedAt"] = now.ToString("o", CultureInfo.InvariantCulture);

                    confirmedLatest = manifest.LatestVersion;
                    confirmedLatestDigest = manifest.LatestArchiveSha256;
                    confirmedLatestInst = manifest.LatestInstallerSha256;
                    confirmedLatestSrc = manifestSource;

                    finalStage = manifestSource == "github-raw-manifest" ? "manifest_raw" : "manifest_release";
                    finalRoute = manifestSource == "github-raw-manifest" ? "direct_raw" : "direct_release";
                    finalSource = manifestSource;
                    finalCategory = "OK";
                    finalDetail = null;
                    finalHttpStatus = 200;
                    sawTransportError = false;
                    checkSucceeded = true;

                    // Determine candidate required target from manifest
                    string candidateReq = null;
                    string candZip = null, candInst = null;
                    var installed = new Version(ProductVersion);
                    if (manifest.LatestRequired && new Version(manifest.LatestVersion) > installed)
                    {
                        candidateReq = manifest.LatestVersion;
                        candZip = manifest.LatestArchiveSha256;
                        candInst = manifest.LatestInstallerSha256;
                    }
                    else if (manifest.MinimumVersion != null && new Version(manifest.MinimumVersion) > installed)
                    {
                        candidateReq = manifest.MinimumVersion;
                        candZip = manifest.MinimumArchiveSha256;
                        candInst = manifest.MinimumInstallerSha256;
                    }

                    if (candidateReq != null)
                    {
                        // Signed fallback path MUST directly re-verify target tag's required marker on github.com before auto-install!
                        var reverifySw = System.Diagnostics.Stopwatch.StartNew();
                        bool withdrawn;
                        var remaining = roundBudgetMs - (int)roundSw.ElapsedMilliseconds;
                        var verifiedMarker = VerifyDirectRequiredMarker(candidateReq, Math.Min(requestTimeoutMs, remaining), options, out withdrawn);
                        reverifySw.Stop();
                        if (verifiedMarker)
                        {
                            attempts.Add(AttemptRecord("required_reverify", "direct_github", "OK", null, 200, (int)reverifySw.ElapsedMilliseconds));
                            policy["minimumRequiredVersion"] = candidateReq;
                            policy["minimumRequiredUrl"] = ReleaseRoot + candidateReq;
                            policy["minimumRequiredArchiveSha256"] = candZip;
                            policy["minimumRequiredInstallerSha256"] = candInst;
                            policy["minimumRequiredSource"] = manifestSource;
                            if (stateWritable && !readOnlyForced)
                            {
                                requiredTarget = candidateReq;
                                if (candidateReq != manifest.LatestVersion)
                                {
                                    confirmedMin = candidateReq;
                                    confirmedMinDigest = candZip;
                                    confirmedMinInst = candInst;
                                    confirmedMinSrc = manifestSource;
                                }
                            }
                        }
                        else
                        {
                            var det = withdrawn ? "REQUIRED_WITHDRAWN" : "REQUIRED_REVERIFY_FAILED";
                            attempts.Add(AttemptRecord("required_reverify", "direct_github", "REQUIRED_REVERIFY_FAILED", det, withdrawn ? (int?)404 : null, (int)reverifySw.ElapsedMilliseconds));
                            policy["minimumRequiredVersion"] = null;
                            policy["minimumRequiredUrl"] = null;
                            policy["minimumRequiredArchiveSha256"] = null;
                            policy["minimumRequiredInstallerSha256"] = null;
                            policy["minimumRequiredSource"] = null;
                            requiredTarget = null;
                            readOnlyForced = true;
                            finalStage = "required_reverify";
                            finalRoute = "direct_github";
                            finalCategory = "REQUIRED_REVERIFY_FAILED";
                            finalDetail = det;
                            finalHttpStatus = withdrawn ? (int?)404 : null;
                        }
                    }
                    else
                    {
                        policy["minimumRequiredVersion"] = null;
                        policy["minimumRequiredUrl"] = null;
                        policy["minimumRequiredArchiveSha256"] = null;
                        policy["minimumRequiredInstallerSha256"] = null;
                        policy["minimumRequiredSource"] = null;
                    }
                }
                else
                {
                    if (fbRetry.HasValue && (!serverRetryAt.HasValue || fbRetry.Value > serverRetryAt.Value))
                        serverRetryAt = fbRetry;
                    if (!String.IsNullOrEmpty(manifestFailDetail))
                    {
                        finalCategory = "MANIFEST_SIGNATURE_INVALID";
                        finalDetail = manifestFailDetail;
                        sawTransportError = false;
                    }
                }
            }

            FinalizeCheck:
            roundSw.Stop();
            if (!stateWritable)
            {
                requiredTarget = null;
                readOnlyForced = true;
            }

            int prevFailures = 0;
            TryReadInt(failure, "consecutiveFailures", out prevFailures);
            if (checkSucceeded)
            {
                failure["consecutiveFailures"] = 0;
                failure["errorCode"] = null;
                failure["errorCategory"] = finalCategory == "OK" ? null : finalCategory;
                failure["detailCode"] = finalDetail;
                failure["httpStatus"] = finalHttpStatus;
                failure["retryAfterUntil"] = serverRetryAt.HasValue ? serverRetryAt.Value.ToString("o", CultureInfo.InvariantCulture) : null;
            }
            else
            {
                failure["consecutiveFailures"] = Math.Min(100, prevFailures + 1);
                failure["errorCode"] = sawTransportError ? "UPDATE_OFFLINE" : "UPDATE_CHECK_FAILED";
                failure["errorCategory"] = finalCategory;
                failure["detailCode"] = finalDetail;
                failure["httpStatus"] = finalHttpStatus;
                failure["lastFailureAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                failure["retryAfterUntil"] = serverRetryAt.HasValue ? serverRetryAt.Value.ToString("o", CultureInfo.InvariantCulture) : null;
            }

            var nextCheck = ComputeNextCheckAt(now, failure, now);
            failure["nextCheckAt"] = nextCheck.ToString("o", CultureInfo.InvariantCulture);

            var diagStage = !stateWritable && checkSucceeded ? "local_state" : finalStage;
            var diagCat = !stateWritable && finalCategory == "OK" ? "LOCAL_IO_ERROR" : finalCategory;
            var diagDetail = !stateWritable && finalDetail == null ? "UPDATE_STATE_UNWRITABLE" : finalDetail;
            var rawDiagnosis = new Dictionary<string, object> {
                { "stage", diagStage },
                { "route", finalRoute },
                { "source", finalSource },
                { "category", diagCat },
                { "detailCode", diagDetail },
                { "httpStatus", finalHttpStatus },
                { "durationMs", (int)roundSw.ElapsedMilliseconds },
                { "checkedAt", now.ToString("o", CultureInfo.InvariantCulture) },
                { "nextRetryAt", nextCheck.ToString("o", CultureInfo.InvariantCulture) },
                { "consecutiveFailures", failure["consecutiveFailures"] },
                { "stateWritable", stateWritable },
                { "manifestTrustConfigured", trustConfigured },
                { "attempts", attempts }
            };
            long currentRev;
            if (TryReadLong(policy, "manifestRevision", out currentRev) && currentRev > 0)
                rawDiagnosis["manifestRevision"] = currentRev;
            failure["diagnosis"] = SanitizeUpdateDiagnosis(rawDiagnosis);

            lock (Gate)
            {
                if (stateWritable)
                {
                    var current = LoadPolicy(normalized, now);
                    if (current.ContainsKey("unreadable") || !AcceptsRevision(current, (long)policy["manifestRevision"], StringValue(policy, "manifestDigest")) ||
                        !TrySave(Path.Combine(normalized, PolicyStateName), policy))
                        stateWritable = false;
                    if (stateWritable && success["lastSuccessAt"] != null && !TrySave(Path.Combine(normalized, SuccessStateName), success))
                        stateWritable = false;
                    if (stateWritable && !TrySave(Path.Combine(normalized, FailureStateName), failure))
                        stateWritable = false;
                }
                if (!stateWritable)
                {
                    requiredTarget = null;
                    readOnlyForced = true;
                    var d = failure["diagnosis"] as Dictionary<string, object>;
                    if (d != null)
                    {
                        d["stateWritable"] = false;
                        if (StringValue(d, "category") == "OK")
                        {
                            d["stage"] = "local_state";
                            d["category"] = "LOCAL_IO_ERROR";
                            d["detailCode"] = "UPDATE_STATE_UNWRITABLE";
                        }
                    }
                }

                var mem = GetRuntime(normalized);
                mem.Unsaved = !stateWritable;
                mem.Success = new Dictionary<string, object>(success);
                mem.Failure = new Dictionary<string, object>(failure);
                mem.Policy = new Dictionary<string, object>(policy);
                mem.ConfirmedMinimum = requiredTarget != null && confirmedMin != null ? confirmedMin : null;
                mem.ConfirmedMinimumDigest = mem.ConfirmedMinimum != null ? confirmedMinDigest : null;
                mem.ConfirmedMinimumInstallerDigest = mem.ConfirmedMinimum != null ? confirmedMinInst : null;
                mem.ConfirmedMinimumSource = mem.ConfirmedMinimum != null ? confirmedMinSrc : null;
                mem.ConfirmedLatestVersion = null;
                if (confirmedLatest != null && !readOnlyForced && !BlocksInstallation(failure))
                {
                    mem.ConfirmedLatestVersion = confirmedLatest;
                    mem.ConfirmedLatestDigest = confirmedLatestDigest;
                    mem.ConfirmedLatestInstallerDigest = confirmedLatestInst;
                    mem.ConfirmedLatestSource = confirmedLatestSrc;
                }

                lastGlobalFailureCategory = checkSucceeded ? null : finalCategory;
                lastGlobalTransportFailure = !checkSucceeded && sawTransportError;
                lastGlobalServerRetryUntil = serverRetryAt ?? DateTimeOffset.MinValue;
            }

            return new CheckOutcome {
                State = BuildCombinedState(success, failure, policy, now, stateWritable, readOnlyForced, cachedCheck: false),
                RequiredTarget = requiredTarget
            };
        }
    }
}
