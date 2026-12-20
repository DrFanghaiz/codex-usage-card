using System;
using System.Collections.Generic;
using System.Diagnostics;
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
        private static readonly UTF8Encoding Encoding8=new UTF8Encoding(false);
        private static JavaScriptSerializer Codec { get { return new JavaScriptSerializer { MaxJsonLength=80*1024*1024 }; } }

        public static void Enable()
        {
            LocalUsage.ReadOnlyIndex=true;
            UsageSync.Compute=(root,logs,request,previous)=>Call(request,previous);
        }

        public static bool Scan(string root,string key,out DateTimeOffset last)
        {
            var reply=Call(new Map { {"kind","scan"},{"key",key} },null);
            last=new DateTimeOffset(Convert.ToInt64(reply["last"]),TimeSpan.Zero);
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
                if (!TryLoadLoginConfiguration(true) || CurrentLogin.AccountKey!=key) throw new IOException("Login changed");
                var root=AppDomain.CurrentDomain.BaseDirectory;
                var logs=ConfigurationRoot();
                LocalUsage.StartWorkerIndex(key==null);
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
                var kind=(string)request["kind"];
                Map reply;
                if (kind=="upload")
                    reply=UsageSync.ComputeUpload(root,logs,key,request,()=>{
                        output.WriteLine("previous"); output.Flush();
                        return (Map)codec.DeserializeObject(input.ReadLine());
                    });
                else
                {
                    bool complete=LocalUsage.Prewarm(logs,key==null);
                    reply=new Map { {"complete",complete} };
                    if (kind=="calibrate")
                    {
                        if (complete) UsageSync.ComputeCalibration(root,logs,key,request,reply);
                    }
                    else if (kind!="scan") throw new InvalidDataException();
                }
                reply["last"]=LocalUsage.LastActivity(key,DateTimeOffset.UtcNow).UtcTicks;
                LocalUsage.FinishWorkerIndex();
                Send(output,reply,"checkpoint","chains");
            }
        }
    }

    private static partial class UsageSync
    {
        public static void WorkerCalibration(string root,string key,Map source,DateTimeOffset now)
        {
            var view=new PeerView(root,key);
            if (view.Error!=null) return;
            var request=new Map { {"kind","calibrate"},{"key",key},{"source",source},{"at",now.UtcTicks} };
            if (view.CacheData!=null)
            {
                var cache=new Map(view.CacheData);
                foreach (var k in new[]{"eventCheckpoint","eventChains","eventEchoes","ownBlob","ownPhases"}) cache.Remove(k);
                request["cache"]=cache;
            }
            lock (ReferenceGate)
            {
                Map result;
                try { result=Compute(root,ConfigurationRoot(),request,null); }
                finally
                {
                    // A worker can commit files even if its final pipe write fails.
                    book=null; lastHistoryScan=null;
                    planFile=null; planChanges=null;
                    lastReferencePath=null; lastReference=null;
                    activeBook=null; activeReference=null;
                }
                if (Field(result,"reference")==null) return;
                var snapshot=Json.ConvertToType<RollingBook>(result["preview"]);
                if (Field(result,"prior")!=null)
                    snapshot.Prior=Json.ConvertToType<RollingBook>(result["prior"]);
                activeDirectory=Path.Combine(root,"account-calibration",AccountHash(key),Str(source,"selectedPlan"));
                activeStart=new DateTimeOffset(Convert.ToInt64(result["start"]),TimeSpan.Zero);
                activeReset=Count(result["reset"]);
                activeSuspect=new HashSet<string>(ArrayField(result,"suspect").Cast<string>());
                activeBook=snapshot;
                activeReference=(Map)result["reference"];

                if (Str(view.ConfigData,"role")=="admin")
                    SaveOffer(root,key,view.ConfigData,BuildTeamRates(key,Str(view.ConfigData,"groupId"),source,now));
            }
        }

        public static void ComputeCalibration(string root,string logs,string key,Map request,Map reply)
        {
            var now=new DateTimeOffset(Convert.ToInt64(request["at"]),TimeSpan.Zero);
            if (Field(request,"cache")!=null) Caches[CachePath(root,AccountHash(key))]=(Map)request["cache"];
            IntervalReference(root,logs,key,(Map)request["source"],new PeerView(root,key),now,now,now);
            if (activeReference==null || activeBook==null) return;
            // Hover needs the dated forecasts, never the full training history.
            reply["reference"]=activeReference;
            reply["start"]=activeStart.UtcTicks;
            reply["reset"]=activeReset;
            reply["suspect"]=activeSuspect.ToArray();
            reply["preview"]=new Map { {"Forecasts",activeBook.Forecasts},
                {"QuoteDay",activeBook.QuoteDay},{"QuoteOverrides",activeBook.QuoteOverrides} };
            if (activeBook.Prior!=null) reply["prior"]=new Map { {"Forecasts",activeBook.Prior.Forecasts} };
        }
    }
}
