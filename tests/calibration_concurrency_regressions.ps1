# Behavioral regressions for deferred real-worker calibration writes, decoupled sync/reference
# updates, non-blocking PreviewReference, visible-change workerRevision, and Pro 200 promotion.
# Uses only disposable temp directories and synthetic fixtures; never touches real user state.
param([string]$CompilerPath, [string]$HelperExe)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')

if (-not $CompilerPath) {
    try { $CompilerPath = Resolve-RoslynCsc }
    catch {
        foreach ($base in @("${env:ProgramFiles(x86)}\Microsoft Visual Studio", "${env:ProgramFiles}\Microsoft Visual Studio")) {
            if (Test-Path -LiteralPath $base -PathType Container) {
                $found = Get-ChildItem -LiteralPath $base -Filter 'csc.exe' -Recurse -ErrorAction SilentlyContinue |
                    Where-Object { $_.FullName -like '*\Roslyn\csc.exe' } | Select-Object -First 1
                if ($found) { $CompilerPath = $found.FullName; break }
            }
        }
    }
}
if (-not $CompilerPath -or -not (Test-Path -LiteralPath $CompilerPath -PathType Leaf)) {
    throw 'Visual Studio Roslyn csc.exe was not found.'
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('card-calib-conc-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

$harnessSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

public static class CalibrationConcurrencyHarness
{
    private static readonly BindingFlags StaticAny = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
    private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer { MaxJsonLength = 80 * 1024 * 1024 }; } }

    private static void Assert(bool ok, string message)
    {
        if (!ok) throw new Exception("ASSERT FAILED: " + message);
    }

    private static string AccountHash(string key)
    {
        return key.Replace('+', '-').Replace('/', '_').TrimEnd('=');
    }

    private static Map InvokeRealWorkerExe(string exePath, string codexHome, Map request)
    {
        var req = new Map(request);
        req["ledger"] = true;
        var psi = new ProcessStartInfo {
            FileName = exePath,
            Arguments = "--usage-worker",
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            StandardOutputEncoding = Utf8
        };
        psi.EnvironmentVariables["CODEX_HOME"] = codexHome;
        using (var proc = Process.Start(psi))
        {
            using (var writer = new StreamWriter(proc.StandardInput.BaseStream, Utf8, 65536))
            {
                writer.WriteLine(Json.Serialize(req));
                writer.WriteLine("-");
                writer.WriteLine("-");
                writer.Flush();
            }
            var stdout = proc.StandardOutput.ReadToEndAsync();
            if (!proc.WaitForExit(20000)) { proc.Kill(); throw new Exception("Real worker subprocess timed out"); }
            var output = stdout.GetAwaiter().GetResult();
            if (proc.ExitCode != 0) throw new Exception("Real worker exited with code " + proc.ExitCode);
            var lines = output.Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
            int idx = 0;
            while (idx < lines.Length && lines[idx] == "progress") idx++;
            Assert(idx + 2 < lines.Length && lines[idx + 1] == "-" && lines[idx + 2] == "-", "Invalid worker pipe framing");
            return (Map)Json.DeserializeObject(lines[idx]);
        }
    }

    private static void WriteAuth(string codexHome, string accountId)
    {
        Directory.CreateDirectory(codexHome);
        File.WriteAllText(Path.Combine(codexHome, "auth.json"),
            "{\"tokens\":{\"account_id\":\"" + accountId + "\",\"access_token\":\"fixture-token\"}}", Utf8);
    }

    private static void SeedSessionAndWeeklyHistory(Type patchType, string root, string codexHome, string key, string scope, DateTimeOffset now, long reset)
    {
        var sessions = Path.Combine(codexHome, "sessions");
        Directory.CreateDirectory(sessions);
        File.WriteAllText(Path.Combine(sessions, "rollout-2026-12-20T15-00-00-" + Guid.NewGuid().ToString("N") + ".jsonl"),
            "{\"type\":\"thread_settings_applied\",\"payload\":{}}\n", Utf8);
        var recentType = patchType.GetNestedType("RecentUsage", BindingFlags.NonPublic);
        var record = recentType.GetMethod("Record", StaticAny);
        var quota = new Map {
            { "windows", new List<object> {
                new Map { { "label", "Weekly" }, { "usedPercent", 15d }, { "resetAt", (double)reset } }
            }}
        };
        record.Invoke(null, new object[] { root, key, scope, quota, now.AddHours(-1), false, null });
    }

    public static int Main(string[] args)
    {
        try
        {
            Run(args[0], args[1]);
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex.ToString());
            return 1;
        }
    }

    private static void Run(string workRoot, string shippedExe)
    {
        // Load the shipped Helper executable from workRoot so Assembly.Location points at the real exe in workRoot.
        var exePath = Path.Combine(workRoot, "CodexNativeQuotaPatch.next.exe");
        File.Copy(shippedExe, exePath, true);
        var homeDir = Path.Combine(workRoot, "home");
        Directory.CreateDirectory(homeDir);
        Environment.SetEnvironmentVariable("CODEX_HOME", homeDir);

        var assembly = Assembly.LoadFrom(exePath);
        var patch = assembly.GetType("CodexNativeQuotaPatch");
        var usageWorker = patch.GetNestedType("UsageWorker", BindingFlags.NonPublic);
        var usageSync = patch.GetNestedType("UsageSync", BindingFlags.NonPublic);
        var refPlans = patch.GetNestedType("ReferencePlans", BindingFlags.NonPublic);

        usageWorker.GetMethod("Enable", StaticAny).Invoke(null, null);

        var fingerprintMethod = patch.GetMethod("AccountFingerprint", StaticAny);
        var tryLoadLogin = patch.GetMethod("TryLoadLoginConfiguration", StaticAny);
        var runWorkerCalibration = usageSync.GetMethod("RunWorkerCalibration", StaticAny);
        var preloadActivePreview = usageSync.GetMethod("PreloadActivePreview", StaticAny);
        var invalidateActivePreview = usageSync.GetMethod("InvalidateActivePreview", StaticAny);
        var previewReference = usageSync.GetMethod("PreviewReference", StaticAny);
        var needsPreviewQuote = usageSync.GetMethod("NeedsPreviewQuote", StaticAny);
        var saveReferencePlan = usageSync.GetMethod("SaveReferencePlan", StaticAny);
        var calibrationRevProp = usageSync.GetProperty("CalibrationRevision", StaticAny);
        var computeField = usageSync.GetField("Compute", StaticAny);
        var readRefPlan = refPlans.GetMethod("Read", StaticAny);
        var runFollowUps = patch.GetMethod("RunLocalUsageFollowUpsAsync", StaticAny);

        Func<long> getCalibRev = () => (long)calibrationRevProp.GetValue(null, null);
        Func<string, string> fp = id => (string)fingerprintMethod.Invoke(null, new object[] { id });
        Action invalidate = () => invalidateActivePreview.Invoke(null, null);
        Func<string, string, Map, DateTimeOffset, Func<bool>, bool> runCalib = (r, k, src, at, act) =>
            (bool)runWorkerCalibration.Invoke(null, new object[] { r, k, src, at, act });
        Func<string, string, string, DateTimeOffset, Func<bool>, double?, bool> preload = (r, k, p, at, act, rst) =>
            (bool)preloadActivePreview.Invoke(null, new object[] { r, k, p, at, act, rst });
        Func<string, string, Map, long, long, Map> preview = (r, k, src, fromT, throughT) =>
            (Map)previewReference.Invoke(null, new object[] { r, k, src, fromT, throughT });
        Func<string, string, Map, bool> needsQuote = (r, k, src) =>
            (bool)needsPreviewQuote.Invoke(null, new object[] { r, k, src });
        Action<string, string, string, Func<bool>> savePlan = (r, k, p, act) =>
            saveReferencePlan.Invoke(null, new object[] { r, k, p, act });
        Func<string, string, string> readPlan = (r, k) =>
            (string)readRefPlan.Invoke(null, new object[] { r, k });

        var defaultCompute = computeField.GetValue(null);
        var now = DateTimeOffset.UtcNow;
        var todayDay = (int)(now.LocalDateTime.Ticks / TimeSpan.TicksPerDay);
        var reset = now.AddDays(5).ToUnixTimeSeconds();
        var cycleStart = reset - 604800;

        // =========================================================================
        // 1. Real --usage-worker subprocess stale-write prevention & active commit
        // =========================================================================
        {
            var acctA = fp("acct-a");
            var hashA = AccountHash(acctA);
            var acctB = fp("acct-b");
            WriteAuth(homeDir, "acct-a");
            Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login acct-a");
            SeedSessionAndWeeklyHistory(patch, workRoot, homeDir, acctA, "scope-a", now, reset);

            // Seed prior plus directory so a pro200 calibration WOULD emit plan-changes.json + pro200/weekly-*.json.
            var acctCalibDir = Path.Combine(workRoot, "account-calibration", hashA);
            Directory.CreateDirectory(Path.Combine(acctCalibDir, "plus"));
            File.WriteAllText(Path.Combine(workRoot, "sync-config.json"),
                Json.Serialize(new Map { { "version", 1 }, { "accounts", new Map {
                    { hashA, new Map { { "role", "admin" }, { "enabled", true }, { "memberId", "owner" }, { "groupId", "grp-1" } } }
                }}}), Utf8);

            var pro200Source = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "current" },
                { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1000d } } }
            };
            var pro100Source = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro100" }, { "referenceKind", "current" },
                { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 500d } } }
            };

            // 1a. Pro tier switch (pro200 -> pro100) while REAL --usage-worker child executes.
            savePlan(workRoot, acctA, "pro200", () => true);
            var planChangesPath = Path.Combine(acctCalibDir, "plan-changes.json");
            Assert(File.Exists(planChangesPath), "SaveReferencePlan must immediately write plan-changes.json");
            var planJsonAfterPro200 = File.ReadAllText(planChangesPath, Utf8);
            Assert(planJsonAfterPro200.Contains("\"plus\"") && planJsonAfterPro200.Contains("\"pro200\""),
                "SaveReferencePlan must immediately record plus -> pro200 switch");
            string planJsonAfterPro100 = null;
            Func<string, string, Map, Func<Map>, Map> tierSwitchCompute = (r, l, req, prev) => {
                var reply = InvokeRealWorkerExe(exePath, homeDir, req);
                Assert(reply.ContainsKey("writes"), "Real child must return deferred writes");
                Assert(File.ReadAllText(planChangesPath, Utf8) == planJsonAfterPro200,
                    "Real child modified plan-changes.json before parent validation");
                Assert(!Directory.Exists(Path.Combine(acctCalibDir, "pro200")),
                    "Real child created pro200 directory before parent validation");
                // Switch Pro tier to pro100 right before parent commits.
                savePlan(workRoot, acctA, "pro100", () => true);
                planJsonAfterPro100 = File.ReadAllText(planChangesPath, Utf8);
                Assert(planJsonAfterPro100.Contains("\"pro100\""), "Immediate pro100 switch must update plan-changes.json");
                return reply;
            };
            computeField.SetValue(null, tierSwitchCompute);
            bool committedA = runCalib(workRoot, acctA, pro200Source, DateTimeOffset.UtcNow, () => readPlan(workRoot, acctA) == "pro200");
            Assert(!committedA, "Stale pro200 worker calibration must be rejected after tier switch");
            Assert(File.ReadAllText(planChangesPath, Utf8) == planJsonAfterPro100, "Stale pro200 worker overwrote plan-changes.json on tier switch");
            Assert(!Directory.Exists(Path.Combine(acctCalibDir, "pro200")), "Stale pro200 weekly/rolling files leaked on tier switch");
            Assert(!File.Exists(Path.Combine(acctCalibDir, "team-rates.json")), "Stale team-rates.json leaked on tier switch");

            // 1b. Account switch (acct-a -> acct-b) while REAL --usage-worker child executes.
            savePlan(workRoot, acctA, "pro200", () => true);
            var planJsonBeforeAcctSwitch = File.ReadAllText(planChangesPath, Utf8);
            Func<string, string, Map, Func<Map>, Map> acctSwitchCompute = (r, l, req, prev) => {
                var reply = InvokeRealWorkerExe(exePath, homeDir, req);
                Assert(reply.ContainsKey("writes"), "Real child must return deferred writes (acct switch)");
                Assert(File.ReadAllText(planChangesPath, Utf8) == planJsonBeforeAcctSwitch,
                    "Real child modified plan-changes.json before account validation");
                // Switch auth.json to acct-b and reload login + invalidate preview.
                WriteAuth(homeDir, "acct-b");
                Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login acct-b");
                invalidate();
                return reply;
            };
            computeField.SetValue(null, acctSwitchCompute);
            var currentLoginField = patch.GetField("CurrentLogin", StaticAny);
            var loginBeforeSwitch = currentLoginField.GetValue(null);
            bool committedSwitch = runCalib(workRoot, acctA, pro200Source, DateTimeOffset.UtcNow, () => ReferenceEquals(currentLoginField.GetValue(null), loginBeforeSwitch));
            Assert(!committedSwitch, "Stale acct-a calibration must be rejected after account switch");
            Assert(File.ReadAllText(planChangesPath, Utf8) == planJsonBeforeAcctSwitch, "Stale worker overwrote plan-changes.json on account switch");
            Assert(!Directory.Exists(Path.Combine(acctCalibDir, "pro200")), "Stale pro200 weekly/rolling files leaked on account switch");
            Assert(!File.Exists(Path.Combine(acctCalibDir, "team-rates.json")), "Stale team-rates.json leaked on account switch");

            // 1c. Real UNMODIFIED UsageWorker.Enable() / UsageWorker.Call end-to-end active commit & account-mismatch rejection.
            WriteAuth(homeDir, "acct-a");
            Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Restore login acct-a");
            // A real child has finished, but none of its deferred files are
            // committed yet. Replace the peer input at that exact boundary.
            var saveCache = usageSync.GetMethod("SaveCache", StaticAny);
            var replacePeers = usageSync.GetMethod("ReplacePeers", StaticAny);
            var memberPath = Path.Combine(acctCalibDir, "membership.json");
            var cachePath = Path.Combine(workRoot, "sync-cache", hashA+".json");
            Action<Map> publish = cache => saveCache.Invoke(null, new object[]{cachePath,cache});
            var peer = new Map { ["memberId"]="p", ["v"]=3, ["updatedAt"]=now.ToUnixTimeSeconds(),
                ["relayUpdatedAt"]=now.ToString("o"), ["scanBinding"]="binding-A", ["buckets"]=new object[0],
                ["models"]=new object[0], ["partialDays"]=new object[0] };
            var peerCache = new Map { ["groupId"]="grp-1", ["memberId"]="owner", ["lastSyncAt"]=now.ToString("o"),
                ["peers"]=new object[]{peer} };
            foreach (var change in new[]{"correction","incomplete","removed","rejoined"})
            {
                publish(peerCache);
                Func<string,string,Map,Func<Map>,Map> changedPeer = (r,l,req,prev) => {
                    var reply = InvokeRealWorkerExe(exePath, homeDir, req);
                    Assert(reply.ContainsKey("writes") && reply.ContainsKey("reference"), "Worker did not compute the original peer set");
                    var newer = new Map(peerCache);
                    if (change=="correction")
                        newer["peers"]=new object[]{new Map(peer){["scanBinding"]="binding-B",
                            ["partialDays"]=new object[]{now.ToString("yyyy-MM-dd")}}};
                    else if (change=="incomplete") newer["uploadPending"]=true;
                    else
                    {
                        replacePeers.Invoke(null,new object[]{r,hashA,newer,new Map[0],DateTimeOffset.UtcNow});
                        if (change=="rejoined") newer["peers"]=new object[]{peer};
                    }
                    publish(newer);
                    return reply;
                };
                computeField.SetValue(null, changedPeer);
                Assert(!runCalib(workRoot,acctA,pro200Source,DateTimeOffset.UtcNow,()=>true),
                    "Committed a stale worker after peer "+change);
                Assert(!Directory.Exists(Path.Combine(acctCalibDir,"pro200")) && !File.Exists(Path.Combine(acctCalibDir,"team-rates.json")) &&
                    File.ReadAllText(planChangesPath,Utf8)==planJsonBeforeAcctSwitch,"Stale peer result wrote a quote or history");
                if (File.Exists(memberPath)) File.Delete(memberPath);
            }
            publish(null);
            computeField.SetValue(null, defaultCompute);
            savePlan(workRoot, acctA, "pro100", () => true);
            var planJsonBeforeRealWorker = File.ReadAllText(planChangesPath, Utf8);
            bool committedReal = runCalib(workRoot, acctA, pro100Source, DateTimeOffset.UtcNow, () => readPlan(workRoot, acctA) == "pro100");
            Assert(committedReal, "Real unmodified UsageWorker.Call should commit active pro100 calibration");
            Assert(File.Exists(planChangesPath), "plan-changes.json must exist after active real worker");
            Assert(File.ReadAllText(planChangesPath, Utf8) == planJsonBeforeRealWorker,
                "Active real worker must preserve the selection-time plan-changes.json written by SaveReferencePlan");
            Assert(File.Exists(Path.Combine(acctCalibDir, "pro100", "weekly-" + reset + ".json")), "Active real worker must write weekly file");
            Assert(File.Exists(Path.Combine(acctCalibDir, "team-rates.json")), "Active real worker must write team-rates.json for admin");
            publish(peerCache);
            Func<string,string,Map,Func<Map>,Map> heartbeat = (r,l,req,prev) => {
                var reply = InvokeRealWorkerExe(exePath, homeDir, req);
                publish(new Map(peerCache){["lastSyncAt"]=DateTimeOffset.UtcNow.ToString("o"),
                    ["presence"]=new Map{["p"]=new Map{["activity"]="idle",["lastSeenAt"]=now.ToString("o")}}});
                return reply;
            };
            computeField.SetValue(null,heartbeat);
            Assert(runCalib(workRoot,acctA,pro100Source,DateTimeOffset.UtcNow,()=>true),
                "Presence-only heartbeat must not starve calibration");
            publish(null);
            // The owner switched modes after midnight while yesterday's worker was in flight.
            var saveConfig=usageSync.GetMethod("SaveConfig",StaticAny);
            var getConfig=usageSync.GetMethod("Config",StaticAny);
            var buildOffer=usageSync.GetMethod("BuildTeamRates",StaticAny);
            var config=(Map)getConfig.Invoke(null,new object[]{workRoot,hashA});
            var tomorrow=now.AddDays(1);
            var nextMode=new Map(config){["estimateModes"]=new Map{[tomorrow.LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)]="modeldial"}};
            string nextQuote=null;
            var offerPath=Path.Combine(acctCalibDir,"team-rates.json");
            var initialQuote=File.ReadAllText(offerPath,Utf8);
            Func<string,string,Map,Func<Map>,Map> changeAfterMidnight = (r,l,req,prev) => {
                var reply=InvokeRealWorkerExe(exePath,homeDir,req);
                Assert(reply.ContainsKey("reference"),"A real previous-day forecast is required");
                var offer=(Map)buildOffer.Invoke(null,new object[]{acctA,"grp-1",pro100Source,tomorrow,nextMode});
                Assert((string)offer["estimateMode"]=="modeldial","Tomorrow's display mode was not selected");
                saveConfig.Invoke(null,new object[]{r,hashA,nextMode,offer});
                nextQuote=File.ReadAllText(offerPath,Utf8);
                return reply;
            };
            computeField.SetValue(null,changeAfterMidnight);
            bool appliedOldDay=runCalib(workRoot,acctA,pro100Source,DateTimeOffset.UtcNow,()=>true);
            Assert(nextQuote!=null && !appliedOldDay && File.ReadAllText(offerPath,Utf8)==nextQuote,
                "Yesterday's worker replaced the owner's new-day quote after a mode change");
            // A caller can capture 'now' and then queue behind another calibration.
            // In that case the new mode already exists at the first read.
            computeField.SetValue(null,defaultCompute);
            Assert(!runCalib(workRoot,acctA,pro100Source,DateTimeOffset.UtcNow,()=>true) &&
                File.ReadAllText(offerPath,Utf8)==nextQuote, "A queued old-day worker replaced the new-day quote");
            saveConfig.Invoke(null,new object[]{workRoot,hashA,config,(Map)Json.DeserializeObject(initialQuote)});
            var todayMode=new Map(config){["estimateModes"]=new Map{[now.LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)]="modeldial"}};
            Func<string,string,Map,Func<Map>,Map> switchToday=(r,l,req,prev) => {
                var reply=InvokeRealWorkerExe(exePath,homeDir,req);
                saveConfig.Invoke(null,new object[]{r,hashA,todayMode,null});
                return reply;
            };
            computeField.SetValue(null,switchToday);
            Assert(runCalib(workRoot,acctA,pro100Source,DateTimeOffset.UtcNow,()=>true) &&
                (string)((Map)Json.DeserializeObject(File.ReadAllText(offerPath,Utf8)))["estimateMode"]=="modeldial",
                "A same-day change must publish the selected mode with the completed calculation");
            saveConfig.Invoke(null,new object[]{workRoot,hashA,config,(Map)Json.DeserializeObject(initialQuote)});
            computeField.SetValue(null,defaultCompute);
            var committedPreview = preview(workRoot, acctA, pro100Source, DateTimeOffset.UtcNow.UtcTicks, DateTimeOffset.UtcNow.UtcTicks);
            Assert(Convert.ToDouble(((Map)committedPreview["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 500d,
                "Committed real worker preview should reflect pro100 quote");
            // Verify plan-changes.json starts with plus@0 and ends with pro100, and pro200 directory was never created.
            var planHistoryEntries = ((object[])Json.DeserializeObject(planJsonBeforeRealWorker)).Cast<Map>().ToArray();
            Assert(planHistoryEntries.Length >= 2 && (string)planHistoryEntries[0]["Plan"] == "plus" &&
                Convert.ToInt64(planHistoryEntries[0]["At"]) == 0 &&
                (string)planHistoryEntries[planHistoryEntries.Length - 1]["Plan"] == "pro100",
                "plan-changes.json must start at plus@0 and end at pro100");
            Assert(!Directory.Exists(Path.Combine(acctCalibDir, "pro200")), "pro200 directory must remain absent");

            // 1d. Concurrent SaveReferencePlan + PreviewReference + RunWorkerCalibration stress (no lock inversion / deadlock).
            var stressDone = Task.Run(() => {
                var stressReply = new Map {
                    { "reference", new Map(pro100Source) },
                    { "start", new DateTimeOffset(cycleStart * TimeSpan.TicksPerSecond + new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero).UtcTicks, TimeSpan.Zero).UtcTicks },
                    { "reset", reset },
                    { "suspect", new object[0] },
                    { "preview", new Map { { "Zone", TimeZoneInfo.Local.Id }, { "Forecasts", new object[0] }, { "QuoteDay", 0 }, { "QuoteOverrides", new Map() } } }
                };
                Func<string, string, Map, Func<Map>, Map> fastCompute = (r, l, req, prev) => {
                    Thread.Sleep(2);
                    return stressReply;
                };
                computeField.SetValue(null, fastCompute);
                var t1 = Task.Run(() => {
                    for (int i = 0; i < 40; i++)
                    {
                        var tier = (i % 3 == 0) ? "pro100" : (i % 3 == 1) ? "pro200" : "pro500";
                        savePlan(workRoot, acctA, tier, () => true);
                        Thread.Sleep(1);
                    }
                });
                var t2 = Task.Run(() => {
                    for (int i = 0; i < 40; i++)
                        runCalib(workRoot, acctA, pro100Source, DateTimeOffset.UtcNow, () => readPlan(workRoot, acctA) == "pro100");
                });
                var t3 = Task.Run(() => {
                    for (int i = 0; i < 80; i++)
                        preview(workRoot, acctA, pro100Source, DateTimeOffset.UtcNow.UtcTicks, DateTimeOffset.UtcNow.UtcTicks);
                });
                Task.WaitAll(t1, t2, t3);
            });
            Assert(stressDone.Wait(5000), "Concurrent SaveReferencePlan / RunWorkerCalibration / PreviewReference deadlocked or stalled");
            var stressPlanEntries = ((object[])Json.DeserializeObject(File.ReadAllText(planChangesPath, Utf8))).Cast<Map>().ToArray();
            Assert(stressPlanEntries.Length >= 2 && (string)stressPlanEntries[stressPlanEntries.Length - 1]["Plan"] == readPlan(workRoot, acctA),
                "Concurrent SaveReferencePlan left plan-changes.json out of sync with ReferencePlans");
            for (int idx = 1; idx < stressPlanEntries.Length; idx++)
                Assert(Convert.ToInt64(stressPlanEntries[idx]["At"]) >= Convert.ToInt64(stressPlanEntries[idx - 1]["At"]),
                    "Concurrent SaveReferencePlan produced non-monotonic plan-changes.json");
            computeField.SetValue(null, defaultCompute);
            Console.WriteLine("PASS [1] Real --usage-worker deferred writes, account/Pro-tier switch disk safety, active commit and lock-order stress");
        }

        // =========================================================================
        // 2 & 3A. Decoupled syncPending vs refPending + first-screen ordering + isolation
        // =========================================================================
        {
            Func<Task, Func<Task>, Func<bool>, Func<bool>, Func<bool, bool, bool>, Task> invokeFollowUps =
                (syncT, startRef, activeFn, sendInit, sendFollow) =>
                    (Task)runFollowUps.Invoke(null, new object[] { syncT, startRef, activeFn, sendInit, sendFollow });

            // 2a & 3a. Slow refPending must NOT block fast syncPending; sendInitial MUST precede startRefPending.
            {
                var events = new List<string>();
                var syncTcs = new TaskCompletionSource<bool>();
                var refTcs = new TaskCompletionSource<bool>();
                var memberSent = new ManualResetEventSlim(false);
                var refSent = new ManualResetEventSlim(false);
                bool initialDone = false;

                var runTask = invokeFollowUps(
                    syncTcs.Task,
                    () => {
                        Assert(initialDone, "startRefPending must only run AFTER first screen has been sent");
                        lock (events) events.Add("ref-started");
                        return refTcs.Task;
                    },
                    () => true,
                    () => {
                        lock (events) events.Add("initial-sent");
                        initialDone = true;
                        return true;
                    },
                    (syncDone, refDone) => {
                        lock (events) events.Add("followup:sync=" + syncDone + ",ref=" + refDone);
                        if (syncDone) memberSent.Set();
                        if (refDone) refSent.Set();
                        return true;
                    });

                syncTcs.SetResult(true);
                Assert(memberSent.Wait(1000), "Member sync refresh was blocked by slow ModelDial refPending");
                Assert(!refSent.IsSet, "Reference follow-up should not fire before slow refPending completes");
                refTcs.SetResult(true);
                Assert(refSent.Wait(1000), "Slow refPending follow-up was lost after member sync completed");
                Assert(runTask.Wait(1000), "Follow-up loop did not complete");
                Assert(events.Count == 4 && events[0] == "initial-sent" && events[1] == "ref-started" &&
                    events[2] == "followup:sync=True,ref=False" && events[3] == "followup:sync=False,ref=True",
                    "Unexpected event sequence: " + String.Join(" -> ", events));
            }

            // 2b. Reverse timing: fast refPending + slow syncPending (presence-only / multi-member) -> neither lost.
            {
                var events = new List<string>();
                var syncTcs = new TaskCompletionSource<bool>();
                var refTcs = new TaskCompletionSource<bool>();
                var refSent = new ManualResetEventSlim(false);
                var syncSent = new ManualResetEventSlim(false);

                var runTask = invokeFollowUps(
                    syncTcs.Task,
                    () => refTcs.Task,
                    () => true,
                    () => { lock (events) events.Add("initial"); return true; },
                    (syncDone, refDone) => {
                        lock (events) events.Add("sync=" + syncDone + ",ref=" + refDone);
                        if (refDone) refSent.Set();
                        if (syncDone) syncSent.Set();
                        return true;
                    });

                refTcs.SetResult(true);
                Assert(refSent.Wait(1000), "Fast refPending follow-up was blocked by slow syncPending");
                Assert(!syncSent.IsSet, "Slow syncPending should not have fired yet");
                syncTcs.SetResult(true);
                Assert(syncSent.Wait(1000), "Slow syncPending member update was lost after fast refPending completed");
                Assert(runTask.Wait(1000), "Reverse timing loop did not complete");
                Assert(events[0] == "initial" && events[1] == "sync=False,ref=True" && events[2] == "sync=True,ref=False",
                    "Unexpected reverse event sequence: " + String.Join(" -> ", events));
            }

            // 2c. No-op refPending (unchanged revision) finishing before slow syncPending must still deliver syncPending.
            {
                var syncTcs = new TaskCompletionSource<bool>();
                var refTcs = new TaskCompletionSource<bool>();
                var syncDelivered = new ManualResetEventSlim(false);
                int sentCount = 0;

                var runTask = invokeFollowUps(
                    syncTcs.Task,
                    () => refTcs.Task,
                    () => true,
                    () => { Interlocked.Increment(ref sentCount); return true; },
                    (syncDone, refDone) => {
                        if (!syncDone) return true; // No ref change -> keep waiting for syncPending.
                        Interlocked.Increment(ref sentCount);
                        syncDelivered.Set();
                        return true;
                    });

                refTcs.SetResult(true);
                Thread.Sleep(30);
                syncTcs.SetResult(true);
                Assert(syncDelivered.Wait(1000) && sentCount == 2, "No-op refPending broke waiting for slow syncPending");
                Assert(runTask.Wait(1000), "No-op refPending loop did not complete");
            }

            // 2d & 2e. Request superseding & account switch isolation -> zero stale follow-up sends.
            foreach (var reason in new[] { "superseded-request", "account-switch" })
            {
                var syncTcs = new TaskCompletionSource<bool>();
                var refTcs = new TaskCompletionSource<bool>();
                var refStarted = new ManualResetEventSlim(false);
                bool active = true;
                int followUps = 0;

                var runTask = invokeFollowUps(
                    syncTcs.Task,
                    () => { refStarted.Set(); return refTcs.Task; },
                    () => active,
                    () => true,
                    (syncDone, refDone) => { Interlocked.Increment(ref followUps); return true; });

                Assert(refStarted.Wait(1000), "refPending did not start for " + reason);
                active = false;
                syncTcs.SetResult(true);
                refTcs.SetResult(true);
                Assert(runTask.Wait(1000), "Isolation test timed out for " + reason);
                Assert(followUps == 0, "Stale follow-up leaked after " + reason);
            }
            Console.WriteLine("PASS [2 & 3A] Decoupled syncPending/refPending (both orders, no-op ref, request/account isolation) and first-screen-first ordering");
        }

        // =========================================================================
        // 3B & 3C. Non-blocking PreviewReference during slow Compute + concurrent invalidation / ABA
        // =========================================================================
        {
            var acct = fp("acct-nonblock");
            var hash = AccountHash(acct);
            var dir200 = Path.Combine(workRoot, "account-calibration", hash, "pro200");
            var dir100 = Path.Combine(workRoot, "account-calibration", hash, "pro100");
            Directory.CreateDirectory(dir200);
            Directory.CreateDirectory(dir100);
            SeedSessionAndWeeklyHistory(patch, workRoot, homeDir, acct, "scope-nb", now, reset);

            var src200 = new Map { { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1000d } } } };
            var src100 = new Map { { "planName", "pro" }, { "selectedPlan", "pro100" }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 500d } } } };

            File.WriteAllText(Path.Combine(dir200, "weekly-" + reset + ".json"), Json.Serialize(new Map {
                { "evidenceVersion", 2 }, { "start", cycleStart }, { "reset", reset },
                { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] },
                { "reference", src200 }
            }), Utf8);
            File.WriteAllText(Path.Combine(dir100, "weekly-" + reset + ".json"), Json.Serialize(new Map {
                { "evidenceVersion", 2 }, { "start", cycleStart }, { "reset", reset },
                { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] },
                { "reference", src100 }
            }), Utf8);

            // Preload pro200 so PreviewReference has an active baseline.
            savePlan(workRoot, acct, "pro200", () => true);
            Assert(preload(workRoot, acct, "pro200", now, () => true, (double)reset), "Preload pro200 before slow Compute");

            var enteredCompute = new ManualResetEventSlim(false);
            var releaseCompute = new ManualResetEventSlim(false);
            var startTicks = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero).AddSeconds(cycleStart).UtcTicks;
            var slowReply = new Map {
                { "reference", new Map { { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1234d } } } } },
                { "start", startTicks }, { "reset", reset }, { "suspect", new object[0] },
                { "preview", new Map { { "Zone", TimeZoneInfo.Local.Id }, { "Forecasts", new object[0] }, { "QuoteDay", 0 }, { "QuoteOverrides", new Map() } } },
                { "writes", new object[] { new Map { { "path", Path.Combine("pro200", "stale-marker.json") }, { "json", "{\"stale\":true}" } } } }
            };
            Func<string, string, Map, Func<Map>, Map> blockingCompute = (r, l, req, prev) => {
                enteredCompute.Set();
                Assert(releaseCompute.Wait(5000), "Blocking compute was not released");
                return slowReply;
            };
            computeField.SetValue(null, blockingCompute);

            var workerTask = Task.Run(() => runCalib(workRoot, acct, src200, now, () => readPlan(workRoot, acct) == "pro200"));
            Assert(enteredCompute.Wait(2000), "Worker did not enter Compute");

            // 3b. PreviewReference must NOT block while Compute is paused!
            var sw = Stopwatch.StartNew();
            var livePreview = preview(workRoot, acct, src200, now.UtcTicks, now.UtcTicks);
            sw.Stop();
            Assert(sw.ElapsedMilliseconds < 500, "PreviewReference blocked on worker Compute (" + sw.ElapsedMilliseconds + "ms)");
            Assert(Convert.ToDouble(((Map)livePreview["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 1000d,
                "PreviewReference returned wrong baseline during slow Compute");

            // 3c. Concurrent tier switch to pro100 + preload pro100 during slow pro200 Compute.
            savePlan(workRoot, acct, "pro100", () => true);
            Assert(preload(workRoot, acct, "pro100", now, () => readPlan(workRoot, acct) == "pro100", (double)reset),
                "Preload pro100 should succeed while stale pro200 worker is in Compute");
            releaseCompute.Set();
            Assert(workerTask.Wait(2000), "Slow pro200 worker task did not exit");
            Assert(!workerTask.Result, "Slow pro200 worker must be rejected after concurrent pro100 switch");
            Assert(!File.Exists(Path.Combine(dir200, "stale-marker.json")), "Rejected pro200 worker wrote deferred file");
            var pro100Preview = preview(workRoot, acct, src100, now.UtcTicks, now.UtcTicks);
            Assert((string)pro100Preview["basis"] != "unverified" &&
                Convert.ToDouble(((Map)pro100Preview["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 500d,
                "Rejected pro200 worker clobbered concurrent pro100 preloaded preview");

            // 3d. ABA switch (pro200 -> pro100 -> pro200) while slow pro200 Compute is in flight.
            enteredCompute.Reset();
            releaseCompute.Reset();
            savePlan(workRoot, acct, "pro200", () => true);
            var abaTask = Task.Run(() => runCalib(workRoot, acct, src200, now, () => readPlan(workRoot, acct) == "pro200"));
            Assert(enteredCompute.Wait(2000), "ABA worker did not enter Compute");
            savePlan(workRoot, acct, "pro100", () => true);
            savePlan(workRoot, acct, "pro200", () => true);
            releaseCompute.Set();
            Assert(abaTask.Wait(2000) && !abaTask.Result, "ABA tier switch during Compute must still reject stale pre-switch worker");
            Assert(!File.Exists(Path.Combine(dir200, "stale-marker.json")), "ABA rejected worker must not commit deferred writes");

            computeField.SetValue(null, defaultCompute);
            Console.WriteLine("PASS [3B & 3C] Non-blocking PreviewReference, concurrent tier switch/preload preservation and ABA invalidation");
        }

        // =========================================================================
        // 4 & 5. workerRevision visible changes, same-cycle date logic, Pro 200 legacy20x -> current promotion & Prior
        // =========================================================================
        {
            var acct = fp("acct-promo");
            var hash = AccountHash(acct);
            var acctDir = Path.Combine(workRoot, "account-calibration", hash);
            var dir200 = Path.Combine(acctDir, "pro200");
            var dirPlus = Path.Combine(acctDir, "plus");
            Directory.CreateDirectory(dir200);
            Directory.CreateDirectory(dirPlus);
            WriteAuth(homeDir, "acct-promo");
            Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login acct-promo");
            SeedSessionAndWeeklyHistory(patch, workRoot, homeDir, acct, "scope-promo", now, reset);

            var legacyRef = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "legacy20x" },
                { "status", "snapshot" }, { "apiModels", new Map { { "gpt-6-astra", 700d } } }
            };
            var currentRef1 = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "current" },
                { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1000d } } }
            };
            var currentRef2 = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "current" },
                { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1234d } } }
            };

            // 5a. Non-provisional Pro 200 legacy20x + rolling-legacy-v1.json (yesterday forecast = 777).
            File.WriteAllText(Path.Combine(dir200, "weekly-" + reset + ".json"), Json.Serialize(new Map {
                { "evidenceVersion", 2 }, { "start", cycleStart }, { "reset", reset },
                { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] },
                { "reference", legacyRef }
            }), Utf8);
            File.WriteAllText(Path.Combine(dir200, "rolling-legacy-v1.json"), Json.Serialize(new Map {
                { "Zone", TimeZoneInfo.Local.Id }, { "CycleStart", cycleStart }, { "CycleReset", reset },
                { "QuoteDay", todayDay - 1 }, { "QuoteOverrides", new Map() },
                { "Forecasts", new object[] {
                    new Map { { "Day", todayDay - 1 }, { "Days", 3 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 777d } }
                }}
            }), Utf8);

            savePlan(workRoot, acct, "pro200", () => true);
            Assert(preload(workRoot, acct, "pro200", now, () => true, (double)reset), "Preload non-provisional legacy20x Pro 200");
            Assert(!needsQuote(workRoot, acct, legacyRef), "legacy20x source must not trigger upgrade on legacy20x preview");
            Assert(needsQuote(workRoot, acct, currentRef1), "NeedsPreviewQuote must detect Pro 200 legacy20x upgrade to current");
            Assert(!needsQuote(workRoot, acct, new Map { { "selectedPlan", "pro100" }, { "referenceKind", "current" }, { "apiModels", new Map { { "gpt-6-astra", 500d } } } }),
                "NeedsPreviewQuote must not match wrong Pro tier");
            Assert(!needsQuote(workRoot, fp("other-acct"), currentRef1),
                "NeedsPreviewQuote must not match different account");

            // Promote using REAL --usage-worker subprocess!
            var promoNow = DateTimeOffset.UtcNow;
            long revBeforePromo = getCalibRev();
            Assert(runCalib(workRoot, acct, currentRef1, promoNow, () => readPlan(workRoot, acct) == "pro200"),
                "Real worker promotion of Pro 200 legacy20x -> current should succeed");
            long revAfterPromo = getCalibRev();
            Assert(revAfterPromo > revBeforePromo, "Pro 200 promotion must advance CalibrationRevision");

            // Verify disk weekly file has current quote, quoteDay, and previousQuote.
            var promotedDisk = (Map)Json.DeserializeObject(File.ReadAllText(Path.Combine(dir200, "weekly-" + reset + ".json"), Utf8));
            var promotedDiskRef = (Map)promotedDisk["reference"];
            Assert((string)promotedDiskRef["referenceKind"] == "current" &&
                Convert.ToInt32(promotedDiskRef["quoteDay"], CultureInfo.InvariantCulture) == todayDay &&
                promotedDiskRef["previousQuote"] is Map,
                "Promoted weekly file must persist current quote, quoteDay and previousQuote");

            // Today (>= quoteDay) uses current 1000; yesterday (< quoteDay) uses Prior rolling-legacy forecast 777!
            var todayAfterPromo = preview(workRoot, acct, currentRef1, promoNow.UtcTicks, promoNow.UtcTicks);
            var yesterday = promoNow.AddDays(-1);
            var yesterdayAfterPromo = preview(workRoot, acct, currentRef1, yesterday.UtcTicks, yesterday.UtcTicks);
            Assert(Convert.ToDouble(((Map)todayAfterPromo["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 1000d,
                "Promoted Pro 200 today preview should use current 1000");
            Assert(Convert.ToDouble(((Map)yesterdayAfterPromo["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 777d,
                "Promoted Pro 200 yesterday preview must preserve legacy Prior forecast 777");

            // After promotion, first valid current quote is locked: NeedsPreviewQuote is false and newer currentRef2 must NOT overwrite 1000 or bump workerRevision!
            Assert(!needsQuote(workRoot, acct, currentRef2), "Already-promoted current Pro 200 must not request re-promotion");
            Assert(runCalib(workRoot, acct, currentRef2, promoNow.AddMinutes(5), () => readPlan(workRoot, acct) == "pro200"),
                "Repeated real worker calibration with newer current catalog should succeed cleanly");
            long revAfterRepeat = getCalibRev();
            Assert(revAfterRepeat == revAfterPromo,
                "Identical locked quote after real worker repeat must NOT advance CalibrationRevision (" + revAfterPromo + " -> " + revAfterRepeat + ")");
            var lockedToday = preview(workRoot, acct, currentRef2, promoNow.UtcTicks, promoNow.UtcTicks);
            Assert(Convert.ToDouble(((Map)lockedToday["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 1000d,
                "First valid locked current quote 1000 must be preserved when newer current catalog arrives");

            // 4b. PreloadActivePreview followed by identical real worker calibration must NOT spuriously bump CalibrationRevision!
            invalidate();
            Assert(preload(workRoot, acct, "pro200", promoNow, () => true, (double)reset), "Preload promoted Pro 200 from disk");
            long revAfterPreload = getCalibRev();
            Assert(runCalib(workRoot, acct, currentRef1, promoNow.AddMinutes(6), () => readPlan(workRoot, acct) == "pro200"),
                "Real worker after matching preload should succeed");
            Assert(getCalibRev() == revAfterPreload,
                "Real worker matching preloaded Pro 200 (with Prior) must NOT spuriously bump CalibrationRevision");

            // 5b. Provisional legacy20x (no rolling-legacy-v1.json) promotion preserves historical previousQuote 700 for earlier days.
            var acctProv = fp("acct-prov");
            var hashProv = AccountHash(acctProv);
            var dirProv = Path.Combine(workRoot, "account-calibration", hashProv, "pro200");
            Directory.CreateDirectory(dirProv);
            WriteAuth(homeDir, "acct-prov");
            Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login acct-prov");
            SeedSessionAndWeeklyHistory(patch, workRoot, homeDir, acctProv, "scope-prov", now, reset);
            var provLegacy = new Map(legacyRef) { { "provisional", true } };
            File.WriteAllText(Path.Combine(dirProv, "weekly-" + reset + ".json"), Json.Serialize(new Map {
                { "evidenceVersion", 2 }, { "start", cycleStart }, { "reset", reset },
                { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] },
                { "reference", provLegacy }
            }), Utf8);
            savePlan(workRoot, acctProv, "pro200", () => true);
            var provNow = DateTimeOffset.UtcNow;
            Assert(preload(workRoot, acctProv, "pro200", provNow, () => true, (double)reset), "Preload provisional legacy20x");
            Assert(needsQuote(workRoot, acctProv, currentRef1), "Provisional legacy20x must trigger promotion");
            Assert(runCalib(workRoot, acctProv, currentRef1, provNow, () => readPlan(workRoot, acctProv) == "pro200"), "Promote provisional legacy20x");
            var provToday = preview(workRoot, acctProv, currentRef1, provNow.UtcTicks, provNow.UtcTicks);
            var provYesterday = preview(workRoot, acctProv, currentRef1, yesterday.UtcTicks, yesterday.UtcTicks);
            Assert(Convert.ToDouble(((Map)provToday["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 1000d, "Provisional promoted today = 1000");
            Assert(Convert.ToDouble(((Map)provYesterday["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 700d, "Provisional promoted yesterday preserves previousQuote 700");

            // 5c. Plus unavailable quote -> NeedsPreviewQuote true -> recovers with quoteDay (yesterday stays unavailable, today gets locked quote).
            WriteAuth(homeDir, "acct-promo");
            Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Restore login acct-promo");
            var unavailPlus = new Map { { "planName", "plus" }, { "selectedPlan", "plus" }, { "referenceKind", "current" }, { "status", "unavailable" }, { "models", null }, { "apiModels", null } };
            var livePlus1 = new Map { { "planName", "plus" }, { "selectedPlan", "plus" }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 120d } } } };
            var livePlus2 = new Map { { "planName", "plus" }, { "selectedPlan", "plus" }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 150d } } } };
            File.WriteAllText(Path.Combine(dirPlus, "weekly-" + reset + ".json"), Json.Serialize(new Map {
                { "evidenceVersion", 2 }, { "start", cycleStart }, { "reset", reset },
                { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] },
                { "reference", unavailPlus }
            }), Utf8);
            invalidate();
            var plusNow = DateTimeOffset.UtcNow;
            Assert(preload(workRoot, acct, "plus", plusNow, () => true, (double)reset), "Preload unavailable Plus");
            Assert(needsQuote(workRoot, acct, livePlus1), "Unavailable Plus must request preview quote");
            long revBeforePlus = getCalibRev();
            Assert(runCalib(workRoot, acct, livePlus1, plusNow, () => true), "Recover Plus quote via real worker");
            Assert(getCalibRev() > revBeforePlus, "Plus quote recovery must advance CalibrationRevision");
            Assert(!needsQuote(workRoot, acct, livePlus2), "Recovered Plus quote must lock first valid price");
            var plusToday = preview(workRoot, acct, livePlus2, plusNow.UtcTicks, plusNow.UtcTicks);
            var plusYesterday = preview(workRoot, acct, livePlus2, yesterday.UtcTicks, yesterday.UtcTicks);
            Assert(Convert.ToDouble(((Map)plusToday["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 120d, "Plus today keeps first valid locked 120");
            Assert((string)plusYesterday["status"] == "unavailable" && ((Map)plusYesterday["apiModels"]).Count == 0,
                "Plus yesterday before quoteDay stays unavailable (no retroactive quote)");

            // 4c. Same-cycle date logic, QuoteOverrides, suspect changes & forecast updates all advance CalibrationRevision.
            var startTicks = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero).AddSeconds(cycleStart).UtcTicks;
            Func<object[], int, Map, string[], Map> makeReply = (forecasts, qDay, qOverrides, susp) => new Map {
                { "reference", new Map(livePlus1) }, { "start", startTicks }, { "reset", reset },
                { "suspect", susp.Cast<object>().ToArray() },
                { "preview", new Map { { "Zone", TimeZoneInfo.Local.Id }, { "Forecasts", forecasts }, { "QuoteDay", qDay }, { "QuoteOverrides", qOverrides } } }
            };
            Map currentMock = makeReply(new object[] {
                new Map { { "Day", todayDay }, { "Days", 3 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 110d } }
            }, 0, new Map(), new string[0]);
            computeField.SetValue(null, (Func<string, string, Map, Func<Map>, Map>)((r, l, req, prev) => currentMock));

            invalidate();
            Assert(runCalib(workRoot, acct, livePlus1, now, () => true), "Initial forecast run");
            long r1 = getCalibRev();
            Assert(runCalib(workRoot, acct, livePlus1, now.AddMinutes(5), () => true), "Same forecast repeat");
            Assert(getCalibRev() == r1, "Same forecast repeat must NOT advance CalibrationRevision");

            // Add next day forecast in the SAME cycle -> advances revision AND preserves Day D vs Day D+1 lookup.
            currentMock = makeReply(new object[] {
                new Map { { "Day", todayDay }, { "Days", 3 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 110d } },
                new Map { { "Day", todayDay + 1 }, { "Days", 4 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 125d } }
            }, 0, new Map(), new string[0]);
            Assert(runCalib(workRoot, acct, livePlus1, now.AddDays(1), () => true), "Same-cycle next-day forecast");
            long r2 = getCalibRev();
            Assert(r2 > r1, "Same-cycle next-day forecast must advance CalibrationRevision");
            var dayDPreview = preview(workRoot, acct, livePlus1, now.UtcTicks, now.UtcTicks);
            var dayD1Preview = preview(workRoot, acct, livePlus1, now.AddDays(1).UtcTicks, now.AddDays(1).UtcTicks);
            Assert(Convert.ToDouble(((Map)dayDPreview["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 110d &&
                Convert.ToDouble(((Map)dayD1Preview["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 125d,
                "Same-cycle date lookup must distinguish Day D (110) and Day D+1 (125)");

            // QuoteOverrides change advances revision.
            currentMock = makeReply(new object[] {
                new Map { { "Day", todayDay }, { "Days", 3 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 110d } },
                new Map { { "Day", todayDay + 1 }, { "Days", 4 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 125d } }
            }, todayDay + 1, new Map { { "gpt-6-astra", false } }, new string[0]);
            Assert(runCalib(workRoot, acct, livePlus1, now.AddDays(1), () => true), "QuoteOverrides change");
            long r3 = getCalibRev();
            Assert(r3 > r2, "QuoteOverrides change must advance CalibrationRevision");

            // Suspect change advances revision.
            currentMock = makeReply(new object[] {
                new Map { { "Day", todayDay }, { "Days", 3 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 110d } },
                new Map { { "Day", todayDay + 1 }, { "Days", 4 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 125d } }
            }, todayDay + 1, new Map { { "gpt-6-astra", false } }, new[] { "gpt-6-astra" });
            Assert(runCalib(workRoot, acct, livePlus1, now.AddDays(1), () => true), "Suspect change");
            long r4 = getCalibRev();
            Assert(r4 > r3, "Suspect change must advance CalibrationRevision");

            // 4d. Multi-member PeerView + ReferenceRevision() cacheOnly heartbeat check:
            // Identical real worker calibration must keep ReferenceRevision() stable (no refreshInterval:true),
            // whereas a real visible change advances ReferenceRevision() so cacheOnly triggers refreshInterval:true.
            var peerViewType = usageSync.GetNestedType("PeerView", BindingFlags.Public | BindingFlags.NonPublic);
            var refRevisionMethod = patch.GetMethod("ReferenceRevision", StaticAny);
            Func<string> getRefRev = () => (string)refRevisionMethod.Invoke(null, null);
            var peerViewCtor = peerViewType.GetConstructor(new[] { typeof(string), typeof(string) });
            var peerRevField = peerViewType.GetField("Revision");
            var memberSyncCfg = new Map {
                { "version", 1 },
                { "accounts", new Map {
                    { hash, new Map { { "role", "member" }, { "enabled", true }, { "memberId", "member-2" }, { "groupId", "grp-multi" } } }
                }}
            };
            File.WriteAllText(Path.Combine(workRoot, "sync-config.json"), Json.Serialize(memberSyncCfg), Utf8);
            var savedPeerRev = (string)peerRevField.GetValue(peerViewCtor.Invoke(new object[] { workRoot, acct }));
            var savedRefRev = getRefRev();
            // Repeated identical worker run must keep both PeerView.Revision and ReferenceRevision() identical -> cacheOnly stays lightweight.
            Assert(runCalib(workRoot, acct, livePlus1, now.AddDays(1).AddMinutes(5), () => true), "Identical repeat under multi-member config");
            var afterRepeatPeerRev = (string)peerRevField.GetValue(peerViewCtor.Invoke(new object[] { workRoot, acct }));
            var afterRepeatRefRev = getRefRev();
            Assert(afterRepeatPeerRev == savedPeerRev && afterRepeatRefRev == savedRefRev,
                "Identical worker quote triggered cacheOnly refreshInterval:true (" + savedRefRev + " -> " + afterRepeatRefRev + ")");
            // Real visible forecast rate change must advance ReferenceRevision() so cacheOnly emits refreshInterval:true.
            currentMock = makeReply(new object[] {
                new Map { { "Day", todayDay }, { "Days", 3 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 110d } },
                new Map { { "Day", todayDay + 1 }, { "Days", 4 }, { "Start", cycleStart }, { "Reset", reset }, { "Model", "gpt-6-astra" }, { "Weekly", 130d } }
            }, todayDay + 1, new Map { { "gpt-6-astra", false } }, new[] { "gpt-6-astra" });
            Assert(runCalib(workRoot, acct, livePlus1, now.AddDays(1).AddMinutes(10), () => true), "Changed forecast under multi-member config");
            Assert(getRefRev() != savedRefRev, "Visible forecast change must advance ReferenceRevision() for cacheOnly heartbeat");

            Console.WriteLine("PASS [4 & 5] workerRevision visible-change gating, multi-member cacheOnly stability, same-cycle date logic, Pro 200 promotion, Prior and locked quote");
        }

        // =========================================================================
        // 6. Immediate Pro100/200/500 plan-changes.json on tier switch, delayed real-worker
        //    attribution, initial history variants, rapid back-and-forth, stale-worker protection, and Plus isolation
        // =========================================================================
        {
            computeField.SetValue(null, defaultCompute);
            var writeRefPlan = refPlans.GetMethod("Write", StaticAny);
            var commitWrites = usageSync.GetMethod("CommitCalibrationWrites", StaticAny);
            Func<string, Map[]> readPlanHistory = path =>
                ((object[])Json.DeserializeObject(File.ReadAllText(path, Utf8))).Cast<Map>().ToArray();

            // 6a. Real --usage-worker delayed-calibration attribution (Pro200 -> Pro100 -> Pro200 -> Pro500):
            //     Even when the worker runs 5 minutes AFTER switching to Pro100, usage right after the switch
            //     must be attributed to Pro100 (5 points) and NEVER leak into Pro200 (remains 5 points, not 10).
            {
                var tierRoot = workRoot;
                var tierHome = Path.Combine(workRoot, "home-tier-delay");
                var tierSessions = Directory.CreateDirectory(Path.Combine(tierHome, "sessions")).FullName;
                Environment.SetEnvironmentVariable("CODEX_HOME", tierHome);
                string acctId = "tier-delay-acct";
                string acct = fp(acctId);
                string acctHash = AccountHash(acct);
                WriteAuth(tierHome, acctId);
                Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login tier-delay-acct");

                string accountDir = Path.Combine(tierRoot, "account-calibration", acctHash);
                string historyDir = Directory.CreateDirectory(Path.Combine(tierRoot, "account-usage-history", acctHash)).FullName;
                string planPath = Path.Combine(accountDir, "plan-changes.json");
                const string model = "gpt-6.3-astra";
                var tierReset = DateTimeOffset.UtcNow.AddDays(5).ToUnixTimeSeconds();

                var lines = new List<string> {
                    Json.Serialize(new { type = "session_meta", payload = new { id = "tiers", session_id = "session", creator_account_id = acctId, account_scoped = true, model_provider = "openai", service_tier = "default" } }),
                    Json.Serialize(new { type = "turn_context", payload = new { model = model } })
                };
                Func<int, object> usage = n => new {
                    input_tokens = n * 2500000, cached_input_tokens = 0, cache_write_input_tokens = 0,
                    output_tokens = 0, reasoning_output_tokens = 0, total_tokens = n * 2500000
                };
                Action<DateTimeOffset, double> addSample = (at, used) => {
                    string p = Path.Combine(historyDir, at.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + ".jsonl");
                    File.AppendAllText(p, Json.Serialize(new { at = at.ToString("o"), used = used, reset = tierReset, segment = "fixture" }) + "\n", Utf8);
                };
                Action<DateTimeOffset, int> addTokenPoint = (at, i) => {
                    lines.Add(Json.Serialize(new {
                        type = "event_msg", timestamp = at.ToString("o"),
                        payload = new {
                            type = "token_count",
                            info = new { total_token_usage = usage(i), last_token_usage = usage(1) },
                            rate_limits = new { limit_id = "codex", plan_type = "pro", secondary = new { used_percent = 10 + i * 5, window_minutes = 10080, resets_at = tierReset } }
                        }
                    }));
                    File.WriteAllLines(Path.Combine(tierSessions, "events.jsonl"), lines, Utf8);
                };
                Func<string, DateTimeOffset, double> runTierWorker = (tier, at) => {
                    var src = new Map { { "planName", "pro" }, { "selectedPlan", tier }, { "apiModels", new Map { { model, 400d } } }, { "referenceKind", "current" }, { "status", "ok" } };
                    bool ok = runCalib(tierRoot, acct, src, at, () => readPlan(tierRoot, acct) == tier);
                    Assert(ok, "Real worker calibration failed for " + tier);
                    var book = (Map)Json.DeserializeObject(File.ReadAllText(Path.Combine(accountDir, tier, "rolling-v1.json"), Utf8));
                    return ((object[])book["Days"]).Cast<Map>().Sum(d => Convert.ToDouble(d["Points"], CultureInfo.InvariantCulture));
                };

                // Initial selection: Pro200 -> plan-changes.json starts at At=0 so earlier Pro200 work still calibrates.
                savePlan(tierRoot, acct, "pro200", () => true);
                Assert(File.Exists(planPath), "Initial Pro200 selection must initialize plan-changes.json");
                var initEntries = readPlanHistory(planPath);
                Assert(initEntries.Length == 1 && (string)initEntries[0]["Plan"] == "pro200" && Convert.ToInt64(initEntries[0]["At"]) == 0,
                    "Initial Pro200 plan history must be [pro200@0]");

                var tBase = DateTimeOffset.UtcNow;
                // DailyWork never pairs samples across local midnight. In the first
                // ten minutes, put the entire initial interval before midnight.
                if (tBase.LocalDateTime.TimeOfDay < TimeSpan.FromMinutes(10))
                    tBase = tBase.AddMinutes(-10);
                addSample(tBase.AddMinutes(-10), 10);
                addTokenPoint(tBase.AddMinutes(-8), 1);
                addSample(tBase.AddMinutes(-5), 15);
                Assert(runTierWorker("pro200", tBase.AddMinutes(-4)) == 5d, "Initial Pro200 interval should attribute 5 points");

                // Switch to Pro100 at real wall-clock time; plan-changes.json must update IMMEDIATELY before any worker runs.
                var beforeSwitch1 = DateTimeOffset.UtcNow;
                savePlan(tierRoot, acct, "pro100", () => true);
                var afterSwitch1 = DateTimeOffset.UtcNow;
                var afterPro100Entries = readPlanHistory(planPath);
                Assert(afterPro100Entries.Length == 2 && (string)afterPro100Entries[0]["Plan"] == "pro200" &&
                    (string)afterPro100Entries[1]["Plan"] == "pro100",
                    "Switching to Pro100 must immediately append pro100 to plan-changes.json");
                long tSwitch1 = Convert.ToInt64(afterPro100Entries[1]["At"]);
                Assert(tSwitch1 >= beforeSwitch1.UtcTicks && tSwitch1 <= afterSwitch1.UtcTicks,
                    "Pro100 switch timestamp must match real selection time");

                // Do NOT run worker yet! Record 5pp of Pro100 usage right after tSwitch1, then run worker 5 minutes later.
                var tSwitch1At = new DateTimeOffset(tSwitch1, TimeSpan.Zero);
                addSample(tSwitch1At.AddMilliseconds(10), 15);
                addTokenPoint(tSwitch1At.AddMilliseconds(20), 2);
                addSample(tSwitch1At.AddMilliseconds(30), 20);
                // Ensure real wall clock advances past the Pro100 samples before switching back to Pro200.
                while (DateTimeOffset.UtcNow.UtcTicks <= tSwitch1At.AddMilliseconds(50).UtcTicks) Thread.Sleep(10);

                var planBeforeDelayedWorker = File.ReadAllText(planPath, Utf8);
                double pro100Points = runTierWorker("pro100", tSwitch1At.AddMinutes(5));
                Assert(pro100Points == 5d, "Delayed Pro100 real worker must attribute 5 points (not 0): got " + pro100Points);
                Assert(File.ReadAllText(planPath, Utf8) == planBeforeDelayedWorker,
                    "Delayed Pro100 worker must NOT shift plan-changes.json switch timestamp to T+5min");

                // Switch back to Pro200 at real wall-clock time (after Pro100 samples) -> Pro200 must stay 5 points (NOT 10)!
                savePlan(tierRoot, acct, "pro200", () => true);
                var backEntries = readPlanHistory(planPath);
                Assert(backEntries.Length == 3 && (string)backEntries[2]["Plan"] == "pro200" &&
                    Convert.ToInt64(backEntries[2]["At"]) > tSwitch1At.AddMilliseconds(30).UtcTicks,
                    "Switching back to Pro200 must record real switch time after Pro100 samples");
                long tSwitch2 = Convert.ToInt64(backEntries[2]["At"]);
                double pro200Points = runTierWorker("pro200", new DateTimeOffset(tSwitch2, TimeSpan.Zero).AddMinutes(6));
                Assert(pro200Points == 5d, "Pro200 must keep 5 points and NEVER absorb Pro100's 5 points: got " + pro200Points);

                // Switch to Pro500 with delayed worker -> Pro500 gets its own 5 points cleanly.
                var tSwitch2At = new DateTimeOffset(tSwitch2, TimeSpan.Zero);
                while (DateTimeOffset.UtcNow.UtcTicks <= tSwitch2At.AddMilliseconds(20).UtcTicks) Thread.Sleep(10);
                savePlan(tierRoot, acct, "pro500", () => true);
                var pro500Entries = readPlanHistory(planPath);
                Assert(pro500Entries.Length == 4 && (string)pro500Entries[3]["Plan"] == "pro500",
                    "Switching to Pro500 must immediately append pro500");
                var tSwitch3At = new DateTimeOffset(Convert.ToInt64(pro500Entries[3]["At"]), TimeSpan.Zero);
                addSample(tSwitch3At.AddMilliseconds(10), 20);
                addTokenPoint(tSwitch3At.AddMilliseconds(20), 3);
                addSample(tSwitch3At.AddMilliseconds(30), 25);
                double pro500Points = runTierWorker("pro500", tSwitch3At.AddMinutes(5));
                Assert(pro500Points == 5d, "Delayed Pro500 real worker must attribute its own 5 points: got " + pro500Points);

                // Stale worker whose request timestamp predates tSwitch3 must be rejected and NEVER overwrite plan-changes.json.
                var planBeforeStale = File.ReadAllText(planPath, Utf8);
                var stalePro200Src = new Map { { "planName", "pro" }, { "selectedPlan", "pro200" }, { "apiModels", new Map { { model, 400d } } }, { "referenceKind", "current" }, { "status", "ok" } };
                bool staleAccepted = runCalib(tierRoot, acct, stalePro200Src, tSwitch3At.AddMinutes(-1), null);
                Assert(!staleAccepted, "Worker with timestamp older than latest plan-changes.json must be rejected");
                Assert(File.ReadAllText(planPath, Utf8) == planBeforeStale, "Timestamp-older worker must not alter plan-changes.json");

                // Direct CommitCalibrationWrites defense-in-depth: older or conflicting same-tick plan-changes.json must never overwrite newer disk history.
                var olderPlanJson = Json.Serialize(new object[] {
                    new Map { { "At", 0L }, { "Plan", "pro200" } },
                    new Map { { "At", tSwitch1 }, { "Plan", "pro100" } }
                });
                var conflictingSameTickJson = Json.Serialize(new object[] {
                    new Map { { "At", 0L }, { "Plan", "pro200" } },
                    new Map { { "At", tSwitch3At.UtcTicks }, { "Plan", "pro100" } }
                });
                commitWrites.Invoke(null, new object[] { tierRoot, acct, new object[] {
                    new Map { { "path", "plan-changes.json" }, { "json", olderPlanJson } }
                }});
                Assert(File.ReadAllText(planPath, Utf8) == planBeforeStale, "CommitCalibrationWrites must not overwrite newer plan-changes.json with older history");
                commitWrites.Invoke(null, new object[] { tierRoot, acct, new object[] {
                    new Map { { "path", "plan-changes.json" }, { "json", conflictingSameTickJson } }
                }});
                Assert(File.ReadAllText(planPath, Utf8) == planBeforeStale, "CommitCalibrationWrites must not overwrite plan-changes.json with conflicting same-tick plan");
            }

            // 6b. Initial history variants, normalization, empty clear, inactive guard, rapid back-and-forth & clock rollback.
            {
                var initRoot = Path.Combine(workRoot, "tier-init");
                Directory.CreateDirectory(initRoot);

                // 6b-i. Existing pro200 dir without plan-changes.json -> switches to pro500.
                var acctDirUpgrade = fp("init-existing-dir");
                var dirUpgradePath = Path.Combine(initRoot, "account-calibration", AccountHash(acctDirUpgrade));
                Directory.CreateDirectory(Path.Combine(dirUpgradePath, "pro200"));
                savePlan(initRoot, acctDirUpgrade, "pro500", () => true);
                var e1 = readPlanHistory(Path.Combine(dirUpgradePath, "plan-changes.json"));
                Assert(e1.Length == 2 && (string)e1[0]["Plan"] == "pro200" && Convert.ToInt64(e1[0]["At"]) == 0 &&
                    (string)e1[1]["Plan"] == "pro500" && Convert.ToInt64(e1[1]["At"]) > 0,
                    "Upgrading existing pro200 dir to pro500 must record [pro200@0, pro500@now]");

                // 6b-ii. Prior ReferencePlans="pro200" with NO calibration dir yet -> switches to pro100.
                var acctRefOnly = fp("init-ref-only");
                var refOnlyDir = Path.Combine(initRoot, "account-calibration", AccountHash(acctRefOnly));
                writeRefPlan.Invoke(null, new object[] { initRoot, acctRefOnly, "pro200" });
                savePlan(initRoot, acctRefOnly, "pro100", () => true);
                var e2 = readPlanHistory(Path.Combine(refOnlyDir, "plan-changes.json"));
                Assert(e2.Length == 2 && (string)e2[0]["Plan"] == "pro200" && Convert.ToInt64(e2[0]["At"]) == 0 &&
                    (string)e2[1]["Plan"] == "pro100" && Convert.ToInt64(e2[1]["At"]) > 0,
                    "Switching before first worker run must seed baseline from prior ReferencePlans");

                // 6b-iii. Legacy multi-tier account (plus/ + pro200/, no plan-changes.json) -> selects pro500 -> [null@0, pro500@now].
                var acctLegacyMulti = fp("init-legacy-multi");
                var legacyMultiDir = Path.Combine(initRoot, "account-calibration", AccountHash(acctLegacyMulti));
                Directory.CreateDirectory(Path.Combine(legacyMultiDir, "plus"));
                Directory.CreateDirectory(Path.Combine(legacyMultiDir, "pro200"));
                savePlan(initRoot, acctLegacyMulti, "pro500", () => true);
                var e3 = readPlanHistory(Path.Combine(legacyMultiDir, "plan-changes.json"));
                Assert(e3.Length == 2 && e3[0]["Plan"] == null && Convert.ToInt64(e3[0]["At"]) == 0 &&
                    (string)e3[1]["Plan"] == "pro500" && Convert.ToInt64(e3[1]["At"]) > 0,
                    "Legacy multi-tier upgrade must preserve null@0 baseline before first known switch");

                // 6b-iv. Alias pro200-current normalization, same-plan no-op, empty clear, and inactive guard.
                var acctAlias = fp("init-alias");
                var aliasDir = Path.Combine(initRoot, "account-calibration", AccountHash(acctAlias));
                var aliasPlanPath = Path.Combine(aliasDir, "plan-changes.json");
                bool guardThrew = false;
                try { savePlan(initRoot, acctAlias, "pro200", () => false); }
                catch (TargetInvocationException ex) when (ex.InnerException is IOException) { guardThrew = true; }
                Assert(guardThrew && !File.Exists(aliasPlanPath) && readPlan(initRoot, acctAlias) == "",
                    "Inactive SaveReferencePlan must throw IOException without writing ReferencePlans or plan-changes.json");

                savePlan(initRoot, acctAlias, "pro200-current", () => true);
                var e4 = readPlanHistory(aliasPlanPath);
                Assert(e4.Length == 1 && (string)e4[0]["Plan"] == "pro200" && Convert.ToInt64(e4[0]["At"]) == 0,
                    "pro200-current must normalize to pro200 in plan-changes.json");
                var aliasBeforeNoop = File.ReadAllText(aliasPlanPath, Utf8);
                savePlan(initRoot, acctAlias, "pro200", () => true);
                Assert(File.ReadAllText(aliasPlanPath, Utf8) == aliasBeforeNoop, "Re-selecting identical tier must not rewrite plan-changes.json");
                savePlan(initRoot, acctAlias, "", () => true);
                Assert(File.ReadAllText(aliasPlanPath, Utf8) == aliasBeforeNoop && readPlan(initRoot, acctAlias) == "",
                    "Clearing Pro tier to empty string must leave plan-changes.json intact");

                // 6b-v. Rapid back-and-forth switching (same-tick coalescing + distinct ticks) and clock-rollback monotonicity.
                var acctRapid = fp("rapid-switch");
                var rapidPlanPath = Path.Combine(initRoot, "account-calibration", AccountHash(acctRapid), "plan-changes.json");
                savePlan(initRoot, acctRapid, "pro200", () => true);
                long prevLatestAt = 0;
                foreach (var tier in new[] { "pro100", "pro500", "pro200", "pro100", "pro500", "pro100" })
                {
                    savePlan(initRoot, acctRapid, tier, () => true);
                    var cur = readPlanHistory(rapidPlanPath);
                    long latestAt = Convert.ToInt64(cur[cur.Length - 1]["At"]);
                    Assert(latestAt >= prevLatestAt, "Rapid back-and-forth switch must keep latest.At monotonic");
                    Assert((string)cur[cur.Length - 1]["Plan"] == tier, "Rapid switch latest plan mismatch");
                    for (int k = 1; k < cur.Length; k++)
                        Assert(Convert.ToInt64(cur[k]["At"]) > Convert.ToInt64(cur[k - 1]["At"]),
                            "Rapid switch must not leave zero-duration duplicate timestamps in plan-changes.json");
                    prevLatestAt = latestAt;
                }

                // Clock rollback resilience: future latest.At on disk + tier switch keeps monotonic At and updates plan.
                long futureAt = DateTimeOffset.UtcNow.AddMinutes(10).UtcTicks;
                File.WriteAllText(rapidPlanPath, Json.Serialize(new object[] {
                    new Map { { "At", 0L }, { "Plan", "pro200" } },
                    new Map { { "At", futureAt }, { "Plan", "pro100" } }
                }), Utf8);
                savePlan(initRoot, acctRapid, "pro500", () => true);
                var afterRollback = readPlanHistory(rapidPlanPath);
                Assert(afterRollback.Length == 2 && (string)afterRollback[1]["Plan"] == "pro500" &&
                    Convert.ToInt64(afterRollback[1]["At"]) == futureAt && readPlan(initRoot, acctRapid) == "pro500",
                    "Tier switch after clock rollback must keep monotonic timestamp and update plan");

                // Locked plan-changes.json write failure must NOT leave ReferencePlans diverged from plan-changes.json.
                var acctLocked = fp("locked-history");
                var lockedPlanPath = Path.Combine(initRoot, "account-calibration", AccountHash(acctLocked), "plan-changes.json");
                savePlan(initRoot, acctLocked, "pro100", () => true);
                using (var fs = File.Open(lockedPlanPath, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    bool ioFailed = false;
                    try { savePlan(initRoot, acctLocked, "pro200", () => true); }
                    catch (TargetInvocationException ex) when (ex.InnerException is IOException) { ioFailed = true; }
                    Assert(ioFailed && readPlan(initRoot, acctLocked) == "pro100",
                        "Failed plan-changes.json write must keep ReferencePlans unchanged at pro100");
                }
                var lockedAfter = readPlanHistory(lockedPlanPath);
                Assert(lockedAfter.Length == 1 && (string)lockedAfter[0]["Plan"] == "pro100",
                    "Failed plan-changes.json write must leave plan-changes.json intact at pro100");
            }

            // 6c. Pure Plus account unaffected (no plan-changes.json created, normal real-worker calibration).
            {
                var plusRoot = workRoot;
                var plusHome = Path.Combine(workRoot, "home-pure-plus");
                Environment.SetEnvironmentVariable("CODEX_HOME", plusHome);
                var plusAcct = fp("pure-plus-acct");
                var plusHash = AccountHash(plusAcct);
                WriteAuth(plusHome, "pure-plus-acct");
                Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login pure-plus-acct");
                var plusNow = DateTimeOffset.UtcNow;
                var plusReset = plusNow.AddDays(5).ToUnixTimeSeconds();
                SeedSessionAndWeeklyHistory(patch, plusRoot, plusHome, plusAcct, "scope-plus", plusNow, plusReset);
                var purePlusSrc = new Map { { "planName", "plus" }, { "selectedPlan", "plus" }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 120d } } } };
                Assert(runCalib(plusRoot, plusAcct, purePlusSrc, plusNow, () => true), "Pure Plus real worker calibration should succeed");
                Assert(!File.Exists(Path.Combine(plusRoot, "account-calibration", plusHash, "plan-changes.json")),
                    "Pure single-plan Plus account must not unnecessarily create plan-changes.json");
                Assert(File.Exists(Path.Combine(plusRoot, "account-calibration", plusHash, "plus", "weekly-" + plusReset + ".json")),
                    "Pure Plus real worker must persist plus weekly file");
            }

            Environment.SetEnvironmentVariable("CODEX_HOME", homeDir);
            Console.WriteLine("PASS [6] Immediate Pro100/200/500 plan-changes.json, delayed real-worker attribution (5/5/5), initial history, rapid switches, stale-worker guard and Plus isolation");
        }

        // =========================================================================
        // 7. Real incident quote protection & upgrade auto-recovery via real --usage-worker:
        //    - Pre-upgrade corrupted early-<19:02:47>.json + rolling-v1.json (CycleStart=19:02:47 + bogus forecast)
        //      + team-rates.json (starting 19:02:47) with original weekly-<R>.json still on disk.
        //    - Replaying raw history + Peer C +2s drift must reuse weekly-<R>.json, restore original forecast price/date,
        //      repair rolling-v1.json & team-rates.json, leave early-<19:02:47>.json untouched & unused,
        //      protect PreloadActivePreview against unconfirmed +2s officialResetAt, and perform zero rewrites on repeat.
        //    - Covers Synced Pro 200 (with legacy20x history lock), Local Pro, and Single Plus.
        // =========================================================================
        {
            var recRoot = Path.Combine(workRoot, "recovery-root");
            var recHome = Path.Combine(recRoot, "home");
            Directory.CreateDirectory(recHome);
            Environment.SetEnvironmentVariable("CODEX_HOME", recHome);
            var recExe = Path.Combine(recRoot, "CodexNativeQuotaPatch.next.exe");
            File.Copy(exePath, recExe, true);

            // Use real-incident relative offsets anchored near UtcNow so active cycle is live.
            var recNow = DateTimeOffset.UtcNow;
            var recReset = recNow.AddDays(2).AddHours(12).ToUnixTimeSeconds();
            var recCycleStart = recReset - 604800L;
            var recTodayDay = (int)(recNow.LocalDateTime.Ticks / TimeSpan.TicksPerDay);
            var recT0 = recNow.AddMinutes(-12);
            var recT1 = recNow.AddMinutes(-10);
            var recT2Drift = recNow.AddMinutes(-5);
            var recT3Return = recNow.AddMinutes(-4);
            var recT4 = recNow.AddMinutes(-2);
            var recBogusStart = recT3Return.ToUnixTimeSeconds();

            var recAcct = fp("acct-recovery-pro200");
            var recHash = AccountHash(recAcct);
            WriteAuth(recHome, "acct-recovery-pro200");
            Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login acct-recovery-pro200");

            // Seed local history (100% capped, confirmed reset) and session log
            var recHistDir = Path.Combine(recRoot, "account-usage-history", recHash);
            Directory.CreateDirectory(recHistDir);
            var histLines = new Dictionary<string, List<string>>();
            Action<DateTimeOffset, double, long> addHist = (at, used, rst) => {
                var dayKey = at.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                List<string> list;
                if (!histLines.TryGetValue(dayKey, out list)) histLines[dayKey] = list = new List<string>();
                list.Add(Json.Serialize(new Map {
                    { "at", at.UtcDateTime.ToString("o", CultureInfo.InvariantCulture) },
                    { "used", used }, { "reset", (double)rst }, { "segment", "rec-seg" }
                }));
            };
            addHist(recNow.AddDays(-2), 40, recReset);
            addHist(recT0, 100, recReset);
            addHist(recT4, 100, recReset);
            foreach (var kv in histLines)
                File.WriteAllLines(Path.Combine(recHistDir, kv.Key + ".jsonl"), kv.Value.ToArray(), Utf8);

            // Seed minimal valid session log for worker Prewarm
            var recSessDir = Path.Combine(recHome, "sessions", "2026", "12", "24");
            Directory.CreateDirectory(recSessDir);
            File.WriteAllLines(Path.Combine(recSessDir, "rollout-rec.jsonl"), new[] {
                Json.Serialize(new Map {
                    { "timestamp", recT0.ToString("o", CultureInfo.InvariantCulture) }, { "type", "session_meta" },
                    { "payload", new Map { { "id", "rec-s" }, { "session_id", "rec-s" }, { "creator_account_id", "acct-recovery-pro200" }, { "account_scoped", true }, { "model_provider", "openai" } } }
                })
            }, Utf8);

            // Seed sync config (admin) + sync cache with Peer C +2s drift at recT2Drift and Peer A return at recT3Return
            var recGroupId = "grp-rec";
            var recAdminId = "owner-rec";
            File.WriteAllText(Path.Combine(recRoot, "sync-config.json"), Json.Serialize(new Map {
                { "version", 1 }, { "accounts", new Map {
                    { recHash, new Map { { "role", "admin" }, { "enabled", true }, { "memberId", recAdminId }, { "groupId", recGroupId } } }
                }}
            }), Utf8);
            var recCacheDir = Path.Combine(recRoot, "sync-cache");
            Directory.CreateDirectory(recCacheDir);
            var peerSamples = new object[] {
                new object[] { recT1.ToUnixTimeSeconds(), 100d, recReset },
                new object[] { recT2Drift.ToUnixTimeSeconds(), 100d, recReset + 2 },
                new object[] { recT3Return.ToUnixTimeSeconds(), 100d, recReset }
            };
            File.WriteAllText(Path.Combine(recCacheDir, recHash + ".json"), Json.Serialize(new Map {
                { "groupId", recGroupId }, { "memberId", recAdminId },
                { "etag", "e-rec" }, { "lastSyncAt", recNow.ToString("o", CultureInfo.InvariantCulture) },
                { "peers", new object[] {
                    new Map {
                        { "memberId", "peer-c" }, { "v", 3 }, { "accountHash", recHash },
                        { "updatedAt", recNow.ToUnixTimeSeconds() }, { "coverage", recNow.ToUnixTimeSeconds() },
                        { "models", new object[0] }, { "buckets", new object[0] }, { "phases", "" },
                        { "accountSamples", peerSamples }
                    }
                }}
            }), Utf8);

            // Seed pre-upgrade artifacts: original weekly-<R>.json (with Pro 200 legacy20x -> current promotion & quoteDay),
            // PLUS corrupted early-<bogus>.json, corrupted rolling-v1.json, and corrupted team-rates.json!
            var recAcctCalib = Path.Combine(recRoot, "account-calibration", recHash);
            var recDir200 = Path.Combine(recAcctCalib, "pro200");
            Directory.CreateDirectory(recDir200);
            var origLegacyQuote = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "legacy20x" },
                { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 700d } } }, { "suspect", new object[0] }
            };
            var origCurrentQuote = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "current" },
                { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1000d } } },
                { "quoteDay", recTodayDay - 1 }, { "previousQuote", origLegacyQuote }
            };
            var newerCatalog = new Map {
                { "planName", "pro" }, { "selectedPlan", "pro200" }, { "referenceKind", "current" },
                { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1500d } } }
            };
            var weeklyPath = Path.Combine(recDir200, "weekly-" + recReset + ".json");
            var weeklyOrigJson = Json.Serialize(new Map {
                { "evidenceVersion", 2 }, { "start", recCycleStart }, { "reset", recReset },
                { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] },
                { "reference", origCurrentQuote }
            });
            File.WriteAllText(weeklyPath, weeklyOrigJson, Utf8);

            var bogusEarlyPath = Path.Combine(recDir200, "early-" + recBogusStart + ".json");
            var bogusEarlyJson = Json.Serialize(new Map {
                { "evidenceVersion", 2 }, { "start", recBogusStart }, { "reset", recReset },
                { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] },
                { "reference", newerCatalog }
            });
            File.WriteAllText(bogusEarlyPath, bogusEarlyJson, Utf8);

            var rollingLegacyPath = Path.Combine(recDir200, "rolling-legacy-v1.json");
            File.WriteAllText(rollingLegacyPath, Json.Serialize(new Map {
                { "Zone", TimeZoneInfo.Local.Id }, { "CycleStart", recCycleStart }, { "CycleReset", recReset },
                { "Forecasts", new object[] {
                    new Map { { "Day", recTodayDay - 2 }, { "Days", 3 }, { "Start", recCycleStart }, { "Reset", recReset }, { "At", recNow.AddDays(-2).UtcTicks }, { "Model", "gpt-6-astra" }, { "Weekly", 720d }, { "Points", 30d } }
                }}
            }), Utf8);

            var rollingPath = Path.Combine(recDir200, "rolling-v1.json");
            File.WriteAllText(rollingPath, Json.Serialize(new Map {
                { "Zone", TimeZoneInfo.Local.Id }, { "CycleStart", recBogusStart }, { "CycleReset", recReset },
                { "CoverageScope", "corrupted-scope" },
                { "Forecasts", new object[] {
                    new Map { { "Day", recTodayDay - 1 }, { "Days", 3 }, { "Start", recCycleStart }, { "Reset", recReset }, { "At", recNow.AddDays(-1).UtcTicks }, { "Model", "gpt-6-astra" }, { "Weekly", 888d }, { "Points", 30d }, { "Dial", 1000d } },
                    new Map { { "Day", recTodayDay }, { "Days", 2 }, { "Start", recBogusStart }, { "Reset", recReset }, { "At", recT3Return.UtcTicks }, { "Model", "gpt-6-astra" }, { "Weekly", 1500d }, { "Points", 20d }, { "Dial", 1500d } }
                }}
            }), Utf8);

            var teamRatesPath = Path.Combine(recAcctCalib, "team-rates.json");
            File.WriteAllText(teamRatesPath, Json.Serialize(new Map {
                { "account", recHash }, { "group", recGroupId }, { "reset", recReset }, { "plan", "pro200" }, { "estimateMode", "rolling" },
                { "days", new object[] {
                    new Map { { "from", recBogusStart }, { "to", recReset }, { "basis", "cycle" }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 1500d } } } }
                }}
            }), Utf8);

            savePlan(recRoot, recAcct, "pro200", () => true);

            // 7a. PreloadActivePreview must load original weekly-<R>.json (NOT bogus early file) and preserve original forecast 888 (today) & 720 (legacy day)
            Assert(preload(recRoot, recAcct, "pro200", recNow, () => true, (double)recReset), "Preload must recover original weekly cycle");
            var preToday = preview(recRoot, recAcct, newerCatalog, recNow.UtcTicks, recNow.UtcTicks);
            var preLegacyDay = preview(recRoot, recAcct, newerCatalog, recNow.AddDays(-2).UtcTicks, recNow.AddDays(-2).UtcTicks);
            Assert(Convert.ToDouble(((Map)preToday["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 888d,
                "Preload today preview must restore original pinned forecast 888 instead of bogus 1500");
            var preEvidence = (Map)((Map)preToday["rollingEvidence"])["gpt-6-astra"];
            Assert((string)preEvidence["asOf"] == new DateTime((recTodayDay - 1) * TimeSpan.TicksPerDay).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                "Preload today preview must keep original forecast date asOf");
            Assert(Convert.ToDouble(((Map)preLegacyDay["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 720d,
                "Preload Pro 200 historical date must preserve legacy20x Prior forecast 720");

            // 7b. Unconfirmed +2s officialResetAt wobble in PreloadActivePreview must NOT invalidate active preview or bump revision
            long revBeforeWobble = getCalibRev();
            Assert(!preload(recRoot, recAcct, "pro200", recNow, () => true, (double)(recReset + 2)),
                "Unconfirmed +2s officialResetAt must not reload or invalidate confirmed preview");
            Assert(getCalibRev() == revBeforeWobble, "Unconfirmed +2s officialResetAt must not bump CalibrationRevision");

            // 7c. Run REAL --usage-worker subprocess: must repair rolling-v1.json & team-rates.json, reuse weekly-<R>.json, leave early-*.json untouched
            Func<string, string, Map, Func<Map>, Map> recWorkerCompute = (r, l, req, prev) => InvokeRealWorkerExe(recExe, recHome, req);
            computeField.SetValue(null, recWorkerCompute);
            Assert(runCalib(recRoot, recAcct, newerCatalog, recNow, () => readPlan(recRoot, recAcct) == "pro200"),
                "Real worker upgrade recovery must succeed");
            Assert(File.ReadAllText(weeklyPath, Utf8) == weeklyOrigJson, "Original weekly-<R>.json must be reused without rewriting");
            Assert(File.Exists(bogusEarlyPath) && File.ReadAllText(bogusEarlyPath, Utf8) == bogusEarlyJson,
                "Bogus early-*.json must remain untouched on disk and unused");
            var repairedBook = (Map)Json.DeserializeObject(File.ReadAllText(rollingPath, Utf8));
            Assert(Math.Abs(Convert.ToInt64(repairedBook["CycleStart"]) - recCycleStart) <= 1 &&
                Math.Abs(Convert.ToInt64(repairedBook["CycleReset"]) - recReset) <= 1,
                "rolling-v1.json CycleStart/CycleReset must be repaired to original weekly cycle");
            var repairedForecasts = (object[])repairedBook["Forecasts"];
            Assert(repairedForecasts.Length == 2 && Convert.ToDouble(((Map)repairedForecasts[0])["Weekly"], CultureInfo.InvariantCulture) == 888d &&
                Convert.ToDouble(((Map)repairedForecasts[1])["Weekly"], CultureInfo.InvariantCulture) == 1500d,
                "Cycle selection must keep the dated forecasts intact even when a later forecast is ineligible");
            var repairedTeamRates = (Map)Json.DeserializeObject(File.ReadAllText(teamRatesPath, Utf8));
            var teamDays = (object[])repairedTeamRates["days"];
            Assert(teamDays.Length >= 3 && Math.Abs(Convert.ToInt64(((Map)teamDays[0])["from"]) - recCycleStart) <= 1,
                "team-rates.json must be repaired to start at original cycle start with multi-day history");
            var lastTeamDay = (Map)teamDays[teamDays.Length - 1];
            Assert(Convert.ToDouble(((Map)lastTeamDay["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 888d,
                "Repaired team-rates.json must publish original 888 forecast");

            // 7d. Repeat real worker run & simulated restart: ZERO writes to rolling-v1.json / team-rates.json / weekly-<R>.json and ZERO CalibrationRevision bump
            long revAfterRecovery = getCalibRev();
            var rollingBeforeRepeat = File.ReadAllText(rollingPath, Utf8);
            var rollingMtimeBefore = File.GetLastWriteTimeUtc(rollingPath);
            var teamBeforeRepeat = File.ReadAllText(teamRatesPath, Utf8);
            var teamMtimeBefore = File.GetLastWriteTimeUtc(teamRatesPath);
            int deferredWriteCount = 0;
            computeField.SetValue(null, (Func<string, string, Map, Func<Map>, Map>)((r, l, req, prev) => {
                var rep = InvokeRealWorkerExe(recExe, recHome, req);
                if (rep.ContainsKey("writes")) deferredWriteCount += ((object[])rep["writes"]).Length;
                return rep;
            }));
            Assert(runCalib(recRoot, recAcct, newerCatalog, recNow.AddSeconds(10), () => readPlan(recRoot, recAcct) == "pro200"),
                "Repeat real worker calibration must succeed");
            Assert(deferredWriteCount == 0 && getCalibRev() == revAfterRecovery &&
                File.ReadAllText(rollingPath, Utf8) == rollingBeforeRepeat && File.GetLastWriteTimeUtc(rollingPath) == rollingMtimeBefore &&
                File.ReadAllText(teamRatesPath, Utf8) == teamBeforeRepeat && File.GetLastWriteTimeUtc(teamRatesPath) == teamMtimeBefore,
                "Repeat run after recovery must perform zero disk writes and zero CalibrationRevision bumps");

            // Simulate fresh helper restart: invalidate in-memory preview -> Preload -> Worker -> still zero writes
            invalidate();
            Assert(preload(recRoot, recAcct, "pro200", recNow.AddSeconds(15), () => true, (double)recReset), "Restart preload must succeed");
            long revAfterRestartPreload = getCalibRev();
            Assert(runCalib(recRoot, recAcct, newerCatalog, recNow.AddSeconds(20), () => readPlan(recRoot, recAcct) == "pro200"),
                "Post-restart real worker calibration must succeed");
            Assert(deferredWriteCount == 0 && getCalibRev() == revAfterRestartPreload,
                "Restart after recovery must perform zero disk writes and zero CalibrationRevision bumps");

            // 7e. Single-user offline Plus AND unsynced local Pro100 recovery (local-only isolated +2s drift, no sync-config)
            foreach (var soloPlan in new[] { "plus", "pro100" })
            {
                var soloRoot = Path.Combine(workRoot, "recovery-solo-" + soloPlan);
                var soloHome = Path.Combine(soloRoot, "home");
                Directory.CreateDirectory(soloHome);
                Environment.SetEnvironmentVariable("CODEX_HOME", soloHome);
                var soloExe = Path.Combine(soloRoot, "CodexNativeQuotaPatch.next.exe");
                File.Copy(exePath, soloExe, true);
                var soloId = "acct-solo-" + soloPlan;
                var soloAcct = fp(soloId);
                var soloHash = AccountHash(soloAcct);
                WriteAuth(soloHome, soloId);
                Assert((bool)tryLoadLogin.Invoke(null, new object[] { true }), "Load login " + soloId);
                var soloHist = Path.Combine(soloRoot, "account-usage-history", soloHash);
                Directory.CreateDirectory(soloHist);
                var soloDay = recNow.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                File.WriteAllLines(Path.Combine(soloHist, soloDay + ".jsonl"), new[] {
                    Json.Serialize(new Map { { "at", recT0.UtcDateTime.ToString("o", CultureInfo.InvariantCulture) }, { "used", 40d }, { "reset", (double)recReset }, { "segment", "solo" } }),
                    Json.Serialize(new Map { { "at", recT2Drift.UtcDateTime.ToString("o", CultureInfo.InvariantCulture) }, { "used", 42d }, { "reset", (double)(recReset + 2) }, { "segment", "solo" } }),
                    Json.Serialize(new Map { { "at", recT4.UtcDateTime.ToString("o", CultureInfo.InvariantCulture) }, { "used", 45d }, { "reset", (double)recReset }, { "segment", "solo" } })
                }, Utf8);
                var soloSess = Path.Combine(soloHome, "sessions", "2026", "12", "24");
                Directory.CreateDirectory(soloSess);
                File.WriteAllLines(Path.Combine(soloSess, "rollout-solo.jsonl"), new[] {
                    Json.Serialize(new Map {
                        { "timestamp", recT0.ToString("o", CultureInfo.InvariantCulture) }, { "type", "session_meta" },
                        { "payload", new Map { { "id", "solo-s" }, { "session_id", "solo-s" }, { "creator_account_id", soloId }, { "account_scoped", true }, { "model_provider", "openai" } } }
                    })
                }, Utf8);
                var soloDir = Path.Combine(soloRoot, "account-calibration", soloHash, soloPlan);
                Directory.CreateDirectory(soloDir);
                var soloOrigQuote = new Map { { "planName", soloPlan == "plus" ? "plus" : "pro" }, { "selectedPlan", soloPlan }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 220d } } } };
                var soloNewQuote = new Map { { "planName", soloPlan == "plus" ? "plus" : "pro" }, { "selectedPlan", soloPlan }, { "referenceKind", "current" }, { "status", "ok" }, { "apiModels", new Map { { "gpt-6-astra", 330d } } } };
                var soloWeeklyPath = Path.Combine(soloDir, "weekly-" + recReset + ".json");
                var soloWeeklyJson = Json.Serialize(new Map { { "evidenceVersion", 2 }, { "start", recCycleStart }, { "reset", recReset }, { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] }, { "reference", soloOrigQuote } });
                File.WriteAllText(soloWeeklyPath, soloWeeklyJson, Utf8);
                var soloBogusPath = Path.Combine(soloDir, "early-" + recBogusStart + ".json");
                var soloBogusJson = Json.Serialize(new Map { { "evidenceVersion", 2 }, { "start", recBogusStart }, { "reset", recReset }, { "suspect", new object[0] }, { "suspended", new object[0] }, { "evidence", new Map() }, { "trialHistory", new object[0] }, { "reference", soloNewQuote } });
                File.WriteAllText(soloBogusPath, soloBogusJson, Utf8);
                var soloRollingPath = Path.Combine(soloDir, "rolling-v1.json");
                File.WriteAllText(soloRollingPath, Json.Serialize(new Map {
                    { "Zone", TimeZoneInfo.Local.Id }, { "CycleStart", recBogusStart }, { "CycleReset", recReset },
                    { "Forecasts", new object[] {
                        new Map { { "Day", recTodayDay }, { "Days", 3 }, { "Start", recCycleStart }, { "Reset", recReset }, { "At", recT0.AddMinutes(-30).UtcTicks }, { "Model", "gpt-6-astra" }, { "Weekly", 205d }, { "Points", 20d }, { "Dial", 220d } },
                        new Map { { "Day", recTodayDay }, { "Days", 2 }, { "Start", recBogusStart }, { "Reset", recReset }, { "At", recT3Return.UtcTicks }, { "Model", "gpt-6-astra" }, { "Weekly", 330d }, { "Points", 15d }, { "Dial", 330d } }
                    }}
                }), Utf8);
                if (soloPlan != "plus") savePlan(soloRoot, soloAcct, soloPlan, () => true);
                invalidate();
                computeField.SetValue(null, (Func<string, string, Map, Func<Map>, Map>)((r, l, req, prev) => InvokeRealWorkerExe(soloExe, soloHome, req)));
                Assert(runCalib(soloRoot, soloAcct, soloNewQuote, recNow, () => true), "Solo " + soloPlan + " offline recovery must succeed");
                Assert(File.ReadAllText(soloWeeklyPath, Utf8) == soloWeeklyJson, "Solo " + soloPlan + " must reuse original weekly quote");
                Assert(File.Exists(soloBogusPath) && File.ReadAllText(soloBogusPath, Utf8) == soloBogusJson, "Solo " + soloPlan + " must leave bogus early file untouched");
                var soloPreview = preview(soloRoot, soloAcct, soloNewQuote, recNow.UtcTicks, recNow.UtcTicks);
                Assert(Convert.ToDouble(((Map)soloPreview["apiModels"])["gpt-6-astra"], CultureInfo.InvariantCulture) == 205d,
                    "Solo " + soloPlan + " preview must restore original pinned forecast 205");
                var soloBook = (Map)Json.DeserializeObject(File.ReadAllText(soloRollingPath, Utf8));
                Assert(Math.Abs(Convert.ToInt64(soloBook["CycleStart"]) - recCycleStart) <= 1, "Solo " + soloPlan + " rolling-v1 CycleStart must be repaired");
            }

            computeField.SetValue(null, defaultCompute);
            Environment.SetEnvironmentVariable("CODEX_HOME", homeDir);
            Console.WriteLine("PASS [7] Real incident quote protection, Pro200 legacy20x history lock, rolling-v1 & team-rates auto-recovery, solo Plus/Pro recovery, and zero repeat/restart writes");
        }

        Console.WriteLine("ALL CALIBRATION CONCURRENCY REGRESSIONS PASSED");
    }
}
'@

try {
    $srcPath = Join-Path $tmp 'Harness.cs'
    $runnerExe = Join-Path $tmp 'Harness.exe'
    $workRoot = Join-Path $tmp 'work'
    New-Item -ItemType Directory -Path $workRoot -Force | Out-Null
    [IO.File]::WriteAllText($srcPath, $harnessSource, [Text.UTF8Encoding]::new($false))

    $framework = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319'
    $refs = 'System.dll', 'System.Core.dll', 'System.Web.Extensions.dll' | ForEach-Object { '/reference:' + (Join-Path $framework $_) }
    $compileOut = & $CompilerPath /nologo /noconfig /codepage:65001 /target:exe /optimize+ $refs "/out:$runnerExe" $srcPath 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $runnerExe -PathType Leaf)) {
        throw "Harness compilation failed:`n$($compileOut -join "`n")"
    }

    $shippedExe = if ($HelperExe) { (Resolve-Path -LiteralPath $HelperExe).Path } else { (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe')).Path }
    & $runnerExe $workRoot $shippedExe
    if ($LASTEXITCODE -ne 0) { throw "Calibration concurrency regressions failed with exit code $LASTEXITCODE" }
} finally {
    if ((Test-Path -LiteralPath $tmp) -and (Split-Path $tmp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        (Split-Path $tmp -Leaf) -like 'card-calib-conc-*') {
        Remove-Item -LiteralPath $tmp -Recurse -Force
    }
}
