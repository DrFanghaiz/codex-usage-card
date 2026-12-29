    private static partial class LocalUsage
    {
        public static void WriteGapCopies(string logs, DateTimeOffset at, bool reverse)
        {
            Check(Prewarm(logs), "Gap copies require a complete ledger");
            var initial=new Issue { Code="BASELINE_MISSING", Before=true, NeedsBaseline=true, Key="same",
                At=at, Missing=500, InitialBalance=true, Day=at.UtcDateTime.Date };
            var bounded=initial.WithSince(at.AddMinutes(-12));
            using (var db=new LedgerDb(LedgerPath(logs)))
            using (var row=db.Prepare("INSERT INTO gaps VALUES (?,?,?,NULL,?)"))
            {
                foreach (var copy in reverse ? new[]{bounded,initial} : new[]{initial,bounded})
                    row.Run("copy",copy.Since.HasValue ? copy.Since.Value.UtcTicks : 0L,at.UtcTicks,LedgerBytes(issue:copy));
                db.Exec("UPDATE meta SET rev=rev+1");
            }
        }
    }

    private static partial class UsageSync
    {
        // A later, proven opening balance cannot mask the hard range
        // attached to another copy of the same cumulative reading.
        public static void CheckGapCopies()
        {
            var end=new DateTimeOffset(2026,12,29,11,1,0,TimeSpan.Zero);
            var before=LocalUsage.UseLedger;
            try
            {
                LocalUsage.UseLedger=true;
                foreach (bool reverse in new[]{false,true})
                {
                    var logs=Directory.CreateDirectory(Path.Combine(baseRoot,"gap-copies-"+reverse)).FullName;
                    LocalUsage.WriteGapCopies(logs,end,reverse);
                    var local=new GapDays();
                    LocalUsage.CalibrationRows(logs,keyA,end.AddHours(-1),end.AddMinutes(1),new LocalUsage.Billing(),local);
                    var quality=new Map();
                    var snapshot=LocalUsage.ReadSyncBuckets(logs,end.AddMinutes(3),keyA,quality:quality);
                    var peer=new GapDays();
                    AddPeerGaps(Json.DeserializeObject(Json.Serialize(snapshot)) as Map,peer);
                    foreach(var gaps in new[]{local,peer})
                    {
                        Check(MissingHardUsage(gaps,end.AddMinutes(-10).UtcTicks,end.AddMinutes(-6).UtcTicks),
                            "One baseline copy hid a real bounded gap in "+(gaps==local ? "local" : "v3"));
                        Check(!MissingHardUsage(gaps,end.AddMinutes(-40).UtcTicks,end.AddMinutes(-30).UtcTicks),
                            "An isolated bounded copy cannot turn the entire prefix into a hard gap");
                    }
                    Check(Count(quality["openBaselineGaps"])==1 && Count(quality["boundedBaselineGaps"])==0 &&
                        Count(quality["openBaselineTokens"])==500, "Duplicate baselines must count only once");
                }
            }
            finally { LocalUsage.ReleaseIdle(); LocalUsage.UseLedger=before; }
        }

        public static void CheckIntervalQuotes()
        {
            const string model="gpt-6.3-astra";
            var midnight=new DateTimeOffset(DateTime.Today.AddDays(-1));
            var cut=midnight.AddHours(7).AddMinutes(32).AddSeconds(39);
            var now=midnight.AddHours(10);
            long oldReset=midnight.AddDays(6).ToUnixTimeSeconds(), reset=cut.AddDays(7).ToUnixTimeSeconds();
            var wasReadOnly=LocalUsage.ReadOnlyIndex;
            LocalUsage.ReadOnlyIndex=true;
            try
            {
                foreach(var plan in new[]{"plus","pro200"})
                {
                    var device="interval-"+plan;
                    var home=Path.Combine(baseRoot,device);
                    var logs=Directory.CreateDirectory(Path.Combine(home,"logs")).FullName;
                    Sample(device,midnight.AddMinutes(17),44,oldReset);
                    Sample(device,cut.AddMinutes(-15),47,oldReset);
                    Sample(device,cut.AddMinutes(7),0,reset);
                    Sample(device,now,5,reset);
                    var dir=Directory.CreateDirectory(Path.Combine(home,"account-calibration",account,plan)).FullName;
                    Func<int,Map> quote=rate=>new Map{{"status","ok"},{"selectedPlan",plan},{"referenceKind","current"},
                        {"apiModels",new Map{{model,rate}}}};
                    Action<string,long,long,int> pin=(name,start,deadline,rate)=>Write(Path.Combine(dir,name+".json"),
                        new Map{{"start",start},{"reset",deadline},{"reference",quote(rate)},{"evidenceVersion",2}});
                    pin("weekly-"+oldReset,oldReset-604800,oldReset,1000);
                    pin("early-"+cut.ToUnixTimeSeconds(),cut.ToUnixTimeSeconds(),reset,2000);
                    var view=new PeerView(home,keyA);
                    Func<DateTimeOffset,DateTimeOffset,LocalUsage.Billing> select=(a,z)=>{
                        var b=new LocalUsage.Billing();
                        var history=LoadBilling(home,keyA,view,b,a,z,now);
                        foreach(var at in new[]{cut.AddMinutes(-2),cut})
                            if(at>=a && at<z) b.PlanEvents.Add(new LocalUsage.Entry { At=at,Model=model,
                                Usage=new LocalUsage.Counts { Input=at<cut ? 300 : 500 } });
                        if(b.PlanEvents.Count!=0) b.FirstIncluded=b.PlanEvents[0].At.UtcTicks;
                        IntervalReference(home,logs,keyA,quote(9000),view,a,z,now,null,b,(bool)history["crossReset"]);
                        b.ApplyPlanWindows();
                        return b;
                    };
                    Func<LocalUsage.Billing,string> parts=b=>String.Join(",",ArrayField(b.Summary,"planSlices").Cast<Map>()
                        .Select(s=>Count(((IEnumerable<Map>)s["models"]).Single()["totalTokens"])+"@"+
                            Count(((Map)((Map)s["reference"])["apiModels"])[model])));
                    var today=select(midnight,now);
                    Check(parts(today)=="300@1000,500@2000",plan+" today must include both original prices: "+parts(today));
                    Check(parts(select(cut,now))=="500@2000" && parts(select(midnight,cut))=="300@1000",
                        "The exact reset belongs to the new cycle only");
                    Check(parts(select(cut.AddMinutes(-5),cut.AddMinutes(5)))==parts(today),
                        "A rolling ten-minute query must also include the earlier price");
                    Check(parts(select(midnight,now))==parts(today),"Repeated reads cannot change either price");
                    Check(!File.Exists(Path.Combine(dir,"rolling-v1.json")),"Opening the panel cannot train a new estimator");
                    var priorPath=Path.Combine(dir,"weekly-"+oldReset+".json");
                    File.Delete(priorPath);
                    var missing=select(midnight,now);
                    Check(parts(missing)=="500@2000" && Count(missing.Summary["unpricedTokens"])==300 &&
                        Str(missing.Summary,"estimateReason")=="quote_missing" &&
                        parts(select(midnight,cut))=="" && Count(select(midnight,cut).Summary["unpricedTokens"])==300,
                        "Missing price is explicit, isolated and never filled by a new catalog");
                    Func<DateTimeOffset,long,int,Map> rates=(at,deadline,rate)=>CycleRates(keyA,null,quote(rate),now,null,
                        at,deadline,new RollingBook(),quote(rate),new HashSet<string>());
                    var oldStart=midnight.AddDays(-1);
                    var prior=rates(oldStart,oldReset,1500);
                    var archive=Path.Combine(dir,"prices-"+oldStart.ToUnixTimeSeconds()+".json");
                    Write(archive,prior);
                    Check(parts(select(midnight,now))=="300@1500,500@2000",
                        "Actual daily prices survive missing training data and an unavailable cycle feed");
                    if (plan=="plus") continue;
                    string switchFile=Path.Combine(Path.GetDirectoryName(dir),"plan-changes.json");
                    Write(switchFile,new[]{new PlanChange{Plan="pro100"},new PlanChange{Plan=plan,At=cut.UtcTicks}});
                    planFile=null;
                    Write(Path.Combine(Path.GetDirectoryName(dir),"pro100",Path.GetFileName(archive)),
                        new Map(prior){["plan"]="pro100"});
                    var switched=select(midnight,now);
                    Check(parts(switched)=="300@1500,500@2000" &&
                        ArrayField(switched.Summary,"planSlices").Cast<Map>().Select(s=>Str(s,"plan")).SequenceEqual(new[]{"pro100",plan}),
                        "A tier switch selects the historical tier as well as the historical price");
                    planFile=null;
                    Write(switchFile,new[]{new PlanChange{Plan=plan}});
                    File.Delete(archive);
                    var cfg=new Map{{"enabled",true},{"memberId","member"},{"groupId","test"},{"role","member"},{"nickname","client"}};
                    SaveConfig(home,account,cfg);
                    prior["owner"]="host"; prior["group"]="test";
                    var latest=rates(cut,reset,2500);
                    latest["owner"]="host"; latest["group"]="test";
                    var joined=WithRateHistory(latest,prior,account,"test","host",now);
                    Check(ArrayField(WithRateHistory(latest,joined,account,"test","host",now),"history").Length==1 &&
                        !WithRateHistory(latest,new Map(prior){["group"]="old"},account,"test","host",now).ContainsKey("history"),
                        "Repeated offers do not duplicate history or import it from another group");
                    var slot=cut.ToUnixTimeSeconds()/300*300;
                    var encrypted=new Map{{"format","codex-bar-sync"},{"v",3},{"accountHash",account},{"memberId","host"},
                        {"nickname","host"},{"models",new[]{model}},{"bucketSeconds",300},{"retentionDays",90},
                        {"phases","000"},{"buckets",new[]{new long[]{slot-300,0,20,0,0,1,0,1,0},
                            new long[]{slot,0,30,0,0,1,0,1,0},new long[]{slot+300,0,40,0,0,1,0,1,0}}},
                        {"partialDays",new string[0]},{"teamRates",joined}};
                    var k=Enumerable.Range(1,32).Select(n=>(byte)n).ToArray();
                    var wire=UploadBody(encrypted,now.ToUnixTimeSeconds(),k,"test","host",null,out bool omitted);
                    var blob=Str(wire,"blob");
                    var peer=Decrypt(blob,k,"test","host",account);
                    Check(!omitted && !peer.ContainsKey("teamRates"),"History never enters the strict v3 core");
                    AttachPaid(peer,blob,Str(wire,"paidBlob"),k,"test","host");
                    peer["relayUpdatedAt"]=now.ToString("o");
                    var cache=new Map{{"ownerMemberId","host"},{"memberId","member"},{"groupId","test"},{"peers",new[]{peer}}};
                    SaveCache(CachePath(home,account),cache);
                    view=new PeerView(home,keyA);
                    var remote=select(midnight,now);
                    Check(parts(remote)=="300@1500,500@2500","Offline member recovers two owner rates from a single v3 receipt: "+parts(remote));
                    var absent=new Map();
                    RetainTeamPrices(absent,peer,account,"test","host",now);
                    var restored=new Map{{"teamRates",latest}};
                    RetainTeamPrices(restored,absent,account,"test","host",now);
                    Check(!absent.ContainsKey("teamRates") && ArrayField((Map)restored["teamRates"],"history").Length==1,
                        "A temporarily omitted attachment retains past prices without advertising a live offer");
                    var foreign=new Map();
                    RetainTeamPrices(foreign,peer,account,"test","new-owner",now);
                    Check(foreign.Count==0,"A different owner cannot inherit a prior member's prices");
                    remote.Summary["included"]=remote.Summary["credits"]=remote.Summary["unknown"]=new Map[0];
                    var empty=new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}};
                    var group=BuildGroupPayload(cfg,cache,empty,midnight,now,billing:remote);
                    var other=(Map)((IEnumerable<Map>)group["members"]).Single(m=>!(bool)m["isLocal"])["billing"];
                    Check(Count(other["boundaryTokens"])==30 && Count(other["unpricedTokens"])==30 &&
                        Str(other,"estimateReason")=="boundary" &&
                        ArrayField(other,"planSlices").Cast<Map>().Select(s=>Count(((IEnumerable<Map>)s["models"]).Single()["totalTokens"]))
                            .SequenceEqual(new long[]{20,40}),"Keep a straddling bucket visible and price both neighboring buckets exactly once");
                    // A peer briefly reported zero at a different deadline before
                    // the first local reading. The disputed cut is inside a bucket
                    // which would otherwise fit entirely in the previous price.
                    peer["accountSamples"]=new object[]{new object[]{slot-360,0L,reset-510}};
                    view=new PeerView(home,keyA);
                    var disputed=select(midnight,now);
                    long bucket=DateTimeOffset.FromUnixTimeSeconds(slot-600).UtcTicks;
                    Check(disputed.PlanWindow(bucket,5*TimeSpan.TicksPerMinute,out bool across)<0 && across &&
                        Str(disputed.Summary,"estimateReason")=="cycle_pending" &&
                        parts(disputed)=="500@2500" && Count(disputed.Summary["unpricedTokens"])==300,
                        "A conflicting reset must not silently extend a price to the later confirmed boundary");
                    peer.Remove("accountSamples");
                    view=new PeerView(home,keyA);
                    Check(select(midnight,now).PlanWindow(bucket,5*TimeSpan.TicksPerMinute)>=0,
                        "Corrected evidence re-enables only the previously disputed interval");
                    // The owner does not broadcast disputed observations. A member
                    // with fewer readings must still respect the owner's price cut.
                    var clipped=new Map(joined) { ["priceWindows"]=new[]{new Map {
                        ["from"]=cut.AddSeconds(5).UtcTicks, ["until"]=DateTimeOffset.FromUnixTimeSeconds(reset).UtcTicks }} };
                    encrypted["teamRates"]=clipped;
                    var restricted=UploadBody(encrypted,now.ToUnixTimeSeconds(),k,"test","host",null,out omitted);
                    AttachPaid(peer,Str(restricted,"blob"),Str(restricted,"paidBlob"),k,"test","host");
                    view=new PeerView(home,keyA);
                    var protectedOpening=select(midnight,now);
                    Check(parts(protectedOpening)=="300@1500" && Count(protectedOpening.Summary["unpricedTokens"])==500 &&
                        protectedOpening.PlanWindow(cut.AddSeconds(5).UtcTicks,1)>=0 &&
                        Str(PreviewReference(home,keyA,quote(9000),cut.UtcTicks,cut.AddSeconds(1).UtcTicks),"basis")=="unverified",
                        "An offline member must not use the owner's price inside a disputed prefix");
                    peer["teamRates"]=latest;
                    view=new PeerView(home,keyA);
                    Check(parts(select(midnight,now))=="500@2500","Legacy offer cannot price a prior cycle");
                }
                Console.WriteLine("PASS cross-cycle prices: Plus, Pro, plan changes, missing history and v3 offline member");
            }
            finally { LocalUsage.ReadOnlyIndex=wasReadOnly; }
        }
    }
