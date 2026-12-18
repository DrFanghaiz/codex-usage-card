# Windows PowerShell 5.1. Only synthetic logs, group credentials and quota samples.
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$code = (Get-HelperUsings) + "internal static class UsageSyncRegressions {" +
    (Get-HelperModuleBody UsageSync,AccountCalibration,LocalUsage,LocalUsageIndex,LocalUsageScanner,JsonHelpers) +
    (Get-HelperModuleSection PageSessions 'Sync requests','Console requests') +
    (Get-HelperModuleSection CdpClient 'Page URL') +
    (Get-HelperModuleSection RecentUsage 'Account history') +
    (Get-HelperModuleSection Network 'Network settings')
# Inject only the network state and a counter at the real HTTP request boundary.
$code = $code.Replace('System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()', 'connected')
$code = $code.Replace('presenceHeader = null;', 'Interlocked.Increment(ref requests); if (method == "PUT") Interlocked.Increment(ref uploads); presenceHeader = null;')
$code += @'
    static volatile bool connected = true;
    static int requests, uploads;
    const int IoDeadlineMilliseconds = 15000;
    static Map MigrateNetworkSettings() { throw new Exception("Test network settings missing"); }
    static int backgroundErrors;
    static void LogStartup(string stage,int pid,Exception error) { Interlocked.Increment(ref backgroundErrors); }
    static readonly DateTimeOffset Epoch = new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero);
    static int checks;
    static void Check(bool pass,string name) { if (!pass) throw new Exception(name); checks++; }
    static void Reject(Action run,string name) {
        try { run(); } catch(Exception e) when (e is InvalidDataException || e is CryptographicException || e is FormatException) { checks++; return; }
        throw new Exception(name);
    }
    static string B64(byte[] data) { return Convert.ToBase64String(data).Replace('+','-').Replace('/','_').TrimEnd('='); }
    static byte[] Bytes(string s) { return Convert.FromBase64String(s.Replace('-','+').Replace('_','/').PadRight((s.Length+3)/4*4,'=')); }
    static string Invite(Map obj) { return "codexbar-sync://v1/"+B64(Encoding.UTF8.GetBytes(Json.Serialize(obj))); }
    static string Unprotect(Map cfg,string name) { return Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String((string)cfg[name+"Protected"]),null,DataProtectionScope.CurrentUser)); }
    // Independent envelope producer: the zip bomb must pass MAC verification and AES decryption.
    static string Envelope(byte[] plain,byte[] key,string group,string member) {
        using(var sha=SHA256.Create()) using(var aes=new AesManaged()) using(var packed=new MemoryStream()) {
            aes.Key=sha.ComputeHash(Encoding.UTF8.GetBytes("codex-bar-sync-enc-v1:").Concat(key).ToArray());
            aes.IV=Enumerable.Range(0,16).Select(i=>(byte)i).ToArray();
            using(var gzip=new System.IO.Compression.GZipStream(packed,System.IO.Compression.CompressionMode.Compress,true)) gzip.Write(plain,0,plain.Length);
            using(var enc=aes.CreateEncryptor()) using(var mac=new HMACSHA256(sha.ComputeHash(Encoding.UTF8.GetBytes("codex-bar-sync-mac-v1:").Concat(key).ToArray()))) {
                var cipher=enc.TransformFinalBlock(packed.ToArray(),0,(int)packed.Length);
                var tag=mac.ComputeHash(Encoding.UTF8.GetBytes("v1|"+group+"|"+member+"|").Concat(aes.IV).Concat(cipher).ToArray());
                return "e1."+B64(aes.IV)+"."+B64(cipher)+"."+B64(tag);
            }
        }
    }
    static void CalibrationChecks(string root) {
        const string model="gpt-6.3-astra";
        var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,1096d}}},{"models",new Map{{model,1e9}}},{"status","ok"}};
        var start=DateTimeOffset.Parse("2026-12-16T00:00:00Z");
        var stop=start.AddMinutes(60);
        var reset=start.AddDays(6).ToUnixTimeSeconds();
        var cycle=new Map{{"startAt",start.AddDays(-1).ToString("o")},{"resetAt",reset},{"kind","weekly"}};
        Func<string,bool,Map[],int,Map> estimate=(id,partial,peers,max)=>{
            var b=new LocalUsage.Billing();
            var readings=b.Points;
            var charges=new List<UsageSync.Charge>();
            for(int i=0;i<=max;i++){
                var instant=start.AddMinutes(i*5);
                b.Observe(instant,10+i,reset,0);
                if(i>0)charges.Add(new UsageSync.Charge(instant.AddSeconds(-30).UtcTicks,model,2500000,0,0,0,0));
            }
            b.Resolve(start,stop);
            return UsageSync.ApplyCycle(root,AccountFingerprint(id),source,cycle,start,stop,stop,readings,b,charges,peers,!partial);
        };
        var fresh=estimate("A",false,new Map[0],8);
        Check((string)fresh["basis"]=="account" && (double)((Map)fresh["apiModels"])[model]==2000 && ((string[])fresh["suspect"]).Length==1,
            "Two consistent independent four-point windows calibrate one model, flag divergent external quote");
        var validation=new UsageSync.Charge(stop.UtcTicks,model,22000000,20000000,0,400000,1);
        Check(Math.Abs(validation.Cost*100/(double)((Map)fresh["apiModels"])[model]-4)<1e-9,
            "Held-out cached input, output and fast tier reproduce 4 pp without fitting held-out events");
        foreach (var mode in new[]{"weekly","paid","cap","one","gap","earlier-gap"}) {
            var bill=new LocalUsage.Billing();
            var pts=bill.Points;
            var costs=new List<UsageSync.Charge>();
            if(mode=="cap")bill.Observe(start.AddSeconds(-1),10,reset,start.AddHours(1).ToUnixTimeSeconds());
            if(mode=="paid")bill.ObservePaid(start.AddMinutes(2).ToUnixTimeSeconds(),start.AddMinutes(3).ToUnixTimeSeconds());
            if(mode=="gap")bill.SegmentStarts.Add(start.AddMinutes(10).UtcTicks);
            if(mode=="earlier-gap")bill.SegmentStarts.Add(start.UtcTicks);
            for(int i=0;i<=8;i++) {
                var time=start.AddMinutes(5*i);
                if(mode=="gap" || mode=="earlier-gap" || (mode=="one" && i<=4))bill.Observe(time,10+i,reset,0);
                else bill.ObservePeer(time,10+i,reset);
                if(i>0)costs.Add(new UsageSync.Charge(time.AddSeconds(-30).UtcTicks,model,mode=="one" && i>4?1300000:2500000,0,0,0,0));
            }
            bill.Resolve(start,stop);
            var measured=UsageSync.ApplyCycle(root,AccountFingerprint(mode),source,cycle,start,stop,stop,pts,bill,costs,new Map[0],true);
            Check(((string)measured["basis"]=="account")==(mode=="earlier-gap") &&
                ((string[])measured["suspect"]).Length==(mode=="weekly" || mode=="earlier-gap"?1:0),
                "Weak weekly evidence cannot train, cross a gap/cap/paid span or double-count a single warning: "+mode);
        }
        var weak=estimate("B",false,new Map[0],7);
        Check((string)weak["basis"]=="cycle" && (double)((Map)weak["apiModels"])[model]==1096,"Sparse history and account isolation");
        var dirty=estimate("C",true,new Map[0],8);
        Check((string)dirty["basis"]=="cycle" && ((string[])dirty["suspect"]).Length==1,"Incomplete intervals warn without training");
        var peer=new Map{{"v",3},{"models",new object[]{model}},{"updatedAt",start.ToUnixTimeSeconds()},
            {"partialDays",new object[0]},{"buckets",new object[0]}};
        Check((string)estimate("D",false,new[]{peer},8)["basis"]=="cycle","Stale peer cannot train");
        peer["updatedAt"]=stop.ToUnixTimeSeconds();
        peer["partialDays"]=new object[]{"2026-12-16"};
        Check((string)estimate("E",false,new[]{peer},8)["basis"]=="cycle","Partial peer cannot train");
        peer["partialDays"]=new object[0];
        peer["buckets"]=new object[]{new object[]{start.AddMinutes(5).ToUnixTimeSeconds(),0,10000000,0,0,1,0,1,0},
            new object[]{start.AddMinutes(25).ToUnixTimeSeconds(),0,10000000,0,0,1,0,1,0}};
        var paired=estimate("paired",false,new[]{peer},8);
        Check(Convert.ToDouble(((Map)paired["apiModels"])[model])==4000,
            "Peer costs fully inside two independent windows count once each");
        var conflict=estimate("paired",false,new Map[0],8);
        Check((string)conflict["basis"]=="cycle" && ((string[])conflict["suspect"]).Contains(model) &&
            (string)estimate("paired",false,new[]{peer},8)["basis"]=="cycle",
            "A contradicted calibration stays suspended instead of oscillating across views");
        peer["buckets"]=new object[]{new object[]{start.AddMinutes(20).ToUnixTimeSeconds(),0,10000000,0,0,1,0,1,0}};
        Check((string)estimate("straddling",false,new[]{peer},8)["basis"]=="cycle","A peer bucket on the boundary cannot be counted twice");
        peer["models"]=new object[]{"gpt-6.2-sol"};
        peer["buckets"]=new object[]{new object[]{start.AddMinutes(5).ToUnixTimeSeconds(),0,1000,0,0,1,100,1,0}};
        Check((string)estimate("F",false,new[]{peer},8)["basis"]=="cycle","Mixed models never cross-calibrate");
        source["apiModels"]=new Map{{model,500d}};
        Check(Convert.ToDouble(((Map)estimate("B",false,new Map[0],3)["apiModels"])[model])==1096 &&
            Convert.ToDouble(((Map)estimate("A",true,new Map[0],3)["apiModels"])[model])==2000,
            "Pinned external and calibrated references survive disk round trip after feed changes");
        cycle["resetAt"]=reset+1;
        Check(Convert.ToDouble(((Map)estimate("B",false,new Map[0],3)["apiModels"])[model])==1096,
            "One second reset drift does not reprice a cycle");
        cycle["resetAt"]=reset;
        var old=UsageSync.ApplyCycle(root,AccountFingerprint("unseen"),source,cycle,start,stop,start.AddDays(8),
            new List<LocalUsage.WeeklyLogSample>(),new LocalUsage.Billing(),null,new Map[0],false);
        Check((string)old["basis"]=="unverified","Today's quote never backfills an unsampled closed cycle");
        var changed=UsageSync.ApplyCycle(root,AccountFingerprint("A"),source,cycle,start.AddDays(-2),stop,stop,
            new List<LocalUsage.WeeklyLogSample>(),new LocalUsage.Billing(),null,new Map[0],false);
        Check((string)changed["basis"]=="unverified","Cross-cycle interval cannot borrow one rate");
        var home=Path.Combine(root,"headless");
        var logs=Path.Combine(home,"logs");
        var sessions=Directory.CreateDirectory(Path.Combine(logs,"sessions")).FullName;
        var lines=new List<string>{
            Json.Serialize(new {type="session_meta",payload=new {id="headless",creator_account_id="fixture-account-a",account_scoped=true,model_provider="openai"}}),
            Json.Serialize(new {type="turn_context",payload=new {model=model}})};
        for(int i=0;i<=8;i++){
            var at=start.AddMinutes(i*5);
            Sample("headless",at,10+i,reset);
            if(i==0)continue;
            Func<int,object> tokens=n=>new {input_tokens=2500000*n,cached_input_tokens=0,cache_write_input_tokens=0,
                output_tokens=0,reasoning_output_tokens=0,total_tokens=2500000*n};
            lines.Add(Json.Serialize(new {type="event_msg",timestamp=at.AddSeconds(-30).ToString("o"),payload=new {
                type="token_count",info=new {total_token_usage=tokens(i),last_token_usage=tokens(1)},rate_limits=new {plan_type="pro"}}}));
        }
        File.WriteAllLines(Path.Combine(sessions,"events.jsonl"),lines,new UTF8Encoding(false));
        LocalUsage.Prewarm(logs);
        var view=new UsageSync.PeerView(home,keyA);
        var background=UsageSync.IntervalReference(home,logs,keyA,source,view,stop,stop,stop);
        var preview=UsageSync.PreviewReference(home,keyA,source,stop.AddMinutes(-1).UtcTicks,stop.UtcTicks);
        Check((string)background["basis"]=="account" && Convert.ToDouble(((Map)preview["apiModels"])[model])==2000,
            "A background scan without a panel learns from the full active cycle for turn previews");
        var revised=new LocalUsage.Billing();
        var revisedSamples=revised.Points;
        for(int i=0;i<=8;i++)revised.ObservePeer(start.AddMinutes(5*i),10+i,reset);
        revised.ObservePaid(start.ToUnixTimeSeconds(),stop.ToUnixTimeSeconds());
        revised.Resolve(start,stop);
        var invalidated=UsageSync.ApplyCycle(home,keyA,source,RecentUsage.CurrentCycle(home,keyA,stop,null,view.Samples),
            start,stop,stop,revisedSamples,revised,new List<UsageSync.Charge>(),new Map[0],true,new HashSet<string>());
        Check((string)invalidated["basis"]=="cycle" && ((string[])invalidated["suspect"]).Length==0,
            "Revised complete cycle removes unsupported calibration and warnings");
        File.WriteAllText(Path.Combine(home,"sync-config.json"),"{bad");
        var damaged=new UsageSync.PeerView(home,keyA);
        var result=new Map{{"local",new Map{{"eventCount",8}}}};
        UsageSync.AttachInterval(home,logs,keyA,result,start,stop,()=>true,refresh:false,view:damaged);
        Check((string)((Map)result["group"])["lastError"]=="SYNC_CACHE_UNAVAILABLE" && (int)((Map)result["local"])["eventCount"]==8 &&
            (string)UsageSync.IntervalReference(home,logs,keyA,source,damaged,stop,stop,stop)["basis"]=="unverified",
            "Damaged sync state leaves local statistics available without training");
        Console.WriteLine("PASS calibrated reference, held-out 4 pp, freshness, isolation, durable cycle pins and uncertainty");
    }
    static void Crypto(string account) {
        var key=Enumerable.Range(0,32).Select(i=>(byte)i).ToArray();
        var sample=new Map { {"format","codex-bar-sync"},{"v",1},{"accountHash",account},{"memberId","M"},{"nickname","A"},
            {"bucketSeconds",300},{"updatedAt",900},{"retentionDays",90},{"models",new[]{"gpt-6-astra"}},
            {"buckets",new[]{new long[]{600,0,23,4,1,1,10,1}}},{"partialDays",new string[0]} };
        var json=Json.Serialize(sample);
        var blob=UsageSync.Encrypt(json,key,"G","M");
        Check(Json.Serialize(UsageSync.Decrypt(blob,key,"G","M",account))==json,"E2EE round trip");
        Check(blob!=UsageSync.Encrypt(json,key,"G","M"),"Fresh IV");
        var paired=UsageSync.Decrypt(blob,key,"G","M",account);
        Func<long[][],string> extra=rows=>UsageSync.Encrypt(Json.Serialize(new {snapshot=B64(UsageSync.DigestBlob(blob)),ranges=rows}),key,"G","M");
        var paid=extra(new[]{new long[]{601,879}});
        UsageSync.AttachPaid(paired,blob,paid,key,"G","M");
        Check(((object[])paired["paidRanges"]).Length==1,"Paid times authenticate with the exact snapshot");
        Reject(()=>UsageSync.AttachPaid(paired,UsageSync.Encrypt(json,key,"G","M"),paid,key,"G","M"),"Replayed paid ranges");
        Reject(()=>UsageSync.AttachPaid(paired,blob,extra(new[]{new long[]{601,999}}),key,"G","M"),"After-snapshot range");
        Reject(()=>UsageSync.AttachPaid(paired,blob,extra(new[]{new long[]{605,610},new long[]{609,611}}),key,"G","M"),"Overlapping paid evidence");
        Check((string)UsageSync.Decrypt(Envelope(Encoding.UTF8.GetBytes(json),key,"G","M"),key,"G","M",account)["nickname"]=="A","Independent envelope interoperability");
        foreach(var index in new[]{1,2,3}) {
            var parts=blob.Split('.'); var bytes=Bytes(parts[index]); bytes[0]^=1; parts[index]=B64(bytes);
            Reject(()=>UsageSync.Decrypt(string.Join(".",parts),key,"G","M",account),"Tampered IV/cipher/MAC accepted");
        }
        Reject(()=>UsageSync.Decrypt(blob,key,"G","other",account),"Cross-member substitution");
        Reject(()=>UsageSync.Decrypt(blob,key,"other","M",account),"Cross-group substitution");
        Reject(()=>UsageSync.Decrypt(blob,key,"G","M","other"),"Cross-account substitution");
        var bad=new Map(sample); bad["memberId"]="other";
        Reject(()=>UsageSync.Decrypt(UsageSync.Encrypt(Json.Serialize(bad),key,"G","M"),key,"G","M",account),"Plaintext impersonation");
        var bomb=Envelope(Encoding.UTF8.GetBytes(json.PadRight(2097153)),key,"G","M");
        try { UsageSync.Decrypt(bomb,key,"G","M",account); throw new Exception("Over-cap GZip accepted"); }
        catch(InvalidDataException e) { Check(e.Message=="Sync response too large","Bounded gunzip"); }
        foreach(var row in new object[][] { new object[]{600,1,2,1,0,1,0,1},new object[]{601,0,2,1,0,1,0,1},
            new object[]{600,0,2,3,0,1,0,1},new object[]{600,0,2,1,2,1,0,1},new object[]{600,0,2,1,0,2,0,1},
            new object[]{600,0,-1,0,0,1,0,1},new object[]{600,0,9007199254740992L,0,0,1,0,1},new object[]{600,0,"2",0,0,1,0,1},
            new object[]{600,0,2,1,0,1,0,1,0} }) {
            bad=new Map(sample); bad["buckets"]=new[]{row};
            Reject(()=>UsageSync.Decrypt(UsageSync.Encrypt(Json.Serialize(bad),key,"G","M"),key,"G","M",account),"Invalid numeric or column-count bucket accepted for v1");
        }
        var sampleV3=new Map(sample); sampleV3["v"]=3; sampleV3["buckets"]=new[]{new long[]{600,0,23,4,1,1,10,1,2}};
        var v3Json=Json.Serialize(sampleV3);
        Check(Json.Serialize(UsageSync.Decrypt(UsageSync.Encrypt(v3Json,key,"G","M"),key,"G","M",account))==v3Json,"v3 tier-aware E2EE round trip");
        foreach(var row in new object[][] { new object[]{600,0,2,1,0,1,0,1}, new object[]{600,0,2,1,0,1,0,1,3}, new object[]{600,0,2,1,0,1,0,1,-1} }) {
            bad=new Map(sampleV3); bad["buckets"]=new[]{row};
            Reject(()=>UsageSync.Decrypt(UsageSync.Encrypt(Json.Serialize(bad),key,"G","M"),key,"G","M",account),"Invalid v3 bucket column count or tier code accepted");
        }
        bad=new Map(sample); bad["prompt"]="PRIVATE-CONTENT";
        Reject(()=>UsageSync.Decrypt(UsageSync.Encrypt(Json.Serialize(bad),key,"G","M"),key,"G","M",account),"Unexpected plaintext field accepted");
    }
    static string keyA, keyOther, account, url, admin, baseRoot;
    sealed class LoginSession { public string Scope,AccountKey; }
    sealed class CdpSocket { public LoginSession Login; }
    static LoginSession CurrentLogin;
    static string observedUrl, replyExpression;
    static bool throwContextError;
    static string ConfigurationRoot() { return Path.Combine(baseRoot,"synthetic-logs"); }
    static Map SendCommand(CdpSocket socket,string method,Map parameters) {
        Check(method=="Runtime.evaluate" && object.Equals(parameters["contextId"],42),"Use originating execution context");
        if (throwContextError) throw new InvalidOperationException("CDP command failed");
        if ((string)parameters["expression"]!="this===this.top?this.location.href:null") {
            Check(observedUrl=="app://-/index.html" && (string)parameters["expression"]=="globalThis.__codexQuotaTakeSyncRequest?.(\"sync-test-1\")","Read query only from verified page");
            return new Map{{"result",new Map{{"value","{\"action\":\"status\"}"}}}};
        }
        return new Map{{"result",new Map{{"value",observedUrl}}}};
    }
    static void Evaluate(CdpSocket socket,string expression) { replyExpression=expression; }
    static void Ipc() {
        CurrentLogin=new LoginSession{Scope="test-scope",AccountKey=keyA};
        var args=new[]{new Map{{"type","string"},{"value","__codexQuotaSyncRequest__"}},
            new Map{{"type","string"},{"value","sync-test-1"}}};
        var parameters=new Map{{"args",args}};
        var raw=new Map{{"method","Runtime.consoleAPICalled"},{"params",parameters}};
        Check(ReadConsoleRequest(raw)==null,"Ignore sync requests without a CDP context");
        parameters["executionContextId"]=42;
        var message=ReadConsoleRequest(raw);
        Check(message!=null && message.Name=="__codexQuotaSyncRequest__" && message.Query==null,"Console event carries only request identity");
        var socket=new CdpSocket{Login=CurrentLogin};
        foreach(var untrusted in new string[]{null,"https://example.test","app://-/index.html?initialRoute=overlay"}) {
            observedUrl=untrusted;Check(!ReadSyncQuery(socket,message),"Reject embedded or non-main page context");
        }
        throwContextError=true;
        Check(!ReadSyncQuery(socket,message),"Reject dead or navigated CDP context without throwing");
        throwContextError=false;
        observedUrl="app://-/index.html";
        Check(ReadSyncQuery(socket,message) && (string)message.Query["action"]=="status","Read matching sync request on owning session");
        PublishSyncSettings(socket,message);
        Check(replyExpression.Contains("__codexQuotaUpdateSync") && replyExpression.Contains("sync-test-1") &&
            replyExpression.Contains("test-scope") && replyExpression.Contains("\"configured\":false"),"Scoped and ID-correlated sync callback");
    }
    static Map Act(string device,string action,Map args=null,string key=null,string error=null) {
        args=args??new Map(); args["action"]=action;
        var result=UsageSync.Handle(Path.Combine(baseRoot,device),Path.Combine(baseRoot,device,"logs"),key??keyA,args,()=>true);
        Check(error==null ? object.Equals(result["ok"],true) : object.Equals(result["ok"],false) && (string)result["errorCode"]==error,
            action+" expected "+(error??"success")+", got "+(result.ContainsKey("errorCode")?result["errorCode"]:"success"));
        Check(!result.ContainsKey("memberToken")&&!result.ContainsKey("groupKey")&&!result.ContainsKey("adminSecret")&&result.ContainsKey("members") &&
            result.ContainsKey("configured") && (action=="create_invite"&&error==null)==result.ContainsKey("inviteCode"),"Status field allowlist");
        return result;
    }
    static string Event(DateTimeOffset at,int units,int n) {
        Func<int,object> counts=i=>new {input_tokens=units*i,cached_input_tokens=2*i,cache_write_input_tokens=i,output_tokens=3*i,reasoning_output_tokens=0,total_tokens=(units+3)*i};
        return Json.Serialize(new {type="event_msg",timestamp=at.ToString("o"),payload=new {type="token_count",info=new {total_token_usage=counts(n),last_token_usage=counts(1)},rate_limits=new {plan_type="pro"}}});
    }
    static void Logs(string device,string model,int units,DateTimeOffset bucket) {
        var root=Path.Combine(baseRoot,device,"logs");
        var meta=Json.Serialize(new {type="session_meta",payload=new {id="PRIVATE-THREAD",session_id="PRIVATE-SESSION",model_provider="openai",account_scoped=true,creator_account_id="fixture-account-a",cwd="C:/PRIVATE-PATH",hostname="PRIVATE-HOST"}});
        var context=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="PRIVATE-TURN",model=model}});
        var lines=new[]{meta,context,"{\"type\":\"response_item\",\"payload\":{\"text\":\"PRIVATE-CHAT\",\"prompt\":\"PRIVATE-PROMPT\"}}",Event(bucket.AddSeconds(11),units,1),Event(bucket.AddSeconds(51),units,2)};
        foreach(var folder in new[]{"sessions","archived_sessions"}) {
            var dir=Directory.CreateDirectory(Path.Combine(root,folder)).FullName;
            File.WriteAllLines(Path.Combine(dir,"PRIVATE-FILENAME.jsonl"),lines,new UTF8Encoding(false));
        }
        File.WriteAllLines(Path.Combine(root,"sessions","old.jsonl"),new[]{meta,context,Event(bucket.AddDays(-91),units,1)},new UTF8Encoding(false));
        var day=DateTimeOffset.Now.ToString("yyyy-MM-dd");
        LocalUsage.Read(root,day,day);
        var version=typeof(LocalUsage).GetField("ScanVersion",System.Reflection.BindingFlags.NonPublic|System.Reflection.BindingFlags.Static);
        var before=version.GetValue(null);
        var stats=LocalUsage.ReadSyncBuckets(root,DateTimeOffset.UtcNow);
        LocalUsage.Read(root,day,day);
        Check(before.Equals(version.GetValue(null)),"Sync and UI retain the same parsed log cache");
        var rows=(List<long[]>)stats["buckets"];
        Check(rows.Count==1 && rows[0].SequenceEqual(new long[]{(long)(bucket-Epoch).TotalSeconds,0,2*units,4,2,1,6,2,0}),"UTC buckets, archive dedup, retention");
        var boundary=bucket.AddDays(90).AddSeconds(11);
        Check(((List<long[]>)LocalUsage.ReadSyncBuckets(root,boundary)["buckets"]).Single()[7]==2 &&
            ((List<long[]>)LocalUsage.ReadSyncBuckets(root,boundary.AddTicks(1))["buckets"]).Single()[7]==1,
            "A cached five-minute bucket drops only the expired event at the exact retention boundary");
        Check(!Json.Serialize(stats).Contains("PRIVATE")&&!Json.Serialize(stats).Contains(baseRoot),"No chat, ids, path, or hostname");
        File.WriteAllLines(Path.Combine(root,"sessions","different-account.jsonl"),new[]{
            meta.Replace("fixture-account-a","fixture-account-b").Replace("PRIVATE-THREAD","OTHER-THREAD"),
            context,Event(bucket.AddSeconds(31),999,1)},new UTF8Encoding(false));
        var scopedRows=(List<long[]>)LocalUsage.ReadSyncBuckets(root,DateTimeOffset.UtcNow,keyA)["buckets"];
        Check(scopedRows.Count==1 && scopedRows[0][2]==2*units,"Only current account buckets are encrypted and uploaded");
    }
    static Map Stored(string device,string name) { return (Map)Json.DeserializeObject(File.ReadAllText(Path.Combine(baseRoot,device,name))); }
    static Map Cache(string device) { return Stored(device,Path.Combine("sync-cache",account+".json")); }
    static void Sample(string device,DateTimeOffset time,double used,long reset,bool clock=false) {
        var quota=new Map{{"windows",new List<object>{new Map{{"label","Weekly"},{"usedPercent",used},{"resetAt",reset}}}}};
        RecentUsage.Record(Path.Combine(baseRoot,device),keyA,device,quota,time,clock);
    }
    static Map Interval(string device,DateTimeOffset from,DateTimeOffset to) {
        var root=Path.Combine(baseRoot,device); var logs=Path.Combine(root,"logs");
        var usage=LocalUsage.Read(logs,from.UtcDateTime.ToString("yyyy-MM-dd"),to.UtcDateTime.ToString("yyyy-MM-dd"),DateTimeOffset.UtcNow,from.ToString("o"),to.ToString("o"),timeZone:"UTC",accountKey:keyA);
        var interval=(Map)usage["interval"]; interval["account"]=RecentUsage.Read(root,keyA,from,to);
        UsageSync.AttachInterval(root,logs,keyA,interval,from,to,()=>false);
        return interval;
    }
    static void Group(string device,string modelLocal,string modelPeer,int localTokens,int peerTokens,DateTimeOffset from,DateTimeOffset to) {
        var group=(Map)Interval(device,from,to)["group"];
        var members=((IEnumerable<Map>)group["members"]).ToArray(); var combined=(Map)group["combined"];
        Check(members.Length==2 && (bool)members[0]["isLocal"] && !(bool)members[1]["isLocal"],"Two devices, correct identity");
        var local=((IEnumerable<Map>)members[0]["models"]).Single(); var peer=((IEnumerable<Map>)members[1]["models"]).Single();
        Check((string)local["model"]==modelLocal && Convert.ToInt64(local["totalTokens"])==localTokens && (string)peer["model"]==modelPeer && Convert.ToInt64(peer["totalTokens"])==peerTokens,"Exact per-member models and totals");
        var all=((IEnumerable<Map>)combined["models"]).ToArray();
        Check(all.Length==2 && all.Sum(m=>Convert.ToInt64(m["totalTokens"]))==localTokens+peerTokens &&
            all.Sum(m=>Convert.ToInt64(m["cachedInputTokens"]))==8 && all.Sum(m=>Convert.ToInt64(m["cacheWriteInputTokens"]))==4 &&
            all.All(m=>(bool)m["cacheWriteKnown"]) && Convert.ToInt64(combined["eventCount"])==4 && !(bool)combined["partial"],"Exact combined token, cache, write and event totals");
    }
'@
$code += @'
    public static int Main(string[] args) {
        try { Run(args); return 0; }
        catch(Exception e) {
            Console.Error.WriteLine("FAIL after "+checks+" checks: "+e.GetType().Name+(e.GetType()==typeof(Exception)?" "+e.Message:""));
            return 1;
        }
    }
    static void BackgroundChecks(Map sourceConfig,Map sourceCache,DateTimeOffset from,DateTimeOffset to) {
        // The new temp install has a fresh in-process cache, as after a Helper restart.
        var root=Directory.CreateDirectory(Path.Combine(baseRoot,"cooldown")).FullName;
        var cfg=new Map(sourceConfig);var cache=new Map(sourceCache);
        Action saveConfig=()=>File.WriteAllText(Path.Combine(root,"sync-config.json"),Json.Serialize(new Map{{"version",1},{"accounts",new Map{{account,cfg}}}}));
        saveConfig();
        var path=Path.Combine(Directory.CreateDirectory(Path.Combine(root,"sync-cache")).FullName,account+".json");
        var old=DateTimeOffset.UtcNow.AddMinutes(-2).ToString("o");
        cache["lastAttemptAt"]=cache["lastSyncAt"]=old;
        cache["lastUploadAt"]=DateTimeOffset.UtcNow.ToString("o");
        File.WriteAllText(path,Json.Serialize(cache));
        var local=new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}};
        Task pending=null;
        Func<Map> attach=()=> {
            var range=new Map{{"local",local},{"account",new Map{{"status","ok"}}}};
            pending=UsageSync.AttachInterval(root,Path.Combine(root,"nonexistent-log-root"),keyA,range,from,to,()=>true);
            return (Map)range["group"];
        };
        var peer=(Map)((object[])cache["peers"])[0];var originalTime=peer["relayUpdatedAt"];
        foreach(var offset in new[]{-601,-600}) {
            peer["relayUpdatedAt"]=to.AddSeconds(offset).ToString("o");
            var payload=UsageSync.BuildGroupPayload(cfg,cache,local,from,to);
            Check(Convert.ToInt32(((Map)payload["combined"])["staleMembers"])==(offset==-601?1:0),"Ten-minute stale cutoff");
        }
        peer["relayUpdatedAt"]=null;
        Check(Convert.ToInt32(((Map)UsageSync.BuildGroupPayload(cfg,cache,local,from,to)["combined"])["staleMembers"])==1,"Missing peer timestamp is stale");
        peer["relayUpdatedAt"]=originalTime;
        var scopedVersion=peer["v"];
        peer["v"]=1;
        var legacy=UsageSync.BuildGroupPayload(cfg,cache,local,from,to);
        Check(((IEnumerable<Map>)legacy["members"]).Count()==2 &&
            Convert.ToInt64(((Map)legacy["combined"])["eventCount"])==0 &&
            (bool)((Map)legacy["combined"])["partial"],"Legacy peer is visible but contributes no unscoped usage");
        peer["v"]=scopedVersion;
        // v2 legacy 8-column peer remains readable alongside v3 tier-aware local/peer rows, and v3 tiers merge into combined totals.
        var v2Peer=new Map(peer); v2Peer["v"]=2;
        v2Peer["buckets"]=new object[]{new object[]{(long)(from-Epoch).TotalSeconds,0L,100L,50L,0L,1L,10L,1L}};
        var v2Cache=new Map(cache); v2Cache["peers"]=new object[]{v2Peer};
        var v2Group=UsageSync.BuildGroupPayload(cfg,v2Cache,local,from,to);
        var v2Combined=((IEnumerable<Map>)((Map)v2Group["combined"])["models"]).Single();
        Check(Convert.ToInt64(v2Combined["totalTokens"])==110 && !v2Combined.ContainsKey("tiers"),"v2 8-column peer integrates cleanly as default tier");
        var v3Peer=new Map(peer); v3Peer["v"]=3;
        v3Peer["models"]=new object[]{"gpt-6.2-sol"};
        v3Peer["buckets"]=new object[]{new object[]{(long)(from-Epoch).TotalSeconds,0L,200L,100L,0L,1L,20L,1L,2L}};
        var v3Local=new Map{{"models",new[]{new Map{{"model","gpt-6.2-sol"},{"inputTokens",100L},{"cachedInputTokens",50L},{"cacheWriteInputTokens",0L},{"cacheWriteKnown",true},{"outputTokens",10L},{"totalTokens",110L},
            {"tiers",new Map{{"fast",new Map{{"inputTokens",100L},{"cachedInputTokens",50L},{"cacheWriteInputTokens",0L},{"cacheWriteKnown",true},{"outputTokens",10L},{"totalTokens",110L}}}}}}}},{"eventCount",1L},{"partial",false}};
        var v3Cache=new Map(cache); v3Cache["peers"]=new object[]{v3Peer};
        var timeline=new LocalUsage.Billing();
        var t0=DateTimeOffset.FromUnixTimeSeconds(from.ToUnixTimeSeconds()/300*300);
        var deadline=t0.AddDays(1).ToUnixTimeSeconds();
        timeline.Points.Add(new LocalUsage.WeeklyLogSample {UtcTicks=t0.UtcTicks,Used=98,Reset=deadline,Balance=500});
        timeline.Observe(t0.AddMinutes(6),99,deadline,0);
        timeline.Observe(t0.AddMinutes(8),100,deadline,0);
        timeline.Observe(t0.AddMinutes(8),100,deadline,0);
        timeline.Points.Add(new LocalUsage.WeeklyLogSample {UtcTicks=t0.AddMinutes(15).UtcTicks,Used=100,Reset=deadline,Balance=490});
        timeline.ObservePaid(t0.AddMinutes(9).ToUnixTimeSeconds(),t0.AddMinutes(15).ToUnixTimeSeconds());
        timeline.Resolve(t0,t0.AddMinutes(15));
        foreach(var name in new[]{"included","credits","unknown"})timeline.Summary[name]=new Map[0];
        var paidPeer=new Map(v3Peer);
        paidPeer["buckets"]=new object[]{new object[]{t0.ToUnixTimeSeconds(),0L,10L,5L,0L,1L,1L,1L,0L},
            new object[]{t0.AddMinutes(5).ToUnixTimeSeconds(),0L,20L,10L,0L,1L,2L,1L,1L},
            new object[]{t0.AddMinutes(10).ToUnixTimeSeconds(),0L,30L,15L,0L,1L,3L,1L,2L}};
        var paidCache=new Map(cache); paidCache["peers"]=new object[]{paidPeer};
        var groupBill=UsageSync.BuildGroupPayload(cfg,paidCache,local,t0,t0.AddMinutes(15),billing:timeline);
        var memberBill=(Map)((IEnumerable<Map>)groupBill["members"]).Single(m=>!(bool)m["isLocal"] && m.ContainsKey("billing"))["billing"];
        Func<string,Map> onlyModel=name=>((IEnumerable<Map>)memberBill[name]).Single();
        Check((long)onlyModel("included")["totalTokens"]==11 && (long)onlyModel("unknown")["totalTokens"]==22 &&
            (long)onlyModel("credits")["totalTokens"]==33 && ((Map)onlyModel("credits")["tiers"]).ContainsKey("ultrafast") &&
            (double)timeline.Summary["balanceDrop"]==10 && !Json.Serialize(groupBill).Contains("balanceDrop"),
            "Peer bucket across switch is unassigned, preserves tiers and duplicate peer points never double-charge");
        var v3Group=UsageSync.BuildGroupPayload(cfg,v3Cache,v3Local,from,to);
        var v3Combined=((IEnumerable<Map>)((Map)v3Group["combined"])["models"]).Single();
        var v3Tiers=(Map)v3Combined["tiers"];
        Check(Convert.ToInt64(v3Combined["totalTokens"])==330 &&
            Convert.ToInt64(((Map)v3Tiers["fast"])["totalTokens"])==110 &&
            Convert.ToInt64(((Map)v3Tiers["ultrafast"])["totalTokens"])==220,"v3 tier-aware peer and local models merge per-tier into combined totals");
        Check(((IEnumerable<Map>)attach()["members"]).Count()==2,"Cached group immediately restored");
        Func<Map> status=()=>UsageSync.Handle(root,"",keyA,new Map{{"action","status"}},()=>true);
        Check(SpinWait.SpinUntil(()=>(string)status()["lastSyncAt"]!=old,5000) && status()["lastError"]==null,"Due pull with upload still in cooldown skips log scan");
        var at=(string)status()["lastSyncAt"];
        Check(pending!=null && pending.Wait(2000),"Panel can await the first pull without delaying cached results");
        var refreshed=new Map{{"local",local},{"account",new Map{{"status","ok"}}}};
        Check(UsageSync.AttachInterval(root,"",keyA,refreshed,from,to,()=>true,refresh:false)==null &&
            (string)((Map)refreshed["group"])["lastSyncAt"]==at,"Second panel response sees the new cache without another pull");
        attach();Thread.Sleep(100);
        Check((string)status()["lastSyncAt"]==at,"Recent pull is throttled");
        var listener=new TcpListener(IPAddress.Loopback,0);listener.Start();
        try {
            root=Directory.CreateDirectory(Path.Combine(baseRoot,"slow")).FullName;
            cfg["relayUrl"]="http://127.0.0.1:"+((IPEndPoint)listener.LocalEndpoint).Port;
            saveConfig();
            File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(root,"sync-cache")).FullName,account+".json"),Json.Serialize(cache));
            var reply=Task.Run(attach);
            Check(reply.Wait(3000) && ((IEnumerable<Map>)reply.Result["members"]).Count()==2,"Interval never waits for relay response");
            Check(SpinWait.SpinUntil(()=>listener.Pending(),5000),"Background request reached stalled relay");
            var firstPull=pending;
            attach();
            Check(firstPull!=null && !firstPull.IsCompleted && ReferenceEquals(firstPull,pending),"Concurrent views share the pending refresh");
            var during=Task.Run(status);
            Check(during.Wait(1500) && (bool)during.Result["ok"],"Settings status remains responsive during network I/O");
            Check(SpinWait.SpinUntil(()=>object.Equals(status()["lastError"],"REQUEST_TIMEOUT"),20000),"Fifteen-second whole-response timeout");
            var timedOut=((IEnumerable<Map>)attach()["members"]).ToArray();
            Check(timedOut.Length==2 && timedOut.All(m=>(string)m["presence"]=="unknown"),
                "Timeout preserves cached peers but cannot claim they are online");
        } finally { listener.Stop(); }
        // Periodic background scheduler respects cadence (0 = on-open only, >0 = periodic auto sync) and dynamic rescheduling.
        var schedRoot=Directory.CreateDirectory(Path.Combine(baseRoot,"scheduler")).FullName;
        var schedCfg=new Map(sourceConfig);
        schedCfg["syncIntervalMinutes"]=0;
        File.WriteAllText(Path.Combine(schedRoot,"sync-config.json"),Json.Serialize(new Map{{"version",1},{"accounts",new Map{{account,schedCfg}}}}));
        var schedCachePath=Path.Combine(Directory.CreateDirectory(Path.Combine(schedRoot,"sync-cache")).FullName,account+".json");
        var stale=DateTimeOffset.UtcNow.AddMinutes(-10).ToString("o");
        var schedCache=new Map(sourceCache);
        schedCache["lastAttemptAt"]=schedCache["lastSyncAt"]=stale;
        schedCache["lastUploadAt"]=DateTimeOffset.UtcNow.ToString("o");
        File.WriteAllText(schedCachePath,Json.Serialize(schedCache));
        Func<Map> schedStatus=()=>UsageSync.Handle(schedRoot,"",keyA,new Map{{"action","status"}},()=>true);
        Check(Convert.ToInt32(schedStatus()["syncIntervalMinutes"])==0,"On-open cadence persisted");
        var logsA=Path.Combine(baseRoot,"A","logs");
        Check(!UsageSync.FlushBeforeIdle(schedRoot,logsA,keyA,DateTimeOffset.UtcNow,()=>true,false),"On-open cadence does not queue a final upload");
        using(var sched=UsageSync.StartScheduler(schedRoot,Path.Combine(schedRoot,"nonexistent-log-root"),keyA,()=>true,initialGraceMs:50,testIntervalMs:80)) {
            Thread.Sleep(220);
            Check((string)schedStatus()["lastSyncAt"]==stale,"On-open cadence does not fire background timer");
            var updated=UsageSync.Handle(schedRoot,"",keyA,new Map{{"action","update_settings"},{"syncIntervalMinutes",2}},()=>true);
            Check(object.Equals(updated["ok"],true) && Convert.ToInt32(updated["syncIntervalMinutes"])==2,"Cadence update succeeds");
            Check(SpinWait.SpinUntil(()=>(string)schedStatus()["lastSyncAt"]!=stale,5000) && schedStatus()["lastError"]==null,"Enabling periodic cadence reschedules and syncs in background without opening popup");
        }
        foreach(var minutes in new[]{5,15,30}) {
            var hbRoot=Directory.CreateDirectory(Path.Combine(baseRoot,"heartbeat-"+minutes)).FullName;
            var hbCfg=new Map(sourceConfig);hbCfg["syncIntervalMinutes"]=minutes;
            File.WriteAllText(Path.Combine(hbRoot,"sync-config.json"),Json.Serialize(new Map{{"version",1},{"accounts",new Map{{account,hbCfg}}}}));
            var hbPath=Path.Combine(Directory.CreateDirectory(Path.Combine(hbRoot,"sync-cache")).FullName,account+".json");
            var hbCache=new Map(sourceCache);
            hbCache["lastProbeAt"]=hbCache["lastAttemptAt"]=hbCache["lastSyncAt"]=DateTimeOffset.UtcNow.AddSeconds(-125).ToString("o");
            hbCache.Remove("lastScannedAt");
            hbCache.Remove("presence"); // Exercise the regular activity probe without a forced wake-up.
            if(minutes==15) hbCache["lastUploadAt"]=DateTimeOffset.UtcNow.AddDays(-4).ToString("o");
            else hbCache.Remove("lastUploadAt");
            File.WriteAllText(hbPath,Json.Serialize(hbCache));
            var written=File.GetLastWriteTimeUtc(hbPath);
            Check(UsageSync.FlushBeforeIdle(hbRoot,logsA,keyA,DateTimeOffset.UtcNow.AddDays(-3),()=>true,false)==(minutes==15),
                "Old activity is queued only when newer than a known successful upload");
            Func<Map> hbStatus=()=>UsageSync.Handle(hbRoot,"",keyA,new Map{{"action","status"}},()=>true);
            var hbBefore=hbStatus()["lastSyncAt"];
            var hbLogs=Path.Combine(hbRoot,"logs");
            if(minutes==5) {
                var sessions=Directory.CreateDirectory(Path.Combine(hbLogs,"sessions")).FullName;
                LocalUsage.Prewarm(hbLogs);
                var prior=File.ReadAllLines(Path.Combine(logsA,"sessions","PRIVATE-FILENAME.jsonl"));
                File.WriteAllLines(Path.Combine(sessions,"brief.jsonl"),
                    new[]{prior[0],prior[1],Event(DateTimeOffset.UtcNow.AddSeconds(-100),10,1)},new UTF8Encoding(false));
            }
            var uploadCount=uploads;
            using(var sched=UsageSync.StartScheduler(hbRoot,hbLogs,keyA,()=>true,initialGraceMs:30)) {
                Check(SpinWait.SpinUntil(()=>!object.Equals(hbStatus()["lastSyncAt"],hbBefore),5000) && hbStatus()["lastError"]==null,
                    "A short session gets a presence probe within two minutes even on long upload intervals");
                Check(File.GetLastWriteTimeUtc(hbPath)==written && uploads==uploadCount,"Heartbeat skips snapshot upload and cache rewrite");
                if(minutes==5) {
                    var seen=((Map[])Act("B","sync_now")["members"]).Single(m=>!(bool)m["isLocal"]);
                    Check((string)seen["presence"]=="active","A remote peer observes the short session during upload cooldown");
                    LocalUsage.ReleaseIdle();
                    var panel=Directory.CreateDirectory(Path.Combine(baseRoot,"on-open-panel")).FullName;
                    var panelCfg=new Map(sourceConfig);panelCfg["syncIntervalMinutes"]=0;
                    File.WriteAllText(Path.Combine(panel,"sync-config.json"),Json.Serialize(new Map{{"version",1},{"accounts",new Map{{account,panelCfg}}}}));
                    var panelCache=new Map(sourceCache);panelCache["lastSyncAt"]=stale;
                    File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(panel,"sync-cache")).FullName,account+".json"),Json.Serialize(panelCache));
                    UsageSync.AttachInterval(panel,hbLogs,keyA,new Map{{"local",local}},from,to,()=>true,membersOnly:true);
                    Check(LocalUsage.LastActivity(null,DateTimeOffset.UtcNow)==DateTimeOffset.MinValue && uploads==uploadCount,
                        "On-open panel does not reload the released index or upload");
                    seen=((Map[])Act("B","sync_now")["members"]).Single(m=>!(bool)m["isLocal"]);
                    Check((string)seen["presence"]=="online","Panel pull explicitly clears the old active state on the relay");
                }
            }
        }
        // Idle GET uses the wildcard validator even when no snapshot is cached.
        var sleepRoot=Directory.CreateDirectory(Path.Combine(baseRoot,"idle-presence")).FullName;
        var sleepCfg=new Map(sourceConfig);sleepCfg["syncIntervalMinutes"]=2;
        File.WriteAllText(Path.Combine(sleepRoot,"sync-config.json"),Json.Serialize(new Map{{"version",1},{"accounts",new Map{{account,sleepCfg}}}}));
        var sleepPath=Path.Combine(Directory.CreateDirectory(Path.Combine(sleepRoot,"sync-cache")).FullName,account+".json");
        var sleepCache=new Map(sourceCache);sleepCache.Remove("presence");sleepCache.Remove("etag");sleepCache["lastSyncAt"]=stale;
        File.WriteAllText(sleepPath,Json.Serialize(sleepCache));
        var originalWrite=File.GetLastWriteTimeUtc(sleepPath);
        Func<Map> viewMembers=()=>{
            var range=new Map{{"local",local}};
            UsageSync.AttachInterval(sleepRoot,logsA,keyA,range,from,to,()=>true,refresh:false,membersOnly:true);
            return (Map)range["group"];
        };
        LocalUsage.ReleaseIdle();
        using(var sched=UsageSync.StartScheduler(sleepRoot,logsA,keyA,()=>true,initialGraceMs:30,idle:true)) {
            Check(SpinWait.SpinUntil(()=>((IEnumerable<Map>)viewMembers()["members"]).Skip(1).First().ContainsKey("presence"),5000),
                "Sleeping scheduler receives peer presence through a wildcard GET");
            Check(File.GetLastWriteTimeUtc(sleepPath)==originalWrite && object.Equals(viewMembers()["lastSyncAt"],sleepCache["lastSyncAt"]) &&
                LocalUsage.LastActivity(null,DateTimeOffset.UtcNow)==DateTimeOffset.MinValue,
                "Idle heartbeat and panel refresh leave snapshot, history and sync time untouched");
        }
        Func<Map> refreshMembers=()=>{
            var range=new Map{{"local",local}};
            UsageSync.AttachInterval(sleepRoot,logsA,keyA,range,from,to,()=>true,membersOnly:true);
            return (Map)range["group"];
        };
        int pullsBefore=requests,putsBefore=uploads;
        connected=false;
        Check(((IEnumerable<Map>)refreshMembers()["members"]).All(m=>(string)m["presence"]=="unknown") &&
            requests==pullsBefore,"Offline panel uses unknown for both peers and self and skips network");
        connected=true;
        var fresh=refreshMembers();
        var freshCache=Cache("idle-presence");
        Check(!object.Equals(fresh["lastSyncAt"],stale) && ((IEnumerable<Map>)fresh["members"]).Count()==2 &&
            freshCache.ContainsKey("etag") && object.Equals(freshCache["lastAttemptAt"],sleepCache["lastAttemptAt"]) &&
            object.Equals(freshCache["lastProbeAt"],sleepCache["lastProbeAt"]) &&
            object.Equals(freshCache["lastScannedAt"],sleepCache["lastScannedAt"]) &&
            LocalUsage.LastActivity(null,DateTimeOffset.UtcNow)==DateTimeOffset.MinValue,
            "Panel pulls fresh snapshots during sleep without changing upload cadence or loading logs");
        Check(object.Equals(refreshMembers()["lastSyncAt"],fresh["lastSyncAt"]) &&
            uploads==putsBefore && requests==pullsBefore+1,"Only one GET and no PUT for repeated panel refreshes");
        using(var sched=UsageSync.StartScheduler(sleepRoot,logsA,keyA,()=>true,initialGraceMs:30)) {
            Check(SpinWait.SpinUntil(()=>!object.Equals(viewMembers()["lastSyncAt"],fresh["lastSyncAt"]),5000),
                "Waking after idle announces presence before the next scheduled upload");
        }
        var inactiveRoot=Directory.CreateDirectory(Path.Combine(baseRoot,"scheduler-inactive")).FullName;
        var activeCfg=new Map(sourceConfig);activeCfg["syncIntervalMinutes"]=5;
        File.WriteAllText(Path.Combine(inactiveRoot,"sync-config.json"),Json.Serialize(new Map{{"version",1},{"accounts",new Map{{account,activeCfg}}}}));
        var inactiveCachePath=Path.Combine(Directory.CreateDirectory(Path.Combine(inactiveRoot,"sync-cache")).FullName,account+".json");
        var inactiveCache=new Map(sourceCache);inactiveCache["lastAttemptAt"]=inactiveCache["lastSyncAt"]=stale;
        File.WriteAllText(inactiveCachePath,Json.Serialize(inactiveCache));
        using(var sched=UsageSync.StartScheduler(inactiveRoot,Path.Combine(inactiveRoot,"nonexistent-log-root"),keyA,()=>false,initialGraceMs:30,testIntervalMs:50)) {
            Thread.Sleep(180);
            Check((string)UsageSync.Handle(inactiveRoot,"",keyA,new Map{{"action","status"}},()=>true)["lastSyncAt"]==stale,"Inactive session never runs scheduled sync");
        }
    }
    static void HistoricalSync(DateTimeOffset from) {
        // Simulate upgrading a helper that has a successful upload but no local bucket digest.
        var bucket=from.AddDays(-3);
        Logs("old", "gpt-6-sol", 20, bucket);
        Act("old","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","old"}});
        var invitation=Act("old","create_invite",new Map{{"label","reader"}});
        var legacy=Cache("old");
        legacy.Remove("lastBucketHash");
        var root=Directory.CreateDirectory(Path.Combine(baseRoot,"upgrade")).FullName;
        var logs=Path.Combine(baseRoot,"old","logs");
        var path=Path.Combine(Directory.CreateDirectory(Path.Combine(root,"sync-cache")).FullName,account+".json");
        File.WriteAllText(path,Json.Serialize(legacy));
        File.Copy(Path.Combine(baseRoot,"old","sync-config.json"),Path.Combine(root,"sync-config.json"));
        var last=bucket.AddSeconds(51);
        var puts=uploads;
        Func<bool,bool> flush=online=>UsageSync.FlushBeforeIdle(root,logs,keyA,last,()=>true,online);
        Check(!flush(true) && Cache("upgrade").ContainsKey("lastBucketHash") && uploads==puts,
            "First upgraded scan persists the missing digest without uploading unchanged content");
        var write=File.GetLastWriteTimeUtc(path);
        var count=requests;
        Check(!flush(true) && requests==count && File.GetLastWriteTimeUtc(path)==write,
            "Old identical buckets do not cause another network request or cache write");
        var dir=Path.Combine(logs,"sessions");
        var prior=File.ReadAllLines(Path.Combine(dir,"PRIVATE-FILENAME.jsonl"));
        File.WriteAllLines(Path.Combine(dir,"late.jsonl"),new[]{
            prior[0].Replace("PRIVATE-THREAD","LATE-THREAD").Replace("PRIVATE-SESSION","LATE-SESSION"),
            prior[1].Replace("PRIVATE-TURN","LATE-TURN"),Event(bucket.AddDays(-1),10,1)},new UTF8Encoding(false));
        LocalUsage.ReleaseIdle();
        Check(flush(false) && requests==count && File.GetLastWriteTimeUtc(path)==write,
            "An older event discovered offline stays pending despite an unchanged newest timestamp");
        Check(!flush(true) && uploads==puts+1 && !flush(false),
            "Reconnect uploads recovered history exactly once");
        var sent = uploads;
        Act("reader","join_invite",new Map{{"inviteCode",invitation["inviteCode"]}});
        Check(uploads==sent,"A new device without a Codex root downloads peers without uploading a fake zero");
        var peer=(Map)((object[])Cache("reader")["peers"]).Single();
        var rows=((object[])peer["buckets"]).Cast<object[]>().ToArray();
        Check(rows.Length==2 && rows.Sum(row=>Convert.ToInt64(row[2]))==50 &&
            rows.Sum(row=>Convert.ToInt64(row[7]))==3,
            "Reader decrypts original plus delayed historical usage without duplication");
        var good=Cache("upgrade");
        var missing=Path.Combine(root,"logs");
        var gets=requests;
        Act("upgrade","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Check(requests==gets+1 && uploads==sent && UsageSync.FlushBeforeIdle(root,missing,keyA,last,()=>true,true),
            "A missing source directory preserves the previous upload, pulls peers and leaves a retry pending");
        Check(!flush(true) && uploads==sent && Act("upgrade","status")["lastError"]==null,
            "An identical successful scan clears a read failure without re-uploading");
        var delayed=Path.Combine(dir,"late.jsonl");
        LocalUsage.ReleaseIdle();
        using(var locked=File.Open(delayed,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            var failed=UsageSync.Handle(root,logs,keyA,new Map{{"action","sync_now"}},()=>true);
            Check(object.Equals(failed["errorCode"],"LOCAL_USAGE_UNAVAILABLE") &&
                flush(true) && UsageSync.FlushBeforeIdle(root,logs,keyA,DateTimeOffset.UtcNow,()=>true,true),
                "A locked session blocks both historical and recent uploads until it can be read");
            var kept=Cache("upgrade");
            Check(uploads==sent && new[]{"lastUploadHash","lastBucketHash","lastUploadAt"}.All(k=>object.Equals(kept[k],good[k])),
                "Failed reads cannot replace a complete snapshot or commit a partial digest");
        }
        File.AppendAllText(delayed,Event(bucket.AddDays(-1).AddSeconds(20),10,2)+"\n");
        Check(!flush(true) && uploads==sent+1 && !flush(false),"Unlocked history uploads once on retry");
        Act("reader","sync_now");
        peer=(Map)((object[])Cache("reader")["peers"]).Single();
        rows=((object[])peer["buckets"]).Cast<object[]>().ToArray();
        Check(rows.Sum(row=>Convert.ToInt64(row[2]))==60 && rows.Sum(row=>Convert.ToInt64(row[7]))==4,
            "Reader sees both original and recovered usage after the lock is released");

        Sample("upgrade",from,7,(long)(from.AddDays(3)-Epoch).TotalSeconds);
        var history=Directory.GetFiles(Path.Combine(root,"account-usage-history"),"*.jsonl",SearchOption.AllDirectories).Single();
        var original=File.ReadAllBytes(history);
        File.AppendAllText(history,"{broken\n");
        File.AppendAllText(delayed,Event(bucket.AddDays(-1).AddSeconds(40),10,3)+"\n");
        gets=requests;
        Check(!flush(true) && requests==gets+2 && uploads==sent+2,
            "Corrupt quota history cannot block a recovered usage upload or peer download");
        var status=Act("upgrade","status");
        Check(status["lastError"]==null && object.Equals(status["historyError"],"HISTORY_CORRUPT"),
            "Official history has its own diagnostic independent of successful token sync");
        Act("reader","sync_now");
        peer=(Map)((object[])Cache("reader")["peers"]).Single();
        rows=((object[])peer["buckets"]).Cast<object[]>().ToArray();
        Check(rows.Sum(row=>Convert.ToInt64(row[2]))==70 && ((object[])peer["accountSamples"]).Length==0,
            "Reader receives exact tokens and no guessed or partial quota samples");
        File.WriteAllBytes(history,original);
        using(var locked=File.Open(history,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            Check(!flush(true) && uploads==sent+2 && object.Equals(Act("upgrade","status")["historyError"],"HISTORY_READ_FAILED"),
                "A quota file lock changes the diagnostic but does not repeat an identical upload");
        }
        Check(!flush(true) && uploads==sent+3 && Act("upgrade","status")["historyError"]==null && !flush(false),
            "Once restored, real quota samples sync even with unchanged token buckets");
        Act("reader","sync_now");
        peer=(Map)((object[])Cache("reader")["peers"]).Single();
        Check(((object[])peer["accountSamples"]).Length==1,"Reader receives the restored sample");
    }
    static void BucketChecks() {
        var cutoff=DateTimeOffset.Parse("2027-03-01T08:00:00+08:00");
        var start=cutoff.AddMinutes(-5); var end=cutoff.AddMinutes(5);
        var root=Directory.CreateDirectory(Path.Combine(baseRoot,"promo")).FullName;
        var dir=Directory.CreateDirectory(Path.Combine(root,"sessions")).FullName;
        const string model="gpt-6.2-astra";
        File.WriteAllLines(Path.Combine(dir,"mixed.jsonl"),new[]{
            Json.Serialize(new {type="session_meta",payload=new {id="promo",model_provider="openai",account_scoped=true,creator_account_id="fixture-account-a"}}),
            Json.Serialize(new {type="event_msg",timestamp=start.ToString("o"),payload=new {type="thread_settings_applied",thread_settings=new {model=model,service_tier="ultrafast"}}}),
            Json.Serialize(new {type="turn_context",payload=new {root_turn_id="promo",model=model}}),
            Event(cutoff.AddSeconds(-1),100,1),Event(cutoff,100,2)},new UTF8Encoding(false));
        var timeline=new LocalUsage.Billing();
        timeline.ObservePaid(start.ToUnixTimeSeconds(),end.ToUnixTimeSeconds());
        var interval=(Map)LocalUsage.Read(root,"2027-02-28","2027-03-01",end,start.ToString("o"),end.ToString("o"),
            timeZone:"UTC",accountKey:keyA,billing:timeline)["interval"];
        var local=(Map)interval["local"];
        var peer=(Map)Json.DeserializeObject(Json.Serialize(LocalUsage.ReadSyncBuckets(root,end,keyA)));
        peer["v"]=3;peer["memberId"]="peer";peer["nickname"]="peer";peer["updatedAt"]=end.ToUnixTimeSeconds();peer["relayUpdatedAt"]=end.ToString("o");
        var cache=new Map{{"peers",new object[]{peer}}};
        var cfg=new Map{{"groupId","promo"},{"memberId","self"}};
        var group=UsageSync.BuildGroupPayload(cfg,cache,local,start,end,billing:timeline);
        Func<object,Map> modelRow=rows=>((IEnumerable<Map>)rows).Single();
        Action<object,long> promo=(rows,copies)=>{
            var p=(Map)modelRow(rows)["promoUltrafast"];
            Check((long)p["inputTokens"]==100*copies && (long)p["cachedInputTokens"]==2*copies && (long)p["outputTokens"]==3*copies,
                "Ultrafast promotion uses the UTC event date and excludes the cutoff instant");
        };
        foreach(Map member in (IEnumerable<Map>)group["members"]) {
            promo(member["models"],1);
            promo(((Map)member["billing"])["credits"],1);
        }
        promo(((Map)group["combined"])["models"],2);
        var empty=new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}};
        Func<DateTimeOffset,DateTimeOffset,Map> part=(a,b)=>(Map)UsageSync.BuildGroupPayload(cfg,cache,empty,a,b)["combined"];
        var left=part(start,start.AddMinutes(1));var right=part(start.AddMinutes(1),cutoff);
        var full=part(start,cutoff);var after=part(cutoff,end);
        Check((bool)left["partial"] && (bool)right["partial"] && !(bool)full["partial"] && !(bool)after["partial"] &&
              (long)left["eventCount"]==1 && (long)right["eventCount"]==0 &&
              (long)modelRow(left["models"])["totalTokens"]==(long)modelRow(full["models"])["totalTokens"],
              "An unaligned split assigns the crossing bucket once and marks both sides partial");
        promo(full["models"],1);promo(after["models"],0);
    }
    static void PaidSync() {
        var start=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()-780);
        var reset=start.AddDays(1).ToUnixTimeSeconds();
        var dir=Directory.CreateDirectory(Path.Combine(baseRoot,"paid-owner","logs","sessions")).FullName;
        Directory.CreateDirectory(Path.Combine(baseRoot,"paid-reader","logs","sessions"));
        var events=new List<string>{Json.Serialize(new {type="session_meta",payload=new {
            creator_account_id="fixture-account-a",account_scoped=true,id="paid",model_provider="openai"}})};
        for(int i=0;i<4;i++) events.Add(Json.Serialize(new {type="event_msg",timestamp=start.AddMinutes(i*4).ToString("o"),
            payload=new {type="token_count",info=(object)null,rate_limits=new {limit_id="codex",plan_type="pro",
            credits=new {balance=9876.5-i,has_credits=true,unlimited=false},
            secondary=new {used_percent=100,window_minutes=10080,resets_at=reset}}}}));
        File.WriteAllLines(Path.Combine(dir,"paid.jsonl"),events,new UTF8Encoding(false));
        Act("paid-owner","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","owner"}});
        var invite=Act("paid-owner","create_invite",new Map{{"label","reader"}});
        Act("paid-owner","sync_now");
        Act("paid-reader","join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
        Act("paid-reader","sync_now");
        var peer=(Map)((object[])Cache("paid-reader")["peers"]).Single();
        Check(peer.ContainsKey("paidRanges") && !Json.Serialize(peer).Contains("balance") && !Json.Serialize(peer).Contains("9876.5"),
            "Signed paid ranges arrive through the relay without raw balances");
        var b=new LocalUsage.Billing();
        var reader=Path.Combine(baseRoot,"paid-reader");
        var peers=new UsageSync.PeerView(reader,keyA);
        UsageSync.LoadBilling(reader,keyA,peers,b,start,start.AddMinutes(13),start.AddMinutes(13));
        b.Resolve(start,start.AddMinutes(13));
        Check(b.Phase(start.UtcTicks,start.AddMinutes(3).UtcTicks)==2 &&
              b.Phase(start.AddMinutes(4).UtcTicks,start.AddMinutes(12).UtcTicks)==1 &&
              b.Phase(start.AddMinutes(12).UtcTicks,start.AddMinutes(13).UtcTicks)==2 && b.Summary["balanceDrop"]==null,
              "A second client can classify only the supported interval without fabricating account spend");
        Console.WriteLine("PASS two-client encrypted Credits sync and balance privacy");
    }
    static void Run(string[] args) {
        baseRoot=args[0];url=args[1];admin=args[2];
        WebRequest.DefaultWebProxy=new WebProxy();
        CurrentNetworkDiagnosis=new Map{{"fixture",true}};
        keyA=AccountFingerprint("fixture-account-a");keyOther=AccountFingerprint("fixture-account-b");
        account=B64(Convert.FromBase64String(keyA));
        Ipc();
        CalibrationChecks(baseRoot);
        Crypto(account); Console.WriteLine("PASS authenticated encryption, independent wire format, input bounds");
        foreach(var relay in new[]{"https://example.test/base/","http://localhost:555","http://[::1]:555/",url})
            Check(UsageSync.RelayUrl(relay)==relay.TrimEnd('/'),"Allowed relay URL");
        foreach(var relay in new[]{"http://example.test","https://user@host","https://user:pass@host","https://host/?","https://host/#fragment","file:///foo",new string('x',257)})
            Act("A","create_group",new Map{{"relayUrl",relay}},error:"SYNC_RELAY_URL_INVALID");
        Check(!(bool)Act("A","status")["configured"],"Fresh account unconfigured");
        Act("A","status",key:"",error:"SYNC_ACCOUNT_REQUIRED");
        Act("A","create_group",new Map{{"relayUrl",url},{"adminSecret","incorrect"},{"nickname","A"}},error:"SYNC_AUTH_FAILED");
        Directory.CreateDirectory(Path.Combine(baseRoot,"A","logs"));
        var owner=Act("A","create_group",new Map{{"relayUrl",url},{"adminSecret","  "+admin+"  "},{"nickname","   "}});
        Check(uploads==1,"A readable empty source is a valid zero snapshot");
        Check((string)owner["role"]=="admin" && (bool)owner["enabled"] && (string)owner["nickname"]=="Owner" && Convert.ToInt32(owner["syncIntervalMinutes"])==5 && owner["lastSyncAt"]!=null && owner["lastError"]==null,"Created owner trims secret, defaults blank nickname, defaults 5-minute cadence, and runs initial sync");
        var other=Act("A","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Other"}},keyOther);
        Check((string)other["groupId"]!=(string)owner["groupId"] && (string)Act("A","status")["memberId"]==(string)owner["memberId"],"Account A/B isolated and A restored");
        var inviteReply=Act("A","create_invite",new Map{{"label","Member B"}});
        var invitation=(string)inviteReply["inviteCode"];
        var invite=(Map)Json.DeserializeObject(Encoding.UTF8.GetString(Bytes(invitation.Substring("codexbar-sync://v1/".Length))));
        Check((string)inviteReply["invitedMemberId"]==(string)invite["m"] && (string)inviteReply["memberId"]==(string)owner["memberId"],"Invite response distinguishes self memberId and invitedMemberId");
        Check(invite.Keys.OrderBy(k=>k).SequenceEqual(new[]{"a","g","k","m","n","t","u","v"}),"Invite schema");
        Check((string)UsageSync.DecodeInvite(invitation,account)["g"]==(string)owner["groupId"] && Bytes((string)invite["k"]).Length==32,"Invite round trip");
        Act("B","join_invite",new Map{{"inviteCode",invitation}},keyOther,"SYNC_ACCOUNT_MISMATCH");
        Act("B","join_invite",new Map{{"inviteCode","invalid"}},error:"SYNC_INVITE_INVALID");
        var badKey=new Map(invite);badKey["k"]="AA";
        var missing=new Map(invite);missing.Remove("m");
        foreach(var bad in new[]{badKey,missing}) Act("B","join_invite",new Map{{"inviteCode",Invite(bad)}},error:"SYNC_INVITE_INVALID");
        var badUrl=new Map(invite);badUrl["u"]="http://remote.invalid";
        Act("B","join_invite",new Map{{"inviteCode",Invite(badUrl)}},error:"SYNC_RELAY_URL_INVALID");
        var member=Act("B","join_invite",new Map{{"inviteCode",invitation},{"nickname","   "}});
        Check((string)member["role"]=="member" && (string)member["nickname"]=="Member B" && member["lastSyncAt"]!=null && member["lastError"]==null && ((Map[])member["members"]).Length==2,"Invited identity defaults blank nickname and immediately syncs peers");
        Act("B","create_invite",error:"SYNC_AUTH_FAILED");
        var accounts=(Map)Stored("A","sync-config.json")["accounts"];var config=(Map)accounts[account];
        var ownerToken=Unprotect(config,"memberToken");var groupKey=Unprotect(config,"groupKey");
        var secrets=new[]{admin,ownerToken,(string)invite["t"],groupKey};
        var configs=File.ReadAllText(Path.Combine(baseRoot,"A","sync-config.json"))+File.ReadAllText(Path.Combine(baseRoot,"B","sync-config.json"));
        Check(accounts.Count==2 && groupKey==(string)invite["k"] && Unprotect(config,"adminSecret")==admin && secrets.All(s=>!configs.Contains(s)),"DPAPI and per-account storage");
        var status=Json.Serialize(Act("A","status")); Check(secrets.All(s=>!status.Contains(s)),"Status excludes all secrets");
        Check((bool)Act("A","status")["shareSamples"] && (bool)Act("B","status")["shareSamples"],"Official sample sharing defaults to always-on for created and joined groups");
        Act("A","update_settings",new Map{{"nickname","Owner"},{"syncIntervalMinutes",15}});
        Check(Convert.ToInt32(Act("A","status")["syncIntervalMinutes"])==15,"Custom sync cadence persisted");
        foreach(var badCadence in new object[]{-1,1,7,60,"5",true})
            Act("A","update_settings",new Map{{"syncIntervalMinutes",badCadence}},error:"SYNC_NETWORK_ERROR");
        Act("A","update_settings",new Map{{"syncIntervalMinutes",5}});
        var bucket=Epoch.AddSeconds(((long)(DateTimeOffset.UtcNow-Epoch).TotalSeconds/300-2)*300);
        var from=bucket;var to=bucket.AddMinutes(5);var reset=(long)(to.AddDays(2)-Epoch).TotalSeconds;
        Logs("A","gpt-6-astra",20,bucket);Logs("B","gpt-6-sol",30,bucket);
        Sample("A",from.AddMinutes(2),12,reset);
        Sample("B",from,10,reset);Sample("B",from.AddMinutes(1),11,reset);Sample("B",to,15,reset);
        var history=Directory.GetFiles(Path.Combine(baseRoot,"A","account-usage-history"),"*.jsonl",SearchOption.AllDirectories).Single();
        var before=File.ReadAllBytes(history);
        Act("A","sync_now");Act("B","sync_now");Act("A","sync_now");Act("B","sync_now");
        Group("A","gpt-6-astra","gpt-6-sol",46,66,from,to);Group("B","gpt-6-sol","gpt-6-astra",66,46,from,to);
        var roster=(Map[])Act("A","list_members")["members"];
        Check(roster.Length==2 && roster.All(m=>DateTimeOffset.ParseExact((string)m["updatedAt"],"o",CultureInfo.InvariantCulture).Offset==TimeSpan.Zero),"Relay epoch milliseconds to ISO UTC");
        var cache=Cache("A");var peerSnap=(Map)((object[])cache["peers"])[0];
        Check(((object[])peerSnap["accountSamples"]).Length==2,"Five-minute sample spacing");
        Check(secrets.All(s=>!Json.Serialize(cache).Contains(s))&&!Json.Serialize(cache).Contains("PRIVATE"),"Secret-free peer cache");
        var merged=(Map)Interval("A",from,to)["account"];
        Check(object.Equals(merged["mergedFromSync"],true) && (bool)merged["fullWindow"] && (double)merged["usedPercent"]==5 &&
            File.ReadAllBytes(history).SequenceEqual(before),"Cross-device gap filled with byte-identical history");
        var nextGroup=(Map)Interval("A",to,to.AddSeconds(1))["group"];
        Check(((IEnumerable<Map>)nextGroup["members"]).Where(m=>!(bool)m["isLocal"]).All(m=>Convert.ToInt64(m["eventCount"])==0),"Adjacent interval excludes bucket ending at start");
        var raw=File.ReadAllText(Path.Combine(baseRoot,"relay-data.json"));
        Check(raw.Contains("e1.")&&!raw.Contains("gpt-6-")&&!raw.Contains("accountSamples")&&secrets.All(s=>!raw.Contains(s)),"Only opaque snapshots and hashed tokens on relay");
        var req=(HttpWebRequest)WebRequest.Create(url+"/v1/groups/"+owner["groupId"]+"/snapshots");
        req.Proxy=null;req.Timeout=5000;req.Headers["Authorization"]="Bearer "+ownerToken;req.Headers["If-None-Match"]=(string)cache["etag"];
        try { using(var response=(HttpWebResponse)req.GetResponse()) Check((int)response.StatusCode==304,"Live ETag response"); }
        catch(WebException e) { using(var response=e.Response as HttpWebResponse) Check(response!=null && (int)response.StatusCode==304,"Live ETag 304"); }
        var hash=(string)cache["lastUploadHash"];var uploaded=(string)cache["lastUploadAt"];
        var aRoot=Path.Combine(baseRoot,"A");
        var aPath=Path.Combine(aRoot,"sync-cache",account+".json");
        var written=File.GetLastWriteTimeUtc(aPath);
        System.Threading.Thread.Sleep(1050);Act("A","sync_now");
        Check(File.GetLastWriteTimeUtc(aPath)==written && !object.Equals(Act("A","status")["lastSyncAt"],cache["lastSyncAt"]),
            "304 advances in-memory freshness without rewriting the snapshot cache");
        var next=Cache("A");
        Check((string)next["lastUploadHash"]==hash && (string)next["lastUploadAt"]==uploaded && (string)next["etag"]==(string)cache["etag"] && ((object[])next["peers"]).Length==1,"Unchanged upload skipped, 304 preserves cache");
        Check(next.ContainsKey("presence"),"304 response updates piggybacked presence map");
        var groupWithPresence=(Map)Interval("A",from,to)["group"];
        var presenceMembers=((IEnumerable<Map>)groupWithPresence["members"]).ToArray();
        Check((string)presenceMembers[0]["presence"]=="online" || (string)presenceMembers[0]["presence"]=="active","Local device reports online/active presence");
        Check((string)presenceMembers[1]["presence"]=="online" || (string)presenceMembers[1]["presence"]=="active","Recently synced peer reports online/active presence");
        var busyCache=new Map(next);busyCache["lastError"]="LOCAL_USAGE_UNAVAILABLE";
        var busy=UsageSync.BuildGroupPayload(config,busyCache,(Map)Interval("A",from,to)["local"],from,to);
        Check(object.Equals(((IEnumerable<Map>)busy["members"]).ElementAt(1)["presence"],presenceMembers[1]["presence"]),
            "Local scan failure does not hide a fresh peer heartbeat");
        var expiredCache=new Map(next);
        expiredCache["presenceReceivedAt"]=DateTimeOffset.UtcNow.AddMinutes(-13).ToString("o");
        var expired=UsageSync.BuildGroupPayload(config,expiredCache,(Map)Interval("A",from,to)["local"],from,to);
        Check(((IEnumerable<Map>)expired["members"]).All(m=>(string)m["presence"]=="unknown") &&
            object.Equals(((IEnumerable<Map>)expired["members"]).First()["lastSeenAt"],presenceMembers[0]["lastSeenAt"]),
            "Expired cached presence is unknown without inventing a fresh local timestamp");
        var legacyCache=new Map(next);legacyCache.Remove("presence");
        var legacyGroup=UsageSync.BuildGroupPayload(config,legacyCache,new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}},from,to);
        Check(!((IEnumerable<Map>)legacyGroup["members"]).Skip(1).First().ContainsKey("presence"),"Legacy relay cache omits peer presence instead of fake offline");
        var offlineCache=new Map(next);
        offlineCache["presence"]=new Map{{(string)member["memberId"],new Map{{"lastSeenAt",DateTimeOffset.UtcNow.AddMinutes(-20).ToString("o")},{"activity","idle"}}}};
        var offlineGroup=UsageSync.BuildGroupPayload(config,offlineCache,new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}},from,to);
        Check((string)((IEnumerable<Map>)offlineGroup["members"]).Skip(1).First()["presence"]=="offline","Stale peer past 12-minute cutoff reports offline");
        var futureCache=new Map(next);
        futureCache["presence"]=new Map{{(string)member["memberId"],new Map{{"lastSeenAt",DateTimeOffset.UtcNow.AddHours(2).ToString("o")},{"activity","active"}}}};
        var futureGroup=UsageSync.BuildGroupPayload(config,futureCache,new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}},from,to);
        Check((string)((IEnumerable<Map>)futureGroup["members"]).Skip(1).First()["presence"]=="offline","Far-future tampered lastSeenAt cannot masquerade as online/active");
        var activeEdgeCache=new Map(next);
        activeEdgeCache["presence"]=new Map{{(string)member["memberId"],new Map{{"lastSeenAt",DateTimeOffset.UtcNow.AddSeconds(-400).ToString("o")},{"activity","active"}}}};
        var activeEdgeGroup=UsageSync.BuildGroupPayload(config,activeEdgeCache,new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}},from,to);
        Check((string)((IEnumerable<Map>)activeEdgeGroup["members"]).Skip(1).First()["presence"]=="active","5-minute cadence peer at 400s remains active within 420s cutoff");
        BackgroundChecks(config,cache,from,to);
        HistoricalSync(from);
        var aLogs=Path.Combine(aRoot,"logs");
        var tail=DateTimeOffset.UtcNow;
        Check(!UsageSync.FlushBeforeIdle(aRoot,aLogs,keyA,tail,()=>false,false),"Account change cancels idle flush");
        Check(UsageSync.FlushBeforeIdle(aRoot,aLogs,keyA,tail,()=>true,false),"Offline tail queued before idle");
        Check(!UsageSync.FlushBeforeIdle(aRoot,aLogs,keyA,tail,()=>true,true) &&
            !UsageSync.FlushBeforeIdle(aRoot,aLogs,keyA,tail,()=>true,false),"Online retry drains tail once");
        var corrections=new object[][] {new object[]{(long)(from-Epoch).TotalSeconds,50,reset},new object[]{(long)(to-Epoch).TotalSeconds,15,reset}};
        Check((string)RecentUsage.Read(Path.Combine(baseRoot,"A"),keyA,from,to,corrections)["status"]=="counter_decreased","Peer merge preserves counter corrections");
        Sample("clock",from.AddMinutes(-20),1,reset); Sample("clock",to.AddMinutes(1),25,reset);
        Sample("clock",from.AddMinutes(2),3,reset,true); Sample("clock",to,9,reset,true);
        var clock=RecentUsage.Read(Path.Combine(baseRoot,"clock"),keyA,from,to,corrections);
        Check((bool)clock["clockChanged"] && !(bool)clock["fullWindow"] && (double)clock["usedPercent"]==6,"External samples cannot cross a local clock rollback");
        var transition=(long)(from.AddMinutes(1)-Epoch).TotalSeconds;
        var resetPoints=new object[][] {new object[]{(long)(from-Epoch).TotalSeconds,99,transition},new object[]{(long)(to-Epoch).TotalSeconds,1,reset}};
        var crossing=RecentUsage.Read(Path.Combine(baseRoot,"empty"),keyA,from,to,resetPoints);
        Check((bool)crossing["crossReset"] && crossing["usedPercent"]==null,"No cross-reset subtraction in a peer-only interval");
        var resetCardPoints=new object[][] {
            new object[]{(long)(from.AddMinutes(-15)-Epoch).TotalSeconds,75,reset},
            new object[]{(long)(from.AddMinutes(-10)-Epoch).TotalSeconds,85,reset},
            new object[]{(long)(from.AddMinutes(-5)-Epoch).TotalSeconds,0,reset},
            new object[]{(long)(from-Epoch).TotalSeconds,4,reset}
        };
        var cardMerged=RecentUsage.Read(Path.Combine(baseRoot,"empty"),keyA,from.AddMinutes(-15),from,resetCardPoints);
        Check((double)cardMerged["usedPercent"]==14 && (bool)cardMerged["inCycleReset"] && ((List<Dictionary<string,object>>)cardMerged["segments"]).Count==2,"300s-spaced peer samples across an in-cycle reset card sum both segments");
        // P1-3: SharedSamples 5-minute downsampling must not bridge an erased same-deadline in-cycle reset into fake fullWindow=true.
        var p13Root=Path.Combine(baseRoot,"p13");
        Sample("p13",from,5,reset); Sample("p13",from.AddMinutes(1),9,reset); Sample("p13",from.AddMinutes(2),0,reset); Sample("p13",from.AddMinutes(5),6,reset);
        var p13Shared=RecentUsage.SharedSamples(p13Root,keyA,from.AddMinutes(5));
        var p13Peer=RecentUsage.Read(Path.Combine(baseRoot,"empty"),keyA,from,from.AddMinutes(5),p13Shared);
        Check(p13Peer["usedPercent"]==null && !(bool)p13Peer["fullWindow"],"SharedSamples never bridges an erased in-cycle reset into fake 1pp fullWindow");
        // P1-4: Real AttachInterval must reject stale/skewed peer pre-reset reading arriving 1s after local reset (no +95pp inflation),
        // while still rescuing a local status=reset interval when peer samples are clean and 300s-spaced.
        var baseCacheA=Cache("A");
        var templatePeer=(Map)((object[])baseCacheA["peers"])[0];
        Func<string,object[][],Map> attachP14=(tag,peerSamples)=>{
            var r=Path.Combine(baseRoot,tag);
            Directory.CreateDirectory(Path.Combine(r,"logs"));
            Directory.CreateDirectory(Path.Combine(r,"sync-cache"));
            File.Copy(Path.Combine(baseRoot,"A","sync-config.json"),Path.Combine(r,"sync-config.json"),true);
            Sample(tag,from.AddMinutes(1),85,reset); Sample(tag,from.AddMinutes(5),0,reset);
            var peerCopy=new Map(templatePeer);
            peerCopy["accountSamples"]=peerSamples;
            var c=new Map(baseCacheA);
            c["peers"]=new object[]{peerCopy};
            File.WriteAllText(Path.Combine(r,"sync-cache",account+".json"),Json.Serialize(c),new UTF8Encoding(false));
            return (Map)Interval(tag,from,from.AddMinutes(10))["account"];
        };
        var p14StaleAttached=attachP14("p14-stale",new object[][]{new object[]{(long)(from-Epoch).TotalSeconds,75,reset},new object[]{(long)(from.AddMinutes(5).AddSeconds(1)-Epoch).TotalSeconds,85,reset}});
        Check((string)p14StaleAttached["status"]=="reset" && p14StaleAttached["usedPercent"]==null && !p14StaleAttached.ContainsKey("mergedFromSync"),"AttachInterval rejects stale peer sample 1s after local reset instead of inflating +95pp");
        var p14ValidAttached=attachP14("p14-valid",new object[][]{new object[]{(long)(from-Epoch).TotalSeconds,75,reset},new object[]{(long)(from.AddMinutes(10)-Epoch).TotalSeconds,4,reset}});
        Check(p14ValidAttached.ContainsKey("mergedFromSync") && object.Equals(p14ValidAttached["mergedFromSync"],true) && (double)p14ValidAttached["usedPercent"]==14 && (bool)p14ValidAttached["inCycleReset"] && ((List<Dictionary<string,object>>)p14ValidAttached["segments"]).Count==2,"AttachInterval rescues local status=reset when peer samples are clean and 300s-spaced");
        Act("A","update_settings",new Map{{"shareSamples",false}});
        Check((bool)Act("A","status")["shareSamples"],"Official sample sharing stays enabled even if legacy caller sends false");
        Check(object.Equals(((Map)Interval("A",from,to)["account"])["mergedFromSync"],true),"Sample merging remains active unconditionally");
        Act("A","sync_now");Act("B","sync_now");
        var alwaysSamples=(Map)((object[])Cache("B")["peers"])[0];
        Check(alwaysSamples.ContainsKey("accountSamples") && ((object[])alwaysSamples["accountSamples"]).Length>0,"Always-on sharing keeps samples on wire");
        Act("A","revoke_member",new Map{{"memberId",member["memberId"]}});
        var br=Path.Combine(baseRoot,"B");
        var requestsBefore=requests;
        using(var idle=UsageSync.StartScheduler(br,Path.Combine(br,"logs"),keyA,()=>true,initialGraceMs:30,testIntervalMs:60,idle:true)) {
            Check(SpinWait.SpinUntil(()=>object.Equals(UsageSync.Handle(br,"",keyA,new Map{{"action","status"}},()=>true)["lastError"],"SYNC_AUTH_FAILED"),5000),
                "Sleeping member discovers revocation");
            var evicted=Cache("B");
            Check(!new[]{"peers","presence","etag","roster"}.Any(k=>evicted.ContainsKey(k)) &&
                ((Map[])Act("B","status")["members"]).Length==1 && new UsageSync.PeerView(br,keyA).Samples.Length==0,
                "Idle revocation drops persisted peers, presence, roster and shared samples");
            Check(!UsageSync.FlushBeforeIdle(br,Path.Combine(br,"logs"),keyA,DateTimeOffset.UtcNow,()=>true,true),
                "Revoked account cannot trigger an idle upload");
            Thread.Sleep(260);
            Check(requests==requestsBefore+1,"Revoked scheduler stops retrying");
        }
        var revoked=Act("B","sync_now",error:"SYNC_AUTH_FAILED");
        Check((string)revoked["lastError"]=="SYNC_AUTH_FAILED","Revocation reported to member");
        Act("A","sync_now");
        var remaining=(Map)Interval("A",from,to)["group"];
        Check(((IEnumerable<Map>)remaining["members"]).Count()==1 && Convert.ToInt64(((Map)remaining["combined"])["eventCount"])==2,"Revoked member removed from group totals");
        var revokedRow=((Map[])Act("A","list_members")["members"]).Single(m=>(string)m["memberId"]==(string)member["memberId"]);
        Check(DateTimeOffset.ParseExact((string)revokedRow["revokedAt"],"o",CultureInfo.InvariantCulture).Offset==TimeSpan.Zero,"Revocation timestamp");
        Check(!revokedRow.ContainsKey("presence"),"Revoked member omits presence status");
        for(int i=0;i<31;i++) Act("A","create_invite",new Map{{"label","limit"}});
        Act("A","create_invite",new Map{{"label","overflow"}},error:"SYNC_MEMBER_LIMIT");
        Check(CurrentNetworkDiagnosis.Count==1 && object.Equals(CurrentNetworkDiagnosis["fixture"],true),"Official network diagnosis untouched");
        Act("A","leave_group");
        Check(!(bool)Act("A","status")["configured"] && (bool)Act("A","status",key:keyOther)["configured"] && !File.Exists(Path.Combine(baseRoot,"A","sync-cache",account+".json")),"Leave isolates accounts and evicts cache");
        BucketChecks();
        PaidSync();
        Console.WriteLine("Usage sync regressions: "+checks+" checks passed, 0 failed.");
    }
}
'@
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$stage = Join-Path $tempRoot ('usage-sync-regression-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($stage) | Out-Null
$relay = $null
try {
    $testSource = Join-Path $stage 'harness.cs'
    $exe = Join-Path $stage 'harness.exe'
    [IO.File]::WriteAllText($testSource,$code,(New-Object Text.UTF8Encoding $false))
    [IO.File]::WriteAllText((Join-Path $stage 'network-settings.json'),'{"version":1,"mode":"system","source":"explicit"}')
    $vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio/Installer/vswhere.exe'
    $csc = & $vswhere -latest -products '*' -find 'MSBuild/Current/Bin/Roslyn/csc.exe' | Select-Object -First 1
    if (-not $csc) { throw 'Visual Studio Roslyn compiler unavailable' }
    & $csc /nologo /codepage:65001 /target:exe "/out:$exe" /reference:System.dll /reference:System.Core.dll /reference:System.Management.dll /reference:System.Web.Extensions.dll /reference:System.Security.dll /reference:System.Runtime.Serialization.dll /reference:System.Xml.dll $testSource
    if ($LASTEXITCODE -ne 0) { throw 'UsageSync harness compilation failed' }
    $secret = 'regression-' + [guid]::NewGuid().ToString('N')
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = (Get-Command node -CommandType Application | Select-Object -First 1).Source
    $start.WorkingDirectory = $project
    $start.Arguments = 'sync-relay/src/node-server.mjs --host 127.0.0.1 --port 0 --admin-secret ' + $secret + ' --data-file "' + (Join-Path $stage 'relay-data.json') + '"'
    $start.CreateNoWindow = $true
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $relay = [Diagnostics.Process]::Start($start)
    $ready = $relay.StandardOutput.ReadLineAsync()
    if (-not $ready.Wait(10000) -or $ready.Result -notmatch '^Relay listening on 127\.0\.0\.1 port (\d+)$') { throw 'Test relay did not start' }
    & $exe $stage "http://127.0.0.1:$($Matches[1])" $secret
    if ($LASTEXITCODE -ne 0) { throw 'UsageSync regressions failed' }
} finally {
    if ($relay) {
        if (-not $relay.HasExited) { $relay.Kill(); $relay.WaitForExit() }
        $relay.Dispose()
    }
    $resolved = (Resolve-Path -LiteralPath $stage).Path
    if ([IO.Path]::GetDirectoryName($resolved) -eq $tempRoot.TrimEnd('\') -and
        [IO.Path]::GetFileName($resolved) -match '^usage-sync-regression-[a-f0-9]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
