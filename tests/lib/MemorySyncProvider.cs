    // Compiled only into UsageSyncRegressions. All namespaces reuse the same external IDs.
    private static partial class UsageSync
    {
        private sealed class MemoryProvider : SyncProvider
        {
            private const string GroupId = "shared-group", Owner = "owner";
            private sealed class Group
            {
                public int Revision;
                public readonly Dictionary<string, Map> Members = new Dictionary<string, Map>();
                public readonly Dictionary<string, Map> Snapshots = new Dictionary<string, Map>();
                public readonly Dictionary<string, string> Tokens = new Dictionary<string, string>();
                public readonly Dictionary<string, string> Joins = new Dictionary<string, string>();
            }
            private readonly Dictionary<string, Group> groups = new Dictionary<string, Group>();
            public volatile int Reads, Writes, Heartbeats, Unchanged;
            public volatile bool ConflictNextWrite;
            public Action OnResolve;
            public Action<Map> OnRead;
            public MemoryProvider() : base("memory", false) { }
            public override string NormalizeEndpoint(string value)
            {
                if (!SafeId(value)) throw new SyncError("SYNC_INVITE_INVALID");
                var hook = OnResolve;
                OnResolve = null;
                if (hook != null) hook();
                return value;
            }
            private Group Open(SyncTarget target, bool admin = false)
            {
                Group group;
                string token;
                if (target.Group != GroupId || !groups.TryGetValue(target.Endpoint, out group) ||
                    !group.Tokens.TryGetValue(target.Member, out token) ||
                    (admin ? target.Member != Owner || !String.IsNullOrEmpty(target.Credential) : target.Credential != token))
                    throw new SyncError("SYNC_AUTH_FAILED");
                return group;
            }
            private static Map Issue(Group group, string id, string label)
            {
                group.Members[id] = new Map { {"memberId",id}, {"label",label}, {"lastSyncedAt",null}, {"revokedAt",null}, {"lastSeenAt",null} };
                group.Tokens[id] = Guid.NewGuid().ToString("N");
                return new Map { {"groupId",GroupId}, {"memberId",id}, {"memberToken",group.Tokens[id]} };
            }
            public override Map CreateGroup(string endpoint, string account, string nickname, string adminSecret)
            {
                lock (groups)
                {
                    var group = new Group();
                    groups.Add(endpoint, group);
                    var receipt = Issue(group, Owner, nickname);
                    receipt["accountHash"] = account;
                    return receipt;
                }
            }
            public override Map AddMember(SyncTarget target, string label)
            {
                lock (groups)
                {
                    var group = Open(target, true);
                    return Issue(group, "member-" + group.Members.Count, label);
                }
            }
            public override Map ListMembers(SyncTarget target)
            {
                lock (groups) return new Map { {"groupId",GroupId}, {"serverTime",DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()},
                    {"members",Open(target, true).Members.Values.Select(m => new Map(m)).ToArray()} };
            }
            public override Map RevokeMember(SyncTarget target, string memberId)
            {
                lock (groups)
                {
                    var group = Open(target, true);
                    var row = group.Members[memberId];
                    if (group.Tokens.Remove(memberId))
                    {
                        group.Joins.Remove(memberId);
                        group.Snapshots.Remove(memberId);
                        row["revokedAt"] = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                        group.Revision++;
                    }
                    return new Map { {"groupId",GroupId}, {"memberId",memberId}, {"revokedAt",row["revokedAt"]} };
                }
            }
            public override SnapshotRead Read(SyncTarget target, SnapshotQuery query)
            {
                lock (groups)
                {
                    var group = Open(target);
                    Reads++;
                    var id = target.Member;
                    var row = group.Members[id];
                    var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    row["lastSeenAt"] = now;
                    if (query.Activity != null) row["activity"] = query.Activity;
                    if (query.Status != null) row["status"] = query.Status;
                    var scan = query.ScanReceipt;
                    if (scan != null && scan != Str(row,"scan") && !group.Joins.ContainsKey(id) &&
                        (!scan.StartsWith(PendingPrefix, StringComparison.Ordinal) || !group.Snapshots.ContainsKey(id)))
                    {
                        row["scan"] = scan;
                        row["scanReceivedAt"] = now;
                        if (query.JoinBlob != null) group.Joins[id] = query.JoinBlob;
                    }
                    var page = new Map { {"serverTime",now}, {"presence",group.Tokens.Keys.Select(k => new Map(group.Members[k])).ToArray()} };
                    var revision = "rev-" + group.Revision;
                    if (query.PresenceOnly || query.Revision == revision)
                    {
                        if (query.PresenceOnly) Heartbeats++; else Unchanged++;
                        return new SnapshotRead(null, null, page);
                    }
                    page["groupId"] = GroupId;
                    page["ownerMemberId"] = Owner;
                    page["conditionalWrites"] = true;
                    page["snapshots"] = group.Snapshots.Values.Select(s => new Map(s)).ToArray();
                    if (group.Joins.ContainsKey(id)) page["joinBlob"] = group.Joins[id];
                    var hook = OnRead;
                    OnRead = null;
                    if (hook != null) hook(page);
                    return new SnapshotRead(page, revision);
                }
            }
            public override Map Write(SyncTarget target, Map envelope, string expectedHash, string activity)
            {
                lock (groups)
                {
                    var group = Open(target);
                    Writes++;
                    var id = target.Member;
                    Map prior;
                    group.Snapshots.TryGetValue(id, out prior);
                    if (ConflictNextWrite || expectedHash != Str(prior,"contentHash"))
                    {
                        ConflictNextWrite = false;
                        throw new SyncError("LOCAL_USAGE_UNAVAILABLE","CONFLICT");
                    }
                    var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    group.Snapshots[id] = new Map(envelope) { ["memberId"] = id, ["updatedAt"] = now };
                    group.Revision++;
                    group.Joins.Remove(id);
                    var row = group.Members[id];
                    row.Remove("scan");
                    row.Remove("scanReceivedAt");
                    row["activity"] = activity;
                    row["lastSeenAt"] = row["lastSyncedAt"] = now;
                    return new Map { {"groupId",GroupId}, {"memberId",id}, {"contentHash",envelope["contentHash"]}, {"updatedAt",now} };
                }
            }
        }
    }
