using System;
using System.Collections.Generic;
using System.IO;
using System.Text.RegularExpressions;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class UsageSync
    {
        // Only compiled-in providers can receive a credential. Missing selectors belong
        // to the original relay; an explicit unknown selector must never fall back.
        private static readonly SyncProvider[] Providers = { new RelayProvider() };
        private const string RelayId = "relay";
        private const string InvitePrefix = "codexbar-sync://v1/";
        private const string ProviderInvitePrefix = "codexbar-sync://v2/";

        private static SyncProvider Provider(Map source)
        {
            var id = source.ContainsKey("provider") ? Str(source, "provider") : RelayId;
            foreach (var provider in Providers)
                if (provider.Id == id) return provider;
            throw new SyncError("SYNC_PROVIDER_UNSUPPORTED");
        }

        // A target carries only the credential needed for this operation. The group
        // encryption key, ledger, local history and other accounts stay in the engine.
        private sealed class SyncTarget
        {
            public readonly string Endpoint, Group, Member, Credential;

            public SyncTarget(string endpoint, string group, string member, string credential)
            {
                Endpoint = endpoint;
                Group = group;
                Member = member;
                Credential = credential;
            }
        }

        private sealed class SnapshotQuery
        {
            public readonly string Revision, Activity, ScanReceipt, JoinBlob, Status;
            public readonly bool PresenceOnly;

            public SnapshotQuery(string revision = null, string activity = null, string scanReceipt = null,
                string joinBlob = null, string status = null, bool presenceOnly = false)
            {
                Revision = revision;
                Activity = activity;
                ScanReceipt = scanReceipt;
                JoinBlob = joinBlob;
                Status = status;
                PresenceOnly = presenceOnly;
            }
        }

        // A new revision carries the entire encrypted group. An unchanged revision
        // or a heartbeat may still carry newer presence and authenticated scan receipts.
        private sealed class SnapshotRead
        {
            public readonly Map Presence, Pending;
            public readonly string Group, Revision, OwnerMemberId, JoinBlob;
            public readonly bool ConditionalWrites;
            public readonly Dictionary<string, Map> Rows;
            public bool Changed { get { return Rows != null; } }

            public SnapshotRead(Map page, string revision, Map presence = null)
            {
                Presence = presence ?? page;
                if (page == null) return;
                var snapshots = Field(page, "snapshots") as object[];
                if (String.IsNullOrEmpty(revision) || Stamp(Field(page, "serverTime")) == null ||
                    snapshots == null || snapshots.Length > 32) throw new InvalidDataException();
                Group = Str(page, "groupId");
                Revision = revision;
                OwnerMemberId = Str(page, "ownerMemberId");
                JoinBlob = Str(page, "joinBlob");
                ConditionalWrites = object.Equals(Field(page, "conditionalWrites"), true);
                Rows = new Dictionary<string, Map>(StringComparer.Ordinal);
                foreach (Map row in snapshots)
                {
                    var id = Str(row, "memberId");
                    if (!SafeId(id) || Rows.ContainsKey(id)) throw new InvalidDataException();
                    Rows.Add(id, row);
                }
                Pending = PendingTags(Presence, Rows);
            }
        }

        private abstract class SyncProvider
        {
            public readonly string Id;
            public readonly bool RequiresNetwork;
            public bool UsesRelayV1 { get { return Id == RelayId; } }
            public string EndpointField { get { return UsesRelayV1 ? "relayUrl" : "endpoint"; } }
            public bool Available { get { return !RequiresNetwork || System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable(); } }

            protected SyncProvider(string id, bool requiresNetwork)
            {
                Id = id;
                RequiresNetwork = requiresNetwork;
            }

            public abstract string NormalizeEndpoint(string value);
            public virtual void ValidateAdminSecret(string secret) { }
            public abstract Map CreateGroup(string endpoint, string account, string nickname, string adminSecret);
            public abstract Map AddMember(SyncTarget target, string label);
            public abstract Map ListMembers(SyncTarget target);
            public abstract Map RevokeMember(SyncTarget target, string memberId);
            public abstract SnapshotRead Read(SyncTarget target, SnapshotQuery query);
            // null is a create-only precondition, never permission for an unconditional overwrite.
            public abstract Map Write(SyncTarget target, Map envelope, string expectedHash, string activity);
            public virtual void Describe(string endpoint, Map status) { }

            public SnapshotRead Pull(SyncTarget target, SnapshotQuery query)
            {
                var result = Read(target, query);
                if (result == null || (result.Changed ? result.Group != target.Group :
                    query.Revision == null && !query.PresenceOnly))
                    throw new InvalidDataException("Invalid sync snapshot response");
                return result;
            }

            // Existing clients use the raw relay group in encrypted envelopes, caches,
            // calibration records and quotes. A dot cannot occur in any legacy group ID.
            public string ScopedGroup(string endpoint, string group)
            {
                if (!SafeId(group)) throw new InvalidDataException();
                return UsesRelayV1 ? group : Id + "." + B64(DigestBlob(endpoint + "|" + group));
            }

            public SyncTarget Target(Map cfg, bool admin = false)
            {
                var endpoint = NormalizeEndpoint(Str(cfg, EndpointField));
                var remote = Str(cfg, UsesRelayV1 ? "groupId" : "remoteGroupId");
                if (!SafeId(remote) || !SafeId(Str(cfg, "memberId"))) throw new InvalidDataException();
                var credential = admin
                    ? (cfg.ContainsKey("adminSecretProtected") ? Secret(cfg, "adminSecret") : "")
                    : Secret(cfg, "memberToken");
                if (admin) ValidateAdminSecret(credential);
                return new SyncTarget(endpoint, remote, Str(cfg, "memberId"), credential);
            }
        }

        internal static bool CanSyncOffline(string root, string key)
        {
            if (String.IsNullOrEmpty(key) || Array.TrueForAll(Providers, provider => provider.RequiresNetwork)) return false;
            var cfg = ProbeConfig(root, AccountHash(key));
            return object.Equals(Field(cfg, "enabled"), true) && !Provider(cfg).RequiresNetwork;
        }

        private static void ValidateMembership(Map cfg)
        {
            var provider = Provider(cfg);
            var group = Str(cfg, "groupId");
            if (provider.UsesRelayV1)
            {
                // Do not validate the network URL here. Legacy IPv6 users must still
                // be able to read local history and leave without making a request.
                if (!SafeId(group) || cfg.ContainsKey("remoteGroupId")) throw new SyncError("SYNC_PROVIDER_UNSUPPORTED");
                return;
            }
            var endpoint = provider.NormalizeEndpoint(Str(cfg, provider.EndpointField));
            if (group != provider.ScopedGroup(endpoint, Str(cfg, "remoteGroupId")))
                throw new SyncError("SYNC_ACCOUNT_MISMATCH");
        }

        private static string GroupIdentity(Map cfg)
        {
            var group = Str(cfg, "groupId");
            return Provider(cfg).UsesRelayV1 ? RelayProvider.LocalIdentity(Str(cfg, "relayUrl"), group) : group;
        }

        internal static Map DecodeInvite(string code, string account)
        {
            try
            {
                if (code == null || code.Length > 4096) throw new FormatException();
                var named = code.StartsWith(ProviderInvitePrefix, StringComparison.Ordinal);
                if (!named && !code.StartsWith(InvitePrefix, StringComparison.Ordinal)) throw new FormatException();
                var prefix = named ? ProviderInvitePrefix : InvitePrefix;
                var invite = Json.DeserializeObject(Utf8.GetString(Un64(code.Substring(prefix.Length)))) as Map;
                if (Count(Field(invite, "v")) != (named ? 2 : 1) || !SafeId(Str(invite, "g")) || !SafeId(Str(invite, "m")) ||
                    !SafeId(Str(invite, "t")) || !Regex.IsMatch(Str(invite, "a") ?? "", @"\A[A-Za-z0-9_-]{43}\z") ||
                    Un64(Str(invite, "k")).Length != 32 || Str(invite, "u") == null) throw new FormatException();
                if (invite.ContainsKey("provider") != named) throw new FormatException();
                var provider = Provider(invite);
                if (named && provider.UsesRelayV1) throw new FormatException();
                Label(Str(invite, "n"));
                invite["u"] = provider.NormalizeEndpoint(Str(invite, "u"));
                if (Str(invite, "a") != account) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                return invite;
            }
            catch (SyncError) { throw; }
            catch (Exception e) when (e is ArgumentException || e is IOException || e is InvalidDataException || e is FormatException || e is InvalidOperationException)
            { throw new SyncError("SYNC_INVITE_INVALID"); }
        }

        private static Map NewMembership(Map query, string account, bool admin)
        {
            var invite = admin ? null : DecodeInvite(Str(query, "inviteCode"), account);
            var provider = Provider(invite ?? query);
            if (!admin && query.ContainsKey("provider") && Provider(query) != provider)
                throw new SyncError("SYNC_INVITE_INVALID");
            var endpoint = admin ? provider.NormalizeEndpoint(Str(query, provider.EndpointField)) : Str(invite, "u");
            var requestedNick = Str(query, "nickname");
            var fallbackNick = admin ? "Owner" : (String.IsNullOrWhiteSpace(Str(invite, "n")) ? "Member" : Str(invite, "n"));
            var nick = Label(String.IsNullOrWhiteSpace(requestedNick) ? fallbackNick : requestedNick.Trim());
            var secret = admin ? (Str(query, "adminSecret") ?? "").Trim() : "";
            if (admin) provider.ValidateAdminSecret(secret);
            var receipt = admin ? provider.CreateGroup(endpoint, account, nick, secret) : null;
            if (admin && Str(receipt, "accountHash") != account) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
            var remote = admin ? Str(receipt, "groupId") : Str(invite, "g");
            var member = admin ? Str(receipt, "memberId") : Str(invite, "m");
            var token = admin ? Str(receipt, "memberToken") : Str(invite, "t");
            if (!SafeId(member) || !SafeId(token)) throw new InvalidDataException();
            var cfg = new Map {
                { "provider", provider.Id }, { provider.EndpointField, endpoint }, { "groupId", provider.ScopedGroup(endpoint, remote) },
                { "role", admin ? "admin" : "member" }, { "memberId", member }, { "nickname", nick },
                { "enabled", true }, { "shareSamples", true }, { "syncIntervalMinutes", DefaultSyncIntervalMinutes },
                { "memberTokenProtected", Protect(token) }, { "groupKeyProtected", Protect(admin ? B64(RandomBytes(32)) : Str(invite, "k")) }
            };
            if (!provider.UsesRelayV1) cfg["remoteGroupId"] = remote;
            if (admin && secret.Length != 0) cfg["adminSecretProtected"] = Protect(secret);
            return cfg;
        }

        private static string EncodeInvite(SyncProvider provider, SyncTarget target, Map cfg, string account, string label, Map added)
        {
            if (Str(added, "groupId") != target.Group || !SafeId(Str(added, "memberId")) || !SafeId(Str(added, "memberToken")))
                throw new InvalidDataException();
            var legacy = provider.UsesRelayV1;
            var invite = new Map { { "v", legacy ? 1 : 2 }, { "u", target.Endpoint }, { "g", target.Group },
                { "a", account }, { "m", added["memberId"] }, { "t", added["memberToken"] }, { "k", Secret(cfg, "groupKey") }, { "n", label } };
            if (!legacy) invite["provider"] = provider.Id;
            return (legacy ? InvitePrefix : ProviderInvitePrefix) + B64(Utf8.GetBytes(Json.Serialize(invite)));
        }
    }
}
