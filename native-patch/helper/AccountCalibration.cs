using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        // This pass shares the completed scan from Prewarm or the panel. Never scan the logs again.
        public static List<UsageSync.Charge> CalibrationRows(string logs, string key, DateTimeOffset start, DateTimeOffset end,
            Billing billing, HashSet<string> partialDays)
        {
            lock (Gate)
            {
                if (LocalOnly || !LastScanComplete || !String.Equals(Root,Path.GetFullPath(logs),StringComparison.OrdinalIgnoreCase))
                    return null;
                if (MergedVersion != ScanVersion || MergedAccountKey != key)
                    Merge(new HashSet<string>(Logs.Keys, StringComparer.OrdinalIgnoreCase), key);
                foreach (var log in Logs.Values)
                    if (log.AccountKey == key && log.WeeklySamples != null)
                        foreach (var p in log.WeeklySamples)
                            if (p.UtcTicks >= start.UtcTicks && p.UtcTicks <= end.UtcTicks) billing.Points.Add(p);
                foreach (var issue in Issues)
                {
                    if (!issue.AffectsTotals || ResolvedIssue(issue,OriginalEventKey(History,issue.Key))) continue;
                    var day = issue.At == default(DateTimeOffset) ? (DateTime?)null : issue.At.UtcDateTime.Date;
                    var first = issue.Before || !day.HasValue ? start.UtcDateTime.Date : day.Value;
                    var last = day ?? end.UtcDateTime.Date;
                    for (var d = first; d <= last && d <= end.UtcDateTime.Date; d = d.AddDays(1))
                        if (d >= start.UtcDateTime.Date) partialDays.Add(d.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                }
                var rows = new List<UsageSync.Charge>();
                for (int i = LowerBound(start.UtcTicks + 1), stop = LowerBound(end.UtcTicks + 1); i < stop; i++)
                {
                    var entry = Timeline[i];
                    var v = entry.Usage;
                    if (entry.Model != "codex-auto-review")
                        rows.Add(new UsageSync.Charge(entry.At.UtcTicks, entry.Model, v.Input, v.Cached, v.Written, v.Output, entry.ServiceTier));
                }
                return rows;
            }
        }
    }

    private static partial class UsageSync
    {
        // Use the same API-equivalent units as pricing.js. Never substitute a proxy model or a cache-write price range.
        public struct Charge
        {
            public long Start, End;
            public string Model;
            public double Cost;
            public Charge(long ticks, string model, long input, long cached, long written, long output, long tier, bool peer = false)
            {
                Start = End = ticks;
                if (peer) End += 300 * TimeSpan.TicksPerSecond - 1;
                Model = model;
                Cost = Double.NaN;
                if (written != 0) return;
                double price, cache, multiplier = tier == 0 ? 1 : tier == 1 ? 2.5 : 8;
                switch (model)
                {
                    case "gpt-6.3-astra": case "gpt-6.2-astra":
                        price = 8; cache = .4; multiplier = tier == 0 ? 1 : tier == 1 || model == "gpt-6.3-astra" ? 2 : 6; break;
                    case "gpt-6.2-sol": price = 2; cache = .1; multiplier = tier == 0 ? 1 : tier == 1 ? 2 : 6; break;
                    case "gpt-6-astra": price = 10; cache = 1; break;
                    case "gpt-6.1-sol": price = 2; cache = .1; break;
                    case "gpt-6-sol": price = 2; cache = .2; break;
                    case "gpt-6.1-terra": price = 1; cache = .05; break;
                    case "gpt-6-luna": price = .1; cache = .01; break;
                    case "gpt-5.6-sol": price = 5; cache = .5; break;
                    case "gpt-5.6-terra": price = 2; cache = .2; break;
                    case "gpt-5.6-luna": price = .2; cache = .02; break;
                    default: return;
                }
                Cost = ((input-cached)*price + cached*cache + output*price*(model.StartsWith("gpt-5.", StringComparison.Ordinal) ? 6 : 5)) * multiplier / 1e6;
            }
        }

        private sealed class Observation
        {
            public double Points, Cost;
            public bool Complete, WarningOnly;
        }

        // Only fully enclosed buckets count. A truncated or incomplete window can show that
        // the benchmark overstates consumption, but can never establish a denominator.
        private static Dictionary<string,List<Observation>> Measure(List<LocalUsage.WeeklyLogSample> samples,
            LocalUsage.Billing billing, List<Charge> rows, Map[] peers, bool complete, double reset, HashSet<string> partialDays)
        {
            var observations = new Dictionary<string,List<Observation>>();
            if (rows == null || samples.Count < 2) return observations;
            long through = samples[samples.Count-1].UtcTicks;
            if (partialDays == null) partialDays = new HashSet<string>();
            foreach (var peer in peers)
            {
                if (!AccountScopedSnapshot(peer)) { complete = false; continue; }
                if (SnapshotVersion(peer) != TierAwareSnapshotVersion) complete = false;
                through = Math.Min(through, DateTimeOffset.FromUnixTimeSeconds(Count(peer["updatedAt"])).UtcTicks);
                foreach (string day in ArrayField(peer,"partialDays")) partialDays.Add(day);
                var names = ArrayField(peer,"models");
                foreach (object[] row in ArrayField(peer,"buckets"))
                {
                    long at = Epoch.UtcTicks + Count(row[0]) * TimeSpan.TicksPerSecond;
                    if (at + 300 * TimeSpan.TicksPerSecond <= samples[0].UtcTicks || at > samples[samples.Count-1].UtcTicks) continue;
                    var model = (string)names[Count(row[1])];
                    if (model != "codex-auto-review")
                        rows.Add(new Charge(at, model, Count(row[2]), Count(row[3]), Count(row[4]), Count(row[6]), row.Length > 8 ? Count(row[8]) : 0, true));
                }
            }
            rows.Sort((a,b) => a.Start.CompareTo(b.Start));
            Collect(samples,billing,rows,complete,reset,partialDays,through,observations,false);
            if (billing.WeeklyOnly.Count != 0)
                Collect(samples,billing,rows,false,reset,partialDays,through,observations,true);
            return observations;
        }

        // Keep the weaker weekly-only check separate. It cannot interrupt a clean
        // window, train a rate or count twice toward a warning.
        private static void Collect(List<LocalUsage.WeeklyLogSample> samples, LocalUsage.Billing billing,
            List<Charge> rows, bool complete, double reset, HashSet<string> partialDays, long through,
            Dictionary<string,List<Observation>> observations, bool warningOnly)
        {
            int first = -1, cursor = 0, gap = 0;
            for (int i = 0; i < samples.Count; i++)
            {
                var p = samples[i];
                while (gap < billing.SegmentStarts.Count && billing.SegmentStarts[gap] <= p.UtcTicks)
                {
                    first = -1;
                    gap++;
                }
                if (!(p.Used >= 0 && p.Used < 100) || Math.Abs(p.Reset-reset) > 1 ||
                    (billing.Phase(p.UtcTicks,p.UtcTicks) != 0 && !(warningOnly && billing.WeeklyOnly.Contains(p.UtcTicks))))
                { first = -1; continue; }
                if (first < 0 || p.Used < samples[i-1].Used || p.UtcTicks - samples[i-1].UtcTicks > 600 * TimeSpan.TicksPerSecond ||
                    (warningOnly ? billing.OverlapsPaid(samples[i-1].UtcTicks,p.UtcTicks) :
                        billing.Phase(samples[first].UtcTicks, p.UtcTicks) != 0)) { first = i; continue; }
                var a = samples[first];
                var delta = p.Used - a.Used;
                if (delta < 4) continue;
                while (cursor < rows.Count && rows[cursor].End <= a.UtcTicks) cursor++;
                bool exact = complete && p.UtcTicks <= through;
                for (var day = new DateTime(a.UtcTicks).Date; day.Ticks <= p.UtcTicks; day = day.AddDays(1))
                    if (partialDays.Contains(day.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture))) exact = false;
                string model = null;
                double cost = 0;
                for (int n = cursor; n < rows.Count && rows[n].Start <= p.UtcTicks; n++)
                {
                    var row = rows[n];
                    if (row.End <= a.UtcTicks) continue;
                    if (model == null) model = row.Model;
                    if (row.Model != model || Double.IsNaN(row.Cost)) { cost = Double.NaN; break; }
                    if (row.Start <= a.UtcTicks || row.End > p.UtcTicks) { exact = false; continue; }
                    cost += row.Cost;
                }
                if (cost > 0)
                {
                    List<Observation> list;
                    if (!observations.TryGetValue(model, out list)) observations[model] = list = new List<Observation>();
                    list.Add(new Observation { Points = delta, Cost = cost, Complete = exact, WarningOnly = warningOnly });
                }
                first = i;
            }
        }

        private static readonly object ReferenceGate = new object();
        private static string lastReferencePath;
        private static Map lastReference;

        internal static Map ApplyCycle(string root, string key, Map source, Map cycle, DateTimeOffset start, DateTimeOffset end,
            DateTimeOffset now, List<LocalUsage.WeeklyLogSample> samples, LocalUsage.Billing billing, List<Charge> rows,
            Map[] peers, bool complete, HashSet<string> partialDays = null)
        {
            var fallback = new Map(source) { ["basis"] = "unverified" };
            var plan = Str(source, "selectedPlan");
            if (cycle == null || billing.ClockChanged || !Regex.IsMatch(plan ?? "", @"\A(?:plus|pro100|pro200|pro500)\z"))
                return fallback;
            var from = DateTimeOffset.Parse(Str(cycle,"startAt"), CultureInfo.InvariantCulture);
            long reset = Convert.ToInt64(cycle["resetAt"]);
            if (start.ToUnixTimeSeconds() < from.ToUnixTimeSeconds()-1 || end.ToUnixTimeSeconds() >= reset) return fallback;
            var dir = Path.Combine(root, "account-calibration", AccountHash(key), plan);
            var identity = Str(cycle,"kind") == "weekly" ? reset : from.ToUnixTimeSeconds();
            var path = Path.Combine(dir, Str(cycle,"kind") + "-" + identity + ".json");
            var observed = Measure(samples, billing, rows, peers, complete, reset, partialDays);
            lock (ReferenceGate)
            {
                // Server reset times can wobble by one second; resolve the existing immutable snapshot first.
                if (!File.Exists(path))
                    foreach (int offset in new[]{ -1, 1 })
                    {
                        var adjacent = Path.Combine(dir, Str(cycle,"kind") + "-" + (identity + offset) + ".json");
                        if (File.Exists(adjacent)) { path = adjacent; break; }
                    }
                var saved = path == lastReferencePath ? lastReference :
                    File.Exists(path) ? Json.DeserializeObject(File.ReadAllText(path, Utf8)) as Map : null;
                if (saved != null && Math.Abs(Count(saved["reset"]) - reset) > 1) return fallback;
                bool active = now.ToUnixTimeSeconds() < reset;
                if (saved == null && !active) return fallback;
                var original = saved == null ? source : Field(saved, "reference") as Map;
                if (original == null || Str(original,"selectedPlan") != plan) return fallback;
                var result = new Map(original);
                var api = new Map(Field(original,"apiModels") as Map ?? new Map());
                // Older builds could train from weekly-only peer samples. Keep the
                // cycle quote but revalidate the active cycle under the new rules.
                bool recheck = active && saved != null && !Object.Equals(Field(saved,"evidenceVersion"),2);
                var evidence = recheck ? new Map() : new Map(Field(saved,"evidence") as Map ?? new Map());
                var suspect = new HashSet<string>(ArrayField(saved,"suspect").Cast<string>());
                var suspended = new HashSet<string>(ArrayField(saved,"suspended").Cast<string>());
                bool changed = recheck;
                if (recheck) { suspended.Clear(); suspect.Clear(); }
                // A newer complete snapshot may withdraw a warning or invalidate
                // training windows. Never clear the cycle pin on a failed scan.
                bool reevaluate = active && complete && rows != null && partialDays != null;
                if (reevaluate)
                {
                    suspect = new HashSet<string>(suspended);
                    foreach (var model in evidence.Keys.ToArray())
                    {
                        List<Observation> windows;
                        if (observed.TryGetValue(model,out windows) && windows.Count(w => w.Complete) >= 2) continue;
                        evidence.Remove(model);
                        changed = true;
                    }
                }
                if (active) foreach (var pair in observed)
                {
                    var model = pair.Key;
                    if (pair.Value.Count < 2) continue;
                    double price;
                    if (NumberValue(api, model, out price) && price > 0 &&
                        (pair.Value.GroupBy(v => v.WarningOnly).Any(g => g.Count(v => v.Cost * 100 / price > v.Points * 1.35) >= 2) ||
                         pair.Value.Count(v => v.Complete && v.Cost * 100 / price < v.Points * .65) >= 2))
                        suspect.Add(model);
                    var clean = pair.Value.Where(v => v.Complete).ToArray();
                    if (clean.Length < 2 || suspended.Contains(model)) continue;
                    if (evidence.ContainsKey(model))
                    {
                        double prior = Convert.ToDouble(((Map)evidence[model])["weekly"],CultureInfo.InvariantCulture);
                        if (clean.Count(v => v.Cost * 100 / prior > v.Points * 1.35) >= 2 ||
                            clean.Count(v => v.Cost * 100 / prior < v.Points * .65) >= 2)
                        {
                            evidence.Remove(model);
                            suspended.Add(model);
                            suspect.Add(model);
                            changed = true;
                        }
                        continue;
                    }
                    double points = clean.Sum(v => v.Points);
                    double weekly = clean.Sum(v => v.Cost) * 100 / points;
                    // Reject inconsistent samples rather than fitting the selected account total.
                    if (weekly <= 0 || weekly >= 1e9 || clean.Any(v => Math.Abs(v.Cost*100/weekly-v.Points) > 1)) continue;
                    evidence[model] = new Map { { "points", points }, { "windows", clean.Length }, { "weekly", weekly } };
                    changed = true;
                }
                if (saved == null && Field(original,"apiModels") == null && Field(original,"models") == null && evidence.Count == 0) return fallback;
                if (saved == null || changed || !suspect.SetEquals(ArrayField(saved,"suspect").Cast<string>()))
                {
                    saved = new Map { { "evidenceVersion", 2 }, { "reference", original }, { "evidence", evidence }, { "suspect", suspect.ToArray() }, { "suspended", suspended.ToArray() },
                        { "start", from.ToUnixTimeSeconds() }, { "reset", reset } };
                    Write(path, saved);
                }
                foreach (var pair in evidence) api[pair.Key] = ((Map)pair.Value)["weekly"];
                result["apiModels"] = api;
                result["calibrated"] = evidence.Keys.ToArray();
                result["suspect"] = suspect.ToArray();
                result["evidence"] = evidence;
                result["basis"] = evidence.Count > 0 ? "account" : "cycle";
                if (evidence.Count > 0 && Str(result,"status") == "unavailable") result["status"] = "ok";
                lastReference = saved;
                lastReferencePath = path;
                if (active) { activeReference = result; activeDirectory = dir; activeStart = from; activeReset = reset; }
                return result;
            }
        }

        private static string activeDirectory;
        private static DateTimeOffset activeStart;
        private static long activeReset;
        private static Map activeReference;
        // Hover and turn previews do not open history or create a new reference.
        public static Map PreviewReference(string root, string key, Map source, long from, long through)
        {
            lock (ReferenceGate)
            {
                if (activeReference != null && activeDirectory == Path.Combine(root,"account-calibration",AccountHash(key),Str(source,"selectedPlan") ?? "") &&
                    from >= activeStart.UtcTicks && through < Epoch.UtcTicks + activeReset*TimeSpan.TicksPerSecond)
                    return activeReference;
                return new Map(source) { ["basis"] = "unverified" };
            }
        }

        // One immutable peer snapshot per panel calculation. Presence-only heartbeats
        // do not change the revision and never force a history read.
        public sealed class PeerView
        {
            public readonly Map ConfigData, CacheData;
            public readonly string Revision;
            public readonly Map[] Members;
            public readonly object[][] Samples;
            public readonly bool Complete;
            public readonly string Error;

            public PeerView(string root, string key)
            {
                try
                {
                    var account = AccountHash(key);
                    ConfigData = Config(root,account);
                    var enabled = Object.Equals(Field(ConfigData,"enabled"),true);
                    CacheData = enabled ? Cache(CachePath(root,account),ConfigData) : null;
                    Members = Peers(CacheData).ToArray();
                    Samples = Members.SelectMany(p=>ArrayField(p,"accountSamples")).Cast<object[]>().ToArray();
                    Complete = ConfigData == null || enabled && Str(CacheData,"lastError") == null &&
                        Str(CacheData,"lastSyncAt") != null && ArrayField(CacheData,"roster").Cast<Map>().All(m =>
                            Field(m,"revokedAt") != null || Str(m,"memberId") == Str(ConfigData,"memberId") ||
                            Members.Any(p => Str(p,"memberId") == Str(m,"memberId")));
                    Revision = Str(ConfigData,"groupId") + "/" + Str(ConfigData,"memberId") + "/" + enabled + "/" +
                        Str(CacheData,"etag") + "/" + Complete;
                }
                catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                    e is InvalidOperationException || e is InvalidCastException || e is InvalidDataException ||
                    e is FormatException || e is OverflowException || e is KeyNotFoundException)
                {
                    LogStartup("usage-peer-cache-unavailable",0,e);
                    Members = new Map[0];
                    Samples = new object[0][];
                    Complete = false;
                    Revision = Error = "SYNC_CACHE_UNAVAILABLE";
                }
            }

            public void AddEvidence(LocalUsage.Billing billing, DateTimeOffset from, DateTimeOffset to)
            {
                foreach (var peer in Members.Where(AccountScopedSnapshot))
                    foreach (object[] pair in ArrayField(peer, "paidRanges"))
                        billing.ObservePaid(Count(pair[0]),Count(pair[1]));
                foreach (var row in Samples)
                {
                    var at = DateTimeOffset.FromUnixTimeSeconds(Count(row[0]));
                    if (at >= from && at <= to) billing.ObservePeer(at,Convert.ToDouble(row[1]),Convert.ToDouble(row[2]));
                }
            }
        }

        public static Map LoadBilling(string root, string key, PeerView view, LocalUsage.Billing billing,
            DateTimeOffset from, DateTimeOffset to, DateTimeOffset now)
        {
            // Keep account measurements scoped to the request. Phase inference also needs
            // surrounding observations (including a later reversal of a temporary hold).
            var selected = RecentUsage.Read(root,key,from,to,observeBoundary:billing.ObserveBoundary);
            billing.ClockChanged = (bool)selected["clockChanged"];
            if (billing.ClockChanged) return selected;
            var left = from.AddDays(-1);
            if (billing.ClockBoundary > left.UtcTicks) left = new DateTimeOffset(billing.ClockBoundary,TimeSpan.Zero);
            var right = to.AddDays(1) < now ? to.AddDays(1) : now;
            var context = RecentUsage.Read(root,key,left,right,observe:billing.Observe,observeLimit:billing.ObserveLimit);
            if ((bool)context["clockChanged"] || context["historyError"] != null)
            {
                left = from;
                right = to;
                billing.Points.Clear();
                RecentUsage.Read(root,key,left,right,observe:billing.Observe,observeLimit:billing.ObserveLimit);
            }
            billing.ContextStart = left;
            billing.ContextEnd = right;
            view.AddEvidence(billing,left,right);
            return selected;
        }

        public static Map IntervalReference(string root, string logs, string key, Map source, PeerView view,
            DateTimeOffset start, DateTimeOffset end, DateTimeOffset now, Map cycle = null)
        {
            var fallback = new Map(source) { ["basis"] = "unverified" };
            if (Str(source,"selectedPlan") == null || view.Error != null) return fallback;
            try
            {
                // Always learn from the latest complete scan for the whole current cycle.
                // Older periods are read-only, including cycles that ended prematurely.
                var current = RecentUsage.CurrentCycle(root,key,now,null,view.Samples);
                if (current == null) return fallback;
                var first = DateTimeOffset.Parse(Str(current,"startAt"),CultureInfo.InvariantCulture);
                if (end < first)
                {
                    var historical = cycle ?? RecentUsage.CurrentCycle(root,key,end,null,view.Samples);
                    if (historical == null) return fallback;
                    return ApplyCycle(root,key,source,historical,start,end,DateTimeOffset.MaxValue,
                        new List<LocalUsage.WeeklyLogSample>(),new LocalUsage.Billing(),null,view.Members,false);
                }
                if (cycle != null && Math.Abs(Convert.ToDouble(cycle["resetAt"])-Convert.ToDouble(current["resetAt"])) > 1) return fallback;
                var billing = new LocalUsage.Billing();
                var history = RecentUsage.Read(root,key,first,now,observe:billing.Observe,observeLimit:billing.ObserveLimit,
                    observeGap:billing.SegmentStarts.Add);
                if ((bool)history["clockChanged"] || (bool)history["crossReset"]) return fallback;
                view.AddEvidence(billing,first,now);
                var partialDays = new HashSet<string>();
                var rows = LocalUsage.CalibrationRows(logs,key,first,now,billing,partialDays);
                var points = billing.Points;
                billing.Resolve(first,now);
                var complete = view.Complete && history["historyError"] == null &&
                    Str(history,"status") != "counter_decreased";
                var result = ApplyCycle(root,key,source,current,first,now,now,points,billing,rows,view.Members,complete,partialDays);
                return start.ToUnixTimeSeconds() < first.ToUnixTimeSeconds()-1 ? fallback : result;
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                e is InvalidDataException || e is InvalidOperationException || e is FormatException || e is InvalidCastException ||
                e is KeyNotFoundException || e is OverflowException)
            {
                LogStartup("account-calibration-unavailable",0,e);
                return fallback;
            }
        }
    }
}
