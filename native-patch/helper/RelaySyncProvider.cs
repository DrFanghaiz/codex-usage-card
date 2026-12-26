using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class UsageSync
    {
        internal static string RelayUrl(string raw)
        {
            Uri uri;
            if (String.IsNullOrEmpty(raw) || raw.Length > 256 || raw.Trim() != raw || raw.Any(Char.IsControl) ||
                raw.IndexOfAny(new[] { '?', '#', '\\' }) >= 0 || !Uri.TryCreate(raw, UriKind.Absolute, out uri) ||
                uri.Host.Length == 0 || uri.HostNameType == UriHostNameType.IPv6 || uri.UserInfo.Length != 0 || raw.Split('/').Take(3).Any(part => part.Contains("@")) ||
                !(uri.Scheme == "https" || (uri.Scheme == "http" &&
                    Regex.IsMatch(raw, @"\Ahttp://(?:localhost|127\.0\.0\.1)(?::[0-9]+)?(?:/|\z)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant))))
                throw new SyncError("SYNC_RELAY_URL_INVALID");
            return raw.TrimEnd('/');
        }
        // Separate local identity normalization for legacy v3.7.10 configs (including IPv6 literals)
        // so leaving a legacy group preserves its original local retirement/handoff/held/pending paths
        // without ever permitting network requests to IPv6 literals.
        internal static string LegacyRelayUrl(string raw)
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
        private static bool IsSupportedRelayUrl(string raw)
        {
            try { RelayUrl(raw); return true; }
            catch (SyncError) { return false; }
        }

        private sealed class RelayProvider : SyncProvider
        {
            public RelayProvider() : base(RelayId, true) { }

            public override string NormalizeEndpoint(string value) { return RelayUrl(value); }

            public static string LocalIdentity(string endpoint, string group)
            {
                if (!SafeId(group)) throw new InvalidDataException();
                return LegacyRelayUrl(endpoint) + "/v1/groups/" + group;
            }

            public override void Describe(string endpoint, Map status)
            {
                status["relayUrl"] = endpoint;
                if (!IsSupportedRelayUrl(endpoint)) status["relayIncompatible"] = true;
            }

            private static string GroupUrl(SyncTarget target) { return target.Endpoint + "/v1/groups/" + target.Group; }

            public override void ValidateAdminSecret(string adminSecret)
            {
                if (String.IsNullOrWhiteSpace(adminSecret) || adminSecret.Any(Char.IsWhiteSpace))
                    throw new SyncError("SYNC_AUTH_FAILED");
            }

            public override Map CreateGroup(string endpoint, string account, string nickname, string adminSecret)
            {
                return Request(endpoint + "/v1/groups", "POST", adminSecret, new Map { { "accountHash", account }, { "ownerLabel", nickname } });
            }

            public override Map AddMember(SyncTarget target, string label)
            {
                return Request(GroupUrl(target) + "/members", "POST", target.Credential, new Map { { "label", label } });
            }

            public override Map ListMembers(SyncTarget target)
            {
                return Request(GroupUrl(target) + "/members", "GET", target.Credential);
            }

            public override Map RevokeMember(SyncTarget target, string memberId)
            {
                return Request(GroupUrl(target) + "/members/" + memberId, "DELETE", target.Credential);
            }

            public override Map Write(SyncTarget target, Map envelope, string expectedHash, string activity)
            {
                var body = new Map(envelope) { ["expectedHash"] = expectedHash };
                return Request(GroupUrl(target) + "/snapshot", "PUT", target.Credential, body, null, activity);
            }

            private static bool ValidETag(string value)
            {
                return Regex.IsMatch(value ?? "", "\\A\"[a-f0-9]{32}\"\\z");
            }

            public override SnapshotRead Read(SyncTarget target, SnapshotQuery query)
            {
                // Only an explicit heartbeat may use the wildcard. A stale, unrecognized
                // cache revision requires a full read and never becomes an HTTP header.
                var etag = query.PresenceOnly ? "*" : ValidETag(query.Revision) ? query.Revision : null;
                string header;
                var page = Request(GroupUrl(target) + "/snapshots", "GET", target.Credential, null, etag, query.Activity,
                    out header, query.ScanReceipt, query.JoinBlob, query.Status);
                if (page == null || query.PresenceOnly) return new SnapshotRead(null, null, PresenceFromHeader(header));
                var revision = Str(page, "etag");
                if (!ValidETag(revision)) throw new InvalidDataException();
                return new SnapshotRead(page, revision);
            }

            // The compact header is specific to relay responses without a snapshot.
            // Decode it into the same rows used by a full read before leaving the adapter.
            private static Map PresenceFromHeader(string header)
            {
                if (String.IsNullOrEmpty(header) || header.Length > 8192) return null;
                try
                {
                    var doc = Json.DeserializeObject(Utf8.GetString(Un64(header.Trim()))) as Map;
                    var rows = Field(doc, "presence") as object[];
                    if (rows == null || rows.Length > 32) return null;
                    var presence = rows.OfType<object[]>().Where(row => row.Length >= 3).Select(row => new Map {
                        { "memberId", row[0] }, { "lastSeenAt", row[1] }, { "activity", row[2] },
                        { "scan", row.Length > 3 ? row[3] : null }, { "scanReceivedAt", row.Length > 4 ? row[4] : null },
                        { "status", row.Length > 5 ? row[5] : null }
                    }).ToArray();
                    return new Map { { "serverTime", Field(doc, "serverTime") }, { "presence", presence } };
                }
                catch (Exception e) when (e is ArgumentException || e is FormatException || e is InvalidOperationException)
                { return null; } // Optional presence can be missing or malformed on older relays.
            }

            private static Map Request(string url, string method, string token, Map body = null, string etag = null, string activity = null)
            {
                string unused;
                return Request(url, method, token, body, etag, activity, out unused);
            }
            private static Map Request(string url, string method, string token, Map body, string etag, string activity, out string presenceHeader, string scanReceipt = null, string joinBlob = null, string syncStatus = null)
            {
                presenceHeader = null;
                var req = (HttpWebRequest)WebRequest.Create(url);
                req.AllowAutoRedirect = false;
                req.Method = method;
                req.Proxy = SettingsProxy(ReadNetworkSettings(), null);
                req.Timeout = req.ReadWriteTimeout = IoDeadlineMilliseconds;
                req.Headers[HttpRequestHeader.Authorization] = "Bearer " + token;
                var snapshots = method == "GET" && url.EndsWith("/snapshots", StringComparison.Ordinal);
                if (snapshots) req.Headers["X-Codex-Update-Hint"] = "1";
                if (snapshots && syncStatus != null) req.Headers["X-Codex-Sync"] = syncStatus;
                if (snapshots && scanReceipt != null) req.Headers["X-Codex-Scan"] = scanReceipt;
                if (snapshots && joinBlob != null) req.Headers["X-Codex-Join"] = joinBlob;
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
                            if ((int)response.StatusCode == 304 && etag != null)
                            {
                                if (snapshots) NotifyUpdateHint(response.Headers["X-Codex-Required-Version"]);
                                return null;
                            }
                            if ((int)response.StatusCode != (method == "POST" ? 201 : 200)) throw new InvalidDataException();
                            var serializer = new JavaScriptSerializer { MaxJsonLength = 17 * 1024 * 1024 };
                            var result = serializer.DeserializeObject(Utf8.GetString(ReadBounded(stream,
                                snapshots ? serializer.MaxJsonLength : 65536))) as Map;
                            if (!object.Equals(Field(result, "ok"), true)) throw new InvalidDataException();
                            if (snapshots) NotifyUpdateHint(response.Headers["X-Codex-Required-Version"]);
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
                                if (snapshots) NotifyUpdateHint(response.Headers["X-Codex-Required-Version"]);
                                return null;
                            }
                            if (code == 412 && method == "PUT") throw new SyncError("LOCAL_USAGE_UNAVAILABLE","CONFLICT");
                            throw new SyncError(code == 401 || code == 403 ? "SYNC_AUTH_FAILED" : code == 409 ? "SYNC_MEMBER_LIMIT" : "SYNC_NETWORK_ERROR");
                        }
                    }
                    catch (IOException) { throw new SyncError(deadline.IsCancellationRequested ? "REQUEST_TIMEOUT" : "SYNC_NETWORK_ERROR"); }
                }
            }
        }
    }
}
