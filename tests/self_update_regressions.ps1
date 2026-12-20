# Windows PowerShell 5.1. Loopback HTTP, a disposable runtime and mocked scheduled-task operations.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$source = Get-HelperModuleBody CodexNativeQuotaPatch.Core
$release = (Get-HelperModuleBody ReleaseUpdates).Replace('ReadRelease(Endpoint)', 'ReadRelease(testEndpoint)').Replace('readTag ?? ReadRelease', 'readTag ?? (url => null)')
$engine = (Get-HelperModuleBody SelfUpdates).Replace('CodexUsageCard.SelfUpdateInstaller', ('CodexUsageCard.SelfUpdateFixture-' + [guid]::NewGuid()))
$console = Get-HelperModuleSection PageSessions 'Console requests'
$version = [regex]::Match($source, '\bconst string ProductVersion = "([^"]+)";').Groups[1].Value
$parts = $version.Split('.') | ForEach-Object { [int]$_ }
$nextVersion = '{0}.{1}.{2}' -f $parts[0], $parts[1], ($parts[2] + 1)
$code = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

public static class SelfUpdateRegressions
{
    private const string ProductVersion = "__VERSION__";
    private const int IoDeadlineMilliseconds = 3000;
    private const string NewVersion = "__NEXT_VERSION__";
    private const string InstallerPath = "/DrFanghaiz/codex-usage-card/v" + NewVersion + "/install.ps1";
    private const string ArchivePath = "/DrFanghaiz/codex-usage-card/releases/download/v" + NewVersion + "/codex-usage-card.skill.zip";
    private const string ReleasePath = "/releases/latest";
    private const string InstallerArguments = "param([string]$ArchivePath,[string]$InstallRoot,[switch]$SkipTaskRegistration)\r\n";
    private static string testEndpoint;
    private static int checks;
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer(); } }
    private sealed class NetworkConfigurationException : Exception { }
    private static Map ReadNetworkSettings() { return new Map(); }
    private static IWebProxy SettingsProxy(Map settings, Map diagnosis) { return null; }
    private static string StringValue(Map map, string key) { object value; return map.TryGetValue(key, out value) ? value as string : null; }
    private static void Check(bool ok, string label) { if (!ok) throw new Exception(label); checks++; }
    private static Map Release(string version)
    {
        return new Map { { "tag_name", "v" + version }, { "draft", false }, { "prerelease", false },
            { "html_url", "https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v" + version } };
    }
    private static string Runtime(string root, string name)
    {
        return Directory.CreateDirectory(Path.Combine(root, name, "native-patch")).FullName;
    }
    private static void Error(List<Map> replies, string code)
    {
        Check(StringValue(replies.Last(), "errorCode") == code, code + ": " + Json.Serialize(replies));
    }
    private static Map Arg(string value) { return new Map { { "type", "string" }, { "value", value } }; }
    private static ConsoleRequest Request(int context, params Map[] args)
    {
        return ReadConsoleRequest(new Map { { "method", "Runtime.consoleAPICalled" }, { "params", new Map {
            { "executionContextId", context }, { "args", args } } } });
    }
    private static void CheckScheduling(string runtime)
    {
        var now = DateTimeOffset.UtcNow;
        var calls = 0;
        Func<Map> fetch = () => { calls++; return Release(NewVersion); };
        ReleaseUpdates.Check(runtime, now, fetch);
        var cached=ReleaseUpdates.Check(runtime, now.AddSeconds(5), fetch, true);
        Check((bool)cached["cachedCheck"],"Manual check tells UI when it reused a result");
        ReleaseUpdates.Check(runtime, now.AddMinutes(30), fetch);
        Check(calls == 1, "Automatic hourly cache and forced ten-second guard");
        Check(!ReleaseUpdates.Check(runtime, now.AddMinutes(30), fetch, true).ContainsKey("cachedCheck"),"Fresh result has no cache marker");
        ReleaseUpdates.Check(runtime, now.AddMinutes(30).AddSeconds(1), fetch, true);
        Check(calls == 2, "Manual check bypasses hourly cache, then shares the guarded attempt");
        ReleaseUpdates.Check(runtime, now.AddMinutes(89), fetch);
        Check(calls == 2, "Forced attempt resets the durable automatic deadline");
        ReleaseUpdates.Check(runtime, now.AddMinutes(90), fetch);
        Check(calls == 3, "Automatic checks resume at the hourly deadline");
        var release = Arg("__codexQuotaReleaseRequest__");
        var update = Arg("__codexQuotaSelfUpdateRequest__");
        var id = Arg("fixture-1");
        Check(Request(1, release, id).Argument == null && Request(1, release, id, Arg("force")).Argument == "force", "Legacy and forced console requests");
        Check(Request(1, release, id, Arg("unexpected")) == null && Request(1, update, Arg("bad id"), Arg(NewVersion)) == null, "Invalid console requests");
        Check(Request(2,update,id,Arg(NewVersion),Arg("retry")).Retry && Request(2,update,id,Arg(NewVersion),Arg("other"))==null &&
            Request(2,release,id,Arg("force"),Arg("retry"))==null,"Only the retry command accepts a retry flag");
        var request = Request(2, update, id, Arg(NewVersion));
        Check(request.Argument == NewVersion && request.ContextId == 2 && Request(0, update, id, Arg(NewVersion)) == null, "Self-update keeps the originating main-page context");
        Console.WriteLine("PASS manual cache bypass, anti-spam guard and console contract");
    }

    private static void CheckGuards(string root)
    {
        var replies = new List<Map>();
        Func<Map> noFetch = () => { throw new Exception("Guard permitted HTTP"); };
        Func<IWebProxy> noProxy = () => { throw new Exception("Guard reached downloads"); };
        Action<string,string,string,Action<Map>> noInstall = (a,b,c,d) => { throw new Exception("Unexpected installer"); };
        var runtime = Runtime(root, "guards");
        foreach (var version in new[] { ProductVersion, "2.9.9", "03.2.10", "3.2.10-rc.1", "3.2", "v3.2.10" })
        {
            SelfUpdates.Run(runtime, version, replies.Add, noFetch, noProxy, noInstall);
            Error(replies, "SELF_UPDATE_INVALID_VERSION");
        }
        var wrongRuntime = Directory.CreateDirectory(Path.Combine(root, "wrong-runtime")).FullName;
        SelfUpdates.Run(wrongRuntime, NewVersion, replies.Add, noFetch, noProxy, noInstall);
        Error(replies, "SELF_UPDATE_DEV_CHECKOUT");
        var dev = Runtime(root, Path.Combine("checkout", "skill"));
        Directory.CreateDirectory(Path.Combine(root, "checkout", ".git"));
        SelfUpdates.Run(dev, NewVersion, replies.Add, noFetch, noProxy, noInstall);
        Error(replies, "SELF_UPDATE_DEV_CHECKOUT");
        var mirror = Runtime(root, Path.Combine("checkout", @"skills\codex-usage-card\assets"));
        SelfUpdates.Run(mirror, NewVersion, replies.Add, noFetch, noProxy, noInstall);
        Error(replies, "SELF_UPDATE_DEV_CHECKOUT");
        var worktree = Runtime(root, "worktree");
        File.WriteAllText(Path.Combine(Path.GetDirectoryName(worktree), ".git"), "gitdir: fixture");
        SelfUpdates.Run(worktree, NewVersion, replies.Add, noFetch, noProxy, noInstall);
        Error(replies, "SELF_UPDATE_DEV_CHECKOUT");
        File.WriteAllText(Path.Combine(runtime, ".git"), "gitdir: fixture");
        SelfUpdates.Run(runtime, NewVersion, replies.Add, noFetch, noProxy, noInstall);
        Error(replies, "SELF_UPDATE_DEV_CHECKOUT");
        runtime = Runtime(root, "unconfirmed");
        SelfUpdates.Run(runtime, NewVersion, replies.Add, () => Release("3.3.0"), noProxy, noInstall);
        Error(replies, "SELF_UPDATE_UNCONFIRMED_RELEASE");
        var draft = Release(NewVersion); draft["draft"] = true;
        SelfUpdates.Run(runtime, NewVersion, replies.Add, () => draft, noProxy, noInstall);
        Error(replies, "SELF_UPDATE_UNCONFIRMED_RELEASE");
        using (var entered = new ManualResetEventSlim())
        using (var resume = new ManualResetEventSlim())
        {
            var first = Task.Run(() => SelfUpdates.Run(runtime, NewVersion, _ => {}, () =>
            {
                entered.Set();
                if (!resume.Wait(5000)) throw new TimeoutException("Fixture never released the first request");
                return Release("3.3.0");
            }, noProxy, noInstall));
            try
            {
                Check(entered.Wait(3000), "Concurrent fixture entered release confirmation");
                SelfUpdates.Run(runtime, NewVersion, replies.Add, noFetch, noProxy, noInstall);
                Error(replies, "SELF_UPDATE_IN_PROGRESS");
            }
            finally { resume.Set(); first.GetAwaiter().GetResult(); }
        }
        ReleaseUpdates.Check(runtime, DateTimeOffset.UtcNow, () => Release(NewVersion));
        int retries=0;
        SelfUpdates.Run(runtime, NewVersion, replies.Add, () => { retries++; return Release("99.9.9"); },
            noProxy, noInstall, retry:true);
        Error(replies, "SELF_UPDATE_UNCONFIRMED_RELEASE");
        Check(retries==1,"Retry revalidates even when the original target is cached and does not substitute the optional release");
        Console.WriteLine("PASS version, stable-confirmation, development-checkout and single-flight guards");
    }

    private sealed class Server : IDisposable
    {
        private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
        private readonly Task loop;
        public readonly List<string> Headers = new List<string>();
        public readonly Uri Origin;

        public Server(string script, byte[] archive, string redirect, bool installerRedirect, bool unknownLength)
        {
            listener.Start();
            Origin = new Uri("http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port + "/");
            loop = Task.Run(() =>
            {
                while (true)
                {
                    TcpClient client;
                    try { client = listener.AcceptTcpClient(); }
                    catch (SocketException) { return; }
                    catch (ObjectDisposedException) { return; }
                    using (client)
                    using (var stream = client.GetStream())
                    using (var reader = new StreamReader(stream, Encoding.ASCII))
                    {
                        stream.ReadTimeout = 3000; stream.WriteTimeout = 3000;
                        var request = reader.ReadLine();
                        var headers = new StringBuilder(request + "\r\n");
                        string line;
                        while (!String.IsNullOrEmpty(line = reader.ReadLine())) headers.AppendLine(line);
                        Headers.Add(headers.ToString());
                        var path = request.Split(' ')[1];
                        if (path == ReleasePath) Write(stream, "200 OK", Encoding.UTF8.GetBytes(Json.Serialize(Release(NewVersion))));
                        else if (path == InstallerPath && !installerRedirect) Write(stream, "200 OK", Encoding.UTF8.GetBytes(script));
                        else if (path == InstallerPath || path == ArchivePath || path == "/cycle")
                            Write(stream, "302 Found", new byte[0], "Location: " + redirect + "\r\n");
                        else if (path == "/asset") Write(stream, "200 OK", archive, unknownLength: unknownLength);
                        else Write(stream, "404 Not Found", new byte[0]);
                    }
                }
            });
        }

        private static void Write(Stream stream, string status, byte[] body, string extra = "", bool unknownLength = false)
        {
            var metadata = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\n" + extra +
                (unknownLength ? "" : "Content-Length: " + body.Length + "\r\n") + "Connection: close\r\n\r\n");
            stream.Write(metadata, 0, metadata.Length);
            stream.Write(body, 0, body.Length);
        }
        public void Dispose() { listener.Stop(); loop.GetAwaiter().GetResult(); }
    }

    private static void RunDetachedFixture(string staging, string root, string version, Action<Map> reply, bool registered, bool fail)
    {
        var runtime = Path.Combine(root, "native-patch");
        var statusPath = Path.Combine(runtime, "self-update-status.json");
        ReleaseUpdates.Save(statusPath, new Map { { "status", "installing" }, { "targetVersion", version },
            { "startedAt", DateTimeOffset.UtcNow.ToString("o") } });
        var pending = SelfUpdates.ReadStatus(runtime);
        Check(StringValue(pending, "stage") == "installing" && (int)pending["progress"] == 90, "A new renderer can resume progress before the runner completes");
        var runnerBody = (string)typeof(SelfUpdates).GetField("Runner", BindingFlags.Static | BindingFlags.NonPublic).GetRawConstantValue();
        var runner = Path.Combine(staging, "run-update.ps1");
        var task = registered ? @"[pscustomobject]@{ Actions = @([pscustomobject]@{
            Execute=(Join-Path $installRoot 'native-patch\CodexNativeQuotaPatch.next.exe')
            WorkingDirectory=(Join-Path $installRoot 'native-patch'); Arguments=''
        }) }" : @"[pscustomobject]@{ Actions = @([pscustomobject]@{ Execute='C:\OtherHelper.exe' }) }";
        File.WriteAllText(runner, "$installRoot = '" + root.Replace("'", "''") + "'\r\n$target = '" + version + "'\r\n" +
            "$ownerId = 0\r\nfunction Get-Process { param($Id,$ErrorAction) }\r\n" +
            "function Get-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) " + task + " }\r\n" +
            @"function Start-Process { param($FilePath,$WorkingDirectory,$WindowStyle)
                if ($WindowStyle -ne 'Hidden' -or $FilePath -ne (Join-Path $WorkingDirectory 'CodexNativeQuotaPatch.next.exe')) {
                    throw 'Unexpected Helper startup'
                }
                [IO.File]::WriteAllText((Join-Path $WorkingDirectory 'started'), 'hidden')
            }" + "\r\n" + runnerBody, new UTF8Encoding(true));
        using (var process = Process.Start(new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"),
            Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + runner + "\"",
            WorkingDirectory = root, UseShellExecute = false, CreateNoWindow = true, RedirectStandardError = true
        }))
        {
            if (!process.WaitForExit(12000)) { process.Kill(); throw new TimeoutException("Detached installer fixture timed out"); }
            var stderr = process.StandardError.ReadToEnd();
            Check((process.ExitCode != 0) == fail, "Detached fixture exit: " + stderr);
            if (fail) Check(stderr.Contains("rollback fixture"), "Failure reached the mock installer");
        }
        Check(!Directory.Exists(staging), "Detached runner cleaned its own staging directory");
        var result = SelfUpdates.ReadStatus(runtime);
        Check(result != null && StringValue(result, "status") == (fail ? "failed" : "succeeded") &&
            StringValue(result, "targetVersion") == version && File.ReadAllText(statusPath).Contains("\"message\""),
            "Reader sees the atomic terminal status with a sanitized message");
        Check(File.ReadAllText(Path.Combine(root, "installed")) == (registered ? "False" : "True"), "Offline arguments and task selection");
        Check(File.Exists(Path.Combine(runtime, "started")) == (!registered && !fail), "Only a successful standalone install starts the Helper directly");
        reply(result);
    }

    private static void Transfer(string root, byte[] archive, string digest, string scenario, string expectedError, params string[] expectedPaths)
    {
        string runtime = Runtime(root, scenario);
        var script = InstallerArguments + "$releaseTag = '" + (scenario == "wrong-tag" ? "v9.9.9" : "v" + NewVersion) + "'\r\n";
        if (scenario != "missing-pin") script += "$expectedSha256 = \"" + digest.ToLowerInvariant() + "\"\r\n";
        script += @"if (-not [IO.File]::Exists($ArchivePath) -or [IO.Path]::GetExtension($ArchivePath) -ne '.zip') { throw 'Archive missing' }
[IO.File]::WriteAllText((Join-Path $InstallRoot 'installed'), [string]$SkipTaskRegistration.IsPresent)
";
        if (scenario == "rollback") script += "throw 'rollback fixture'\r\n";
        var replies = new List<Map>();
        var installCalls = 0;
        var redirect = scenario == "untrusted" ? "https://untrusted.invalid/asset" :
            scenario == "downgrade-redirect" ? "http://github.com/asset" :
            scenario == "cycle" ? "/cycle" : "/asset";
        var cached = scenario == "untrusted";
        if (cached) ReleaseUpdates.Check(runtime, DateTimeOffset.UtcNow, () => Release(NewVersion));
        List<string> headers;
        using (var server = new Server(script, archive, redirect, scenario == "installer-redirect", scenario == "unknown-length"))
        {
            testEndpoint = new Uri(server.Origin, ReleasePath).AbsoluteUri;
            SelfUpdates.Run(runtime, NewVersion, replies.Add, () =>
            {
                if (cached) throw new Exception("Confirmed cache should avoid the API");
                return ReleaseUpdates.Fetch();
            }, () => null, (staging, installRoot, version, publish) =>
            {
                installCalls++;
                Check(File.ReadAllBytes(Path.Combine(staging, "codex-usage-card.skill.zip")).SequenceEqual(archive), "Handoff receives the verified bytes");
                RunDetachedFixture(staging, installRoot, version, publish, scenario == "registered", scenario == "rollback");
            }, server.Origin);
            headers = server.Headers;
        }
        Check(headers.Select(value => value.Split(' ')[1]).SequenceEqual(expectedPaths), scenario + " requested: " + string.Join(" | ", headers));
        Check(headers.All(value => value.Contains("CodexUsageCard/" + ProductVersion) &&
            !Regex.IsMatch(value, @"(?im)^(Authorization|Cookie):")), "Anonymous release and asset requests");
        var handedOff = expectedError == null || scenario == "rollback";
        Check(installCalls == (handedOff ? 1 : 0), scenario + " installer invocation count");
        if (expectedError != null) Error(replies, expectedError);
        if (expectedError == null)
        {
            var stages = replies.Where(reply => !reply.ContainsKey("receivedBytes")).ToArray();
            Check(stages.Select(reply => StringValue(reply, "status")).SequenceEqual(new[] { "checking", "downloading", "verifying", "installing", "succeeded" }),
                "Ordered download, verify, install and persisted success");
            Check(stages.Select(reply => (int)reply["progress"]).SequenceEqual(new[] { 8, 12, 82, 90, 100 }), "Stage milestones");
            var progress = replies.Select(reply => (int)reply["progress"]).ToArray();
            Check(progress.SequenceEqual(progress.OrderBy(p => p)), "Monotonic across the entire update");
            var downloads = replies.Where(reply => reply.ContainsKey("receivedBytes")).ToArray();
            var bytes = downloads.Select(reply => (long)reply["receivedBytes"]).ToArray();
            Check(bytes.Length >= 2 && bytes.Last() == archive.Length && bytes.First() > 0 &&
                bytes.SequenceEqual(bytes.Distinct().OrderBy(b => b)), "Real intermediate and final archive byte counts");
            Check(downloads.All(reply => StringValue(reply, "stage") == "downloading" && StringValue(reply, "targetVersion") == NewVersion)
                && (int)downloads.Last()["progress"] == 75, "Download completes before verification");
            if (scenario == "unknown-length")
                Check(downloads.All(reply => !reply.ContainsKey("totalBytes")) &&
                    downloads.Take(downloads.Length - 1).All(reply => (int)reply["progress"] == 15), "No invented size for an unbounded response");
            else
                Check(downloads.Length >= 3 && downloads.Length <= 8 && downloads.All(reply =>
                    (long)reply["totalBytes"] == archive.Length && (int)reply["progress"] == 15 + 60 * (long)reply["receivedBytes"] / archive.Length),
                    "Throttled byte-based progress for a release-sized archive");
        }
        Check(!Directory.EnumerateDirectories(Path.GetTempPath(), "codex-usage-card-self-update-*").Any(), scenario + " cleanup");
    }

    public static int Main(string[] args)
    {
        try { Run(args[0]); return 0; }
        catch (Exception error)
        {
            Console.Error.WriteLine(error.GetType().FullName);
            Console.Error.WriteLine(error.Message);
            Console.Error.WriteLine(error.StackTrace);
            return 1;
        }
    }

    private static void CheckRequiredTransfer(string root, byte[] archive, string digest)
    {
        var runtime = Runtime(root, "required");
        var script = InstallerArguments + "$releaseTag = 'v" + NewVersion + "'\r\n$expectedSha256 = '" + digest + "'\r\n";
        var release = Release(NewVersion);
        release["assets"] = new object[] {
            new Map { {"name","codex-usage-card.required-update.txt"},{"state","uploaded"} },
            new Map { {"name","codex-usage-card.skill.zip"},{"state","uploaded"} }
        };
        string target;
        ReleaseUpdates.Check(runtime, DateTimeOffset.UtcNow, () => release, false, out target);
        Check(target == NewVersion, "Fresh required update reaches its installer");
        int handoffs = 0;
        bool verifiedBytes = false;
        using (var busy = new ManualResetEventSlim(false))
        using (var server = new Server(script, archive, "/asset", false, false))
        {
            Action<string, string, string, Action<Map>> install = (staging, installRoot, version, publish) =>
            {
                Interlocked.Increment(ref handoffs);
                verifiedBytes = File.ReadAllBytes(Path.Combine(staging, "codex-usage-card.skill.zip")).SequenceEqual(archive);
                busy.Wait(5000);
                publish(new Map { {"status","succeeded"},{"targetVersion",version},{"completedAt",DateTimeOffset.UtcNow.ToString("o")} });
            };
            SelfUpdates.QueueRequired(runtime, target, () => release, () => null, install, server.Origin);
            try
            {
                Check(SpinWait.SpinUntil(() => Volatile.Read(ref handoffs) == 1, 10000), "Automatic update reaches the verified handoff");
                Check(StringValue(SelfUpdates.ReadStatus(runtime), "status") == "installing", "Automatic progress is visible to the release poll");
                SelfUpdates.QueueRequired(runtime, target, () => release, () => null, install, server.Origin);
            }
            finally { busy.Set(); }
            Check(SpinWait.SpinUntil(() => StringValue(SelfUpdates.ReadStatus(runtime), "status") == "succeeded", 5000), "Automatic completion is visible to the release poll");
            Check(verifiedBytes && handoffs == 1 && server.Headers.Count == 3, "Verified bytes and a single automatic handoff");
            var running = typeof(SelfUpdates).GetField("running", BindingFlags.Static | BindingFlags.NonPublic);
            Check(SpinWait.SpinUntil(() => (int)running.GetValue(null) == 0, 5000), "Automatic installation releases the single-flight gate");
        }
    }

    private static void Run(string root)
    {
        CheckScheduling(Runtime(root, "checks"));
        CheckGuards(root);
        var trusted = typeof(SelfUpdates).GetMethod("Trusted", BindingFlags.Static | BindingFlags.NonPublic);
        foreach (var host in new[] { "github.com", "raw.githubusercontent.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com" })
            Check((bool)trusted.Invoke(null, new object[] { new Uri("https://" + host + "/asset"), null }), "Production accepts " + host);
        foreach (var url in new[] { "http://github.com/asset", "http://127.0.0.1/asset", "https://github.com.other.invalid/asset", "https://user@github.com/asset" })
            Check(!(bool)trusted.Invoke(null, new object[] { new Uri(url), null }), "Production rejects " + url);
        var archive = File.ReadAllBytes(Path.Combine(root, "fixture.zip"));
        string digest;
        using (var sha = SHA256.Create()) digest = BitConverter.ToString(sha.ComputeHash(archive)).Replace("-", "");
        CheckRequiredTransfer(root, archive, digest);
        Transfer(root, archive, digest, "standalone", null, ReleasePath, InstallerPath, ArchivePath, "/asset");
        Transfer(root, archive, digest, "unknown-length", null, ReleasePath, InstallerPath, ArchivePath, "/asset");
        Transfer(root, archive, digest, "registered", null, ReleasePath, InstallerPath, ArchivePath, "/asset");
        Transfer(root, archive, digest, "rollback", "SELF_UPDATE_INSTALL_FAILED", ReleasePath, InstallerPath, ArchivePath, "/asset");
        var tampered = (byte[])archive.Clone(); tampered[0] ^= 1;
        Transfer(root, tampered, digest, "tampered", "SELF_UPDATE_HASH_MISMATCH", ReleasePath, InstallerPath, ArchivePath, "/asset");
        Transfer(root, archive, digest, "wrong-tag", "SELF_UPDATE_INVALID_INSTALLER", ReleasePath, InstallerPath);
        Transfer(root, archive, digest, "missing-pin", "SELF_UPDATE_INVALID_INSTALLER", ReleasePath, InstallerPath);
        Transfer(root, archive, digest, "installer-redirect", "SELF_UPDATE_INVALID_INSTALLER", ReleasePath, InstallerPath);
        Transfer(root, archive, digest, "untrusted", "SELF_UPDATE_UNTRUSTED_HOST", InstallerPath, ArchivePath);
        Transfer(root, archive, digest, "downgrade-redirect", "SELF_UPDATE_UNTRUSTED_HOST", ReleasePath, InstallerPath, ArchivePath);
        Transfer(root, archive, digest, "cycle", "SELF_UPDATE_DOWNLOAD_FAILED", ReleasePath, InstallerPath, ArchivePath,
            "/cycle", "/cycle", "/cycle", "/cycle", "/cycle");
        Console.WriteLine("PASS loopback downloads, anonymous transport, redirect policy and checksum failures");
        Console.WriteLine("PASS detached offline handoff for matching/unrelated tasks, success/rollback status and staging cleanup");
        Console.WriteLine("Self-update regressions: " + checks + " checks passed, 0 failed.");
    }
__METHODS__
}
'@
$code = $code.Replace('__VERSION__', $version).Replace('__NEXT_VERSION__', $nextVersion).Replace('__METHODS__', ($release + $engine + $console))
$vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio/Installer/vswhere.exe'
$csc = & $vswhere -latest -products '*' -find 'MSBuild/Current/Bin/Roslyn/csc.exe' | Select-Object -First 1
if (-not $csc) { throw 'Visual Studio Roslyn compiler unavailable' }
$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$root = Join-Path $tempBase ('codex-self-update-test-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root) | Out-Null
$savedTemp = $env:TEMP
$savedTmp = $env:TMP
try {
  $harness = Join-Path $root 'harness.cs'
  $exe = Join-Path $root 'harness.exe'
  [IO.File]::WriteAllText($harness, $code)
  & $csc /nologo /target:exe "/out:$exe" /reference:System.dll /reference:System.Core.dll /reference:System.Web.Extensions.dll $harness
  if ($LASTEXITCODE -ne 0) { throw 'Self-update harness compilation failed.' }
  $bytes = New-Object byte[] 311777
  [Random]::new(1234).NextBytes($bytes)
  [IO.File]::WriteAllBytes((Join-Path $root 'fixture.txt'), $bytes)
  Compress-Archive -LiteralPath (Join-Path $root 'fixture.txt') -DestinationPath (Join-Path $root 'fixture.zip')
  $env:TMP = $root
  $env:TEMP = $root
  & $exe $root
  if ($LASTEXITCODE -ne 0) { throw 'Self-update regression failed.' }
} finally {
  $env:TMP = $savedTmp
  $env:TEMP = $savedTemp
  if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($root)) -ine $tempBase.TrimEnd('\')) { throw 'Fixture cleanup escaped temp.' }
  Remove-Item -LiteralPath $root -Recurse -Force
}
