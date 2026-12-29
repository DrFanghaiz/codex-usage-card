# Isolated .NET Framework + script behavioral regressions for signed update manifest,
# fallback chain, separate storage, backoff, read-only unwritable mode, sanitized diagnostics,
# and release/manifest script workflow. Uses only disposable temp dirs and ephemeral test keys.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')

$coreSource = Get-HelperModuleBody CodexNativeQuotaPatch.Core
$version = [regex]::Match($coreSource, '\bconst string ProductVersion = "([^"]+)";').Groups[1].Value
if (-not $version) { throw 'Missing ProductVersion' }

$releaseBody = (Get-IsolatedReleaseBody).
    Replace('ReadRelease(Endpoint)', 'ReadRelease(TestEndpoint)').
    Replace('readTag ?? ReadRelease', 'readTag ?? (url => null)')
$selfUpdateBody = (Get-HelperModuleBody SelfUpdates).
    Replace('CodexUsageCard.SelfUpdateInstaller', ('CodexUsageCard.ManifestSelfUpdateFixture-' + [guid]::NewGuid()))
$valueReader = [regex]::Match((Get-HelperModuleSection JsonHelpers 'Value readers'), '(?ms)^    private static string StringValue\(.+?^    \}').Value
if (-not $valueReader) { throw 'Missing StringValue helper' }

$harnessCode = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

public static class UpdateManifestRegressions
{
    private const string ProductVersion = "__VERSION__";
    private const int IoDeadlineMilliseconds = 1500;
    private static string TestEndpoint;
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer(); } }
    private sealed class NetworkConfigurationException : Exception
    {
        internal readonly string Code;
        internal NetworkConfigurationException(string code = "NETWORK_CONFIG_INVALID") : base(code) { Code = code; }
    }
    private static Map ReadNetworkSettings() { return new Map { { "mode", "system" }, { "source", "default" } }; }
    private static IWebProxy SettingsProxy(Map settings, Map diagnosis) { return null; }
__VALUE_READERS__
    private static void Check(bool ok, string label) { if (!ok) throw new Exception("ASSERT FAILED: " + label); }

    private static readonly byte[] P256SpkiPrefix = new byte[] {
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04
    };

    private sealed class EphemeralKey : IDisposable
    {
        public readonly string KeyId;
        public readonly CngKey Key;
        public readonly ECDsaCng Ecdsa;
        public readonly string PublicKeySpkiBase64;

        public EphemeralKey(string keyId)
        {
            KeyId = keyId;
            Key = CngKey.Create(CngAlgorithm.ECDsaP256);
            Ecdsa = new ECDsaCng(Key) { HashAlgorithm = CngAlgorithm.Sha256 };
            var eccBlob = Key.Export(CngKeyBlobFormat.EccPublicBlob);
            var spki = new byte[P256SpkiPrefix.Length + 64];
            Buffer.BlockCopy(P256SpkiPrefix, 0, spki, 0, P256SpkiPrefix.Length);
            Buffer.BlockCopy(eccBlob, 8, spki, P256SpkiPrefix.Length, 64);
            PublicKeySpkiBase64 = Convert.ToBase64String(spki);
        }

        public Map SignEnvelope(Map manifestPayload, params EphemeralKey[] extraSigners)
        {
            var payloadBytes = Encoding.UTF8.GetBytes(Json.Serialize(manifestPayload));
            var sigs = new List<object>();
            var signers = new List<EphemeralKey> { this };
            if (extraSigners != null) signers.AddRange(extraSigners);
            foreach (var signer in signers)
            {
                var sig = signer.Ecdsa.SignData(payloadBytes);
                sigs.Add(new Map {
                    { "keyId", signer.KeyId },
                    { "algorithm", "ECDSA-P256-SHA256" },
                    { "signatureBase64", Convert.ToBase64String(sig) }
                });
            }
            return new Map {
                { "schema", "codex-usage-card.signed-manifest.v1" },
                { "payloadBase64", Convert.ToBase64String(payloadBytes) },
                { "signatures", sigs.ToArray() }
            };
        }

        public void Dispose() { Ecdsa.Dispose(); Key.Dispose(); }
    }

    private static Map BuildManifest(long revision, DateTimeOffset now, string latestVer, string latestZipSha, string latestInstSha,
        bool latestReq, string minVer = null, string minZipSha = null, string minInstSha = null,
        DateTimeOffset? notBefore = null, DateTimeOffset? expiresAt = null)
    {
        var payload = new Map {
            { "schema", "codex-usage-card.update-manifest.v1" },
            { "schemaVersion", 1 },
            { "revision", revision },
            { "publishedAt", now.ToString("o", CultureInfo.InvariantCulture) },
            { "notBefore", (notBefore ?? now.AddMinutes(-5)).ToString("o", CultureInfo.InvariantCulture) },
            { "expiresAt", (expiresAt ?? now.AddDays(30)).ToString("o", CultureInfo.InvariantCulture) },
            { "latest", new Map {
                { "version", latestVer },
                { "releaseUrl", "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v" + latestVer },
                { "archiveSha256", latestZipSha },
                { "installerSha256", latestInstSha },
                { "required", latestReq }
            } },
            { "minimumRequired", minVer == null ? null : new Map {
                { "version", minVer },
                { "releaseUrl", "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v" + minVer },
                { "archiveSha256", minZipSha },
                { "installerSha256", minInstSha }
            } }
        };
        return payload;
    }

    private static Map Release(string version, string archiveDigest, bool marked = false)
    {
        var assets = new List<object> {
            new Map { { "name", "codex-usage-card.skill.zip" }, { "state", "uploaded" }, { "digest", "sha256:" + archiveDigest.ToLowerInvariant() } }
        };
        if (marked) assets.Add(new Map { { "name", "codex-usage-card.required-update.txt" }, { "state", "uploaded" } });
        return new Map {
            { "tag_name", "v" + version }, { "draft", false }, { "prerelease", false },
            { "html_url", "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v" + version },
            { "assets", assets.ToArray() }
        };
    }

    private static void Run(string root)
    {
        var now = DateTimeOffset.UtcNow;
        var shaA = new string('A', 64);
        var shaB = new string('B', 64);
        var shaC = new string('C', 64);
        var shaD = new string('D', 64);

        Check(!ReleaseUpdates.HasTrustedManifestKeys, "Fixture must not depend on production signing keys");
        Console.WriteLine("PASS 1: Offline fixture uses an isolated trust store");

        // 2. Without production trust keys: API works safely; fallback manifest fails closed with MANIFEST_TRUST_UNCONFIGURED
        using (var key1 = new EphemeralKey("test-key-2026-a"))
        using (var key2 = new EphemeralKey("test-key-2026-b"))
        {
            var manifest1 = BuildManifest(1, now, "99.1.0", shaA, shaB, false);
            var env1 = Json.Serialize(key1.SignEnvelope(manifest1));
            var noTrustRoot = Directory.CreateDirectory(Path.Combine(root, "no-trust")).FullName;
            string reqTarget;
            var noTrustOptions = new ReleaseUpdates.CheckOptions {
                RawManifestFetcher = _ => env1,
                ReleaseManifestFetcher = _ => env1
            };
            var res = ReleaseUpdates.Check(noTrustRoot, now, () => { throw new WebException("rate limited", WebExceptionStatus.ProtocolError); },
                true, out reqTarget, false, null, noTrustOptions);
            Check(reqTarget == null && res["latestVersion"] == null && StringValue(res, "errorCode") != null,
                "Manifest fallback without configured trust root must fail closed");
            var diag = res["diagnosis"] as Map;
            Check(diag != null && StringValue(diag, "category") == "MANIFEST_SIGNATURE_INVALID",
                "Untrusted manifest fallback reports MANIFEST_SIGNATURE_INVALID diagnosis");

            // API still works cleanly without production trust keys
            var apiOk = ReleaseUpdates.Check(noTrustRoot, now.AddSeconds(15), () => Release("99.1.0", shaA), true, out reqTarget, false, null, noTrustOptions);
            Check((string)apiOk["latestVersion"] == "99.1.0" && apiOk["errorCode"] == null,
                "Official GitHub API works safely when manifest trust root is unconfigured");
            Console.WriteLine("PASS 2: Safe API compatibility & fail-closed unconfigured manifest trust");

            // 3. Fallback chain: API fail -> Raw manifest -> Releases manifest, plus key rotation & revocation
            var trustKeys = new[] {
                new ReleaseUpdates.TrustedManifestKey("test-key-2026-a", "ECDSA-P256-SHA256", key1.PublicKeySpkiBase64, now.AddDays(-1), now.AddDays(365), false),
                new ReleaseUpdates.TrustedManifestKey("test-key-2026-b", "ECDSA-P256-SHA256", key2.PublicKeySpkiBase64, now.AddDays(-1), now.AddDays(365), false)
            };
            var fallbackRoot = Directory.CreateDirectory(Path.Combine(root, "fallback-chain")).FullName;
            var rawHits = 0;
            var relHits = 0;
            var envRev1 = Json.Serialize(key1.SignEnvelope(BuildManifest(10, now, "99.2.0", shaA, shaB, false, "99.1.0", shaC, shaD)));
            var markerReverifyHits = 0;
            var fallbackOpts = new ReleaseUpdates.CheckOptions {
                TrustedKeysOverride = trustKeys,
                RawManifestFetcher = _ => { rawHits++; throw new WebException("raw timeout", WebExceptionStatus.Timeout); },
                ReleaseManifestFetcher = _ => { relHits++; return envRev1; },
                DirectMarkerVerifier = (ver, _) => { markerReverifyHits++; return ver == "99.1.0"; }
            };
            var fbState = ReleaseUpdates.Check(fallbackRoot, now, () => { throw new WebException("api 403", WebExceptionStatus.Timeout); },
                true, out reqTarget, false, null, fallbackOpts);
            Check(rawHits == 1 && relHits == 1 && markerReverifyHits == 1, "Fallback tries Raw then Releases asset and directly re-verifies required marker");
            Check((string)fbState["latestVersion"] == "99.2.0" && reqTarget == "99.1.0" && fbState["errorCode"] == null,
                "Signed fallback separates latest optional (99.2.0) and verified minimum required (99.1.0)");
            var siblingConflict = Json.Serialize(key1.SignEnvelope(BuildManifest(10, now, "99.4.0", shaA, shaB, true)));
            var disagreement = ReleaseUpdates.Check(Directory.CreateDirectory(Path.Combine(root, "disagreement")).FullName,
                now, () => { throw new WebException("offline", WebExceptionStatus.Timeout); }, true, out reqTarget,
                options:new ReleaseUpdates.CheckOptions { TrustedKeysOverride=trustKeys, RawManifestFetcher=_=>envRev1,
                  ReleaseManifestFetcher=_=>siblingConflict, DirectMarkerVerifier=(v,ms)=>true });
            Check(reqTarget == null && (bool)disagreement["readOnly"] && StringValue(disagreement["diagnosis"] as Map,"detailCode")=="SOURCE_CONFLICT",
                "Two valid but conflicting payloads for the same revision cannot authorize installation");
            Check(File.Exists(Path.Combine(fallbackRoot, "release-state.json")) &&
                  File.Exists(Path.Combine(fallbackRoot, "update-failure.json")) &&
                  File.Exists(Path.Combine(fallbackRoot, "update-policy.json")),
                "Last success, failure/attempt, and policy are stored separately");

            // 3b. Direct github.com marker re-verification failure (404 / withdrawn / unreachable) downgrades to read-only (no auto-install!)
            var withdrawOpts = new ReleaseUpdates.CheckOptions {
                TrustedKeysOverride = trustKeys,
                RawManifestFetcher = _ => envRev1,
                DirectMarkerVerifier = (ver, _) => false
            };
            var wdState = ReleaseUpdates.Check(fallbackRoot, now.AddSeconds(20), () => { throw new WebException("api down", WebExceptionStatus.Timeout); },
                true, out reqTarget, false, null, withdrawOpts);
            Check(reqTarget == null && (string)wdState["latestVersion"] == "99.2.0",
                "Failed direct github.com marker re-verify blocks auto-install while keeping read-only version info");

            // 3c. Rollback rejection across simulated restart (revision 9 < persisted 10)
            var envRollback = Json.Serialize(key1.SignEnvelope(BuildManifest(9, now.AddMinutes(1), "99.3.0", shaA, shaB, true)));
            var rbOpts = new ReleaseUpdates.CheckOptions {
                TrustedKeysOverride = trustKeys,
                RawManifestFetcher = _ => envRollback
            };
            var rbState = ReleaseUpdates.Check(fallbackRoot, now.AddMinutes(1), () => { throw new WebException("api down", WebExceptionStatus.Timeout); },
                true, out reqTarget, false, null, rbOpts);
            Check(reqTarget == null && (string)rbState["latestVersion"] == "99.2.0" && StringValue(rbState, "errorCode") != null,
                "Lower manifest revision is rejected as rollback and preserves last good success");
            var rbDiag = rbState["diagnosis"] as Map;
            Check(rbDiag != null && StringValue(rbDiag, "detailCode") == "MANIFEST_ROLLBACK", "Rollback records MANIFEST_ROLLBACK detailCode");

            // 3d. Expired manifest rejected
            var envExpired = Json.Serialize(key1.SignEnvelope(BuildManifest(11, now.AddMinutes(2), "99.3.0", shaA, shaB, true,
                notBefore: now.AddDays(-40), expiresAt: now.AddMinutes(-1))));
            var expState = ReleaseUpdates.Check(fallbackRoot, now.AddMinutes(2), () => { throw new WebException("api down", WebExceptionStatus.Timeout); },
                true, out reqTarget, false, null, new ReleaseUpdates.CheckOptions { TrustedKeysOverride = trustKeys, RawManifestFetcher = _ => envExpired });
            Check(reqTarget == null && StringValue(expState, "errorCode") != null &&
                StringValue(expState["diagnosis"] as Map, "detailCode") == "MANIFEST_EXPIRED",
                "Expired manifest is rejected");

            // 3e. Key rotation (signed by key2) succeeds; key revocation (key1 revoked) rejects key1-only manifest
            var envKey2 = Json.Serialize(key2.SignEnvelope(BuildManifest(12, now.AddMinutes(3), "99.4.0", shaA, shaB, false)));
            var rotatedKeys = new[] {
                new ReleaseUpdates.TrustedManifestKey("test-key-2026-a", "ECDSA-P256-SHA256", key1.PublicKeySpkiBase64, now.AddDays(-1), now.AddDays(365), true),
                new ReleaseUpdates.TrustedManifestKey("test-key-2026-b", "ECDSA-P256-SHA256", key2.PublicKeySpkiBase64, now.AddDays(-1), now.AddDays(365), false)
            };
            var rotOk = ReleaseUpdates.Check(fallbackRoot, now.AddMinutes(3), () => { throw new WebException("api down", WebExceptionStatus.Timeout); },
                true, out reqTarget, false, null, new ReleaseUpdates.CheckOptions { TrustedKeysOverride = rotatedKeys, RawManifestFetcher = _ => envKey2 });
            Check((string)rotOk["latestVersion"] == "99.4.0" && rotOk["errorCode"] == null, "Rotated key2 verifies manifest revision 12");

            var envRevoked = Json.Serialize(key1.SignEnvelope(BuildManifest(13, now.AddMinutes(4), "99.5.0", shaA, shaB, true)));
            var revFail = ReleaseUpdates.Check(fallbackRoot, now.AddMinutes(4), () => { throw new WebException("api down", WebExceptionStatus.Timeout); },
                true, out reqTarget, false, null, new ReleaseUpdates.CheckOptions { TrustedKeysOverride = rotatedKeys, RawManifestFetcher = _ => envRevoked });
            Check(reqTarget == null && (string)revFail["latestVersion"] == "99.4.0" &&
                StringValue(revFail["diagnosis"] as Map, "detailCode") == "MANIFEST_KEY_REVOKED",
                "Revoked key1 manifest is rejected");
            Console.WriteLine("PASS 3: Fallback chain, direct re-verification, rollback, expiry, rotation and revocation");

            // 4. Failure backoff ladder: 2m -> 5m -> 15m -> 30m -> 30m, plus server Retry-After respect
            var backoffRoot = Directory.CreateDirectory(Path.Combine(root, "backoff")).FullName;
            var expectedMins = new[] { 2, 5, 15, 30, 30 };
            var t = now;
            for (int i = 0; i < expectedMins.Length; i++)
            {
                var st = ReleaseUpdates.Check(backoffRoot, t, () => { throw new WebException("dns", WebExceptionStatus.NameResolutionFailure); }, false, out reqTarget);
                var next = DateTimeOffset.ParseExact((string)st["nextCheckAt"], "o", CultureInfo.InvariantCulture);
                Check(next == t.AddMinutes(expectedMins[i]), "Backoff step " + (i + 1) + " expected " + expectedMins[i] + "m, got " + (next - t).TotalMinutes + "m");
                Check(StringValue(st["diagnosis"] as Map, "category") == "DNS_FAILED", "DNS failure categorized as DNS_FAILED");
                t = next;
            }
            // Success resets failure counter -> 1h interval
            var okBackoff = ReleaseUpdates.Check(backoffRoot, t, () => Release("99.1.0", shaA), false, out reqTarget);
            Check(DateTimeOffset.ParseExact((string)okBackoff["nextCheckAt"], "o", CultureInfo.InvariantCulture) == t.AddHours(1),
                "Success resets backoff to 1 hour");
            Console.WriteLine("PASS 4: 2/5/15/30 minute failure backoff and reset");

            // 5. Unwritable local state: read-only version query allowed (with in-memory cooldown), auto & manual install forbidden
            var roRoot = Path.Combine(root, "missing-unwritable-dir", "native-patch");
            int roCalls = 0;
            var roState = ReleaseUpdates.Check(roRoot, now, () => { roCalls++; return Release("99.6.0", shaA, marked: true); }, true, out reqTarget);
            Check(roCalls == 1 && (string)roState["latestVersion"] == "99.6.0" && reqTarget == null,
                "Unwritable local state allows read-only version query and forbids auto-install");
            Check(Object.Equals(roState["stateWritable"], false) && Object.Equals(roState["readOnly"], true),
                "Unwritable state explicitly reports stateWritable=false and readOnly=true");
            // In-memory debounce prevents spinning on unwritable state
            var roCached = ReleaseUpdates.Check(roRoot, now.AddSeconds(3), () => { roCalls++; return Release("99.6.0", shaA, marked: true); }, true, out reqTarget);
            Check(roCalls == 1 && Object.Equals(roCached["cachedCheck"], true), "Unwritable state still respects short debounce");
            var blockedRoot = Directory.CreateDirectory(Path.Combine(root, "one-blocked-file")).FullName;
            Directory.CreateDirectory(Path.Combine(blockedRoot, "release-state.json"));
            ReleaseUpdates.Check(blockedRoot, now, () => Release("99.6.0", shaA, marked:true), true, out reqTarget);
            var blockedCache = ReleaseUpdates.Check(blockedRoot, now.AddSeconds(2), () => { throw new Exception("Unexpected second request"); }, true, out reqTarget);
            Check((string)blockedCache["latestVersion"] == "99.6.0" && (bool)blockedCache["readOnly"] &&
                !(bool)blockedCache["stateWritable"] && !ReleaseUpdates.IsStateWritable(blockedRoot) && reqTarget == null,
                "One blocked file preserves read-only state and latest version during debounce");
            var blockedReport = ReleaseUpdates.ReadDiagnosisSnapshot(blockedRoot);
            Check(StringValue(blockedReport,"Category") == "LOCAL_IO_ERROR" && Object.Equals(blockedReport["StateWritable"],false),
                "Doctor uses latest in-memory diagnosis when only part of the state could be saved");
            var broken = Directory.CreateDirectory(Path.Combine(root, "broken-policy")).FullName;
            string brokenPolicy = Path.Combine(broken, "update-policy.json");
            File.WriteAllText(brokenPolicy, "{");
            var brokenResult = ReleaseUpdates.Check(broken, now, () => Release("99.6.0", shaA, marked:true), true, out reqTarget);
            Check(reqTarget == null && (bool)brokenResult["readOnly"] && File.ReadAllText(brokenPolicy) == "{",
                "Unreadable policy cannot silently reset the revision floor");
            Console.WriteLine("PASS 5: Read-only query on unwritable state with install blocked");

            // 6. Multi-window / manual+scheduled concurrent coalescing (single-flight)
            var sfRoot = Directory.CreateDirectory(Path.Combine(root, "single-flight")).FullName;
            int sfCalls = 0;
            var entered = new ManualResetEventSlim(false);
            var releaseGate = new ManualResetEventSlim(false);
            Func<Map> slowFetch = () => {
                Interlocked.Increment(ref sfCalls);
                entered.Set();
                releaseGate.Wait(5000);
                return Release("99.7.0", shaA);
            };
            var tA = Task.Run(() => ReleaseUpdates.Check(sfRoot, now, slowFetch, true));
            Check(entered.Wait(3000), "First caller entered single-flight fetch");
            var tB = Task.Run(() => ReleaseUpdates.Check(sfRoot, now.AddSeconds(1), slowFetch, true));
            var tC = Task.Run(() => ReleaseUpdates.Check(sfRoot, now.AddSeconds(1), slowFetch, false));
            Thread.Sleep(80);
            releaseGate.Set();
            Task.WaitAll(tA, tB, tC);
            Check(sfCalls == 1 && (string)tA.Result["latestVersion"] == "99.7.0" &&
                  (string)tB.Result["latestVersion"] == "99.7.0" && (string)tC.Result["latestVersion"] == "99.7.0",
                "Concurrent manual/scheduled callers coalesce into one single fetch (" + sfCalls + ")");
            Console.WriteLine("PASS 6: Concurrent multi-window single-flight coalescing");

            // 7. Server rate-limit (429 Retry-After & 403 X-RateLimit-Reset) + network recovery gating + TLS/PROXY classification
            var rateRoot = Directory.CreateDirectory(Path.Combine(root, "rate-limit")).FullName;
            var rlListener = new TcpListener(IPAddress.Loopback, 0); rlListener.Start();
            var rlPort = ((IPEndPoint)rlListener.LocalEndpoint).Port;
            var rlTask = Task.Run(() => {
                for (int i = 0; i < 2; i++) using (var c = rlListener.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); while (!String.IsNullOrEmpty(r.ReadLine())) { }
                    var resp = i == 0
                        ? "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 900\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        : "HTTP/1.1 403 Forbidden\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: " + now.AddMinutes(25).ToUnixTimeSeconds() + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    var b = Encoding.ASCII.GetBytes(resp); s.Write(b, 0, b.Length);
                }
            });
            try
            {
                TestEndpoint = "http://127.0.0.1:" + rlPort + "/releases/latest";
                var rl1 = ReleaseUpdates.Check(rateRoot, now, ReleaseUpdates.Fetch, true, out reqTarget);
                var rl1Next = DateTimeOffset.ParseExact((string)rl1["nextCheckAt"], "o", CultureInfo.InvariantCulture);
                var rl1Diag = rl1["diagnosis"] as Map;
                Check(rl1Next >= now.AddSeconds(900) && StringValue(rl1Diag, "category") == "RATE_LIMITED" && Object.Equals(rl1Diag["httpStatus"], 429),
                    "429 Retry-After respected and categorized as RATE_LIMITED");
                // Network recovery MUST NOT bypass active server rate-limit cooldown
                Check(!ReleaseUpdates.ShouldTriggerNetworkRecovery(now.AddMinutes(1)), "Network recovery must not fire during server rate-limit");
                int recCalls = 0;
                ReleaseUpdates.Check(rateRoot, now.AddMinutes(1), () => { recCalls++; return Release("99.8.0", shaA); }, false, out reqTarget, networkRecovered: true);
                Check(recCalls == 0, "Network recovery check must not bypass active Retry-After window");
                ReleaseUpdates.Check(rateRoot, now.AddMinutes(2), () => { recCalls++; return Release("99.8.0", shaA); }, true, out reqTarget);
                Check(recCalls == 0, "Manual checks must also respect the server cooldown");

                var rateRoot2 = Directory.CreateDirectory(Path.Combine(root, "rate-limit-403")).FullName;
                var rl2 = ReleaseUpdates.Check(rateRoot2, now, ReleaseUpdates.Fetch, true, out reqTarget);
                var rl2Next = DateTimeOffset.ParseExact((string)rl2["nextCheckAt"], "o", CultureInfo.InvariantCulture);
                var rl2Diag = rl2["diagnosis"] as Map;
                Check(rl2Next >= now.AddMinutes(24) && StringValue(rl2Diag, "category") == "RATE_LIMITED" && Object.Equals(rl2Diag["httpStatus"], 403),
                    "403 X-RateLimit-Reset respected and categorized as RATE_LIMITED");
                rlTask.Wait(3000);
            }
            finally { rlListener.Stop(); }

            // Network recovery triggers ONCE after a transport failure (TLS / DNS / Timeout)
            var recRoot = Directory.CreateDirectory(Path.Combine(root, "net-recovery")).FullName;
            var tlsFail = ReleaseUpdates.Check(recRoot, now, () => { throw new WebException("tls", WebExceptionStatus.SecureChannelFailure); }, false, out reqTarget);
            Check(StringValue(tlsFail["diagnosis"] as Map, "category") == "TLS_FAILED", "TLS error categorized as TLS_FAILED");
            Check(ReleaseUpdates.ShouldTriggerNetworkRecovery(now.AddSeconds(15)), "Transport failure arms network recovery");
            int netRecCalls = 0;
            var netRecOk = ReleaseUpdates.Check(recRoot, now.AddSeconds(15), () => { netRecCalls++; return Release("99.8.0", shaA); }, false, out reqTarget, networkRecovered: true);
            Check(netRecCalls == 1 && (string)netRecOk["latestVersion"] == "99.8.0" && !ReleaseUpdates.ShouldTriggerNetworkRecovery(now.AddSeconds(30)),
                "Network recovery triggers one expedited check and disarms after success");
            Console.WriteLine("PASS 7: Server rate-limit headers, TLS categorization and single-shot network recovery");

            // 8. Real loopback HTTP fallback (Raw -> Releases), direct github.com marker re-verification, unified round budget,
            //    cross-process restart anti-rollback, and SelfUpdates installerSha256 + unwritable + conflict gating
            var loopRoot = Directory.CreateDirectory(Path.Combine(root, "loopback-e2e", "native-patch")).FullName;
            var zipBytes = Encoding.UTF8.GetBytes("synthetic-zip-payload-for-manifest-e2e");
            string zipSha;
            using (var sha = SHA256.Create()) zipSha = BitConverter.ToString(sha.ComputeHash(zipBytes)).Replace("-", "");
            var goodScript = "param([string]$ArchivePath,[string]$InstallRoot,[switch]$SkipTaskRegistration)\r\n$releaseTag = 'v99.9.0'\r\n$expectedSha256 = '" + zipSha + "'\r\n";
            var tamperedScript = goodScript + "# tampered comment\r\n";
            string goodScriptSha;
            using (var sha = SHA256.Create()) goodScriptSha = BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(goodScript))).Replace("-", "");

            var envLoop = Json.Serialize(key1.SignEnvelope(BuildManifest(20, now, "99.9.0", zipSha, goodScriptSha, true)));
            var e2eSrv = new TcpListener(IPAddress.Loopback, 0); e2eSrv.Start();
            var e2ePort = ((IPEndPoint)e2eSrv.LocalEndpoint).Port;
            var e2eOrigin = new Uri("http://127.0.0.1:" + e2ePort + "/");
            var serveTamperedInstaller = false;
            var serveMarker404 = false;
            var e2eStop = false;
            var e2ePaths = new List<string>();
            var e2eTask = Task.Run(() => {
                while (!e2eStop)
                {
                    TcpClient c;
                    try { c = e2eSrv.AcceptTcpClient(); } catch { break; }
                    using (c) using (var s = c.GetStream()) using (var r = new StreamReader(s, Encoding.ASCII))
                    {
                        var reqLine = r.ReadLine();
                        if (reqLine == null) continue;
                        while (!String.IsNullOrEmpty(r.ReadLine())) { }
                        var p = reqLine.Split(' ')[1];
                        lock (e2ePaths) e2ePaths.Add(p);
                        byte[] body;
                        string status = "200 OK";
                        if (p == "/raw/update-manifest.json") { status = "503 Service Unavailable"; body = new byte[0]; }
                        else if (p == "/release/codex-usage-card.update-manifest.json") { body = Encoding.UTF8.GetBytes(envLoop); }
                        else if (p == "/marker/v99.9.0")
                        {
                            if (serveMarker404) { status = "404 Not Found"; body = new byte[0]; }
                            else { body = Encoding.ASCII.GetBytes("v99.9.0\n"); }
                        }
                        else if (p.EndsWith("/install.ps1", StringComparison.Ordinal) || p.Contains("/contents/install.ps1"))
                        {
                            body = Encoding.UTF8.GetBytes(serveTamperedInstaller ? tamperedScript : goodScript);
                        }
                        else if (p.EndsWith("/codex-usage-card.skill.zip", StringComparison.Ordinal))
                        {
                            body = zipBytes;
                        }
                        else { status = "404 Not Found"; body = new byte[0]; }
                        var head = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\nContent-Length: " + body.Length + "\r\nConnection: close\r\n\r\n");
                        s.Write(head, 0, head.Length);
                        if (body.Length > 0) s.Write(body, 0, body.Length);
                    }
                }
            });
            try
            {
                var loopOpts = new ReleaseUpdates.CheckOptions {
                    TrustedKeysOverride = trustKeys,
                    RawManifestUriOverride = new Uri(e2eOrigin, "/raw/update-manifest.json"),
                    ReleaseManifestUriOverride = new Uri(e2eOrigin, "/release/codex-usage-card.update-manifest.json"),
                    DirectMarkerUriOverride = v => new Uri(e2eOrigin, "/marker/v" + v)
                };
                // Real loopback: API fail -> Raw 503 -> Releases manifest 200 -> Direct marker 200 -> requiredTarget = 99.9.0
                var loopRes = ReleaseUpdates.Check(loopRoot, now, () => { throw new WebException("api down", WebExceptionStatus.ConnectFailure); },
                    true, out reqTarget, false, null, loopOpts);
                Check(reqTarget == "99.9.0" && (string)loopRes["latestVersion"] == "99.9.0" && StringValue(loopRes, "source") == "github-release-manifest",
                    "Real loopback fallback chain verified manifest and direct marker");

                // Cross-process restart simulation: clear runtime cache, verify persisted revision 20 blocks revision 19!
                ReleaseUpdates.ResetRuntimeCache();
                var envOldRev = Json.Serialize(key1.SignEnvelope(BuildManifest(19, now.AddMinutes(1), "99.9.1", zipSha, goodScriptSha, true)));
                var afterRestart = ReleaseUpdates.Check(loopRoot, now.AddMinutes(1), () => { throw new WebException("api down", WebExceptionStatus.ConnectFailure); },
                    true, out reqTarget, false, null, new ReleaseUpdates.CheckOptions { TrustedKeysOverride = trustKeys, RawManifestFetcher = _ => envOldRev });
                Check(reqTarget == null && StringValue(afterRestart["diagnosis"] as Map, "detailCode") == "MANIFEST_ROLLBACK",
                    "Persisted manifestRevision survives process restart and blocks rollback");

                // Cross-source digest conflict: API returns 99.9.0 with a different archiveSha256 than persisted manifest -> rejected!
                var conflictRes = ReleaseUpdates.Check(loopRoot, now.AddMinutes(2), () => Release("99.9.0", shaA, marked: true), true, out reqTarget);
                Check(reqTarget == null && StringValue(conflictRes["diagnosis"] as Map, "detailCode") == "SOURCE_CONFLICT",
                    "Cross-source digest conflict between API and manifest blocks install");

                Check((bool)conflictRes["readOnly"] && !ReleaseUpdates.IsConfirmed(loopRoot,"99.9.0"),
                    "Conflicting metadata invalidates the previous cached authorization");
                var recovered = ReleaseUpdates.Check(loopRoot, now.AddMinutes(2).AddSeconds(15),
                    () => Release("99.9.0", zipSha, marked:true), true, out reqTarget);
                Check(!(bool)recovered["readOnly"], "A fresh consistent check resolves the conflict");

                // SelfUpdates.Run with signed manifest fallback: tampered install.ps1 rejected by installerSha256!
                serveTamperedInstaller = true;
                var tamReplies = new List<Map>();
                SelfUpdates.Run(loopRoot, "99.9.0", tamReplies.Add, () => { throw new WebException("api down", WebExceptionStatus.ConnectFailure); },
                    () => null, (a, b, c, d) => { throw new Exception("Tampered installer must not run"); }, e2eOrigin, retry: true, checkOptions: loopOpts);
                Check(StringValue(tamReplies.Last(), "errorCode") == "SELF_UPDATE_INVALID_INSTALLER",
                    "Signed manifest installerSha256 rejects tampered install.ps1 even when expectedSha256 pin matches");

                // SelfUpdates.Run with good install.ps1 succeeds!
                serveTamperedInstaller = false;
                var okReplies = new List<Map>();
                int handoffs = 0;
                SelfUpdates.Run(loopRoot, "99.9.0", okReplies.Add, () => { throw new WebException("api down", WebExceptionStatus.ConnectFailure); },
                    () => null, (a, b, c, publish) => { handoffs++; publish(new Map { { "status", "succeeded" }, { "targetVersion", "99.9.0" }, { "completedAt", DateTimeOffset.UtcNow.ToString("o") } }); },
                    e2eOrigin, retry: true, checkOptions: loopOpts);
                Check(handoffs == 1 && StringValue(okReplies.Last(), "status") == "succeeded",
                    "Signed manifest fallback manual update verifies installerSha256 + expectedSha256 + zipSha256 and succeeds");

                // SelfUpdates.Run refuses unwritable runtime directory with SELF_UPDATE_STATE_UNWRITABLE
                var missingRuntime = Path.Combine(root, "nonexistent-install", "native-patch");
                var roReplies = new List<Map>();
                SelfUpdates.Run(missingRuntime, "99.9.0", roReplies.Add, () => { throw new Exception("Must not fetch"); },
                    () => null, (a, b, c, d) => { throw new Exception("Must not install"); }, e2eOrigin);
                Check(StringValue(roReplies.Last(), "errorCode") == "SELF_UPDATE_STATE_UNWRITABLE",
                    "SelfUpdates refuses installation when local state directory is unwritable");

                // Direct marker 404 (withdrawn!) on loopback blocks auto-install
                serveMarker404 = true;
                var wdLoop = ReleaseUpdates.Check(loopRoot, now.AddMinutes(3), () => { throw new WebException("api down", WebExceptionStatus.ConnectFailure); },
                    true, out reqTarget, false, null, loopOpts);
                Check(reqTarget == null && StringValue(wdLoop["diagnosis"] as Map, "detailCode") == "REQUIRED_WITHDRAWN",
                    "Withdrawn direct github.com marker (404) blocks auto-install and reports REQUIRED_WITHDRAWN");
                var wdCached = ReleaseUpdates.Check(loopRoot, now.AddMinutes(3).AddSeconds(1), () => Release("99.9.0", shaA), true, out reqTarget);
                Check((bool)wdCached["readOnly"] && !ReleaseUpdates.IsConfirmed(loopRoot,"99.9.0"),
                    "A cached signed result cannot authorize a withdrawn release");

                // Unified round budget caps stalled Raw + Release fallback
                var budgetSw = Stopwatch.StartNew();
                var budgetRoot = Directory.CreateDirectory(Path.Combine(root, "budget")).FullName;
                var budgetOpts = new ReleaseUpdates.CheckOptions {
                    TrustedKeysOverride = trustKeys,
                    RoundBudgetMs = 400,
                    RequestTimeoutMs = 300,
                    RawManifestFetcher = ms => { Thread.Sleep(Math.Min(ms + 50, 450)); throw new WebException("slow raw", WebExceptionStatus.Timeout); },
                    ReleaseManifestFetcher = ms => { throw new Exception("Release fallback should not run after round budget exhausted"); }
                };
                ReleaseUpdates.Check(budgetRoot, now, () => { throw new WebException("api fail", WebExceptionStatus.Timeout); }, true, out reqTarget, false, null, budgetOpts);
                budgetSw.Stop();
                Check(budgetSw.ElapsedMilliseconds < 1200, "Unified metadata round budget caps total fallback latency (" + budgetSw.ElapsedMilliseconds + "ms)");
            }
            finally
            {
                e2eStop = true;
                try { e2eSrv.Stop(); } catch { }
                try { e2eTask.Wait(1000); } catch { }
            }
            Console.WriteLine("PASS 8: Loopback fallback, direct marker 200/404, restart anti-rollback, installerSha256, unwritable guard & round budget");
        }
    }

    public static int Main(string[] args)
    {
        try { Run(args[0]); return 0; }
        catch (Exception e)
        {
            Console.Error.WriteLine(e.ToString());
            return 1;
        }
    }
__METHODS__
}
'@

$harnessCode = $harnessCode.
    Replace('__VERSION__', $version).
    Replace('__VALUE_READERS__', $valueReader).
    Replace('__METHODS__', $releaseBody + "`r`n" + $selfUpdateBody)

$csc = Resolve-RoslynCsc
$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$root = Join-Path $tempBase ('codex-manifest-reg-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root) | Out-Null
try {
    $csPath = Join-Path $root 'harness.cs'
    $exePath = Join-Path $root 'harness.exe'
    [IO.File]::WriteAllText($csPath, $harnessCode, [Text.UTF8Encoding]::new($false))
    & $csc /nologo /target:exe "/out:$exePath" /reference:System.dll /reference:System.Core.dll /reference:System.Web.Extensions.dll /reference:System.Security.dll $csPath
    if ($LASTEXITCODE -ne 0) { throw 'Manifest regression harness failed to compile (expected before implementation).' }
    & $exePath $root
    if ($LASTEXITCODE -ne 0) { throw 'Manifest regression harness failed.' }

    # 9. End-to-end tests of scripts/update_manifest.ps1 and scripts/require_update.ps1 (Generate, Sign, Rotate/AppendSignature, Verify, Publish+Readback, Withdraw, WhatIf)
    $manifestScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/update_manifest.ps1'
    $requireScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/require_update.ps1'
    $scriptStage = Join-Path $root 'script-e2e'
    [IO.Directory]::CreateDirectory($scriptStage) | Out-Null

    # Generate two ephemeral P-256 keys (never in repo)
    Add-Type -AssemblyName System.Core
    function New-TempP256Key([string]$dir, [string]$name) {
        $p = New-Object Security.Cryptography.CngKeyCreationParameters
        $p.ExportPolicy = [Security.Cryptography.CngExportPolicies]::AllowPlaintextExport
        $k = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::ECDsaP256, [Management.Automation.Language.NullString]::Value, $p)
        try {
            $pkcs8 = $k.Export([Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob)
            $eccPub = $k.Export([Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob)
            $prefix = [byte[]]@(0x30,0x59,0x30,0x13,0x06,0x07,0x2A,0x86,0x48,0xCE,0x3D,0x02,0x01,0x06,0x08,0x2A,0x86,0x48,0xCE,0x3D,0x03,0x01,0x07,0x03,0x42,0x00,0x04)
            $spki = [byte[]]::new($prefix.Length + 64)
            [Buffer]::BlockCopy($prefix, 0, $spki, 0, $prefix.Length)
            [Buffer]::BlockCopy($eccPub, 8, $spki, $prefix.Length, 64)
            $privPath = Join-Path $dir "$name.pem"
            [IO.File]::WriteAllText($privPath, "-----BEGIN PRIVATE KEY-----`n$([Convert]::ToBase64String($pkcs8))`n-----END PRIVATE KEY-----`n", [Text.UTF8Encoding]::new($false))
            return @{ PrivatePath = $privPath; SpkiBase64 = [Convert]::ToBase64String($spki) }
        } finally { $k.Dispose() }
    }
    $k1 = New-TempP256Key $scriptStage 'ephemeral-1'
    $k2 = New-TempP256Key $scriptStage 'ephemeral-2'

    $zip1 = Join-Path $scriptStage 'v9.9.9.zip'
    [IO.File]::WriteAllBytes($zip1, [Text.Encoding]::UTF8.GetBytes('synthetic-zip-v999'))
    $zip1Sha = (Get-FileHash -LiteralPath $zip1 -Algorithm SHA256).Hash.ToUpperInvariant()
    $inst1 = Join-Path $scriptStage 'install-v999.ps1'
    [IO.File]::WriteAllText($inst1, "`$releaseTag = 'v9.9.9'`r`n`$expectedSha256 = '$zip1Sha'`r`n", [Text.UTF8Encoding]::new($false))

    $unsigned1 = Join-Path $scriptStage 'unsigned-1.json'
    $gen1 = & $manifestScript -Action Generate -LatestVersion 'v9.9.9' -LatestArchivePath $zip1 -LatestInstallerPath $inst1 -LatestArchiveSha256 $zip1Sha -LatestRequired -OutputPath $unsigned1
    if ($gen1.Revision -ne 1 -or $gen1.LatestVersion -cne '9.9.9') { throw 'Manifest Generate rev 1 failed' }

    $signed1 = Join-Path $scriptStage 'signed-1.json'
    $sig1 = & $manifestScript -Action Sign -ManifestPath $unsigned1 -PrivateKeyPath $k1.PrivatePath -KeyId 'ephemeral-1' -OutputPath $signed1
    if ($sig1.SignatureCount -ne 1) { throw 'Manifest Sign failed' }
    & pwsh.exe -NoProfile -ExecutionPolicy Bypass -File $manifestScript -Action Verify -SignedManifestPath $signed1 -PublicKeySpkiBase64 $k1.SpkiBase64 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'PowerShell 7 must accept a fresh UTC manifest signed by Windows PowerShell' }

    # Dual-sign rotation with k2
    $sigDual = & $manifestScript -Action Sign -ManifestPath $signed1 -PrivateKeyPath $k2.PrivatePath -KeyId 'ephemeral-2' -AppendSignature -OutputPath $signed1
    if ($sigDual.SignatureCount -ne 2) { throw 'Manifest AppendSignature dual-sign failed' }
    $missingKeyRejected = $false
    try { & $manifestScript -Action Verify -SignedManifestPath $signed1 | Out-Null } catch { $missingKeyRejected = $true }
    if (-not $missingKeyRejected) { throw 'Manifest Verify must require a trusted public key' }

    # Verify with k1, verify with k2 when k1 is revoked!
    $ver1 = & $manifestScript -Action Verify -SignedManifestPath $signed1 -PublicKeySpkiBase64 @($k1.SpkiBase64, $k2.SpkiBase64) -RevokedKeyIds @('ephemeral-1')
    if ($ver1.VerifiedKeyId -cne 'ephemeral-2' -or $ver1.Revision -ne 1) { throw 'Manifest Verify rotation/revocation failed' }

    # Generate revision 2 (withdrawn required) using PreviousManifestPath; lower revision must be rejected
    $unsigned2 = Join-Path $scriptStage 'unsigned-2.json'
    $threwLowRev = $false
    try { & $manifestScript -Action Generate -LatestVersion 'v9.9.9' -LatestArchivePath $zip1 -LatestInstallerPath $inst1 -PreviousManifestPath $signed1 -Revision 1 -OutputPath $unsigned2 | Out-Null } catch { $threwLowRev = $true }
    if (-not $threwLowRev) { throw 'Generate must reject non-monotonic revision' }
    $gen2 = & $manifestScript -Action Generate -LatestVersion 'v9.9.9' -LatestArchivePath $zip1 -LatestInstallerPath $inst1 -PreviousManifestPath $signed1 -OutputPath $unsigned2
    if ($gen2.Revision -ne 2) { throw 'Generate must auto-increment revision to 2' }
    $signed2 = Join-Path $scriptStage 'signed-2.json'
    & $manifestScript -Action Sign -ManifestPath $unsigned2 -PrivateKeyPath $k2.PrivatePath -KeyId 'ephemeral-2' -OutputPath $signed2 | Out-Null

    # Mock gh CLI to verify Publish (dual-route write + readback + WhatIf) and Withdraw (tag marker + policy pointer + manifest + WhatIf)
    $mockBin = Join-Path $scriptStage 'mock-gh'
    $mockState = Join-Path $scriptStage 'mock-state'
    [IO.Directory]::CreateDirectory($mockBin) | Out-Null
    [IO.Directory]::CreateDirectory($mockState) | Out-Null
    $ghPs1 = Join-Path $mockBin 'gh.ps1'
    $ghCmd = Join-Path $mockBin 'gh.cmd'
    @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest)
$stateDir = $env:MOCK_MANIFEST_STATE
$zipSrc = $env:MOCK_MANIFEST_ZIP
$zipSha = $env:MOCK_MANIFEST_ZIP_SHA
$instSrc = $env:MOCK_MANIFEST_INST
$cmd = $Rest -join ' '
Add-Content -LiteralPath (Join-Path $stateDir 'log.txt') -Value $cmd
if ($cmd -like 'api --method PUT repos/*/contents/update-manifest.json*') {
  $inIdx = [Array]::IndexOf($Rest, '--input')
  $body = [IO.File]::ReadAllText($Rest[$inIdx + 1]) | ConvertFrom-Json
  [IO.File]::WriteAllBytes((Join-Path $stateDir 'raw-branch.json'), [Convert]::FromBase64String($body.content))
  Write-Output '{"content":{"sha":"abc123"}}'
  exit 0
}
if ($cmd -like 'api repos/*/contents/update-manifest.json?ref=update-manifest*' -and $cmd -like '*raw+json*') {
  if ([IO.File]::Exists((Join-Path $stateDir 'raw-branch.json'))) {
    Write-Output ([IO.File]::ReadAllText((Join-Path $stateDir 'raw-branch.json')))
    exit 0
  }
  exit 1
}
if ($cmd -like 'api repos/*/contents/update-manifest.json?ref=update-manifest*') {
  if ([IO.File]::Exists((Join-Path $stateDir 'raw-branch.json'))) {
    @{sha='abc123';content=[Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $stateDir 'raw-branch.json')))} | ConvertTo-Json -Compress
    exit 0
  }
  exit 1
}
if ($cmd -like 'api repos/*/git/ref/heads/update-manifest*') {
  Write-Output '{"object":{"sha":"deadbeef"}}'
  exit 0
}
if ($cmd -like 'release list*') { Write-Output 'v9.9.9'; Write-Output 'required-policy'; exit 0 }
if ($cmd -like 'release upload required-policy*') {
  $fileArg = $Rest[3]
  $srcPath = $fileArg.Split('#')[0]
  if ($srcPath -like '*update-manifest.json') { [IO.File]::Copy($srcPath, (Join-Path $stateDir 'policy-asset.json'), $true) }
  exit 0
}
if ($cmd -like 'release download required-policy*') {
  $dirIdx = [Array]::IndexOf($Rest, '--dir')
  [IO.File]::Copy((Join-Path $stateDir 'policy-asset.json'), (Join-Path $Rest[$dirIdx+1] 'codex-usage-card.update-manifest.json'), $true)
  exit 0
}
if ($cmd -like 'release download v9.9.9*') {
  $dirIdx = [Array]::IndexOf($Rest, '--dir')
  [IO.File]::Copy($zipSrc, (Join-Path $Rest[$dirIdx+1] 'codex-usage-card.skill.zip'), $true)
  exit 0
}
if ($cmd -like 'api repos/*/releases/latest*' -or $cmd -like 'api repos/*/releases/tags/v9.9.9*') {
  [pscustomobject]@{
    tag_name = 'v9.9.9'; draft = $false; prerelease = $false
    html_url = 'https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v9.9.9'
    assets = @(
      [ordered]@{ name = 'codex-usage-card.skill.zip'; state = 'uploaded'; digest = ('sha256:' + $zipSha.ToLowerInvariant()) },
      [ordered]@{ name = 'codex-usage-card.required-update.txt'; state = 'uploaded' }
    )
  } | ConvertTo-Json -Depth 5 -Compress
  exit 0
}
if ($cmd -like 'api repos/*/releases/tags/required-policy*') {
  [pscustomobject]@{
    tag_name = 'required-policy'
    assets = @([ordered]@{ name = 'codex-usage-card.required-update.txt'; state = 'uploaded'; label = 'v9.9.9' })
  } | ConvertTo-Json -Depth 5 -Compress
  exit 0
}
if ($cmd -like 'api repos/*/contents/install.ps1?ref=v9.9.9*') {
  if ($cmd -notlike '*raw+json*') {
    @{content=[Convert]::ToBase64String([IO.File]::ReadAllBytes($instSrc))} | ConvertTo-Json -Compress
    exit 0
  }
  Write-Output ([IO.File]::ReadAllText($instSrc))
  exit 0
}
if ($cmd -like 'release delete-asset*') { exit 0 }
exit 1
'@ | Set-Content -LiteralPath $ghPs1 -Encoding UTF8
    "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$ghPs1`" %*`r`n" | Set-Content -LiteralPath $ghCmd -Encoding ASCII

    $prevPath = $env:PATH
    try {
        $env:PATH = "$mockBin;$prevPath"
        $env:MOCK_MANIFEST_STATE = $mockState
        $env:MOCK_MANIFEST_ZIP = $zip1
        $env:MOCK_MANIFEST_ZIP_SHA = $zip1Sha
        $env:MOCK_MANIFEST_INST = $inst1

        # WhatIf Publish performs zero mutations
        & $manifestScript -Action Publish -SignedManifestPath $signed1 -PublicKeySpkiBase64 @($k2.SpkiBase64) -WhatIf | Out-Null
        if ([IO.File]::Exists((Join-Path $mockState 'raw-branch.json'))) { throw 'Publish -WhatIf must not write' }

        # Real Publish writes both routes and passes dual-route readback
        $pub = & $manifestScript -Action Publish -SignedManifestPath $signed1 -PublicKeySpkiBase64 @($k2.SpkiBase64)
        if (-not $pub.RawReadbackVerified -or -not $pub.ReleaseAssetReadbackVerified) { throw 'Publish dual-route readback failed' }
        & $requireScript -SignedManifestPath $signed1 -PublicKeySpkiBase64 @($k2.SpkiBase64) | Out-Null

        # require_update.ps1 with -SignedManifestPath -WhatIf validates manifest + 3-way check
        & $requireScript -SignedManifestPath $signed1 -PublicKeySpkiBase64 @($k2.SpkiBase64) -WhatIf | Out-Null

        # Withdraw rejects a manifest that still has required=true
        $threwBadWd = $false
        try { & $manifestScript -Action Withdraw -Tag 'v9.9.9' -SignedManifestPath $signed1 -PublicKeySpkiBase64 @($k2.SpkiBase64) -WhatIf | Out-Null } catch { $threwBadWd = $true }
        if (-not $threwBadWd) { throw 'Withdraw must reject manifest that still marks required' }

        # Withdraw via require_update.ps1 -Withdraw deletes tag marker + policy pointer + publishes withdrawn rev 2 manifest
        $wd = & $requireScript -Withdraw -ExistingTag 'v9.9.9' -SignedManifestPath $signed2 -PublicKeySpkiBase64 @($k2.SpkiBase64)
        if (-not $wd.MarkerRemoved -or -not $wd.PolicyPointerRemoved -or -not $wd.ManifestPublished -or $wd.ManifestRevision -ne 2) {
            throw 'Withdraw did not complete coordinated deletion and manifest publish'
        }
        $rollbackDenied = $false
        try { & $manifestScript -Action Publish -SignedManifestPath $signed1 -PublicKeySpkiBase64 @($k2.SpkiBase64) | Out-Null }
        catch { $rollbackDenied = $_.Exception.Message -match 'newer or conflicting' }
        if (-not $rollbackDenied) { throw 'Cannot republish an older revision over the withdrawal' }
        $ghLog = [IO.File]::ReadAllText((Join-Path $mockState 'log.txt'))
        if ($ghLog -notlike '*release delete-asset v9.9.9 codex-usage-card.required-update.txt*' -or
            $ghLog -notlike '*release delete-asset required-policy codex-usage-card.required-update.txt*') {
            throw 'Withdraw did not delete both tag marker and required-policy pointer'
        }
        Write-Output 'PASS 9: update_manifest.ps1 & require_update.ps1 generate, offline sign/rotate, verify, dual publish/readback, withdraw and WhatIf'
    } finally {
        $env:PATH = $prevPath
        Remove-Item Env:MOCK_MANIFEST_STATE,Env:MOCK_MANIFEST_ZIP,Env:MOCK_MANIFEST_ZIP_SHA,Env:MOCK_MANIFEST_INST -ErrorAction SilentlyContinue
    }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
