# Disposable public-HTML fixtures; no credentials, production HTTP or real state are accessed.
param([string]$ImplementationPath, [string]$PublicFixtureRoot)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
if ($ImplementationPath) {
    # Preserve support for explicitly supplied historical single-file implementations.
    $source = Get-Content -Raw -Encoding UTF8 -LiteralPath $ImplementationPath
    $methods = [regex]::Match($source, '(?ms)^(?<indent>[ \t]*)private static class ModelDialReferences\s*\{.*?^\k<indent>\}').Value
} else {
    $methods = Get-HelperModuleBody ModelDialReferences
}
if ($methods -cnotmatch 'private static class ModelDialReferences\b') { throw 'ModelDialReferences implementation missing' }
$harness = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
public static class ModelDialRegression
{
    private const string ProductVersion="test";
    private const int IoDeadlineMilliseconds=500;
    private static void LogStartup(string stage,int processId,Exception error) {}
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer(); } }
    private sealed class NetworkConfigurationException:Exception {}
    private static Dictionary<string,object> ReadNetworkSettings(){throw new Exception("Production network forbidden");}
    private static IWebProxy SettingsProxy(Dictionary<string,object> settings,Dictionary<string,object> diagnosis){throw new Exception("Production network forbidden");}
    private static string StringValue(Dictionary<string,object> d,string k){object v;return d.TryGetValue(k,out v)?v as string:null;}
    private static bool NumberValue(Dictionary<string,object> d,string k,out double value){object raw;value=0;if(!d.TryGetValue(k,out raw)||!(raw is int||raw is long||raw is double||raw is decimal||raw is float))return false;value=Convert.ToDouble(raw,CultureInfo.InvariantCulture);return !Double.IsNaN(value)&&!Double.IsInfinity(value);}
    private static void Assert(bool ok,string label){if(!ok)throw new Exception(label);}
    private static void CheckReferenceRedirect(bool sameOrigin)
    {
        var server = new TcpListener(IPAddress.Loopback, 0);
        server.Start();
        try
        {
            var origin = "http://127.0.0.1:" + ((IPEndPoint)server.LocalEndpoint).Port;
            var serve = Task.Run(() => {
                for (int i = 0; i < (sameOrigin ? 2 : 1); i++)
                using (var client = server.AcceptTcpClient())
                using (var io = client.GetStream())
                using (var input = new StreamReader(io, Encoding.ASCII))
                {
                    string line;
                    while (!String.IsNullOrEmpty(line=input.ReadLine())) { }
                    var text = i==0 ? "HTTP/1.1 302 Found\r\nLocation: " + (sameOrigin ? "/verified" : "http://localhost:1/elsewhere") + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" :
                        "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nverified";
                    var bytes = Encoding.ASCII.GetBytes(text);
                    io.Write(bytes,0,bytes.Length);
                }
            });
            if (sameOrigin) Assert(ModelDialReferences.FetchReference(origin+"/start",null)=="verified","Same-origin redirect downloads the verified target");
            else {
                try { ModelDialReferences.FetchReference(origin+"/start",null); throw new Exception("Foreign redirect accepted"); }
                catch (InvalidDataException) { }
            }
            Assert(serve.Wait(1000),"Synthetic redirect server completed");
        }
        finally { server.Stop(); }
    }
    private static Dictionary<string,object> ReadLegacy(string html, Func<string,string> assets)
    {
        var asset=ModelDialReferences.ReadWeeklyAsset(html,assets);
        return ModelDialReferences.ParseLegacy(asset.Item2);
    }
    private static string Fixture()
    {
        var html=new StringBuilder("<div>Token 单位：亿 · API 等值：USD</div>");
        foreach(var tier in new[]{"plus","pro-5x","pro-200","pro-500"})
        foreach(var model in new[]{"gpt-6-astra","gpt-6.1-sol"})
            html.Append("<a href=\"?calc=remaining&amp;calc_row=openai-"+tier+"-"+model+(tier=="pro-200"||tier=="pro-500"?"-20261005":"")+"&amp;period=week\"><span class=\"subscription-module__quotaNumber\"><small>≈</small>"+(model=="gpt-6-astra"?"4.38":"23.54")+"</span><span class=\"subscription-module__apiValue\">API 等值<!-- --> ≈ $"+(model=="gpt-6-astra"?"669":"481")+"</span></a>");
        html.Append("<a href=\"?calc_row=openai-pro-20x-gpt-6-astra\"><span class=\"x_quotaNumber\">9999</span></a>");
        html.Append("<a href=\"?calc_row=openai-plus-gpt-6-astra\">irrelevant duplicate calculator</a>");
        html.Append("<script>module:[\"/_next/static/chunks/unused.js\",\"/_next/static/chunks/references.js\"],\"SubscriptionPage\"</script>");
        return html.ToString();
    }
    private static string LegacyFixture()
    {
        var rows=new List<object>();
        foreach(var model in new[]{"gpt-6-astra","gpt-6.1-sol"}) rows.Add(new Dictionary<string,object>{
          {"id","openai-pro-20x-"+model},{"provider","openai"},{"plan","Pro 20x"},{"currency","USD"},{"monthly_price",200},{"record_status","historical"},
          {"weekly_tokens",model=="gpt-6-astra"?849560154d:4782528501.084447d},{"weekly_api_equivalent_usd",model=="gpt-6-astra"?1313.419998084d:942.1581147136362d},
          {"tokens",model=="gpt-6-astra"?3681427334d:20724290171.36594d},{"monthly_api_equivalent_usd",model=="gpt-6-astra"?5691.4866583640005d:4082.6851637590903d},
          {"calculation",new Dictionary<string,object>{{"note","braces } and { in strings"}}}});
        return "throw new Error('must never execute');JSON.parse('"+Json.Serialize(rows)+"');";
    }
    public static void Main(string[] args) { try { Run(args); } catch(Exception e) { Console.WriteLine(e.GetType().Name+": "+e.Message); Environment.ExitCode=1; } }
    public static void Run(string[] args)
    {
        var root=args[0];var now=new DateTimeOffset(2026,10,28,4,0,0,TimeSpan.Zero);var html=Fixture();int calls=0;
        if(args.Length>3 && args[2]=="public")
        {
            var publicHtml=File.ReadAllText(Path.Combine(args[3],"public.html"));var publicScript=File.ReadAllText(Path.Combine(args[3],"large-subscription.js"));
            var publicMetadata=File.ReadAllText(Path.Combine(args[3],"asset-1.js"));int publicCandidates=0;
            var sourceUrl="https://modeldial.com/_next/static/chunks/07b0gof4xwdgc.js";
            var state=ModelDialReferences.Check(root,DateTimeOffset.UtcNow,()=>publicHtml,url=>{
                publicCandidates++;Assert(url==(publicCandidates==1?"https://modeldial.com/_next/static/chunks/0yxpyuf_9bsmo.js":sourceUrl),"Preserve the real metadata/data candidate order");
                return publicCandidates==1?publicMetadata:publicScript;
            });
            Assert(publicCandidates==2,"Metadata module must not block the second candidate containing weekly data");
            Assert(state["errorCode"]==null&&state["legacyErrorCode"]==null&&(int)state["failureCount"]==0,"Saved public sources parse independently and reset failure backoff");
            var current=ModelDialReferences.Snapshot("pro","200");
            Assert((string)current["referenceKind"]=="current" && Json.Serialize(current["models"])==Json.Serialize(((Dictionary<string,object>)state["plans"])["200"]),"Public current 200 catalog");
            var legacy=(Dictionary<string,object>)state["legacy"];var tokens=(Dictionary<string,object>)legacy["models"];var usd=(Dictionary<string,object>)legacy["apiModels"];
            Assert((string)legacy["sourceUrl"]==sourceUrl&&(double)tokens["gpt-6-astra"]==876923076.9230769d&&(double)tokens["gpt-6.1-sol"]==4707692307.692307d,"Public literal weekly values and exact selected asset");
            Assert((double)usd["gpt-6-astra"]==1337.076923076923d&&(double)usd["gpt-6.1-sol"]==961.8461538461538d,"Public literal weekly USD values");
            Console.WriteLine("PASS saved public HTML, real metadata-first candidate order and 770050-character canonical source offline, without HTTP or production state");return;
        }
        if(args.Length>2)
        {
            var phase=args[2];var elapsed=phase=="seed"?TimeSpan.Zero:phase=="early"?TimeSpan.FromMinutes(59):TimeSpan.FromHours(1);int requests=0;
            var state=ModelDialReferences.Check(root,now+elapsed,()=>{requests++;throw new WebException("synthetic offline");});
            Assert(requests==(phase=="early"?0:1),"Restart must preserve the durable retry deadline");
            Assert((int)state["failureCount"]==(phase=="retry"?2:1),"Restart retains the failed attempt count");
            Assert((string)state["nextCheckAt"]==now.AddHours(phase=="retry"?4:1).ToString("o"),"Restart must not shorten failure backoff");
            Console.WriteLine("PASS separate-process failure backoff "+phase);return;
        }
        var plans=ModelDialReferences.Parse(html);
        Assert(plans.Count==4 && (double)((Dictionary<string,object>)plans["200"])["gpt-6-astra"]==438000000,"Visible precision and plan whitelist");
        Console.WriteLine("PASS entity-encoded HTML and exact visible units; historical rows excluded");
        var prices=ModelDialReferences.Parse(html,true);Assert((double)((Dictionary<string,object>)prices["plus"])["gpt-6-astra"]==669,"API USD parsed separately");
        prices=ModelDialReferences.Parse(html.Replace("$669","$1,669.25"),true);Assert((double)((Dictionary<string,object>)prices["plus"])["gpt-6-astra"]==1669.25,"Grouped decimal API USD");
        var emptyPrices=ModelDialReferences.Parse(Regex.Replace(html,@"<span class=""subscription-module__apiValue"">[\s\S]*?</span>",""),true);Assert(((Dictionary<string,object>)emptyPrices["plus"]).Count==0,"Missing price remains absent");
        var cold=ModelDialReferences.Snapshot("pro","200-current");Assert((string)cold["selectedPlan"]=="pro200","Cold alias normalizes");Assert((string)cold["status"]=="snapshot"&&cold["lastSuccessAt"]==null&&(string)cold["referenceKind"]=="legacy20x","Cold snapshot has no fabricated success");
        Assert((double)((Dictionary<string,object>)cold["models"])["gpt-6-astra"]==849560154,"Explicit weekly fallback, not displayed month total");
        Console.WriteLine("PASS API currency parsing, absent prices and explicit cold legacy weekly snapshot");
        foreach(var invalid in new[]{html.Replace("单位：亿","单位：万"),html.Replace("4.38","-1"),html.Replace("23.54","0"),html.Replace("gpt-6.1-sol","unknown"),html.Replace("period=week","period=month"),html+html})
        {bool rejected=false;try{ModelDialReferences.Parse(invalid);}catch(InvalidDataException){rejected=true;}Assert(rejected,"Malformed source rejected");}
        Console.WriteLine("PASS missing units, missing plans, ambiguous rows and invalid values rejected");
        int assets=0;Func<string,string> fetchAsset=url=>{assets++;Assert(url=="https://modeldial.com/_next/static/chunks/references.js","Same-origin asset selected from last candidate");return LegacyFixture();};
        ReadLegacy(html,fetchAsset);assets=0;
        Func<string> fetch=()=>{calls++;return html;};
        ModelDialReferences.Check(root,now,fetch,fetchAsset);ModelDialReferences.Check(root,now.AddHours(23),fetch,fetchAsset);Assert(calls==1&&assets==1,"Daily durable cache includes legacy assets");
        var snap=ModelDialReferences.Snapshot("pro","200");Assert((string)snap["status"]=="ok"&&(string)snap["selectedPlan"]=="pro200","Selected Pro tier");
        Assert((string)snap["referenceKind"]=="current"&&(double)((Dictionary<string,object>)snap["models"])["gpt-6-astra"]==438000000&&(double)((Dictionary<string,object>)snap["apiModels"])["gpt-6.1-sol"]==481,"Pro 200 uses current weekly pairs");
        Assert((string)snap["referenceSnapshotAt"]=="2026-10-28"&&(string)snap["lastSuccessAt"]==now.ToString("o"),"Pro 200 uses current verification time");
        Assert((string)ModelDialReferences.Snapshot("pro",null)["status"]=="needs_plan","No Pro tier guessed");
        Assert((string)ModelDialReferences.Snapshot("plus","500")["selectedPlan"]=="plus","Plus ignores Pro selection");
        Assert((string)ModelDialReferences.Snapshot("enterprise","200")["status"]=="unavailable","Unsupported plan cannot inherit paid reference");
        Console.WriteLine("PASS persistent daily cache and explicit plan matching");
        ModelDialReferences.Check(root,now.AddDays(1),()=>{calls++;throw new WebException("offline");});
        snap=ModelDialReferences.Snapshot("pro","200");Assert((string)snap["status"]=="stale"&&snap["models"]!=null&&(string)snap["lastSuccessAt"]==now.ToString("o"),"Failure preserves success");
        ModelDialReferences.Check(root,now.AddDays(1).AddMinutes(59),fetch);Assert(calls==2,"Failed attempts limited across reads");
        Assert((string)ModelDialReferences.Snapshot("plus",null)["referenceErrorCode"]=="REFERENCE_NETWORK","Network cause survives a cached read");
        Console.WriteLine("PASS failed check retains last success until the persistent retry deadline");
        ModelDialReferences.Check(root,now.AddDays(2),()=>"broken");Assert((string)ModelDialReferences.Snapshot("plus",null)["status"]=="stale","Layout drift preserves baseline");
        Assert((string)ModelDialReferences.Snapshot("plus",null)["referenceErrorCode"]=="REFERENCE_SOURCE","Missing source is distinct from a network error");
        Console.WriteLine("PASS source layout drift retains confirmed data");
        ModelDialReferences.Check(root,now.AddDays(3),()=>html.Replace("4.38","4.39"),url=>LegacyFixture().Replace("849560154","849560155"));
        Assert((double)((Dictionary<string,object>)ModelDialReferences.Snapshot("pro","100")["models"])["gpt-6-astra"]==439000000,"New modern daily reference applied");
        Assert((double)((Dictionary<string,object>)ModelDialReferences.Snapshot("pro","200")["models"])["gpt-6-astra"]==439000000,"New daily Pro 200 reference applied");
        Console.WriteLine("PASS new daily source values replace prior reference");
        var first=Path.Combine(root,"first");Directory.CreateDirectory(first);
        ModelDialReferences.Check(first,now,()=>{throw new WebException("offline");});
        Assert((string)ModelDialReferences.Snapshot("plus",null)["status"]=="unavailable"&&ModelDialReferences.Snapshot("plus",null)["models"]==null,"First failure cannot fabricate baseline");
        Console.WriteLine("PASS first failure unavailable");
        File.WriteAllText(Path.Combine(first,"modeldial-state.json"),"{broken");ModelDialReferences.Check(first,now,fetch);
        Assert((string)ModelDialReferences.Snapshot("plus",null)["status"]=="ok","Corrupt cache recovers");
        Console.WriteLine("PASS corrupt cache recovery");
        int denied=0;ModelDialReferences.Check(Path.Combine(root,"missing","nested"),now,()=>{denied++;return html;});Assert(denied==0,"Persist attempt before HTTP");
        Console.WriteLine("PASS no network when durable attempt cannot be saved");
        var parallel=Path.Combine(root,"parallel");Directory.CreateDirectory(parallel);int parallelCalls=0;
        var tasks=new Task[4];for(int i=0;i<tasks.Length;i++)tasks[i]=Task.Run(()=>ModelDialReferences.Check(parallel,now,()=>{Interlocked.Increment(ref parallelCalls);Thread.Sleep(20);return html;}));Task.WaitAll(tasks);
        Assert(parallelCalls==1,"One daily request under concurrent callers");
        Console.WriteLine("PASS concurrent checks share one request");
        foreach(var bad in new[]{LegacyFixture().Replace("weekly_tokens","month_only"),LegacyFixture().Replace("849560154","-1"),LegacyFixture().Replace("\"currency\":\"USD\"","\"currency\":\"CNY\""),LegacyFixture()+LegacyFixture()})
        {bool rejected=false;try{ReadLegacy(html,url=>bad);}catch(InvalidDataException){rejected=true;}Assert(rejected,"Legacy wrong units, invalid prices and duplicate objects rejected");}
        int candidates=0;ReadLegacy(html,url=>{candidates++;return candidates==1?"no relevant data":LegacyFixture();});Assert(candidates==2,"Bounded candidates stop at first valid legacy data");
        int external=0;bool unsafeRejected=false;
        try{ReadLegacy(html.Replace("/_next/static/chunks/unused.js","https://evil.test/unused.js").Replace("/_next/static/chunks/references.js","//evil.test/references.js"),url=>{external++;return LegacyFixture();});}catch(InvalidDataException){unsafeRejected=true;}
        Assert(unsafeRejected&&external==0,"External asset links never requested");
        var many=new StringBuilder("[");for(int i=0;i<18;i++)many.Append((i==0?"":",")+"\"/_next/static/chunks/part"+i+".js\"");many.Append("],\"SubscriptionPage\"");
        int scanned=0;bool bounded=false;try{ModelDialReferences.ReadWeeklyAsset(many.ToString(),url=>{scanned++;return "metadata";});}catch(InvalidDataException){bounded=true;}Assert(bounded&&scanned==16,"Scan is bounded without rejecting a grown manifest");
        Console.WriteLine("PASS legacy explicit-week units, JSON boundaries and same-origin bounded source discovery");
        var old=Path.Combine(root,"old");Directory.CreateDirectory(old);int oldCalls=0;
        File.WriteAllText(Path.Combine(old,"modeldial-state.json"),Json.Serialize(new Dictionary<string,object>{{"plans",plans},{"lastAttemptAt",now.ToString("o")},{"lastSuccessAt",now.ToString("o")},{"errorCode",null}}));
        ModelDialReferences.Check(old,now,()=>{oldCalls++;return html;});
        var oldModern=ModelDialReferences.Snapshot("pro","100");var old200=ModelDialReferences.Snapshot("pro","200");
        Assert(oldCalls==0&&oldModern["apiModels"]==null&&(string)oldModern["status"]=="ok","Old token-only cache and durable limit preserved");
        Assert((string)old200["status"]=="ok"&&old200["apiModels"]==null&&(double)((Dictionary<string,object>)old200["models"])["gpt-6-astra"]==438000000,"Existing token-only 200 cache applies");
        ModelDialReferences.Check(old,now.AddDays(1),()=>html,fetchAsset);
        ModelDialReferences.Check(old,now.AddDays(2),()=>html,url=>LegacyFixture().Replace("weekly_tokens","month_only"));
        old200=ModelDialReferences.Snapshot("pro","200");oldModern=ModelDialReferences.Snapshot("pro","100");
        Assert((string)old200["status"]=="ok"&&(string)old200["lastSuccessAt"]==now.AddDays(2).ToString("o"),"Legacy errors cannot mark the current 200 tier stale");
        Assert((string)oldModern["status"]=="ok"&&(string)oldModern["lastSuccessAt"]==now.AddDays(2).ToString("o"),"Current tiers share verification time");
        Console.WriteLine("PASS old cache migration and independent legacy/modern update outcomes");
        var currentHtml=html.Replace("Token 单位：亿","Token：亿").Replace("pro-5x","pro-100");
        Assert(((Dictionary<string,object>)ModelDialReferences.Parse(currentHtml)["100"]).Count==2,"Current Pro 100 IDs and shortened token caption");
        bool wrongUnit=false;try{ModelDialReferences.Parse(currentHtml.Replace("Token：亿","Token：万"));}catch(InvalidDataException){wrongUnit=true;}
        Assert(wrongUnit,"Current caption still rejects wrong units");
        Console.WriteLine("PASS current and previous captions and Pro 100 row IDs remain strict");
        var canonical=File.ReadAllText(args[1]);
        var migrated=ReadLegacy(currentHtml,url=>canonical);
        var migratedTokens=(Dictionary<string,object>)migrated["models"];var migratedUsd=(Dictionary<string,object>)migrated["apiModels"];
        Assert((double)migratedTokens["gpt-6-astra"]==876923076.9230769d&&(double)migratedTokens["gpt-6.1-sol"]==4707692307.692307d,"Use explicit current weekly values, never monthly or a derived replacement");
        Assert((double)migratedUsd["gpt-6-astra"]==1337.076923076923d&&(double)migratedUsd["gpt-6.1-sol"]==961.8461538461538d,"Current weekly USD retains source precision");
        ReadLegacy(currentHtml,url=>canonical.PadRight(4 * 1024 * 1024));
        Console.WriteLine("PASS proven 20x migration and identical duplicate literal rows in measured larger assets");
        var metadataOnly="[{\"id\":\"openai-pro-200-gpt-6-astra\",\"group\":\"OpenAI\",\"plan\":\"Pro 200\"},{\"id\":\"openai-pro-200-gpt-6.1-sol\",\"group\":\"OpenAI\",\"plan\":\"Pro 200\"}]";
        int metadataCandidates=0;ReadLegacy(currentHtml,url=>++metadataCandidates==1?metadataOnly:canonical);
        Assert(metadataCandidates==2,"Canonical metadata-only modules are skipped before parsing literal quota records");
        bool dataRejected=false;int invalidCandidates=0;
        try{ReadLegacy(currentHtml,url=>++invalidCandidates==1?canonical.Replace("\"allowance_multiplier\":2","\"allowance_multiplier\":1"):canonical);}catch(InvalidDataException){dataRejected=true;}
        Assert(dataRejected&&invalidCandidates==1,"A real quota data module failing validation must not fall through to another candidate");
        Console.WriteLine("PASS metadata-only canonical IDs do not mask data modules and real data errors are not swallowed");
        foreach(var bad in new[]{canonical.Replace("replace(/^openai-pro-20x-","replace(/^not-a-migration-"),canonical.Replace("OpenAI:Pro 20x","OpenAI:Other"),
            canonical.Replace("\"archive\":false","\"archive\":true"),canonical.Replace("\"conflict\":false","\"conflict\":true"),
            canonical.Replace("\"allowance_multiplier\":2","\"allowance_multiplier\":1"),canonical.Replace("gpt-6-astra-20261005","gpt-6.1-sol-20261005"),
            canonical.Replace("876923076.9230769","438461538.4615384"),canonical.Replace("weekly_tokens","month_only"),
            canonical+canonical.Replace("876923076.9230769","876923077"),canonical.PadRight(4 * 1024 * 1024 + 1)})
        {bool rejected=false;try{ReadLegacy(currentHtml,url=>bad);}catch(InvalidDataException){rejected=true;}Assert(rejected,"Reject unproven, conflicting, reduced or oversized canonical data");}
        bool htmlBound=false;try{ModelDialReferences.ReadWeeklyAsset(new string(' ',1048577),url=>{throw new Exception("Oversized HTML must not request assets");});}catch(InvalidDataException){htmlBound=true;}
        Assert(htmlBound,"HTML and scripts remain independently bounded");
        Console.WriteLine("PASS migration proof, same-model projection, archive flags, duplicates and independent response limits");
        var modern62 = currentHtml.Replace("gpt-6-astra","gpt-6.2-astra").Replace("gpt-6.1-sol","gpt-6.2-sol");
        var modern63 = modern62.Replace("gpt-6.2-astra","gpt-6.3-astra");
        var catalog63 = ModelDialReferences.Parse(modern63);
        Assert((double)((Dictionary<string,object>)catalog63["plus"])["gpt-6.3-astra"]==438000000,
            "Accept a catalog replacing all earlier Astra rows with 6.3");
        Assert(ModelDialReferences.Parse(modern63.Replace("gpt-6.2-sol","gpt-6.4-sol")).Count==4,
            "Future GPT-6 Sol rows also qualify");
        Console.WriteLine("PASS 6.3 Astra and future GPT-6 Sol catalogs");
        var currentPro62 = "{\"id\":\"openai-pro-200-gpt-6.2-astra\",\"provider\":\"openai\",\"plan\":\"Pro 200\",\"currency\":\"USD\",\"monthly_price\":200,\"record_status\":\"current\",\"weekly_tokens\":1696798125.732136,\"weekly_api_equivalent_usd\":1337.076923076923,\"archive\":false}";
        var source62 = canonical + currentPro62;
        var model62Root = Path.Combine(root,"gpt62");
        Directory.CreateDirectory(model62Root);
        var model62State=ModelDialReferences.Check(model62Root,now,()=>modern62,url=>source62);
        Assert(model62State["errorCode"]==null&&model62State["legacyErrorCode"]==null,"Current 6.2-only source and canonical legacy data both update");
        ModelDialReferences.Check(model62Root,now.AddMinutes(1),()=>{throw new Exception("A fresh cache must not fetch");});
        foreach(var tier in new[]{"plus","100","200","500"})
        {
            var selected62=ModelDialReferences.Snapshot(tier=="plus"?"plus":"pro",tier);
            Assert((string)selected62["selectedPlan"]==(tier=="plus"?"plus":"pro"+tier)&&
                (string)selected62["referenceKind"]=="current","Current tier retains its own identity");
            var tokens62=(Dictionary<string,object>)selected62["models"];
            var usd62=(Dictionary<string,object>)selected62["apiModels"];
            Assert((double)tokens62["gpt-6.2-astra"]==438000000&&(double)tokens62["gpt-6.2-sol"]==2354000000,"Direct 6.2 token references survive cache reload");
            Assert((double)usd62["gpt-6.2-astra"]==669&&(double)usd62["gpt-6.2-sol"]==481,"Direct 6.2 API references survive cache reload");
        }
        var alias62=ModelDialReferences.Snapshot("pro","200-current");
        Assert((string)alias62["selectedPlan"]=="pro200" && (string)alias62["referenceKind"]=="current","Old selection reads the current Pro 200 catalog");
        var historicalPro62=currentPro62.Replace("openai-pro-200-","openai-pro-20x-").Replace("\"Pro 200\"","\"Pro 20x\"").Replace("\"current\"","\"historical\"");
        ModelDialReferences.Check(model62Root,now.AddDays(1),()=>modern62,url=>source62+historicalPro62);
        var cached62=ModelDialReferences.Check(model62Root,now.AddDays(1).AddMinutes(1),()=>{throw new Exception("A fresh cache must not fetch");});
        Assert(((Dictionary<string,object>)ModelDialReferences.Snapshot("pro","200")["models"]).ContainsKey("gpt-6.2-sol"),"Legacy rows never displace the current catalog");
        var legacySelected62=(Dictionary<string,object>)cached62["legacy"];
        var legacy62=(Dictionary<string,object>)legacySelected62["models"];
        var legacyUsd62=(Dictionary<string,object>)legacySelected62["apiModels"];
        Assert((double)legacy62["gpt-6.2-astra"]==1696798125.732136d&&(double)legacyUsd62["gpt-6.2-astra"]==1337.076923076923d,"Explicit historical 6.2 data may be used and cached");
        Assert(!legacy62.ContainsKey("gpt-6.2-sol"),"Current Sol stays out of historical data");
        bool mislabeled=false;
        try{ReadLegacy(modern62,url=>source62+currentPro62.Replace("openai-pro-200-","openai-pro-20x-"));}
        catch(InvalidDataException){mislabeled=true;}
        Assert(mislabeled,"A legacy ID alone cannot disguise a current Pro 200 payload");
        Console.WriteLine("PASS direct 6.2 weekly references, legacy isolation and explicit historical cache round trip");
        var independent=Path.Combine(root,"independent");Directory.CreateDirectory(independent);
        ModelDialReferences.Check(independent,now,()=>html,fetchAsset);
        var refreshedLegacy=ModelDialReferences.Check(independent,now.AddDays(1),()=>currentHtml.Replace("Token：亿","Token：万"),url=>canonical);
        var current200=ModelDialReferences.Snapshot("pro","200");var failedModern=ModelDialReferences.Snapshot("pro","100");
        Assert((string)current200["status"]=="stale"&&(string)current200["lastSuccessAt"]==now.ToString("o"),"Pro 200 retains last current catalog on failure");
        Assert((string)((Dictionary<string,object>)refreshedLegacy["legacy"])["checkedAt"]==now.AddDays(1).ToString("o"),"Modern parse failure still allows independent legacy refresh");
        Assert((string)failedModern["status"]=="stale"&&(string)failedModern["lastSuccessAt"]==now.ToString("o"),"Modern failure retains its own success time");
        var independentFailure=ModelDialReferences.Check(independent,now.AddDays(1).AddHours(1),()=>currentHtml,url=>"invalid legacy asset");
        Assert((string)ModelDialReferences.Snapshot("pro","100")["lastSuccessAt"]==now.AddDays(1).AddHours(1).ToString("o"),"Modern refresh does not depend on legacy success");
        Assert((string)ModelDialReferences.Snapshot("pro","200")["lastSuccessAt"]==now.AddDays(1).AddHours(1).ToString("o")&&(string)ModelDialReferences.Snapshot("pro","200")["status"]=="ok","Legacy failure does not affect Pro 200");
        Assert((string)((Dictionary<string,object>)independentFailure["legacy"])["checkedAt"]==now.AddDays(1).ToString("o"),"Legacy failure retains its independent check time");
        Assert((int)independentFailure["failureCount"]==0&&(string)independentFailure["nextCheckAt"]==now.AddDays(2).AddHours(1).ToString("o"),"A good primary catalog keeps its daily schedule through a legacy failure");
        var tokenOnly=ModelDialReferences.CollectWeekly(Fixture().Replace("API 等值<!-- --> ≈ $","API 等值<!-- --> ≈ X"),null,now);
        Assert(tokenOnly.ContainsKey("plans")&&!tokenOnly.ContainsKey("apiPlans"),"Missing API-equivalent data does not discard verified token values");
        CheckReferenceRedirect(true);CheckReferenceRedirect(false);
        Console.WriteLine("PASS token-only references and bounded same-origin redirects");
        Console.WriteLine("PASS modern and legacy source results and success timestamps are independent in both directions");
        int retryCalls=0;var retryRoot=Path.Combine(root,"retry");Directory.CreateDirectory(retryRoot);
        Func<string> offline=()=>{retryCalls++;throw new WebException("synthetic offline");};
        var retry1=ModelDialReferences.Check(retryRoot,now,offline);
        ModelDialReferences.Check(retryRoot,now.AddMinutes(59),offline);Assert(retryCalls==1,"First failure waits one hour");
        var retry2=ModelDialReferences.Check(retryRoot,now.AddHours(1),offline);
        ModelDialReferences.Check(retryRoot,now.AddHours(4).AddTicks(-1),offline);Assert(retryCalls==2,"Second failure waits three hours");
        var retry3=ModelDialReferences.Check(retryRoot,now.AddHours(4),offline);
        ModelDialReferences.Check(retryRoot,now.AddHours(10).AddTicks(-1),offline);Assert(retryCalls==3,"Third failure waits six hours");
        var retry4=ModelDialReferences.Check(retryRoot,now.AddHours(10),offline);Assert((int)retry4["failureCount"]==3&&(string)retry4["nextCheckAt"]==now.AddHours(16).ToString("o"),"Failure retry caps at six hours");
        var recovered=ModelDialReferences.Check(retryRoot,now.AddHours(16),()=>currentHtml,url=>canonical);
        Assert((int)recovered["failureCount"]==0&&(string)recovered["nextCheckAt"]==now.AddHours(40).ToString("o"),"Both-source success restores daily checks");
        var persisted=(Dictionary<string,object>)Json.DeserializeObject(File.ReadAllText(Path.Combine(retryRoot,"modeldial-state.json")));
        Assert((int)persisted["failureCount"]==0,"Success reset persists");
        Console.WriteLine("PASS persistent 1/3/6-hour failure retries and 24-hour success cadence");
        var migrationRoot=Path.Combine(root,"failed-old-cache");Directory.CreateDirectory(migrationRoot);
        File.WriteAllText(Path.Combine(migrationRoot,"modeldial-state.json"),Json.Serialize(new Dictionary<string,object>{{"lastAttemptAt",now.ToString("o")},{"errorCode","REFERENCE_CHECK_FAILED"}}));
        int migratedCalls=0;var migratedState=ModelDialReferences.Check(migrationRoot,now.AddMinutes(59),()=>{migratedCalls++;return currentHtml;},url=>canonical);
        Assert(migratedCalls==0&&(int)migratedState["failureCount"]==1&&(string)migratedState["nextCheckAt"]==now.AddHours(1).ToString("o"),"Old failures migrate without erasing or moving the attempt timestamp");
        ModelDialReferences.Check(migrationRoot,now.AddHours(1),()=>{migratedCalls++;return currentHtml;},url=>canonical);Assert(migratedCalls==1,"Migrated old failure retries when due");
        Console.WriteLine("PASS old failed caches acquire a bounded retry without fake timestamps or deletion");
        var weeklyRows=new List<object>();
        foreach(var tier in new[]{"plus","100","200","500"})
        foreach(var model in new[]{"gpt-6.2-astra","gpt-6.2-sol"}) weeklyRows.Add(new Dictionary<string,object>{
          {"id","openai-"+(tier=="plus"?tier:"pro-"+tier)+"-"+model},{"provider","openai"},{"plan",tier=="plus"?"Plus":"Pro "+tier},
          {"monthly_price",tier=="plus"?20:int.Parse(tier)},{"currency","USD"},{"record_status","current"},{"archive",false},{"conflict",false},
          {"weekly_tokens",1200123456d},{"weekly_api_equivalent_usd",669.13d},{"tokens",4200000000d}});
        var raw=Json.Serialize(weeklyRows)+LegacyFixture();
        var rebuiltHtml="<script src=\"/_next/static/chunks/data-renamed.js\"></script><script src=\"/_next/static/chunks/metadata.js\"></script>"+
            html.Replace("period=week","period=month").Replace("\"SubscriptionPage\"","\"MovedSubscriptionPage\"");
        const int block = 64 * 1024;
        var largePage = ModelDialReferences.ReadEvidence(new StringReader(new string(' ', 32 * block - 4) + rebuiltHtml), true);
        var largeScript = ModelDialReferences.ReadEvidence(new StringReader(new string(' ', 256 * block - 6) + raw), false);
        var streamed = ModelDialReferences.CollectWeekly(largePage, url => largeScript, now);
        Assert(largePage.Length < block && largeScript.Length < block, "Unrelated page and bundle content is discarded");
        Assert(Json.Serialize(streamed) == Json.Serialize(ModelDialReferences.CollectWeekly(rebuiltHtml, url => raw, now)),
            "Split script tags and row IDs preserve complete current and legacy data");
        var compactPage = ModelDialReferences.ReadEvidence(new StringReader(html), true);
        Assert(Json.Serialize(ModelDialReferences.Parse(compactPage)) == Json.Serialize(ModelDialReferences.Parse(html)),
            "HTML-only weekly references survive extraction");
        var compactCanonical = ModelDialReferences.ReadEvidence(new StringReader(canonical), false);
        ReadLegacy(compactPage, url => compactCanonical);
        var lateConflict = ModelDialReferences.ReadEvidence(new StringReader(raw + new string(' ', 80 * block) +
            raw.Replace("1200123456", "1200123457")), false);
        bool conflictRejected = false;
        try { ModelDialReferences.CollectWeekly(largePage, url => lateConflict, now); }
        catch (InvalidDataException) { conflictRejected = true; }
        Assert(conflictRejected, "Conflicting rows beyond the old download limit must not be ignored");
        bool truncated = false;
        try { ModelDialReferences.ReadEvidence(new StringReader(raw + "{\"id\":\"openai-plus-gpt-6-astra\","), false); }
        catch (InvalidDataException) { truncated = true; }
        Assert(truncated, "A truncated final row invalidates the script");
        Console.WriteLine("PASS streaming large pages and bundles, split records, migration, late conflicts and truncation");
        var longManifest = new StringBuilder("[");
        for (int i = 0; i < 32000; i++) longManifest.Append("\\\"/_next/static/chunks/part").Append(i).Append(".js\\\",");
        longManifest.Append("\\\"/_next/static/chunks/part31998.js\\\",\\\"https://evil.test/foreign.js\\\"],\\\"SubscriptionPage\\\"");
        longManifest.Append("[\"/_next/static/chunks/wrong.js\"],\"OtherPage\"<script src=\"/_next/static/chunks/fallback.js\"></script>");
        var compactManifest = ModelDialReferences.ReadEvidence(new StringReader(longManifest.ToString()), true);
        var visited = new List<string>();
        ModelDialReferences.ReadWeeklyAsset(compactManifest, url => { visited.Add(url); return visited.Count == 16 ? raw : "metadata"; });
        Assert(compactManifest.Length < block && visited.Distinct().Count() == 16 &&
            visited[0] == "https://modeldial.com/_next/static/chunks/part31998.js" &&
            visited[1] == "https://modeldial.com/_next/static/chunks/part31999.js" &&
            visited[15] == "https://modeldial.com/_next/static/chunks/part31984.js",
            "Long escaped manifests preserve reverse distinct same-origin priority across blocks");
        var oversizedNote = new string('x', block * 2);
        var unrelatedScript = "{\"id\":\"openai-plus-gpt-5-other\",\"description\":\"" + oversizedNote + "\"}";
        var unrelatedLink = "<a href=\"?calc_row=openai-pro-100-gpt-6-astra-extra&period=week\">" + oversizedNote + "</a>";
        var filtered = ModelDialReferences.ReadEvidence(new StringReader(unrelatedScript + raw), false);
        var filteredPage = ModelDialReferences.ReadEvidence(new StringReader(unrelatedLink + rebuiltHtml), true);
        Assert(Json.Serialize(ModelDialReferences.CollectWeekly(filteredPage, url => filtered, now)) == Json.Serialize(streamed),
            "Oversized unrelated models cannot invalidate verified records");
        Console.WriteLine("PASS long subscription manifests and oversized unrelated models");
        int rotationScans=0;
        var rebuilt=ModelDialReferences.CollectWeekly(rebuiltHtml,url=>++rotationScans==1?"metadata only":raw,now);
        Assert(rotationScans==2,"Continue past metadata to a renamed script tag when the manifest changes");
        var rebuiltPlans=(Dictionary<string,object>)rebuilt["plans"];
        Assert((double)((Dictionary<string,object>)rebuiltPlans["500"])["gpt-6.2-astra"]==1200123456d,"Use full-precision raw weekly value when HTML is monthly");
        var nine=new StringBuilder("[");for(int i=0;i<9;i++)nine.Append((i==0?"":",")+"\"/_next/static/chunks/part"+i+".js\"");nine.Append("],\"SubscriptionPage\"");
        rotationScans=0;ModelDialReferences.CollectWeekly(nine.ToString(),url=>++rotationScans==9?raw:"metadata only",now);
        Assert(rotationScans==9,"The ninth asset is still eligible under the bounded scan");
        Console.WriteLine("PASS raw weekly catalog across monthly HTML, renamed assets and expanded manifest");
        string published=Json.Serialize(rebuilt);
        var feedRoot=Path.Combine(root,"published-feed");Directory.CreateDirectory(feedRoot);
        var feed=ModelDialReferences.Check(feedRoot,now.AddHours(2),()=>{throw new Exception("Complete feed must not read HTML");},null,()=>published);
        Assert((int)feed["failureCount"]==0&&(string)feed["lastSuccessAt"]==now.ToString("o"),"Read the complete feed without changing the real verification date");
        Assert((double)((Dictionary<string,object>)ModelDialReferences.Snapshot("pro","200-current")["models"])["gpt-6.2-astra"]==1200123456d &&
            ((Dictionary<string,object>)ModelDialReferences.Snapshot("pro","200")["models"]).ContainsKey("gpt-6.2-astra"),"Both 200 selections use the current feed");
        var fallbackAt=now.AddHours(27);
        var fallback=ModelDialReferences.Check(feedRoot,fallbackAt,()=>rebuiltHtml,url=>raw,()=>published.Replace("\"period\":\"week\"","\"period\":\"month\""));
        Assert((string)fallback["lastSuccessAt"]==fallbackAt.ToString("o"),"An incompatible feed falls back to verified upstream");
        var retained=ModelDialReferences.Check(feedRoot,fallbackAt.AddDays(1),()=>{throw new WebException("offline");},null,()=>published);
        Assert((string)retained["lastSuccessAt"]==fallbackAt.ToString("o")&&retained["errorCode"]!=null,"Old feed and failed upstream retain the last verified result");
        Console.WriteLine("PASS versioned weekly feed priority, date preservation, compatibility fallback and stale cache");
        // Dated current catalog rows coexist with historical undate-suffixed rows and archived snapshots.
        var datedRows=new List<object>();
        foreach(var tier in new[]{"plus","100","200","500"})
        foreach(var model in new[]{"gpt-6.2-astra","gpt-6.2-sol"}) {
            var prefix="openai-"+(tier=="plus"?tier:"pro-"+tier)+"-"+model;
            var planLabel=tier=="plus"?"Plus":"Pro "+tier;
            var price=tier=="plus"?20:int.Parse(tier);
            datedRows.Add(new Dictionary<string,object>{
              {"id",prefix},{"provider","openai"},{"plan",planLabel+" · Nov 20 pre-fix"},
              {"monthly_price",price},{"currency","USD"},{"record_status","historical"},{"archive",false},{"conflict",false},
              {"weekly_tokens",999999999d},{"weekly_api_equivalent_usd",999d}});
            datedRows.Add(new Dictionary<string,object>{
              {"id",prefix+"-20261005"},{"provider","openai"},{"plan",planLabel+" · Oct 2026"},
              {"monthly_price",price},{"currency","USD"},{"record_status","current"},{"archive",true},{"conflict",false},
              {"weekly_tokens",888888888d},{"weekly_api_equivalent_usd",888d}});
            datedRows.Add(new Dictionary<string,object>{
              {"id",prefix+"-20261208"},{"provider","openai"},{"plan",planLabel},
              {"monthly_price",price},{"currency","USD"},{"record_status","current"},{"archive",false},{"conflict",false},
              {"weekly_tokens",tier=="plus"?59825960.84d:1211998661.24d},{"weekly_api_equivalent_usd",tier=="plus"?47.14d:955.05d}});
        }
        var datedAsset=Json.Serialize(datedRows)+LegacyFixture();
        var datedCollected=ModelDialReferences.CollectWeekly(rebuiltHtml,url=>datedAsset,now);
        var datedPlans=(Dictionary<string,object>)datedCollected["plans"];
        var datedApi=(Dictionary<string,object>)datedCollected["apiPlans"];
        Assert(Math.Abs((double)((Dictionary<string,object>)datedPlans["plus"])["gpt-6.2-astra"]-59825960.84d)<1e-6 &&
            Math.Abs((double)((Dictionary<string,object>)datedApi["plus"])["gpt-6.2-astra"]-47.14d)<1e-6,"Dated current rows selected over historical and archived rows");
        var conflictingDated=datedAsset.Replace("\"record_status\":\"historical\"","\"record_status\":\"current\"").Replace(" · Nov 20 pre-fix","");
        var conflictCaught=false;
        try {
            var bad=ModelDialReferences.CollectWeekly(rebuiltHtml,url=>conflictingDated,now);
            conflictCaught=!bad.ContainsKey("plans");
        } catch(InvalidDataException) { conflictCaught=true; }
        Assert(conflictCaught,"Conflicting active current rows for the same tier and model are rejected");
        Console.WriteLine("PASS dated current catalog rows, historical/archived filtering and conflict rejection");
        // Upgraded Helper bypasses previous version's failure backoff immediately, and manual force respects 10s guard.
        var upgradeRoot=Path.Combine(root,"upgrade-backoff");Directory.CreateDirectory(upgradeRoot);
        File.WriteAllText(Path.Combine(upgradeRoot,"modeldial-state.json"),Json.Serialize(new Dictionary<string,object>{
            {"lastAttemptAt",now.ToString("o")},{"errorCode","REFERENCE_CHECK_FAILED"},{"legacyErrorCode","REFERENCE_CHECK_FAILED"},{"failureCount",3}
        }));
        int upgradeCalls=0;
        var upgraded=ModelDialReferences.Check(upgradeRoot,now.AddMinutes(2),()=>{upgradeCalls++;return rebuiltHtml;},url=>datedAsset);
        Assert(upgradeCalls==1 && upgraded["errorCode"]==null && (int)upgraded["failureCount"]==0 && (string)upgraded["parserVersion"]==ProductVersion,
            "Upgraded Helper retries legacy failureCount backoff immediately");
        var errorsRoot=Path.Combine(root,"failure-reasons");Directory.CreateDirectory(errorsRoot);
        ModelDialReferences.Check(errorsRoot,now,()=>rebuiltHtml,url=>{throw new WebException("offline");});
        Assert((string)ModelDialReferences.Snapshot("plus",null)["referenceErrorCode"]=="REFERENCE_NETWORK","Asset download failed");
        ModelDialReferences.Check(errorsRoot,now.AddDays(1),()=>rebuiltHtml,url=>raw.Replace("weekly_tokens","invalid_tokens"));
        Assert((string)ModelDialReferences.Snapshot("plus",null)["referenceErrorCode"]=="REFERENCE_INVALID","Invalid data does not look like a network fault");
        ModelDialReferences.Check(errorsRoot,now.AddDays(2),()=>rebuiltHtml,url=>raw);
        Assert(ModelDialReferences.Snapshot("plus",null)["referenceErrorCode"]==null,"Verified data clears the error");
        Console.WriteLine("PASS network, source, validation and recovery diagnostics");
        var forceRoot=Path.Combine(root,"force-retry");Directory.CreateDirectory(forceRoot);
        int forceCalls=0;
        ModelDialReferences.Check(forceRoot,now,()=>{forceCalls++;throw new WebException("offline");});
        ModelDialReferences.Check(forceRoot,now.AddSeconds(5),()=>{forceCalls++;return rebuiltHtml;},url=>datedAsset,null,true);
        Assert(forceCalls==1,"Manual reference refresh honors 10-second anti-spam guard");
        var forced=ModelDialReferences.Check(forceRoot,now.AddSeconds(11),()=>{forceCalls++;return rebuiltHtml;},url=>datedAsset,null,true);
        Assert(forceCalls==2 && forced["errorCode"]==null && (int)forced["failureCount"]==0,"Manual reference refresh bypasses 1h failure backoff after 10 seconds");
        Console.WriteLine("PASS upgrade failure-backoff reset and manual forced refresh with 10-second guard");
        // Startup read-only Warm loads existing cache, preserves backoff and never writes disk or unpauses idle polling.
        Assert(ModelDialReferences.Paused,"Idle helper keeps ModelDialReferences paused");
        var missingWarm=Path.Combine(root,"warm-missing");Directory.CreateDirectory(missingWarm);
        var warmedEmpty=ModelDialReferences.Warm(missingWarm,now);
        Assert(!ModelDialReferences.HasPlans && warmedEmpty["plans"]==null && !File.Exists(Path.Combine(missingWarm,"modeldial-state.json")),
            "Warm on missing cache stays empty without writing disk");
        var validStatePath=Path.Combine(forceRoot,"modeldial-state.json");
        var validBytesBefore=File.ReadAllBytes(validStatePath);
        var validWriteBefore=File.GetLastWriteTimeUtc(validStatePath);
        ModelDialReferences.Warm(forceRoot,now.AddMinutes(5));
        Assert(ModelDialReferences.HasPlans && (string)ModelDialReferences.Snapshot("plus",null)["status"]=="ok" &&
            ModelDialReferences.Snapshot("plus",null)["nextCheckAt"]!=null &&
            File.ReadAllBytes(validStatePath).SequenceEqual(validBytesBefore) &&
            File.GetLastWriteTimeUtc(validStatePath)==validWriteBefore,
            "Warm loads valid cache read-only without rewriting modeldial-state.json");
        var backoffWarm=Path.Combine(root,"warm-backoff");Directory.CreateDirectory(backoffWarm);
        int backoffCalls=0;
        ModelDialReferences.Check(backoffWarm,now,()=>{backoffCalls++;throw new WebException("offline");});
        var failedBytes=File.ReadAllBytes(Path.Combine(backoffWarm,"modeldial-state.json"));
        var warmedFailed=ModelDialReferences.Warm(backoffWarm,now.AddMinutes(10));
        Assert(!ModelDialReferences.HasPlans && (string)warmedFailed["errorCode"]=="REFERENCE_NETWORK" &&
            (string)warmedFailed["nextCheckAt"]==now.AddHours(1).ToString("o") &&
            File.ReadAllBytes(Path.Combine(backoffWarm,"modeldial-state.json")).SequenceEqual(failedBytes),
            "Warm preserves failed backoff deadline read-only");
        long revBefore=ModelDialReferences.Revision;
        ModelDialReferences.Check(backoffWarm,now.AddMinutes(30),()=>{backoffCalls++;return rebuiltHtml;},url=>datedAsset);
        Assert(backoffCalls==1 && ModelDialReferences.Revision==revBefore,"Non-due check after Warm respects backoff and does not bump revision");
        ModelDialReferences.Check(backoffWarm,now.AddHours(1),()=>{backoffCalls++;return rebuiltHtml;},url=>datedAsset);
        Assert(backoffCalls==2 && ModelDialReferences.HasPlans && ModelDialReferences.Revision>revBefore,"Due check after backoff succeeds and advances revision");
        Console.WriteLine("PASS read-only Warm prewarm, backoff reuse and revision gating");
    }
__METHODS__
}
'@
$root = Join-Path (Join-Path $PSScriptRoot '..\.runtime-test') ('modeldial-regressions-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$codePath = Join-Path $root 'regressions.cs'
$exePath = Join-Path $root 'regressions.exe'
[IO.File]::WriteAllText($codePath, $harness.Replace('__METHODS__', $methods), (New-Object Text.UTF8Encoding $false))
$csc = Resolve-RoslynCsc
& $csc /nologo /codepage:65001 /target:exe "/out:$exePath" /reference:System.dll /reference:System.Core.dll /reference:System.Web.Extensions.dll $codePath
if ($LASTEXITCODE -ne 0) { throw 'ModelDial fixture compilation failed' }
& $exePath $root (Join-Path $PSScriptRoot 'fixtures\modeldial-pro200-migration-20261103.js')
if ($LASTEXITCODE -ne 0) { throw 'ModelDial regression failed' }
$restartRoot=Join-Path $root 'restart';New-Item -ItemType Directory -Path $restartRoot | Out-Null
foreach($phase in @('seed','early','retry')) {
    & $exePath $restartRoot (Join-Path $PSScriptRoot 'fixtures\modeldial-pro200-migration-20261103.js') $phase
    if($LASTEXITCODE -ne 0){throw ('ModelDial restart regression failed: '+$phase)}
}
if($PublicFixtureRoot) {
    $publicRoot=Join-Path $root 'public';New-Item -ItemType Directory -Path $publicRoot | Out-Null
    & $exePath $publicRoot (Join-Path $PSScriptRoot 'fixtures\modeldial-pro200-migration-20261103.js') public ([IO.Path]::GetFullPath($PublicFixtureRoot))
    if($LASTEXITCODE -ne 0){throw 'Saved public-source offline regression failed'}
}
