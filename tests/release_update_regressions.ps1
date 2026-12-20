# Isolated .NET Framework tests; production GitHub and login data are never accessed.
param([switch]$DevelopmentBuild)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$source = Get-HelperModuleBody CodexNativeQuotaPatch.Core
$methods = Get-HelperModuleBody ReleaseUpdates
$loop = Get-HelperModuleSection CodexNativeQuotaPatch.Core 'Update checks'
$methods += $loop.Replace('Task.Delay(', 'HintDelay(').Replace('DateTimeOffset.UtcNow', 'Clock').Replace('ReleaseUpdates.Fetch', 'BackgroundFetch').Replace('UpdateDeadlineChanged.WaitAsync(delay)', 'Advance(delay)').Replace('System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()', 'Online')
$version = [regex]::Match($source, '\bconst string ProductVersion = "([^"]+)";').Groups[1].Value
$installer = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '..\install.ps1')
$installVersion = [regex]::Match($installer, '\$releaseTag = ''v([^'']+)''').Groups[1].Value
if (-not $version -or -not $installVersion) { throw 'Missing Helper or installer version' }
if ($version -ne $installVersion) {
  if (-not $DevelopmentBuild) { throw 'Helper version and pinned release installer disagree' }
  Write-Output "Development Helper $version; installer is still pinned to $installVersion."
}
$harness = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
public static class ReleaseUpdateRegressions
{
    private const string ProductVersion = "__VERSION__";
    private const int IoDeadlineMilliseconds = 500;
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer(); } }
    private sealed class NetworkConfigurationException : Exception { }
    private static Dictionary<string, object> ReadNetworkSettings() { return new Dictionary<string, object>(); }
    private static IWebProxy SettingsProxy(Dictionary<string, object> settings, Dictionary<string, object> diagnosis) { return null; }
    private static string StringValue(Dictionary<string, object> data, string key) { object value; return data.TryGetValue(key, out value) ? value as string : null; }
    private static void Check(bool ok, string label) { if (!ok) throw new Exception(label); }
    private static Dictionary<string, object> Release(string version) { return new Dictionary<string, object> { {"tag_name","v"+version},{"draft",false},{"prerelease",false},{"html_url","https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v"+version} }; }
    private static DateTimeOffset Clock;
    private static bool Online;
    private static Func<Dictionary<string,object>> BackgroundFetch;
    private static volatile int waits;
    private static TimeSpan delaySeen;
    private static Task Advance(TimeSpan delay) {
        var timer = UpdateDeadlineChanged.WaitAsync(delay);
        delaySeen = delay;
        waits++;
        return timer;
    }
    private static void Tick(TimeSpan expected) {
        Check(delaySeen == expected, "Unexpected background check delay: " + delaySeen);
        Clock += delaySeen;
        var seen = waits;
        UpdateDeadlineChanged.Release();
        Check(SpinWait.SpinUntil(()=>waits>seen,3000),"Background timer did not rearm");
    }
    private static SemaphoreSlim poll = new SemaphoreSlim(0);
    private static volatile int hintWaits;
    private static Task HintDelay(TimeSpan delay) {
        Check(delay==(hintWaits==0 ? TimeSpan.FromSeconds(30) : TimeSpan.FromMinutes(5)), "Unexpected public hint interval");
        hintWaits++;
        return poll.WaitAsync();
    }
    private static int errors, queued;
    private static void LogStartup(string stage, int pid, Exception e) { errors++; }
    private static class SelfUpdates {
        public static void Launch() {}
        public static void QueueRequired(string root, string target, Func<Dictionary<string,object>> fetch, Func<IWebProxy> proxy, Action launch) {
            Check(target=="99.0.0","Wrong background install target");
            queued++;
        }
    }
    public static void Run(string root)
    {
        var now = new DateTimeOffset(2026,10,28,3,0,0,TimeSpan.Zero); int calls=0;
        Func<Dictionary<string, object>> fetch=()=>{calls++;return Release("2.10.0");};
        foreach(var text in new[]{"0.1.0","2.5.1","2.10.0","10.0.0"}) Check(ReleaseUpdates.ValidVersion(text),"Stable version accepted");
        foreach(var text in new[]{"2.5","02.5.1","2.5.1.0","2.5.1-beta","v2.5.1","2147483648.0.0","2.5.1\n","2.5.1+build"}) Check(!ReleaseUpdates.ValidVersion(text),"Ambiguous version rejected");
        Console.WriteLine("PASS stable version validation");
        foreach(var key in new[]{"draft","prerelease","tag_name","html_url"}) {
            var bad=Release("2.10.0");bad[key]=key=="draft"||key=="prerelease"?(object)true:key=="tag_name"?(object)"v2.10.0-rc.1":(object)"https://example.com/update";
            bool rejected=false;try{ReleaseUpdates.Parse(bad);}catch(InvalidDataException){rejected=true;}Check(rejected,"Untrusted release rejected");
        }
        Console.WriteLine("PASS stable release and URL boundary");
        var requiredRoot = Directory.CreateDirectory(Path.Combine(root, "required")).FullName;
        var marked = Release("99.0.0");
        var marker = new Dictionary<string, object> { {"name","codex-usage-card.required-update.txt"}, {"state","uploaded"} };
        var archive = new Dictionary<string, object> { {"name","codex-usage-card.skill.zip"}, {"state","uploaded"} };
        marked["assets"] = new object[] { marker };
        Check(!(bool)ReleaseUpdates.Parse(marked)["requiredUpdate"], "A marker alone is insufficient");
        marked["assets"] = new object[] { marker, archive };
        marker["state"] = "starter";
        Check(!(bool)ReleaseUpdates.Parse(marked)["requiredUpdate"], "An unfinished upload cannot mark a required update");
        marker["state"] = "uploaded";
        var unattended = Directory.CreateDirectory(Path.Combine(root,"unattended")).FullName;
        int backgroundCalls=0;
        Clock=now;
        BackgroundFetch=()=>{
            backgroundCalls++;
            if(backgroundCalls==1) throw new WebException("offline",WebExceptionStatus.ConnectFailure);
            return backgroundCalls==2 ? marked : Release("99.1.0");
        };
        var loop=RunUpdateChecksAsync(unattended);
        Check(hintWaits==1,"Public check starts without a login");
        poll.Release();
        Check(SpinWait.SpinUntil(()=>hintWaits==2,3000),"Offline public check rearms");
        Tick(TimeSpan.FromSeconds(15));
        Check(backgroundCalls==0 && !File.Exists(Path.Combine(unattended,"release-state.json")),"Disconnected startup skips HTTP and writes");
        Online=true;
        Tick(TimeSpan.FromMinutes(15));
        Check(backgroundCalls==1 && queued==0,"Failed connection cannot install");
        Tick(TimeSpan.FromMinutes(15));
        Check(backgroundCalls==2 && queued==1,"Headless recovery installs a fresh required update");
        CheckForUpdates(unattended,false);
        Check(backgroundCalls==2 && queued==1,"Desktop shares the background check without installing twice");
        Tick(TimeSpan.FromHours(1));
        Check(backgroundCalls==3 && queued==1 && errors==0 && !loop.IsCompleted,"Optional updates remain manual");
        Console.WriteLine("PASS headless startup, offline recovery, required install, shared window cooldown and optional release");
        Clock=Clock.AddMinutes(1);
        var beforeManual=waits;
        BackgroundFetch=()=>{backgroundCalls++;throw new WebException("deadline",WebExceptionStatus.RequestCanceled);};
        var manual=CheckForUpdates(unattended,true);
        Check((string)manual["errorCode"]=="UPDATE_OFFLINE" && SpinWait.SpinUntil(()=>waits>beforeManual,3000) &&
            delaySeen==TimeSpan.FromMinutes(15) && backgroundCalls==4,"Manual deadline promptly reschedules background without another fetch");
        BackgroundFetch=()=>{backgroundCalls++;return Release("broken");};
        Tick(TimeSpan.FromMinutes(15));
        var malformed=CheckForUpdates(unattended,false);
        Check(backgroundCalls==5 && queued==1 && errors==0 && (string)malformed["errorCode"]=="UPDATE_CHECK_FAILED" &&
            (string)malformed["latestVersion"]=="99.1.0","Malformed release keeps last success and cannot install");
        Console.WriteLine("PASS manual timeout reschedules background, invalid release preserves cache");
        string requiredTarget;
        BackgroundFetch=()=>{backgroundCalls++;return Release("99.0.0");};
        Tick(TimeSpan.FromHours(1));
        var seen=waits;
        foreach(var text in new[]{null, "", "v99.0.0", "99.0.0-rc", "99.0.0,100.0.0", "https://example.com", "1.0.0", ProductVersion})
            NotifyUpdateHint(text);
        Check(waits==seen && updateHintPending==0 && backgroundCalls==6,"Only newer stable version numbers may wake checks");
        Clock=Clock.AddMinutes(2);
        NotifyUpdateHint("99.0.0");
        Check(SpinWait.SpinUntil(()=>waits>seen,3000) && backgroundCalls==7 && queued==1,
            "Heartbeat bypasses hourly delay, but GitHub optional release cannot install");
        seen=waits;
        Clock=Clock.AddMinutes(2);
        for(int i=0;i<32;i++)NotifyUpdateHint("99.1."+i);
        Check(updateHintPending==0 && waits==seen && backgroundCalls==7,"Changing relay versions cannot repeatedly wake the scheduler");
        BackgroundFetch=()=>{backgroundCalls++;return marked;};
        ReleaseUpdates.Check(unattended,Clock,BackgroundFetch,false,out requiredTarget,true);
        Check(requiredTarget==null && backgroundCalls==7,"Rate limit survives scheduler restart");
        Clock=Clock.AddMinutes(3);
        var relay=new TcpListener(IPAddress.Loopback,0);relay.Start();
        HintEndpoint="http://127.0.0.1:"+((IPEndPoint)relay.LocalEndpoint).Port+"/v1/update";
        try {
            poll.Release();
            Check(SpinWait.SpinUntil(()=>relay.Pending(),3000),"No-sync public request missing");
            using(var client=relay.AcceptTcpClient())using(var stream=client.GetStream()){
                stream.ReadTimeout=2000;
                var reader=new StreamReader(stream);
                Check(reader.ReadLine()=="GET /v1/update HTTP/1.1","Anonymous version-only path");
                string line;while(!String.IsNullOrEmpty(line=reader.ReadLine()))
                    Check(!Regex.IsMatch(line,"^(Authorization|Cookie|X-Codex-.*):",RegexOptions.IgnoreCase),"No identity or sync headers");
                var reply=Json.Serialize(new {requiredVersion="100.0.0"});
                var bytes=Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: "+reply.Length+"\r\nConnection: close\r\n\r\n"+reply);
                stream.Write(bytes,0,bytes.Length);
            }
        } finally {relay.Stop();}
        Check(SpinWait.SpinUntil(()=>hintWaits==3,3000),"Public check rescheduled");
        poll.Release();
        Check(SpinWait.SpinUntil(()=>hintWaits==4,8000) && errors==0,"Relay outage does not stop checks");
        Console.WriteLine("PASS no-sync anonymous public hint, five-minute rearm and relay outage");
        Check(SpinWait.SpinUntil(()=>waits>seen,3000) && queued==2 && backgroundCalls==8 && delaySeen==TimeSpan.FromHours(1),
            "A fresh marker on the same release installs only the GitHub-confirmed target, not a relay-supplied version");
        Console.WriteLine("PASS heartbeat immediate recheck, optional release, persistent rate limit and GitHub-only confirmation");
        ReleaseUpdates.Check(requiredRoot, now, () => marked, false, out requiredTarget);
        Check(requiredTarget == "99.0.0", "Fresh marked stable release schedules automatic installation");
        ReleaseUpdates.Check(requiredRoot, now.AddMinutes(59), () => marked, false, out requiredTarget);
        Check(requiredTarget == null, "A cached marker cannot schedule another automatic install");
        ReleaseUpdates.Check(requiredRoot, now.AddHours(1), () => { throw new WebException("offline", WebExceptionStatus.ConnectFailure); }, false, out requiredTarget);
        Check(requiredTarget == null, "An offline check cannot revive a cached marker");
        ReleaseUpdates.Check(requiredRoot, now.AddHours(1).AddMinutes(15), () => Release("99.0.0"), false, out requiredTarget);
        Check(requiredTarget == null, "A release with the marker removed does not auto-install");
        foreach (var scenario in new[]{"offline","invalid","stale"}) {
            var fixture=Directory.CreateDirectory(Path.Combine(root,"hint-"+scenario)).FullName;
            ReleaseUpdates.Check(fixture,now,()=>{
                if(scenario=="offline")throw new WebException("offline",WebExceptionStatus.ConnectFailure);
                return Release(scenario=="invalid" ? "broken" : ProductVersion);
            },false,out requiredTarget,scenario=="stale");
            ReleaseUpdates.Check(fixture,now.AddMinutes(5),()=>marked,false,out requiredTarget,true);
            Check(requiredTarget=="99.0.0","Five-minute hint after "+scenario);
            ReleaseUpdates.Check(fixture,now.AddMinutes(9),()=>{throw new Exception("Duplicate hint fetched");},false,out requiredTarget,true);
            Check(requiredTarget==null,"Repeated hint cannot reinstall");
        }
        Console.WriteLine("PASS five-minute hint after offline, invalid and stale responses");
        var policyRoot = Directory.CreateDirectory(Path.Combine(root,"policy")).FullName;
        var pointer = new Dictionary<string,object> { {"name","codex-usage-card.required-update.txt"},{"state","uploaded"},{"label","v99.0.0"} };
        var policy = new Dictionary<string,object> { {"tag_name","required-policy"}, {"assets",new object[]{pointer}} };
        Func<string, Dictionary<string,object>> readTag = url => url.EndsWith("/required-policy") ? policy : marked;
        Check(ReleaseUpdates.ConfirmRetry("99.0.0",()=>Release("99.1.0"),readTag),"Retry original required version under optional latest");
        Check(!ReleaseUpdates.ConfirmRetry("99.0.0",()=>Release("99.1.0"),url=>url.EndsWith("/required-policy") ? policy : Release("99.0.0")),"Revoked marker blocks retry");
        var partialRoot = Directory.CreateDirectory(Path.Combine(root,"policy-timeout")).FullName;
        var partial = ReleaseUpdates.Check(partialRoot,now,()=>Release("99.1.0"),false,out requiredTarget,false,
            url=>{throw new WebException("policy", WebExceptionStatus.Timeout);});
        Check(requiredTarget==null && (string)partial["errorCode"]=="UPDATE_OFFLINE" &&
            (string)partial["latestVersion"]=="99.1.0" && ReleaseUpdates.IsConfirmed(partialRoot,"99.1.0") &&
            (string)partial["nextCheckAt"]==now.AddMinutes(15).ToString("o"),"Policy timeout retains latest without auto-install");
        ReleaseUpdates.Check(partialRoot,now.AddMinutes(15),()=>Release("99.1.0"),false,out requiredTarget,false,readTag);
        Check(requiredTarget=="99.0.0","Recovered policy queues the verified minimum");
        var optional = ReleaseUpdates.Check(policyRoot,now,()=>Release("99.1.0"),false,out requiredTarget,false,readTag);
        Check(requiredTarget=="99.0.0" && (string)optional["latestVersion"]=="99.1.0" &&
            ReleaseUpdates.IsConfirmed(policyRoot,requiredTarget),"Only the independently marked minimum is queued under a newer optional release");
        ReleaseUpdates.Check(policyRoot,now.AddHours(1),()=>Release("99.1.0"),false,out requiredTarget,false,
            url=>url.EndsWith("/required-policy") ? policy : Release("99.0.0"));
        Check(requiredTarget==null && !ReleaseUpdates.IsConfirmed(policyRoot,"99.0.0"),"Removing the original marker revokes the minimum");
        foreach(var label in new[]{"v"+ProductVersion,"v99.1.0","v100.0.0","v99.0.0/other","v98.0.0"}) {
            pointer["label"]=label;
            ReleaseUpdates.Check(Directory.CreateDirectory(Path.Combine(root,Guid.NewGuid().ToString())).FullName,
                now,()=>Release("99.1.0"),false,out requiredTarget,false,readTag);
            Check(requiredTarget==null,"Satisfied, invalid or mismatched policy ignored: "+label);
        }
        marked["tag_name"] = "v" + ProductVersion;
        marked["html_url"] = "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v" + ProductVersion;
        ReleaseUpdates.Check(requiredRoot, now.AddHours(2).AddMinutes(15), () => marked, false, out requiredTarget);
        Check(requiredTarget == null, "A marked installed version is not reinstalled");
        Console.WriteLine("PASS required-update asset, freshness and version gating");
        var state=ReleaseUpdates.Check(root,now,fetch);
        Check(calls==1 && (string)state["latestVersion"]=="2.10.0" && state["errorCode"]==null,"First success: calls="+calls+" state="+Json.Serialize(state));
        Check((string)state["currentVersion"]==ProductVersion && (string)state["nextCheckAt"]==now.AddHours(1).ToString("o"),"Installed version and hourly deadline");
        var path=Path.Combine(root,"release-state.json");Check(File.Exists(path),"Attempt and success persisted");
        var stale=(Dictionary<string,object>)Json.DeserializeObject(File.ReadAllText(path));
        stale["currentVersion"]="1.0.0";
        ReleaseUpdates.Save(path,stale);
        ReleaseUpdates.Check(root,now.AddMinutes(59),fetch);
        Check((string)((Dictionary<string,object>)Json.DeserializeObject(File.ReadAllText(path)))["currentVersion"]==ProductVersion,"Upgrade refreshes the cached version without a network check");
        Check(calls==1,"Repeated pages reuse durable cache");
        ReleaseUpdates.Check(root,now.AddHours(1),fetch);Check(calls==2,"Hourly deadline permits one new check");
        Console.WriteLine("PASS durable hourly rate limit");
        var oldSuccess=(string)state["lastSuccessAt"];
        state=ReleaseUpdates.Check(root,now.AddDays(2),()=>{calls++;throw new WebException("fixture offline");});
        Check((string)state["latestVersion"]=="2.10.0" && state["lastSuccessAt"]!=null && (string)state["errorCode"]=="UPDATE_CHECK_FAILED","Offline preserves confirmed release");
        var failedCalls=calls;ReleaseUpdates.Check(root,now.AddDays(2).AddMinutes(59),fetch);Check(calls==failedCalls,"Failures cannot bypass hourly limit");
        Console.WriteLine("PASS failure cache and no fake latest");
        var offline = Path.Combine(root,"offline"); Directory.CreateDirectory(offline);
        foreach (var reason in new[] { WebExceptionStatus.ProxyNameResolutionFailure, WebExceptionStatus.ConnectionClosed,
            WebExceptionStatus.SendFailure, WebExceptionStatus.ReceiveFailure, WebExceptionStatus.NameResolutionFailure })
        {
            var folder=Directory.CreateDirectory(Path.Combine(offline,reason.ToString()));
            var retry=ReleaseUpdates.Check(folder.FullName,now,()=>{throw new WebException("connection interrupted",reason);});
            Check((string)retry["errorCode"]=="UPDATE_OFFLINE" && (string)retry["nextCheckAt"]==now.AddMinutes(15).ToString("o"),
                "Connection failure retries at fifteen minutes: "+reason);
        }
        var attempts = 0;
        var offlineState = ReleaseUpdates.Check(offline,now,()=>{attempts++;throw new WebException("fixture disconnected",WebExceptionStatus.ConnectFailure);});
        Check((string)offlineState["errorCode"]=="UPDATE_OFFLINE" && (string)offlineState["nextCheckAt"]==now.AddMinutes(15).ToString("o"),"Offline retry is short and durable");
        ReleaseUpdates.Check(offline,now.AddMinutes(14),()=>{attempts++;return Release("9.1.0");});
        Check(attempts==1,"Offline backoff survives a later read");
        var reconnected = ReleaseUpdates.Check(offline,now.AddMinutes(15),()=>{attempts++;return Release("9.1.0");});
        Check(attempts==2 && (string)reconnected["latestVersion"]=="9.1.0" && reconnected["errorCode"]==null,"Offline retry becomes eligible after fifteen minutes");
        var first=Path.Combine(root,"first-failure");Directory.CreateDirectory(first);
        state=ReleaseUpdates.Check(first,now,()=>{throw new WebException("fixture offline");});
        Check(state["latestVersion"]==null && state["lastSuccessAt"]==null && (string)state["errorCode"]=="UPDATE_CHECK_FAILED","Unknown remains unknown");
        File.WriteAllText(Path.Combine(first,"release-state.json"),"{broken");
        state=ReleaseUpdates.Check(first,now,fetch);Check((string)state["latestVersion"]=="2.10.0","Corrupt disposable cache recovers");
        Console.WriteLine("PASS first failure and corrupt cache recovery");
        var malformedProxy=Path.Combine(root,"malformed-proxy");Directory.CreateDirectory(malformedProxy);
        state=ReleaseUpdates.Check(malformedProxy,now,()=>{throw new FormatException("Invalid protected proxy fixture");});
        Check((string)state["errorCode"]=="UPDATE_CHECK_FAILED" && state["latestVersion"]==null,"Malformed proxy produces a stable failure reply");
        Console.WriteLine("PASS malformed proxy failure reply");
        int deniedCalls=0;
        state=ReleaseUpdates.Check(Path.Combine(root,"missing","directory"),now,()=>{deniedCalls++;return Release("2.10.0");});
        Check(deniedCalls==0 && (string)state["errorCode"]=="UPDATE_CHECK_FAILED","No HTTP when attempt cannot be persisted");
        Console.WriteLine("PASS persist-before-network limit");
        var parallel=Path.Combine(root,"parallel");Directory.CreateDirectory(parallel);int parallelCalls=0;
        Func<Dictionary<string,object>> concurrent=()=>{Interlocked.Increment(ref parallelCalls);Thread.Sleep(40);return Release("2.10.0");};
        var tasks=new Task[6];for(int i=0;i<tasks.Length;i++)tasks[i]=Task.Run(()=>ReleaseUpdates.Check(parallel,now,concurrent));Task.WaitAll(tasks);
        Check(parallelCalls==1,"Multi-window checks share one request");
        state=ReleaseUpdates.Check(parallel,now.AddDays(-4),concurrent);Check(parallelCalls==2,"Clock reversal does not block forever");
        Console.WriteLine("PASS concurrent pages and clock changes");
        var listener=new TcpListener(IPAddress.Loopback,0);listener.Start();
        TestEndpoint="http://127.0.0.1:"+((IPEndPoint)listener.LocalEndpoint).Port+"/release";
        string headers=null;
        var server=Task.Run(()=>{using(var client=listener.AcceptTcpClient())using(var stream=client.GetStream()){
            var text=new StringBuilder();while(true){int b=stream.ReadByte();if(b<0)throw new IOException("Fixture closed");text.Append((char)b);if(text.ToString().EndsWith("\r\n\r\n"))break;}
            headers=text.ToString();var body=Encoding.UTF8.GetBytes(Json.Serialize(Release("2.10.0")));var head=Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "+body.Length+"\r\nConnection: close\r\n\r\n");stream.Write(head,0,head.Length);stream.Write(body,0,body.Length);
        }});
        try {Check((string)ReleaseUpdates.Parse(ReleaseUpdates.Fetch())["latestVersion"]=="2.10.0","Actual bounded HTTP path");server.Wait();}
        finally {listener.Stop();}
        Check(headers.Contains("CodexUsageCard/"+ProductVersion) && !headers.ToLowerInvariant().Contains("authorization:") && !headers.ToLowerInvariant().Contains("cookie:"),"GitHub requests carry no login tokens or cookies");
        Console.WriteLine("PASS anonymous HTTP transport");
        listener=new TcpListener(IPAddress.Loopback,0);listener.Start();
        TestEndpoint="http://127.0.0.1:"+((IPEndPoint)listener.LocalEndpoint).Port+"/slow";
        server=Task.Run(()=>{using(var client=listener.AcceptTcpClient())using(var stream=client.GetStream()){
            var reader=new StreamReader(stream);while(!String.IsNullOrEmpty(reader.ReadLine())){}
            var head=Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{");stream.Write(head,0,head.Length);stream.Flush();Thread.Sleep(900);
        }});
        var slow=Directory.CreateDirectory(Path.Combine(root,"slow-body")).FullName;
        var clock=System.Diagnostics.Stopwatch.StartNew();
        try {state=ReleaseUpdates.Check(slow,now,ReleaseUpdates.Fetch);}
        finally {server.Wait();listener.Stop();}
        Check((string)state["errorCode"]=="UPDATE_OFFLINE" && (string)state["nextCheckAt"]==now.AddMinutes(15).ToString("o") &&
              clock.ElapsedMilliseconds<2000,"Whole response deadline aborts stalled bodies and retries in 15 minutes");
        Console.WriteLine("PASS whole-body HTTP deadline");
    }
    private static string TestEndpoint, HintEndpoint;
__METHODS__
}
'@
$harness = $harness.Replace('__VERSION__', $version).Replace('__METHODS__', $methods.Replace('"https://codex-bar-sync-relay.xiangzilu888.workers.dev/v1/update"', 'HintEndpoint').Replace('ReadRelease(Endpoint)', 'ReadRelease(TestEndpoint)').Replace('readTag ?? ReadRelease', 'readTag ?? (url => null)'))
Add-Type -TypeDefinition $harness -ReferencedAssemblies System.dll,System.Core.dll,System.Web.Extensions.dll,System.Security.dll
$root = Join-Path ([IO.Path]::GetTempPath()) ('quota-release-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try { [ReleaseUpdateRegressions]::Run($root) }
finally { Remove-Item -LiteralPath $root -Recurse -Force }
