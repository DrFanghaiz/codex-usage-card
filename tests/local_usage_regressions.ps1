$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$methods = (Get-HelperModuleBody LocalUsage,LocalUsageIndex,LocalUsageScanner,LedgerSqlite,MachineLedger).Replace('AppDomain.CurrentDomain.BaseDirectory', 'TestIndexDirectory')
$values = Get-HelperModuleSection JsonHelpers 'Value readers'
$harness = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Security.Cryptography;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Threading;
using System.Web.Script.Serialization;
public static class LocalUsageRegressions
{
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();
    private static int checks;
    private static void Check(bool ok, string label) { if (!ok) throw new Exception(label); checks++; }
    private static string Stamp(int day, int minute) { return new DateTime(2026, 9, day, 12, minute, 0, DateTimeKind.Local).ToUniversalTime().ToString("o"); }
    private static Dictionary<string, object> C(long input, long cache, long output) { return new Dictionary<string, object> { { "input_tokens", input }, { "cached_input_tokens", cache }, { "output_tokens", output }, { "total_tokens", input + output }, { "reasoning_output_tokens", output } }; }
    private static string E(int day, int minute, Dictionary<string, object> total, Dictionary<string, object> last, string plan)
    {
        return Json.Serialize(new { type="event_msg", timestamp=Stamp(day, minute), payload=new { type="token_count", info=new { total_token_usage=total, last_token_usage=last }, rate_limits=new { plan_type=plan } } }) + "\n";
    }
    private static string TurnEvent(string kind, string root, string turn) { return Json.Serialize(new {type="event_msg",timestamp=Stamp(2,0),payload=new {type=kind,root_turn_id=root,turn_id=turn}})+"\n"; }
    private static string TimedTurnEvent(string kind, string root, string turn, int minute) { return Json.Serialize(new {type="event_msg",timestamp=Stamp(2,minute),payload=new {type=kind,root_turn_id=root,turn_id=turn}})+"\n"; }
    private static string UnstampedTurnEvent(string kind, string root, string turn) { return Json.Serialize(new {type="event_msg",timestamp=(string)null,payload=new {type=kind,root_turn_id=root,turn_id=turn}})+"\n"; }
    private static string TurnRecord(string root, string thread, string response, Dictionary<string,object> usage) { return Json.Serialize(new {type="token_usage_record",payload=new {root_turn_id=root,thread_id=thread,response_id=response,usage=usage}})+"\n"; }
    private static Dictionary<string,object> TurnRead(string root, params string[] ids) { return LocalUsage.Read(root,"2026-09-01","2026-09-02",DateTimeOffset.UtcNow,null,null,ids); }
    private static Dictionary<string,object> ConversationRead(string root, params string[] ids)
    {
        return (Dictionary<string,object>)LocalUsage.Read(root,"2026-09-01","2026-09-02",DateTimeOffset.UtcNow,null,null,null,ids)["conversation"];
    }
    private static Dictionary<string,object> Turn(Dictionary<string,object> result, int index=0) { return ((List<Dictionary<string,object>>)result["turns"])[index]; }
    private static string Meta(string provider) { return Json.Serialize(new { type="session_meta", payload=new { model_provider=provider } }) + "\n"; }
    private static string Model(string model) { return Json.Serialize(new { type="turn_context", payload=new { model=model } }) + "\n"; }
    private static Dictionary<string, object> CW(long input, long cache, long written, long output)
    {
        var result=C(input,cache,output); result["cache_write_input_tokens"]=written; return result;
    }
    private static int IssueCount(Dictionary<string, object> result, string code)
    {
        foreach(var issue in (List<Dictionary<string, object>>)result["issues"]) if ((string)issue["code"]==code) return (int)issue["count"];
        return 0;
    }
    private static string OfficialWithoutPlan(string text)
    {
        return text.Replace("\"plan_type\":null", "\"plan_type\":null,\"limit_id\":\"codex\",\"primary\":{\"used_percent\":4,\"window_minutes\":10080,\"resets_at\":1793196413}");
    }
    private static List<Dictionary<string, object>> Daily(Dictionary<string, object> result)
    {
        return (List<Dictionary<string, object>>)result["daily"];
    }
    private static Dictionary<string, object> Day(Dictionary<string, object> result, string date)
    {
        foreach (var day in Daily(result)) if ((string)day["date"]==date) return day;
        throw new Exception("Missing requested daily bucket: "+date);
    }
    private static void DailyMatches(Dictionary<string, object> result)
    {
        var sums=new Dictionary<string,long[]>();
        var events=0;
        var keys=new[] {"inputTokens","cachedInputTokens","cacheWriteInputTokens","outputTokens","totalTokens"};
        var previous="";
        foreach(var day in Daily(result))
        {
            var date=(string)day["date"];
            Check(String.CompareOrdinal(date,previous)>0 && String.CompareOrdinal(date,(string)result["start"])>=0 && String.CompareOrdinal(date,(string)result["end"])<=0,"Daily dates are ordered, unique and inside inclusive range");
            previous=date; events+=(int)day["eventCount"];
            foreach(var row in (List<Dictionary<string,object>>)day["models"])
            {
                var model=(string)row["model"];long[] sum;
                if (!sums.TryGetValue(model,out sum)){sum=new long[keys.Length];sums[model]=sum;}
                for(var index=0;index<keys.Length;index++)sum[index]+=Convert.ToInt64(row[keys[index]]);
            }
        }
        Check(events==(int)result["eventCount"],"Daily event totals equal interval count");
        foreach(var row in (List<Dictionary<string,object>>)result["models"])
        {
            var model=(string)row["model"];Check(sums.ContainsKey(model),"Each interval model exists in daily buckets");
            for(var index=0;index<keys.Length;index++)Check(sums[model][index]==Convert.ToInt64(row[keys[index]]),"Daily token fields equal interval model totals");
            sums.Remove(model);
        }
        Check(sums.Count==0,"Daily buckets contain no extra models");
    }
    private static string Startup(string id, string parent, int ordinal=5)
    {
        return Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",session_id=id,parent_thread_id=parent,
            source=new {subagent=new {other="review"}},subagent_history_start_ordinal=ordinal,timestamp=Stamp(2,0)}})+"\n"+
            "{\"type\":\"compacted\",\"payload\":{}}\n{\"type\":\"world_state\",\"payload\":{}}\n"+Model("gpt-6-astra");
    }
    private static string Dir(string parent, string child) { var path=Path.Combine(parent,child); Directory.CreateDirectory(path); return path; }
    private static Dictionary<string, object> Read(string root, string start="2026-09-01", string end="2026-09-02") { return LocalUsage.Read(root,start,end); }
    private static long Total(Dictionary<string, object> result)
    {
        long total=0;
        foreach(var row in (List<Dictionary<string, object>>)result["models"]) total+=(long)row["totalTokens"];
        return total;
    }
    private static void BadRange(string root, string start, string end)
    {
        try { Read(root,start,end); throw new Exception("Invalid date range accepted"); }
        catch(ArgumentException) { }
    }
    private static void BillingChecks(string root)
    {
        var sessions=Dir(root,"sessions");
        var file=Path.Combine(sessions,"a.jsonl");
        var key=AccountFingerprint("billing-a");
        var reset=DateTimeOffset.Parse(Stamp(2,59)).ToUnixTimeSeconds();
        Func<string,string> meta=id=>Json.Serialize(new {type="session_meta",payload=new {
            creator_account_id=id,account_scoped=true,id=id,model_provider="openai"}})+"\n"+Model("gpt-6.1-sol");
        Func<int,int,int,object,string> point=(minute,week,shortUsed,balance)=>Json.Serialize(new {
            type="event_msg",timestamp=Stamp(2,minute),payload=new {type="token_count",
            info=new {total_token_usage=C(10*minute,2*minute,minute),last_token_usage=C(10,2,1)},
            rate_limits=new {limit_id="codex",plan_type="pro",credits=new {balance=balance,has_credits=true,unlimited=false},
            primary=new {used_percent=shortUsed,window_minutes=300,resets_at=reset},
            secondary=new {used_percent=week,window_minutes=10080,resets_at=reset}}}})+"\n";
        File.WriteAllText(file,meta("billing-a")+point(1,90,98,"1234.50")+point(2,91,99,1234.5)+
            point(3,92,100,1234.5)+point(4,92,100,"1229.50")+point(5,92,100,1234.5)+point(6,92,100,1227.5));
        File.WriteAllText(Path.Combine(sessions,"b.jsonl"),meta("billing-b")+point(7,99,0,555));
        Func<int,int,Dictionary<string,object>> query=(start,end)=>(Dictionary<string,object>)LocalUsage.Read(root,
            "2026-09-02","2026-09-02",DateTimeOffset.Parse(Stamp(2,58)),Stamp(2,start),Stamp(2,end),
            accountKey:key,billing:new LocalUsage.Billing())["interval"];
        var interval=query(0,7);
        var sliced=new LocalUsage.Billing();
        LocalUsage.Read(root,"2026-09-02","2026-09-02",DateTimeOffset.Parse(Stamp(2,58)),Stamp(2,0),Stamp(2,7),
            accountKey:key,billing:sliced);
        var cut=DateTimeOffset.Parse(Stamp(2,2)).UtcTicks;
        var priorQuote=new Dictionary<string,object>{{"day",1}};
        var nextQuote=new Dictionary<string,object>{{"day",2}};
        sliced.PlanWindows.Add(Tuple.Create(cut-TimeSpan.TicksPerMinute,cut,priorQuote));
        sliced.PlanWindows.Add(Tuple.Create(cut,cut+TimeSpan.TicksPerHour,nextQuote));
        sliced.ApplyPlanWindows();
        sliced.ApplyPlanWindows();
        var slices=(Dictionary<string,object>[])sliced.Summary["planSlices"];
        Check(slices.Length==2 && slices[0]["reference"]==priorQuote && slices[1]["reference"]==nextQuote &&
            Total(slices[0])==11 && Total(slices[1])==11,"Exact events on opposite sides of a rate cut use their own reference once");
        Check(sliced.PlanWindow(cut-TimeSpan.TicksPerMinute,300*TimeSpan.TicksPerSecond)==-1 &&
            sliced.PlanWindow(cut,300*TimeSpan.TicksPerSecond)==1,"A straddling bucket is isolated without rejecting later usage");
        var bill=(Dictionary<string,object>)interval["billing"];
        Func<string,long> sum=phase=>Total(new Dictionary<string,object>{{"models",bill[phase]}});
        Check((double)bill["balanceDrop"]==7 && (string)bill["state"]=="capped" && sum("included")==22 &&
            sum("credits")==0 && sum("unknown")==44 && Total((Dictionary<string,object>)interval["local"])==66,
            "Isolated falls separated by a rebound cannot justify an entire 5h cap, and other accounts are excluded");
        Check(!Json.Serialize(interval).Contains("1234.5") && !Json.Serialize(LocalUsage.ReadSyncBuckets(root,DateTimeOffset.Parse(Stamp(2,58)),key)).Contains("1227.5"),
            "No raw credit balances leave the scanner");
        bill=(Dictionary<string,object>)query(0,5)["billing"];
        Check((string)bill["state"]=="capped" && sum("credits")==0 && (double)bill["balanceDrop"]==0,
            "A transient debit with a full rebound alone cannot confirm credit usage");
        var single=(Dictionary<string,object>)query(5,6)["billing"];
        Check((double)single["balanceDrop"]==7,"Selected endpoints include the first balance without charging its tokens");
        single=(Dictionary<string,object>)query(0,1)["billing"];
        Check(single["balanceDrop"]==null && (string)single["state"]=="included","One sample is insufficient and credit availability is not use");
        File.AppendAllText(file,point(7,100,0,1226)+point(8,100,0,1225)+point(9,1,0,1500)+point(10,2,0,1500));
        bill=(Dictionary<string,object>)query(0,10)["billing"];
        Check((double)bill["balanceDrop"]==-265.5 && (string)bill["state"]=="included" && sum("included")==33 &&
            sum("credits")==33 && sum("unknown")==44,"Only consecutive capped falls count, paid reset returns to included, top-up is a net gain");
        bill=(Dictionary<string,object>)query(7,8)["billing"];
        Check(sum("credits")==11 && (double)bill["balanceDrop"]==1 && (string)bill["state"]=="credits",
            "A narrow query sees the previously confirmed interval while its balance reflects selected endpoints only");
        bill=(Dictionary<string,object>)query(5,6)["billing"];
        Check(sum("credits")==11 && (double)bill["balanceDrop"]==7 && (string)bill["state"]=="credits",
            "The first decline retains its full-range classification after the next decline confirms it");
        File.AppendAllText(file,point(11,100,0,null)+point(12,100,0,"not-a-number"));
        bill=(Dictionary<string,object>)query(10,12)["billing"];
        Check((string)bill["state"]=="capped" && bill["balanceDrop"]==null && sum("unknown")==22,"Cap without a balance change stays unassigned");
        File.AppendAllText(file,point(13,100,0,1400)+point(31,100,0,1360)+point(32,100,0,1350)+
            point(33,100,0,1340)+point(34,100,0,1340)+point(35,100,0,1340));
        bill=(Dictionary<string,object>)query(12,35)["billing"];
        Check(sum("credits")==22 && (double)bill["balanceDrop"]==60,
            "Long gap before first debit and flat tail after the last debit remain unassigned");
        Func<int,DateTimeOffset> time=m=>DateTimeOffset.Parse(Stamp(2,m));
        var ranges=LocalUsage.PaidRanges(key,time(35));
        Check(ranges.Length==2 && ranges[0].SequenceEqual(new[]{time(6).ToUnixTimeSeconds(),time(8).ToUnixTimeSeconds()}) &&
            ranges[1].SequenceEqual(new[]{time(32).ToUnixTimeSeconds(),time(33).ToUnixTimeSeconds()}) &&
            LocalUsage.PaidRanges(AccountFingerprint("billing-b"),time(35)).Length==0 &&
            LocalUsage.PaidRanges(key,time(35).AddDays(15)).Length==0,
            "Only supported timestamp pairs from the selected account and retention period are shared");
        var upload=new LocalUsage.Billing();
        upload.ObserveBoundary(time(9).UtcTicks);
        upload.Observe(time(32),100,reset,0);
        upload.ObserveLimit(time(32),false);
        Check(LocalUsage.PaidRanges(key,time(35),upload).Length==0,
            "Sender excludes pre-rollback logs and declines contradicted by official limit status");
        File.AppendAllText(file,point(36,100,0,1360)+point(37,100,0,1359)+point(42,100,0,1359)+
            point(46,100,0,1359)+point(48,100,0,1358));
        bill=(Dictionary<string,object>)query(31,48)["billing"];
        Check(sum("credits")==0 && (double)bill["balanceDrop"]==2,
            "A full rebound undoes a transient hold and isolated declines across a flat interval cannot join");
        bill=(Dictionary<string,object>)query(31,33)["billing"];
        Check(sum("credits")==0 && (double)bill["balanceDrop"]==20 && (string)bill["state"]=="capped",
            "A later full rebound cancels the same hold in a view ending before the rebound");
        var shared=new LocalUsage.Billing();
        shared.ObservePaid(time(5).ToUnixTimeSeconds(),time(15).ToUnixTimeSeconds());
        for(int m=0;m<=20;m+=5) shared.ObservePeer(time(m),70,reset);
        shared.Resolve(time(0),time(20));
        Check(shared.Phase(time(5).UtcTicks,time(15).UtcTicks)==1 &&
            shared.Phase(time(1).UtcTicks,time(4).UtcTicks)==2 && shared.Phase(time(16).UtcTicks,time(19).UtcTicks)==2,
            "Weekly headroom alone neither proves 5h availability nor invalidates confirmed remote credit ranges");
        var mixed=new LocalUsage.Billing();
        mixed.ObservePaid(time(5).ToUnixTimeSeconds(),time(15).ToUnixTimeSeconds());
        mixed.ObservePeer(time(10),70,reset);
        mixed.Observe(time(10),70,reset,-reset);
        mixed.Resolve(time(0),time(20));
        Check(mixed.Phase(time(10).UtcTicks,time(10).UtcTicks)==0 && mixed.ConfirmedRanges().Length==0,
            "Direct 5h availability still prevents a conflicting paid range at the same timestamp");
        var context=new LocalUsage.Billing {ContextStart=time(1),ContextEnd=time(35)};
        int samples=0;
        context.OnReadings=readings=>samples=readings.Count;
        var shortView=(Dictionary<string,object>)LocalUsage.Read(root,"2026-09-02","2026-09-02",time(48),
            Stamp(2,9),Stamp(2,10),accountKey:key,billing:context)["interval"];
        Check(samples==18 && context.Phase(time(6).UtcTicks,time(8).UtcTicks)==1 &&
            context.Phase(time(32).UtcTicks,time(33).UtcTicks)==1 && (double)context.Summary["balanceDrop"]==0 &&
            (long)context.Summary["stateAt"]==time(10).ToUnixTimeSeconds() && (string)context.Summary["state"]=="included" &&
            (double)((Dictionary<string,object>)shortView["logQuota"])["latestUsedPercent"]==2,
            "Calibration sees the entire supplied context but selected log and balance summaries cannot leak future observations");
        var peer=new LocalUsage.Billing();
        peer.ObservePaid(time(1).ToUnixTimeSeconds(),time(8).ToUnixTimeSeconds());
        peer.ObservePaid(time(7).ToUnixTimeSeconds(),time(10).ToUnixTimeSeconds());
        peer.ObservePaid(time(13).ToUnixTimeSeconds(),time(19).ToUnixTimeSeconds());
        peer.ObservePaid(time(20).ToUnixTimeSeconds(),time(25).ToUnixTimeSeconds());
        peer.Observe(time(5),100,reset,0);
        peer.Observe(time(15),100,reset,0);
        peer.ObserveLimit(time(15),false);
        peer.Observe(time(22),0,reset+3600,0);
        peer.Resolve(time(2),time(24));
        Check(peer.Phase(time(2).UtcTicks,time(10).UtcTicks)==1 && peer.Phase(time(1).UtcTicks,time(2).UtcTicks)==2 &&
            peer.Phase(time(12).UtcTicks,time(14).UtcTicks)==2 && peer.Phase(time(17).UtcTicks,time(18).UtcTicks)==2 &&
            peer.Phase(time(20).UtcTicks,time(21).UtcTicks)==2 && peer.Summary["balanceDrop"]==null,
            "Peer observations cover only supported ranges, cannot cross availability or resets, and never create a balance");
        var expiry=new LocalUsage.Billing();
        expiry.Observe(time(1),100,time(5).ToUnixTimeSeconds(),0);
        expiry.ObservePaid(time(2).ToUnixTimeSeconds(),time(8).ToUnixTimeSeconds());
        expiry.Resolve(time(1),time(10));
        Check(expiry.Phase(time(3).UtcTicks,time(7).UtcTicks)==2 && (string)expiry.Summary["state"]=="unknown",
            "Peer ranges never bridge an expired cap even when no post-reset sample is available");
        var weeklyExpiry=new LocalUsage.Billing();
        weeklyExpiry.ObservePeer(time(1),70,time(5).ToUnixTimeSeconds());
        weeklyExpiry.ObservePaid(time(2).ToUnixTimeSeconds(),time(8).ToUnixTimeSeconds());
        weeklyExpiry.Resolve(time(1),time(10));
        Check(weeklyExpiry.Phase(time(3).UtcTicks,time(7).UtcTicks)==2,
            "The weekly deadline remains a reset boundary even when the peer supplied no 5h evidence");
        var clock=new LocalUsage.Billing {ClockChanged=true};
        clock.Observe(DateTimeOffset.Parse(Stamp(2,1)),98,reset,0);
        clock.ObservePaid(time(1).ToUnixTimeSeconds(),time(5).ToUnixTimeSeconds());
        clock.Resolve(DateTimeOffset.Parse(Stamp(2,0)),DateTimeOffset.Parse(Stamp(2,5)));
        Check((string)clock.Summary["state"]=="unknown" && clock.Phase(time(2).UtcTicks,time(3).UtcTicks)==2,
            "No billing inference across clock rollback");
        foreach (var lastDebit in new[]{50,55})
        {
            var flat=new LocalUsage.Billing();
            for(int minute=0;minute<=lastDebit;minute+=5)
                flat.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=time(minute).UtcTicks,
                    Used=100, Reset=reset, Balance=minute<=35 ? 100 : 100-(minute-35)/5 });
            flat.Resolve(time(0),time(58));
            Check(flat.Phase(time(5).UtcTicks,time(5).UtcTicks)==2 &&
                flat.Phase(time(40).UtcTicks-1,time(40).UtcTicks-1)==2 &&
                flat.Phase(time(40).UtcTicks,time(lastDebit).UtcTicks)==1 &&
                flat.ConfirmedRanges().Single().SequenceEqual(new[]{time(40).ToUnixTimeSeconds(),time(lastDebit).ToUnixTimeSeconds()}),
                "Only minute 40 through the latest debit can be billed locally or shared after a flat prefix: "+lastDebit);
        }
        var repeat = new LocalUsage.Billing();
        var series = new[]{100,95,97,92,94,90,93,89,89};
        for(int i=0;i<series.Length;i++) repeat.Points.Add(new LocalUsage.WeeklyLogSample {
            UtcTicks=time(i).UtcTicks, Used=100, Reset=reset+i%2, Balance=series[i] });
        repeat.Resolve(time(0),time(8));
        Check(repeat.Phase(time(0).UtcTicks,time(0).UtcTicks)==2 &&
            repeat.Phase(time(1).UtcTicks,time(7).UtcTicks)==1 && !repeat.PreviouslyPaid(time(4).UtcTicks) &&
            repeat.Phase(time(8).UtcTicks,time(8).UtcTicks)==2 && (double)repeat.Summary["balanceDrop"]==11,
            "Sustained new lows cover interleaved partial releases, but not the flat tail");
        var toppedUp = new LocalUsage.Billing();
        for(int i=0;i<=series.Length;i++) toppedUp.Points.Add(new LocalUsage.WeeklyLogSample {
            UtcTicks=time(i).UtcTicks, Used=100, Reset=reset, Balance=i==series.Length ? 200 : series[i] });
        toppedUp.Resolve(time(0),time(9));
        Check(toppedUp.Phase(time(0).UtcTicks,time(0).UtcTicks)==2 &&
            toppedUp.Phase(time(1).UtcTicks,time(7).UtcTicks)==1 &&
            toppedUp.Phase(time(9).UtcTicks,time(9).UtcTicks)==2 && (double)toppedUp.Summary["balanceDrop"]==-100,
            "A later balance increase past the opening value does not erase earlier sustained consumption");
        foreach(var ending in new[]{"release","top-up","reset"})
        {
            var test=new LocalUsage.Billing();
            var amounts=new[]{100,90,95,94,93,ending=="top-up"?110:100};
            for(int i=0;i<amounts.Length;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i).UtcTicks, Used=100, Reset=ending=="reset" && i==5?reset+3600:reset, Balance=amounts[i] });
            test.Resolve(time(0),time(5));
            Check(test.Phase(time(3).UtcTicks,time(4).UtcTicks)==(ending=="release"?2:1) &&
                test.ConfirmedRanges().Length==(ending=="release"?0:1),
                "Consecutive debits above the session low are withdrawn locally and from sync only for a full release: "+ending);
        }
        foreach(var amounts in new[]{
            new[]{100,95,97,94,93,-1,97}, new[]{100,95,97,94,93,94,97},
            new[]{100,95,97,94,93,92,94,97}, new[]{100,95,97,94,93,96,92,91,96,97},
            new[]{100,95,97,94,93,94,97,96,95,100}})
        {
            var test=new LocalUsage.Billing();
            for(int i=0;i<amounts.Length;i++) if(amounts[i]>=0)
                test.Points.Add(new LocalUsage.WeeklyLogSample {
                    UtcTicks=time(i+1).UtcTicks, Used=100, Reset=reset, Balance=amounts[i] });
            test.Resolve(time(0),time(amounts.Length));
            Check(test.Phase(time(4).UtcTicks,time(5).UtcTicks)==2 && test.ConfirmedRanges().Length==0,
                "A nested hold released in one or multiple steps cannot supply paid ranges or sustained lows");
        }
        foreach(var amounts in new[]{
            new[]{100,99,98,97,96,97,96,95,97,94,93},
            new[]{100,95,97,94,93,92,94,97,94,93,92}})
        {
            var test=new LocalUsage.Billing();
            for(int i=0;i<amounts.Length;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i).UtcTicks, Used=100, Reset=reset, Balance=amounts[i] });
            test.Resolve(time(0),time(10));
            var debitRanges=test.ConfirmedRanges();
            int debit=amounts[1]==99?9:8;
            Check(!test.OverlapsPaid(time(debit==9?5:2).UtcTicks,time(debit).UtcTicks-1) &&
                test.Phase(time(debit).UtcTicks,time(10).UtcTicks)==1 &&
                (debit!=9 || test.Phase(time(1).UtcTicks,time(4).UtcTicks)==1) &&
                debitRanges.Length==(debit==9?2:1) && debitRanges.Last()[0]==time(debit).ToUnixTimeSeconds(),
                "Later lows cannot reinstate a fully released hold locally or in sync: "+debit);
        }
        foreach(bool outerRelease in new[]{false,true})
        {
            var test=new LocalUsage.Billing();
            var amounts=new[]{100,99,98,99,97,96,99,97,96,98,95,94,98,95,94,outerRelease?100:94};
            for(int i=0;i<amounts.Length;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i).UtcTicks, Used=100, Reset=reset, Balance=amounts[i] });
            test.Resolve(time(0),time(15));
            Check(!test.OverlapsPaid(time(3).UtcTicks,time(7).UtcTicks-1) &&
                !test.OverlapsPaid(time(9).UtcTicks,time(13).UtcTicks-1) &&
                test.ConfirmedRanges().Length==(outerRelease?0:3),
                "Disjoint releases remain separate until a full outer release: "+outerRelease);
        }
        foreach(bool refund in new[]{false,true})
        foreach(bool expired in new[]{false,true})
        {
            var test=new LocalUsage.Billing();
            int missing=refund?3:1;
            var due=time(missing).AddDays(expired?0:1).ToUnixTimeSeconds();
            for(int i=0;i<=3;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i).UtcTicks, Used=i==missing?double.NaN:100,
                Reset=i==missing?0:i<missing?due:due+(expired?604800:0),
                ShortReset=reset, Balance=refund && i==3?100:100-i });
            test.Resolve(time(0),time(3));
            if(!expired)
                Check(refund ? test.ConfirmedRanges().Length==0 : test.Phase(time(1).UtcTicks,time(3).UtcTicks)==1,
                    "A missing weekly reading during a dual cap preserves debits and full releases: "+refund);
            else
                Check(refund ? test.Phase(time(1).UtcTicks,time(2).UtcTicks)==1 : !test.OverlapsPaid(time(1).UtcTicks,time(1).UtcTicks),
                    "A genuine weekly expiry during a dual cap separates debits and releases: "+refund);
        }
        foreach(bool refund in new[]{false,true})
        {
            var test=new LocalUsage.Billing();
            int change=refund?3:2;
            for(int i=0;i<=change+2;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i).UtcTicks, Used=70, Reset=reset+86400,
                ShortReset=i<change?time(change).ToUnixTimeSeconds():reset, Balance=i==change && refund?100:100-i });
            test.Resolve(time(0),time(change+2));
            Check(test.Phase(time(1).UtcTicks,time(2).UtcTicks)==(refund?1:2) &&
                test.Phase(time(change+1).UtcTicks,time(change+2).UtcTicks)==1 &&
                test.ConfirmedRanges().Length==(refund?2:1),
                "A real 5h reset still separates debits and releases with weekly headroom: "+refund);
        }
        foreach(bool reverse in new[]{false,true})
        foreach(int skew in new[]{1,3600})
        {
            var test=new LocalUsage.Billing();
            for(int i=0;i<=2;i++) {
                var p=new LocalUsage.WeeklyLogSample { UtcTicks=time(i).UtcTicks, Used=70, Reset=reset+86400,
                    ShortReset=reset, Balance=100-i };
                var other=p;
                other.ShortReset+=skew;
                if(i==1 && reverse) test.Points.Add(other);
                test.Points.Add(p);
                if(i==1 && !reverse) test.Points.Add(other);
            }
            test.Resolve(time(0),time(2));
            Check(test.Conflicts.Contains(time(1).UtcTicks)==(skew>1) &&
                test.ConfirmedRanges().Length==(skew>1?0:1),
                "Same-time 5h deadlines are independent of log order with one-second tolerance: "+reverse+"/"+skew);
        }
        foreach(var boundary in new[]{"normal","early","5h-only"})
        foreach(bool refund in new[]{false,true})
        {
            var test=new LocalUsage.Billing();
            int change=refund?3:2;
            var due=time(change).AddDays(boundary=="early"?1:0);
            for(int i=0;i<=change+2;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i).UtcTicks, Used=i<change?80:boundary=="5h-only"?double.NaN:0,
                Reset=i>=change && boundary=="5h-only"?0:due.AddDays(i<change?0:7).ToUnixTimeSeconds(),
                ShortReset=time(0).AddHours(2).ToUnixTimeSeconds(), Balance=i<change?100-i:(refund?100:98)-(i-change) });
            test.Resolve(time(0),time(change+2));
            Check(test.Phase(time(1).UtcTicks,time(2).UtcTicks)==(refund?1:2) &&
                !test.OverlapsPaid(time(change).UtcTicks,time(change+1).UtcTicks-1) &&
                test.Phase(time(change+1).UtcTicks,time(change+2).UtcTicks)==1 &&
                test.ConfirmedRanges().Length==(refund?2:1),
                "A continuing 5h cap cannot carry spending or a reversal across a weekly reset: "+boundary+"/"+refund);
        }
        foreach(var ending in new[]{"partial","top-up","gap","reset"})
        {
            var test=new LocalUsage.Billing();
            var amounts=new[]{100,95,97,94,93,94,ending=="partial"?96:ending=="top-up"?98:97};
            for(int i=0;i<amounts.Length;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i+(ending=="gap" && i==6?12:0)).UtcTicks, Used=100,
                Reset=ending=="reset" && i==6?reset+3600:reset, Balance=amounts[i] });
            test.Resolve(time(0),time(20));
            Check(test.Phase(time(3).UtcTicks,time(4).UtcTicks)==1 && test.ConfirmedRanges().Length==1,
                "Only an exact return within the same continuous cap withdraws a nested debit: "+ending);
        }
        foreach(int peerStart in new[]{0,59,60,120})
        foreach(int peerEnd in new[]{120,150})
        {
            if(peerStart>=peerEnd) continue;
            var test=new LocalUsage.Billing();
            var amounts=new[]{100,99,98,99,100};
            for(int i=0;i<amounts.Length;i++) test.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=time(i+1).UtcTicks, Used=100, Reset=reset, Balance=amounts[i] });
            var origin=time(0).ToUnixTimeSeconds();
            test.ObservePaid(origin+peerStart,origin+peerEnd);
            test.Resolve(time(0),time(5));
            var peerRanges=test.ConfirmedRanges();
            Check(test.Phase(time(0).AddSeconds(peerStart).UtcTicks,time(0).AddSeconds(peerEnd).UtcTicks)==1 &&
                test.Phase(time(0).AddSeconds(peerEnd).UtcTicks+1,time(3).UtcTicks)==2 &&
                test.PreviouslyPaid(time(0).AddSeconds(peerStart).UtcTicks) && test.PreviouslyPaid(time(3).UtcTicks) &&
                peerRanges.Length==1 && peerRanges[0][0]==origin+peerStart && peerRanges[0][1]==origin+peerEnd,
                "A peer touching, overlapping or inside a reversed debit retains exactly its own interval: "+peerStart+"-"+peerEnd);
        }
        foreach(var reason in new[]{"hold","gap","limit","reset","empty","conflict","eligibility"})
        {
            var test = new LocalUsage.Billing();
            var amounts = new[]{100,99,98,97,96,97,100};
            for(int i=0;i<amounts.Length;i++)
            {
                var tick=time(i+(reason=="gap" && i>=2 ? 12 : 0));
                test.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=tick.UtcTicks,
                    Used=reason=="limit" && i==2 ? 99 : 100, Reset=reason=="reset" && i>=2 ? reset+3600 : reset,
                    Balance=reason=="empty" && i==2 ? 0 : amounts[i], NoCredits=reason=="eligibility" && i==2 });
                if(reason=="conflict" && i==2) test.ObserveLimit(tick,false);
                if(reason!="hold" && i==4) break;
            }
            test.Resolve(time(0),time(20));
            Check(test.Phase(time(0).UtcTicks,time(0).UtcTicks)==2 &&
                (reason!="hold" || test.Phase(time(3).UtcTicks,time(3).UtcTicks)==2),
                "No sustained estimate across " + reason);
        }
        // Display cap state is separate from Credit chargeability, while preserving mixed, timeout and actual debit checks.
        var noCreditsWeek=new LocalUsage.Billing();
        noCreditsWeek.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=time(1).UtcTicks, Used=100, Reset=reset, Balance=Double.NaN, NoCredits=true });
        noCreditsWeek.Resolve(time(0),time(5));
        Check((string)noCreditsWeek.Summary["state"]=="capped" && noCreditsWeek.Phase(time(1).UtcTicks,time(1).UtcTicks)==2,
            "Weekly cap without credits displays capped while keeping billing phase unresolved");
        var noCredits5h=new LocalUsage.Billing();
        noCredits5h.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=time(1).UtcTicks, Used=40, Reset=reset, ShortReset=time(30).ToUnixTimeSeconds(), Balance=Double.NaN, NoCredits=true });
        noCredits5h.Resolve(time(0),time(5));
        Check((string)noCredits5h.Summary["state"]=="capped" && noCredits5h.Phase(time(1).UtcTicks,time(1).UtcTicks)==2,
            "5h cap without credits displays capped while keeping billing phase unresolved");
        var zeroBalanceCap=new LocalUsage.Billing();
        zeroBalanceCap.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=time(1).UtcTicks, Used=100, Reset=reset, Balance=0 });
        zeroBalanceCap.Resolve(time(0),time(5));
        Check((string)zeroBalanceCap.Summary["state"]=="capped" && zeroBalanceCap.Phase(time(1).UtcTicks,time(1).UtcTicks)==2,
            "Capped sample with zero credit balance displays capped while staying non-chargeable");
        var mixedCap=new LocalUsage.Billing();
        mixedCap.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=time(1).UtcTicks, Used=100, Reset=reset, Balance=Double.NaN, NoCredits=true });
        mixedCap.ObserveLimit(time(1),false);
        mixedCap.Resolve(time(0),time(5));
        Check((string)mixedCap.Summary["state"]=="unknown",
            "Contradictory capped sample stays unknown");
        var staleNoCredits=new LocalUsage.Billing();
        staleNoCredits.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=time(1).UtcTicks, Used=100, Reset=reset, Balance=Double.NaN, NoCredits=true });
        staleNoCredits.Resolve(time(0),time(15));
        Check((string)staleNoCredits.Summary["state"]=="unknown",
            "Capped sample past MaxGap stays unknown");
        var expiredNoCredits=new LocalUsage.Billing();
        expiredNoCredits.Points.Add(new LocalUsage.WeeklyLogSample { UtcTicks=time(1).UtcTicks, Used=100, Reset=time(4).ToUnixTimeSeconds(), Balance=Double.NaN, NoCredits=true });
        expiredNoCredits.Resolve(time(0),time(5));
        Check((string)expiredNoCredits.Summary["state"]=="unknown",
            "Expired cap deadline stays unknown");
        // A weekly reset may keep its old deadline while the 5h cap remains in place.
        foreach(int next in new[]{0,8,81})
        {
            var folder=Dir(root,"weekly-progress-"+next);
            File.WriteAllText(Path.Combine(Dir(folder,"sessions"),"usage.jsonl"),meta("billing-a")+
                point(1,80,100,6)+point(2,80,100,5)+point(3,next,100,4)+point(4,next,100,3));
            interval=(Dictionary<string,object>)LocalUsage.Read(folder,"2026-09-02","2026-09-02",time(10),
                Stamp(2,0),Stamp(2,10),accountKey:key,billing:new LocalUsage.Billing())["interval"];
            bill=(Dictionary<string,object>)interval["billing"];
            var synced=LocalUsage.ReadSyncBuckets(folder,time(10),key,new LocalUsage.Billing());
            Check(sum("credits")== (next==81?33:0) && synced.ContainsKey("paidRanges")== (next==81),
                "Same-deadline weekly reset under a 5h cap, week 80 to "+next);
        }
        // Logs and peer readings can trail the official progress or disagree at the same instant.
        foreach(int next in new[]{0,8,9})
        {
            var folder=Dir(root,"official-progress-"+next);
            var events=new StringBuilder(meta("billing-a"));
            var localMeter=new LocalUsage.Billing();
            var sender=new LocalUsage.Billing();
            var receiver=new LocalUsage.Billing();
            receiver.ObservePaid(time(2).ToUnixTimeSeconds(),time(4).ToUnixTimeSeconds());
            for(int i=1;i<=4;i++)
            {
                var at=time(i).AddSeconds(next==0?0:-2);
                var official=i<=2?(next==0?80:28):next;
                var logged=next==0?80:i<=2?27:next;
                events.Append(point(i,logged,100,7-i));
                foreach(var meter in new[]{localMeter,sender,receiver}) meter.Observe(at,official,reset,reset);
                receiver.ObservePeer(time(i),logged,reset);
            }
            File.WriteAllText(Path.Combine(Dir(folder,"sessions"),"usage.jsonl"),events.ToString());
            interval=(Dictionary<string,object>)LocalUsage.Read(folder,"2026-09-02","2026-09-02",time(10),
                Stamp(2,0),Stamp(2,10),accountKey:key,billing:localMeter)["interval"];
            bill=(Dictionary<string,object>)interval["billing"];
            var synced=LocalUsage.ReadSyncBuckets(folder,time(10),key,sender);
            receiver.Resolve(time(0),time(10));
            Check(sum("credits")== (next==9?33:0) && sum("unknown")== (next==9?11:44) &&
                synced.ContainsKey("paidRanges")== (next==9) && receiver.ConfirmedRanges().Length==(next==9?1:0),
                "Official weekly reset survives other sources in local, sent and received billing, next="+next);
        }
        var delayed=new LocalUsage.Billing();
        delayed.Observe(time(1),80,reset,reset);
        delayed.Observe(time(2),80,reset,reset);
        delayed.Observe(time(3),8,reset,reset);
        delayed.ObservePaid(time(1).ToUnixTimeSeconds(),time(2).ToUnixTimeSeconds());
        for(int i=2;i<=4;i++) delayed.Points.Add(new LocalUsage.WeeklyLogSample {
            UtcTicks=time(i).UtcTicks, Used=8, Reset=reset, ShortReset=reset, Balance=8-i });
        delayed.Resolve(time(0),time(4));
        Check(delayed.Phase(time(1).UtcTicks,time(2).UtcTicks)==2 && delayed.Phase(time(3).UtcTicks,time(4).UtcTicks)==1,
            "An official reading confirming an already observed weekly reset does not split post-reset debits twice");
        foreach(var replay in new[]{false,true})
        foreach(var peerSpan in new[]{false,true})
        {
            var meter=new LocalUsage.Billing();
            meter.Observe(time(0),80,reset,reset);
            meter.Observe(time(1),0,reset,reset);
            Func<int,DateTimeOffset> tick=i=>time(1).AddSeconds(2+45*i);
            var progress=new[]{0,1,2,0,0};
            for(int i=0;i<progress.Length;i++) meter.Points.Add(new LocalUsage.WeeklyLogSample {
                UtcTicks=tick(i).UtcTicks, Used=progress[i], Reset=reset, ShortReset=reset, Balance=10-i });
            if(replay) meter.ObservePeer(tick(1).AddSeconds(5),80,reset);
            if(peerSpan) meter.ObservePaid(tick(1).ToUnixTimeSeconds(),tick(4).ToUnixTimeSeconds());
            meter.Resolve(time(0),time(5));
            var quick=meter.ConfirmedRanges();
            Check(quick.Length==1 && quick[0][0]==tick(1).ToUnixTimeSeconds() && quick[0][1]==tick(2).ToUnixTimeSeconds() &&
                meter.Phase(tick(3).UtcTicks,tick(4).UtcTicks)==2,
                "A genuine 0-1-2-0 inside five minutes breaks both debit and peer spans even with a late high: "+replay+"/"+peerSpan);
        }
        foreach(var source in new[]{"peer","log","official","log-only","new-deadline"})
        {
            // Shanghai midnight falls between the pre-reset readings and the first new reading.
            var origin=new DateTimeOffset(2026,9,1,23,55,0,TimeSpan.FromHours(8));
            var due=origin.AddDays(2).ToUnixTimeSeconds();
            var cap=origin.AddHours(2).ToUnixTimeSeconds();
            var meter=new LocalUsage.Billing {ContextStart=origin};
            bool twice=source!="peer" && source!="log";
            int last=twice?4:6;
            for(int i=0;i<=last;i++)
            {
                var tick=origin.AddMinutes(i*3);
                int used=i<2 || (twice && i==3)?80:8;
                if(source=="new-deadline" && i==3) due+=86400;
                if(source!="log-only" && (source!="new-deadline" || i<3)) meter.Observe(tick,used,due,cap);
                if(i>=2 && i<=4 && source=="peer") meter.ObservePeer(tick.AddSeconds(2),80,due);
                meter.Points.Add(new LocalUsage.WeeklyLogSample {
                    UtcTicks=tick.AddSeconds(source=="log"?2:0).UtcTicks,
                    Used=source=="log" && i<=4?80:used, Reset=due, ShortReset=cap, Balance=10-i });
            }
            meter.Resolve(origin.AddMinutes(5),origin.AddMinutes(last*3+1));
            var paid=meter.ConfirmedRanges();
            Check((double)meter.Summary["balanceDrop"]==last-2 &&
                (string)meter.Summary["state"]==(twice?"capped":"credits") &&
                (twice ? paid.Length==0 : paid.Length==1 &&
                    paid[0][0]==origin.AddMinutes(9).AddSeconds(source=="log"?2:0).ToUnixTimeSeconds() &&
                    paid[0][1]==origin.AddMinutes(last*3).AddSeconds(source=="log"?2:0).ToUnixTimeSeconds()),
                "A stale high cannot repeat an official reset, but a second rise and reset still splits debits: "+source);
        }
        var trialRoot=Dir(root,"response-meter");
        var raw=Path.Combine(Dir(trialRoot,"sessions"),"meter.jsonl");
        Func<string,int,string,string> measured=(id,m,tier)=>Json.Serialize(new {
            type="token_usage_record",timestamp=Stamp(2,m),payload=new {root_turn_id="task",thread_id="billing-a",
            response_id=id,model="gpt-6.3-astra",service_tier=tier,usage=C(10,2,1)}})+"\n";
        var text=new StringBuilder(meta("billing-a"));
        for(int i=1;i<=8;i++) text.Append(measured("r"+i,i,i==1 ? "priority" : "default")+point(i,100,0,series[i-1]));
        text.Append(measured("r1",9,"priority")+point(9,100,0,89));
        text.Append(measured("r10",10,"unrecognized")+point(10,100,0,89));
        text.Append(measured("r11",11,null)+point(11,100,0,89));
        File.WriteAllText(raw,text.ToString());
        interval=(Dictionary<string,object>)LocalUsage.Read(trialRoot,"2026-09-02","2026-09-02",time(12),
            Stamp(2,0),Stamp(2,12),accountKey:key,billing:new LocalUsage.Billing())["interval"];
        bill=(Dictionary<string,object>)interval["billing"];
        var local=(Dictionary<string,object>)interval["local"];
        var row=((List<Dictionary<string,object>>)local["models"]).Single();
        var tiers=(Dictionary<string,object>)row["tiers"];
        Check(Total(local)==110 && (string)row["model"]=="gpt-6.3-astra" &&
            (long)((Dictionary<string,object>)tiers["fast"])["totalTokens"]==11 &&
            (long)((Dictionary<string,object>)tiers["unknown"])["totalTokens"]==22,
            "Response identity beats a retimed replay, actual model and tier win, missing and unknown tiers remain unpriced");
        Check(sum("credits")==7*11 && sum("previousCredits")==0 && sum("unknown")==3*11,
            "Only r2 through r8 are inside the debit window; r1, r10 and r11 stay unassigned");
        Action<string,int[],int,int> checkDebits=(name,balances,firstPaid,lastPaid)=>{
            var folder=Dir(root,"debits-"+name);
            var events=new StringBuilder(meta("billing-a"));
            for(int i=0;i<balances.Length;i++)
            {
                var line=point(i+1,100,0,balances[i]);
                if(name.StartsWith("zero-gap") && i==balances.Length-1) line=line.Replace(Stamp(2,i+1),Stamp(2,i+11));
                if(name.StartsWith("reset") && i==balances.Length-1) line=line.Replace(reset.ToString(),(reset+3600).ToString());
                if(name=="exhausted" && balances[i]==0) line=line.Replace("\"has_credits\":true","\"has_credits\":false");
                events.Append(line);
            }
            File.WriteAllText(Path.Combine(Dir(folder,"sessions"),"events.jsonl"),events.ToString());
            interval=(Dictionary<string,object>)LocalUsage.Read(folder,"2026-09-02","2026-09-02",time(58),
                Stamp(2,0),Stamp(2,58),accountKey:key,billing:new LocalUsage.Billing())["interval"];
            bill=(Dictionary<string,object>)interval["billing"];
            var synced=LocalUsage.ReadSyncBuckets(folder,time(58),key,new LocalUsage.Billing());
            var expected=firstPaid==0 ? 0 : 11*(lastPaid-firstPaid+1);
            Check(sum("credits")==expected && sum("unknown")==11*balances.Length-expected &&
                (firstPaid==0 ? !synced.ContainsKey("paidRanges") : synced.ContainsKey("paidRanges") &&
                    ((long[][])synced["paidRanges"]).Single().SequenceEqual(new[]{
                        time(firstPaid).ToUnixTimeSeconds(),time(lastPaid).ToUnixTimeSeconds()})),
                name+" local and shared debits, expected "+expected+" tokens, got "+sum("credits"));
        };
        checkDebits("zero",new[]{3,2,1,0,3},0,0);
        checkDebits("direct-zero",new[]{6,0,4,3,2,6},0,0);
        checkDebits("step-zero",new[]{6,5,0,4,3,2,6},0,0);
        checkDebits("nested-direct-zero",new[]{10,7,8,0,5,4,3,8},0,0);
        checkDebits("nested-direct-keep-outer",new[]{10,8,7,9,0,5,4,3,9},2,3);
        checkDebits("direct-zero-new-debits",new[]{6,0,4,3,2,6,5,4},7,8);
        checkDebits("direct-zero-top-up",new[]{6,0,4,3,2,7},4,5);
        checkDebits("zero-gap-direct",new[]{6,0,4,3,2,6},4,5);
        checkDebits("reset-direct",new[]{6,0,4,3,2,6},4,5);
        checkDebits("exhausted",new[]{5,4,3,2,1,0,0,2,5},0,0);
        checkDebits("nested-zero",new[]{100,96,90,95,94,93,0,95},2,3);
        checkDebits("after-zero",new[]{5,4,3,0,5,4,3},6,7);
        checkDebits("zero-gap",new[]{3,2,1,0,3},2,3);
        checkDebits("top-up",new[]{3,2,1,0,4},2,3);
        checkDebits("reset",new[]{3,2,1,0,3},2,3);
        var plateau=new[]{100}.Concat(Enumerable.Repeat(99,39)).Concat(new[]{98,97,96}).ToArray();
        checkDebits("plateau",plateau,41,43);
        checkDebits("plateau-release",plateau.Concat(new[]{100}).ToArray(),0,0);
        foreach(int gap in new[]{10,11,12})
        {
            var separated=new[]{100,99,98}.Concat(Enumerable.Repeat(98,gap-1)).Concat(new[]{97,96});
            checkDebits("flat-step-"+gap,separated.Concat(new[]{97,98}).ToArray(),2,gap==10?14:3);
            checkDebits("flat-zero-"+gap,separated.Concat(new[]{0,98}).ToArray(),2,gap==10?14:3);
        }
        checkDebits("late-single",series.Concat(Enumerable.Repeat(89,10)).Concat(new[]{87}).ToArray(),2,8);
        foreach(int gap in new[]{10,11})
            checkDebits("low-gap-"+gap,new[]{100,95}.Concat(Enumerable.Repeat(97,gap-1))
                .Concat(new[]{92,94,90,93,89}).ToArray(),gap==10?2:0,gap==10?16:0);
    }
    private static void LegacyOwnership(string root)
    {
        var sessions = Dir(root, "sessions");
        var a = AccountFingerprint("synthetic-account-a");
        var b = AccountFingerprint("synthetic-account-b");
        var now = DateTimeOffset.UtcNow;
        Func<string,Dictionary<string,object>> read = key => LocalUsage.Read(root,"2026-09-01","2026-09-02",now,accountKey:key);
        var parent = Path.Combine(sessions,"legacy.jsonl");
        var child = Path.Combine(sessions,"guardian.jsonl");
        var conflict = Path.Combine(sessions,"conflict.jsonl");
        Func<string,string,string> witness = (account,turn) => Json.Serialize(new {type="session_meta",payload=new {
            model_provider="openai", id="child-"+account, parent_thread_id="legacy", creator_account_id=account,
            source=new {subagent="guardian"}}})+"\n"+TurnEvent("task_started",turn,"child-action");
        var start = Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",id="legacy"}})+"\n"+
            Model("gpt-6.3-astra")+TurnEvent("task_started","old","old")+E(2,0,C(10,5,0),C(10,5,0),"pro")+
            TurnEvent("task_complete","old","old")+TurnEvent("task_started","active","active");
        var compression = Json.Serialize(new {type="token_usage_record",timestamp=Stamp(2,1),payload=new {
            thread_id="legacy",root_turn_id="active",response_id="compression",usage=C(397489,5,10),model="gpt-6.3-astra"}})+"\n"+
            "{\"type\":\"compacted\",\"payload\":{}}\n"+
            Json.Serialize(new {type="event_msg",timestamp=Stamp(2,1),payload=new {type="token_count",
                info=new {total_token_usage=C(10,5,0),last_token_usage=C(0,0,0)},rate_limits=(object)null}})+"\n";
        File.WriteAllText(parent,start+compression);
        var missing=read(a);
        Check(Total(missing)==0 && IssueCount(missing,"SOURCE_UNCONFIRMED")==1 && IssueCount(missing,"ACCOUNT_UNCONFIRMED")==1,
            "Earlier turn does not confirm a null-limit compaction");
        var usage=E(2,2,C(6842253,5,0),C(6842243,0,0),"pro");
        File.AppendAllText(parent,usage);
        Check(Total(read(a))==0 && IssueCount(read(a),"ACCOUNT_UNCONFIRMED")==3,"No account inferred from plan or current login");
        File.WriteAllText(child,witness("synthetic-account-a","active"));
        var recovered=read(a);
        Check(Total(recovered)==7239742 && IssueCount(recovered,"ACCOUNT_UNCONFIRMED")==1 && Total(read(b))==0,
            "Same-root guardian recovers only this turn and its compaction, excluding prior account history");
        typeof(LocalUsage).GetMethod("SaveIndex",System.Reflection.BindingFlags.NonPublic|System.Reflection.BindingFlags.Static).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        Check(Total(read(a))==7239742,"Legacy attribution and deferred compaction survive index reload");
        File.WriteAllText(conflict,witness("synthetic-account-b","active"));
        Check(Total(read(a))==0 && Total(read(b))==0,"Conflicting child owners revoke attribution");
        File.Delete(conflict);
        File.Delete(child);
        Check(Total(read(a))==0,"Removing proof revokes account attribution");
        File.WriteAllText(child,witness("synthetic-account-a","unrelated"));
        Check(Total(read(a))==0,"A different root on the same thread does not grant ownership");
        Func<string,string> page = session => Json.Serialize(new {type="session_meta",payload=new {
            model_provider="openai",id="legacy",session_id=session,creator_account_id="synthetic-account-a"}})+"\n"+
            TurnEvent("task_started","active","active");
        File.WriteAllText(child,page("different"));
        Check(Total(read(a))==0,"Unrelated session cannot donate a matching turn");
        File.WriteAllText(child,page("legacy"));
        Check(Total(read(a))==7239742,"Matching session, thread and turn on an explicitly owned page provide direct evidence");
        File.WriteAllText(child,witness("synthetic-account-a","active").Replace("\"source\":","\"subagent_history_start_ordinal\":3,\"source\":"));
        Check(Total(read(a))==0,"Replayed guardian history cannot authorize the parent");
        File.WriteAllText(child,witness("synthetic-account-a","active"));
        File.AppendAllText(parent,E(2,3,C(6842263,5,0),C(10,0,0),"api"));
        Check(Total(read(a))==0 && IssueCount(read(a),"SOURCE_UNCONFIRMED")==1,
            "Mixed API and subscription evidence blocks legacy inference");
        var probe=LocalUsage.ActivityProbe(root,a);
        File.AppendAllText(parent,E(2,4,C(6842273,5,0),C(10,0,0),"pro").Replace(Stamp(2,4),now.ToString("o")));
        Check(probe(parent) && LocalUsage.LastActivity(a,now)==DateTimeOffset.MinValue,
            "Legacy activity wakes scanning without marking an unverified account active");
    }

    private static void SwitchedAccount(string root)
    {
        var a=AccountFingerprint("switch-a");
        var b=AccountFingerprint("switch-b");
        var file=Path.Combine(Dir(root,"sessions"),"mixed.jsonl");
        var now=DateTimeOffset.UtcNow;
        var from=now.AddMinutes(-9);
        var ra=now.AddDays(3).ToUnixTimeSeconds();
        var rb=now.AddDays(5).ToUnixTimeSeconds();
        Func<int,int,long,string> point=(i,totalTokens,reset)=>Json.Serialize(new {type="event_msg",timestamp=from.AddMinutes(i).ToString("o"),
            payload=new { type="token_count", info=new {total_token_usage=C(totalTokens,0,0),last_token_usage=C(100,0,0)},
                rate_limits=new {limit_id="codex",plan_type=reset==ra?"pro":"plus",
                    secondary=new {used_percent=i,window_minutes=10080,resets_at=reset}}}})+"\n";
        File.WriteAllText(file,Json.Serialize(new {type="session_meta",payload=new {id="mixed-thread",creator_account_id="switch-a",
            account_scoped=true,model_provider="openai"}})+"\n"+Model("gpt-6.1-sol")+point(1,100,ra)+point(3,200,rb));
        LocalUsage.SyncEvidence old=null,corrected=null;
        LocalUsage.ReadSyncBuckets(root,now,a,capture:e=>old=e);
        Check(old.Checkpoint.Length==64,"Legacy checkpoint includes both events");
        var history=Dir(TestIndexDirectory,"account-usage-history");
        Action<string,int,long> anchor=(key,i,reset)=>{
            var dir=Dir(history,key.TrimEnd('=').Replace('+','-').Replace('/','_'));
            var at=from.AddMinutes(i);
            File.AppendAllText(Path.Combine(dir,at.ToString("yyyy-MM-dd")+".jsonl"),Json.Serialize(new {at=at.ToString("o"),used=i,reset=reset,segment="fixture"})+"\n");
            typeof(LocalUsage).GetField("nextCycleRead",System.Reflection.BindingFlags.NonPublic|System.Reflection.BindingFlags.Static).SetValue(null,DateTime.MinValue);
        };
        anchor(a,0,ra);anchor(b,2,rb);
        Func<string,long> total=key=>((List<long[]>)LocalUsage.ReadSyncBuckets(root,now,key)["buckets"]).Sum(row=>row[2]+row[6]);
        Check(total(b)==100 && total(a)==100 && total(b)==100,"Mixed account reads isolate one shared thread");
        LocalUsage.ReadSyncBuckets(root,now,a,capture:e=>corrected=e);
        Check(corrected.Checkpoint.Length==32 && corrected.Covers(old.Checkpoint,from) &&
            !corrected.Covers(old.Checkpoint+old.Checkpoint.Substring(0,32),from),"Exact transferred receipt may leave old account without forgiving missing work");
        Check(LocalUsage.LastActivity(b,now)==from.AddMinutes(3) && LocalUsage.LastActivity(a,now)==from.AddMinutes(1),"Last activity follows the call");
        var probe=LocalUsage.ActivityProbe(root,b);
        File.AppendAllText(file,point(4,300,rb));
        Check(probe(file),"An appended call wakes the new account");
        anchor(a,5,ra);
        File.AppendAllText(file,point(6,400,ra));
        LocalUsage.ReleaseIdle();
        Check(total(a)==200 && total(b)==200 && total(null)==400,"A/B/A switch and index reload conserve machine tokens");
        File.AppendAllText(file,point(7,600,rb));
        Check(total(a)==200 && total(b)==200 && total(null)==600,"A catch-up with conflicting account evidence is retained only in machine totals");
        anchor(AccountFingerprint("other"),8,rb);
        Check(total(a)==200 && total(b)==0 && total(null)==600,"A shared reset deadline cannot identify a unique account");
    }

    private static void AccountScope(string root)
    {
        var sessions = Dir(root, "sessions");
        var a = AccountFingerprint("synthetic-account-a");
        var b = AccountFingerprint("synthetic-account-b");
        var now = DateTimeOffset.UtcNow;
        Func<string, bool, string> meta = (id, scoped) => Json.Serialize(new { type="session_meta", payload=new {
            model_provider="openai", id=id.EndsWith("-a") ? "fixture-thread-a" : "fixture-thread-b", creator_account_id=id, account_scoped=scoped } }) + "\n";
        var first = E(1, 0, C(100, 80, 10), C(100, 80, 10), "pro");
        var second = E(1, 1, C(40, 0, 10), C(40, 0, 10), "pro");
        File.WriteAllText(Path.Combine(sessions, "a.jsonl"), meta("synthetic-account-a", true) + Model("gpt-6.1-sol") + first);
        File.WriteAllText(Path.Combine(sessions, "b.jsonl"), meta("synthetic-account-b", true) + Model("gpt-6.1-sol") + TurnEvent("task_started","account-b-turn","account-b-turn") + second + TurnEvent("task_complete","account-b-turn","account-b-turn"));
        File.WriteAllText(Path.Combine(sessions, "historical.jsonl"), meta("synthetic-account-a", false) + second);
        Check(Total(LocalUsage.Read(root, "2026-09-01", "2026-09-02", now, accountKey:a)) == 110 &&
            Total(LocalUsage.Read(root, "2026-09-01", "2026-09-02", now, accountKey:b)) == 50 &&
            Total(LocalUsage.Read(root, "2026-09-01", "2026-09-02", now, accountKey:a)) == 110,
            "Account A/B/A uses only owned logs even after warm-cache reuse");
        var result = LocalUsage.Read(root, "2026-09-01", "2026-09-02", now, accountKey:a);
        Check(IssueCount(result, "ACCOUNT_UNCONFIRMED") == 1 && (bool)result["partial"],
            "Creator tags on unscoped history cannot establish ownership");
        Check(Total(Turn(TurnRead(root, "account-b-turn"))) == 50 &&
            Total(ConversationRead(root, "account-b-turn")) == 50,
            "Turn and conversation estimates can read the previous account after a scoped query");
        var flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        typeof(LocalUsage).GetMethod("SaveIndex", flags).Invoke(null, null);
        Check(!Encoding.UTF8.GetString(File.ReadAllBytes(Path.Combine(TestIndexDirectory, "local-usage-index.v1.bin"))).Contains("synthetic-account-a"),
            "The ownership index stores only a fingerprint of the account ID");
        LocalUsage.ReleaseIdle();
        LocalUsage.Prewarm(root);
        Check(Total(LocalUsage.Read(root, "2026-09-01", "2026-09-02", now, accountKey:b)) == 50 &&
            Total(LocalUsage.Read(root, "2026-09-01", "2026-09-02", now, accountKey:a)) == 110,
            "First scoped query after index prewarm uses only the requested account");
        var path = Path.Combine(TestIndexDirectory, "local-usage-index.v1.bin");
        var before = File.ReadAllBytes(path);
        File.AppendAllText(Path.Combine(sessions, "a.jsonl"), E(1, 1, C(130, 80, 12), C(30, 0, 2), "pro"));
        Func<long> accountTotal = () => Total(LocalUsage.Read(root, "2026-09-01", "2026-09-02", now, accountKey:a));
        Check(accountTotal() == 142, "Only the changed session contributes new usage");
        LocalUsage.ReleaseIdle();
        Check(File.ReadAllBytes(path).SequenceEqual(before) && accountTotal() == 142,
            "A rapid wake replays uncheckpointed changes without forcing another idle write");
        typeof(LocalUsage).GetMethod("SaveIndex", flags).Invoke(null, null);
        var after = File.ReadAllBytes(path);
        Check(after.Length > before.Length && after.Length < 2 * before.Length && after.Take(before.Length).SequenceEqual(before),
            "A checkpoint appends only the changed session");
        LocalUsage.Prewarm(root, true);
        typeof(LocalUsage).GetMethod("SaveIndex", flags).Invoke(null, null);
        Check(File.Exists(Path.Combine(TestIndexDirectory, "local-usage-index.local.v1.bin")) && File.ReadAllBytes(path).SequenceEqual(after),
            "Local-only checkpoints preserve the official index");
        var version = typeof(LocalUsage).GetField("ScanVersion", flags);
        long scan = (long)version.GetValue(null);
        Check(accountTotal() == 142 && (long)version.GetValue(null) == scan,
            "Switching back hydrates only the newest session frame without rescanning");
        LocalUsage.ReleaseIdle();
        var v8=(byte[])after.Clone();
        BitConverter.GetBytes(0x38555143).CopyTo(v8,0);
        File.WriteAllBytes(path,v8);
        Check(accountTotal()==142 && (long)version.GetValue(null)>scan,
            "Version 8 summaries with ambiguous tier evidence are rescanned without losing usage");
        LocalUsage.ReleaseIdle();
        File.WriteAllBytes(path, after.Take(after.Length - 1).ToArray());
        Check(accountTotal() == 142, "Interrupted checkpoint recovers from the source logs");
        LocalUsage.ReleaseIdle();
        using (var busy = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            Check(accountTotal() == 142, "A busy index does not block startup or change usage totals");
        var probe = LocalUsage.ActivityProbe(root, a);
        LocalUsage.ReleaseIdle();
        var current = E(1, 2, C(150, 80, 15), C(20, 0, 3), "pro").Replace(Stamp(1, 2), DateTimeOffset.UtcNow.ToString("o"));
        var mine = Path.Combine(sessions, "a.jsonl");
        var other = Path.Combine(sessions, "b.jsonl");
        File.AppendAllText(other, current);
        File.AppendAllText(mine, Model("gpt-6.1-sol") + current.Substring(0, 24));
        Check(!probe(other) && !probe(mine), "Other accounts and partial lines do not wake idle tracking");
        File.AppendAllText(mine, current.Substring(24));
        Check(probe(mine), "Completing a scoped token event wakes idle tracking");
        File.AppendAllText(mine, current);
        Check(!probe(mine), "A repeated token snapshot is not new activity");
        Check(!LocalUsage.RefreshActivity(root, now, a) && LocalUsage.LastActivity(a, now) == DateTimeOffset.MinValue,
            "An idle heartbeat leaves the released index unloaded");
        LocalUsage.Prewarm(root);
        var heartbeat = now.AddMinutes(6);
        File.AppendAllText(mine, E(1, 3, C(180, 80, 19), C(30, 0, 4), "pro").Replace(Stamp(1, 3), heartbeat.ToString("o")));
        Check(!LocalUsage.IsRecentlyActive(root, heartbeat, a) && LocalUsage.RefreshActivity(root, heartbeat, a) &&
            !LocalUsage.IsRecentlyActive(root, heartbeat, b), "A heartbeat picks up unscanned usage only for the owner");
        File.AppendAllText(mine, E(1, 4, C(200, 80, 21), C(20, 0, 2), "pro").Replace(Stamp(1, 4), heartbeat.AddMinutes(-45).ToString("o")));
        Check(LocalUsage.RefreshActivity(root, heartbeat, a) && LocalUsage.LastActivity(a, heartbeat) == heartbeat,
            "Out-of-order history cannot hide recent usage");
        File.AppendAllText(mine, E(1, 5, C(220, 80, 23), C(20, 0, 2), "pro").Replace(Stamp(1, 5), heartbeat.AddDays(1).ToString("o")));
        Check(LocalUsage.RefreshActivity(root, heartbeat, a) && !LocalUsage.IsRecentlyActive(root, heartbeat.AddMinutes(4), a) &&
            LocalUsage.LastActivity(a, heartbeat.AddMinutes(4)) == heartbeat, "A future tail neither suppresses nor extends activity");
        LocalUsage.Prewarm(root, true);
        Check(!LocalUsage.RefreshActivity(root, heartbeat, a) && !LocalUsage.IsRecentlyActive(root, heartbeat, a),
            "A heartbeat cannot use local-only logs or switch the index mode");
        LocalUsage.ReleaseIdle();
        LocalUsage.ReadOnlyIndex = true;
        try
        {
            var cold = LocalUsage.ActivityProbe(root,a);
            File.AppendAllText(mine, "{\"type\":\"thread_settings_applied\",\"payload\":{}}\n");
            Check(!cold(mine) && !cold(mine), "Settings cannot replay recent usage in a worker-backed idle probe");
            var next = E(1,6,C(240,80,25),C(20,0,2),"pro").Replace(Stamp(1,6),now.ToString("o"));
            File.AppendAllText(other,next);
            Check(!cold(other), "Worker-backed idle probing ignores a different account");
            File.AppendAllText(mine,next.Substring(0,24));
            Check(!cold(mine), "A partial worker-backed append does not wake scanning");
            File.AppendAllText(mine,next.Substring(24));
            Check(cold(mine), "Completing the current account append wakes worker scanning");
            var moved=Path.Combine(sessions,"moved.jsonl");
            File.Move(mine,moved);
            Check(cold(moved), "A renamed session must be inspected with no inherited offset");
        }
        finally { LocalUsage.ReadOnlyIndex = false; }
    }

    private static void PaginatedUsage(string root)
    {
        var owner = AccountFingerprint("fixture-owner");
        var sessions = Dir(root, "sessions");
        var page = Path.Combine(sessions,"page.jsonl");
        var header = Json.Serialize(new {type="session_meta",payload=new {id="continued",model_provider="openai",
            creator_account_id="fixture-owner",history_mode="paginated",history_base=123}}) + "\n" + Model("gpt-6.3-astra");
        Func<int,long,string> events = (count, tokens) => {
            var lines = new StringBuilder();
            long previous = 0;
            for (int i=1;i<=count;i++)
            {
                var sum = tokens*i/count;
                lines.Append(E(1,i%50,C(sum-i,0,i),C(sum-previous-1,0,1),"pro"));
                previous = sum;
            }
            return lines.ToString();
        };
        File.WriteAllText(page,header+events(515,122603148));
        File.WriteAllText(Path.Combine(sessions,"other.jsonl"),header.Replace("continued","other")
            .Replace("\"history_base\":123","\"account_scoped\":true")+events(225,21389446));
        var now = DateTimeOffset.Parse(Stamp(2,0));
        Func<Dictionary<string,object>> read = () => LocalUsage.Read(root,"2026-09-01","2026-09-02",now,accountKey:owner);
        var before = read();
        Check(Total(before)==143992594 && (int)before["eventCount"]==740 && !(bool)before["partial"],
            "Paginated creator-owned and explicitly scoped events both count");
        Check(Total(LocalUsage.Read(root,"2026-09-01","2026-09-02",now,accountKey:AccountFingerprint("different")))==0,
            "A login switch never borrows another creator's paginated usage");
        Func<string,int,long,string> record = (id, minute, amount) => Json.Serialize(new {type="token_usage_record",timestamp=Stamp(1,minute),
            payload=new {thread_id="continued",root_turn_id="root",response_id=id,usage=C(amount-10,5,10),model="gpt-6.3-astra"}})+"\n";
        var compact = "{\"type\":\"compacted\",\"payload\":{}}\n";
        var settings = "{\"type\":\"world_state\",\"payload\":{}}\n" + Model("gpt-6.3-astra") +
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"thread_settings_applied\"}}\n";
        var zero = C(0,0,0); zero["total_tokens"]=34000;
        var unchanged = E(1,55,C(122603148-515,0,515),zero,"pro");
        File.AppendAllText(page,record("one",51,380583)+compact+settings+unchanged+record("two",52,382397));
        Check(Total(read())==144373177,"A pending record alone is not additional consumption");
        var flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        typeof(LocalUsage).GetMethod("SaveIndex",flags).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        File.AppendAllText(page,compact+unchanged);
        var result = read();
        Check(Total(result)==144755574 && (int)result["eventCount"]==742,
            "Restoring the index between the response and compaction marker preserves exact usage");
        var rows = (List<long[]>)LocalUsage.ReadSyncBuckets(root,now,owner)["buckets"];
        Check(rows.Sum(r=>r[2]+r[6])==144755574 && rows.Sum(r=>r[7])==742,"Local and sync totals agree including both compactions");
        File.Copy(page,Path.Combine(Dir(root,"archived_sessions"),"copy.jsonl"));
        File.AppendAllText(page,record("two",52,382397)+compact+unchanged+
            record("api",53,100)+compact+unchanged.Replace("\"pro\"","\"api\"")+
            record("wrong",53,100).Replace("continued","other")+compact+unchanged+
            record("unrelated",53,100)+Model("other")+compact+unchanged+
            record("no-marker",53,100)+unchanged);
        Check(Total(read())==144755574,"Archive copies, repeated responses, API, unrelated and unmarked events add nothing");
        File.AppendAllText(page,record("included",54,100)+compact+E(1,56,C(122603148-515+90,5,525),C(90,5,10),"pro"));
        File.AppendAllText(page,record("included",54,100)+compact+E(1,56,C(122603148-515+90,5,525),zero,"pro"));
        Check(Total(read())==144755674,"An advancing cumulative counter already includes its own increment");
        var untrusted = header.Replace("continued","invalid");
        var extra = events(1,57);
        File.WriteAllText(Path.Combine(sessions,"null.jsonl"),untrusted.Replace("\"history_base\":123","\"account_scoped\":null")+extra);
        File.WriteAllText(Path.Combine(sessions,"string.jsonl"),untrusted.Replace("\"history_base\":123","\"account_scoped\":\"true\"")+extra);
        File.WriteAllText(Path.Combine(sessions,"mixed.jsonl"),untrusted+extra+untrusted.Replace("fixture-owner","another"));
        File.WriteAllText(Path.Combine(sessions,"provider.jsonl"),untrusted.Replace("openai","custom")+extra);
        File.WriteAllText(Path.Combine(sessions,"api.jsonl"),untrusted+extra.Replace("\"pro\"","\"api\""));
        Check(Total(read())==144755674 && IssueCount(read(),"ACCOUNT_UNCONFIRMED")>0,
            "Null, malformed, conflicting and non-subscription ownership never enters sync totals");
        var index = Path.Combine(TestIndexDirectory,"local-usage-index.v1.bin");
        typeof(LocalUsage).GetMethod("SaveIndex",flags).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        using (var f=File.OpenWrite(index)) f.Write(BitConverter.GetBytes(0x34555143),0,4);
        var version = typeof(LocalUsage).GetField("ScanVersion",flags);
        long scan = (long)version.GetValue(null);
        Check(Total(read())==144755674 && (long)version.GetValue(null)>scan,"Previous ownership indexes force a clean source rescan");
        var probe = LocalUsage.ActivityProbe(root,owner);
        LocalUsage.ReleaseIdle();
        var stamp = DateTimeOffset.UtcNow;
        File.AppendAllText(page,E(1,57,C(122603148-515+180,10,535),C(90,5,10),"pro").Replace(Stamp(1,57),stamp.AddHours(-2).ToString("o")));
        Check(probe(page) && !probe(page),"Delayed usage rechecks sync once even outside the active window");
        read();
        Check(!LocalUsage.IsRecentlyActive(root,stamp,owner),"Delayed history does not advertise current activity");
        var due = typeof(LocalUsage).GetField("ManualCacheDue",flags);
        var release = typeof(LocalUsage).GetMethod("ReleaseCache",flags);
        var loaded = typeof(LocalUsage).GetField("Root",flags);
        release.Invoke(null,new object[]{true});
        Check(loaded.GetValue(null)!=null,"An old callback cannot release a recent query");
        due.SetValue(null,0L); release.Invoke(null,new object[]{true});
        Check(loaded.GetValue(null)==null,"A manual query while idle releases its index after inactivity");
        LocalUsage.Prewarm(root);
        release.Invoke(null,new object[]{true});
        Check(loaded.GetValue(null)!=null,"A stale idle timer cannot evict the active index");
        var live = LocalUsage.ActivityProbe(root,owner);
        var liveAt = stamp.ToString("o");
        File.AppendAllText(page,record("live",58,100).Replace(Stamp(1,58),liveAt));
        Check(!live(page),"A response awaiting its confirmation cannot wake usage tracking");
        File.AppendAllText(page,compact+settings);
        Check(!live(page),"Compaction waits for the subscription confirmation after restoring context");
        File.AppendAllText(page,E(1,59,C(122603148-515+180,10,535),zero,"pro").Replace(Stamp(1,59),liveAt));
        Check(live(page),"A creator-owned paginated compaction wakes even when written in three blocks");
        LocalUsage.Prewarm(root);
        Check(LocalUsage.IsRecentlyActive(root,stamp,owner),"Confirmed paginated usage keeps the background scheduler active");
        var fresh = LocalUsage.ActivityProbe(root,owner);
        var final = E(1,59,C(122603148-515+270,15,545),C(90,5,10),"pro").Replace(Stamp(1,59),liveAt);
        File.AppendAllText(page,final.TrimEnd('\n'));
        Check(fresh(page),"A complete snapshot at EOF wakes the watcher");
        File.AppendAllText(page,"\r\n");
        Check(!fresh(page),"Finishing a known snapshot with a delayed CRLF must not reload history");
        using (var held = File.Open(page,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            Check(!LocalUsage.Prewarm(root),"A busy session cannot be mistaken for a complete scan");
            Check(IssueCount(read(),"FILE_UNREADABLE")>0,"A manual query discloses unreadable sessions");
            try { LocalUsage.ReadSyncBuckets(root,now,owner); throw new Exception("Incomplete scan was allowed to replace peer data"); }
            catch (IOException) {}
        }
        Check(LocalUsage.Prewarm(root),"Releasing a session lock restores a complete scan");
    }

    private static string TestIndexDirectory;
    public static void Run(string root)
    {
        TestIndexDirectory = root;
        Directory.CreateDirectory(root);
        var sessions=Dir(root,"sessions");
        var a=E(1,0,C(100,80,10),C(100,80,10),"pro");
        var b=E(2,0,C(150,110,30),C(50,30,20),"pro");
        var text=Meta("openai")+Model("gpt-6.1-sol")+a+a+b+b;
        var file=Path.Combine(sessions,"a.jsonl");
        File.WriteAllText(file,text,new UTF8Encoding(false));
        var result=Read(root);
        Check(Total(result)==180 && (int)result["eventCount"]==2,"Cumulative snapshots deduplicate repeats");
        Check(Total(Read(root,"2026-09-02","2026-09-02"))==70,"Daily counts use event date and incremental delta");
        Check(!(bool)result["partial"],"Complete log not marked partial");
        var indexRoot = Dir(root,"index-fixture");
        var indexLog = Path.Combine(Dir(indexRoot,"sessions"),"structural.jsonl");
        const string secret = "synthetic-secret-at-tail-PRIVATE";
        string response = "{\"timestamp\":\"2026-09-01\",\"type\" : \"response_item\",\"payload\":{\"text\":\"token_count " + secret + "\"}}\n";
        File.WriteAllText(indexLog,response + text + response,new UTF8Encoding(true));
        var indexed = Read(indexRoot);
        var flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        var localType = typeof(LocalUsage);
        var version = localType.GetField("ScanVersion", flags);
        long originalVersion = (long)version.GetValue(null);
        LocalUsage.Read(indexRoot,"2026-09-01","2026-09-02",DateTimeOffset.UtcNow,timeZone:"America/New_York");
        LocalUsage.ReadSyncBuckets(indexRoot,DateTimeOffset.UtcNow);
        Check((long)version.GetValue(null)==originalVersion && Total(indexed)==180,"Zone changes and sync reuse the parsed logs");
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        var indexPath=Path.Combine(root,"local-usage-index.v1.bin");
        var bytes=File.ReadAllBytes(indexPath);
        var encoded=Encoding.UTF8.GetString(bytes);
        Check(!encoded.Contains(secret) && !encoded.Contains(indexRoot) && !encoded.Contains("structural.jsonl"),
            "Index excludes paths, file names and response text even in the EOF anchor");
        localType.GetField("Root",flags).SetValue(null,null);
        Check(Total(Read(indexRoot))==180 && (long)version.GetValue(null)==originalVersion,"Hydrated summaries survive anchor validation without rescanning");
        BitConverter.GetBytes(0x37555143).CopyTo(bytes,0);
        File.WriteAllBytes(indexPath,bytes);
        LocalUsage.ReleaseIdle();
        Check(Total(Read(indexRoot))==180 && (long)version.GetValue(null)>originalVersion,
            "Legacy summaries lacking session creation time are reparsed");
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        bytes=File.ReadAllBytes(indexPath);
        originalVersion=(long)version.GetValue(null);
        bytes[bytes.Length-1]^=1; File.WriteAllBytes(indexPath,bytes);
        localType.GetField("Root",flags).SetValue(null,null);
        Check(Total(Read(indexRoot))==180 && (long)version.GetValue(null)>originalVersion,"Corrupt index falls back to source logs");
        var rewrite = Dir(root,"rewrite");
        var changed = Path.Combine(Dir(rewrite,"sessions"),"history.jsonl");
        var longTail = response.Replace(secret,new string('X',4096));
        var header = Meta("openai")+Model("gpt-6.1-sol");
        var c = E(2,2,C(200,140,50),C(50,30,20),"pro");
        var d = E(2,3,C(250,170,70),C(50,30,20),"pro");
        var filler=response.TrimEnd('\n').PadRight(b.Length-1)+'\n';
        File.WriteAllText(changed,header+a+filler+c+longTail,new UTF8Encoding(false));
        Check((int)Read(rewrite)["eventCount"]==2,"Catch-up before same-length repair");
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        localType.GetField("Root",flags).SetValue(null,null);
        File.WriteAllText(changed,header+a+b+c+longTail+d,new UTF8Encoding(false));
        var repaired=Read(rewrite);
        Check((int)repaired["eventCount"]==4 && Total(repaired)==320,"Backfill before an unchanged long tail survives index reload");
        File.WriteAllText(changed,header.Replace("6.1","6.2")+a+b+c+longTail+d+d,new UTF8Encoding(false));
        var fixedModel=(List<Dictionary<string,object>>)Read(rewrite)["models"];
        Check(fixedModel.Count==1 && (string)fixedModel[0]["model"]=="gpt-6.2-sol","Same-length model correction before a concurrent append");
        var huge=response.Replace(secret,new string('X',1100000));
        File.WriteAllText(changed,header+a+huge+filler+c+longTail,new UTF8Encoding(false));
        Check((int)Read(rewrite)["eventCount"]==2,"Large file fixture starts with two counters");
        File.WriteAllText(changed,header+a+huge+b+c+longTail+d,new UTF8Encoding(false));
        Read(rewrite);
        var opened=(System.Collections.IDictionary)localType.GetField("Logs",flags).GetValue(null);
        var cursor=opened[changed];
        var deadline=cursor.GetType().GetField("VerifyAfter");
        if ((long)deadline.GetValue(cursor)>0) deadline.SetValue(cursor,DateTime.UtcNow.AddSeconds(-1).Ticks);
        Check((int)Read(rewrite)["eventCount"]==4,"A deferred middle rewrite is recovered even without further appends");
        File.WriteAllText(changed,header.Replace("6.1","6.2")+a+huge+b+c+longTail+d+d,new UTF8Encoding(false));
        fixedModel=(List<Dictionary<string,object>>)Read(rewrite)["models"];
        Check(fixedModel.Count==1 && (string)fixedModel[0]["model"]=="gpt-6.2-sol","Large file header correction does not wait for periodic verification");
        File.AppendAllText(changed,d);
        File.SetLastWriteTimeUtc(changed,DateTime.UtcNow.AddMinutes(-15));
        Read(rewrite);
        cursor=opened[changed];
        Check((long)deadline.GetValue(cursor)>0,"Large append schedules prefix verification");
        deadline.SetValue(cursor,DateTime.UtcNow.AddSeconds(-1).Ticks);
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        Read(rewrite);
        Check((bool)cursor.GetType().GetField("IndexDirty").GetValue(cursor) && (long)deadline.GetValue(cursor)==0,
            "An unchanged verified file checkpoints the cleared deadline");
        LocalUsage.ReleaseIdle();
        var verified=(HashSet<string>[])localType.GetField("VerifiedFrames",flags).GetValue(null);
        Check(verified[0].Contains((string)cursor.GetType().GetField("PendingFrame").GetValue(cursor)),
            "Cooldown retains the completed pass when idle release cannot save yet");
        Read(rewrite);
        Check((long)deadline.GetValue(opened[changed])==0,"Cold reload reuses the checked frame until the next permitted save");
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        Read(rewrite);
        cursor=opened[changed];
        Check(!(bool)cursor.GetType().GetField("IndexDirty").GetValue(cursor) && (long)deadline.GetValue(cursor)==0,
            "Completed verification survives idle reload without another index write");
        BillingChecks(Dir(root,"billing-fixture"));
        LegacyOwnership(Dir(root,"legacy-ownership"));
        SwitchedAccount(Dir(root,"switch-fixture"));
        AccountScope(Dir(root,"account-fixture"));
        PaginatedUsage(Dir(root,"page-fixture"));
        var archive=Dir(root,"archived_sessions");
        File.WriteAllText(Path.Combine(archive,"copy.jsonl"),text,new UTF8Encoding(false));
        Check(Total(Read(root))==180,"Archived copies are deduplicated");
        var branch=text+E(2,1,C(180,120,35),C(30,10,5),"pro");
        File.WriteAllText(Path.Combine(sessions,"fork.jsonl"),branch,new UTF8Encoding(false));
        Check(Total(Read(root))==215,"Forked history counts only its new events");
        File.AppendAllText(file,E(2,2,C(190,140,40),C(40,30,10),"pro"),new UTF8Encoding(false));
        Check(Total(Read(root))==265,"Append scan preserves prior rows and adds only delta");
        var rows=(List<Dictionary<string, object>>)Read(root)["models"];
        Check((long)rows[0]["inputTokens"]==220 && (long)rows[0]["cachedInputTokens"]==150 && (long)rows[0]["outputTokens"]==45,"Cache and reasoning are subsets, not additional tokens");
        File.WriteAllText(file,Meta("openai")+Model("gpt-6-astra")+E(2,3,C(5,0,2),C(5,0,2),"pro"),new UTF8Encoding(false));
        Check(Total(Read(root))==222,"Truncated log invalidates its cached records");
        var cases=Dir(root,"isolated");
        var caseSessions=Dir(cases,"sessions");
        var caseFile=Path.Combine(caseSessions,"case.jsonl");
        File.WriteAllText(caseFile,Meta("openai")+E(1,4,C(10,4,2),C(10,4,2),"pro"),new UTF8Encoding(false));
        result=Read(cases);
        Check(((List<Dictionary<string, object>>)result["models"])[0]["model"].ToString()=="unknown", "Missing model is included as unknown, never claimed excluded");
        File.WriteAllText(caseFile,Meta("openai")+Model("gpt-6-astra")+E(1,5,C(1000,900,100),C(10,4,2),"pro"),new UTF8Encoding(false));
        result=Read(cases);
        Check(Total(result)==12 && (bool)result["partial"],"Inherited cumulative baseline is not assigned to current date");
        File.WriteAllText(caseFile,Meta("custom-api")+Model("gpt-6-astra")+E(1,6,C(10,4,2),C(10,4,2),"pro"),new UTF8Encoding(false));
        Check(Total(Read(cases))==0,"API provider excluded");
        File.WriteAllText(caseFile,Meta("openai")+Model("gpt-6-astra")+E(1,7,C(10,4,2),C(10,4,2),"api"),new UTF8Encoding(false));
        Check(Total(Read(cases))==0,"API-auth plan excluded");
        var apiOnly=LocalUsage.Read(cases,"2026-09-01","2026-09-02",DateTimeOffset.UtcNow,localOnly:true);
        Check(Total(apiOnly)==12 && Total(Read(cases))==0,"Local-only usage includes API events without carrying them into official account statistics");
        File.WriteAllText(caseFile,Model("gpt-6-astra")+E(1,8,C(10,4,2),C(10,4,2),"pro"),new UTF8Encoding(false));
        result=Read(cases);
        Check(Total(result)==0 && (bool)result["partial"],"Missing provider does not silently count as official");
        File.WriteAllText(caseFile,Meta("openai")+Model("gpt-6-astra")+"{\"timestamp\":\""+Stamp(1,9)+"\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",broken}\n"+E(1,9,C(10,4,2),C(10,4,2),"pro"),new UTF8Encoding(false));
        result=Read(cases);
        Check(Total(result)==12 && (bool)result["partial"],"Malformed event marks partial and retains valid counts");
        var tail=E(1,10,C(20,8,4),C(20,8,4),"pro");
        File.WriteAllText(caseFile,Meta("openai")+Model("gpt-6-astra")+tail.Substring(0,tail.Length-2),new UTF8Encoding(false));
        Check((bool)Read(cases)["partial"],"Unfinished line is not parsed as a full event");
        File.AppendAllText(caseFile,tail.Substring(tail.Length-2,1),new UTF8Encoding(false));
        result=Read(cases);
        Check(Total(result)==24 && !(bool)result["partial"],"A full final JSON record counts before the newline arrives");
        File.AppendAllText(caseFile,"\n",new UTF8Encoding(false));
        result=Read(cases);
        Check(Total(result)==24 && !(bool)result["partial"],"Completed tail is retried exactly once");
        Check(Total(Read(cases))==24,"Unchanged EOF preserves cached records");
        var originalWrite=File.GetLastWriteTimeUtc(caseFile);
        File.WriteAllText(caseFile,Meta("openai")+Model("gpt-6-astra")+E(1,10,C(20,8,5),C(20,8,5),"pro"),new UTF8Encoding(false));
        File.SetLastWriteTimeUtc(caseFile,originalWrite);
        Check(Total(Read(cases))==25,"EOF shortcut still validates the tail anchor when size and write time are unchanged");
        var oversized=Dir(root,"oversized");var oversizedSessions=Dir(oversized,"sessions");var oversizedFile=Path.Combine(oversizedSessions,"tail.jsonl");
        File.WriteAllText(oversizedFile,Meta("openai")+Model("gpt-6-astra")+"{\"timestamp\":\""+Stamp(1,11)+"\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":\""+new string('x',16777217),new UTF8Encoding(false));
        result=Read(oversized);
        Check((bool)result["partial"] && IssueCount(result,"INVALID_TOKEN_EVENT")==1,"An oversized unfinished token record stays explicitly incomplete");
        File.AppendAllText(oversizedFile,"\n",new UTF8Encoding(false));result=Read(oversized);
        Check((bool)result["partial"] && IssueCount(result,"INVALID_TOKEN_EVENT")==1,"Completing an oversized invalid tail does not duplicate its issue");
        var collisions=Dir(root,"collisions");var collisionSessions=Dir(collisions,"sessions");
        var collisionEvent=E(1,12,CW(100,20,0,10),CW(100,20,0,10),"pro");
        var identityA=Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",session_id="independent-a",id="independent-a"}})+"\n";
        var identityB=identityA.Replace("independent-a","independent-b");
        File.WriteAllText(Path.Combine(collisionSessions,"a.jsonl"),identityA+Model("gpt-6-astra")+collisionEvent,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(collisionSessions,"b.jsonl"),identityB+Model("gpt-6.1-sol")+collisionEvent,new UTF8Encoding(false));
        result=Read(collisions);
        Check(Total(result)==220 && (int)result["eventCount"]==2 && ((List<Dictionary<string,object>>)result["models"]).Count==2,"Independent identified threads with equal counters at one timestamp both count");DailyMatches(result);
        var collisionArchive=Dir(collisions,"archived_sessions");File.Copy(Path.Combine(collisionSessions,"a.jsonl"),Path.Combine(collisionArchive,"copy.jsonl"));
        Check(Total(Read(collisions))==220,"An identified thread's archived copy is still counted once");
        File.WriteAllText(Path.Combine(collisionSessions,"b.jsonl"),identityB.Replace("\"session_id\":\"independent-b\"","\"session_id\":\"independent-a\"")+Model("gpt-6-astra")+collisionEvent,new UTF8Encoding(false));
        Check(Total(Read(collisions))==220,"Distinct thread ids take priority over shared guardian session ids");
        var historyRoot=Dir(root,"declared-history");var historySessions=Dir(historyRoot,"sessions");
        var historyA=E(1,13,CW(100,20,10,10),CW(100,20,10,10),"pro");
        var historyB=E(1,14,CW(150,30,20,20),CW(50,10,10,10),"pro");
        var childDelta=E(2,1,CW(175,35,25,25),CW(25,5,5,5),"pro");
        File.WriteAllText(Path.Combine(historySessions,"parent.jsonl"),identityA.Replace("independent-a","history-parent")+Model("gpt-6-astra")+historyA+historyB,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(historySessions,"child.jsonl"),Startup("history-child","history-parent",6)+historyA+historyB+childDelta,new UTF8Encoding(false));
        Check(Total(Read(historyRoot))==200,"An explicit pre-birth history boundary deduplicates every copied parent event, retaining the child's delta");
        var parentHistory=File.ReadAllText(Path.Combine(historySessions,"parent.jsonl"));File.Delete(Path.Combine(historySessions,"parent.jsonl"));
        Check(Total(Read(historyRoot))==200,"A declared history copy still contributes when its original parent file is absent");
        File.WriteAllText(Path.Combine(historySessions,"parent.jsonl"),parentHistory,new UTF8Encoding(false));
        Check(Total(Read(historyRoot))==200,"Restoring the original parent does not duplicate the previously available history copy");
        File.WriteAllText(Path.Combine(historySessions,"grandchild.jsonl"),Startup("history-grandchild","history-child",7).Replace(Stamp(2,0),Stamp(2,2))+historyA+historyB+childDelta+E(2,3,CW(200,40,30,30),CW(25,5,5,5),"pro"),new UTF8Encoding(false));
        result=Read(historyRoot);
        Check(Total(result)==230 && Total(Read(historyRoot,"2026-09-01","2026-09-01"))==170,"Nested explicit history resolves to its original parent without excluding the parent's real consumption");DailyMatches(result);
        var importFile=Path.Combine(historySessions,"independent-import.jsonl");
        File.WriteAllText(importFile,identityB+Model("gpt-6-astra")+historyA+historyB,new UTF8Encoding(false));
        Check(Total(Read(historyRoot))==400,"Different identified logs without ancestry are never merged from coincident numbers");File.Delete(importFile);
        File.WriteAllText(importFile,Startup("unbounded-history","history-parent",0)+historyA+historyB,new UTF8Encoding(false));
        Check(Total(Read(historyRoot))==400,"An absent history boundary cannot establish parent ownership");File.Delete(importFile);
        var sameTime=Dir(root,"same-time-parent");var sameTimeSessions=Dir(sameTime,"sessions");
        var simultaneous=E(2,0,CW(100,20,0,10),CW(100,20,0,10),"pro");
        File.WriteAllText(Path.Combine(sameTimeSessions,"parent.jsonl"),identityA.Replace("independent-a","same-time-parent")+Model("gpt-6-astra")+simultaneous,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(sameTimeSessions,"child.jsonl"),Startup("same-time-child","same-time-parent")+simultaneous,new UTF8Encoding(false));
        Check(Total(Read(sameTime))==220,"An event at the child's creation time is not pre-birth history and cannot remove real parent usage");
        var cycle=Dir(root,"cyclic-history");var cycleSessions=Dir(cycle,"sessions");
        File.WriteAllText(Path.Combine(cycleSessions,"a.jsonl"),Startup("cycle-a","cycle-b")+historyA,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(cycleSessions,"b.jsonl"),Startup("cycle-b","cycle-a")+historyA,new UTF8Encoding(false));
        Check(Total(Read(cycle))==220,"Cyclic history pointers terminate and preserve separate identities");
        var copiedStartup=Dir(root,"copied-startup");var copiedStartupSessions=Dir(copiedStartup,"sessions");
        File.WriteAllText(Path.Combine(copiedStartupSessions,"parent.jsonl"),identityA.Replace("independent-a","startup-parent")+Model("gpt-6-astra")+historyA,new UTF8Encoding(false));
        var startupEvent=E(2,0,CW(100,20,10,10),CW(100,20,10,10),"pro");
        File.WriteAllText(Path.Combine(copiedStartupSessions,"child.jsonl"),Startup("startup-child","startup-parent")+startupEvent,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(copiedStartupSessions,"grandchild.jsonl"),Startup("startup-grandchild","startup-child").Replace(Stamp(2,0),Stamp(2,2))+startupEvent,new UTF8Encoding(false));
        Check(Total(Read(copiedStartup))==110,"Copying a known inherited startup snapshot cannot reintroduce its totals or drop original parent consumption");
        var order=Dir(root,"order");
        var orderSessions=Dir(order,"sessions");
        var last=E(2,15,C(300,200,50),C(10,4,2),"pro");
        File.WriteAllText(Path.Combine(orderSessions,"first-fallback.jsonl"),Meta("openai")+Model("gpt-6-astra")+last,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(orderSessions,"later-complete.jsonl"),Meta("openai")+Model("gpt-6-astra")+E(1,15,C(100,80,10),C(100,80,10),"pro")+last,new UTF8Encoding(false));
        Check(Total(Read(order,"2026-09-02","2026-09-02"))==240,"Known cumulative baseline wins over first encountered copied fallback");
        var empty=Dir(root,"empty");
        result=Read(empty);
        Check(Total(result)==0 && !(bool)result["hasLogs"] && (int)result["eventCount"]==0,"Empty directory distinguished from observed zero");
        BadRange(root,"2026-9-01","2026-09-02"); BadRange(root,"2026-02-30","2026-09-02");
        BadRange(root,"2026-09-02","2026-09-01"); BadRange(root,"2021-12-31","2026-09-02");
        BadRange(root,"2026-09-01","2999-01-01");
        var recovery=Dir(root,"recovery");
        var recoverySessions=Dir(recovery,"sessions");
        var recoverFile=Path.Combine(recoverySessions,"source.jsonl");
        var count=CW(100,20,30,10);
        var eventWithoutPlan=E(1,20,count,count,null);
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+OfficialWithoutPlan(eventWithoutPlan),new UTF8Encoding(false));
        result=Read(recovery);
        Check(Total(result)==110 && !(bool)result["partial"] && IssueCount(result,"SOURCE_UNCONFIRMED")==0,"Explicit Codex weekly window recovers nullable plan without account guessing");
        var priced=((List<Dictionary<string, object>>)result["models"])[0];
        Check((long)priced["cacheWriteInputTokens"]==30 && (bool)priced["cacheWriteKnown"] && (long)priced["totalTokens"]==110,"Read and write caches are input subsets");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+eventWithoutPlan,new UTF8Encoding(false));
        result=Read(recovery);
        Check(Total(result)==0 && (bool)result["partial"] && IssueCount(result,"SOURCE_UNCONFIRMED")==1,"Nullable plan without quota evidence stays excluded");
        Check(!(bool)Read(recovery,"2026-09-02","2026-09-02")["partial"],"Source issue outside requested dates does not contaminate range");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(2,20,C(1000,0,0),C(10,0,0),null),new UTF8Encoding(false));
        result=Read(recovery);
        Check(Total(result)==0 && IssueCount(result,"BASELINE_MISSING")==1 && IssueCount(result,"SOURCE_UNCONFIRMED")==1 &&
            (bool)Read(recovery,"2026-09-01","2026-09-01")["partial"],"Unknown source does not hide the missing initial 990 tokens");
        {
            var legacyFlags=System.Reflection.BindingFlags.Static|System.Reflection.BindingFlags.NonPublic;
            typeof(LocalUsage).GetMethod("SaveIndex",legacyFlags).Invoke(null,null);
            LocalUsage.ReleaseIdle();
            var framePath=Path.Combine(TestIndexDirectory,"local-usage-index.v1.bin");
            var v9=File.ReadAllBytes(framePath);
            BitConverter.GetBytes(0x39555143).CopyTo(v9,0);
            File.WriteAllBytes(framePath,v9);
            var scanField=typeof(LocalUsage).GetField("ScanVersion",legacyFlags);
            long priorScan=(long)scanField.GetValue(null);
            Check(IssueCount(Read(recovery),"BASELINE_MISSING")==1 && (long)scanField.GetValue(null)>priorScan,
                "Version 9 frames with uncertain source are rescanned for missing baselines");
        }
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(1,20,C(990,0,0),C(990,0,0),"pro")+E(2,20,C(1000,0,0),C(10,0,0),null),new UTF8Encoding(false));
        result=Read(recovery);
        Check(Total(result)==990 && IssueCount(result,"BASELINE_MISSING")==0 && !(bool)Read(recovery,"2026-09-01","2026-09-01")["partial"],
            "Recovered predecessor leaves only the unconfirmed event missing");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(1,20,C(800,0,0),C(800,0,0),"pro")+E(2,20,C(1000,0,0),C(10,0,0),null),new UTF8Encoding(false));
        Check((bool)Read(recovery,"2026-09-01","2026-09-01")["partial"],"Unconfirmed multi-response catch-up cannot be isolated to the final timestamp");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(2,20,C(800,0,0),C(800,0,0),"pro")+E(2,21,C(1000,0,0),C(10,0,0),null),new UTF8Encoding(false));
        Check(!(bool)Read(recovery,"2026-09-01","2026-09-01")["partial"] && (bool)Read(recovery,"2026-09-02","2026-09-02")["partial"],
            "Unconfirmed catch-up cannot affect days before its predecessor");
        typeof(LocalUsage).GetMethod("SaveIndex",System.Reflection.BindingFlags.Static|System.Reflection.BindingFlags.NonPublic).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        Check(!(bool)Read(recovery,"2026-09-01","2026-09-01")["partial"] && IssueCount(Read(recovery),"SOURCE_UNCONFIRMED")==1,
            "Indexed catch-up retains both endpoints");
        var catchUpAt=DateTimeOffset.Parse(Stamp(2,21));
        var covered=LocalUsage.ReadSyncBuckets(recovery,catchUpAt.AddMinutes(15));
        Check(((string[])covered["partialDays"]).SequenceEqual(new[]{catchUpAt.UtcDateTime.ToString("yyyy-MM-dd")}),
            "Sync publishes the affected date only, not the entire retained history");
        var earlyRange=LocalUsage.Read(recovery,"2026-09-02","2026-09-02",catchUpAt.AddMinutes(15),Stamp(2,10),Stamp(2,20));
        Check(!(bool)((Dictionary<string,object>)((Dictionary<string,object>)earlyRange["interval"])["local"])["partial"],
            "An interval ending at the reliable predecessor is complete");
        var laterRange=LocalUsage.Read(recovery,"2026-09-02","2026-09-02",catchUpAt.AddMinutes(15),Stamp(2,21),Stamp(2,25));
        Check(!(bool)((Dictionary<string,object>)((Dictionary<string,object>)laterRange["interval"])["local"])["partial"],
            "An interval starting exactly at the catch-up excludes that reading");
        foreach(var firstLast in new[]{C(0,0,0),null}) {
            File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(2,20,C(1000,0,0),firstLast,"pro")+E(2,21,C(1050,0,0),C(50,0,0),"pro"),new UTF8Encoding(false));
            result=Read(recovery);
            Check(Total(result)==50 && (bool)result["partial"] && IssueCount(result,"BASELINE_MISSING")==1 &&
                (bool)Read(recovery,"2026-09-01","2026-09-01")["partial"],"Missing or zero last cannot certify initial cumulative usage");
            if(firstLast!=null) {
                // Simulate the silent v10 frame: snapshots survived, the missing baseline did not.
                var oldLog=((System.Collections.IDictionary)localType.GetField("Logs",flags).GetValue(null))[recoverFile];
                ((System.Collections.IList)oldLog.GetType().GetField("Issues").GetValue(oldLog)).Clear();
                localType.GetMethod("SaveIndex",flags).Invoke(null,null);
                LocalUsage.ReleaseIdle();
                var oldFile=Path.Combine(TestIndexDirectory,"local-usage-index.v1.bin");
                var oldBytes=File.ReadAllBytes(oldFile);
                BitConverter.GetBytes(0x41555143).CopyTo(oldBytes,0);
                File.WriteAllBytes(oldFile,oldBytes);
                Check(IssueCount(Read(recovery),"BASELINE_MISSING")==1,"Recover silent zero-last gaps from a version 10 checkpoint");
            }
        }
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+OfficialWithoutPlan(eventWithoutPlan).Replace("10080","10081"),new UTF8Encoding(false));
        Check(Total(Read(recovery))==0,"Nonstandard window is not guessed to be subscription quota");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+OfficialWithoutPlan(eventWithoutPlan).Replace("\"plan_type\":null","\"plan_type\":\"api\""),new UTF8Encoding(false));
        Check(Total(Read(recovery))==0 && !(bool)Read(recovery)["partial"],"Explicit API classification wins over stale quota-shaped fields");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(1,21,C(1000,100,30),C(10,1,2),"pro"),new UTF8Encoding(false));
        Check(IssueCount(Read(recovery),"BASELINE_MISSING")==1 && !(bool)Read(recovery,"2026-09-02","2026-09-02")["partial"],"Missing historical baseline never marks later days incomplete");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(1,22,C(10,1,2),C(10,1,2),"pro")+"{\"type\":\"response_item\",\"payload\":{",new UTF8Encoding(false));
        Check(!(bool)Read(recovery)["partial"],"Unfinished chat/tool record cannot create token incompleteness");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(1,23,C(10,1,2),C(10,1,2),"pro")+"{\"type\":\"response_item\",\"payload\":\""+new string('x',16777217)+"\"}\n",new UTF8Encoding(false));
        Check(!(bool)Read(recovery)["partial"],"Oversized ordinary chat line is ignored without a false missing-token flag");
        File.WriteAllText(recoverFile,Meta("openai")+E(1,24,C(10,1,2),C(10,1,2),"pro"),new UTF8Encoding(false));
        result=Read(recovery);
        Check(Total(result)==12 && !(bool)result["partial"] && IssueCount(result,"CACHE_WRITE_UNRECORDED")==1,"Unknown model and missing write-cache field do not mean missing total tokens");
        var firstWrite=CW(100,20,30,10); var secondWrite=CW(150,30,50,20);
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(1,25,firstWrite,firstWrite,"pro")+E(2,25,secondWrite,null,"pro"),new UTF8Encoding(false));
        result=Read(recovery);
        Check(Total(result)==170 && !(bool)result["partial"] && IssueCount(result,"INVALID_TOKEN_EVENT")==0,"Known cumulative baseline recovers missing last usage");
        priced=((List<Dictionary<string, object>>)result["models"])[0];
        Check((long)priced["cacheWriteInputTokens"]==50 && (bool)priced["cacheWriteKnown"],"Write cache is differenced across snapshots");
        File.WriteAllText(recoverFile,Meta("openai")+Model("gpt-6-astra")+E(1,26,C(100,20,10),C(100,20,10),"pro")+E(2,26,CW(150,30,50,20),CW(50,10,20,10),"pro"),new UTF8Encoding(false));
        result=Read(recovery,"2026-09-02","2026-09-02");
        priced=((List<Dictionary<string, object>>)result["models"])[0];
        Check((long)priced["cacheWriteInputTokens"]==20 && (bool)priced["cacheWriteKnown"],"Matching per-event write field recovers missing prior write baseline");
        var continuation=Dir(root,"continuation");var continuationSessions=Dir(continuation,"sessions");
        var metaSame=Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",session_id="same-session"}})+"\n";
        File.WriteAllText(Path.Combine(continuationSessions,"first.jsonl"),metaSame+Model("gpt-6-astra")+E(1,27,CW(100,20,30,10),CW(100,20,30,10),"pro"),new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(continuationSessions,"second.jsonl"),metaSame+Model("gpt-6-astra")+E(2,27,CW(150,30,50,20),CW(50,10,20,10),"pro"),new UTF8Encoding(false));
        result=Read(continuation);
        Check(Total(result)==170 && !(bool)result["partial"],"Exact same-session predecessor resolves continued-log baseline without adding inherited totals");
        File.WriteAllText(Path.Combine(continuationSessions,"second.jsonl"),metaSame.Replace("same-session","other-session")+Model("gpt-6-astra")+E(2,27,CW(150,30,50,20),CW(50,10,20,10),"pro"),new UTF8Encoding(false));
        Check((bool)Read(continuation)["partial"],"Matching counts from an unrelated session never resolve missing history");
        var segment = Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",session_id="same-session",
            id="segmented",creator_account_id="page-owner",history_mode="paginated",
            history_base=new {thread_id="segmented",end_ordinal_exclusive=9,end_byte_offset=8192}}})+"\n";
        File.WriteAllText(Path.Combine(continuationSessions,"first.jsonl"),segment.Replace("page-owner","another-owner")+Model("gpt-6-astra")+E(1,27,CW(100,20,30,10),CW(100,20,30,10),"pro"));
        File.WriteAllText(Path.Combine(continuationSessions,"second.jsonl"),segment+Model("gpt-6-astra")+E(2,27,CW(150,30,50,20),CW(50,10,20,10),"pro"));
        result=LocalUsage.Read(continuation,"2026-09-01","2026-09-02",DateTimeOffset.UtcNow,accountKey:AccountFingerprint("page-owner"));
        Check(Total(result)==60 && IssueCount(result,"BASELINE_MISSING")==1,"An earlier segment owned by another account cannot certify missing history");
        {
            var pageA=Path.Combine(continuationSessions,"first.jsonl");
            var pageB=Path.Combine(continuationSessions,"second.jsonl");
            var pageOwner=AccountFingerprint("page-owner");
            var prefix=segment+Model("gpt-6-astra");
            var startCount=C(800,0,0);
            var startPage=prefix+E(2,20,startCount,startCount,"pro");
            Func<Dictionary<string,object>> pageRead=()=>LocalUsage.Read(continuation,"2026-09-01","2026-09-02",
                catchUpAt.AddMinutes(15),accountKey:pageOwner);
            Func<string[]> gaps=()=>(string[])LocalUsage.ReadSyncBuckets(continuation,catchUpAt.AddMinutes(15),pageOwner)["partialDays"];
            File.WriteAllText(pageB,prefix+E(2,21,startCount,null,"pro")+E(2,22,C(850,0,0),C(50,0,0),"pro"));
            foreach(var isolated in new[]{startPage.Replace("page-owner","another-owner"),startPage.Replace("same-session","another-session"),
                startPage.Replace("segmented","another-thread")}) {
                File.WriteAllText(pageA,isolated);
                Check(IssueCount(pageRead(),"BASELINE_MISSING")==1,"A matching counter from another owner, session or thread cannot certify an idle page");
            }
            File.WriteAllText(pageA,startPage);
            var conflictingPage=Path.Combine(continuationSessions,"conflict.jsonl");
            File.WriteAllText(conflictingPage,prefix+E(2,20,C(815,0,0),C(815,0,0),"pro"));
            Check(IssueCount(pageRead(),"BASELINE_MISSING")==1,"Conflicting simultaneous counters cannot certify an idle page");
            File.Delete(conflictingPage);
            result=pageRead();
            Check(Total(result)==850 && !(bool)result["partial"] && gaps().Length==0,"A repeated page counter with missing last is not a new gap");
            File.WriteAllText(pageA,startPage+E(2,21,C(1000,0,0),C(10,0,0),null));
            File.WriteAllText(pageB,prefix+E(2,21,C(1000,0,0),C(10,0,0),"pro"));
            result=pageRead();
            Check(Total(result)==810 && IssueCount(result,"BASELINE_MISSING")==1 && IssueCount(result,"SOURCE_UNCONFIRMED")==0 &&
                gaps().SequenceEqual(new[]{catchUpAt.UtcDateTime.ToString("yyyy-MM-dd")}),
                "A sparse confirmed copy preserves the catch-up bound without charging the unknown remainder");
            localType.GetMethod("SaveIndex",flags).Invoke(null,null);
            LocalUsage.ReleaseIdle();
            Check(gaps().Length==1,"Indexed pages preserve the catch-up bound");
            File.Delete(pageA);
            Check(gaps().Length>1 && Total(pageRead())==10,"A removed page cannot continue to narrow a missing baseline");
            var advancing=prefix+E(2,21,C(850,0,0),C(50,0,0),"pro")+E(2,22,C(900,0,0),C(50,0,0),"pro");
            File.WriteAllText(pageB,advancing);
            foreach(var isolated in new[]{startPage.Replace("page-owner","another-owner"),startPage.Replace("same-session","another-session"),
                startPage.Replace("segmented","another-thread")}) {
                File.WriteAllText(pageA,isolated);
                Check(IssueCount(pageRead(),"BASELINE_MISSING")==1,"Cross-page response requires the same owner, session and thread");
            }
            File.WriteAllText(pageA,prefix+E(2,18,startCount,startCount,"pro")+E(2,20,C(810,0,0),C(10,0,0),"pro"));
            result=pageRead();
            Check(Total(result)==860 && (bool)result["partial"] && gaps().Length==1,
                "An older matching counter cannot authorize a response overlapping the latest reading");
            var conflictBuckets=(List<long[]>)LocalUsage.ReadSyncBuckets(continuation,catchUpAt.AddMinutes(15),pageOwner)["buckets"];
            Check(conflictBuckets.Sum(r=>r[2]+r[6])==860,"Overlapping amounts stay out of sync until a consistent reading arrives");
            File.WriteAllText(pageA,startPage);
            Check(Total(pageRead())==900 && gaps().Length==0,"A corrected prior page restores its withheld response");
            var primary=prefix+E(2,21,C(1000,0,0),C(200,0,0),"pro")+E(2,22,C(1050,0,0),C(50,0,0),"pro");
            var sparse=prefix+E(2,21,C(1000,0,0),null,"pro");
            foreach(bool reverse in new[]{false,true}) {
                File.WriteAllText(pageB,reverse?sparse:primary);
                File.WriteAllText(conflictingPage,reverse?primary:sparse);
                Check(Total(pageRead())==1050 && gaps().Length==0,"A same-event sparse copy shares verified page evidence in either order");
            }
            localType.GetMethod("SaveIndex",flags).Invoke(null,null);
            LocalUsage.ReleaseIdle();
            Check(Total(pageRead())==1050 && gaps().Length==0,"Restart reconstructs the page evidence without counting a duplicate");
            File.Delete(pageA);
            Check(Total(pageRead())==250 && gaps().Length>1,"Removing the predecessor withdraws all derived baseline proofs");
            File.WriteAllText(pageA,startPage);
            File.WriteAllText(pageB,sparse.Replace("same-session","another-session"));
            Check(IssueCount(pageRead(),"BASELINE_MISSING")==1,"A sparse copy from another session cannot borrow proof from a matched pair");
        }
        var duplicates=Dir(root,"duplicates");var duplicateSessions=Dir(duplicates,"sessions");
        File.WriteAllText(Path.Combine(duplicateSessions,"unknown.jsonl"),Meta("openai")+Model("gpt-6-astra")+eventWithoutPlan,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(duplicateSessions,"known.jsonl"),Meta("openai")+Model("gpt-6-astra")+OfficialWithoutPlan(eventWithoutPlan),new UTF8Encoding(false));
        result=Read(duplicates);
        Check(Total(result)==110 && !(bool)result["partial"],"Known official copy resolves only the identical unclassified event");
        var brokenRoot=Dir(root,"broken-independent");var brokenSessions=Dir(brokenRoot,"sessions");
        var broken=Meta("openai")+"{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{}}}\n";
        File.WriteAllText(Path.Combine(brokenSessions,"a.jsonl"),broken,new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(brokenSessions,"b.jsonl"),broken,new UTF8Encoding(false));
        result=Read(brokenRoot);
        Check(IssueCount(result,"INVALID_TOKEN_EVENT")==2,"Independent malformed logs cannot deduplicate solely by line number and missing timestamp");
        var bootstrap=Dir(root,"bootstrap");var bootstrapSessions=Dir(bootstrap,"sessions");
        var ancestorMeta=Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",session_id="ancestor"}})+"\n";
        var inheritedCount=CW(100,20,30,10);
        var withoutWrites=Dir(root,"inherited-without-cache-writes");
        var withoutWritesSessions=Dir(withoutWrites,"sessions");
        var legacyCount=C(100,20,10);
        File.WriteAllText(Path.Combine(withoutWritesSessions,"ancestor.jsonl"),ancestorMeta+Model("provider/model")+E(1,30,legacyCount,legacyCount,"pro"),new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(withoutWritesSessions,"child.jsonl"),Startup("legacy-child","ancestor")+E(2,0,legacyCount,legacyCount,"pro"),new UTF8Encoding(false));
        var inheritedWithoutWrites=Read(withoutWrites);
        Check(Total(inheritedWithoutWrites)==110 && ((List<Dictionary<string,object>>)inheritedWithoutWrites["models"]).Single()["model"].Equals("provider/model"),
            "Provider-qualified model and inherited counters are preserved when cache writes are unrecorded");
        File.WriteAllText(Path.Combine(bootstrapSessions,"ancestor.jsonl"),ancestorMeta+Model("gpt-6-astra")+E(1,30,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(bootstrapSessions,"child-unknown.jsonl"),Startup("child-unknown","ancestor")+E(2,0,inheritedCount,inheritedCount,null)+E(2,1,CW(150,30,50,20),CW(50,10,20,10),"pro"),new UTF8Encoding(false));
        result=Read(bootstrap);
        Check(Total(result)==170 && !(bool)result["partial"] && IssueCount(result,"SOURCE_UNCONFIRMED")==0,"Exact startup state is not an unknown new charge; its actual delta is still counted");
        File.WriteAllText(Path.Combine(bootstrapSessions,"child-official.jsonl"),Startup("child-official","ancestor")+E(2,2,inheritedCount,inheritedCount,"pro")+E(2,3,CW(150,30,50,20),CW(50,10,20,10),"pro"),new UTF8Encoding(false));
        result=Read(bootstrap);
        Check(Total(result)==230 && (int)result["eventCount"]==3,"Official startup state is excluded too, while independent equal-sized subagent requests both count");
        Check(Total(Read(bootstrap,"2026-09-02","2026-09-02"))==120,"Cross-day inheritance does not charge previous usage to today");
        File.WriteAllText(Path.Combine(bootstrapSessions,"empty-child.jsonl"),Startup("empty-child","ancestor")+E(2,4,inheritedCount,inheritedCount,null),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==230 && !(bool)Read(bootstrap)["partial"],"A child with only an inherited snapshot has no new consumption or missing data");
        File.WriteAllText(Path.Combine(bootstrapSessions,"no-parent.jsonl"),Startup("no-parent",null)+E(2,5,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==340,"Coincident counters without an explicit parent are never deduplicated as inherited");
        File.Delete(Path.Combine(bootstrapSessions,"no-parent.jsonl"));
        File.WriteAllText(Path.Combine(bootstrapSessions,"no-boundary.jsonl"),Startup("no-boundary","ancestor",0)+E(2,6,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==340,"Missing history boundary never hides a potentially real first request");
        File.Delete(Path.Combine(bootstrapSessions,"no-boundary.jsonl"));
        File.WriteAllText(Path.Combine(bootstrapSessions,"no-match.jsonl"),Startup("no-match","ancestor")+E(2,7,CW(101,20,30,10),CW(101,20,30,10),"pro"),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==341,"No exact known predecessor means an official first request stays counted");
        File.Delete(Path.Combine(bootstrapSessions,"no-match.jsonl"));
        File.WriteAllText(Path.Combine(bootstrapSessions,"unknown-no-match.jsonl"),Startup("unknown-no-match","ancestor")+E(2,8,CW(101,20,30,10),CW(101,20,30,10),null),new UTF8Encoding(false));
        result=Read(bootstrap);
        Check(Total(result)==230 && (bool)result["partial"] && IssueCount(result,"SOURCE_UNCONFIRMED")==1,"Unmatched initial state remains explicitly uncertain instead of assuming inheritance");
        File.Delete(Path.Combine(bootstrapSessions,"unknown-no-match.jsonl"));
        File.WriteAllText(Path.Combine(bootstrapSessions,"other-family.jsonl"),Startup("other-family","unrelated")+E(2,9,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==340,"Matching counters from an unrelated family are independent consumption");
        File.Delete(Path.Combine(bootstrapSessions,"other-family.jsonl"));
        var newTask=Json.Serialize(new {type="event_msg",timestamp=Stamp(2,10),payload=new {type="task_started"}})+"\n";
        File.WriteAllText(Path.Combine(bootstrapSessions,"new-request.jsonl"),Startup("new-request","ancestor",8)+newTask+E(2,11,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==340,"Fresh task-start evidence prevents first-request consumption from being hidden");
        File.Delete(Path.Combine(bootstrapSessions,"new-request.jsonl"));
        var aliasMeta=Startup("alias-session","ancestor").Replace("\"session_id\":\"alias-session\"", "\"id\":\"alias-thread\",\"session_id\":\"ancestor\"");
        File.WriteAllText(Path.Combine(bootstrapSessions,"session-alias.jsonl"),aliasMeta+E(2,12,inheritedCount,inheritedCount,null),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==230 && !(bool)Read(bootstrap)["partial"],"Guardian session_id may equal parent; actual child id establishes distinct thread identity");
        File.WriteAllText(Path.Combine(bootstrapSessions,"self-parent.jsonl"),Startup("ancestor","ancestor")+E(2,13,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==340,"A self-parent reference is never inheritance evidence");
        File.Delete(Path.Combine(bootstrapSessions,"self-parent.jsonl"));
        var differentReasoning=CW(100,20,30,10);differentReasoning["reasoning_output_tokens"]=9;
        File.WriteAllText(Path.Combine(bootstrapSessions,"different-detail.jsonl"),Startup("different-detail","ancestor")+E(2,14,differentReasoning,differentReasoning,"pro"),new UTF8Encoding(false));
        Check(Total(Read(bootstrap))==340,"Every total and last counter must match, including reasoning and write-cache subsets");
        File.Delete(Path.Combine(bootstrapSessions,"different-detail.jsonl"));
        var predated=Dir(root,"bootstrap-predated");var predatedSessions=Dir(predated,"sessions");
        File.WriteAllText(Path.Combine(predatedSessions,"child.jsonl"),Startup("predated-child","ancestor")+E(2,0,inheritedCount,inheritedCount,null),new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(predatedSessions,"late-parent.jsonl"),ancestorMeta+Model("gpt-6-astra")+E(2,1,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        Check((bool)Read(predated)["partial"],"A later matching record cannot prove an earlier unknown charge was inherited");
        var dailyRoot=Dir(root,"daily");var dailySessions=Dir(dailyRoot,"sessions");var dailyFile=Path.Combine(dailySessions,"daily.jsonl");
        var dayOne=CW(100,20,30,10);var dayTwo=CW(150,30,50,20);var dayTwoLast=CW(50,10,20,10);
        var dailyText=Meta("openai")+Model("gpt-6-astra")+E(1,40,dayOne,dayOne,"pro")+Model("gpt-6.1-sol")+E(2,40,dayTwo,dayTwoLast,"pro");
        File.WriteAllText(dailyFile,dailyText,new UTF8Encoding(false));
        result=Read(dailyRoot);
        Check(Daily(result).Count==2 && Total(Day(result,"2026-09-01"))==110 && Total(Day(result,"2026-09-02"))==60,"Daily counts retain dates and per-day model breakdown");
        DailyMatches(result);
        var dailyArchive=Dir(dailyRoot,"archived_sessions");File.WriteAllText(Path.Combine(dailyArchive,"copy.jsonl"),dailyText,new UTF8Encoding(false));
        result=Read(dailyRoot);
        Check(Daily(result).Count==2 && Total(result)==170,"Daily aggregation runs after archived-copy deduplication");DailyMatches(result);
        Check(Daily(Read(dailyRoot,"2022-01-01","2026-09-02")).Count==2,"Long ranges stay sparse and never add fictitious zero-use days");
        File.Delete(Path.Combine(dailyArchive,"copy.jsonl"));
        File.WriteAllText(dailyFile,Meta("openai")+Model("gpt-6-astra")+E(1,41,dayOne,dayOne,null)+E(2,41,dayTwo,dayTwoLast,"pro"),new UTF8Encoding(false));
        result=Read(dailyRoot);
        var issueOnly=Day(result,"2026-09-01");
        Check(Total(issueOnly)==0 && (int)issueOnly["eventCount"]==0 && (bool)issueOnly["partial"] && IssueCount(issueOnly,"SOURCE_UNCONFIRMED")==1,"Issue-only date is explicitly incomplete, never a confirmed zero-consumption day");
        Check(!(bool)Day(result,"2026-09-02")["partial"] && (bool)result["partial"],"Dated source uncertainty does not contaminate a different daily bucket");DailyMatches(result);
        result=Read(dailyRoot,"2026-09-02","2026-09-02");
        Check(Daily(result).Count==1 && !(bool)result["partial"] && Total(result)==60,"Single-date boundary excludes outside issues and records");DailyMatches(result);
        var badStamp=E(1,42,dayOne,dayOne,"pro").Replace(Stamp(1,42),"invalid-timestamp");
        File.WriteAllText(dailyFile,Meta("openai")+Model("gpt-6-astra")+badStamp+E(2,42,dayTwo,dayTwoLast,"pro"),new UTF8Encoding(false));
        result=Read(dailyRoot);
        Check(Daily(result).Count==2 && (bool)Day(result,"2026-09-01")["partial"] && (bool)Day(result,"2026-09-02")["partial"] && IssueCount(Day(result,"2026-09-01"),"INVALID_TIMESTAMP")==1,"Unknown-date missing data conservatively marks every possibly affected query day");DailyMatches(result);
        File.WriteAllText(dailyFile,Meta("openai")+Model("gpt-6-astra")+E(2,43,CW(1000,200,300,100),CW(10,2,3,1),"pro"),new UTF8Encoding(false));
        result=Read(dailyRoot);
        Check(Daily(result).Count==2 && Total(Day(result,"2026-09-01"))==0 && (bool)Day(result,"2026-09-01")["partial"] && Total(Day(result,"2026-09-02"))==11 && (bool)Day(result,"2026-09-02")["partial"],"Historical baseline ambiguity populates issue-only earlier dates without assigning inherited tokens");DailyMatches(result);
        File.WriteAllText(dailyFile,Meta("openai")+Model("gpt-6-astra")+E(1,44,C(100,20,10),C(100,20,10),"pro")+E(2,44,dayTwo,dayTwoLast,"pro"),new UTF8Encoding(false));
        result=Read(dailyRoot);
        Check(!(bool)Day(result,"2026-09-01")["partial"] && IssueCount(Day(result,"2026-09-01"),"CACHE_WRITE_UNRECORDED")==1 && IssueCount(Day(result,"2026-09-02"),"CACHE_WRITE_UNRECORDED")==0,"Write-cache availability remains local to its day and does not mean missing total tokens");DailyMatches(result);
        var late=E(1,45,dayOne,dayOne,"pro").Replace(Stamp(1,45),new DateTime(2026,9,1,23,59,59,DateTimeKind.Local).ToUniversalTime().ToString("o"));
        var early=E(2,45,dayTwo,dayTwoLast,"pro").Replace(Stamp(2,45),new DateTime(2026,9,2,0,0,0,DateTimeKind.Local).ToUniversalTime().ToString("o"));
        File.WriteAllText(dailyFile,Meta("openai")+Model("gpt-6-astra")+late+early,new UTF8Encoding(false));
        Check(Total(Day(Read(dailyRoot),"2026-09-01"))==110 && Total(Day(Read(dailyRoot),"2026-09-02"))==60,"Daily boundaries use machine local dates across midnight");
        var zonedNow = DateTimeOffset.Parse("2026-03-09T04:05:00Z", CultureInfo.InvariantCulture);
        File.WriteAllText(dailyFile, Meta("openai")+Model("gpt-6-astra")+
            late.Replace(new DateTime(2026,9,1,23,59,59,DateTimeKind.Local).ToUniversalTime().ToString("o"), "2026-03-09T03:59:59Z")+
            early.Replace(new DateTime(2026,9,2,0,0,0,DateTimeKind.Local).ToUniversalTime().ToString("o"), "2026-03-09T04:00:00Z"), new UTF8Encoding(false));
        var eastern = LocalUsage.Read(dailyRoot, "2026-03-08", "2026-03-09", zonedNow,
            "2026-03-09T03:59:58Z", "2026-03-09T04:00:01Z", timeZone: "America/New_York");
        var easternInterval = (Dictionary<string,object>)((Dictionary<string,object>)eastern["interval"])["local"];
        Check(Total(Day(easternInterval,"2026-03-08")) == 110 && Total(Day(easternInterval,"2026-03-09")) == 60,
            "Eastern daily buckets use midnight after the spring DST transition");
        var utc = LocalUsage.Read(dailyRoot, "2026-03-09", "2026-03-09", zonedNow, timeZone: "UTC");
        Check(Total(Day(utc,"2026-03-09")) == 170, "Changing the zone regroups cached log events by the new day without changing totals");
        File.WriteAllText(dailyFile, Meta("openai")+Model("gpt-6-astra")+late+early, new UTF8Encoding(false));
        var inheritedDays=Read(bootstrap);
        Check(Total(Day(inheritedDays,"2026-09-02"))==120 && (int)Day(inheritedDays,"2026-09-02")["eventCount"]==2 && !(bool)Day(inheritedDays,"2026-09-02")["partial"],"Daily buckets retain actual independent subagent deltas while suppressing startup copies");DailyMatches(inheritedDays);
        var onlyStartup=Dir(root,"daily-startup-only");var onlyStartupSessions=Dir(onlyStartup,"sessions");
        File.WriteAllText(Path.Combine(onlyStartupSessions,"ancestor.jsonl"),ancestorMeta+Model("gpt-6-astra")+E(1,46,inheritedCount,inheritedCount,"pro"),new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(onlyStartupSessions,"child.jsonl"),Startup("only-child","ancestor")+E(2,46,inheritedCount,inheritedCount,null),new UTF8Encoding(false));
        result=Read(onlyStartup,"2026-09-02","2026-09-02");
        Check(Daily(result).Count==0 && Total(result)==0 && !(bool)result["partial"],"Inherited-only query day is omitted, with no invented consumption or warning");DailyMatches(result);
        Check(Daily(Read(empty)).Count==0,"A range without records or issues returns an empty sparse daily array");
        Check(!Json.Serialize(result).Contains(root),"Response excludes local paths");
        var recentRoot=Dir(root,"recent");var recentSessions=Dir(recentRoot,"sessions");
        var recentFile=Path.Combine(recentSessions,"events.jsonl");
        var recentNow=new DateTimeOffset(2026,9,2,0,5,0,TimeZoneInfo.Local.GetUtcOffset(new DateTime(2026,9,2,0,5,0)));
        Func<int,long,string> recentEvent=(offset,recentCount)=>E(2,47,CW(recentCount,0,0,0),CW(recentCount,0,0,0),"pro")
            .Replace(Stamp(2,47),recentNow.AddMinutes(offset).ToString("o"));
        var recentText=Meta("openai")+Model("gpt-6-astra")+recentEvent(-181,1)+recentEvent(-180,10)+recentEvent(-61,100)+
            recentEvent(-60,1000)+recentEvent(-11,10000)+recentEvent(-10,100000)+recentEvent(-1,1000000)+recentEvent(1,10000000);
        File.WriteAllText(recentFile,recentText,new UTF8Encoding(false));
        result=LocalUsage.Read(recentRoot,"2026-09-02","2026-09-02",recentNow);
        Check(!result.ContainsKey("interval") && !result.ContainsKey("recent"),"Ordinary daily requests do not compute or return arbitrary fixed windows");
        var ordinaryTotal=Total(result);
        var intervalStart=recentNow.AddMinutes(-10).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",CultureInfo.InvariantCulture);
        var intervalEnd=recentNow.AddMinutes(-1).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",CultureInfo.InvariantCulture);
        result=LocalUsage.Read(recentRoot,"2026-09-02","2026-09-02",recentNow,intervalStart,intervalEnd);
        var interval=(Dictionary<string,object>)result["interval"];
        Check((string)interval["start"]==intervalStart && (string)interval["end"]==intervalEnd && Total((Dictionary<string,object>)interval["local"])==900000,"Arbitrary interval echoes JS ISO endpoints exactly and uses left-open/right-closed event boundaries");
        Check(Total(result)==ordinaryTotal,"Selecting a precise interval does not truncate the independent inclusive day range");DailyMatches(result);
        result=LocalUsage.Read(recentRoot,"2026-09-02","2026-09-02",recentNow,recentNow.AddMinutes(-17).ToString("o"),recentNow.AddMinutes(-2).ToString("o"));
        Check(Total((Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"])==99000,"Nonpreset historical endpoints select only events inside their exact time span");
        result=LocalUsage.Read(recentRoot,"2026-09-02","2026-09-02",recentNow,recentNow.AddMinutes(-182).ToString("o"),recentNow.AddMinutes(-180).ToString("o"));
        Check(Total((Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"])==10,"Local custom intervals can reach earlier than the old three-hour window and across local midnight");
        result=LocalUsage.Read(recentRoot,"2026-09-02","2026-09-02",recentNow,recentNow.AddMinutes(-10).AddMilliseconds(-1).ToString("o"),recentNow.AddMinutes(-1).AddMilliseconds(-1).ToString("o"));
        Check(Total((Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"])==90000,"Subsecond endpoints preserve exact boundary selection without rounding");
        File.WriteAllText(Path.Combine(recentSessions,"copy.jsonl"),recentText,new UTF8Encoding(false));
        result=LocalUsage.Read(recentRoot,"2026-09-01","2026-09-01",recentNow,intervalStart,intervalEnd);
        interval=(Dictionary<string,object>)result["interval"];
        Check(Total((Dictionary<string,object>)interval["local"])==900000,"Interval aggregation uses shared deduplicated entries even when queried dates are historical");
        File.AppendAllText(recentFile,"{\"timestamp\":\""+recentNow.AddMinutes(-2).ToString("o")+"\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",broken}\n",new UTF8Encoding(false));
        result=LocalUsage.Read(recentRoot,"2026-09-01","2026-09-01",recentNow,intervalStart,intervalEnd);
        interval=(Dictionary<string,object>)result["interval"];
        Check((bool)((Dictionary<string,object>)interval["local"])["partial"],"Malformed interval records retain counts and mark partial coverage outside the main date selection");
        result=LocalUsage.Read(empty,"2026-09-01","2026-09-01",recentNow,intervalStart,intervalEnd);
        interval=(Dictionary<string,object>)result["interval"];
        Check(!(bool)((Dictionary<string,object>)interval["local"])["hasLogs"],"No local logs remains explicitly unavailable for a selected interval");
        var preciseRoot=Dir(root,"precise-days");var preciseSessions=Dir(preciseRoot,"sessions");
        var preciseFile=Path.Combine(preciseSessions,"events.jsonl");
        var midnight=new DateTimeOffset(2026,9,2,0,0,0,TimeZoneInfo.Local.GetUtcOffset(new DateTime(2026,9,2)));
        Func<int,long,long,string> preciseEvent=(seconds,cumulativeCount,deltaCount)=>E(2,48,CW(cumulativeCount,0,0,0),CW(deltaCount,0,0,0),"pro")
            .Replace(Stamp(2,48),midnight.AddSeconds(seconds).ToString("o"));
        var preciseText=Meta("openai")+Model("gpt-6-astra")+preciseEvent(-120,10,10)+preciseEvent(-60,30,20)+
            Model("gpt-6.1-sol")+preciseEvent(0,60,30)+preciseEvent(60,100,40)+preciseEvent(120,150,50);
        File.WriteAllText(preciseFile,preciseText,new UTF8Encoding(false));
        result=LocalUsage.Read(preciseRoot,"2026-09-02","2026-09-02",midnight.AddHours(1),midnight.AddSeconds(-90).ToString("o"),midnight.AddSeconds(30).ToString("o"));
        var exact=(Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"];
        Check(Total(exact)==50 && Total(Day(exact,"2026-09-01"))==20 && Total(Day(exact,"2026-09-02"))==30,
            "Cross-midnight partial days include only precise interval events, independent of whole-day summary");DailyMatches(exact);
        Check((string)exact["start"]=="2026-09-01" && (string)exact["end"]=="2026-09-02" && Daily(exact).Count==2,
            "Precise local day labels and sparse buckets cover exactly the selected local dates");
        result=LocalUsage.Read(preciseRoot,"2026-09-02","2026-09-02",midnight.AddHours(1),midnight.AddSeconds(-60).ToString("o"),midnight.AddSeconds(60).ToString("o"));
        exact=(Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"];
        Check(Total(exact)==70 && Daily(exact).Count==1 && (int)exact["eventCount"]==2 && Total(Day(exact,"2026-09-02"))==70,
            "Exact second boundaries exclude the left event, include the right event and never borrow earlier/later day totals");DailyMatches(exact);
        File.AppendAllText(preciseFile,"{\"timestamp\":\""+midnight.AddSeconds(15).ToString("o")+"\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",broken}\n",new UTF8Encoding(false));
        result=LocalUsage.Read(preciseRoot,"2026-09-02","2026-09-02",midnight.AddHours(1),midnight.AddSeconds(-90).ToString("o"),midnight.AddSeconds(30).ToString("o"));
        exact=(Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"];
        Check((bool)exact["partial"] && !(bool)Day(exact,"2026-09-01")["partial"] && (bool)Day(exact,"2026-09-02")["partial"] &&
            IssueCount(exact,"INVALID_TOKEN_EVENT")==1 && IssueCount(Day(exact,"2026-09-02"),"INVALID_TOKEN_EVENT")==1,
            "Dated malformed interval events mark only their precise daily bucket while retaining counts");DailyMatches(exact);
        File.AppendAllText(preciseFile,"{\"timestamp\":\"invalid\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",broken}\n",new UTF8Encoding(false));
        result=LocalUsage.Read(preciseRoot,"2026-09-02","2026-09-02",midnight.AddHours(1),midnight.AddSeconds(-90).ToString("o"),midnight.AddSeconds(30).ToString("o"));
        exact=(Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"];
        Check((bool)Day(exact,"2026-09-01")["partial"] && (bool)Day(exact,"2026-09-02")["partial"] && Total(exact)==50,
            "Undated interval issues remain unknown on every possibly covered selected day, without inventing consumption");DailyMatches(exact);
        result=LocalUsage.Read(empty,"2026-09-02","2026-09-02",midnight.AddHours(1),midnight.AddSeconds(-90).ToString("o"),midnight.AddSeconds(30).ToString("o"));
        exact=(Dictionary<string,object>)((Dictionary<string,object>)result["interval"])["local"];
        Check(Daily(exact).Count==0 && Total(exact)==0 && !(bool)exact["hasLogs"],
            "No interval records keep sparse daily data empty rather than adding confirmed zero-use days");DailyMatches(exact);
        foreach(var pair in new[]{new[]{intervalStart,(string)null},new[]{intervalEnd,intervalStart},new[]{intervalStart,intervalStart},
            new[]{"2026-09-01T12:00:00",intervalEnd},new[]{"2026-02-30T00:00:00Z",intervalEnd},new[]{intervalStart,recentNow.AddSeconds(1).ToString("o")}})
        {
            bool rejected=false;try{LocalUsage.Read(recentRoot,"2026-09-01","2026-09-01",recentNow,pair[0],pair[1]);}catch(ArgumentException){rejected=true;}
            Check(rejected,"Malformed, incomplete, unzoned, reverse, equal or future intervals cannot fall back to fixed windows");
        }
        var quotaRoot = Dir(root,"log-quota"); var quotaSessions = Dir(quotaRoot,"sessions");
        var quotaFile = Path.Combine(quotaSessions,"official.jsonl");
        var quotaCopy = Path.Combine(Dir(quotaRoot,"archived_sessions"),"copy.jsonl");
        var quotaReset = DateTimeOffset.Parse(Stamp(2,59)).ToUnixTimeSeconds();
        Func<int,object,string,string,string> quota = (minute,used,plan,bucket) => Json.Serialize(new {
            type="event_msg", timestamp=Stamp(2,minute), payload=new { type="token_count", info=(object)null,
                rate_limits=new { limit_id=bucket, plan_type=plan, secondary=new { used_percent=used, window_minutes=10080, resets_at=quotaReset } } }
        })+"\n";
        var earliest = quota(10,12.5,"pro","codex");
        File.WriteAllText(quotaFile,Meta("openai")+earliest+quota(14,0,null,"codex")+quota(15,32,"api","codex")+
            quota(16,32,"pro","other")+quota(17,"50","pro","codex")+quota(18,101,"pro","codex")+
            quota(19,20,"pro","codex").Replace(quotaReset.ToString(CultureInfo.InvariantCulture),"1")+quota(30,34,"pro","codex"));
        File.WriteAllText(quotaCopy,Meta("openai")+earliest);
        File.WriteAllText(Path.Combine(quotaSessions,"third-party.jsonl"),Meta("proxy")+quota(20,88,"pro","codex"));
        Func<int,Dictionary<string,object>> quotaInterval = end => (Dictionary<string,object>)LocalUsage.Read(quotaRoot,"2026-09-02","2026-09-02",recentNow.AddDays(1),Stamp(2,10),Stamp(2,end))["interval"];
        var observed = (Dictionary<string,object>)quotaInterval(20)["logQuota"];
        Check((string)observed["firstAt"]==Stamp(2,10).Replace("Z","+00:00") && (string)observed["lastAt"]==Stamp(2,14).Replace("Z","+00:00") && (double)observed["latestUsedPercent"]==0,"Only verified weekly log shapes and exact interval endpoints produce independent observations");
        Check(Total((Dictionary<string,object>)quotaInterval(20)["local"])==0 && !quotaInterval(20).ContainsKey("account"),"Quota-only logs add neither consumption nor account data");
        File.AppendAllText(quotaFile,quota(14,1,"pro","codex"));
        Check(((Dictionary<string,object>)quotaInterval(20)["logQuota"])["latestUsedPercent"]==null,"Conflicting observations at the latest timestamp stay unknown after incremental append");
        File.WriteAllText(quotaFile,Meta("openai")+earliest);
        observed = (Dictionary<string,object>)quotaInterval(20)["logQuota"];
        Check((string)observed["firstAt"]==(string)observed["lastAt"] && (double)observed["latestUsedPercent"]==12.5,"Rewritten files invalidate cached quota observations");
        var outsideQuota = (Dictionary<string,object>)LocalUsage.Read(quotaRoot,"2026-09-02","2026-09-02",recentNow.AddDays(1),Stamp(2,11),Stamp(2,20))["interval"];
        Check(!outsideQuota.ContainsKey("logQuota"),"No in-range log observation remains absent");
        var turnRoot=Dir(root,"turns"); var turnSessions=Dir(turnRoot,"sessions");
        var mainFile=Path.Combine(turnSessions,"main.jsonl");var childFile=Path.Combine(turnSessions,"child.jsonl");
        var mainMeta=Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",id="main-thread",timestamp=Stamp(1,0)}})+"\n";
        var childMeta=Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",id="child-thread",parent_thread_id="main-thread",timestamp=Stamp(1,0),source=new {subagent="review"}}})+"\n";
        var m=C(10,2,1); var sub=C(20,4,2);
        var mainText=mainMeta+Model("gpt-6-astra")+TurnEvent("task_started","root-1","root-1")+E(2,1,m,m,"pro")+TurnRecord("root-1","main-thread","response-1",m)+TurnEvent("task_complete","root-1","root-1");
        var childText=childMeta+Model("gpt-6.1-sol")+TurnEvent("task_started","root-1","child-1")+E(2,2,sub,sub,"pro")+TurnRecord("root-1","child-thread","response-2",sub);
        File.WriteAllText(mainFile,mainText,new UTF8Encoding(false));File.WriteAllText(childFile,childText,new UTF8Encoding(false));
        var turn=Turn(TurnRead(turnRoot,"root-1"));
        Check(Total(turn)==33 && (int)turn["eventCount"]==2 && (string)turn["status"]=="running" && (bool)turn["partial"],"Child work is included and remains running after root completion");
        File.AppendAllText(childFile,TurnEvent("task_complete","root-1","child-1"),new UTF8Encoding(false));
        turn=Turn(TurnRead(turnRoot,"root-1"));
        Check(Total(turn)==33 && (string)turn["status"]=="complete" && !(bool)turn["partial"],"Incremental child completion does not prematurely mark a running root complete");
        var turnArchive=Dir(turnRoot,"archived_sessions");File.WriteAllText(Path.Combine(turnArchive,"copy.jsonl"),mainText,new UTF8Encoding(false));
        turn=Turn(TurnRead(turnRoot,"root-1"));
        Check(Total(turn)==33 && (int)turn["eventCount"]==2 && !(bool)turn["partial"],"Archived copies and usage records never duplicate selected token_count consumption");
        var more=C(5,1,1); var total=C(15,3,2);
        File.AppendAllText(mainFile,TurnEvent("task_started","root-2","root-2")+E(2,3,total,more,"pro")+TurnRecord("root-2","main-thread","response-3",more)+TurnEvent("task_complete","root-2","root-2"),new UTF8Encoding(false));
        var batch=TurnRead(turnRoot,"root-1","root-2");
        var second=Turn(batch,1);
        Check((long)Turn(batch)["lastUsageTicks"]==DateTimeOffset.Parse(Stamp(2,2)).UtcTicks &&
            (long)second["firstUsageTicks"]==DateTimeOffset.Parse(Stamp(2,3)).UtcTicks,
            "A batched turn query preserves the separate usage boundaries of each root");
        Check(Total(second)==6 && !(bool)second["partial"] && (string)second["status"]=="complete","Incremental scan keeps separate root turn attribution");
        var grandchildFile=Path.Combine(turnSessions,"grandchild.jsonl");
        var grandchildMeta=childMeta.Replace("child-thread","grandchild-thread").Replace("main-thread","child-thread");
        File.WriteAllText(grandchildFile,grandchildMeta+Model("gpt-6.1-sol")+TimedTurnEvent("task_started","root-1","grandchild-1",1)+E(2,2,more,more,"pro")+
            TurnRecord("root-1","grandchild-thread","response-grandchild",more)+TimedTurnEvent("task_complete","root-1","grandchild-1",3),new UTF8Encoding(false));
        var forkFile=Path.Combine(turnSessions,"fork.jsonl");
        var forkMeta=Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",id="branch-thread",parent_thread_id="main-thread",timestamp=Stamp(1,0)}})+"\n";
        File.WriteAllText(forkFile,forkMeta+Model("gpt-6-astra")+TurnEvent("task_started","branch-root","branch-root")+E(2,2,m,m,"pro")+
            TurnRecord("branch-root","branch-thread","response-branch",m)+TurnEvent("task_complete","branch-root","branch-root"),new UTF8Encoding(false));
        var conversation=ConversationRead(turnRoot,"root-2");
        Check(Total(conversation)==45 && (int)conversation["eventCount"]==4 && !(bool)conversation["partial"],
            "Cumulative totals include all owned roots and linked nested workers, deduplicate archive copies and exclude independent branches");
        Check(ConversationRead(turnRoot,"root-1","branch-root")==null && ConversationRead(turnRoot,"root-2","missing")==null,
            "Mixed or unverified conversation anchors are unavailable");
        File.AppendAllText(forkFile,TurnEvent("task_started","root-1","root-1"),new UTF8Encoding(false));
        Check(ConversationRead(turnRoot,"root-1")==null,"Two claimed conversation owners cannot resolve the anchor");
        conversation=ConversationRead(turnRoot,"root-2");
        Check(Total(conversation)==6 && (bool)conversation["partial"],"Ambiguous historical roots are omitted and reported as incomplete");
        File.Delete(forkFile);File.Delete(grandchildFile);
        Check((string)Turn(TurnRead(turnRoot,"missing"))["status"]=="unavailable","Missing turn is unavailable instead of a claimed zero");
        File.AppendAllText(mainFile,TurnEvent("task_started","root-3","root-3")+E(2,4,C(20,4,3),more,"pro")+TurnEvent("task_complete","root-3","root-3"),new UTF8Encoding(false));
        Check((bool)Turn(TurnRead(turnRoot,"root-3"))["partial"],"Missing cross-check usage record is partial");
        var oldTotal=Total(Read(turnRoot));
        File.AppendAllText(mainFile,Json.Serialize(new {type="token_usage_record",payload=new {root_turn_id="root-3",thread_id="main-thread",response_id="bad",usage=(object)null}})+"\n",new UTF8Encoding(false));
        Check(Total(Read(turnRoot))==oldTotal && IssueCount(Read(turnRoot),"INVALID_TOKEN_EVENT")==0,"Turn-only malformed records do not alter existing LocalUsage statistics");
        Check(IssueCount(Turn(TurnRead(turnRoot,"root-3")),"INVALID_TOKEN_EVENT")==1,"Turn-only malformed record remains visible in its turn");
        var root4Prefix=TimedTurnEvent("task_started","root-4","root-4",5)+E(2,5,C(25,5,4),more,"pro")+TurnRecord("root-4","main-thread","response-4",more);
        File.WriteAllText(Path.Combine(turnArchive,"stale-main.jsonl"),File.ReadAllText(mainFile)+root4Prefix,new UTF8Encoding(false));
        File.AppendAllText(mainFile,root4Prefix+TimedTurnEvent("turn_aborted","root-4","root-4",6),new UTF8Encoding(false));
        File.AppendAllText(childFile,TimedTurnEvent("task_started","root-4","child-2",5),new UTF8Encoding(false));
        var aborted=Turn(TurnRead(turnRoot,"root-4"));
        Check((string)aborted["status"]=="running" && (bool)aborted["partial"],"An aborted root still waits for a running child");
        File.AppendAllText(childFile,TimedTurnEvent("turn_aborted","root-4","child-2",7),new UTF8Encoding(false));
        aborted=Turn(TurnRead(turnRoot,"root-4"));
        Check((string)aborted["status"]=="complete" && (bool)aborted["partial"],"A stale archived start cannot keep an aborted root running");
        var root5Prefix=TimedTurnEvent("task_started","root-5","root-5",8)+E(2,8,C(30,6,5),more,"pro")+TurnRecord("root-5","main-thread","response-5",more)+TimedTurnEvent("task_complete","root-5","root-5",9);
        File.WriteAllText(Path.Combine(turnArchive,"completed-main.jsonl"),File.ReadAllText(mainFile)+root5Prefix,new UTF8Encoding(false));
        File.AppendAllText(mainFile,root5Prefix+TimedTurnEvent("task_started","root-5","root-5",10),new UTF8Encoding(false));
        var restarted=Turn(TurnRead(turnRoot,"root-5"));
        Check((string)restarted["status"]=="running" && (bool)restarted["partial"],"A newer start remains active even if an older archive completed the same operation");
        File.AppendAllText(mainFile,TimedTurnEvent("task_complete","root-5","root-5",11),new UTF8Encoding(false));
        Check((string)Turn(TurnRead(turnRoot,"root-5"))["status"]=="complete","A later finish ends the restarted operation");
        var root6Prefix=TimedTurnEvent("task_started","root-6","root-6",12)+E(2,12,C(35,7,6),more,"pro")+TurnRecord("root-6","main-thread","response-6",more);
        File.WriteAllText(Path.Combine(turnArchive,"ambiguous-main.jsonl"),File.ReadAllText(mainFile)+root6Prefix,new UTF8Encoding(false));
        File.AppendAllText(mainFile,root6Prefix+TimedTurnEvent("task_complete","root-6","root-6",12),new UTF8Encoding(false));
        var ambiguous=Turn(TurnRead(turnRoot,"root-6"));
        Check((string)ambiguous["status"]=="running" && (bool)ambiguous["partial"],"Equal timestamps in conflicting copies remain conservatively unresolved");
        var root7Prefix=UnstampedTurnEvent("task_started","root-7","root-7")+E(2,14,C(40,8,7),more,"pro")+TurnRecord("root-7","main-thread","response-7",more);
        File.WriteAllText(Path.Combine(turnArchive,"unstamped-main.jsonl"),File.ReadAllText(mainFile)+root7Prefix,new UTF8Encoding(false));
        File.AppendAllText(mainFile,root7Prefix+TimedTurnEvent("task_complete","root-7","root-7",15),new UTF8Encoding(false));
        var unstamped=Turn(TurnRead(turnRoot,"root-7"));
        Check((string)unstamped["status"]=="running" && (bool)unstamped["partial"],"A copy without a reliable start time cannot be declared finished");
        var root8Prefix=TimedTurnEvent("task_started","root-8","root-8",16)+E(2,16,C(45,9,8),more,"pro")+TurnRecord("root-8","main-thread","response-8",more);
        File.WriteAllText(Path.Combine(turnArchive,"stale-finished-main.jsonl"),File.ReadAllText(mainFile)+root8Prefix,new UTF8Encoding(false));
        File.AppendAllText(mainFile,root8Prefix+TimedTurnEvent("task_complete","root-8","root-8",17),new UTF8Encoding(false));
        var finished=Turn(TurnRead(turnRoot,"root-8"));
        Check((string)finished["status"]=="complete" && !(bool)finished["partial"],"A strictly later completion resolves a stale archived start");
        foreach(var invalid in new[]{new string[0],new[]{"bad/id"},new[]{"duplicate","duplicate"},Enumerable.Range(0,51).Select(x=>"turn-"+x).ToArray()}) {
            bool rejected=false;try{TurnRead(turnRoot,invalid);}catch(ArgumentException){rejected=true;}Check(rejected,"Invalid turn request rejected");
            rejected=false;try{ConversationRead(turnRoot,invalid);}catch(ArgumentException){rejected=true;}Check(rejected,"Invalid conversation anchors rejected");
        }
        var beforeRestart=Json.Serialize(TurnRead(turnRoot,"root-7","root-8"));
        var beforeConversation=Json.Serialize(ConversationRead(turnRoot,"root-8"));
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        localType.GetField("Root",flags).SetValue(null,null);
        Check(Json.Serialize(TurnRead(turnRoot,"root-7","root-8"))==beforeRestart &&
            Json.Serialize(ConversationRead(turnRoot,"root-8"))==beforeConversation,"Index preserves turn records, activity and ownership across restart");
        TestLeafPairSupplementalProfiles(Dir(root,"leafpair-home"),localType,flags);
        TestServiceTiersAndSubagentMetadata(Dir(root,"service-tiers"),localType,flags);
        var packedRoot=Dir(root,"compressed-sessions");
        var packedPath=Path.Combine(Dir(packedRoot,"archived_sessions"),"session.jsonl.zst");
        var packedText=Meta("openai")+Model("gpt-6.3-astra")+new string(' ',65515)+"\n"+E(2,7,C(500,45,7),C(500,45,7),"pro");
        var raw=Encoding.UTF8.GetBytes(packedText);
        // Single-segment Zstandard frame, one uncompressed final block.
        var frame=new byte[]{0x28,0xb5,0x2f,0xfd,0xa0}.Concat(BitConverter.GetBytes(raw.Length))
            .Concat(BitConverter.GetBytes((raw.Length<<3)|1).Take(3)).Concat(raw).ToArray();
        File.WriteAllBytes(packedPath,frame);
        Check(Total(Read(packedRoot))==507,"Zstd session across a buffer boundary");
        var packedVersion=(long)version.GetValue(null);
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        localType.GetField("Root",flags).SetValue(null,null);
        Check(Total(Read(packedRoot))==507 && (long)version.GetValue(null)==packedVersion,"Zstd persisted index reload without rescanning");
        var plainPath=Path.Combine(Dir(packedRoot,"sessions"),"session.jsonl");
        File.WriteAllBytes(plainPath,raw);
        Check(Total(Read(packedRoot))==507,"Temporary plaintext/archive overlap counts once");
        File.Delete(plainPath);
        File.WriteAllBytes(packedPath,frame.Take(frame.Length-1).ToArray());
        Check(!LocalUsage.Prewarm(packedRoot),"Truncated archive cannot certify scan");
        File.WriteAllBytes(packedPath,raw);
        Check(!LocalUsage.Prewarm(packedRoot),"Plaintext with archive extension rejected");
        File.WriteAllBytes(packedPath,frame);
        Check(LocalUsage.Prewarm(packedRoot) && Total(Read(packedRoot))==507,"Archive recovers after replacement");
        var coldRoot=Dir(root,"cold-history");
        var coldPath=Path.Combine(Dir(coldRoot,"archived_sessions"),"cold.jsonl.zst");
        var coldData=Encoding.UTF8.GetBytes(packedText.Replace("2026-09-","2022-09-"));
        File.WriteAllBytes(coldPath,frame.Take(frame.Length-raw.Length).Concat(coldData).ToArray());
        var coldKey=AccountFingerprint("synthetic-account-a");
        var today=DateTimeOffset.Now.ToString("yyyy-MM-dd");
        Func<bool> isCold=()=>{
            var logs=(System.Collections.IDictionary)localType.GetField("Logs",flags).GetValue(null);
            var log=logs[coldPath];
            return log.GetType().GetField("ColdFrame").GetValue(log)!=null;
        };
        var recent=LocalUsage.Read(coldRoot,today,today,DateTimeOffset.Now,accountKey:coldKey);
        Check(Total(recent)==0 && isCold(),"Old unowned archive stays packed on a recent query");
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        LocalUsage.ReadSyncBuckets(coldRoot,DateTimeOffset.Now,coldKey);
        Check(isCold(),"Reload and sync keep unrelated cold history compact");
        var old=LocalUsage.Read(coldRoot,"2022-09-01","2022-09-03",DateTimeOffset.Now,accountKey:coldKey);
        Check(!isCold() && IssueCount(old,"ACCOUNT_UNCONFIRMED")==1,"Historical account query restores the exact missing event");
        Check(Total(Read(coldRoot,"2022-09-01","2022-09-03"))==507,"Historical unfiltered usage survives compact reload");
        var proofData=Encoding.UTF8.GetBytes((Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",id="legacy"}})+"\n"+
            Model("gpt-6.3-astra")+TurnEvent("task_started","active","active")+E(2,7,C(500,45,7),C(500,45,7),"pro")).Replace("2026-09-","2022-09-"));
        File.WriteAllBytes(coldPath,frame.Take(5).Concat(BitConverter.GetBytes(proofData.Length))
            .Concat(BitConverter.GetBytes((proofData.Length<<3)|1).Take(3)).Concat(proofData).ToArray());
        LocalUsage.ReadSyncBuckets(coldRoot,DateTimeOffset.Now,coldKey);
        Check(isCold(),"Replacement archive with no owner remains compact");
        File.WriteAllText(Path.Combine(Dir(coldRoot,"sessions"),"proof.jsonl"),Json.Serialize(new {type="session_meta",payload=new {
            model_provider="openai",id="guardian",parent_thread_id="legacy",creator_account_id="synthetic-account-a",
            source=new {subagent="guardian"}}})+"\n"+TurnEvent("task_started","active","child-action"));
        LocalUsage.ReadSyncBuckets(coldRoot,DateTimeOffset.Now,coldKey);
        Check(!isCold(),"A newly proven thread restores the compressed parent");
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        LocalUsage.ReadSyncBuckets(coldRoot,DateTimeOffset.Now,coldKey);
        Check(!isCold() && Total(LocalUsage.Read(coldRoot,"2022-09-01","2022-09-03",DateTimeOffset.Now,accountKey:coldKey))==507,
            "Reload restores already proven archives without waiting for another write");
        Action compact=()=>localType.GetMethod("CompactLogs",flags).Invoke(null,null);
        compact();
        Check(isCold() && Total(LocalUsage.Read(coldRoot,"2022-09-01","2022-09-03",DateTimeOffset.Now,accountKey:coldKey))==507,
            "Burst compaction preserves resolved legacy proof and its child");
        var burstRoot=Dir(root,"compact-bursts");
        var burstFile=Path.Combine(Dir(burstRoot,"sessions"),"burst.jsonl");
        File.WriteAllText(burstFile,Meta("openai")+Model("gpt-6.3-astra")+E(2,7,C(500,45,7),C(500,45,7),"pro"));
        var firstBurst=Read(burstRoot);
        compact();
        Check(Total(Read(burstRoot))==Total(firstBurst),"Rehydrate an unsaved summary from memory");
        compact();
        File.AppendAllText(burstFile,E(2,8,C(505,45,9),C(5,0,2),"pro"));
        Check(Total(Read(burstRoot))==514,"An append invalidates the compact frame");
        compact();
        Check(Total(Read(burstRoot))==514,"Reuse the refreshed frame without rereading source history");
        compact();
        localType.GetMethod("SaveIndex",flags).Invoke(null,null);
        LocalUsage.ReleaseIdle();
        Check(Total(Read(burstRoot))==514,"Durable checkpoint of dormant logs includes latest append");
        compact();
        File.WriteAllText(burstFile,Meta("openai")+E(2,8,C(20,0,2),C(20,0,2),"pro"));
        Check(Total(Read(burstRoot))==22,"File replacement invalidates a dormant summary");
        TestCrossPageBaselineBounds(Dir(root,"cross-page-baseline-bounds"));
        BenchmarkConversation(Dir(root,"conversation-benchmark"));
        Console.WriteLine("Local usage regressions: {0} checks passed.",checks);
    }
    private static void TestCrossPageBaselineBounds(string root)
    {
        var sessions=Dir(root,"sessions");
        var acct=AccountFingerprint("acct-baseline-bounds");
        var now=new DateTimeOffset(2026,12,22,20,0,0,TimeSpan.Zero);
        Func<DateTimeOffset,Dictionary<string,object>,Dictionary<string,object>,string,string> ev=(at,total,last,plan)=>
            Json.Serialize(new {type="event_msg",timestamp=at.ToString("o"),payload=new {type="token_count",
                info=new {total_token_usage=total,last_token_usage=last},rate_limits=new {plan_type=plan}}})+"\n";
        Func<string,string,string,DateTimeOffset,bool,string> meta=(thread,session,creator,at,scoped)=>{
            var payload=new Dictionary<string,object> {
                {"model_provider","openai"},{"id",thread},{"session_id",session},{"account_scoped",scoped},
                {"timestamp",at.ToString("o")}
            };
            if (creator!=null) payload["creator_account_id"]=creator;
            return Json.Serialize(new {type="session_meta",payload=payload})+"\n";
        };
        Action clear=()=>{ foreach (var f in Directory.GetFiles(sessions)) File.Delete(f); };
        Func<string,Dictionary<string,object>> sync=key=>LocalUsage.ReadSyncBuckets(root,now,key);
        Func<Dictionary<string,object>,long[]> slotsOf=res=>res.ContainsKey("gapSlots") ? (long[])res["gapSlots"] : new long[0];

        var t0=new DateTimeOffset(2026,12,22,19,0,0,TimeSpan.Zero);
        var t10=new DateTimeOffset(2026,12,22,19,10,0,TimeSpan.Zero);
        var t13=new DateTimeOffset(2026,12,22,19,13,0,TimeSpan.Zero);
        var t16=new DateTimeOffset(2026,12,22,19,16,0,TimeSpan.Zero);
        var pageA=Path.Combine(sessions,"page-a.jsonl");
        var pageMid=Path.Combine(sessions,"page-mid.jsonl");
        var pageB=Path.Combine(sessions,"page-b.jsonl");
        var pageC=Path.Combine(sessions,"page-c.jsonl");

        // Unknown start covers every earlier day and the last day through the event slot.
        var prefix=Enumerable.Range(0,19*12+4).Select(i=>t0.AddHours(-19).AddMinutes(5*i).ToUnixTimeSeconds()).ToArray();
        // 1. Unbounded BASELINE_MISSING must still cover all 91 UTC dates,
        // even when session_meta timestamp and task_started occur on the same day.
        var tailContent=meta("th-1","sess-1","acct-baseline-bounds",t0,true)+
            Json.Serialize(new {type="event_msg",timestamp=t0.AddMinutes(5).ToString("o"),payload=new {type="task_started",root_turn_id="rt1",turn_id="rt1"}})+"\n"+
            Model("gpt-6.3-astra")+ev(t16,C(1000,200,50),C(100,20,10),"pro");
        File.WriteAllText(pageB,tailContent,new UTF8Encoding(false));
        var unboundedSync=sync(acct);
        Check(((string[])unboundedSync["partialDays"]).Length==91 && slotsOf(unboundedSync).SequenceEqual(prefix),
            "Unbounded BASELINE_MISSING without predecessor stays conservative across all 91 UTC days");

        // 2. Reliable non-overlapping predecessor on same account/thread/session proves Since lower bound
        // without fabricating missing intermediate tokens.
        var headContent=meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t10,C(500,100,20),C(500,100,20),"pro");
        File.WriteAllText(pageA,headContent,new UTF8Encoding(false));
        var boundedRead=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
        Check(Total(boundedRead)==630 && IssueCount(boundedRead,"BASELINE_MISSING")==1 &&
            !(bool)LocalUsage.Read(root,"2026-12-21","2026-12-21",now,timeZone:"UTC",accountKey:acct)["partial"] &&
            (bool)LocalUsage.Read(root,"2026-12-22","2026-12-22",now,timeZone:"UTC",accountKey:acct)["partial"],
            "Cross-page predecessor bounds BASELINE_MISSING without fabricating missing tokens");
        var beforeRange=LocalUsage.Read(root,"2026-12-22","2026-12-22",now,t0.ToString("o"),t10.ToString("o"),timeZone:"UTC",accountKey:acct);
        var insideRange=LocalUsage.Read(root,"2026-12-22","2026-12-22",now,t10.ToString("o"),t16.ToString("o"),timeZone:"UTC",accountKey:acct);
        var afterRange=LocalUsage.Read(root,"2026-12-22","2026-12-22",now,t16.ToString("o"),t16.AddMinutes(4).ToString("o"),timeZone:"UTC",accountKey:acct);
        Check(!(bool)((Dictionary<string,object>)((Dictionary<string,object>)beforeRange["interval"])["local"])["partial"] &&
            (bool)((Dictionary<string,object>)((Dictionary<string,object>)insideRange["interval"])["local"])["partial"] &&
            !(bool)((Dictionary<string,object>)((Dictionary<string,object>)afterRange["interval"])["local"])["partial"],
            "Bounded BASELINE_MISSING marks only overlapping intervals partial");
        var boundedSync=sync(acct);
        var expectedSlots=new[]{t10.ToUnixTimeSeconds(),new DateTimeOffset(2026,12,22,19,15,0,TimeSpan.Zero).ToUnixTimeSeconds()};
        Check(((string[])boundedSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(boundedSync).SequenceEqual(expectedSlots),
            "Sync publishes localized UTC 5-minute gapSlots and partialDays for bounded BASELINE_MISSING");

        // Event keys omit the session. Neither page order may hide an unbounded copy.
        var unrelated=tailContent.Replace("sess-1","other-session");
        foreach (bool swap in new[]{false,true})
        {
            File.WriteAllText(pageB,swap ? unrelated : tailContent,new UTF8Encoding(false));
            File.WriteAllText(pageC,swap ? tailContent : unrelated,new UTF8Encoding(false));
            var duplicates=sync(acct);
            var local=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
            Check(((string[])duplicates["partialDays"]).Length==91 && slotsOf(duplicates).SequenceEqual(prefix) &&
                Total(local)==630 && IssueCount(local,"BASELINE_MISSING")==1 &&
                ((List<Dictionary<string,object>>)local["daily"]).Count==2,
                "An unbounded duplicate overrides a bounded one without double-counting the response");
        }
        File.Delete(pageC);

        // 3. Missing last_token_usage with strictly positive consistent growth also proves Since without fabricating usage.
        File.WriteAllText(pageB,meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t16,C(1000,200,50),null,"pro"),new UTF8Encoding(false));
        var missingLastRead=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
        var missingLastSync=sync(acct);
        Check(Total(missingLastRead)==520 && IssueCount(missingLastRead,"BASELINE_MISSING")==1 &&
            ((string[])missingLastSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(missingLastSync).SequenceEqual(expectedSlots),
            "Missing last_token_usage with monotonic predecessor bounds gapSlots without inventing usage");

        // 4. Late exact predecessor recovers baseline completely; removal reverts cleanly.
        File.WriteAllText(pageB,tailContent,new UTF8Encoding(false));
        File.WriteAllText(pageMid,meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t13,C(900,180,40),C(400,80,20),"pro"),new UTF8Encoding(false));
        var exactRead=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
        var exactSync=sync(acct);
        Check(Total(exactRead)==1050 && !(bool)exactRead["partial"] && IssueCount(exactRead,"BASELINE_MISSING")==0 &&
            ((string[])exactSync["partialDays"]).Length==0 && !exactSync.ContainsKey("gapSlots"),
            "Late exact predecessor resolves BASELINE_MISSING completely across pages");
        File.Delete(pageMid);
        var revertedSync=sync(acct);
        Check(((string[])revertedSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(revertedSync).SequenceEqual(expectedSlots),
            "Removing middle page reverts to bounded predecessor gap");
        File.Delete(pageA);
        var fullyReverted=sync(acct);
        Check(((string[])fullyReverted["partialDays"]).Length==91 && slotsOf(fullyReverted).SequenceEqual(prefix),
            "Removing predecessor withdraws Since and reverts to conservative 91-day veto");

        // 5. Reset, drop, vector inconsistency, conflict, branching, or identity mismatch must reject Since.
        var badPredecessors=new[] {
            // Reset before issue.At
            meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
                ev(t10.AddMinutes(-5),C(900,180,40),C(900,180,40),"pro")+ev(t10,C(500,100,20),C(500,100,20),"pro"),
            // Counter drop (prior > first)
            meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
                ev(t10,C(1200,200,60),C(1200,200,60),"pro"),
            // Output exceeds expected baseline output (45 > 40)
            meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
                ev(t10,C(500,100,45),C(500,100,45),"pro"),
            // A longer page drops below the sparse reading's counters after its timestamp.
            meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
                ev(t10,C(500,100,20),C(500,100,20),"pro")+ev(t16.AddMinutes(1),C(600,120,25),C(100,20,5),"pro"),
            // Conflict at exact issue.At
            meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
                ev(t10,C(500,100,20),C(500,100,20),"pro")+ev(t16,C(950,190,45),C(450,90,25),"pro"),
            // Different account / session / thread
            meta("th-1","sess-1","other-account",t0,true)+Model("gpt-6.3-astra")+ev(t10,C(500,100,20),C(500,100,20),"pro"),
            meta("th-1","other-sess","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+ev(t10,C(500,100,20),C(500,100,20),"pro"),
            meta("other-th","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+ev(t10,C(500,100,20),C(500,100,20),"pro"),
        };
        foreach (var bad in badPredecessors)
        {
            clear();
            File.WriteAllText(pageA,bad,new UTF8Encoding(false));
            File.WriteAllText(pageB,tailContent,new UTF8Encoding(false));
            var s=sync(acct);
            Check(((string[])s["partialDays"]).Length==91 && slotsOf(s).SequenceEqual(prefix),
                "Reset, vector mismatch, branching, conflict or mismatched identity must not bound BASELINE_MISSING");
        }
        // Uncached input regression: P=(800,750,20) uncached=50, B=(900,880,40) uncached=20
        clear();
        File.WriteAllText(pageA,meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t10,C(800,750,20),C(800,750,20),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageB,meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t16,C(1000,900,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        var uncachedBad=sync(acct);
        Check(((string[])uncachedBad["partialDays"]).Length==91 && slotsOf(uncachedBad).SequenceEqual(prefix),
            "Uncached input regression between predecessor and expected baseline must stay conservative");
        // Equal-time conflict across two earlier pages
        clear();
        File.WriteAllText(pageA,headContent,new UTF8Encoding(false));
        File.WriteAllText(pageC,meta("th-1","sess-1","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t10,C(550,100,20),C(550,100,20),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageB,tailContent,new UTF8Encoding(false));
        var eqConflict=sync(acct);
        Check(((string[])eqConflict["partialDays"]).Length==91 && slotsOf(eqConflict).SequenceEqual(prefix),
            "Equal-time conflicting predecessors must not bound BASELINE_MISSING");
        // Unverifiable account_scoped:false pages in local-only mode must not match each other
        clear();
        File.WriteAllText(pageA,meta("th-1","sess-1",null,t0,false)+Model("gpt-6.3-astra")+
            ev(t10,C(500,100,20),C(500,100,20),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageB,meta("th-1","sess-1",null,t0,false)+Model("gpt-6.3-astra")+
            ev(t16,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        var unscopedSync=sync(null);
        Check(((string[])unscopedSync["partialDays"]).Length==91 && slotsOf(unscopedSync).SequenceEqual(prefix),
            "Unverified account_scoped:false pages must not match each other across pages");

        // 6. Cross-UTC-midnight gapSlots, single-event coexistence, and same-day whole-day gap precedence.
        clear();
        var dec21Late=new DateTimeOffset(2026,12,21,23,52,0,TimeSpan.Zero);
        var dec22Early=new DateTimeOffset(2026,12,22,0,8,0,TimeSpan.Zero);
        File.WriteAllText(pageA,meta("th-m","sess-m","acct-baseline-bounds",dec21Late.AddMinutes(-5),true)+Model("gpt-6.3-astra")+
            ev(dec21Late,C(500,100,20),C(500,100,20),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageB,meta("th-m","sess-m","acct-baseline-bounds",dec21Late.AddMinutes(-5),true)+Model("gpt-6.3-astra")+
            ev(dec22Early,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        var midnightSync=sync(acct);
        var midnightSlots=new[]{
            new DateTimeOffset(2026,12,21,23,50,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,12,21,23,55,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,12,22,0,0,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,12,22,0,5,0,TimeSpan.Zero).ToUnixTimeSeconds()
        };
        Check(((string[])midnightSync["partialDays"]).SequenceEqual(new[]{"2026-12-21","2026-12-22"}) &&
            slotsOf(midnightSync).SequenceEqual(midnightSlots),
            "Cross-UTC-midnight bounded BASELINE_MISSING emits all intersecting 5-minute UTC gapSlots");
        // Single-event SOURCE_UNCONFIRMED on 12/22 coexists in gapSlots; INVALID_TOKEN_EVENT on 12/21 forces whole-day precedence on 12/21 only.
        var dec22Source=new DateTimeOffset(2026,12,22,0,22,0,TimeSpan.Zero);
        File.WriteAllText(pageC,meta("th-other","sess-other","acct-baseline-bounds",dec21Late,true)+Model("gpt-6.3-astra")+
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-21T10:00:00Z\",\"payload\":{\"type\":\"token_count\",\"info\":{}}}\n"+
            ev(dec22Source,C(50,0,5),C(50,0,5),null),new UTF8Encoding(false));
        var mixedDaySync=sync(acct);
        var expectedDec22Only=new[]{
            new DateTimeOffset(2026,12,22,0,0,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,12,22,0,5,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,12,22,0,20,0,TimeSpan.Zero).ToUnixTimeSeconds()
        };
        Check(((string[])mixedDaySync["partialDays"]).SequenceEqual(new[]{"2026-12-21","2026-12-22"}) &&
            slotsOf(mixedDaySync).SequenceEqual(expectedDec22Only),
            "Whole-day gap on 2026-12-21 takes precedence while 2026-12-22 preserves localized gapSlots");
        // Catch-up protects the whole measured interval, including the slot before its final event.
        File.AppendAllText(pageC,ev(dec22Source.AddMinutes(8),C(250,0,25),C(10,0,1),null),new UTF8Encoding(false));
        var catchUpSourceSync=sync(acct);
        Check(((string[])catchUpSourceSync["partialDays"]).SequenceEqual(new[]{"2026-12-21","2026-12-22"}) &&
            slotsOf(catchUpSourceSync).SequenceEqual(expectedDec22Only.Concat(new[]{dec22Source.AddMinutes(3).ToUnixTimeSeconds(),
                dec22Source.AddMinutes(8).ToUnixTimeSeconds()})),
            "Catch-up SOURCE_UNCONFIRMED preserves every affected slot without vetoing the rest of the day");

        // Two copies of the same unresolved reading can have different counters
        // before them. The earlier possible start must survive either file order.
        var endOfGap=dec22Source.AddMinutes(8);
        Func<DateTimeOffset,int,string> copy=(at,n)=>meta("dup","dup","acct-baseline-bounds",dec21Late,true)+
            Model("gpt-6.3-astra")+ev(at,C(n,0,5),C(n,0,5),"pro")+ev(endOfGap,C(250,0,25),C(10,0,1),null);
        foreach (bool swap in new[]{false,true})
        {
            clear();
            File.WriteAllText(swap?pageA:pageB,copy(dec22Source,50),new UTF8Encoding(false));
            File.WriteAllText(swap?pageB:pageA,copy(dec22Early,30),new UTF8Encoding(false));
            var union=sync(acct);
            Check(slotsOf(union).SequenceEqual(Enumerable.Range(0,6).Select(i=>endOfGap.AddMinutes(-5*i).ToUnixTimeSeconds()).Reverse()),
                "Duplicate unconfirmed deltas must protect the union of possible slots in either order");
        }

        // 7. Overlap protection preserved and emits bounded gapSlots; window clamping respects 90-day syncStart.
        clear();
        File.WriteAllText(pageA,meta("th-ov","sess-ov","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t10.AddMinutes(-2),C(800,0,0),C(800,0,0),"pro")+ev(t10,C(810,0,0),C(10,0,0),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageB,meta("th-ov","sess-ov","acct-baseline-bounds",t0,true)+Model("gpt-6.3-astra")+
            ev(t16,C(850,0,0),C(50,0,0),"pro")+ev(t16.AddMinutes(2),C(900,0,0),C(50,0,0),"pro"),new UTF8Encoding(false));
        var overlapRead=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
        var overlapSync=sync(acct);
        Check(Total(overlapRead)==860 && ((string[])overlapSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(overlapSync).SequenceEqual(expectedSlots),
            "Overlapping cross-page response stays withheld and emits bounded gapSlots");

        clear();
        var oldBeforeWindow=new DateTimeOffset(2026,9,20,12,0,0,TimeSpan.Zero);
        var justInsideWindow=new DateTimeOffset(2026,9,23,20,6,0,TimeSpan.Zero);
        File.WriteAllText(pageA,meta("th-win","sess-win","acct-baseline-bounds",oldBeforeWindow,true)+Model("gpt-6.3-astra")+
            ev(oldBeforeWindow,C(500,100,20),C(500,100,20),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageB,meta("th-win","sess-win","acct-baseline-bounds",oldBeforeWindow,true)+Model("gpt-6.3-astra")+
            ev(justInsideWindow,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        var clampedSync=sync(acct);
        var expectedClamped=new[]{
            new DateTimeOffset(2026,9,23,20,0,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,9,23,20,5,0,TimeSpan.Zero).ToUnixTimeSeconds()
        };
        Check(((string[])clampedSync["partialDays"]).SequenceEqual(new[]{"2026-09-23"}) &&
            slotsOf(clampedSync).SequenceEqual(expectedClamped),
            "Bounded BASELINE_MISSING gapSlots are clamped to the 90-day sync window");

        // 8. Verifiable boundary evidence: exact token_usage_record prefix reconciliation and verified 0/0/0 zero-point.
        Func<DateTimeOffset,string,string,string,object,string> usageRec=(at,threadId,rootTurn,respId,usage)=>
            Json.Serialize(new {type="token_usage_record",timestamp=at.ToString("o"),payload=new {
                thread_id=threadId,root_turn_id=rootTurn,response_id=respId,model="gpt-6.3-astra",usage=usage}})+"\n";
        var t08=new DateTimeOffset(2026,12,22,19,8,15,TimeSpan.FromHours(8)); // 11:08:15Z -> 11:05 slot
        var t12=new DateTimeOffset(2026,12,22,19,12,0,TimeSpan.FromHours(8)); // 11:12:00Z -> 11:10 slot
        var t16b=new DateTimeOffset(2026,12,22,19,16,20,TimeSpan.FromHours(8)).AddMilliseconds(785); // 11:16:20.785Z -> 11:15 slot
        var threeSlots=new[]{
            new DateTimeOffset(2026,12,22,11,5,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,12,22,11,10,0,TimeSpan.Zero).ToUnixTimeSeconds(),
            new DateTimeOffset(2026,12,22,11,15,0,TimeSpan.Zero).ToUnixTimeSeconds()
        };
        // 8a. Single file with exact token_usage_record prefix (r1+r2+r3 == total, r3 paired with last):
        // narrows gap to [19:08:15, 19:16:20.785] = 19:05/10/15 three slots only, counts r3 once without forging r1+r2.
        clear();
        var recPage=meta("th-rec","sess-rec","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-rec",turn_id="rt-rec"}})+"\n"+
            usageRec(t08,"th-rec","rt-rec","resp-1",C(500,100,20))+
            usageRec(t12,"th-rec","rt-rec","resp-2",C(400,80,20))+
            usageRec(t16b.AddMilliseconds(-200),"th-rec","rt-rec","resp-3",C(100,20,10))+
            ev(t16b,C(1000,200,50),C(100,20,10),"pro");
        File.WriteAllText(pageB,recPage,new UTF8Encoding(false));
        var recSync=sync(acct);
        var recLocal=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
        Check(((string[])recSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(recSync).SequenceEqual(threeSlots) &&
            Total(recLocal)==110 && IssueCount(recLocal,"BASELINE_MISSING")==1,
            "Exact token_usage_record prefix bounds BASELINE_MISSING to 19:05/10/15 and counts final response once");
        var recGapInfo=recSync.ContainsKey("gapInfo") ? recSync["gapInfo"] as Dictionary<string,object> : null;
        Check(recGapInfo!=null && recGapInfo.ContainsKey("ranges") && !recGapInfo.ContainsKey("openUntil"),
            "Structured gapInfo encodes bounded token_usage_record prefix as a bounded range");

        foreach (var invalid in new[] {
            recPage.Replace(usageRec(t08,"th-rec","rt-rec","resp-1",C(500,100,20)),usageRec(t08,"th-rec","other-turn","resp-1",C(500,100,20))),
            recPage.Replace(t12.ToString("o"),t16b.AddMilliseconds(-100).ToString("o")),
            recPage.Replace(usageRec(t16b.AddMilliseconds(-200),"th-rec","rt-rec","resp-3",C(100,20,10)),String.Empty),
            recPage.Replace(usageRec(t12,"th-rec","rt-rec","resp-2",C(400,80,20)),usageRec(t12,"th-rec","rt-rec","resp-1",C(400,80,20)))
        }) {
            File.WriteAllText(pageB,invalid,new UTF8Encoding(false));
            Check(((string[])sync(acct)["partialDays"]).Length==91,
                "Root mismatch, inverted timestamps, missing final pair or repeated response cannot locate the prefix");
        }
        File.WriteAllText(pageB,recPage,new UTF8Encoding(false));
        // 8b. Cross-page exact response_id reconciliation eliminates BASELINE_MISSING completely without double-counting.
        File.WriteAllText(pageA,meta("th-rec","sess-rec","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-rec",turn_id="rt-rec"}})+"\n"+
            usageRec(t08,"th-rec","rt-rec","resp-1",C(500,100,20))+
            ev(t08.AddMilliseconds(100),C(500,100,20),C(500,100,20),"pro")+
            usageRec(t12,"th-rec","rt-rec","resp-2",C(400,80,20))+
            ev(t12.AddMilliseconds(100),C(900,180,40),C(400,80,20),"pro"),new UTF8Encoding(false));
        var recCross=sync(acct);
        var recCrossLocal=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
        Check(((string[])recCross["partialDays"]).Length==0 && !recCross.ContainsKey("gapInfo") &&
            Total(recCrossLocal)==1050 && IssueCount(recCrossLocal,"BASELINE_MISSING")==0,
            "Cross-page exact response_id reconciliation eliminates BASELINE_MISSING without double-counting");

        // 8c. Same amount with DIFFERENT response_id on another thread must NOT reconcile prefix records.
        File.Delete(pageA);
        File.WriteAllText(pageA,meta("th-other-resp","sess-other-resp","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-o",turn_id="rt-o"}})+"\n"+
            usageRec(t08,"th-other-resp","rt-o","resp-DIFFERENT-1",C(500,100,20))+
            ev(t08.AddMilliseconds(100),C(500,100,20),C(500,100,20),"pro")+
            usageRec(t12,"th-other-resp","rt-o","resp-DIFFERENT-2",C(400,80,20))+
            ev(t12.AddMilliseconds(100),C(900,180,40),C(400,80,20),"pro"),new UTF8Encoding(false));
        var sameAmtDiffResp=sync(acct);
        Check(((string[])sameAmtDiffResp["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(sameAmtDiffResp).SequenceEqual(threeSlots),
            "Same token amount with different response_id must not clear unconfirmed prefix");

        // 8d. Partial token_usage_record prefix (sum < total - last) must remain unbounded 91 days.
        clear();
        File.WriteAllText(pageB,meta("th-part","sess-part","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-p",turn_id="rt-p"}})+"\n"+
            usageRec(t12,"th-part","rt-p","resp-only-2",C(400,80,20))+
            usageRec(t16b.AddMilliseconds(-200),"th-part","rt-p","resp-only-3",C(100,20,10))+
            ev(t16b,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        var partialPrefixSync=sync(acct);
        var partialGapInfo=partialPrefixSync.ContainsKey("gapInfo") ? partialPrefixSync["gapInfo"] as Dictionary<string,object> : null;
        Check(((string[])partialPrefixSync["partialDays"]).Length==91 &&
            partialGapInfo!=null && partialGapInfo.ContainsKey("openUntil"),
            "Partial token_usage_record prefix must stay unbounded across 91 days with openUntil");

        // 8e. Verified independent 0/0/0 counter zero-point on pageA narrows pageB to 19:05/10/15;
        // unconfirmed 0/0/0 (rate_limits=null) must stay unbounded 91 days.
        clear();
        File.WriteAllText(pageA,meta("th-zero","sess-zero","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+ev(t08,C(0,0,0),C(0,0,0),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageB,meta("th-zero","sess-zero","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+ev(t16b,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        var zeroSync=sync(acct);
        Check(((string[])zeroSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(zeroSync).SequenceEqual(threeSlots),
            "Verified 0/0/0 counter zero-point bounds BASELINE_MISSING to 19:05/10/15");
        File.WriteAllText(pageA,meta("th-zero","sess-zero","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+ev(t08,C(0,0,0),C(0,0,0),null),new UTF8Encoding(false));
        var unconfirmedZeroSync=sync(acct);
        Check(((string[])unconfirmedZeroSync["partialDays"]).Length==91,
            "Unconfirmed 0/0/0 snapshot without official source must stay unbounded");

        // 8f. Pre-baseline compaction token_usage_record does not pollute cumulative sum and keeps its own exact-instant SOURCE_UNCONFIRMED.
        clear();
        var compAt=t08.AddSeconds(30);
        File.WriteAllText(pageB,meta("th-comp","sess-comp","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-c",turn_id="rt-c"}})+"\n"+
            usageRec(t08,"th-comp","rt-c","resp-c1",C(500,100,20))+
            usageRec(compAt,"th-comp","rt-c","resp-comp",C(77,10,3))+
            Json.Serialize(new {type="compacted",timestamp=compAt.ToString("o"),payload=new {}})+"\n"+
            usageRec(t12,"th-comp","rt-c","resp-c2",C(400,80,20))+
            usageRec(t16b.AddMilliseconds(-200),"th-comp","rt-c","resp-c3",C(100,20,10))+
            ev(t16b,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        var compSync=sync(acct);
        var compLocal=LocalUsage.Read(root,"2026-12-21","2026-12-22",now,timeZone:"UTC",accountKey:acct);
        Check(((string[])compSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            slotsOf(compSync).SequenceEqual(threeSlots) &&
            Total(compLocal)==110 && IssueCount(compLocal,"BASELINE_MISSING")==1 && IssueCount(compLocal,"SOURCE_UNCONFIRMED")==1,
            "Pre-baseline compaction does not corrupt cumulative reconciliation and preserves its own unconfirmed issue");

        // 8g. A missing optional cache-write field cannot cancel a known contradiction.
        foreach (var kind in new[]{"mismatch","missing-final","too-small","too-large","compatible"})
        {
            clear();
            int written=kind=="too-small" ? 39 : kind=="too-large" ? 361 : 99;
            File.WriteAllText(pageB,meta("th-wc","sess-wc","acct-baseline-bounds",t08.AddSeconds(-6),true)+
                Model("gpt-6.3-astra")+
                Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-w",turn_id="rt-w"}})+"\n"+
                usageRec(t08,"th-wc","rt-w","resp-w1",CW(500,100,30,20))+
                usageRec(t12,"th-wc","rt-w","resp-w2",kind=="mismatch" || kind=="missing-final" ? CW(400,80,20,20) : C(400,80,20))+
                usageRec(t16b.AddMilliseconds(-200),"th-wc","rt-w","resp-w3",kind=="missing-final" ? C(100,20,10) : CW(100,20,10,10))+
                ev(t16b,CW(1000,200,written,50),CW(100,20,10,10),"pro"),new UTF8Encoding(false));
            Check(((string[])sync(acct)["partialDays"]).Length==(kind=="compatible" ? 1 : 91),
                "Cache-write accounting on token_usage_record prefix: "+kind);
        }

        clear();
        File.WriteAllText(pageB,meta("th-uz","sess-uz","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-u",turn_id="rt-u"}})+"\n"+
            usageRec(t08,"th-uz","rt-u","resp-u1",C(500,100,20)).Replace(t08.ToString("o"),"2026-12-22T19:08:15")+
            usageRec(t12,"th-uz","rt-u","resp-u2",C(400,80,20))+
            usageRec(t16b.AddMilliseconds(-200),"th-uz","rt-u","resp-u3",C(100,20,10))+
            ev(t16b,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        Check(((string[])sync(acct)["partialDays"]).Length==91,
            "Unzoned token_usage_record timestamp must stay unbounded");

        // 8h. Same-timestamp prefix (r1.At == issue.At) emits a 1-slot bounded range (not openUntil),
        // and coexists cleanly with independent exact-slot SOURCE_UNCONFIRMED and whole-day INVALID_TOKEN_EVENT.
        clear();
        File.WriteAllText(pageB,meta("th-eq","sess-eq","acct-baseline-bounds",t16b.AddSeconds(-5),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t16b.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="rt-e",turn_id="rt-e"}})+"\n"+
            usageRec(t16b,"th-eq","rt-e","resp-e1",C(500,100,20))+
            usageRec(t16b,"th-eq","rt-e","resp-e2",C(400,80,20))+
            usageRec(t16b,"th-eq","rt-e","resp-e3",C(100,20,10))+
            ev(t16b,C(1000,200,50),C(100,20,10),"pro"),new UTF8Encoding(false));
        File.WriteAllText(pageC,meta("th-ind","sess-ind","acct-baseline-bounds",t08,true)+
            Model("gpt-6.3-astra")+
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-20T10:00:00Z\",\"payload\":{\"type\":\"token_count\",\"info\":{}}}\n"+
            ev(new DateTimeOffset(2026,12,21,14,12,0,TimeSpan.Zero),C(50,0,5),C(50,0,5),null),new UTF8Encoding(false));
        var mixedGapSync=sync(acct);
        var mixedGapInfo=mixedGapSync["gapInfo"] as Dictionary<string,object>;
        var mixedRanges=mixedGapInfo!=null && mixedGapInfo.ContainsKey("ranges") ? (long[][])mixedGapInfo["ranges"] : new long[0][];
        var mixedSlots=mixedGapInfo!=null && mixedGapInfo.ContainsKey("slots") ? (long[])mixedGapInfo["slots"] : new long[0];
        var mixedWhole=mixedGapInfo!=null && mixedGapInfo.ContainsKey("wholeDays") ? (string[])mixedGapInfo["wholeDays"] : new string[0];
        var dec21Slot=new DateTimeOffset(2026,12,21,14,10,0,TimeSpan.Zero).ToUnixTimeSeconds();
        Check(((string[])mixedGapSync["partialDays"]).SequenceEqual(new[]{"2026-12-20","2026-12-21","2026-12-22"}) &&
            slotsOf(mixedGapSync).SequenceEqual(new[]{dec21Slot,threeSlots[2]}) &&
            mixedGapInfo!=null && !mixedGapInfo.ContainsKey("openUntil") &&
            mixedRanges.Length==1 && mixedRanges[0][0]==threeSlots[2] && mixedRanges[0][1]==threeSlots[2] &&
            mixedSlots.SequenceEqual(new[]{dec21Slot}) && mixedWhole.SequenceEqual(new[]{"2026-12-20"}),
            "Same-timestamp bounded range, independent slot and whole-day gap reconstruct consistently across old and new formats");

        // 8i. BaselineRecords-proven fresh-start Page A bounds continuation Page B on the same session,
        // and a contradicting response copy revokes both back to 91 days.
        clear();
        File.WriteAllText(pageA,recPage,new UTF8Encoding(false));
        File.WriteAllText(pageB,meta("th-rec","sess-rec","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+ev(t16b.AddMinutes(5),C(1200,240,60),C(50,10,5),"pro"),new UTF8Encoding(false));
        var contSync=sync(acct);
        var contInfo=contSync["gapInfo"] as Dictionary<string,object>;
        Check(((string[])contSync["partialDays"]).SequenceEqual(new[]{"2026-12-22"}) &&
            contInfo!=null && !contInfo.ContainsKey("openUntil") &&
            slotsOf(contSync).SequenceEqual(threeSlots.Concat(new[]{threeSlots[2]+300})),
            "BaselineRecords fresh-start Page A bounds same-session continuation Page B");
        File.WriteAllText(pageC,meta("th-bad","sess-bad","acct-baseline-bounds",t08.AddSeconds(-6),true)+
            Model("gpt-6.3-astra")+
            Json.Serialize(new {type="event_msg",timestamp=t08.AddSeconds(-2).ToString("o"),payload=new {type="task_started",root_turn_id="wrong-turn",turn_id="wrong-turn"}})+"\n"+
            usageRec(t08,"th-bad","wrong-turn","resp-1",C(500,100,20))+
            ev(t08.AddMilliseconds(100),C(500,100,20),C(500,100,20),"pro"),new UTF8Encoding(false));
        Check(((string[])sync(acct)["partialDays"]).Length==91,
            "Contradicting response copy revokes both Page A and continuation Page B back to 91 days");
    }
    private static void TestLeafPairSupplementalProfiles(string home, Type localType, System.Reflection.BindingFlags flags)
    {
        var overrideField = localType.GetField("SupplementalProfileHomeOverride", flags);
        var defaultCodex = Dir(home, ".codex");
        var codexSessions = Dir(defaultCodex, "sessions");
        var customCodex = Dir(home, "custom-codex-home");
        var customSessions = Dir(customCodex, "sessions");
        var profileOneSessions = Dir(Path.Combine(home, ".ageaf", "codex", "profiles", "profile-alpha"), "sessions");
        var profileOneArchived = Dir(Path.Combine(home, ".ageaf", "codex", "profiles", "profile-alpha"), "archived_sessions");
        var accountA = AccountFingerprint("acct-leafpair-a");
        var accountB = AccountFingerprint("acct-leafpair-b");
        var metaA1 = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", originator="Codex Desktop", id="lp-t1", account_scoped=true, creator_account_id="acct-leafpair-a" } }) + "\n";
        var metaA2 = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", originator="leafpair", id="lp-t2", account_scoped=true, creator_account_id="acct-leafpair-a" } }) + "\n";
        var metaA3 = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", originator="leafpair", id="lp-t3", account_scoped=true, creator_account_id="acct-leafpair-a" } }) + "\n";
        var metaB = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", originator="leafpair", id="lp-tb", account_scoped=true, creator_account_id="acct-leafpair-b" } }) + "\n";
        var dupContent = metaA1 + Model("gpt-6.3-astra") + E(1, 5, C(100, 20, 10), C(100, 20, 10), "pro");
        File.WriteAllText(Path.Combine(codexSessions, "desktop.jsonl"), dupContent, new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(customSessions, "custom.jsonl"), dupContent, new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(profileOneSessions, "leafpair-a.jsonl"), metaA2 + Model("gpt-6.3-astra") + E(1, 10, C(200, 40, 20), C(200, 40, 20), "pro"), new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(profileOneSessions, "leafpair-dup.jsonl"), dupContent, new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(profileOneSessions, "leafpair-b.jsonl"), metaB + Model("gpt-6.3-astra") + E(1, 12, C(900, 0, 90), C(900, 0, 90), "pro"), new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(profileOneArchived, "leafpair-arch.jsonl"), metaA3 + Model("gpt-6.2-sol") + E(1, 15, C(300, 50, 30), C(300, 50, 30), "pro"), new UTF8Encoding(false));
        try
        {
            overrideField.SetValue(null, home);
            var merged = LocalUsage.Read(defaultCodex, "2026-09-01", "2026-09-02", new DateTimeOffset(2026, 9, 2, 12, 0, 0, TimeSpan.Zero), accountKey: accountA);
            Check(Total(merged) == 110 + 220 + 330 && (int)merged["eventCount"] == 3 && !(bool)merged["partial"],
                "Default .codex discovers LeafPair active + archived sessions, enforces account isolation, and deduplicates cross-root copies");
            var otherAccount = LocalUsage.Read(defaultCodex, "2026-09-01", "2026-09-02", new DateTimeOffset(2026, 9, 2, 12, 0, 0, TimeSpan.Zero), accountKey: accountB);
            Check(Total(otherAccount) == 990 && (int)otherAccount["eventCount"] == 1,
                "Other account sees only its own LeafPair profile session");
            var profileTwoRoot = Path.Combine(home, ".ageaf", "codex", "profiles", "profile-beta");
            var profileTwoSessions = Dir(profileTwoRoot, "sessions");
            var metaA4 = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", originator="leafpair", id="lp-t4", account_scoped=true, creator_account_id="acct-leafpair-a" } }) + "\n";
            File.WriteAllText(Path.Combine(profileTwoSessions, "leafpair-new.jsonl"), metaA4 + Model("gpt-6.3-astra") + E(1, 20, C(400, 0, 40), C(400, 0, 40), "pro"), new UTF8Encoding(false));
            var afterNewProfile = LocalUsage.Read(defaultCodex, "2026-09-01", "2026-09-02", new DateTimeOffset(2026, 9, 2, 12, 0, 0, TimeSpan.Zero), accountKey: accountA);
            Check(Total(afterNewProfile) == 110 + 220 + 330 + 440 && (int)afterNewProfile["eventCount"] == 4,
                "Warm scan discovers newly created LeafPair profiles dynamically");
            Directory.Delete(profileTwoRoot, true);
            var afterDeleteProfile = LocalUsage.Read(defaultCodex, "2026-09-01", "2026-09-02", new DateTimeOffset(2026, 9, 2, 12, 0, 0, TimeSpan.Zero), accountKey: accountA);
            Check(Total(afterDeleteProfile) == 110 + 220 + 330 && (int)afterDeleteProfile["eventCount"] == 3,
                "Deleted LeafPair profile cleanly evicts its logs");
            var isolated = LocalUsage.Read(customCodex, "2026-09-01", "2026-09-02", new DateTimeOffset(2026, 9, 2, 12, 0, 0, TimeSpan.Zero), accountKey: accountA);
            Check(Total(isolated) == 110 && (int)isolated["eventCount"] == 1,
                "Custom CODEX_HOME root does not pull supplemental .ageaf profiles");
        }
        finally
        {
            overrideField.SetValue(null, null);
        }
    }
    private static string Tsa(int day, int minute, string model, string tier)
    {
        return Json.Serialize(new { type="event_msg", timestamp=Stamp(day, minute), payload=new { type="thread_settings_applied", thread_settings=new { model=model, service_tier=tier } } }) + "\n";
    }
    private static void TestServiceTiersAndSubagentMetadata(string root, Type localType, System.Reflection.BindingFlags flags)
    {
        var sessions = Dir(root, "sessions");
        var account = AccountFingerprint("acct-tier-test");
        var metaMain = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", id="tier-main", session_id="tier-main", account_scoped=true, creator_account_id="acct-tier-test", timestamp=Stamp(1, 0) } }) + "\n";
        // Turn 1: ultrafast latched; mid-turn switch to priority then default stays ultrafast until task_complete/task_started.
        var mainLog = new StringBuilder(metaMain);
        mainLog.Append(Tsa(1, 0, "gpt-6.2-sol", "ultrafast"));
        mainLog.Append(TimedTurnEvent("task_started", "t1", "t1", 0));
        mainLog.Append(Model("gpt-6.2-sol"));
        mainLog.Append(E(1, 1, C(100, 80, 10), C(100, 80, 10), "pro"));
        mainLog.Append(Tsa(1, 2, "gpt-6.2-sol", "priority"));
        mainLog.Append(Tsa(1, 2, "gpt-6.2-sol", "default"));
        mainLog.Append(E(1, 3, C(300, 240, 30), C(200, 160, 20), "pro"));
        mainLog.Append(TimedTurnEvent("task_complete", "t1", "t1", 4));
        // Turn 2: latches default.
        mainLog.Append(TimedTurnEvent("task_started", "t2", "t2", 5));
        mainLog.Append(E(1, 6, C(350, 280, 35), C(50, 40, 5), "pro"));
        mainLog.Append(TimedTurnEvent("task_complete", "t2", "t2", 7));
        // Turn 3: priority alias -> canonical fast.
        mainLog.Append(Tsa(1, 8, "gpt-6.2-sol", "priority"));
        mainLog.Append(TimedTurnEvent("task_started", "t3", "t3", 8));
        mainLog.Append(E(1, 9, C(410, 320, 45), C(60, 40, 10), "pro"));
        mainLog.Append(TimedTurnEvent("task_complete", "t3", "t3", 10));
        File.WriteAllText(Path.Combine(sessions, "main.jsonl"), mainLog.ToString(), new UTF8Encoding(false));

        // Thread startup: task_started -> turn_context -> thread_settings_applied BEFORE first token_count applies to turn 1.
        var metaStart = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", id="tier-startup", session_id="tier-startup", account_scoped=true, creator_account_id="acct-tier-test", timestamp=Stamp(1, 0) } }) + "\n";
        var startLog = metaStart + TimedTurnEvent("task_started", "s1", "s1", 0) + Model("gpt-6.3-astra") +
            Tsa(1, 0, "gpt-6.3-astra", "ultrafast") + E(1, 1, C(100, 90, 10), C(100, 90, 10), "pro");
        File.WriteAllText(Path.Combine(sessions, "startup.jsonl"), startLog, new UTF8Encoding(false));

        // Default-only model must omit tiers key for backward wire compatibility.
        var metaDef = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", service_tier="default", id="tier-def", session_id="tier-def", account_scoped=true, creator_account_id="acct-tier-test", timestamp=Stamp(1, 0) } }) + "\n";
        File.WriteAllText(Path.Combine(sessions, "default-only.jsonl"), metaDef + Model("gpt-6.1-sol") + E(1, 2, C(50, 20, 5), C(50, 20, 5), "pro"), new UTF8Encoding(false));

        // Parent history preserves the child's identity and deduplicates replayed token counts.
        var parentId = "parent-tier-thread";
        var childId = "child-tier-thread";
        var parentMeta = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", id=parentId, session_id=parentId, account_scoped=true, creator_account_id="acct-tier-test", timestamp=Stamp(2, 0) } }) + "\n";
        var parentLog = new StringBuilder(parentMeta);
        parentLog.Append(Tsa(2, 1, "gpt-6.2-astra", "default"));
        parentLog.Append(TimedTurnEvent("task_started", "parent-turn", "parent-turn", 1));
        parentLog.Append(Model("gpt-6.2-astra"));
        parentLog.Append(E(2, 2, C(100, 50, 0), C(100, 50, 0), "pro"));
        parentLog.Append(Tsa(2, 10, "gpt-6.2-astra", "ultrafast"));
        parentLog.Append(TimedTurnEvent("task_complete", "parent-turn", "parent-turn", 12));
        parentLog.Append(Tsa(2, 20, "gpt-6.2-astra", "default"));
        File.WriteAllText(Path.Combine(sessions, "parent-tier.jsonl"), parentLog.ToString(), new UTF8Encoding(false));

        var childMeta = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", id=childId, session_id=childId, parent_thread_id=parentId, source=new { subagent=new { thread_spawn=new { parent_thread_id=parentId } } }, subagent_history_start_ordinal=4, account_scoped=true, creator_account_id="acct-tier-test", timestamp=Stamp(2, 3) } }) + "\n";
        var childLog = new StringBuilder(childMeta); // Line 1: child meta
        childLog.Append(parentMeta);                 // Line 2: replayed parent meta (must NOT clobber!)
        childLog.Append(Model("gpt-6.2-astra"));     // Line 3: replayed turn_context
        childLog.Append(E(2, 2, C(100, 50, 0), C(100, 50, 0), "pro")); // Line 4: replayed parent token_count (must dedup!)
        childLog.Append(Tsa(2, 3, "gpt-6.2-astra", "default"));        // Line 5: child initial default at spawn time
        childLog.Append(TimedTurnEvent("task_started", "c1", "c1", 13));
        childLog.Append(E(2, 13, C(300, 150, 0), C(200, 100, 0), "pro")); // Parent's newer ultrafast (minute 12) propagates to running child.
        childLog.Append(TimedTurnEvent("task_complete", "c1", "c1", 14));
        childLog.Append(Tsa(2, 15, "gpt-6.2-astra", "fast"));          // child explicit override at minute 15
        childLog.Append(TimedTurnEvent("task_started", "c2", "c2", 16));
        childLog.Append(E(2, 16, C(600, 300, 0), C(300, 150, 0), "pro")); // Newer child fast (minute 15) wins over parent ultrafast (minute 12).
        childLog.Append(TimedTurnEvent("task_complete", "c2", "c2", 17));
        childLog.Append(TimedTurnEvent("task_started", "c3", "c3", 22));
        childLog.Append(E(2, 22, C(1000, 500, 0), C(400, 200, 0), "pro")); // Parent's newer return to default (minute 20) propagates at minute 22.
        childLog.Append(TimedTurnEvent("task_complete", "c3", "c3", 23));
        File.WriteAllText(Path.Combine(sessions, "child-tier.jsonl"), childLog.ToString(), new UTF8Encoding(false));

        var inheritingId = "child-inheriting-tier";
        var inheritingMeta = Json.Serialize(new { type="session_meta", payload=new { model_provider="openai", id=inheritingId, session_id=inheritingId, parent_thread_id=parentId, source=new { subagent=new { thread_spawn=new { parent_thread_id=parentId } } }, subagent_history_start_ordinal=3, account_scoped=true, creator_account_id="acct-tier-test", timestamp=Stamp(2, 3) } }) + "\n";
        // This child's only TSA is replayed parent history, exactly at the last history line.
        var inheritingLog = inheritingMeta + parentMeta + Tsa(2, 1, "gpt-6.2-astra", "default") + Model("gpt-6-astra") +
            E(2, 11, C(40, 20, 0), C(40, 20, 0), "pro") +
            E(2, 13, C(120, 60, 0), C(80, 40, 0), "pro") +
            E(2, 22, C(280, 140, 0), C(160, 80, 0), "pro");
        File.WriteAllText(Path.Combine(sessions, "child-inheriting-tier.jsonl"), inheritingLog, new UTF8Encoding(false));

        Action<string> verify = phase => {
            var res = LocalUsage.Read(root, "2026-09-01", "2026-09-02", new DateTimeOffset(2026, 9, 2, 23, 0, 0, TimeSpan.Zero), accountKey: account);
            var rows = ((List<Dictionary<string, object>>)res["models"]).ToDictionary(r => (string)r["model"]);
            var sol = rows["gpt-6.2-sol"];
            var solTiers = (Dictionary<string, object>)sol["tiers"];
            Check((long)sol["totalTokens"] == 455 &&
                (long)((Dictionary<string, object>)solTiers["ultrafast"])["totalTokens"] == 330 &&
                (long)((Dictionary<string, object>)solTiers["default"])["totalTokens"] == 55 &&
                (long)((Dictionary<string, object>)solTiers["fast"])["totalTokens"] == 70,
                phase + ": turn-latched ultrafast/default/priority->fast split matches exact turn boundaries");
            var astra63 = rows["gpt-6.3-astra"];
            var astra63Tiers = (Dictionary<string, object>)astra63["tiers"];
            Check((long)astra63["totalTokens"] == 110 && astra63Tiers.Count == 1 &&
                (long)((Dictionary<string, object>)astra63Tiers["ultrafast"])["totalTokens"] == 110,
                phase + ": thread-startup TSA before first token_count applies to turn 1");
            Check(!rows["gpt-6.1-sol"].ContainsKey("tiers"),
                phase + ": default-only models omit tiers map");
            var astra62 = rows["gpt-6.2-astra"];
            var astra62Tiers = (Dictionary<string, object>)astra62["tiers"];
            Check((long)astra62["totalTokens"] == 1000 &&
                astra62Tiers.Count == 3 &&
                (long)((Dictionary<string, object>)astra62Tiers["default"])["totalTokens"] == 500 &&
                (long)((Dictionary<string, object>)astra62Tiers["ultrafast"])["totalTokens"] == 200 &&
                (long)((Dictionary<string, object>)astra62Tiers["fast"])["totalTokens"] == 300,
                phase + ": subagent deduplicates history, inherits newer parent tier changes, and respects newer child overrides");
            var inherited = rows["gpt-6-astra"];
            var inheritedTiers = (Dictionary<string, object>)inherited["tiers"];
            Check((long)inherited["totalTokens"] == 280 && inheritedTiers.Count == 2 &&
                (long)((Dictionary<string, object>)inheritedTiers["default"])["totalTokens"] == 200 &&
                (long)((Dictionary<string, object>)inheritedTiers["ultrafast"])["totalTokens"] == 80,
                phase + ": replay-only TSA leaves child inheriting the parent's active tier at each token count");
            DailyMatches(res);
        };
        verify("cold");
        var scanVersion = localType.GetField("ScanVersion", flags);
        var coldVersion = (long)scanVersion.GetValue(null);
        LocalUsage.ReleaseIdle();
        LocalUsage.ReleaseIdle();
        Check(localType.GetField("Timeline", flags).GetValue(null) == null &&
            ((System.Collections.IDictionary)localType.GetField("Logs", flags).GetValue(null)).Count == 0,
            "Idle cleanup releases merged usage and parsed logs");
        verify("idle-index-reload");
        Check((long)scanVersion.GetValue(null) == coldVersion, "Tier assertions after index reload used persisted entries");
        // The previous index stored declaration timestamps for tier changes.
        var idxFile = Path.Combine(TestIndexDirectory, "local-usage-index.v1.bin");
        using (var fs = new FileStream(idxFile, FileMode.Create, FileAccess.Write))
        using (var bw = new BinaryWriter(fs)) { bw.Write(0x33555143); bw.Write("stale"); }
        localType.GetField("Root", flags).SetValue(null, null);
        verify("stale-magic-rescan");
    }
    private static void BenchmarkConversation(string root)
    {
        var sessions=Dir(root,"sessions");
        for (var file=0;file<48;file++)
        {
            var thread="bench-thread-"+file;
            var history=new StringBuilder(Json.Serialize(new {type="session_meta",payload=new {model_provider="openai",id=thread,timestamp=Stamp(1,0)}})+"\n");
            history.Append(Model("gpt-6.2-sol"));
            var turns=file==0 ? 500 : 60;
            for(var index=1;index<=turns;index++)
            {
                var turn=thread+"-root-"+index;
                var minute=index%60;
                history.Append(TimedTurnEvent("task_started",turn,turn,minute));
                history.Append(E(2,minute,C(10*index,2*index,index),C(10,2,1),"pro"));
                history.Append(TurnRecord(turn,thread,turn+"-response",C(10,2,1)));
                history.Append(TimedTurnEvent("task_complete",turn,turn,minute));
            }
            File.WriteAllText(Path.Combine(sessions,thread+".jsonl"),history.ToString(),new UTF8Encoding(false));
        }
        var clock=Stopwatch.StartNew();
        var result=ConversationRead(root,"bench-thread-0-root-500");
        var cold=clock.Elapsed.TotalMilliseconds;
        Check((int)result["eventCount"]==500 && Total(result)==5500 && !(bool)result["partial"],
            "Long conversation aggregates more than 50 roots with no truncation");
        var samples=new double[5];
        for(var index=0;index<samples.Length;index++)
        {
            clock.Restart();
            Check(Total(ConversationRead(root,"bench-thread-0-root-500"))==5500,"Warm conversation result changed");
            samples[index]=clock.Elapsed.TotalMilliseconds;
        }
        Array.Sort(samples);
        Console.WriteLine("Synthetic conversation: 48 files, 3320 turns, 500 owned; cold {0:F0} ms, median warm {1:F0} ms",cold,samples[2]);
    }
__LOCAL_USAGE__
__VALUES__
}
'@
$harness = $harness.Replace('__LOCAL_USAGE__', $methods).Replace('__VALUES__', $values)
Add-Type -TypeDefinition $harness -ReferencedAssemblies System.dll,System.Core.dll,System.Web.Extensions.dll
$root=Join-Path ([IO.Path]::GetTempPath()) ('codex-local-usage-test-'+[Guid]::NewGuid().ToString('N'))
try {
    [LocalUsageRegressions]::Run($root)
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()),[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved).StartsWith('codex-local-usage-test-')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
}
