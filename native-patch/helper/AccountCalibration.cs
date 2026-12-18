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
        public static List<UsageSync.Charge> CalibrationRows(string key, DateTimeOffset start, DateTimeOffset end)
        {
            lock (Gate)
            {
                if (LocalOnly || MergedAccountKey != key || MergedVersion != ScanVersion) return null;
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
            public bool Complete;
        }

        // Only fully enclosed buckets count. A truncated or incomplete window can show that
        // the benchmark overstates consumption, but can never establish a denominator.
        private static Dictionary<string,List<Observation>> Measure(List<LocalUsage.WeeklyLogSample> samples,
            LocalUsage.Billing billing, List<Charge> rows, Map[] peers, bool complete, double reset)
        {
            var observations = new Dictionary<string,List<Observation>>();
            if (rows == null || samples.Count < 2) return observations;
            long through = samples[samples.Count-1].UtcTicks;
            var partialDays = new HashSet<string>();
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
            int first = -1, cursor = 0;
            for (int i = 0; i < samples.Count; i++)
            {
                var p = samples[i];
                if (!(p.Used >= 0 && p.Used < 100) || Math.Abs(p.Reset-reset) > 1 || billing.Phase(p.UtcTicks,p.UtcTicks) != 0)
                { first = -1; continue; }
                if (first < 0 || p.Used < samples[i-1].Used || p.UtcTicks - samples[i-1].UtcTicks > 600 * TimeSpan.TicksPerSecond ||
                    billing.Phase(samples[first].UtcTicks, p.UtcTicks) != 0) { first = i; continue; }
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
                    list.Add(new Observation { Points = delta, Cost = cost, Complete = exact });
                }
                first = i;
            }
            return observations;
        }

        private static readonly object ReferenceGate = new object();
        private static string lastReferencePath;
        private static Map lastReference;

        internal static Map ApplyCycle(string root, string key, Map source, Map cycle, DateTimeOffset start, DateTimeOffset end,
            DateTimeOffset now, List<LocalUsage.WeeklyLogSample> samples, LocalUsage.Billing billing, List<Charge> rows,
            Map[] peers, bool complete)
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
            var observed = Measure(samples, billing, rows, peers, complete, reset);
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
                var evidence = new Map(Field(saved,"evidence") as Map ?? new Map());
                var suspect = new HashSet<string>(ArrayField(saved,"suspect").Cast<string>());
                var suspended = new HashSet<string>(ArrayField(saved,"suspended").Cast<string>());
                bool changed = false;
                if (active) foreach (var pair in observed)
                {
                    var model = pair.Key;
                    if (pair.Value.Count < 2) continue;
                    double price;
                    if (NumberValue(api, model, out price) && price > 0 &&
                        (pair.Value.Count(v => v.Cost * 100 / price > v.Points * 1.35) >= 2 ||
                         pair.Value.Count(v => v.Complete && v.Cost * 100 / price < v.Points * .65) >= 2))
                        changed |= suspect.Add(model);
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
                if (saved == null || changed)
                {
                    saved = new Map { { "reference", original }, { "evidence", evidence }, { "suspect", suspect.ToArray() }, { "suspended", suspended.ToArray() },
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

        public static Map IntervalReference(string root, string key, Map source, Map cycle, DateTimeOffset start, DateTimeOffset end,
            DateTimeOffset now, List<LocalUsage.WeeklyLogSample> samples, LocalUsage.Billing billing, Map local, Map history)
        {
            var fallback = new Map(source) { ["basis"] = "unverified" };
            if (Str(source,"selectedPlan") == null || billing.ClockChanged || (bool)history["crossReset"]) return fallback;
            try
            {
                var account = AccountHash(key);
                var cfg = Config(root, account);
                var cache = cfg == null ? null : Cache(CachePath(root,account),cfg);
                var members = cfg == null || !Object.Equals(Field(cfg,"enabled"),true) ? new Map[0] : Peers(cache).ToArray();
                var complete = !(bool)local["partial"] && history["historyError"] == null && !(bool)history["hasGaps"] &&
                    Str(history,"status") != "counter_decreased" &&
                    (cfg == null || Object.Equals(Field(cfg,"enabled"),true) && Str(cache,"lastError") == null &&
                        Str(cache,"lastSyncAt") != null && ArrayField(cache,"roster").Cast<Map>().All(m =>
                            Field(m,"revokedAt") != null || Str(m,"memberId") == Str(cfg,"memberId") ||
                            members.Any(p => Str(p,"memberId") == Str(m,"memberId"))));
                if (cycle == null)
                    cycle = RecentUsage.CurrentCycle(root,key,end,null,members.SelectMany(p=>ArrayField(p,"accountSamples")).Cast<object[]>());
                if (cycle == null) return fallback;
                var rows = LocalUsage.CalibrationRows(key,start,end);
                return ApplyCycle(root,key,source,cycle,start,end,now,samples,billing,rows,members,complete);
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                e is InvalidDataException || e is InvalidOperationException || e is FormatException || e is InvalidCastException)
            {
                LogStartup("account-calibration-unavailable",0,e);
                return fallback;
            }
        }
    }
}
