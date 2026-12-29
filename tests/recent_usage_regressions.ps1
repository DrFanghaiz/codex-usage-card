# Synthetic durable-history fixtures only; no login data, real accounts or production HTTP.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$recent = Get-HelperModuleSection RecentUsage 'Account history'
$values = Get-HelperModuleSection JsonHelpers 'Value readers'
$harness = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;
public static class RecentUsageRegressions
{
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer(); } }
    private static DateTimeOffset Now = new DateTimeOffset(2026,10,29,12,0,0,TimeSpan.Zero);
    private static double Reset = (Now.AddDays(2)-new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero)).TotalSeconds;
    private static string Root;
    private static int Groups;
    private static void Check(bool ok,string text) { if(!ok)throw new Exception(text); }
    private static void Pass(string text) { Groups++;Console.WriteLine("PASS "+text); }
    private static string Key(string account) { using(var hash=SHA256.Create())return Convert.ToBase64String(hash.ComputeHash(Encoding.UTF8.GetBytes(account))); }
    private static string Folder(string account) { return Path.Combine(Root,"account-usage-history",Key(account).Replace('+','-').Replace('/','_').TrimEnd('=')); }
    private static string Day(string account,DateTimeOffset at) { return Path.Combine(Folder(account),at.UtcDateTime.ToString("yyyy-MM-dd")+".jsonl"); }
    private static void Sample(string account,string scope,DateTimeOffset at,double used,double reset,bool observeClock=false) {
        RecentUsage.Record(Root,Key(account),scope,new Dictionary<string,object>{{"windows",new List<object>{new Dictionary<string,object>{{"label","Weekly"},{"usedPercent",used},{"resetAt",reset}}}}},at,observeClock);
    }
    private static void S(string account,int minutes,double used) {Sample(account,account+"-session",Now.AddMinutes(minutes),used,Reset);}
    private static Dictionary<string,object> Read(string account,DateTimeOffset from,DateTimeOffset to) {return RecentUsage.Read(Root,Key(account),from,to);}
    private static void CutInsideConflict() {
        // Same sequence as the reported Plus failure, relative to the test clock.
        var start=Now.AddHours(-1);
        var deadline=start.AddDays(7).ToUnixTimeSeconds();
        var conflict=start.AddTicks(17813740);
        var stable=start.AddMinutes(3);
        Sample("cut","s",start.AddMinutes(-5),0,deadline-379);
        Sample("cut","s",conflict,0,deadline-48);
        Sample("cut","s",stable,0,deadline);
        Sample("cut","s",Now,2,deadline);
        var key=Key("cut");
        var id=RecentUsage.CurrentCycle(Root,key,Now);
        Check((string)id["kind"]=="early" && DateTimeOffset.Parse((string)id["startAt"])==start,"Expected confirmed reset identity");
        var all=Read("cut",start.AddMinutes(-10),Now);
        Check((bool)all["crossReset"] && (double)all["usedPercent"]==2,"True cross-cycle usage must survive clipping");
        foreach(var left in new[]{start,conflict.AddTicks(-1),conflict,conflict.AddTicks(1),stable}) {
            var window=Read("cut",left,Now);
            Check(!(bool)window["crossReset"] && (double)window["usedPercent"]==2 &&
                DateTimeOffset.Parse((string)window["sampledStartAt"])==stable,
                "Clipping a conflicting reading cannot manufacture a second reset or change the measured endpoints");
            if (left<=conflict) Check((bool)window["hasGaps"],"The conflict must remain visible");
        }
        var cuts=RecentUsage.QuoteCycles(Root,key,start.AddMinutes(-10),Now,Now,null);
        Check(cuts.Count==2 && cuts[0].Until==start && cuts[1].Start==start && cuts[1].From==stable,
            "An old price must end at the new cycle identity, even when its safe pricing starts later");
        Check(RecentUsage.QuoteCycles(Root,key,start,stable,Now,null).Count==0,"No price inside the disputed prefix");
        Check(Read("cut",stable.AddTicks(1),Now)["usedPercent"]==null,"Outside observations classify but do not contribute to a delta");
        var fixedInput=new RecentUsage.Timeline(Root,key,start.AddDays(-1),Now);
        foreach (var end in new[]{conflict,stable,Now.AddTicks(-1),Now}) {
            var range=fixedInput.Measure(start,end);
            Check((bool)range["hasGaps"] && !(bool)range["crossReset"] &&
                (end==Now ? (double)range["usedPercent"]==2 : range["usedPercent"]==null),
                "Right clipping must not reclassify the prefix or borrow later usage");
        }
        var closed=RecentUsage.ClosedCycles(Root,key,start,Now.AddTicks(1),Now);
        Check(closed.Count==1 && closed[0].Count==2 && closed[0][0].At==stable,
            "History replay must not train the disputed prefix as an independent cycle");
        foreach(var row in RecentUsage.SharedSamples(Root,key,Now))
            Check((long)row[0]!=conflict.ToUnixTimeSeconds(),"The disputed reading is never broadcast as confirmed");
        Pass("stable classifications and no price in disputed prefix");
        // The last tick of a second can round up via TotalSeconds. The v3
        // echo also carries the confirmed deadline, not this raw +1s value.
        var edge=Now.AddTicks(-1);
        var wireKey=Key("wire-cut");
        Sample("wire-cut","s",Now.AddMinutes(-10),1,Reset);
        Sample("wire-cut","s",edge,2,Reset+1);
        var echo=RecentUsage.SharedSamples(Root,wireKey,Now);
        Check(echo.Length==2 && (long)echo[1][0]==edge.ToUnixTimeSeconds() && (long)echo[1][2]==(long)Reset,
            "The wire timestamp must stay in the same second with the confirmed deadline");
        var second=DateTimeOffset.FromUnixTimeSeconds(edge.ToUnixTimeSeconds());
        var joined=new RecentUsage.Timeline(Root,wireKey,second,Now,echo);
        Check(joined.Measure(second,Now,true)["usedPercent"]==null &&
            joined.Measure(second,edge.AddTicks(-1),true)["sampledStartAt"]==null,
            "The rounded copy cannot measure zero or leak into a cut before the original sample");
        foreach (var other in new[]{new object[]{edge.ToUnixTimeSeconds(),1,Reset},new object[]{edge.ToUnixTimeSeconds(),2,Reset+2}})
            Check(!new RecentUsage.Timeline(Root,wireKey,second,Now,new[]{other}).IsWireCopy(second.UtcTicks),
                "Different usage or a nearby third deadline must not be deduplicated");
        Pass("v3 echoes use exact seconds and the same confirmed deadline as the sender");
    }
    private static void QuoteWindows() {
        var first=Now.AddHours(-4);
        var second=Now.AddHours(-2).AddSeconds(17);
        var card=Now.AddMinutes(-45).AddTicks(1234);
        long oldReset=first.ToUnixTimeSeconds(), deadline=first.AddDays(7).ToUnixTimeSeconds(), next=second.AddDays(7).ToUnixTimeSeconds();
        Sample("windows","s",first.AddHours(-1),91,oldReset);
        Sample("windows","s",first.AddMinutes(25),4,deadline);
        Sample("windows","s",first.AddMinutes(50),43,deadline);
        Sample("windows","s",second.AddMinutes(12),0,next);
        Sample("windows","s",second.AddMinutes(42),31,next+1);
        Sample("windows","s",card,0,next);
        Sample("windows","s",Now,4,next);
        var cuts=RecentUsage.QuoteCycles(Root,Key("windows"),first.AddHours(-2),Now,Now,null);
        Check(cuts.Count==4,"A whole-day estimate needs the old, natural, early and reset-card quotes");
        Check(cuts[0].Kind=="weekly" && cuts[0].Start==first.AddDays(-7) && cuts[0].Until==first &&
            cuts[1].Start==first && cuts[1].From==first && cuts[1].Reset==deadline && cuts[1].Until==second &&
            cuts[2].Kind=="early" && cuts[2].Start==second && cuts[2].From==second && cuts[2].Until==card &&
            cuts[3].Kind=="in_cycle" && cuts[3].Start==card && cuts[3].From==card && cuts[3].Reset==next &&
            cuts[2].Reset==next && cuts[3].Until==second.AddDays(7),
            "Delayed samples retain true starts, old deadlines and the exact reset-card cut");
        var selected=RecentUsage.QuoteCycles(Root,Key("windows"),second,card,Now,null);
        Check(selected.Count==1 && selected[0].Start==second && selected[0].Until==card,
            "The quote at an exclusive end must not enter a historical selection");
        var inside=RecentUsage.QuoteCycles(Root,Key("windows"),second.AddSeconds(2),second.AddMinutes(1),Now,null);
        Check(inside.Count==1 && inside[0].Start==second && inside[0].Until==card,
            "Historical queries before the first reading keep actual cycle bounds, not request bounds");
        Pass("quote windows, same-day resets, delayed readings and exclusive edges");
        var month=Now.AddDays(-42);
        for (int i=0;i<6;i++) {
            if (i==2) continue;
            var week=month.AddDays(7*i);
            Sample("long-range","s",week.AddHours(1),4,week.AddDays(7).ToUnixTimeSeconds());
        }
        var historical=RecentUsage.QuoteCycles(Root,Key("long-range"),month,Now,Now,null);
        Check(historical.Count==5 && historical[0].From==month && historical[1].Until==month.AddDays(14) &&
            historical[2].From==month.AddDays(21) && historical[4].Until==Now,
            "Long selections retain old quotes and leave an entirely unobserved week unpriced");
        Pass("multiweek history never fabricates a missing cycle");
        var before=Now.AddDays(-2);
        Sample("damaged","s",before,10,Reset);
        Sample("damaged","s",Now.AddHours(-2),20,Reset);
        File.WriteAllText(Day("damaged",Now.AddDays(-1)),"{torn",new UTF8Encoding(false));
        var after=RecentUsage.QuoteCycles(Root,Key("damaged"),before,Now,Now,
            new object[][] {new object[]{Now.AddDays(-1).ToUnixTimeSeconds(),15,Reset}});
        Check(after.Count==2 && after[0].Until==Now.AddDays(-1).AddHours(-12) && after[1].From==Now.AddHours(-2),
            "No local or remote quote crosses a damaged UTC day before the next confirmed sample");
        var peers=new object[][] {
            new object[]{Now.AddMinutes(-5).ToUnixTimeSeconds(),0,Reset},
            new object[]{Now.AddMinutes(-12).ToUnixTimeSeconds(),80,Reset},
            new object[]{Now.AddMinutes(-5).ToUnixTimeSeconds(),0,Reset}
        };
        var remote=RecentUsage.QuoteCycles(Root,Key("peer-only"),Now.AddHours(-1),Now,Now,peers);
        Check(remote.Count==2 && remote[0].Until==Now.AddMinutes(-5) && remote[1].Kind=="in_cycle" &&
            remote[1].From==remote[0].Until,"Unordered peer-only samples can identify one genuine same-deadline reset");
        peers[2][1]=80;
        var conflict=RecentUsage.QuoteCycles(Root,Key("peer-only"),Now.AddHours(-1),Now,Now,peers);
        Check(conflict.Count==1 && conflict[0].Until==Now.AddMinutes(-5),
            "Conflicting copies at the same instant must not invent a reset or silently extend an old quote");
        Pass("quote windows respect damaged samples, peer-only resets and conflicting copies");
    }
    public static void Main(string[] args) {try{Root=args[0];if(args.Length>1)Restart(args[1]);else Run();}catch(Exception error){Console.WriteLine(error.GetType().Name+": "+error.Message);Environment.ExitCode=1;}}
    private static void Restart(string phase) {
        if(phase=="seed") {
            S("restart",-300,10);S("restart",0,14);S("cold-locked",-10,1);
            S("clock-restart",-120,1);S("clock-restart",60,18);
            Sample("clock-restart","clock-restart-session",Now.AddMinutes(-45),3,Reset,true);
            Check(File.Exists(Day("restart",Now)),"Seed is durable");Console.WriteLine("PASS separate-process seed");return;
        }
        Sample("clock-restart","new-helper-session",Now,5,Reset,true);
        var recovery=Read("clock-restart",Now.AddHours(-2),Now);
        Check((double)recovery["usedPercent"]==2 && (bool)recovery["clockChanged"],"Restart keeps appending to the post-rollback timeline even when the old sample is still in the future");
        Console.WriteLine("PASS separate-process clock rollback recovery");
        var saved=Read("restart",Now.AddMinutes(-300),Now);Check((double)saved["usedPercent"]==4 && (string)saved["status"]=="ok","Fresh process restores more than four hours without credentials/network");
        Sample("restart","new-helper-session",Now.AddMinutes(1),15,Reset);
        var across=Read("restart",Now.AddMinutes(-300),Now.AddMinutes(1));Check((double)across["usedPercent"]==5 && (bool)across["hasGaps"] && (string)across["status"]=="partial","Restart boundary is explicitly incomplete");
        var coldPath=Day("cold-locked",Now);var original=File.ReadAllBytes(coldPath);
        using(var held=new FileStream(coldPath,FileMode.Open,FileAccess.Read,FileShare.Write)) {
            S("cold-locked",0,2);
            Check(held.Length==original.Length,"Failed first tail read must not append or initialize an unknown tail");
        }
        S("cold-locked",-20,99);Check(File.ReadAllBytes(coldPath).Length==original.Length,"Retry must reload the durable tail before rejecting an older timestamp");
        S("cold-locked",1,3);var recovered=Read("cold-locked",Now.AddMinutes(-10),Now.AddMinutes(1));
        Check((double)recovered["usedPercent"]==2 && (bool)recovered["hasGaps"] && recovered["historyError"]==null,"Unlocked cold tail must be read again before appending");
        Console.WriteLine("PASS separate-process restore and append without truncation");
        Console.WriteLine("PASS cold tail read failure retries after a real share lock is released");
    }
    public static void Run() {
        CutInsideConflict();
        QuoteWindows();
        var unknown=Read("empty",Now.AddDays(-1),Now);Check(unknown["usedPercent"]==null && (string)unknown["status"]=="insufficient_history" && !Directory.Exists(Folder("empty")),"Unknown stays unknown and reads do not create history");Pass("empty history is read-only and unavailable");
        foreach(var offset in new[]{-10,0}) {
            var windows=new List<object>{
                new Dictionary<string,object>{{"label","Weekly"},{"usedPercent",70},{"resetAt",Reset}},
                new Dictionary<string,object>{{"label","5h"},{"usedPercent",offset<0?100:1},{"resetAt",Reset-86400}}};
            RecentUsage.Record(Root,Key("short"),"short",new Dictionary<string,object>{{"windows",windows}},Now.AddMinutes(offset),limitReached:offset<0);
        }
        var observedShort=new List<double>();
        var capFlags=new List<bool>();
        var shortHistory=RecentUsage.Read(Root,Key("short"),Now.AddMinutes(-10),Now,observe:(time,used,deadline,shortReset)=>observedShort.Add(shortReset),
            observeLimit:(time,reached)=>capFlags.Add(reached));
        var sharedFlags=new List<bool>();
        long observedBoundary=-1;
        var sharedShort=RecentUsage.SharedSamples(Root,Key("short"),Now,observeLimit:(time,reached)=>sharedFlags.Add(reached),
            observeBoundary:value=>observedBoundary=value);
        Check(sharedFlags.Count==2 && sharedFlags[0] && !sharedFlags[1] && observedBoundary==0,
            "Upload can reuse full history evidence locally before downsampling weekly readings");
        Check(capFlags.Count==2 && capFlags[0] && !capFlags[1] && observedShort.Count==2 && observedShort[0]==Reset-86400 && observedShort[1]==-(Reset-86400) &&
            (double)shortHistory["usedPercent"]==0 && sharedShort.Length==2 && sharedShort[0].Length==3 &&
            Convert.ToDouble(sharedShort[0][1])==70,"5h cap stays local and independent of weekly history");
        Pass("5h cap and recovery are durable without changing the shared weekly schema");
        S("a",-180,1);S("a",-60,3);S("a",-10,5);S("a",0,6);
        RecentUsage.Read(Root,Key("a"),Now.AddHours(-4),Now,observeLimit:(time,reached)=>capFlags.Add(reached));
        Check(capFlags.Count==2,"Legacy weekly observations never fabricate a reached flag");
        var a=Read("a",Now.AddMinutes(-60),Now.AddMinutes(-10));Check((double)a["usedPercent"]==2 && (bool)a["fullWindow"],"Exact selected endpoints");Pass("precise arbitrary historical endpoints");
        Sample("precision","precision-session",Now.AddMinutes(-10).AddTicks(1),3,Reset);Sample("precision","precision-session",Now.AddTicks(-1),5,Reset);
        var precise=Read("precision",Now.AddMinutes(-10),Now);
        Check((bool)precise["fullWindow"] && (double)precise["usedPercent"]==2 && !(bool)Read("precision",Now.AddMinutes(-10).AddMilliseconds(-1),Now)["fullWindow"],
            "Only sub-millisecond differences are equivalent for coverage without changing sample selection");Pass("coverage classification uses renderer precision");
        Sample("jitter","jitter-session",Now.AddMinutes(-10),6,Reset);Sample("jitter","jitter-session",Now,8,Reset+1);
        var jitter=Read("jitter",Now.AddMinutes(-10),Now);
        Check((double)jitter["usedPercent"]==2 && !(bool)jitter["crossReset"],"One-second drift inside an active increasing window preserves samples");Pass("active reset timestamp drift");
        S("b",-60,30);S("b",-10,40);Check((double)Read("b",Now.AddMinutes(-60),Now.AddMinutes(-10))["usedPercent"]==10 && (double)Read("a",Now.AddMinutes(-60),Now.AddMinutes(-10))["usedPercent"]==2,"Stable account isolation");Pass("account A/B separation and return to A");
        Sample("a","a-returned",Now.AddMinutes(1),7,Reset);var returned=Read("a",Now.AddMinutes(-10),Now.AddMinutes(1));Check((double)returned["usedPercent"]==2 && (bool)returned["hasGaps"] && !(bool)returned["fullWindow"],"Account return marks gap");Pass("account-switch continuity is not invented");
        S("old",-900,1);S("old",0,3);Check((double)Read("old",Now.AddMinutes(-900),Now)["usedPercent"]==2,"No four-hour pruning");Pass("history older than four hours retained");
        var dayStart=Now.AddDays(-5);Sample("days","days-session",dayStart,1,Reset);Sample("days","days-session",dayStart.AddDays(1),4,Reset);Sample("days","days-session",dayStart.AddDays(2),8,Reset);
        Check((double)Read("days",dayStart.AddDays(1),dayStart.AddDays(2))["usedPercent"]==4,"Multi-day range");Pass("daily partitions and multi-day selected history");
        var offsetStart=new DateTimeOffset(2026,10,29,7,59,0,TimeSpan.FromHours(8));var offsetEnd=offsetStart.AddMinutes(2);
        Sample("timezone","timezone-session",offsetStart,1,Reset);Sample("timezone","timezone-session",offsetEnd,2,Reset);
        Check((double)Read("timezone",offsetStart.ToUniversalTime(),offsetEnd.ToUniversalTime())["usedPercent"]==1 && Directory.GetFiles(Folder("timezone"),"*.jsonl").Length==2,"Offset timestamps use UTC file dates while retaining exact instants");Pass("local timezone intervals cross UTC partitions correctly");
        S("partial",-9,30);S("partial",0,32);var p=Read("partial",Now.AddMinutes(-13),Now);Check((double)p["usedPercent"]==2 && (string)p["status"]=="partial" && (double)p["coveredSeconds"]==540,"Partial endpoints");Pass("partial coverage exposes actual sample interval");
        S("outside",-12,30);S("outside",-2,32);var outside=Read("outside",Now.AddMinutes(-10),Now);Check(outside["usedPercent"]==null && outside["coverageStartAt"]!=null,"Outside samples excluded");Pass("no borrowing samples outside selected bounds");
        Sample("reset","reset-session",Now.AddMinutes(-10),95,Reset);Sample("reset","reset-session",Now,2,Reset+604800);
        Check((string)Read("reset",Now.AddMinutes(-10),Now)["status"]=="reset" && Read("reset",Now.AddMinutes(-10),Now)["usedPercent"]==null,"No cross reset subtraction");Pass("cross-reset intervals remain unknown");
        var epoch=new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero);var boundary=(Now.AddMinutes(-5)-epoch).TotalSeconds;
        Sample("cross","cross-session",Now.AddMinutes(-20),10,boundary);Sample("cross","cross-session",Now.AddMinutes(-10),14,boundary);
        Sample("cross","cross-session",Now.AddMinutes(-4),2,boundary+604800);Sample("cross","cross-session",Now,6,boundary+604800);
        var cross=Read("cross",Now.AddMinutes(-20),Now);var crossSegments=(List<Dictionary<string,object>>)cross["segments"];
        Check((double)cross["usedPercent"]==8 && (string)cross["status"]=="partial" && (bool)cross["crossReset"] && (bool)cross["weeklyReset"] && !(bool)cross["resetAdjusted"] && !(bool)cross["inCycleReset"] && !(bool)cross["fullWindow"] && crossSegments.Count==2,"Only measured within-cycle changes are summed");
        Check((double)cross["coveredSeconds"]==840 && (string)cross["sampledStartAt"]==Now.AddMinutes(-20).ToString("o") && (string)cross["sampledEndAt"]==Now.ToString("o"),"Disjoint sampled durations exclude the reset gap");Pass("cross-reset observed segments do not invent boundary consumption");
        var clipped=Read("cross",Now.AddMinutes(-15),Now);Check((double)clipped["usedPercent"]==4 && ((List<Dictionary<string,object>>)clipped["segments"]).Count==1 && (string)clipped["sampledStartAt"]==Now.AddMinutes(-4).ToString("o"),"A selected interval cannot borrow an earlier sample");Pass("cross-reset segments respect the selected range");
        Sample("expired","expired-session",Now.AddMinutes(-20),10,boundary);Sample("expired","expired-session",Now.AddMinutes(-10),14,boundary);
        Sample("expired","expired-session",Now.AddMinutes(-5),99,boundary);
        Sample("expired","expired-session",Now.AddMinutes(-4),2,boundary+604800);Sample("expired","expired-session",Now,6,boundary+604800);
        var expired=Read("expired",Now.AddMinutes(-20),Now);
        Check((double)expired["usedPercent"]==8 && (string)expired["status"]=="partial" && (bool)expired["hasGaps"] && (bool)expired["crossReset"] && ((List<Dictionary<string,object>>)expired["segments"]).Count==2,"An expired sample must not poison valid pairs around a confirmed reset");
        Sample("expired-gap","expired-gap-session",Now.AddMinutes(-20),10,Reset);Sample("expired-gap","expired-gap-session",Now.AddMinutes(-10),14,Reset);
        Sample("expired-gap","expired-gap-session",Now.AddMinutes(-5),99,boundary);
        Sample("expired-gap","expired-gap-session",Now.AddMinutes(-4),20,Reset);Sample("expired-gap","expired-gap-session",Now,24,Reset);
        var expiredGap=Read("expired-gap",Now.AddMinutes(-20),Now);
        Check((double)expiredGap["usedPercent"]==8 && !(bool)expiredGap["crossReset"] && (bool)expiredGap["hasGaps"],"An expired gap is not measured even if the deadline on either side matches");
        Check(Read("expired-gap",Now.AddMinutes(-10),Now.AddMinutes(-4))["usedPercent"]==null,"An expired gap cannot turn two isolated samples into a measurement");Pass("expired deadlines preserve valid segments without counting the gap");
        Sample("cross-singles","cross-singles-session",Now.AddMinutes(-10),95,boundary);Sample("cross-singles","cross-singles-session",Now.AddMinutes(-4),2,boundary+604800);
        var singles=Read("cross-singles",Now.AddMinutes(-10),Now);Check((bool)singles["crossReset"] && singles["usedPercent"]==null && (string)singles["status"]=="reset","One sample per cycle is not a zero measurement");Pass("single samples across a reset remain unavailable");
        Sample("cross-gap","cross-gap-session",Now.AddMinutes(-20),10,boundary);RecentUsage.Break("cross-gap-session");Sample("cross-gap","cross-gap-session",Now.AddMinutes(-10),14,boundary);
        Sample("cross-gap","cross-gap-session",Now.AddMinutes(-4),2,boundary+604800);Sample("cross-gap","cross-gap-session",Now,6,boundary+604800);
        var crossGap=Read("cross-gap",Now.AddMinutes(-20),Now);Check((double)crossGap["usedPercent"]==8 && (bool)crossGap["hasGaps"] && (string)crossGap["status"]=="partial","Request interruptions remain visible across reset");Pass("cross-reset sampling interruptions remain explicit");
        Sample("cross-zero","cross-zero-session",Now.AddMinutes(-20),80,boundary);Sample("cross-zero","cross-zero-session",Now.AddMinutes(-10),80,boundary);
        Sample("cross-zero","cross-zero-session",Now.AddMinutes(-4),2,boundary+604800);Sample("cross-zero","cross-zero-session",Now,2,boundary+604800);
        Check((double)Read("cross-zero",Now.AddMinutes(-20),Now)["usedPercent"]==0,"Observed zero across cycles is distinct from missing samples");Pass("cross-reset measured zero");
        Sample("one-pair","one-pair-session",Now.AddMinutes(-20),7,boundary);Sample("one-pair","one-pair-session",Now.AddMinutes(-4),2,boundary+604800);Sample("one-pair","one-pair-session",Now,6,boundary+604800);
        var onePair=Read("one-pair",Now.AddMinutes(-20),Now);Check((double)onePair["usedPercent"]==4 && ((List<Dictionary<string,object>>)onePair["segments"]).Count==1 && (string)onePair["sampledStartAt"]==Now.AddMinutes(-4).ToString("o"),"Single-point cycles are not counted as measured coverage");Pass("unpaired cycle remains uncovered");
        var boundary1=(Now.AddMinutes(-15)-epoch).TotalSeconds;var boundary2=(Now.AddMinutes(-5)-epoch).TotalSeconds;
        Sample("multiple","multiple-session",Now.AddMinutes(-25),10,boundary1);Sample("multiple","multiple-session",Now.AddMinutes(-20),95,boundary1);
        Sample("multiple","multiple-session",Now.AddMinutes(-14),2,boundary2);Sample("multiple","multiple-session",Now.AddMinutes(-10),90,boundary2);
        Sample("multiple","multiple-session",Now.AddMinutes(-4),1,boundary2+604800);Sample("multiple","multiple-session",Now,5,boundary2+604800);
        var multiple=Read("multiple",Now.AddMinutes(-25),Now);Check((double)multiple["usedPercent"]==177 && ((List<Dictionary<string,object>>)multiple["segments"]).Count==3,"Cross-cycle percentage points may exceed 100");Pass("multiple cycles and values over 100");
        Sample("shift","shift-session",Now.AddMinutes(-20),3,Reset);Sample("shift","shift-session",Now.AddMinutes(-10),6,Reset);
        Sample("shift","shift-session",Now.AddMinutes(-4),8,Reset+30);Sample("shift","shift-session",Now,10,Reset+30);
        var shifted=Read("shift",Now.AddMinutes(-20),Now);Check((double)shifted["usedPercent"]==5 && (bool)shifted["resetAdjusted"],"An early change of reset time is not declared a confirmed reset");Pass("reset-time adjustment is reported separately");
        Sample("shift-down","shift-down-session",Now.AddMinutes(-20),80,Reset);Sample("shift-down","shift-down-session",Now.AddMinutes(-10),90,Reset);
        Sample("shift-down","shift-down-session",Now.AddMinutes(-4),2,Reset+30);Sample("shift-down","shift-down-session",Now,6,Reset+30);
        var shiftDown=Read("shift-down",Now.AddMinutes(-20),Now);Check((double)shiftDown["usedPercent"]==14 && (string)shiftDown["status"]=="partial" && (bool)shiftDown["resetAdjusted"] && !(bool)shiftDown["weeklyReset"] && !(bool)shiftDown["inCycleReset"] && !(bool)shiftDown["fullWindow"] && ((List<Dictionary<string,object>>)shiftDown["segments"]).Count==2,"An early boundary with a decrease still keeps the verified within-period increments");Pass("early cycle changes sum measured segments without charging the boundary");
        Sample("card-zero","card-zero-session",Now.AddMinutes(-20),70,Reset);Sample("card-zero","card-zero-session",Now.AddMinutes(-10),85,Reset);
        Sample("card-zero","card-zero-session",Now.AddMinutes(-4),0,Reset);Sample("card-zero","card-zero-session",Now,6,Reset);
        var cardZero=Read("card-zero",Now.AddMinutes(-20),Now);
        Check((double)cardZero["usedPercent"]==21 && (string)cardZero["status"]=="partial" && (bool)cardZero["crossReset"] && (bool)cardZero["resetAdjusted"] && (bool)cardZero["inCycleReset"] && !(bool)cardZero["weeklyReset"] && ((List<Dictionary<string,object>>)cardZero["segments"]).Count==2,"Same-deadline reset to zero splits segments and sums both sides");
        Sample("card-used","card-used-session",Now.AddMinutes(-20),70,Reset);Sample("card-used","card-used-session",Now.AddMinutes(-10),85,Reset);
        Sample("card-used","card-used-session",Now.AddMinutes(-4),3,Reset);Sample("card-used","card-used-session",Now,11,Reset);
        var cardUsed=Read("card-used",Now.AddMinutes(-20),Now);
        Check((double)cardUsed["usedPercent"]==23 && (string)cardUsed["status"]=="partial" && (bool)cardUsed["crossReset"] && (bool)cardUsed["resetAdjusted"] && (bool)cardUsed["inCycleReset"] && ((List<Dictionary<string,object>>)cardUsed["segments"]).Count==2,"Same-deadline sharp reset drop to low usage splits segments");
        Sample("card-low","card-low-session",Now.AddMinutes(-10),15,Reset);Sample("card-low","card-low-session",Now.AddMinutes(-4),0,Reset);Sample("card-low","card-low-session",Now,5,Reset);
        var cardLow=Read("card-low",Now.AddMinutes(-10),Now);
        Check((double)cardLow["usedPercent"]==5 && (string)cardLow["status"]=="partial" && (bool)cardLow["inCycleReset"] && ((List<Dictionary<string,object>>)cardLow["segments"]).Count==1,"Reset card from low usage preserves post-reset segment");
        Sample("card-singles","card-singles-session",Now.AddMinutes(-10),85,Reset);Sample("card-singles","card-singles-session",Now,0,Reset);
        var cardSingles=Read("card-singles",Now.AddMinutes(-10),Now);
        Check((string)cardSingles["status"]=="reset" && cardSingles["usedPercent"]==null && (bool)cardSingles["inCycleReset"],"Single samples across in-cycle reset report reset instead of counter_decreased");
        Sample("weekly-and-card","weekly-and-card-session",Now.AddMinutes(-25),70,boundary1);Sample("weekly-and-card","weekly-and-card-session",Now.AddMinutes(-20),80,boundary1);
        Sample("weekly-and-card","weekly-and-card-session",Now.AddMinutes(-14),10,boundary1+604800);Sample("weekly-and-card","weekly-and-card-session",Now.AddMinutes(-10),22,boundary1+604800);
        Sample("weekly-and-card","weekly-and-card-session",Now.AddMinutes(-4),0,boundary1+604800);Sample("weekly-and-card","weekly-and-card-session",Now,6,boundary1+604800);
        var weeklyAndCard=Read("weekly-and-card",Now.AddMinutes(-25),Now);
        Check((double)weeklyAndCard["usedPercent"]==28 && (bool)weeklyAndCard["weeklyReset"] && (bool)weeklyAndCard["inCycleReset"] && (bool)weeklyAndCard["resetAdjusted"] && ((List<Dictionary<string,object>>)weeklyAndCard["segments"]).Count==3,"Weekly auto-reset and mid-cycle reset card combine into three verified segments");Pass("in-cycle resets and reset cards split segments without confusing counter corrections");
        Sample("drift-dip-plus","ddp",Now.AddMinutes(-20),70,Reset);Sample("drift-dip-plus","ddp",Now.AddMinutes(-15),85,Reset);
        Sample("drift-dip-plus","ddp",Now.AddMinutes(-10),84,Reset+1);Sample("drift-dip-plus","ddp",Now,88,Reset+1);
        Check((string)Read("drift-dip-plus",Now.AddMinutes(-20),Now)["status"]=="counter_decreased","+-1s drift with minor drop must remain counter_decreased");
        Sample("drift-dip-minus","ddm",Now.AddMinutes(-20),70,Reset);Sample("drift-dip-minus","ddm",Now.AddMinutes(-15),90,Reset);
        Sample("drift-dip-minus","ddm",Now.AddMinutes(-10),85,Reset-1);Sample("drift-dip-minus","ddm",Now,88,Reset-1);
        Check((string)Read("drift-dip-minus",Now.AddMinutes(-20),Now)["status"]=="counter_decreased","-1s drift with 5pp drop must remain counter_decreased");
        Sample("post-card-drift-dip","pcdd",Now.AddMinutes(-20),90,Reset);Sample("post-card-drift-dip","pcdd",Now.AddMinutes(-15),0,Reset);
        Sample("post-card-drift-dip","pcdd",Now.AddMinutes(-10),5,Reset);Sample("post-card-drift-dip","pcdd",Now,4,Reset-1);
        Check((string)Read("post-card-drift-dip",Now.AddMinutes(-20),Now)["status"]=="counter_decreased","Post-reset -1s drift with minor dip must remain counter_decreased");
        Sample("early-and-card","eac",Now.AddMinutes(-25),70,Reset);Sample("early-and-card","eac",Now.AddMinutes(-20),80,Reset);
        Sample("early-and-card","eac",Now.AddMinutes(-14),10,Reset+300);Sample("early-and-card","eac",Now.AddMinutes(-10),25,Reset+300);
        Sample("early-and-card","eac",Now.AddMinutes(-4),0,Reset+300);Sample("early-and-card","eac",Now,5,Reset+300);
        var eac=Read("early-and-card",Now.AddMinutes(-25),Now);
        Check((double)eac["usedPercent"]==30 && (bool)eac["earlyReset"] && (bool)eac["inCycleReset"] && !(bool)eac["weeklyReset"] && ((List<Dictionary<string,object>>)eac["segments"]).Count==3,"Early reset and in-cycle reset flags stay distinct");Pass("drift dips stay counter_decreased and mixed early/in-cycle resets stay distinct");
        Sample("cross-correction","cross-correction-session",Now.AddMinutes(-20),80,boundary);Sample("cross-correction","cross-correction-session",Now.AddMinutes(-10),90,boundary);
        Sample("cross-correction","cross-correction-session",Now.AddMinutes(-4),5,boundary+604800);Sample("cross-correction","cross-correction-session",Now.AddMinutes(-2),4,boundary+604800);
        Check((string)Read("cross-correction",Now.AddMinutes(-20),Now)["status"]=="counter_decreased" && Read("cross-correction",Now.AddMinutes(-20),Now)["usedPercent"]==null,"Corrections inside a cycle cannot be summed");Pass("cross-reset correction is not counted as consumption");
        S("rollback",-10,80);S("rollback",-5,90);S("rollback",0,85);Check((string)Read("rollback",Now.AddMinutes(-10),Now)["status"]=="counter_decreased","Intermediate correction");Pass("counter corrections remain unknown");
        S("zero",-10,10);S("zero",0,10);Check((double)Read("zero",Now.AddMinutes(-10),Now)["usedPercent"]==0,"Real zero");Pass("measured zero remains distinct from missing data");
        S("failure",-10,1);RecentUsage.Break("failure-session");S("failure",0,2);var gap=Read("failure",Now.AddMinutes(-10),Now);Check((double)gap["usedPercent"]==1 && (bool)gap["hasGaps"] && (string)gap["status"]=="partial","Failure interrupts segment");Pass("request failures create visible sampling gaps without extra requests");
        S("ordered",-10,1);S("ordered",0,2);S("ordered",-5,80);Check((double)Read("ordered",Now.AddMinutes(-10),Now)["usedPercent"]==1,"Old response cannot append out of order");Pass("out-of-order samples do not corrupt append history");
        S("clock",-60,2);S("clock",-50,3);S("clock",20,90);
        var previousClockFile=File.ReadAllText(Day("clock",Now));
        Sample("clock","clock-session",Now.AddMinutes(-20),30,Reset,true);
        Sample("clock","clock-session",Now,33,Reset,true);
        var clippedClock=Read("clock",Now.AddHours(-1),Now);
        var clockQuotes=RecentUsage.QuoteCycles(Root,Key("clock"),Now.AddHours(-1),Now,Now,
            new object[][]{new object[]{Now.AddMinutes(-10).ToUnixTimeSeconds(),0,Reset}});
        Check(clockQuotes.Count==1 && clockQuotes[0].From==Now.AddMinutes(-20) && clockQuotes[0].Until==Now.AddDays(2),
            "Old clock and peer readings cannot reprice the post-rollback timeline");
        Check((double)clippedClock["usedPercent"]==3 && (bool)clippedClock["clockChanged"] && (bool)clippedClock["hasGaps"] && !(bool)clippedClock["fullWindow"],"A rollback never combines the old and the new observations");
        Check((double)Read("clock",Now.AddMinutes(-60),Now.AddMinutes(-50))["usedPercent"]==1 && File.ReadAllText(Day("clock",Now))==previousClockFile,"Earlier history and source files remain valid");
        Check((bool)Read("clock",Now.AddMinutes(-20),Now)["fullWindow"],"A fully observed range after the rollback can be measured");Pass("clock rollback preserves old files and resumes from a new boundary");
        var before=File.ReadAllBytes(Day("a",Now));for(int i=0;i<8;i++)Read("a",Now.AddMinutes(-60),Now);Check(Convert.ToBase64String(before)==Convert.ToBase64String(File.ReadAllBytes(Day("a",Now))),"Read must not append");
        var json=File.ReadAllText(Day("a",Now));Check(!json.Contains(Key("a")) && !json.Contains("account_id") && !json.Contains("token") && !json.Contains("AccountId"),"Only allowlisted sample fields are persisted");Pass("read-only queries and private allowlisted records");
        S("corrupt",-10,1);File.AppendAllText(Day("corrupt",Now),"{broken}\n",new UTF8Encoding(false));S("corrupt",0,2);
        var corrupt=Read("corrupt",Now.AddMinutes(-10),Now);Check(corrupt["usedPercent"]==null && (string)corrupt["status"]=="unavailable" && (string)corrupt["historyError"]=="HISTORY_CORRUPT","Corrupt data cannot silently disappear");Pass("corrupt selected data is reported without fabricated totals");
        S("torn",-10,1);var prefix=File.ReadAllText(Day("torn",Now));File.AppendAllText(Day("torn",Now),"{partial",new UTF8Encoding(false));S("torn",0,2);
        var torn=File.ReadAllText(Day("torn",Now));Check(torn.StartsWith(prefix+"{partial\n") && torn.Contains("\"used\":2") && torn.EndsWith("\n"),"Append must preserve earlier bytes and separate torn tail");
        Check((string)Read("torn",Now.AddMinutes(-10),Now)["historyError"]=="HISTORY_CORRUPT","Torn record remains explicit");Pass("torn final records preserve old data and do not destroy the next append");
        S("locked",-10,1);S("locked",0,2);Check((double)Read("locked",Now.AddMinutes(-10),Now)["usedPercent"]==1,"Prime the history cache");using(var held=new FileStream(Day("locked",Now),FileMode.Open,FileAccess.ReadWrite,FileShare.None)) {
            var locked=Read("locked",Now.AddMinutes(-10),Now);Check((string)locked["historyError"]=="HISTORY_READ_FAILED" && locked["usedPercent"]==null,"Unreadable selected history");
        }Check((double)Read("locked",Now.AddMinutes(-10),Now)["usedPercent"]==1,"Read can recover after file unlock");Pass("read failures remain explicit and recoverable");
        Directory.CreateDirectory(Day("write",Now));S("write",-1,1);var write=Read("write",Now.AddMinutes(-10),Now);Check((string)write["historyError"]=="HISTORY_WRITE_FAILED" && (string)write["status"]=="unavailable","Storage failure cannot be fake success");
        Check(Read("other",Now.AddMinutes(-10),Now)["historyError"]==null,"A's write failure cannot contaminate B");
        Directory.Delete(Day("write",Now));S("write",0,2);S("write",1,3);Check(Read("write",Now,Now.AddMinutes(1))["historyError"]==null,"Successful append recovers write state");Pass("write failures do not break official data or leak across accounts");
        var oldest=Now.AddDays(-8);var selected=Now.AddDays(-4);var newest=Now.AddDays(-1);
        Sample("seek","seek-session",oldest,1,Reset);Sample("seek","seek-session",selected,3,Reset);Sample("seek","seek-session",selected.AddMinutes(2),4,Reset);Sample("seek","seek-session",newest,5,Reset);
        File.WriteAllText(Day("seek",Now.AddDays(-6)),"unrelated corrupt history\n",new UTF8Encoding(false));
        Check((double)Read("seek",selected,selected.AddMinutes(2))["usedPercent"]==1 && Read("seek",selected,selected.AddMinutes(2))["historyError"]==null,"Unselected interior date is not read");Pass("queries read selected dates and necessary edge files only");
        File.AppendAllText(Day("seek",oldest),"unrelated corrupt history\n",new UTF8Encoding(false));
        var seek=Read("seek",selected,selected.AddMinutes(2));
        Check((double)seek["usedPercent"]==1 && seek["historyError"]==null && !(bool)seek["hasGaps"],"Outside edge corruption is not charged to the selected range");Pass("unselected edge records cannot invalidate measured totals");
        File.WriteAllText(Day("seek",oldest),"",new UTF8Encoding(false));File.WriteAllText(Day("seek",newest),"",new UTF8Encoding(false));
        seek=Read("seek",selected,selected.AddMinutes(2));
        Check((string)seek["coverageStartAt"]==selected.ToString("o") && (string)seek["coverageEndAt"]==selected.AddMinutes(2).ToString("o"),
            "An empty edge partition cannot hide the first or last recorded sample");Pass("empty edge partitions preserve real coverage");
        var cycReset=(long)(Now.AddDays(5)-new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero)).TotalSeconds;
        var natCycle=RecentUsage.CurrentCycle(Root,Key("cyc-nat"),Now,cycReset);
        Check(natCycle!=null && (string)natCycle["kind"]=="weekly" && (string)natCycle["startAt"]==Now.AddDays(-2).ToString("o"),
            "Natural weekly cycle derives exact resetAt - 7d start without prior samples");
        Sample("cyc-card","s1",Now.AddHours(-5),88,cycReset);
        Sample("cyc-card","s1",Now.AddHours(-2),0,cycReset);
        Sample("cyc-card","s1",Now.AddHours(-1),6,cycReset);
        var cardCycle=RecentUsage.CurrentCycle(Root,Key("cyc-card"),Now,cycReset);
        Check(cardCycle!=null && (string)cardCycle["kind"]=="in_cycle" && (string)cardCycle["startAt"]==Now.AddHours(-2).ToString("o"),
            "In-cycle reset card sets cycle start to the post-reset sample");
        var stalePeer=new object[][]{new object[]{(long)(Now.AddHours(-2).AddSeconds(1)-new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero)).TotalSeconds,88,cycReset}};
        var guardedCycle=RecentUsage.CurrentCycle(Root,Key("cyc-card"),Now,cycReset,stalePeer);
        Check(guardedCycle!=null && (string)guardedCycle["kind"]=="in_cycle" && (string)guardedCycle["startAt"]==Now.AddHours(-2).ToString("o"),
            "Stale peer sample right after in-cycle reset cannot shift cycle start");
        stalePeer[0][0]=Now.AddHours(-2).AddMinutes(5).ToUnixTimeSeconds();
        var delayedCycle=RecentUsage.CurrentCycle(Root,Key("cyc-card"),Now,cycReset,stalePeer);
        Check((string)delayedCycle["startAt"]==Now.AddHours(-2).ToString("o"),
            "A peer still reporting the pre-reset high five minutes later cannot erase an hour of the cycle");
        S("recent-low",-6,80); S("recent-low",-5,0);
        var quickPeers=new object[][] {
            new object[]{Now.AddMinutes(-4).ToUnixTimeSeconds(),1,Reset},
            new object[]{Now.AddMinutes(-3).ToUnixTimeSeconds(),2,Reset},
            new object[]{Now.AddMinutes(-2).ToUnixTimeSeconds(),0,Reset}
        };
        var quickCycle=RecentUsage.CurrentCycle(Root,Key("recent-low"),Now,Reset,quickPeers);
        var quickInterval=RecentUsage.Read(Root,Key("recent-low"),Now.AddMinutes(-6),Now,quickPeers);
        Check((string)quickCycle["startAt"]==Now.AddMinutes(-2).ToString("o") &&
            (double)quickInterval["usedPercent"]==2,
            "Low peer progress and a second reset inside five minutes survive cycle and interval selection");
        S("recent-local",-4,1); S("recent-local",-3,2);
        var quickLocal=RecentUsage.Read(Root,Key("recent-local"),Now.AddMinutes(-6),Now,new object[][] {
            new object[]{Now.AddMinutes(-6).ToUnixTimeSeconds(),80,Reset},
            new object[]{Now.AddMinutes(-5).ToUnixTimeSeconds(),0,Reset}
        });
        Check((double)quickLocal["usedPercent"]==2 && (bool)quickLocal["inCycleReset"],
            "Low local progress immediately after a peer reset remains usable");
        var nextResetPts=new object[][]{
            new object[]{Now.AddMinutes(-50).ToUnixTimeSeconds(),6,cycReset},
            new object[]{Now.AddMinutes(-30).ToUnixTimeSeconds(),92,cycReset},
            new object[]{Now.AddMinutes(-10).ToUnixTimeSeconds(),0,cycReset}
        };
        var nextCycle=RecentUsage.CurrentCycle(Root,Key("cyc-card"),Now,cycReset,nextResetPts);
        Check((string)nextCycle["startAt"]==Now.AddMinutes(-10).ToString("o"),
            "A peer confirming the low then a fresh rise and reset can establish another cycle");
        Sample("cyc-card","s1",Now.AddMinutes(-30),92,cycReset);
        Sample("cyc-card","s1",Now.AddMinutes(-10),0,cycReset);
        var localNext=RecentUsage.CurrentCycle(Root,Key("cyc-card"),Now,cycReset,stalePeer);
        Check((string)localNext["startAt"]==Now.AddMinutes(-10).ToString("o"),
            "A genuine second local reset is retained even with a lagging peer");
        var peerResetPts=new object[][]{
            new object[]{(long)(Now.AddHours(-4)-new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero)).TotalSeconds,70,cycReset},
            new object[]{(long)(Now.AddHours(-3)-new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero)).TotalSeconds,0,cycReset}
        };
        var peerCycle=RecentUsage.CurrentCycle(Root,Key("cyc-peer"),Now,cycReset,peerResetPts);
        Check(peerCycle!=null && (string)peerCycle["kind"]=="in_cycle" && (string)peerCycle["startAt"]==Now.AddHours(-3).ToString("o"),
            "Peer shared samples propagate in-cycle reset start to teammates");
        var earlyOldReset=(long)(Now.AddDays(3)-new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero)).TotalSeconds;
        var earlyNewReset=(long)(Now.AddDays(6)-new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero)).TotalSeconds;
        Sample("cyc-early","s1",Now.AddHours(-6),90,earlyOldReset);
        Sample("cyc-early","s1",Now.AddHours(-4),2,earlyNewReset);
        var earlyCycle=RecentUsage.CurrentCycle(Root,Key("cyc-early"),Now,earlyNewReset);
        Check(earlyCycle!=null && (string)earlyCycle["kind"]=="early" && (string)earlyCycle["startAt"]==Now.AddHours(-4).ToString("o"),
            "Early reset before previous deadline sets cycle start to new cycle");
        Check(RecentUsage.CurrentCycle(Root,Key("cyc-none"),Now)==null,"Missing reset metadata returns null for week fallback");
        Pass("current cycle resolves natural, early, in-cycle and peer resets cleanly");

        // Exact real-world incident (CST 2026-12-20 07:30:34 -> 2026-12-27 07:30:34):
        // Local 18:57:09 & 19:06:10 (100%, :34); Peer C 18:57:34 (:34), 19:02:37 (+2s -> :36), 19:07:39 (:34);
        // Peer B 18:59:14 & 19:04:28 (:34); Peer A 19:02:47 (:34); all 100%.
        var cst=TimeSpan.FromHours(8);
        var incStart=new DateTimeOffset(2026,12,20,7,30,34,cst).ToUniversalTime();
        var incEnd=new DateTimeOffset(2026,12,27,7,30,34,cst).ToUniversalTime();
        var incReset=(double)incEnd.ToUnixTimeSeconds();
        var t185709=new DateTimeOffset(2026,12,24,18,57,9,cst).ToUniversalTime();
        var t185734=new DateTimeOffset(2026,12,24,18,57,34,cst).ToUniversalTime();
        var t185914=new DateTimeOffset(2026,12,24,18,59,14,cst).ToUniversalTime();
        var t190237=new DateTimeOffset(2026,12,24,19,2,37,cst).ToUniversalTime();
        var t190247=new DateTimeOffset(2026,12,24,19,2,47,cst).ToUniversalTime();
        var t190428=new DateTimeOffset(2026,12,24,19,4,28,cst).ToUniversalTime();
        var t190610=new DateTimeOffset(2026,12,24,19,6,10,cst).ToUniversalTime();
        var t190739=new DateTimeOffset(2026,12,24,19,7,39,cst).ToUniversalTime();
        Sample("inc","inc-s",t185709,100,incReset);
        Sample("inc","inc-s",t190610,100,incReset);
        var incPeers=new object[][] {
            new object[]{t190739.ToUnixTimeSeconds(),100,(long)incReset},
            new object[]{t190237.ToUnixTimeSeconds(),100,(long)incReset+2},
            new object[]{t185734.ToUnixTimeSeconds(),100,(long)incReset},
            new object[]{t190247.ToUnixTimeSeconds(),100,(long)incReset},
            new object[]{t185914.ToUnixTimeSeconds(),100,(long)incReset},
            new object[]{t190428.ToUnixTimeSeconds(),100,(long)incReset},
            // Duplicate drifted reading at exact same timestamp must not self-confirm
            new object[]{t190237.ToUnixTimeSeconds(),100,(long)incReset+2}
        };
        var incCycleAtRecovery=RecentUsage.CurrentCycle(Root,Key("inc"),t190739,incReset,incPeers);
        Check(incCycleAtRecovery!=null && (string)incCycleAtRecovery["kind"]=="weekly" &&
            (string)incCycleAtRecovery["startAt"]==incStart.ToString("o") &&
            (double)incCycleAtRecovery["resetAt"]==incReset,
            "Real incident: isolated +2s peer drift must keep weekly cycle starting 12/20 07:30:34 CST, not early 19:02:47");
        var incCycleAtTail=RecentUsage.CurrentCycle(Root,Key("inc"),t190237,incReset+2,incPeers);
        var tail=RecentUsage.QuoteCycles(Root,Key("inc"),t185709,t190237,t190237,incPeers);
        var healed=RecentUsage.QuoteCycles(Root,Key("inc"),t185709,t190739,t190739,incPeers);
        Check(tail.Count==1 && tail[0].Start==incStart && tail[0].Until==t190237 &&
            healed.Count==1 && healed[0].Start==incStart && healed[0].Until==incEnd && healed[0].Kind=="weekly",
            "A pending peer shift cuts off the usable tail and recovery rejoins it under its original quote");
        Check(incCycleAtTail!=null && (string)incCycleAtTail["kind"]=="weekly" &&
            (string)incCycleAtTail["startAt"]==incStart.ToString("o") &&
            (double)incCycleAtTail["resetAt"]==incReset,
            "Real incident tail: unconfirmed +2s tail and officialResetAt cannot overwrite confirmed weekly cycle");
        var incRead=RecentUsage.Read(Root,Key("inc"),t185709,t190739,incPeers);
        Check((double)incRead["usedPercent"]==0 && !(bool)incRead["crossReset"] && !(bool)incRead["earlyReset"] &&
            !(bool)incRead["resetAdjusted"] && (string)incRead["status"]!="counter_decreased",
            "Real incident Read: isolated +2s drift resolved by continuous surrounding cycle must not split or flag earlyReset");
        var incReadTail=RecentUsage.Read(Root,Key("inc"),t185709,t190237,incPeers);
        Check(!(bool)incReadTail["crossReset"] && !(bool)incReadTail["earlyReset"] && !(bool)incReadTail["resetAdjusted"] &&
            (bool)incReadTail["hasGaps"],
            "Real incident Read tail: unconfirmed +2s tail marks gap without inventing crossReset/earlyReset");
        // Local-only offline member experiencing isolated +2s drift in local history
        Sample("inc-local","s",t185709,40,incReset);
        Sample("inc-local","s",t190237,42,incReset+2);
        var localTailCycle=RecentUsage.CurrentCycle(Root,Key("inc-local"),t190237,incReset+2);
        Check(localTailCycle!=null && (string)localTailCycle["kind"]=="weekly" &&
            (string)localTailCycle["startAt"]==incStart.ToString("o") && (double)localTailCycle["resetAt"]==incReset,
            "Offline single member: unconfirmed local +2s tail cannot flip confirmed weekly cycle");
        Sample("inc-local","s",t190610,45,incReset);
        var localResolvedCycle=RecentUsage.CurrentCycle(Root,Key("inc-local"),t190610,incReset);
        var localResolvedRead=RecentUsage.Read(Root,Key("inc-local"),t185709,t190610);
        var localClosed=RecentUsage.ClosedCycles(Root,Key("inc-local"),t185709.AddMinutes(-1),t190610.AddMinutes(1),t190610.AddMinutes(1));
        var localShared=RecentUsage.SharedSamples(Root,Key("inc-local"),t190610);
        Check(localResolvedCycle!=null && (string)localResolvedCycle["kind"]=="weekly" &&
            (string)localResolvedCycle["startAt"]==incStart.ToString("o"),
            "Offline single member: local +2s drift resolved by returning to confirmed reset keeps weekly cycle");
        Check((double)localResolvedRead["usedPercent"]==5 && !(bool)localResolvedRead["crossReset"] &&
            !(bool)localResolvedRead["earlyReset"] && !(bool)localResolvedRead["resetAdjusted"],
            "Offline single member Read: resolved local +2s drift measures continuous 5pp without reset");
        Check(localClosed!=null && localClosed.Count==1 && localClosed[0].Count==3 &&
            localClosed[0][1].Reset==incReset+2,
            "ClosedCycles keeps one intact cycle while preserving raw drifted reset for calibration");
        Check(localShared.Length==2 && Convert.ToInt64(localShared[0][0])==t185709.ToUnixTimeSeconds() &&
            Convert.ToInt64(localShared[1][0])==t190610.ToUnixTimeSeconds(),
            "SharedSamples preserves earlier same-cycle sample and withholds isolated drifted sample");
        // Adjacent +1s chaining must NOT silently drift away from confirmed baseline D
        Sample("chain","s",Now.AddMinutes(-30),10,Reset);
        Sample("chain","s",Now.AddMinutes(-20),12,Reset+1);
        Sample("chain","s",Now.AddMinutes(-10),14,Reset+2);
        var chainTailRead=RecentUsage.Read(Root,Key("chain"),Now.AddMinutes(-30),Now.AddMinutes(-10));
        var chainTailCycle=RecentUsage.CurrentCycle(Root,Key("chain"),Now.AddMinutes(-10),Reset+2);
        Check((double)chainTailRead["usedPercent"]==2 && (bool)chainTailRead["hasGaps"] && !(bool)chainTailRead["crossReset"] &&
            chainTailCycle!=null && (double)chainTailCycle["resetAt"]==Reset,
            "Adjacent +1s->+2s chaining must not silently drift past confirmed baseline");
        Sample("chain","s",Now.AddMinutes(-8),16,Reset+3);
        Sample("chain","s",Now.AddMinutes(-6),18,Reset+4);
        Check((double)RecentUsage.CurrentCycle(Root,Key("chain"),Now,Reset+4)["resetAt"]==Reset,
            "Consecutive different offsets cannot confirm one another as a new deadline");
        foreach (int offset in new[]{-5,-3,-2,2,3,5,3600})
        {
            string account="capped-shift-"+offset;
            Sample(account,"s",Now.AddMinutes(-25),100,Reset);
            Sample(account,"s",Now.AddMinutes(-20),100,Reset);
            Sample(account,"s",Now.AddMinutes(-15),100,Reset+offset);
            Sample(account,"s",Now.AddMinutes(-10),100,Reset+offset);
            Sample(account,"s",Now.AddMinutes(-5),100,Reset);
            var afterShift=RecentUsage.CurrentCycle(Root,Key(account),Now,Reset);
            Check((double)afterShift["resetAt"]==Reset && (string)afterShift["kind"]=="weekly" &&
                !(bool)Read(account,Now.AddMinutes(-25),Now)["crossReset"],
                "Repeated unchanged capped progress is not evidence of a reset: "+offset);
        }
        Sample("card-drift","s",Now.AddMinutes(-15),95,Reset);
        Sample("card-drift","s",Now.AddMinutes(-10),100,Reset);
        Sample("card-drift","s",Now.AddMinutes(-5),0,Reset+2);
        Sample("card-drift","s",Now,1,Reset);
        var cardDrift=RecentUsage.CurrentCycle(Root,Key("card-drift"),Now,Reset);
        var cardRead=Read("card-drift",Now.AddMinutes(-15),Now);
        Check((double)cardDrift["resetAt"]==Reset && (string)cardDrift["kind"]=="in_cycle" &&
            (string)cardDrift["startAt"]==Now.AddMinutes(-5).ToString("o") && (double)cardRead["usedPercent"]==6,
            "A real progress reset followed by the original deadline keeps the reset card and its new progress");
        // Non-continuous progress during isolated +2s drift must remain a conflict gap, never bridged
        Sample("disputed-dip","s",Now.AddMinutes(-30),70,Reset);
        Sample("disputed-dip","s",Now.AddMinutes(-20),80,Reset);
        Sample("disputed-dip","s",Now.AddMinutes(-10),50,Reset+2);
        Sample("disputed-dip","s",Now,85,Reset);
        var disputedRead=RecentUsage.Read(Root,Key("disputed-dip"),Now.AddMinutes(-30),Now);
        var disputedQuotes=RecentUsage.QuoteCycles(Root,Key("disputed-dip"),Now.AddMinutes(-30),Now.AddMinutes(2),Now.AddMinutes(2),null);
        Check(disputedQuotes.Count==2 && disputedQuotes[0].Until==Now.AddMinutes(-10) &&
            disputedQuotes[1].Start==disputedQuotes[0].Start && disputedQuotes[1].From==Now,
            "An unresolved cut leaves a gap and resumes the original quote only with confirmed evidence");
        Check((bool)disputedRead["hasGaps"] && !(bool)disputedRead["crossReset"] && (double)disputedRead["usedPercent"]==10,
            "Non-continuous progress during +2s drift must not auto-resolve or bridge across the dispute");
        // Same-timestamp local vs drifted peer must not abort Read or corrupt cycle
        Sample("same-ts","s",Now.AddMinutes(-10),20,Reset);
        Sample("same-ts","s",Now,25,Reset);
        var sameTsPeers=new object[][] {
            new object[]{Now.AddMinutes(-10).ToUnixTimeSeconds(),20,(long)Reset+2},
            new object[]{Now.AddMinutes(-5).ToUnixTimeSeconds(),22,(long)Reset}
        };
        var sameTsRead=RecentUsage.Read(Root,Key("same-ts"),Now.AddMinutes(-10),Now,sameTsPeers);
        Check((double)sameTsRead["usedPercent"]==5 && !(bool)sameTsRead["crossReset"],
            "Same-timestamp peer +2s reset drift with identical usage must not abort Read");
        // Peer-only repeated +2s drift without progress reset must not hijack a local-confirmed cycle
        Sample("peer-repeat","s",t185709,100,incReset);
        var peerRepeat=new object[][] {
            new object[]{t185734.ToUnixTimeSeconds(),100,(long)incReset+2},
            new object[]{t190237.ToUnixTimeSeconds(),100,(long)incReset+2}
        };
        var peerRepeatCycle=RecentUsage.CurrentCycle(Root,Key("peer-repeat"),t190237,null,peerRepeat);
        Check(peerRepeatCycle!=null && (string)peerRepeatCycle["kind"]=="weekly" &&
            (double)peerRepeatCycle["resetAt"]==incReset,
            "Repeated peer-only +2s readings without progress reset cannot hijack a local-confirmed cycle");
        Pass("unified weekly cycle baseline, pending tail, isolated drift auto-resolution, anti-chaining, and conflict preservation");
        Console.WriteLine("Durable account history regressions: "+Groups+" groups passed.");
    }
__RECENT__
__VALUES__
}
'@
$harness = $harness.Replace('__RECENT__',$recent).Replace('__VALUES__',$values)
$root = Join-Path (Join-Path $PSScriptRoot '..\.runtime-test') ('account-history-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$code = Join-Path $root 'history.cs'
$exe = Join-Path $root 'history.exe'
[IO.File]::WriteAllText($code,$harness,(New-Object Text.UTF8Encoding $false))
$csc = Resolve-RoslynCsc
& $csc /nologo /codepage:65001 /target:exe "/out:$exe" /reference:System.dll /reference:System.Core.dll /reference:System.Web.Extensions.dll $code
if($LASTEXITCODE -ne 0){throw 'Account history harness failed to compile'}
& $exe $root seed
if($LASTEXITCODE -ne 0){throw 'Account history seed failed'}
& $exe $root restore
if($LASTEXITCODE -ne 0){throw 'Account history fresh-process restore failed'}
& $exe $root
if($LASTEXITCODE -ne 0){throw 'Account history regressions failed'}
