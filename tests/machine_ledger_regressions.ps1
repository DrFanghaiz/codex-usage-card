# Synthetic logs only. Each phase runs in a new process against the previous phase's ledger.
[CmdletBinding()]
param([string]$CompilerPath)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$modules = Get-HelperModuleBody LocalUsage,LocalUsageIndex,LocalUsageScanner,LedgerSqlite,MachineLedger
$code = (Get-HelperUsings) + "public static class MachineLedgerTests {" +
    $modules.Replace('AppDomain.CurrentDomain.BaseDirectory', 'TestIndexDirectory') +
    (Get-HelperModuleSection JsonHelpers 'Value readers') + @'
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();
    private static string TestIndexDirectory, home, sessions;
    private static readonly DateTimeOffset Start = new DateTimeOffset(2026,12,19,15,37,0,TimeSpan.Zero);
    private static readonly DateTimeOffset Now = Start.AddMinutes(22);
    private static readonly long A = Start.AddDays(3).ToUnixTimeSeconds(), B = Start.AddDays(5).ToUnixTimeSeconds();
    private static readonly string KeyA = AccountFingerprint("fixture-a"), KeyB = AccountFingerprint("fixture-b");
    private static int checks;

    private static void Expect(long actual, long expected, string name)
    {
        if (actual != expected) throw new Exception(name + ": expected " + expected + ", got " + actual);
        checks++;
    }
    private static string Line(string type, int second, object payload)
    {
        return Json.Serialize(new {type=type, timestamp=Start.AddSeconds(second).ToString("o"), payload=payload}) + "\n";
    }
    private static string Meta(string id, string owner="fixture-a", bool scoped=true, string provider="openai")
    {
        var data = new Map { {"id",id}, {"model_provider",provider}, {"account_scoped",scoped} };
        if (owner!=null) data.Add("creator_account_id",owner);
        return Line("session_meta",0,data);
    }
    private static object Tokens(int input, int cached=0, int output=0)
    {
        return new {input_tokens=input,cached_input_tokens=cached,output_tokens=output,total_tokens=input+output};
    }
    private static string Point(int second, object total, object last, long reset=0, string plan="pro")
    {
        var limits = new Map { {"limit_id","codex"}, {"plan_type",plan} };
        if (reset>0) limits.Add("secondary",new {used_percent=6,window_minutes=10080,resets_at=reset});
        return Line("event_msg",second,new {type="token_count",info=new {total_token_usage=total,last_token_usage=last},
            rate_limits=plan==null ? null : limits});
    }
    private static string Anchor(string key, int second, long reset,string segment="fixture",int percent=6)
    {
        var dir = Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"account-usage-history",
            key.TrimEnd('=').Replace('+','-').Replace('/','_')));
        var at = Start.AddSeconds(second);
        var path = Path.Combine(dir.FullName,at.ToString("yyyy-MM-dd")+".jsonl");
        File.AppendAllText(path,Json.Serialize(new {at=at.ToString("o"),used=percent,reset=reset,segment=segment})+"\n");
        return path;
    }
    private static void Scan()
    {
        if (!LocalUsage.Prewarm(home,false)) throw new Exception("Ledger scan failed");
    }
    private static Map Read(string key)
    {
        return LocalUsage.Read(home,"2026-12-19","2026-12-19",Now,localOnly:key==null,
            timeZone:"Asia/Shanghai",accountKey:key);
    }
    private static long Sum(Map view, string counter="totalTokens")
    {
        return ((List<Map>)view["models"]).Sum(row=>Convert.ToInt64(row[counter]));
    }
    private static long Synced(string key)
    {
        return ((List<long[]>)LocalUsage.ReadSyncBuckets(home,Now,key)["buckets"]).Sum(row=>row[2]+row[6]);
    }
    private static void Verify(long machine, long a, long b)
    {
        Expect(Sum(Read(null)),machine,"Machine total");
        Expect(Sum(Read(KeyB)),b,"B total");
        Expect(Sum(Read(KeyA)),a,"A total");
        Expect(Synced(KeyA),a,"Only confirmed A usage may sync");
        Expect(Synced(KeyB),b,"Only confirmed B usage may sync");
        Expect(Sum(Read(null)),machine,"Machine total after account changes");
    }
    private static LocalUsage.SyncEvidence Proof(string key)
    {
        LocalUsage.SyncEvidence proof = null;
        LocalUsage.ReadSyncBuckets(home,Now,key,capture:e=>proof=e);
        return proof;
    }

    // Keep a subscription, an explicit API request and an unclassified request in
    // one counter stream. Only the first 37 out of 79 tokens can ever be assigned.
    private static void Evidence(string phase)
    {
        var file = Path.Combine(sessions,"late.jsonl");
        if (phase=="future")
        {
            File.WriteAllText(file,Meta("late")+Point(30,Tokens(37),Tokens(37),A)+
                Point(31,Tokens(56),Tokens(19),A,"api")+Point(32,Tokens(79),Tokens(23),0,null));
            Anchor(KeyA,60,A);
            Scan();
            Verify(79,0,0);
            Expect(Convert.ToInt64(Read(null)["eventCount"]),3,"Machine kept all three origins");
            Expect(Proof(KeyA).Checkpoint.Length,0,"Creator and future evidence cannot authorize an earlier call");
            File.Delete(file);
            return;
        }
        if (File.Exists(file)) throw new Exception("Late evidence must work without the original log");
        if (phase=="recover")
        {
            var history = Anchor(KeyA,20,A);
            Scan();
            Verify(79,37,0);
            var first = Proof(KeyA);
            Expect(first.Checkpoint.Length,32,"Only the official call gained an account");

            // Correct the ownership of the authenticated samples while the log
            // remains absent. The old account must have an exact transfer proof.
            File.Delete(history);
            Anchor(KeyB,20,A); Anchor(KeyB,60,A);
            Scan();
            Verify(79,0,37);
            var former = Proof(KeyA);
            Expect(former.Checkpoint.Length,0,"Old account no longer publishes the transferred event");
            Expect(former.Reassigned.Count,1,"One proof for the removed event");
            if (!former.Covers(first.Checkpoint,Start) || Proof(KeyB).Checkpoint!=first.Checkpoint)
                throw new Exception("The transferred event did not reconcile with the old checkpoint");
            checks++;
            return;
        }
        Scan();
        Verify(79,0,37);
        var transferred = Proof(KeyB).Checkpoint;
        if (!Proof(KeyA).Covers(transferred,Start)) throw new Exception("Lost transfer proof on restart");
        checks++;
        Anchor(KeyA,90,A);
        Scan();
        Verify(79,0,0);
        Expect(Proof(KeyA).Reassigned.Count,0,"Conflicting evidence invalidates prior transfer proof");
        if (Proof(KeyB).Covers(transferred,Start)) throw new Exception("Uncertain ownership cannot authorize a remote deletion");
        checks++;
    }

    private static void Recovery()
    {
        Anchor(KeyA,0,A); Anchor(KeyA,80,A);
        var file=Path.Combine(sessions,"bounds.jsonl");
        string turn=Line("event_msg",2,new {type="task_started",root_turn_id="bounded",turn_id="bounded"});
        File.WriteAllText(file,Meta("bounds")+turn+Point(10,Tokens(100),Tokens(100),A)+Point(20,Tokens(160),Tokens(60),A+1));
        Scan();
        Verify(160,100,0);
        var rev=Proof(KeyA).LedgerRevision;
        File.AppendAllText(file,Point(30,Tokens(200),Tokens(40),A));
        using (var locked=File.Open(file,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            bool failed=false;
            try { Scan(); } catch (IOException) { failed=true; }
            Expect(failed ? 1:0,1,"Locked log not ignored");
            Expect(Sum(Read(null)),160,"Previous revision still readable");
            failed=false;
            try { Proof(KeyA); } catch (IOException) { failed=true; }
            Expect(failed ? 1:0,1,"Incomplete scan blocks snapshot replacement");
        }
        Scan();
        Verify(200,200,0);
        bool stale=false;
        try { LocalUsage.CheckLedgerUpload(home,KeyA,rev,false); } catch (IOException) { stale=true; }
        Expect(stale ? 1:0,1,"An older snapshot cannot overwrite a revision");
        LocalUsage.CheckLedgerUpload(home,KeyA,rev,true);
        Expect((long)LocalUsage.LedgerSummary(home)["ChangedSlots"],1,"Later change survives earlier ack");
        var reply=LocalUsage.Read(home,"2026-12-19","2026-12-19",Now,turnIds:new[]{"bounded"},accountKey:KeyA);
        Expect(Sum(((List<Map>)reply["turns"]).Single()),200,"Turn query returns confirmed amount");
        File.AppendAllText(file,Point(40,Tokens(250),Tokens(50),B));
        Anchor(KeyA,32,A);
        Anchor(KeyB,35,B);
        Scan();
        Verify(250,140,0);
        Anchor(KeyB,60,B);
        Scan();
        Verify(250,140,50);
    }
    private static void Switch(string phase)
    {
        var file = Path.Combine(sessions,"ongoing.jsonl");
        var next = Point(240,Tokens(35),Tokens(7),A);
        if (phase=="initial")
        {
            Anchor(KeyA,0,A); Anchor(KeyA,60,A);
            Anchor(KeyB,80,B); Anchor(KeyB,120,B);
            Anchor(KeyA,140,A); Anchor(KeyA,300,A);
            File.WriteAllText(file,Meta("ongoing")+Point(30,Tokens(10),Tokens(10),A)+
                Point(100,Tokens(23),Tokens(13),B,"plus")+Point(150,Tokens(28),Tokens(5),A));
            File.WriteAllText(Path.Combine(sessions,"unknown.jsonl"),Meta("unknown",null)+Point(25,Tokens(17),Tokens(17)));
            File.WriteAllText(Path.Combine(sessions,"blocked.jsonl"),Meta("blocked","fixture-a",false)+Point(35,Tokens(19),Tokens(19),A));
            File.WriteAllText(Path.Combine(sessions,"api.jsonl"),Meta("api")+Point(36,Tokens(20),Tokens(20),0,"api"));
            File.WriteAllText(Path.Combine(sessions,"other.jsonl"),Meta("other","fixture-a",true,"thirdparty")+Point(38,Tokens(23),Tokens(23),A));
            File.WriteAllText(Path.Combine(sessions,"unproved.jsonl"),Meta("unproved")+Point(39,Tokens(29),Tokens(29),0,null));
            Scan();
            Verify(136,15,13);
            File.AppendAllText(file,next.Substring(0,next.Length/2));
            Scan();
            Verify(136,15,13);
        }
        if (phase=="resume")
        {
            File.AppendAllText(file,next.Substring(next.Length/2));
            Scan();
            Verify(143,22,13);
            var archive = Directory.CreateDirectory(Path.Combine(home,"archived_sessions"));
            File.Copy(file,Path.Combine(archive.FullName,"copy.jsonl"));
            Scan();
            Verify(143,22,13);
            File.Delete(file);
            File.Delete(Path.Combine(archive.FullName,"copy.jsonl"));
        }
        if (phase=="removed")
        {
            Scan();
            Verify(143,22,13);
            Scan();
            Verify(143,22,13);
            var other = Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"other-home"));
            home = other.FullName;
            Directory.CreateDirectory(Path.Combine(home,"sessions"));
            Scan();
            Verify(0,0,0);
        }
    }

    // Use synthetic per-call deltas to exercise a multi-model thread. The old
    // session has no creator and the zero-delta compaction snapshot has no limits.
    private static void LegacyThread(string phase)
    {
        var file = Path.Combine(sessions,"legacy.jsonl");
        var turn = Line("event_msg",2,new {type="task_started",root_turn_id="legacy-turn",turn_id="legacy-turn"});
        if (phase=="head")
        {
            File.WriteAllText(file,Meta("legacy",null)+Point(1,Tokens(0),Tokens(0),0,null)+turn+
                Line("token_usage_record",32,new {thread_id="legacy",root_turn_id="legacy-turn",response_id="compressed",
                    model="gpt-6.1-terra",usage=Tokens(400000,12000,700)})+Line("compacted",32,new {})+
                Point(33,Tokens(0),Tokens(0),0,null));
            Scan();
            Verify(400700,0,0);
            return;
        }
        if (phase=="tail")
        {
            for (int t=0;t<=1200;t+=60) Anchor(KeyA,t,A);
            int input=0,cached=0,output=0,second=39;
            var parent = new StringBuilder();
            Action<string,int,int,int,int> calls = (model,count,i,c,o)=>{
                parent.Append(Line("turn_context",second,new {model=model}));
                for(int n=count;n>0;n--)
                {
                    int x=i/n,y=c/n,z=o/n;
                    i-=x; c-=y; o-=z;
                    input+=x; cached+=y; output+=z;
                    parent.Append(Point(second,Tokens(input,cached,output),Tokens(x,y,z),A));
                    second+=13;
                }
            };
            calls("gpt-6.1-terra",15,720000,660000,3600);
            calls("gpt-6.2-astra",6,450000,390000,840);
            calls("gpt-6.3-astra",54,5600000,5500000,13000);
            Expect(input+output,6787440,"legacy raw 75-call fixture before compaction and guardian");
            File.AppendAllText(file,parent.ToString());
            var child = Line("session_meta",348,new {id="guardian",parent_thread_id="legacy",model_provider="openai",
                creator_account_id="fixture-a",source=new {subagent="guardian"}})+
                Line("event_msg",349,new {type="task_started",root_turn_id="legacy-turn",turn_id="review"})+
                Line("turn_context",350,new {model="codex-auto-review"})+
                Point(353,Tokens(38000,22000,120),Tokens(38000,22000,120),A)+
                Point(560,Tokens(76000,44000,240),Tokens(38000,22000,120),A)+
                Point(783,Tokens(114000,66000,360),Tokens(38000,22000,120),A);
            File.WriteAllText(Path.Combine(sessions,"guardian.jsonl"),child);
        }
        Scan();
        Verify(7302500,7302500,0);
        var machine = Read(null);
        Expect(Convert.ToInt64(machine["eventCount"]),79,"legacy call count including compaction");
        Expect(Sum(machine,"inputTokens"),7284000,"legacy input");
        Expect(Sum(machine,"cachedInputTokens"),6628000,"legacy cached");
        Expect(Sum(machine,"outputTokens"),18500,"legacy output");
    }
    private static void GapEvidence()
    {
        Anchor(KeyA,0,A,"early",5);
        string day=Anchor(KeyA,60,A,"late",7);
        File.WriteAllText(Path.Combine(sessions,"same.jsonl"),Meta("same")+Point(30,Tokens(12),Tokens(12),A));
        File.WriteAllText(Path.Combine(sessions,"wrong.jsonl"),Meta("wrong","fixture-b")+Point(30,Tokens(34),Tokens(34),A));
        File.WriteAllText(Path.Combine(sessions,"missing.jsonl"),Meta("missing",null)+Point(30,Tokens(56),Tokens(56),A));
        Scan();
        Verify(102,12,0);
        Anchor(KeyA,120,A,"late",7);
        using (var locked=File.Open(day,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            bool failed=false;
            try { Scan(); } catch (IOException) { failed=true; }
            Expect(failed ? 1:0,1,"Unreadable authentication history stops scanning");
            Expect(Sum(Read(null)),102,"A history lock preserves machine usage");
            failed=false;
            try { Proof(KeyA); } catch (IOException) { failed=true; }
            Expect(failed ? 1:0,1,"Unreadable history blocks uploads across reads");
        }
        // Withdraw only the corroborating percentage. The login, timestamps
        // and exact deadlines stay unchanged.
        File.Delete(day);
        Anchor(KeyA,0,A,"early",1); Anchor(KeyA,60,A,"late",4);
        Scan();
        Verify(102,0,0);
        // One continuous authenticated run can directly identify the switch.
        Anchor(KeyA,40,A,"early",6);
        Scan();
        Verify(102,102,0);

        // A restart splits a long turn. A call on each side of the break
        // cannot bracket the unknown deadline. Two in the new run can.
        Anchor(KeyA,100,A,"late",7);
        var file=Path.Combine(sessions,"split-turn.jsonl");
        string turn=Line("event_msg",2,new {type="task_started",root_turn_id="long",turn_id="long"});
        File.WriteAllText(file,Meta("split-turn")+turn+Point(15,Tokens(10),Tokens(10),A)+
            Point(65,Tokens(30),Tokens(20),A+1)+Point(70,Tokens(60),Tokens(30),A));
        Scan();
        Verify(162,142,0);
        File.AppendAllText(file,Point(75,Tokens(100),Tokens(40),A+1)+Point(80,Tokens(150),Tokens(50),A));
        Scan();
        Verify(252,232,0);
    }

    private static partial class LocalUsage
    {
        public static void CheckImportedTail(string file)
        {
            var page=new Log{FileId=PathId(file),FileKey=file,Neutral=true};
            Update(new FileInfo(file),page);
            var created=page.Created;
            page.Created=DateTime.MinValue;
            var prefix=LedgerBytes(page);
            page=LedgerPage(page.FileId,prefix,null);
            page.Created=created;
            var repaired=LedgerPage(page.FileId,prefix,LedgerBytes(page,suffix:true));
            Expect(repaired.Entries.Count,page.Entries.Count,"Metadata-only import preserves every event");
            Expect(repaired.BaseEntries,0,"Repair rewrites a full page on the next append");
            page.Offset--;
            try { LedgerPage(page.FileId,prefix,LedgerBytes(page,suffix:true)); }
            catch (InvalidDataException) { checks++; return; }
            throw new Exception("A truncated import must not be joined");
        }
        public static void SimulatePriorRules(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
                db.Exec("UPDATE meta SET rules=10; UPDATE events SET owner=NULL,reason='no-confirmation'");
        }
        public static long LedgerRulesVersion(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("SELECT rules FROM meta"))
                return r.Step() ? r.Int(0) : 0;
        }
        public static void SimulateRules12SparsePage(string root)
        {
            // Rule 12 had neither an Entry nor origin evidence on this gap.
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                Log page;
                using (var row=db.Prepare("SELECT id,frame FROM observations"))
                {
                    if (!row.Step()) throw new Exception("Missing sparse ledger page");
                    page=ReadFrame(row.Text(0),row.Blob(1));
                }
                Expect(page.Entries.Count,0,"Cumulative-only page has no individual charge");
                page.Issues.Single().Excluded=false;
                using (var update=db.Prepare("UPDATE observations SET frame=? WHERE id=?"))
                    update.Run(LedgerBytes(page),page.FileId);
                db.Exec("UPDATE meta SET rules=12; UPDATE gaps SET scope=NULL");
            }
        }
        public static void SimulateRules13LegacyBaseline(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                var pages=new List<Log>();
                using (var row=db.Prepare("SELECT id,frame FROM observations"))
                    while (row.Step()) pages.Add(ReadFrame(row.Text(0),row.Blob(1)));
                using (var update=db.Prepare("UPDATE observations SET frame=? WHERE id=?"))
                foreach (var page in pages)
                {
                    page.BaselineRecords=null;
                    foreach (var entry in page.Entries) entry.ResponseAt=0;
                    foreach (var s in page.Snapshots) s.ZeroOrigin=0;
                    update.Run(LedgerBytes(page),page.FileId);
                }
                db.Exec("UPDATE meta SET rules=13; UPDATE gaps SET at=0");
            }
        }
        public static void SimulateRules14OpenLateAuth(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                // Rule 14 kept BaselineRecords/ZeroOrigin in observations, but failed
                // to narrow late-auth gaps and stored sources.firstAt at issue.At.
                db.Exec("UPDATE meta SET rules=14; UPDATE sources SET firstAt=lastAt");
                var rows=new List<Tuple<long,byte[]>>();
                using (var r=db.Prepare("SELECT rowid,payload FROM gaps"))
                    while (r.Step()) rows.Add(Tuple.Create(r.Int(0),r.Blob(1)));
                using (var update=db.Prepare("UPDATE gaps SET at=0,payload=? WHERE rowid=?"))
                foreach (var row in rows)
                {
                    Issue issue=null;
                    using (var reader=new BinaryReader(new MemoryStream(row.Item2,false)))
                        new IndexCodec(reader){LedgerFrame=true}.Field(ref issue);
                    if (issue==null || issue.Code!="BASELINE_MISSING") continue;
                    issue.Since=null;
                    update.Run(LedgerBytes(issue:issue),row.Item1);
                }
            }
        }
        public static void SimulateRules11UnboundedGap(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                db.Exec("UPDATE meta SET rules=11");
                var rows=new List<Tuple<long,byte[]>>();
                using (var r=db.Prepare("SELECT rowid,payload FROM gaps"))
                    while (r.Step()) rows.Add(Tuple.Create(r.Int(0),r.Blob(1)));
                using (var update=db.Prepare("UPDATE gaps SET at=0,payload=? WHERE rowid=?"))
                foreach (var row in rows)
                {
                    Issue issue=null;
                    using (var reader=new BinaryReader(new MemoryStream(row.Item2,false)))
                        new IndexCodec(reader){LedgerFrame=true}.Field(ref issue);
                    if (issue==null || issue.Code!="BASELINE_MISSING") continue;
                    issue.Since=null;
                    update.Run(LedgerBytes(issue:issue),row.Item1);
                }
            }
        }
    }
    private static void GuardianEvidence()
    {
        Anchor(KeyA,0,A,"start");
        Anchor(KeyA,60,A,"restart");
        Anchor(KeyA,120,A,"restart-again");
        Anchor(KeyA,150,A+1,"restart-again");
        var task=Line("event_msg",2,new {type="task_started",root_turn_id="parent-turn",turn_id="parent-turn"});
        var parent=Meta("old",null)+Point(1,Tokens(0),Tokens(0),0,null)+task+
            Point(10,Tokens(10),Tokens(10),A)+Point(40,Tokens(30),Tokens(20),A+1)+
            Point(50,Tokens(70),Tokens(40),A+2)+Point(80,Tokens(150),Tokens(80),A);
        var legacy=Path.Combine(sessions,"old.jsonl");
        File.WriteAllText(legacy,parent);
        LocalUsage.CheckImportedTail(legacy);
        Scan();
        Verify(150,0,0);

        var child=Path.Combine(sessions,"guardian.jsonl");
        var meta=Line("session_meta",20,new {id="review-child",parent_thread_id="old",creator_account_id="fixture-a",
            model_provider="openai",source=new {subagent=new {other="guardian"}}});
        var own=Line("event_msg",21,new {type="task_started",root_turn_id="parent-turn",turn_id="review"});
        var limit=Line("event_msg",22,new {type="token_count",info=(object)null,rate_limits=new {
            limit_id="codex",plan_type="pro",secondary=new {used_percent=6,window_minutes=10080,resets_at=A+1}}});
        var proof=meta+own+limit;
        foreach (var wrong in new[]{proof.Replace("parent-turn","other"),proof.Replace("old","other"),
            proof.Replace("fixture-a","fixture-b"),proof.Replace("percent\":6","percent\":7"),
            proof.Replace((A+1).ToString(),(A+2).ToString()),proof+own.Replace("parent-turn","other"),
            meta+limit+own.Replace(Start.AddSeconds(21).ToString("o"),Start.AddSeconds(23).ToString("o")),
            proof+Point(27,Tokens(0),Tokens(0),0,"api")})
        {
            File.WriteAllText(child,wrong);
            Scan();
            Verify(150,0,0);
        }
        File.WriteAllText(child,proof);
        Scan();
        Verify(150,30,0); // Unknown reset and the same root in another break stay pending.
        var stamps=Proof(KeyA).Checkpoint;
        LocalUsage.SimulatePriorRules(home);
        File.Delete(legacy);
        Scan();
        Verify(150,30,0);
        Expect(Proof(KeyA).Checkpoint==stamps?1:0,1,"Reprojection retains original event receipts");

        var sibling=Path.Combine(sessions,"second.jsonl");
        File.WriteAllText(sibling,proof.Replace("review-child","sibling").Replace("fixture-a","fixture-b"));
        Scan();
        Verify(150,0,0);
        File.WriteAllText(sibling,proof.Replace("review-child","sibling").Replace("parent-turn","other"));
        Scan();
        Verify(150,30,0);
        File.AppendAllText(child,own.Replace("parent-turn","unrelated"));
        Scan();
        Verify(150,0,0);
    }

    private static void Boundaries()
    {
        var path=Path.Combine(sessions,"split.jsonl");
        Anchor(KeyA,0,A,"first");
        Anchor(KeyA,80,A,"after-restart",5);
        File.WriteAllText(path,Meta("same")+Point(30,Tokens(100),Tokens(100),A));
        Scan();
        Verify(100,0,0);
        Expect(LocalUsage.PendingObservation(home,Start.AddSeconds(90)),Start.AddSeconds(30).UtcTicks,"New pending activity requests sampling");
        Expect(LocalUsage.PendingObservation(home,Now),0,"History backfill does not wake the sampler");
        Anchor(KeyA,50,A,"first");
        Scan();
        Verify(100,100,0);
        Expect(LocalUsage.PendingObservation(home,Start.AddSeconds(90)),0,"Confirmed reading needs no retry");
        Anchor(KeyA,700,A,"after-restart");
        for(int i=1;i<=131;i++)
        {
            File.AppendAllText(path,Point(100+i,Tokens(100+2*i),Tokens(2),A));
            Scan();
            if (i==1 || i==127 || i==128 || i==131) Verify(100+2*i,100+2*i,0);
        }
        var last=Proof(KeyA);
        File.WriteAllText(path,Meta("replacement")+Point(401,Tokens(9),Tokens(9),A));
        Scan();
        Verify(9,9,0);
        Expect(Proof(KeyA).Covers(last.Checkpoint,Start)?1:0,0,"Replacement cannot authorize deleting an old tail");
        File.AppendAllText(path,Point(402,Tokens(16),Tokens(7),0,"api"));
        Scan();
        Verify(16,9,0);
        // A turn completed in a later tail must appear complete after reading
        // both the original page and its incremental observations.
        string start=Line("event_msg",410,new {type="task_started",root_turn_id="finish",turn_id="finish"});
        File.AppendAllText(path,start+Point(411,Tokens(25),Tokens(9),A));
        Scan();
        File.AppendAllText(path,Line("event_msg",412,new {type="task_complete",root_turn_id="finish",turn_id="finish"}));
        Scan();
        var reply=LocalUsage.Read(home,"2026-12-19","2026-12-19",Now,turnIds:new[]{"finish"},accountKey:KeyA);
        var turn=((List<Map>)reply["turns"]).Single();
        Expect(Sum(turn),9,"Verified turn includes tail");
        Expect((string)turn["status"]=="complete"?1:0,1,"Complete status persisted in tail");
    }
    private static void CrossPageBaseline()
    {
        Anchor(KeyA,0,A,"base");
        Anchor(KeyA,1200,A,"base");
        foreach (var source in new[]{"api","apikey","unknown","missing-file"})
        {
            var sparse=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"sparse-"+source,"sessions"));
            var path=Path.Combine(sparse.FullName,"page.jsonl");
            var folder=sparse.Parent.FullName;
            File.WriteAllText(path,Meta("sparse")+Point(600,Tokens(150),null,0,
                source=="unknown" ? null : source=="missing-file" ? "api" : source));
            File.SetLastWriteTimeUtc(path,DateTime.UtcNow.AddMinutes(-2));
            if (!LocalUsage.Prewarm(folder,false)) throw new Exception("Sparse scan failed");
            LocalUsage.SimulateRules12SparsePage(folder);
            if (source=="missing-file") File.Delete(path);
            for (int pass=0;pass<2;pass++)
            {
                if (!LocalUsage.Prewarm(folder,false)) throw new Exception("Sparse upgrade failed");
                var reply=LocalUsage.ReadSyncBuckets(folder,Now,KeyA);
                Expect(((string[])reply["partialDays"]).Length,source=="api" || source=="apikey" ? 0 : 91,
                    "Require positive evidence to exclude a rule 12 gap on " + source);
                Expect(LocalUsage.LedgerRulesVersion(folder),15,"Sparse page upgrade");
            }
        }
        var tailPath=Path.Combine(sessions,"tail.jsonl");
        var earlierPath=Path.Combine(sessions,"earlier.jsonl");
        var middlePath=Path.Combine(sessions,"middle.jsonl");
        var conflictPath=Path.Combine(sessions,"conflict.jsonl");
        // 1. Unbounded BASELINE_MISSING alone (even with session_meta timestamp and task_started) stays 91-day conservative.
        var task=Line("event_msg",100,new {type="task_started",root_turn_id="rt-base",turn_id="rt-base"});
        File.WriteAllText(tailPath,Meta("chain-1")+task+Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        Scan();
        Verify(110,110,0);
        var s1=LocalUsage.ReadSyncBuckets(home,Now,KeyA);
        var midnight=new DateTimeOffset(Start.UtcDateTime.Date,TimeSpan.Zero);
        var prefix=Enumerable.Range(0,(int)(Start.AddSeconds(960)-midnight).TotalMinutes/5+1)
            .Select(i=>midnight.AddMinutes(i*5).ToUnixTimeSeconds()).ToArray();
        Expect(((string[])s1["partialDays"]).Length,91,"Unbounded ledger BASELINE_MISSING stays conservative across 91 days");
        Expect(((long[])s1["gapSlots"]).SequenceEqual(prefix)?1:0,1,"Keep the full unknown prefix through the last affected slot (s1)");

        // 2. Late non-overlapping predecessor bounds BASELINE_MISSING without fabricating missing tokens.
        File.WriteAllText(earlierPath,Meta("chain-1")+Point(600,Tokens(500,100,20),Tokens(500,100,20),A));
        Scan();
        Verify(630,630,0);
        var s2=LocalUsage.ReadSyncBuckets(home,Now,KeyA);
        var expectedSlots=new[]{
            Start.AddSeconds(600).ToUnixTimeSeconds()/300*300,
            Start.AddSeconds(900).ToUnixTimeSeconds()/300*300,
            Start.AddSeconds(960).ToUnixTimeSeconds()/300*300
        }.Distinct().OrderBy(x=>x).ToArray();
        Expect(((string[])s2["partialDays"]).Length,1,"Late predecessor narrows partialDays to affected UTC date");
        Expect(s2.ContainsKey("gapSlots") && ((long[])s2["gapSlots"]).SequenceEqual(expectedSlots)?1:0,1,
            "Late predecessor emits exact intersecting UTC 5-minute gapSlots");

        // 3. Upgrade stored observations without rescanning files from disk.
        File.Delete(earlierPath);
        File.Delete(tailPath);
        LocalUsage.SimulateRules11UnboundedGap(home);
        var beforeUpgrade=LocalUsage.ReadSyncBuckets(home,Now,KeyA);
        Expect(((string[])beforeUpgrade["partialDays"]).Length,91,"Simulated RulesVersion 11 gap is initially unbounded");
        Scan();
        Expect(LocalUsage.LedgerRulesVersion(home),15,"Ledger upgrades RulesVersion from 11 to 15");
        var afterUpgrade=LocalUsage.ReadSyncBuckets(home,Now,KeyA);
        Expect(((string[])afterUpgrade["partialDays"]).Length,1,"Reprojection bounds gap from stored ledger observations");
        Expect(afterUpgrade.ContainsKey("gapSlots") && ((long[])afterUpgrade["gapSlots"]).SequenceEqual(expectedSlots)?1:0,1,
            "Reprojection restores exact gapSlots without source files on disk");

        // 4. Late exact predecessor resolves BASELINE_MISSING completely.
        File.WriteAllText(middlePath,Meta("chain-1")+Point(780,Tokens(900,180,40),Tokens(400,80,20),A));
        Scan();
        Verify(1050,1050,0);
        var s4=LocalUsage.ReadSyncBuckets(home,Now,KeyA);
        Expect(((string[])s4["partialDays"]).Length,0,"Late exact predecessor clears partialDays");
        Expect(s4.ContainsKey("gapSlots")?1:0,0,"Late exact predecessor clears gapSlots");

        // 5. Conflicting page withdraws recovered baseline and Since bound.
        File.WriteAllText(conflictPath,Meta("chain-1")+Point(780,Tokens(905,180,40),Tokens(5,0,0),A));
        Scan();
        var s5=LocalUsage.ReadSyncBuckets(home,Now,KeyA);
        Expect(((string[])s5["partialDays"]).Length,91,"Equal-time conflicting page withdraws baseline recovery and Since");
        Expect(((long[])s5["gapSlots"]).SequenceEqual(prefix)?1:0,1,"Keep the full unknown prefix through the last affected slot (s5)");

        // Overwrite conflict with a reset before tail -> still stays conservative.
        File.WriteAllText(conflictPath,Meta("chain-1")+Point(660,Tokens(950,180,40),Tokens(950,180,40),A)+
            Point(720,Tokens(200,40,10),Tokens(200,40,10),A));
        Scan();
        var sReset=LocalUsage.ReadSyncBuckets(home,Now,KeyA);
        Expect(((string[])sReset["partialDays"]).Length,91,"Counter reset on same thread prevents bounding BASELINE_MISSING");
        Expect(((long[])sReset["gapSlots"]).SequenceEqual(prefix)?1:0,1,"Keep the full unknown prefix through the last affected slot (sReset)");

        // 6. Unverified account_scoped:false pages in MachineLedger must not match null==null.
        var unscopedHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"unscoped-home")).FullName;
        var unscopedSessions=Directory.CreateDirectory(Path.Combine(unscopedHome,"sessions")).FullName;
        File.WriteAllText(Path.Combine(unscopedSessions,"u1.jsonl"),Meta("u-thread",null,false)+Point(600,Tokens(500,100,20),Tokens(500,100,20),A));
        File.WriteAllText(Path.Combine(unscopedSessions,"u2.jsonl"),Meta("u-thread",null,false)+Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        if (!LocalUsage.Prewarm(unscopedHome,false)) throw new Exception("Unscoped ledger scan failed");
        var sUnscoped=LocalUsage.ReadSyncBuckets(unscopedHome,Now,KeyA);
        Expect(((string[])sUnscoped["partialDays"]).Length,91,"Unverified account_scoped:false pages cannot bound BASELINE_MISSING in MachineLedger");
        Expect(((long[])sUnscoped["gapSlots"]).SequenceEqual(prefix)?1:0,1,"Keep the full unknown prefix through the last affected slot (sUnscoped)");

        // The implied previous counter has 120 cached tokens but only 90 inputs.
        // Keep the old overlap protection without using that counter as proof.
        var invalid=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"invalid-baseline","sessions"));
        File.WriteAllText(Path.Combine(invalid.FullName,"a.jsonl"),Meta("invalid")+Point(600,Tokens(130,120),Tokens(130,120),A));
        File.WriteAllText(Path.Combine(invalid.FullName,"b.jsonl"),Meta("invalid")+Point(960,Tokens(150,130),Tokens(60,10),A));
        if (!LocalUsage.Prewarm(invalid.Parent.FullName,false)) throw new Exception("Invalid baseline scan failed");
        var invalidSync=LocalUsage.ReadSyncBuckets(invalid.Parent.FullName,Now,KeyA);
        Expect(((List<long[]>)invalidSync["buckets"]).Sum(row=>row[2]+row[6]),130,
            "An inconsistent cached count cannot reintroduce overlapping usage");
        Expect(((string[])invalidSync["partialDays"]).Length,91,"An impossible prior counter cannot narrow the gap");

        // Both endpoints authenticate to A. A short switch entirely between the
        // two pages can still invalidate the link, even on a history-only refresh.
        var between=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"between-pages","sessions"));
        File.WriteAllText(Path.Combine(between.FullName,"a.jsonl"),Meta("between")+Point(600,Tokens(100),Tokens(100),A));
        File.WriteAllText(Path.Combine(between.FullName,"b.jsonl"),Meta("between")+Point(960,Tokens(150),Tokens(20),A));
        Anchor(KeyA,630,A,"base");
        Anchor(KeyA,660,A,"restart");
        Anchor(KeyA,900,A,"restart");
        Anchor(KeyA,930,A,"base");
        var priorHistory=Anchor(KeyB,20,B,"other");
        Action<int> checkDates=expected=>{
            if (!LocalUsage.Prewarm(between.Parent.FullName,false)) throw new Exception("Inter-page login change scan failed");
            var reply=LocalUsage.ReadSyncBuckets(between.Parent.FullName,Now,KeyA);
            Expect(((string[])reply["partialDays"]).Length,expected,"Recheck account changes between two pages");
        };
        Anchor(KeyA,40,A,"base");
        checkDates(1);
        var savedHistory=File.ReadAllText(priorHistory);
        Anchor(KeyB,720,B,"other");
        Anchor(KeyB,780,B,"other");
        checkDates(91);
        File.WriteAllText(Path.Combine(between.FullName,"b.jsonl"),Meta("between")+Point(960,Tokens(150),Tokens(60),A));
        checkDates(91);
        var untrusted=LocalUsage.ReadSyncBuckets(between.Parent.FullName,Now,KeyA);
        Expect(((List<long[]>)untrusted["buckets"]).Sum(row=>row[2]+row[6]),100,
            "An intervening login must not allow an overlapping last response");
        File.WriteAllText(Path.Combine(between.FullName,"b.jsonl"),Meta("between")+Point(960,Tokens(150),Tokens(20),A));
        File.WriteAllText(priorHistory,savedHistory);
        checkDates(1);

        // 7. Cross-account switch on same creator_account_id must not bound BASELINE_MISSING.
        var switchHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"switch-baseline-home")).FullName;
        var switchSessions=Directory.CreateDirectory(Path.Combine(switchHome,"sessions")).FullName;
        // Re-anchor: KeyB active during [500, 700], KeyA active during [800, 1200]
        foreach (var dir in Directory.GetDirectories(Path.Combine(TestIndexDirectory,"account-usage-history")))
            foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
        Anchor(KeyB,500,B,"b-run");
        Anchor(KeyB,700,B,"b-run");
        Anchor(KeyA,800,A,"a-run");
        Anchor(KeyA,1200,A,"a-run");
        File.WriteAllText(Path.Combine(switchSessions,"sw1.jsonl"),Meta("sw-thread","fixture-a")+Point(600,Tokens(500,100,20),Tokens(500,100,20),B));
        File.WriteAllText(Path.Combine(switchSessions,"sw2.jsonl"),Meta("sw-thread","fixture-a")+Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        if (!LocalUsage.Prewarm(switchHome,false)) throw new Exception("Switch ledger scan failed");
        var sSwitch=LocalUsage.ReadSyncBuckets(switchHome,Now,KeyA);
        Expect(((string[])sSwitch["partialDays"]).Length,91,"Predecessor authenticated to another account cannot bound BASELINE_MISSING");
        Expect(((long[])sSwitch["gapSlots"]).SequenceEqual(prefix)?1:0,1,"Keep the full unknown prefix through the last affected slot (sSwitch)");

        // 8. Ledger token_usage_record prefix reconciliation, verified 0/0/0 zero-point, and rules 13->14 upgrade reprojection.
        var recHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"rec-baseline-home")).FullName;
        var recSessions=Directory.CreateDirectory(Path.Combine(recHome,"sessions")).FullName;
        foreach (var dir in Directory.GetDirectories(Path.Combine(TestIndexDirectory,"account-usage-history")))
            foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
        Anchor(KeyA,0,A,"rec-run");
        Anchor(KeyA,1200,A,"rec-run");
        Func<int,string,string,string,object,string> recLine=(sec,th,rt,resp,usage)=>
            Line("token_usage_record",sec,new {thread_id=th,root_turn_id=rt,response_id=resp,model="gpt-6.3-astra",usage=usage});
        var recBPath=Path.Combine(recSessions,"rec-b.jsonl");
        File.WriteAllText(recBPath,Meta("rec-th","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-1",turn_id="rt-1"})+
            recLine(600,"rec-th","rt-1","ledger-r1",Tokens(500,100,20))+
            recLine(780,"rec-th","rt-1","ledger-r2",Tokens(400,80,20))+
            recLine(959,"rec-th","rt-1","ledger-r3",Tokens(100,20,10))+
            Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        if (!LocalUsage.Prewarm(recHome,false)) throw new Exception("Ledger rec scan failed");
        var sRec=LocalUsage.ReadSyncBuckets(recHome,Now,KeyA);
        Expect(((string[])sRec["partialDays"]).Length,1,"Ledger exact token_usage_record prefix narrows gap to affected day");
        Expect(((List<long[]>)sRec["buckets"]).Sum(r=>r[2]+r[6]),110,"Ledger counts only confirmed final response once");
        // Add page A with confirmed ledger-r1 and ledger-r2 on a different thread (linked by response_id!).
        var recAPath=Path.Combine(recSessions,"rec-a.jsonl");
        File.WriteAllText(recAPath,Meta("rec-th-orig","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-1",turn_id="rt-1"})+
            recLine(600,"rec-th-orig","rt-1","ledger-r1",Tokens(500,100,20))+
            Point(601,Tokens(500,100,20),Tokens(500,100,20),A)+
            recLine(780,"rec-th-orig","rt-1","ledger-r2",Tokens(400,80,20))+
            Point(781,Tokens(900,180,40),Tokens(400,80,20),A));
        if (!LocalUsage.Prewarm(recHome,false)) throw new Exception("Ledger cross-response scan failed");
        var sRecCleared=LocalUsage.ReadSyncBuckets(recHome,Now,KeyA);
        Expect(((string[])sRecCleared["partialDays"]).Length,0,"Ledger cross-file response_id link eliminates BASELINE_MISSING");
        Expect(((List<long[]>)sRecCleared["buckets"]).Sum(r=>r[2]+r[6]),1050,"Ledger counts r1+r2+r3 once with zero double-counting");

        // Mixed API + Pro response_id must NOT clear the subscription gap.
        File.WriteAllText(recAPath,Meta("rec-th-orig","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-1",turn_id="rt-1"})+
            recLine(600,"rec-th-orig","rt-1","ledger-r1",Tokens(500,100,20))+
            Point(601,Tokens(500,100,20),Tokens(500,100,20),0,"api")+
            recLine(780,"rec-th-orig","rt-1","ledger-r2",Tokens(400,80,20))+
            Point(781,Tokens(900,180,40),Tokens(400,80,20),A));
        if (!LocalUsage.Prewarm(recHome,false)) throw new Exception("Ledger mixed-origin response scan failed");
        var sRecMixed=LocalUsage.ReadSyncBuckets(recHome,Now,KeyA);
        Expect(((string[])sRecMixed["partialDays"]).Length,1,"Mixed API+Pro response_id prefix stays protected instead of clearing");

        // Verified 0/0/0 zero-point in ledger narrows gap to 1 day.
        var zeroHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"zero-baseline-home")).FullName;
        var zeroSessions=Directory.CreateDirectory(Path.Combine(zeroHome,"sessions")).FullName;
        File.WriteAllText(Path.Combine(zeroSessions,"z-a.jsonl"),Meta("z-th","fixture-a")+Point(600,Tokens(0,0,0),Tokens(0,0,0),A));
        File.WriteAllText(Path.Combine(zeroSessions,"z-b.jsonl"),Meta("z-th","fixture-a")+Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        if (!LocalUsage.Prewarm(zeroHome,false)) throw new Exception("Ledger zero-point scan failed");
        var sZero=LocalUsage.ReadSyncBuckets(zeroHome,Now,KeyA);
        Expect(((string[])sZero["partialDays"]).Length,1,"Ledger verified 0/0/0 zero-point narrows gap to 1 day");

        // 9. Rules 13->14 upgrade: re-reads original log on disk to narrow gap; keeps conservative 91-day protection if log is missing.
        foreach (bool keepFile in new[]{true,false})
        {
            var upgHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"upg13-"+(keepFile?"present":"missing"))).FullName;
            var upgSessions=Directory.CreateDirectory(Path.Combine(upgHome,"sessions")).FullName;
            var upgFile=Path.Combine(upgSessions,"rec.jsonl");
            File.WriteAllText(upgFile,Meta("upg-th","fixture-a")+
                Line("event_msg",595,new {type="task_started",root_turn_id="rt-u",turn_id="rt-u"})+
                recLine(600,"upg-th","rt-u","upg-r1",Tokens(500,100,20))+
                recLine(780,"upg-th","rt-u","upg-r2",Tokens(400,80,20))+
                recLine(959,"upg-th","rt-u","upg-r3",Tokens(100,20,10))+
                Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
            File.SetLastWriteTimeUtc(upgFile,DateTime.UtcNow.AddMinutes(-2));
            if (!LocalUsage.Prewarm(upgHome,false)) throw new Exception("Upgrade seed scan failed");
            LocalUsage.SimulateRules13LegacyBaseline(upgHome);
            string detached=Path.Combine(upgHome,"detached");
            if (!keepFile) File.Move(upgFile,detached);
            if (!LocalUsage.Prewarm(upgHome,false)) throw new Exception("Upgrade 13->14 scan failed");
            Expect(LocalUsage.LedgerRulesVersion(upgHome),15,"Upgraded ledger to RulesVersion 15");
            var sUpg=LocalUsage.ReadSyncBuckets(upgHome,Now,KeyA);
            Expect(((string[])sUpg["partialDays"]).Length,keepFile ? 1 : 91,
                keepFile ? "Rules 13->15 upgrade re-reads original log and narrows gap" :
                "Rules 13->15 upgrade preserves conservative 91-day protection when original log is absent");
            if (!keepFile)
            {
                // An archive may return with identical size, creation and modification times.
                File.Move(detached,upgFile);
                if (!LocalUsage.Prewarm(upgHome,false)) throw new Exception("Restored upgrade log scan failed");
                var restored=LocalUsage.ReadSyncBuckets(upgHome,Now,KeyA);
                Expect(((string[])restored["partialDays"]).Length,1,"Reproject a missing-at-upgrade log on its first return");
            }
        }

        // 10. Rules 14->15 upgrade: narrows late-auth gaps from both present and missing-on-disk Rule 14 frames,
        // refreshes sources.firstAt so a later history-only account switch revokes the bound, and re-reads on return.
        foreach (var dir in Directory.GetDirectories(Path.Combine(TestIndexDirectory,"account-usage-history")))
            foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
        Anchor(KeyA,700,A,"late-14");
        Anchor(KeyA,1200,A,"late-14");
        foreach (bool keepFile in new[]{true,false})
        {
            var u14Home=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"upg14-"+(keepFile?"present":"missing"))).FullName;
            var u14Sessions=Directory.CreateDirectory(Path.Combine(u14Home,"sessions")).FullName;
            var u14File=Path.Combine(u14Sessions,"rec14.jsonl");
            File.WriteAllText(u14File,Meta("u14-th","fixture-a")+
                Line("event_msg",595,new {type="task_started",root_turn_id="rt-14",turn_id="rt-14"})+
                recLine(600,"u14-th","rt-14","u14-r1",Tokens(500,100,20))+
                recLine(780,"u14-th","rt-14","u14-r2",Tokens(400,80,20))+
                recLine(959,"u14-th","rt-14","u14-r3",Tokens(100,20,10))+
                Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
            File.SetLastWriteTimeUtc(u14File,DateTime.UtcNow.AddMinutes(-2));
            if (!LocalUsage.Prewarm(u14Home,false)) throw new Exception("Rules 14 seed scan failed");
            LocalUsage.SimulateRules14OpenLateAuth(u14Home);
            var before14=LocalUsage.ReadSyncBuckets(u14Home,Now,KeyA);
            Expect(((string[])before14["partialDays"]).Length,91,"Simulated Rule 14 late-auth gap is initially unbounded");
            string detached=Path.Combine(u14Home,"detached14");
            if (!keepFile) File.Move(u14File,detached);
            if (!LocalUsage.Prewarm(u14Home,false)) throw new Exception("Rules 14->15 upgrade failed");
            Expect(LocalUsage.LedgerRulesVersion(u14Home),15,"Upgraded ledger from RulesVersion 14 to 15");
            var after14=LocalUsage.ReadSyncBuckets(u14Home,Now,KeyA);
            Expect(((string[])after14["partialDays"]).Length,1,"Rules 14->15 narrows late-auth gap ("+(keepFile?"present":"missing")+")");
            Expect(((List<long[]>)after14["buckets"]).Sum(r=>r[2]+r[6]),110,"Rules 14->15 preserves confirmed final response only");
            // A later history-only account switch inside [600, 960] must invalidate sources.firstAt and revoke back to 91 days.
            string switchFile=Anchor(KeyB,720,B,"b-switch");
            Anchor(KeyB,740,B,"b-switch");
            if (!LocalUsage.Prewarm(u14Home,false)) throw new Exception("Rules 14->15 history switch scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(u14Home,Now,KeyA)["partialDays"]).Length,91,
                "History-only account switch after 14->15 upgrade revokes bounded gap ("+(keepFile?"present":"missing")+")");
            File.Delete(switchFile);
            if (!keepFile) File.Move(detached,u14File);
            if (!LocalUsage.Prewarm(u14Home,false)) throw new Exception("Rules 14->15 recovery scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(u14Home,Now,KeyA)["partialDays"]).Length,1,
                "Removing switch and returning file restores 1-day bound ("+(keepFile?"present":"missing")+")");
        }

        // 11. Separated time, attribution, and reconciliation across all four time-proof mechanisms.
        // 11a. Cross-page predecessor & exact predecessor & verified 0/0/0 zero-point under late auth (700s and 1100s).
        foreach (int authStart in new[]{700,1100})
        {
            foreach (var dir in Directory.GetDirectories(Path.Combine(TestIndexDirectory,"account-usage-history")))
                foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
            Anchor(KeyA,authStart,A,"late-cp");
            Anchor(KeyA,1200,A,"late-cp");
            long expectedTokens=authStart==700 ? 110 : 0;

            var cpHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"late-cp-"+authStart)).FullName;
            var cpSessions=Directory.CreateDirectory(Path.Combine(cpHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(cpSessions,"p1.jsonl"),Meta("cp-th","fixture-a")+Point(600,Tokens(500,100,20),Tokens(500,100,20),A));
            File.WriteAllText(Path.Combine(cpSessions,"p2.jsonl"),Meta("cp-th","fixture-a")+Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
            if (!LocalUsage.Prewarm(cpHome,false)) throw new Exception("Late cross-page scan failed");
            var cpRes=LocalUsage.ReadSyncBuckets(cpHome,Now,KeyA);
            Expect(((string[])cpRes["partialDays"]).Length,1,"Late-auth cross-page predecessor narrows time bound ("+authStart+")");
            Expect(((List<long[]>)cpRes["buckets"]).Sum(r=>r[2]+r[6]),expectedTokens,"Late-auth cross-page never books unauthenticated predecessor ("+authStart+")");

            // Exact predecessor under late auth must NOT clear BASELINE_MISSING or count the unauthenticated predecessor.
            File.WriteAllText(Path.Combine(cpSessions,"p1.jsonl"),Meta("cp-th","fixture-a")+Point(600,Tokens(900,180,40),Tokens(900,180,40),A));
            if (!LocalUsage.Prewarm(cpHome,false)) throw new Exception("Late exact cross-page scan failed");
            var cpExact=LocalUsage.ReadSyncBuckets(cpHome,Now,KeyA);
            Expect(((string[])cpExact["partialDays"]).Length,1,"Unauthenticated exact predecessor keeps BASELINE_MISSING protected ("+authStart+")");
            Expect(((List<long[]>)cpExact["buckets"]).Sum(r=>r[2]+r[6]),expectedTokens,"Unauthenticated exact predecessor does not book usage ("+authStart+")");

            // Verified 0/0/0 zero-point under late auth narrows time bound; unconfirmed/API 0/0/0 stays 91 days.
            var zHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"late-zero-"+authStart)).FullName;
            var zSessions=Directory.CreateDirectory(Path.Combine(zHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(zSessions,"z1.jsonl"),Meta("lz-th","fixture-a")+Point(600,Tokens(0,0,0),Tokens(0,0,0),A));
            File.WriteAllText(Path.Combine(zSessions,"z2.jsonl"),Meta("lz-th","fixture-a")+Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
            if (!LocalUsage.Prewarm(zHome,false)) throw new Exception("Late zero-point scan failed");
            var zRes=LocalUsage.ReadSyncBuckets(zHome,Now,KeyA);
            Expect(((string[])zRes["partialDays"]).Length,1,"Late-auth verified 0/0/0 zero-point narrows time bound ("+authStart+")");
            Expect(((List<long[]>)zRes["buckets"]).Sum(r=>r[2]+r[6]),expectedTokens,"Late-auth verified 0/0/0 books only authenticated final response ("+authStart+")");

            foreach (var badZeroPlan in new[]{(string)null,"api"})
            {
                File.WriteAllText(Path.Combine(zSessions,"z1.jsonl"),Meta("lz-th","fixture-a")+Point(600,Tokens(0,0,0),Tokens(0,0,0),0,badZeroPlan));
                if (!LocalUsage.Prewarm(zHome,false)) throw new Exception("Bad zero-point scan failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(zHome,Now,KeyA)["partialDays"]).Length,91,
                    "Unconfirmed or API 0/0/0 zero-point stays 91-day conservative ("+(badZeroPlan??"null")+")");
            }

            // Legacy session (no creator_account_id) with complete BaselineRecords narrows time bound without guessing/clearing.
            var legHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"late-legacy-"+authStart)).FullName;
            var legSessions=Directory.CreateDirectory(Path.Combine(legHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(legSessions,"leg.jsonl"),Meta("leg-th",null,true)+
                Line("event_msg",595,new {type="task_started",root_turn_id="rt-l",turn_id="rt-l"})+
                recLine(600,"leg-th","rt-l","leg-r1",Tokens(500,100,20))+
                recLine(780,"leg-th","rt-l","leg-r2",Tokens(400,80,20))+
                recLine(959,"leg-th","rt-l","leg-r3",Tokens(100,20,10))+
                Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
            if (!LocalUsage.Prewarm(legHome,false)) throw new Exception("Late legacy scan failed");
            var legRes=LocalUsage.ReadSyncBuckets(legHome,Now,KeyA);
            Expect(((string[])legRes["partialDays"]).Length,1,"Legacy session BaselineRecords narrows time bound ("+authStart+")");
            Expect(((List<long[]>)legRes["buckets"]).Sum(r=>r[2]+r[6]),expectedTokens,"Legacy session attribution stays independently gated ("+authStart+")");
        }

        // 11b. Discontinuous auth (restart/segment break on same account), fresh-start continuation Page A -> Page B,
        // and conservative rejections (account_scoped:false, subagent, parent, unknown source, same-timestamp bound).
        foreach (var dir in Directory.GetDirectories(Path.Combine(TestIndexDirectory,"account-usage-history")))
            foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
        Anchor(KeyA,0,A,"seg-1",1);
        Anchor(KeyA,650,A,"seg-1",1);
        Anchor(KeyA,800,A,"seg-2",4);
        Anchor(KeyA,1200,A,"seg-2",4);
        var brkHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"discontinuous-auth")).FullName;
        var brkSessions=Directory.CreateDirectory(Path.Combine(brkHome,"sessions")).FullName;
        var brkTail=Path.Combine(brkSessions,"brk-tail.jsonl");
        File.WriteAllText(brkTail,Meta("brk-th","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-b",turn_id="rt-b"})+
            recLine(600,"brk-th","rt-b","brk-r1",Tokens(500,100,20))+
            recLine(720,"brk-th","rt-b","brk-r2",Tokens(400,80,20))+
            recLine(959,"brk-th","rt-b","brk-r3",Tokens(100,20,10))+
            Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        if (!LocalUsage.Prewarm(brkHome,false)) throw new Exception("Discontinuous auth scan failed");
        var brkRes=LocalUsage.ReadSyncBuckets(brkHome,Now,KeyA);
        Expect(((string[])brkRes["partialDays"]).Length,1,"Restart break preserves independent BaselineRecords time bound");
        Expect(((List<long[]>)brkRes["buckets"]).Sum(r=>r[2]+r[6]),110,"Restart break counts only authenticated final response");

        // Fresh-start Page A (proven by BaselineRecords) bounds continuation Page B without clearing either gap.
        var brkNext=Path.Combine(brkSessions,"brk-next.jsonl");
        File.WriteAllText(brkNext,Meta("brk-th","fixture-a")+Point(1100,Tokens(1200,240,60),Tokens(50,10,5),A));
        if (!LocalUsage.Prewarm(brkHome,false)) throw new Exception("Fresh-start continuation scan failed");
        var brkCont=LocalUsage.ReadSyncBuckets(brkHome,Now,KeyA);
        Expect(((string[])brkCont["partialDays"]).Length,1,"BaselineRecords fresh-start Page A bounds continuation Page B");
        Expect(((List<long[]>)brkCont["buckets"]).Sum(r=>r[2]+r[6]),165,"Both pages count only their independently authenticated last responses");

        // If a cross-file head reconciles r1 (authenticated in seg-1) but r2 (a new turn inside the break) is unauthenticated,
        // BASELINE_MISSING must stay protected and r2 must NOT be booked.
        File.WriteAllText(brkTail,Meta("brk-th","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-b",turn_id="rt-b"})+
            recLine(600,"brk-th","rt-b","brk-r1",Tokens(500,100,20))+
            Line("event_msg",605,new {type="task_complete",root_turn_id="rt-b",turn_id="rt-b"})+
            Line("event_msg",715,new {type="task_started",root_turn_id="rt-b2",turn_id="rt-b2"})+
            recLine(720,"brk-th","rt-b2","brk-r2",Tokens(400,80,20))+
            recLine(959,"brk-th","rt-b2","brk-r3",Tokens(100,20,10))+
            Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        var brkHead=Path.Combine(brkSessions,"brk-head.jsonl");
        File.WriteAllText(brkHead,Meta("brk-orig","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-b",turn_id="rt-b"})+
            recLine(600,"brk-orig","rt-b","brk-r1",Tokens(500,100,20))+
            Point(601,Tokens(500,100,20),Tokens(500,100,20),A)+
            Line("event_msg",605,new {type="task_complete",root_turn_id="rt-b",turn_id="rt-b"})+
            Line("event_msg",715,new {type="task_started",root_turn_id="rt-b2",turn_id="rt-b2"})+
            recLine(720,"brk-orig","rt-b2","brk-r2",Tokens(400,80,20))+
            Point(721,Tokens(900,180,40),Tokens(400,80,20),A));
        if (!LocalUsage.Prewarm(brkHome,false)) throw new Exception("Discontinuous head scan failed");
        var brkPartial=LocalUsage.ReadSyncBuckets(brkHome,Now,KeyA);
        Expect(((string[])brkPartial["partialDays"]).Length,1,"Unauthenticated r2 in restart break keeps gap protected");
        Expect(((List<long[]>)brkPartial["buckets"]).Sum(r=>r[2]+r[6]),685,"Authenticated r1 + tail r3 + next last count; unauthenticated r2 stays excluded");

        // Even when r1 is authenticated in seg-1 and r2/r3 are authenticated in seg-2,
        // the segment break prevents Stage 2 from clearing BASELINE_MISSING while Stage 1 stays bounded to 1 day.
        var brkSplitHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"discontinuous-clear")).FullName;
        var brkSplitSessions=Directory.CreateDirectory(Path.Combine(brkSplitHome,"sessions")).FullName;
        File.WriteAllText(Path.Combine(brkSplitSessions,"brk-tail.jsonl"),Meta("brk-th2","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-b",turn_id="rt-b"})+
            recLine(600,"brk-th2","rt-b","brk2-r1",Tokens(500,100,20))+
            recLine(820,"brk-th2","rt-b","brk2-r2",Tokens(400,80,20))+
            recLine(959,"brk-th2","rt-b","brk2-r3",Tokens(100,20,10))+
            Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        File.WriteAllText(Path.Combine(brkSplitSessions,"brk-head.jsonl"),Meta("brk-orig2","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-b",turn_id="rt-b"})+
            recLine(600,"brk-orig2","rt-b","brk2-r1",Tokens(500,100,20))+
            Point(601,Tokens(500,100,20),Tokens(500,100,20),A)+
            recLine(820,"brk-orig2","rt-b","brk2-r2",Tokens(400,80,20))+
            Point(821,Tokens(900,180,40),Tokens(400,80,20),A));
        if (!LocalUsage.Prewarm(brkSplitHome,false)) throw new Exception("Cross-segment bounded reconcile scan failed");
        var brkStillProtected=LocalUsage.ReadSyncBuckets(brkSplitHome,Now,KeyA);
        Expect(((string[])brkStillProtected["partialDays"]).Length,1,"Segment break blocks Stage 2 clearing while preserving Stage 1 1-day bound");
        Expect(((List<long[]>)brkStillProtected["buckets"]).Sum(r=>r[2]+r[6]),1050,"Each independently authenticated response counts once");

        // Same-second conflict (KeyA and KeyB both recorded at 720s) revokes both BaselineRecords and cross-page time bounds back to 91 days.
        Anchor(KeyA,720,A,"seg-1",1);
        Anchor(KeyB,720,B,"other-b",1);
        if (!LocalUsage.Prewarm(brkSplitHome,false)) throw new Exception("Same-second conflict scan failed");
        Expect(((string[])LocalUsage.ReadSyncBuckets(brkSplitHome,Now,KeyA)["partialDays"]).Length,91,
            "Same-second auth conflict inside [r1, issue] revokes Stage 1 time bound to 91 days");

        var ssHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"same-sec-cross-page")).FullName;
        var ssSessions=Directory.CreateDirectory(Path.Combine(ssHome,"sessions")).FullName;
        File.WriteAllText(Path.Combine(ssSessions,"a.jsonl"),Meta("ss-th","fixture-a")+Point(600,Tokens(500,100,20),Tokens(500,100,20),A));
        File.WriteAllText(Path.Combine(ssSessions,"b.jsonl"),Meta("ss-th","fixture-a")+Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        if (!LocalUsage.Prewarm(ssHome,false)) throw new Exception("Same-second cross-page conflict scan failed");
        Expect(((string[])LocalUsage.ReadSyncBuckets(ssHome,Now,KeyA)["partialDays"]).Length,91,
            "Same-second auth conflict inside cross-page [prior, issue] stays 91-day conservative");

        // Restoring one uninterrupted segment clears BASELINE_MISSING completely.
        foreach (var dir in Directory.GetDirectories(Path.Combine(TestIndexDirectory,"account-usage-history")))
            foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
        Anchor(KeyA,0,A,"continuous");
        Anchor(KeyA,1200,A,"continuous");
        if (!LocalUsage.Prewarm(brkSplitHome,false)) throw new Exception("Continuous segment clear scan failed");
        var brkCleared=LocalUsage.ReadSyncBuckets(brkSplitHome,Now,KeyA);
        Expect(((string[])brkCleared["partialDays"]).Length,0,"Continuous authenticated segment clears BASELINE_MISSING");
        Expect(((List<long[]>)brkCleared["buckets"]).Sum(r=>r[2]+r[6]),1050,"All three responses count once after continuous auth");

        // Rule 13 missing rec-head (ResponseAt==0) alongside present rec-tail: Stage 1 narrows to 1 day,
        // Stage 2 must NOT clear until rec-head returns on disk and is rescanned with ResponseAt.
        var missHeadHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"upg13-missing-head")).FullName;
        var missHeadSessions=Directory.CreateDirectory(Path.Combine(missHeadHome,"sessions")).FullName;
        var mhHead=Path.Combine(missHeadSessions,"head.jsonl");
        var mhTail=Path.Combine(missHeadSessions,"tail.jsonl");
        File.WriteAllText(mhHead,Meta("mh-orig","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-mh",turn_id="rt-mh"})+
            recLine(600,"mh-orig","rt-mh","mh-r1",Tokens(500,100,20))+
            Point(601,Tokens(500,100,20),Tokens(500,100,20),A)+
            recLine(820,"mh-orig","rt-mh","mh-r2",Tokens(400,80,20))+
            Point(821,Tokens(900,180,40),Tokens(400,80,20),A));
        File.WriteAllText(mhTail,Meta("mh-th","fixture-a")+
            Line("event_msg",595,new {type="task_started",root_turn_id="rt-mh",turn_id="rt-mh"})+
            recLine(600,"mh-th","rt-mh","mh-r1",Tokens(500,100,20))+
            recLine(820,"mh-th","rt-mh","mh-r2",Tokens(400,80,20))+
            recLine(959,"mh-th","rt-mh","mh-r3",Tokens(100,20,10))+
            Point(960,Tokens(1000,200,50),Tokens(100,20,10),A));
        File.SetLastWriteTimeUtc(mhHead,DateTime.UtcNow.AddMinutes(-2));
        File.SetLastWriteTimeUtc(mhTail,DateTime.UtcNow.AddMinutes(-2));
        // Seed with a segment break so the ledger contains a real gap row before simulating Rule 13.
        Anchor(KeyA,700,A,"mh-split");
        if (!LocalUsage.Prewarm(missHeadHome,false)) throw new Exception("Missing-head seed scan failed");
        foreach (var dir in Directory.GetDirectories(Path.Combine(TestIndexDirectory,"account-usage-history")))
            foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
        Anchor(KeyA,0,A,"continuous");
        Anchor(KeyA,1200,A,"continuous");
        LocalUsage.SimulateRules13LegacyBaseline(missHeadHome);
        string mhDetached=Path.Combine(missHeadHome,"detached-head");
        File.Move(mhHead,mhDetached);
        if (!LocalUsage.Prewarm(missHeadHome,false)) throw new Exception("Missing-head 13->15 upgrade failed");
        Expect(((string[])LocalUsage.ReadSyncBuckets(missHeadHome,Now,KeyA)["partialDays"]).Length,1,
            "Rule 13 missing head lacking ResponseAt narrows via tail Stage 1 without falsely clearing");
        File.Move(mhDetached,mhHead);
        if (!LocalUsage.Prewarm(missHeadHome,false)) throw new Exception("Returned-head scan failed");
        Expect(((string[])LocalUsage.ReadSyncBuckets(missHeadHome,Now,KeyA)["partialDays"]).Length,0,
            "Returning Rule 13 head with identical timestamps rescans ResponseAt and clears gap");

        // Conservative cases: account_scoped:false, unknown source (rate_limits:null), subagent, and parent_thread_id stay 91 days.
        foreach (var kind in new[]{"unscoped","unknown-source","subagent","child-parent","same-instant"})
        {
            var cHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"cons-"+kind)).FullName;
            var cSessions=Directory.CreateDirectory(Path.Combine(cHome,"sessions")).FullName;
            string metaLine=kind=="unscoped" ? Meta("c-th",null,false) :
                kind=="subagent" ? Line("session_meta",0,new {id="c-th",parent_thread_id="p-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",source=new {subagent="review"}}) :
                kind=="child-parent" ? Line("session_meta",0,new {id="c-th",parent_thread_id="p-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"}) :
                Meta("c-th","fixture-a");
            int s1t=kind=="same-instant" ? 960 : 600, s2t=kind=="same-instant" ? 960 : 820, s3t=kind=="same-instant" ? 960 : 959;
            File.WriteAllText(Path.Combine(cSessions,"c.jsonl"),metaLine+
                Line("event_msg",595,new {type="task_started",root_turn_id="rt-c",turn_id="rt-c"})+
                recLine(s1t,"c-th","rt-c","c-r1",Tokens(500,100,20))+
                recLine(s2t,"c-th","rt-c","c-r2",Tokens(400,80,20))+
                recLine(s3t,"c-th","rt-c","c-r3",Tokens(100,20,10))+
                Point(960,Tokens(1000,200,50),Tokens(100,20,10),kind=="unknown-source" ? 0 : A,kind=="unknown-source" ? null : "pro"));
            if (!LocalUsage.Prewarm(cHome,false)) throw new Exception("Conservative scan failed: "+kind);
            var cSync=LocalUsage.ReadSyncBuckets(cHome,Now,KeyA);
            Expect(((string[])cSync["partialDays"]).Length,kind=="same-instant" ? 1 : 91,
                kind=="same-instant" ? "Same-timestamp prefix bounds to 1 day instead of 91-day openUntil" :
                "Conservative rejection stays 91 days: "+kind);
            if (kind=="same-instant")
                Expect(((long[])cSync["gapSlots"]).Length,1,"Same-timestamp prefix emits exactly 1 five-minute slot");
        }
    }
    public static int Main(string[] args)
    {
        LocalUsage.UseLedger=true;
        TestIndexDirectory=Directory.CreateDirectory(Path.Combine(args[0],args[1])).FullName;
        home=Path.Combine(TestIndexDirectory,"home");
        sessions=Directory.CreateDirectory(Path.Combine(home,"sessions")).FullName;
        try
        {
            if (args[1]=="legacy") LegacyThread(args[2]);
            else if (args[1]=="evidence") Evidence(args[2]);
            else if (args[1]=="recovery") Recovery();
            else if (args[1]=="boundary") Boundaries();
            else if (args[1]=="segments") GapEvidence();
            else if (args[1]=="guardian") GuardianEvidence();
            else if (args[1]=="baseline") CrossPageBaseline();
            else Switch(args[2]);
        }
        catch (Exception error)
        {
            Console.Error.WriteLine("{0}: {1}",error.GetType().Name,error.Message);
            return 1;
        }
        Console.WriteLine("{0}/{1}: {2} checks passed",args[1],args[2],checks);
        return 0;
    }
}
'@
$stage = Join-Path ([IO.Path]::GetTempPath()) ('codex-machine-ledger-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $stage -ItemType Directory
try {
    $source = Join-Path $stage 'tests.cs'
    $exe = Join-Path $stage 'tests.exe'
    [IO.File]::WriteAllText($source,$code)
    $compiler = Resolve-RoslynCsc $CompilerPath
    & $compiler /nologo /optimize+ /codepage:65001 /r:System.Web.Extensions.dll /r:System.Management.dll /r:System.Runtime.Serialization.dll "/out:$exe" $source
    if ($LASTEXITCODE -ne 0) { throw 'Machine ledger harness compilation failed' }
    foreach ($phase in 'switch initial','switch resume','switch removed','legacy head','legacy tail','legacy restart',
            'evidence future','evidence recover','evidence conflict','recovery scan','boundary ledger','segments evidence','guardian evidence','baseline ledger') {
        $argv = $phase.Split(' ')
        & $exe $stage @argv
        if ($LASTEXITCODE -ne 0) { throw "Machine ledger phase $phase failed" }
    }
} finally {
    $path = [IO.Path]::GetFullPath($stage)
    if ([IO.Path]::GetDirectoryName($path) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($path) -match '^codex-machine-ledger-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
