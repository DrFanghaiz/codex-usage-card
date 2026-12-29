// Offline companion for diagnose_plus.py. Compile in the disposable snapshot,
// never in the installation. Only the packaged assembly performs calculations.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string,object>;

internal static class PlusReplay
{
    const BindingFlags Static = BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Static;
    static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 48 * 1024 * 1024 };
    static Type local, sync;
    static string root, logs, key;
    static DateTimeOffset now;
    static Map source;

    // Use the host's normal deferred commit and preview validation. The prepared
    // snapshot replaces the worker login/scan, not the pricing/eligibility logic.
    static Map Compute(string dir, string home, Map request, Func<Map> previous)
    {
        if (dir != root || home != logs) throw new InvalidOperationException("Unexpected replay root");
        var reply = new Map();
        sync.GetMethod("ComputeCalibration", Static).Invoke(null, new object[] { dir, home, key, request, reply });
        return reply;
    }

    static Map Read(DateTimeOffset start, DateTimeOffset end)
    {
        var view = Activator.CreateInstance(sync.GetNestedType("PeerView"), new object[] {root,key});
        var type = local.GetNestedType("Billing");
        var billing = Activator.CreateInstance(type);
        Map account = null;
        type.GetField("LoadHistory").SetValue(billing, (Action<DateTimeOffset,DateTimeOffset>)((a,b) => {
            account = (Map)sync.GetMethod("LoadBilling",Static).Invoke(null,new object[] {root,key,view,billing,a,b,now});
        }));
        var read = local.GetMethods(Static).Single(m => m.Name=="Read" && m.GetParameters().Length==16);
        var response = (Map)read.Invoke(null,new object[] {
            logs,start.LocalDateTime.ToString("yyyy-MM-dd"),end.LocalDateTime.ToString("yyyy-MM-dd"),now,
            start.ToString("o"),end.ToString("o"),null,null,false,null,false,key,billing,null,null,null
        });
        var interval = (Map)response["interval"];
        if (account["historyError"]!=null || (bool)account["clockChanged"])
            throw new InvalidDataException("Official history is incomplete or clock changed");
        interval["account"]=account;
        interval["reference"]=sync.GetMethod("IntervalReference",Static).Invoke(null,
            new object[] {root,logs,key,source,view,start,end,now,null,billing,account["crossReset"]});
        type.GetMethod("ApplyPlanWindows").Invoke(billing,null);
        return interval;
    }

    static void Run()
    {
        root=AppDomain.CurrentDomain.BaseDirectory;
        logs=Path.Combine(root,"home");
        if (!String.Equals(Environment.GetEnvironmentVariable("CODEX_HOME"),logs,StringComparison.OrdinalIgnoreCase)
            || Directory.GetFileSystemEntries(logs).Length!=0 || File.Exists(Path.Combine(root,"sync-config.json")))
            throw new InvalidOperationException("Expected an empty, isolated home");
        var spec=Json.DeserializeObject(File.ReadAllText(Path.Combine(root,"replay.json"))) as Map;
        key=(string)spec["key"];
        now=DateTimeOffset.Parse((string)spec["at"],CultureInfo.InvariantCulture);
        var parent=Assembly.Load(File.ReadAllBytes(Path.Combine(root,"CodexNativeQuotaPatch.next.exe"))).GetType("CodexNativeQuotaPatch",true);
        local=parent.GetNestedType("LocalUsage",BindingFlags.NonPublic);
        sync=parent.GetNestedType("UsageSync",BindingFlags.NonPublic);
        local.GetProperty("UseLedger",Static).SetValue(null,true,null);
        if (!(bool)local.GetMethod("Prewarm",Static).Invoke(null,new object[] {logs,false}))
            throw new InvalidOperationException("Incomplete ledger scan");
        var dial=parent.GetNestedType("ModelDialReferences",BindingFlags.NonPublic);
        dial.GetMethod("Warm",new[]{typeof(string),typeof(DateTimeOffset)}).Invoke(null,new object[] {root,now});
        source=(Map)dial.GetMethod("Snapshot",Static).Invoke(null,new object[] {"plus",null});
        sync.GetField("Compute",Static).SetValue(null,(Func<string,string,Map,Func<Map>,Map>)Compute);
        var committed=(bool)sync.GetMethod("RunWorkerCalibration",Static).Invoke(null,new object[] {root,key,source,now,null});
        if (!committed) throw new InvalidOperationException("No current price was committed");
        local.GetField("ReadOnlyIndex",Static).SetValue(null,true);
        var day=Read(new DateTimeOffset(now.LocalDateTime.Date),now);
        var history=(Map)day["account"];
        var matched=new List<Map>();
        var segments=(IEnumerable<Map>)history["segments"];
        if (history["usedPercent"]!=null)
        {
            if (!segments.Any()) segments=new[]{new Map {{"startAt",history["sampledStartAt"]},{"endAt",history["sampledEndAt"]}}};
            foreach (var segment in segments)
                matched.Add(Read(DateTimeOffset.Parse((string)segment["startAt"]),DateTimeOffset.Parse((string)segment["endAt"])));
        }
        File.WriteAllText(Path.Combine(root,"intervals.json"),Json.Serialize(new {day,matched}));
    }

    public static int Main()
    {
        CultureInfo.CurrentCulture=CultureInfo.InvariantCulture;
        try { Run(); return 0; }
        catch (Exception e)
        {
            var error=e.GetBaseException();
            Console.Error.WriteLine("Offline probe failed ({0}, {1})",error.GetType().Name,error.TargetSite.Name);
            return 1;
        }
    }
}
