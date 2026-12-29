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
        public static void SimulatePriorRules(string root, int rules=10)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
                db.Exec("UPDATE meta SET rules="+rules+"; UPDATE events SET owner=NULL,reason='no-confirmation'");
        }
        public static int GapDecisions(string root,string kind)
        {
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var q=db.Prepare("SELECT count(*) FROM baseline_diag WHERE kind=? AND length(reason)>0 AND length(attribution)>0").Bind(kind))
            {
                if(!q.Step()) throw new Exception("Missing gap diagnostics");
                return (int)q.Int(0);
            }
        }
        public static long LedgerRulesVersion(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("SELECT rules FROM meta"))
                return r.Step() ? r.Int(0) : 0;
        }
        public static void SimulateRules20Ledger(string root, string stageFile=null)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                db.Exec("BEGIN IMMEDIATE");
                var rows=new List<Tuple<string,byte[],long,long,long>>();
                using (var r=db.Prepare("SELECT s.id,o.frame,s.size,s.created,s.written FROM sources s JOIN observations o USING(id) WHERE s.id NOT LIKE 'g:%'"))
                    while (r.Step()) rows.Add(Tuple.Create(r.Text(0),r.Blob(1),r.Int(2),r.Int(3),r.Int(4)));
                // Strip PageId by writing an extVersion=4 frame (identical to Rule 20 output).
                using (var up=db.Prepare("UPDATE observations SET frame=? WHERE id=?"))
                using (var st=db.Prepare("INSERT OR REPLACE INTO staging VALUES(?,?,?,?,?,?)"))
                foreach (var row in rows)
                {
                    var page=ReadFrame(row.Item1,row.Item2);
                    page.PageId=null;
                    page.FrameExtVersion=4;
                    var v4=LedgerBytes(page);
                    var staged=ReadFrame(row.Item1,v4);
                    if (staged.FrameExtVersion!=4 || staged.LineEnds==null || staged.PageId!=null)
                        throw new Exception("Fixture requires real Rule 20 line positions without a page id");
                    up.Run(v4,row.Item1);
                    if (stageFile!=null && row.Item1==PathId(stageFile))
                        st.Run(row.Item1,row.Item3,row.Item4,row.Item5,0L,v4);
                }
                db.Exec("DELETE FROM tails; DELETE FROM links WHERE link LIKE 'p%'; UPDATE meta SET rules=20;");
                db.Exec("COMMIT");
            }
        }
        public static void SimulateRules22DoubleUuidLedger(string root, string stageFile=null, string[] stripPageIdFiles=null)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                db.Exec("BEGIN IMMEDIATE");
                var stripIds=new HashSet<string>((stripPageIdFiles ?? new string[0]).Select(PathId),StringComparer.Ordinal);
                var rows=new List<Tuple<string,byte[],long,long,long>>();
                using (var r=db.Prepare("SELECT s.id,o.frame,s.size,s.created,s.written FROM sources s JOIN observations o USING(id) WHERE s.id NOT LIKE 'g:%'"))
                    while (r.Step()) rows.Add(Tuple.Create(r.Text(0),r.Blob(1),r.Int(2),r.Int(3),r.Int(4)));
                using (var up=db.Prepare("UPDATE observations SET frame=? WHERE id=?"))
                using (var st=db.Prepare("INSERT OR REPLACE INTO staging VALUES(?,?,?,?,?,?)"))
                foreach (var row in rows)
                {
                    var page=ReadFrame(row.Item1,row.Item2);
                    if (stripIds.Count==0 || stripIds.Contains(row.Item1)) page.PageId=null;
                    page.FrameExtVersion=5;
                    var v5=LedgerBytes(page);
                    var check=ReadFrame(row.Item1,v5);
                    if (check.FrameExtVersion!=5 || check.LineEnds==null)
                        throw new Exception("Fixture requires real Rule 22 extV5 frame with LineEnds");
                    up.Run(v5,row.Item1);
                    if (stageFile!=null && row.Item1==PathId(stageFile))
                        st.Run(row.Item1,row.Item3,row.Item4,row.Item5,0L,v5);
                }
                db.Exec("DELETE FROM tails; DELETE FROM page_aliases; DELETE FROM page_diag; DELETE FROM links WHERE link LIKE 'p%'; UPDATE meta SET rules=22; PRAGMA user_version=0;");
                db.Exec("COMMIT");
            }
        }
        public static void SimulateInterruptedRule23Upgrade(string root, string freshFile, string staleFile)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                db.Exec("BEGIN IMMEDIATE");
                string freshId=PathId(freshFile), staleId=PathId(staleFile);
                using (var r=db.Prepare("SELECT id,size,created,written,frame FROM sources JOIN observations USING(id) WHERE id=?"))
                using (var st=db.Prepare("INSERT OR REPLACE INTO staging VALUES(?,?,?,?,?,?)"))
                {
                    if (!r.Bind(freshId).Step()) throw new Exception("Missing fresh file row");
                    st.Run(r.Text(0),r.Int(1),r.Int(2),r.Int(3),0L,r.Blob(4));
                    if (!r.Bind(staleId).Step()) throw new Exception("Missing stale file row");
                    var stalePage=ReadFrame(staleId,r.Blob(4));
                    stalePage.PageId=null;
                    stalePage.FrameExtVersion=5;
                    st.Run(staleId,r.Int(1),r.Int(2),r.Int(3),-1L,LedgerBytes(stalePage));
                }
                db.Exec("UPDATE meta SET rules=22; PRAGMA user_version=24;");
                db.Exec("COMMIT");
            }
        }
        public static void SimulateLegacyExtV3Source(string root, string filePath, int stripResponseEntryIndex=-1, bool stripRanges=false, string tamperResponse=null, int tamperIndex=-1)
        {
            CloseLedgerQuery();
            string id=PathId(filePath);
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                db.Exec("BEGIN IMMEDIATE");
                Log page;
                using (var r=db.Prepare("SELECT frame FROM observations WHERE id=?").Bind(id))
                {
                    if (!r.Step()) throw new Exception("Missing source observation for legacy extV3 fixture");
                    page=ReadFrame(id,r.Blob(0));
                }
                page.PageId=null;
                page.LineEnds=null;
                page.FrameExtVersion=3;
                if (stripResponseEntryIndex>=0 && stripResponseEntryIndex<page.Entries.Count)
                {
                    page.Entries[stripResponseEntryIndex].Response=null;
                    page.Entries[stripResponseEntryIndex].ResponseAt=0;
                }
                if (tamperResponse!=null && tamperIndex>=0 && tamperIndex<page.Entries.Count)
                {
                    page.Entries[tamperIndex].Response=Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(tamperResponse)));
                }
                if (stripRanges) page.Ranges.Clear();
                var v3=LedgerBytes(page);
                var check=ReadFrame(id,v3);
                if (check.FrameExtVersion!=3 || check.PageId!=null || check.LineEnds!=null)
                    throw new Exception("Legacy extV3 fixture verification failed");
                using (var up=db.Prepare("UPDATE observations SET frame=? WHERE id=?")) up.Run(v3,id);
                using (var uv=db.Prepare("UPDATE sources SET verify=-1 WHERE id=?")) uv.Run(id);
                using (var dl=db.Prepare("DELETE FROM links WHERE id=? AND link LIKE 'p%'")) dl.Run(id);
                db.Exec("DELETE FROM tails; DELETE FROM page_aliases; DELETE FROM page_diag; UPDATE meta SET rules=22; PRAGMA user_version=0;");
                db.Exec("COMMIT");
            }
        }
        public static Tuple<long, byte, string, bool> InspectSourceFrame(string root, string filePath)
        {
            CloseLedgerQuery();
            string id=PathId(filePath);
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("SELECT s.verify,o.frame FROM sources s JOIN observations o USING(id) WHERE s.id=?").Bind(id))
            {
                if (!r.Step()) return null;
                var frame=ReadFrame(id,r.Blob(1));
                return Tuple.Create(r.Int(0),frame.FrameExtVersion,frame.PageId,frame.LineEnds!=null);
            }
        }
        public static long UserVersion(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("PRAGMA user_version"))
                return r.Step() ? r.Int(0) : -1;
        }
        public static int PageAliasCount(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("SELECT count(*) FROM page_aliases"))
                return r.Step() ? (int)r.Int(0) : 0;
        }
        public static long SourceVerify(string root, string filePath,string expectedPage=null)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("SELECT verify,frame FROM sources JOIN observations USING(id) WHERE id=?").Bind(PathId(filePath)))
            {
                if (!r.Step()) return long.MinValue;
                if (expectedPage!=null && ReadFrame(PathId(filePath),r.Blob(1)).PageId!=expectedPage)
                    throw new Exception("A stale staged frame survived the upgrade");
                return r.Int(0);
            }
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
        public static void SimulateRules15Ledger(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
                db.Exec("UPDATE meta SET rules=15");
        }
        public static void SimulateRules17Ledger(string root)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
                db.Exec("UPDATE meta SET rules=17");
        }
        public static void SimulateRules18PaginatedGap(string root, string priorFilePath, DateTimeOffset priorAt, DateTimeOffset issueAt, string eventKey, string session, long missing, string baselineKey, bool stripPriorPositions=false)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root)))
            {
                string family=null;
                using (var r=db.Prepare("SELECT family FROM sources LIMIT 1"))
                    if (r.Step()) family=r.Text(0);
                if (stripPriorPositions && priorFilePath!=null)
                {
                    string priorId=PathId(priorFilePath);
                    Log page=null;
                    using (var row=db.Prepare("SELECT frame FROM observations WHERE id=?").Bind(priorId))
                        if (row.Step()) page=ReadFrame(priorId,row.Blob(0));
                    if (page==null) throw new Exception("Missing prior page frame");
                    page.LineEnds=null;
                    foreach (var s in page.Snapshots) { s.Line=0; s.EndOffset=0; }
                    using (var upd=db.Prepare("UPDATE observations SET frame=? WHERE id=?"))
                        upd.Run(LedgerBytes(page),priorId);
                    // Interrupted old scan: the missing predecessor also has a
                    // staged frame without line positions or a rescan marker.
                    using (var stage=db.Prepare("INSERT INTO staging SELECT id,size,created,written,0,frame FROM sources JOIN observations USING(id) WHERE id=?"))
                        stage.Run(priorId);
                }
                var issue=new Issue { Code="BASELINE_MISSING", Key=eventKey, Day=issueAt.UtcDateTime.Date,
                    At=issueAt, Since=priorAt, Before=true, NeedsBaseline=true, Missing=missing,
                    Session=session, BaselineKey=baselineKey };
                using (var ins=db.Prepare("INSERT INTO gaps VALUES(?,?,?,?,?)"))
                    ins.Run(family,priorAt.UtcTicks,issueAt.UtcTicks,null,LedgerBytes(issue:issue));
                db.Exec("UPDATE meta SET rules=18");
            }
        }
        public static bool EventHasBaseline(string root, string eventKey)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("SELECT payload FROM events WHERE k=?").Bind(eventKey))
            {
                if (!r.Step()) throw new Exception("Missing ledger event: "+eventKey);
                return LedgerEntry(r.Blob(0)).HasBaseline;
            }
        }
        public static bool HasResponse(string root, DateTimeOffset at, string response, int tier)
        {
            CloseLedgerQuery();
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare("SELECT payload,tier FROM events WHERE at=?").Bind(at.UtcTicks))
                return r.Step() && r.Int(1)==tier && LedgerEntry(r.Blob(0)).Response==Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(response)));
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
    private static void IsolatedSourceBeforeAnchor()
    {
        foreach (var variant in new[]{"isolated","same-count","catchup","api","later","wrong-account","counter-conflict","response-match","response-conflict"})
        {
            string id="plain-"+variant;
            var files=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,id,"sessions"));
            var head=Meta(id)+Point(10,Tokens(50),Tokens(50),A)+
                Point(300,Tokens(100),Tokens(variant=="catchup" ? 20 : 50),0,variant=="api" ? "api" : null);
            var anchor=Point(600,Tokens(500),Tokens(400),A);
            if (variant=="response-match" || variant=="response-conflict")
            {
                head+=Line("event_msg",598,new {type="task_started",root_turn_id="anchor",turn_id="anchor"})+
                    Line("token_usage_record",599,new {thread_id=id,root_turn_id="anchor",
                    response_id="anchor-first",model="gpt-6.3-astra",usage=Tokens(400)});
                var copy=variant=="response-match" ? head : head.Replace("anchor-first","anchor-other");
                File.WriteAllText(Path.Combine(files.FullName,"duplicate.jsonl"),copy+anchor);
            }
            head+=anchor;
            if (variant=="later") head+=Point(820,Tokens(700),Tokens(200),0,null);
            File.WriteAllText(Path.Combine(files.FullName,"head.jsonl"),head);
            File.WriteAllText(Path.Combine(files.FullName,"tail.jsonl"),
                Meta(id)+Point(960,Tokens(variant=="same-count" ? 600 : 1000),Tokens(100),A));
            if (variant=="wrong-account" || variant=="counter-conflict")
                File.WriteAllText(Path.Combine(files.FullName,"other.jsonl"),
                    variant=="wrong-account" ? Meta(id,"fixture-b")+Point(300,Tokens(100),Tokens(100),B) :
                    Meta(id)+Point(600,Tokens(510),Tokens(510),A));
            var folder=files.Parent.FullName;
            if (!LocalUsage.Prewarm(folder,false)) throw new Exception("Plain continuation scan failed");
            var quality=new Map();
            var view=LocalUsage.ReadSyncBuckets(folder,Now,KeyA,quality:quality);
            bool narrow=variant=="isolated" || variant=="same-count" || variant=="response-match";
            Expect(Convert.ToInt64(quality["openBaselineGaps"]),narrow ? 0 : 1,
                "An isolated earlier source cannot erase the time bound of a plain continuation: "+variant);
            if (!narrow) continue;
            Expect(Convert.ToInt64(quality["sourceTokens"]),50,"Keep independent earlier unknown source");
            Expect(Convert.ToInt64(quality["boundedBaselineGaps"]),1,"Do not discharge the later baseline");
            Expect(((List<long[]>)view["buckets"]).Sum(r=>r[2]+r[6]),550,"Retain each owned event exactly once");
            var expected=new[]{300,600,960}.Select(sec=>Start.AddSeconds(sec).ToUnixTimeSeconds()/300*300);
            Expect(((long[])view["gapSlots"]).SequenceEqual(expected) ? 1 : 0,1,"Protect unknown slot and exact bounded range");

            // A later copy can contradict just the origin of the isolated event
            // or just the anchor's final response while leaving the totals intact.
            var other=variant=="isolated"
                ? Meta(id)+Point(10,Tokens(50),Tokens(50),A)+Point(300,Tokens(100),Tokens(50),A)
                : Meta(id)+Point(600,Tokens(500),Tokens(500),A);
            File.WriteAllText(Path.Combine(files.FullName,"late-copy.jsonl"),other);
            if (!LocalUsage.Prewarm(folder,false)) throw new Exception("Late conflicting copy scan failed");
            LocalUsage.ReadSyncBuckets(folder,Now,KeyA,quality:quality);
            Expect(Convert.ToInt64(quality["openBaselineGaps"]),1,"Conflicting copy revokes a plain time bound");
        }
    }
    private static void CrossPageBaseline()
    {
        Anchor(KeyA,0,A,"base");
        Anchor(KeyA,1200,A,"base");
        IsolatedSourceBeforeAnchor();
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
                Expect(LocalUsage.LedgerRulesVersion(folder),24,"Sparse page upgrade");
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
        Expect(LocalUsage.GapDecisions(home,"initial")+LocalUsage.GapDecisions(home,"open"),1,"Unbounded baseline must explain its decision");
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
        Expect(LocalUsage.GapDecisions(home,"bounded"),1,"Late anchor explains the bounded gap");
        Expect(LocalUsage.GapDecisions(home,"open")+LocalUsage.GapDecisions(home,"initial"),0,"Old open diagnostics must be removed");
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
        Expect(LocalUsage.LedgerRulesVersion(home),24,"Ledger upgrades RulesVersion from 11 to 24");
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
        Expect(LocalUsage.GapDecisions(home,"bounded"),0,"Resolved gap leaves no stale diagnostics");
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

        // Both endpoints authenticate to A. A short history-only switch entirely between
        // the two pages keeps the independently proven cross-page time bound, protects
        // BOTH A and B via scope=NULL, and still blocks overlap and gap clearing.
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
        checkDates(1);
        var betweenB=LocalUsage.ReadSyncBuckets(between.Parent.FullName,Now,KeyB);
        Expect(((string[])betweenB["partialDays"]).Length,1,"Intervening account B sees bounded cross-page gap via scope=NULL");
        var isolated=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"isolated-switch","sessions"));
        File.WriteAllText(Path.Combine(isolated.FullName,"head.jsonl"),Meta("plain-switch")+
            Point(10,Tokens(50),Tokens(50),A)+Point(300,Tokens(100),Tokens(50),0,null)+
            Point(600,Tokens(500),Tokens(400),A));
        File.WriteAllText(Path.Combine(isolated.FullName,"tail.jsonl"),Meta("plain-switch")+Point(960,Tokens(1000),Tokens(100),A));
        if (!LocalUsage.Prewarm(isolated.Parent.FullName,false)) throw new Exception("Isolated source login switch scan failed");
        var isolatedB=new Map();
        var guarded=LocalUsage.ReadSyncBuckets(isolated.Parent.FullName,Now,KeyB,quality:isolatedB);
        Expect(Convert.ToInt64(isolatedB["boundedBaselineGaps"]),1,"Independent time bound still protects the intervening login");
        Expect(((List<long[]>)guarded["buckets"]).Count,0,"An intervening login cannot acquire the other account's tokens");
        Expect(((List<long[]>)betweenB["buckets"]).Sum(row=>row[2]+row[6]),0,"Intervening account B is not billed A's usage");
        File.WriteAllText(Path.Combine(between.FullName,"b.jsonl"),Meta("between")+Point(960,Tokens(150),Tokens(60),A));
        checkDates(1);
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
            Expect(LocalUsage.LedgerRulesVersion(upgHome),24,"Upgraded ledger to RulesVersion 24");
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
            Expect(LocalUsage.LedgerRulesVersion(u14Home),24,"Upgraded ledger from RulesVersion 14 to 24");
            var after14=LocalUsage.ReadSyncBuckets(u14Home,Now,KeyA);
            Expect(((string[])after14["partialDays"]).Length,1,"Rules 14->16 narrows late-auth gap ("+(keepFile?"present":"missing")+")");
            Expect(((List<long[]>)after14["buckets"]).Sum(r=>r[2]+r[6]),110,"Rules 14->16 preserves confirmed final response only");
            // A later history-only account switch inside [600, 960] triggers reprojection via refreshed sources.firstAt,
            // revoking A's unconfirmed final attribution while keeping the independently proven 1-day bound for both A and B.
            string switchFile=Anchor(KeyB,720,B,"b-switch");
            Anchor(KeyB,740,B,"b-switch");
            if (!LocalUsage.Prewarm(u14Home,false)) throw new Exception("Rules 14->16 history switch scan failed");
            var switchedA=LocalUsage.ReadSyncBuckets(u14Home,Now,KeyA);
            var switchedB=LocalUsage.ReadSyncBuckets(u14Home,Now,KeyB);
            Expect(((string[])switchedA["partialDays"]).Length,1,
                "History-only account switch keeps independently proven 1-day bound for A ("+(keepFile?"present":"missing")+")");
            Expect(((string[])switchedB["partialDays"]).Length,1,
                "History-only account switch protects B via scope=NULL ("+(keepFile?"present":"missing")+")");
            Expect(((List<long[]>)switchedA["buckets"]).Sum(r=>r[2]+r[6]),0,
                "History-only account switch revokes unconfirmed final attribution for A ("+(keepFile?"present":"missing")+")");
            File.Delete(switchFile);
            if (!keepFile) File.Move(detached,u14File);
            if (!LocalUsage.Prewarm(u14Home,false)) throw new Exception("Rules 14->16 recovery scan failed");
            var recoveredA=LocalUsage.ReadSyncBuckets(u14Home,Now,KeyA);
            Expect(((string[])recoveredA["partialDays"]).Length,1,
                "Removing switch and returning file keeps 1-day bound ("+(keepFile?"present":"missing")+")");
            Expect(((List<long[]>)recoveredA["buckets"]).Sum(r=>r[2]+r[6]),110,
                "Removing switch restores confirmed final attribution for A ("+(keepFile?"present":"missing")+")");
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
    private static void HardeningRegressions()
    {
        Action clearHistory=()=>{
            var dir=Path.Combine(TestIndexDirectory,"account-usage-history");
            if (Directory.Exists(dir))
                foreach (var d in Directory.GetDirectories(dir))
                    foreach (var f in Directory.GetFiles(d)) File.Delete(f);
        };
        Func<int,string,string,string,object,string> recLine=(sec,th,rt,resp,usage)=>
            Line("token_usage_record",sec,new {thread_id=th,root_turn_id=rt,response_id=resp,model="gpt-6.3-astra",usage=usage});
        Func<int,int,int,int,object> cwTokens=(input,cached,written,output)=>
            new {input_tokens=input,cached_input_tokens=cached,cache_write_input_tokens=written,output_tokens=output,
                reasoning_output_tokens=0,total_tokens=input+output};
        Func<int,object,object,long,string,string> pointCw=(second,total,last,reset,plan)=>{
            var limits=new Map { {"limit_id","codex"}, {"plan_type",plan} };
            if (reset>0) limits.Add("secondary",new {used_percent=6,window_minutes=10080,resets_at=reset});
            return Line("event_msg",second,new {type="token_count",info=new {total_token_usage=total,last_token_usage=last},
                rate_limits=plan==null ? null : limits});
        };
        var expected3Slots=new[]{
            Start.AddSeconds(600).ToUnixTimeSeconds()/300*300,
            Start.AddSeconds(900).ToUnixTimeSeconds()/300*300,
            Start.AddSeconds(960).ToUnixTimeSeconds()/300*300
        }.Distinct().OrderBy(x=>x).ToArray();

        // 1. Same-path generation preservation: overwrite, compaction, truncation, empty truncation, Rule 15->16 upgrade overwrite, negative guards.
        clearHistory();
        Anchor(KeyA,0,A,"gen");
        Anchor(KeyA,1200,A,"gen");
        {
            var gHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"gen-overwrite")).FullName;
            var gSessions=Directory.CreateDirectory(Path.Combine(gHome,"sessions")).FullName;
            var rollout=Path.Combine(gSessions,"rollout.jsonl");
            File.WriteAllText(rollout,Meta("gen-th","fixture-a")+Point(600,Tokens(100),Tokens(100),A));
            if (!LocalUsage.Prewarm(gHome,false)) throw new Exception("Gen seed scan failed");
            var seedSync=LocalUsage.ReadSyncBuckets(gHome,Now,KeyA);
            Expect(((List<long[]>)seedSync["buckets"]).Sum(r=>r[2]+r[6]),100,"Initial committed page totals 100");
            LocalUsage.SimulateRules15Ledger(gHome);
            File.WriteAllText(rollout,Meta("gen-th","fixture-a")+Point(960,Tokens(150),Tokens(20),A));
            if (!LocalUsage.Prewarm(gHome,false)) throw new Exception("Gen overwrite upgrade scan failed");
            var after=LocalUsage.ReadSyncBuckets(gHome,Now,KeyA);
            Expect(((List<long[]>)after["buckets"]).Sum(r=>r[2]+r[6]),120,"Same-path overwrite preserves prior 100 + new 20 = 120");
            Expect(((string[])after["partialDays"]).Length,1,"Same-path overwrite narrows gap to 1 affected day");
            Expect(after.ContainsKey("gapSlots") && ((long[])after["gapSlots"]).SequenceEqual(expected3Slots) ? 1 : 0,1,
                "Same-path overwrite emits exact 3 bounded slots");
            var gSummary=LocalUsage.LedgerSummary(gHome);
            Expect(Convert.ToInt64(gSummary["Sources"]),1,"Physical source count excludes archived generations");
            Expect(Convert.ToInt64(gSummary["ArchivedGenerations"]),1,"Exactly one prior generation archived");
            // Returning old page under a new filename must not double-count.
            File.WriteAllText(Path.Combine(gSessions,"returned.jsonl"),Meta("gen-th","fixture-a")+Point(600,Tokens(100),Tokens(100),A));
            if (!LocalUsage.Prewarm(gHome,false)) throw new Exception("Gen return scan failed");
            var retSync=LocalUsage.ReadSyncBuckets(gHome,Now,KeyA);
            Expect(((List<long[]>)retSync["buckets"]).Sum(r=>r[2]+r[6]),120,"Renamed return of prior page never double-counts");
            // Adding missing middle clears gap cleanly to 150.
            File.WriteAllText(Path.Combine(gSessions,"middle.jsonl"),Meta("gen-th","fixture-a")+Point(780,Tokens(130),Tokens(30),A));
            if (!LocalUsage.Prewarm(gHome,false)) throw new Exception("Gen middle scan failed");
            var closedSync=LocalUsage.ReadSyncBuckets(gHome,Now,KeyA);
            Expect(((List<long[]>)closedSync["buckets"]).Sum(r=>r[2]+r[6]),150,"Restoring middle yields exact 150");
            Expect(((string[])closedSync["partialDays"]).Length,0,"Restoring middle clears gap completely");
        }
        {
            // Same-path compaction + tail/empty truncation preserve prior committed snapshots without double-counting.
            var cHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"gen-compact")).FullName;
            var cSessions=Directory.CreateDirectory(Path.Combine(cHome,"sessions")).FullName;
            var f=Path.Combine(cSessions,"compact.jsonl");
            File.WriteAllText(f,Meta("cmp-th","fixture-a")+Point(600,Tokens(100),Tokens(100),A)+Point(780,Tokens(130),Tokens(30),A));
            if (!LocalUsage.Prewarm(cHome,false)) throw new Exception("Compact seed scan failed");
            File.WriteAllText(f,Meta("cmp-th","fixture-a")+Point(780,Tokens(130),Tokens(30),A)+Point(960,Tokens(150),Tokens(20),A));
            if (!LocalUsage.Prewarm(cHome,false)) throw new Exception("Compact rewrite scan failed");
            var cSync=LocalUsage.ReadSyncBuckets(cHome,Now,KeyA);
            Expect(((List<long[]>)cSync["buckets"]).Sum(r=>r[2]+r[6]),150,"Same-path head compaction preserves 100 and avoids double-counting 130");
            Expect(((string[])cSync["partialDays"]).Length,0,"Same-path head compaction leaves zero gaps");
            // Truncate to empty file: committed 150 must survive.
            File.WriteAllText(f,"");
            if (!LocalUsage.Prewarm(cHome,false)) throw new Exception("Empty truncation scan failed");
            var eSync=LocalUsage.ReadSyncBuckets(cHome,Now,KeyA);
            Expect(((List<long[]>)eSync["buckets"]).Sum(r=>r[2]+r[6]),150,"Truncating to 0 bytes preserves prior committed usage");
            Expect(((string[])eSync["partialDays"]).Length,0,"Truncating to 0 bytes keeps chain intact");
        }

        // A scan in the middle of a correction must not turn the old value into a second debit.
        foreach (var mode in new[]{"empty","header","direct"})
        {
            var folder=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"correct-"+mode)).FullName;
            var f=Path.Combine(Directory.CreateDirectory(Path.Combine(folder,"sessions")).FullName,"same.jsonl");
            var header=Meta("stable-id","fixture-a");
            Action<string,long> check=(page,expected)=>{
                File.WriteAllText(f,page);
                if (!LocalUsage.Prewarm(folder,false)) throw new Exception("Correction scan failed");
                var result=LocalUsage.ReadSyncBuckets(folder,Now,KeyA);
                Expect(((List<long[]>)result["buckets"]).Sum(r=>r[2]+r[6]),expected,
                    "Same-path correction counts the latest reading once ("+mode+")");
                Expect(((string[])result["partialDays"]).Length,0,"Verified correction remains complete ("+mode+")");
            };
            var first=header+Point(600,Tokens(100),Tokens(100),A);
            var interim=mode=="empty" ? "" : header;
            check(first,100);
            if (mode!="direct") check(interim,100);
            check(header+Point(600,Tokens(130),Tokens(130),A),130);
            if (mode!="direct") check(interim,130);
            check(first,100);
            if (mode!="direct") check(interim,100);
            check(first+Point(960,Tokens(130),Tokens(30),A),130);
            if (mode!="direct") check(interim,130);
            check(header+Point(960,Tokens(140),Tokens(40),A),140);
        }

        // 2. Verified pagination (history_base), fork (forked_from_id with branching), parent-child (thread_spawn.parent_thread_id),
        // inherited parent original gap preservation (never postponed), negative non-structural checks, and compaction zero-last.
        {
            var lHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"lineage-pagination")).FullName;
            var lSessions=Directory.CreateDirectory(Path.Combine(lHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(lSessions,"p1.jsonl"),
                Line("session_meta",0,new {id="pg-th",session_id="pg-s1",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                pointCw(600,cwTokens(500,100,40,20),cwTokens(500,100,40,20),A,"pro"));
            var length=new FileInfo(Path.Combine(lSessions,"p1.jsonl")).Length;
            Action<int,long> page=(ordinal,offset)=>File.WriteAllText(Path.Combine(lSessions,"p2.jsonl"),
                Line("session_meta",705,new {id="pg-th",session_id="pg-s2",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id="pg-th",session_id="pg-s1",end_ordinal_exclusive=ordinal,end_byte_offset=offset}})+
                pointCw(960,cwTokens(600,120,50,30),cwTokens(100,20,10,10),A,"pro"));
            page(2,length);
            if (!LocalUsage.Prewarm(lHome,false)) throw new Exception("Pagination scan failed");
            var pgSync=LocalUsage.ReadSyncBuckets(lHome,Now,KeyA);
            Expect(((string[])pgSync["partialDays"]).Length,0,"Verified history_base pagination resolves baseline across rotated session_id");
            Expect(((List<long[]>)pgSync["buckets"]).Sum(r=>r[2]+r[6]),630,"Pagination counts parent 520 + new 110 = 630 once");
            foreach (var ordinal in new[]{1,2})
            {
                page(ordinal,ordinal==1 ? length : length-5);
                if (!LocalUsage.Prewarm(lHome,false)) throw new Exception("Pagination boundary rescan failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(lHome,Now,KeyA)["partialDays"]).Length,91,
                    "A parent reading outside the declared page boundary cannot be inherited");
            }
        }
        {
            // Fork with branching: parent advances 500 -> 900 -> 1400; fork starts from 900 + new 100 AFTER parent reached 1400.
            var fHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"lineage-fork")).FullName;
            var fSessions=Directory.CreateDirectory(Path.Combine(fHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(fSessions,"parent.jsonl"),
                Meta("fork-parent","fixture-a")+
                pointCw(600,cwTokens(500,100,40,20),cwTokens(500,100,40,20),A,"pro")+
                pointCw(700,cwTokens(900,180,70,40),cwTokens(400,80,30,20),A,"pro")+
                pointCw(800,cwTokens(1400,280,100,70),cwTokens(500,100,30,30),A,"pro"));
            File.WriteAllText(Path.Combine(fSessions,"fork.jsonl"),
                Line("session_meta",710,new {id="fork-child",session_id="fork-child",parent_thread_id=(string)null,forked_from_id="fork-parent",
                    creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                pointCw(960,cwTokens(1000,200,80,50),cwTokens(100,20,10,10),A,"pro"));
            if (!LocalUsage.Prewarm(fHome,false)) throw new Exception("Fork branching scan failed");
            var fkSync=LocalUsage.ReadSyncBuckets(fHome,Now,KeyA);
            Expect(((string[])fkSync["partialDays"]).Length,0,"Verified forked_from_id resolves branched fork baseline even after parent advanced");
            Expect(((List<long[]>)fkSync["buckets"]).Sum(r=>r[2]+r[6]),1580,"Parent 1470 + fork 110 = 1580 with zero double-counting");

            // Negative: cache_write dimension mismatch on fork MUST stay open 91 days!
            var cwBadHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"lineage-fork-cw-bad")).FullName;
            var cwBadSessions=Directory.CreateDirectory(Path.Combine(cwBadHome,"sessions")).FullName;
            File.Copy(Path.Combine(fSessions,"parent.jsonl"),Path.Combine(cwBadSessions,"parent.jsonl"));
            File.WriteAllText(Path.Combine(cwBadSessions,"fork.jsonl"),
                Line("session_meta",710,new {id="fork-child",session_id="fork-child",forked_from_id="fork-parent",
                    creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                pointCw(960,cwTokens(1000,200,90,50),cwTokens(100,20,10,10),A,"pro"));
            if (!LocalUsage.Prewarm(cwBadHome,false)) throw new Exception("Fork cw mismatch scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(cwBadHome,Now,KeyA)["partialDays"]).Length,91,
                "Fork with mismatched cache_write_input_tokens dimension must remain open 91 days");

            // Negative: identical counters/time/account WITHOUT explicit structural link MUST stay open 91 days!
            var noLinkHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"lineage-no-link")).FullName;
            var noLinkSessions=Directory.CreateDirectory(Path.Combine(noLinkHome,"sessions")).FullName;
            File.Copy(Path.Combine(fSessions,"parent.jsonl"),Path.Combine(noLinkSessions,"parent.jsonl"));
            File.WriteAllText(Path.Combine(noLinkSessions,"unrelated.jsonl"),
                Line("session_meta",700,new {id="unrelated-th",session_id="unrelated-th",
                    creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                pointCw(960,cwTokens(1000,200,80,50),cwTokens(100,20,10,10),A,"pro"));
            if (!LocalUsage.Prewarm(noLinkHome,false)) throw new Exception("No-link scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(noLinkHome,Now,KeyA)["partialDays"]).Length,91,
                "Same tokens/time/account without explicit structural relation must NEVER pair");
        }
        {
            // Subagent thread_spawn.parent_thread_id inherits parent cumulative + first new request; conflicting parent fields rejected.
            var spHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"lineage-spawn")).FullName;
            var spSessions=Directory.CreateDirectory(Path.Combine(spHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(spSessions,"parent.jsonl"),
                Meta("sp-parent","fixture-a")+pointCw(600,cwTokens(900,180,70,40),cwTokens(900,180,70,40),A,"pro"));
            File.WriteAllText(Path.Combine(spSessions,"child.jsonl"),
                Line("session_meta",610,new {id="sp-child",session_id="sp-child",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    source=new {subagent=new {thread_spawn=new {parent_thread_id="sp-parent"}}}})+
                pointCw(960,cwTokens(1000,200,80,50),cwTokens(100,20,10,10),A,"pro"));
            if (!LocalUsage.Prewarm(spHome,false)) throw new Exception("Thread spawn scan failed");
            var spSync=LocalUsage.ReadSyncBuckets(spHome,Now,KeyA);
            Expect(((string[])spSync["partialDays"]).Length,0,"Verified thread_spawn.parent_thread_id resolves inherited baseline");
            Expect(((List<long[]>)spSync["buckets"]).Sum(r=>r[2]+r[6]),1050,"Parent 940 + child 110 = 1050");

            // Conflicting parent_thread_id vs thread_spawn.parent_thread_id must reject!
            var cfHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"lineage-conflict")).FullName;
            var cfSessions=Directory.CreateDirectory(Path.Combine(cfHome,"sessions")).FullName;
            File.Copy(Path.Combine(spSessions,"parent.jsonl"),Path.Combine(cfSessions,"parent.jsonl"));
            File.WriteAllText(Path.Combine(cfSessions,"child.jsonl"),
                Line("session_meta",610,new {id="sp-child",session_id="sp-child",parent_thread_id="other-parent",
                    creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    source=new {subagent=new {thread_spawn=new {parent_thread_id="sp-parent"}}}})+
                pointCw(960,cwTokens(1000,200,80,50),cwTokens(100,20,10,10),A,"pro"));
            if (!LocalUsage.Prewarm(cfHome,false)) throw new Exception("Conflict spawn scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(cfHome,Now,KeyA)["partialDays"]).Length,91,
                "Conflicting parent pointers must remain open 91 days");
        }
        {
            // Inherited parent that still has an original gap on Day 1: preserve Day 1 openUntil, NEVER postpone to Day 5!
            clearHistory();
            var day1=Start.AddDays(-4);
            var day5=Start;
            long resetLong=day5.AddDays(2).ToUnixTimeSeconds();
            var dDir=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"account-usage-history",
                KeyA.TrimEnd('=').Replace('+','-').Replace('/','_')));
            foreach (var d in new[]{day1.AddMinutes(-5),day1.AddMinutes(20),day5.AddMinutes(-5),day5.AddMinutes(30)})
                File.AppendAllText(Path.Combine(dDir.FullName,d.ToString("yyyy-MM-dd")+".jsonl"),
                    Json.Serialize(new {at=d.ToString("o"),used=6,reset=resetLong,segment="multi-day"})+"\n");
            var inhHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"lineage-inherited-gap")).FullName;
            var inhSessions=Directory.CreateDirectory(Path.Combine(inhHome,"sessions")).FullName;
            Func<DateTimeOffset,string,object,string> lineAt=(at,type,payload)=>
                Json.Serialize(new {type=type,timestamp=at.ToString("o"),payload=payload})+"\n";
            var lim=new Map { {"limit_id","codex"}, {"plan_type","pro"}, {"secondary",new {used_percent=6,window_minutes=10080,resets_at=resetLong}} };
            File.WriteAllText(Path.Combine(inhSessions,"day1-parent.jsonl"),
                lineAt(day1,"session_meta",new {id="inh-parent",session_id="inh-parent",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                lineAt(day1.AddMinutes(10),"event_msg",new {type="token_count",info=new {total_token_usage=Tokens(1000,200,50),last_token_usage=Tokens(100,20,10)},rate_limits=lim}));
            File.WriteAllText(Path.Combine(inhSessions,"day5-fork.jsonl"),
                lineAt(day5,"session_meta",new {id="inh-fork",session_id="inh-fork",forked_from_id="inh-parent",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                lineAt(day5.AddMinutes(10),"event_msg",new {type="token_count",info=new {total_token_usage=Tokens(1100,220,60),last_token_usage=Tokens(100,20,10)},rate_limits=lim}));
            if (!LocalUsage.Prewarm(inhHome,false)) throw new Exception("Inherited gap scan failed");
            var inhSync=LocalUsage.ReadSyncBuckets(inhHome,Now,KeyA);
            var inhInfo=inhSync["gapInfo"] as Dictionary<string,object>;
            long day1Slot=day1.AddMinutes(10).ToUnixTimeSeconds()/300*300;
            Expect(inhInfo!=null && inhInfo.ContainsKey("openUntil") && Convert.ToInt64(inhInfo["openUntil"])==day1Slot ? 1 : 0,1,
                "Parent original gap keeps Day 1 openUntil and is NEVER postponed to Day 5 fork");
            var inhDays=(string[])inhSync["partialDays"];
            Expect(inhDays.Contains(day5.ToString("yyyy-MM-dd")) ? 1 : 0,0,"Day 5 is not polluted by Day 1 parent gap");
            Expect(((List<long[]>)inhSync["buckets"]).Sum(r=>r[2]+r[6]),220,"Both Day 1 last (110) and Day 5 fork new request (110) counted once");
        }
        {
            // Non-monotonic predecessor (component regression) & compaction zero-last (API isolated, Pro exact resolves, open without predecessor).
            clearHistory();
            Anchor(KeyA,0,A,"cmp");
            Anchor(KeyA,1200,A,"cmp");
            var regHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"component-regression")).FullName;
            var regSessions=Directory.CreateDirectory(Path.Combine(regHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(regSessions,"parent.jsonl"),
                Meta("reg-parent","fixture-a")+
                Point(600,Tokens(500,200,20),Tokens(500,200,20),A)+
                Point(700,Tokens(900,150,40),Tokens(400,0,20),A)); // cached regressed 200 -> 150!
            File.WriteAllText(Path.Combine(regSessions,"fork.jsonl"),
                Line("session_meta",710,new {id="reg-fork",session_id="reg-fork",forked_from_id="reg-parent",
                    creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                Point(960,Tokens(1000,170,50),Tokens(100,20,10),A));
            if (!LocalUsage.Prewarm(regHome,false)) throw new Exception("Regression scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(regHome,Now,KeyA)["partialDays"]).Length,91,
                "Non-monotonic predecessor with component regression cannot resolve child gap");

            var zLastHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"compaction-zero-last")).FullName;
            var zLastSessions=Directory.CreateDirectory(Path.Combine(zLastHome,"sessions")).FullName;
            // Pure API compaction zero-last must not pollute subscription gaps.
            File.WriteAllText(Path.Combine(zLastSessions,"api-zlast.jsonl"),
                Meta("api-zl","fixture-a")+Point(600,Tokens(1000,200,50),Tokens(0,0,0),0,"api"));
            if (!LocalUsage.Prewarm(zLastHome,false)) throw new Exception("API zero-last scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(zLastHome,Now,KeyA)["partialDays"]).Length,0,
                "Pure API compaction zero-last must not create subscription gap");
            // Pro compaction zero-last without predecessor stays open 91 days; with verified predecessor clears cleanly.
            File.WriteAllText(Path.Combine(zLastSessions,"pro-zlast.jsonl"),
                Meta("pro-zl","fixture-a")+Point(960,Tokens(1000,200,50),Tokens(0,0,0),A,"pro"));
            if (!LocalUsage.Prewarm(zLastHome,false)) throw new Exception("Pro zero-last open scan failed");
            Expect(((string[])LocalUsage.ReadSyncBuckets(zLastHome,Now,KeyA)["partialDays"]).Length,91,
                "Pro compaction zero-last without predecessor stays open 91 days");
            File.WriteAllText(Path.Combine(zLastSessions,"pro-prev.jsonl"),
                Meta("pro-zl","fixture-a")+Point(600,Tokens(1000,200,50),Tokens(1000,200,50),A,"pro"));
            if (!LocalUsage.Prewarm(zLastHome,false)) throw new Exception("Pro zero-last resolved scan failed");
            var zlSync=LocalUsage.ReadSyncBuckets(zLastHome,Now,KeyA);
            Expect(((string[])zlSync["partialDays"]).Length,0,"Verified predecessor clears Pro compaction zero-last gap");
            Expect(((List<long[]>)zlSync["buckets"]).Sum(r=>r[2]+r[6]),1050,"Compaction zero-last adds zero extra tokens");
        }

        // A parent may continue on an unrelated branch after the child was created.
        // The relationship alone cannot place unobserved work on that branch.
        foreach (var kind in new[]{"future-parent","smaller-parent","write-mismatch","break","rotation"})
        {
            clearHistory();
            Anchor(KeyA,0,A,"first");
            Anchor(KeyA,650,A,"first");
            Anchor(KeyA,850,A,kind=="break" ? "second" : "first");
            Anchor(KeyA,1200,A,kind=="break" ? "second" : "first");
            var root=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"proof-"+kind)).FullName;
            var dir=Directory.CreateDirectory(Path.Combine(root,"sessions")).FullName;
            var file=Path.Combine(dir,"page.jsonl");
            int n=kind=="smaller-parent" ? 90 : 100;
            var prior=new {input_tokens=n,cached_input_tokens=0,cache_write_input_tokens=10,output_tokens=0,total_tokens=n};
            var total=new {input_tokens=120,cached_input_tokens=0,cache_write_input_tokens=kind=="write-mismatch"?15:10,output_tokens=0,total_tokens=120};
            var last=new {input_tokens=20,cached_input_tokens=0,cache_write_input_tokens=0,output_tokens=0,total_tokens=20};
            var head=Meta("proof-parent")+Point(kind=="future-parent"?800:600,prior,prior,A);
            File.WriteAllText(file,head);
            if (kind=="rotation")
            {
                for (int i=0;i<2;i++)
                {
                    File.WriteAllText(file,head);
                    File.SetLastWriteTimeUtc(file,DateTime.UtcNow.AddMinutes(-30-i));
                    if (!LocalUsage.Prewarm(root,false)) throw new Exception("Rotation seed failed");
                    File.WriteAllText(file,Meta("proof-parent")+Point(960,total,last,A));
                    if (!LocalUsage.Prewarm(root,false)) throw new Exception("Rotation rescan failed");
                }
                Expect(Convert.ToInt64(LocalUsage.LedgerSummary(root)["ArchivedGenerations"]),2,
                    "Replaying the same two generations does not grow the ledger");
                continue;
            }
            var meta=kind=="break" ? Meta("proof-parent") :
                Line("session_meta",710,new {id="child",forked_from_id="proof-parent",creator_account_id="fixture-a",model_provider="openai"});
            File.WriteAllText(Path.Combine(dir,"next.jsonl"),meta+Point(960,total,last,A));
            if (!LocalUsage.Prewarm(root,false)) throw new Exception("Proof scan failed");
            var view=LocalUsage.ReadSyncBuckets(root,Now,KeyA);
            Expect(((string[])view["partialDays"]).Length,kind=="break" ? 1 : 91,"Insufficient inheritance proof: "+kind);
            if (kind=="break") Expect(((long[])view["gapSlots"]).SequenceEqual(expected3Slots)?1:0,1,
                "An interrupted login can bound an exact cross-page counter without clearing the gap");
        }

        // 3. >512 pre-cumulative token_usage_record across restarts + cross-boundary duplicate invalidation.
        clearHistory();
        Anchor(KeyA,0,A,"long-512");
        Anchor(KeyA,1200,A,"long-512");
        foreach (bool dup in new[]{false,true})
        {
            var l512Home=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"prefix-600-"+dup)).FullName;
            var l512Sessions=Directory.CreateDirectory(Path.Combine(l512Home,"sessions")).FullName;
            var path=Path.Combine(l512Sessions,"long600.jsonl");
            var head=new StringBuilder();
            head.Append(Meta("th-600","fixture-a"));
            head.Append(Line("event_msg",595,new {type="task_started",root_turn_id="rt-600",turn_id="rt-600"}));
            for (int i=1;i<=300;i++)
                head.Append(Line("token_usage_record",600,new {thread_id="th-600",root_turn_id="rt-600",response_id="p-"+i,model="gpt-6.3-astra",usage=Tokens(100)}));
            File.WriteAllText(path,head.ToString());
            if (!LocalUsage.Prewarm(l512Home,false)) throw new Exception("600-prefix batch 1 failed");
            var tail=new StringBuilder();
            for (int i=301;i<=600;i++)
                tail.Append(Line("token_usage_record",780,new {thread_id="th-600",root_turn_id="rt-600",response_id=(dup && i==600 ? "p-1" : "p-"+i),model="gpt-6.3-astra",usage=Tokens(100)}));
            tail.Append(Line("token_usage_record",959,new {thread_id="th-600",root_turn_id="rt-600",response_id="p-last",model="gpt-6.3-astra",usage=Tokens(20)}));
            tail.Append(Point(960,Tokens(60020),Tokens(20),A));
            File.AppendAllText(path,tail.ToString());
            if (!LocalUsage.Prewarm(l512Home,false)) throw new Exception("600-prefix batch 2 failed");
            var res=LocalUsage.ReadSyncBuckets(l512Home,Now,KeyA);
            Expect(((List<long[]>)res["buckets"]).Sum(r=>r[2]+r[6]),20,"600-prefix bills only confirmed final 20 (dup="+dup+")");
            Expect(((string[])res["partialDays"]).Length,dup ? 91 : 1,
                dup ? "Duplicate response_id across 512 boundary invalidates prefix to 91 days" : "600+1 valid prefix narrows to 1 day");
        }

        // 4. Separate time lower bound from continuous auth + scope=NULL protecting all accounts (A -> B -> A).
        clearHistory();
        Anchor(KeyA,600,A,"aba-1");
        Anchor(KeyB,720,B,"aba-b");
        Anchor(KeyB,780,B,"aba-b");
        Anchor(KeyA,840,A,"aba-2");
        Anchor(KeyA,1200,A,"aba-2");
        {
            var abaHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"aba-shared-scope")).FullName;
            var abaSessions=Directory.CreateDirectory(Path.Combine(abaHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(abaSessions,"aba.jsonl"),
                Meta("aba-th","fixture-a")+
                Line("event_msg",595,new {type="task_started",root_turn_id="rt-aba",turn_id="rt-aba"})+
                recLine(600,"aba-th","rt-aba","aba-1",Tokens(100))+
                recLine(780,"aba-th","rt-aba","aba-2",Tokens(30))+
                recLine(959,"aba-th","rt-aba","aba-3",Tokens(20))+
                Point(960,Tokens(150),Tokens(20),A));
            if (!LocalUsage.Prewarm(abaHome,false)) throw new Exception("A->B->A scan failed");
            var viewA=LocalUsage.ReadSyncBuckets(abaHome,Now,KeyA);
            var viewB=LocalUsage.ReadSyncBuckets(abaHome,Now,KeyB);
            Expect(((List<long[]>)viewA["buckets"]).Sum(r=>r[2]+r[6]),20,"A->B->A attributes final 20 tokens to A");
            Expect(((List<long[]>)viewB["buckets"]).Sum(r=>r[2]+r[6]),0,"A->B->A attributes 0 tokens to B");
            Expect(((string[])viewA["partialDays"]).Length,1,"A->B->A keeps 1-day bound for A");
            Expect(((string[])viewB["partialDays"]).Length,1,"A->B->A protects B via scope=NULL with 1-day bound");
            Expect(viewB.ContainsKey("gapSlots") && ((long[])viewB["gapSlots"]).SequenceEqual(expected3Slots) ? 1 : 0,1,
                "A->B->A gives B exact 3 bounded slots");
        }

        // 6. Real-world unbacked 494,959,197 delta (18/22 last-only) never cleared or fabricated + sanitized diagnostics.
        clearHistory();
        Anchor(KeyA,0,A,"diag");
        Anchor(KeyA,1200,A,"diag");
        {
            var dHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"unbacked-494m")).FullName;
            var dSessions=Directory.CreateDirectory(Path.Combine(dHome,"sessions")).FullName;
            // Exact real-world delta: total=494,960,197, last=1,000 => unbacked missing=494,959,197 with NO predecessor.
            File.WriteAllText(Path.Combine(dSessions,"secret-path-thread.jsonl"),
                Meta("secret-thread-999","fixture-a")+
                Line("event_msg",960,new {type="token_count",
                    info=new {total_token_usage=new {input_tokens=494960197L,cached_input_tokens=0L,output_tokens=0L,total_tokens=494960197L},
                        last_token_usage=new {input_tokens=1000L,cached_input_tokens=0L,output_tokens=0L,total_tokens=1000L}},
                    rate_limits=new {limit_id="codex",plan_type="pro",secondary=new {used_percent=6,window_minutes=10080,resets_at=A}}}));
            if (!LocalUsage.Prewarm(dHome,false)) throw new Exception("Unbacked 494M scan failed");
            var qA=new Dictionary<string,object>();
            var syncA=LocalUsage.ReadSyncBuckets(dHome,Now,KeyA,quality:qA);
            var syncB=LocalUsage.ReadSyncBuckets(dHome,Now,KeyB);
            Expect(((List<long[]>)syncA["buckets"]).Sum(r=>r[2]+r[6]),1000,"Unbacked 494,959,197 delta is NEVER fabricated as usage");
            Expect(((string[])syncA["partialDays"]).Length,91,"Unbacked 494,959,197 gap remains open 91 days for A");
            Expect(((string[])syncB["partialDays"]).Length,91,"Unbacked 494,959,197 gap protects B via scope=NULL");
            Expect(Convert.ToInt64(qA["openBaselineGaps"]),1,"Sanitized quality reports 1 open baseline gap");
            Expect(Convert.ToInt64(qA["openBaselineTokens"]),494959197L,"Sanitized quality reports exact 494,959,197 missing baseline tokens");
            var serializedQuality=Json.Serialize(qA)+Json.Serialize(LocalUsage.LedgerSummary(dHome));
            if (serializedQuality.Contains("secret-thread") || serializedQuality.Contains("secret-path") || serializedQuality.Contains("fixture-a"))
                throw new Exception("Sanitized diagnostics leaked private identifiers");
            checks++;
        }
        // 7. Rule 17 -> 18 upgrade reprojects committed fork + ancestor UnknownOrigin frames even when raw logs are absent.
        {
            clearHistory();
            Anchor(KeyA,0,A,"r17-18");
            Anchor(KeyA,1200,A,"r17-18");
            var u17Home=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"upg17-to-18")).FullName;
            var u17Sessions=Directory.CreateDirectory(Path.Combine(u17Home,"sessions")).FullName;
            var pFile=Path.Combine(u17Sessions,"p17.jsonl");
            var cFile=Path.Combine(u17Sessions,"c17.jsonl");
            string pHead=Meta("p17-th","fixture-a")+
                Point(300,Tokens(1000,200,50),Tokens(1000,200,50),0,null)+
                Point(600,Tokens(2000,400,100),Tokens(1000,200,50),A);
            long pHeadBytes=Encoding.UTF8.GetByteCount(pHead);
            File.WriteAllText(pFile,pHead+Point(800,Tokens(2500,500,120),Tokens(500,100,20),A));
            File.WriteAllText(cFile,
                Line("session_meta",700,new {id="c17-th",session_id="c17-th",forked_from_id="p17-th",
                    creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_base=new {thread_id="p17-th",end_ordinal_exclusive=3,end_byte_offset=pHeadBytes}})+
                Point(960,Tokens(2100,420,110),Tokens(100,20,10),A));
            if (!LocalUsage.Prewarm(u17Home,false)) throw new Exception("Rule 17->18 seed failed");
            // Simulate Rule 17 ledger with raw logs temporarily removed from disk.
            LocalUsage.SimulateRules17Ledger(u17Home);
            File.Delete(pFile);
            File.Delete(cFile);
            if (!LocalUsage.Prewarm(u17Home,false)) throw new Exception("Rule 17->18 upgrade failed");
            Expect(LocalUsage.LedgerRulesVersion(u17Home),24,"Upgraded ledger from RulesVersion 17 to 24 without raw logs");
            var s18=LocalUsage.ReadSyncBuckets(u17Home,Now,KeyA);
            var g18=s18["gapInfo"] as Dictionary<string,object>;
            Expect(((string[])s18["partialDays"]).Length,1,"Rule 17->19 resolves fork baseline from stored extVersion=3 frames");
            Expect(g18!=null && !g18.ContainsKey("openUntil") && g18.ContainsKey("slots") ? 1 : 0,1,
                "Rule 17->19 preserves ancestor UnknownOrigin 5-min slot without openUntil");
            Expect(((List<long[]>)s18["buckets"]).Sum(r=>r[2]+r[6]),1680,"Rule 17->19 preserves parent official (1050+520) + child (110) = 1680");
        }

        // 8. Rule 19: Ordinary paginated continuation across same-account segment breaks
        //    (positive, negative, cache_write, rotated session, historical gap, auth-between-pages,
        //     log correction revocation, pre-17 frame rescan, and Rule 18->19 upgrade).
        {
            var tz8=TimeSpan.FromHours(8);
            const long r19Reset=1798327834L;
            const long r19ResetB=1798331434L;
            Func<int,int,int,int,DateTimeOffset> bjt=(h,m,s,ms)=>new DateTimeOffset(2026,12,22,h,m,s,ms,tz8);
            var r19Now=bjt(13,35,0,0);
            Func<string,DateTimeOffset,double,long,string,string> writeHist=(acctKey,at,used,reset,seg)=>{
                var dir=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"account-usage-history",
                    acctKey.TrimEnd('=').Replace('+','-').Replace('/','_'))).FullName;
                var file=Path.Combine(dir,at.UtcDateTime.ToString("yyyy-MM-dd")+".jsonl");
                File.AppendAllText(file,Json.Serialize(new {at=at.ToString("o"),used=used,reset=reset,segment=seg})+"\n");
                return file;
            };
            Action seedReproHistory=()=>{
                clearHistory();
                writeHist(KeyA,bjt(10,31,8,0),28,r19Reset,"segA");
                writeHist(KeyA,bjt(10,33,44,0),28,r19Reset,"segA");
                writeHist(KeyA,bjt(10,38,27,0),28,r19Reset,"segB");
                writeHist(KeyA,bjt(11,55,53,0),31,r19Reset,"segB");
                writeHist(KeyA,bjt(13,15,56,0),32,r19Reset,"segB");
                writeHist(KeyA,bjt(13,20,3,0),32,r19Reset,"segC");
                writeHist(KeyA,bjt(13,29,20,0),33,r19Reset,"segC");
            };
            Func<DateTimeOffset,string,object,string> jLine=(at,type,payload)=>
                Json.Serialize(new {timestamp=at.ToString("o"),type=type,payload=payload})+"\n";
            Func<long,long,long,long,object> r19Tok=(inp,cac,cw,outp)=>cw>=0
                ? (object)new {input_tokens=inp,cached_input_tokens=cac,cache_write_input_tokens=cw,output_tokens=outp,reasoning_output_tokens=0,total_tokens=inp+outp}
                : (object)new {input_tokens=inp,cached_input_tokens=cac,output_tokens=outp,reasoning_output_tokens=0,total_tokens=inp+outp};
            Func<DateTimeOffset,object,object,double,long,string,string> proPrimary=(at,tot,lst,used,res,plan)=>{
                var info=new Map { {"total_token_usage",tot} };
                if (lst!=null) info["last_token_usage"]=lst;
                object lim=plan==null ? null : (object)new Map {
                    {"limit_id","codex"}, {"plan_type",plan},
                    {"primary",new {used_percent=used,window_minutes=10080,resets_at=res}}
                };
                return jLine(at,"event_msg",new {type="token_count",info=info,rate_limits=lim});
            };
            var p1At=bjt(10,35,27,187);
            var p2At=bjt(13,17,29,721);
            var p2NextAt=bjt(13,25,0,0);
            var p2EventKey="pg19-th/"+p2At.ToString("o")+"/738137/646883/2359";

            // 8a. Minimal repro positive + HasBaseline stays false + rotated session_id + trailing non-token line (full & partial cut) + cache_write match.
            seedReproHistory();
            {
                var rHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r19-repro")).FullName;
                var rSessions=Directory.CreateDirectory(Path.Combine(rHome,"sessions")).FullName;
                var p1Path=Path.Combine(rSessions,"p1.jsonl");
                var p2Path=Path.Combine(rSessions,"p2.jsonl");
                string p1Text=jLine(bjt(10,30,0,0),"session_meta",new {id="pg19-th",session_id="pg19-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",timestamp=bjt(10,30,0,0).ToString("o")})+
                    proPrimary(p1At,r19Tok(678622,634467,-1,2291),r19Tok(678622,634467,-1,2291),28,r19Reset,"pro");
                long p1Bytes=Encoding.UTF8.GetByteCount(p1Text);
                string p2Text=jLine(bjt(13,17,0,0),"session_meta",new {id="pg19-th",session_id="pg19-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id="pg19-th",end_ordinal_exclusive=2,end_byte_offset=p1Bytes},timestamp=bjt(10,30,0,0).ToString("o")})+
                    proPrimary(p2At,r19Tok(738137,646883,-1,2359),r19Tok(59515,12416,-1,68),32,r19Reset,"pro")+
                    proPrimary(p2NextAt,r19Tok(748137,650883,-1,2459),r19Tok(10000,4000,-1,100),33,r19Reset,"pro");
                File.WriteAllText(p1Path,p1Text);
                File.WriteAllText(p2Path,p2Text);
                if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 19 repro scan failed");
                var view=LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA);
                Expect(((string[])view["partialDays"]).Length,0,"Rule 19 reconciles same-session paginated BASELINE_MISSING across segment breaks");
                Expect(view.ContainsKey("gapSlots") ? ((long[])view["gapSlots"]).Length : 0,0,"Rule 19 eliminates the 33 false 5-min gapSlots");
                Expect(((List<long[]>)view["buckets"]).Sum(r=>r[2]+r[6]),750596,"Rule 19 preserves exact total 680913+59583+10100=750596");
                Expect(LocalUsage.EventHasBaseline(rHome,p2EventKey) ? 1 : 0,0,"Rule 19 never flips HasBaseline=true on reconciled first page-2 event");

                // Incremental history-only auth switch strictly between p1 and p2 (11:30 KeyB) revokes reconciliation for BOTH A and B!
                string bFile=writeHist(KeyB,bjt(11,30,0,0),10,r19ResetB,"segB-other");
                writeHist(KeyB,bjt(11,31,0,0),10,r19ResetB,"segB-other");
                if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 19 switch-between scan failed");
                var swA=LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA);
                var swB=LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyB);
                Expect(((string[])swA["partialDays"]).Length,1,"Intervening Account B sample restores bounded gap for A");
                Expect(((long[])swA["gapSlots"]).Length,33,"Intervening Account B restores exact 33 bounded slots for A");
                Expect(((string[])swB["partialDays"]).Length,1,"Intervening Account B protects B via scope=NULL");
                Expect(((long[])swB["gapSlots"]).Length,33,"Intervening Account B exposes exact 33 bounded slots for B");
                Expect(((List<long[]>)swA["buckets"]).Sum(r=>r[2]+r[6]),750596,"Intervening Account B keeps A totals unchanged");
                Expect(((List<long[]>)swB["buckets"]).Sum(r=>r[2]+r[6]),0,"Intervening Account B does not bill A usage to B");

                // Removing Account B restores clean Rule 19 reconciliation; same-second conflict at 11:55:53 escalates to 91 days.
                File.Delete(bFile);
                if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 19 restore scan failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA)["partialDays"]).Length,0,"Removing intervening Account B clears gap again");
                string conflictFile=writeHist(KeyB,bjt(11,55,53,0),10,r19ResetB,"segB-conflict");
                if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 19 conflict scan failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA)["partialDays"]).Length,91,"Same-second auth conflict between pages stays 91-day open");
                File.Delete(conflictFile);
                if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 19 post-conflict restore failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA)["partialDays"]).Length,0,"Removing same-second conflict clears gap again");

                // Log correction revocation on p1 (direct, empty-first, header-first) withdraws reconciliation immediately.
                string p1Header=jLine(bjt(10,30,0,0),"session_meta",new {id="pg19-th",session_id="pg19-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",timestamp=bjt(10,30,0,0).ToString("o")});
                string p1Corrected=p1Header+proPrimary(p1At,r19Tok(678620,634467,-1,2291),r19Tok(678620,634467,-1,2291),28,r19Reset,"pro");
                foreach (var mode in new[]{"direct","empty","header"})
                {
                    if (mode=="empty") { File.WriteAllText(p1Path,""); LocalUsage.Prewarm(rHome,false); }
                    else if (mode=="header") { File.WriteAllText(p1Path,p1Header); LocalUsage.Prewarm(rHome,false); }
                    File.WriteAllText(p1Path,p1Corrected);
                    if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 19 correction scan failed: "+mode);
                    var corr=LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA);
                    Expect(((string[])corr["partialDays"]).Length,1,"Log correction on p1 revokes Rule 19 reconciliation ("+mode+")");
                    Expect(((long[])corr["gapSlots"]).Length,33,"Log correction restores 33 bounded slots ("+mode+")");
                    File.WriteAllText(p1Path,p1Text);
                    if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 19 correction restore failed: "+mode);
                    Expect(((string[])LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA)["partialDays"]).Length,0,"Restoring exact p1 reading re-reconciles ("+mode+")");
                }

                // Rule 18 -> 19 upgrade without raw logs on disk (committed extVersion=3 frames).
                LocalUsage.SimulateRules18PaginatedGap(rHome,p1Path,p1At,p2At,p2EventKey,"pg19-th",680913,"678622/634467/2291",false);
                File.Delete(p1Path);
                File.Delete(p2Path);
                if (!LocalUsage.Prewarm(rHome,false)) throw new Exception("Rule 18->19 absent-files upgrade failed");
                Expect(LocalUsage.LedgerRulesVersion(rHome),24,"Upgraded Rule 18 ledger to Rule 24 without raw logs");
                var u19=LocalUsage.ReadSyncBuckets(rHome,r19Now,KeyA);
                Expect(((string[])u19["partialDays"]).Length,0,"Rule 18->19 clears paginated gap from committed extVersion=3 frames");
                Expect(((List<long[]>)u19["buckets"]).Sum(r=>r[2]+r[6]),750596,"Rule 18->19 keeps total 750596 unchanged");
            }

            // 8b. Pre-Rule-17 p1 frame (s.Line==0, s.EndOffset==0) with partial cut: absent at upgrade stays protected (verify=-1), returning file rescans & clears.
            {
                var preHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r19-pre17-return")).FullName;
                var preSessions=Directory.CreateDirectory(Path.Combine(preHome,"sessions")).FullName;
                var p1Path=Path.Combine(preSessions,"p1.jsonl");
                var p2Path=Path.Combine(preSessions,"p2.jsonl");
                string p1Head=jLine(bjt(10,30,0,0),"session_meta",new {id="pre19-th",session_id="pre19-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                    proPrimary(p1At,r19Tok(678622,634467,-1,2291),r19Tok(678622,634467,-1,2291),28,r19Reset,"pro");
                long p1HeadBytes=Encoding.UTF8.GetByteCount(p1Head);
                string p1Full=p1Head+jLine(bjt(10,36,0,0),"event_msg",new {type="task_complete",root_turn_id="rt-1",turn_id="rt-1"});
                File.WriteAllText(p1Path,p1Full);
                File.WriteAllText(p2Path,jLine(bjt(13,17,0,0),"session_meta",new {id="pre19-th",session_id="pre19-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id="pre19-th",end_ordinal_exclusive=2,end_byte_offset=p1HeadBytes}})+
                    proPrimary(p2At,r19Tok(738137,646883,-1,2359),r19Tok(59515,12416,-1,68),32,r19Reset,"pro"));
                File.SetLastWriteTimeUtc(p1Path,DateTime.UtcNow.AddMinutes(-2));
                File.SetLastWriteTimeUtc(p2Path,DateTime.UtcNow.AddMinutes(-2));
                if (!LocalUsage.Prewarm(preHome,false)) throw new Exception("Pre-17 seed failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(preHome,r19Now,KeyA)["partialDays"]).Length,0,"Partial-cut boundary on extVersion=3 frame clears cleanly");
                LocalUsage.SimulateRules18PaginatedGap(preHome,p1Path,p1At,p2At,"pre19-th/"+p2At.ToString("o")+"/738137/646883/2359","pre19-th",680913,"678622/634467/2291",true);
                string detached=Path.Combine(preHome,"p1-detached");
                File.Move(p1Path,detached);
                if (!LocalUsage.Prewarm(preHome,false)) throw new Exception("Pre-17 absent upgrade failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(preHome,r19Now,KeyA)["partialDays"]).Length,1,"Pre-17 absent p1 lacking per-snapshot positions keeps partial-cut gap protected");
                File.Move(detached,p1Path);
                if (!LocalUsage.Prewarm(preHome,false)) throw new Exception("Pre-17 return scan failed");
                Expect(((string[])LocalUsage.ReadSyncBuckets(preHome,r19Now,KeyA)["partialDays"]).Length,0,"Returning p1 with identical timestamps rescans positions via verify=-1 and clears gap");
            }

            // 8c. Positive variants: rotated session_id, trailing non-token full cut, matching cache_write, historical gap on p1 preserved.
            {
                // Rotated session_id + cache_write match
                var rotHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r19-rot-cw")).FullName;
                var rotSessions=Directory.CreateDirectory(Path.Combine(rotHome,"sessions")).FullName;
                string p1=jLine(bjt(10,30,0,0),"session_meta",new {id="rot19-th",session_id="rot-s1",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                    proPrimary(p1At,r19Tok(678622,634467,5000,2291),r19Tok(678622,634467,5000,2291),28,r19Reset,"pro")+
                    jLine(bjt(10,36,0,0),"event_msg",new {type="task_complete",root_turn_id="rt-1",turn_id="rt-1"});
                File.WriteAllText(Path.Combine(rotSessions,"p1.jsonl"),p1);
                File.WriteAllText(Path.Combine(rotSessions,"p2.jsonl"),
                    jLine(bjt(13,17,0,0),"session_meta",new {id="rot19-th",session_id="rot-s2",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id="rot19-th",session_id="rot-s1",end_ordinal_exclusive=3,end_byte_offset=Encoding.UTF8.GetByteCount(p1)}})+
                    proPrimary(p2At,r19Tok(738137,646883,6200,2359),r19Tok(59515,12416,1200,68),32,r19Reset,"pro"));
                if (!LocalUsage.Prewarm(rotHome,false)) throw new Exception("Rotated cw scan failed");
                var rotSync=LocalUsage.ReadSyncBuckets(rotHome,r19Now,KeyA);
                Expect(((string[])rotSync["partialDays"]).Length,0,"Rotated session_id + matching cache_write + trailing non-token line reconciles across segment break");
                Expect(((List<long[]>)rotSync["buckets"]).Sum(r=>r[2]+r[6]),740496,"Rotated cw total 680913+59583=740496");

                // Historical gap on p1 at 10:31:30 stays protected (openUntil=10:30 slot), while 10:35..13:15 pagination seam clears!
                var histHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r19-hist-gap")).FullName;
                var histSessions=Directory.CreateDirectory(Path.Combine(histHome,"sessions")).FullName;
                string hp1=jLine(bjt(10,30,0,0),"session_meta",new {id="hist19-th",session_id="hist19-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                    proPrimary(bjt(10,31,30,0),r19Tok(500000,480000,-1,1500),r19Tok(50000,40000,-1,150),28,r19Reset,"pro")+
                    proPrimary(p1At,r19Tok(678622,634467,-1,2291),r19Tok(178622,154467,-1,791),28,r19Reset,"pro");
                File.WriteAllText(Path.Combine(histSessions,"p1.jsonl"),hp1);
                File.WriteAllText(Path.Combine(histSessions,"p2.jsonl"),
                    jLine(bjt(13,17,0,0),"session_meta",new {id="hist19-th",session_id="hist19-th",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id="hist19-th",end_ordinal_exclusive=3,end_byte_offset=Encoding.UTF8.GetByteCount(hp1)}})+
                    proPrimary(p2At,r19Tok(738137,646883,-1,2359),r19Tok(59515,12416,-1,68),32,r19Reset,"pro"));
                if (!LocalUsage.Prewarm(histHome,false)) throw new Exception("Historical gap scan failed");
                var histSync=LocalUsage.ReadSyncBuckets(histHome,r19Now,KeyA);
                var histInfo=histSync["gapInfo"] as Dictionary<string,object>;
                long slot1030=bjt(10,31,30,0).ToUnixTimeSeconds()/300*300;
                Expect(histInfo!=null && histInfo.ContainsKey("openUntil") && Convert.ToInt64(histInfo["openUntil"])==slot1030 ? 1 : 0,1,
                    "p1 historical BASELINE_MISSING keeps openUntil at 10:30 slot and is never cleared or postponed");
                Expect(histInfo!=null && histInfo.ContainsKey("ranges") ? 1 : 0,0,
                    "p2 zero-delta pagination seam does not add 10:35..13:15 bounded range after historical gap");
            }

            // A page may inherit a prefix while its predecessor continues independently.
            // The two later responses are real spending, not part of the inherited counter.
            foreach (var variant in new[]{"cut","settings","explicit-tier","unrelated","wrong-byte","wrong-row","conflicting-response","chain",
                "same-run","same-run-invalid","same-run-zero","same-run-wrong-thread","residual"})
            {
                seedReproHistory();
                var root=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"prefix-"+variant)).FullName;
                var dir=Directory.CreateDirectory(Path.Combine(root,"sessions")).FullName;
                var th="prefix-"+variant;
                Func<string,string,DateTimeOffset,object,string> response=(turn,id,at,usage)=>
                    jLine(at,"event_msg",new {type="task_started",root_turn_id=turn,turn_id=turn})+
                    jLine(at,"token_usage_record",new {thread_id=th,root_turn_id=turn,response_id=id,model="gpt-6.3-astra",usage=usage});
                Func<string,DateTimeOffset,int,int,string> continuation=(previous,at,badRow,badByte)=>
                    jLine(at.AddSeconds(-1),"session_meta",new {id=th,session_id=th,creator_account_id="fixture-a",model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id=th,end_ordinal_exclusive=previous.Count(c=>c=='\n')+badRow,
                            end_byte_offset=Encoding.UTF8.GetByteCount(previous)+badByte}});
                var early=bjt(10,32,0,0);
                var settings=jLine(early.AddSeconds(-1),"event_msg",new {type="thread_settings_applied",thread_settings=new {model="gpt-6.3-astra",service_tier="default"}});
                var header=jLine(bjt(10,30,0,0),"session_meta",new {id=th,session_id=th,creator_account_id="fixture-a",model_provider="openai",service_tier="ultrafast"});
                var first=r19Tok(100,20,0,1);
                var earlyResponse=response("prev","early",early.AddSeconds(-2),variant=="unrelated"?r19Tok(101,20,0,1):first);
                if (variant=="explicit-tier") earlyResponse=earlyResponse.Replace("\"usage\":","\"service_tier\":\"priority\",\"usage\":");
                string start=header+earlyResponse+
                    (variant=="settings" || variant=="explicit-tier"?settings:"")+proPrimary(early,first,first,28,r19Reset,"pro")+
                    response("anchor","anchor-id",p1At.AddSeconds(-1),r19Tok(200,80,0,2))+
                    proPrimary(p1At,r19Tok(300,100,0,3),r19Tok(200,80,0,2),28,r19Reset,"pro")+
                    jLine(p1At.AddSeconds(1),"event_msg",new {type="task_complete",root_turn_id="anchor",turn_id="anchor"});
                string tail=response("tail",variant=="conflicting-response"?"new":"tail1",p1At.AddSeconds(3),r19Tok(140,40,0,1))+
                    proPrimary(p1At.AddSeconds(4),r19Tok(440,140,0,4),r19Tok(140,40,0,1),28,r19Reset,"pro")+
                    response("tail","tail2",p1At.AddSeconds(5),r19Tok(100,60,0,1))+
                    proPrimary(p1At.AddSeconds(6),r19Tok(540,200,0,5),r19Tok(100,60,0,1),28,r19Reset,"pro");
                var at=variant.StartsWith("same-run")?p1At.AddSeconds(15):p2At;
                string child=continuation(start,at,variant=="wrong-row"?1:0,variant=="wrong-byte"||variant=="same-run-invalid"?1:0)+
                    response("next","new",at.AddMilliseconds(-2),r19Tok(110,50,0,4))+
                    proPrimary(at,r19Tok(410,150,0,7),r19Tok(110,50,0,4),variant.StartsWith("same-run")?28:32,r19Reset,"pro");
                if (variant=="same-run-zero")
                    child=continuation(start,at,0,0)+proPrimary(at,r19Tok(300,100,0,3),r19Tok(0,0,0,0),28,r19Reset,"pro");
                if (variant=="same-run-wrong-thread")
                {
                    tail="";
                    child=child.Replace("\"history_base\":{\"thread_id\":\""+th+"\"","\"history_base\":{\"thread_id\":\"missing\"");
                }
                if (variant=="residual")
                {
                    // The independent suffix advances to 540. Using it as the
                    // predecessor would shrink the measured growth to 50 and
                    // incorrectly discard the new 114-token response.
                    child=continuation(start,at,0,0)+response("next","new",at.AddMilliseconds(-2),r19Tok(110,50,0,4))+
                        proPrimary(at,r19Tok(590,220,0,9),r19Tok(110,50,0,4),32,r19Reset,"pro");
                }
                File.WriteAllText(Path.Combine(dir,"b.jsonl"),child);
                File.WriteAllText(Path.Combine(dir,"a.jsonl"),start+tail);
                if (variant=="chain")
                    File.WriteAllText(Path.Combine(dir,"c.jsonl"),continuation(child,p2NextAt,0,0)+
                        proPrimary(p2NextAt,r19Tok(510,200,0,9),r19Tok(100,50,0,2),33,r19Reset,"pro"));
                if (!LocalUsage.Prewarm(root,false)) throw new Exception("Prefix scan "+variant);
                if (variant=="settings" || variant=="explicit-tier")
                    Expect(LocalUsage.HasResponse(root,early,"early",variant=="settings"?0:1)?1:0,1,"Preserve response identity and tier precedence "+variant);
                var sync=LocalUsage.ReadSyncBuckets(root,r19Now,KeyA);
                bool veto=variant=="conflicting-response" || variant=="same-run-invalid" || variant=="same-run-wrong-thread" ||
                    variant=="residual" || variant.StartsWith("wrong-");
                Expect(((string[])sync["partialDays"]).Length>0?1:0,veto?1:0,"Prefix proof "+variant);
                if (variant=="residual")
                    Expect(((long[])sync["gapSlots"]).Length,33,"Unproven growth remains bounded by the inherited reading");
                if (!veto || variant=="residual")
                    Expect(((List<long[]>)sync["buckets"]).Sum(r=>r[2]+r[6]),variant=="chain"?761:variant=="same-run-zero"?545:659,"Tail and new page counted once "+variant);
            }

            // 8d. Compare invalid evidence with a matching, independently recorded response.
            var cases19=new[]{
                "no-base","ord-small","ord-large","byte-small","byte-large","ord-byte-conflict","wrong-base-thread","wrong-base-session",
                "cached-off1","cw-mismatch","nonzero-gap","overlap","overlap-wrong-thread","missing-last","zero-last",
                "diff-account","unscoped","p1-no-auth","p2-no-auth","fork","subagent",
                "p1-api","p1-unknown","p1-reset","non-unique-prior","dup-response","conflict-p2-copy","unsegmented-break",
                "damaged-token","copy-time","copy-tier","future-meta",
                "record-mismatch","record-write","record-unavailable","record-orphan","prior-record-mismatch","record-match"
            };
            foreach (var nk in cases19)
            {
                seedReproHistory();
                if (nk=="p1-no-auth" || nk=="p2-no-auth" || nk=="unsegmented-break")
                {
                    clearHistory();
                    if (nk!="p1-no-auth") { writeHist(KeyA,bjt(10,31,8,0),28,r19Reset,"segA"); writeHist(KeyA,bjt(10,33,44,0),28,r19Reset,"segA"); }
                    writeHist(KeyA,bjt(10,38,27,0),28,r19Reset,nk=="unsegmented-break" ? "" : "segB");
                    writeHist(KeyA,bjt(11,55,53,0),31,r19Reset,"segB");
                    writeHist(KeyA,bjt(13,15,56,0),32,r19Reset,"segB");
                    if (nk!="p2-no-auth") { writeHist(KeyA,bjt(13,20,3,0),32,r19Reset,"segC"); writeHist(KeyA,bjt(13,29,20,0),33,r19Reset,"segC"); }
                }
                if (nk=="diff-account")
                {
                    writeHist(KeyB,bjt(10,31,8,0),28,r19ResetB,"segA-b");
                    writeHist(KeyB,bjt(10,33,44,0),28,r19ResetB,"segA-b");
                    writeHist(KeyB,bjt(10,38,27,0),28,r19ResetB,"segB-b");
                }
                var nHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r19-neg-"+nk)).FullName;
                var nSessions=Directory.CreateDirectory(Path.Combine(nHome,"sessions")).FullName;
                string th="neg-"+nk;
                string p1Creator=nk=="diff-account" ? "fixture-b" : nk=="unscoped" ? null : "fixture-a";
                bool p1Scoped=nk!="unscoped";
                long p1Res=nk=="diff-account" ? r19ResetB : r19Reset;
                long cw1=nk=="cw-mismatch" ? 5000 : -1;
                long cw2Tot=nk=="cw-mismatch" ? 6201 : nk=="record-write" ? 599 : nk=="record-match" || nk=="record-unavailable" ? 600 : -1;
                long cw2Lst=nk=="cw-mismatch" ? 1200 : -1;
                var p1Sb=new StringBuilder();
                p1Sb.Append(jLine(bjt(10,30,0,0),"session_meta",new {id=th,session_id=th,creator_account_id=p1Creator,account_scoped=p1Scoped,model_provider="openai"}));
                if (nk=="p1-api") p1Sb.Append(proPrimary(bjt(10,32,0,0),r19Tok(100000,90000,-1,500),r19Tok(100000,90000,-1,500),28,r19Reset,"api"));
                else if (nk=="p1-unknown") p1Sb.Append(proPrimary(bjt(10,32,0,0),r19Tok(100000,90000,-1,500),r19Tok(100000,90000,-1,500),28,0,null));
                else if (nk=="p1-reset")
                {
                    p1Sb.Append(proPrimary(bjt(10,32,0,0),r19Tok(700000,640000,-1,2500),r19Tok(700000,640000,-1,2500),28,r19Reset,"pro"));
                    p1Sb.Append(proPrimary(bjt(10,33,0,0),r19Tok(200000,180000,-1,500),r19Tok(200000,180000,-1,500),28,r19Reset,"pro"));
                }
                else if (nk=="dup-response" || nk=="prior-record-mismatch")
                {
                    p1Sb.Append(jLine(bjt(10,35,0,0),"event_msg",new {type="task_started",root_turn_id="rt-d",turn_id="rt-d"}));
                    p1Sb.Append(jLine(bjt(10,35,20,0),"token_usage_record",new {thread_id=th,root_turn_id="rt-d",response_id="resp-dup-19",model="gpt-6.3-astra",usage=r19Tok(nk=="prior-record-mismatch" ? 678623 : 678622,634467,-1,2291)}));
                }
                p1Sb.Append(proPrimary(p1At,r19Tok(678622,634467,cw1,2291),
                    nk=="p1-api" || nk=="p1-unknown" ? r19Tok(578622,544467,-1,1791) : nk=="p1-reset" ? r19Tok(478622,454467,-1,1791) : r19Tok(678622,634467,cw1,2291),
                    28,p1Res,"pro"));
                string p1Body=p1Sb.ToString();
                int p1LineCount=p1Body.Split(new[]{'\n'},StringSplitOptions.RemoveEmptyEntries).Length;
                long p1Len=Encoding.UTF8.GetByteCount(p1Body);
                File.WriteAllText(Path.Combine(nSessions,"p1.jsonl"),p1Body);
                if (nk=="damaged-token")
                    File.AppendAllText(Path.Combine(nSessions,"p1.jsonl"),"{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":\n");
                if (nk=="non-unique-prior") File.WriteAllText(Path.Combine(nSessions,"p1-dup.jsonl"),p1Body);

                string p2Th=nk=="fork" || nk=="subagent" ? th+"-child" : th;
                var p2Meta=new Map {
                    {"id",p2Th}, {"session_id",p2Th}, {"model_provider","openai"}, {"timestamp",bjt(13,17,0,0).ToString("o")}
                };
                if (nk!="unscoped") { p2Meta["creator_account_id"]="fixture-a"; p2Meta["account_scoped"]=true; }
                else p2Meta["account_scoped"]=false;
                if (nk=="fork") p2Meta["forked_from_id"]=th;
                if (nk=="subagent") { p2Meta["parent_thread_id"]=th; p2Meta["source"]=new Map { {"subagent","review"} }; }
                if (nk!="no-base")
                {
                    long ord=nk=="ord-small" ? p1LineCount-1 : nk=="ord-large" || nk=="ord-byte-conflict" ? p1LineCount+1 : p1LineCount;
                    long byt=nk=="byte-small" ? p1Len-5 : nk=="byte-large" ? p1Len+1 : p1Len;
                    var hb=new Map {
                        {"thread_id",nk=="wrong-base-thread" || nk=="overlap-wrong-thread" ? "other-th" : th},
                        {"end_ordinal_exclusive",ord}, {"end_byte_offset",byt}
                    };
                    if (nk=="wrong-base-session") hb["session_id"]="wrong-sess";
                    p2Meta["history_mode"]="paginated";
                    p2Meta["history_base"]=hb;
                }
                var p2Sb=new StringBuilder();
                if (nk=="future-meta") p2Meta["timestamp"]=p2At.AddMinutes(1).ToString("o");
                if (nk=="copy-tier") p2Meta["service_tier"]="default";
                p2Sb.Append(jLine(bjt(13,17,0,0),"session_meta",p2Meta));
                if (nk=="dup-response" || nk.StartsWith("record-"))
                {
                    p2Sb.Append(jLine(bjt(13,17,10,0),"event_msg",new {type="task_started",root_turn_id="rt-d2",turn_id="rt-d2"}));
                    if (nk=="record-orphan")
                        p2Sb.Append(jLine(bjt(13,17,12,0),"token_usage_record",new {thread_id=p2Th,root_turn_id="rt-d2",response_id="extra",model="gpt-6.3-astra",usage=r19Tok(100,0,-1,1)}));
                    p2Sb.Append(jLine(bjt(13,17,20,0),"token_usage_record",new {thread_id=p2Th,root_turn_id="rt-d2",response_id="resp-dup-19",model="gpt-6.3-astra",
                        usage=r19Tok(nk=="record-mismatch" ? 59516 : 59515,12416,nk=="record-write" || nk=="record-match" ? 600 : -1,68)}));
                }
                object p2Tot=nk=="cached-off1" ? r19Tok(738137,646884,-1,2359) :
                    nk=="nonzero-gap" ? r19Tok(738147,646883,-1,2359) :
                    nk=="overlap" ? r19Tok(738137,646883,-1,2359) :
                    nk=="zero-last" ? r19Tok(678622,634467,-1,2291) :
                    r19Tok(738137,646883,cw2Tot,2359);
                object p2Lst=nk=="missing-last" ? null :
                    nk=="zero-last" ? r19Tok(0,0,-1,0) :
                    nk.StartsWith("overlap") ? r19Tok(69515,12416,-1,68) :
                    r19Tok(59515,12416,cw2Lst,68);
                p2Sb.Append(proPrimary(p2At,p2Tot,p2Lst,32,r19Reset,"pro"));
                File.WriteAllText(Path.Combine(nSessions,"p2.jsonl"),p2Sb.ToString());
                if (nk=="copy-time" || nk=="copy-tier")
                {
                    if (nk=="copy-time") p2Meta["timestamp"]=p2At.AddMinutes(-10).ToString("o");
                    else p2Meta["service_tier"]="priority";
                    File.WriteAllText(Path.Combine(nSessions,"p2-copy.jsonl"),
                        jLine(bjt(13,17,0,0),"session_meta",p2Meta)+proPrimary(p2At,p2Tot,p2Lst,32,r19Reset,"pro"));
                }
                if (nk=="conflict-p2-copy")
                {
                    File.WriteAllText(Path.Combine(nSessions,"p2-conflict.jsonl"),
                        jLine(bjt(13,17,0,0),"session_meta",new {id=p2Th,session_id=p2Th,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                        proPrimary(p2At,p2Tot,p2Lst,32,r19Reset,"pro"));
                }
                if (!LocalUsage.Prewarm(nHome,false)) throw new Exception("Rule 19 scan failed: "+nk);
                var nSync=LocalUsage.ReadSyncBuckets(nHome,r19Now,KeyA);
                Expect(((string[])nSync["partialDays"]).Length>0 ? 1 : 0,nk=="record-match" ? 0 : 1,"Rule 19 protection: "+nk);
                if (nk.StartsWith("overlap"))
                    Expect(((List<long[]>)nSync["buckets"]).Sum(r=>r[2]+r[6]),680913,"Overlapping last_token_usage stays withheld (only p1 680913 billed)");
            }
        }
    }
    private static byte[] MakeZstdRleFrame(string prefix, int padSpaces, string suffix)
    {
        // Valid single-segment Zstd frame with raw + RLE + raw blocks so compressed bytes << uncompressed bytes.
        var a=Encoding.UTF8.GetBytes(prefix);
        var b=Encoding.UTF8.GetBytes(suffix);
        int total=a.Length+padSpaces+b.Length;
        using (var ms=new MemoryStream())
        {
            ms.Write(new byte[]{0x28,0xb5,0x2f,0xfd,0xa0},0,5);
            ms.Write(BitConverter.GetBytes(total),0,4);
            // Raw block (not last)
            int hdrA=(a.Length<<3)|0;
            ms.Write(new byte[]{(byte)(hdrA&0xff),(byte)((hdrA>>8)&0xff),(byte)((hdrA>>16)&0xff)},0,3);
            ms.Write(a,0,a.Length);
            // RLE block of spaces (not last): blockType=1
            int rem=padSpaces;
            while (rem>0)
            {
                int chunk=Math.Min(rem,65535);
                int hdrR=(chunk<<3)|2;
                ms.Write(new byte[]{(byte)(hdrR&0xff),(byte)((hdrR>>8)&0xff),(byte)((hdrR>>16)&0xff),0x20},0,4);
                rem-=chunk;
            }
            // Final raw block (last=1)
            int hdrB=(b.Length<<3)|1;
            ms.Write(new byte[]{(byte)(hdrB&0xff),(byte)((hdrB>>8)&0xff),(byte)((hdrB>>16)&0xff)},0,3);
            ms.Write(b,0,b.Length);
            return ms.ToArray();
        }
    }
    private static void Rule21Regressions()
    {
        var tz8=TimeSpan.FromHours(8);
        Func<int,int,int,int,DateTimeOffset> bjt=(day,h,m,s)=>new DateTimeOffset(2026,12,day,h,m,s,0,tz8);
        long r21Reset=bjt(18,12,0,0).ToUnixTimeSeconds(), r21ResetB=r21Reset+3600;
        var r21Now=bjt(15,13,30,0);
        Action clearHistory=()=>{
            var hDir=Path.Combine(TestIndexDirectory,"account-usage-history");
            if (Directory.Exists(hDir)) Directory.Delete(hDir,true);
            Directory.CreateDirectory(hDir);
        };
        Action<string,DateTimeOffset,double,long,string> writeHist=(acctKey,at,used,reset,seg)=>{
            var dir=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"account-usage-history",
                acctKey.TrimEnd('=').Replace('+','-').Replace('/','_'))).FullName;
            var file=Path.Combine(dir,at.UtcDateTime.ToString("yyyy-MM-dd")+".jsonl");
            File.AppendAllText(file,Json.Serialize(new {at=at.ToString("o"),used=used,reset=reset,segment=seg})+"\n");
        };
        Func<DateTimeOffset,string,object,string> jLine=(at,type,payload)=>
            Json.Serialize(new {timestamp=at.ToString("o"),type=type,payload=payload})+"\n";
        Func<long,long,long,long,object> tok=(inp,cac,cw,outp)=>cw>=0
            ? (object)new {input_tokens=inp,cached_input_tokens=cac,cache_write_input_tokens=cw,output_tokens=outp,reasoning_output_tokens=0,total_tokens=inp+outp}
            : (object)new {input_tokens=inp,cached_input_tokens=cac,output_tokens=outp,reasoning_output_tokens=0,total_tokens=inp+outp};
        Func<DateTimeOffset,object,object,double,long,string,string> cnt=(at,tot,lst,used,res,plan)=>{
            var info=new Map { {"total_token_usage",tot} };
            if (lst!=null) info["last_token_usage"]=lst;
            object lim=plan==null ? null : (object)new Map {
                {"limit_id","codex"}, {"plan_type",plan},
                {"primary",new {used_percent=used,window_minutes=10080,resets_at=res}}
            };
            return jLine(at,"event_msg",new {type="token_count",info=info,rate_limits=lim});
        };
        Action seedHistory=()=>{
            clearHistory();
            writeHist(KeyA,bjt(12,9,0,0),10,r21Reset,"seg1");
            writeHist(KeyA,bjt(12,11,0,0),12,r21Reset,"seg1");
            writeHist(KeyA,bjt(13,9,0,0),15,r21Reset,"seg2");
            writeHist(KeyA,bjt(13,11,0,0),18,r21Reset,"seg2");
            writeHist(KeyA,bjt(15,12,50,0),25,r21Reset,"seg3");
            writeHist(KeyA,bjt(15,13,5,0),25,r21Reset,"seg3");
            writeHist(KeyA,bjt(15,13,12,0),26,r21Reset,"seg4");
            writeHist(KeyA,bjt(15,13,25,0),27,r21Reset,"seg4");
        };

        // 1. Multi-page history_base.thread_id -> physical rollout filename PageId + global ordinal + rotated session_id
        //    + opening cache_write from token_usage_record (scanner line 1037) + isolated prior source/turn compactions
        //    + compressed/plain equivalent copies + Rule 20->21 upgrade + offline verify=-1 return + tail suffix preserving PageId!
        seedHistory();
        {
            var mHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r21-multipage")).FullName;
            var mSess=Directory.CreateDirectory(Path.Combine(mHome,"sessions")).FullName;
            var mArch=Directory.CreateDirectory(Path.Combine(mHome,"archived_sessions")).FullName;
            string s1="019a0000-0000-7000-8000-000000000001";
            string p2Id="019a0000-0000-7000-8000-000000000002";
            string p3Id="019a0000-0000-7000-8000-000000000003";

            // Page 1 (rollout filename ends in s1): 1 official response + 1 isolated unknown compaction (stays reason="source") + 1 official anchor.
            string p1Text=
                jLine(bjt(12,9,10,0),"session_meta",new {id=s1,session_id="sess-a",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                jLine(bjt(12,9,11,0),"event_msg",new {type="task_started",root_turn_id="rt-1",turn_id="rt-1"})+
                jLine(bjt(12,9,12,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-1",response_id="r-p1-1",model="gpt-6.3-astra",usage=tok(1000,200,100,50)})+
                cnt(bjt(12,9,13,0),tok(1000,200,100,50),tok(1000,200,100,50),10,r21Reset,"pro")+
                // Isolated unknown compaction (no surrounding turn official anchor after it -> stays reason="source")
                jLine(bjt(12,9,20,0),"event_msg",new {type="task_started",root_turn_id="rt-u",turn_id="rt-u"})+
                jLine(bjt(12,9,21,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-u",response_id="r-p1-unk",model="gpt-6.3-astra",usage=tok(300,100,-1,10)})+
                jLine(bjt(12,9,22,0),"compacted",new {message="ctx"})+
                cnt(bjt(12,9,23,0),tok(1000,200,100,50),tok(0,0,-1,0),10,0,null)+
                jLine(bjt(12,10,0,0),"event_msg",new {type="task_started",root_turn_id="rt-2",turn_id="rt-2"})+
                jLine(bjt(12,10,1,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-2",response_id="r-p1-2",model="gpt-6.3-astra",usage=tok(2000,400,200,100)})+
                cnt(bjt(12,10,2,0),tok(3000,600,300,150),tok(2000,400,200,100),11,r21Reset,"pro")+
                "{\"type\":\"response_item\",\"payload\":{}}\n";
            int p1Lines=p1Text.Count(c=>c=='\n');
            long p1Bytes=Encoding.UTF8.GetByteCount(p1Text);
            File.WriteAllText(Path.Combine(mSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1Text);

            // Page 2 (rollout filename ends in p2Id, internal id STILL s1, rotated session_id="sess-b"):
            // includes bracketed unknown compaction (projects to reason="turn"!) + suffix after cut, compressed in archived_sessions AND plain copy!
            string p2Head=
                jLine(bjt(13,9,10,0),"session_meta",new {id=s1,session_id="sess-b",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id=s1,session_id="sess-a",end_ordinal_exclusive=p1Lines,end_byte_offset=p1Bytes}})+
                jLine(bjt(13,9,11,0),"event_msg",new {type="task_started",root_turn_id="rt-3",turn_id="rt-3"})+
                jLine(bjt(13,9,12,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-3",response_id="r-p2-1",model="gpt-6.3-astra",usage=tok(500,100,50,20)})+
                cnt(bjt(13,9,13,0),tok(3500,700,350,170),tok(500,100,-1,20),15,r21Reset,"pro")+
                // Bracketed compaction in rt-3 (rate_limits=null, projects to reason="turn" via surrounding rt-3 verified calls!)
                jLine(bjt(13,9,15,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-3",response_id="r-p2-turnc",model="gpt-6.3-astra",usage=tok(400,50,-1,15)})+
                jLine(bjt(13,9,16,0),"compacted",new {message="ctx"})+
                cnt(bjt(13,9,17,0),tok(3500,700,350,170),tok(0,0,-1,0),15,0,null)+
                jLine(bjt(13,9,20,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-3",response_id="r-p2-2",model="gpt-6.3-astra",usage=tok(600,100,60,30)})+
                cnt(bjt(13,9,21,0),tok(4100,800,410,200),tok(600,100,60,30),16,r21Reset,"pro")+
                jLine(bjt(15,13,0,0),"event_msg",new {type="task_started",root_turn_id="rt-4",turn_id="rt-4"})+
                jLine(bjt(15,13,1,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-4",response_id="r-p2-anchor",model="gpt-6.3-astra",usage=tok(900,200,90,40)})+
                cnt(bjt(15,13,2,0),tok(5000,1000,500,240),tok(900,200,90,40),25,r21Reset,"pro");
            string p2PadPre="{\"type\":\"response_item\",\"payload\":{\"pad\":\"";
            string p2PadSuf="\"}}\n";
            int padLen=30000;
            string p2CutText=p2Head+p2PadPre+new string(' ',padLen)+p2PadSuf;
            int p2CutLines=p2CutText.Count(c=>c=='\n');
            long p2CutBytes=Encoding.UTF8.GetByteCount(p2CutText);
            string p2Suffix=jLine(bjt(15,13,4,0),"event_msg",new {type="task_complete",root_turn_id="rt-4",turn_id="rt-4"});
            string p2ZstPath=Path.Combine(mArch,"rollout-2026-12-13T09-10-00-"+p2Id+".jsonl.zst");
            string p2PlainPath=Path.Combine(mSess,"rollout-2026-12-13T09-10-00-"+p2Id+".jsonl");
            byte[] p2ZstBytes=MakeZstdRleFrame(p2Head+p2PadPre,padLen,p2PadSuf+p2Suffix);
            Expect(p2ZstBytes.Length < p2CutBytes ? 1 : 0,1,"Test zst archive must be strictly smaller than decompressed cut offset");
            File.WriteAllBytes(p2ZstPath,p2ZstBytes);
            File.WriteAllText(p2PlainPath,p2CutText+p2Suffix);

            // Page 3 (rollout filename ends in p3Id, internal id STILL s1, history_base.thread_id = p2Id, global ordinal = p1Lines + p2CutLines):
            // Note: last_token_usage omits cache_write_input_tokens while token_usage_record carries 80 -> tests scanner line 1037!
            string p3Path=Path.Combine(mSess,"rollout-2026-12-15T13-13-00-"+p3Id+".jsonl");
            string p3Text=
                jLine(bjt(15,13,13,0),"session_meta",new {id=s1,session_id="sess-b",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id=p2Id,end_ordinal_exclusive=p1Lines+p2CutLines,end_byte_offset=p2CutBytes}})+
                jLine(bjt(15,13,14,0),"event_msg",new {type="task_started",root_turn_id="rt-5",turn_id="rt-5"})+
                jLine(bjt(15,13,14,10),"token_usage_record",new {thread_id=s1,root_turn_id="rt-5",response_id="r-p3-1",model="gpt-6.3-astra",usage=tok(800,100,80,30)})+
                cnt(bjt(15,13,14,20),tok(5800,1100,580,270),tok(800,100,-1,30),26,r21Reset,"pro");
            File.WriteAllText(p3Path,p3Text);

            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 21 multipage scan failed");
            Expect(LocalUsage.LedgerRulesVersion(mHome),24,"Rule 24 sets meta.rules=24");
            var view=LocalUsage.ReadSyncBuckets(mHome,r21Now,KeyA);
            var gInfo=view["gapInfo"] as Dictionary<string,object>;
            Expect(gInfo!=null && !gInfo.ContainsKey("openUntil") && !gInfo.ContainsKey("ranges") && gInfo.ContainsKey("slots") ? 1 : 0,1,
                "Multi-page E1/E2/E6 chain clears openUntil & ranges while preserving isolated 12-12 SOURCE_UNCONFIRMED slot");
            Expect(((long[])gInfo["slots"]).Length,1,"Exactly 1 isolated SOURCE_UNCONFIRMED 5-min slot remains");
            Expect(((string[])view["partialDays"]).Length,1,"Only the 12-12 UTC day of the isolated unknown compaction is partial");
            // Total = 1050 + 2100 + 520 + 415 (turn compaction!) + 630 + 940 + 830 = 6485 (12-12 unk 310 stays unbilled!)
            Expect(((List<long[]>)view["buckets"]).Sum(r=>r[2]+r[6]),6485,"Multi-page totals include turn-projected compaction (415) and exclude unconfirmed compaction (310)");
            Expect(LocalUsage.EventHasBaseline(mHome,s1+"/"+bjt(15,13,14,20).ToString("o")+"/5800/1100/270") ? 1 : 0,0,
                "Page 3 reconciled opening reading never forges HasBaseline=true");

            // Suffix append to Page 3 preserves PageId and stays reconciled across restart.
            File.AppendAllText(p3Path,cnt(bjt(15,13,16,0),tok(6000,1150,600,290),tok(200,50,20,20),26,r21Reset,"pro"));
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 21 suffix append failed");
            var afterAppend=LocalUsage.ReadSyncBuckets(mHome,r21Now,KeyA);
            var gAppend=afterAppend["gapInfo"] as Dictionary<string,object>;
            Expect(gAppend!=null && !gAppend.ContainsKey("openUntil") && ((long[])gAppend["slots"]).Length==1 ? 1 : 0,1,
                "Incremental suffix append on Page 3 keeps PageId and reconciliation intact");
            Expect(((List<long[]>)afterAppend["buckets"]).Sum(r=>r[2]+r[6]),6705,"Suffix append adds exact 220 tokens");

            // Negative: off-by-1 opening cache_write on Page 3 (581 instead of 580) MUST reject reconciliation!
            string p3BadCw=p3Text.Replace("\"cache_write_input_tokens\":580","\"cache_write_input_tokens\":581");
            File.WriteAllText(p3Path,p3BadCw);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 21 bad cw scan failed");
            var cwView=LocalUsage.ReadSyncBuckets(mHome,r21Now,KeyA);
            var cwInfo=cwView["gapInfo"] as Dictionary<string,object>;
            Expect(cwInfo!=null && (cwInfo.ContainsKey("openUntil") || cwInfo.ContainsKey("ranges")) ? 1 : 0,1,
                "Multi-page opening cache_write off-by-1 must retain gap protection");
            File.WriteAllText(p3Path,p3Text);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 21 restore scan failed");

            // Frames older than Rule 21 lack page coordinates and require a fresh scan.
            var oldWrite=DateTime.UtcNow.AddMinutes(-5);
            File.SetLastWriteTimeUtc(p2ZstPath,oldWrite);
            File.SetLastWriteTimeUtc(p2PlainPath,oldWrite);
            File.SetLastWriteTimeUtc(p3Path,oldWrite);
            LocalUsage.SimulateRules20Ledger(mHome,p3Path);
            string detZst=Path.Combine(mHome,"p2.zst.off"), detPlain=Path.Combine(mHome,"p2.plain.off");
            File.Move(p2ZstPath,detZst); File.Move(p2PlainPath,detPlain);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 20->23 offline upgrade failed");
            Expect(LocalUsage.LedgerRulesVersion(mHome),24,"Rule 20->24 upgraded to 24 with Page 2 offline");
            Expect(LocalUsage.SourceVerify(mHome,p2ZstPath)==-1 && LocalUsage.SourceVerify(mHome,p2PlainPath)==-1 ? 1 : 0,1,
                "Offline Page 2 frames retain verify=-1 for rescan on return");
            Expect(LocalUsage.SourceVerify(mHome,p3Path,p3Id)>=0 ? 1 : 0,1,
                "Stale Rule 20 staging on available Page 3 was ignored and rescanned with page coordinates");
            var offView=LocalUsage.ReadSyncBuckets(mHome,r21Now,KeyA);
            Expect(((List<long[]>)offView["buckets"]).Sum(r=>r[2]+r[6]),6485,"Offline Rule 20->22 upgrade preserves all committed receipts");
            var offInfo=offView["gapInfo"] as Dictionary<string,object>;
            Expect(offInfo!=null && offInfo.ContainsKey("openUntil") ? 1 : 0,1,"Page 3 stays protected while Rule 20 Page 2 is offline without PageId");
            File.Move(detZst,p2ZstPath); File.Move(detPlain,p2PlainPath);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 21 offline return scan failed");
            var retView=LocalUsage.ReadSyncBuckets(mHome,r21Now,KeyA);
            var retInfo=retView["gapInfo"] as Dictionary<string,object>;
            Expect(retInfo!=null && !retInfo.ContainsKey("openUntil") && !retInfo.ContainsKey("ranges") && ((long[])retInfo["slots"]).Length==1 ? 1 : 0,1,
                "Returning Page 2 with identical timestamps rescans via verify=-1 and clears Page 3 open gap");

            // Upgrading from Rule 21/22 to Rule 23 marks offline archives verify=-1
            // so double-UUID names get rebuilt on return, while preserving stored
            // single-ID observations; a Rule 23 restart stays idempotent.
            LocalUsage.SimulatePriorRules(mHome,21);
            File.Move(p2ZstPath,detZst); File.Move(p2PlainPath,detPlain);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 21->23 offline upgrade failed");
            Expect(LocalUsage.LedgerRulesVersion(mHome),24,"Rule 21 is reprojected while both copies are offline");
            Expect(LocalUsage.SourceVerify(mHome,p2ZstPath,p2Id)==-1 && LocalUsage.SourceVerify(mHome,p2PlainPath,p2Id)==-1 ? 1 : 0,1,
                "Rule 21->23 marks offline sources verify=-1 for rescan on return");
            var upgraded=LocalUsage.ReadSyncBuckets(mHome,r21Now,KeyA);
            var gaps=upgraded["gapInfo"] as Dictionary<string,object>;
            Expect(((List<long[]>)upgraded["buckets"]).Sum(r=>r[2]+r[6]),6485,"Rule 21 stored observations restore confirmed usage");
            Expect(gaps!=null && !gaps.ContainsKey("openUntil") && !gaps.ContainsKey("ranges") &&
                ((long[])gaps["slots"]).SequenceEqual((long[])retInfo["slots"]) ? 1 : 0,1,
                "Rule 21 offline upgrade preserves the exact unconfirmed slot");
            File.Move(detZst,p2ZstPath); File.Move(detPlain,p2PlainPath);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 23 return scan failed");
            long zstVerify=LocalUsage.SourceVerify(mHome,p2ZstPath,p2Id);
            long plainVerify=LocalUsage.SourceVerify(mHome,p2PlainPath,p2Id);
            Expect(zstVerify>=0 && plainVerify>=0 ? 1 : 0,1,"Returning offline copies clear verify=-1 on Rule 23");
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 23 idempotent restart failed");
            Expect(LocalUsage.SourceVerify(mHome,p2ZstPath,p2Id)==zstVerify &&
                LocalUsage.SourceVerify(mHome,p2PlainPath,p2Id)==plainVerify ? 1 : 0,1,
                "Rule 23 restart is idempotent");
        }

        // 2. E5 Compressed .jsonl.zst fork parent (compressedLen << cutBytes) + plain & zst +1 byte negative controls!
        seedHistory();
        {
            foreach (var mode in new[]{"zst-ok","plain-ok","both-copies-ok","plain-byte-plus1","zst-byte-plus1","zst-row-plus1"})
            {
                var fHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r21-e5-"+mode)).FullName;
                var fSess=Directory.CreateDirectory(Path.Combine(fHome,"sessions")).FullName;
                var fArch=Directory.CreateDirectory(Path.Combine(fHome,"archived_sessions")).FullName;
                string parentId="019a0000-0000-7000-8000-0000000000e5";
                string childId="019a0000-0000-7000-8000-0000000000e6";
                string pPre=
                    jLine(bjt(15,12,51,0),"session_meta",new {id=parentId,session_id=parentId,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                    cnt(bjt(15,12,52,0),tok(200000,190000,1000,500),tok(200000,190000,1000,500),25,r21Reset,"pro");
                string padPre="{\"type\":\"response_item\",\"payload\":{\"pad\":\"";
                string padSuf="\"}}\n";
                int padLen=32000;
                string pSuffix=jLine(bjt(15,12,55,0),"event_msg",new {type="task_complete",root_turn_id="rt-s",turn_id="rt-s"});
                string pCutText=pPre+padPre+new string(' ',padLen)+padSuf;
                int cutLine=pCutText.Count(c=>c=='\n');
                long cutBytes=Encoding.UTF8.GetByteCount(pCutText);
                byte[] zst=MakeZstdRleFrame(pPre+padPre,padLen,padSuf+pSuffix);
                Expect(zst.Length < cutBytes ? 1 : 0,1,"E5 zst parent compressed length < cut byte offset ("+mode+")");
                if (mode.StartsWith("zst") || mode=="both-copies-ok")
                    File.WriteAllBytes(Path.Combine(fArch,"rollout-2026-12-15T12-51-00-"+parentId+".jsonl.zst"),zst);
                if (mode.StartsWith("plain") || mode=="both-copies-ok")
                    File.WriteAllText(Path.Combine(fSess,"rollout-2026-12-15T12-51-00-"+parentId+".jsonl"),pCutText+pSuffix);
                int cOrd=mode=="zst-row-plus1" ? cutLine+1 : cutLine;
                long cByte=mode.EndsWith("byte-plus1") ? cutBytes+1 : cutBytes;
                File.WriteAllText(Path.Combine(fSess,"rollout-2026-12-15T13-00-00-"+childId+".jsonl"),
                    jLine(bjt(15,13,0,0),"session_meta",new {id=childId,session_id=childId,forked_from_id=parentId,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id=parentId,end_ordinal_exclusive=cOrd,end_byte_offset=cByte}})+
                    cnt(bjt(15,13,2,0),tok(210000,195000,1200,600),tok(10000,5000,200,100),25,r21Reset,"pro"));
                if (!LocalUsage.Prewarm(fHome,false)) throw new Exception("Rule 21 E5 scan failed: "+mode);
                var fView=LocalUsage.ReadSyncBuckets(fHome,r21Now,KeyA);
                bool expectOk=mode.EndsWith("-ok");
                Expect(((string[])fView["partialDays"]).Length==0 ? 1 : 0,expectOk ? 1 : 0,"Rule 21 E5 fork cut validation: "+mode);
                Expect(((List<long[]>)fView["buckets"]).Sum(r=>r[2]+r[6]),210600,"Rule 21 E5 exact total: "+mode);
            }
        }

        // A compaction is attributed only during projection. Its presence
        // must not prevent replay correction or erase a real new response.
        foreach (bool independent in new[]{false,true})
        {
            var dir=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r21-repeat-"+independent)).FullName;
            var files=Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName;
            const string thread="019a0000-0000-7000-8000-0000000000e4";
            var total=tok(25208609,24404224,-1,149797);
            var last=tok(189028,188416,-1,498);
            var initial=tok(25019581,24215808,-1,149299);
            string head=jLine(bjt(15,12,51,0),"session_meta",new {id=thread,session_id=thread,
                creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                jLine(bjt(15,12,51,1),"event_msg",new {type="task_started",root_turn_id="t",turn_id="t"})+
                cnt(bjt(15,12,52,0),initial,initial,25,r21Reset,"pro")+
                jLine(bjt(15,12,53,0),"token_usage_record",new {thread_id=thread,root_turn_id="t",
                    response_id="c",model="gpt-6.3-astra",usage=tok(450134,14976,-1,2467)})+
                jLine(bjt(15,12,53,1),"compacted",new {message="ctx"})+
                cnt(bjt(15,12,53,2),initial,tok(0,0,-1,0),25,0,null)+
                jLine(bjt(15,12,54,0),"token_usage_record",new {thread_id=thread,root_turn_id="t",
                    response_id="first",model="gpt-6.3-astra",usage=last})+
                cnt(bjt(15,12,54,1),total,last,25,r21Reset,"pro");
            File.WriteAllText(Path.Combine(files,thread+".jsonl"),head);
            string child=jLine(bjt(15,13,12,1),"session_meta",new {id=thread,session_id=thread,
                creator_account_id="fixture-a",account_scoped=true,model_provider="openai",history_mode="paginated",
                history_base=new {thread_id=thread,end_ordinal_exclusive=8,end_byte_offset=Encoding.UTF8.GetByteCount(head)}});
            if (independent) child+=
                jLine(bjt(15,13,12,2),"event_msg",new {type="task_started",root_turn_id="u",turn_id="u"})+
                jLine(bjt(15,13,12,3),"token_usage_record",new {thread_id=thread,root_turn_id="u",
                    response_id="second",model="gpt-6.3-astra",usage=last});
            File.WriteAllText(Path.Combine(files,"child.jsonl"),child+cnt(bjt(15,13,12,4),total,last,26,r21Reset,"pro"));
            if (!LocalUsage.Prewarm(dir,false)) throw new Exception("Compaction replay scan failed");
            var view=LocalUsage.ReadSyncBuckets(dir,r21Now,KeyA);
            Expect(((List<long[]>)view["buckets"]).Sum(r=>r[2]+r[6]),25358406+452601+(independent?189526:0),
                "Separate earlier attributed compaction from a later replay, independent="+independent);
            Expect(((Map)view["gapInfo"]).ContainsKey(independent?"openUntil":"ranges") ? 1 : 0,1,
                "Retain protection when responding again with identical counters, independent="+independent);
        }

        // E7: compression can report a context length in total_tokens despite
        // zero input/output. An independent response prevents automatic closure.
        {
            var dir=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r21-compaction")).FullName;
            var files=Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName;
            const string thread="019a0000-0000-7000-8000-0000000000e7";
            var total=tok(136213573,134762368,-1,804293);
            string head=jLine(bjt(15,12,51,0),"session_meta",new {id=thread,session_id=thread,
                creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                cnt(bjt(15,12,52,0),total,total,25,r21Reset,"pro");
            File.WriteAllText(Path.Combine(files,thread+".jsonl"),head+
                cnt(bjt(15,13,16,0),tok(136213614,134762378,-1,804294),tok(41,10,-1,1),26,r21Reset,"pro"));
            string child=jLine(bjt(15,13,12,1),"session_meta",new {id=thread,session_id=thread,
                creator_account_id="fixture-a",account_scoped=true,model_provider="openai",history_mode="paginated",
                history_base=new {thread_id=thread,end_ordinal_exclusive=2,end_byte_offset=Encoding.UTF8.GetByteCount(head)}})+
                jLine(bjt(15,13,13,0),"event_msg",new {type="task_started",root_turn_id="rt-c",turn_id="rt-c"})+
                jLine(bjt(15,13,13,1),"token_usage_record",new {thread_id=thread,root_turn_id="rt-c",
                    response_id="r-c",model="gpt-6.3-astra",usage=tok(363453,363264,-1,4619)})+
                jLine(bjt(15,13,13,2),"compacted",new {message="ctx"})+
                cnt(bjt(15,13,13,3),total,new {input_tokens=0,cached_input_tokens=0,output_tokens=0,total_tokens=45214},26,r21Reset,"pro");
            File.WriteAllText(Path.Combine(files,"continuation.jsonl"),child);
            if (!LocalUsage.Prewarm(dir,false)) throw new Exception("Compaction scan failed");
            var view=LocalUsage.ReadSyncBuckets(dir,r21Now,KeyA);
            var gaps=(Map)view["gapInfo"];
            Expect(gaps.ContainsKey("ranges") && !gaps.ContainsKey("openUntil") ? 1 : 0,1,
                "Intervening response retains bounded protection");
            Expect(((List<long[]>)view["buckets"]).Sum(r=>r[2]+r[6]),137017908,
                "Count the independent suffix exactly once and never charge context length");
        }

        // Non-isolated unknowns at the anchor, catch-ups and explicit API usage still veto.
        seedHistory();
        {
            foreach (var badKind in new[]{"unk-at-anchor","unk-after-anchor","unk-catchup","prior-api","wrong-acct-turn"})
            {
                seedHistory();
                if (badKind=="wrong-acct-turn")
                {
                    writeHist(KeyB,bjt(12,9,10,0),10,r21ResetB,"segB");
                    writeHist(KeyB,bjt(12,9,30,0),10,r21ResetB,"segB");
                }
                var bHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r21-bad-"+badKind)).FullName;
                var bSess=Directory.CreateDirectory(Path.Combine(bHome,"sessions")).FullName;
                string sId="019a0000-0000-7000-8000-0000000000b1";
                string p2="019a0000-0000-7000-8000-0000000000b2";
                var sb=new StringBuilder();
                sb.Append(jLine(bjt(12,9,0,0),"session_meta",new {id=sId,session_id=sId,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"}));
                if (badKind=="prior-api")
                {
                    sb.Append(cnt(bjt(12,9,10,0),tok(1000,0,-1,0),tok(1000,0,-1,0),10,r21Reset,"api"));
                    sb.Append(cnt(bjt(15,13,2,0),tok(5000,0,-1,0),tok(4000,0,-1,0),25,r21Reset,"pro"));
                }
                else if (badKind=="unk-catchup")
                {
                    sb.Append(cnt(bjt(12,9,10,0),tok(1000,0,-1,0),tok(1000,0,-1,0),10,r21Reset,"pro"));
                    sb.Append(cnt(bjt(12,9,20,0),tok(3000,0,-1,0),tok(500,0,-1,0),10,0,null)); // aggregate catch-up UnknownOrigin
                    sb.Append(cnt(bjt(15,13,2,0),tok(5000,0,-1,0),tok(2000,0,-1,0),25,r21Reset,"pro"));
                }
                else if (badKind=="unk-at-anchor")
                {
                    sb.Append(cnt(bjt(15,13,2,0),tok(5000,0,-1,0),tok(5000,0,-1,0),25,0,null));
                }
                else if (badKind=="unk-after-anchor")
                {
                    sb.Append(cnt(bjt(15,13,2,0),tok(5000,0,-1,0),tok(5000,0,-1,0),25,r21Reset,"pro"));
                    sb.Append(jLine(bjt(15,13,3,0),"event_msg",new {type="task_started",root_turn_id="rt-x",turn_id="rt-x"}));
                    sb.Append(jLine(bjt(15,13,3,1),"token_usage_record",new {thread_id=sId,root_turn_id="rt-x",response_id="r-after",model="gpt-6.3-astra",usage=tok(300,0,-1,0)}));
                    sb.Append(jLine(bjt(15,13,3,2),"compacted",new {message="ctx"}));
                    sb.Append(cnt(bjt(15,13,3,3),tok(5000,0,-1,0),tok(0,0,-1,0),25,0,null));
                }
                else // wrong-acct-turn
                {
                    sb.Append(jLine(bjt(12,9,11,0),"event_msg",new {type="task_started",root_turn_id="rt-b",turn_id="rt-b"}));
                    sb.Append(cnt(bjt(12,9,12,0),tok(1000,0,-1,0),tok(1000,0,-1,0),10,r21ResetB,"pro"));
                    sb.Append(jLine(bjt(12,9,15,0),"token_usage_record",new {thread_id=sId,root_turn_id="rt-b",response_id="r-b-comp",model="gpt-6.3-astra",usage=tok(200,0,-1,0)}));
                    sb.Append(jLine(bjt(12,9,16,0),"compacted",new {message="ctx"}));
                    sb.Append(cnt(bjt(12,9,17,0),tok(1000,0,-1,0),tok(0,0,-1,0),10,0,null));
                    sb.Append(cnt(bjt(12,9,20,0),tok(2000,0,-1,0),tok(1000,0,-1,0),10,r21ResetB,"pro"));
                    sb.Append(cnt(bjt(15,13,2,0),tok(5000,0,-1,0),tok(3000,0,-1,0),25,r21Reset,"pro"));
                }
                string p1Str=sb.ToString();
                File.WriteAllText(Path.Combine(bSess,"rollout-2026-12-12T09-00-00-"+sId+".jsonl"),p1Str);
                File.WriteAllText(Path.Combine(bSess,"rollout-2026-12-15T13-13-00-"+p2+".jsonl"),
                    jLine(bjt(15,13,13,0),"session_meta",new {id=sId,session_id=sId,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id=sId,end_ordinal_exclusive=p1Str.Count(c=>c=='\n'),end_byte_offset=Encoding.UTF8.GetByteCount(p1Str)}})+
                    cnt(bjt(15,13,14,0),tok(5800,0,-1,0),tok(800,0,-1,0),26,r21Reset,"pro"));
                if (!LocalUsage.Prewarm(bHome,false)) throw new Exception("Rule 21 bad scan failed: "+badKind);
                var bView=LocalUsage.ReadSyncBuckets(bHome,r21Now,KeyA);
                var bInfo=bView["gapInfo"] as Dictionary<string,object>;
                Expect(bInfo!=null && bInfo.ContainsKey("openUntil") ? 1 : 0,1,"Rule 21 non-isolated/API/wrong-account veto stays hard open: "+badKind);
            }
        }
    }
    private static void Rule23Regressions()
    {
        var tz8=TimeSpan.FromHours(8);
        Func<int,int,int,int,DateTimeOffset> bjt=(day,h,m,s)=>new DateTimeOffset(2026,12,day,h,m,s,0,tz8);
        long r23Reset=bjt(18,12,0,0).ToUnixTimeSeconds(), r23ResetB=r23Reset+3600;
        var r23Now=bjt(15,13,30,0);
        Action clearHistory=()=>{
            var hDir=Path.Combine(TestIndexDirectory,"account-usage-history");
            if (Directory.Exists(hDir)) Directory.Delete(hDir,true);
            Directory.CreateDirectory(hDir);
        };
        Action<string,DateTimeOffset,double,long,string> writeHist=(acctKey,at,used,reset,seg)=>{
            var dir=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"account-usage-history",
                acctKey.TrimEnd('=').Replace('+','-').Replace('/','_'))).FullName;
            var file=Path.Combine(dir,at.UtcDateTime.ToString("yyyy-MM-dd")+".jsonl");
            File.AppendAllText(file,Json.Serialize(new {at=at.ToString("o"),used=used,reset=reset,segment=seg})+"\n");
        };
        Func<DateTimeOffset,string,object,string> jLine=(at,type,payload)=>
            Json.Serialize(new {timestamp=at.ToString("o"),type=type,payload=payload})+"\n";
        Func<long,long,long,long,object> tok=(inp,cac,cw,outp)=>cw>=0
            ? (object)new {input_tokens=inp,cached_input_tokens=cac,cache_write_input_tokens=cw,output_tokens=outp,reasoning_output_tokens=0,total_tokens=inp+outp}
            : (object)new {input_tokens=inp,cached_input_tokens=cac,output_tokens=outp,reasoning_output_tokens=0,total_tokens=inp+outp};
        Func<DateTimeOffset,object,object,double,long,string,string> cnt=(at,tot,lst,used,res,plan)=>{
            var info=new Map { {"total_token_usage",tot} };
            if (lst!=null) info["last_token_usage"]=lst;
            object lim=plan==null ? null : (object)new Map {
                {"limit_id","codex"}, {"plan_type",plan},
                {"primary",new {used_percent=used,window_minutes=10080,resets_at=res}}
            };
            return jLine(at,"event_msg",new {type="token_count",info=info,rate_limits=lim});
        };
        Action seedHistory=()=>{
            clearHistory();
            writeHist(KeyA,bjt(12,9,0,0),10,r23Reset,"seg1");
            writeHist(KeyA,bjt(12,11,0,0),12,r23Reset,"seg1");
            writeHist(KeyA,bjt(13,9,0,0),15,r23Reset,"seg2");
            writeHist(KeyA,bjt(13,11,0,0),18,r23Reset,"seg2");
            writeHist(KeyA,bjt(15,12,50,0),25,r23Reset,"seg3");
            writeHist(KeyA,bjt(15,13,5,0),25,r23Reset,"seg3");
            writeHist(KeyA,bjt(15,13,12,0),26,r23Reset,"seg4");
            writeHist(KeyA,bjt(15,13,25,0),27,r23Reset,"seg4");
        };
        Func<Map,string,long> pagStat=(q,k)=>Convert.ToInt64(((Map)q["pagination"])[k]);

        // 1. Real Codex double-UUID filenames (<ThreadUUID>_<PageUUID>), Rule 22->23 upgrade
        //    (stale extV5 staging ignored, offline verify=-1 return, interrupted Rule 23 resume,
        //    orphan preservation, idempotent restart) + Doctor pagination counts!
        seedHistory();
        {
            var mHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r23-double-uuid")).FullName;
            var mSess=Directory.CreateDirectory(Path.Combine(mHome,"sessions")).FullName;
            var mArch=Directory.CreateDirectory(Path.Combine(mHome,"archived_sessions")).FullName;
            string s1="019b0000-0000-7000-8000-000000000001";
            string p2Id="019b0000-0000-7000-8000-000000000002";
            string p3Id="019b0000-0000-7000-8000-000000000003";
            string orphanId="019b0000-0000-7000-8000-000000000099";

            string orphanPath=Path.Combine(mSess,"rollout-2026-12-12T09-05-00-"+orphanId+".jsonl");
            File.WriteAllText(orphanPath,
                jLine(bjt(12,9,5,0),"session_meta",new {id=orphanId,session_id=orphanId,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                cnt(bjt(12,9,6,0),tok(100,0,-1,10),tok(100,0,-1,10),10,r23Reset,"pro"));

            string p1Text=
                jLine(bjt(12,9,10,0),"session_meta",new {id=s1,session_id="sess-a",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                jLine(bjt(12,9,11,0),"event_msg",new {type="task_started",root_turn_id="rt-1",turn_id="rt-1"})+
                jLine(bjt(12,9,12,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-1",response_id="r23-p1-1",model="gpt-6.3-astra",usage=tok(1000,200,100,50)})+
                cnt(bjt(12,9,13,0),tok(1000,200,100,50),tok(1000,200,100,50),10,r23Reset,"pro")+
                jLine(bjt(12,9,20,0),"event_msg",new {type="task_started",root_turn_id="rt-u",turn_id="rt-u"})+
                jLine(bjt(12,9,21,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-u",response_id="r23-p1-unk",model="gpt-6.3-astra",usage=tok(300,100,-1,10)})+
                jLine(bjt(12,9,22,0),"compacted",new {message="ctx"})+
                cnt(bjt(12,9,23,0),tok(1000,200,100,50),tok(0,0,-1,0),10,0,null)+
                jLine(bjt(12,10,0,0),"event_msg",new {type="task_started",root_turn_id="rt-2",turn_id="rt-2"})+
                jLine(bjt(12,10,1,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-2",response_id="r23-p1-2",model="gpt-6.3-astra",usage=tok(2000,400,200,100)})+
                cnt(bjt(12,10,2,0),tok(3000,600,300,150),tok(2000,400,200,100),11,r23Reset,"pro")+
                "{\"type\":\"response_item\",\"payload\":{}}\n";
            int p1Lines=p1Text.Count(c=>c=='\n');
            long p1Bytes=Encoding.UTF8.GetByteCount(p1Text);
            string p1Path=Path.Combine(mSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl");
            File.WriteAllText(p1Path,p1Text);

            string p2Head=
                jLine(bjt(13,9,10,0),"session_meta",new {id=s1,session_id="sess-b",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id=s1,session_id="sess-a",end_ordinal_exclusive=p1Lines,end_byte_offset=p1Bytes}})+
                jLine(bjt(13,9,11,0),"event_msg",new {type="task_started",root_turn_id="rt-3",turn_id="rt-3"})+
                jLine(bjt(13,9,12,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-3",response_id="r23-p2-1",model="gpt-6.3-astra",usage=tok(500,100,50,20)})+
                cnt(bjt(13,9,13,0),tok(3500,700,350,170),tok(500,100,-1,20),15,r23Reset,"pro")+
                jLine(bjt(13,9,15,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-3",response_id="r23-p2-turnc",model="gpt-6.3-astra",usage=tok(400,50,-1,15)})+
                jLine(bjt(13,9,16,0),"compacted",new {message="ctx"})+
                cnt(bjt(13,9,17,0),tok(3500,700,350,170),tok(0,0,-1,0),15,0,null)+
                jLine(bjt(13,9,20,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-3",response_id="r23-p2-2",model="gpt-6.3-astra",usage=tok(600,100,60,30)})+
                cnt(bjt(13,9,21,0),tok(4100,800,410,200),tok(600,100,60,30),16,r23Reset,"pro")+
                jLine(bjt(15,13,0,0),"event_msg",new {type="task_started",root_turn_id="rt-4",turn_id="rt-4"})+
                jLine(bjt(15,13,1,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-4",response_id="r23-p2-anchor",model="gpt-6.3-astra",usage=tok(900,200,90,40)})+
                cnt(bjt(15,13,2,0),tok(5000,1000,500,240),tok(900,200,90,40),25,r23Reset,"pro");
            string p2PadPre="{\"type\":\"response_item\",\"payload\":{\"pad\":\"";
            string p2PadSuf="\"}}\n";
            int padLen=20000;
            string p2CutText=p2Head+p2PadPre+new string(' ',padLen)+p2PadSuf;
            int p2CutLines=p2CutText.Count(c=>c=='\n');
            long p2CutBytes=Encoding.UTF8.GetByteCount(p2CutText);
            string p2Suffix=jLine(bjt(15,13,4,0),"event_msg",new {type="task_complete",root_turn_id="rt-4",turn_id="rt-4"});
            string p2ZstPath=Path.Combine(mArch,"rollout-2026-12-13T09-10-00-"+s1+"_"+p2Id+".jsonl.zst");
            File.WriteAllBytes(p2ZstPath,MakeZstdRleFrame(p2Head+p2PadPre,padLen,p2PadSuf+p2Suffix));

            string p3Path=Path.Combine(mSess,"rollout-2026-12-15T13-13-00-"+s1+"_"+p3Id+".jsonl");
            string p3Text=
                jLine(bjt(15,13,13,0),"session_meta",new {id=s1,session_id="sess-b",creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id=p2Id,end_ordinal_exclusive=p1Lines+p2CutLines,end_byte_offset=p2CutBytes}})+
                jLine(bjt(15,13,14,0),"event_msg",new {type="task_started",root_turn_id="rt-5",turn_id="rt-5"})+
                jLine(bjt(15,13,14,10),"token_usage_record",new {thread_id=s1,root_turn_id="rt-5",response_id="r23-p3-1",model="gpt-6.3-astra",usage=tok(800,100,80,30)})+
                cnt(bjt(15,13,14,20),tok(5800,1100,580,270),tok(800,100,-1,30),26,r23Reset,"pro");
            File.WriteAllText(p3Path,p3Text);

            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 23 double-UUID clean scan failed");
            Expect(LocalUsage.LedgerRulesVersion(mHome),24,"Rule 24 clean scan sets meta.rules=24");
            Expect(LocalUsage.UserVersion(mHome),0,"Committed Rule 23 scan resets PRAGMA user_version=0");
            var qClean=new Map();
            var viewClean=LocalUsage.ReadSyncBuckets(mHome,r23Now,KeyA,quality:qClean);
            var gClean=viewClean["gapInfo"] as Map;
            Expect(gClean!=null && !gClean.ContainsKey("openUntil") && !gClean.ContainsKey("ranges") && ((long[])gClean["slots"]).Length==1 ? 1 : 0,1,
                "Double-UUID 3-page chain reconciles cleanly while preserving 12-12 SOURCE_UNCONFIRMED slot");
            Expect(((List<long[]>)viewClean["buckets"]).Sum(r=>r[2]+r[6]),6595,"Double-UUID total = 110 (orphan) + 6485 (thread with turn compaction)");
            Expect(viewClean.ContainsKey("pagination") ? 1 : 0,0,"Pagination diagnostics never enter sync snapshot");
            Expect(pagStat(qClean,"reconciled"),2,"Clean 3-page chain records 2 reconciled seams");
            Expect(pagStat(qClean,"unrecognizedFiles")+pagStat(qClean,"missingPredecessor")+pagStat(qClean,"coordinateMismatch")+pagStat(qClean,"copyConflict")+pagStat(qClean,"bounded"),0,
                "Clean 3-page chain records 0 pagination errors");

            // Rule 22 -> Rule 23 upgrade with stale extV5 staging (has LineEnds, PageId=null!),
            // Page 2 offline, and orphan deleted:
            var oldWrite=DateTime.UtcNow.AddMinutes(-5);
            File.SetLastWriteTimeUtc(p1Path,oldWrite);
            File.SetLastWriteTimeUtc(p2ZstPath,oldWrite);
            File.SetLastWriteTimeUtc(p3Path,oldWrite);
            File.Delete(orphanPath);
            LocalUsage.SimulateRules22DoubleUuidLedger(mHome,stageFile:p3Path,stripPageIdFiles:new[]{p2ZstPath,p3Path});
            string detP2=Path.Combine(mHome,"p2.zst.off");
            File.Move(p2ZstPath,detP2);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 22->23 offline upgrade failed");
            Expect(LocalUsage.LedgerRulesVersion(mHome),24,"Rule 22->24 upgraded to 24");
            Expect(LocalUsage.SourceVerify(mHome,p2ZstPath),-1,"Offline double-UUID Page 2 retains verify=-1");
            Expect(LocalUsage.SourceVerify(mHome,p3Path,p3Id)>=0 ? 1 : 0,1,
                "Stale Rule 22 extV5 staging with LineEnds and null PageId was NOT skipped; Page 3 rebuilt PageId");
            Expect(LocalUsage.SourceVerify(mHome,orphanPath),-1,"Deleted orphan source preserved with verify=-1");
            var qOff=new Map();
            var offView=LocalUsage.ReadSyncBuckets(mHome,r23Now,KeyA,quality:qOff);
            var offInfo=offView["gapInfo"] as Map;
            Expect(offInfo!=null && offInfo.ContainsKey("openUntil") ? 1 : 0,1,"Page 3 stays protected while Rule 22 Page 2 is offline");
            Expect(((List<long[]>)offView["buckets"]).Sum(r=>r[2]+r[6]),6595,"Rule 22->23 offline upgrade preserves orphan + committed usage");
            Expect(pagStat(qOff,"missingPredecessor"),1,"Offline Page 2 without PageId reports missingPredecessor=1");

            // Page 2 returns with original timestamps -> verify=-1 rescans -> clears gap!
            File.Move(detP2,p2ZstPath);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Rule 23 Page 2 return scan failed");
            Expect(LocalUsage.SourceVerify(mHome,p2ZstPath,p2Id)>=0 ? 1 : 0,1,"Returning Page 2 rebuilt PageId via verify=-1");
            var retView=LocalUsage.ReadSyncBuckets(mHome,r23Now,KeyA);
            var retInfo=retView["gapInfo"] as Map;
            Expect(retInfo!=null && !retInfo.ContainsKey("openUntil") && !retInfo.ContainsKey("ranges") && ((long[])retInfo["slots"]).Length==1 ? 1 : 0,1,
                "Returning Page 2 clears Page 3 open gap");

            // Interrupted Rule 23 upgrade resume: fresh staged Rule 23 row (verify=0) reused, stale row (verify=-1) rescanned!
            LocalUsage.SimulateInterruptedRule23Upgrade(mHome,freshFile:p2ZstPath,staleFile:p3Path);
            if (!LocalUsage.Prewarm(mHome,false)) throw new Exception("Interrupted Rule 23 resume failed");
            Expect(LocalUsage.LedgerRulesVersion(mHome),24,"Interrupted Rule 24 upgrade finished to rules=24");
            Expect(LocalUsage.UserVersion(mHome),0,"Interrupted Rule 23 resume resets PRAGMA user_version=0");
            Expect(LocalUsage.SourceVerify(mHome,p2ZstPath,p2Id)>=0 && LocalUsage.SourceVerify(mHome,p3Path,p3Id)>=0 ? 1 : 0,1,
                "Interrupted Rule 23 resume preserved fresh Page 2 and rescanned stale Page 3");
        }

        // 2. Legacy offline P5_legacy.jsonl (extV3, verify=-1, PageId=null, LineEnds=null) alongside double-UUID .jsonl.zst:
        //    reconcilable (exact + 1 non-anchor missing Response/ResponseAt, strict prefix),
        //    bounded-only (missing Ranges, unrelated path, anchor missing Response, independent suffix),
        //    contradiction (tampered response_id), revocation & return, and early orphan non-expansion!
        seedHistory();
        {
            string s1="019b0000-0000-7000-8000-000000000101";
            string p2Id="019b0000-0000-7000-8000-000000000102";
            string p3Id="019b0000-0000-7000-8000-000000000103";
            // Keep the real two-UUID filenames intact on .NET Framework, even
            // under a long runner TEMP. Only the disposable case folders vary.
            int legacyCase=0;
            foreach (var mode in new[]{"exact-nonanchor-noresp","prefix-ok","no-ranges","other-path","anchor-noresp","independent-suffix","tamper-resp"})
            {
                var lHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"l"+legacyCase++)).FullName;
                var lSess=Directory.CreateDirectory(Path.Combine(lHome,"sessions")).FullName;
                var lArch=Directory.CreateDirectory(Path.Combine(lHome,"archived_sessions")).FullName;
                string p1Text=
                    jLine(bjt(12,9,10,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                    jLine(bjt(12,9,11,0),"event_msg",new {type="task_started",root_turn_id="rt-1",turn_id="rt-1"})+
                    jLine(bjt(12,9,12,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-1",response_id="rl-p1-1",model="gpt-6.3-astra",usage=tok(1000,200,100,50)})+
                    cnt(bjt(12,9,13,0),tok(1000,200,100,50),tok(1000,200,100,50),10,r23Reset,"pro")+
                    jLine(bjt(12,9,20,0),"event_msg",new {type="task_started",root_turn_id="rt-u",turn_id="rt-u"})+
                    jLine(bjt(12,9,21,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-u",response_id="rl-p1-unk",model="gpt-6.3-astra",usage=tok(250,50,-1,10)})+
                    jLine(bjt(12,9,22,0),"compacted",new {message="ctx"})+
                    cnt(bjt(12,9,23,0),tok(1000,200,100,50),tok(0,0,-1,0),10,0,null)+
                    jLine(bjt(12,10,0,0),"event_msg",new {type="task_started",root_turn_id="rt-1b",turn_id="rt-1b"})+
                    jLine(bjt(12,10,1,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-1b",response_id="rl-p1-2",model="gpt-6.3-astra",usage=tok(500,100,50,20)})+
                    cnt(bjt(12,10,2,0),tok(1500,300,150,70),tok(500,100,50,20),11,r23Reset,"pro");
                int p1Lines=p1Text.Count(c=>c=='\n');
                long p1Bytes=Encoding.UTF8.GetByteCount(p1Text);
                File.WriteAllText(Path.Combine(lSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1Text);

                string p2First=
                    jLine(bjt(13,9,10,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id=s1,end_ordinal_exclusive=p1Lines,end_byte_offset=p1Bytes}})+
                    jLine(bjt(13,9,11,0),"event_msg",new {type="task_started",root_turn_id="rt-2",turn_id="rt-2"})+
                    jLine(bjt(13,9,12,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-2",response_id="rl-p2-1",model="gpt-6.3-astra",usage=tok(500,100,50,20)})+
                    cnt(bjt(13,9,13,0),tok(2000,400,200,90),tok(500,100,50,20),15,r23Reset,"pro")+
                    jLine(bjt(13,9,14,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-2",response_id="rl-p2-2",model="gpt-6.3-astra",usage=tok(600,100,60,30)})+
                    cnt(bjt(13,9,15,0),tok(2600,500,260,120),tok(600,100,60,30),16,r23Reset,"pro");
                string p2Anchor=
                    jLine(bjt(15,13,0,0),"event_msg",new {type="task_started",root_turn_id="rt-3",turn_id="rt-3"})+
                    jLine(bjt(15,13,1,0),"token_usage_record",new {thread_id=s1,root_turn_id="rt-3",response_id="rl-p2-anchor",model="gpt-6.3-astra",usage=tok(900,200,90,40)})+
                    cnt(bjt(15,13,2,0),tok(3500,700,350,160),tok(900,200,90,40),25,r23Reset,"pro")+
                    "{\"type\":\"response_item\",\"payload\":{}}\n";
                string p2CutText=p2First+p2Anchor;
                int p2CutLines=p2CutText.Count(c=>c=='\n');
                long p2CutBytes=Encoding.UTF8.GetByteCount(p2CutText);
                string p2Trail=jLine(bjt(15,13,4,0),"event_msg",new {type="task_complete",root_turn_id="rt-3",turn_id="rt-3"});
                string p2Full=p2CutText+p2Trail;

                string p2ZstPath=Path.Combine(lArch,"rollout-2026-12-13T09-10-00-"+s1+"_"+p2Id+".jsonl.zst");
                string p2LegacyPath=mode=="other-path"
                    ? Path.Combine(lSess,"unrelated-legacy-copy.jsonl")
                    : Path.Combine(lArch,"rollout-2026-12-13T09-10-00-"+s1+"_"+p2Id+".jsonl");
                string legacyBody=mode=="prefix-ok" ? p2First :
                    mode=="independent-suffix" ? p2Full+
                        jLine(bjt(15,13,5,0),"event_msg",new {type="task_started",root_turn_id="rt-suf",turn_id="rt-suf"})+
                        jLine(bjt(15,13,5,5),"token_usage_record",new {thread_id=s1,root_turn_id="rt-suf",response_id="rl-p2-suf",model="gpt-6.3-astra",usage=tok(400,50,20,10)})+
                        cnt(bjt(15,13,5,10),tok(3900,750,370,170),tok(400,50,20,10),25,r23Reset,"pro") :
                    p2Full;

                // Seed legacy plain file first, convert it to an offline extV3 frame, then place .jsonl.zst and Page 3!
                File.WriteAllText(p2LegacyPath,legacyBody);
                if (!LocalUsage.Prewarm(lHome,false)) throw new Exception("Legacy seed scan failed: "+mode);
                int stripIdx=mode=="exact-nonanchor-noresp" || mode=="prefix-ok" ? 1 : mode=="anchor-noresp" ? 2 : -1;
                LocalUsage.SimulateLegacyExtV3Source(lHome,p2LegacyPath,
                    stripResponseEntryIndex:stripIdx,
                    stripRanges:mode=="no-ranges",
                    tamperResponse:mode=="tamper-resp" ? "tampered-resp-id" : null,
                    tamperIndex:mode=="tamper-resp" ? 1 : -1);
                File.Delete(p2LegacyPath);

                File.WriteAllBytes(p2ZstPath,MakeZstdRleFrame(p2First,0,p2Anchor+p2Trail));
                string p3Path=Path.Combine(lSess,"rollout-2026-12-15T13-13-00-"+s1+"_"+p3Id+".jsonl");
                File.WriteAllText(p3Path,
                    jLine(bjt(15,13,13,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id=p2Id,end_ordinal_exclusive=p1Lines+p2CutLines,end_byte_offset=p2CutBytes}})+
                    jLine(bjt(15,13,14,0),"event_msg",new {type="task_started",root_turn_id="rt-4",turn_id="rt-4"})+
                    jLine(bjt(15,13,14,10),"token_usage_record",new {thread_id=s1,root_turn_id="rt-4",response_id="rl-p3-1",model="gpt-6.3-astra",usage=tok(800,100,80,30)})+
                    cnt(bjt(15,13,14,20),tok(4300,800,430,190),tok(800,100,80,30),26,r23Reset,"pro"));

                if (!LocalUsage.Prewarm(lHome,false)) throw new Exception("Rule 23 legacy upgrade scan failed: "+mode);
                var infoBefore=LocalUsage.InspectSourceFrame(lHome,p2LegacyPath);
                Expect(infoBefore!=null && infoBefore.Item1==-1 && infoBefore.Item2==3 && infoBefore.Item3==null && !infoBefore.Item4 ? 1 : 0,1,
                    "Legacy offline source row and original extV3 frame remain intact (never deleted or overwritten): "+mode);
                var qLeg=new Map();
                var lView=LocalUsage.ReadSyncBuckets(lHome,r23Now,KeyA,quality:qLeg);
                var lGap=lView["gapInfo"] as Map;
                long expectedTok=mode=="independent-suffix" ? 4900 : 4490;
                Expect(((List<long[]>)lView["buckets"]).Sum(r=>r[2]+r[6]),expectedTok,"All confirmed usage (including independent suffix) preserved: "+mode);

                if (mode=="exact-nonanchor-noresp" || mode=="prefix-ok")
                {
                    Expect(LocalUsage.PageAliasCount(lHome),1,"Verified legacy copy created 1 page_alias: "+mode);
                    Expect(lGap!=null && !lGap.ContainsKey("openUntil") && !lGap.ContainsKey("ranges") && ((long[])lGap["slots"]).Length==1 ? 1 : 0,1,
                        "Verified legacy extV3 copy reconciles Page 3 cleanly: "+mode);
                    Expect(pagStat(qLeg,"reconciled"),2,"Verified legacy extV3 reports reconciled=2: "+mode);
                    // Restart + new Page 4 reprojection must keep alias & reconciliation intact without rescanning P2 zst!
                    string p4Id="019b0000-0000-7000-8000-000000000104";
                    string p3Raw=File.ReadAllText(p3Path);
                    File.WriteAllText(Path.Combine(lSess,"rollout-2026-12-15T13-16-00-"+s1+"_"+p4Id+".jsonl"),
                        jLine(bjt(15,13,16,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                            history_mode="paginated",history_base=new {thread_id=p3Id,end_ordinal_exclusive=p1Lines+p2CutLines+p3Raw.Count(c=>c=='\n'),end_byte_offset=Encoding.UTF8.GetByteCount(p3Raw)}})+
                        cnt(bjt(15,13,17,0),tok(4500,850,450,210),tok(200,50,20,20),26,r23Reset,"pro"));
                    if (!LocalUsage.Prewarm(lHome,false)) throw new Exception("Post-alias Page 4 scan failed: "+mode);
                    var afterP4=LocalUsage.ReadSyncBuckets(lHome,r23Now,KeyA);
                    var gP4=afterP4["gapInfo"] as Map;
                    Expect(gP4!=null && !gP4.ContainsKey("openUntil") && !gP4.ContainsKey("ranges") && ((long[])gP4["slots"]).Length==1 ? 1 : 0,1,
                        "Alias survives subsequent reprojection without rescanning archive: "+mode);
                    if (mode=="exact-nonanchor-noresp")
                    {
                        // Returning legacy plain file with conflicting response_id revokes alias via verify=-1!
                        File.WriteAllText(p2LegacyPath,p2Full.Replace("rl-p2-anchor","rl-p2-conflict"));
                        if (!LocalUsage.Prewarm(lHome,false)) throw new Exception("Legacy conflict return scan failed");
                        Expect(LocalUsage.PageAliasCount(lHome),0,"Returned legacy file removes page_alias");
                        var revView=LocalUsage.ReadSyncBuckets(lHome,r23Now,KeyA);
                        var revGap=revView["gapInfo"] as Map;
                        Expect(revGap!=null && revGap.ContainsKey("openUntil") ? 1 : 0,1,"Conflicting returned legacy file protects Page 3");
                    }
                    else
                    {
                        // Rewriting .jsonl.zst inside the aliased prefix invalidates old alias!
                        string changedP2First=p2First.Replace("rl-p2-2","rl-p2-zst-changed");
                        File.WriteAllBytes(p2ZstPath,MakeZstdRleFrame(changedP2First,0,p2Anchor+p2Trail));
                        File.SetLastWriteTimeUtc(p2ZstPath,DateTime.UtcNow.AddSeconds(5));
                        if (!LocalUsage.Prewarm(lHome,false)) throw new Exception("Archive overwrite scan failed");
                        Expect(LocalUsage.PageAliasCount(lHome),0,"Overwritten archive invalidates stale alias");
                    }
                }
                else if (mode=="no-ranges" || mode=="other-path" || mode=="anchor-noresp" || mode=="independent-suffix")
                {
                    Expect(lGap!=null && !lGap.ContainsKey("openUntil") && lGap.ContainsKey("ranges") ? 1 : 0,1,
                        "Unproven/anchor-mismatch/independent-suffix legacy copy keeps Page 3 bounded (not reconciled, not expanded to openUntil): "+mode);
                    Expect(pagStat(qLeg,"bounded"),1,"Bounded legacy mode reports bounded=1: "+mode);
                }
                else // tamper-resp
                {
                    Expect(LocalUsage.PageAliasCount(lHome),0,"Tampered legacy response fails Ranges SHA-256 and never aliases");
                    Expect(lGap!=null && lGap.ContainsKey("openUntil") ? 1 : 0,1,"Tampered legacy response keeps Page 3 protected (openUntil)");
                }
            }
        }

        // 3. Filename validation, prefix contradiction, malformed names (no thread fallback!),
        //    fork negative/positive, PageId collisions (cross-thread/cross-account/provider), cut errors, and non-ledger omission!
        seedHistory();
        {
            string s1="019b0000-0000-7000-8000-000000000201";
            string s2="019b0000-0000-7000-8000-000000000202";
            string p2="019b0000-0000-7000-8000-000000000203";
            string p3="019b0000-0000-7000-8000-000000000204";
            string fk="019b0000-0000-7000-8000-000000000205";

            // 3a. Valid fork from double-UUID parent page!
            {
                var fHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"fork")).FullName;
                var fSess=Directory.CreateDirectory(Path.Combine(fHome,"sessions")).FullName;
                var fArch=Directory.CreateDirectory(Path.Combine(fHome,"archived_sessions")).FullName;
                string p1=jLine(bjt(12,9,10,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                    cnt(bjt(12,9,11,0),tok(1000,200,100,50),tok(1000,200,100,50),10,r23Reset,"pro");
                int p1L=p1.Count(c=>c=='\n'); long p1B=Encoding.UTF8.GetByteCount(p1);
                File.WriteAllText(Path.Combine(fSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1);
                string p2Text=jLine(bjt(15,12,51,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id=s1,end_ordinal_exclusive=p1L,end_byte_offset=p1B}})+
                    cnt(bjt(15,12,52,0),tok(2000,400,200,100),tok(1000,200,100,50),25,r23Reset,"pro");
                int p2L=p2Text.Count(c=>c=='\n'); long p2B=Encoding.UTF8.GetByteCount(p2Text);
                File.WriteAllBytes(Path.Combine(fArch,"rollout-2026-12-15T12-51-00-"+s1+"_"+p2+".jsonl.zst"),MakeZstdRleFrame(p2Text,0,""));
                File.WriteAllText(Path.Combine(fSess,"rollout-2026-12-15T13-00-00-"+fk+".jsonl"),
                    jLine(bjt(15,13,0,0),"session_meta",new {id=fk,session_id=fk,forked_from_id=p2,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                        history_mode="paginated",history_base=new {thread_id=p2,end_ordinal_exclusive=p1L+p2L,end_byte_offset=p2B}})+
                    cnt(bjt(15,13,2,0),tok(2500,500,250,120),tok(500,100,50,20),25,r23Reset,"pro"));
                if (!LocalUsage.Prewarm(fHome,false)) throw new Exception("Double-UUID fork scan failed");
                var qf=new Map();
                var fv=LocalUsage.ReadSyncBuckets(fHome,r23Now,KeyA,quality:qf);
                Expect(((string[])fv["partialDays"]).Length,0,"Fork from double-UUID parent page reconciles cleanly");
                Expect(((List<long[]>)fv["buckets"]).Sum(r=>r[2]+r[6]),2620,"Double-UUID fork total = 2100 + 520");
                Expect(pagStat(qf,"reconciled"),2,"Double-UUID parent + fork both reconciled");
            }

            // 3b. Negative controls: malformed rollout names, prefix mismatch, fork thread fallback veto,
            //     cross-thread / cross-account / provider PageId collisions, self-ref PageId, cut +1 byte!
            int negativeCase=0;
            foreach (var neg in new[]{"malformed-pred","malformed-child","prefix-mismatch-pred","prefix-mismatch-child",
                "fork-no-thread-fallback","fork-prefix-mismatch","self-ref-pageid","no-meta-double-uuid",
                "collision-thread","collision-account","collision-provider","cut-plus1-byte"})
            {
                var nHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"n"+negativeCase++)).FullName;
                var nSess=Directory.CreateDirectory(Path.Combine(nHome,"sessions")).FullName;
                string p1=jLine(bjt(12,9,10,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                    cnt(bjt(12,9,11,0),tok(1000,200,100,50),tok(1000,200,100,50),10,r23Reset,"pro");
                int p1L=p1.Count(c=>c=='\n'); long p1B=Encoding.UTF8.GetByteCount(p1);
                string p2Body=jLine(bjt(15,12,51,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id=s1,end_ordinal_exclusive=p1L,end_byte_offset=p1B}})+
                    cnt(bjt(15,12,52,0),tok(2000,400,200,100),tok(1000,200,100,50),25,r23Reset,"pro");
                int p2L=p2Body.Count(c=>c=='\n'); long p2B=Encoding.UTF8.GetByteCount(p2Body);
                string p3Body=jLine(bjt(15,13,13,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                    history_mode="paginated",history_base=new {thread_id=neg=="self-ref-pageid" ? p3 : p2,end_ordinal_exclusive=p1L+p2L,end_byte_offset=neg=="cut-plus1-byte" ? p2B+1 : p2B}})+
                    cnt(bjt(15,13,14,0),tok(2500,500,250,120),tok(500,100,50,20),26,r23Reset,"pro");

                if (neg=="malformed-pred")
                {
                    // Malformed rollout Page 1 (<s1>_notauuid) must NOT fall back to candidate.Thread == s1!
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-12T09-10-00-"+s1+"_notauuid.jsonl"),p1);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-51-00-"+s1+"_"+p2+".jsonl"),p2Body);
                }
                else if (neg=="malformed-child")
                {
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-51-00-"+s1+"_"+p2+"_extra.jsonl"),p2Body);
                }
                else if (neg=="prefix-mismatch-pred")
                {
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-51-00-"+s2+"_"+p2+".jsonl"),p2Body);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T13-13-00-"+s1+"_"+p3+".jsonl"),p3Body);
                }
                else if (neg=="prefix-mismatch-child")
                {
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-51-00-"+s2+"_"+p2+".jsonl"),p2Body);
                }
                else if (neg=="fork-no-thread-fallback")
                {
                    // Page 1 is missing; Page 2 has PageId=p2 (not s1). Fork targeting s1 must NOT match Page 2 via byThread!
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-51-00-"+s1+"_"+p2+".jsonl"),
                        jLine(bjt(15,12,51,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                        cnt(bjt(15,12,52,0),tok(1000,200,100,50),tok(1000,200,100,50),25,r23Reset,"pro"));
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T13-00-00-"+fk+".jsonl"),
                        jLine(bjt(15,13,0,0),"session_meta",new {id=fk,session_id=fk,forked_from_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                            history_mode="paginated",history_base=new {thread_id=s1,end_ordinal_exclusive=2,end_byte_offset=p1B}})+
                        cnt(bjt(15,13,2,0),tok(1500,300,150,70),tok(500,100,50,20),25,r23Reset,"pro"));
                }
                else if (neg=="fork-prefix-mismatch")
                {
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T13-00-00-"+s1+"_"+fk+".jsonl"),
                        jLine(bjt(15,13,0,0),"session_meta",new {id=fk,session_id=fk,forked_from_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai",
                            history_mode="paginated",history_base=new {thread_id=s1,end_ordinal_exclusive=p1L,end_byte_offset=p1B}})+
                        cnt(bjt(15,13,2,0),tok(1500,300,150,70),tok(500,100,50,20),25,r23Reset,"pro"));
                }
                else if (neg=="no-meta-double-uuid")
                {
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-51-00-"+s1+"_"+p2+".jsonl"),
                        cnt(bjt(15,12,52,0),tok(1000,200,100,50),tok(1000,200,100,50),25,r23Reset,"pro"));
                }
                else
                {
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-12T09-10-00-"+s1+".jsonl"),p1);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-51-00-"+s1+"_"+p2+".jsonl"),p2Body);
                    File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T13-13-00-"+s1+"_"+p3+".jsonl"),p3Body);
                    if (neg=="collision-thread")
                        File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-55-00-"+s2+"_"+p2+".jsonl"),
                            jLine(bjt(15,12,55,0),"session_meta",new {id=s2,session_id=s2,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                            cnt(bjt(15,12,56,0),tok(100,0,-1,10),tok(100,0,-1,10),25,r23Reset,"pro"));
                    else if (neg=="collision-account")
                        File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-55-00-"+p2+".jsonl"),
                            jLine(bjt(15,12,55,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-b",account_scoped=true,model_provider="openai"})+
                            cnt(bjt(15,12,56,0),tok(100,0,-1,10),tok(100,0,-1,10),25,r23ResetB,"pro"));
                    else if (neg=="collision-provider")
                        File.WriteAllText(Path.Combine(nSess,"rollout-2026-12-15T12-55-00-"+p2+".jsonl"),
                            jLine(bjt(15,12,55,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="custom"})+
                            cnt(bjt(15,12,56,0),tok(100,0,-1,10),tok(100,0,-1,10),25,r23Reset,"pro"));
                }
                if (!LocalUsage.Prewarm(nHome,false)) throw new Exception("Rule 23 neg scan failed: "+neg);
                var qNeg=new Map();
                var nView=LocalUsage.ReadSyncBuckets(nHome,r23Now,KeyA,quality:qNeg);
                if (neg=="no-meta-double-uuid")
                {
                    Expect(pagStat(qNeg,"unrecognizedFiles"),1,"Double-UUID without session_meta counted as unrecognizedFiles=1");
                    continue;
                }
                Expect(((string[])nView["partialDays"]).Length>0 ? 1 : 0,1,"Rule 23 negative must stay protected: "+neg);
                var nGap=nView["gapInfo"] as Map;
                Expect(nGap!=null && nGap.ContainsKey("openUntil") ? 1 : 0,1,"Rule 23 negative must stay hard-open (no thread/session fallback): "+neg);
                if (neg=="malformed-pred" || neg=="malformed-child" || neg=="prefix-mismatch-pred" ||
                    neg=="prefix-mismatch-child" || neg=="fork-prefix-mismatch" || neg=="self-ref-pageid")
                    Expect(pagStat(qNeg,"unrecognizedFiles")>=1 ? 1 : 0,1,"Malformed/contradictory filename counted in unrecognizedFiles: "+neg);
                if (neg=="malformed-pred")
                    Expect(pagStat(qNeg,"missingPredecessor")>=1 ? 1 : 0,1,"Missing valid predecessor counted in missingPredecessor: "+neg);
                if (neg=="collision-thread" || neg=="collision-account" || neg=="collision-provider" || neg=="fork-no-thread-fallback")
                    Expect(pagStat(qNeg,"copyConflict")>=1 ? 1 : 0,1,"PageId collision/mismatch recorded as copyConflict: "+neg);
                if (neg=="cut-plus1-byte")
                    Expect(pagStat(qNeg,"coordinateMismatch")>=1 ? 1 : 0,1,"Cut mismatch recorded as coordinateMismatch: "+neg);
            }

            // 3c. Legacy non-paginated normal path (custom name, bare UUID, single-ID rollout) remains intact with 0 unrecognizedFiles.
            var legHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r23-legacy-normal")).FullName;
            var legSess=Directory.CreateDirectory(Path.Combine(legHome,"sessions")).FullName;
            string l1="019b0000-0000-7000-8000-000000000301";
            string l2="019b0000-0000-7000-8000-000000000302";
            File.WriteAllText(Path.Combine(legSess,"custom_legacy_session.jsonl"),
                jLine(bjt(15,12,51,0),"session_meta",new {id="leg-custom",session_id="leg-custom",creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                cnt(bjt(15,12,52,0),tok(100,20,-1,10),tok(100,20,-1,10),25,r23Reset,"pro"));
            File.WriteAllText(Path.Combine(legSess,l1+".jsonl"),
                jLine(bjt(15,12,53,0),"session_meta",new {id=l1,session_id=l1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                cnt(bjt(15,12,54,0),tok(200,40,-1,20),tok(200,40,-1,20),25,r23Reset,"pro"));
            File.WriteAllText(Path.Combine(legSess,"rollout-2026-12-15T12-55-00-"+l2+".jsonl"),
                jLine(bjt(15,12,55,0),"session_meta",new {id=l2,session_id=l2,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                cnt(bjt(15,12,56,0),tok(300,60,-1,30),tok(300,60,-1,30),25,r23Reset,"pro"));
            if (!LocalUsage.Prewarm(legHome,false)) throw new Exception("Legacy normal scan failed");
            var qLeg=new Map();
            var legView=LocalUsage.ReadSyncBuckets(legHome,r23Now,KeyA,quality:qLeg);
            Expect(((string[])legView["partialDays"]).Length,0,"Legacy non-paginated sessions stay completely clean");
            Expect(((List<long[]>)legView["buckets"]).Sum(r=>r[2]+r[6]),660,"Legacy non-paginated sessions preserve full token totals (110+220+330)");
            Expect(pagStat(qLeg,"unrecognizedFiles"),0,"Legacy custom/bare-UUID/single-ID filenames are not flagged unrecognized");

            // 3d. Non-ledger mode omits quality["pagination"] (never reports unexecuted ledger checks as 0/success).
            var nonLedgerHome=Directory.CreateDirectory(Path.Combine(TestIndexDirectory,"r23-non-ledger")).FullName;
            var nlSess=Directory.CreateDirectory(Path.Combine(nonLedgerHome,"sessions")).FullName;
            File.WriteAllText(Path.Combine(nlSess,"rollout-2026-12-15T12-51-00-"+s1+".jsonl"),
                jLine(bjt(15,12,51,0),"session_meta",new {id=s1,session_id=s1,creator_account_id="fixture-a",account_scoped=true,model_provider="openai"})+
                cnt(bjt(15,12,52,0),tok(1000,200,100,50),tok(1000,200,100,50),25,r23Reset,"pro"));
            LocalUsage.ReleaseIdle();
            LocalUsage.UseLedger=false;
            try
            {
                var qNl=new Map();
                LocalUsage.ReadSyncBuckets(nonLedgerHome,r23Now,KeyA,quality:qNl);
                Expect(qNl.ContainsKey("pagination") ? 1 : 0,0,"Non-ledger mode omits quality.pagination");
            }
            finally { LocalUsage.ReleaseIdle(); LocalUsage.UseLedger=true; }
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
            else if (args[1]=="hardening") HardeningRegressions();
            else if (args[1]=="rule21") Rule21Regressions();
            else if (args[1]=="rule23") Rule23Regressions();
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
$stage = Join-Path ([IO.Path]::GetTempPath()) ('cml-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $stage -ItemType Directory
try {
    $source = Join-Path $stage 'tests.cs'
    $exe = Join-Path $stage 'tests.exe'
    [IO.File]::WriteAllText($source,$code)
    $compiler = Resolve-RoslynCsc $CompilerPath
    & $compiler /nologo /optimize+ /codepage:65001 /r:System.Web.Extensions.dll /r:System.Management.dll /r:System.Runtime.Serialization.dll "/out:$exe" $source
    if ($LASTEXITCODE -ne 0) { throw 'Machine ledger harness compilation failed' }
    foreach ($phase in 'switch initial','switch resume','switch removed','legacy head','legacy tail','legacy restart',
            'evidence future','evidence recover','evidence conflict','recovery scan','boundary ledger','segments evidence','guardian evidence','baseline ledger','hardening ledger','rule21 ledger','rule23 ledger') {
        $argv = $phase.Split(' ')
        & $exe $stage @argv
        if ($LASTEXITCODE -ne 0) { throw "Machine ledger phase $phase failed" }
    }
} finally {
    $path = [IO.Path]::GetFullPath($stage)
    if ([IO.Path]::GetDirectoryName($path) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($path) -match '^cml-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
