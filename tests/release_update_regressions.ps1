# Isolated .NET Framework tests; production GitHub and login data are never accessed.
param([switch]$DevelopmentBuild)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$source = Get-HelperModuleBody CodexNativeQuotaPatch.Core
$methods = Get-IsolatedReleaseBody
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
        Tick(TimeSpan.FromMinutes(2));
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
            delaySeen==TimeSpan.FromMinutes(2) && backgroundCalls==4,"Manual deadline promptly reschedules background without another fetch");
        BackgroundFetch=()=>{backgroundCalls++;return Release("broken");};
        Tick(TimeSpan.FromMinutes(2));
        var malformed=CheckForUpdates(unattended,false);
        Check(backgroundCalls==5 && queued==1 && errors==0 && (string)malformed["errorCode"]=="UPDATE_CHECK_FAILED" &&
            (string)malformed["latestVersion"]=="99.1.0","Malformed release keeps last success and cannot install");
        Console.WriteLine("PASS manual timeout reschedules background, invalid release preserves cache");
        string requiredTarget;
        BackgroundFetch=()=>{backgroundCalls++;return Release("99.0.0");};
        Tick(TimeSpan.FromMinutes(5));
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
        var markerServer=new TcpListener(IPAddress.Loopback,0);markerServer.Start();
        var markerPort=((IPEndPoint)markerServer.LocalEndpoint).Port;
        HintLatest=new Uri("http://127.0.0.1:"+markerPort+"/latest/codex-usage-card.required-update.txt");
        HintMinimum=new Uri("http://127.0.0.1:"+markerPort+"/policy/codex-usage-card.required-update.txt");
        HintProxies=new List<Uri>();
        ReleaseUpdates.SaveSettings(unattended,new Dictionary<string,object>{{"route","direct"}});
        try {
            poll.Release();
            Check(SpinWait.SpinUntil(()=>markerServer.Pending(),3000),"No-sync public marker request missing");
            using(var client=markerServer.AcceptTcpClient())using(var stream=client.GetStream()){
                stream.ReadTimeout=2000;
                var reader=new StreamReader(stream);
                Check(reader.ReadLine()=="GET /latest/codex-usage-card.required-update.txt HTTP/1.1","Anonymous GitHub marker path");
                string line;while(!String.IsNullOrEmpty(line=reader.ReadLine()))
                    Check(!Regex.IsMatch(line,"^(Authorization|Cookie|X-Codex-.*):",RegexOptions.IgnoreCase),"No identity or sync headers");
                var reply="v100.0.0\n";
                var bytes=Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: "+reply.Length+"\r\nConnection: close\r\n\r\n"+reply);
                stream.Write(bytes,0,bytes.Length);
            }
        } finally {markerServer.Stop();}
        Check(SpinWait.SpinUntil(()=>hintWaits==3,3000),"Public check rescheduled");
        poll.Release();
        Check(SpinWait.SpinUntil(()=>hintWaits==4,8000) && errors==0,"Marker outage does not stop checks");
        Console.WriteLine("PASS no-sync anonymous GitHub marker hint, five-minute rearm and outage handling");
        Check(SpinWait.SpinUntil(()=>waits>seen,3000) && queued==2 && backgroundCalls==8 && delaySeen==TimeSpan.FromHours(1),
            "A fresh marker on the same release installs only the GitHub-confirmed target, not a marker-supplied version");
        Console.WriteLine("PASS heartbeat immediate recheck, optional release, persistent rate limit and GitHub-only confirmation");
        var routeRoot = Directory.CreateDirectory(Path.Combine(root,"routes")).FullName;
        var defSettings = ReleaseUpdates.ReadSettings(routeRoot);
        Check((string)defSettings["route"]=="auto" && (string)defSettings["proxy"]=="gh-proxy.com" && defSettings["customProxy"]==null,"Default update route settings");
        var bases = ReleaseUpdates.ProxyBases(defSettings);
        Check(bases.Count==3 && bases[0].Host=="gh-proxy.com" && bases[1].Host=="gh-proxy.org" && bases[2].Host=="ghfast.top","Built-in proxy fallback order");
        var savedCustom = ReleaseUpdates.SaveSettings(routeRoot,new Dictionary<string,object>{{"route","proxy"},{"proxy","custom"},{"customProxy","https://mirror.example.com/gh/"}});
        Check((string)savedCustom["route"]=="proxy" && (string)savedCustom["proxy"]=="custom" && (string)savedCustom["customProxy"]=="https://mirror.example.com/gh","Custom HTTPS mirror persisted");
        bases = ReleaseUpdates.ProxyBases(ReleaseUpdates.ReadSettings(routeRoot));
        Check(bases.Count==4 && bases[0].AbsoluteUri=="https://mirror.example.com/gh" && bases[1].Host=="gh-proxy.com","Custom mirror precedes built-in fallbacks");
        foreach(var badProxy in new[]{"http://insecure.example","https://[::1]:8443","https://user:pass@mirror.example","https://mirror.example/?q=1","https://mirror.example/#x","not-a-url"}) {
            bool rejected=false;
            try { ReleaseUpdates.SaveSettings(routeRoot,new Dictionary<string,object>{{"route","auto"},{"proxy","custom"},{"customProxy",badProxy}}); }
            catch(ArgumentException){ rejected=true; }
            Check(rejected,"Rejected invalid custom mirror: "+badProxy);
        }
        var directSrv=new TcpListener(IPAddress.Loopback,0);directSrv.Start();
        var proxySrv=new TcpListener(IPAddress.Loopback,0);proxySrv.Start();
        var dPort=((IPEndPoint)directSrv.LocalEndpoint).Port;
        var pPort=((IPEndPoint)proxySrv.LocalEndpoint).Port;
        var directLatest=new Uri("http://127.0.0.1:"+dPort+"/latest.txt");
        var directMin=new Uri("http://127.0.0.1:"+dPort+"/minimum.txt");
        var proxyOrigin=new Uri("http://127.0.0.1:"+pPort);
        var dTask=Task.Run(()=>{
            for(int i=0;i<2;i++) using(var c=directSrv.AcceptTcpClient())using(var s=c.GetStream()){
                var r=new StreamReader(s);var req=r.ReadLine();while(!String.IsNullOrEmpty(r.ReadLine())){}
                var resp=req.Contains("/latest.txt") ? "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    : "HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nv9.8.7\n";
                var b=Encoding.ASCII.GetBytes(resp);s.Write(b,0,b.Length);
            }
        });
        try {
            ReleaseUpdates.SaveSettings(routeRoot,new Dictionary<string,object>{{"route","direct"}});
            Check(ReleaseUpdates.PublicHint(routeRoot,directLatest,directMin,new List<Uri>{proxyOrigin})=="9.8.7","404 latest marker falls back to required-policy marker");
            dTask.Wait(3000);
            directSrv.Stop();
            var pTask=Task.Run(()=>{
                using(var c=proxySrv.AcceptTcpClient())using(var s=c.GetStream()){
                    var r=new StreamReader(s);var req=r.ReadLine();while(!String.IsNullOrEmpty(r.ReadLine())){}
                    Check(req.StartsWith("GET /http://127.0.0.1:"+dPort+"/latest.txt "),"Proxy fallback wraps original marker URL: "+req);
                    var b=Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nv9.9.1\n");
                    s.Write(b,0,b.Length);
                }
            });
            ReleaseUpdates.SaveSettings(routeRoot,new Dictionary<string,object>{{"route","auto"},{"proxy","gh-proxy.com"}});
            Check(ReleaseUpdates.PublicHint(routeRoot,directLatest,directMin,new List<Uri>{proxyOrigin})=="9.9.1","Auto route falls back to proxy when direct marker is unreachable");
            pTask.Wait(3000);
        } finally { try{directSrv.Stop();}catch{} try{proxySrv.Stop();}catch{} }
        Console.WriteLine("PASS update route settings, custom proxy validation, policy 404 fallback and proxy failover");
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
            (string)partial["nextCheckAt"]==now.AddMinutes(2).ToString("o"),"Policy timeout retains latest without auto-install");
        ReleaseUpdates.Check(partialRoot,now.AddMinutes(2),()=>Release("99.1.0"),false,out requiredTarget,false,readTag);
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
        var failedCalls=calls;ReleaseUpdates.Check(root,now.AddDays(2).AddMinutes(1),fetch);Check(calls==failedCalls,"Failures cannot bypass backoff window");
        Console.WriteLine("PASS failure cache and no fake latest");
        var offline = Path.Combine(root,"offline"); Directory.CreateDirectory(offline);
        foreach (var reason in new[] { WebExceptionStatus.ProxyNameResolutionFailure, WebExceptionStatus.ConnectionClosed,
            WebExceptionStatus.SendFailure, WebExceptionStatus.ReceiveFailure, WebExceptionStatus.NameResolutionFailure })
        {
            var folder=Directory.CreateDirectory(Path.Combine(offline,reason.ToString()));
            var retry=ReleaseUpdates.Check(folder.FullName,now,()=>{throw new WebException("connection interrupted",reason);});
            Check((string)retry["errorCode"]=="UPDATE_OFFLINE" && (string)retry["nextCheckAt"]==now.AddMinutes(2).ToString("o"),
                "First connection failure retries at two minutes: "+reason);
        }
        var attempts = 0;
        var offlineState = ReleaseUpdates.Check(offline,now,()=>{attempts++;throw new WebException("fixture disconnected",WebExceptionStatus.ConnectFailure);});
        Check((string)offlineState["errorCode"]=="UPDATE_OFFLINE" && (string)offlineState["nextCheckAt"]==now.AddMinutes(2).ToString("o"),"Offline retry starts at 2m and is durable");
        ReleaseUpdates.Check(offline,now.AddMinutes(1),()=>{attempts++;return Release("9.1.0");});
        Check(attempts==1,"Offline backoff survives a later read");
        var reconnected = ReleaseUpdates.Check(offline,now.AddMinutes(2),()=>{attempts++;return Release("9.1.0");});
        Check(attempts==2 && (string)reconnected["latestVersion"]=="9.1.0" && reconnected["errorCode"]==null,"Offline retry becomes eligible after backoff");
        var first=Path.Combine(root,"first-failure");Directory.CreateDirectory(first);
        state=ReleaseUpdates.Check(first,now,()=>{throw new WebException("fixture offline");});
        Check(state["latestVersion"]==null && state["lastSuccessAt"]==null && (string)state["errorCode"]=="UPDATE_CHECK_FAILED","Unknown remains unknown");
        File.WriteAllText(Path.Combine(first,"release-state.json"),"{broken");
        File.WriteAllText(Path.Combine(first,"update-failure.json"),"{broken");
        state=ReleaseUpdates.Check(first,now,fetch);Check((string)state["latestVersion"]=="2.10.0","Corrupt disposable cache recovers");
        Console.WriteLine("PASS first failure and corrupt cache recovery");
        var malformedProxy=Path.Combine(root,"malformed-proxy");Directory.CreateDirectory(malformedProxy);
        state=ReleaseUpdates.Check(malformedProxy,now,()=>{throw new FormatException("Invalid protected proxy fixture");});
        Check((string)state["errorCode"]=="UPDATE_CHECK_FAILED" && state["latestVersion"]==null,"Malformed proxy produces a stable failure reply");
        Console.WriteLine("PASS malformed proxy failure reply");
        int roCalls=0;
        string roRequired;
        state=ReleaseUpdates.Check(Path.Combine(root,"missing","directory"),now,()=>{roCalls++;return Release("2.10.0");},false,out roRequired);
        Check(roCalls==1 && roRequired==null && (string)state["latestVersion"]=="2.10.0" && Object.Equals(state["stateWritable"],false) && Object.Equals(state["readOnly"],true),
            "Unwritable state allows read-only version query and forbids auto-install");
        ReleaseUpdates.Check(Path.Combine(root,"missing","directory"),now.AddSeconds(3),()=>{roCalls++;return Release("2.10.0");},true,out roRequired);
        Check(roCalls==1,"Unwritable state still enforces short debounce in memory");
        Console.WriteLine("PASS read-only version query on unwritable state");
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
        Check((string)state["errorCode"]=="UPDATE_OFFLINE" && (string)state["nextCheckAt"]==now.AddMinutes(2).ToString("o") &&
              clock.ElapsedMilliseconds<2000,"Whole response deadline aborts stalled bodies and retries in 2 minutes");
        Console.WriteLine("PASS whole-body HTTP deadline");

        // Item 1: Explicit direct survives lock, corruption, oversize, unknown version, deletion, and write failure without contacting mirrors.
        var directRoot = Directory.CreateDirectory(Path.Combine(root, "direct-strict")).FullName;
        var directPath = Path.Combine(directRoot, "update-settings.json");
        var initRead = ReleaseUpdates.ReadSettings(directRoot);
        Check((string)initRead["route"] == "auto" && File.Exists(directPath), "First install initializes auto and persists settings");
        var savedDirect = ReleaseUpdates.SaveSettings(directRoot, new Dictionary<string, object> { { "route", "direct" } });
        Check((string)savedDirect["route"] == "direct" && Convert.ToInt64(savedDirect["revision"]) >= 2, "Explicit direct increments revision");
        int mirrorHits = 0;
        var strictProxy = new TcpListener(IPAddress.Loopback, 0); strictProxy.Start();
        var strictProxyPort = ((IPEndPoint)strictProxy.LocalEndpoint).Port;
        var strictProxyOrigin = new Uri("http://127.0.0.1:" + strictProxyPort);
        var strictProxyStop = false;
        var strictProxyLoop = Task.Run(() => {
            while (!strictProxyStop) {
                try {
                    using (var c = strictProxy.AcceptTcpClient()) {
                        Interlocked.Increment(ref mirrorHits);
                    }
                } catch { break; }
            }
        });
        var deadDirectLatest = new Uri("http://127.0.0.1:1/latest.txt");
        var deadDirectMin = new Uri("http://127.0.0.1:1/min.txt");
        try {
            // 1a. Locked file
            using (var held = File.Open(directPath, FileMode.Open, FileAccess.Read, FileShare.None)) {
                var s = ReleaseUpdates.ReadSettings(directRoot);
                Check((string)s["route"] == "direct" && ReleaseUpdates.ProxyBases(s).Count == 0, "Locked direct config must not enable mirrors");
                Check(ReleaseUpdates.PublicHint(directRoot, deadDirectLatest, deadDirectMin, new List<Uri> { strictProxyOrigin }) == null, "Locked direct PublicHint fails closed");
                bool writeFailed = false;
                try { ReleaseUpdates.SaveSettings(directRoot, new Dictionary<string, object> { { "route", "auto" } }); }
                catch (IOException) { writeFailed = true; }
                Check(writeFailed, "Write failure while locked throws instead of pretending success");
            }
            Check((string)ReleaseUpdates.ReadSettings(directRoot)["route"] == "direct", "Failed write preserves original direct value");
            // Simulate a restart after a successful direct save with an older state file left behind.
            var staleRoot = Directory.CreateDirectory(Path.Combine(root, "stale-route-state")).FullName;
            ReleaseUpdates.ReadSettings(staleRoot);
            var stateFile = Path.Combine(staleRoot, "update-settings.state.json");
            Check(File.Exists(stateFile), "Remember first initialization independently of the editable settings");
            using (var heldState = File.Open(stateFile, FileMode.Open, FileAccess.Read, FileShare.Read))
                ReleaseUpdates.SaveSettings(staleRoot, new Dictionary<string, object> { { "route", "direct" } });
            File.Delete(Path.Combine(staleRoot, "update-settings.json"));
            ReleaseUpdates.ResetSettingsCache();
            var afterRestart = ReleaseUpdates.ReadSettings(staleRoot);
            Check((string)afterRestart["route"] == "direct" && afterRestart.ContainsKey("warningCode"),
                "A stale recovery file must never re-enable mirrors after direct was saved");
            ReleaseUpdates.PublicHint(staleRoot, deadDirectLatest, deadDirectMin, new List<Uri> { strictProxyOrigin });
            // 1b. Corrupt JSON, oversized, unknown version, deleted (both same-process and across simulated restart!)
            foreach (var bad in new[] { "{corrupt", new string('a', 5000), "{\"version\":2,\"route\":\"auto\"}", null }) {
                if (bad == null) File.Delete(directPath);
                else File.WriteAllText(directPath, bad, new UTF8Encoding(false));
                foreach (var restart in new[] { false, true }) {
                    if (restart) ReleaseUpdates.ResetSettingsCache();
                    var s = ReleaseUpdates.ReadSettings(directRoot);
                    Check((string)s["route"] == "direct" && ReleaseUpdates.ProxyBases(s).Count == 0,
                        "Faulty direct config must never enable mirrors (restart=" + restart + "): " + (bad == null ? "deleted" : bad.Length.ToString()));
                    Check(ReleaseUpdates.PublicHint(directRoot, deadDirectLatest, deadDirectMin, new List<Uri> { strictProxyOrigin }) == null,
                        "Faulty direct PublicHint never contacts mirrors (restart=" + restart + ")");
                }
                // Invalid read must not write back auto
                if (bad == null) Check(!File.Exists(directPath), "Deleted config must not be overwritten with auto");
                else Check(File.ReadAllText(directPath) == bad, "Invalid config must not be overwritten with auto");
            }
            // Safe recovery after corruption
            var recovered = ReleaseUpdates.SaveSettings(directRoot, new Dictionary<string, object> { { "route", "proxy" }, { "proxy", "ghfast.top" } });
            Check((string)recovered["route"] == "proxy" && (string)recovered["proxy"] == "ghfast.top", "Explicit save safely recovers from faulty settings");
            // Uninitialized corrupt file with no trusted history -> fail-closed direct with warningCode
            var untrustedRoot = Directory.CreateDirectory(Path.Combine(root, "untrusted-corrupt")).FullName;
            File.WriteAllText(Path.Combine(untrustedRoot, "update-settings.json"), "{\"version\":99,\"route\":\"auto\"}", new UTF8Encoding(false));
            var untrusted = ReleaseUpdates.ReadSettings(untrustedRoot);
            Check((string)untrusted["route"] == "direct" && ReleaseUpdates.ProxyBases(untrusted).Count == 0 && untrusted.ContainsKey("warningCode"),
                "Unknown version without trusted config falls back to direct with explicit warning");
            Check(ReleaseUpdates.PublicHint(untrustedRoot, deadDirectLatest, deadDirectMin, new List<Uri> { strictProxyOrigin }) == null, "Untrusted fallback makes zero mirror requests");
            Check(mirrorHits == 0, "Zero acceleration mirror requests permitted for direct/fallback users (observed " + mirrorHits + ")");
        } finally {
            strictProxyStop = true;
            try { strictProxy.Stop(); } catch {}
            try { strictProxyLoop.Wait(1000); } catch {}
        }

        // Item 1: Settings use independent short lock (do not wait on ReleaseUpdates.Check network) and merge concurrent patches atomically.
        var lockRoot = Directory.CreateDirectory(Path.Combine(root, "short-lock")).FullName;
        ReleaseUpdates.SaveSettings(lockRoot, new Dictionary<string, object> { { "route", "auto" }, { "proxy", "gh-proxy.com" } });
        var checkEntered = new ManualResetEventSlim(false);
        var checkRelease = new ManualResetEventSlim(false);
        var slowCheck = Task.Run(() => ReleaseUpdates.Check(lockRoot, now, () => {
            checkEntered.Set();
            checkRelease.Wait(15000);
            return Release("2.10.0");
        }));
        Check(checkEntered.Wait(3000), "Slow network check entered");
        var saveSw = System.Diagnostics.Stopwatch.StartNew();
        var t1 = Task.Run(() => ReleaseUpdates.SaveSettings(lockRoot, new Dictionary<string, object> { { "route", "direct" } }));
        var t2 = Task.Run(() => ReleaseUpdates.SaveSettings(lockRoot, new Dictionary<string, object> { { "proxy", "ghfast.top" } }));
        Check(Task.WaitAll(new Task[] { t1, t2 }, 3000) && saveSw.ElapsedMilliseconds < 3000, "Concurrent settings saves must not wait on network check (" + saveSw.ElapsedMilliseconds + "ms)");
        checkRelease.Set();
        slowCheck.Wait(5000);
        var mergedSettings = ReleaseUpdates.ReadSettings(lockRoot);
        Check((string)mergedSettings["route"] == "direct" && (string)mergedSettings["proxy"] == "ghfast.top",
            "Concurrent route and proxy patches must both persist: " + Json.Serialize(mergedSettings));
        Check(Convert.ToInt64(t1.Result["revision"]) != Convert.ToInt64(t2.Result["revision"]), "Each atomic settings save increments revision");
        Console.WriteLine("PASS direct fault isolation, short lock, revision monotonicity and atomic patch merge");

        // Item 4: Marker proxy double-404 failover, stale proxy version failover, strict 36 decompressed bytes, and round budget.
        var markerRoot = Directory.CreateDirectory(Path.Combine(root, "marker-edge")).FullName;
        ReleaseUpdates.SaveSettings(markerRoot, new Dictionary<string, object> { { "route", "proxy" }, { "proxy", "gh-proxy.com" } });
        var p1Srv = new TcpListener(IPAddress.Loopback, 0); p1Srv.Start();
        var p2Srv = new TcpListener(IPAddress.Loopback, 0); p2Srv.Start();
        var p1Origin = new Uri("http://127.0.0.1:" + ((IPEndPoint)p1Srv.LocalEndpoint).Port);
        var p2Origin = new Uri("http://127.0.0.1:" + ((IPEndPoint)p2Srv.LocalEndpoint).Port);
        var canonLatest = new Uri("http://127.0.0.1:1/latest.txt");
        var canonMin = new Uri("http://127.0.0.1:1/min.txt");
        try {
            // 4a. Proxy 1 returns double-404 -> must continue to Proxy 2!
            var t404a = Task.Run(() => {
                for (int i = 0; i < 2; i++) using (var c = p1Srv.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); while (!String.IsNullOrEmpty(r.ReadLine())) {}
                    var b = Encoding.ASCII.GetBytes("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    s.Write(b, 0, b.Length);
                }
            });
            var t404b = Task.Run(() => {
                using (var c = p2Srv.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); while (!String.IsNullOrEmpty(r.ReadLine())) {}
                    var b = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nv9.9.2\n");
                    s.Write(b, 0, b.Length);
                }
            });
            Check(ReleaseUpdates.PublicHint(markerRoot, canonLatest, canonMin, new List<Uri> { p1Origin, p2Origin }) == "9.9.2",
                "Proxy double-404 must continue to next allowed proxy");
            Check(t404a.Wait(3000) && t404b.Wait(3000), "Both proxies contacted on proxy double-404");

            // 4b. Proxy 1 returns stale version (<= ProductVersion) -> must continue to Proxy 2!
            var tStaleA = Task.Run(() => {
                for (int i = 0; i < 2; i++) using (var c = p1Srv.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); var req = r.ReadLine(); while (!String.IsNullOrEmpty(r.ReadLine())) {}
                    var resp = req.Contains("/latest.txt")
                        ? "HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nv1.0.0\n"
                        : "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    var b = Encoding.ASCII.GetBytes(resp); s.Write(b, 0, b.Length);
                }
            });
            var tStaleB = Task.Run(() => {
                using (var c = p2Srv.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); while (!String.IsNullOrEmpty(r.ReadLine())) {}
                    var b = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nv9.9.3\n");
                    s.Write(b, 0, b.Length);
                }
            });
            Check(ReleaseUpdates.PublicHint(markerRoot, canonLatest, canonMin, new List<Uri> { p1Origin, p2Origin }) == "9.9.3",
                "Proxy stale version must continue to next allowed proxy");
            tStaleB.Wait(3000);

            var changeRoute = Task.Run(() => {
                using (var c = p1Srv.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); while (!String.IsNullOrEmpty(r.ReadLine())) {}
                    ReleaseUpdates.SaveSettings(markerRoot, new Dictionary<string, object> { { "route", "direct" } });
                    var b = Encoding.ASCII.GetBytes("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    s.Write(b, 0, b.Length);
                }
            });
            ReleaseUpdates.PublicHint(markerRoot, canonLatest, canonMin, new List<Uri> { p1Origin, p2Origin }, 2000, 500);
            Check(changeRoute.Wait(3000) && !p1Srv.Pending() && !p2Srv.Pending(),
                "Switching to direct cancels both the policy marker and the next proxy");
            ReleaseUpdates.SaveSettings(markerRoot, new Dictionary<string, object> { { "route", "proxy" } });

            // 4c. 39-byte UTF-8 BOM marker (36 chars after BOM!) must be strictly rejected (>36 decompressed bytes)
            var bomBody = new byte[] { 0xEF, 0xBB, 0xBF };
            var padded = Encoding.UTF8.GetBytes(new string(' ', 29) + "v9.9.4\n"); // 3 + 36 = 39 bytes
            var bomPayload = new byte[bomBody.Length + padded.Length];
            Buffer.BlockCopy(bomBody, 0, bomPayload, 0, bomBody.Length);
            Buffer.BlockCopy(padded, 0, bomPayload, bomBody.Length, padded.Length);
            var tBom = Task.Run(() => {
                using (var c = p1Srv.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); while (!String.IsNullOrEmpty(r.ReadLine())) {}
                    var head = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n");
                    s.Write(head, 0, head.Length); s.Write(bomPayload, 0, bomPayload.Length);
                }
            });
            Check(ReleaseUpdates.PublicHint(markerRoot, canonLatest, canonMin, new List<Uri> { p1Origin }) == null,
                "39-byte UTF-8 BOM marker must be rejected under strict 36-byte limit");
            tBom.Wait(3000);

            // 4d. Gzip-compressed body that decompresses to 37 bytes must be strictly rejected
            byte[] gzPayload;
            using (var ms = new MemoryStream()) {
                using (var gz = new System.IO.Compression.GZipStream(ms, System.IO.Compression.CompressionMode.Compress, true)) {
                    var plain = Encoding.ASCII.GetBytes(new string(' ', 30) + "v9.9.5\n"); // 37 bytes decompressed
                    gz.Write(plain, 0, plain.Length);
                }
                gzPayload = ms.ToArray();
            }
            var tGz = Task.Run(() => {
                using (var c = p1Srv.AcceptTcpClient()) using (var s = c.GetStream()) {
                    var r = new StreamReader(s); while (!String.IsNullOrEmpty(r.ReadLine())) {}
                    var head = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: " + gzPayload.Length + "\r\nConnection: close\r\n\r\n");
                    s.Write(head, 0, head.Length); s.Write(gzPayload, 0, gzPayload.Length);
                }
            });
            Check(ReleaseUpdates.PublicHint(markerRoot, canonLatest, canonMin, new List<Uri> { p1Origin }) == null,
                "Gzip marker expanding past 36 bytes must be rejected");
            tGz.Wait(3000);

            // 4e. Unified round budget stops across multiple stalled proxies without multiplying per-request timeouts
            var stallStop = new ManualResetEventSlim(false);
            var tStall1 = Task.Run(() => {
                using (var c = p1Srv.AcceptTcpClient()) { stallStop.Wait(5000); }
            });
            var tStall2 = Task.Run(() => {
                using (var c = p2Srv.AcceptTcpClient()) { stallStop.Wait(5000); }
            });
            var budgetSw = System.Diagnostics.Stopwatch.StartNew();
            var budgetRes = ReleaseUpdates.PublicHint(markerRoot, canonLatest, canonMin, new List<Uri> { p1Origin, p2Origin }, 700, 450);
            budgetSw.Stop();
            stallStop.Set();
            Check(budgetRes == null && budgetSw.ElapsedMilliseconds < 1500,
                "Unified round budget caps total marker round time (" + budgetSw.ElapsedMilliseconds + "ms)");
            try { tStall1.Wait(1000); } catch {}
            try { tStall2.Wait(1000); } catch {}
        } finally { try { p1Srv.Stop(); } catch {} try { p2Srv.Stop(); } catch {} }
        Console.WriteLine("PASS marker proxy failover, stale-version skip, strict 36-byte decompressed cap and round budget");
    }
    private static string TestEndpoint;
    private static Uri HintLatest, HintMinimum;
    private static List<Uri> HintProxies;
__METHODS__
}
'@
$harness = $harness.Replace('__VERSION__', $version).Replace('__METHODS__', $methods.Replace('ReleaseUpdates.PublicHint(root)', 'ReleaseUpdates.PublicHint(root, HintLatest, HintMinimum, HintProxies)').Replace('ReadRelease(Endpoint)', 'ReadRelease(TestEndpoint)').Replace('readTag ?? ReadRelease', 'readTag ?? (url => null)'))
Add-Type -TypeDefinition $harness -ReferencedAssemblies System.dll,System.Core.dll,System.Web.Extensions.dll,System.Security.dll
$root = Join-Path ([IO.Path]::GetTempPath()) ('quota-release-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
  [ReleaseUpdateRegressions]::Run($root)

  # Item 3: Verify scripts/require_update.ps1 triple-checks tag install.ps1 tag, expectedSha256, API digest and actual archive SHA-256.
  $reqScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/require_update.ps1'
  $mockBin = Join-Path $root 'mock-gh'
  New-Item -ItemType Directory -Path $mockBin -Force | Out-Null
  $zipFixture = Join-Path $mockBin 'codex-usage-card.skill.zip'
  [IO.File]::WriteAllBytes($zipFixture, [Text.Encoding]::UTF8.GetBytes('synthetic-release-zip-bytes'))
  $goodSha = (Get-FileHash -LiteralPath $zipFixture -Algorithm SHA256).Hash.ToUpperInvariant()
  $badSha = '0' * 64
  $ghPs1 = Join-Path $mockBin 'gh.ps1'
  $ghCmd = Join-Path $mockBin 'gh.cmd'
  @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest)
$mode = $env:MOCK_GH_MODE
$goodSha = $env:MOCK_GH_SHA
$badSha = $env:MOCK_GH_BAD_SHA
$zipSrc = $env:MOCK_GH_ZIP
$cmd = $Rest -join ' '
if ($cmd -like 'api repos/*/releases/latest*') {
  $digest = if ($mode -eq 'missing-digest') { $null } elseif ($mode -eq 'bad-digest') { 'sha256:nothex' } else { 'sha256:' + $goodSha.ToLowerInvariant() }
  $asset = [ordered]@{ name = 'codex-usage-card.skill.zip'; state = 'uploaded' }
  if ($null -ne $digest) { $asset.digest = $digest }
  [pscustomobject]@{
    tag_name = 'v9.9.9'; draft = $false; prerelease = $false
    html_url = 'https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v9.9.9'
    assets = @($asset)
  } | ConvertTo-Json -Depth 5 -Compress
  exit 0
}
if ($cmd -like 'api repos/*/contents/install.ps1?ref=v9.9.9*') {
  $tagVal = if ($mode -eq 'wrong-tag') { 'v9.9.8' } else { 'v9.9.9' }
  $pinVal = if ($mode -eq 'wrong-pin') { $badSha } else { $goodSha }
  Write-Output "`$releaseTag = '$tagVal'"
  Write-Output "`$expectedSha256 = '$pinVal'"
  exit 0
}
if ($cmd -like 'release download v9.9.9*') {
  $dirIdx = [Array]::IndexOf($Rest, '--dir')
  $outDir = $Rest[$dirIdx + 1]
  $dest = Join-Path $outDir 'codex-usage-card.skill.zip'
  if ($mode -eq 'wrong-zip') { [IO.File]::WriteAllText($dest, 'tampered-bytes') }
  else { [IO.File]::Copy($zipSrc, $dest, $true) }
  exit 0
}
if ($cmd -like 'release list*') {
  Write-Output 'v9.9.9'
  exit 0
}
exit 1
'@ | Set-Content -LiteralPath $ghPs1 -Encoding UTF8
  "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$ghPs1`" %*`r`n" | Set-Content -LiteralPath $ghCmd -Encoding ASCII
  $prevPath = $env:PATH
  try {
    $env:PATH = "$mockBin;$prevPath"
    $env:MOCK_GH_SHA = $goodSha
    $env:MOCK_GH_BAD_SHA = $badSha
    $env:MOCK_GH_ZIP = $zipFixture
    foreach ($failMode in @('missing-digest', 'bad-digest', 'wrong-tag', 'wrong-pin', 'wrong-zip')) {
      $env:MOCK_GH_MODE = $failMode
      $threw = $false
      try { & $reqScript -WhatIf | Out-Null } catch { $threw = $true }
      if (-not $threw) { throw "require_update.ps1 failed to reject $failMode" }
    }
    $env:MOCK_GH_MODE = 'good'
    & $reqScript -WhatIf | Out-Null
    Write-Output 'PASS require_update.ps1 triple-verifies tag script, pin, API digest and archive hash'
  } finally {
    $env:PATH = $prevPath
    Remove-Item Env:MOCK_GH_MODE,Env:MOCK_GH_SHA,Env:MOCK_GH_BAD_SHA,Env:MOCK_GH_ZIP -ErrorAction SilentlyContinue
  }
}
finally { Remove-Item -LiteralPath $root -Recurse -Force }
