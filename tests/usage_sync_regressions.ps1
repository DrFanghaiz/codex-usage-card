# Windows PowerShell 5.1. Only synthetic logs, group credentials and quota samples.
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$code = (Get-HelperUsings) + "internal static class UsageSyncRegressions {" +
    (Get-HelperModuleBody UsageSync,SyncProviders,RelaySyncProvider,AccountCalibration,IntervalQuotes,RollingCalibration,TokenCalibration,LocalUsage,LocalUsageIndex,LocalUsageScanner,LedgerSqlite,MachineLedger,JsonHelpers) +
    (Get-HelperModuleSection PageSessions 'Sync requests','Console requests') +
    (Get-HelperModuleSection CdpClient 'Page URL') +
    (Get-HelperModuleSection RecentUsage 'Reference plans','Account history') +
    (Get-HelperModuleSection Network 'Network settings')
# Compile a second, non-network implementation only into the test harness. Guard
# the injection points so a module move cannot silently disable fault simulation.
foreach ($anchor in @('new RelayProvider()', 'presenceHeader = null;', 'if (snapshots && joinBlob != null)',
        'if (snapshots && scanReceipt != null)', 'if (!object.Equals(Field(result, "ok"), true))',
        'System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()')) {
    if ([regex]::Matches($code, [regex]::Escape($anchor)).Count -ne 1) { throw "Expected one sync fixture anchor: $anchor" }
}
$code = $code.Replace('new RelayProvider()', 'new RelayProvider(), new MemoryProvider()')
$code += [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'lib/MemorySyncProvider.cs'))
$code += [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'lib/SyncProviderChecks.cs'))
$code += [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'lib/IntervalQuoteChecks.cs'))
$code += [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'lib/ArchivedSampleChecks.cs'))
# Keep handoff proofs inside this run's temporary directory.
$code = $code.Replace('Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData)', 'baseRoot')
# Inject the network state and a counter at the real HTTP request boundary.
$code = $code.Replace('System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()', 'connected')
$code = $code.Replace('presenceHeader = null;', 'Interlocked.Increment(ref requests); if(failNextRead && method=="GET"){failNextRead=false;throw new SyncError("SYNC_NETWORK_ERROR");} if(legacyRelay && method=="PUT") body.Remove("expectedHash"); if (method == "PUT") { if(failNextUpload) { failNextUpload=false; throw new SyncError("SYNC_NETWORK_ERROR"); } Interlocked.Increment(ref uploads); } presenceHeader = null;')
$code = $code.Replace('if (snapshots && joinBlob != null)', 'if (!legacyRelay && snapshots && joinBlob != null)')
$code = $code.Replace('if (snapshots && scanReceipt != null)', 'if (!noReceipts && snapshots && scanReceipt != null)')
$code = $code.Replace('if (!object.Equals(Field(result, "ok"), true))', 'if (loseUploadReply && method=="PUT") { loseUploadReply=false; throw new SyncError("SYNC_NETWORK_ERROR"); } if (legacyRelay) result.Remove("conditionalWrites"); if (!object.Equals(Field(result, "ok"), true))')
$code = $code.Replace('presenceHeader = null;', 'if(failJoinRead && joinBlob!=null){failJoinRead=false;throw new SyncError("SYNC_NETWORK_ERROR");} presenceHeader = null;')
$code += @'
    static volatile bool connected = true;
    static int requests, uploads;
    static bool failNextUpload, loseUploadReply, failNextRead, failJoinRead, legacyRelay, noReceipts;
    static int hints;
    const string ProductVersion="3.4.1";
    static void NotifyUpdateHint(string version) {
        if (version == "99.0.0") Interlocked.Increment(ref hints);
    }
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
    private static partial class UsageSync
    {
        public static Map BackgroundForecast(DateTimeOffset at)
        {
            return RollingSelection(activeBook,activeReference,activeSuspect,at,
                activeStart.ToUnixTimeSeconds(),activeReset,CalendarDay(at.UtcTicks));
        }

        public static void EstimateChoices(string root,string plan)
        {
            const string model="gpt-6.3-astra";
            var now=DateTimeOffset.Now;
            var first=new DateTimeOffset(now.LocalDateTime.Date.AddDays(-3).AddHours(7));
            long reset=first.AddDays(7).ToUnixTimeSeconds();
            var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
            var source=new Map{{"selectedPlan",plan},{"apiModels",new Map{{model,1800d}}},
                {"models",new Map{{model,5000000}}},{"status","ok"},{"referenceKind","current"}};
            var cfg=new Map{{"groupId","estimate-group"},{"memberId","host"},{"role","admin"},{"enabled",true}};
            var logs=Directory.CreateDirectory(Path.Combine(root,"logs")).FullName;
            Directory.CreateDirectory(Path.Combine(root,"account-usage-history",account));
            if (plan!="plus") ReferencePlans.Write(root,keyA,plan);
            SaveConfig(root,account,cfg);
            Func<string,Map> mode=value=>Handle(root,logs,keyA,value==null ? new Map{{"action","status"}} :
                new Map{{"action","set_estimate_mode"},{"groupId","estimate-group"},{"memberId","host"},{"estimateMode",value}},()=>true);
            var initial=mode(null);
            Check(Str(initial,"estimateMode")=="rolling" && Field(initial,"estimateAccuracy")==null,
                "An existing owner defaults to rolling, without a fabricated accuracy");
            Func<DateTimeOffset,LocalUsage.Billing,Map> fit=(when,selection)=>{
                var b=new LocalUsage.Billing();
                var rows=new List<Charge>();
                int used=0;
                for(int i=0;i<3;i++){
                    var at=first.AddDays(i).AddHours(2);
                    if(at>when) break;
                    b.Observe(at,used,reset,0);
                    rows.Add(new Charge(at.AddMinutes(2).UtcTicks,model,25000000,0,0,0,0));
                    used+=10;
                    b.Observe(at.AddMinutes(5),used,reset,0);
                }
                b.Observe(when,used,reset,0);
                var official=b.Points.ToList();
                var samples=b.Points;
                b.Resolve(first,when);
                return ApplyCycle(root,keyA,source,cycle,selection==null ? when : first.AddDays(2),when,when,
                    samples,b,rows,new Map[0],true,new GapDays(),official,logs,new PeerView(root,keyA),selection);
            };
            var pin=fit(first.AddDays(2),null);
            var today=fit(now,null);
            var rate=Convert.ToDouble(((Map)pin["apiModels"])[model]);
            var summary=(Map)mode(null)["estimateAccuracy"];
            Check(rate>1800 && Count(summary["sampleCount"])==1 &&
                Math.Abs(Convert.ToDouble(summary["rollingMaePp"])-Math.Abs(20000/rate-10))<1e-8 &&
                Math.Abs(Convert.ToDouble(summary["modelDialMaePp"])-10d/9)<1e-8,
                "Both methods are scored on the same unseen complete day in quota percentage points");
            var path=Path.Combine(root,"account-calibration",account,plan,"rolling-v1.json");
            var before=File.ReadAllText(path);
            var revision=CalibrationRevision;
            var switched=mode("modeldial");
            Check(Object.Equals(switched["ok"],true) && Str(mode(null),"estimateMode")=="modeldial" && CalibrationRevision>revision,
                "Persist the owner choice and invalidate open previews");
            var preview=PreviewReference(root,keyA,source,now.UtcTicks,now.UtcTicks);
            var offer=LocalOffer(root,account,keyA,Config(root,account),now);
            var savedQuote=File.ReadAllText(OfferPath(root,account));
            foreach (var locked in new[]{Path.Combine(root,"sync-config.json"),OfferPath(root,account)})
            {
                using (File.Open(locked,FileMode.Open,FileAccess.Read,FileShare.Read))
                    Check(Object.Equals(mode("rolling")["ok"],false),"Locked mode change must report failure");
                Check(Str(mode(null),"estimateMode")=="modeldial" && File.ReadAllText(OfferPath(root,account))==savedQuote &&
                    LocalOffer(root,account,keyA,Config(root,account),now)!=null,
                    "A failed estimate change must preserve the accepted mode and its exact offer");
            }
            var received=TeamReference(offer,new Map{{"selectedPlan",plan}},now,reset);
            var range=new LocalUsage.Billing();
            fit(now,range);
            foreach(var price in new[]{preview,received,fit(now,null),range.PlanWindows.Last().Item3})
                Check(Str(price,"basis")=="cycle" && Convert.ToDouble(((Map)price["apiModels"])[model])==1800 &&
                    Count(((Map)price["models"])[model])==5000000 && ArrayField(price,"calibrated").Length==0 &&
                    ((Map)price["rollingEvidence"]).Count==0,"Website mode uses only the pinned website quote on all surfaces");
            Check(Math.Abs(Convert.ToDouble(((Map)range.PlanWindows.First().Item3["apiModels"])[model])-rate)<1e-8 &&
                Math.Abs(Convert.ToDouble(((Map)TeamReference(offer,new Map{{"selectedPlan",plan}},first.AddDays(2),reset)["apiModels"])[model])-rate)<1e-8,
                "Switching today never rewrites yesterday for the owner or peers");
            Check(File.ReadAllText(path)==before && Json.Serialize(mode(null)["estimateAccuracy"])==Json.Serialize(summary),
                "Changing the display never changes forecasts or held-out scores");
            var bookCopy=Json.Deserialize<RollingBook>(before);
            var held=bookCopy.Holdouts.Single();
            // A validation day can contain two disjoint readings. There was
            // no measured work during the break, even if Credits were used.
            var split=Json.Deserialize<RollingBook>(before);
            var left=split.Holdouts.Single();
            left.Points/=2; left.Cost/=2;
            var right=left.Copy();
            right.First+=2*TimeSpan.TicksPerHour; right.Last+=2*TimeSpan.TicksPerHour;
            split.Holdouts.Add(right);
            split.LastAccuracy.Samples.Single().Last=right.Last;
            File.WriteAllText(path,Json.Serialize(split),Utf8);
            foreach (var start in new[]{left.First+TimeSpan.TicksPerHour,left.First,right.First})
            {
                long paidFrom=(start-Epoch.UtcTicks)/TimeSpan.TicksPerSecond;
                bool between=start>left.Last && start<right.First;
                var charge=new LocalUsage.Billing();
                charge.ObservePaid(paidFrom,paidFrom+60);
                var live=new ClosedPeriod { Reset=reset,Billing=charge,Trial=new Trial {
                    Official=new List<LocalUsage.WeeklyLogSample>{new LocalUsage.WeeklyLogSample{UtcTicks=left.First},
                        new LocalUsage.WeeklyLogSample{UtcTicks=right.Last}} }};
                Check(CanRetainAccuracySnapshot(split.LastAccuracy,split.Forecasts,split.Holdouts,split.SuspendedHoldouts,
                    null,live,new GapDays(),live.Trial)==between,"Worker must check paid corrections within individual holdout intervals");
                var corrected=new Map { ["localGaps"]=new Map { ["paidRanges"]=new object[]{new object[]{paidFrom,paidFrom+60}} } };
                var actual=OwnerAccuracy(root,account,keyA,now,cfg,corrected);
                Check(between ? Str(actual,"status")=="current" : actual==null,
                    "Owner and worker must agree about a paid correction between disjoint intervals");
            }
            File.WriteAllText(path,before,Utf8);
            Check(EstimateAccuracy(bookCopy,held.Day)==null && EstimateAccuracy(bookCopy,held.Day+15)==null &&
                Count(EstimateAccuracy(bookCopy,held.Day+14)["sampleCount"])==1,"Only the previous 14 closed days can be scored");
            // A sync can update coverage before the next rolling worker pass.
            var blockedAt=(held.First-Epoch.UtcTicks)/TimeSpan.TicksPerSecond/300*300;
            var beforeRescanCache=new Map { ["heldSlots"]=new object[]{blockedAt} };
            var interim=OwnerAccuracy(root,account,keyA,now,cfg,beforeRescanCache);
            Check(Str(interim,"status")=="historical" && Str(interim,"asOf")==Str(summary,"asOf") &&
                Count(interim["sampleCount"])==1 && File.ReadAllText(path)==before,
                "A newly blocked validation period cannot keep reporting a current score before the next scan");
            beforeRescanCache["heldSlots"]=new object[]{blockedAt-86400L};
            Check(Str(OwnerAccuracy(root,account,keyA,now,cfg,beforeRescanCache),"status")=="current",
                "A gap outside the validation sample cannot hide its score");
            var late=new Map { ["gapInfo"]=new Map{["v"]=1,["openUntil"]=blockedAt} };
            beforeRescanCache["localGaps"]=late;
            Func<Map> readGap=()=>Status(root,"status",cfg,beforeRescanCache,logs,keyA);
            var interimStatus=readGap();
            var affected=ArrayField(interimStatus,"members").Cast<Map>().Single();
            Check(Str(interimStatus["estimateAccuracy"] as Map,"status")=="historical" &&
                DateTimeOffset.Parse(Str(affected,"gapBefore")).ToUnixTimeSeconds()==blockedAt+300 &&
                Count(affected["gapValidation"])==1 && Count(affected["gapTraining"])>0,
                "Open prefix reports exclusive end and affected intervals before recalibration");
            late["gapInfo"]=new Map { ["v"]=1, ["held"]=new object[]{blockedAt} };
            var cleared=readGap();
            Check(Str(cleared["estimateAccuracy"] as Map,"status")=="current" &&
                !ArrayField(cleared,"members").Cast<Map>().Single().ContainsKey("gapBefore"),
                "Retention alone cannot keep a withdrawn open gap or a stale score");
            beforeRescanCache["localGaps"]=LocalGapSnapshot(new Map { ["gapInfo"]=new Map { ["v"]=1,["ranges"]=new long[][]{
                new long[]{blockedAt-300,blockedAt}} } });
            Check(Str(readGap()["estimateAccuracy"] as Map,"status")=="historical",
                "A localized range on the validation sample still suspends the live score");
            var forecast=bookCopy.Forecasts.Single(f=>f.Day==held.Day && f.Model==held.Model);
            forecast.Days=0;
            Check(EstimateAccuracy(bookCopy,held.Day+1)==null,"A website-only cold start cannot score as a rolling estimate");
            forecast.Days=2;
            forecast.At=held.First;
            Check(EstimateAccuracy(bookCopy,held.Day+1)==null,"A prediction made after work began is not a validation sample");
            var tomorrow=now.AddDays(1);
            var next=TeamReference(offer,today,tomorrow,reset);
            Check(Str(next,"estimateMode")=="modeldial" && Convert.ToDouble(((Map)next["apiModels"])[model])==1800,
                "A member keeps the owner's fixed website quote across midnight until the next sync in the same cycle");
            var day=(Map)ArrayField(offer,"days").Last();
            day["status"]="unavailable";
            day["models"]=day["apiModels"]=null;
            var unavailable=TeamReference(offer,today,now,reset);
            Check(Str(unavailable,"estimateMode")=="modeldial" && !HasQuote(unavailable) &&
                ArrayField(unavailable,"calibrated").Length==0,"No local rolling substitution when the owner's website quote is unavailable");
            var saved=Config(root,account);
            if (plan!="plus")
            {
                ReferencePlans.Write(root,keyA,"pro100");
                Check(Field(mode(null),"estimateAccuracy")==null && LocalOffer(root,account,keyA,saved,now)==null,
                    "A tier change cannot expose a previous tier's scores or prices");
                ReferencePlans.Write(root,keyA,plan);
            }
            SaveConfig(root,account,new Map(saved){["enabled"]=false});
            Check(!mode(null).ContainsKey("estimateMode") && !Object.Equals(mode("rolling")["ok"],true) &&
                Str(PreviewReference(root,keyA,source,now.UtcTicks,now.UtcTicks),"basis")=="account",
                "Paused sync leaves local estimates independent and disallows group changes");
            SaveConfig(root,account,saved);
            Check(!Object.Equals(mode("bad")["ok"],true) && Str(mode(null),"estimateMode")=="modeldial","Reject unknown modes");
            var back=mode("rolling");
            Check(Object.Equals(back["ok"],true) && Str(back,"estimateMode")=="rolling" &&
                Json.Serialize(fit(now,null)["rollingEvidence"])==Json.Serialize(today["rollingEvidence"]),
                "Returning to rolling restores the actual daily prediction");
            cfg["role"]="member";
            SaveConfig(root,account,cfg);
            Check(!Object.Equals(mode("modeldial")["ok"],true) && Field(mode(null),"estimateAccuracy")==null,
                "A member cannot change the group method or read the owner's private scores");
        }
        public static Map TeamQuote(string key, DateTimeOffset when)
        {
            var rates=BuildTeamRates(key,"fixture",activeReference,when);
            return TeamReference((Map)Json.DeserializeObject(Json.Serialize(rates)),
                new Map{{"selectedPlan","pro200"}},when,activeReset);
        }
        public static void TokenChecks()
        {
            var at=new DateTimeOffset(2026,12,2,8,0,0,TimeSpan.Zero);
            long reset=at.AddDays(5).ToUnixTimeSeconds(), start=reset-604800;
            const string model="gpt-6.3-astra";
            var reference=new Map { {"apiModels",new Map { {model,8000} }} };
            Func<int,string,ClosedPeriod> replay=(n,mode)=>{
                var b=new LocalUsage.Billing();
                var rows=new List<Charge>();
                for(int i=0;i<=n;i++) {
                    var t=at.AddMinutes(i*10);
                    b.Observe(t,mode=="cap"?98+i*2:i*2,reset,0);
                    if(i==0) continue;
                    rows.Add(new Charge(t.AddMinutes(-4).UtcTicks,model,20000000,0,0,0,0));
                    if(mode=="mixed" || mode=="fast")
                        rows.Add(new Charge(t.AddMinutes(-2).UtcTicks,mode=="fast"?model:"gpt-6.2-sol",1,0,0,0,1));
                }
                var trial=new Trial{Official=b.Points.ToList(),Complete=mode!="bad",Through=at.AddMinutes(mode=="stale"?5:n*10).UtcTicks};
                b.Resolve(at,at.AddHours(8));
                return new ClosedPeriod {Trial=trial,Samples=trial.Official,Rows=rows,Billing=b,Reset=reset,
                    Partial=mode=="partial"?new HashSet<string>{"2026-12-02"}:new HashSet<string>()};
            };
            foreach(var mode in new[]{"mixed","fast","bad","stale","partial","cap"})
                Check(!TokenRuns(replay(1,mode),false,0).Any(),"Token study rejects "+mode);
            Func<int,TokenStudy,TokenStudy> run=(n,p)=>MeasureTokens(p,null,replay(n,""),start,at.AddMinutes(n*10),false,reference);
            var small=run(4,null);
            Check((double)small.Rates.Single()["PerPoint"]==0 && !small.Pins.Any(),"No rate under ten points");
            var candidate=run(5,null);
            Check((double)candidate.Rates.Single()["PerPoint"]==10000000 && !candidate.Pins.Any(),"Ten points allow candidate only");
            var ready=run(10,null);
            Check(ready.Pins.Single().PerPoint==10000000 && ready.Pairs==0,"Freeze before scoring");
            var later=run(12,Json.Deserialize<TokenStudy>(Json.Serialize(ready)));
            Check(later.Pairs==1 && later.TokenMAE==0 && later.Pins.Count==1,"Only score prospective samples");
            ready.Pins.Single().Reset+=100;
            Check(run(12,ready).Pairs==0,"No scoring across reset");
            var expired=MeasureTokens(later,null,replay(12,""),start,at.AddDays(16),false,reference);
            Check(!expired.Rates.Any() && !expired.Pins.Any(),"Expire shadow history");
        }
        public static void SplitChecks(string root)
        {
            var at=new DateTimeOffset(new DateTime(2026,12,2,8,0,0,DateTimeKind.Local));
            long reset=at.AddDays(5).ToUnixTimeSeconds();
            const string model="gpt-6.3-astra";
            Func<string,List<MeterDay>> replay=mode=>{
                var b=new LocalUsage.Billing();
                var rows=new List<Charge>();
                bool small=mode.StartsWith("tiny");
                for(int i=0;i<(small?3:2);i++) {
                    var t=at.AddMinutes(i*(small?180:20));
                    b.Observe(t,i*3,reset,0);
                    b.Observe(t.AddMinutes(10),i*3+(small?1:3),reset,0);
                    rows.Add(new Charge(t.AddMinutes(4).UtcTicks,mode=="tinyMixed" && i==2?"gpt-6-astra":model,1000000,0,0,0,0));
                    if(i==0 && (mode=="tinyIdle" || mode=="tinyWide")) {
                        b.Observe(t.AddMinutes(16),mode=="tinyIdle"?1:2,reset,0);
                        rows.Add(new Charge(t.AddMinutes(15).UtcTicks,model,125000,0,0,0,0,true));
                    }
                    if(i==0 && mode=="gap") rows.Add(new Charge(t.AddMinutes(12).UtcTicks,model,1000000,0,0,0,0,true,false));
                }
                var official=b.Points.ToList();
                var samples=b.Points;
                b.Resolve(at,at.AddHours(8));
                if(mode.StartsWith("drift")) {
                    samples.Add(new LocalUsage.WeeklyLogSample {UtcTicks=at.AddMinutes(5).UtcTicks,
                        Used=mode=="driftBackward"?9:1,Reset=reset+(mode=="driftLarge"?4:3)});
                    samples.Sort((a,z)=>a.UtcTicks.CompareTo(z.UtcTicks));
                }
                var trial=new Trial{Official=official,Through=at.AddHours(8).UtcTicks};
                return DailyWork(trial,samples,b,rows,new HashSet<string>(),reset,true,CalendarDay(at.UtcTicks),CutSlots(rows),new List<MeterDay>());
            };
            var parts=replay("gap");
            Check(parts.Count==2 && parts.Sum(d=>d.Points)==6 && parts[0].Last<parts[1].First,"Unknown peer bucket splits without bridging");
            Check(replay("drift").Single().Points==6,"Bracketed 3s secondary jitter");
            Check(replay("driftLarge").Sum(d=>d.Points)==3 && replay("driftBackward").Sum(d=>d.Points)==3,"Reset conflict or inconsistent progress still vetoes affected part");
            Check(replay("tiny").Sum(d=>d.EffectivePoints)==.75 && !replay("tinyMixed").Any(),"Only three same-model single steps can pool at reduced weight");
            var idleSteps=replay("tinyIdle");
            Check(idleSteps.Sum(d=>d.EffectivePoints)==.75 && idleSteps[0].Last==at.AddMinutes(10).UtcTicks,
                "A redundant reading inside a peer bucket preserves three clean single steps");
            Check(replay("tinyWide").Single().Points==2,"A bounded two-point interval must not shrink to one point");
            var dir=Directory.CreateDirectory(Path.Combine(root,"tiny-withdrawal")).FullName;
            var now=at.AddDays(1);
            var b2=new LocalUsage.Billing();
            var charges=new List<Charge>();
            for(int i=0;i<3;i++) {
                var t=at.AddHours(i*3);
                b2.Observe(t,i,reset,0);
                b2.Observe(t.AddMinutes(10),i+1,reset,0);
                charges.Add(new Charge(t.AddMinutes(4).UtcTicks,model,1000000,0,0,0,0));
            }
            b2.Observe(now,3,reset,0);
            var samples2=b2.Points;
            var trial2=new Trial{Official=samples2.ToList(),Complete=true,Through=now.UtcTicks};
            b2.Resolve(at,now);
            var gaps=new GapDays();
            Action refresh=()=>RollingReference(dir,new Map(),new HashSet<string>(),now,now,at,reset,
                trial2,samples2,b2,charges,gaps,null,false);
            refresh();
            Check(book.Days.Count==3 && book.CycleStart==at.ToUnixTimeSeconds() && book.CycleReset==reset,
                "Record complete single-step group and its current cycle");
            trial2.MembershipFrom=now.UtcTicks;
            gaps.Slots.Add(at.AddMinutes(4).UtcTicks/(5*TimeSpan.TicksPerMinute));
            refresh();
            Check(book.Days.Count==0 && book.SuspendedDays.Count==3,"One withdrawn step suspends the two frozen survivors");
            book=null;
            refresh();
            Check(book.Days.Count==0 && book.SuspendedDays.Count==3,"Reload cannot revive an incomplete group");
            gaps.Slots.Clear();
            refresh();
            Check(book.Days.Count==3 && book.SuspendedDays.Count==0 && book.Days.Sum(d=>d.EffectivePoints)==.75,
                "Repair restores all three original steps exactly once");
            // A corrected member snapshot narrows a formerly open prefix. A second
            // member can independently veto the same UTC date, in either order.
            var whole=new Map { {"partialDays",new object[] {at.UtcDateTime.ToString("yyyy-MM-dd")}} };
            var bounded=new Map(whole) { {"gapSlots",new object[] {at.AddMinutes(20).ToUnixTimeSeconds()}} };
            foreach (var peers in new[]{new[]{whole},new[]{whole,bounded},new[]{bounded,whole}}) {
                gaps=new GapDays();
                foreach (var p in peers) AddPeerGaps(p,gaps);
                refresh();
                Check(book.Days.Count==0 && book.SuspendedDays.Count==3,
                    "A narrow member cannot clear another member's whole-day gap");
            }
            gaps=new GapDays();
            AddPeerGaps(bounded,gaps);
            book=null;
            refresh();
            refresh();
            Check(book.Days.Count==3 && book.SuspendedDays.Count==0 && book.Days.Sum(d=>d.EffectivePoints)==.75,
                "Replacing a broad peer gap restores eligible frozen samples only once after reload");
            var fragments=book.Days.Select(d=>d.Copy()).ToList();
            fragments[2].Start+=3600;
            Check(IncompleteSteps(fragments).Count==3,"Separate cycles cannot complete a single-step group");
            fragments[2]=fragments[1].Copy();
            Check(IncompleteSteps(fragments).Count==3,"Duplicated steps cannot complete a group");
            trial2.Complete=false;
            long newReset=now.AddDays(7).ToUnixTimeSeconds();
            RollingReference(dir,new Map(),new HashSet<string>{model},now,now,now,newReset,
                trial2,samples2,b2,charges,gaps,null,false);
            var saved=Json.Deserialize<RollingBook>(File.ReadAllText(Path.Combine(dir,"rolling-v1.json")));
            Check(saved.CycleStart==now.ToUnixTimeSeconds() && saved.CycleReset==newReset &&
                saved.Suspect.Single()==model && saved.Days.Count==3,"Incomplete sync updates diagnosis without withdrawing history");
        }
    }
    static void RollingBoundaryChecks(string root) {
        const string model="gpt-6.3-astra";
        var at=new DateTimeOffset(new DateTime(2026,12,2,9,0,0,DateTimeKind.Local));
        var first=at.AddDays(-1);
        var reset=first.AddDays(7).ToUnixTimeSeconds();
        var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
        var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,1096d}}},{"status","ok"}};
        Func<string,Map> run=mode=>{
            var key=AccountFingerprint("bound-"+mode);
            // Save a real forecast before the work, then reload the completed day's evidence.
            foreach(bool observed in new[]{false,true}) {
                var b=new LocalUsage.Billing();
                var rows=new List<UsageSync.Charge>();
                var peers=new Map[0];
                var now=observed?at.AddDays(1):at.AddHours(-3);
                b.Observe(at.AddHours(-3).AddMinutes(-1),10,reset,0);
                b.Observe(at.AddHours(-3),10,reset,0);
                if(observed) {
                    b.Observe(at.AddMinutes(1),10,reset,0);
                    if(mode=="exact") {
                        b.Observe(at.AddMinutes(6),12,reset,0);
                        b.Observe(at.AddMinutes(14),18,reset,0);
                    }
                    b.Observe(at.AddMinutes(19),20,reset,0);
                    b.Observe(now,20,reset,0);
                    // Each $1 costs 125k input tokens. Only the middle charge is certain.
                    int edge=mode=="limit"?10:mode=="wide"?11:mode=="mixed"?6:5;
                    rows.Add(new UsageSync.Charge(at.AddMinutes(10).UtcTicks,model,(100-edge)*125000,0,0,0,0));
                    peers=new[]{new Map{{"v",3},{"updatedAt",now.ToUnixTimeSeconds()},{"relayUpdatedAt",now.ToString("o")},{"partialDays",new object[0]},
                        {"models",new object[]{model,"gpt-6.2-astra"}},{"phases",mode=="paid"?"01":mode=="unknown"?"20":"00"},
                        {"buckets",new object[]{
                            new object[]{at.ToUnixTimeSeconds(),mode=="mixed" || mode=="minor"?1:0,edge*125000,0,0,1,0,1,0},
                            new object[]{at.AddMinutes(15).ToUnixTimeSeconds(),0,edge*125000,0,0,1,0,1,0}}}}};
                }
                if (observed && (mode=="legacy" || mode=="short")) {
                    peers[0].Remove("phases");
                    if (mode=="short") b.Observe(at.AddMinutes(5),11,reset,-1);
                }
                var samples=b.Points;
                b.Resolve(first,now);
                UsageSync.ApplyCycle(root,key,source,cycle,first,now,now,samples,b,rows,peers,true,
                    new HashSet<string>(),samples.ToList());
            }
            var path=Path.Combine(root,"account-calibration",B64(Convert.FromBase64String(key)),"pro200","rolling-v1.json");
            return (Map)Json.DeserializeObject(File.ReadAllText(path));
        };
        var exact=run("exact");
        var day=(Map)((object[])exact["Days"]).Single();
        Check(Convert.ToDouble(day["Points"])==6 && Convert.ToDouble(day["Cost"])==95 &&
            ((object[])exact["Holdouts"]).Length==1,"Clean inner endpoints take priority and remain eligible for scoring");
        var narrow=run("narrow");
        Check(((object[])narrow["Days"]).Length==1,"Recover a day with no pair of clean endpoints");
        day=(Map)((object[])narrow["Days"]).Single();
        Check(Convert.ToDouble(day["LowerCost"])==95 && Convert.ToDouble(day["UpperCost"])==105 &&
            Convert.ToDouble(day["Cost"])==100 && Convert.ToDouble(day["Points"])==10 &&
            Convert.ToDouble(day["EffectiveCost"])==37.5 && Convert.ToDouble(day["EffectivePoints"])==3.75,
            "Two cut plan buckets contribute one midpoint with reduced training weight");
        Check(((object[])narrow["Holdouts"]).Length==0,"Bounded training costs never become validation targets");
        var limit=(object[])run("limit")["Days"];
        Check(limit.Length==1,"The ten percent uncertainty limit is inclusive");
        day=(Map)limit.Single();
        Check(Convert.ToDouble(day["EffectivePoints"])==2.5 && Convert.ToDouble(day["EffectiveCost"])==25,
            "Exactly ten percent relative half-width is eligible at quarter weight");
        Check(((object[])run("minor")["Days"]).Length==1,"Worst case 95% main model remains eligible");
        Check(((object[])run("legacy")["Days"]).Length==1,"Legacy buckets require uncapped weekly-only Pro coverage");
        foreach(string mode in new[]{"wide","unknown","paid","mixed","short"})
            Check(((object[])run(mode)["Days"]).Length==0,"Reject unsafe boundary work: "+mode);

        foreach (bool paid in new[]{false,true}) {
            var key=AccountFingerprint("5h-gap-"+paid);
            var b=new LocalUsage.Billing();
            var now=at.AddDays(1);
            b.Observe(first,10,reset,-1);
            b.Observe(first.AddMinutes(5),14,reset,-1);
            b.Observe(at,16,reset,-1);
            b.Observe(at.AddMinutes(5),20,reset,-1);
            b.Observe(at.AddMinutes(30),30,reset,-1);
            b.Observe(at.AddMinutes(35),35,reset,-1);
            b.Observe(now,35,reset,-1);
            if (paid) b.ObservePaid(at.AddMinutes(31).ToUnixTimeSeconds(),at.AddMinutes(34).ToUnixTimeSeconds());
            var rows=new List<UsageSync.Charge>();
            foreach (var t in new[]{first.AddMinutes(2),at.AddMinutes(2),at.AddMinutes(15),at.AddMinutes(32)})
                rows.Add(new UsageSync.Charge(t.UtcTicks,model,12500000,0,0,0,0));
            var samples=b.Points;
            b.Resolve(first,now);
            UsageSync.ApplyCycle(root,key,source,cycle,first,now,now,samples,b,rows,new Map[0],true,
                new HashSet<string>(),samples.ToList());
            var path=Path.Combine(root,"account-calibration",B64(Convert.FromBase64String(key)),"pro200","rolling-v1.json");
            var days=(object[])((Map)Json.DeserializeObject(File.ReadAllText(path)))["Days"];
            Check(days.Cast<Map>().Select(d=>d["Day"]).Distinct().Count()==2,"5h coverage resumes after an overnight gap");
            var second=days.Skip(1).Cast<Map>().ToList();
            Check(second.Count==(paid?1:2) && second.Sum(d=>Convert.ToDouble(d["Points"]))==(paid?4:9) &&
                second.Sum(d=>Convert.ToDouble(d["Cost"]))==(paid?100:200),
                "5h calibration excludes gap work and retains only continuous runs without a paid report");
        }
    }
    static void StabilityChecks(string root) {
        const string model="gpt-6.3-astra";
        var today=new DateTimeOffset(new DateTime(2026,12,18,10,0,0,DateTimeKind.Local));
        Func<string,int,int[],Map> fit=(id,offset,rates)=>{
            var first=today.AddDays(offset==0?-5:-12);
            var now=today.AddDays(offset);
            var reset=first.AddDays(7).ToUnixTimeSeconds();
            var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
            var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,2000d}}},{"status","ok"}};
            var b=new LocalUsage.Billing();
            var rows=new List<UsageSync.Charge>();
            for(int i=0;i<rates.Length;i++) {
                var at=now.AddDays(i-rates.Length);
                b.Observe(at,10*i,reset,0);
                b.Observe(at.AddMinutes(5),10*i+10,reset,0);
                rows.Add(new UsageSync.Charge(at.AddMinutes(2).UtcTicks,model,rates[i]*12500L,0,0,0,0));
            }
            b.Observe(now,10*rates.Length,reset,0);
            var samples=b.Points;
            var official=samples.ToList();
            b.Resolve(first,now);
            return UsageSync.ApplyCycle(root,AccountFingerprint("stable-"+id),source,cycle,now,now,now,
                samples,b,rows,new Map[0],true,new HashSet<string>(),official);
        };
        fit("older",-8,new[]{1700});
        foreach(string id in new[]{"pair","older"}) {
            var result=fit(id,0,new[]{1000,3000});
            Check(((Map)result["rollingEvidence"]).Count==0 && ((string[])result["suspect"]).Contains(model),
                "An unused day nine days ago cannot rescue an inconsistent pair: "+id);
        }
        var random=new Random(121918);
        for(int n=0;n<12;n++) {
            var rates=new[]{2000,2000,2000};
            int index=n==0?2:random.Next(3);
            rates[index]=n==0?100:n%2==0?random.Next(50,500):random.Next(4500,8000);
            var result=fit("outlier-"+n,0,rates);
            var estimate=(Map)((Map)result["rollingEvidence"])[model];
            Check((int)estimate["days"]==2 && Math.Abs((double)estimate["weekly"]-2000)<1e-8,
                "Outlier position and size do not change two identical retained days: "+String.Join(",",rates));
        }
    }
    static void RollingChecks(string root) {
        UsageSync.TokenChecks();
        UsageSync.SplitChecks(root);
        RollingBoundaryChecks(root);
        StabilityChecks(root);
        const string model="gpt-6.3-astra";
        var start=new DateTimeOffset(new DateTime(2026,12,1,9,0,0,DateTimeKind.Local));
        var home=Path.Combine(root,"rolling");
        bool recovered=false;
        int retryMinutes=0;
        int firstMissing=0;
        Func<string,int,int,Map> run=(mode,n,query)=>{
            var first=start.AddDays(7*(n/7));
            if(n==7 && (mode=="sleep" || mode=="awake" || mode=="firstNight")) first=start;
            if(mode=="earlyReset" && n>=4) first=start.AddDays(4);
            var reset=first.AddDays(7).ToUnixTimeSeconds();
            var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
            var now=start.AddDays(n).AddHours(-1);
            if(n==7 && (mode=="sleep" || mode=="firstNight")) now=start.AddDays(6).AddHours(14);
            if(recovered && n==3 && (mode=="catchup" || mode=="secondModel" || mode=="rejected")) now=start.AddDays(n).AddHours(3);
            if(mode=="rejected") now=now.AddMinutes(retryMinutes);
            var b=new LocalUsage.Billing();
            var rows=new List<UsageSync.Charge>();
            int step=mode=="low"?2:mode=="balanced"?14:10;
            int used=0;
            for(int i=0;i<n && first==start;i++) {
                var at=first.AddDays(i);
                if(mode=="earlyRead") b.Observe(at.AddHours(-2),used,reset,0);
                if(mode=="compare" && i==5) {
                    // A large charge before today's 08:00 pin must not enter its holdout.
                    b.Observe(at.AddHours(-2),used,reset,0);
                    rows.Add(new UsageSync.Charge(at.AddMinutes(-115).UtcTicks,model,500000000,0,0,0,0));
                    used+=10;
                    b.Observe(at.AddMinutes(-110),used,reset,0);
                }
                if(mode=="invalidAlternate") step=i==0?10:i==1?30:3;
                b.Observe(at,used,reset,0);
                b.Observe(at.AddMinutes(5),used+step,reset,0);
                int cost=mode=="vary" && i==0?160:(mode=="drift" || mode=="earlyRead") && i>=2 || mode=="late" && n>=4?400:20*step;
                if(mode=="stale" && i==2) cost=800;
                if(i==6 && (mode=="sleep" || mode=="awake" || mode=="firstNight")) cost=280;
                if(mode=="isolated" && i==2 || (mode=="disagree" || mode=="rejected") && i==1) cost=10;
                // All three are inliers. Omitting 210 leaves two close, valid rates.
                if(mode=="unstable") cost=i==0?100:i==1?115:210;
                if(mode=="invalidAlternate") cost=i==0?80:i==1?480:66;
                if(mode=="compare" && i<2)cost=120+40*i;
                if(mode=="boundedOnly" || (mode=="weighted" && i==1)) {
                    cost=95;
                    rows.Add(new UsageSync.Charge(at.UtcTicks,model,10*125000,0,0,0,0,true));
                }
                rows.Add(new UsageSync.Charge(at.AddMinutes(2).UtcTicks,model,cost*125000,0,0,0,0,writeKnown:mode!="missingWrites"));
                if(mode=="gap") b.SegmentStarts.Add(at.AddMinutes(3).UtcTicks);
                if(mode=="conflict") b.ObserveLimit(at,true);
                if(mode=="short") b.Observe(at.AddMinutes(1),used,reset,at.AddHours(1).ToUnixTimeSeconds());
                if(mode=="paid" || mode=="coverage-paid" && n>3 && i==0)
                    b.ObservePaid(at.ToUnixTimeSeconds(),at.AddMinutes(4).ToUnixTimeSeconds());
                if(mode=="mixed") rows.Add(new UsageSync.Charge(at.AddMinutes(3).UtcTicks,"gpt-6-astra",15000000,0,0,0,0));
                if(mode=="bucket") rows.Add(new UsageSync.Charge(at.UtcTicks,model,25000000,0,0,0,0,true));
                used+=step;
            }
            if(now<first) now=first.AddMinutes(3);
            bool capped=mode=="cap" || (mode=="compare" && n==6);
            b.Observe(now.AddMinutes(-1),capped?100:used,reset,0);
            b.Observe(now,capped?100:used,reset,0);
            var samples=b.Points;
            var official=samples.ToList();
            b.Resolve(first,now);
            var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,mode=="balanced"?2000d:1096d}}},{"status","ok"}};
            if(mode.StartsWith("coverage-")) source["referenceKind"]="current";
            if(mode=="cold" || mode=="archive") source["referenceKind"]=n==7?"legacy20x":"current";
            if(mode=="secondModel") source["apiModels"]=recovered?new Map{{model,2000d},{"gpt-6.2-sol",800d}}:null;
            var peers=mode=="stale" || mode=="rejected" || (mode=="catchup" && !recovered)?new[]{new Map{{"v",3},{"models",new object[]{model}},
                {"updatedAt",(mode=="rejected" && recovered?now:start.AddDays(mode=="catchup"?1:2).AddMinutes(4)).ToUnixTimeSeconds()},
                {"relayUpdatedAt",now.ToString("o")},
                {"partialDays",new object[0]},{"buckets",new object[0]}}}:new Map[0];
            if(mode.StartsWith("coverage-") && n>3 && !recovered)
                peers=new[]{new Map{{"v",3},{"models",new object[]{model}},{"buckets",new object[0]},
                    {"updatedAt",now.ToUnixTimeSeconds()},{"relayUpdatedAt",now.ToUniversalTime().ToString("o")},
                    {"partialDays",Enumerable.Range(firstMissing,4-firstMissing).Select(i=>start.AddDays(i).UtcDateTime.ToString("yyyy-MM-dd")).ToArray()}}};
            var meter=new LocalUsage.Billing();
            var result=UsageSync.ApplyCycle(home,AccountFingerprint("rolling-"+mode),source,cycle,
                start.AddDays(query).AddHours(-1)<first?first:start.AddDays(query).AddHours(-1),now,now,
                samples,b,rows,peers,mode!="missing",new HashSet<string>(),official,selection:meter);
            if(mode=="vary" && n==5 && query==3) {
                var daily=meter.PlanWindows.Select(w=>Convert.ToDouble(((Map)w.Item3["apiModels"])[model])).ToArray();
                Check(daily.Length==3 && Math.Abs(daily[0]-56000d/30)<1e-7 && daily[1]==2000 && daily[2]!=daily[1],
                    "Multi-day selection uses each pinned daily rate rather than repricing from its first day");
            }
            var evidence=(Map)result["rollingEvidence"];
            return evidence.ContainsKey(model)?(Map)evidence[model]:null;
        };
        // A single member can obscure the entire training window. No daily fit
        // or validation may be invented when retaining the last usable price.
        var gapPin=run("coverage-loss",3,3);
        var held=run("coverage-loss",4,4);
        Check(held!=null && (double)held["weekly"]==(double)gapPin["weekly"] && (string)held["asOf"]==(string)gapPin["asOf"] &&
            Object.Equals(held["carried"],true),"A peer gap at midnight must not replace a local fit with ModelDial");
        var gapKey=AccountFingerprint("rolling-coverage-loss");
        var gapAt=start.AddDays(4).AddHours(-1);
        var gapPreview=UsageSync.PreviewReference(home,gapKey,new Map{{"selectedPlan","pro200"}},
            gapAt.UtcTicks,gapAt.AddMinutes(1).UtcTicks);
        foreach (var quote in new[]{gapPreview,UsageSync.TeamQuote(gapKey,gapAt)})
            Check(Convert.ToDouble(((Map)quote["apiModels"])[model])==(double)gapPin["weekly"] &&
                Object.Equals(((Map)((Map)quote["rollingEvidence"])[model])["carried"],true),
                "Preview and team member must both receive the original estimate and its carry status");
        var gapId=B64(Convert.FromBase64String(gapKey));
        var gapFile=Path.Combine(home,"account-calibration",gapId,"pro200","rolling-v1.json");
        var paused=(Map)Json.DeserializeObject(File.ReadAllText(gapFile));
        Check(((object[])paused["Days"]).Length==0 && ((object[])paused["SuspendedDays"]).Length==3 &&
            ((object[])paused["Holdouts"]).Length==0 && ((object[])paused["Forecasts"]).Length==1,
            "Carrying a price must not create a forecast, a training day or a score");
        Check(run("coverage-cold",4,4)==null,"A new account has no price to carry");
        // v3.7.2 had already written a zero-day external quote by the time of the upgrade.
        var coldId=B64(Convert.FromBase64String(AccountFingerprint("rolling-coverage-cold")));
        var coldBook=(Map)Json.DeserializeObject(File.ReadAllText(gapFile.Replace(gapId,coldId)));
        paused["Forecasts"]=((object[])paused["Forecasts"]).Concat((object[])coldBook["Forecasts"]).ToArray();
        File.WriteAllText(gapFile,Json.Serialize(paused));
        Check(Json.Serialize(run("coverage-loss",4,4))==Json.Serialize(held),"Repair today's cold fallback after reload");
        firstMissing=1;
        Check(Json.Serialize(run("coverage-loss",4,4))==Json.Serialize(held),"Partial recovery cannot discard the last estimate");
        firstMissing=0;
        Check((string)run("coverage-loss",5,5)["asOf"]==(string)gapPin["asOf"],"One new day cannot supply a fresh fit");
        recovered=true;
        var repaired=run("coverage-loss",5,5);
        Check(repaired!=null && (string)repaired["asOf"]!=(string)gapPin["asOf"] && !repaired.ContainsKey("carried"),
            "Recompute on the day coverage returns");
        recovered=false;
        run("coverage-paid",3,3);
        Check(run("coverage-paid",4,4)==null,"An overlapping gap cannot hide a paid correction");
        run("coverage-reset",3,3);
        Check(run("coverage-reset",4,4)!=null && run("coverage-reset",7,7)==null,"No carry across a quota reset");
        foreach(string mode in new[]{"gap","cap","short","missing","conflict","paid","mixed","bucket","missingWrites"})
            Check(run(mode,3,3)==null,"Rolling calibration rejects "+mode);
        Check(run("vary",1,1)==null && run("low",3,3)==null,"A single day or six points is insufficient");
        var low=run("low",5,5);
        Check((int)low["days"]==5 && (double)low["points"]==10,"Thin activity expands the three-day window");
        var third=run("vary",3,3);
        Check(Math.Abs((double)third["weekly"]-56000d/30)<1e-7 &&
            (double)((Map)third["weights"])["modeldial"]==0,"Repeatedly biased external rates are excluded");
        Check((double)run("vary",4,4)["weekly"]==2000,"Rolling three days discard the oldest day");
        var fifth=run("vary",5,5);
        Check((int)fifth["days"]==5 && Math.Abs((double)fifth["weekly"]-.775/(.60/2000+.175/1800))<1e-7,
            "Separate historical days blend predicted points, without double counting recent days");
        var weights=(Map)run("balanced",6,6)["weights"];
        Check(Math.Abs((double)weights["recent"]-.6)<1e-7 && Math.Abs((double)weights["history"]-.35)<1e-7 &&
            Math.Abs((double)weights["modeldial"]-.05)<1e-7,"Mature weights use 60/35/5");
        Check((double)run("vary",5,3)["weekly"]==(double)third["weekly"],"Disk reload cannot reprice a prior date");
        var older=start.AddDays(3);
        var preview=UsageSync.PreviewReference(home,AccountFingerprint("rolling-vary"),new Map{{"selectedPlan","pro200"}},
            older.UtcTicks,older.AddMinutes(1).UtcTicks);
        Check((double)((Map)preview["apiModels"])[model]==(double)third["weekly"],"Turn previews select the same historical rate");
        run("late",3,3);
        Check((double)run("late",4,3)["weekly"]==2000 && (double)run("late",4,4)["weekly"]==4000,
            "Corrected usage changes the next daily fit only");
        run("rollover",3,3);
        Check((double)run("rollover",7,7)["weekly"]==2000,"Clean completed days carry into a reset without spanning it");
        run("cold",3,3);
        Check((double)run("cold",7,7)["weekly"]==2000 && (double)run("cold",8,7)["weekly"]==2000,
            "A temporary Pro quote still uses measured history and preserves the pin after recovery");
        run("drift",2,2);
        run("drift",3,3);
        Check(run("drift",4,4)==null,"Two same-direction misses suspend unreliable forecasts");

        Func<string,string> ledger=mode=>Path.Combine(home,"account-calibration",
            B64(Convert.FromBase64String(AccountFingerprint("rolling-"+mode))),"pro200","rolling-v1.json");
        Func<string,Map> read=mode=>(Map)Json.DeserializeObject(File.ReadAllText(ledger(mode)));
        Check(run("boundedOnly",2,2)==null,"Twenty observed points with weight 0.375 do not clear the eight-point threshold");
        var weighted=run("weighted",2,2);
        var savedFit=(Map)((object[])read("weighted")["Forecasts"]).Single();
        Check((double)weighted["points"]==13.75 && Math.Abs(Convert.ToDouble(savedFit["Recent"])-237.5*100/13.75)<1e-8,
            "The fitted denominator applies the same weight to the cost and the measured points");
        // Simulate a previous build that put an active Pro 200 cycle in the 20x ledger.
        run("archive",3,3);
        var oldDir=Path.GetDirectoryName(ledger("archive"));
        var oldPin=Directory.GetFiles(oldDir,"weekly-*.json").Single();
        var priorPin=(Map)Json.DeserializeObject(File.ReadAllText(oldPin));
        ((Map)priorPin["reference"])["referenceKind"]="legacy20x";
        File.WriteAllText(oldPin,Json.Serialize(priorPin));
        var oldLedger=Path.Combine(oldDir,"rolling-legacy-v1.json");
        var archived=File.ReadAllText(ledger("archive"));
        File.WriteAllText(oldLedger,archived);
        File.WriteAllText(ledger("archive"),"{}");
        run("drift",4,4);
        Check((double)run("archive",4,3)["weekly"]==2000 && File.ReadAllText(oldLedger)==archived &&
            ((object[])read("archive")["Forecasts"]).Length==1,
            "Recovering a previous build's Pro quote preserves old predictions without backfilling the new ledger");
        Check((double)run("firstNight",7,6)["weekly"]==2000,
            "A first pin at 23:00 excludes the expensive day still in progress");
        run("sleep",6,6);
        run("sleep",7,6);
        Check(((Map)read("sleep")["Comparison"]).Count==0,"No same-day score even before a rollover");
        run("awake",6,6);
        run("awake",7,7);
        var awake=run("awake",8,8);
        var slept=run("sleep",8,8);
        Check(((object[])read("sleep")["Days"]).Length==7 && (double)slept["weekly"]>2000 &&
            (double)slept["weekly"]==(double)awake["weekly"],
            "Sleeping across midnight and reset preserves the last day after reload");
        Check((int)((Map)((Map)read("sleep")["Comparison"])[model])["pairedDays"]==1 &&
            ((Map)read("firstNight")["Comparison"]).Count==0,
            "Only the pin preceding the final day's usage is scored");
        Check(run("catchup",3,3)==null,"A single covered day cannot start calibration");
        run("secondModel",3,3);
        Check(run("rejected",3,3)==null,"Two inconsistent days initially suspend the estimate");
        var rejected=Json.Serialize(read("rejected")["Forecasts"]);
        retryMinutes=5;
        Check(run("rejected",3,3)==null && Json.Serialize(read("rejected")["Forecasts"])==rejected,
            "Refreshing the same rejected fit cannot rewrite its timestamp");
        retryMinutes=0;
        recovered=true;
        var restoredFit=run("rejected",3,3);
        Check(restoredFit!=null && (double)restoredFit["weekly"]==2000 && (int)restoredFit["days"]==2 &&
            Convert.ToInt64(((Map)((object[])read("rejected")["Forecasts"]).Single())["At"])==start.AddDays(3).AddHours(3).UtcTicks,
            "A third covered day can resolve a rejected pair and pin a stable fit at noon");
        run("rejected",4,4);
        Check(((object[])read("rejected")["Holdouts"]).Length==0,
            "A fit restored at noon cannot score earlier work");
        var caught=run("catchup",3,3);
        Check((double)caught["weekly"]==(double)run("complete",3,3)["weekly"] &&
            Convert.ToInt64(((Map)((object[])read("catchup")["Forecasts"]).Single())["At"])==start.AddDays(3).AddHours(3).UtcTicks,
            "Delayed uploads enable the first fit immediately and preserve its actual creation time");
        run("catchup",4,4);
        Check(((Map)read("catchup")["Comparison"]).Count==0,"A noon catch-up cannot score morning work");
        run("secondModel",3,3);
        run("secondModel",4,4);
        Check((int)((Map)((Map)read("secondModel")["Comparison"])[model])["pairedDays"]==1,
            "A second model added at noon cannot erase an earlier model's morning holdout");
        run("earlyReset",2,2);
        run("earlyReset",3,3);
        var resumed=run("earlyReset",4,4);
        Check((double)resumed["weekly"]==2000 && ((object[])read("earlyReset")["Days"]).Length==3 &&
            ((object[])read("earlyReset")["Holdouts"]).Length==1,"Early reset retains closed samples and scores across a deadline change");
        run("earlyRead",2,2);
        run("earlyRead",3,3);
        Check(run("earlyRead",4,4)==null && (int)((Map)((Map)read("earlyRead")["Comparison"])[model])["pairedDays"]==2,
            "Opening readings before forecast time cannot hide two later misses from production reliability");
        var timely=run("stale",3,3);
        Check((double)timely["weekly"]==2000 && (int)timely["days"]==2,
            "A stale peer excludes only the uncovered interval and preserves two complete days");
        run("mid",3,3);
        var noon=start.AddDays(3).AddHours(3);
        var deadline=start.AddDays(7).ToUnixTimeSeconds();
        var restarted=new LocalUsage.Billing();
        restarted.Observe(noon,0,deadline,0);
        restarted.Observe(noon.AddMinutes(5),1,deadline,0);
        var observations=restarted.Points;
        restarted.Resolve(noon,noon.AddMinutes(5));
        var resetResult=UsageSync.ApplyCycle(home,AccountFingerprint("rolling-mid"),
            new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,1096d}}},{"status","ok"}},
            new Map{{"startAt",noon.ToString("o")},{"resetAt",deadline},{"kind","in_cycle"}},
            noon,noon.AddMinutes(5),noon.AddMinutes(5),observations,restarted,new List<UsageSync.Charge>(),
            new Map[0],true,new HashSet<string>(),observations.ToList());
        Check(((Map)resetResult["rollingEvidence"]).Count==0 && ((object[])read("mid")["Days"]).Length==3 &&
            ((object[])read("mid")["Forecasts"]).Length==2,"Same deadline reset keeps old days but creates an independent pin");
        Check(run("disagree",2,2)==null,"Two extreme days cannot establish a baseline alone");
        var filtered=run("isolated",4,4);
        Check((double)filtered["weekly"]==2000 && (int)filtered["days"]==2 &&
            ((object[])read("isolated")["Days"]).Length==4,
            "An extreme day stays in the ledger without distorting the stable rate");
        Check(run("unstable",3,3)==null &&
            Convert.ToDouble(((Map)((object[])read("unstable")["Forecasts"]).Single())["Weekly"])==0,
            "Suspend a fit that depends on which single day is omitted");
        var valid=run("invalidAlternate",3,3);
        Check(valid!=null && (int)valid["days"]==3,
            "A two-day alternate of 800 and 2200 is itself invalid and cannot suspend a valid three-day fit");
        var sparse=(Map)((object[])read("low")["Forecasts"]).Last();
        Check(((Map)sparse["FixedWeekly"]).Keys.OrderBy(k=>k).SequenceEqual(new[]{"4","5"}),
            "A fixed control cannot silently expand into a longer window");
        run("compare",5,5);
        var book=read("compare");
        var pin=(Map)((object[])book["Forecasts"]).Single();
        var rates=(Map)pin["FixedWeekly"];
        Check(Convert.ToDouble(rates["3"])==2000 && Convert.ToDouble(rates["4"])==1900 &&
            Convert.ToDouble(rates["5"])==1760 && ((Map)book["Comparison"]).Count==0,
            "Three separate daily forecasts use only completed natural days");
        run("same",2,2);
        run("same",3,3);
        var same=(Map)((Map)read("same")["Comparison"])[model];
        Check((int)same["pairedDays"]==1 && (int)same["differentDays"]==0 &&
            !((Map)((Map)same["windows"])["3"]).ContainsKey("weight"),"Identical controls do not elect a winner");
        var shown=run("compare",6,6);
        book=read("compare");
        Check((double)shown["weekly"]==Convert.ToDouble(pin["Weekly"]) && ((object[])book["Forecasts"]).Length==1,
            "A capped day scores earlier forecasts without changing the displayed baseline");
        var score=(Map)((Map)book["Comparison"])[model];
        var windows=(Map)score["windows"];
        Func<string,string,double> metric=(width,field)=>Convert.ToDouble(((Map)windows[width])[field]);
        Check((int)score["pairedDays"]==1 && (int)score["differentDays"]==1 && Convert.ToDouble(score["points"])==10 &&
            metric("3","maePp")==0 && Math.Abs(metric("4","maePp")-10d/19)<1e-8 &&
            Math.Abs(metric("5","biasPp")-15d/11)<1e-8,"Shared holdout excludes pre-forecast work even after reload");
        Check(metric("3","weight")>metric("4","weight") && metric("4","weight")>metric("5","weight") &&
            Math.Abs(windows.Keys.Sum(k=>metric(k,"weight"))-1)<1e-8,"Lower error earns more of the comparison weight only");
        File.SetLastWriteTimeUtc(ledger("compare"),start.UtcDateTime);
        run("same",3,3);
        run("compare",6,6);
        Check(File.GetLastWriteTimeUtc(ledger("compare"))==start.UtcDateTime,
            "Repeated comparison after disk reload does not rescore or rewrite unchanged data");
        run("compare",19,19);
        Check(((Map)read("compare")["Comparison"]).Count==1,"Reset retains the fourteenth day of paired evidence");
        run("compare",20,20);
        Check(((Map)read("compare")["Comparison"]).Count==0,"The fifteenth day leaves the score");
        run("late",5,5);
        Check((int)((Map)((Map)read("late")["Comparison"])[model])["pairedDays"]==2,
            "A repeated scan and corrected history cannot duplicate a day");
        var corrected=(Map)((Map)read("late")["Comparison"])[model];
        Check(Convert.ToDouble(((Map)((Map)corrected["windows"])["3"])["maePp"])==5,
            "Corrected costs score against the original rate, not a retrospective fit");
        run("upgrade",3,3);
        var old=read("upgrade");
        foreach(var field in new[]{"Holdouts","ComparedOn","Comparison"}) old.Remove(field);
        ((Map)((object[])old["Forecasts"]).Single()).Remove("FixedWeekly");
        File.WriteAllText(ledger("upgrade"),Json.Serialize(old));
        run("same",3,3);
        run("upgrade",4,4);
        var upgraded=read("upgrade");
        Check(((Map)upgraded["Comparison"]).Count==0 && ((object[])upgraded["Forecasts"]).Length==2 &&
            ((Map)((object[])upgraded["Forecasts"])[0])["FixedWeekly"]==null,
            "An older installation cannot backfill a control forecast for past usage");
        run("upgrade",5,5);
        Check((int)((Map)((Map)read("upgrade")["Comparison"])[model])["pairedDays"]==1,
            "First prospectively pinned controls start scoring after upgrade");
        Console.WriteLine("PASS fixed weekly windows, paired holdouts, weights, cap, disk reload and 14-day expiry");
    }
    static void HistoryChecks(string root) {
        const string model="gpt-6.3-astra";
        var now=new DateTimeOffset(new DateTime(2026,12,18,12,0,0,DateTimeKind.Local));
        string home=Path.Combine(root,"archive"), logs=Path.Combine(home,"logs");
        var sessions=Directory.CreateDirectory(Path.Combine(logs,"sessions")).FullName;
        var lines=new List<string>{
            Json.Serialize(new {type="session_meta",payload=new {id="archive",creator_account_id="fixture-account-a",account_scoped=true,model_provider="openai",service_tier="default"}}),
            Json.Serialize(new {type="turn_context",payload=new {model=model}})};
        int total=0;
        // With the same deadline, 10 -> 20 -> 14 -> 19 invalidates both days.
        // The subsequent 0 -> 5 is a genuine reset and remains eligible.
        // Columns are age in days, days to subtract for the deadline, opening and closing usage.
        foreach(var day in new[]{
            new[]{29,24,10,15},new[]{28,24,15,20},
            new[]{23,17,10,20},new[]{22,17,14,19},new[]{21,17,0,5},
            new[]{16,13,10,15},new[]{15,13,15,20},new[]{14,13,20,25},
            new[]{12,6,70,0},new[]{11,6,95,100},new[]{10,6,10,15},new[]{9,6,15,20}
        }) {
            int age=day[0];
            var at=now.AddDays(-age);
            long deadline=now.AddDays(-day[1]).ToUnixTimeSeconds();
            if (age==10) {
                Sample("archive",at.AddMinutes(-12),10,deadline);
                Sample("archive",at.AddMinutes(-8),10,deadline);
            }
            Sample("archive",at,day[2],deadline);
            Func<int,object> tokens=n=>new {input_tokens=2500000*n,cached_input_tokens=0,cache_write_input_tokens=0,
                output_tokens=0,reasoning_output_tokens=0,total_tokens=2500000*n};
            lines.Add(Json.Serialize(new {type="event_msg",timestamp=at.AddMinutes(4).ToString("o"),payload=new {
                type="token_count",info=new {total_token_usage=tokens(++total),last_token_usage=tokens(1)},rate_limits=new {plan_type="pro"}}}));
            if (age==9) RecentUsage.Break("archive");
            Sample("archive",at.AddMinutes(5),day[3],deadline);
        }
        var folder=Directory.GetDirectories(Path.Combine(home,"account-usage-history")).Single();
        File.AppendAllText(Path.Combine(folder,now.AddDays(-15).UtcDateTime.ToString("yyyy-MM-dd")+".jsonl"),"bad-line\n");
        Sample("archive",now.AddMinutes(-5),90,now.AddDays(5).ToUnixTimeSeconds());
        Sample("archive",now,91,now.AddDays(5).ToUnixTimeSeconds());
        File.WriteAllLines(Path.Combine(sessions,"events.jsonl"),lines,new UTF8Encoding(false));
        LocalUsage.Prewarm(logs);
        var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,400d}}},{"status","ok"}};
        var path=Path.Combine(home,"account-calibration",account,"pro200","rolling-v1.json");
        Func<Map> ledger=()=>(Map)Json.DeserializeObject(File.ReadAllText(path));
        var anchor=now.AddDays(-10);
        int anchorDay=(int)(anchor.LocalDateTime.Date.Ticks/TimeSpan.TicksPerDay);
        var view=new UsageSync.PeerView(home,keyA);
        Func<DateTimeOffset,Map> read=at=>UsageSync.IntervalReference(home,logs,keyA,source,view,at,at,at);
        read(anchor.AddMinutes(-6));
        read(anchor.AddMinutes(6));
        Check(((object[])ledger()["Holdouts"]).Length==1,"Score work only after a real forecast");
        var realTime=((object[])ledger()["Days"]).Cast<Map>().Single(d=>Convert.ToInt32(d["Day"])==anchorDay);
        Check(!(bool)realTime["Recovered"] && Convert.ToDouble(realTime["Points"])==5,
            "Capture the original five points while the cycle is active");

        // First load a late Credits report and then a correction from the same peer.
        // Separate cache roots keep each peer snapshot immutable.
        Func<bool,UsageSync.PeerView> snapshot=paid=>{
            var dir=Directory.CreateDirectory(Path.Combine(home,paid?"paid":"corrected")).FullName;
            var cfg=new Map{{"enabled",true},{"groupId","archive"},{"memberId","self"}};
            var peer=new Map{{"v",3},{"memberId","peer"},{"updatedAt",now.AddMinutes(paid?-1:0).ToUnixTimeSeconds()},
                {"relayUpdatedAt",now.ToString("o")},
                {"partialDays",new object[0]},{"models",new object[]{model}},{"buckets",new object[0]}};
            if(paid) peer["paidRanges"]=new[]{new[]{anchor.ToUnixTimeSeconds(),anchor.AddMinutes(5).ToUnixTimeSeconds()}};
            File.WriteAllText(Path.Combine(dir,"sync-config.json"),Json.Serialize(new {version=1,accounts=new Map{{account,cfg}}}));
            var cache=Directory.CreateDirectory(Path.Combine(dir,"sync-cache")).FullName;
            File.WriteAllText(Path.Combine(cache,account+".json"),Json.Serialize(new {groupId="archive",memberId="self",
                etag=paid?"a":"b",lastSyncAt=now.ToString("o"),peers=new[]{peer}}));
            return new UsageSync.PeerView(dir,keyA);
        };
        view=snapshot(true);
        // Only vary the device watermark. Its paid evidence already exists,
        // but coverage has not yet reached the new cycle.
        Func<string> training=()=>{
            var state=ledger();
            state.Remove("CycleStart"); state.Remove("CycleReset"); state.Remove("Suspect");
            return Json.Serialize(state);
        };
        var beforeLag=training();
        var lagged=view.Members.Single();
        var stamp=lagged["updatedAt"];
        lagged["updatedAt"]=now.AddDays(-3).ToUnixTimeSeconds();
        var deferred=read(now);
        Check(((Map)deferred["rollingEvidence"]).Count==0 && training()==beforeLag,
            "No new daily pin or partial ledger replacement before the lagging peer reaches the cycle");
        lagged["relayUpdatedAt"]=now.AddDays(-2).AddMinutes(-15).ToString("o");
        lagged["updatedAt"]=now.AddDays(-2).AddMinutes(15).ToUnixTimeSeconds();
        var skewed=read(now);
        Check(((Map)skewed["rollingEvidence"]).Count==0 && training()==beforeLag,
            "A fast device clock cannot qualify a snapshot received before the weekly boundary");
        lagged.Remove("relayUpdatedAt");
        Check(UsageSync.Coverage(lagged)==0,"No peer coverage without a relay timestamp or verified scan");
        lagged["relayUpdatedAt"]=now.ToString("o");
        lagged["updatedAt"]=stamp;
        var result=read(now);
        var original=File.ReadAllText(path);
        var book=(Map)Json.DeserializeObject(original);
        var days=((object[])book["Days"]).Cast<Map>().ToList();
        Check(!days.Any(d=>Convert.ToInt32(d["Day"])==anchorDay),
            "Late Credits evidence withdraws an originally live sample after rollover");
        Check(days.Select(d=>(int)(now.LocalDateTime.Date.Ticks/TimeSpan.TicksPerDay)-Convert.ToInt32(d["Day"]))
            .SequenceEqual(new[]{28,21,16,14}),"Reject both days of an unexplained rollback, preserving a true reset and isolating damaged files, gaps and caps");
        var forecast=(Map)((object[])book["Forecasts"]).Last();
        Check(Convert.ToDouble(forecast["History"])==400 && Convert.ToDouble(forecast["Points"])==20 &&
            Convert.ToInt64(forecast["At"])==now.UtcTicks && ((object[])book["Forecasts"]).Length==2 && ((object[])book["Holdouts"]).Length==0 &&
            (string)result["basis"]=="account","Recovered work trains today's forecast only, without retroactive scores");
        read(now);
        Check(File.ReadAllText(path)==original,"Repeated background pass does not duplicate history or revise a pin");
        view=snapshot(false);
        read(now.AddMinutes(1));
        var corrected=ledger();
        Check(((object[])corrected["Days"]).Cast<Map>().Count(d=>Convert.ToInt32(d["Day"])==anchorDay)==1 &&
            ((object[])corrected["Holdouts"]).Length==1 &&
            Json.Serialize(corrected["Forecasts"])==Json.Serialize(book["Forecasts"]),
            "Same-day peer correction restores the old sample exactly once without repricing saved forecasts");

        var gaps=new List<long>();
        var shared=RecentUsage.SharedSamples(home,keyA,now,priorIncomplete:gaps.Add);
        Check(gaps.Single()==new DateTimeOffset(now.AddDays(-15).UtcDateTime.Date).ToUnixTimeSeconds() &&
            shared.Length>0 && shared.All(r=>Convert.ToInt64(r[0])>=now.AddDays(-14).ToUnixTimeSeconds()),
            "Mark only the damaged day without enlarging or blocking the shared weekly sample stream");
        var dayGap=now.AddDays(-16).UtcDateTime.Date;
        var currentPeer=view.Members.Single();
        currentPeer["priorGaps"]=new object[]{new DateTimeOffset(dayGap).ToUnixTimeSeconds()};
        view.CacheData["etag"]="damaged-day";
        read(now.AddSeconds(75));
        Check(((object[])ledger()["Days"]).Length==4 && !((object[])ledger()["Days"]).Cast<Map>().Any(d=>Convert.ToInt32(d["Day"])==anchorDay-6),
            "A peer with a missing official day vetoes only the affected UTC date");
        currentPeer.Remove("priorGaps");
        view.CacheData["etag"]="repaired-day";
        read(now.AddSeconds(90));
        Check(((object[])ledger()["Days"]).Length==5,"Repairing the peer's missing day restores calibration coverage");
        var damaged=Path.Combine(folder,now.AddDays(-15).UtcDateTime.ToString("yyyy-MM-dd")+".jsonl");
        var originalBytes=File.ReadAllBytes(damaged);
        File.WriteAllLines(damaged,File.ReadAllLines(damaged).Where(l=>l!="bad-line"),new UTF8Encoding(false));
        read(now.AddMinutes(2));
        Check(((object[])ledger()["Days"]).Length==6 && ((object[])ledger()["Days"]).Cast<Map>().Count(d=>Convert.ToInt32(d["Day"])==anchorDay-5)==1 &&
            Json.Serialize(ledger()["Forecasts"])==Json.Serialize(corrected["Forecasts"]),
            "Repairing only a dated official file restores its day immediately without rewriting a forecast");
        File.WriteAllBytes(damaged,originalBytes);
        read(now.AddMinutes(3));
        Check(((object[])ledger()["Days"]).Length==5,"A subsequently damaged day is removed without waiting for a peer or midnight");
        var locked=Path.Combine(folder,now.AddDays(-16).UtcDateTime.ToString("yyyy-MM-dd")+".jsonl");
        var tomorrow=now.AddDays(1);
        using(File.Open(locked,FileMode.Open,FileAccess.Read,FileShare.None)) read(tomorrow);
        var pending=ledger();
        Check(((object[])pending["Days"]).Cast<Map>().Any(d=>Convert.ToInt32(d["Day"])==anchorDay-6) &&
            Json.Serialize(pending["Forecasts"])==Json.Serialize(corrected["Forecasts"]),
            "A transient read failure retains the last verified sample and creates no partial forecast");
        read(tomorrow.AddMinutes(1));
        var retried=ledger();
        var next=(Map)((object[])retried["Forecasts"]).Last();
        Check(((object[])retried["Days"]).Length==4 && Convert.ToDouble(next["Points"])==20 &&
            Convert.ToInt64(next["At"])==tomorrow.AddMinutes(1).UtcTicks,
            "Immediately retry unlocked history, expiring only the day outside the 28-day window");

        var log=Path.Combine(sessions,"events.jsonl");
        File.WriteAllLines(log,lines.Take(2),new UTF8Encoding(false));
        LocalUsage.Prewarm(logs);
        read(tomorrow.AddMinutes(2));
        Check(((object[])ledger()["Days"]).Length==0 && ((object[])ledger()["Holdouts"]).Length==0,
            "Local-only removal of old logs invalidates closed observations and scores the same day");
        File.WriteAllLines(log,lines,new UTF8Encoding(false));
        LocalUsage.Prewarm(logs);
        read(tomorrow.AddMinutes(3));
        var restored=ledger();
        Check(((object[])restored["Days"]).Length==4 && ((object[])restored["Holdouts"]).Length==1 &&
            Json.Serialize(restored["Forecasts"])==Json.Serialize(retried["Forecasts"]),
            "Local-only backfill immediately restores training and scoring without repricing forecasts");
        Directory.CreateDirectory(Path.Combine(home,"account-calibration",account,"plus"));
        view=snapshot(true);
        read(tomorrow.AddMinutes(4));
        var limited=ledger();
        Check(((object[])limited["Days"]).Length==3 && ((object[])limited["Holdouts"]).Length==0 &&
            !((object[])limited["Days"]).Cast<Map>().Any(d=>Convert.ToInt32(d["Day"])==anchorDay),
            "Multi-tier attribution never overrides a late paid veto or keeps a false holdout");
        view=snapshot(false);
        read(tomorrow.AddMinutes(5));
        Check(((object[])ledger()["Days"]).Length==4 && ((object[])ledger()["Holdouts"]).Length==1 &&
            Json.Serialize(ledger()["Forecasts"])==Json.Serialize(restored["Forecasts"]),
            "A multi-tier correction restores only the known plan interval and preserves past predictions");
        var other=new Map(source); other["selectedPlan"]="plus";
        UsageSync.IntervalReference(home,logs,keyA,other,view,tomorrow,tomorrow,tomorrow.AddMinutes(6));
        var sibling=(Map)Json.DeserializeObject(File.ReadAllText(Path.Combine(home,"account-calibration",account,"plus","rolling-v1.json")));
        Check(((object[])sibling["Days"]).Length==0,"A second tier must not import unassigned closed days");
    }
    static void PlanSwitchChecks(string root) {
        PlanSwitchChecks(root,"tiers",true);
        PlanSwitchChecks(root,"tiers-delayed",false);
        PlanSwitchChecks(root,"tiers-migrated",false,true);
        PlanSwitchChecks(root,"tiers-split",false,true);
    }
    static void PlanSwitchChecks(string root,string device,bool refreshed,bool migrated=false) {
        const string model="gpt-6.3-astra";
        var home=Path.Combine(root,device);
        var logs=Path.Combine(home,"logs");
        var sessions=Directory.CreateDirectory(Path.Combine(logs,"sessions")).FullName;
        var t=new DateTimeOffset(new DateTime(2026,12,10,12,0,0,DateTimeKind.Local));
        var reset=t.AddDays(5).ToUnixTimeSeconds();
        var lines=new List<string>{
            Json.Serialize(new {type="session_meta",payload=new {id="tiers",creator_account_id="fixture-account-a",account_scoped=true,model_provider="openai",service_tier="default"}}),
            Json.Serialize(new {type="turn_context",payload=new {model=model}})};
        Func<int,object> usage=n=>new {input_tokens=n*2500000,cached_input_tokens=0,cache_write_input_tokens=0,
            output_tokens=0,reasoning_output_tokens=0,total_tokens=n*2500000};
        for(int i=0;i<3;i++){
            var at=t.AddMinutes(i*10);
            Sample(device,at,10+i*10,reset);
            Sample(device,at.AddMinutes(5),15+i*10,reset);
            lines.Add(Json.Serialize(new {type="event_msg",timestamp=at.AddMinutes(2).ToString("o"),payload=new {
                type="token_count",info=new {total_token_usage=usage(i+1),last_token_usage=usage(1)},rate_limits=new {plan_type="pro"}}}));
        }
        File.WriteAllLines(Path.Combine(sessions,"events.jsonl"),lines,new UTF8Encoding(false));
        LocalUsage.Prewarm(logs);
        Func<string,int,double> points=(tier,minute)=>{
            var at=t.AddMinutes(minute);
            var source=new Map{{"selectedPlan",tier},{"apiModels",new Map{{model,400d}}},{"status","ok"}};
            UsageSync.IntervalReference(home,logs,keyA,source,new UsageSync.PeerView(home,keyA),at,at,at);
            var file=Path.Combine(home,"account-calibration",account,tier,"rolling-v1.json");
            return ((object[])((Map)Json.DeserializeObject(File.ReadAllText(file)))["Days"]).Cast<Map>().Sum(d=>Convert.ToDouble(d["Points"]));
        };
        if (!migrated)
        {
            Check(points("pro200",6)==5 && points("pro100",7)==0,"Changing tiers cannot copy the first five points");
            Check(points("pro100",16)==5,"A switched tier owns only readings after the switch");
            if (refreshed)
            {
                // Simulate an older install with two tier folders and no switch timeline.
                var prior=Path.Combine(root,"tiers-migrated","account-calibration",account);
                Directory.CreateDirectory(Path.Combine(prior,"pro100"));
                Directory.CreateDirectory(Path.Combine(prior,"pro200"));
                File.Copy(Path.Combine(home,"account-calibration",account,"pro200","rolling-v1.json"),
                    Path.Combine(prior,"pro200","rolling-v1.json"));
            }
        }
        if (device=="tiers-split")
            Check(points("pro200",29)==10 && points("pro100",30)==5,
                "Migrating a split day cannot turn a tier's first and last readings into one continuous span");
        else
            Check(points("pro200",17)==5 && (!refreshed || points("pro200",26)==10),"Switching back retains both owned spans without bridging the foreign one");
        if (refreshed)
            foreach (string tier in new[]{"pro100","pro200"})
            {
                var prior=Directory.CreateDirectory(Path.Combine(root,"tiers-split","account-calibration",account,tier));
                File.Copy(Path.Combine(home,"account-calibration",account,tier,"rolling-v1.json"),Path.Combine(prior.FullName,"rolling-v1.json"));
            }
        Sample(device,t.AddDays(6),0,t.AddDays(12).ToUnixTimeSeconds());
        Sample(device,t.AddDays(6).AddMinutes(5),1,t.AddDays(12).ToUnixTimeSeconds());
        Check(points("pro200",6*1440+6)==10 && points("pro100",6*1440+7)==(device=="tiers-migrated"?0:5),"Plan ownership survives closed-cycle recovery");
        // A migrated interval can use revised measurements only inside its own
        // boundaries. The middle five points belong to another plan.
        var history=Directory.GetDirectories(Path.Combine(home,"account-usage-history")).Single();
        int revisionTime=6*1440+30;
        foreach(int revised in new[]{12,11,15}) {
            var copy=device+"-revised-"+revised;
            for(int i=0;i<3;i++) {
                Sample(copy,t.AddMinutes(i*10),10+i*10,reset);
                Sample(copy,t.AddMinutes(i*10+5),i==0 ? revised : 15+i*10,reset);
            }
            var file=Directory.GetFiles(Path.Combine(root,copy,"account-usage-history"),"????-??-??.jsonl",SearchOption.AllDirectories).Single();
            File.Copy(file,Path.Combine(history,Path.GetFileName(file)),true);
            Check(points("pro200",++revisionTime)==5+(revised>=12 ? revised-10 : 0),
                "Revalidate prior plan boundaries after an official revision "+device+"/"+revised);
        }
        if (migrated) {
            var extra=Path.Combine(sessions,"foreign.jsonl");
            File.WriteAllLines(extra,new[]{lines[0].Replace("tiers","foreign"),lines[1],lines[2]},new UTF8Encoding(false));
            LocalUsage.Prewarm(logs);
            Check(points("pro200",++revisionTime)==5,"A migrated interval cannot absorb extra charges of unknown plan ownership");
            File.Delete(extra);
            LocalUsage.Prewarm(logs);
            Check(points("pro200",++revisionTime)==10,"Withdrawal of the extra charges restores only the prior plan's work");
        }
    }
    static void SuspectChecks(string root) {
        const string model="gpt-6.3-astra";
        var first=new DateTimeOffset(new DateTime(2026,12,3,10,0,0,DateTimeKind.Local));
        var now=first.AddDays(2);
        long reset=first.AddDays(7).ToUnixTimeSeconds();
        var bill=new LocalUsage.Billing();
        var rows=new List<UsageSync.Charge>();
        bill.Observe(first,10,reset,-1);
        bill.Observe(first.AddMinutes(5),18,reset,-1);
        bill.Observe(first.AddDays(1),18,reset,-1);
        bill.Observe(first.AddDays(1).AddMinutes(5),22,reset,-1);
        bill.Observe(first.AddDays(1).AddMinutes(10),26,reset,-1);
        bill.Observe(now,26,reset,-1);
        var points=bill.Points;
        var official=points.ToList();
        bill.Observe(first.AddDays(1).AddMinutes(-5),18,reset,-1);
        bill.Resolve(first,now);
        foreach(var t in new[]{first.AddMinutes(2),first.AddDays(1).AddMinutes(2),first.AddDays(1).AddMinutes(7)})
            rows.Add(new UsageSync.Charge(t.UtcTicks,model,20000000,0,0,0,0));
        var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,2000d}}},{"status","ok"}};
        var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
        // A late upload may pause the daily external quote even without
        // enough points for a local fit. Corrections must also lift the veto.
        var lateKey=AccountFingerprint("late-quote");
        var lateFile=Path.Combine(root,"account-calibration",B64(Convert.FromBase64String(lateKey)),"pro200","rolling-v1.json");
        Func<int,DateTimeOffset,bool,bool,bool> pausedQuote=(stage,at,complete,historical)=>{
            var b=new LocalUsage.Billing();
            var charges=new List<UsageSync.Charge>();
            for(int n=0;n<2;n++){
                var day=first.AddDays(n);
                b.Observe(day,2*n,reset,-1);
                b.Observe(day.AddMinutes(5),2*n+2,reset,-1);
                if(n==0 || stage!=0) charges.Add(new UsageSync.Charge(day.AddMinutes(2).UtcTicks,model,
                    stage==2 ? 5000000 : 10000000,0,0,0,0));
            }
            b.Observe(at,4,reset,-1);
            var local=b.Points;
            var recorded=local.ToList();
            b.Resolve(first,at);
            var selected=historical ? now : at;
            var current=UsageSync.ApplyCycle(root,lateKey,source,cycle,selected,selected,at,local,b,charges,new Map[0],complete,new HashSet<string>(),recorded);
            return ((string[])current["suspect"]).Contains(model);
        };
        Check(!pausedQuote(0,now,true,false),"One prior day retains the external quote");
        Func<string> latePins=()=>Json.Serialize(((Map)Json.DeserializeObject(File.ReadAllText(lateFile)))["Forecasts"]);
        var originalPins=latePins();
        Check(pausedQuote(1,now.AddMinutes(1),true,false) && latePins()==originalPins,"A second biased day pauses the quote without rewriting history");
        Check(!pausedQuote(2,now.AddMinutes(2),true,false) && latePins()==originalPins,"A corrected upload restores the quote and original pin");
        foreach(bool pause in new[]{true,false}) {
            lateKey=AccountFingerprint("carry-"+pause);
            lateFile=Path.Combine(root,"account-calibration",B64(Convert.FromBase64String(lateKey)),"pro200","rolling-v1.json");
            int initial=pause?2:1, revised=pause?1:2;
            Check(pausedQuote(initial,now,true,false)!=pause,"Set the original price decision");
            var before=latePins();
            Check(pausedQuote(revised,now.AddMinutes(1),true,false)==pause,"A same-day correction changes the decision");
            // Switch accounts to force a cold read of the saved ledger.
            var keyBefore=lateKey;
            lateKey=AccountFingerprint("unrelated-quote");
            pausedQuote(0,now.AddMinutes(2),true,false);
            lateKey=keyBefore;
            var tomorrow=now.AddDays(1);
            Check(pausedQuote(revised,tomorrow,false,false)==pause && latePins()==before,
                "An incomplete scan after midnight preserves the last verified pause or recovery across reload");
            Check(pausedQuote(revised,tomorrow,false,true)!=pause,"Historical selection retains the original price decision");
            Check(pausedQuote(initial,tomorrow.AddMinutes(1),true,false)!=pause,"Fresh evidence supersedes the carried decision");
        }
        var retryKey=AccountFingerprint("initial-warning");
        foreach(bool corrected in new[]{false,true}) {
            var b=new LocalUsage.Billing();
            b.Observe(now.AddMinutes(-10),1,reset,-1);
            b.Observe(now.AddMinutes(-5),5,reset,-1);
            b.Observe(now,9,reset,-1);
            var local=b.Points;
            var recorded=local.ToList();
            b.Resolve(first,now);
            var charges=new List<UsageSync.Charge>{
                new UsageSync.Charge(now.AddMinutes(-8).UtcTicks,model,corrected?10000000:20000000,0,0,0,0),
                new UsageSync.Charge(now.AddMinutes(-3).UtcTicks,model,corrected?10000000:40000000,0,0,0,0)};
            var current=UsageSync.ApplyCycle(root,retryKey,source,cycle,now,now,now,local,b,charges,new Map[0],true,new HashSet<string>(),recorded);
            Check(((string[])current["suspect"]).Contains(model)!=corrected,"Same-day correction clears the original warning");
        }
        var retryFile=Path.Combine(root,"account-calibration",B64(Convert.FromBase64String(retryKey)),"pro200","rolling-v1.json");
        var retryBook=(Map)Json.DeserializeObject(File.ReadAllText(retryFile));
        Check((bool)((Map)retryBook["QuoteOverrides"])[model] && Convert.ToDouble(((Map)((object[])retryBook["Forecasts"]).Single())["Weekly"])==0,
            "Doctor sees the restored external quote without modifying the original empty forecast");
        var result=UsageSync.ApplyCycle(root,AccountFingerprint("suspect-fit"),source,cycle,now,now,now,points,bill,rows,new Map[0],true,new HashSet<string>(),official);
        var fit=(Map)((Map)result["rollingEvidence"])[model];
        Check(((string[])result["suspect"]).Contains(model) && (double)((Map)fit["weights"])["modeldial"]==0 &&
            (double)fit["weekly"]==3000,"Two bad windows on one day exclude the catalog quote from the daily fit");

        var tokenOnly=new Map{{"selectedPlan","pro200"},{"apiModels",new Map()},{"models",new Map{{model,1e9}}},{"status","ok"}};
        var oneDay=new LocalUsage.Billing();
        oneDay.Observe(first,10,reset,-1);
        oneDay.Observe(first.AddMinutes(5),18,reset,-1);
        oneDay.Observe(now,18,reset,-1);
        var localPoints=oneDay.Points;
        var readings=localPoints.ToList();
        oneDay.Resolve(first,now);
        var cold=UsageSync.ApplyCycle(root,AccountFingerprint("token-only"),tokenOnly,cycle,now,now,now,localPoints,oneDay,
            rows.Take(1).ToList(),new Map[0],true,new HashSet<string>(),readings);
        Check(!((string[])cold["suspect"]).Contains(model) && (double)((Map)cold["models"])[model]==1e9 &&
            ((Map)cold["rollingEvidence"]).Count==0,"One measured day cannot veto a token-only reference before a fit exists");
        // A model can have a saved account estimate without an API quote.
        // Late Credits evidence removes both days without repricing the old pin.
        Func<DateTimeOffset,DateTimeOffset,bool,bool,Map> review=(at,query,paid,capped)=>{
            var meter=new LocalUsage.Billing();
            for(int n=0;n<2;n++){
                var day=first.AddDays(n);
                meter.Observe(day,10+4*n,reset,-1);
                meter.Observe(day.AddMinutes(5),14+4*n,reset,-1);
                if(paid) meter.ObservePaid(day.ToUnixTimeSeconds(),day.AddMinutes(5).ToUnixTimeSeconds());
            }
            meter.Observe(at,capped?100:18,reset,-1);
            var local=meter.Points;
            var samples=local.ToList();
            meter.Resolve(first,at);
            return UsageSync.ApplyCycle(root,AccountFingerprint("token-withdrawal"),tokenOnly,cycle,query,at,at,local,meter,
                rows.Take(2).ToList(),new Map[0],true,new HashSet<string>(),samples);
        };
        var pin=(Map)review(now,now,false,false)["rollingEvidence"];
        var next=now.AddDays(1);
        Check(pin.ContainsKey(model) && ((Map)pin[model])["points"].Equals(8d),"Two days produce a token-only account estimate");
        Check(Json.Serialize(review(now.AddMinutes(1),now,true,false)["rollingEvidence"])==Json.Serialize(pin),
            "Late withdrawal preserves today's pin");
        var capped=(Map)review(next,next,true,true)["rollingEvidence"];
        Check(Object.Equals(((Map)capped[model])["carried"],true) && ((Map)capped[model]).Remove("carried") &&
            Json.Serialize(capped)==Json.Serialize(pin),
            "A cap freezes the last estimate until the next eligible evaluation");
        var cleared=review(next.AddMinutes(1),next,true,false);
        Check((string)cleared["basis"]=="cycle" && ((Map)cleared["rollingEvidence"]).Count==0 &&
            !((Map)cleared["apiModels"]).ContainsKey(model) && (double)((Map)cleared["models"])[model]==1e9,
            "After all samples are withdrawn the next eligible day uses only the original token quote");
        Check(Json.Serialize(review(next.AddMinutes(2),now,true,false)["rollingEvidence"])==Json.Serialize(pin),
            "Withdrawal keeps the original forecast available for historical queries");
        Check(((Map)review(next.AddMinutes(3),next,false,false)["rollingEvidence"]).ContainsKey(model),
            "A corrected report can recover the fit on the same day");
    }
    static void CalibrationChecks(string root) {
        const string model="gpt-6.3-astra";
        var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,1096d}}},{"models",new Map{{model,1e9}}},{"status","ok"}};
        var start=DateTimeOffset.Parse("2026-12-16T00:00:00Z");
        var stop=start.AddMinutes(60);
        var reset=start.AddDays(6).ToUnixTimeSeconds();
        var cycle=new Map{{"startAt",start.AddDays(-1).ToString("o")},{"resetAt",reset},{"kind","weekly"}};
        var feedKey=AccountFingerprint("recover-feed");
        var feed=new Map{{"selectedPlan","plus"},{"status","unavailable"},{"referenceErrorCode","REFERENCE_NETWORK"}};
        Func<DateTimeOffset,Map> refresh=until=>{
            var bill=new LocalUsage.Billing();
            bill.Observe(start,0,reset,0);
            bill.Observe(stop,1,reset,0);
            var points=bill.Points;
            bill.Resolve(start,stop);
            return UsageSync.ApplyCycle(root,feedKey,feed,cycle,until.AddMinutes(-1),until,stop,points,bill,
                new List<UsageSync.Charge>(),new Map[0],true,new HashSet<string>(),points.ToList());
        };
        Check((string)refresh(stop)["status"]=="unavailable","Offline start records no invented quote");
        feed["apiModels"]=new Map{{model,1200d}};
        feed["status"]="ok";feed.Remove("referenceErrorCode");
        Check(Convert.ToDouble(((Map)refresh(stop)["apiModels"])[model])==1200,
            "A valid retry fills the empty cycle quote");
        Check(((Map)refresh(stop.AddDays(-1))["apiModels"]).Count==0 &&
            ((Map)UsageSync.PreviewReference(root,feedKey,feed,start.AddDays(-1).UtcTicks,stop.AddDays(-1).UtcTicks)["apiModels"]).Count==0,
            "A recovered quote cannot backfill previous days in the panel or preview");
        feed["apiModels"]=new Map{{model,2400d}};
        feed["status"]="stale";feed["referenceErrorCode"]="REFERENCE_NETWORK";feed["lastAttemptAt"]="second";
        var retry=refresh(stop);
        Check(Convert.ToDouble(((Map)retry["apiModels"])[model])==1200 && (string)retry["status"]=="stale" &&
            (string)retry["lastAttemptAt"]=="second" && (string)retry["referenceErrorCode"]=="REFERENCE_NETWORK",
            "Keep the first valid cycle quote but refresh check status");
        feed["status"]="ok";feed.Remove("referenceErrorCode");feed["lastSuccessAt"]="third";
        retry=refresh(stop);
        Check((string)retry["status"]=="ok" && retry["referenceErrorCode"]==null && (string)retry["lastSuccessAt"]=="third",
            "Successful retries clear stale feed diagnostics");
        feedKey=AccountFingerprint("temporary-20x");
        feed=new Map{{"selectedPlan","pro200"},{"status","snapshot"},{"referenceKind","legacy20x"},
            {"apiModels",new Map{{"gpt-6-astra",1300d}}}};
        Check((string)refresh(stop.AddDays(-1))["referenceKind"]=="legacy20x","Temporary Pro price can still be displayed");
        feed=new Map(source){{"referenceKind","current"}};
        var promoted=refresh(stop);
        Check((string)promoted["referenceKind"]=="current" && ((Map)promoted["apiModels"]).ContainsKey(model),
            "A cold Pro 200 snapshot cannot lock out the current catalog");
        var earlier=refresh(stop.AddDays(-1));
        Check((string)earlier["referenceKind"]=="legacy20x" && !((Map)earlier["apiModels"]).ContainsKey(model) &&
            (string)UsageSync.PreviewReference(root,feedKey,feed,start.AddDays(-1).UtcTicks,stop.AddDays(-1).UtcTicks)["referenceKind"]=="legacy20x",
            "Pre-recovery panel and turn views keep the original Pro quote");
        feed["apiModels"]=new Map{{model,2400d}};
        Check(Convert.ToDouble(((Map)refresh(stop)["apiModels"])[model])==1096,
            "Once recovered, the first current quote stays pinned");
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
            {"relayUpdatedAt",stop.ToString("o")},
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
        var bucket=(object[])((object[])peer["buckets"])[0];
        bucket[5]=0;
        Check((string)estimate("peer-write-missing",false,new[]{peer},8)["basis"]=="cycle" &&
            Double.IsNaN(new UsageSync.Charge(start.UtcTicks,model,1000000,0,0,0,0,writeKnown:false).Cost),
            "Missing cache write counts veto the whole calibration window on peers and locally");
        bucket[5]=1;
        var conflict=estimate("paired",false,new Map[0],8);
        Check((string)conflict["basis"]=="cycle" && ((string[])conflict["suspect"]).Contains(model) &&
            (string)estimate("paired",false,new[]{peer},8)["basis"]=="cycle",
            "A contradicted calibration stays suspended instead of oscillating across views");
        peer["buckets"]=new object[]{new object[]{start.AddMinutes(20).ToUnixTimeSeconds(),0,10000000,0,0,1,0,1,0}};
        Check((string)estimate("straddling",false,new[]{peer},8)["basis"]=="cycle","A peer bucket on the boundary cannot be counted twice");
        peer["models"]=new object[]{"gpt-6.2-sol"};
        peer["buckets"]=new object[]{new object[]{start.AddMinutes(5).ToUnixTimeSeconds(),0,1000,0,0,1,100,1,0}};
        Check((string)estimate("F",false,new[]{peer},8)["basis"]=="cycle","Mixed models never cross-calibrate");
        Func<string,int,int,int,Map> trial=(mode,n,query,lastCost)=>{
            var b=new LocalUsage.Billing();
            var samples=b.Points;
            var costs=new List<UsageSync.Charge>();
            for(int i=0;i<=n;i++){
                var at=start.AddMinutes(i*5);
                b.Observe(at,10+i,reset,0);
                if(i>0)costs.Add(new UsageSync.Charge(at.AddSeconds(-30).UtcTicks,model,
                    (i>10?lastCost:20)*125000,0,0,0,i==1&&mode=="unknown"?3:0));
            }
            var official=mode=="logs"?new List<LocalUsage.WeeklyLogSample>():samples.ToList();
            if(mode=="sparse")official=official.Where((s,i)=>i%5==0).ToList();
            if(mode=="gap")b.SegmentStarts.Add(start.AddMinutes(10).UtcTicks);
            var until=start.AddMinutes(n*5);
            var members=new Map[0];
            if(mode.StartsWith("sender-")){
                var sender=new Map{{"v",3},{"models",new object[]{model}},{"updatedAt",until.ToUnixTimeSeconds()},
                    {"relayUpdatedAt",until.ToString("o")},
                    {"partialDays",new object[0]},{"buckets",new object[]{new object[]{start.AddMinutes(5).ToUnixTimeSeconds(),0,1000,0,0,1,100,1,0}}}};
                if(mode!="sender-legacy") sender["phases"]=mode=="sender-plan"?"0":mode=="sender-paid"?"1":"2";
                members=new[]{sender};
            }
            b.Resolve(start,until);
            return UsageSync.ApplyCycle(root,AccountFingerprint("trial-"+mode),source,cycle,start.AddMinutes(query),
                until,until,samples,b,costs,members,mode!="missing",new HashSet<string>(),official);
        };
        var fit=trial("live",10,0,20);
        Check(((Map)fit["trialApiModels"]).Count==0 && (string)((Map)fit["trialEvidence"])["status"]=="no_prior",
            "A historical query cannot use a coefficient first learned during that interval");
        foreach(var mode in new[]{"logs","gap","unknown","missing","sparse","sender-plan","sender-legacy","sender-paid","sender-unknown"}) {
            trial(mode,10,0,20);
            Check((((Map)trial(mode,11,51,20)["trialApiModels"]).Count==1)==(mode=="sparse" || mode=="sender-plan"),
                "Trial requires official endpoints and continuous local coverage: "+mode);
        }
        var held=trial("live",15,51,22);
        Check(Convert.ToDouble(((Map)held["trialApiModels"])[model])==2000 &&
            ((object[])((Map)held["trialEvidence"])["windows"]).Length==2,
            "A later window with a changed cost uses only the two previously pinned windows after disk reload");
        var revisedTrial=trial("live",16,76,22);
        var third=(Map)((object[])((Map)revisedTrial["trialEvidence"])["windows"])[2];
        Check(Math.Abs(Convert.ToDouble(((Map)revisedTrial["trialApiModels"])[model])-31000d/15)<1e-9 &&
            (double)third["predicted"]==5.5 && (double)third["points"]==5,
            "Later predictions incorporate the newly completed window, weighted by observed points");
        trial("live",20,0,50);
        Check(((Map)trial("live",21,101,50)["trialApiModels"]).Count==0 &&
            Convert.ToDouble(((Map)trial("live",21,51,50)["trialApiModels"])[model])==2000,
            "Drift suspends future trial predictions without deleting the original forecast");
        Check(Double.IsNaN(new UsageSync.Charge(stop.UtcTicks,model,1000,0,0,0,2).Cost),
            "Unsupported Ultrafast cannot silently enter weekly calibration as Fast");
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
            Json.Serialize(new {type="session_meta",payload=new {id="headless",creator_account_id="fixture-account-a",account_scoped=true,model_provider="openai",service_tier="default"}}),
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
        Check((string)background["basis"]=="cycle" && Convert.ToDouble(((Map)preview["apiModels"])[model])==500,
            "Background scans and turn previews must not fit today's own usage before the day closes");
        var afterReset=new LocalUsage.Billing { FirstIncluded=stop.UtcTicks };
        var oldStart=start.AddDays(-8);
        var mixedReference=UsageSync.IntervalReference(home,logs,keyA,source,view,oldStart,stop,stop,null,afterReset,true);
        Check((string)mixedReference["basis"]=="unverified" && (string)((Map)afterReset.Summary["planReference"])["basis"]=="cycle",
            "Only current-cycle plan rows can be priced after an earlier Credits interval");
        var idleMeter=new LocalUsage.Billing();
        UsageSync.IntervalReference(home,logs,keyA,source,view,oldStart,stop,stop,null,idleMeter,true);
        Check(idleMeter.PlanReferenceStart>oldStart.UtcTicks && idleMeter.Summary.ContainsKey("groupPlanReference") &&
            !idleMeter.Summary.ContainsKey("planReference"),"Idle local device preserves the reference for eligible peers");
        var twoCycles=new LocalUsage.Billing { FirstIncluded=oldStart.UtcTicks };
        var blockedReference=UsageSync.IntervalReference(home,logs,keyA,source,view,oldStart,stop,stop,null,twoCycles,true);
        Check((string)blockedReference["basis"]=="unverified" && !twoCycles.Summary.ContainsKey("planReference"),
            "A new cycle cannot price plan usage from two cycles");
        var revised=new LocalUsage.Billing();
        var revisedSamples=revised.Points;
        for(int i=0;i<=8;i++)revised.ObservePeer(start.AddMinutes(5*i),10+i,reset);
        revised.ObservePaid(start.ToUnixTimeSeconds(),stop.ToUnixTimeSeconds());
        revised.Resolve(start,stop);
        var invalidated=UsageSync.ApplyCycle(home,keyA,source,RecentUsage.CurrentCycle(home,keyA,stop,null,view.Samples),
            start,stop,stop,revisedSamples,revised,new List<UsageSync.Charge>(),new Map[0],true,new HashSet<string>());
        Check((string)invalidated["basis"]=="cycle" && ((string[])invalidated["suspect"]).Length==0,
            "Revised complete cycle removes unsupported calibration and warnings");
        File.WriteAllText(Path.Combine(home,"sync-config.json"),Json.Serialize(new { version=1,accounts=new Map{{account,false}} }));
        Check(new UsageSync.PeerView(home,keyA).Error!=null,"A malformed membership must not activate solo mode");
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
        var core=new Map(sample);core.Remove("updatedAt");core["v"]=3;
        core["buckets"]=new[]{new long[]{600,0,23,4,1,1,10,1,0}};
        bool omitted;
        var baseBody=UsageSync.UploadBody(core,900,key,"G","M",null,out omitted);
        var classified=new Map(core){{"phases","1"}};
        var classifiedBody=UsageSync.UploadBody(classified,900,key,"G","M",(string)baseBody["contentHash"],out omitted);
        var main=(string)classifiedBody["blob"];
        var decoded=UsageSync.Decrypt(main,key,"G","M",account);
        Check(!omitted && !decoded.ContainsKey("phases") && classifiedBody.ContainsKey("paidBlob"),
            "Reclassification alone changes the digest and preserves the strict v3 core");
        long ts=40*86400, early=ts-21*86400, late=ts-86400;
        var priorCore=new Map(classified);
        priorCore["buckets"]=new[]{new long[]{ts-300,0,23,4,1,1,10,1,0}};
        var localized=new Map(priorCore) { ["partialDays"]=new[]{DateTimeOffset.FromUnixTimeSeconds(late).UtcDateTime.ToString("yyyy-MM-dd")} };
        var broadWire=UsageSync.UploadBody(localized,ts,key,"G","M",null,out omitted);
        localized["gapSlots"]=new[]{late};
        var repairWire=UsageSync.UploadBody(localized,ts,key,"G","M",(string)broadWire["contentHash"],out omitted);
        Check(repairWire!=null && !omitted && repairWire.ContainsKey("paidBlob") &&
            UsageSync.UploadBody(localized,ts+1,key,"G","M",(string)repairWire["contentHash"],out omitted)==null,
            "A gap-only correction uploads once even with identical bucket and date counts");
        Func<Map,Map> pull=snapshot=>{
            bool missing;
            var wire=UsageSync.UploadBody(snapshot,ts,key,"G","M",null,out missing);
            var text=(string)wire["blob"];
            var peer=UsageSync.Decrypt(text,key,"G","M",account);
            UsageSync.AttachPaid(peer,text,(string)wire["paidBlob"],key,"G","M");
            return (Map)Json.DeserializeObject(Json.Serialize(peer));
        };
        var offer=new Map { {"group","G"},{"account",account},{"plan","pro200"},{"reset",ts+3600},
            {"days",new[]{new Map { {"from",ts-3600},{"to",ts+3600},{"status","ok"},{"basis","account"},
                {"referenceKind","current"},{"apiModels",new Map{{"gpt-6.3-astra",1500}}},{"calibrated",new[]{"gpt-6.3-astra"}} }}} };
        var testRoot=Path.Combine(baseRoot,"rates-test");
        var rateAccount=keyA.Replace('+','-').Replace('/','_').TrimEnd('=');
        var adminCfg=new Map{{"role","admin"},{"groupId","G"},{"enabled",true}};
        var savedRates=new Map(offer){["account"]=rateAccount,["reset"]=DateTimeOffset.UtcNow.AddDays(1).ToUnixTimeSeconds()};
        ReferencePlans.Write(testRoot,keyA,"pro200");
        UsageSync.SaveConfig(testRoot,rateAccount,adminCfg,savedRates);
        Check(UsageSync.RatesPending(testRoot,rateAccount,keyA,adminCfg,new Map()),"Reloaded offer wakes sync without new usage");
        var otherCfg=new Map(adminCfg){["role"]="member"};
        var peersForRates=new Map{{"peers",new object[]{new Map{{"memberId","untrusted"},{"teamRates",offer}},
            new Map{{"memberId","owner"},{"teamRates",savedRates}}}}};
        Check(UsageSync.VerifiedRates(otherCfg,peersForRates,rateAccount)==null,"No shared reference from a legacy relay");
        peersForRates["ownerMemberId"]="owner";
        Check(UsageSync.VerifiedRates(otherCfg,peersForRates,rateAccount)==savedRates,"Relay-confirmed owner survives a conflicting member offer");
        otherCfg["enabled"]=false;
        Check(UsageSync.VerifiedRates(otherCfg,peersForRates,rateAccount)==null,"Paused sync drops group quotes");
        ReferencePlans.Write(testRoot,keyA,"pro100");
        Check(UsageSync.LocalOffer(testRoot,rateAccount,keyA,adminCfg,DateTimeOffset.UtcNow)==null,"Switching tiers retires a persisted quote");
        var team=pull(new Map(priorCore){{"teamRates",offer}});
        var local=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{"gpt-6.3-astra",1000}}}};
        var stampAt=DateTimeOffset.FromUnixTimeSeconds(ts);
        var shared=(Map)team["teamRates"];
        var selected=UsageSync.TeamReference(shared,local,stampAt,ts+3600);
        Check(Convert.ToDouble(((Map)selected["apiModels"])["gpt-6.3-astra"])==1500 && (string)team["phases"]=="1",
            "Encrypted team forecast overrides a different local baseline without changing phases");
        Check(UsageSync.TeamReference(shared,local,stampAt,ts+7200)==local &&
            UsageSync.TeamReference(shared,local,stampAt.AddHours(-2),ts+3600)==local,"Forecast is scoped to cycle and day");
        shared["plan"]="plus";
        Check(UsageSync.TeamReference(shared,local,stampAt,ts+3600)==local,"Another plan cannot reprice usage");
        var padding=new byte[140000]; new Random(33).NextBytes(padding); offer["padding"]=Convert.ToBase64String(padding);
        var bigHistory=new Map(offer);
        bigHistory.Remove("padding");
        bigHistory["history"]=new[]{offer};
        var reduced=pull(new Map(priorCore){{"teamRates",bigHistory}});
        Check(!((Map)reduced["teamRates"]).ContainsKey("history") && (string)reduced["phases"]=="1",
            "Oversized price history drops before the current team offer or billing phases");
        var boundedOffer=pull(new Map(priorCore){{"teamRates",offer}});
        Check(!boundedOffer.ContainsKey("teamRates") && (string)boundedOffer["phases"]=="1","Usage survives oversized optional rates");
        var data=new Map(priorCore){{"priorRanges",new[]{new[]{early,early+60}}},{"paidRanges",new[]{new[]{late,late+60}}}};
        var full=pull(data);
        Reject(()=>pull(new Map(priorCore){{"gapSlots",new[]{late}}}),"A localized gap must belong to a reported partial date");
        Check(((object[])full["paidRanges"]).Length==2 && (string)full["phases"]=="1","Old and recent paid intervals survive encrypted snapshot and cache reload");
        var absent=new Map{{"v",3},{"updatedAt",ts+1}};
        UsageSync.RetainPaid(absent,full);
        Check(((object[])absent["paidRanges"]).Length==2,"An omitted attachment cannot withdraw paid intervals");
        var withGap=pull(new Map(priorCore){{"priorRanges",new long[0][]},{"priorGaps",new[]{early}}});
        UsageSync.RetainPaid(withGap,full);
        Check(((object[])withGap["paidRanges"]).Length==1 && Convert.ToInt64(((object[])((object[])withGap["paidRanges"])[0])[0])==early,
            "An unreadable old date preserves its old debit without preventing corrections on other dates");
        var clock=pull(new Map(priorCore){{"priorRanges",new long[0][]},{"clockFrom",late+30}});
        UsageSync.RetainPaid(clock,full);
        Check(((object[])clock["paidRanges"]).Length==2 && Convert.ToInt64(((object[])((object[])clock["paidRanges"])[1])[1])==late+30,
            "A rollback withdraws only the verified suffix of a crossing range");
        var nextGap=pull(new Map(priorCore){{"priorRanges",new long[0][]},{"priorGaps",new[]{early}}});
        UsageSync.RetainPaid(nextGap,withGap);
        var missingGap=new Map{{"v",3},{"updatedAt",ts+1}};
        UsageSync.RetainPaid(missingGap,nextGap);
        Check(((object[])missingGap["priorGaps"]).Length==1 && Json.Serialize(missingGap["paidRanges"])==Json.Serialize(withGap["paidRanges"]),
            "Repeated partial scans followed by an absent attachment do not duplicate or erase a previous debit");
        var repaired=pull(new Map(priorCore){{"priorRanges",new long[0][]}});
        UsageSync.RetainPaid(repaired,missingGap);
        Check(((object[])repaired["paidRanges"]).Length==0,"A repaired historical date can withdraw the old debit");
        var missingClock=new Map{{"v",3},{"updatedAt",ts+1}};
        UsageSync.RetainPaid(missingClock,clock);
        var nextClock=pull(new Map(priorCore){{"priorRanges",new long[0][]},{"clockFrom",late+30},{"paidRanges",new[]{new[]{late+30,late+60}}}});
        UsageSync.RetainPaid(nextClock,missingClock);
        Check(Convert.ToInt64(missingClock["clockFrom"])==late+30 &&
            Json.Serialize(clock["paidRanges"])==Json.Serialize(missingClock["paidRanges"]) &&
            ((object[])nextClock["paidRanges"]).Length==3 &&
            Convert.ToInt64(((object[])((object[])nextClock["paidRanges"])[2])[0])==late+30,
            "Missing then resumed reports preserve the rollback veto separately from new adjacent charges");
        var fixedClock=pull(new Map(priorCore){{"priorRanges",new long[0][]},{"clockFrom",early+30}});
        UsageSync.RetainPaid(fixedClock,full);
        Check(((object[])fixedClock["paidRanges"]).Length==1 && Convert.ToInt64(((object[])((object[])fixedClock["paidRanges"])[0])[1])==early+30,
            "Clock boundaries in the prior section leave recent evidence eligible for correction");
        Reject(()=>pull(new Map(data){{"clockFrom",late}}),"Pre-clock ranges cannot be asserted as fresh debits");
        Reject(()=>pull(new Map(data){{"priorGaps",new[]{early+1}}}),"A gap must be a UTC date");
        Reject(()=>pull(new Map(data){{"priorGaps",new[]{late}}}),"Prior gaps cannot hide recent corrections");
        var legacy=pull(priorCore);
        UsageSync.RetainPaid(legacy,absent);
        Check(((object[])legacy["paidRanges"]).Length==1 && Convert.ToInt64(((object[])((object[])legacy["paidRanges"])[0])[0])==early,
            "An older sender can correct a recent debit without reviving an expired one");
        var cleared=pull(new Map(priorCore){{"priorRanges",new long[0][]}});
        UsageSync.RetainPaid(cleared,legacy);
        Check(((object[])cleared["paidRanges"]).Length==0,"An explicit correction covering older dates withdraws stale evidence");
        Reject(()=>pull(new Map(priorCore){{"priorRanges",new[]{new[]{late,late+1}}}}),"Extended intervals cannot cross into the 14-day section");
        var limited=pull(new Map(priorCore){{"priorRanges",Enumerable.Range(0,2000).Select(i=>new[]{early+100+2*i,early+101+2*i}).ToArray()}});
        UsageSync.RetainPaid(limited,full);
        Check(((object[])limited["paidRanges"]).Length==2001,"A truncated earlier attachment cannot withdraw its unreported prefix");
        foreach(var invalid in new object[]{"12","3",1,null}) {
            var badPhase=UsageSync.Encrypt(Json.Serialize(new {snapshot=B64(UsageSync.DigestBlob(main)),ranges=new long[0][],phases=invalid}),key,"G","M");
            Reject(()=>UsageSync.AttachPaid(decoded,main,badPhase,key,"G","M"),"Malformed billing phase metadata");
        }
        var clipped=pull(new Map(priorCore){{"priorRanges",new long[0][]},{"paidRanges",Enumerable.Range(0,2000).Select(i=>new[]{late+100+2*i,late+101+2*i}).ToArray()}});
        UsageSync.RetainPaid(clipped,full);
        Check(((object[])clipped["paidRanges"]).Length==2001 && Convert.ToInt64(((object[])((object[])clipped["paidRanges"])[0])[0])==late,
            "Truncation in recent days does not block an explicit withdrawal in the prior section");
        var random=new Random(1);
        var oversized=new Map(core){{"phases",new string(Enumerable.Range(0,500000).Select(_=>(char)('0'+random.Next(3))).ToArray())}};
        var fallback=UsageSync.UploadBody(oversized,900,key,"G","M",null,out omitted);
        Check(omitted && !fallback.ContainsKey("paidBlob") && (string)fallback["contentHash"]==(string)baseBody["contentHash"] &&
            UsageSync.UploadBody(oversized,901,key,"G","M",(string)fallback["contentHash"],out omitted)==null && omitted,
            "An oversized attachment cannot be recorded as sent or trigger repeat uploads of the unchanged core");
        var coarse=UsageSync.UploadBody(new Map(oversized) { ["partialDays"]=new[]{"1970-01-01"},
            ["gapSlots"]=new long[]{300,600} },900,key,"G","M",null,out omitted);
        var coarsePeer=UsageSync.Decrypt((string)coarse["blob"],key,"G","M",account);
        Check(!coarse.ContainsKey("paidBlob") && !coarsePeer.ContainsKey("gapSlots") &&
            ((object[])coarsePeer["partialDays"]).SequenceEqual(new object[]{"1970-01-01"}),
            "Losing the precise attachment never clears the day-level protection");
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
    sealed class LoginSession { public string Scope,AccountKey; public bool Dormant; }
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
    static void NotifyReferenceUpdated(string scope) {}
    static void RunFollowUpCalibrationAsync(string root,LoginSession login) {}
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
        CurrentLogin.Dormant=true;
        PublishSyncSettings(socket,message);
        Check(replyExpression==null,"API mode suppresses a queued sync callback even with a matching socket");
        CurrentLogin.Dormant=false;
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
        var meta=Json.Serialize(new {type="session_meta",payload=new {id="PRIVATE-THREAD",session_id="PRIVATE-SESSION",model_provider="openai",service_tier="default",account_scoped=true,creator_account_id="fixture-account-a",cwd="C:/PRIVATE-PATH",hostname="PRIVATE-HOST"}});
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
        var usage=LocalUsage.Read(logs,from.UtcDateTime.ToString("yyyy-MM-dd"),to.UtcDateTime.ToString("yyyy-MM-dd"),DateTimeOffset.UtcNow,from.ToString("o"),to.ToString("o"),timeZone:"UTC",accountKey:keyA,
            retained:new UsageSync.PeerView(root,keyA).Retained);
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
        // Model a sender without a verified receipt for the 10-minute cutoff.
        var peer=new Map((Map)((object[])cache["peers"])[0]);var originalTime=peer["relayUpdatedAt"];
        peer.Remove("scanClaim"); peer.Remove("scannedThrough");
        cache["peers"]=new object[]{peer};
        foreach(var offset in new[]{-601,-600}) {
            peer["relayUpdatedAt"]=to.AddSeconds(offset).ToString("o");
            var payload=UsageSync.BuildGroupPayload(cfg,cache,local,from,to);
            Check(Convert.ToInt32(((Map)payload["combined"])["staleMembers"])==(offset==-601?1:0),"Ten-minute stale cutoff");
        }
        peer["relayUpdatedAt"]=null;
        Check(Convert.ToInt32(((Map)UsageSync.BuildGroupPayload(cfg,cache,local,from,to)["combined"])["staleMembers"])==1,"Missing peer timestamp is stale");
        peer["relayUpdatedAt"]=originalTime;
        var originalScan=peer["updatedAt"];
        peer["updatedAt"]=to.AddMinutes(-11).ToUnixTimeSeconds();
        peer["relayUpdatedAt"]=to.ToString("o");
        Check(Convert.ToInt32(((Map)UsageSync.BuildGroupPayload(cfg,cache,local,from,to)["combined"])["staleMembers"])==1,
            "Recent delivery cannot turn a delayed usage scan into current usage");
        peer["updatedAt"]=originalScan;
        peer["relayUpdatedAt"]=originalTime;
        var scopedVersion=peer["v"];
        peer["v"]=1;
        var legacy=UsageSync.BuildGroupPayload(cfg,cache,local,from,to);
        Check(((IEnumerable<Map>)legacy["members"]).Count()==2 &&
            Convert.ToInt64(((Map)legacy["combined"])["eventCount"])==0 &&
            (bool)((Map)legacy["combined"])["partial"],"Legacy peer is visible but contributes no unscoped usage");
        peer["v"]=scopedVersion;
        // v2 legacy 8-column peer remains readable alongside v3 tier-aware local/peer rows, and v3 tiers merge into combined totals.
        var v2Peer=new Map(peer); v2Peer["v"]=2; v2Peer.Remove("phases");
        v2Peer["buckets"]=new object[]{new object[]{(long)(from-Epoch).TotalSeconds,0L,100L,50L,0L,1L,10L,1L}};
        var v2Cache=new Map(cache); v2Cache["peers"]=new object[]{v2Peer};
        var v2Group=UsageSync.BuildGroupPayload(cfg,v2Cache,local,from,to);
        var v2Combined=((IEnumerable<Map>)((Map)v2Group["combined"])["models"]).Single();
        Check(Convert.ToInt64(v2Combined["totalTokens"])==110 && !v2Combined.ContainsKey("tiers"),"v2 8-column peer integrates cleanly as default tier");
        var v3Peer=new Map(peer); v3Peer["v"]=3; v3Peer.Remove("phases");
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
        var emptyMeter=new LocalUsage.Billing { PlanReferenceStart=t0.AddSeconds(30).UtcTicks };
        foreach(var name in new[]{"included","credits","unknown"}) emptyMeter.Summary[name]=new Map[0];
        emptyMeter.PlanWindows.Add(Tuple.Create(emptyMeter.PlanReferenceStart,t0.AddMinutes(15).UtcTicks,new Map()));
        Func<int[],bool> currentPlan=minutes=>{
            var testPeer=new Map(v3Peer);
            testPeer["buckets"]=minutes.Select(m=>new object[]{t0.AddMinutes(m).ToUnixTimeSeconds(),0L,10L,5L,0L,1L,1L,1L,0L}).ToArray();
            testPeer["phases"]=new string('0',minutes.Length);
            var testCache=new Map(cache) { ["peers"]=new object[]{testPeer} };
            var testGroup=UsageSync.BuildGroupPayload(cfg,testCache,local,t0.AddMinutes(-5),t0.AddMinutes(15),billing:emptyMeter);
            var splitBill=(Map)((IEnumerable<Map>)testGroup["members"]).Single(m=>!(bool)m["isLocal"] && m.ContainsKey("billing"))["billing"];
            Check((long)((IEnumerable<Map>)splitBill["included"]).Single()["totalTokens"]==minutes.Length*11,"Cycle filter preserves all plan tokens");
            if (minutes.Length==3) {
                var piece=((IEnumerable<Map>)splitBill["planSlices"]).Single();
                Check((long)((IEnumerable<Map>)piece["models"]).Single()["totalTokens"]==22,"Only the reset bucket is excluded from the estimate");
            }
            return (bool)splitBill["currentPlan"];
        };
        currentPlan(new[]{0,5,10});
        Check(currentPlan(new[]{5,10}),"Current peer can use plan reference without local usage");
        Check(!currentPlan(new[]{0}),"Peer bucket spanning reset cannot use new reference");
        Check(!currentPlan(new[]{-5,10}),"Peer plans mixed across cycles cannot share a reference");
        var v3Group=UsageSync.BuildGroupPayload(cfg,v3Cache,v3Local,from,to);
        var v3Combined=((IEnumerable<Map>)((Map)v3Group["combined"])["models"]).Single();
        var v3Tiers=(Map)v3Combined["tiers"];
        Check(Convert.ToInt64(v3Combined["totalTokens"])==330 &&
            Convert.ToInt64(((Map)v3Tiers["fast"])["totalTokens"])==110 &&
            Convert.ToInt64(((Map)v3Tiers["ultrafast"])["totalTokens"])==220,"v3 tier-aware peer and local models merge per-tier into combined totals");
        // This fixture uses a real loopback relay, which still works without a routable interface.
        connected=false;
        Check(((IEnumerable<Map>)attach()["members"]).Count()==2,"Cached group immediately restored");
        Func<Map> status=()=>UsageSync.Handle(root,"",keyA,new Map{{"action","status"}},()=>true);
        Check(SpinWait.SpinUntil(()=>(string)status()["lastSyncAt"]!=old,5000) && status()["lastError"]==null,"Due pull with upload still in cooldown skips log scan");
        var at=(string)status()["lastSyncAt"];
        Check(pending!=null && pending.Wait(2000),"Panel can await the first pull without delaying cached results");
        connected=true;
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
            Check(UsageSync.FlushBeforeIdle(hbRoot,logsA,keyA,DateTimeOffset.UtcNow.AddDays(-3),()=>true,false)==(minutes==15),
                "Old activity is queued only when newer than a known successful upload");
            var written=File.GetLastWriteTimeUtc(hbPath);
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
                Check(SpinWait.SpinUntil(()=>!object.Equals(hbStatus()["lastSyncAt"],hbBefore),5000) &&
                    object.Equals(hbStatus()["lastError"],minutes==15?"UPLOAD_PENDING":null),
                    "A presence probe preserves queued offline usage even on long upload intervals");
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
        var idleHints = hints;
        using(var sched=UsageSync.StartScheduler(sleepRoot,logsA,keyA,()=>true,initialGraceMs:30,idle:true)) {
            Check(SpinWait.SpinUntil(()=>((IEnumerable<Map>)viewMembers()["members"]).Skip(1).First().ContainsKey("presence"),5000),
                "Sleeping scheduler receives peer presence through a wildcard GET");
            Check(hints==idleHints+1,"Wildcard heartbeat delivers the update hint without downloading a snapshot");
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
        legacy.Remove("ownBlob");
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
        Check(flush(false) && requests==count && Cache("upgrade").ContainsKey("uploadPending"),
            "An older event discovered offline stays pending despite an unchanged newest timestamp");
        write=File.GetLastWriteTimeUtc(path);
        Check(flush(false) && requests==count && File.GetLastWriteTimeUtc(path)==write,
            "Repeated offline checks do not rewrite the pending cache");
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
        Check(UsageSync.FlushBeforeIdle(root,logs,keyA,last,()=>true,false,null,false) &&
            object.Equals(Cache("upgrade")["syncDetail"],"READ") && !flush(true),
            "Idle prewarm failure is visible until a complete scan");
        LocalUsage.ReleaseIdle();
        using(var locked=File.Open(delayed,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            Check(flush(true) && object.Equals(Cache("upgrade")["syncDetail"],"READ"),
                "Idle read failure marks the heartbeat before a manual sync");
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
        var cutoff=DateTimeOffset.Parse("2027-03-01T08:00:00Z");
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
        foreach(var source in new[]{"gpt-6.3-astra","codex-auto-review"}) {
            var session=Json.Serialize(new {type="session_meta",payload=new {id="test-"+source.Replace(".","-"),
                model_provider="openai",account_scoped=true,creator_account_id="fixture-account-a"}});
            File.WriteAllLines(Path.Combine(dir,source+".jsonl"),new[]{session,
                Json.Serialize(new {type="turn_context",payload=new {model=source}}),
                Event(cutoff.AddSeconds(source=="gpt-6.3-astra"?7:8),101,1)},new UTF8Encoding(false));
        }
        var unpriced=LocalUsage.ReadSyncBuckets(root,end,keyA,new LocalUsage.Billing());
        var names=(List<string>)unpriced["models"];
        Check(names.Contains("unknown") && !names.Contains("gpt-6.3-astra") && names.Contains("codex-auto-review") &&
            ((List<long[]>)unpriced["buckets"]).Sum(x=>x[7])==4,
            "Missing speed never acquires a standard rate on legacy readers, while free reviews retain their model");
    }
    static void RejoinChecks() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        Logs("ownerX","gpt-6-astra",20,q);
        Logs("userY","gpt-6-sol",30,q);
        Act("ownerX","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        string current=null;
        for(int rep=0;rep<3;rep++){
            var inv=Act("ownerX","create_invite",new Map{{"label","Member "+rep}});
            current=(string)Act("userY","join_invite",new Map{{"inviteCode",inv["inviteCode"]}})["memberId"];
            Act("ownerX","sync_now");
            Act("ownerX","list_members");
            Group("ownerX","gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
            Group("userY","gpt-6-sol","gpt-6-astra",66,46,q,q.AddMinutes(5));
            if(rep<2)Act("userY","leave_group");
        }
        Logs("otherY","gpt-6-sol",30,q);
        var another=Act("ownerX","create_invite",new Map{{"label","Member 2"}});
        Act("otherY","join_invite",new Map{{"inviteCode",another["inviteCode"]}});
        Act("ownerX","sync_now");
        var group=(Map)Interval("ownerX",q,q.AddMinutes(5))["group"];
        Check(((IEnumerable<Map>)group["members"]).Count()==3,"Equal labels and equal usage on another device stay separate");
        var boundary=Path.Combine(baseRoot,"ownerX","account-calibration",account,"membership.json");
        Check(!File.Exists(boundary),"A replacement retains a full source of historical usage");
        Act("ownerX","revoke_member",new Map{{"memberId",current}});
        Check(File.Exists(boundary),"A real revocation marks a historical coverage boundary");
        Act("ownerX","sync_now");
        Group("ownerX","gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
        Act("otherY","sync_now");
        Group("otherY","gpt-6-sol","gpt-6-astra",66,46,q,q.AddMinutes(5));
    }
    static void RejoinRecovery() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        Logs("ownerZ","gpt-6-astra",20,q);
        Logs("userZ","gpt-6-sol",30,q);
        Act("ownerZ","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        Func<string,Map> invite=label=>Act("ownerZ","create_invite",new Map{{"label",label}});
        Func<string,Map,Map> join=(device,i)=>Act(device,"join_invite",new Map{{"inviteCode",i["inviteCode"]}});
        var first=invite("Old");
        join("userZ",first);
        Act("ownerZ","sync_now");
        Group("ownerZ","gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
        var dir=Path.Combine(baseRoot,"userZ");
        var empty=Directory.CreateDirectory(Path.Combine(dir,"empty")).FullName;
        Map current=null;
        foreach(var invitation in new[]{first,invite("Replacement")}) {
            Act("userZ","leave_group");
            int sent=uploads;
            var joined=UsageSync.Handle(dir,empty,keyA,new Map{{"action","join_invite"},{"inviteCode",invitation["inviteCode"]}},()=>true);
            Check(uploads==sent && object.Equals(joined["lastError"],"LOCAL_USAGE_UNAVAILABLE") &&
                !new UsageSync.PeerView(dir,keyA).Complete,"An empty rejoin cannot replace known usage or train locally");
            Act("ownerZ","sync_now");
            var combined=(Map)((Map)Interval("ownerZ",q,q.AddMinutes(5))["group"])["combined"];
            Check(((IEnumerable<Map>)combined["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]))==112,
                "Keep the old snapshot until the replacement actually covers it");
            if(invitation!=first)
                Check((bool)combined["partial"] && !new UsageSync.PeerView(Path.Combine(baseRoot,"ownerZ"),keyA).Complete,
                    "An unready replacement cannot train a smaller denominator");
            failNextUpload=true;
            Act("userZ","sync_now",error:"SYNC_NETWORK_ERROR");
            var retry=UsageSync.Handle(dir,empty,keyA,new Map{{"action","sync_now"}},()=>true);
            Check(uploads==sent && object.Equals(retry["lastError"],"LOCAL_USAGE_UNAVAILABLE"),
                "Interrupted upload still protects the old member on a later empty retry");
            current=Act("userZ","sync_now");
            Act("ownerZ","sync_now");
            Group("ownerZ","gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
        }
        Logs("offlineZ","gpt-6-sol",40,q);
        join("offlineZ",invite("Offline"));
        Act("userZ","leave_group");
        current=join("userZ",invite("Final"));
        // Even the administrator may have missed this replacement before removing it.
        Act("ownerZ","revoke_member",new Map{{"memberId",current["memberId"]}});
        Act("offlineZ","sync_now");
        Act("ownerZ","sync_now");
        Group("ownerZ","gpt-6-astra","gpt-6-sol",46,86,q,q.AddMinutes(5));
        Group("offlineZ","gpt-6-sol","gpt-6-astra",86,46,q,q.AddMinutes(5));
        Logs("freshZ","gpt-6-sol",50,q);
        join("freshZ",invite("Fresh"));
        var fresh=(Map)Interval("freshZ",q,q.AddMinutes(5))["group"];
        Check(((IEnumerable<Map>)fresh["members"]).Count()==3,"A new reader cannot resurrect any of the removed slots");
    }
    static void LateUsageEvidence() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1200);
        foreach (bool replay in new[]{false,true}) {
            var owner=replay?"retimed":"parent-late";
            var reader=owner+"-reader";
            var dir=Path.Combine(baseRoot,owner,"logs");
            var folder=Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName;
            Func<string,string,int,string> meta=(id,parent,m)=>Json.Serialize(new {type="session_meta",timestamp=q.AddMinutes(m).ToString("o"),
                payload=new {id=id,session_id=id,parent_thread_id=parent,source=parent==null?null:new {subagent="review"},
                    model_provider="openai",service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
            var context=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="child-turn",model="gpt-6-sol"}});
            Func<string,DateTimeOffset,string> record=(id,t)=>Json.Serialize(new {type="token_usage_record",timestamp=t.ToString("o"),
                payload=new {root_turn_id="child-turn",thread_id="child",response_id=id,model="gpt-6-sol",service_tier="default",
                    usage=new {input_tokens=30,cached_input_tokens=2,cache_write_input_tokens=1,output_tokens=3,reasoning_output_tokens=0,total_tokens=33}}});
            var a=q.AddSeconds(12);var b=q.AddMinutes(6);
            var f=Path.Combine(folder,"child.jsonl");
            var extra=Path.Combine(folder,"late.jsonl");
            File.WriteAllLines(f,replay ? new[]{meta("child",null,-2),context,record("one",b),Event(b,30,1)}
                : new[]{meta("child","parent",-2),context,Event(a,30,1)},new UTF8Encoding(false));
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            var invite=Act(owner,"create_invite",new Map{{"label","Reader"}});
            Directory.CreateDirectory(Path.Combine(baseRoot,reader,"logs"));
            Act(reader,"join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
            Func<object[][]> rows=()=>((object[])new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA).Members.Single()["buckets"]).Cast<object[]>().ToArray();
            Check(Convert.ToInt64(rows().Single()[0])==q.AddMinutes(replay?5:0).ToUnixTimeSeconds() && Convert.ToInt64(rows().Single()[8])==0,"Original bucket");
            File.WriteAllLines(extra,replay ? new[]{meta("child",null,-2),context,record("one",a),Event(a,30,1)}
                : new[]{meta("parent",null,-3),Json.Serialize(new {type="event_msg",timestamp=q.AddMinutes(-1).ToString("o"),
                    payload=new {type="thread_settings_applied",thread_settings=new {model="gpt-6-sol",service_tier="priority"}}})},new UTF8Encoding(false));
            LocalUsage.ReleaseIdle();
            Act(owner,"sync_now"); Act(reader,"sync_now");
            var first=rows().Single();
            Check(Convert.ToInt64(first[0])==q.ToUnixTimeSeconds() && Convert.ToInt64(first[8])==(replay?0:1) && Convert.ToInt64(first[7])==1,
                "Verified time or inherited speed correction moves exactly one event");
            if (!replay)
            {
                foreach (var tier in new[]{"ultrafast","default","priority"})
                {
                    var t=q.AddSeconds(tier=="ultrafast"?-30:tier=="default"?-20:-10);
                    File.AppendAllText(extra,Json.Serialize(new {type="event_msg",timestamp=t.ToString("o"),
                        payload=new {type="thread_settings_applied",thread_settings=new {model="gpt-6-sol",service_tier=tier}}})+"\n");
                    LocalUsage.ReleaseIdle();
                    Act(owner,"sync_now"); Act(reader,"sync_now");
                    Check(Convert.ToInt64(rows().Single()[8])==(tier=="ultrafast"?2:tier=="default"?0:1),
                        "A second inherited correction can also return to the child's own tier");
                }
            }
            var c=q.AddMinutes(10);
            File.AppendAllText(f,(replay?record("two",c)+"\n":"")+Event(c,30,2)+"\n");
            LocalUsage.ReleaseIdle();
            Act(owner,"sync_now");Act(reader,"sync_now");
            Check(rows().Sum(r=>Convert.ToInt64(r[2])+Convert.ToInt64(r[6]))==66,"Corrections allow later work through");
            // Same count and amounts, but a different response or no parent evidence.
            if (replay) File.WriteAllLines(extra,new[]{meta("child",null,-2),context,record("two",a),Event(a,30,1)},new UTF8Encoding(false));
            else File.WriteAllText(extra,"");
            LocalUsage.ReleaseIdle();
            int sent=uploads;
            Act(owner,"sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
            Check(uploads==sent,"Unproven replacement cannot erase a previously verified bucket");
            if (replay)
            {
                // Move A to the preceding bucket and C to A. The net balance
                // at A is zero despite two moves.
                File.WriteAllLines(extra,new[]{meta("child",null,-2),context,record("one",a),Event(a,30,1)},new UTF8Encoding(false));
                var earlier=a.AddMinutes(-5);
                File.WriteAllLines(Path.Combine(folder,"earlier.jsonl"),new[]{meta("child",null,-2),context,
                    record("one",earlier),Event(earlier,30,1),record("two",a.AddSeconds(10)),Event(a.AddSeconds(10),30,2)},new UTF8Encoding(false));
                LocalUsage.ReleaseIdle();
                Act(owner,"sync_now"); Act(reader,"sync_now");
                Check(rows().Length==2 && rows().All(r=>Convert.ToInt64(r[7])==1) &&
                    rows().Max(r=>Convert.ToInt64(r[0]))==q.ToUnixTimeSeconds(),"Linked replay corrections use each response exactly once");
            }
        }
    }
    static void CounterPartitions() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        var dir=Path.Combine(baseRoot,"coverage","logs");
        var sessions=Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName;
        var archive=Directory.CreateDirectory(Path.Combine(dir,"archived_sessions")).FullName;
        var header=Json.Serialize(new {type="session_meta",timestamp=q.ToString("o"),payload=new {
            id="alpha",session_id="alpha",model_provider="openai",service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
        var context=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="turn",model="gpt-6.3-astra"}});
        Action<string,int> fill=(folder,mask)=>File.WriteAllLines(Path.Combine(folder,"log.jsonl"), new[]{header,context}.Concat(
            Enumerable.Range(1,6).Where(i=>(mask&(1<<(i-1)))!=0).Select(i=>Event(q.AddSeconds(i*61),30,i))),new UTF8Encoding(false));
        LocalUsage.SyncEvidence sparse=null;
        fill(sessions,33);
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:e=>sparse=e);
        // All pairs containing the same baseline and at least one final reading.
        // Either file may fill an arbitrary subset of the four intermediate holes.
        for(int a=1;a<64;a+=2) for(int b=1;b<64;b+=2) {
            if(((a|b)&32)==0)continue;
            fill(sessions,a);fill(archive,b);
            LocalUsage.SyncEvidence next=null;
            var scan=LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:e=>next=e);
            var rows=(List<long[]>)scan["buckets"];
            Check(rows.Sum(r=>r[2])==180 && rows.Sum(r=>r[3])==12 && rows.Sum(r=>r[6])==18 &&
                rows.Sum(r=>r[7])==Enumerable.Range(0,6).Count(i=>((a|b)&(1<<i))!=0),"Disjoint counters "+a+" "+b);
            Check(next.Covers(sparse.Checkpoint,q.AddDays(-90)),"Split checkpoint "+a+" "+b);
        }
    }
    static void PartialCopies() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        var dir=Path.Combine(baseRoot,"copies","logs");
        var a=Path.Combine(Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName,"one.jsonl");
        var b=Path.Combine(Directory.CreateDirectory(Path.Combine(dir,"archived_sessions")).FullName,"two.jsonl");
        var header=Json.Serialize(new {type="session_meta",timestamp=q.ToString("o"),payload=new {
            id="alpha",session_id="alpha",model_provider="openai",service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
        var context=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="turn",model="gpt-6.3-astra"}});
        Action<string,int,int> write=(path,mask,echo)=>{
            var lines=new List<string>{header,context};
            for(int i=1;i<=6;i++) {
                if((mask&(1<<i))!=0)lines.Add(Event(q.AddSeconds(i*60),30,i));
                if((echo&(1<<i))!=0)lines.Add(Event(q.AddSeconds(i*60+4),30,i));
            }
            File.WriteAllLines(path,lines,new UTF8Encoding(false));
        };
        LocalUsage.SyncEvidence before=null,after=null;
        write(a,14,0);write(b,0,0);
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>before=p);
        write(b,10,4);
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>after=p);
        Check(after.Checkpoint==before.Checkpoint,"Sparse copy with a delayed duplicate cannot add an event");
        // The old client could checkpoint both readings. Preserve that migration path.
        write(a,14,4);write(b,0,0);
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>after=p);
        write(a,10,4);
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>before=p);
        Check(after.Covers(after.Checkpoint+before.Checkpoint.Substring(32,32),q.AddDays(-90)),"Correct legacy double count from repeated snapshot evidence");
        write(a,30,0);write(b,0,0);
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>before=p);
        write(a,0,0);write(b,18,8);
        LocalUsage.SyncEvidence fragment=null;
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>fragment=p);
        write(a,30,0);
        LocalUsage.ReleaseIdle();
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>after=p);
        Check(after.Checkpoint==before.Checkpoint &&
            after.Covers(before.Checkpoint+fragment.Checkpoint.Substring(32,32),q.AddDays(-90)),
            "A stale overlapping A-C' charge can be removed when A-B-C and A-C' have different predecessors");
        // A new turn can re-emit the previous counters before its first real response.
        foreach (bool noLast in new[]{false,true})
        foreach (bool reverse in new[]{false,true})
        {
            string delayed=Event(q.AddSeconds(184),30,3);
            if (noLast) delayed=delayed.Replace("last_token_usage","missing");
            File.WriteAllLines(reverse?b:a,new[]{header,context,Event(q.AddSeconds(60),30,1),
                Event(q.AddSeconds(120),30,2),Event(q.AddSeconds(180),30,3),Event(q.AddSeconds(240),30,4)},new UTF8Encoding(false));
            File.WriteAllLines(reverse?a:b,new[]{header,context,Event(q.AddSeconds(60),30,1),
                context.Replace("\"turn\"","\"next\""),delayed,Event(q.AddSeconds(240),30,4)},new UTF8Encoding(false));
            LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>after=p);
            Check(after.Checkpoint==before.Checkpoint,"Cross-turn echoes conserve the full counter chain, including absent last usage");
        }
        Action<string,string,int> confirmed=(path,id,delay)=>{
            var at=q.AddSeconds(60+delay);
            var record=Json.Serialize(new {type="token_usage_record",timestamp=at.ToString("o"),payload=new {
                root_turn_id="turn",thread_id="alpha",response_id=id,model="gpt-6.3-astra",service_tier="default",
                usage=new {input_tokens=30,cached_input_tokens=2,cache_write_input_tokens=1,output_tokens=3,total_tokens=33}}});
            File.WriteAllLines(path,new[]{header,context,record,Event(at,30,1)},new UTF8Encoding(false));
        };
        confirmed(a,"one",0);confirmed(b,"two",4);
        LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA,capture:p=>after=p);
        Check(after.Checkpoint.Length==64,"Distinct confirmed responses cannot be collapsed by equal counters");
        var random=new Random(1703);
        for(int i=0;i<256;i++) {
            int main=random.Next(64)*2|66;
            int copy=random.Next(64)*2;
            int echo=random.Next(64)*2;
            foreach(bool keepEcho in new[]{true,false}) {
                write(i%2==0?a:b,main,keepEcho?main&echo:0);
                write(i%2==0?b:a,copy&~echo,copy&echo);
                var scan=LocalUsage.ReadSyncBuckets(dir,DateTimeOffset.UtcNow,keyA);
                var rows=(List<long[]>)scan["buckets"];
                Check(rows.Sum(r=>r[2])==180 && rows.Sum(r=>r[3])==12 && rows.Sum(r=>r[6])==18 &&
                    !((System.Collections.IEnumerable)scan["partialDays"]).Cast<object>().Any(),
                    "Independent starting points and shifted readings "+main+"/"+copy+"/"+echo+" keepEcho="+keepEcho);
            }
        }
    }
    static void BackfilledCounters() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        var a=q.AddSeconds(5); var b=q.AddMinutes(6); var c=q.AddMinutes(12); var d=q.AddMinutes(18);
        var utf=new UTF8Encoding(false);
        foreach(var test in new[]{"both","reversed","replace","prefix","tier","rewrite","same-time","model","echo","echo-archive","details","details-first","details-only"}) {
            var owner="fill-"+test; var reader=owner+"-reader";
            var dir=Path.Combine(baseRoot,owner,"logs");
            var sessions=Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName;
            var archive=Directory.CreateDirectory(Path.Combine(dir,"archived_sessions")).FullName;
            bool reversed=test=="reversed" || test=="details-first";
            var old=Path.Combine(reversed?archive:sessions,"a.jsonl");
            var full=Path.Combine(reversed?sessions:archive,"b.jsonl");
            var header=Json.Serialize(new {type="session_meta",timestamp=q.ToString("o"),payload=new {
                id="alpha",session_id="alpha",model_provider="openai",service_tier=test=="tier"?null:"default",
                account_scoped=true,creator_account_id="fixture-account-a"}});
            var context=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="turn",model="gpt-6.3-astra"}});
            var record=Json.Serialize(new {type="token_usage_record",timestamp=a.ToString("o"),payload=new {
                root_turn_id="turn",thread_id="alpha",response_id="one",model="gpt-6.3-astra",service_tier="fast",
                usage=new {input_tokens=30,cached_input_tokens=2,cache_write_input_tokens=1,output_tokens=3,total_tokens=33}}});
            var echo=Event(b.AddSeconds(15),30,2);
            File.WriteAllLines(old,test.StartsWith("echo")?new[]{header,context,Event(a,30,1),Event(b,30,2),echo,Event(c,30,3)}:
                test.StartsWith("details")?new[]{header,context,Event(a,30,1),Event(b,30,2),Event(c,30,3)}:
                test=="tier"?new[]{header,context,Event(a,30,1)}:
                new[]{header,context,Event(a,30,1),Event(c,30,3)},utf);
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            var code=Act(owner,"create_invite",new Map{{"label","Reader"}});
            Directory.CreateDirectory(Path.Combine(baseRoot,reader,"logs"));
            Act(reader,"join_invite",new Map{{"inviteCode",code["inviteCode"]}});
            Func<object[][]> rows=()=>((object[])new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA).Members.Single()["buckets"]).Cast<object[]>().ToArray();
            Func<long> total=()=>rows().Sum(r=>Convert.ToInt64(r[2])+Convert.ToInt64(r[6]));
            Check(total()==(test=="tier"?33:99),"Initial counters "+test);
            if(test=="rewrite" || test=="details-only") full=old;
            if(test=="replace" || test=="model") File.Delete(old);
            File.WriteAllLines(full,test=="tier"?new[]{header,context,record,Event(a,30,1)}:
                test.StartsWith("details")?new[]{header,context,Event(a,30,1),
                    record.Replace(a.ToString("o"),b.ToString("o")).Replace("6.3-astra","6.2-sol").Replace("fast","default"),
                    Event(b,30,2),Event(c,30,3)}:
                test=="model"?new[]{header,context,Event(a,30,1),context.Replace("6.3-astra","6.2-sol"),Event(b,30,2),Event(c,30,3)}:
                test.StartsWith("echo")?new[]{header,context,Event(a,30,1),echo,Event(c,30,3)}:
                test=="prefix"?new[]{header,context,Event(a,30,1),Event(b,30,2)}:
                new[]{header,context,Event(a,30,1),Event(test=="same-time"?c:b,30,2),Event(c,30,3)},utf);
            LocalUsage.ReleaseIdle();
            Act(owner,"sync_now"); Act(reader,"sync_now");
            Check(total()==(test=="tier"?33:99) && rows().Length==(test=="tier"?1:test=="same-time"?2:3) &&
                rows().Sum(r=>Convert.ToInt64(r[7]))==(test=="tier"?1:3),"Disjoint corrected counters "+test);
            if(test=="tier") Check(Convert.ToInt64(rows().Single()[8])==1,"Tier corrected from unknown to fast");
            if(test.StartsWith("details")){
                var peer=new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA).Members.Single();
                var slot=rows().Single(r=>Convert.ToInt64(r[0])==q.AddMinutes(5).ToUnixTimeSeconds());
                Check((string)((object[])peer["models"])[Convert.ToInt32(slot[1])]=="gpt-6.2-sol" &&
                    ((object[])peer["partialDays"]).Length==0,"A matched response corrects the context model on both devices "+test);
            }
            if(test=="echo"){File.Delete(full);full=old;}
            if(test=="prefix") File.AppendAllText(full,Event(c,30,3)+"\n",utf);
            if(old!=full && File.Exists(old)) File.Delete(old);
            File.AppendAllText(full,Event(d,30,test=="tier"?2:4)+"\n",utf);
            LocalUsage.ReleaseIdle();
            Act(owner,"sync_now"); Act(reader,"sync_now");
            Check(total()==(test=="tier"?66:132),"Archive rotation does not stall subsequent uploads "+test);
        }
    }
    static void EventIdentity() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1200);
        foreach(var test in new[]{"a","z","lost","identical"}) {
            var owner="proof-"+test;
            var reader=owner+"-reader";
            var folder=Directory.CreateDirectory(Path.Combine(baseRoot,owner,"logs","sessions")).FullName;
            Func<string,string,int,string> meta=(id,parent,m)=>Json.Serialize(new {type="session_meta",timestamp=q.AddSeconds(m).ToString("o"),
                payload=new {id=id,session_id=id,parent_thread_id=parent,source=parent==null?null:new {subagent="review"},
                    model_provider="openai",service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
            Func<int,string,string> setting=(m,t)=>Json.Serialize(new {type="event_msg",timestamp=q.AddSeconds(m).ToString("o"),
                payload=new {type="thread_settings_applied",thread_settings=new {model="gpt-6.3-astra",service_tier=t}}});
            var context=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="child-turn",model="gpt-6.3-astra"}});
            Action<string,string[]> log=(f,l)=>File.WriteAllLines(Path.Combine(folder,f+".jsonl"),l,new UTF8Encoding(false));
            var original=new[]{meta("child1","parent",-180),context,Event(q.AddSeconds(12),30,1)};
            log(test,original);
            log("b",new[]{meta("child2","parent",20),context,Event(q.AddSeconds(60),50,1)});
            log("p",new[]{meta("parent",null,-200),setting(-5,"priority"),setting(35,"default")});
            var edge=q.AddDays(90).AddSeconds(12);
            LocalUsage.SyncEvidence both=null, remaining=null;
            var wire=LocalUsage.ReadSyncBuckets(Path.Combine(baseRoot,owner,"logs"),edge,keyA,capture:e=>both=e);
            LocalUsage.ReadSyncBuckets(Path.Combine(baseRoot,owner,"logs"),edge.AddTicks(1),keyA,capture:e=>remaining=e);
            Check(!Json.Serialize(wire).Contains(both.Checkpoint) && !remaining.Covers(both.Checkpoint,q.AddSeconds(12)) &&
                remaining.Covers(both.Checkpoint,q.AddSeconds(12).AddTicks(1)),"Only the expired event leaves local protection at 90 days");
            var adminId=owner+"-admin";
            Directory.CreateDirectory(Path.Combine(baseRoot,adminId,"logs"));
            Act(adminId,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            Action replace=()=>{
                var code=Act(adminId,"create_invite",new Map{{"label","Device"}});
                Act(owner,"join_invite",new Map{{"inviteCode",code["inviteCode"]}});
            };
            replace();
            Act(owner,"leave_group");
            replace();
            var invite=Act(adminId,"create_invite",new Map{{"label","Reader"}});
            Directory.CreateDirectory(Path.Combine(baseRoot,reader,"logs"));
            Act(reader,"join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
            Func<object[][]> rows=()=>new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA).Members
                .SelectMany(m=>((object[])m["buckets"]).Cast<object[]>()).ToArray();
            Check(rows().Length==2 && rows().Sum(r=>Convert.ToInt64(r[7]))==2,"Two distinct original events");
            var sent=uploads;
            if(test=="lost" || test=="identical") {
                log(test,new[]{meta("child3","parent",-180),context,test=="lost"?Event(q.AddSeconds(100),40,1):original[2]});
                LocalUsage.ReleaseIdle();
                Act(owner,"sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
                Check(uploads==sent,"An unrelated event cannot cover a lost one, even with identical totals");
                log(test,original);
            }
            log("p",new[]{meta("parent",null,-200),setting(-5,"priority"),setting(3,"ultrafast"),setting(35,"default"),setting(55,"ultrafast")});
            LocalUsage.ReleaseIdle();
            failNextUpload=true;
            Act(owner,"sync_now",error:"SYNC_NETWORK_ERROR");
            Act(owner,"sync_now");Act(reader,"sync_now");
            var row=rows().Single();
            Check(Convert.ToInt64(row[8])==2 && Convert.ToInt64(row[2])+Convert.ToInt64(row[6])==86 &&
                Convert.ToInt64(row[7])==2,"Tier corrections follow event identities independently of log order");
            Act(owner,"leave_group"); replace(); Act(reader,"sync_now");
            var view=new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA);
            Check(view.Complete && view.Members.Length==2 && rows().Length==1,"Third join uses the corrected successor snapshot");
        }
    }
    static void ReinstallWithoutLeaving() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1200);
        const string owner="directOwner", device="directMember";
        Logs(owner,"gpt-6-astra",20,q);
        Logs(device,"gpt-6-sol",30,q);
        Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        Func<string,Map> invite=label=>new Map{{"action","join_invite"},{"inviteCode",Act(owner,"create_invite",new Map{{"label",label}})["inviteCode"]}};
        var unused=invite("Aborted");
        failJoinRead=true;
        Act(device,"join_invite",unused,error:"SYNC_NETWORK_ERROR");
        var first=invite("First");
        Act(device,"join_invite",first);
        Action verify=()=>{
            Act(owner,"sync_now");
            Act(owner,"list_members");
            Group(owner,"gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
            Check(new UsageSync.PeerView(Path.Combine(baseRoot,owner),keyA).Complete,
                "Interrupted validation never becomes a missing contributor");
        };
        verify();
        var second=invite("Second");
        int i=0;
        foreach(var code in new[]{second,second,invite("Third")}) {
            var root=Path.Combine(baseRoot,device+"fresh"+(++i));
            var joined=UsageSync.Handle(root,Path.Combine(baseRoot,device,"logs"),keyA,code,()=>true);
            Check((bool)joined["ok"] && joined["lastError"]==null,"Direct reinstall with same or different invitation "+i);
            verify();
        }
    }
    static void InterruptedJoinReads() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1200);
        foreach(bool beforeClaim in new[]{false,true}) {
            string owner=beforeClaim?"ro2":"ro1", device=beforeClaim?"rm2":"rm1";
            Logs(owner,"gpt-6-astra",20,q);
            Logs(device,"gpt-6-sol",30,q);
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            Func<string,Map> invite=label=>new Map{{"inviteCode",Act(owner,"create_invite",new Map{{"label",label}})["inviteCode"]}};
            Act(device,"join_invite",invite("Old"));
            Act(device,"leave_group");
            var next=invite("New");
            int sent=uploads;
            failNextRead=!beforeClaim;
            failJoinRead=beforeClaim;
            var error=Act(device,"join_invite",next,error:"SYNC_NETWORK_ERROR");
            Check(!(bool)error["configured"] && !(bool)Act(device,"status")["configured"] && uploads==sent,
                "An unacknowledged invitation is never exposed as joined");
            // New install root, same Windows profile and Codex sessions. No local config or cache.
            var fresh=Path.Combine(baseRoot,device+"new");
            var joined=UsageSync.Handle(fresh,Path.Combine(baseRoot,device,"logs"),keyA,next,()=>true);
            Check((bool)joined["ok"] && (bool)joined["configured"] && joined["lastError"]==null && uploads==sent+1,
                "The local handoff survives a reinstall before either join GET reaches the relay");
            Act(owner,"sync_now");
            Group(owner,"gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
            Check(new UsageSync.PeerView(Path.Combine(baseRoot,owner),keyA).Complete,"No duplicate member or incomplete training after retry");
        }
    }
    static void SameInviteHandoff() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1200);
        foreach(string mode in new[]{"before","after","restore"}) {
            var owner="ho"+mode[0];
            var device="hm"+mode[0];
            var logs=Path.Combine(baseRoot,device,"logs");
            Logs(owner,"gpt-6-astra",20,q);
            Logs(device,"gpt-6-sol",30,q);
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            Func<string,Map> invite=label=>new Map{{"action","join_invite"},{"inviteCode",Act(owner,"create_invite",new Map{{"label",label}})["inviteCode"]}};
            var first=invite("First");
            Act(device,"join_invite",first);
            int expected=112;
            if(mode=="restore") {
                // Same Windows profile and logs, two install roots. An older
                // installation writes a newer snapshot before the new one leaves.
                var fresh=Path.Combine(baseRoot,device+"2");
                var rejoined=UsageSync.Handle(fresh,logs,keyA,first,()=>true);
                Check((bool)rejoined["ok"] && rejoined["lastError"]==null,"Reinstalled with original invitation");
                File.AppendAllText(Path.Combine(logs,"sessions","PRIVATE-FILENAME.jsonl"),Event(q.AddSeconds(106),30,3)+"\n");
                LocalUsage.ReleaseIdle();
                Act(device,"sync_now");
                Check((bool)UsageSync.Handle(fresh,logs,keyA,new Map{{"action","leave_group"}},()=>true)["ok"],"Leave fresh install");
                var joined=UsageSync.Handle(fresh,logs,keyA,invite("Next"),()=>true);
                Check((bool)joined["ok"] && joined["lastError"]==null,"Replaced after restoring old configuration");
                expected+=33;
            } else {
                Act(device,"leave_group");
                failNextUpload=mode=="before";
                loseUploadReply=mode=="after";
                var joined=Act(device,"join_invite",first);
                Check((bool)joined["configured"] && object.Equals(joined["lastError"],"SYNC_NETWORK_ERROR") &&
                    !failNextUpload && !loseUploadReply,"Interrupted same-code rejoin "+mode);
                Act(device,"leave_group");
                Act(device,"join_invite",invite("Next"));
            }
            Act(owner,"sync_now");
            var combined=(Map)((Map)Interval(owner,q,q.AddMinutes(5))["group"])["combined"];
            var total=((IEnumerable<Map>)combined["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]));
            var view=new UsageSync.PeerView(Path.Combine(baseRoot,owner),keyA);
            Check(total==expected && !(bool)combined["partial"] && view.Complete && view.Members.Length==1,
                "Same invitation counted once "+mode+" expected "+expected+" got "+total);
        }
    }
    static void HeldRejoin() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        foreach(var mode in new[]{"same","switch","lost","retry","revoked"}) {
            var owner="go"+mode.Length+mode[1];
            var device="gu"+mode.Length+mode[1];
            var home=Path.Combine(baseRoot,device);
            var logs=Path.Combine(home,"logs");
            Logs(owner,"gpt-6-astra",20,q);
            Logs(device,"gpt-6-sol",30,q);
            var f=Path.Combine(logs,"sessions","PRIVATE-FILENAME.jsonl");
            var old=Path.Combine(logs,"archived_sessions","older.jsonl");
            var at=q.AddDays(-7);
            var metadata=File.ReadAllLines(f).Take(2).Select(s=>s.Replace("PRIVATE-","HISTORY-"));
            var history=metadata.Concat(new[]{Event(at,30,1),Event(at.AddSeconds(10),30,2)}).ToArray();
            File.WriteAllLines(old,history,new UTF8Encoding(false));
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            Func<string,Map> invite=label=>new Map{{"inviteCode",Act(owner,"create_invite",new Map{{"label",label}})["inviteCode"]}};
            var first=invite("Original");
            var memberId=Act(device,"join_invite",first)["memberId"];
            Action<int,bool> verify=(count,held)=>{
                Act(owner,"sync_now");
                var view=new UsageSync.PeerView(Path.Combine(baseRoot,owner),keyA);
                var member=view.Members.Single();
                var rows=((object[])member["buckets"]).Cast<object[]>().ToArray();
                Check(rows.Sum(r=>Convert.ToInt64(r[2])+Convert.ToInt64(r[6]))==count*33 &&
                    ((object[])member["partialDays"]).Length==(held?1:0) && Cache(device).ContainsKey("heldDays")==held,
                    "Rejoin keeps frozen slots once and advances new work "+mode+" "+count);
            };
            verify(4,false);
            File.Delete(old);
            File.AppendAllText(f,Event(q.AddMinutes(6),30,3)+"\n");
            LocalUsage.ReleaseIdle();
            Act(device,"sync_now");
            verify(5,true);
            Act(device,"leave_group");
            File.AppendAllText(f,Event(q.AddMinutes(12),30,4)+"\n");
            LocalUsage.ReleaseIdle();
            if(mode=="revoked") {
                Act(owner,"revoke_member",new Map{{"memberId",memberId}});
                Act(device,"join_invite",invite("Fresh"));
                verify(4,false);
                continue;
            }
            loseUploadReply=mode=="lost" || mode=="retry";
            var joined=Act(device,"join_invite",mode=="retry" || mode=="switch" ? invite("Second") : first);
            if(mode=="lost" || mode=="retry") {
                Check(!loseUploadReply && object.Equals(joined["lastError"],"SYNC_NETWORK_ERROR"),"Dropped handoff acknowledgement");
                if(mode=="lost") {
                    Act(device,"leave_group");
                    joined=Act(device,"join_invite",invite("Third"));
                } else joined=Act(device,"sync_now");
            }
            Check(joined["lastError"]==null,"Archived usage survives rejoining "+mode+": "+joined["lastError"]);
            verify(6,true);
            File.AppendAllText(f,Event(q.AddMinutes(18),30,5)+"\n");
            LocalUsage.ReleaseIdle();
            Act(device,"sync_now");
            verify(7,true);
            File.WriteAllLines(old,history,new UTF8Encoding(false));
            LocalUsage.ReleaseIdle();
            Act(device,"sync_now");
            verify(7,false);
        }
    }
    static void InterruptedReinstall() {
        HeldRejoin();
        SameInviteHandoff();
        ReinstallWithoutLeaving();
        InterruptedJoinReads();
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1200);
        Logs("originalOwner","gpt-6-astra",20,q);
        Logs("before","gpt-6-sol",30,q);
        Logs("after","gpt-6-sol",30,q);
        Act("originalOwner","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        Func<string,Map> invite=label=>Act("originalOwner","create_invite",new Map{{"label",label}});
        Func<string,Map,Map> join=(device,i)=>Act(device,"join_invite",new Map{{"inviteCode",i["inviteCode"]}});
        join("before",invite("Original"));
        Act("before","leave_group");
        var second=invite("Second");
        failNextUpload=true;
        Check(object.Equals(join("before",second)["lastError"],"SYNC_NETWORK_ERROR"),"First replacement upload interrupted");
        int sent=uploads;
        if(legacyRelay) {
            var rejected=Act("after","join_invite",new Map{{"inviteCode",second["inviteCode"]}},error:"SYNC_AUTH_FAILED");
            Check(!(bool)rejected["configured"] && uploads==sent,"A relay without recovery data cannot authorize duplicate usage");
            Act("before","sync_now");
        } else {
            join("after",second);
            Check(uploads==sent+1,"A clean reinstall recovers the original commitment");
        }
        Act("originalOwner","sync_now");
        Group("originalOwner","gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
        Check(new UsageSync.PeerView(Path.Combine(baseRoot,"originalOwner"),keyA).Complete,"Restored group can train again");
    }
    static void RestoredOwnerQuote() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        Logs("quoteMaster","gpt-6-astra",20,q);
        Logs("quoteBackup","gpt-6-astra",20,q);
        Act("quoteMaster","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        Act("quoteMaster","sync_now");
        var backup=Path.Combine(baseRoot,"quoteBackup");
        Directory.CreateDirectory(Path.Combine(backup,"sync-cache"));
        foreach (var file in new[]{"sync-config.json",Path.Combine("sync-cache",account+".json")})
            File.Copy(Path.Combine(baseRoot,"quoteMaster",file),Path.Combine(backup,file));
        var config=new UsageSync.PeerView(backup,keyA).ConfigData;
        var prior=Cache("quoteBackup");
        Check(!Object.Equals(prior["conditionalWrites"],true) && prior.ContainsKey("scanBinding"),"Legacy fixture must have an acknowledged snapshot");
        File.AppendAllText(Path.Combine(baseRoot,"quoteMaster","logs","sessions","PRIVATE-FILENAME.jsonl"),Event(q.AddSeconds(106),20,3)+"\n");
        LocalUsage.ReleaseIdle();
        Act("quoteMaster","sync_now");
        var newer=Cache("quoteMaster");
        Check(!Object.Equals(newer["lastUploadHash"],prior["lastUploadHash"]),"Original client has a newer usage snapshot");
        ReferencePlans.Write(backup,keyA,"pro200");
        var quote=new Map { ["group"]=config["groupId"],["account"]=account,["plan"]="pro200",
            ["reset"]=q.AddDays(1).ToUnixTimeSeconds(),["days"]=new[]{new Map {
                ["from"]=q.ToUnixTimeSeconds(), ["to"]=q.AddHours(1).ToUnixTimeSeconds(), ["status"]="ok",
                ["basis"]="cycle", ["referenceKind"]="current", ["apiModels"]=new Map{{"gpt-6-astra",1234}} }} };
        UsageSync.SaveConfig(backup,account,config,quote);
        int sent=uploads;
        Act("quoteBackup","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Check(uploads==sent && !Cache("quoteBackup").ContainsKey("sentRates"),"A quote-only upload on a legacy relay must not replace newer usage");
        Act("quoteMaster","sync_now");
        Check(uploads==sent && Object.Equals(Cache("quoteMaster")["lastUploadHash"],newer["lastUploadHash"]),
            "The original client still owns its latest acknowledged snapshot");
    }
    static void RecoverySequences() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        Logs("chainOwner","gpt-6-astra",20,q);
        Logs("chainUser","gpt-6-sol",30,q);
        Act("chainOwner","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        Func<string,Map> invite=label=>Act("chainOwner","create_invite",new Map{{"label",label}});
        Func<string,Map,Map> join=(device,i)=>Act(device,"join_invite",new Map{{"inviteCode",i["inviteCode"]}});
        bool conflict=false;
        Action<string,long> verify=(device,n)=>{
            Act(device,"sync_now");
            var combined=(Map)((Map)Interval(device,q,q.AddMinutes(5))["group"])["combined"];
            var view=new UsageSync.PeerView(Path.Combine(baseRoot,device),keyA);
            Check(((IEnumerable<Map>)combined["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]))==n &&
                !(bool)combined["partial"] && view.Complete==!conflict,
                "Consistent verified group total "+n+" on "+device);
            if (conflict) Check(((Map)view.CacheData["presence"]).Values.Cast<Map>().Any(p=>
                p.ContainsKey("syncError") && object.Equals(p["syncError"],legacyRelay?"HISTORY":"CONFLICT")),
                "A stale installation blocks new calibration but preserves the verified interval");
        };
        var first=invite("First");
        join("chainUser",first);
        Logs("restoredOld","gpt-6-sol",30,q);
        Directory.CreateDirectory(Path.Combine(baseRoot,"restoredOld","sync-cache"));
        foreach (var path in new[]{"sync-config.json",Path.Combine("sync-cache",account+".json")})
            File.Copy(Path.Combine(baseRoot,"chainUser",path),Path.Combine(baseRoot,"restoredOld",path));
        Act("chainUser","leave_group");
        var second=invite("Second");
        join("chainUser",second);
        verify("chainOwner",112);
        Logs("badInvite","gpt-6-sol",30,q);
        int before=uploads;
        foreach (string d in new[]{"badInvite","restoredOld"})
            File.AppendAllText(Path.Combine(baseRoot,d,"logs","sessions","PRIVATE-FILENAME.jsonl"),Event(q.AddSeconds(106),30,3)+"\n");
        LocalUsage.ReleaseIdle();
        var refused=Act("badInvite","join_invite",new Map{{"inviteCode",first["inviteCode"]}},error:"SYNC_AUTH_FAILED");
        Act("restoredOld","sync_now",error:"SYNC_AUTH_FAILED");
        Check(uploads==before && !(bool)refused["configured"] && !new UsageSync.PeerView(Path.Combine(baseRoot,"restoredOld"),keyA).Complete,
            "Retired invitation and restored config cannot revive a superseded member");
        verify("chainOwner",112);
        Logs("clean","gpt-6-sol",30,q);
        var current=join("clean",second);
        verify("clean",112);
        Directory.CreateDirectory(Path.Combine(baseRoot,"newPeer","logs"));
        join("newPeer",invite("Peer"));
        verify("newPeer",112);
        // The old installation still has an older copy of the same invitation.
        var file=Path.Combine(baseRoot,"clean","logs","sessions","PRIVATE-FILENAME.jsonl");
        File.AppendAllText(file,Event(q.AddSeconds(106),30,3)+"\n");
        LocalUsage.ReleaseIdle();
        verify("clean",145);
        Act("chainUser","update_settings",new Map{{"nickname","Renamed"}});
        int sent=uploads;
        Act("chainUser","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Check(uploads==sent+(legacyRelay?0:1),"Legacy checks before writing, upgraded relay rejects stale revision atomically");
        Act("chainUser","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        conflict=true;
        verify("chainOwner",145);
        verify("newPeer",145);
        conflict=false;
        File.AppendAllText(Path.Combine(baseRoot,"chainUser","logs","sessions","PRIVATE-FILENAME.jsonl"),Event(q.AddSeconds(106),30,3)+"\n");
        LocalUsage.ReleaseIdle();
        verify("chainUser",145);
        verify("newPeer",145);
        Act("chainOwner","revoke_member",new Map{{"memberId",current["memberId"]}});
        verify("chainOwner",46);
        verify("newPeer",46);
    }
    static void ArchiveRecovery() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        Logs("richer","gpt-6-sol",30,q);
        var dir=Path.Combine(baseRoot,"richer","logs");
        var pf=Path.Combine(dir,"sessions","PRIVATE-FILENAME.jsonl");
        var af=Path.Combine(dir,"archived_sessions","PRIVATE-FILENAME.jsonl");
        var richer=File.ReadAllLines(af);
        File.WriteAllLines(pf,richer.Select(s=>s.Replace("\"model\":\"gpt-6-sol\"","\"missing\":true")),new UTF8Encoding(false));
        File.WriteAllText(af,"");
        LocalUsage.ReleaseIdle();
        Act("richer","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        var i=Act("richer","create_invite",new Map{{"label","Observer"}});
        Directory.CreateDirectory(Path.Combine(baseRoot,"observer","logs"));
        Act("observer","join_invite",new Map{{"inviteCode",i["inviteCode"]}});
        Func<Map> remote=()=>new UsageSync.PeerView(Path.Combine(baseRoot,"observer"),keyA).Members.Single();
        Check(object.Equals(((object[])remote()["models"]).Single(),"unknown"),"Model initially missing");
        File.WriteAllLines(af,richer,new UTF8Encoding(false));
        LocalUsage.ReleaseIdle();
        Act("richer","sync_now");
        Act("observer","sync_now");
        Check(object.Equals(((object[])remote()["models"]).Single(),"gpt-6-sol"),"Archive enrichment updates the model without increasing tokens");
        File.AppendAllText(pf,Event(q.AddSeconds(106),30,3)+"\n");
        LocalUsage.ReleaseIdle();
        Act("richer","sync_now");
        Act("observer","sync_now");
        Check(((object[])remote()["buckets"]).Cast<object[]>().Sum(b=>Convert.ToInt64(b[7]))==3,"New usage after enrichment still arrives");
        File.WriteAllLines(pf,richer,new UTF8Encoding(false));
        LocalUsage.ReleaseIdle();
        Act("richer","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Act("observer","sync_now");
        Check(((object[])remote()["buckets"]).Cast<object[]>().Sum(b=>Convert.ToInt64(b[7]))==3,"Known events cannot cover a lost unknown event");
        var home=Path.Combine(baseRoot,"richer");
        Func<string> error=()=>UsageSync.Handle(home,dir,keyA,new Map{{"action","status"}},()=>true)["lastError"] as string;
        failNextRead=true;
        using(var timer=UsageSync.StartScheduler(home,dir,keyA,()=>true,initialGraceMs:30,testIntervalMs:400,idle:true)){
            Check(SpinWait.SpinUntil(()=>error()=="SYNC_NETWORK_ERROR",5000),"Temporary network failure");
            Check(SpinWait.SpinUntil(()=>error()=="LOCAL_USAGE_UNAVAILABLE",5000),"Idle heartbeat restores the unresolved local error");
        }
        var total=(Map)((Map)Interval("richer",q,q.AddMinutes(5))["group"])["combined"];
        Check((bool)total["partial"] && !new UsageSync.PeerView(home,keyA).Complete,"Heartbeat cannot certify a truncated scan");
        File.AppendAllText(pf,Event(q.AddSeconds(106),30,3)+"\n");
        LocalUsage.ReleaseIdle();
        Act("richer","sync_now");
        Check(error()==null && new UsageSync.PeerView(home,keyA).Complete,"Only a verified scan restores completeness");
    }
    static void HeldPartitions() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        var old=q.AddDays(-7);
        var utf=new UTF8Encoding(false);
        var meta=Json.Serialize(new {type="session_meta",payload=new {id="alpha",session_id="alpha",model_provider="openai",
            service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
        var ctx=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="turn",model="gpt-6.3-astra"}});
        var random=new Random(1703);
        foreach(int lost in new[]{1,2,5}) {
            var owner="split"+lost;
            var reader=owner+"R";
            var dir=Path.Combine(baseRoot,owner,"logs");
            var f=Path.Combine(Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName,"main.jsonl");
            var other=Path.Combine(dir,"sessions","live.jsonl");
            var g=Path.Combine(Directory.CreateDirectory(Path.Combine(dir,"archived_sessions")).FullName,"gone.jsonl");
            var original=new[]{meta.Replace("alpha","beta"),ctx,Event(old.AddMinutes(lost*5).AddSeconds(20),30,1)};
            File.WriteAllLines(g,original,utf);
            File.WriteAllLines(other,new[]{meta.Replace("alpha","gamma"),ctx,Event(q.AddSeconds(1),30,1)},utf);
            Action<int> write=mask=>File.WriteAllLines(f,new[]{meta,ctx}.Concat(Enumerable.Range(0,6)
                .Where(i=>(mask&(1<<i))!=0).Select(i=>Event(old.AddMinutes(i*5).AddSeconds(5),30,i+1))),utf);
            write(33);
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            var inv=Act(owner,"create_invite",new Map{{"label","Reader"}});
            Directory.CreateDirectory(Path.Combine(baseRoot,reader,"logs"));
            Act(reader,"join_invite",new Map{{"inviteCode",inv["inviteCode"]}});
            File.Delete(g);
            File.AppendAllText(other,Event(q.AddMinutes(6),30,2)+"\n");
            Action<int> verify=mask=>{
                write(mask);
                LocalUsage.ReleaseIdle();
                Act(owner,"sync_now"); Act(reader,"sync_now");
                foreach(var device in new[]{owner,reader}) {
                    var interval=Interval(device,old,old.AddMinutes(30));
                    var combined=(Map)((Map)interval["group"])["combined"];
                    long sum=((IEnumerable<Map>)combined["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]));
                    Check(sum==231,"Conservation "+device+" mask="+mask+" sum="+sum);
                    if(device==owner) Check(((IEnumerable<Map>)((Map)interval["local"])["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]))==sum,
                        "Local and shared history agree");
                }
            };
            verify(33);verify(63);
            for(int pass=0;pass<8;pass++) verify(random.Next(64)|33);
            if (lost==1)
            {
                // Upgrade a partially restored archive. Both copies changed the
                // middle counter, and the legacy checkpoint has no stream ids.
                verify(41);
                var prior=Cache(owner);
                prior.Remove("eventChains");
                var priorRoot=Path.Combine(baseRoot,owner);
                owner+="Upgrade";
                var nextRoot=Directory.CreateDirectory(Path.Combine(baseRoot,owner)).FullName;
                File.Copy(Path.Combine(priorRoot,"sync-config.json"),Path.Combine(nextRoot,"sync-config.json"));
                var folder=Directory.CreateDirectory(Path.Combine(nextRoot,"sync-cache")).FullName;
                File.WriteAllText(Path.Combine(folder,account+".json"),Json.Serialize(prior),utf);
                dir=Directory.CreateDirectory(Path.Combine(nextRoot,"logs","sessions")).FullName;
                File.Copy(other,Path.Combine(dir,"live.jsonl"));
                f=Path.Combine(dir,"main.jsonl");
                g=Path.Combine(dir,"gone.jsonl");
                verify(37);
            }
            File.WriteAllLines(g,original,utf);
            verify(63);
            Check(!Cache(owner).ContainsKey("heldDays"),"All previously held slots are released");
        }
    }
    static void HistoricalGaps() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        var old=q.AddDays(-7);
        var dir=Path.Combine(baseRoot,"gap","logs");
        var current=Path.Combine(Directory.CreateDirectory(Path.Combine(dir,"sessions")).FullName,"a.jsonl");
        var archive=Path.Combine(Directory.CreateDirectory(Path.Combine(dir,"archived_sessions")).FullName,"b.jsonl");
        var meta=Json.Serialize(new {type="session_meta",payload=new {id="alpha",session_id="alpha",model_provider="openai",
            service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
        var ctx=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="turn",model="gpt-6.3-astra"}});
        var a=Event(q,30,1);var b=Event(q.AddMinutes(6),30,2);var c=Event(q.AddMinutes(12),30,3);
        var d=Event(q.AddMinutes(18),30,4);var e=Event(q.AddMinutes(23),30,5);
        var utf=new UTF8Encoding(false);
        File.WriteAllLines(current,new[]{meta,ctx,a,b,c},utf);
        var history=new[]{meta.Replace("alpha","beta"),ctx,Event(old,30,1),Event(old.AddSeconds(12),30,2)};
        File.WriteAllLines(archive,history,utf);
        Act("gap","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        var inv=Act("gap","create_invite",new Map{{"label","Reader"}});
        Directory.CreateDirectory(Path.Combine(baseRoot,"gapReader","logs"));
        Act("gapReader","join_invite",new Map{{"inviteCode",inv["inviteCode"]}});
        Action<int,bool> verify=(count,held)=>{
            LocalUsage.ReleaseIdle();
            Act("gap","sync_now"); Act("gapReader","sync_now");
            var peer=new UsageSync.PeerView(Path.Combine(baseRoot,"gapReader"),keyA).Members.Single();
            var rows=((object[])peer["buckets"]).Cast<object[]>().ToArray();
            Check(rows.Sum(r=>Convert.ToInt64(r[7]))==count && rows.Sum(r=>Convert.ToInt64(r[2])+Convert.ToInt64(r[6]))==count*33,
                "Missing archive preserves verified history and advances independent slots");
            Check(((object[])peer["partialDays"]).SequenceEqual(held?new object[]{old.ToString("yyyy-MM-dd")}:new object[0]) &&
                Cache("gap").ContainsKey("heldDays")==held,"Only the unverified day is excluded until restoration");
            Check(((object[])peer["models"]).Contains("gpt-6.2-sol")== (count>5),"Known model correction reaches the reader");
        };
        verify(5,false);
        File.WriteAllLines(current,new[]{meta,ctx,a,ctx.Replace("6.3-astra","6.2-sol"),b,c,d},utf);
        verify(6,false);
        File.Delete(archive);
        File.AppendAllText(current,e+"\n");
        verify(7,true);
        Func<int,bool> remoteGap=offset=>(bool)((Map)((Map)Interval("gapReader",old.AddSeconds(offset),old.AddSeconds(offset+300))["group"])["combined"])["partial"];
        Check(remoteGap(0) && !remoteGap(300),"A held archive affects only its own remote slot");
        Func<int,int,Map> local=(start,stop)=>(Map)Interval("gap",old.AddSeconds(start),old.AddSeconds(stop))["local"];
        var clipped=local(1,240);
        Check((bool)clipped["partial"] && (int)clipped["eventCount"]==0 &&
            (bool)((IEnumerable<Map>)clipped["daily"]).Single()["partial"],
            "A cut through a saved slot cannot claim zero or include out-of-range tokens");
        Check(!(bool)local(300,600)["partial"],"A non-overlapping slot stays complete");
        Check((int)local(0,300)["eventCount"]==0 && (bool)local(-60,0)["partial"],
            "Saved readings on an exact boundary follow the same (start,end] rule as live logs");
        var complete=local(-1,12);
        Check((bool)complete["partial"] && (int)complete["eventCount"]==2,
            "A short interval containing both saved readings retains the whole total");
        Act("gap","update_settings",new Map{{"enabled",false}});
        var paused=Interval("gap",old.AddMinutes(-1),old.AddMinutes(5));
        Check(!paused.ContainsKey("group") && (bool)((Map)paused["local"])["partial"] &&
            (int)((Map)paused["local"])["eventCount"]==2 &&
            new UsageSync.PeerView(Path.Combine(baseRoot,"gap"),keyA).Members.Length==0,
            "Pausing sharing keeps recovered local history without peer data");
        Act("gap","update_settings",new Map{{"enabled",true}});
        Check((int)local(-1,300)["eventCount"]==2,"Resuming does not double the local archive");
        var sent=uploads;
        verify(7,true);
        Check(uploads==sent,"An unresolved gap cannot cause repeated uploads");
        int beforeIdle=requests;
        Check(!UsageSync.FlushBeforeIdle(Path.Combine(baseRoot,"gap"),dir,keyA,DateTimeOffset.MinValue,()=>true,true)
            && requests==beforeIdle,"An unchanged archived gap needs no idle network request");
        Act("gap","update_settings",new Map{{"enabled",false}});
        File.WriteAllLines(archive,history.Take(3),utf);
        LocalUsage.ReleaseIdle();
        var known=local(-1,5);
        Check((int)known["eventCount"]==1 && !(bool)known["partial"] && (int)local(-1,300)["eventCount"]==2,
            "A verified minute survives a gap elsewhere in the slot without doubling the full slot");
        File.WriteAllLines(archive,history.Concat(new[]{Event(old.AddMinutes(2),30,3)}),utf);
        LocalUsage.ReleaseIdle();
        var restored=local(-1,300);
        Check((int)restored["eventCount"]==3 && !(bool)restored["partial"] && requests==beforeIdle,
            "Restored files and new readings are visible offline before resuming sharing");
        Act("gap","update_settings",new Map{{"enabled",true}});
        File.WriteAllLines(archive,history.Take(3),utf);
        verify(7,true);
        File.WriteAllLines(archive,history,utf);
        verify(7,false);
        var orphan=Path.Combine(dir,"sessions","older.jsonl");
        File.WriteAllLines(orphan,new[]{Json.Serialize(new {type="session_meta",payload=new {id="orphan",session_id="orphan",model_provider="openai"}}),
            ctx.Replace("\"turn\"","\"orphanTurn\""),Event(old.AddSeconds(30),70,1)},utf);
        LocalUsage.ReleaseIdle();
        Act("gap","sync_now"); Act("gapReader","sync_now");
        var quality=(Map)Cache("gap")["usageQuality"];
        Check(Convert.ToInt64(quality["accountEvents"])==1 && Convert.ToInt64(quality["accountTokens"])==73 &&
            remoteGap(0) && !remoteGap(300),"Unattributed tokens are diagnosed locally and only their remote slot is incomplete");
    }
    static void MovedArchive() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        var old=q.AddDays(-7);
        var root=Path.Combine(baseRoot,"moved","logs");
        var f=Path.Combine(Directory.CreateDirectory(Path.Combine(root,"sessions")).FullName,"live.jsonl");
        var g=Path.Combine(Directory.CreateDirectory(Path.Combine(root,"archived_sessions")).FullName,"copy.jsonl");
        var header=Json.Serialize(new {type="session_meta",timestamp=old.ToString("o"),payload=new {
            id="alpha",session_id="alpha",model_provider="openai",service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
        var ctx=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="turn",model="gpt-6.3-astra"}});
        var a=Event(old.AddSeconds(5),30,1); var b=Event(old.AddMinutes(6),30,2);
        var later=Event(old.AddMinutes(12),30,2); var c=Event(old.AddMinutes(18),30,3);
        var utf=new UTF8Encoding(false);
        File.WriteAllLines(f,new[]{header,ctx,a,b,c},utf);
        Act("moved","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        var code=Act("moved","create_invite",new Map{{"label","Reader"}});
        Directory.CreateDirectory(Path.Combine(baseRoot,"movedR","logs"));
        Act("movedR","join_invite",new Map{{"inviteCode",code["inviteCode"]}});
        File.Delete(f);
        foreach(bool restored in new[]{false,true}) {
            File.WriteAllLines(g,restored?new[]{header,ctx,a,b,later,c}:new[]{header,ctx,a,later,c},utf);
            File.AppendAllText(g,Event(q,30,4)+"\n");
            LocalUsage.ReleaseIdle();
            Act("moved","sync_now"); Act("movedR","sync_now");
            foreach(var device in new[]{"moved","movedR"}) {
                var interval=Interval(device,old,old.AddMinutes(25));
                var total=(Map)((Map)interval["group"])["combined"];
                Check(((IEnumerable<Map>)total["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]))==99,
                    "Moving one reading across slots must not inflate "+device);
                if(device=="moved") Check((int)((Map)interval["local"])["eventCount"]==3,"Count three local events");
                var live=(Map)((Map)Interval(device,q.AddMinutes(-1),q.AddMinutes(5))["group"])["combined"];
                Check((long)live["eventCount"]==1,"New work beyond the common endpoint still advances");
            }
        }
        Check(!Cache("moved").ContainsKey("heldDays"),"Both copies verify the restored timeline");
        // No common reading follows the shifted tail. A real next request must
        // still reach the other device, without counting that tail twice.
        File.WriteAllLines(g,new[]{header,ctx,a,b,c,Event(q.AddMinutes(6),30,4),Event(q.AddMinutes(12),30,5)},utf);
        LocalUsage.ReleaseIdle();
        Act("moved","sync_now"); Act("movedR","sync_now");
        var all=(Map)((Map)Interval("movedR",old,q.AddMinutes(15))["group"])["combined"];
        Check((long)all["eventCount"]==5,"A moved tail cannot block new usage on the same stream");
        // The latest reading is a shifted copy, but a different stream added
        // a verified request between the original tail and its new timestamp.
        var extra=Path.Combine(root,"sessions","other.jsonl");
        File.WriteAllLines(extra,new[]{header.Replace("alpha","independent"),ctx,Event(q.AddMinutes(18),40,1)},utf);
        File.WriteAllLines(g,new[]{header,ctx,a,b,c,Event(q.AddMinutes(6),30,4),Event(q.AddMinutes(24),30,5)},utf);
        foreach (var step in new[]{"shifted","retry","restored"}) {
            if(step=="restored")
                File.WriteAllLines(g,new[]{header,ctx,a,b,c,Event(q,30,4),Event(q.AddMinutes(12),30,5)},utf);
            LocalUsage.ReleaseIdle();
            var sent=uploads;
            Act("moved","sync_now"); Act("movedR","sync_now");
            var view=(Map)((Map)Interval("movedR",old,q.AddMinutes(29))["group"])["combined"];
            Check((long)view["eventCount"]==6 && ((IEnumerable<Map>)view["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]))==208,
                "Only independent usage passes an unresolved tail "+step);
            Check(Cache("moved").ContainsKey("heldDays")==(step!="restored") && (step!="retry" || uploads==sent),
                "Preserve the shifted tail until restored without repeated writes "+step);
        }
    }
    static void ArchiveContinuity() {
        var now=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-1800);
        var q=now.AddDays(-7);
        var utf=new UTF8Encoding(false);
        var header=Json.Serialize(new {type="session_meta",timestamp=q.ToString("o"),payload=new {
            id="alpha",session_id="alpha",model_provider="openai",service_tier="default",account_scoped=true,creator_account_id="fixture-account-a"}});
        var context=Json.Serialize(new {type="turn_context",payload=new {root_turn_id="turn",model="gpt-6.3-astra"}});
        foreach(string mode in new[]{"legacy","missing","sequence","packed","precision","offset"}) {
            var owner="continue-"+mode; var reader=owner+"-reader";
            string format=mode=="precision"?"yyyy-MM-dd'T'HH:mm:ss.ffffff'Z'":mode=="offset"?"yyyy-MM-dd'T'HH:mm:ss.fffzzz":"o";
            Func<DateTimeOffset,int,string> row=(t,n)=>Event(t,30,n).Replace(t.ToString("o"),t.ToString(format,CultureInfo.InvariantCulture));
            bool sequence=mode=="sequence" || mode=="packed";
            var a=row(q.AddSeconds(5),1); var b=row(q.AddMinutes(mode=="packed"?1:6),2);
            var moved=row(q.AddMinutes(12),2); var c=row(q.AddMinutes(18),3);
            if(mode=="packed") c=row(q.AddMinutes(2),3);
            var d=row(q.AddMinutes(23),4);
            var home=Path.Combine(baseRoot,owner);
            var f=Path.Combine(Directory.CreateDirectory(Path.Combine(home,"logs","sessions")).FullName,"main.jsonl");
            File.WriteAllLines(f,mode=="legacy" || sequence?new[]{header,context,a,b,c}:new[]{header,context,a,b},utf);
            // The destination of a moved reading was already occupied by another thread.
            var other=new[]{header.Replace("alpha","beta"),context,row(q.AddMinutes(13),1)};
            if (mode=="legacy") File.WriteAllLines(Path.Combine(home,"logs","sessions","other.jsonl"),other,utf);
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
            var inv=Act(owner,"create_invite",new Map{{"label","Reader"}});
            Directory.CreateDirectory(Path.Combine(baseRoot,reader,"logs"));
            Act(reader,"join_invite",new Map{{"inviteCode",inv["inviteCode"]}});
            File.Delete(f);
            if(mode=="legacy") {
                var prior=Cache(owner);
                prior.Remove("eventChains");
                owner+="Upgrade";
                var next=Directory.CreateDirectory(Path.Combine(baseRoot,owner)).FullName;
                File.Copy(Path.Combine(home,"sync-config.json"),Path.Combine(next,"sync-config.json"));
                home=next;
                var folder=Directory.CreateDirectory(Path.Combine(home,"sync-cache")).FullName;
                File.WriteAllText(Path.Combine(folder,account+".json"),Json.Serialize(prior),utf);
                var live=Path.Combine(Directory.CreateDirectory(Path.Combine(home,"logs","sessions")).FullName,"live.jsonl");
                File.WriteAllLines(live,other.Concat(new[]{row(now,2)}),utf);
                Act(owner,"sync_now");
                Check(Cache(owner).ContainsKey("heldDays"),"Legacy upgrade retains the missing archive");
            }
            var g=Path.Combine(Directory.CreateDirectory(Path.Combine(home,"logs","archived_sessions")).FullName,"copy.jsonl");
            File.WriteAllLines(g,mode=="legacy"?new[]{header,context,a,moved,c}:
                sequence?new[]{header,context,a,d,row(now,5)}:
                mode=="missing"?new[]{header,context,a,c,row(now,4)}:new[]{header,context,a,moved,row(now,3)},utf);
            Action<int> verify=n=>{
                LocalUsage.ReleaseIdle();
                Act(owner,"sync_now"); Act(reader,"sync_now");
                foreach(var device in new[]{owner,reader}) {
                    var total=(Map)((Map)Interval(device,q,now.AddMinutes(20))["group"])["combined"];
                    long actual=((IEnumerable<Map>)total["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]));
                    Check(actual==n*33,"Archive "+mode+" "+device+" expected "+n*33+" got "+actual);
                }
            };
            int count=mode=="legacy" || sequence?5:mode=="missing"?4:3;
            verify(count);
            int sent=uploads;
            verify(count);
            Check(uploads==sent,"No duplicate upload after archive recovery "+mode);
            File.AppendAllText(g,row(now.AddMinutes(6),mode=="legacy"?4:count+1)+"\n");
            verify(count+1);
            if(sequence) {
                File.WriteAllLines(g,new[]{header,context,a,b,c,d,row(now,5),row(now.AddMinutes(6),6)},utf);
                verify(6);
            }
            if(mode=="missing") {
                File.WriteAllLines(g,new[]{header,context,a,b,c,row(now,4),row(now.AddMinutes(6),5)},utf);
                verify(5);
            }
        }
    }
    static void IncompleteSnapshots() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        Logs("OX","gpt-6-astra",20,q);
        Logs("UY","gpt-6-sol",30,q);
        Act("OX","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        Func<string,Map> invite=label=>Act("OX","create_invite",new Map{{"label",label}});
        Func<string,Map,Map> join=(device,i)=>Act(device,"join_invite",new Map{{"inviteCode",i["inviteCode"]}});
        Action verify=()=>{Act("OX","sync_now");Group("OX","gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));};
        var first=invite("Original");
        join("UY",first);
        verify();
        int sent=uploads;
        var files=new[]{"sessions","archived_sessions"}.Select(d=>Path.Combine(baseRoot,"UY","logs",d,"PRIVATE-FILENAME.jsonl")).ToArray();
        var lines=File.ReadAllLines(files[0]);
        Action<IEnumerable<string>> rewrite=rows=>{
            foreach(var file in files) File.WriteAllLines(file,rows,new UTF8Encoding(false));
            LocalUsage.ReleaseIdle();
        };
        rewrite(lines.Take(4));
        Act("UY","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Check(uploads==sent && !new UsageSync.PeerView(Path.Combine(baseRoot,"UY"),keyA).Complete,"A surviving event cannot conceal a lost event in the same bucket");
        verify();
        rewrite(lines.Take(3).Concat(new[]{Event(q.AddSeconds(11),10,1),Event(q.AddSeconds(51),10,2)}));
        Act("UY","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        verify();
        Directory.CreateDirectory(Path.Combine(baseRoot,"reinstalled","logs"));
        Check(object.Equals(join("reinstalled",first)["lastError"],"LOCAL_USAGE_UNAVAILABLE"),"Reused invitation with no local cache must check the previous slot");
        verify();
        Act("UY","leave_group");
        Check(object.Equals(join("UY",first)["lastError"],"LOCAL_USAGE_UNAVAILABLE"),"A failed reuse keeps the original commitment");
        Act("UY","leave_group");
        var interrupted=invite("Interrupted");
        var pending=join("UY",interrupted);
        Check(object.Equals(pending["lastError"],"LOCAL_USAGE_UNAVAILABLE"),"A partial rejoin cannot supersede a full snapshot");
        Act("OX","sync_now");
        // On a relay without a receipt channel a new invitation is not
        // activated until its first PUT. The previous contributor stays live.
        Check(new UsageSync.PeerView(Path.Combine(baseRoot,"OX"),keyA).Complete==noReceipts,
            "Only an acknowledged pending slot blocks training before its first PUT");
        Act("UY","leave_group");
        rewrite(lines);
        var interruptedPut=invite("Disconnected");
        failNextUpload=true;
        Check(object.Equals(join("UY",interruptedPut)["lastError"],"SYNC_NETWORK_ERROR"),"First PUT failed after preflight");
        Act("UY","leave_group");
        var final=join("UY",invite("Restored"));
        verify();
        foreach(var id in new[]{"OX","UY"})
            Check(new UsageSync.PeerView(Path.Combine(baseRoot,id),keyA).Complete,"Verified abandoned joins no longer block "+id);
        Logs("stalePending","gpt-6-sol",30,q);
        sent=uploads;
        foreach(var stale in new[]{interrupted,interruptedPut})
        {
            var rejected=Act("stalePending","join_invite",new Map{{"inviteCode",stale["inviteCode"]}},error:"SYNC_AUTH_FAILED");
            Check(!(bool)rejected["configured"] && uploads==sent,"An abandoned join cannot rotate its pending tag on reinstall");
        }
        verify();
        Directory.CreateDirectory(Path.Combine(baseRoot,"newReader","logs"));
        join("newReader",invite("Reader"));
        Check(new UsageSync.PeerView(Path.Combine(baseRoot,"newReader"),keyA).Complete,"A new reader can verify the retired empty slot");
        Act("OX","revoke_member",new Map{{"memberId",final["memberId"]}});
        Act("newReader","sync_now");
        Check(new UsageSync.PeerView(Path.Combine(baseRoot,"newReader"),keyA).Complete,"Revocation removes verified pending predecessors");
    }
    static void LongRejoinHistory() {
        var q=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        Logs("ownerL","gpt-6-astra",20,q);
        Logs("userL","gpt-6-sol",30,q);
        Act("ownerL","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","Owner"}});
        object prior=null;
        for(int i=0;i<=33;i++) {
            if(i>0) Act("userL","leave_group");
            var invitation=Act("ownerL","create_invite",new Map{{"label","Member "+i}});
            var current=Act("userL","join_invite",new Map{{"inviteCode",invitation["inviteCode"]}});
            if(i>0 && i<33) Act("ownerL","revoke_member",new Map{{"memberId",prior}});
            prior=current["memberId"];
        }
        Act("ownerL","sync_now");
        Group("ownerL","gpt-6-astra","gpt-6-sol",46,66,q,q.AddMinutes(5));
        var cfg=(Map)((Map)Stored("userL","sync-config.json")["accounts"])[account];
        Check(((Map)cfg["retired"]).Count==1,"Only the remaining prior slot needs a proof after 33 re-joins");
    }
    static void MemberChanges(string root) {
        const string model="gpt-6.3-astra";
        var key=AccountFingerprint("roster-history");
        var first=new DateTimeOffset(new DateTime(2026,12,12,9,0,0,DateTimeKind.Local));
        var reset=first.AddDays(7).ToUnixTimeSeconds();
        var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
        var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,2000d}}},{"status","ok"}};
        int step=10;
        bool split=false;
        string correction=null;
        string amendment=null;
        bool shortHistory=false;
        int dayCount=3;
        Func<bool,DateTimeOffset,Map> fit=(joined,now)=>{
            var b=new LocalUsage.Billing();
            var rows=new List<UsageSync.Charge>();
            var buckets=new List<object>();
            var partial=new HashSet<string>();
            for(int i=0;i<dayCount;i++) {
                var at=first.AddDays(i).AddHours(1);
                if(at>now) break;
                if(i==1 && amendment=="precap")
                    b.Observe(at.AddMinutes(-2),step*i,reset,at.AddHours(2).ToUnixTimeSeconds());
                int shortState=shortHistory && i==0 ? -1 : 0;
                b.Observe(at.AddMinutes(-1),step*i,reset,shortState);
                if(i==1 && (correction=="segment" || correction=="opening"))
                    b.SegmentStarts.Add(at.AddMinutes(correction=="segment"?2:-1).UtcTicks);
                else if(i==1 && correction!=null && correction!="lunch" && correction!="paid") {
                    var tick=at.AddMinutes(2);
                    b.Observe(tick,step*i+1,reset,correction=="short"?at.AddHours(3).ToUnixTimeSeconds():correction=="verified"?-1:0);
                    if(correction=="conflict") b.ObserveLimit(tick,true);
                }
                if(i==dayCount-1 && (amendment=="dip" || amendment=="spike"))
                    b.Observe(at.AddMinutes(2),amendment=="dip"?step*i-1:step*(i+1)+5,reset,0);
                b.Observe(at.AddMinutes(6),step*(i+1),reset,shortState);
                rows.Add(new UsageSync.Charge(at.AddMinutes(1).UtcTicks,model,step*1250000,0,0,0,0));
                if(i==dayCount-1 && amendment!=null) {
                    if(amendment=="partial") partial.Add(at.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                    else if(amendment=="paid") b.ObservePaid(at.ToUnixTimeSeconds(),at.AddMinutes(5).ToUnixTimeSeconds());
                    else if(amendment=="over" || amendment=="within" || amendment=="model" || amendment=="missing")
                        rows.Add(new UsageSync.Charge(at.AddMinutes(2).UtcTicks,amendment=="model"?"gpt-6.2-astra":model,
                        amendment=="over"?22000000:amendment=="within"?500000:3000000,0,0,0,0,writeKnown:amendment!="missing"));
                }
                buckets.Add(new object[]{at.ToUnixTimeSeconds(),0,step*1250000,0,0,1,0,1,0});
            }
            var peer=new Map{{"memberId","peer"},{"v",3},{"updatedAt",now.ToUnixTimeSeconds()},{"relayUpdatedAt",now.ToUniversalTime().ToString("o")},
                {"phases",new string('0',buckets.Count)},{"partialDays",new object[0]},{"models",new object[]{model}},{"buckets",buckets.ToArray()}};
            var afternoon=first.AddDays(2).AddHours(6);
            int used=buckets.Count*step;
            if(split && now>afternoon) {
                if(correction=="lunch" || correction=="paid") {
                    var paid=afternoon.AddMinutes(correction=="lunch"?-180:1);
                    b.ObservePaid(paid.ToUnixTimeSeconds(),paid.AddMinutes(5).ToUnixTimeSeconds());
                }
                b.Observe(afternoon,used,reset,0);
                used+=step;
                b.Observe(afternoon.AddMinutes(6),used,reset,0);
                rows.Add(new UsageSync.Charge(afternoon.AddMinutes(1).UtcTicks,model,step==10?35000000:5000000,0,0,0,0));
            }
            b.Observe(now,used,reset,0);
            var samples=b.Points;
            var official=samples.ToList();
            var last=first.AddDays(dayCount-1).AddHours(1);
            // Log samples cannot replace missing or revised official readings.
            if(amendment=="absent") official.RemoveAll(p=>p.UtcTicks>=last.AddMinutes(-1).UtcTicks && p.UtcTicks<=last.AddMinutes(6).UtcTicks);
            if(amendment=="truncated") official.RemoveAll(p=>p.UtcTicks>last.UtcTicks);
            if(amendment=="revision") {
                var index=official.FindIndex(p=>p.UtcTicks==last.AddMinutes(6).UtcTicks);
                var revised=official[index];
                revised.Used-=5;
                official[index]=revised;
            }
            var peers=joined?new List<Map>{peer}:new List<Map>();
            if(amendment=="edge") {
                // 10:05–10:10 crosses the 10:06 endpoint. The original cost was 200.
                peers.Add(new Map(peer) { ["memberId"]="third", ["phases"]="0",
                    ["buckets"]=new object[]{new object[]{last.AddMinutes(5).ToUnixTimeSeconds(),0,50000000,0,0,1,0,1,0}} });
            }
            b.Resolve(first,now);
            var result=UsageSync.ApplyCycle(root,key,source,cycle,now,now,now,samples,b,rows,peers.ToArray(),true,partial,official);
            return (Map)result["rollingEvidence"];
        };
        Action<bool,int> verify=(joined,day)=>{
            var estimate=(Map)fit(joined,first.AddDays(day))[model];
            Check((int)estimate["days"]==6-day && Math.Abs((double)estimate["weekly"]-2000)<1e-8,
                "Removal must not reprice settled days with only half the charges: "+joined+" "+day+" "+estimate["weekly"]);
        };
        verify(true,3);
        var cache=new Map{{"peers",new[]{new Map{{"memberId","peer"}}}}};
        UsageSync.ReplacePeers(root,B64(Convert.FromBase64String(key)),cache,new Map[0],first.AddDays(3));
        verify(false,3);
        verify(false,4);
        var path=Path.Combine(root,"account-calibration",B64(Convert.FromBase64String(key)),"pro200","rolling-v1.json");
        var days=(object[])((Map)Json.DeserializeObject(File.ReadAllText(path)))["Days"];
        Check(days.Length==3 && days.Cast<Map>().All(d=>Convert.ToDouble(d["Cost"])==200),
            "The ledger retains all three verified days after the rolling window moves");
        // Removing a member who has no further usage must match keeping them online.
        split=true;
        foreach(int pp in new[]{10,2}) {
            step=pp;
            Map expected=null;
            foreach(bool remove in new[]{false,true}) {
                key=AccountFingerprint("split-roster-"+step+"-"+remove);
                var day=first.AddDays(2);
                fit(true,day);
                fit(true,day.AddHours(3));
                var id=B64(Convert.FromBase64String(key));
                if(remove) UsageSync.ReplacePeers(root,id,new Map{{"peers",new[]{new Map{{"memberId","peer"}}}}},new Map[0],day.AddHours(4));
                fit(!remove,day.AddHours(7));
                var evidence=fit(!remove,day.AddDays(1));
                Check(evidence.ContainsKey(model) && (double)((Map)evidence[model])["points"]==4*step,
                    "Both parts of a roster-change day count once toward the fit: "+step+"/"+remove);
                if(!remove) expected=evidence;
                else Check(Json.Serialize(expected)==Json.Serialize(evidence),"A silent member cannot change the daily fit or reliability");
                var file=Path.Combine(root,"account-calibration",id,"pro200","rolling-v1.json");
                var ledger=(Map)Json.DeserializeObject(File.ReadAllText(file));
                Check(((object[])ledger["Days"]).Length==4,"Keep the four separate intervals on disk with either roster");
                if(step==10) {
                    var score=(Map)((Map)ledger["Comparison"])[model];
                    Check(Convert.ToDouble(score["points"])==20 && (int)score["pairedDays"]==1,
                        "Both scored parts share one daily vote");
                }
            }
        }
        // A late correction must veto the same evidence even if a peer has left.
        step=10;
        foreach(string mode in new[]{"ok","short","conflict","verified","segment","opening","lunch","paid"}) {
            split=mode=="verified" || mode=="lunch" || mode=="paid";
            Map control=null;
            foreach(bool remove in new[]{false,true}) {
                key=AccountFingerprint("late-roster-"+mode+"-"+remove);
                var day=first.AddDays(3);
                correction=mode=="verified"?mode:null;
                if(split) fit(true,day.AddDays(-1));
                var before=fit(true,day);
                var id=B64(Convert.FromBase64String(key));
                if(remove) UsageSync.ReplacePeers(root,id,new Map{{"peers",new[]{new Map{{"memberId","peer"}}}}},new Map[0],day);
                if(split) {
                    // Force a reload of the saved training and validation intervals.
                    var original=key;
                    key=AccountFingerprint("roster-cache-swap");
                    fit(true,day);
                    key=original;
                }
                correction=mode;
                var pinned=fit(!remove,day.AddMinutes(7));
                Check(before.ContainsKey(model) && Json.Serialize(pinned)==Json.Serialize(before),
                    "A late correction preserves today's pin: "+mode+"/"+remove);
                var next=fit(!remove,day.AddDays(1));
                var file=Path.Combine(root,"account-calibration",id,"pro200","rolling-v1.json");
                var ledger=(Map)Json.DeserializeObject(File.ReadAllText(file));
                var saved=(object[])ledger["Days"];
                if(split) {
                    var score=(Map)((Map)ledger["Comparison"])[model];
                    Check(Convert.ToDouble(score["points"])==(mode=="paid"?10:20) && (int)score["pairedDays"]==1,
                        "Late evidence changes only the scored interval it intersects: "+mode+"/"+remove);
                }
                if(!remove) control=next;
                int intervals=mode=="short"?1:mode=="conflict" || mode=="segment"?2:split && mode!="paid"?4:3;
                Check(saved.Length==intervals && next.ContainsKey(model)==(mode!="short") &&
                    Json.Serialize(next)==Json.Serialize(control),
                    "Late coverage checks agree for retained and recomputed days: "+mode+"/"+remove+" days="+saved.Length);
            }
        }
        // Frozen observations must tolerate lost contributors, but never train or
        // score against contradictory corrections. Withdrawal restores both.
        split=false;
        correction=null;
        foreach(int count in new[]{2,3}) foreach(var mode in new[]{"over","missing","model","partial","paid","within","dip","spike","revision","absent","truncated","edge"}) {
            dayCount=count;
            key=AccountFingerprint("veto-"+count+"-"+mode);
            var at=first.AddDays(count);
            var id=B64(Convert.FromBase64String(key));
            var file=Path.Combine(root,"account-calibration",id,"pro200","rolling-v1.json");
            if(count==3) fit(true,at.AddDays(-1)); // save prediction before scoring the third day
            var pin=fit(true,at);
            UsageSync.ReplacePeers(root,id,new Map{{"peers",new[]{new Map{{"memberId","peer"}}}}},new Map[0],at);
            if(mode=="revision" || mode=="absent" || mode=="truncated") {
                amendment="paid";
                fit(false,at.AddMinutes(1));
            }
            amendment=mode;
            Check(Json.Serialize(fit(false,at.AddMinutes(7)))==Json.Serialize(pin),"A posterior correction cannot rewrite the forecast");
            var ledger=(Map)Json.DeserializeObject(File.ReadAllText(file));
            bool valid=mode=="within";
            Check(((object[])ledger["Days"]).Length==(valid?count:count-1) &&
                ((Map)ledger["Comparison"]).ContainsKey(model)==(count==3 && valid),"Deactivate invalid frozen work and scores "+mode+"/"+count);
            if(count==2)
                Check(fit(false,at.AddDays(1)).ContainsKey(model)==valid,"A suspended day cannot supply the second calibration day "+mode);
            amendment=null;
            var original=key;
            key=AccountFingerprint("veto-cache-swap");
            fit(true,at);
            key=original;
            var recovered=fit(false,at.AddDays(1).AddMinutes(1));
            ledger=(Map)Json.DeserializeObject(File.ReadAllText(file));
            Check(recovered.ContainsKey(model) && ((object[])ledger["Days"]).Length==count &&
                ((Map)ledger["Comparison"]).ContainsKey(model)==(count==3),"Withdrawn correction restores training and scores after reload "+mode+"/"+count);
        }
        // The late five-hour cap starts before the opening reading but covers the run.
        shortHistory=true;
        dayCount=2;
        foreach(bool remove in new[]{false,true}) {
            key=AccountFingerprint("late-cap-"+remove);
            var at=first.AddDays(2);
            var id=B64(Convert.FromBase64String(key));
            var file=Path.Combine(root,"account-calibration",id,"pro200","rolling-v1.json");
            Check(fit(true,at).ContainsKey(model),"Both runs were originally eligible");
            if(remove) {
                UsageSync.ReplacePeers(root,id,new Map{{"peers",new[]{new Map{{"memberId","peer"}}}}},new Map[0],at);
                // Legacy ledgers recorded that the original scan had checked billing.
                var ledger=(Map)Json.DeserializeObject(File.ReadAllText(file));
                foreach(Map d in (object[])ledger["Days"]) d["CheckedPhases"]=true;
                File.WriteAllText(file,Json.Serialize(ledger));
                var original=key;
                key=AccountFingerprint("cap-cache-swap");
                fit(true,at);
                key=original;
            }
            amendment="precap";
            Check(!fit(!remove,at.AddDays(1)).ContainsKey(model),"A cap before the opening vetoes the next fit: "+remove);
            if(remove) {
                amendment="paid";
                fit(false,at.AddDays(1).AddMinutes(1));
                amendment="precap";
                fit(false,at.AddDays(1).AddMinutes(2));
                Check(((object[])((Map)Json.DeserializeObject(File.ReadAllText(file)))["SuspendedDays"]).Length==1,
                    "An unresolved prior cap cannot revive a suspended run");
            }
            amendment=null;
            Check(fit(!remove,at.AddDays(1).AddMinutes(3)).ContainsKey(model),"Withdrawing the cap restores both runs: "+remove);
        }
        // The first surviving sample need not be the natural weekly start.
        // After rollover a real mid-week reset still separates two same-day runs.
        foreach(string label in new[]{"roster-closed","roster-reset","roster-frozen","roster-live"}) {
            bool live=label=="roster-live";
            bool midReset=label=="roster-reset", frozen=live || label=="roster-frozen";
            var today=first.AddDays(6).AddHours(3);
            var start=today.AddDays(live?-3:-5);
            var deadline=today.AddDays(live?2:-2).ToUnixTimeSeconds();
            var home=Path.Combine(root,label);
            var logs=Path.Combine(home,"logs");
            var sessions=Directory.CreateDirectory(Path.Combine(logs,"sessions")).FullName;
            var lines=new List<string>{
                Json.Serialize(new {type="session_meta",payload=new {id=label,creator_account_id="fixture-account-a",account_scoped=true,model_provider="openai",service_tier="default"}}),
                Json.Serialize(new {type="turn_context",payload=new {model=model}})};
            int n=0;
            foreach(var at in new[]{start,start.AddDays(1),start.AddDays(2),start.AddDays(2).AddHours(5)}) {
                int opening=midReset && n==3 ? 0 : 2*n;
                Sample(label,at,opening,deadline);
                Func<int,object> tokens=i=>new {input_tokens=500000*i,cached_input_tokens=0,cache_write_input_tokens=0,
                    output_tokens=0,reasoning_output_tokens=0,total_tokens=500000*i};
                lines.Add(Json.Serialize(new {type="event_msg",timestamp=at.AddMinutes(4).ToString("o"),payload=new {
                    type="token_count",info=new {total_token_usage=tokens(++n),last_token_usage=tokens(1)},rate_limits=new {plan_type="pro"}}}));
                Sample(label,at.AddMinutes(5),opening+2,deadline);
            }
            var currentReset=live?deadline:today.AddDays(5).ToUnixTimeSeconds();
            Sample(label,today.AddMinutes(-5),live?8:1,currentReset);
            Sample(label,today,live?8:2,currentReset);
            File.WriteAllLines(Path.Combine(sessions,"events.jsonl"),lines,new UTF8Encoding(false));
            LocalUsage.Prewarm(logs);
            var view=new UsageSync.PeerView(home,keyA);
            Func<DateTimeOffset,Map> read=at=>{
                var shown=UsageSync.IntervalReference(home,logs,keyA,source,view,at,at,at);
                if (view.ConfigData!=null) return shown;
                Check(Object.Equals(shown["estimateMode"],"modeldial") && ((Map)shown["rollingEvidence"]).Count==0 &&
                    Convert.ToDouble(((Map)shown["apiModels"])[model])==2000,
                    "Solo Pro preserves the displayed price across roster changes");
                return UsageSync.BackgroundForecast(at);
            };
            read(start.AddDays(2).AddHours(frozen?5:0).AddMinutes(10));
            UsageSync.ReplacePeers(home,account,new Map{{"peers",new[]{new Map{{"memberId","peer"}}}}},new Map[0],start.AddDays(2).AddHours(frozen?5.5:3));
            read(start.AddDays(2).AddHours(6));
            var evidence=(Map)read(today)["rollingEvidence"];
            Check(midReset ? !evidence.ContainsKey(model) :
                evidence.ContainsKey(model) && (double)((Map)evidence[model])["points"]==8 && (int)((Map)evidence[model])["days"]==3,
                "Only matching closed cycles combine across a roster change: "+midReset);
            var history=Directory.GetDirectories(Path.Combine(home,"account-usage-history")).Single();
            var ledgerPath=Path.Combine(home,"account-calibration",account,"pro200","rolling-v1.json");
            Func<int> suspended=()=>((object[])((Map)Json.DeserializeObject(File.ReadAllText(ledgerPath)))["SuspendedDays"]).Length;
            var next=today.AddDays(1);
            Sample(label,next,live?8:2,currentReset);
            if (live) {
                var file=Path.Combine(history,start.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)+".jsonl");
                var saved=File.ReadAllBytes(file);
                File.Delete(file);
                Check(!((Map)read(next)["rollingEvidence"]).ContainsKey(model) && suspended()==1,
                    "A missing first day in the live cycle cannot supply frozen training");
                read(next.AddMinutes(1));
                Check(suspended()==1,"Live coverage is rechecked even when the archive scan is skipped");
                File.WriteAllBytes(file,saved);
                Check(((Map)read(next.AddMinutes(2))["rollingEvidence"]).ContainsKey(model) && suspended()==0,
                    "Restoring the first official day revalidates the live cycle");
                continue;
            }
            if (frozen) {
                var file=Path.Combine(history,start.AddDays(1).UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)+".jsonl");
                var saved=File.ReadAllText(file);
                File.WriteAllText(file,saved.Replace("\"used\":4","\"used\":1"));
                Check(!((Map)read(next)["rollingEvidence"]).ContainsKey(model) && suspended()==4,
                    "A backwards counter invalidates the frozen cycle before the next forecast");
                read(next.AddMinutes(1));
                Check(suspended()==4,"Skipping an unchanged scan cannot revive invalid history");
                File.WriteAllText(file,saved+"bad-line\n");
                read(next.AddMinutes(2));
                Check(suspended()==1,"An unreadable UTC day only suspends the affected frozen run");
                File.WriteAllText(file,saved);
                var restored=(Map)read(next.AddMinutes(3))["rollingEvidence"];
                Check(suspended()==0 && restored.ContainsKey(model) && (double)((Map)restored[model])["points"]==8,
                    "Restored official readings revalidate the original frozen work");
                continue;
            }
            // A late idle day moves the first reading back without changing any work.
            Sample(label+"-late",start.AddDays(-1),0,deadline);
            var late=Directory.GetFiles(Path.Combine(root,label+"-late","account-usage-history"),"????-??-??.jsonl",SearchOption.AllDirectories).Single();
            File.Copy(late,Path.Combine(history,Path.GetFileName(late)));
            var updated=(Map)read(next)["rollingEvidence"];
            Check(midReset ? !updated.ContainsKey(model) :
                updated.ContainsKey(model) && (double)((Map)updated[model])["points"]==8 && (int)((Map)updated[model])["days"]==3 &&
                (double)((Map)updated[model])["weekly"]==(double)((Map)evidence[model])["weekly"],
                "Backfilling an earlier idle day preserves the fit and the true reset boundary: "+midReset);
            if (!midReset) {
                var day=start.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                var missing=Path.Combine(history,day+".jsonl");
                var bytes=File.ReadAllBytes(missing);
                File.Delete(missing);
                File.Delete(Path.Combine(history,Path.GetFileName(late)));
                var cfg=new Map{{"enabled",true},{"groupId","archive"},{"memberId","self"}};
                File.WriteAllText(Path.Combine(home,"sync-config.json"),Json.Serialize(new {version=1,accounts=new Map{{account,cfg}}}));
                var store=Directory.CreateDirectory(Path.Combine(home,"sync-cache")).FullName;
                File.WriteAllText(Path.Combine(store,account+".json"),Json.Serialize(new {groupId="archive",memberId="self",
                    heldDays=new[]{day},etag="stable",lastSyncAt=next.ToString("o")}));
                view=new UsageSync.PeerView(home,keyA);
                read(next.AddMinutes(1));
                Check(suspended()==1,"A held day is suspended even without the matching official file");
                File.WriteAllBytes(missing,bytes);
                read(next.AddMinutes(2));
                Check(suspended()==1,"Restoring only the official file cannot clear a usage gap");
                view.CacheData.Remove("heldDays");
                read(next.AddMinutes(3));
                Check(suspended()==0,"Restored usage revalidates the closed interval even with unchanged peer ETag");
            }
        }
    }
    static void PaidSync() {
        var start=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300-900);
        var reset=start.AddDays(1).ToUnixTimeSeconds();
        var dir=Directory.CreateDirectory(Path.Combine(baseRoot,"paid-owner","logs","sessions")).FullName;
        Directory.CreateDirectory(Path.Combine(baseRoot,"paid-reader","logs","sessions"));
        var events=new List<string>{Json.Serialize(new {type="session_meta",payload=new {
            creator_account_id="fixture-account-a",account_scoped=true,id="paid",model_provider="openai",service_tier="default"}})};
        for(int i=0;i<4;i++) events.Add(Json.Serialize(new {type="event_msg",timestamp=start.AddMinutes(i*4).ToString("o"),
            payload=new {type="token_count",info=(object)null,rate_limits=new {limit_id="codex",plan_type="pro",
            credits=new {balance=9876.5-i,has_credits=true,unlimited=false},
            secondary=new {used_percent=100,window_minutes=10080,resets_at=reset}}}}));
        for(int i=0;i<4;i++) events.Insert(i+1,Json.Serialize(new {type="event_msg",timestamp=start.AddDays(-21).AddMinutes(i*4).ToString("o"),
            payload=new {type="token_count",info=(object)null,rate_limits=new {limit_id="codex",plan_type="pro",
            credits=new {balance=9999.5-i,has_credits=true,unlimited=false},
            secondary=new {used_percent=100,window_minutes=10080,resets_at=reset-21*86400}}}}));
        events.Insert(5,Json.Serialize(new {type="turn_context",payload=new {root_turn_id="paid-turn",model="gpt-6.3-astra"}}));
        events.Insert(7,Event(start.AddMinutes(1),100,1));
        events.Insert(9,Event(start.AddSeconds(250),100,2));
        File.WriteAllLines(Path.Combine(dir,"paid.jsonl"),events,new UTF8Encoding(false));
        var owner=Path.Combine(baseRoot,"paid-owner");
        Sample("paid-owner",start.AddDays(-15),50,start.AddDays(-13).ToUnixTimeSeconds());
        var saved=Directory.GetDirectories(Path.Combine(owner,"account-usage-history")).Single();
        File.AppendAllText(Path.Combine(saved,start.AddDays(-15).UtcDateTime.ToString("yyyy-MM-dd")+".jsonl"),"bad-line\n");
        Act("paid-owner","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","owner"}});
        var invite=Act("paid-owner","create_invite",new Map{{"label","reader"}});
        Act("paid-owner","sync_now");
        Act("paid-reader","join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
        Act("paid-reader","sync_now");
        var peer=(Map)((object[])Cache("paid-reader")["peers"]).Single();
        Check(peer.ContainsKey("paidRanges") && !Json.Serialize(peer).Contains("balance") && !Json.Serialize(peer).Contains("9876.5"),
            "Signed paid ranges arrive through the relay without raw balances");
        Check(((object[])peer["paidRanges"]).Cast<object[]>().Any(r=>
            Convert.ToInt64(r[0])==start.AddDays(-21).AddMinutes(4).ToUnixTimeSeconds() &&
            Convert.ToInt64(r[1])==start.AddDays(-21).AddMinutes(12).ToUnixTimeSeconds()) &&
            !Json.Serialize(peer).Contains("9999.5"),"A 21-day old confirmed debit reaches another device without balance disclosure");
        Check(((object[])peer["priorGaps"]).Length==1 && (bool)Act("paid-reader","status")["billingOmitted"] &&
            (bool)Act("paid-owner","status")["billingOmitted"],"A damaged earlier day is signaled on both clients without suppressing other days");
        Check((string)peer["phases"]=="12" && ((object[])peer["buckets"]).Length==2,
            "One UTC bucket splits into paid and unknown entries before encryption");
        var empty=new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}};
        var detached=new LocalUsage.Billing();
        foreach(var name in new[]{"included","credits","unknown"}) detached.Summary[name]=new Map[0];
        var paidView=new UsageSync.PeerView(Path.Combine(baseRoot,"paid-reader"),keyA);
        Func<DateTimeOffset,DateTimeOffset,Map> other=(from,to)=>((IEnumerable<Map>)
            UsageSync.BuildGroupPayload(paidView.ConfigData,paidView.CacheData,
                empty,from,to,billing:detached)["members"]).Single(m=>!(bool)m["isLocal"]);
        var shown=other(start,start.AddMinutes(5));
        var charges=(Map)shown["billing"];
        Check((string)shown["billingSource"]=="sender" && (long)shown["eventCount"]==2 &&
            (long)((Map[])charges["credits"]).Single()["totalTokens"]==103 && (long)((Map[])charges["unknown"]).Single()["totalTokens"]==103,
            "A reader with no local evidence preserves the sender's split in the same bucket");
        var prefix=other(start,start.AddMinutes(2));
        var suffix=other(start.AddMinutes(2),start.AddMinutes(5));
        Check((long)prefix["boundaryIncludedTokens"]==206 && (long)suffix["boundaryExcludedTokens"]==206 &&
            ((Map[])((Map)prefix["billing"])["credits"]).Length==0,
            "Both sides of the cut report uncertain tokens without charging the whole bucket");
        var b=new LocalUsage.Billing();
        var reader=Path.Combine(baseRoot,"paid-reader");
        var peers=new UsageSync.PeerView(reader,keyA);
        UsageSync.LoadBilling(reader,keyA,peers,b,start,start.AddMinutes(13),start.AddMinutes(13));
        b.Resolve(start,start.AddMinutes(13));
        Check(b.Phase(start.UtcTicks,start.AddMinutes(3).UtcTicks)==2 &&
              b.Phase(start.AddMinutes(4).UtcTicks,start.AddMinutes(12).UtcTicks)==1 &&
              b.Phase(start.AddMinutes(12).UtcTicks,start.AddMinutes(13).UtcTicks)==2 && b.Summary["balanceDrop"]==null,
              "A second client can classify only the supported interval without fabricating account spend");
        // Only the owner has a balance history. The reader has two unclassified
        // events inside a full bucket that the account timeline covers.
        Logs("paid-reader","gpt-6-sol",30,start.AddMinutes(5));
        Act("paid-reader","sync_now");
        Act("paid-owner","sync_now");
        Func<string,bool,Map> split=(device,self)=>{
            var home=Path.Combine(baseRoot,device);
            var view=new UsageSync.PeerView(home,keyA);
            var meter=new LocalUsage.Billing();
            var end=start.AddMinutes(13);
            UsageSync.LoadBilling(home,keyA,view,meter,start,end,end);
            var data=(Map)LocalUsage.Read(Path.Combine(home,"logs"),start.UtcDateTime.ToString("yyyy-MM-dd"),
                end.UtcDateTime.ToString("yyyy-MM-dd"),end,start.ToString("o"),end.ToString("o"),
                timeZone:"UTC",accountKey:keyA,billing:meter)["interval"];
            var result=UsageSync.BuildGroupPayload(view.ConfigData,view.CacheData,(Map)data["local"],start,end,billing:meter);
            return (Map)((IEnumerable<Map>)result["members"]).Single(m=>(bool)m["isLocal"]==self)["billing"];
        };
        Func<Map,string,long> tokens=(data,phase)=>((IEnumerable<Map>)data[phase]).Sum(row=>Convert.ToInt64(row["totalTokens"]));
        Check(tokens(split("paid-reader",true),"credits")==66 && tokens(split("paid-owner",false),"credits")==66,
            "Same account evidence fills an entire unknown peer bucket on both clients");
        for(int minute=0;minute<=12;minute+=3)
        {
            var quota=new Map{{"windows",new List<object>{new Map{{"label","Weekly"},{"usedPercent",10},{"resetAt",reset}},
                new Map{{"label","5h"},{"usedPercent",10},{"resetAt",reset}}}}};
            RecentUsage.Record(reader,keyA,"reader",quota,start.AddMinutes(minute));
        }
        var contradiction=split("paid-reader",false);
        Check(tokens(contradiction,"credits")==0 && tokens(contradiction,"unknown")==206,
            "Contradictory full-bucket evidence neither bills nor reassigns a sender debit");
        detached.ObservePaid(start.ToUnixTimeSeconds(),start.AddMinutes(5).ToUnixTimeSeconds());
        detached.Resolve(start,start.AddMinutes(5));
        var mixed=(Map)other(start,start.AddMinutes(5))["billing"];
        Check(tokens(mixed,"credits")==103 && tokens(mixed,"unknown")==103,
            "Full-bucket evidence cannot overwrite a sender's per-event split");
        var stamp=DateTimeOffset.UtcNow;
        Sample("paid-owner",stamp.AddSeconds(20),100,reset,true);
        Sample("paid-owner",stamp.AddSeconds(-30),100,reset,true);
        Act("paid-owner","sync_now");
        Act("paid-reader","sync_now");
        var after=(Map)((object[])Cache("paid-reader")["peers"]).Single();
        Check(after.ContainsKey("clockFrom") && ((object[])after["paidRanges"]).Length==2 && (string)after["phases"]=="2",
            "Clock rollback cannot erase pre-boundary paid intervals even with a fresh phase attachment");
        var veto=new LocalUsage.Billing();
        new UsageSync.PeerView(reader,keyA).AddEvidence(veto,start,start.AddMinutes(13));
        veto.Resolve(start,start.AddMinutes(13));
        Check(veto.ReportedPaid(start.UtcTicks,start.AddMinutes(13).UtcTicks) &&
            veto.Phase(start.AddMinutes(5).UtcTicks,start.AddMinutes(6).UtcTicks)==2,
            "A pre-rollback report can veto training but cannot confirm a new charge");
        Console.WriteLine("PASS two-client encrypted Credits sync and balance privacy");
    }
    static void PendingUploadChecks() {
        var bucket=Epoch.AddSeconds(((long)(DateTimeOffset.UtcNow-Epoch).TotalSeconds/300-4)*300);
        foreach (var mode in new[]{"offline","preflight","put","lost"}) {
            var sender="writer-"+mode;
            var reader="reader-"+mode;
            var owner=mode=="preflight"?reader:sender;
            Logs(sender,"gpt-6-astra",20,bucket);
            var home=Path.Combine(baseRoot,sender);
            var logs=Path.Combine(home,"logs");
            var observer=Path.Combine(baseRoot,reader);
            Directory.CreateDirectory(Path.Combine(observer,"logs"));
            Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","owner"}});
            var invite=Act(owner,"create_invite",new Map{{"label","member"}});
            Act(owner==sender?reader:sender,"join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
            Act(sender,"sync_now");
            File.AppendAllText(Path.Combine(logs,"sessions","PRIVATE-FILENAME.jsonl"),Event(bucket.AddMinutes(5),20,3)+"\n");
            failNextUpload=mode=="put"; failNextRead=mode=="preflight"; loseUploadReply=mode=="lost";
            Check(UsageSync.FlushBeforeIdle(home,logs,keyA,bucket.AddMinutes(5),()=>true,mode!="offline") &&
                !failNextUpload && !failNextRead && !loseUploadReply && Cache(sender).ContainsKey("uploadPending"),
                mode+" persists outstanding usage");
            var caches=(System.Collections.IDictionary)typeof(UsageSync).GetField("Caches",
                System.Reflection.BindingFlags.NonPublic|System.Reflection.BindingFlags.Static).GetValue(null);
            caches.Remove(Path.Combine(home,"sync-cache",account+".json"));
            int puts=uploads;
            for(int i=0;i<2;i++) {
                var prior=new UsageSync.PeerView(home,keyA).CacheData["presenceReceivedAt"];
                using(UsageSync.StartScheduler(home,logs,keyA,()=>true,initialGraceMs:20,idle:true)) {
                    Check(SpinWait.SpinUntil(()=>!object.Equals(prior,new UsageSync.PeerView(home,keyA).CacheData["presenceReceivedAt"]),5000),
                        mode+" idle heartbeat completes");
                }
                Check(uploads==puts && object.Equals(Act(sender,"status")["lastError"],"UPLOAD_PENDING") &&
                    !new UsageSync.PeerView(home,keyA).Complete,mode+" heartbeats cannot certify delivery");
                Act(reader,"sync_now");
                var remote=new UsageSync.PeerView(observer,keyA);
                var group=UsageSync.BuildGroupPayload(remote.ConfigData,remote.CacheData,
                    new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}},bucket.AddHours(-1),DateTimeOffset.UtcNow);
                var total=(Map)group["combined"];
                Check(!remote.Complete && (bool)total["partial"] && Convert.ToInt64(total["eventCount"])==(mode=="lost"?3:2),
                    mode+" reader retains last acknowledged rows and warns until retry");
            }
            Act(sender,"sync_now"); Act(reader,"sync_now");
            var recovered=new UsageSync.PeerView(observer,keyA);
            Check(Act(sender,"status")["lastError"]==null && !Cache(sender).ContainsKey("uploadPending") &&
                recovered.Complete && ((object[])recovered.Members.Single()["buckets"]).Cast<object[]>().Sum(r=>Convert.ToInt64(r[7]))==3,
                mode+" successful retry restores both sides exactly once");
        }
    }
    static void LedgerMigrationChecks() {
        const string owner="ledgerLegacy", reader="ledgerObserver";
        const int archived=1024;
        var at=DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds()/300*300).AddMinutes(-90);
        var old=at.AddDays(-28);
        long oldReset=old.AddDays(5).ToUnixTimeSeconds(), activeReset=at.AddDays(3).ToUnixTimeSeconds();
        var logs=Path.Combine(baseRoot,owner,"logs");
        var second=Path.Combine(baseRoot,reader,"logs");
        Directory.CreateDirectory(second);
        var file=Path.Combine(Directory.CreateDirectory(Path.Combine(logs,"sessions")).FullName,"long.jsonl");
        var meta=Json.Serialize(new {type="session_meta",payload=new {id="long",model_provider="openai",
            creator_account_id="fixture-account-a",account_scoped=true,service_tier="default"}});
        var ctx=Json.Serialize(new {type="turn_context",payload=new {model="gpt-6.3-astra"}});
        Func<DateTimeOffset,int,long,string> point=(time,n,reset)=>{
            var row=(Map)Json.DeserializeObject(Event(time,120,n));
            ((Map)row["payload"])["rate_limits"]=new {plan_type="pro",limit_id="codex",
                secondary=new {used_percent=10,window_minutes=10080,resets_at=reset}};
            return Json.Serialize(row);
        };
        LocalUsage.ReleaseIdle();
        LocalUsage.UseLedger=false;
        File.WriteAllLines(file,new[]{meta,ctx}.Concat(Enumerable.Range(1,archived)
            .Select(n=>point(old.AddMinutes((n-1)*5).AddSeconds(1),n,oldReset))));
        Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","owner"}});
        var invite=Act(owner,"create_invite",new Map{{"label","reader"}});
        Act(reader,"join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
        Act(owner,"sync_now");
        string original=(string)Cache(owner)["eventCheckpoint"];
        Check(original.Length==archived*32,"Legacy account established a checkpoint for each old reading");
        Action<int,bool> verify=(recent,held)=>{
            Act(reader,"sync_now");
            var peer=new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA).Members.Single();
            var rows=((object[])peer["buckets"]).Cast<object[]>().ToArray();
            Check(rows.Length==archived+recent && rows.All(r=>Convert.ToInt64(r[7])==1 &&
                Convert.ToInt64(r[2])==120 && Convert.ToInt64(r[3])==2 && Convert.ToInt64(r[6])==3),
                "Reader retains each legacy bucket and every independent new reading exactly once");
            Check(rows.Take(archived).Select(r=>Convert.ToInt64(r[0])).SequenceEqual(
                Enumerable.Range(0,archived).Select(n=>old.ToUnixTimeSeconds()+n*300L)),
                "Migrating the ledger must not move a legacy reading");
            var saved=Cache(owner);
            Check(held==saved.ContainsKey("heldDays") && (held ?
                ((object[])saved["heldSlots"]).Length==archived && ((object[])peer["gapSlots"]).Length==archived :
                ((object[])peer["partialDays"]).Length==0),"Only unconfirmed historical slots are held");
            string all=(string)saved["eventCheckpoint"];
            Check(all.Length==(archived+recent)*32 && all.Contains(original),"Original receipts survive migration");
        };
        verify(0,false);

        // A single cumulative stream continues after upgrade. The first 1,024
        // calls still exist in the machine ledger but lack authenticated history.
        LocalUsage.ReleaseIdle();
        LocalUsage.UseLedger=true;
        var history=Directory.CreateDirectory(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"account-usage-history",account));
        Action<DateTimeOffset,long> sample=(time,reset)=>File.AppendAllText(Path.Combine(history.FullName,time.ToString("yyyy-MM-dd")+".jsonl"),
            Json.Serialize(new {at=time.ToString("o"),used=10,reset=reset,segment="ledger-fixture"})+"\n");
        sample(at.AddMinutes(-1),activeReset); sample(at.AddMinutes(15),activeReset);
        File.AppendAllText(file,point(at.AddSeconds(1),archived+1,activeReset)+"\n");
        Check(LocalUsage.Prewarm(logs,false) && LocalUsage.Prewarm(second,false),"Both ledger scans completed");
        Act(owner,"sync_now");
        verify(1,true);
        var heldView=(Map)Interval(owner,old,old.AddDays(4))["local"];
        Check(Convert.ToInt64(heldView["eventCount"])==0 && (bool)heldView["partial"],
            "A held remote snapshot is not fresh account evidence for the local view");
        var charges=LocalUsage.CalibrationRows(logs,keyA,old,at.AddMinutes(1),new LocalUsage.Billing(),new UsageSync.GapDays());
        Check(charges!=null && charges.Sum(c=>c.Tokens)==123,"Only confirmed ledger events reach calibration");
        Check(Convert.ToInt64(LocalUsage.LedgerSummary(logs)["ChangedSlots"])==0,
            "An unrelated held archive does not prevent acknowledging newer slots");
        int sent=uploads;
        Act(owner,"sync_now");
        Check(uploads==sent,"An unchanged held archive does not trigger an upload");
        File.AppendAllText(file,point(at.AddMinutes(5).AddSeconds(1),archived+2,activeReset)+"\n");
        Check(LocalUsage.Prewarm(logs,false),"A further event arrived in the same long conversation");
        failNextUpload=true;
        Act(owner,"sync_now",error:"SYNC_NETWORK_ERROR");
        verify(1,true);
        Check(Convert.ToInt64(LocalUsage.LedgerSummary(logs)["ChangedSlots"])==1,"Retry must keep the new slot pending");
        Act(owner,"sync_now");
        verify(2,true);
        Check(Convert.ToInt64(LocalUsage.LedgerSummary(logs)["ChangedSlots"])==0,"Retry only clears acknowledged changes");
        sample(old.AddSeconds(-1),oldReset); sample(old.AddDays(4),oldReset);
        Check(LocalUsage.Prewarm(logs,false),"Historical account evidence restored");
        Act(owner,"sync_now");
        verify(2,false);
        // Now withdraw evidence for already acknowledged slots. The next PUT
        // confirms only the third current reading, leaving every old change due.
        var other=Directory.CreateDirectory(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"account-usage-history",
            B64(Convert.FromBase64String(keyOther))));
        var conflict=Path.Combine(other.FullName,old.ToString("yyyy-MM-dd")+".jsonl");
        File.WriteAllText(conflict,Json.Serialize(new {at=old.ToString("o"),used=10,reset=oldReset,segment="ledger-fixture"})+"\n");
        File.AppendAllText(file,point(at.AddMinutes(10).AddSeconds(1),archived+3,activeReset)+"\n");
        Check(LocalUsage.Prewarm(logs,false),"Conflicting historical evidence and an independent new reading");
        Act(owner,"sync_now");
        verify(3,true);
        Check(Convert.ToInt64(LocalUsage.LedgerSummary(logs)["ChangedSlots"])==archived,
            "An acknowledgement leaves exactly the unconfirmed changes pending");
        File.Delete(conflict);
        Check(LocalUsage.Prewarm(logs,false),"Conflict withdrawn");
        Act(owner,"sync_now");
        verify(3,false);
        Check(Convert.ToInt64(LocalUsage.LedgerSummary(logs)["ChangedSlots"])==0,
            "All slots released after reconfirmation");
        Console.WriteLine("PASS legacy-to-ledger migration, same conversation, held timestamps, retries and recovery");
    }
    static void MixedLedgerSlotChecks() {
        LocalUsage.ReleaseIdle();
        LocalUsage.UseLedger=true;
        const string owner="mixedOwner", reader="mixedReader";
        var at=new DateTimeOffset(DateTime.UtcNow.Date.AddDays(-45).AddHours(8),TimeSpan.Zero);
        long a=at.AddDays(2).ToUnixTimeSeconds(), b=a+3600;
        var logs=Path.Combine(baseRoot,owner,"logs");
        var sessions=Directory.CreateDirectory(Path.Combine(logs,"sessions")).FullName;
        var history=Directory.CreateDirectory(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"account-usage-history",account));
        var day=Path.Combine(history.FullName,at.ToString("yyyy-MM-dd")+".jsonl");
        Action<long,long> anchor=(first,last)=>{
            File.WriteAllLines(day,new[]{-1,301}.Select(s=>Json.Serialize(new {
                at=at.AddSeconds(s).ToString("o"),used=10,reset=s<0?first:last,segment="mixed-slot"})));
            Check(LocalUsage.Prewarm(logs,false),"Mixed-slot scan");
        };
        Action<string,int,int,long> add=(id,sec,input,reset)=>{
            var row=(Map)Json.DeserializeObject(Event(at.AddSeconds(sec),input,1));
            ((Map)row["payload"])["rate_limits"]=new {plan_type="pro",limit_id="codex",
                secondary=new {used_percent=10,window_minutes=10080,resets_at=reset}};
            File.WriteAllLines(Path.Combine(sessions,id+".jsonl"),new[]{
                Json.Serialize(new {type="session_meta",payload=new {id=id,creator_account_id="fixture-account-a",
                    model_provider="openai",service_tier="default"}}),
                Json.Serialize(new {type="turn_context",payload=new {model="gpt-6.1-terra"}}),Json.Serialize(row)});
        };
        var second=Directory.CreateDirectory(Path.Combine(baseRoot,reader,"logs")).FullName;
        add("old",240,123,a);
        anchor(a,a);
        Check(LocalUsage.Prewarm(second,false),"Empty reader ledger");
        Act(owner,"create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","owner"}});
        var invite=Act(owner,"create_invite",new Map{{"label","reader"}});
        Act(reader,"join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
        Act(owner,"sync_now");
        string old=(string)Cache(owner)["eventCheckpoint"];
        Action<int,int,bool> verify=(n,tokens,held)=>{
            Act(reader,"sync_now");
            var peer=new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA).Members.Single();
            var rows=((object[])peer["buckets"]).Cast<object[]>().ToArray();
            var saved=Cache(owner);
            string cp=(string)saved["eventCheckpoint"];
            Check(cp.Length==32*n && cp.Contains(old) && Enumerable.Range(0,n).Select(i=>cp.Substring(32*i,32)).Distinct().Count()==n,
                "One receipt per event across pending/confirmed transitions");
            Check(rows.Sum(r=>Convert.ToInt64(r[7]))==n && rows.Sum(r=>Convert.ToInt64(r[2])+Convert.ToInt64(r[6]))==tokens &&
                rows.Sum(r=>Convert.ToInt64(r[3]))==2*n && rows.Sum(r=>Convert.ToInt64(r[4]))==n,
                "One encrypted mixed-slot contribution per event, including cache counters");
            Check(saved.ContainsKey("heldSlots")==held,"Keep a partial marker until all accounts reconfirm");
            if (held) {
                var q=(Map)saved["usageQuality"];
                Check(Convert.ToInt64(q["deferredEvents"])==0 && Convert.ToInt64(q["deferredTokens"])==0 &&
                    Convert.ToInt64(((Map)q["pendingReasons"])["unseen-reset"])==1,"Pending is distinct from deferred");
            }
        };
        verify(1,126,false);
        add("earlier",30,302,b);
        anchor(b,b);
        failNextUpload=true;
        Act(owner,"sync_now",error:"SYNC_NETWORK_ERROR");
        Check((string)Cache(owner)["eventCheckpoint"]==old,"Failed mixed-slot PUT cannot advance the checkpoint");
        Act(owner,"sync_now");
        verify(2,431,true);
        int sent=uploads;
        Act(owner,"sync_now");
        Check(uploads==sent,"Identical mixed slot is idempotent");
        add("middle",100,51,b);
        anchor(b,b);
        Act(owner,"sync_now");
        verify(3,485,true);
        anchor(a,b);
        Act(owner,"sync_now");
        verify(3,485,false);
        // A replacement has no exact pending receipt. Preserve the old interval
        // and publish only independent later work.
        add("old",240,125,a);
        add("later",600,100,b);
        File.AppendAllText(day,Json.Serialize(new {at=at.AddSeconds(901).ToString("o"),
            used=10,reset=b,segment="mixed-slot"})+Environment.NewLine);
        Check(LocalUsage.Prewarm(logs,false),"Rescan changed source");
        Act(owner,"sync_now");
        var quality=(Map)Cache(owner)["usageQuality"];
        Check(Convert.ToInt64(quality["deferredEvents"])==1 && Convert.ToInt64(quality["deferredTokens"])==128,
            "Doctor counts a deferred replacement without double counting the original");
        Act(reader,"sync_now");
        var member=new UsageSync.PeerView(Path.Combine(baseRoot,reader),keyA).Members.Single();
        var result=((object[])member["buckets"]).Cast<object[]>().ToArray();
        Check(result.Sum(r=>Convert.ToInt64(r[7]))==4 && result.Sum(r=>Convert.ToInt64(r[2])+Convert.ToInt64(r[6]))==588,
            "A missing prior receipt keeps its slot frozen while independent work advances");
    }
    static void LedgerGroupChecks() {
        LocalUsage.ReleaseIdle();
        LocalUsage.UseLedger=true;
        var now=DateTimeOffset.UtcNow;
        var at=now.AddMinutes(-20);
        long reset=now.AddDays(2).ToUnixTimeSeconds();
        string history=Directory.CreateDirectory(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"account-usage-history",account)).FullName;
        foreach (var point in new[]{at.AddMinutes(-1),at.AddMinutes(2)})
            File.AppendAllText(Path.Combine(history,point.ToString("yyyy-MM-dd")+".jsonl"),
                Json.Serialize(new {at=point.ToString("o"),used=10,reset=reset,segment="ledger-fixture"})+"\n");
        foreach (var device in new[]{"ledgerOwner","ledgerReader"}) {
            string root=Path.Combine(baseRoot,device,"logs");
            var sessions=Directory.CreateDirectory(Path.Combine(root,"sessions"));
            if (device=="ledgerOwner") {
                var meta=Json.Serialize(new {type="session_meta",payload=new {id="source",model_provider="openai",
                    creator_account_id="fixture-account-a",account_scoped=true}});
                var row=(Map)Json.DeserializeObject(Event(at,120,1));
                ((Map)row["payload"])["rate_limits"]=new {plan_type="pro",limit_id="codex",
                    secondary=new {used_percent=10,window_minutes=10080,resets_at=reset}};
                var api=(Map)Json.DeserializeObject(Event(at.AddSeconds(10),120,2));
                ((Map)api["payload"])["rate_limits"]=new {plan_type="api"};
                File.WriteAllLines(Path.Combine(sessions.FullName,"fixture.jsonl"),new[]{meta,Json.Serialize(row),Json.Serialize(api)});
            }
            Check(LocalUsage.Prewarm(root,false),"Ledger scan before group sync");
            var charges=LocalUsage.CalibrationRows(root,keyA,at.AddMinutes(-1),now,new LocalUsage.Billing(),new UsageSync.GapDays());
            Check(charges!=null && charges.Sum(c=>c.Tokens)==(device=="ledgerOwner"?123:0),"Ledger calibration excludes API, isolates roots");
        }
        Act("ledgerOwner","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","owner"}});
        var invite=Act("ledgerOwner","create_invite",new Map{{"label","reader"}});
        Act("ledgerReader","join_invite",new Map{{"inviteCode",invite["inviteCode"]}});
        Act("ledgerOwner","sync_now"); Act("ledgerReader","sync_now");
        var peer=new UsageSync.PeerView(Path.Combine(baseRoot,"ledgerReader"),keyA).Members.Single();
        var rows=((object[])peer["buckets"]).Cast<object[]>().ToArray();
        Check(rows.Length==1 && Convert.ToInt64(rows[0][2])+Convert.ToInt64(rows[0][6])==123,"Only confirmed events reach encrypted peer snapshot");
        Check(Convert.ToInt64(LocalUsage.LedgerSummary(Path.Combine(baseRoot,"ledgerOwner","logs"))["ChangedSlots"])==0,
            "Successful upload acknowledges the correct root and revision");
        // Lose the corroborating sample after a successful upload. A locally
        // pending call is not evidence for deleting a peer's last good snapshot.
        string logs=Path.Combine(baseRoot,"ledgerOwner","logs");
        string day=Path.Combine(history,at.AddMinutes(2).ToString("yyyy-MM-dd")+".jsonl");
        string prior=(string)Cache("ledgerOwner")["eventCheckpoint"];
        int sent=uploads;
        File.Move(day,day+".fixture");
        Check(LocalUsage.Prewarm(logs,false),"Withdrawal committed");
        Act("ledgerOwner","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Check(uploads==sent && (string)Cache("ledgerOwner")["eventCheckpoint"]==prior &&
            Convert.ToInt64(LocalUsage.LedgerSummary(logs)["ChangedSlots"])==1,
            "Missing ownership cannot replace the remote checkpoint or consume its pending change");
        File.Move(day+".fixture",day);
        Check(LocalUsage.Prewarm(logs,false),"Confirmation restored");
        Act("ledgerOwner","sync_now");
        Check((string)Cache("ledgerOwner")["eventCheckpoint"]==prior &&
            Convert.ToInt64(LocalUsage.LedgerSummary(logs)["ChangedSlots"])==0,
            "The exact recovered snapshot is acknowledged without counting twice");

        // Late pages bound a previously open prefix across UTC midnight. Neither
        // the exact peer timestamps nor local calibration may lose the first slot.
        var midnight=new DateTimeOffset(now.UtcDateTime.Date.AddDays(-3),TimeSpan.Zero);
        long pageReset=midnight.AddDays(4).ToUnixTimeSeconds();
        foreach (var t in new[]{midnight.AddMinutes(-15),midnight.AddMinutes(15)})
            File.AppendAllText(Path.Combine(history,t.ToString("yyyy-MM-dd")+".jsonl"),
                Json.Serialize(new {at=t.ToString("o"),used=8,reset=pageReset,segment="pages"})+"\n");
        Action<string,int,int> writePage=(name,minute,count)=>{
            var meta=Json.Serialize(new {type="session_meta",timestamp=midnight.AddHours(-1).ToString("o"),
                payload=new {id="pages",model_provider="openai",creator_account_id="fixture-account-a",account_scoped=true}});
            var row=(Map)Json.DeserializeObject(Event(midnight.AddMinutes(minute),120,count));
            ((Map)row["payload"])["rate_limits"]=new {plan_type="pro",limit_id="codex",
                secondary=new {used_percent=8,window_minutes=10080,resets_at=pageReset}};
            File.WriteAllLines(Path.Combine(logs,"sessions",name+".jsonl"),new[]{meta,Json.Serialize(row)});
            Check(LocalUsage.Prewarm(logs,false),"Committed cumulative page "+name);
        };
        writePage("tail",1,3);
        writePage("earlier",-2,1);
        var coverage=new UsageSync.GapDays();
        var localRows=LocalUsage.CalibrationRows(logs,keyA,midnight.AddHours(-1),midnight.AddHours(1),new LocalUsage.Billing(),coverage);
        var expected=new[]{midnight.AddMinutes(-5).ToUnixTimeSeconds(),midnight.ToUnixTimeSeconds()};
        Check(localRows!=null && localRows.Sum(c=>c.Tokens)==246 && coverage.Count==0 &&
            coverage.Slots.SetEquals(expected.Select(t=>(t*TimeSpan.TicksPerSecond+Epoch.UtcTicks)/(5*TimeSpan.TicksPerMinute))),
            "Local calibration vetoes only the two UTC slots and never bills the missing response");
        Act("ledgerOwner","sync_now"); Act("ledgerReader","sync_now");
        peer=new UsageSync.PeerView(Path.Combine(baseRoot,"ledgerReader"),keyA).Members.Single();
        Check(((object[])peer["partialDays"]).Length==2 && ((object[])peer["gapSlots"]).Select(Convert.ToInt64).SequenceEqual(expected),
            "A real relay round trip preserves both UTC dates and exactly the same slots");
        writePage("middle",-1,2);
        Act("ledgerOwner","sync_now"); Act("ledgerReader","sync_now");
        peer=new UsageSync.PeerView(Path.Combine(baseRoot,"ledgerReader"),keyA).Members.Single();
        Check(((object[])peer["partialDays"]).Length==0 && !peer.ContainsKey("gapSlots") &&
            ((object[])peer["buckets"]).Cast<object[]>().Sum(r=>Convert.ToInt64(r[7]))==4,
            "The late exact predecessor retracts the gap without duplicating any peer charge");
    }
    static void Run(string[] args) {
        baseRoot=args[0];url=args[1];admin=args[2];
        WebRequest.DefaultWebProxy=new WebProxy();
        CurrentNetworkDiagnosis=new Map{{"fixture",true}};
        keyA=AccountFingerprint("fixture-account-a");keyOther=AccountFingerprint("fixture-account-b");
        account=B64(Convert.FromBase64String(keyA));
        UsageSync.CheckGapCopies();
        UsageSync.CheckIntervalQuotes();
        Ipc();
        var beforeProviderChecks=requests;
        foreach (object unknown in new object[]{"not-installed", "", "Relay", null, 7, false})
            Act("BadProvider","create_group",new Map{{"provider",unknown},{"relayUrl",url},{"adminSecret",admin}},
                error:"SYNC_PROVIDER_UNSUPPORTED");
        Check(requests==beforeProviderChecks && !File.Exists(Path.Combine(baseRoot,"BadProvider","sync-config.json")),
            "Unknown or malformed explicit providers never fall through to a relay or create a membership");
        foreach (var plan in new[]{"pro200","plus"})
            UsageSync.EstimateChoices(Path.Combine(baseRoot,"estimate-choices-"+plan),plan);
        CalibrationChecks(baseRoot);
        HistoryChecks(baseRoot);
        PlanSwitchChecks(baseRoot);
        SuspectChecks(baseRoot);
        RollingChecks(baseRoot);
        UsageSync.RollingEvidenceChecks(Path.Combine(baseRoot,"rolling-evidence"));
        UsageSync.ArchivedSampleChecks(Path.Combine(baseRoot,"archived-samples"));
        // Round-trip worker DTOs through the production serializer, including history repairs.
        if(Environment.GetEnvironmentVariable("CARD_WORKER_TEST")=="1")
            UsageSync.Compute=(root,logs,request,open)=>{
                if((string)request["kind"]=="scan") {
                    LocalUsage.Prewarm(logs,false);
                    return new Map{{"last",LocalUsage.LastActivity((string)request["key"],DateTimeOffset.UtcNow).UtcTicks}};
                }
                var wire=new JavaScriptSerializer { MaxJsonLength=80*1024*1024 };
                Func<Map,Map> roundTrip=m=>(Map)wire.DeserializeObject(wire.Serialize(m));
                return roundTrip(UsageSync.ComputeUpload(root,logs,(string)request["key"],roundTrip(request),()=>roundTrip(open())));
            };
        // Exercise both providers through the same upload path, including the optional Worker round trip.
        UsageSync.ProviderChecks();
        var scanKey = new byte[32];
        var stamp = DateTimeOffset.UtcNow.AddMinutes(-2);
        var scanned = stamp.ToUnixTimeSeconds();
        var proofPeer = new Map{{"memberId","A"},{"updatedAt",scanned-800},{"relayUpdatedAt",stamp.ToString("o")},{"scanBinding","one"}};
        var receiptRow = new Map{{"lastSeenAt",stamp.ToString("o")}};
        var proofCache = new Map{{"peers", new object[]{proofPeer}},{"presence",new Map{{"A",receiptRow}}}};
        foreach(var invalid in new[]{null, "bad", UsageSync.ScanReceipt(scanKey,"G","A","two",scanned),
            UsageSync.ScanReceipt(scanKey,"G","B","one",scanned), UsageSync.ScanReceipt(scanKey,"G","A","one",scanned+600)}) {
            receiptRow["scan"]=invalid;
            UsageSync.ApplyScans(proofCache,scanKey,"G",stamp);
            Check(UsageSync.Coverage((Map)((object[])proofCache["peers"])[0])==scanned-800,"Unverified scan cannot extend coverage");
        }
        receiptRow["scan"]=UsageSync.ScanReceipt(scanKey,"G","A","one",scanned);
        receiptRow["lastSeenAt"]=stamp.AddMinutes(-5).ToString("o");
        UsageSync.ApplyScans(proofCache,scanKey,"G",stamp);
        Check(UsageSync.Coverage((Map)((object[])proofCache["peers"])[0])==scanned-300,
            "A valid receipt cannot attest to a time later than the relay observed");
        receiptRow["lastSeenAt"]=stamp.ToString("o");
        UsageSync.ApplyScans(proofCache,scanKey,"G",stamp);
        Check(UsageSync.Coverage((Map)((object[])proofCache["peers"])[0])==scanned-300,
            "A repeated heartbeat with the same receipt cannot advance coverage");
        receiptRow["scan"]=UsageSync.ScanReceipt(scanKey,"G","A","one",scanned-1);
        UsageSync.ApplyScans(proofCache,scanKey,"G",stamp);
        Check(UsageSync.Coverage((Map)((object[])proofCache["peers"])[0])==scanned-1 && UsageSync.Coverage(proofPeer)==scanned-800,
            "Authenticated scan advances coverage without mutating an in-flight panel or upload time");
        receiptRow["scanReceivedAt"]=stamp.AddMinutes(-2).ToUnixTimeMilliseconds();
        receiptRow["scan"]=UsageSync.ScanReceipt(scanKey,"G","A","one",scanned);
        proofCache["peers"]=new object[]{proofPeer};
        UsageSync.ApplyScans(proofCache,scanKey,"G",stamp);
        Check(UsageSync.Coverage((Map)((object[])proofCache["peers"])[0])==scanned-120,
            "First pull after a missed heartbeat uses actual relay receipt time");
        receiptRow.Remove("scanReceivedAt");
        proofCache["peers"]=new object[]{new Map(proofPeer){["relayUpdatedAt"]=stamp.AddSeconds(-1000).ToString("o")}};
        UsageSync.ApplyScans(proofCache,scanKey,"G",stamp);
        Check(UsageSync.Coverage((Map)((object[])proofCache["peers"])[0])==scanned-200,
            "Old relay idle heartbeats cannot restore a known sender clock lead");
        receiptRow["scanReceivedAt"]=stamp.ToUnixTimeMilliseconds();
        proofCache["peers"]=new object[]{new Map(proofPeer){["updatedAt"]=scanned,["relayUpdatedAt"]=stamp.AddSeconds(-20).ToString("o")}};
        UsageSync.ApplyScans(proofCache,scanKey,"G",stamp);
        var sameScan=(Map)((object[])proofCache["peers"])[0];
        Check(sameScan.ContainsKey("scanClaim") && UsageSync.Coverage(sameScan)==scanned-20,
            "A receipt for the uploaded scan cannot recover sender clock lead");
        Crypto(account); Console.WriteLine("PASS authenticated encryption, independent wire format, input bounds");
        foreach(var relay in new[]{"https://example.test/base/","http://localhost:555",url})
            Check(UsageSync.RelayUrl(relay)==relay.TrimEnd('/'),"Allowed relay URL");
        foreach(var relay in new[]{"http://[::1]:555/","https://[::1]:555/","http://example.test","https://user@host","https://user:pass@host","https://host/?","https://host/#fragment","file:///foo",new string('x',257)})
            Act("A","create_group",new Map{{"relayUrl",relay}},error:"SYNC_RELAY_URL_INVALID");
        Check(!(bool)Act("A","status")["configured"],"Fresh account unconfigured");
        Act("A","status",key:"",error:"SYNC_ACCOUNT_REQUIRED");
        Act("A","create_group",new Map{{"relayUrl",url},{"adminSecret","incorrect"},{"nickname","A"}},error:"SYNC_AUTH_FAILED");
        Directory.CreateDirectory(Path.Combine(baseRoot,"A","logs"));
        var owner=Act("A","create_group",new Map{{"relayUrl",url},{"adminSecret","  "+admin+"  "},{"nickname","   "}});
        Check(uploads==1,"A readable empty source is a valid zero snapshot");
        Check(hints==1,"Initial 200 pull delivers the hint once, never on writes");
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
        var beforeRejectedJoin=requests;
        Act("B","join_invite",new Map{{"inviteCode",Invite(new Map(invite){["provider"]="unknown"})}},error:"SYNC_INVITE_INVALID");
        Act("B","join_invite",new Map{{"inviteCode",invitation},{"provider","unknown"}},error:"SYNC_PROVIDER_UNSUPPORTED");
        Check(requests==beforeRejectedJoin && !(bool)Act("B","status")["configured"],
            "A conflicting invite or provider selector cannot reach the relay or replace membership");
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
        var beforeHint=hints;
        System.Threading.Thread.Sleep(1050);Act("A","sync_now");
        Check(hints==beforeHint+1,"Unchanged 304 delivers the update hint exactly once");
        Check(File.GetLastWriteTimeUtc(aPath)==written && !object.Equals(Act("A","status")["lastSyncAt"],cache["lastSyncAt"]),
            "304 advances in-memory freshness without rewriting the snapshot cache");
        var diagnosis=UsageSync.DiagnosisSnapshot(aRoot,keyA);
        Check(object.Equals(diagnosis["lastSyncAt"],Act("A","status")["lastSyncAt"]) &&
            !diagnosis.ContainsKey("ownBlob") && !Json.Serialize(diagnosis).Contains("buckets"),
            "Doctor reads current heartbeat timing without exposing payloads");
        var onDisk=Cache("A");
        Check((string)onDisk["lastUploadHash"]==hash && (string)onDisk["lastUploadAt"]==uploaded && (string)onDisk["etag"]==(string)cache["etag"] && ((object[])onDisk["peers"]).Length==1,"Unchanged upload skipped, 304 preserves cache");
        // The 304 delivered a new scan receipt in memory without touching the file.
        // Age that same receipt below, not the older lastSeenAt from the previous 200.
        var next=new UsageSync.PeerView(aRoot,keyA).CacheData;
        var selfId=(string)owner["memberId"];
        var diskPresence=(Map)((Map)onDisk["presence"])[selfId];
        var livePresence=(Map)((Map)next["presence"])[selfId];
        Check(DateTimeOffset.ParseExact((string)livePresence["lastSeenAt"],"o",CultureInfo.InvariantCulture) >
            DateTimeOffset.ParseExact((string)diskPresence["lastSeenAt"],"o",CultureInfo.InvariantCulture) &&
            livePresence["scan"]!=null && object.Equals(livePresence["scan"],next["scanReceipt"]),
            "304 carries the new scan immediately despite presence throttling");
        var groupWithPresence=(Map)Interval("A",from,to)["group"];
        var presenceMembers=((IEnumerable<Map>)groupWithPresence["members"]).ToArray();
        Check(((string)presenceMembers[0]["presence"]=="online" || (string)presenceMembers[0]["presence"]=="active") &&
            object.Equals(presenceMembers[0]["lastSeenAt"],livePresence["lastSeenAt"]),"Local device reports latest verified presence");
        Check((string)presenceMembers[1]["presence"]=="online" || (string)presenceMembers[1]["presence"]=="active","Recently synced peer reports online/active presence");
        Check((string)presenceMembers[1]["clientVersion"]==ProductVersion && presenceMembers[1]["syncError"]==null,
            "304 presence carries peer version independently of the snapshot");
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
        UsageSync.ProviderCompatibility(config,cache);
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
        MemberChanges(baseRoot);
        RejoinChecks();
        RejoinRecovery();
        LongRejoinHistory();
        HistoricalGaps();
        MovedArchive();
        ArchiveContinuity();
        HeldPartitions();
        IncompleteSnapshots();
        LateUsageEvidence();
        BackfilledCounters();
        PartialCopies();
        CounterPartitions();
        EventIdentity();
        InterruptedReinstall();
        ArchiveRecovery();
        RecoverySequences();
        var originalRoot=baseRoot;
        legacyRelay=true;
        baseRoot=Path.Combine(originalRoot,"legacy-relay");
        RestoredOwnerQuote();
        InterruptedReinstall();
        RecoverySequences();
        IncompleteSnapshots();
        noReceipts=true;
        baseRoot=Path.Combine(originalRoot,"no-receipts");
        InterruptedReinstall();
        RecoverySequences();
        IncompleteSnapshots();
        noReceipts=false;
        baseRoot=originalRoot;
        legacyRelay=false;
        {
            var idleBucket=bucket.AddMinutes(-20);
            Logs("idleWriter","gpt-6-astra",20,idleBucket);
            Act("idleWriter","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","idle"}});
            var idleInvite=Act("idleWriter","create_invite",new Map{{"label","idleReader"}});
            var reader=Path.Combine(baseRoot,"idleReader");
            Directory.CreateDirectory(Path.Combine(reader,"logs"));
            Act("idleReader","join_invite",new Map{{"inviteCode",idleInvite["inviteCode"]}});
            var writer=Path.Combine(baseRoot,"idleWriter");
            var logs=Path.Combine(writer,"logs");
            File.AppendAllText(Path.Combine(logs,"sessions","PRIVATE-FILENAME.jsonl"),Event(idleBucket.AddMinutes(5),20,3)+"\n");
            int beforeIdle=uploads;
            Check(!UsageSync.FlushBeforeIdle(writer,logs,keyA,idleBucket.AddMinutes(5),()=>true,true) && uploads==beforeIdle+1,
                "Last activity is uploaded before sleeping");
            Act("idleReader","sync_now");
            var received=new UsageSync.PeerView(reader,keyA).Members.Single();
            Check(received.ContainsKey("scanClaim") && UsageSync.Coverage(received)==Convert.ToInt64(received["updatedAt"]),
                "An idle upload publishes its receipt immediately, without a second sender scan");
            var priorPresence=new UsageSync.PeerView(writer,keyA).CacheData["presenceReceivedAt"];
            using(UsageSync.StartScheduler(writer,logs,keyA,()=>true,initialGraceMs:20,idle:true)) {
                Check(SpinWait.SpinUntil(()=>!object.Equals(priorPresence,new UsageSync.PeerView(writer,keyA).CacheData["presenceReceivedAt"]),5000),
                    "Idle sender repeats its receipt");
            }
            Act("idleReader","sync_now");
            var repeated=new UsageSync.PeerView(reader,keyA).Members.Single();
            Check(uploads==beforeIdle+1 && object.Equals(received["scanClaim"],repeated["scanClaim"]) &&
                UsageSync.Coverage(received)==UsageSync.Coverage(repeated),"Idle heartbeat retains proof without extending coverage");
        }
        Directory.CreateDirectory(Path.Combine(baseRoot,"scanReader","logs"));
        Logs("scanSender","gpt-6-astra",20,bucket);
        {
            Logs("rateOwner","gpt-6-astra",20,bucket);
            Logs("rateReader","gpt-6-astra",30,bucket);
            Act("rateOwner","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","owner"}});
            var rateInvite=Act("rateOwner","create_invite",new Map{{"label","reader"}});
            Act("rateReader","join_invite",new Map{{"inviteCode",rateInvite["inviteCode"]}});
            var rateRoot=Path.Combine(baseRoot,"rateOwner");
            var rateCfg=new UsageSync.PeerView(rateRoot,keyA).ConfigData;
            ReferencePlans.Write(rateRoot,keyA,"pro200");
            var rt=DateTimeOffset.UtcNow;
            var rateReset=rt.AddDays(2).ToUnixTimeSeconds();
            var teamQuote=new Map { {"group",rateCfg["groupId"]},{"account",account},{"plan","pro200"},{"reset",rateReset},
                {"days",new[]{new Map { {"from",rt.AddHours(-1).ToUnixTimeSeconds()},{"to",rt.AddHours(1).ToUnixTimeSeconds()},
                    {"status","ok"},{"basis","cycle"},{"referenceKind","current"},{"apiModels",new Map{{"gpt-6-astra",1234}}} }}} };
            UsageSync.SaveConfig(rateRoot,account,rateCfg,teamQuote);
            Check(!UsageSync.FlushBeforeIdle(rateRoot,Path.Combine(rateRoot,"logs"),keyA,bucket,()=>true,true),"Rates-only upload before idle");
            Act("rateReader","sync_now");
            var rateView=new UsageSync.PeerView(Path.Combine(baseRoot,"rateReader"),keyA);
            Check(rateView.TeamRates!=null && !UsageSync.RatesPending(rateRoot,account,keyA,rateCfg,Cache("rateOwner")),
                "Reader receives owner quote and clean restart does not repeat upload");
            var effectiveRate=UsageSync.TeamReference(rateView.TeamRates,new Map{{"selectedPlan","pro200"}},rt,rateReset);
            Check(Convert.ToInt64(((Map)effectiveRate["apiModels"])["gpt-6-astra"])==1234,"Peer uses shared quote");
            var stuffing=new byte[140000]; new Random(101).NextBytes(stuffing);
            UsageSync.SaveConfig(rateRoot,account,rateCfg,new Map(teamQuote){["padding"]=Convert.ToBase64String(stuffing)});
            Act("rateOwner","sync_now");
            var withoutRates=Cache("rateOwner");
            Check(!withoutRates.ContainsKey("sentRates") && (!withoutRates.ContainsKey("billingOmitted") || !Object.Equals(withoutRates["billingOmitted"],true)) &&
                !UsageSync.RatesPending(rateRoot,account,keyA,rateCfg,withoutRates),
                "Oversized optional rates are neither acknowledged nor retried every heartbeat");
            Act("rateReader","sync_now");
            Check(new UsageSync.PeerView(Path.Combine(baseRoot,"rateReader"),keyA).TeamRates==null,
                "A dropped offer must not remain active on a reader");
            UsageSync.SaveConfig(rateRoot,account,rateCfg,teamQuote);
            Check(UsageSync.RatesPending(rateRoot,account,keyA,rateCfg,withoutRates),"A smaller replacement must wake sync");
            Act("rateOwner","sync_now"); Act("rateReader","sync_now");
            Check(new UsageSync.PeerView(Path.Combine(baseRoot,"rateReader"),keyA).TeamRates!=null &&
                Cache("rateOwner").ContainsKey("sentRates"),"A fitting offer must resume after an omitted quote");
            var readerRoot=Path.Combine(baseRoot,"rateReader");
            ReferencePlans.Write(readerRoot,keyA,"pro200");
            Check((string)Act("rateReader","status")["estimateMode"]=="rolling","Old v3 quote defaults to rolling");
            var setMode=new Map{{"groupId",rateCfg["groupId"]},{"memberId",rateCfg["memberId"]},{"estimateMode","modeldial"}};
            Act("rateReader","set_estimate_mode",new Map(setMode),error:"SYNC_AUTH_FAILED");
            Act("rateOwner","set_estimate_mode",new Map(setMode){["groupId"]="previous-group"},error:"SYNC_ACCOUNT_MISMATCH");
            var website=new Map{{"selectedPlan","pro200"},{"referenceKind","current"},{"status","ok"},
                {"apiModels",new Map{{"gpt-6-astra",1600}}}};
            var week=new Map{{"startAt",rt.AddDays(-5).ToString("o")},{"kind","weekly"},{"resetAt",rateReset}};
            var noSamples=new List<LocalUsage.WeeklyLogSample>();
            UsageSync.ApplyCycle(rateRoot,keyA,website,week,rt,rt,rt,noSamples,new LocalUsage.Billing(),
                new List<UsageSync.Charge>(),new Map[0],false,new HashSet<string>(),noSamples);
            var setting=Act("rateOwner","set_estimate_mode",setMode);
            Check(setting.ContainsKey("estimateChanged") && !setting.ContainsKey("needOffer") &&
                !Act("rateOwner","set_estimate_mode",setMode).ContainsKey("estimateChanged"),"Publish a changed selection only once");
            Act("rateOwner","sync_now");
            var readerStatus=Act("rateReader","sync_now");
            var selected=new UsageSync.PeerView(readerRoot,keyA).TeamRates;
            var websitePrice=UsageSync.TeamReference(selected,new Map{{"selectedPlan","pro200"}},rt,rateReset);
            Check((string)readerStatus["estimateMode"]=="modeldial" && (string)websitePrice["estimateMode"]=="modeldial" &&
                Convert.ToInt64(((Map)websitePrice["apiModels"])["gpt-6-astra"])==1600 &&
                !readerStatus.ContainsKey("estimateAccuracy") && !Json.Serialize(selected).Contains("estimateAccuracy"),
                "v3 transports the owner's actual selected price without the owner's private comparison");
        }
        // Start from a snapshot without a receipt. The relay coalesces changes
        // to an existing receipt inside its presence write interval.
        noReceipts=true;
        Act("scanSender","create_group",new Map{{"relayUrl",url},{"adminSecret",admin},{"nickname","scanner"}});
        var scanInvite=Act("scanSender","create_invite",new Map{{"label","reader"}});
        noReceipts=false;
        Act("scanReader","join_invite",new Map{{"inviteCode",scanInvite["inviteCode"]}});
        var scanHome=Path.Combine(baseRoot,"scanReader");
        var peerBefore=new UsageSync.PeerView(scanHome,keyA).Members.Single();
        Check(!peerBefore.ContainsKey("scanClaim"),"Initial snapshot has no receipt before the first 304 scan");
        bool verifyEmpty=false;
        Check(!UsageSync.FlushBeforeIdle(scanHome,Path.Combine(scanHome,"logs"),keyA,DateTimeOffset.MinValue,()=>true,true,()=>verifyEmpty=true)
            && verifyEmpty,"A readable, unchanged empty device schedules a coverage check");
        var scanPuts=uploads;
        System.Threading.Thread.Sleep(1100);
        Act("scanSender","sync_now");
        Act("scanReader","sync_now");
        var peerAfter=new UsageSync.PeerView(scanHome,keyA).Members.Single();
        Check(uploads==scanPuts && UsageSync.Coverage(peerAfter)>UsageSync.Coverage(peerBefore) &&
            object.Equals(peerBefore["updatedAt"],peerAfter["updatedAt"]),"304 scan advances verified coverage without uploading unchanged buckets");
        var senderHome=Path.Combine(baseRoot,"scanSender");
        var senderLogs=Path.Combine(senderHome,"logs");
        var readerView=new UsageSync.PeerView(scanHome,keyA);
        var observed=DateTimeOffset.UtcNow;
        var activePeer=new Map(peerAfter) { ["updatedAt"]=observed.AddHours(-5).ToUnixTimeSeconds() };
        var onlineRow=new Map{{"lastSeenAt",observed.ToString("o")},{"activity","idle"}};
        var recentCache=new Map(readerView.CacheData) {
            ["presence"]=new Map{{(string)activePeer["memberId"],onlineRow}},
            ["peers"]=new Map[]{activePeer}, ["presenceReceivedAt"]=observed.ToString("o")
        };
        Func<bool> warns=()=>{
            var output=UsageSync.BuildGroupPayload(readerView.ConfigData,recentCache,
                new Map{{"models",new Map[0]},{"eventCount",0},{"partial",false}},observed.AddHours(-6),observed);
            return (bool)((IEnumerable<Map>)output["members"]).Last()["stale"];
        };
        activePeer["scannedThrough"]=observed.AddMinutes(-60).ToUnixTimeSeconds();
        Check(!warns() && UsageSync.Coverage(activePeer)==observed.AddMinutes(-60).ToUnixTimeSeconds(),
            "Idle display tolerates one scan interval without fabricating calibration coverage");
        onlineRow["activity"]="active";
        Check(warns(),"Active peers keep the ten-minute cutoff");
        onlineRow["activity"]="idle";
        activePeer["scannedThrough"]=observed.AddMinutes(-71).ToUnixTimeSeconds();
        Check(warns(),"An idle heartbeat cannot keep an old scan fresh forever");
        activePeer.Remove("scannedThrough");
        Check(warns(),"An older client without a receipt does not get the idle grace period");
        activePeer.Remove("scanClaim");
        activePeer["scannedThrough"]=observed.ToUnixTimeSeconds();
        activePeer["updatedAt"]=observed.AddMinutes(-20).ToUnixTimeSeconds();
        Check(warns(),"Legacy scan timestamps alone cannot unlock the idle grace period");

        var unused=Act("scanSender","create_invite",new Map{{"label","unused"}});
        Action pullBoth=()=>{Act("scanSender","sync_now"); Act("scanReader","sync_now");};
        Func<bool,bool> agree=expected=>new UsageSync.PeerView(senderHome,keyA).Complete==expected &&
            new UsageSync.PeerView(scanHome,keyA).Complete==expected;
        pullBoth();
        Check(agree(true),"Unclaimed invites do not block training on either device");
        Act("scanThird","join_invite",new Map{{"inviteCode",unused["inviteCode"]}});
        pullBoth();
        Check(agree(false),"Both devices wait for an active member missing its first snapshot");
        var third=Path.Combine(baseRoot,"scanThird");
        var emptyRoot=Directory.CreateDirectory(Path.Combine(third,"logs")).FullName;
        Check(!UsageSync.FlushBeforeIdle(third,emptyRoot,keyA,DateTimeOffset.MinValue,()=>true,true),
            "First valid empty scan after a missing root publishes a snapshot");
        pullBoth();
        Check(agree(true),"A confirmed empty snapshot releases both devices");
        Act("scanThird","update_settings",new Map{{"enabled",false}});
        bool wakeIdle=false;
        using(var sleeping=UsageSync.StartScheduler(third,emptyRoot,keyA,()=>true,idle:true,onEnabled:()=>wakeIdle=true)) {
            Act("scanThird","update_settings",new Map{{"enabled",true}});
            Check(wakeIdle,"Enabling automatic sync while idle arms hourly checks");
        }
        var previousPuts=uploads;
        var oldDigest=Cache("scanSender")["lastUploadHash"];
        // Simulate a background upgrade from a version without the bucket watermark.
        var oldHome=Directory.CreateDirectory(Path.Combine(baseRoot,"oldScan")).FullName;
        var emptyLogs=Directory.CreateDirectory(Path.Combine(oldHome,"logs")).FullName;
        File.Copy(Path.Combine(senderHome,"sync-config.json"),Path.Combine(oldHome,"sync-config.json"));
        var oldState=Cache("scanSender");
        oldState.Remove("ownBlob");
        oldState["lastAttemptAt"]=oldState["lastUploadAttemptAt"]=DateTimeOffset.UtcNow.AddHours(-1).ToString("o");
        File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(oldHome,"sync-cache")).FullName,
            account+".json"),Json.Serialize(oldState));
        using(var scheduled=UsageSync.StartScheduler(oldHome,emptyLogs,keyA,()=>true,initialGraceMs:25)) {
            Check(SpinWait.SpinUntil(()=>object.Equals(UsageSync.Handle(oldHome,emptyLogs,keyA,new Map{{"action","status"}},()=>true)["lastError"],"LOCAL_USAGE_UNAVAILABLE"),5000)
                && uploads==previousPuts,"Scheduled sync protects a legacy snapshot even before the first new watermark");
        }
        foreach(var file in Directory.GetFiles(senderLogs,"*.jsonl",SearchOption.AllDirectories))
            File.WriteAllText(file,"");
        LocalUsage.ReleaseIdle();
        Check(UsageSync.FlushBeforeIdle(senderHome,senderLogs,keyA,DateTimeOffset.MinValue,()=>true,true),
            "Disappearing logs leave the idle scan pending");
        Act("scanSender","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Act("scanReader","sync_now");
        var savedPeer=new UsageSync.PeerView(scanHome,keyA).Members.Single(p=>object.Equals(p["memberId"],peerAfter["memberId"]));
        Check(uploads==previousPuts && object.Equals(Cache("scanSender")["lastUploadHash"],oldDigest) &&
            ((object[])savedPeer["buckets"]).Length==1,"Manual and idle scans both preserve the prior nonempty snapshot");
        Logs("scanSender","gpt-6-astra",20,bucket);
        Act("scanSender","sync_now");
        Check(uploads==previousPuts && Act("scanSender","status")["lastError"]==null,
            "Restored logs clear the warning without a duplicate upload");
        // A v3.3.3 snapshot named the model even when no service tier was logged.
        var upgrade=Path.Combine(baseRoot,"beforeUpgrade");
        var sessions=Directory.CreateDirectory(Path.Combine(upgrade,"logs","sessions")).FullName;
        var fileName=Path.Combine(sessions,"upgrade.jsonl");
        var meta=new Map{{"id","tierUpgrade"},{"model_provider","openai"},{"account_scoped",true},
            {"creator_account_id","fixture-account-a"},{"service_tier","default"}};
        bool timedMeta=true;
        Action<string,int> writeUpgrade=(model,n)=>{
            var lines=new List<string>{
                Json.Serialize(new {type="session_meta",timestamp=timedMeta?bucket.ToString("o"):null,payload=meta}),
                Json.Serialize(new {type="turn_context",payload=new {model=model}}),
                Event(bucket.AddSeconds(10),20,1)};
            if(n>1) lines.Add(Event(bucket.AddSeconds(20),20,n));
            File.WriteAllLines(fileName,lines,new UTF8Encoding(false));
            LocalUsage.ReleaseIdle();
        };
        writeUpgrade("gpt-6-astra",2);
        var upgradeInvite=Act("scanSender","create_invite",new Map{{"label","tierUpgrade"}});
        Act("beforeUpgrade","join_invite",new Map{{"inviteCode",upgradeInvite["inviteCode"]}});
        var legacyState=Cache("beforeUpgrade");
        var fresh=Directory.CreateDirectory(Path.Combine(baseRoot,"tierUpgrade")).FullName;
        File.Copy(Path.Combine(upgrade,"sync-config.json"),Path.Combine(fresh,"sync-config.json"));
        fileName=Path.Combine(Directory.CreateDirectory(Path.Combine(fresh,"logs","sessions")).FullName,"upgrade.jsonl");
        foreach(var field in new[]{"eventCheckpoint","eventChains","ownBlob","lastBucketHash"})
            legacyState.Remove(field);
        File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(fresh,"sync-cache")).FullName,
            account+".json"),Json.Serialize(legacyState));
        var putsBeforeUpgrade=uploads;
        meta.Remove("service_tier");
        writeUpgrade("gpt-6-astra",1);
        var mismatch=Act("tierUpgrade","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Check(object.Equals(mismatch["syncDetail"],"HISTORY"),"Missing history is distinct from unreadable logs and network failures");
        writeUpgrade("gpt-6-sol",2);
        Act("tierUpgrade","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        writeUpgrade("gpt-6-astra",3);
        Act("tierUpgrade","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        meta["service_tier"]="experimental";
        writeUpgrade("gpt-6-astra",2);
        Act("tierUpgrade","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        timedMeta=false;
        writeUpgrade("gpt-6-astra",2);
        Act("tierUpgrade","sync_now",error:"LOCAL_USAGE_UNAVAILABLE");
        Check(uploads==putsBeforeUpgrade,"Missing, unrelated, aggregate and unsupported usage cannot replace legacy rows");
        meta.Remove("service_tier");
        writeUpgrade("gpt-6-astra",2);
        Act("tierUpgrade","sync_now");
        var upgraded=Cache("tierUpgrade");
        Check(uploads==putsBeforeUpgrade+1 && ((string)upgraded["eventCheckpoint"]).Length==64 &&
            !upgraded.ContainsKey("localIncomplete") && !upgraded.ContainsKey("syncDetail") && Act("tierUpgrade","status")["lastError"]==null,
            "Matching tierless events restore legacy sync and establish a checkpoint");
        PendingUploadChecks();
        LegacyIpv6LeaveAndRejoinChecks(url, admin);
        LedgerMigrationChecks();
        LedgerGroupChecks();
        MixedLedgerSlotChecks();
        StructuredGapAndAccuracyChecks(baseRoot);
        Console.WriteLine("Usage sync regressions: "+checks+" checks passed, 0 failed.");
    }

    static void LegacyIpv6LeaveAndRejoinChecks(string validRelayUrl, string adminSecret)
    {
        // v3.7.10 simulated upgrade: enabled & disabled legacy IPv6 groups must report relayIncompatible,
        // send 0 requests to IPv6, leave cleanly preserving exact v3.7.10 local identity paths/handoff/held/pending,
        // preserve retryable state on write failure, and allow joining a valid IPv4/hostname group without double-counting.
        Func<string, string> b64Digest = text => B64(UsageSync.DigestBlob(text));
        foreach (var testCase in new[] {
            new { Name = "ipv6-http-enabled", Relay = "http://[::1]:8787", Enabled = true },
            new { Name = "ipv6-https-disabled", Relay = "https://[2001:db8::1]/relay", Enabled = false }
        })
        {
            var root = Directory.CreateDirectory(Path.Combine(baseRoot, testCase.Name)).FullName;
            var logs = Directory.CreateDirectory(Path.Combine(root, "logs")).FullName;
            var home = Path.GetFullPath(logs).TrimEnd('\\', '/').ToUpperInvariant();
            var groupId = "legacy-group-" + testCase.Name;
            var memberId = "legacy-member-1";
            var tokenProtected = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes("legacy-tok"), null, DataProtectionScope.CurrentUser));
            var keyProtected = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(B64(Enumerable.Range(0, 32).Select(i => (byte)i).ToArray())), null, DataProtectionScope.CurrentUser));
            var legacyCfg = new Map {
                { "role", "member" }, { "relayUrl", testCase.Relay }, { "groupId", groupId }, { "memberId", memberId },
                { "nickname", "LegacyDev" }, { "enabled", testCase.Enabled }, { "shareSamples", true },
                { "syncIntervalMinutes", 5 }, { "memberTokenProtected", tokenProtected }, { "groupKeyProtected", keyProtected }
            };
            File.WriteAllText(Path.Combine(root, "sync-config.json"),
                Json.Serialize(new Map { { "version", 1 }, { "accounts", new Map { { account, legacyCfg } } } }), new UTF8Encoding(false));
            var cacheDir = Directory.CreateDirectory(Path.Combine(root, "sync-cache")).FullName;
            var cachePath = Path.Combine(cacheDir, account + ".json");
            File.WriteAllText(cachePath, Json.Serialize(new Map {
                { "groupId", groupId }, { "memberId", memberId }, { "heldDays", new[] { "2026-12-20" } }, { "heldSlots", new long[] { 1766188800L } },
                { "peers", new[] { new Map { { "memberId", "prior" }, { "nickname", "Other" }, { "relayUpdatedAt", null } } } }
            }), new UTF8Encoding(false));

            // Exact v3.7.10 identity paths for the legacy IPv6 URL
            var legacyGroupUrl = testCase.Relay.TrimEnd('/') + "/v1/groups/" + groupId;
            var expectedRetiredPath = Path.Combine(root, "sync-retired", account, b64Digest(legacyGroupUrl) + ".json");
            var expectedHandoffBase = b64Digest(account + "|" + legacyGroupUrl + "|" + home);
            var expectedHandoffPath = Path.Combine(baseRoot, "CodexUsageCard-Handoffs", expectedHandoffBase + ".json");
            var expectedHeldPath = Path.Combine(root, "sync-retired", account, expectedHandoffBase + ".held");
            var expectedClaimPath = Path.Combine(baseRoot, "CodexUsageCard-Handoffs", b64Digest(account + "|" + legacyGroupUrl + "|invite|" + memberId) + ".pending");
            Directory.CreateDirectory(Path.GetDirectoryName(expectedClaimPath));
            File.WriteAllText(expectedClaimPath, "{\"receipt\":\"0000000000.pending-proof\"}", new UTF8Encoding(false));

            var statusBefore = UsageSync.Handle(root, logs, keyA, new Map { { "action", "status" } }, () => true);
            Check((bool)statusBefore["ok"] && (bool)statusBefore["configured"] && object.Equals(statusBefore["relayIncompatible"], true),
                testCase.Name + " status reports incompatible legacy IPv6 relay");

            var reqBefore = requests;
            if (testCase.Enabled)
            {
                var syncFail = UsageSync.Handle(root, logs, keyA, new Map { { "action", "sync_now" } }, () => true);
                Check(!(bool)syncFail["ok"] && (string)syncFail["errorCode"] == "SYNC_RELAY_URL_INVALID" && requests == reqBefore,
                    testCase.Name + " sync_now rejects IPv6 with 0 network requests");
            }

            // Permit initial reads but block replacement of each file at the actual commit point.
            var membershipPath = Path.Combine(root, "account-calibration", account, "membership.json");
            Directory.CreateDirectory(Path.GetDirectoryName(membershipPath));
            File.WriteAllText(membershipPath, "{\"changedAt\":1}");
            foreach (var blocked in new[] { Path.Combine(root, "sync-config.json"), membershipPath, cachePath })
            {
                using (var held = File.Open(blocked, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    var failedLeave = UsageSync.Handle(root, logs, keyA, new Map { { "action", "leave_group" } }, () => true);
                    Check(!(bool)failedLeave["ok"], testCase.Name + " leave_group reports failure on " + Path.GetFileName(blocked));
                }
                var afterFailure = UsageSync.Handle(root, logs, keyA, new Map { { "action", "status" } }, () => true);
                Check((bool)afterFailure["configured"] && File.Exists(cachePath) && File.ReadAllText(membershipPath) == "{\"changedAt\":1}",
                    testCase.Name + " leave failure preserves membership, cache and config for " + Path.GetFileName(blocked));
            }

            // Retry leave_group after lock released -> succeeds with 0 network requests and exact v3.7.10 local paths!
            var left = UsageSync.Handle(root, logs, keyA, new Map { { "action", "leave_group" } }, () => true);
            Check((bool)left["ok"] && !(bool)left["configured"] && requests == reqBefore,
                testCase.Name + " leave_group succeeds offline with 0 network requests: " + Json.Serialize(left));
            Check(!File.Exists(cachePath) && File.ReadAllText(membershipPath) != "{\"changedAt\":1}",
                testCase.Name + " successful leave removes stale peers and commits the membership boundary");
            Check(File.Exists(expectedRetiredPath) && File.Exists(expectedHandoffPath) && File.Exists(expectedHeldPath) && File.Exists(expectedClaimPath),
                testCase.Name + " leave_group preserves exact v3.7.10 IPv6 retirement, handoff, held and pending files");

            // Can now join a valid IPv4 group and leave+rejoin it cleanly without double-counting!
            var validOwnerRoot = Directory.CreateDirectory(Path.Combine(baseRoot, testCase.Name + "-owner")).FullName;
            var validOwnerLogs = Directory.CreateDirectory(Path.Combine(validOwnerRoot, "logs")).FullName;
            var created = UsageSync.Handle(validOwnerRoot, validOwnerLogs, keyA, new Map {
                { "action", "create_group" }, { "relayUrl", validRelayUrl }, { "adminSecret", adminSecret }, { "nickname", "Owner" }
            }, () => true);
            Check((bool)created["ok"], testCase.Name + " owner creates valid IPv4 group");
            var inv1 = UsageSync.Handle(validOwnerRoot, validOwnerLogs, keyA, new Map { { "action", "create_invite" }, { "label", "Migrated1" } }, () => true);
            var joined1 = UsageSync.Handle(root, logs, keyA, new Map { { "action", "join_invite" }, { "inviteCode", inv1["inviteCode"] } }, () => true);
            Check((bool)joined1["ok"] && (bool)joined1["configured"] && !joined1.ContainsKey("relayIncompatible"),
                testCase.Name + " former IPv6 member joins valid IPv4 group cleanly");
            var leftValid = UsageSync.Handle(root, logs, keyA, new Map { { "action", "leave_group" } }, () => true);
            Check((bool)leftValid["ok"] && !(bool)leftValid["configured"], testCase.Name + " leave valid group before rejoin");
            var inv2 = UsageSync.Handle(validOwnerRoot, validOwnerLogs, keyA, new Map { { "action", "create_invite" }, { "label", "Migrated2" } }, () => true);
            var joined2 = UsageSync.Handle(root, logs, keyA, new Map { { "action", "join_invite" }, { "inviteCode", inv2["inviteCode"] } }, () => true);
            Check((bool)joined2["ok"], testCase.Name + " rejoin valid group succeeds");
            var ownerSynced = UsageSync.Handle(validOwnerRoot, validOwnerLogs, keyA, new Map { { "action", "sync_now" } }, () => true);
            Check((bool)ownerSynced["ok"], testCase.Name + " owner sync after rejoin succeeds");
            var ownerPeers = new UsageSync.PeerView(validOwnerRoot, keyA).Members.ToArray();
            Check(ownerPeers.Length == 1 && (string)ownerPeers[0]["memberId"] == (string)joined2["memberId"],
                testCase.Name + " rejoin collapses prior slot without double-counting peer snapshots");
        }
        Console.WriteLine("PASS v3.7.10 legacy IPv6 group status/leave/rejoin, write-failure retry and zero IPv6 requests");
    }

    static void StructuredGapAndAccuracyChecks(string root)
    {
        // 1. v3 structured gapInfo wire validation, degradation, held separation, and local/remote parity.
        var wireKey=Enumerable.Range(0,32).Select(i=>(byte)i).ToArray();
        var updated=new DateTimeOffset(2026,12,22,12,0,0,TimeSpan.Zero);
        long s05=new DateTimeOffset(2026,12,22,11,5,0,TimeSpan.Zero).ToUnixTimeSeconds();
        long s10=new DateTimeOffset(2026,12,22,11,10,0,TimeSpan.Zero).ToUnixTimeSeconds();
        long s15=new DateTimeOffset(2026,12,22,11,15,0,TimeSpan.Zero).ToUnixTimeSeconds();
        long sHeld=new DateTimeOffset(2026,12,20,10,0,0,TimeSpan.Zero).ToUnixTimeSeconds();
        long sExact=new DateTimeOffset(2026,12,21,8,0,0,TimeSpan.Zero).ToUnixTimeSeconds();
        var snap=new Map {
            {"format","codex-bar-sync"},{"v",3},{"accountHash",account},{"memberId","M"},{"nickname","Peer"},
            {"bucketSeconds",300},{"retentionDays",90},{"models",new object[0]},{"buckets",new object[0]},
            {"partialDays",new object[]{"2026-12-19","2026-12-20","2026-12-21","2026-12-22"}},
            {"gapSlots",new object[]{sHeld,sExact,s05,s10,s15}},
            {"gapInfo",new Map{
                {"v",1},
                {"slots",new object[]{sExact}},
                {"ranges",new object[]{new object[]{s05,s15}}},
                {"held",new object[]{sHeld}},
                {"wholeDays",new object[]{"2026-12-19"}}
            }}
        };
        bool omitted;
        var body=UsageSync.UploadBody(snap,updated.ToUnixTimeSeconds(),wireKey,"G","M",null,out omitted);
        Check(body!=null && body.ContainsKey("paidBlob") && !omitted,"Structured gapInfo packs into v3 paidBlob");
        var peer=UsageSync.Decrypt((string)body["blob"],wireKey,"G","M",account);
        UsageSync.AttachPaid(peer,(string)body["blob"],(string)body["paidBlob"],wireKey,"G","M");
        var peerGapInfo=peer.ContainsKey("gapInfo") ? peer["gapInfo"] as Map : null;
        Check(peerGapInfo!=null && ((object[])peerGapInfo["held"]).Length==1 && ((object[])peerGapInfo["ranges"]).Length==1 &&
            ((object[])peerGapInfo["slots"]).Length==1 && ((object[])peerGapInfo["wholeDays"]).Length==1,
            "Receiver preserves structured gapInfo separating slots, ranges, held, and wholeDays");

        // Independent wholeDay on the SAME date as held/slots/ranges must NEVER be cleared.
        var sameDaySnap=new Map(snap) {
            ["partialDays"]=new object[]{"2026-12-19","2026-12-20","2026-12-21","2026-12-22"},
            ["gapInfo"]=new Map {
                {"v",1},
                {"slots",new object[]{sExact}},
                {"ranges",new object[]{new object[]{s05,s15}}},
                {"held",new object[]{sHeld}},
                {"wholeDays",new object[]{"2026-12-19","2026-12-20"}}
            }
        };
        var sameDayBody=UsageSync.UploadBody(sameDaySnap,updated.ToUnixTimeSeconds(),wireKey,"G","M",null,out omitted);
        var sameDayPeer=UsageSync.Decrypt((string)sameDayBody["blob"],wireKey,"G","M",account);
        UsageSync.AttachPaid(sameDayPeer,(string)sameDayBody["blob"],(string)sameDayBody["paidBlob"],wireKey,"G","M");
        var peerGaps=new UsageSync.GapDays();
        UsageSync.CheckStructuredPeerGaps(sameDayPeer,peerGaps,sExact,sHeld,s05,s15);

        // Tampered gapInfo must be rejected on wire receipt.
        foreach (var bad in new Map[]{
            new Map{{"v",2}},
            new Map{{"v",1},{"unknown",1}},
            new Map{{"v",1},{"slots",new object[]{s05+1}}},
            new Map{{"v",1},{"ranges",new object[]{new object[]{s15,s05}}}},
            new Map{{"v",1},{"wholeDays",new object[]{"2026-12-18"}}},
            new Map{{"v",1},{"openUntil",s15}}
        }) {
            var badExtra=new Map{{"snapshot",B64(UsageSync.DigestBlob((string)body["blob"]))},{"ranges",new object[0]},{"gapInfo",bad}};
            var badPaid=UsageSync.Encrypt(Json.Serialize(badExtra),wireKey,"G","M");
            var target=UsageSync.Decrypt((string)body["blob"],wireKey,"G","M",account);
            Reject(()=>UsageSync.AttachPaid(target,(string)body["blob"],badPaid,wireKey,"G","M"),"Reject malformed gapInfo");
        }

        // Missing paidBlob degrades safely to conservative partialDays.
        var noAttachPeer=UsageSync.Decrypt((string)body["blob"],wireKey,"G","M",account);
        UsageSync.CheckLegacyDegradation(noAttachPeer,s05);

        // 2. Persistent LastAccuracy snapshot across temporary coverage loss, real paid revocation, and recovery.
        UsageSync.PersistentAccuracyChecks(Path.Combine(root,"persistent-accuracy"));
        UsageSync.PersistentAccuracyChecks(Path.Combine(root,"peer-coverage"),true);
        UsageSync.GapUnionOverflowChecks();
    }
}
'@
$code = $code.Replace('        public static void EstimateChoices(string root,string plan)', @'
        public static void CheckStructuredPeerGaps(Map peer, GapDays gaps, long sExact, long sHeld, long s05, long s15)
        {
            AddPeerGaps(peer, gaps);
            const long width = 5 * TimeSpan.TicksPerMinute;
            Check(gaps.Contains("2026-12-19") && gaps.Contains("2026-12-20") && !gaps.Contains("2026-12-21") && !gaps.Contains("2026-12-22"),
                "Independent wholeDay on 2026-12-20 survives alongside held slot while 12/21 and 12/22 remain localized");
            // Optional detail must never erase an additional slot from an older sender.
            var independent = new GapDays();
            var mixed = new Map(peer) { ["gapSlots"] = new object[]{sExact, s05 - 600} };
            AddPeerGaps(mixed, independent);
            Check(MissingUsage(independent,Epoch.AddSeconds(s05-600).UtcTicks,Epoch.AddSeconds(s05-570).UtcTicks),
                "Union a legacy gap with structured detail on the same date");
            var retained = new GapDays();
            AddPeerGaps(new Map { {"gapInfo",new Map{{"v",1},{"held",new object[]{sHeld}}}} },retained);
            Check(retained.HeldSlots.Count==1 && !MissingUsage(retained,Epoch.AddSeconds(sHeld).UtcTicks,Epoch.AddSeconds(sHeld+60).UtcTicks),
                "Retention alone never vetoes a comparison without a usage gap");
            Check(gaps.Slots.Contains(Epoch.AddSeconds(sExact).UtcTicks / width) &&
                gaps.HeldSlots.Contains(Epoch.AddSeconds(sHeld).UtcTicks / width) &&
                gaps.Slots.Contains(Epoch.AddSeconds(sHeld).UtcTicks / width),
                "Preserve both receipt status and an independent unresolved gap in the same slot");
            Check(MissingUsage(gaps, Epoch.AddSeconds(sHeld).UtcTicks, Epoch.AddSeconds(sHeld + 60).UtcTicks) &&
                MissingUsage(gaps, Epoch.AddSeconds(sExact).UtcTicks, Epoch.AddSeconds(sExact + 60).UtcTicks) &&
                MissingUsage(gaps, Epoch.AddSeconds(s05 + 300).UtcTicks, Epoch.AddSeconds(s05 + 420).UtcTicks) &&
                !MissingUsage(gaps, Epoch.AddSeconds(s05 - 600).UtcTicks, Epoch.AddSeconds(s05 - 60).UtcTicks) &&
                !MissingUsage(gaps, Epoch.AddSeconds(s15 + 300).UtcTicks, Epoch.AddSeconds(s15 + 600).UtcTicks) &&
                MissingUsage(gaps, Epoch.AddSeconds(sHeld - 3600).UtcTicks, Epoch.AddSeconds(sHeld - 3300).UtcTicks),
                "MissingUsage honors slots, held, ranges, and independent wholeDays consistently");
        }
        public static void CheckLegacyDegradation(Map peer, long s05)
        {
            var gaps = new GapDays();
            AddPeerGaps(peer, gaps);
            Check(gaps.Contains("2026-12-22") && MissingUsage(gaps, Epoch.AddSeconds(s05 - 3600).UtcTicks, Epoch.AddSeconds(s05 - 3300).UtcTicks),
                "Missing paidBlob degrades safely to conservative whole-day partialDays protection");
        }
        public static void PersistentAccuracyChecks(string root,bool staggered=false)
        {
            const string model="gpt-6.3-astra";
            var now=DateTimeOffset.Now.AddMinutes(-10);
            var first=new DateTimeOffset(now.LocalDateTime.Date.AddDays(-4).AddHours(7));
            long reset=first.AddDays(7).ToUnixTimeSeconds();
            var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
            var source=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,1800d}}},
                {"models",new Map{{model,5000000}}},{"status","ok"},{"referenceKind","current"}};
            var cfg=new Map{{"groupId","acc-persist-group"},{"memberId","host"},{"role","admin"},{"enabled",true}};
            var logs=Directory.CreateDirectory(Path.Combine(root,"logs")).FullName;
            Directory.CreateDirectory(Path.Combine(root,"account-usage-history",account));
            ReferencePlans.Write(root,keyA,"pro200");
            SaveConfig(root,account,cfg);
            Func<DateTimeOffset,Map[],bool,Map> fit=(when,peers,paidOnHoldout)=>{
                var b=new LocalUsage.Billing();
                var rows=new List<Charge>();
                int used=0;
                for(int i=0;i<4;i++){
                    var at=first.AddDays(i).AddHours(2);
                    if(at>when) break;
                    b.Observe(at,used,reset,0);
                    rows.Add(new Charge(at.AddMinutes(2).UtcTicks,model,25000000,0,0,0,0));
                    used+=10;
                    b.Observe(at.AddMinutes(5),used,reset,0);
                    if (paidOnHoldout && i==2) b.ObservePaid(at.ToUnixTimeSeconds(),at.AddMinutes(6).ToUnixTimeSeconds());
                }
                b.Observe(when,used,reset,0);
                var official=b.Points.ToList();
                var samples=b.Points;
                b.Resolve(first,when);
                return ApplyCycle(root,keyA,source,cycle,when,when,when,
                    samples,b,rows,peers,true,new GapDays(),official,logs,new PeerView(root,keyA));
            };
            // Day 2: creates first forecast; Day 3: records 1 valid holdout; Day 4 (now): current accuracy has 2 samples or 1 sample
            if (staggered)
            {
                // Two members correct different prefixes within one relay timestamp.
                // Use the real v3 attachment so old partial dates/slots cannot linger.
                var wireKey=new byte[32];
                var cache=new Map(cfg) { ["etag"]="unchanged", ["lastSyncAt"]=now.ToString("o") };
                Func<string,int,Map> send=(id,day)=>{
                    var snapshot=new Map { ["format"]="codex-bar-sync",["v"]=3,["accountHash"]=account,
                        ["memberId"]=id,["nickname"]=id,["bucketSeconds"]=300,["retentionDays"]=90,
                        ["models"]=new object[0],["buckets"]=new object[0],["partialDays"]=new object[0] };
                    if (day>=0)
                    {
                        var end=first.AddDays(day).AddHours(2);
                        var slot=end.ToUnixTimeSeconds()/300*300;
                        snapshot["partialDays"]=Enumerable.Range(0,91).Select(i=>now.UtcDateTime.Date.AddDays(i-90))
                            .Where(d=>d<=end.UtcDateTime.Date).Select(d=>d.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)).ToArray();
                        snapshot["gapInfo"]=new Map { ["v"]=1, ["openUntil"]=slot };
                        snapshot["gapSlots"]=Enumerable.Range(0,(int)(slot%86400/300)+1).Select(i=>slot-slot%86400+i*300).ToArray();
                    }
                    bool omitted;
                    var body=UploadBody(snapshot,now.ToUnixTimeSeconds(),wireKey,"G",id,null,out omitted);
                    body["memberId"]=id;
                    var peer=OpenSnapshot(body,wireKey,"G",account);
                    peer["relayUpdatedAt"]=now.ToUniversalTime().ToString("o");
                    peer["scanBinding"]=B64(DigestBlob(Str(body,"blob")+"|"+Str(body,"paidBlob")));
                    return peer;
                };
                Action<Map[]> save=items=>{ cache["peers"]=items; SaveCache(CachePath(root,account),cache); };
                var clear=new[]{send("A",-1),send("B",-1)};
                save(clear);
                fit(first.AddDays(2),clear,false);
                fit(first.AddDays(3),clear,false);
                fit(now,clear,false);
                Func<Map> read=()=>Status(root,"status",cfg,cache,logs,keyA);
                Check(Str(read()["estimateAccuracy"] as Map,"status")=="current","Full coverage has a current comparison");
                var revision=new PeerView(root,keyA).Revision;
                var corrected=new Map(clear[0]) { ["paidRanges"]=new object[]{new object[]{
                    first.AddDays(2).AddHours(2).ToUnixTimeSeconds(),first.AddDays(2).AddHours(2).AddMinutes(6).ToUnixTimeSeconds()}} };
                save(new[]{corrected,clear[1]});
                Check(Field(read(),"estimateAccuracy")==null,"A paid correction invalidates the previous comparison even before the next worker scan");
                var both=new[]{send("A",3),send("B",1)};
                save(both);
                var pending=read();
                Check(new PeerView(root,keyA).Revision!=revision && Str(pending["estimateAccuracy"] as Map,"status")=="historical",
                    "A new binding invalidates cached coverage and current error before the worker runs");
                Func<Map,string,Map> member=(reply,id)=>ArrayField(reply,"members").Cast<Map>().Single(p=>Str(p,"memberId")==id);
                Check(Count(member(pending,"A")["gapTraining"])>Count(member(pending,"B")["gapTraining"]) &&
                    Count(member(pending,"A")["gapValidation"])>0 && Count(member(pending,"B")["gapValidation"])==0,
                    "Overlap is computed per member, without double-counting the other sender");
                fit(now,both,false);
                var paused=read();
                Check(Count(member(paused,"A")["gapValidation"])==Count(member(pending,"A")["gapValidation"]) &&
                    Str(paused["estimateAccuracy"] as Map,"status")=="historical",
                    "The next worker scan keeps the suspended validation count and dated comparison");
                var one=new[]{clear[0],both[1]};
                save(one);
                fit(now.AddSeconds(1),one,false);
                var partial=read();
                Check(!member(partial,"A").ContainsKey("gapBefore") && member(partial,"B").ContainsKey("gapBefore") &&
                    Str(partial["estimateAccuracy"] as Map,"status")=="current",
                    "Partial recovery restores independent validation but preserves the other member's earlier gap");
                save(clear);
                fit(now.AddSeconds(2),clear,false);
                var restored=read();
                Check(ArrayField(restored,"members").Cast<Map>().All(m=>!m.ContainsKey("gapTraining") && !m.ContainsKey("gapBefore")) &&
                    Str(restored["estimateAccuracy"] as Map,"status")=="current","A clean replacement retracts both prior gap formats");
                return;
            }
            fit(first.AddDays(2),new Map[0],false);
            fit(first.AddDays(3),new Map[0],false);
            var accBefore=OwnerAccuracy(root,account,keyA,first.AddDays(3),cfg,new Map());
            Check(accBefore!=null && Count(accBefore["sampleCount"])==1 && Str(accBefore,"status")=="current",
                "Current accuracy reports status=current before coverage loss");

            foreach (string field in new[]{"groupId","memberId"})
            {
                SaveConfig(root,account,new Map(cfg){[field]="different"});
                Check(Field(Handle(root,logs,keyA,new Map{{"action","status"}},()=>true),"estimateAccuracy")==null,
                    "Current accuracy never crosses a group or owner boundary");
                SaveConfig(root,account,cfg);
            }
            var beforeScan=Field(Handle(root,logs,keyA,new Map{{"action","status"}},()=>true),"estimateAccuracy") as Map;
            Check(Str(beforeScan,"status")=="historical" && Str(beforeScan,"asOf")==Str(accBefore,"asOf"),
                "Midnight without a new scan cannot stamp yesterday's validation as current");
            // Temporary peer coverage gap masks all days on Day 4 (today):
            var gapPeer=new[]{new Map{{"v",3},{"memberId","peer"},{"models",new object[]{model}},{"buckets",new object[0]},
                {"updatedAt",now.ToUnixTimeSeconds()},{"relayUpdatedAt",now.ToUniversalTime().ToString("o")},
                {"partialDays",Enumerable.Range(0,5).Select(i=>first.AddDays(i).UtcDateTime.ToString("yyyy-MM-dd")).ToArray()}}};
            fit(now,gapPeer,false);
            var statusDuring=Handle(root,logs,keyA,new Map{{"action","status"}},()=>true);
            Check(ArrayField(statusDuring,"carriedDates").Contains(first.AddDays(3).LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)),
                "A fully blocked day shows the original date of the carried quote");
            var accDuring=Field(statusDuring,"estimateAccuracy") as Map;
            Check(accDuring!=null && Str(accDuring,"status")=="historical" &&
                Count(accDuring["sampleCount"])==1 &&
                Str(accDuring,"asOf")==first.AddDays(3).LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture) &&
                Math.Abs(Convert.ToDouble(accDuring["rollingMaePp"])-Convert.ToDouble(accBefore["rollingMaePp"]))<1e-9 &&
                Math.Abs(Convert.ToDouble(accDuring["modelDialMaePp"])-Convert.ToDouble(accBefore["modelDialMaePp"]))<1e-9,
                "Temporary coverage loss preserves dated last valid accuracy with original date, sample count, and actual MAEs");
            var bookFile=Path.Combine(root,"account-calibration",account,"pro200","rolling-v1.json");
            var pausedJson=File.ReadAllText(bookFile);
            fit(now,gapPeer,false);
            Check(File.ReadAllText(bookFile)==pausedJson,"Identical temporary-gap scan does not churn rolling-v1.json");

            foreach (string boundary in new[]{"future","cycle","owner","plan","incomplete"})
            {
                var prior=Json.Deserialize<RollingBook>(pausedJson);
                if (boundary=="future") prior.LastAccuracy.ComputedAt=now.AddDays(1).UtcTicks;
                if (boundary=="cycle") prior.LastAccuracy.CycleReset-=604800;
                if (boundary=="plan") prior.LastAccuracy.PlanChangeAt=now.AddDays(-1).UtcTicks;
                if (boundary=="incomplete") prior.LastAccuracy.Samples.Clear();
                if (boundary=="owner") SaveConfig(root,account,new Map(cfg){["memberId"]="different"});
                Write(bookFile,prior);
                Check(Field(Handle(root,logs,keyA,new Map{{"action","status"}},()=>true),"estimateAccuracy")==null,
                    "Blocked historical accuracy with mismatched "+boundary);
                SaveConfig(root,account,cfg);
            }
            File.WriteAllText(bookFile,pausedJson,Utf8);
            // A subsequent worker can reuse an unchanged closed scan. Its suspended
            // samples are absent from live gaps, but still belong to the saved score.
            var frozen=Json.Deserialize<RollingBook>(pausedJson);
            var active=new ClosedPeriod { Reset=reset+604800,
                Trial=new Trial { Official=new List<LocalUsage.WeeklyLogSample>() } };
            Check(CanRetainAccuracySnapshot(frozen.LastAccuracy,frozen.Forecasts,frozen.Holdouts,
                frozen.SuspendedHoldouts,null,active,new GapDays(),active.Trial),
                "Unchanged closed-period coverage preserves its last comparison across worker refreshes");
            // Partial recovery keeps the date of the unaffected, previously verified comparison.
            var partialPeer=new[]{new Map{{"v",3},{"memberId","peer"},{"models",new object[]{model}},{"buckets",new object[0]},
                {"updatedAt",now.ToUnixTimeSeconds()},{"relayUpdatedAt",now.ToUniversalTime().ToString("o")},
                {"partialDays",Enumerable.Range(2,3).Select(i=>first.AddDays(i).UtcDateTime.ToString("yyyy-MM-dd")).ToArray()}}};
            fit(now.AddSeconds(30),partialPeer,false);
            var accPartial=Field(Handle(root,logs,keyA,new Map{{"action","status"}},()=>true),"estimateAccuracy") as Map;
            Check(accPartial!=null && Str(accPartial,"status")=="historical" && Str(accPartial,"asOf")==Str(accDuring,"asOf") &&
                Count(accPartial["sampleCount"])==1,"Partial recovery retains original dated last valid accuracy");

            // Plan tier switch isolates historical accuracy (pro100 never sees pro200's LastAccuracy).
            ReferencePlans.Write(root,keyA,"pro100");
            Check(Field(Handle(root,logs,keyA,new Map{{"action","status"}},()=>true),"estimateAccuracy")==null,
                "Plan tier switch isolates historical accuracy from other tiers");
            ReferencePlans.Write(root,keyA,"pro200");

            // Real paid correction overlapping the suspended holdout MUST revoke LastAccuracy!
            fit(now.AddMinutes(1),gapPeer,true);
            var statusRevoked=Handle(root,logs,keyA,new Map{{"action","status"}},()=>true);
            Check(Field(statusRevoked,"estimateAccuracy")==null,
                "Paid correction overlapping suspended holdout revokes last valid accuracy");

            // Full recovery without paid correction restores current accuracy!
            fit(now.AddMinutes(2),new Map[0],false);
            var statusRecovered=Handle(root,logs,keyA,new Map{{"action","status"}},()=>true);
            var accRecovered=Field(statusRecovered,"estimateAccuracy") as Map;
            Check(accRecovered!=null && Str(accRecovered,"status")=="current" && Count(accRecovered["sampleCount"])>=1,
                "Full recovery without paid correction restores current accuracy");

            // Group membership change revokes historical accuracy during coverage loss.
            fit(now.AddMinutes(3),gapPeer,false);
            Check(Str(Field(Handle(root,logs,keyA,new Map{{"action","status"}},()=>true),"estimateAccuracy") as Map,"status")=="historical",
                "Re-entering coverage loss preserves recovered LastAccuracy");
            Write(Path.Combine(root,"account-calibration",account,"membership.json"),new Map{{"changedAt",now.AddMinutes(4).UtcTicks}});
            Check(Field(Handle(root,logs,keyA,new Map{{"action","status"}},()=>true),"estimateAccuracy")==null,
                "Membership boundary change immediately blocks stale historical accuracy");
            fit(now.AddMinutes(5),gapPeer,false);
            var afterMember=Json.Deserialize<RollingBook>(File.ReadAllText(bookFile));
            Check(afterMember.LastAccuracy==null,"Membership boundary change revokes persisted LastAccuracy on disk");
        }
        public static void GapUnionOverflowChecks()
        {
            var wireKey=new byte[32];
            for (int i=0;i<wireKey.Length;i++) wireKey[i]=(byte)(i+7);
            var origin=new DateTimeOffset(2026,12,22,12,0,0,TimeSpan.Zero);
            var updated=origin.AddMinutes(30).ToUnixTimeSeconds();
            var slotA=origin.AddMinutes(5).ToUnixTimeSeconds();
            var slotB=origin.AddMinutes(10).ToUnixTimeSeconds();
            var days=Enumerable.Range(0,91).Select(i=>origin.AddDays(i-90).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)).Cast<object>().ToArray();
            var common=Enumerable.Range(1,24800).Reverse().Select(i=>slotA-300L*i).ToArray();
            var mixed=new Map {
                ["format"]="codex-bar-sync", ["v"]=3, ["accountHash"]=account, ["memberId"]="m1", ["nickname"]="m1",
                ["bucketSeconds"]=300, ["retentionDays"]=90, ["models"]=new object[0], ["buckets"]=new object[0],
                ["partialDays"]=days,
                ["gapSlots"]=common.Concat(new[]{slotA}).ToArray(),
                ["gapInfo"]=new Map { ["v"]=1, ["slots"]=common.Concat(new[]{slotB}).ToArray() }
            };
            var rateReset=updated+3600;
            mixed["teamRates"]=new Map { {"group","G"},{"account",account},{"plan","pro200"},{"reset",rateReset},
                {"days",new[]{new Map { {"from",updated-3600},{"to",rateReset},{"status","ok"},{"basis","account"},
                    {"referenceKind","current"},{"apiModels",new Map{{"gpt-6.3-astra",1500}}},{"calibrated",new[]{"gpt-6.3-astra"}} }}} };
            var local=LocalGapSnapshot(mixed);
            bool omitted;
            var body=UploadBody(mixed,updated,wireKey,"G","m1",null,out omitted);
            Check(body!=null && body.ContainsKey("paidBlob"),"Oversized mixed gapSlots+gapInfo must compact into v3 attachment");
            body["memberId"]="m1";
            var remote=OpenSnapshot(body,wireKey,"G",account);
            var own=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{"gpt-6.3-astra",1000}}}};
            var selected=TeamReference(Field(remote,"teamRates") as Map,own,origin,rateReset);
            Check(!omitted && Convert.ToDouble(((Map)selected["apiModels"])["gpt-6.3-astra"])==1500,
                "Compact duplicate gap formats before dropping an owner offer that fits");
            Check(UploadBody(mixed,updated+1,wireKey,"G","m1",Str(body,"contentHash"),out omitted)==null && !omitted,
                "An unchanged compacted offer must not trigger repeated uploads");
            foreach (var view in new[]{local,remote})
            {
                var mask=CalibrationGaps(new Map());
                AddPeerGaps(view,mask);
                Check(MissingUsage(mask,origin.AddMinutes(6).UtcTicks,origin.AddMinutes(7).UtcTicks),
                    "Union lost unique gapSlots slot at minute 6");
                Check(MissingUsage(mask,origin.AddMinutes(11).UtcTicks,origin.AddMinutes(12).UtcTicks),
                    "Union lost unique gapInfo slot at minute 11");
                Check(!MissingUsage(mask,origin.AddMinutes(16).UtcTicks,origin.AddMinutes(17).UtcTicks),
                    "Union must not reverse-widen unaffected minute 16 on the same day");
            }
            // Non-contiguous slots exceeding v3 budget even after range compaction fall back safely to partialDays without losing protection,
            // while preserving paidRanges/priorRanges evidence!
            var sparse=Enumerable.Range(0,12800).Reverse().Select(i=>slotA-600L*i).ToArray();
            var rng=new Random(12345);
            const string alpha="abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
            Func<int,string> randModel=idx=>{
                var chars=new char[70];
                for (int k=0;k<chars.Length;k++) chars[k]=alpha[rng.Next(alpha.Length)];
                return "m"+idx.ToString(CultureInfo.InvariantCulture)+"."+new string(chars);
            };
            var padModels=Enumerable.Range(0,6650).Select(randModel).Cast<object>().ToArray();
            var huge=new Map {
                ["format"]="codex-bar-sync", ["v"]=3, ["accountHash"]=account, ["memberId"]="m2", ["nickname"]="m2",
                ["bucketSeconds"]=300, ["retentionDays"]=90, ["models"]=padModels, ["buckets"]=new object[0],
                ["partialDays"]=days,
                ["gapSlots"]=sparse,
                ["gapInfo"]=new Map { ["v"]=1, ["slots"]=sparse },
                ["paidRanges"]=new[]{new[]{origin.AddHours(-2).ToUnixTimeSeconds(),origin.AddHours(-1).ToUnixTimeSeconds()}},
                ["priorRanges"]=new long[0][]
            };
            var hugeBody=UploadBody(huge,updated,wireKey,"G","m2",null,out omitted);
            Check(hugeBody!=null && hugeBody.ContainsKey("paidBlob"),"Post-compaction fallback retains paidBlob within relay budget");
            hugeBody["memberId"]="m2";
            var hugePeer=OpenSnapshot(hugeBody,wireKey,"G",account);
            Check(!hugePeer.ContainsKey("gapInfo") && !hugePeer.ContainsKey("gapSlots"),
                "Uncompactable overflow fell back past gapInfo/gapSlots to partialDays");
            var hugeMask=CalibrationGaps(new Map());
            AddPeerGaps(hugePeer,hugeMask);
            Check(MissingUsage(hugeMask,origin.AddMinutes(6).UtcTicks,origin.AddMinutes(7).UtcTicks),
                "Uncompactable overflow fallback preserves conservative day-level protection");
            Check(ArrayField(hugePeer,"paidRanges").Length==1,
                "Overflow gap fallback preserves paidRanges evidence");
            // Held slots alone never narrow an independent whole-day gap or create false veto without gap evidence.
            var wholePlusHeld=new Map {
                ["partialDays"]=new object[]{"2026-12-22"},
                ["gapInfo"]=new Map { ["v"]=1, ["held"]=new object[]{slotA} }
            };
            var whMask=CalibrationGaps(new Map());
            AddPeerGaps(wholePlusHeld,whMask);
            Check(MissingUsage(whMask,origin.AddMinutes(16).UtcTicks,origin.AddMinutes(17).UtcTicks),
                "Held marker alone must not narrow a whole-day partialDays gap");
            var heldOnly=new Map {
                ["partialDays"]=new object[0],
                ["gapInfo"]=new Map { ["v"]=1, ["held"]=new object[]{slotA} }
            };
            var hoMask=CalibrationGaps(new Map());
            AddPeerGaps(heldOnly,hoMask);
            Check(!MissingUsage(hoMask,origin.AddMinutes(6).UtcTicks,origin.AddMinutes(7).UtcTicks),
                "Held marker alone must not invent a gap veto");
        }
        public static void RollingEvidenceChecks(string root)
        {
            const string model="gpt-6-astra";
            var nowLocal=DateTimeOffset.Now;
            var todayStart=new DateTimeOffset(nowLocal.Date,TimeZoneInfo.Local.GetUtcOffset(nowLocal.Date));
            var first=todayStart.AddDays(-4).ToUniversalTime();
            long reset=first.AddDays(7).ToUnixTimeSeconds();
            var cycle=new Map{{"startAt",first.ToString("o")},{"resetAt",reset},{"kind","weekly"}};
            var wireKey=Enumerable.Range(20,32).Select(i=>(byte)i).ToArray();

            // S1: Solo Plus & Solo local Pro200 (no sync peers) mint SampleProof,
            // survive unrelated later local initial balances, and reject in-interval / backdated ones.
            foreach (string plan in new[]{"plus","pro200"})
            {
                var soloRoot=Path.Combine(root,"solo-"+plan);
                var soloKey=AccountFingerprint("solo-proof-"+plan);
                var soloHash=AccountHash(soloKey);
                var soloSource=new Map{{"selectedPlan",plan},{"apiModels",new Map{{model,plan=="plus"?200d:1800d}}},
                    {"models",new Map{{model,5000000L}}},{"status","ok"},{"referenceKind","current"}};
                var logsDir=Directory.CreateDirectory(Path.Combine(soloRoot,"logs")).FullName;
                Directory.CreateDirectory(Path.Combine(soloRoot,"account-usage-history",soloHash));
                double shortState = plan=="plus" ? -1d : 0d;
                Action<DateTimeOffset,GapDays> soloFit=(when,gaps)=>{
                    var b=new LocalUsage.Billing();
                    var rows=new List<Charge>();
                    double used=0;
                    for (int i=0;i<4;i++)
                    {
                        var at=first.AddDays(i).AddHours(2);
                        if (at.AddMinutes(5)>when) break;
                        b.Observe(at,used,reset,shortState);
                        rows.Add(new Charge(at.AddMinutes(2).UtcTicks,model,plan=="plus"?2500000L:25000000L,0,0,0,0));
                        used+=10;
                        b.Observe(at.AddMinutes(5),used,reset,shortState);
                    }
                    b.Observe(when,used,reset,shortState);
                    var official=new List<LocalUsage.WeeklyLogSample>(b.Points);
                    var samples=b.Points;
                    b.Resolve(first,when);
                    ApplyCycle(soloRoot,soloKey,soloSource,cycle,when,when,when,samples,b,rows,new Map[0],true,gaps,official,logsDir,new PeerView(soloRoot,soloKey),null);
                };
                soloFit(first.AddDays(2),new GapDays());
                soloFit(first.AddDays(3),new GapDays());
                soloFit(first.AddDays(4).AddMinutes(3),new GapDays());
                var bookPath=Path.Combine(soloRoot,"account-calibration",soloHash,plan,"rolling-v1.json");
                var cleanBook=Json.Deserialize<RollingBook>(File.ReadAllText(bookPath,Utf8));
                Check(cleanBook.Days.Count==4 && cleanBook.Holdouts.Count==2 &&
                    cleanBook.Days.All(d=>d.Proof!=null && d.Proof.Plan==plan && d.Proof.MemberHashes.ContainsKey("self:")),
                    "S1 solo "+plan+" mints SampleProof on all Days and Holdouts");

                // Unrelated local pure initial balance on Day 4 +2h (after all proven Days and cov=Day 4).
                var laterGap=new GapDays();
                laterGap.AddInitialSlot("self:",first.AddDays(4).AddHours(2).UtcTicks/(5*TimeSpan.TicksPerMinute));
                soloFit(first.AddDays(4).AddHours(3),laterGap);
                var afterLater=Json.Deserialize<RollingBook>(File.ReadAllText(bookPath,Utf8));
                Check(afterLater.Days.Count==4 && afterLater.SuspendedDays.Count==0 &&
                    afterLater.Holdouts.Count==2 && afterLater.SuspendedHoldouts.Count==0,
                    "S1 solo "+plan+" preserves all proven Days and Holdouts across unrelated local initial balance");

                // In-interval local initial balance inside Day 2 MUST suspend Day 2!
                var insideGap=new GapDays();
                insideGap.AddInitialSlot("self:",first.AddDays(2).AddHours(2).AddMinutes(2).UtcTicks/(5*TimeSpan.TicksPerMinute));
                soloFit(first.AddDays(4).AddHours(3).AddMinutes(1),insideGap);
                var afterInside=Json.Deserialize<RollingBook>(File.ReadAllText(bookPath,Utf8));
                Check(afterInside.Days.Count==3 && afterInside.SuspendedDays.Count==1,
                    "S1 solo "+plan+" suspends sample when initial balance intersects [First, Last]");

                // Backdated local initial balance (after Day 2 Last, but <= MemberCoverage=Day 4 10:00 local) MUST suspend!
                var backdatedGap=new GapDays();
                backdatedGap.AddInitialSlot("self:",first.AddDays(3).AddHours(10).UtcTicks/(5*TimeSpan.TicksPerMinute));
                soloFit(first.AddDays(4).AddHours(3).AddMinutes(2),backdatedGap);
                var afterBackdated=Json.Deserialize<RollingBook>(File.ReadAllText(bookPath,Utf8));
                Check(afterBackdated.Days.Count<4 && afterBackdated.SuspendedDays.Count>=1,
                    "S1 solo "+plan+" rejects backdated initial balance <= MemberCoverage");

                // A 00:00-00:05 slot could have been recorded before the 00:03 scan.
                var straddling=new GapDays();
                straddling.AddInitialSlot("self:",first.AddDays(4).UtcTicks/(5*TimeSpan.TicksPerMinute));
                soloFit(first.AddDays(4).AddHours(3).AddMinutes(3),straddling);
                var boundary=Json.Deserialize<RollingBook>(File.ReadAllText(bookPath,Utf8));
                Check(boundary.Days.Count==3 && boundary.Holdouts.Count==1 &&
                    boundary.SuspendedDays.Single().Day==CalendarDay(first.AddDays(3).UtcTicks),
                    "S1b "+plan+" cannot prove a balance arrived later within the same five-minute slot");
            }

            // Shared multi-device helper (Owner + Peer A + Peer B) for S2..S6.
            var syncRoot=Path.Combine(root,"multi");
            var syncKey=AccountFingerprint("multi-proof-pro200");
            var syncHash=AccountHash(syncKey);
            var syncLogs=Directory.CreateDirectory(Path.Combine(syncRoot,"logs")).FullName;
            Directory.CreateDirectory(Path.Combine(syncRoot,"account-usage-history",syncHash));
            var syncCfg=new Map{{"groupId","g-multi"},{"memberId","owner"},{"role","admin"},{"enabled",true},{"shareSamples",true},{"estimateMode","rolling"}};
            SaveConfig(syncRoot,syncHash,syncCfg);
            var syncCachePath=CachePath(syncRoot,syncHash);
            var syncSource=new Map{{"selectedPlan","pro200"},{"apiModels",new Map{{model,1800d}}},{"models",new Map{{model,5000000L}}},{"status","ok"},{"referenceKind","current"}};
            var syncBookPath=Path.Combine(syncRoot,"account-calibration",syncHash,"pro200","rolling-v1.json");
            ReferencePlans.Write(syncRoot,syncKey,"pro200");

            Func<string,DateTimeOffset,long[],long[],long?,bool,long?,bool,Map> makePeer=(id,when,dayTokens,dayTiers,openUntilSec,withEvidence,hardDayIdx,dropDay2)=>{
                var buckets=new List<object>();
                for (int i=0;i<4;i++)
                {
                    if (first.AddDays(i).AddHours(2).AddMinutes(5)>when) break;
                    if (dropDay2 && i==2) continue;
                    long tok=dayTokens[i];
                    if (tok<=0) continue;
                    long tier=dayTiers!=null ? dayTiers[i] : 0;
                    long slot=(first.AddDays(i).AddHours(2).ToUnixTimeSeconds()/300)*300;
                    buckets.Add(new object[]{slot,0,tok,0L,0L,1L,0L,1L,tier});
                }
                var partial=new HashSet<string>(StringComparer.Ordinal);
                var snap=new Map{
                    {"format","codex-bar-sync"},{"v",3},{"accountHash",syncHash},{"memberId",id},{"nickname",id},
                    {"bucketSeconds",300},{"retentionDays",90},{"models",new object[]{model}},{"buckets",buckets.ToArray()},
                    {"phases",new string('0',buckets.Count)}
                };
                if (openUntilSec.HasValue)
                {
                    long slot=openUntilSec.Value;
                    var endDay=Epoch.AddSeconds(slot).UtcDateTime.Date;
                    for (int k=0;k<=90;k++)
                    {
                        var dd=when.UtcDateTime.Date.AddDays(k-90);
                        if (dd<=endDay) partial.Add(dd.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                    }
                    snap["gapInfo"]=new Map{{"v",1},{"openUntil",slot}};
                    long dayStart=slot-((slot%86400L+86400L)%86400L);
                    snap["gapSlots"]=Enumerable.Range(0,(int)((slot-dayStart)/300)+1).Select(k=>dayStart+k*300L).ToArray();
                    if (withEvidence)
                        snap["gapEvidence"]=new Map{{"v",1},{"initialSlots",new[]{slot}}};
                }
                if (hardDayIdx.HasValue)
                {
                    for (int d=0;d<=hardDayIdx.Value;d++)
                        partial.Add(first.AddDays(d).UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                }
                snap["partialDays"]=partial.OrderBy(x=>x,StringComparer.Ordinal).Cast<object>().ToArray();
                bool omitted;
                var body=UploadBody(snap,when.ToUnixTimeSeconds(),wireKey,"g-multi",id,null,out omitted);
                body["memberId"]=id;
                var peer=OpenSnapshot(body,wireKey,"g-multi",syncHash);
                peer["relayUpdatedAt"]=when.ToUniversalTime().ToString("o");
                peer["scanBinding"]=B64(DigestBlob(Str(body,"blob")+"|"+Str(body,"paidBlob")));
                return peer;
            };

            Func<DateTimeOffset,Map[],long[],bool,bool,Map> runMulti=(when,peers,ownerTokens,paidOnDay2,tweakOfficialDay2)=>{
                var cache=new Map{{"groupId","g-multi"},{"memberId","owner"},{"etag",Guid.NewGuid().ToString("N")},
                    {"lastSyncAt",when.ToString("o")},{"peers",peers.Cast<object>().ToArray()}};
                SaveCache(syncCachePath,cache);
                var b=new LocalUsage.Billing();
                var rows=new List<Charge>();
                double used=0;
                for (int i=0;i<4;i++)
                {
                    var at=first.AddDays(i).AddHours(2);
                    if (at.AddMinutes(6)>when) break;
                    b.Observe(at.AddMinutes(-1),used,reset,0);
                    if (tweakOfficialDay2 && i==2) b.Observe(at.AddMinutes(3),used+5,reset,0);
                    if (paidOnDay2 && i==2) b.ObservePaid(at.AddMinutes(1).ToUnixTimeSeconds(),at.AddMinutes(4).ToUnixTimeSeconds());
                    rows.Add(new Charge(at.AddMinutes(2).UtcTicks,model,ownerTokens[i],0,0,0,0));
                    used+=10;
                    b.Observe(at.AddMinutes(6),used,reset,0);
                }
                b.Observe(when,used,reset,0);
                var official=new List<LocalUsage.WeeklyLogSample>(b.Points);
                var samples=b.Points;
                b.Resolve(first,when);
                var view=new PeerView(syncRoot,syncKey);
                var gaps=new GapDays();
                return ApplyCycle(syncRoot,syncKey,syncSource,cycle,when,when,when,samples,b,rows,peers,true,gaps,official,syncLogs,view,null);
            };

            long[] ownBase=new[]{10000000L,10000000L,10000000L,10000000L};
            long[] pABase=new[]{10000000L,10000000L,10000000L,10000000L};
            long[] pBBase=new[]{5000000L,5000000L,5000000L,5000000L};
            long day4InitSlot=(first.AddDays(4).AddHours(2).ToUnixTimeSeconds()/300)*300;

            // Establish clean proven baseline on Days 0..3 (Owner + Peer A + Peer B).
            foreach (int d in new[]{2,3,4})
            {
                var at=first.AddDays(d);
                runMulti(at,new[]{makePeer("peerA",at,pABase,null,null,false,null,false),makePeer("peerB",at,pBBase,null,null,false,null,false)},ownBase,false,false);
            }
            var baseBook=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            var baseCache=Cache(syncCachePath,syncCfg);
            var baseStatus=Status(syncRoot,"status",syncCfg,baseCache,syncLogs,syncKey);
            Check(baseBook.Days.Count==4 && baseBook.Holdouts.Count==2 &&
                Str(baseStatus["estimateAccuracy"] as Map,"status")=="current",
                "Multi-device baseline establishes 4 proven Days, 2 Holdouts and current accuracy");

            // S2: Legacy rolling-v1.json (Proof == null, CoverageOnly == true) is NEVER blindly trusted under initialSlot,
            // and automatically upgrades with SampleProof on the next clean scan.
            var legacyBook=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            foreach (var d in legacyBook.Days.Concat(legacyBook.Holdouts)) { d.Proof=null; d.CoverageOnly=true; }
            Write(syncBookPath,legacyBook);
            bookPath=null; book=null;
            var t2=first.AddDays(4).AddHours(3);
            var peersInitA=new[]{makePeer("peerA",t2,pABase,null,day4InitSlot,true,null,false),makePeer("peerB",t2,pBBase,null,null,false,null,false)};
            runMulti(t2,peersInitA,ownBase,false,false);
            var afterLegacy=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(afterLegacy.Days.Count==0 && afterLegacy.SuspendedDays.Count==4 && afterLegacy.Holdouts.Count==0,
                "S2 legacy Proof==null samples must never bypass verification under pure initialSlot");
            // Clean scan upgrades legacy samples with SampleProof on disk.
            var t2Clean=t2.AddMinutes(1);
            var peersClean=new[]{makePeer("peerA",t2Clean,pABase,null,null,false,null,false),makePeer("peerB",t2Clean,pBBase,null,null,false,null,false)};
            runMulti(t2Clean,peersClean,ownBase,false,false);
            var upgraded=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(upgraded.Days.Count==4 && upgraded.Holdouts.Count==2 &&
                upgraded.Days.All(d=>d.Proof!=null) && upgraded.Holdouts.All(d=>d.Proof!=null),
                "S2 clean scan upgrades legacy samples with persistent SampleProof");

            // S5a & S6: Multi-device pure initialSlot on Peer A preserves all Days/Holdouts, current accuracy, team offer & preview!
            var t3=t2Clean.AddHours(2);
            long t3InitSlot=(t3.AddMinutes(-10).ToUnixTimeSeconds()/300)*300;
            var peersS5=new[]{makePeer("peerA",t3,pABase,null,t3InitSlot,true,null,false),makePeer("peerB",t3,pBBase,null,null,false,null,false)};
            var resS5=runMulti(t3,peersS5,ownBase,false,false);
            var bookS5=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            var statusS5=Status(syncRoot,"status",syncCfg,Cache(syncCachePath,syncCfg),syncLogs,syncKey);
            var offerS5=BuildTeamRates(syncKey,"g-multi",syncSource,t3,syncCfg);
            SaveConfig(syncRoot,syncHash,syncCfg,offerS5);
            var previewS5=PreviewReference(syncRoot,syncKey,syncSource,t3.AddMinutes(-5).UtcTicks,t3.UtcTicks);
            Check(bookS5.Days.Count==4 && bookS5.SuspendedDays.Count==0 && bookS5.Holdouts.Count==2 &&
                Str(statusS5["estimateAccuracy"] as Map,"status")=="current" &&
                Str(resS5,"basis")=="account" && Str(previewS5,"basis")=="account" &&
                LocalOffer(syncRoot,syncHash,syncKey,syncCfg,t3)!=null,
                "S5/S6 multi-device pure initialSlot preserves training, holdouts, accuracy, team offer and preview");

            // S5b: Peer B sends legacy openUntil WITHOUT gapEvidence -> conservatively suspends all prior samples!
            var t3Leg=t3.AddMinutes(1);
            var peersLegB=new[]{makePeer("peerA",t3Leg,pABase,null,t3InitSlot,true,null,false),makePeer("peerB",t3Leg,pBBase,null,t3InitSlot,false,null,false)};
            runMulti(t3Leg,peersLegB,ownBase,false,false);
            var bookLegB=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookLegB.Days.Count==0 && bookLegB.SuspendedDays.Count==4,
                "S5b peer B legacy openUntil without gapEvidence conservatively suspends samples");
            // Restore clean Peer B -> proven samples survive again!
            runMulti(t3Leg.AddMinutes(1),peersS5,ownBase,false,false);
            Check(Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8)).Days.Count==4,
                "S5b clearing peer B legacy gap restores proven samples under peer A initialSlot");

            // Same token total and same cost, but a corrected input/cache/output mix.
            var mixPeer=makePeer("peerA",t3.AddMinutes(2),pABase,null,t3InitSlot,true,null,false);
            var mixRow=(object[])ArrayField(mixPeer,"buckets")[2];
            mixRow[2]=9999991L; mixRow[3]=40L; mixRow[6]=9L;
            runMulti(t3.AddMinutes(2),new[]{mixPeer,peersS5[1]},ownBase,false,false);
            var mixBook=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(mixBook.Days.Count==3 && mixBook.Holdouts.Count==1 &&
                !mixBook.SuspendedDays.Single().CoverageOnly && !mixBook.SuspendedHoldouts.Single().CoverageOnly,
                "S3mix correcting token categories revokes the sample even with identical totals and cost");
            runMulti(t3.AddMinutes(2),peersS5,ownBase,false,false);

            // S3a: Same-total-cost attribution/member swap on Day 2 (Owner +5M, Peer A -5M -> total 25M UNCHANGED!)
            // MUST immediately revoke OwnerAccuracy BEFORE next worker pass AND revoke Day 2 with CoverageOnly=false!
            long[] ownSwap=new[]{10000000L,10000000L,15000000L,10000000L};
            long[] pASwap=new[]{10000000L,10000000L,5000000L,10000000L};
            var peersSwap=new[]{makePeer("peerA",t3.AddMinutes(3),pASwap,null,t3InitSlot,true,null,false),makePeer("peerB",t3.AddMinutes(3),pBBase,null,null,false,null,false)};
            SaveCache(syncCachePath,new Map{{"groupId","g-multi"},{"memberId","owner"},{"etag","swap-pre"},{"lastSyncAt",t3.AddMinutes(3).ToString("o")},{"peers",peersSwap.Cast<object>().ToArray()}});
            var preWorkerStatus=Status(syncRoot,"status",syncCfg,Cache(syncCachePath,syncCfg),syncLogs,syncKey);
            Check(Field(preWorkerStatus,"estimateAccuracy")==null,
                "S3a peer bucket attribution change immediately revokes OwnerAccuracy before next worker scan");
            runMulti(t3.AddMinutes(3),peersSwap,ownSwap,false,false);
            long day2First=first.AddDays(2).AddHours(2).AddMinutes(-1).UtcTicks;
            var bookSwap=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookSwap.Days.Count==3 && bookSwap.SuspendedDays.Count==1 && !bookSwap.SuspendedDays[0].CoverageOnly &&
                bookSwap.Holdouts.Count==1 && bookSwap.SuspendedHoldouts.Count==1 && !bookSwap.SuspendedHoldouts[0].CoverageOnly &&
                (bookSwap.LastAccuracy==null || (bookSwap.LastAccuracy.SampleCount==1 && bookSwap.LastAccuracy.Samples.All(s=>s.First!=day2First))),
                "S3a same-total-cost attribution swap revokes proven Day 2 with CoverageOnly=false and excises it from LastAccuracy");

            // Restore clean baseline for S3b..S4 checks.
            runMulti(t3.AddMinutes(4),peersClean,ownBase,false,false);
            Check(Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8)).Days.Count==4,
                "Restored baseline before S3b");

            // S3b: Same-total-cost tier change on Peer A (tier 0 -> tier 1 with 4M tokens = same $10 cost as 10M @ tier 0)
            // under Day 4 initialSlot MUST revoke Day 2 with CoverageOnly=false!
            long[] pATierTok=new[]{10000000L,10000000L,4000000L,10000000L};
            long[] pATier=new[]{0L,0L,1L,0L};
            var peersTier=new[]{makePeer("peerA",t3.AddMinutes(5),pATierTok,pATier,t3InitSlot,true,null,false),makePeer("peerB",t3.AddMinutes(5),pBBase,null,null,false,null,false)};
            runMulti(t3.AddMinutes(5),peersTier,ownBase,false,false);
            var bookTier=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookTier.Days.Count==3 && bookTier.SuspendedDays.Count==1 && !bookTier.SuspendedDays[0].CoverageOnly &&
                bookTier.Holdouts.Count==1 && bookTier.SuspendedHoldouts.Count==1 && !bookTier.SuspendedHoldouts[0].CoverageOnly,
                "S3b same-total-cost tier change revokes proven Day 2 with CoverageOnly=false");

            // Restore baseline, then test S3c (Paid debit) & S3d (Official reading tweak with same Points delta).
            runMulti(t3.AddMinutes(6),peersClean,ownBase,false,false);
            runMulti(t3.AddMinutes(7),peersS5,ownBase,true,false);
            var bookPaid=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookPaid.Days.Count==3 && bookPaid.SuspendedDays.Count==1 && !bookPaid.SuspendedDays[0].CoverageOnly &&
                bookPaid.Holdouts.Count==1 && bookPaid.SuspendedHoldouts.Count==1 && !bookPaid.SuspendedHoldouts[0].CoverageOnly &&
                (bookPaid.LastAccuracy==null || (bookPaid.LastAccuracy.SampleCount==1 && bookPaid.LastAccuracy.Samples.All(s=>s.First!=day2First))),
                "S3c paid debit revokes proven Day 2 with CoverageOnly=false and excises it from LastAccuracy");

            runMulti(t3.AddMinutes(8),peersClean,ownBase,false,false);
            runMulti(t3.AddMinutes(9),peersS5,ownBase,false,true);
            var bookOff=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookOff.Days.Count==3 && bookOff.SuspendedDays.Count==1 && !bookOff.SuspendedDays[0].CoverageOnly &&
                bookOff.Holdouts.Count==1 && bookOff.SuspendedHoldouts.Count==1 && !bookOff.SuspendedHoldouts[0].CoverageOnly &&
                (bookOff.LastAccuracy==null || (bookOff.LastAccuracy.SampleCount==1 && bookOff.LastAccuracy.Samples.All(s=>s.First!=day2First))),
                "S3d official intermediate reading change revokes proven Day 2 with CoverageOnly=false");

            // S4: Temporary coverage loss (Peer A hard gap on Days 0..3 with dropped Day 2 bucket -> CoverageOnly=true, carry preserved!)
            // vs Hard gap on Peer A + silent Day 2 modification on CLEAN Peer B -> CoverageOnly=false (carry BLOCKED!).
            runMulti(t3.AddMinutes(10),peersClean,ownBase,false,false);
            var peersTempLoss=new[]{makePeer("peerA",t3.AddMinutes(11),pABase,null,null,false,3,true),makePeer("peerB",t3.AddMinutes(11),pBBase,null,null,false,null,false)};
            runMulti(t3.AddMinutes(11),peersTempLoss,ownBase,false,false);
            var bookTempLoss=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookTempLoss.Days.Count==0 && bookTempLoss.SuspendedDays.Count==4 &&
                bookTempLoss.SuspendedDays.All(d=>d.CoverageOnly),
                "S4 temporary coverage loss with missing bucket from gapped peer preserves CoverageOnly=true for carry");

            long[] pBAltered=new[]{5000000L,5000000L,2000000L,5000000L};
            long[] pBTier=new[]{0L,0L,1L,0L};
            // Read both snapshots at the same simulated instant. The runner's wall clock can
            // still be earlier than the worker's 05:11 comparison, which must then stay hidden.
            var editAt=t3.AddMinutes(12);
            var peersCleanBEdit=new[]{makePeer("peerA",editAt,pABase,null,null,false,3,true),makePeer("peerB",editAt,pBAltered,pBTier,null,false,null,false)};
            var beforeCache=Cache(syncCachePath,syncCfg);
            var justBefore=new DateTimeOffset(bookTempLoss.LastAccuracy.ComputedAt,TimeSpan.Zero).AddTicks(-1);
            Check(OwnerAccuracy(syncRoot,syncHash,syncKey,justBefore,syncCfg,beforeCache)==null,
                "S4future a comparison computed after the read time must stay hidden");
            var beforeEdit=OwnerAccuracy(syncRoot,syncHash,syncKey,editAt,syncCfg,beforeCache);
            Check(Str(beforeEdit,"status")=="historical",
                "S4before coverage loss preserves the historical comparison before a correction");
            SaveCache(syncCachePath,new Map{{"groupId","g-multi"},{"memberId","owner"},{"etag","suspended-edit"},
                {"lastSyncAt",editAt.ToString("o")},{"peers",peersCleanBEdit.Cast<object>().ToArray()}});
            var editPending=OwnerAccuracy(syncRoot,syncHash,syncKey,editAt,syncCfg,Cache(syncCachePath,syncCfg));
            Check(editPending==null,
                "S4pending a peer correction revokes historical accuracy before suspended holdouts are rescanned");
            runMulti(editAt,peersCleanBEdit,ownBase,false,false);
            var bookCleanBEdit=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookCleanBEdit.Days.Count==0 && bookCleanBEdit.SuspendedDays.Count==4 &&
                bookCleanBEdit.SuspendedDays.Any(d=>!d.CoverageOnly),
                "S4 silent modification by non-gapped peer B during peer A gap sets CoverageOnly=false to block carry");

            // A gap cannot explain a replacement of an otherwise fully visible bucket.
            var samePeerEdit=new[]{makePeer("peerA",t3.AddMinutes(12),pATierTok,pATier,null,false,3,false),peersClean[1]};
            runMulti(t3.AddMinutes(12),samePeerEdit,ownBase,false,false);
            var editedGap=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(editedGap.SuspendedDays.Count(d=>!d.CoverageOnly)==1 &&
                editedGap.SuspendedHoldouts.Count(d=>!d.CoverageOnly)==1,
                "S4replacement a gap on the correcting member cannot hide a same-price tier change");

            // S3e: Membership change & Plan tier switch isolate/revoke proven samples!
            runMulti(t3.AddMinutes(13),peersClean,ownBase,false,false);
            Write(Path.Combine(syncRoot,"account-calibration",syncHash,"membership.json"),new Map{{"changedAt",t3.AddMinutes(14).UtcTicks}});
            runMulti(t3.AddMinutes(15),peersS5,ownBase,false,false);
            var bookMember=Json.Deserialize<RollingBook>(File.ReadAllText(syncBookPath,Utf8));
            Check(bookMember.Days.Count==0 && bookMember.LastAccuracy==null,
                "S3e membership boundary change revokes prior proven samples");

            Console.WriteLine("PASS rolling sample proofs, solo/multi isolation, legacy revalidation, corrections and carry gating");
        }
        public static void EstimateChoices(string root,string plan)
'@)
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
# Leave room for the nested legacy-relay profile and atomic write suffix on Windows runners.
$stage = Join-Path $tempRoot ('cq-sync-' + [guid]::NewGuid().ToString('N'))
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
    # Use the real HTTP server with a fixed release hint. Never query GitHub in this fixture.
    $fixture = Join-Path $stage 'relay.mjs'
    [IO.File]::WriteAllText($fixture, @'
import {pathToFileURL} from 'node:url';
const {startRelayServer}=await import(pathToFileURL('sync-relay/src/node-server.mjs'));
const server=await startRelayServer({host:'127.0.0.1',port:0,adminSecret:process.argv[2],dataFile:process.argv[3],updateHint:()=> '99.0.0'});
console.log('Relay listening on 127.0.0.1 port '+server.address().port);
'@
    )
    $start.Arguments = '"' + $fixture + '" ' + $secret + ' "' + (Join-Path $stage 'relay-data.json') + '"'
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
        [IO.Path]::GetFileName($resolved) -match '^cq-sync-[a-f0-9]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
