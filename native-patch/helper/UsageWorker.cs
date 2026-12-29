using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    // Only the long-lived helper owns relay writes, credentials and the scheduler.
    // Child processes receive a single computation over inherited anonymous pipes.
    private static class UsageWorker
    {
        private static readonly object Gate=new object();
        private static readonly HashSet<string> Verified=new HashSet<string>();
        private static readonly UTF8Encoding Encoding8=new UTF8Encoding(false);
        private static JavaScriptSerializer Codec { get { return new JavaScriptSerializer { MaxJsonLength=80*1024*1024 }; } }

        public static void Enable()
        {
            // The host and all its workers must read the same committed ledger.
            LocalUsage.UseLedger=true;
            LocalUsage.ReadOnlyIndex=true;
            UsageSync.Compute=(root,logs,request,previous)=>Call(request,previous);
        }

        public static bool Scan(string root,string key,out DateTimeOffset last,out long pending)
        {
            var reply=Call(new Map { {"kind","scan"},{"key",key} },null);
            last=new DateTimeOffset(Convert.ToInt64(reply["last"]),TimeSpan.Zero);
            pending=reply.ContainsKey("pendingAt") ? Convert.ToInt64(reply["pendingAt"]) : 0;
            return (bool)reply["complete"];
        }

        // Checkpoints and chain IDs are already line-safe encoded text. Avoid
        // passing multi-megabyte strings through two more JSON string builders.
        private static void Send(TextWriter output,Map packet,string checkpoint,string chains)
        {
            object stamps,ids;
            packet.TryGetValue(checkpoint,out stamps);
            packet.TryGetValue(chains,out ids);
            packet.Remove(checkpoint); packet.Remove(chains);
            output.WriteLine(Codec.Serialize(packet));
            foreach (var raw in new[]{stamps,ids})
            {
                string value=(string)raw;
                if (value==null) { output.WriteLine("-"); continue; }
                if (value.IndexOf('\r')>=0 || value.IndexOf('\n')>=0) throw new InvalidDataException();
                output.Write('+'); output.WriteLine(value);
            }
            output.Flush();
        }

        private static Map Receive(TextReader input,string header,string checkpoint,string chains)
        {
            if (header==null) throw new EndOfStreamException();
            var packet=(Map)Codec.DeserializeObject(header);
            foreach (var name in new[]{checkpoint,chains})
            {
                var tag=input.Read();
                var value=input.ReadLine();
                if (value==null || tag!='+' && (tag!='-' || value.Length!=0)) throw new InvalidDataException();
                if (tag=='+') packet[name]=value;
            }
            return packet;
        }

        public static Map Call(Map request, Func<Map> previous)
        {
            lock (Gate)
            {
                var login=CurrentLogin;
                string key=(string)request["key"];
                if (login.AccountKey!=key) throw new IOException("Login changed");
                string kind=(string)request["kind"];
                request["ledger"]=LocalUsage.UseLedger;
                var start=new ProcessStartInfo {
                    FileName=System.Reflection.Assembly.GetExecutingAssembly().Location,
                    Arguments="--usage-worker",UseShellExecute=false,CreateNoWindow=true,
                    RedirectStandardInput=true,RedirectStandardOutput=true,StandardOutputEncoding=Encoding8
                };
                using (var child=Process.Start(start))
                {
                    try
                    {
                        using (var deadline=new Timer(_=>Stop(child),null,180000,Timeout.Infinite))
                        using (var writer=new StreamWriter(child.StandardInput.BaseStream,Encoding8,65536))
                        {
                            var codec=Codec;
                            Send(writer,request,"eventCheckpoint","eventChains");
                            Func<string> readReply=()=>{
                                string header;
                                while ((header=child.StandardOutput.ReadLine())=="progress")
                                    deadline.Change(180000,Timeout.Infinite);
                                return header;
                            };
                            string line=readReply();
                            if (line=="previous" && previous!=null)
                            {
                                writer.WriteLine(codec.Serialize(previous())); writer.Flush();
                                line=readReply();
                            }
                            var reply=Receive(child.StandardOutput,line,"checkpoint","chains");
                            if (!child.WaitForExit(5000) || child.ExitCode!=0 || CurrentLogin!=login)
                                throw new IOException("Incomplete usage computation");
                            if (reply==null || !reply.ContainsKey("last")) throw new InvalidDataException();
                            if (!Object.Equals(reply["ledger"],LocalUsage.UseLedger)) throw new InvalidDataException("Usage backend mismatch");
                            if (LocalUsage.UseLedger && (kind=="upload" ? (bool)reply["ok"] : (bool)reply["complete"]) &&
                                (kind!="calibrate" || reply.ContainsKey("reference")) && Verified.Add(kind))
                                LogStartup("ledger-"+kind,Process.GetCurrentProcess().Id);
                            LocalUsage.SetWorkerActivity(key,new DateTimeOffset(Convert.ToInt64(reply["last"]),TimeSpan.Zero));
                            return reply;
                        }
                    }
                    finally { Stop(child); }
                }
            }
        }

        private static void Stop(Process child)
        {
            try { if (!child.HasExited) child.Kill(); }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
        }

        public static void Run()
        {
            if (!Console.IsInputRedirected || !Console.IsOutputRedirected) { Environment.ExitCode=2; return; }
            using (var input=new StreamReader(Console.OpenStandardInput(),Encoding8))
            using (var output=new StreamWriter(Console.OpenStandardOutput(),Encoding8,65536))
            {
                var codec=Codec;
                var request=Receive(input,input.ReadLine(),"eventCheckpoint","eventChains");
                var key=(string)request["key"];
                var kind=(string)request["kind"];
                var root=AppDomain.CurrentDomain.BaseDirectory;
                var logs=ConfigurationRoot();
                if (kind!="ledger-scan")
                {
                    object ledger;
                    LocalUsage.UseLedger=request.TryGetValue("ledger",out ledger) && Object.Equals(ledger,true);
                    if (!TryLoadLoginConfiguration(true) || CurrentLogin.AccountKey!=key) throw new IOException("Login changed");
                    if (!LocalUsage.UseLedger) LocalUsage.StartWorkerIndex(key==null);
                }
                // Bound stalled work, not the total duration of a progressing cold scan.
                var pulse=Stopwatch.StartNew();
                LocalUsage.WorkerProgress=()=>{
                    lock (pulse)
                    {
                        if (pulse.ElapsedMilliseconds<30000) return;
                        output.WriteLine("progress"); output.Flush();
                        pulse.Restart();
                    }
                };
                // An explicit, offline shadow scan. Never open sync credentials,
                // send a snapshot or alter the active binary index from this path.
                if (kind=="ledger-scan")
                {
                    LocalUsage.UseLedger=true;
                    var result=new Map { {"complete",false} };
                    try
                    {
                        if (LocalUsage.Prewarm(logs,false))
                        {
                            result=LocalUsage.LedgerSummary(logs);
                            result["complete"]=true;
                        }
                    }
                    catch (IOException) { result["error"]="LEDGER_IO"; }
                    catch (UnauthorizedAccessException) { result["error"]="LEDGER_ACCESS"; }
                    var status=Path.Combine(root,"ledger-shadow.json");
                    var content=codec.Serialize(result);
                    if (!File.Exists(status) || File.ReadAllText(status)!=content)
                    {
                        var tmp=status+"."+Guid.NewGuid().ToString("N")+".tmp";
                        try
                        {
                            File.WriteAllText(tmp,content,Encoding8);
                            if (File.Exists(status)) File.Replace(tmp,status,null); else File.Move(tmp,status);
                        }
                        finally { if (File.Exists(tmp)) File.Delete(tmp); }
                    }
                    Send(output,result,"checkpoint","chains");
                    return;
                }
                Map reply;
                if (kind=="upload")
                {
                    if (LocalUsage.UseLedger && !LocalUsage.Prewarm(logs,false)) throw new IOException("Incomplete ledger scan");
                    reply=UsageSync.ComputeUpload(root,logs,key,request,()=>{
                        output.WriteLine("previous"); output.Flush();
                        return (Map)codec.DeserializeObject(input.ReadLine());
                    });
                }
                else
                {
                    bool complete=LocalUsage.Prewarm(logs,key==null);
                    reply=new Map { {"complete",complete} };
                    if (complete && kind=="scan" && key!=null && LocalUsage.UseLedger)
                        reply["pendingAt"]=LocalUsage.PendingObservation(logs,DateTimeOffset.UtcNow);
                    if (kind=="calibrate")
                    {
                        if (complete)
                        {
                            if (!TryLoadLoginConfiguration(true) || CurrentLogin.AccountKey!=key) throw new IOException("Login changed");
                            UsageSync.ComputeCalibration(root,logs,key,request,reply);
                        }
                    }
                    else if (kind!="scan") throw new InvalidDataException();
                }
                reply["ledger"]=LocalUsage.UseLedger;
                reply["last"]=LocalUsage.LastActivity(key,DateTimeOffset.UtcNow).UtcTicks;
                if (LocalUsage.UseLedger) LocalUsage.CloseLedgerQuery();
                else LocalUsage.FinishWorkerIndex();
                Send(output,reply,"checkpoint","chains");
            }
        }
    }

    private static partial class UsageSync
    {
        public static void WorkerCalibration(string root,string key,Map source,DateTimeOffset now)
        {
            RunWorkerCalibration(root,key,source,now,null);
        }

        internal static bool RunWorkerCalibration(string root,string key,Map source,DateTimeOffset now,Func<bool> active)
        {
            if (active!=null && !active()) return false;
            var selectedPlan=Str(source,"selectedPlan");
            if (String.IsNullOrEmpty(selectedPlan)) return false;
            var targetDir=Path.Combine(root,"account-calibration",AccountHash(key),selectedPlan);
            lock (CalibrationGate)
            {
                long invalidation;
                lock (ReferenceGate)
                {
                    if (active!=null && !active()) return false;
                    invalidation=Interlocked.Read(ref invalidationEpoch);
                }
                var membershipPath=Path.Combine(root,"account-calibration",AccountHash(key),"membership.json");
                PeerView view;
                string membership;
                lock (StoreGate)
                {
                    view=new PeerView(root,key);
                    if (view.Error!=null) return false;
                    membership=File.Exists(membershipPath) ? File.ReadAllText(membershipPath,Utf8) : null;
                }
                var request=new Map { {"kind","calibrate"},{"key",key},{"source",source},{"at",now.UtcTicks},{"deferWrites",true} };
                if (view.CacheData!=null)
                {
                    var cache=new Map(view.CacheData);
                    foreach (var k in new[]{"eventCheckpoint","eventChains","eventEchoes","ownBlob","ownPhases"}) cache.Remove(k);
                    request["cache"]=cache;
                }
                // Run the child outside ReferenceGate so hover/turn previews and invalidations never block on worker I/O.
                Map result=Compute(root,ConfigurationRoot(),request,null);
                // Keep the login stable from the final ownership check through the file replacements.
                // Login changes release LoginGate before invalidating the preview.
                lock (ReferenceGate)
                lock (LoginGate)
                lock (StoreGate)
                {
                    bool invalidated=Interlocked.Read(ref invalidationEpoch)!=invalidation;
                    bool stillActive=active==null || active();
                    if (invalidated || !stillActive)
                    {
                        if (!invalidated && activeDirectory==targetDir && activeReference!=null)
                        {
                            activeDirectory=null;
                            activeReference=null;
                            activeBook=null;
                            activeSuspect=null;
                            activePreviewFingerprint=null;
                            activePreviewWindows=null;
                            Interlocked.Increment(ref calibrationEpoch);
                            Interlocked.Increment(ref workerRevision);
                        }
                        return false;
                    }
                    if (Field(result,"reference")==null) return false;
                    // Validate before committing any pin. A member may even have
                    // left and rejoined with the same snapshot while we computed.
                    var current=new PeerView(root,key);
                    if (!view.CanCommitAgainst(current) ||
                        membership!=(File.Exists(membershipPath) ? File.ReadAllText(membershipPath,Utf8) : null)) return false;
                    var writes=ArrayField(result,"writes");
                    var snapshot=Json.ConvertToType<RollingBook>(result["preview"]);
                    if (Field(result,"prior")!=null)
                    {
                        snapshot.Prior=Json.ConvertToType<RollingBook>(result["prior"]);
                        if (snapshot.Prior!=null && snapshot.Prior.Zone==null)
                            snapshot.Prior.Zone=snapshot.Zone ?? TimeZoneInfo.Local.Id;
                    }
                    else if (Field((Map)result["reference"],"previousQuote") is Map prev && Field(prev,"provisional")==null)
                        snapshot.Prior=new RollingBook { Zone=snapshot.Zone ?? TimeZoneInfo.Local.Id };
                    var nextStart=new DateTimeOffset(Convert.ToInt64(result["start"]),TimeSpan.Zero);
                    var nextReset=Count(result["reset"]);
                    var nextSuspect=new HashSet<string>(ArrayField(result,"suspect").Cast<string>());
                    var nextReference=(Map)result["reference"];
                    var windows=Field(result,"priceWindows")==null ? null : Json.ConvertToType<long[][]>(result["priceWindows"]);
                    var nextFingerprint=PreviewFingerprint(targetDir,nextStart,nextReset,nextSuspect,snapshot,nextReference,windows);
                    bool visibleChanged=activePreviewFingerprint!=nextFingerprint;
                    var latest=Object.Equals(Field(current.ConfigData,"enabled"),true) ? current.ConfigData : null;
                    var group=Str(latest,"groupId");
                    var owner=Str(latest,"memberId");
                    var account=AccountHash(key);
                    // Keep the actual display prices outside the immutable feed pin
                    // and the rolling training file. Publish in the same transaction.
                    bool receiving=Str(latest,"role")=="member";
                    var offer=receiving ? current.TeamRates :
                        CycleRates(key,group,source,now,current.ConfigData,nextStart,nextReset,snapshot,nextReference,nextSuspect,windows);
                    if (Str(offer,"plan")==selectedPlan && RatePeriod(offer,out long first,out long deadline) &&
                        Math.Abs(first-nextStart.ToUnixTimeSeconds())<=1 && Math.Abs(deadline-nextReset)<=1)
                    {
                        var prices=new Map(offer);
                        prices.Remove("history");
                        var file=CyclePin(targetDir,"prices",first);
                        var content=Json.Serialize(prices);
                        if (!File.Exists(file) || File.ReadAllText(file,Utf8)!=content)
                            writes=writes.Concat(new[]{new Map { ["path"]=Path.Combine(selectedPlan,Path.GetFileName(file)),
                                ["json"]=content }}).ToArray();
                    }
                    if (Str(latest,"role")=="admin")
                    {
                        // The caller captures 'now' before entering CalibrationGate.
                        // Never replace a later day's selection, even if the worker
                        // was still queued when the owner saved it.
                        var modes=Field(latest,"estimateModes") as Map;
                        var through=now.LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                        if (modes!=null && modes.Keys.Any(day=>String.CompareOrdinal(day,through)>0)) return false;
                        offer=WithRateHistory(offer,ReadOffer(root,account,group,owner),account,group,owner,now);
                        var json=Json.Serialize(offer);
                        var path=OfferPath(root,account);
                        if (!File.Exists(path) || File.ReadAllText(path,Utf8)!=json)
                            writes=writes.Concat(new[]{new Map { ["path"]="team-rates.json", ["json"]=json }}).ToArray();
                    }
                    if (writes.Length>0) CommitCalibrationWrites(root,key,writes);
                    // Refresh disk caches and publish the preview only after the whole batch succeeds.
                    book=null; lastHistoryScan=null;
                    planFile=null; planChanges=null;
                    lastReferencePath=null; lastReference=null;
                    activeDirectory=targetDir;
                    activeStart=nextStart;
                    activeReset=nextReset;
                    activeSuspect=nextSuspect;
                    activeBook=snapshot;
                    activeReference=nextReference;
                    activePreviewFingerprint=nextFingerprint;
                    activePreviewWindows=windows;
                    Interlocked.Increment(ref calibrationEpoch);
                    if (visibleChanged) Interlocked.Increment(ref workerRevision);

                    return true;
                }
            }
        }

        public static void ComputeCalibration(string root,string logs,string key,Map request,Map reply)
        {
            var now=new DateTimeOffset(Convert.ToInt64(request["at"]),TimeSpan.Zero);
            if (Field(request,"cache")!=null) Caches[CachePath(root,AccountHash(key))]=(Map)request["cache"];
            bool defer=Object.Equals(Field(request,"deferWrites"),true);
            if (defer)
            {
                deferredCalibrationWrites=new List<Map>();
                deferredCalibrationRoot=Path.GetFullPath(Path.Combine(root,"account-calibration",AccountHash(key)))
                    .TrimEnd(Path.DirectorySeparatorChar,Path.AltDirectorySeparatorChar)+Path.DirectorySeparatorChar;
            }
            try
            {
                IntervalReference(root,logs,key,(Map)request["source"],new PeerView(root,key),now,now,now);
                if (activeReference==null || activeBook==null) return;
                // Hover needs the dated forecasts, never the full training history.
                reply["reference"]=activeReference;
                reply["start"]=activeStart.UtcTicks;
                if (activePreviewWindows!=null) reply["priceWindows"]=activePreviewWindows;
                reply["reset"]=activeReset;
                reply["suspect"]=activeSuspect.ToArray();
                reply["preview"]=new Map { {"Zone",activeBook.Zone},{"Forecasts",activeBook.Forecasts},
                    {"QuoteDay",activeBook.QuoteDay},{"QuoteOverrides",activeBook.QuoteOverrides} };
                if (activeBook.Prior!=null) reply["prior"]=new Map { {"Zone",activeBook.Prior.Zone},{"Forecasts",activeBook.Prior.Forecasts},
                    {"QuoteDay",activeBook.Prior.QuoteDay},{"QuoteOverrides",activeBook.Prior.QuoteOverrides} };
                if (defer && deferredCalibrationWrites.Count>0)
                    reply["writes"]=deferredCalibrationWrites.ToArray();
            }
            finally
            {
                deferredCalibrationWrites=null;
                deferredCalibrationRoot=null;
            }
        }
    }
}
