    private static partial class UsageSync
    {
        public static void ProviderChecks()
        {
            var memory = Providers.OfType<MemoryProvider>().Single();
            var http = requests;
            var bucket = Epoch.AddSeconds((DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300 - 2)*300);
            var to = bucket.AddMinutes(5);
            var root = Path.Combine(baseRoot, "MemA");
            var logs = Path.Combine(root, "logs");
            var path = CachePath(root, account);
            connected = false;
            try
            {
                Logs("MemA", "gpt-6-astra", 20, bucket);
                Logs("MemB", "gpt-6-sol", 30, bucket);
                var owner = Act("MemA", "create_group", new Map { {"provider","memory"}, {"endpoint","desk"} });
                var group = Str(owner, "groupId");
                Check(Str(owner,"provider")=="memory" && Str(owner,"lastError")==null && group!="shared-group" &&
                    !owner.ContainsKey("relayUrl") && !owner.ContainsKey("relayIncompatible") && CanSyncOffline(root,keyA),
                    "Local provider works offline without a relay URL or an admin password");
                var invite = Str(Act("MemA","create_invite",new Map{{"label","Member"}}),"inviteCode");
                Check(invite.StartsWith(ProviderInvitePrefix,StringComparison.Ordinal) &&
                    Str(DecodeInvite(invite,account),"provider")=="memory","New invites cannot be misread by a v1 relay client");
                var readCount = memory.Reads;
                Act("MemB","join_invite",new Map{{"inviteCode",invite},{"provider","relay"}},error:"SYNC_INVITE_INVALID");
                Act("MemB","join_invite",new Map{{"inviteCode",invite}},keyOther,"SYNC_ACCOUNT_MISMATCH");
                var invitation = DecodeInvite(invite,account);
                foreach (var id in new[]{"unknown","relay",null})
                {
                    var bad = new Map(invitation);
                    if (id==null) bad.Remove("provider"); else bad["provider"]=id;
                    var encoded = ProviderInvitePrefix + B64(Utf8.GetBytes(Json.Serialize(bad)));
                    Act("MemB","join_invite",new Map{{"inviteCode",encoded}},
                        error:id=="unknown" ? "SYNC_PROVIDER_UNSUPPORTED" : "SYNC_INVITE_INVALID");
                }
                Check(memory.Reads==readCount && !File.Exists(Path.Combine(baseRoot,"MemB","sync-config.json")),
                    "Conflicting, missing and unknown selectors do not use either provider");
                var joined = Act("MemB","join_invite",new Map{{"inviteCode",invite}});
                Check(Str(joined,"groupId")==group && Str(joined,"provider")=="memory" &&
                    Str(joined,"lastError")==null && Str(joined,"nickname")=="Member","Invite routes to its own provider");
                Act("MemA","sync_now");
                Act("MemB","sync_now");
                Group("MemA","gpt-6-astra","gpt-6-sol",46,66,bucket,to);
                Group("MemB","gpt-6-sol","gpt-6-astra",66,46,bucket,to);
                Check(((Map[])Act("MemA","list_members")["members"]).Length==2,"Local membership list");
                var cfg = Config(root,account);
                var original = Cache(path,cfg);
                Check(Str(original,"etag").StartsWith("rev-",StringComparison.Ordinal) && Peers(original).Single().ContainsKey("scanClaim"),
                    "Provider revisions are opaque and a signed scan survives a non-HTTP exchange");
                var writes = memory.Writes;
                var unchanged = memory.Unchanged;
                Act("MemA","sync_now");
                Check(memory.Writes==writes && memory.Unchanged>unchanged && Peers(Cache(path,cfg)).Count()==1,
                    "Unchanged version keeps peer data without re-uploading");
                // A backend must not be able to replace peer data with another group's
                // response or a page containing two copies of the same member.
                foreach (var corrupt in new Action<Map>[] {
                    page=>page["groupId"]="other",
                    page=>page["snapshots"]=new object[]{ArrayField(page,"snapshots")[0],ArrayField(page,"snapshots")[0]}
                })
                {
                    var forceRead = Cache(path,cfg);
                    forceRead.Remove("etag");
                    SaveCache(path,forceRead);
                    memory.OnRead=corrupt;
                    Act("MemA","sync_now",error:"SYNC_NETWORK_ERROR");
                    Check(!Cache(path,cfg).ContainsKey("etag") && Peers(Cache(path,cfg)).Count()==1 && memory.OnRead==null,
                        "A malformed snapshot cannot replace a trusted revision or its peers");
                    Act("MemA","sync_now");
                }
                var oldCache = Cache(path,cfg);
                oldCache.Remove("lastSyncAt");
                oldCache.Remove("lastPanelAttemptAt");
                SaveCache(path,oldCache);
                readCount = memory.Reads;
                RefreshMembersCache(root,logs,keyA,()=>true);
                Check(memory.Reads==readCount+1 && memory.Writes==writes && Str(Cache(path,cfg),"lastSyncAt")!=null,
                    "Offline member refresh reaches local storage only");
                var beforeIdle = Str(Cache(path,cfg),"lastSyncAt");
                using (StartScheduler(root,logs,keyA,()=>true,initialGraceMs:20,idle:true))
                    Check(SpinWait.SpinUntil(()=>memory.Heartbeats>0,3000),"Local idle scheduler updates presence while offline");
                lock (Operation(path))
                    Check(Str(Cache(path,cfg),"lastSyncAt")==beforeIdle && memory.Writes==writes,
                        "A presence-only read does not claim a full refresh");
                Act("MemA","update_settings",new Map{{"nickname","Changed"}});
                Check(!FlushBeforeIdle(root,logs,keyA,DateTimeOffset.UtcNow.AddMinutes(1),()=>true,false) && memory.Writes==writes+1,
                    "An offline local change is flushed instead of being marked pending");
                var ack = Str(Cache(path,cfg),"lastUploadHash");
                Act("MemA","update_settings",new Map{{"nickname","Retry"}});
                memory.ConflictNextWrite=true;
                var conflict = Act("MemA","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
                Check(Str(conflict,"syncDetail")=="CONFLICT" && Cache(path,cfg).ContainsKey("uploadPending") &&
                    Str(Cache(path,cfg),"lastUploadHash")==ack && Peers(Cache(path,cfg)).Count()==1,
                    "A conditional write conflict preserves the checkpoint and peer data");
                Act("MemA","sync_now");
                Check(!Cache(path,cfg).ContainsKey("uploadPending") && Str(Cache(path,cfg),"lastUploadHash")!=ack,
                    "A verified retry alone advances the acknowledged snapshot");

                // Keep the previous cache and offer in place, as on a stale disk restore.
                var view = new PeerView(root,keyA);
                var other = Act("MemC","create_group",new Map{{"provider","memory"},{"endpoint","travel"}});
                var alternative = Config(Path.Combine(baseRoot,"MemC"),account);
                Check(Str(other,"memberId")==Str(owner,"memberId") && Str(alternative,"remoteGroupId")==Str(cfg,"remoteGroupId") &&
                    Str(other,"groupId")!=group,"Same external membership on another endpoint has a distinct local identity");
                var relay = new Map { {"role","admin"}, {"enabled",true}, {"groupId","shared-group"}, {"memberId","owner"}, {"relayUrl",url} };
                var probe = Path.Combine(baseRoot,"MemScope");
                var now = DateTimeOffset.UtcNow;
                var quote = new Map{{"group", group}, {"account",account}, {"plan","plus"}, {"reset",now.AddDays(1).ToUnixTimeSeconds()}};
                Write(OfferPath(probe,account),quote);
                Check(LocalOffer(probe,account,keyA,cfg,now)!=null,"Quote is valid in its originating group");
                foreach (var target in new[]{alternative,relay})
                {
                    SaveConfig(probe,account,target);
                    SaveCache(CachePath(probe,account),original);
                    var next = new PeerView(probe,keyA);
                    Check(next.Error==null && next.Members.Length==0 && !next.CacheData.ContainsKey("ownBlob") &&
                        !view.CanCommitAgainst(next) && LocalOffer(probe,account,keyA,target,now)==null,
                        "A prior cache, offer and worker result cannot cross provider or endpoint boundaries");
                    Check(RetirementPath(probe,account,cfg)!=RetirementPath(probe,account,target) &&
                        HandoffPath(logs,account,cfg)!=HandoffPath(logs,account,target) && ClaimPath(account,cfg)!=ClaimPath(account,target) &&
                        HeldPath(probe,logs,account,cfg)!=HeldPath(probe,logs,account,target),"Handoff, claims and retained usage remain isolated");
                }
                var before = memory.Reads;
                Task queued;
                var probePath = CachePath(probe,account);
                lock (Operation(probePath))
                {
                    SaveConfig(probe,account,cfg);
                    queued = TriggerBackgroundSync(probe, logs, keyA, account, probePath, cfg, new Map(), ()=>true);
                    SaveConfig(probe,account,alternative);
                }
                Check(queued!=null && queued.Wait(3000) && memory.Reads==before,
                    "A queued background request cannot sync a new endpoint with the same external IDs");
                SaveConfig(probe,account,cfg);
                memory.OnResolve=()=>SaveConfig(probe,account,alternative);
                RefreshMembersCache(probe,logs,keyA,()=>true);
                Check(memory.OnResolve==null && memory.Reads==before,
                    "A member refresh rechecks the same group after taking the account lock");
                RefreshMembersCache(probe,logs,keyA,()=>true);
                Check(memory.Reads==before+1,"An explicitly requested refresh of the new group succeeds");
                before = memory.Reads;
                Act("MemA","leave_group",new Map{{"provider","memory"},{"groupId",other["groupId"]},{"selfMemberId","owner"}},
                    error:"SYNC_ACCOUNT_MISMATCH");
                Act("MemA","update_settings",new Map{{"provider","relay"},{"enabled",false}},error:"SYNC_ACCOUNT_MISMATCH");
                Act("MemA","sync_now",new Map{{"selfMemberId","other"}},error:"SYNC_ACCOUNT_MISMATCH");
                Check(memory.Reads==before && (bool)Act("MemA","status")["enabled"],"Actions from stale windows cannot affect another membership");
                Act("MemB","leave_group");
                var rejoin = Act("MemA","create_invite",new Map{{"label","Replacement"}});
                var replacement = Act("MemB","join_invite",new Map{{"inviteCode",rejoin["inviteCode"]}});
                Act("MemA","sync_now");
                Group("MemA","gpt-6-astra","gpt-6-sol",46,66,bucket,to);
                Act("MemA","revoke_member",new Map{{"memberId",replacement["memberId"]}});
                Act("MemB","sync_now",error:"SYNC_AUTH_FAILED");
                Check(((Map[])Act("MemA","list_members")["members"]).Count(m=>m["revokedAt"]==null)==1 &&
                    !Peers(Cache(path,cfg)).Any(),"Revoking a replacement removes its proven predecessor without resurrection");
                Act("MemA","leave_group");
                Check(requests==http && !(bool)Act("MemA","status")["configured"],"Complete local provider lifecycle sends zero HTTP requests");
            }
            finally { connected = true; }
            Console.WriteLine("PASS non-HTTP provider lifecycle, scopes, offline refresh, conflicts, and rejoin without double-counting");
        }

        public static void ProviderCompatibility(Map original, Map cache)
        {
            var root = Path.Combine(baseRoot,"ProviderUpgrade");
            var path = CachePath(root,account);
            var config = Path.Combine(root,"sync-config.json");
            var http = requests;
            var legacy = new Map(original);
            legacy.Remove("provider");
            SaveCache(path,cache);
            foreach (var cfg in new[]{legacy, new Map(legacy){["provider"]="relay"}})
            {
                SaveConfig(root,account,cfg);
                var before = File.ReadAllBytes(config);
                var status = Act("ProviderUpgrade","status");
                Check(Str(status,"provider")=="relay" && Str(status,"relayUrl")==Str(cfg,"relayUrl") &&
                    File.ReadAllBytes(config).SequenceEqual(before) && !CanSyncOffline(root,keyA) &&
                    new PeerView(root,keyA).Members.Length==1,"Legacy and explicit relay memberships read the same cache without a migration");
            }
            foreach (object bad in new object[]{"future",null,false,""})
            {
                SaveConfig(root,account,new Map(legacy){["provider"]=bad});
                var before = File.ReadAllBytes(config);
                var saved = File.ReadAllBytes(path);
                foreach (var action in new[]{"status","sync_now","update_settings","leave_group","create_group","create_invite"})
                    Act("ProviderUpgrade",action,error:"SYNC_PROVIDER_UNSUPPORTED");
                RefreshMembersCache(root,Path.Combine(root,"logs"),keyA,()=>true);
                var view = new PeerView(root,keyA);
                Check(view.Error=="SYNC_PROVIDER_UNSUPPORTED" && !view.Complete && view.Members.Length==0 && DiagnosisSnapshot(root,keyA)==null &&
                    before.SequenceEqual(File.ReadAllBytes(config)) && saved.SequenceEqual(File.ReadAllBytes(path)),
                    "Unknown stored providers block all group reads, mutations and calibration without losing local files");
            }
            Check(requests==http,"Reading old or unsupported configurations causes zero provider requests");
            var missing = new Map(legacy);
            missing.Remove("adminSecretProtected");
            SaveConfig(root,account,missing);
            Act("ProviderUpgrade","list_members",error:"SYNC_AUTH_FAILED");
            Act("ProviderUpgrade","create_invite",error:"SYNC_AUTH_FAILED");
            Act("ProviderUpgrade","revoke_member",new Map{{"memberId","absent"}},error:"SYNC_AUTH_FAILED");
            Check(requests==http,"Missing relay credentials stop all administration before issuing any request");
            using (File.Open(config,FileMode.Open,FileAccess.Read,FileShare.None))
                Check(!CanSyncOffline(root,keyA),"A locked configuration cannot interrupt the offline scheduler");
            foreach (var invalid in new[]{"{broken","{}", "{\"version\":2,\"accounts\":{}}"})
            {
                File.WriteAllText(config,invalid,Utf8);
                Check(!CanSyncOffline(root,keyA) && File.ReadAllText(config,Utf8)==invalid,
                    "An unreadable configuration cannot trigger offline work or be silently rewritten");
            }
        }
    }
