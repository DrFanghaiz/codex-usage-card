using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        // Fingerprint only the in-memory inputs to closed periods. Appending
        // current-cycle work does not require reopening weeks of history.
        public static long ClosedRevision(string key, long first, long until)
        {
            lock (Gate)
            {
                if (UseLedger && Root!=null) LoadLedger(Root,key,first,until);
                if (Timeline==null || MergedAccountKey!=key || MergedVersion!=ScanVersion) return -1;
                long h=17;
                Action<long> add=v=>h=unchecked((h^v)*1099511628211L);
                for (int i=LowerBound(first),stop=LowerBound(until);i<stop;i++)
                {
                    var e=Timeline[i];
                    var v=e.Usage;
                    add(e.At.UtcTicks); add(e.Model.GetHashCode()); add(e.ServiceTier);
                    add(v.Input); add(v.Cached); add(v.Output); add(v.Written); add(v.WriteKnown?1:0);
                }
                foreach (var log in Logs.Values)
                    if (log.WeeklySamples!=null)
                        foreach (var p in log.WeeklySamples)
                            if (p.UtcTicks>=first && p.UtcTicks<until && SampleOwner(log,p)==key)
                            {
                                add(p.UtcTicks); add(BitConverter.DoubleToInt64Bits(p.Used));
                                add(BitConverter.DoubleToInt64Bits(p.Reset)); add(BitConverter.DoubleToInt64Bits(p.ShortReset));
                                add(BitConverter.DoubleToInt64Bits(p.Balance)); add(p.NoCredits?1:0);
                            }
                foreach (var issue in Issues)
                    if (issue.AffectsTotals && (issue.Before || issue.At.UtcDateTime.Date<=new DateTime(until).Date ||
                        (issue.Since.HasValue && issue.Since.Value.UtcDateTime.Date<=new DateTime(until).Date)) &&
                        !ResolvedIssue(issue,OriginalEventKey(History,issue.Key)))
                    { add(issue.At.UtcTicks); add(issue.Before?1:0); add(issue.Since.HasValue ? issue.Since.Value.UtcTicks : -1L);
                      add(issue.Code=="BASELINE_MISSING" ? (issue.InitialBalance ? 3 : 2) : issue.Code=="SOURCE_UNCONFIRMED" || issue.Code=="ACCOUNT_UNCONFIRMED" ? 1 : 0); }
                return h;
            }
        }

        // This pass shares the completed scan from Prewarm or the panel. Never scan the logs again.
        public static List<UsageSync.Charge> CalibrationRows(string logs, string key, DateTimeOffset start, DateTimeOffset end,
            Billing billing, HashSet<string> partialDays, string selfMemberKey = null)
        {
            lock (Gate)
            {
                if (LocalOnly || !LastScanComplete || !String.Equals(Root,Path.GetFullPath(logs),StringComparison.OrdinalIgnoreCase))
                    return null;
                if (UseLedger)
                {
                    LoadLedger(Root,key,start.UtcTicks,end.UtcTicks+1);
                    if (!LastScanComplete) return null;
                }
                else
                {
                    ResumeLogs();
                    RestoreArchives(start.UtcTicks);
                    RefreshCycles(key);
                    if (MergedVersion != ScanVersion || MergedAccountKey != key)
                        Merge(new HashSet<string>(Logs.Keys, StringComparer.OrdinalIgnoreCase), key);
                }
                foreach (var log in Logs.Values)
                    if (log.WeeklySamples != null)
                        foreach (var p in log.WeeklySamples)
                            if (p.UtcTicks >= start.UtcTicks && p.UtcTicks <= end.UtcTicks && SampleOwner(log,p)==key) billing.Points.Add(p);
                var precise = partialDays as UsageSync.GapDays;
                string memberKey = String.IsNullOrEmpty(selfMemberKey) ? "self:" : selfMemberKey;
                Action<DateTime> blockDay=date=>{
                    var s=date.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                    partialDays.Add(s);
                    if (precise != null) precise.EnsureLocalHard().Add(s);
                };
                Action<long> blockSlot=slot=>{
                    precise.Slots.Add(slot);
                    precise.EnsureLocalHard().Slots.Add(slot);
                };
                Action<long,bool> prefix=(through,initial)=>{
                    if (initial) precise.AddInitialSlot(memberKey, through);
                    else
                    {
                        precise.AddHardOpenUntil(through);
                        precise.EnsureLocalHard().AddHardOpenUntil(through);
                    }
                };
                // Coverage is the union of all unresolved copies. Deduplication
                // of the displayed amount must not erase a hard interval.
                foreach (var issue in Issues)
                {
                    if (!issue.AffectsTotals || ResolvedIssue(issue,OriginalEventKey(History,issue.Key))) continue;
                    if (precise!=null && ProjectGap(issue,start,end,blockDay,blockSlot,openPrefix:prefix)) continue;
                    var day = issue.At == default(DateTimeOffset) ? (DateTime?)null : issue.At.UtcDateTime.Date;
                    var first = issue.Since?.UtcDateTime.Date ?? (issue.Before || !day.HasValue ? start.UtcDateTime.Date : day.Value);
                    var last = day ?? end.UtcDateTime.Date;
                    for (var d = first; d <= last && d <= end.UtcDateTime.Date; d = d.AddDays(1))
                        if (d >= start.UtcDateTime.Date) blockDay(d);
                }
                var rows = new List<UsageSync.Charge>();
                for (int i = LowerBound(start.UtcTicks + 1), stop = LowerBound(end.UtcTicks + 1); i < stop; i++)
                {
                    var entry = Timeline[i];
                    var v = entry.Usage;
                    if (entry.Model != "codex-auto-review")
                        rows.Add(new UsageSync.Charge(entry.At.UtcTicks, entry.Model, v.Input, v.Cached, v.Written, v.Output, entry.ServiceTier, writeKnown:v.WriteKnown));
                }
                return rows;
            }
        }
    }

    private static partial class UsageSync
    {
        public sealed class GapDays : HashSet<string>
        {
            public readonly HashSet<long> Slots = new HashSet<long>();
            public readonly HashSet<long> HeldSlots = new HashSet<long>();
            public readonly List<Tuple<long, long>> Ranges = new List<Tuple<long, long>>();
            public long? OpenUntilSlot;
            public long? HardOpenUntilSlot;
            public readonly Dictionary<string, HashSet<long>> InitialSlotsByMember = new Dictionary<string, HashSet<long>>(StringComparer.Ordinal);
            public GapDays LocalHard;
            public GapDays EnsureLocalHard() { return LocalHard ?? (LocalHard = new GapDays()); }
            public void AddHardOpenUntil(long slot)
            {
                HardOpenUntilSlot = HardOpenUntilSlot.HasValue ? Math.Max(HardOpenUntilSlot.Value, slot) : slot;
                OpenUntilSlot = OpenUntilSlot.HasValue ? Math.Max(OpenUntilSlot.Value, slot) : slot;
            }
            public void AddInitialSlot(string memberKey, long slot)
            {
                string key = String.IsNullOrEmpty(memberKey) ? "self:" : memberKey;
                HashSet<long> set;
                if (!InitialSlotsByMember.TryGetValue(key, out set))
                    InitialSlotsByMember[key] = set = new HashSet<long>();
                set.Add(slot);
                OpenUntilSlot = OpenUntilSlot.HasValue ? Math.Max(OpenUntilSlot.Value, slot) : slot;
            }
        }
        private static string SelfKey(Map cfg)
        {
            return cfg != null && Object.Equals(Field(cfg, "enabled"), true) && !String.IsNullOrEmpty(Str(cfg, "memberId"))
                ? "self:" + Str(cfg, "memberId")
                : "self:";
        }
        private static string PeerKey(string memberId)
        {
            return "peer:" + (memberId ?? "");
        }
        private static void AddPeerGaps(Map peer,HashSet<string> days)
        {
            var id = Str(peer, "memberId");
            AddPeerGapsForMember(peer, days, !String.IsNullOrEmpty(id) ? PeerKey(id) : "self:");
        }
        private static void AddPeerGapsForMember(Map peer,HashSet<string> days,string memberKey)
        {
            var precise=days as GapDays;
            var narrowed=new HashSet<string>();
            const long width=300*TimeSpan.TicksPerSecond;
            var info = precise!=null ? Field(peer,"gapInfo") as Map : null;
            long[] initialSlots = null;
            long? hardOpenUntil = null;
            long? openUntilSec = null;
            bool hasEvidence = false;
            if (info!=null)
            {
                foreach (var slotSec in LongsField(info,"slots"))
                {
                    var at=Epoch.AddSeconds(slotSec);
                    precise.Slots.Add(at.UtcTicks/width);
                    narrowed.Add(at.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                }
                foreach (var slotSec in LongsField(info,"held"))
                {
                    var at=Epoch.AddSeconds(slotSec);
                    // Retention records the fate of an upload. It cannot narrow a
                    // whole-day veto or establish that a receipt is missing.
                    precise.HeldSlots.Add(at.UtcTicks/width);
                }
                foreach (var item in ArrayField(info,"ranges"))
                {
                    var pair=item as System.Collections.IList;
                    if (pair==null || pair.Count!=2) continue;
                    var a=Epoch.AddSeconds(Count(pair[0]));
                    var b=Epoch.AddSeconds(Count(pair[1]));
                    precise.Ranges.Add(Tuple.Create(a.UtcTicks/width,b.UtcTicks/width));
                    for (var d=a.UtcDateTime.Date; d<=b.UtcDateTime.Date; d=d.AddDays(1))
                        narrowed.Add(d.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                }
                if (info.ContainsKey("openUntil"))
                {
                    long untilSec = Count(info["openUntil"]);
                    openUntilSec = untilSec;
                    var until=Epoch.AddSeconds(untilSec);
                    hasEvidence = TryReadGapEvidence(peer, info, out initialSlots, out hardOpenUntil);
                    if (hasEvidence)
                    {
                        if (hardOpenUntil.HasValue)
                            precise.AddHardOpenUntil(Epoch.AddSeconds(hardOpenUntil.Value).UtcTicks/width);
                        foreach (long initSec in initialSlots)
                            precise.AddInitialSlot(memberKey, Epoch.AddSeconds(initSec).UtcTicks/width);
                    }
                    else
                    {
                        precise.AddHardOpenUntil(until.UtcTicks/width);
                    }
                    string untilDay=until.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                    foreach (string day in StringsField(peer,"partialDays"))
                        if (String.CompareOrdinal(day,untilDay)<=0) narrowed.Add(day);
                }
                foreach (string day in StringsField(info,"wholeDays")) days.Add(day);
            }
            // A sender may include both formats. Their coverage is a union.
            if (precise!=null)
            {
                var rawGapSlots = LongsField(peer, "gapSlots").ToArray();
                bool skipOpenPrefix = hasEvidence && openUntilSec.HasValue && HasFullOpenPrefix(rawGapSlots, openUntilSec.Value);
                long prefixDayStart = openUntilSec.HasValue ? openUntilSec.Value - ((openUntilSec.Value % 86400L + 86400L) % 86400L) : 0;
                foreach (long slotSec in rawGapSlots)
                {
                    var at=Epoch.AddSeconds(slotSec);
                    narrowed.Add(at.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                    if (skipOpenPrefix && slotSec >= prefixDayStart && slotSec <= openUntilSec.Value) continue;
                    precise.Slots.Add(at.UtcTicks/width);
                }
            }
            // Never clear a whole-day gap reported independently by another device.
            foreach (string day in StringsField(peer,"partialDays"))
                if (!narrowed.Contains(day)) days.Add(day);
        }

        private static void AddCalibrationGaps(Map peer,HashSet<string> days)
        {
            var id = Str(peer, "memberId");
            AddCalibrationGapsForMember(peer, days, !String.IsNullOrEmpty(id) ? PeerKey(id) : "self:");
        }
        private static void AddCalibrationGapsForMember(Map peer,HashSet<string> days,string memberKey)
        {
            AddPeerGapsForMember(peer,days,memberKey);
            // Missing paid history vetoes calibration, even when the token scan was complete.
            foreach (var gap in ArrayField(peer,"priorGaps"))
                days.Add(DateTimeOffset.FromUnixTimeSeconds(Count(gap)).UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
        }

        private static GapDays CalibrationGaps(Map cache)
        {
            var gaps = new GapDays();
            var covered = new HashSet<string>();
            foreach (var raw in ArrayField(cache,"heldSlots"))
            {
                long at = Count(raw);
                if (at % 300 != 0) continue;
                var slot = DateTimeOffset.FromUnixTimeSeconds(at);
                covered.Add(slot.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                // Local heldSlots originate in Reconcile only when receipt proof is
                // incomplete. Keep that independent veto until the next verified scan.
                long index=slot.UtcTicks / (5 * TimeSpan.TicksPerMinute);
                gaps.HeldSlots.Add(index);
                gaps.Slots.Add(index);
                gaps.EnsureLocalHard().Slots.Add(index);
            }
            // HeldDays is derived from HeldSlots. Old caches may only have dates.
            // Peer partialDays and priorGaps are added independently by MergeCharges.
            foreach (string day in ArrayField(cache,"heldDays"))
                if (!covered.Contains(day))
                {
                    gaps.Add(day);
                    gaps.EnsureLocalHard().Add(day);
                }
            return gaps;
        }

        private static bool MissingUsage(HashSet<string> partialDays, long first, long last)
        {
            var gaps = partialDays as GapDays;
            return (gaps != null && (first + 1) / (5 * TimeSpan.TicksPerMinute) <= gaps.OpenUntilSlot) ||
                MissingHardUsage(partialDays, first, last);
        }

        // True when a real/hard gap overlaps (first, last], OR when an initial
        // historical balance occurs directly inside [s0, s1] (unreliable boundary).
        private static bool MissingHardUsage(HashSet<string> partialDays, long first, long last)
        {
            var gaps = partialDays as GapDays;
            if (gaps != null)
            {
                const long width = 5 * TimeSpan.TicksPerMinute;
                long s0 = (first + 1) / width, s1 = last / width;
                if (gaps.HardOpenUntilSlot.HasValue && s0 <= gaps.HardOpenUntilSlot.Value) return true;
                if (gaps.OpenUntilSlot.HasValue && !gaps.HardOpenUntilSlot.HasValue && gaps.InitialSlotsByMember.Count == 0 &&
                    s0 <= gaps.OpenUntilSlot.Value) return true;
                foreach (var set in gaps.InitialSlotsByMember.Values)
                    foreach (long initSlot in set)
                        if (initSlot >= s0 && initSlot <= s1) return true;
                for (int i = 0; i < gaps.Ranges.Count; i++)
                {
                    var r = gaps.Ranges[i];
                    if (s0 <= r.Item2 && s1 >= r.Item1) return true;
                }
                if (gaps.Slots.Count != 0)
                    for (long slot = s0; slot <= s1; slot++)
                        if (gaps.Slots.Contains(slot)) return true;
            }
            if (partialDays.Count==0) return false;
            for (var day=new DateTime(first+1).Date; day.Ticks<=last; day=day.AddDays(1))
                if (partialDays.Contains(day.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture))) return true;
            return false;
        }

        private static string PartialDaysDigest(HashSet<string> partialDays)
        {
            if (partialDays == null) return "-";
            var sb = new System.Text.StringBuilder();
            var gaps = partialDays as GapDays;
            if (gaps != null)
            {
                sb.Append("o:").Append(gaps.OpenUntilSlot.HasValue ? gaps.OpenUntilSlot.Value.ToString(CultureInfo.InvariantCulture) : "-")
                  .Append("|h:").Append(gaps.HardOpenUntilSlot.HasValue ? gaps.HardOpenUntilSlot.Value.ToString(CultureInfo.InvariantCulture) : "-");
                if (gaps.InitialSlotsByMember.Count > 0)
                    foreach (var kv in gaps.InitialSlotsByMember.OrderBy(k => k.Key, StringComparer.Ordinal))
                        sb.Append("|i:").Append(kv.Key).Append('=').Append(String.Join(",", kv.Value.OrderBy(v => v)));
                if (gaps.Slots.Count > 0)
                    sb.Append("|s:").Append(String.Join(",", gaps.Slots.OrderBy(v => v)));
                if (gaps.Ranges.Count > 0)
                    sb.Append("|r:").Append(String.Join(",", gaps.Ranges.OrderBy(v => v.Item1).ThenBy(v => v.Item2).Select(v => v.Item1 + "-" + v.Item2)));
            }
            if (partialDays.Count > 0)
                sb.Append("|d:").Append(String.Join(",", partialDays.OrderBy(d => d, StringComparer.Ordinal)));
            return sb.Length == 0 ? "-" : B64(DigestBlob(sb.ToString()));
        }

        private static string CoverageRevision(Map cache,Map[] peers)
        {
            // The binding includes the optional v3 attachment, even on a
            // same-second correction with unchanged usage and membership.
            var localGaps = Field(cache, "localGaps") as Map;
            return String.Join(",",ArrayField(cache,"heldDays").Cast<string>()) + "/" +
                String.Join(",",ArrayField(cache,"heldSlots")) + "/" + String.Join(",",peers.Select(p=>Str(p,"scanBinding"))) +
                "/" + (localGaps == null ? "-" : ContentHash(localGaps));
        }

        // Use the same API-equivalent units as pricing.js. Never substitute a proxy model or a cache-write price range.
        public struct Charge
        {
            public long Start, End;
            public long Tokens, Input, Cached, Tier;
            public string Model, Source;
            public double Cost;
            public bool LegacyBucket;
            public Charge(long ticks, string model, long input, long cached, long written, long output, long tier, bool peer = false, bool writeKnown = true)
                : this(ticks, model, input, cached, written, output, tier, peer, writeKnown, null) {}
            public Charge(long ticks, string model, long input, long cached, long written, long output, long tier, bool peer, bool writeKnown, string source)
            {
                Tokens=input+output; Input=input; Cached=cached; Tier=tier;
                Start = End = ticks;
                if (peer) End += 300 * TimeSpan.TicksPerSecond - 1;
                Model = model;
                Source = source;
                Cost = Double.NaN;
                LegacyBucket = false;
                if (!writeKnown || written != 0 || tier < 0 || tier > 2 || (tier == 2 && model != "gpt-6-astra" &&
                    model != "gpt-6.1-sol" && model != "gpt-6.2-astra" && model != "gpt-6.2-sol")) return;
                double price, cache, multiplier = tier == 0 ? 1 : tier == 1 ? 2.5 : 8;
                switch (model)
                {
                    case "gpt-6.3-astra": case "gpt-6.2-astra":
                        price = 8; cache = .4; multiplier = tier == 0 ? 1 : tier == 1 ? 2 : 6; break;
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
            public long Start, End;
            public double Points, Cost;
            public bool Complete, WarningOnly;
        }

        private sealed class Trial
        {
            public List<LocalUsage.WeeklyLogSample> Official;
            public readonly Dictionary<string,List<Observation>> Windows = new Dictionary<string,List<Observation>>();
            // (Start, End] intervals excluded only from calibration, never from the usage ledger.
            public readonly List<Observation> Unattributed = new List<Observation>();
            public bool Unexplained(long first,long last)
            {
                foreach (var row in Unattributed) if (row.Start<last && row.End>first) return true;
                return false;
            }
            public long Through;
            public bool Complete;
            public int Rejected;
            public Predicate<long> Owns;
            public long KnownFrom, MembershipFrom;
        }

        private static long MergeCharges(List<Charge> rows,Map[] peers,HashSet<string> partialDays,long first,long last,ref bool complete)
        {
            long through = last;
            foreach (var peer in peers)
            {
                if (!AccountScopedSnapshot(peer)) { complete = false; continue; }
                if (SnapshotVersion(peer) != TierAwareSnapshotVersion) complete = false;
                through = Math.Min(through, DateTimeOffset.FromUnixTimeSeconds(Coverage(peer)).UtcTicks);
                var peerSource = PeerKey(Str(peer, "memberId"));
                AddCalibrationGapsForMember(peer,partialDays,peerSource);
                var names = ArrayField(peer,"models");
                var phases = Str(peer,"phases");
                var buckets = ArrayField(peer,"buckets");
                if (phases != null && phases.Length != buckets.Length) throw new InvalidDataException("Invalid cached billing phases");
                for (int index = 0; index < buckets.Length; index++)
                {
                    var row = (object[])buckets[index];
                    long at = Epoch.UtcTicks + Count(row[0]) * TimeSpan.TicksPerSecond;
                    if (at + 300 * TimeSpan.TicksPerSecond <= first || at > last) continue;
                    var model = (string)names[Count(row[1])];
                    if (model == "codex-auto-review") continue;
                    var charge = new Charge(at, model, Count(row[2]), Count(row[3]), Count(row[4]), Count(row[6]), row.Length > 8 ? Count(row[8]) : 0, true, Count(row[5]) == 1, peerSource);
                    // A sender reporting paid or uncertain usage contradicts
                    // the local plan interval, even for a warning-only window.
                    if (phases == null) charge.LegacyBucket = true;
                    else if (phases[index] != '0') charge.Cost = Double.NaN;
                    rows.Add(charge);
                }
            }
            rows.Sort((a,b) => a.Start.CompareTo(b.Start));
            return through;
        }

        // Only fully enclosed buckets count. A truncated or incomplete window can show that
        // the benchmark overstates consumption, but can never establish a denominator.
        private static Dictionary<string,List<Observation>> Measure(List<LocalUsage.WeeklyLogSample> samples,
            LocalUsage.Billing billing, List<Charge> rows, Map[] peers, bool complete, double reset, HashSet<string> partialDays, Trial trial)
        {
            var observations = new Dictionary<string,List<Observation>>();
            if (rows == null || samples.Count < 2) return observations;
            if (partialDays == null) partialDays = new HashSet<string>();
            long through=MergeCharges(rows,peers,partialDays,samples[0].UtcTicks,samples[samples.Count-1].UtcTicks,ref complete);
            var owns=trial==null ? null : trial.Owns;
            Collect(samples,billing,rows,complete,reset,partialDays,through,observations,false,owns);
            if (billing.WeeklyOnly.Count != 0)
                Collect(samples,billing,rows,false,reset,partialDays,through,observations,true,owns);
            // Only local official readings set trial endpoints. Logs and peer samples
            // can veto a window through Billing.Phase, never define its target.
            if (trial != null)
            {
                trial.Complete = complete;
                trial.Through = through;
                Collect(trial.Official,billing,rows,complete,reset,partialDays,through,trial.Windows,false,owns,trial);
            }
            return observations;
        }

        // Keep the weaker weekly-only check separate. It cannot interrupt a clean
        // window, train a rate or count twice toward a warning.
        private static void Collect(List<LocalUsage.WeeklyLogSample> samples, LocalUsage.Billing billing,
            List<Charge> rows, bool complete, double reset, HashSet<string> partialDays, long through,
            Dictionary<string,List<Observation>> observations, bool warningOnly, Predicate<long> owns, Trial trial = null)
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
                if ((owns!=null && !owns(p.UtcTicks)) || !(p.Used >= 0 && p.Used < 100) || Math.Abs(p.Reset-reset) > 1 ||
                    (billing.Phase(p.UtcTicks,p.UtcTicks) != 0 && !(warningOnly && billing.WeeklyOnly.Contains(p.UtcTicks))))
                { first = -1; continue; }
                // Sparse official endpoints are usable only when local observations
                // continuously cover the entire interval under the same plan.
                if (first < 0 || p.Used < samples[i-1].Used ||
                    (trial == null && p.UtcTicks - samples[i-1].UtcTicks > 600 * TimeSpan.TicksPerSecond) ||
                    (warningOnly ? billing.OverlapsPaid(samples[i-1].UtcTicks,p.UtcTicks) :
                        billing.Phase(samples[first].UtcTicks, p.UtcTicks) != 0)) { first = i; continue; }
                var a = samples[first];
                var delta = p.Used - a.Used;
                if (delta < (trial == null ? 4 : 5)) continue;
                while (cursor < rows.Count && rows[cursor].End <= a.UtcTicks) cursor++;
                bool exact = complete && p.UtcTicks <= through && !MissingUsage(partialDays,a.UtcTicks,p.UtcTicks);
                string model = null;
                double cost = 0;
                for (int n = cursor; n < rows.Count && rows[n].Start <= p.UtcTicks; n++)
                {
                    var row = rows[n];
                    if (row.End <= a.UtcTicks) continue;
                    // A receiver's inference for an older sender is useful for display,
                    // but cannot establish what that device billed to the plan.
                    if (trial != null && row.LegacyBucket) { exact = false; break; }
                    if (model == null) model = row.Model;
                    if (row.Model != model || Double.IsNaN(row.Cost)) { cost = Double.NaN; break; }
                    if (row.Start <= a.UtcTicks || row.End > p.UtcTicks) { exact = false; continue; }
                    cost += row.Cost;
                }
                if (trial != null && (!exact || !(cost > 0))) trial.Rejected++;
                else if (cost > 0)
                {
                    List<Observation> list;
                    if (!observations.TryGetValue(model, out list)) observations[model] = list = new List<Observation>();
                    list.Add(new Observation { Start = a.UtcTicks, End = p.UtcTicks, Points = delta, Cost = cost, Complete = exact, WarningOnly = warningOnly });
                }
                first = i;
            }
        }

        private static readonly object ReferenceGate = new object();
        private static string lastReferencePath;
        private static Map lastReference;

        // An account-wide increase can include work outside this machine. Mark
        // only the affected spans. In the opposite direction, local work alone
        // can still disprove a rate, so leave the overestimate check intact.
        private static void ScreenStandalone(Trial trial,Map reference,List<Charge> rows,
            Dictionary<string,List<Observation>> measured)
        {
            if (!trial.Complete || rows==null) return;
            // A meter update can lag the charge. Keep work on a flat run until
            // its next increase, without carrying it past a reset or a day cut.
            int cursor=0, opening=0;
            for (int i=1;i<trial.Official.Count;i++)
            {
                var a=trial.Official[i-1]; var b=trial.Official[i];
                if (b.UtcTicks>trial.Through) break;
                if (!ContinuesRun(a,b,(long)a.Reset) || CalendarDay(a.UtcTicks)!=CalendarDay(b.UtcTicks))
                { opening=i; continue; }
                if (b.Used==a.Used) continue;
                while (cursor<rows.Count && rows[cursor].End<=trial.Official[opening].UtcTicks) cursor++;
                if (cursor==rows.Count || rows[cursor].Start>b.UtcTicks)
                    trial.Unattributed.Add(new Observation { Start=a.UtcTicks,End=b.UtcTicks });
                opening=i;
            }
            foreach (var pair in measured.Concat(trial.Windows))
                foreach (var w in pair.Value)
                {
                    // A late catalog recovery cannot price an older day retroactively.
                    var quote=reference;
                    if (reference.ContainsKey("quoteDay") && CalendarDay(w.Start)<Count(reference["quoteDay"]))
                        quote=Field(reference,"previousQuote") as Map;
                    var rates=Field(quote,"apiModels") as Map;
                    if (w.Complete && rates!=null && NumberValue(rates,pair.Key,out double price) &&
                        price>0 && w.Cost*100/price<w.Points*.65)
                        trial.Unattributed.Add(w);
                }
            foreach (var windows in trial.Windows.Values)
                trial.Rejected+=windows.RemoveAll(w=>trial.Unexplained(w.Start,w.End));
        }

        // A revision records only settled changes to the training set. Re-reading
        // the panel or receiving a presence heartbeat must not create a new pin.
        private static bool RecordTrial(Trial trial, List<Map> history, DateTimeOffset now)
        {
            var windows = new List<Map>();
            var rates = new Map();
            foreach (var pair in trial.Windows)
            {
                var rows = pair.Value;
                foreach (var row in rows)
                {
                    var start = new DateTimeOffset(row.Start,TimeSpan.Zero).ToUnixTimeMilliseconds();
                    var window = new Map { ["model"] = pair.Key, ["start"] = start,
                        ["end"] = new DateTimeOffset(row.End,TimeSpan.Zero).ToUnixTimeMilliseconds(), ["points"] = row.Points, ["cost"] = row.Cost };
                    // Collect uses (start, end]. A prediction locked at start
                    // may score this window; a later revision cannot score it.
                    var prior = history.LastOrDefault(h => Count(h["at"]) <= start);
                    double rate;
                    if (prior != null && NumberValue((Map)prior["rates"],pair.Key,out rate) && rate > 0)
                        window["predicted"] = row.Cost * 100 / rate;
                    windows.Add(window);
                }
                if (rows.Count < 2) continue;
                var weekly = 100 * rows.Sum(w => w.Cost) / rows.Sum(w => w.Points);
                // One percentage point allows for quantization of both endpoints.
                // Do not average a changed tariff or unexplained usage into a new rate.
                if (weekly > 0 && weekly < 1e9 && rows.All(w => Math.Abs(w.Cost*100/weekly-w.Points) <= 1))
                    rates[pair.Key] = weekly;
            }
            var latest = history.LastOrDefault();
            var at = now.ToUnixTimeMilliseconds() + (now.UtcTicks % TimeSpan.TicksPerMillisecond == 0 ? 0 : 1);
            if (latest != null && (Count(latest["at"]) > at ||
                (Count(latest["rejected"]) == trial.Rejected && Json.Serialize(latest["windows"]) == Json.Serialize(windows)))) return false;
            if (latest == null && windows.Count == 0 && trial.Rejected == 0) return false;
            history.Add(new Map { ["at"] = at, ["through"] = new DateTimeOffset(trial.Through,TimeSpan.Zero).ToUnixTimeMilliseconds(),
                ["windows"] = windows.ToArray(), ["rejected"] = trial.Rejected, ["rates"] = rates });
            return true;
        }

        private static List<Map> deferredCalibrationWrites = null;
        private static string deferredCalibrationRoot = null;

        private static void WriteCalibration(string path, object value)
        {
            if (deferredCalibrationWrites == null) { Write(path, value); return; }
            var full = Path.GetFullPath(path);
            if (deferredCalibrationRoot == null || !full.StartsWith(deferredCalibrationRoot, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Calibration write outside account scope");
            var relative = full.Substring(deferredCalibrationRoot.Length);
            var serializer = new System.Web.Script.Serialization.JavaScriptSerializer { MaxJsonLength = 72 * 1024 * 1024 };
            var json = serializer.Serialize(value);
            for (int i = 0; i < deferredCalibrationWrites.Count; i++)
            {
                if (String.Equals((string)deferredCalibrationWrites[i]["path"], relative, StringComparison.OrdinalIgnoreCase))
                {
                    deferredCalibrationWrites[i]["json"] = json;
                    return;
                }
            }
            deferredCalibrationWrites.Add(new Map { { "path", relative }, { "json", json } });
        }

        private static bool HasNewerPlanHistory(string path, string incomingJson)
        {
            if (!File.Exists(path)) return false;
            var incoming = Json.Deserialize<List<PlanChange>>(incomingJson);
            if (incoming == null || incoming.Count == 0)
                throw new InvalidDataException("Invalid deferred plan history");
            var existing = Json.Deserialize<List<PlanChange>>(File.ReadAllText(path, Utf8));
            if (existing == null || existing.Count == 0) return false;
            var current = existing[existing.Count - 1];
            var next = incoming[incoming.Count - 1];
            if (current.At > next.At) return true;
            if (current.At == next.At && (current.Plan != next.Plan || existing.Count >= incoming.Count)) return true;
            return false;
        }

        private static void CommitCalibrationWrites(string root, string key, object[] writes)
        {
            if (writes == null || writes.Length == 0) return;
            var baseDir = Path.GetFullPath(Path.Combine(root, "account-calibration", AccountHash(key)));
            var prefix = baseDir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;
            var pending = new List<Tuple<string,string>>();
            foreach (var raw in writes)
            {
                var entry = raw as Map;
                var relative = Str(entry, "path");
                var json = Str(entry, "json");
                if (String.IsNullOrEmpty(relative) || json == null || Path.IsPathRooted(relative) || relative.Contains(".."))
                    throw new InvalidDataException("Invalid deferred calibration write");
                var full = Path.GetFullPath(Path.Combine(baseDir, relative));
                if (!full.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Deferred calibration write outside account scope");
                if (String.Equals(relative, "plan-changes.json", StringComparison.OrdinalIgnoreCase) &&
                    HasNewerPlanHistory(full, json))
                    continue;
                pending.Add(Tuple.Create(full, json));
            }
            CommitFileWrites(pending);
        }

        private static void CommitFileWrites(List<Tuple<string,string>> pending)
        {
            // Publish the offer last. If a later replacement fails, restore exact
            // previous files and withdraw any pins created by this computation.
            var applied = new Stack<Tuple<string,string>>();
            try
            {
                foreach (var item in pending)
                {
                    var backup = pending.Count > 1 && File.Exists(item.Item1)
                        ? item.Item1 + "." + Guid.NewGuid().ToString("N") + ".bak" : null;
                    WriteText(item.Item1, item.Item2, backup);
                    applied.Push(Tuple.Create(item.Item1, backup));
                }
            }
            catch
            {
                foreach (var item in applied)
                    if (item.Item2 == null) File.Delete(item.Item1);
                    else File.Replace(item.Item2, item.Item1, null);
                throw;
            }
            foreach (var item in applied)
                if (item.Item2 != null) File.Delete(item.Item2);
        }

        private static bool HasQuote(Map reference)
        {
            return (Field(reference,"apiModels") as Map)?.Count>0 || (Field(reference,"models") as Map)?.Count>0;
        }

        private static bool ShouldPromoteQuote(Map original, Map source)
        {
            return Str(original, "referenceKind") == "legacy20x" && Str(source, "referenceKind") == "current";
        }

        private static bool CanUpgradeQuote(Map original, Map source)
        {
            return (!HasQuote(original) || ShouldPromoteQuote(original, source)) && HasQuote(source);
        }

        // A recovered quote is usable for the current day, never for earlier days.
        // Keep any independently calibrated rates and refresh only feed diagnostics.
        private static Map WithFeedStatus(Map result, Map source, long first)
        {
            var view=new Map(result);
            var recovered=Field(view,"quoteDay");
            var previous=Field(view,"previousQuote") as Map;
            if (previous!=null && CalendarDay(first)<Count(recovered))
            {
                // Non-rolling callers also keep the quote used on earlier dates.
                var priorApi=new Map(Field(previous,"apiModels") as Map ?? new Map());
                var api=Field(view,"apiModels") as Map;
                foreach (string name in ArrayField(view,"calibrated")) priorApi[name]=api[name];
                view=new Map(previous) { ["basis"]=view["basis"], ["calibrated"]=view["calibrated"], ["evidence"]=view["evidence"] };
                view["apiModels"]=priorApi;
                recovered=Field(previous,"quoteDay");
            }
            if (recovered!=null && CalendarDay(first)<Count(recovered))
            {
                var api=Field(view,"apiModels") as Map;
                var calibrated=ArrayField(view,"calibrated").Cast<string>().ToArray();
                view["models"]=null;
                view["apiModels"]=calibrated.ToDictionary(name=>name,name=>api[name]);
                if (calibrated.Length==0) view["status"]="unavailable";
            }
            if (Str(source,"referenceKind")==Str(view,"referenceKind"))
            {
                foreach (var key in new[]{"lastAttemptAt","lastSuccessAt","nextCheckAt","referenceErrorCode","referenceCheckFailed"})
                    view[key]=Field(source,key);
                if (Str(view,"status")=="stale" || Str(view,"status")=="ok")
                    view["status"]=Str(source,"status")=="stale" || Field(source,"referenceErrorCode")!=null ? "stale" : "ok";
            }
            view.Remove("quoteDay");
            view.Remove("previousQuote");
            view.Remove("provisional");
            view.Remove("standalone");
            return view;
        }

        private sealed class PlanChange
        {
            public long At;
            public string Plan;
        }
        // The desktop reads the worker's pins. Only a worker may advance the ledger.
        private static bool PanelReader { get { return LocalUsage.ReadOnlyIndex && !LocalUsage.WorkerIndex; } }
        private static string planFile;
        private static List<PlanChange> planChanges;

        // Persist switches, not individual usage events. A request started before
        // a newer selection must not switch the account back as it completes.
        private static List<PlanChange> PlanHistory(string account,string plan,DateTimeOffset now)
        {
            lock (ReferenceGate)
            {
                var path=Path.Combine(account,"plan-changes.json");
                if (planFile!=path)
                {
                    if (File.Exists(path))
                    {
                        planChanges=Json.Deserialize<List<PlanChange>>(File.ReadAllText(path,Utf8));
                        if (planChanges==null || planChanges.Count==0) throw new InvalidDataException("Invalid plan history");
                    }
                    else
                    {
                        var previous=Directory.Exists(account) ? Directory.GetDirectories(account)
                            .Select(d=>Path.GetFileName(d)).Where(p=>p=="pro100" || p=="pro200" || p=="pro500" || p=="plus").ToArray() : new string[0];
                        planChanges=new List<PlanChange>{new PlanChange { Plan=previous.Length==1 ? previous[0] : previous.Length==0 ? plan : null }};
                    }
                    planFile=path;
                }
                var latest=planChanges.Last();
                if (latest.At>now.UtcTicks) return null;
                if (latest.Plan!=plan)
                {
                    // A historical interval can outlive the rolling training set.
                    var revised=new List<PlanChange>(planChanges);
                    revised.Add(new PlanChange { Plan=plan, At=now.UtcTicks });
                    if (!PanelReader) WriteCalibration(path,revised);
                    planChanges=revised;
                }
                return planChanges;
            }
        }

        private static void ScopePlan(Trial trial,LocalUsage.Billing billing,List<PlanChange> changes,string plan)
        {
            if (changes.Count==1) return;
            trial.KnownFrom=changes.First(c=>c.Plan!=null).At;
            trial.Owns=ticks=>{
                var owner=changes.LastOrDefault(c=>c.At<=ticks);
                return owner!=null && owner.Plan==plan;
            };
            foreach (var change in changes.Skip(1)) billing.SegmentStarts.Add(change.At);
            billing.SegmentStarts.Sort();
        }

        internal static Map ApplyCycle(string root, string key, Map source, Map cycle, DateTimeOffset start, DateTimeOffset end,
            DateTimeOffset now, List<LocalUsage.WeeklyLogSample> samples, LocalUsage.Billing billing, List<Charge> rows,
            Map[] peers, bool complete, HashSet<string> partialDays = null, List<LocalUsage.WeeklyLogSample> official = null,
            string logs = null, PeerView view = null, LocalUsage.Billing selection = null)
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
            var trial = official == null ? null : new Trial { Official = official };
            var accountDir=Path.GetDirectoryName(dir);
            List<PlanChange> changes=null;
            Predicate<long> planOwns=null;
            if (trial!=null && view!=null && now.ToUnixTimeSeconds()<reset)
            {
                changes=PlanHistory(accountDir,plan,now);
                if (changes==null) return fallback;
                ScopePlan(trial,billing,changes,plan);
                planOwns=trial.Owns;
            }
            if (trial!=null)
            {
                var membership=Path.Combine(accountDir,"membership.json");
                if (File.Exists(membership))
                {
                    trial.MembershipFrom=Json.Deserialize<Dictionary<string,long>>(File.ReadAllText(membership,Utf8))["changedAt"];
                    var owns=trial.Owns;
                    trial.Owns=t=>t>=trial.MembershipFrom && (owns==null || owns(t));
                }
            }
            var observed = Measure(samples, billing, rows, peers, complete, reset, partialDays, trial);
            // Never pin a new forecast from the previous ledger while peer
            // coverage still ends before this cycle and its history cannot be reconciled.
            if (trial!=null && trial.Through<from.UtcTicks) trial.Complete=false;
            // Read local logs before taking ReferenceGate.
            List<ClosedPeriod> periods=null;
            string scanKey=null;
            bool multiplePlans=false;
            if (!PanelReader && changes!=null && trial.Complete && trial.Official.Count>0)
            {
                // The relay changes its ETag for snapshot corrections, not for idle heartbeats.
                multiplePlans=changes.Count>1 || Directory.Exists(accountDir) && Directory.EnumerateDirectories(accountDir).Any(d=>Path.GetFileName(d)!=plan);
                var since=new DateTimeOffset(now.LocalDateTime.Date.AddDays(-28));
                scanKey=dir+"/"+multiplePlans+"/"+changes.Last().At+"/"+trial.MembershipFrom+"/"+
                    RecentUsage.ClosedRevision(root,key,since,from,now)+"/"+LocalUsage.ClosedRevision(key,since.UtcTicks,from.UtcTicks)+"/"+
                    Str(view.ConfigData,"groupId")+"/"+Str(view.ConfigData,"memberId")+"/"+CalendarDay(now.UtcTicks)+"/"+from.ToUnixTimeSeconds()+"/"+reset+"/"+
                    Str(view.CacheData,"etag")+"/"+String.Join(",",view.Members.Select(p=>Count(p["updatedAt"])))+"/"+
                    CoverageRevision(view.CacheData,view.Members)+"/"+PartialDaysDigest(partialDays);
                if (scanKey!=lastHistoryScan)
                {
                    if (!TryReadClosedPeriods(root,logs,key,view,since,from,now,changes,plan,out periods))
                    {
                        periods=null;
                        trial.Complete=false;
                    }
                }
            }
            lock (ReferenceGate)
            {
                if (changes!=null && changes!=planChanges) return fallback;
                // Server reset times can wobble by one second; resolve the existing immutable snapshot first.
                var path=CyclePin(dir,Str(cycle,"kind"),identity);
                var saved = path == lastReferencePath ? lastReference :
                    File.Exists(path) ? Json.DeserializeObject(File.ReadAllText(path, Utf8)) as Map : null;
                if (saved != null && Math.Abs(Count(saved["reset"]) - reset) > 1) return fallback;
                bool active = now.ToUnixTimeSeconds() < reset;
                if (saved == null && !active) return fallback;
                var original = saved == null ? new Map(source) : Field(saved, "reference") as Map;
                if (original == null || Str(original,"selectedPlan") != plan) return fallback;
                // Pin this policy alongside the first quote. A pre-upgrade cycle
                // keeps its original selection, including after a cold restart.
                if (saved==null && view!=null && view.Error==null && view.ConfigData==null && trial!=null)
                    original["standalone"]=true;
                // The built-in 20x snapshot is a temporary display quote for Pro 200.
                // Once the current catalog arrives, pin it for the rest of the cycle.
                bool promote=ShouldPromoteQuote(original,source);
                bool recovered=!PanelReader && active && saved!=null && CanUpgradeQuote(original,source);
                if (recovered)
                {
                    var prior=original;
                    original=new Map(source) { ["quoteDay"]=CalendarDay(now.UtcTicks) };
                    if (Object.Equals(Field(prior,"standalone"),true)) original["standalone"]=true;
                    if (promote) original["previousQuote"]=new Map(prior) { ["suspect"]=ArrayField(saved,"suspect") };
                }
                if ((saved==null || recovered) && Str(original,"referenceKind")=="legacy20x")
                    original["provisional"]=true;
                var result = new Map(original);
                var api = new Map(Field(original,"apiModels") as Map ?? new Map());
                bool standalone=StandaloneQuote(view?.ConfigData,original);
                if (standalone && !PanelReader && active && trial!=null)
                    ScreenStandalone(trial,original,rows,observed);
                // Older builds could train from weekly-only peer samples. Keep the
                // cycle quote but revalidate the active cycle under the new rules.
                bool recheck = active && saved != null && !Object.Equals(Field(saved,"evidenceVersion"),2);
                var evidence = recheck ? new Map() : new Map(Field(saved,"evidence") as Map ?? new Map());
                var suspect = new HashSet<string>(ArrayField(saved,"suspect").Cast<string>());
                var suspended = new HashSet<string>(ArrayField(saved,"suspended").Cast<string>());
                bool changed = recheck || recovered;
                if (recheck) { suspended.Clear(); suspect.Clear(); }
                else if (recovered) suspect=new HashSet<string>(suspended);
                // A newer complete snapshot may withdraw a warning or invalidate
                // training windows. Never clear the cycle pin on a failed scan.
                bool reevaluate = !PanelReader && active && complete && (trial==null || trial.Complete) && rows != null && partialDays != null;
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
                if (!PanelReader && active && (trial==null || trial.Through>=from.UtcTicks)) foreach (var pair in observed)
                {
                    var model = pair.Key;
                    if (pair.Value.Count < 2) continue;
                    double price;
                    if (NumberValue(api, model, out price) && price > 0 &&
                        (pair.Value.GroupBy(v => v.WarningOnly).Any(g => g.Count(v => v.Cost * 100 / price > v.Points * 1.35) >= 2) ||
                         !standalone && pair.Value.Count(v => v.Complete && v.Cost * 100 / price < v.Points * .65) >= 2))
                        suspect.Add(model);
                    if (standalone) continue;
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
                var history = ArrayField(saved,"trialHistory").Cast<Map>().ToList();
                if (!PanelReader && active && trial != null && trial.Complete)
                    changed |= RecordTrial(trial,history,now);
                if (saved == null && Field(original,"apiModels") == null && Field(original,"models") == null && evidence.Count == 0 && history.Count == 0 && trial == null) return fallback;
                if (!PanelReader && (saved == null || changed || !suspect.SetEquals(ArrayField(saved,"suspect").Cast<string>())))
                {
                    saved = new Map { { "evidenceVersion", 2 }, { "reference", original }, { "evidence", evidence }, { "suspect", suspect.ToArray() }, { "suspended", suspended.ToArray() },
                        { "start", from.ToUnixTimeSeconds() }, { "reset", reset }, { "trialHistory", history.ToArray() } };
                    WriteCalibration(path, saved);
                }
                foreach (var pair in evidence) api[pair.Key] = ((Map)pair.Value)["weekly"];
                result["apiModels"] = api;
                result["calibrated"] = evidence.Keys.ToArray();
                result["suspect"] = suspect.ToArray();
                result["evidence"] = evidence;
                result["basis"] = evidence.Count > 0 ? "account" : "cycle";
                if (evidence.Count > 0 && Str(result,"status") == "unavailable") result["status"] = "ok";
                if (saved!=null) { lastReference = saved; lastReferencePath = path; }
                if (trial != null || !active)
                {
                    result = RollingReference(dir, original, suspect, start, now, from, reset, trial,
                        samples, billing, rows, partialDays, periods, multiplePlans,
                        view, changes == null || changes.Count == 0 ? 0L : changes.Last().At, peers, planOwns);
                    if (periods!=null && !book.Forecasts.Any(p=>p.At>now.UtcTicks)) lastHistoryScan=scanKey;
                }
                if (active)
                {
                    activeBook = trial == null ? null : book;
                    activeSuspect = suspect;
                    activeReference = trial == null ? new Map(result) : original;
                    activeDirectory = dir; activeStart = from; activeReset = reset;
                    activePreviewWindows=view?.PreviewWindows;
                    activePreviewFingerprint = PreviewFingerprint(dir, from, reset, suspect, activeBook, activeReference,activePreviewWindows);
                    Interlocked.Increment(ref calibrationEpoch);
                }
                var team=view?.TeamRates;
                if (!MatchesCycle(team,plan,from,reset)) team=null;
                if (selection!=null && book!=null && (trial!=null || !active))
                {
                    // Use each day's original quote, even when one query covers several days.
                    // The group calendar can differ from this device's local midnight.
                    PriceDays(selection,from,DateTimeOffset.FromUnixTimeSeconds(reset),start,end,reset,team,
                        date=>DisplayQuote(view?.ConfigData,original,RollingSelection(book,original,suspect,date,
                            from.ToUnixTimeSeconds(),reset,active ? CalendarDay(now.UtcTicks) : -1),source,date,suspect));
                }
                result=DisplayQuote(view?.ConfigData,original,result,source,start,suspect);
                if (active && team!=null) result=TeamReference(team,result,start,reset);
                // A backfilled peer can change the next prediction but must never
                // reprice a past interval. Even historical queries use the as-of pin.
                var pin = history.LastOrDefault(h => Count(h["at"]) < start.ToUnixTimeMilliseconds());
                bool missing = active && (trial == null || !trial.Complete);
                var rates = missing || pin == null ? new Map() : (Map)pin["rates"];
                result["trialApiModels"] = rates;
                result["trialEvidence"] = new Map {
                    ["status"] = missing ? "incomplete" : history.Count == 0 ? "insufficient" : pin == null ? "no_prior" :
                        rates.Count == 0 ? "insufficient_or_unstable" : "ready",
                    ["asOf"] = Field(pin,"at"), ["through"] = Field(pin,"through"),
                    ["windows"] = ArrayField(pin,"windows"), ["rejected"] = Field(pin,"rejected")
                };
                return result;
            }
        }

        // The owner chooses per local calendar day, just like the forecast pins.
        // The published UTC day boundaries keep other time zones on the same price.
        private static string EstimateMode(Map cfg,DateTimeOffset when)
        {
            var history=Field(cfg,"estimateModes") as Map;
            if (history==null || Str(cfg,"role")!="admin" || !Object.Equals(Field(cfg,"enabled"),true)) return "rolling";
            string day=when.LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
            var latest=history.Keys.Where(k=>String.CompareOrdinal(k,day)<=0).OrderBy(k=>k,StringComparer.Ordinal).LastOrDefault();
            return latest!=null && Str(history,latest)=="modeldial" ? "modeldial" : "rolling";
        }

        private static bool StandaloneQuote(Map cfg,Map original)
        {
            return cfg==null && Object.Equals(Field(original,"standalone"),true);
        }

        private static Map DisplayQuote(Map cfg,Map original,Map rolling,Map source,DateTimeOffset when,
            HashSet<string> suspect)
        {
            bool standalone=StandaloneQuote(cfg,original);
            if (!standalone && EstimateMode(cfg,when)!="modeldial") return WithFeedStatus(rolling,source,when.UtcTicks);
            // A failed shadow fit cannot veto an independent website quote.
            // Preserve the original deviation protection for the owner's choice.
            var external=new Map(original) { ["basis"]="cycle", ["calibrated"]=new string[0],
                ["suspect"]=standalone ? suspect.ToArray() : Field(rolling,"suspect"), ["evidence"]=new Map() };
            var result=WithFeedStatus(external,source,when.UtcTicks);
            if (standalone) result["standalone"]=true;
            result["estimateMode"]="modeldial";
            result["rollingEvidence"]=new Map();
            return result;
        }

        // Called under ReferenceGate. A preview returned by the Worker omits
        // training data, so the owner reads the committed book for the comparison.
        private static bool CurrentEstimate(string root,string account,string key,DateTimeOffset now)
        {
            string plan=Str(activeReference,"selectedPlan");
            return activeBook!=null && (activeBook.Zone==null || activeBook.Zone==TimeZoneInfo.Local.Id) && !String.IsNullOrEmpty(plan) &&
                activeDirectory==Path.Combine(root,"account-calibration",account,plan) &&
                (plan=="plus" || plan==ReferencePlans.Read(root,key)) &&
                now>=activeStart && now.ToUnixTimeSeconds()<activeReset;
        }

        private static Map OwnerAccuracy(string root,string account,string key,DateTimeOffset now,Map cfg,Map cache,
            Dictionary<string,Map> members=null, Map status=null)
        {
            lock (ReferenceGate)
            {
                if (!CurrentEstimate(root,account,key,now)) return null;
                var path=Path.Combine(activeDirectory,Str(activeReference,"referenceKind")=="legacy20x" &&
                    Field(activeReference,"provisional")==null ? "rolling-legacy-v1.json" : "rolling-v1.json");
                if (!File.Exists(path)) return null;
                try
                {
                    var ledger=Json.Deserialize<RollingBook>(File.ReadAllText(path,Utf8));
                    if (ledger?.Holdouts==null || ledger.Forecasts==null || ledger.Zone!=TimeZoneInfo.Local.Id || Math.Abs(ledger.CycleReset-activeReset)>1 ||
                        Math.Abs(ledger.CycleStart-activeStart.ToUnixTimeSeconds())>1) return null;
                    // Apply the same account, owner, roster and cycle checks before
                    // showing either a current score or a saved one.
                    var snap=ledger.LastAccuracy;
                    var dir=Path.GetDirectoryName(activeDirectory);
                    var membership=Path.Combine(dir,"membership.json");
                    long changedAt=0, planAt=0;
                    if (File.Exists(membership))
                    {
                        var history=Json.Deserialize<Dictionary<string,long>>(File.ReadAllText(membership,Utf8));
                        if (history==null || !history.TryGetValue("changedAt",out changedAt)) return null;
                    }
                    var plans=Path.Combine(dir,"plan-changes.json");
                    if (File.Exists(plans))
                    {
                        var latest=Json.Deserialize<List<PlanChange>>(File.ReadAllText(plans,Utf8))?.LastOrDefault();
                        if (latest==null || latest.Plan!=Str(activeReference,"selectedPlan")) return null;
                        planAt=latest.At;
                    }
                    var peers=Peers(cache).ToArray();
                    int today=CalendarDay(now.UtcTicks);
                    bool valid=AccuracyScopeMatches(snap,cfg,peers,now,ledger.CycleStart,ledger.CycleReset,changedAt,planAt);
                    bool scoped=members!=null && ledger.CoverageScope!=null &&
                        ledger.CoverageScope==CoverageScope(cfg,peers,changedAt,planAt,ledger.CycleStart,ledger.CycleReset);
                    if (!valid && !scoped) return null;
                    // A corrected snapshot can arrive before the next worker pass. Check
                    // the same intervals as training, without changing any saved outcomes.
                    bool blocked=false, dataInvalid=false;
                    var localGaps=Field(cache,"localGaps") as Map;
                    var verified=valid ? snap.Samples.Select(s=>new {
                        Sample=s, Parts=ledger.Holdouts.Concat(ledger.SuspendedHoldouts).Where(d=>PartOfSample(d,s)).ToList()
                    }).ToArray() : null;
                    var proofCtx = BuildProofContext(Str(activeReference, "selectedPlan"), cfg, peers, changedAt, planAt, now);
                    foreach (var peer in peers.Concat(new[]{localGaps}))
                    {
                        bool local=peer==localGaps;
                        string memberKey = local ? SelfKey(cfg) : PeerKey(Str(peer, "memberId"));
                        var gaps=local ? CalibrationGaps(cache) : new GapDays();
                        if (peer!=null) AddCalibrationGapsForMember(peer,gaps,memberKey);
                        // Decode each snapshot at most once using the same tier and
                        // billing rules as the worker, even for many saved intervals.
                        List<Charge> peerRows=null;
                        Func<long,long,string> peerHash=(first,last)=>{
                            if (peer==null || !AccountScopedSnapshot(peer) || SnapshotVersion(peer)!=TierAwareSnapshotVersion) return null;
                            if (peerRows==null)
                            {
                                peerRows=new List<Charge>();
                                bool complete=true;
                                MergeCharges(peerRows,new[]{peer},new GapDays(),now.AddDays(-30).UtcTicks,now.UtcTicks,ref complete);
                            }
                            return ComputeMemberChargeHash(peerRows,memberKey,first,last);
                        };
                        Func<MeterDay,bool> blockedByMember = d => {
                            long end = d.Last == 0 ? d.First : d.Last;
                            if (!MissingUsage(gaps, d.First, end)) return false;
                            if (MissingHardUsage(gaps, d.First, end) || !ProofMatchesScope(d.Proof, proofCtx, end) ||
                                !InitialSlotsSafeForProof(gaps, d.Proof, d.First, end)) return true;
                            return !local && peerHash(d.First, end) != d.Proof.MemberHashes[memberKey];
                        };
                        if (valid)
                        {
                            // Received snapshots already merge recent and prior paid ranges.
                            var reported=new LocalUsage.Billing();
                            foreach (object[] pair in ArrayField(peer,"paidRanges").Concat(ArrayField(peer,"priorRanges")))
                                reported.ObservePaid(Count(pair[0]),Count(pair[1]));
                            foreach (var entry in verified)
                            {
                                var s=entry.Sample;
                                bool needCheck = MissingUsage(gaps, s.First, s.Last);
                                // Historical comparisons can be backed by suspended holdouts.
                                // A fresh correction must invalidate those before the next scan too.
                                var parts = entry.Parts;
                                if (!local && peer != null && parts.Count > 0)
                                {
                                    foreach (var p in parts)
                                    {
                                        if (p.Proof == null || p.Proof.MemberHashes == null) continue;
                                        long pend = p.Last == 0 ? p.First : p.Last;
                                        string expectedHash;
                                        if (p.Proof.MemberHashes.TryGetValue(memberKey, out expectedHash) &&
                                            !OnlyMissingSlots(expectedHash, peerHash(p.First, pend), p.First, pend, gaps))
                                        { dataInvalid = true; blocked = true; break; }
                                    }
                                }
                                bool paid = reported.ReportedPaid(s.First + 1, s.Last);
                                if (!needCheck && !paid) continue;
                                bool complete = ReproducesSample(parts, s);
                                if (paid && (!complete || parts.Any(d => reported.ReportedPaid(d.First + 1, d.Last))))
                                    dataInvalid = true;
                                if (needCheck && (!complete || parts.Any(blockedByMember))) blocked = true;
                            }
                        }
                        Map member;
                        if (!scoped || !members.TryGetValue(Str(local ? cfg : peer,"memberId"),out member)) continue;
                        int training=ledger.Days.Concat(ledger.SuspendedDays).Count(d=>d.Day>=today-28 && d.Day<today &&
                            d.Last>d.First && blockedByMember(d));
                        int validation=ledger.Holdouts.Concat(ledger.SuspendedHoldouts).Count(d=>d.Day>=today-14 && d.Day<today &&
                            d.Last>d.First && blockedByMember(d));
                        if (training>0 || validation>0)
                        {
                            member["gapTraining"]=training;
                            member["gapValidation"]=validation;
                        }
                    }
                    if (scoped && Str(status,"estimateMode")=="rolling" &&
                        (Field(activeReference,"previousQuote")==null || today>=Count(activeReference["quoteDay"])))
                    {
                        var quote=RollingSelection(ledger,activeReference,activeSuspect,now,ledger.CycleStart,ledger.CycleReset);
                        var carried=((Map)quote["rollingEvidence"]).Values.OfType<Map>()
                            .Where(e=>Object.Equals(Field(e,"carried"),true)).Select(e=>Str(e,"asOf")).Distinct().OrderBy(d=>d).ToArray();
                        if (carried.Length>0) status["carriedDates"]=carried;
                    }
                    if (!valid || dataInvalid) return null;
                    var current=!blocked && snap.AsOfDay==today ? EstimateAccuracy(ledger,today) : null;
                    if (current!=null) return current;
                    return new Map {
                        ["status"]="historical",
                        ["asOf"]=snap.AsOf,
                        ["sampleCount"]=snap.SampleCount,
                        ["rollingMaePp"]=snap.RollingMaePp,
                        ["modelDialMaePp"]=snap.ModelDialMaePp
                    };
                }
                catch (Exception e) when (e is IOException || e is InvalidDataException || e is UnauthorizedAccessException ||
                    e is ArgumentException || e is InvalidOperationException || e is FormatException || e is OverflowException)
                {
                    LogStartup("estimate-comparison-unavailable",0,e);
                    return null;
                }
            }
        }

        // A quote is display-only. Never train on another device's prediction.
        private static string OfferPath(string root,string account)
        {
            return Path.Combine(root,"account-calibration",account,"team-rates.json");
        }

        internal static Map LocalOffer(string root,string account,string key,Map cfg,DateTimeOffset now)
        {
            if (Str(cfg,"role")!="admin") return null;
            var path=OfferPath(root,account);
            if (!File.Exists(path)) return null;
            Map rates;
            try { rates=Json.DeserializeObject(File.ReadAllText(path,Utf8)) as Map; }
            catch (Exception ex) when (ex is ArgumentException || ex is InvalidOperationException) { return null; }
            if (!RateScope(rates,account,Str(cfg,"groupId"),Str(cfg,"memberId")) ||
                (Str(rates,"estimateMode") ?? "rolling")!=EstimateMode(cfg,now) ||
                !NumberValue(rates,"reset",out double reset) || reset<=now.ToUnixTimeSeconds()) return null;
            var plan=Str(rates,"plan");
            return plan=="plus" || plan=="pro"+ReferencePlans.Tier(ReferencePlans.Read(root,key)) ? rates : null;
        }

        internal static bool RatesPending(string root,string account,string key,Map cfg,Map cache)
        {
            var offer=LocalOffer(root,account,key,cfg,DateTimeOffset.UtcNow);
            var sent=Str(cache,"sentRates");
            if (offer==null) return sent!=null;
            // Retry an oversized quote with the next normal snapshot or a new
            // quote, without turning every idle heartbeat into a full scan.
            var hash=ContentHash(offer);
            return hash!=sent && hash!=Str(cache,"omittedRates");
        }

        internal static Map VerifiedRates(Map cfg,Map cache,string account)
        {
            var owner=Str(cache,"ownerMemberId");
            if (Str(cfg,"role")!="member" || !object.Equals(Field(cfg,"enabled"),true) || !SafeId(owner)) return null;
            var rates=Field(Peers(cache).FirstOrDefault(m=>Str(m,"memberId")==owner),"teamRates") as Map;
            return RateScope(rates,account,Str(cfg,"groupId"),owner) ? rates : null;
        }

        private static Map BuildTeamRates(string key,string group,Map source,DateTimeOffset now,Map cfg=null)
        {
            return CycleRates(key,group,source,now,cfg,activeStart,activeReset,activeBook,activeReference,activeSuspect,activePreviewWindows);
        }

        private static Map CycleRates(string key,string group,Map source,DateTimeOffset now,Map cfg,
            DateTimeOffset start,long reset,RollingBook ledger,Map reference,HashSet<string> suspect,long[][] windows=null)
        {
            var days=new List<Map>();
            var first=start;
            while (first<=now && days.Count<9)
            {
                var next=new DateTimeOffset(first.LocalDateTime.Date.AddDays(1));
                var quote=DisplayQuote(cfg,reference,RollingSelection(ledger,reference,suspect,first,
                    start.ToUnixTimeSeconds(),reset),source,first,suspect);
                var day=new Map { {"from",first.ToUnixTimeSeconds()}, {"to",Math.Min(reset,next.ToUnixTimeSeconds())} };
                if (Str(quote,"estimateMode")=="modeldial") day["estimateMode"]="modeldial";
                foreach (var field in new[]{"models","apiModels","calibrated","suspect","rollingEvidence","basis","referenceKind","status"})
                    day[field]=Field(quote,field);
                days.Add(day);
                first=next;
            }
            var rates=new Map { {"account",AccountHash(key)}, {"group",group}, {"owner",group==null ? null : Str(cfg,"memberId")}, {"reset",reset},
                {"plan",Str(source,"selectedPlan")}, {"estimateMode",StandaloneQuote(cfg,reference) ? "modeldial" : EstimateMode(cfg,now)}, {"days",days.ToArray()} };
            if (windows!=null)
                rates["priceWindows"]=windows.Select(w=>new Map { ["from"]=w[0], ["until"]=w[1] }).ToArray();
            return rates;
        }

        internal static Map TeamReference(Map rates,Map local,DateTimeOffset first,long reset)
        {
            if (rates==null || Str(rates,"plan")!=Str(local,"selectedPlan") ||
                !NumberValue(rates,"reset",out double deadline) || Math.Abs(deadline-reset)>1) return local;
            var days=ArrayField(rates,"days");
            if (days.Length>9) return local;
            long at=first.ToUnixTimeSeconds();
            foreach (var raw in days)
            {
                var day=raw as Map;
                if (day==null || !NumberValue(day,"from",out double start) || !NumberValue(day,"to",out double end) ||
                    start>at || end<=start || end>deadline || end-start>26*3600) continue;
                var basis=Str(day,"basis");
                var kind=Str(day,"referenceKind");
                var website=Str(day,"estimateMode")=="modeldial" && basis=="cycle";
                // The website quote is fixed for the cycle. Between midnight and
                // the owner's next upload, never fall back to a member's personal fit.
                if (end<=at && !(website && at<deadline && day==days.Last() && Str(rates,"estimateMode")=="modeldial")) continue;
                var missing=website && Str(day,"status")=="unavailable";
                if ((basis!="cycle" && basis!="account") || (kind!="current" && kind!="legacy20x") ||
                    !missing && !new[]{"ok","stale","snapshot"}.Contains(Str(day,"status"))) return local;
                var result=new Map(local);
                foreach (var name in new[]{"models","apiModels"})
                {
                    var prices=Field(day,name) as Map ?? new Map();
                    if (prices.Count>16 || prices.Keys.Any(m=>!Regex.IsMatch(m,@"\Agpt-[a-z0-9.-]{1,60}\z") ||
                        !NumberValue(prices,m,out double rate) || rate<=0 || rate>=(name=="models"?1e14:1e9))) return local;
                    result[name]=prices;
                }
                if (missing ? HasQuote(result) : !HasQuote(result)) return local;
                foreach (var field in new[]{"calibrated","suspect"})
                {
                    var names=ArrayField(day,field);
                    if (names.Length>32 || names.Any(n=>!(n is string) || !Regex.IsMatch((string)n,@"\Agpt-[a-z0-9.-]{1,60}\z") ||
                        field=="calibrated" && (basis!="account" || !((Map)result["apiModels"]).ContainsKey((string)n)))) return local;
                    result[field]=names;
                }
                result["basis"]=basis;
                if (website) result["estimateMode"]="modeldial";
                result["referenceKind"]=kind;
                result["status"]=day["status"];
                result["rollingEvidence"]=website ? new Map() : Field(day,"rollingEvidence") as Map;
                return result;
            }
            return local;
        }

        private static readonly object CalibrationGate = new object();
        private static long invalidationEpoch;
        private static long calibrationEpoch;
        private static long workerRevision;
        private static string activeDirectory;
        private static DateTimeOffset activeStart;
        private static long activeReset;
        private static Map activeReference;
        private static RollingBook activeBook;
        private static HashSet<string> activeSuspect;
        private static string activePreviewFingerprint;
        private static long[][] activePreviewWindows;
        public static long CalibrationRevision { get { return Interlocked.Read(ref workerRevision); } }

        private static void ClearActivePreviewLocked()
        {
            activeDirectory = null;
            activeReference = null;
            activeBook = null;
            activeSuspect = null;
            activePreviewFingerprint = null;
            activePreviewWindows = null;
            Interlocked.Increment(ref invalidationEpoch);
            Interlocked.Increment(ref calibrationEpoch);
            Interlocked.Increment(ref workerRevision);
        }

        internal static void InvalidateActivePreview()
        {
            lock (ReferenceGate) ClearActivePreviewLocked();
        }

        private static bool RecordPlanSelectionLocked(string root, string key, string previousSelected, string normalized,
            DateTimeOffset now, out string historyPath, out bool existed, out string priorJson)
        {
            historyPath = null;
            existed = false;
            priorJson = null;
            if (String.IsNullOrEmpty(normalized)) return false;
            var account = Path.Combine(root, "account-calibration", AccountHash(key));
            var path = Path.Combine(account, "plan-changes.json");
            List<PlanChange> changes;
            bool dirty = false;
            if (File.Exists(path))
            {
                existed = true;
                priorJson = File.ReadAllText(path, Utf8);
                changes = Json.Deserialize<List<PlanChange>>(priorJson);
                if (changes == null || changes.Count == 0) throw new InvalidDataException("Invalid plan history");
            }
            else
            {
                var previous = Directory.Exists(account) ? Directory.GetDirectories(account)
                    .Select(d => Path.GetFileName(d)).Where(p => p == "pro100" || p == "pro200" || p == "pro500" || p == "plus").ToArray() : new string[0];
                var initial = previous.Length == 1 ? previous[0] :
                    previous.Length == 0 ? (!String.IsNullOrEmpty(previousSelected) ? previousSelected : normalized) : null;
                changes = new List<PlanChange> { new PlanChange { Plan = initial } };
                dirty = true;
            }
            var latest = changes[changes.Count - 1];
            if (latest.Plan != normalized)
            {
                var at = Math.Max(now.UtcTicks, latest.At);
                var revised = new List<PlanChange>(changes);
                if (revised.Count > 1 && revised[revised.Count - 1].At == at)
                    revised[revised.Count - 1] = new PlanChange { Plan = normalized, At = at };
                else
                    revised.Add(new PlanChange { Plan = normalized, At = at });
                changes = revised;
                dirty = true;
            }
            if (!dirty) return false;
            Write(path, changes);
            historyPath = path;
            return true;
        }

        internal static void SaveReferencePlan(string root, string key, string plan, Func<bool> active)
        {
            lock (ReferenceGate)
            {
                if (active != null && !active()) throw new IOException("Login session changed");
                if (key == null) throw new ArgumentException("Invalid account key");
                var normalized = plan == "pro200-current" ? "pro200" : plan;
                if (normalized != "" && normalized != "pro100" && normalized != "pro200" && normalized != "pro500")
                    throw new ArgumentException("Invalid reference plan");
                var previousSelected = ReferencePlans.Read(root, key);
                string historyPath;
                bool existed;
                string priorJson;
                bool wroteHistory = RecordPlanSelectionLocked(root, key, previousSelected, normalized,
                    DateTimeOffset.UtcNow, out historyPath, out existed, out priorJson);
                try
                {
                    ReferencePlans.Write(root, key, plan);
                }
                catch
                {
                    planFile = null;
                    planChanges = null;
                    if (wroteHistory)
                    {
                        if (existed) WriteText(historyPath, priorJson);
                        else File.Delete(historyPath);
                    }
                    throw;
                }
                planFile = null;
                planChanges = null;
                ClearActivePreviewLocked();
            }
        }

        internal static bool NeedsPreviewQuote(string root, string key, Map source)
        {
            var plan = Str(source, "selectedPlan");
            if (String.IsNullOrEmpty(plan)) return false;
            lock (ReferenceGate)
                return activeReference != null &&
                    activeDirectory == Path.Combine(root, "account-calibration", AccountHash(key), plan) &&
                    CanUpgradeQuote(activeReference, source);
        }

        private static readonly HashSet<string> VolatileFeedFields = new HashSet<string>(
            new[] { "lastAttemptAt", "lastSuccessAt", "nextCheckAt", "referenceErrorCode", "referenceCheckFailed" },
            StringComparer.Ordinal);

        private static object CanonicalValue(object value, bool stripFeedStatus = false)
        {
            if (value == null) return null;
            if (value is decimal) return Convert.ToDouble((decimal)value, CultureInfo.InvariantCulture);
            if (value is float) return Convert.ToDouble((float)value, CultureInfo.InvariantCulture);
            var map = value as Map;
            if (map != null)
            {
                var ordered = new List<object>();
                foreach (var key in map.Keys.OrderBy(k => k, StringComparer.Ordinal))
                {
                    if (stripFeedStatus && VolatileFeedFields.Contains(key)) continue;
                    var child = map[key];
                    if (key == "suspect")
                    {
                        var names = ArrayField(map, "suspect").OfType<string>().OrderBy(s => s, StringComparer.Ordinal).ToArray();
                        ordered.Add(new object[] { key, names });
                        continue;
                    }
                    ordered.Add(new object[] { key, CanonicalValue(child, stripFeedStatus: key == "previousQuote") });
                }
                return ordered.ToArray();
            }
            var array = value as object[];
            if (array != null) return array.Select(item => CanonicalValue(item)).ToArray();
            var list = value as System.Collections.IEnumerable;
            if (list != null && !(value is string))
                return list.Cast<object>().Select(item => CanonicalValue(item)).ToArray();
            return value;
        }

        private static Map CanonicalPreviewBook(RollingBook previewBook, long cycleStart, long reset, bool isPrior = false)
        {
            if (previewBook == null) return null;
            var forecasts = (previewBook.Forecasts ?? new List<Forecast>())
                .Where(f => f != null && SameCycle(f, cycleStart, reset))
                .OrderBy(f => f.Model ?? "", StringComparer.Ordinal)
                .ThenBy(f => f.Day)
                .ThenBy(f => f.Start)
                .ThenBy(f => f.Reset)
                .ThenBy(f => f.At)
                .Select(f => new Map {
                    { "day", f.Day }, { "days", f.Days }, { "start", f.Start }, { "reset", f.Reset },
                    { "at", f.Start == 0 ? f.At : 0L },
                    { "model", f.Model }, { "points", f.Points }, { "weekly", f.Weekly },
                    { "recent", f.Recent }, { "history", f.History }, { "dial", f.Dial },
                    { "rw", f.RecentWeight }, { "hw", f.HistoryWeight }, { "dw", f.DialWeight }
                }).ToArray();
            var overrides = new SortedDictionary<string, bool>(StringComparer.Ordinal);
            if (previewBook.QuoteOverrides != null)
                foreach (var kv in previewBook.QuoteOverrides) overrides[kv.Key] = kv.Value;
            var map = new Map {
                { "zone", isPrior && forecasts.Length == 0 && overrides.Count == 0 ? null : previewBook.Zone },
                { "quoteDay", overrides.Count == 0 ? 0 : previewBook.QuoteDay },
                { "quoteOverrides", overrides.Select(kv => new object[] { kv.Key, kv.Value }).ToArray() },
                { "forecasts", forecasts }
            };
            if (!isPrior && previewBook.Prior != null)
                map["prior"] = CanonicalPreviewBook(previewBook.Prior, cycleStart, reset, isPrior: true);
            return map;
        }

        private static string PreviewFingerprint(string dir, DateTimeOffset start, long reset,
            HashSet<string> suspect, RollingBook previewBook, Map reference,long[][] windows)
        {
            if (reference == null) return null;
            var cycleStart = start.ToUnixTimeSeconds();
            return Json.Serialize(new Map {
                { "dir", dir },
                { "start", start.UtcTicks },
                { "windows", windows },
                { "reset", reset },
                { "suspect", suspect == null ? new string[0] : suspect.OrderBy(s => s, StringComparer.Ordinal).ToArray() },
                { "reference", CanonicalValue(reference, stripFeedStatus: true) },
                { "book", CanonicalPreviewBook(previewBook, cycleStart, reset) }
            });
        }

        private static RollingBook CompactPreviewBook(RollingBook stored, string zone, long cycleStart, long reset)
        {
            if (stored == null || stored.Zone != zone) return new RollingBook { Zone = zone };
            bool sameCycle = Math.Abs(stored.CycleStart - cycleStart) <= 1 && Math.Abs(stored.CycleReset - reset) <= 1;
            return new RollingBook {
                Zone = zone,
                Forecasts = stored.Forecasts != null ? new List<Forecast>(stored.Forecasts) : new List<Forecast>(),
                QuoteDay = sameCycle ? stored.QuoteDay : 0,
                QuoteOverrides = sameCycle && stored.QuoteOverrides != null
                    ? new Dictionary<string, bool>(stored.QuoteOverrides) : new Dictionary<string, bool>()
            };
        }

        // Read-only preload of an existing active-cycle baseline after account/plan confirmation.
        // Never writes to disk, never creates a new cycle pin, and never overwrites a newer Worker update.
        public static bool PreloadActivePreview(string root, string key, string selectedPlan, DateTimeOffset now,
            Func<bool> active = null, double? officialResetAt = null)
        {
            if (String.IsNullOrEmpty(root) || String.IsNullOrEmpty(key) ||
                !Regex.IsMatch(selectedPlan ?? "", @"\A(?:plus|pro100|pro200|pro500)\z")) return false;
            if (active != null && !active()) return false;
            try
            {
                var dir = Path.Combine(root, "account-calibration", AccountHash(key), selectedPlan);
                long epoch;
                bool resetDiffers = false;
                lock (ReferenceGate)
                {
                    if (active != null && !active()) return false;
                    if (activeReference != null && activeDirectory == dir &&
                        (activeBook == null || activeBook.Zone == null || activeBook.Zone == TimeZoneInfo.Local.Id) &&
                        now.UtcTicks >= activeStart.UtcTicks && now.ToUnixTimeSeconds() < activeReset)
                    {
                        if (!officialResetAt.HasValue || Math.Abs(officialResetAt.Value - activeReset) <= 1)
                            return false;
                        resetDiffers = true;
                    }
                    epoch = Interlocked.Read(ref calibrationEpoch);
                }
                var view = new PeerView(root, key);
                if (view.Error != null) return false;
                if (active != null && !active()) return false;
                var timeline = view.History(root,key,now,now);
                var current = timeline.Current(officialResetAt);
                if (current == null) return false;
                var from = DateTimeOffset.Parse(Str(current, "startAt"), CultureInfo.InvariantCulture);
                long reset = Convert.ToInt64(current["resetAt"]);
                if (now.ToUnixTimeSeconds() >= reset || from.ToUnixTimeSeconds() >= reset) return false;
                // A disagreeing live deadline cannot by itself establish a new
                // week. A lone cached reading cannot validate the old price either.
                bool disputed = officialResetAt.HasValue && Math.Abs(officialResetAt.Value - reset) > 1;
                var history = timeline.Measure(from,now,disputed);
                bool supported = history["historyError"]==null && !(bool)history["clockChanged"] && !(bool)history["crossReset"] &&
                    (!disputed || history["usedPercent"] != null);
                if (resetDiffers)
                {
                    lock (ReferenceGate)
                    {
                        if (active != null && !active()) return false;
                        if (supported && activeReference != null && activeDirectory == dir &&
                            Math.Abs(activeReset - reset) <= 1 &&
                            Math.Abs(activeStart.ToUnixTimeSeconds() - from.ToUnixTimeSeconds()) <= 1 &&
                            now.UtcTicks >= activeStart.UtcTicks && now.ToUnixTimeSeconds() < activeReset)
                            return false;
                        if (Interlocked.Read(ref calibrationEpoch) != epoch) return false;
                        ClearActivePreviewLocked();
                        epoch = Interlocked.Read(ref calibrationEpoch);
                    }
                }
                if (!supported) return false;
                var kind = Str(current, "kind");
                var identity = kind == "weekly" ? reset : from.ToUnixTimeSeconds();
                var path=CyclePin(dir,kind,identity);
                if (!File.Exists(path)) return false;
                var saved = Json.DeserializeObject(File.ReadAllText(path, Utf8)) as Map;
                if (saved == null || !saved.ContainsKey("reset") || Math.Abs(Count(saved["reset"]) - reset) > 1) return false;
                var original = Field(saved, "reference") as Map;
                if (original == null || Str(original, "selectedPlan") != selectedPlan) return false;
                var previousQuote = Field(original, "previousQuote") as Map;
                if (previousQuote != null && !original.ContainsKey("quoteDay")) return false;
                var zone = TimeZoneInfo.Local.Id;
                var cycleStart = from.ToUnixTimeSeconds();
                var legacyPath = Path.Combine(dir, "rolling-legacy-v1.json");
                var rollingPath = Str(original, "referenceKind") == "legacy20x" && Field(original, "provisional") == null
                    ? legacyPath : Path.Combine(dir, "rolling-v1.json");
                var stored = File.Exists(rollingPath) ? Json.Deserialize<RollingBook>(File.ReadAllText(rollingPath, Utf8)) : null;
                var loaded = CompactPreviewBook(stored, zone, cycleStart, reset);
                if (previousQuote != null && Field(previousQuote, "provisional") == null)
                {
                    var archived = File.Exists(legacyPath) ? Json.Deserialize<RollingBook>(File.ReadAllText(legacyPath, Utf8)) : null;
                    loaded.Prior = CompactPreviewBook(archived, zone, cycleStart, reset);
                }
                bool recheck = !Object.Equals(Field(saved, "evidenceVersion"), 2);
                var suspect = recheck ? new HashSet<string>() : new HashSet<string>(ArrayField(saved, "suspect").Cast<string>());
                lock (ReferenceGate)
                {
                    if (active != null && !active()) return false;
                    if (Interlocked.Read(ref calibrationEpoch) != epoch) return false;
                    activeDirectory = dir;
                    activeStart = from;
                    activeReset = reset;
                    activeSuspect = suspect;
                    activeBook = loaded;
                    activeReference = original;
                    activePreviewWindows=timeline.PreviewWindows();
                    activePreviewFingerprint = PreviewFingerprint(dir, from, reset, suspect, loaded, original,activePreviewWindows);
                    Interlocked.Increment(ref calibrationEpoch);
                    Interlocked.Increment(ref workerRevision);
                    return true;
                }
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                e is InvalidDataException || e is InvalidOperationException || e is FormatException || e is InvalidCastException ||
                e is KeyNotFoundException || e is OverflowException)
            {
                LogStartup("preview-preload-unavailable", 0, e);
                return false;
            }
        }

        // Hover and turn previews do not open history or create a new reference.
        public static Map PreviewReference(string root, string key, Map source, long from, long through)
        {
            var account=AccountHash(key);
            Map cfg;
            try { cfg=Config(root,account); }
            catch (SyncError) { return new Map(source) { ["basis"] = "unverified" }; }
            var shared=cfg==null ? null : VerifiedRates(cfg,Cache(CachePath(root,account),cfg),account);
            lock (ReferenceGate)
            {
                if (activeReference != null && activeDirectory == Path.Combine(root,"account-calibration",AccountHash(key),Str(source,"selectedPlan") ?? "") &&
                    (activeBook == null || activeBook.Zone == null || activeBook.Zone == TimeZoneInfo.Local.Id) &&
                    from >= activeStart.UtcTicks && through < Epoch.UtcTicks + activeReset*TimeSpan.TicksPerSecond &&
                    (activePreviewWindows==null || activePreviewWindows.Any(w=>w[0]<=from && through<w[1])))
                {
                    var when=new DateTimeOffset(from,TimeSpan.Zero);
                    var quote=activeBook==null ? activeReference :
                        RollingSelection(activeBook,activeReference,activeSuspect,when,activeStart.ToUnixTimeSeconds(),activeReset);
                    if (!MatchesCycle(shared,Str(source,"selectedPlan"),activeStart,activeReset)) shared=null;
                    var restrictions=RateWindows(shared);
                    if (restrictions!=null && !restrictions.Any(w=>w.Item1<=from && through<w.Item2))
                        return new Map(source) { ["basis"]="unverified" };
                    return TeamReference(shared,DisplayQuote(cfg,activeReference,quote,source,when,activeSuspect),when,activeReset);
                }
                return new Map(source) { ["basis"] = "unverified" };
            }
        }

        // One immutable peer snapshot per panel calculation. Presence-only heartbeats
        // do not change the revision and never force a history read.
        public sealed class PeerView
        {
            private RecentUsage.Timeline history;
            public long[][] PreviewWindows { get { return history?.PreviewWindows(); } }
            public RecentUsage.Timeline History(string root,string key,DateTimeOffset from,DateTimeOffset now)
            {
                if (history==null || !history.Covers(from,now))
                    history=new RecentUsage.Timeline(root,key,from,now,Samples);
                return history;
            }
            public Map MeasureMembers(string root,string key,DateTimeOffset start,DateTimeOffset end)
            {
                return history==null ? RecentUsage.Read(root,key,start,end,Samples) : history.Measure(start,end,true);
            }
            public readonly Map ConfigData, CacheData;
            public readonly string Revision;
            private readonly string coverageRevision;
            public readonly Map[] Members;
            public readonly Map TeamRates;
            public readonly object[][] Samples;
            public readonly bool Complete;
            public readonly string Error;

            public PeerView(string root, string key)
            {
                try
                {
                    var account = AccountHash(key);
                    AccountHashForView=account;
                    ConfigData = Config(root,account);
                    var enabled = Object.Equals(Field(ConfigData,"enabled"),true);
                    // Pausing sharing does not invalidate this device's saved history.
                    CacheData = ConfigData==null ? null : Cache(CachePath(root,account),ConfigData);
                    Members = enabled ? Peers(CacheData).ToArray() : new Map[0];
                    TeamRates=VerifiedRates(ConfigData,CacheData,account);
                    Samples = Members.SelectMany(p=>ArrayField(p,"accountSamples")).Cast<object[]>().ToArray();
                    var presence=Field(CacheData,"presence") as Map;
                    Complete = ConfigData == null || enabled && Str(CacheData,"lastError") == null &&
                        !CacheData.ContainsKey("uploadPending") && Str(CacheData,"lastSyncAt") != null &&
                        !MissingMembers(CacheData,Str(ConfigData,"memberId")).Any() &&
                        !Members.Any(p=>Str(Field(presence,Str(p,"memberId")) as Map,"syncError")!=null);
                    coverageRevision = CoverageRevision(CacheData,Members);
                    Revision = Str(ConfigData,"groupId") + "/" + Str(ConfigData,"memberId") + "/" + enabled + "/" +
                        Str(CacheData,"etag") + "/" + Complete + "/" + Members.Select(Coverage).DefaultIfEmpty().Min() +
                        "/" + coverageRevision + "/" + EstimateMode(ConfigData,DateTimeOffset.UtcNow);
                }
                catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                    e is InvalidOperationException || e is InvalidCastException || e is InvalidDataException ||
                    e is FormatException || e is OverflowException || e is KeyNotFoundException || e is SyncError)
                {
                    LogStartup("usage-peer-cache-unavailable",0,e);
                    Members = new Map[0];
                    Samples = new object[0][];
                    Complete = false;
                    Revision = Error = e is SyncError ? ((SyncError)e).Code : "SYNC_CACHE_UNAVAILABLE";
                }
            }

            // A newer scan receipt for identical data can extend coverage safely.
            // Presence and the owner's display choice alone do not change a fit.
            internal bool CanCommitAgainst(PeerView latest)
            {
                if (latest.Error != null || Complete != latest.Complete || coverageRevision != latest.coverageRevision ||
                    Members.Length != latest.Members.Length || Str(ConfigData,"role") != Str(latest.ConfigData,"role") ||
                    Str(ConfigData,"groupId") != Str(latest.ConfigData,"groupId") ||
                    Str(ConfigData,"memberId") != Str(latest.ConfigData,"memberId") ||
                    !Object.Equals(Field(ConfigData,"enabled"),Field(latest.ConfigData,"enabled"))) return false;
                for (int i=0; i<Members.Length; i++)
                {
                    var before=Members[i];
                    var after=latest.Members[i];
                    if (Str(before,"memberId") != Str(after,"memberId") || Coverage(after)<Coverage(before)) return false;
                    if (Str(before,"scanBinding")==null && (Str(CacheData,"etag")!=Str(latest.CacheData,"etag") ||
                        !Object.Equals(Field(before,"updatedAt"),Field(after,"updatedAt")))) return false;
                }
                return true;
            }

            // Only the selected interval can require historical rows. Presence
            // checks and ordinary live queries never need to open the envelope.
            public LocalUsage.RetainedUsage Retained(long first,long end)
            {
                var selected=new LocalUsage.RetainedUsage();
                // A moved entry can link two slots on different days. Check
                // both sides before accepting additional events from either.
                foreach (var raw in ArrayField(CacheData,"heldSlots")) selected.Slots.Add(Count(raw));
                if (!selected.Slots.Any(s=>Epoch.AddSeconds(s).UtcTicks<end && Epoch.AddSeconds(s+300).UtcTicks>first)) return null;
                selected.Checkpoint=Str(CacheData,"eventCheckpoint");
                var snapshot=Decrypt(Str(CacheData,"ownBlob"),Un64(Secret(ConfigData,"groupKey")),
                    Str(ConfigData,"groupId"),Str(ConfigData,"memberId"),AccountHashForView);
                var names=ArrayField(snapshot,"models");
                var phases=Str(CacheData,"ownPhases");
                int index=0;
                foreach (object[] r in ArrayField(snapshot,"buckets"))
                {
                    if (selected.Slots.Contains(Count(r[0])))
                        selected.Rows.Add(Tuple.Create((string)names[Count(r[1])],r.Select(Count).ToArray(),
                            phases==null ? 2 : phases[index]-'0'));
                    index++;
                }
                return selected;
            }
            private readonly string AccountHashForView;

            public void AddEvidence(LocalUsage.Billing billing, DateTimeOffset from, DateTimeOffset to)
            {
                foreach (var peer in Members.Where(AccountScopedSnapshot))
                    foreach (object[] pair in ArrayField(peer, "paidRanges"))
                        billing.ObservePaid(Count(pair[0]),Count(pair[1]),Count(pair[0])<Count(Field(peer,"clockFrom") ?? 0));
                foreach (var row in Samples)
                {
                    var at = DateTimeOffset.FromUnixTimeSeconds(Count(row[0]));
                    if (at >= from && at <= to && (history==null || !history.IsWireCopy(at.UtcTicks)))
                        billing.ObservePeer(at,Convert.ToDouble(row[1]),Convert.ToDouble(row[2]));
                }
            }
        }

        public static Map LoadBilling(string root, string key, PeerView view, LocalUsage.Billing billing,
            DateTimeOffset from, DateTimeOffset to, DateTimeOffset now)
        {
            // Keep account measurements scoped to the request. Phase inference also needs
            // surrounding observations (including a later reversal of a temporary hold).
            var timeline=view.History(root,key,from,now);
            var selected = timeline.Measure(from,to,observeBoundary:billing.ObserveBoundary);
            billing.ClockChanged = (bool)selected["clockChanged"];
            if (billing.ClockChanged || selected["historyError"]!=null) billing.PriceError="history_unavailable";
            if (billing.ClockChanged) return selected;
            var left = from.AddDays(-1);
            if (billing.ClockBoundary > left.UtcTicks) left = new DateTimeOffset(billing.ClockBoundary,TimeSpan.Zero);
            var right = to.AddDays(1) < now ? to.AddDays(1) : now;
            var context = timeline.Measure(left,right,observe:billing.Observe,observeLimit:billing.ObserveLimit);
            if ((bool)context["clockChanged"] || context["historyError"] != null)
            {
                left = from;
                right = to;
                billing.Points.Clear();
                timeline.Measure(left,right,observe:billing.Observe,observeLimit:billing.ObserveLimit);
            }
            billing.ContextStart = left;
            billing.ContextEnd = right;
            billing.WeekDecisions=timeline.Decisions(left,right);
            view.AddEvidence(billing,left,right);
            return selected;
        }

        public static Map IntervalReference(string root, string logs, string key, Map source, PeerView view,
            DateTimeOffset start, DateTimeOffset end, DateTimeOffset now, Map cycle = null, LocalUsage.Billing selection = null, bool crossReset = false)
        {
            var fallback = new Map(source) { ["basis"] = "unverified" };
            if (selection!=null) selection.ResolvedPrices=true;
            if (Str(source,"selectedPlan") == null || view.Error != null)
            {
                if (selection!=null) selection.PriceError="quote_missing";
                return fallback;
            }
            try
            {
                var timeline=view.History(root,key,start,now);
                var current = timeline.Current();
                var reference=ActiveInterval(root,logs,key,source,view,start,end,now,cycle,selection,crossReset,timeline,current,fallback);
                if (selection==null || start>=end) return reference;
                // Pricing a historical interval must not change the active preview, fit
                // a new forecast, or let one cycle's rate cover the whole selection.
                var portions=timeline.Prices(start,end);
                foreach (var p in portions)
                    selection.ConfirmedPeriods.Add(Tuple.Create(p.From.UtcTicks,p.Until.UtcTicks));
                lock (ReferenceGate)
                    return PriceInterval(root,key,source,view,start,end,now,current,selection,portions,reference,fallback);
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                e is InvalidDataException || e is InvalidOperationException || e is FormatException || e is InvalidCastException ||
                e is KeyNotFoundException || e is OverflowException)
            {
                if (selection!=null)
                {
                    selection.PlanWindows.Clear();
                    selection.PriceError="history_unavailable";
                }
                LogStartup("account-calibration-unavailable",0,e);
                return fallback;
            }
        }

        private static Map ActiveInterval(string root, string logs, string key, Map source, PeerView view,
            DateTimeOffset start, DateTimeOffset end, DateTimeOffset now, Map cycle, LocalUsage.Billing selection,
            bool crossReset, RecentUsage.Timeline timeline, Map current, Map fallback)
        {
            if (current==null) return fallback;
            var first = DateTimeOffset.Parse(Str(current,"startAt"),CultureInfo.InvariantCulture);
            // Each member must qualify independently, including when this device was idle.
            bool planOnly = start < first && end > first && selection != null;
            if (crossReset && !planOnly) return fallback;
            if (end <= first)
            {
                if (selection!=null) return fallback;
                var historical = cycle ?? RecentUsage.CurrentCycle(root,key,end,null,view.Samples);
                if (historical == null) return fallback;
                return ApplyCycle(root,key,source,historical,start,end,DateTimeOffset.MaxValue,
                    new List<LocalUsage.WeeklyLogSample>(),new LocalUsage.Billing(),null,view.Members,false,view:view,selection:selection);
            }
            if (cycle != null && Math.Abs(Convert.ToDouble(cycle["resetAt"])-Convert.ToDouble(current["resetAt"])) > 1) return fallback;
            var billing = new LocalUsage.Billing();
            var history = timeline.Measure(first,now,observe:billing.Observe,observeLimit:billing.ObserveLimit,
                observeGap:billing.SegmentStarts.Add);
            if ((bool)history["clockChanged"] || history["historyError"]!=null)
            {
                if (selection!=null) selection.PriceError="history_unavailable";
                return fallback;
            }
            if ((bool)history["crossReset"]) return fallback;
            billing.WeekDecisions=timeline.Decisions(first,now);
            var official=billing.Points.Where(p=>billing.WeekDecisions.TryGetValue(p.UtcTicks,out var state) &&
                (state.Status==WeeklySampleStatus.Confirmed || state.Status==WeeklySampleStatus.ResolvedDrift)).ToList();
            view.AddEvidence(billing,first,now);
            var partialDays = CalibrationGaps(view.CacheData);
            var rows = LocalUsage.CalibrationRows(logs,key,first,now,billing,partialDays,SelfKey(view.ConfigData));
            var points = billing.Points;
            billing.Resolve(first,now);
            var complete = view.Complete && history["historyError"] == null &&
                Str(history,"status") != "counter_decreased";
            var reference = ApplyCycle(root,key,source,current,planOnly ? first : start,end,now,points,billing,rows,view.Members,complete,partialDays,official,logs,view,selection);
            if (!planOnly) return reference;
            selection.PlanReferenceStart = first.UtcTicks;
            bool localEligible = selection.FirstIncluded >= first.UtcTicks && selection.FirstIncluded <= end.UtcTicks;
            selection.Summary[localEligible ? "planReference" : "groupPlanReference"] = reference;
            return fallback;
        }
    }
}
