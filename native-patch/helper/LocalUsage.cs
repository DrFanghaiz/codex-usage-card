using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        private const byte TierDefault = 0;
        private const byte TierFast = 1;
        private const byte TierUltrafast = 2;
        private static byte ParseTier(string raw)
        {
            if (String.IsNullOrEmpty(raw)) return TierDefault;
            switch (raw.Trim().ToLowerInvariant())
            {
                case "fast":
                case "priority":
                    return TierFast;
                case "ultrafast":
                    return TierUltrafast;
                default:
                    return TierDefault;
            }
        }
        private static string TierName(byte tier)
        {
            return tier == TierFast ? "fast" : tier == TierUltrafast ? "ultrafast" : "default";
        }
        private struct TierChange { public long UtcTicks; public byte Tier; }
        private sealed class Counts
        {
            public long Input, Cached, Written, Output;
            public bool WriteKnown = true;
            public long Total { get { return checked(Input + Output); } }
            public static Counts Parse(object raw)
            {
                var value = raw as Dictionary<string, object>;
                if (value == null) return null;
                var result = new Counts();
                if (!Counter(value, "input_tokens", out result.Input) || !Counter(value, "cached_input_tokens", out result.Cached) ||
                    !Counter(value, "output_tokens", out result.Output) || result.Cached > result.Input ||
                    result.Input > 9007199254740991L - result.Output) return null;
                result.WriteKnown = value.ContainsKey("cache_write_input_tokens");
                if (result.WriteKnown && (!Counter(value, "cache_write_input_tokens", out result.Written) || result.Written > result.Input - result.Cached)) return null;
                return result;
            }
            private static bool Counter(Dictionary<string, object> value, string key, out long number)
            {
                number = 0;
                object raw;
                if (!value.TryGetValue(key, out raw) || !(raw is int || raw is long || raw is decimal || raw is double)) return false;
                if (raw is int) { number = (int)raw; return number >= 0; }
                if (raw is long) { number = (long)raw; return number >= 0 && number <= 9007199254740991L; }
                return Int64.TryParse(Convert.ToString(raw, CultureInfo.InvariantCulture), NumberStyles.None, CultureInfo.InvariantCulture, out number) &&
                    number >= 0 && number <= 9007199254740991L;
            }
            public static string Fingerprint(object raw, Counts parsed)
            {
                if (parsed == null) return null;
                var data = (Dictionary<string, object>)raw;
                long reported, reasoning;
                if (!Counter(data, "total_tokens", out reported) || reported != parsed.Total ||
                    !Counter(data, "reasoning_output_tokens", out reasoning) || reasoning > parsed.Output) return null;
                return parsed.Key + "/" + (parsed.WriteKnown ? parsed.Written.ToString(CultureInfo.InvariantCulture) : "-") +
                    "/" + reasoning.ToString(CultureInfo.InvariantCulture) + "/" + reported.ToString(CultureInfo.InvariantCulture) + "/";
            }
            public bool SameTokens(Counts other)
            {
                return Input == other.Input && Cached == other.Cached && Output == other.Output;
            }
            public string Key { get { return Input + "/" + Cached + "/" + Output; } }
        }
        private sealed class Entry
        {
            public DateTimeOffset At;
            public string Model, Key, RootTurn, Thread, LastKey;
            public Counts Usage;
            public bool HasBaseline;
            public byte ServiceTier;
            public long TierAtTicks;

            public Entry WithDetailsFrom(Entry other)
            {
                if (!Usage.SameTokens(other.Usage)) return this;
                var model = Model == "unknown" ? other.Model : Model;
                var usage = !Usage.WriteKnown && other.Usage.WriteKnown ? other.Usage : Usage;
                var tier = TierAtTicks == 0 && other.TierAtTicks != 0 ? other.ServiceTier : ServiceTier;
                var tierAt = TierAtTicks == 0 && other.TierAtTicks != 0 ? other.TierAtTicks : TierAtTicks;
                if (model == Model && usage == Usage && tier == ServiceTier && tierAt == TierAtTicks) return this;
                var copy = (Entry)MemberwiseClone();
                copy.Model = model;
                copy.Usage = usage;
                copy.ServiceTier = tier;
                copy.TierAtTicks = tierAt;
                return copy;
            }
            public Entry WithTier(byte tier, long tierAtTicks)
            {
                if (ServiceTier == tier && TierAtTicks == tierAtTicks) return this;
                var copy = (Entry)MemberwiseClone();
                copy.ServiceTier = tier;
                copy.TierAtTicks = tierAtTicks;
                return copy;
            }
        }
        private sealed class Snapshot
        {
            public string Session, Thread, Parent, Key, EventKey, HistoryKey, Fingerprint;
            public DateTimeOffset At;
            public bool Startup, ConfirmedConsumption;
        }
        private sealed class Issue
        {
            public DateTime? Day;
            public string Code, Key, Session, BaselineKey, RootTurn;
            public DateTimeOffset At;
            public long? Missing;
            public bool Before, AffectsTotals = true, NeedsBaseline;
            public int Line;
        }
        private sealed class Log
        {
            public long Offset, Length;
            // Last encoded sizes are allocation hints only. They are not part of the index schema.
            public int FrameLength, StringCount;
            public bool AnchorHashed, Updating, IndexDirty;
            public byte[] Anchor;
            public DateTime Written, Created;
            public string Model = "unknown", Provider, Session, Thread, Parent, FileKey, FileId, RootTurn, AccountKey, CurrentTurn;
            public int HistoryStart;
            public bool Subagent, SeenCounts, NewRequestSeen, CompleteTokenTail, InTurn, TurnSawToken;
            public byte PendingTier, ActiveTier;
            public long PendingTierTicks, ActiveTierTicks;
            public DateTimeOffset? MetadataAt;
            public Counts Previous;
            public Entry PendingRecord;
            public int RecordLine;
            public bool Compacted;
            public int Line;
            public Issue Tail;
            public List<WeeklyLogSample> WeeklySamples;
            public List<TierChange> TierChanges;
            public readonly List<Entry> Entries = new List<Entry>();
            public readonly List<Issue> Issues = new List<Issue>();
            public readonly List<Snapshot> Snapshots = new List<Snapshot>();
            public readonly List<TurnRecord> TurnRecords = new List<TurnRecord>();
            public readonly List<Issue> TurnIssues = new List<Issue>();
            public readonly HashSet<string> StartedTurns = new HashSet<string>();
            public readonly HashSet<string> CompletedTurns = new HashSet<string>();
            public readonly HashSet<string> AbortedTurns = new HashSet<string>();
            public readonly Dictionary<string, TurnActivity> TurnActivities = new Dictionary<string, TurnActivity>();
        }
        // ShortReset encodes the 5h deadline: positive when capped, negative when available, zero when absent.
        // Missing weekly readings and missing credit balances use NaN internally and never reach JSON.
        public struct WeeklyLogSample { public long UtcTicks; public double Used, Reset, ShortReset, Balance; public bool PeerOnly; }
        public static long[][] PaidRanges(string accountKey, DateTimeOffset now, Billing billing = null)
        {
            if (String.IsNullOrEmpty(accountKey)) return new long[0][];
            var first = now.AddDays(-14);
            if (billing == null) billing = new Billing();
            if (billing.ClockBoundary > first.UtcTicks) first = new DateTimeOffset(billing.ClockBoundary, TimeSpan.Zero);
            lock (Gate)
            {
                if (LocalOnly) return new long[0][];
                foreach (var log in Logs.Values)
                {
                    if (log.AccountKey != accountKey || log.WeeklySamples == null) continue;
                    foreach (var point in log.WeeklySamples)
                        if (point.UtcTicks >= first.UtcTicks && point.UtcTicks <= now.UtcTicks) billing.Points.Add(point);
                }
            }
            if (!billing.Points.Any(p => p.Used >= 100 || p.ShortReset > 0)) return new long[0][];
            billing.Resolve(first, now);
            return billing.ConfirmedRanges();
        }
        // One time line per account and selected interval. Only the compact ranges survive a panel refresh.
        public sealed class Billing
        {
            public Action<DateTimeOffset, DateTimeOffset> LoadHistory;
            public Action<List<WeeklyLogSample>> OnReadings { get; set; }
            public DateTimeOffset? ContextStart { get; set; }
            public DateTimeOffset? ContextEnd { get; set; }
            public List<WeeklyLogSample> Points = new List<WeeklyLogSample>();
            public readonly Dictionary<string, object> Summary = new Dictionary<string, object>();
            public bool ClockChanged { get; set; }
            private sealed class Span { public long First, Last; public int Kind; }
            private readonly List<Span> spans = new List<Span>();

            private readonly List<Span> reported = new List<Span>();
            private readonly Dictionary<long, bool> limits = new Dictionary<long, bool>();
            private const long MaxGap = 2 * 300 * TimeSpan.TicksPerSecond;

            public long ClockBoundary { get; private set; }
            public void ObserveBoundary(long utcTicks) { ClockBoundary = utcTicks; }
            public void ObserveLimit(DateTimeOffset at, bool reached) { limits[at.UtcTicks] = reached; }

            public void ObservePaid(long startSeconds, long endSeconds)
            {
                if (endSeconds <= startSeconds) return;
                reported.Add(new Span { First = DateTimeOffset.FromUnixTimeSeconds(startSeconds).UtcTicks,
                    Last = DateTimeOffset.FromUnixTimeSeconds(endSeconds).UtcTicks, Kind = 1 });
            }

            public long[][] ConfirmedRanges()
            {
                // Round both endpoints inward. Only supported timestamps leave the device.
                var result = new List<long[]>();
                for (int i = spans.Count - 1; i >= 0 && result.Count < 2000; i--)
                {
                    var span = spans[i];
                    if (span.Kind != 1) continue;
                    long first = new DateTimeOffset(span.First, TimeSpan.Zero).ToUnixTimeSeconds();
                    if (span.First % TimeSpan.TicksPerSecond != 0) first++;
                    long last = new DateTimeOffset(span.Last, TimeSpan.Zero).ToUnixTimeSeconds();
                    if (last > first) result.Add(new[] { first, last });
                }
                result.Reverse();
                return result.ToArray();
            }

            private void MergePaid(DateTimeOffset start, DateTimeOffset end, List<long> barriers)
            {
                // Do not allow a peer span to bridge local evidence of an available window,
                // a reset, a balance increase, or inconsistent observations.
                var accepted = new List<Span>();
                foreach (var range in reported)
                {
                    range.First = Math.Max(range.First, start.UtcTicks);
                    range.Last = Math.Min(range.Last, end.UtcTicks);
                    if (range.First >= range.Last || Phase(range.First, range.First) == 0) continue;
                    int pos = barriers.BinarySearch(range.First);
                    if (pos >= 0 || (~pos < barriers.Count && barriers[~pos] <= range.Last)) continue;
                    accepted.Add(range);
                }
                reported.Clear();
                if (accepted.Count == 0) return;
                spans.AddRange(accepted);
                spans.Sort((a,b) => a.First.CompareTo(b.First));
                int n = 0;
                for (int i = 0; i < spans.Count; i++)
                {
                    var range = spans[i];
                    if (n > 0 && range.Kind == 1 && spans[n-1].Kind == 1 && range.First <= spans[n-1].Last)
                        spans[n-1].Last = Math.Max(spans[n-1].Last, range.Last);
                    else spans[n++] = range;
                }
                spans.RemoveRange(n, spans.Count - n);
            }

            public void Observe(DateTimeOffset at, double used, double reset, double shortReset)
            {
                if (reset <= at.ToUnixTimeSeconds()) return;
                Points.Add(new WeeklyLogSample { UtcTicks = at.UtcTicks, Used = used, Reset = reset,
                    ShortReset = shortReset, Balance = Double.NaN });
            }

            public void ObservePeer(DateTimeOffset at, double used, double reset)
            {
                if (reset <= at.ToUnixTimeSeconds()) return;
                Points.Add(new WeeklyLogSample { UtcTicks = at.UtcTicks, Used = used, Reset = reset,
                    PeerOnly = true, Balance = Double.NaN });
            }

            // 0 = included, 1 = estimated credits, 2 = unresolved. A peer bucket must fit in its entirety.
            public int Phase(long first, long last)
            {
                int lo = FirstOverlap(first);
                return lo < spans.Count && spans[lo].First <= first && last <= spans[lo].Last ? spans[lo].Kind : 2;
            }

            public readonly List<long> SegmentStarts = new List<long>();
            public readonly HashSet<long> WeeklyOnly = new HashSet<long>();
            public bool OverlapsPaid(long first, long last)
            {
                for (int i = FirstOverlap(first); i < spans.Count && spans[i].First <= last; i++)
                    if (spans[i].Kind == 1) return true;
                return false;
            }

            private int FirstOverlap(long first)
            {
                int lo = 0, hi = spans.Count;
                while (lo < hi)
                {
                    int mid = lo + (hi - lo) / 2;
                    if (spans[mid].Last < first) lo = mid + 1; else hi = mid;
                }
                return lo;
            }

            public void Resolve(DateTimeOffset start, DateTimeOffset end)
            {
                if (ClockChanged) { Points.Clear(); reported.Clear(); }
                else if (ClockBoundary > 0)
                {
                    Points.RemoveAll(p => p.UtcTicks < ClockBoundary);
                    reported.RemoveAll(r => r.First < ClockBoundary);
                }
                var barriers = new List<long>();
                Points.Sort((a,b) => a.UtcTicks.CompareTo(b.UtcTicks));
                long? first = null, last = null, stateAt = null;
                double opening = 0, closing = 0, previousBalance = 0, shortReset = 0, deadline = 0;
                double weekDeadline = 0, stateDeadline = 0;
                bool weekCapped = false;
                long stateTicks = 0;
                bool conflict = false;
                string state = "unknown";
                Span current = null;
                Span paid = null;
                double beforeDecline = Double.NaN;
                long lastBalance = 0;
                for (int i = 0; i < Points.Count; )
                {
                    var p = Points[i++];
                    bool mixed = false, balanceConflict = false;
                    while (i < Points.Count && Points[i].UtcTicks == p.UtcTicks)
                    {
                        var other = Points[i++];
                        p.PeerOnly &= other.PeerOnly;
                        if (other.Reset > 0)
                        {
                            if (p.Reset > 0 && ((p.Used >= 100) != (other.Used >= 100) || Math.Abs(p.Reset - other.Reset) > 1)) mixed = true;
                            p.Used = other.Used; p.Reset = other.Reset;
                        }
                        if (other.ShortReset != 0)
                        {
                            if (p.ShortReset * other.ShortReset < 0) mixed = true;
                            p.ShortReset = other.ShortReset;
                        }
                        if (!Double.IsNaN(other.Balance))
                        {
                            if (!Double.IsNaN(p.Balance) && p.Balance != other.Balance) balanceConflict = true;
                            p.Balance = other.Balance;
                        }
                    }
                    var at = new DateTimeOffset(p.UtcTicks, TimeSpan.Zero).ToUnixTimeSeconds();
                    var selected = p.UtcTicks >= start.UtcTicks && p.UtcTicks <= end.UtcTicks;
                    if (p.Reset > 0)
                    {
                        if (reported.Count > 0 && weekDeadline > 0 && weekDeadline <= at)
                            barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)weekDeadline).UtcTicks);
                        var weekChanged = weekDeadline > 0 && (weekDeadline <= at ||
                            Math.Abs(weekDeadline - p.Reset) > 1 || (weekCapped && p.Used < 100));
                        weekDeadline = p.Reset;
                        weekCapped = p.Used >= 100;
                        // Peers transmit no 5h availability. Keep the reading for calibration, but
                        // never extend an included span or veto a paid span with weekly headroom.
                        if (p.PeerOnly && !weekCapped)
                        {
                            if (!mixed && !weekChanged)
                            {
                                if (shortReset <= 0) WeeklyOnly.Add(p.UtcTicks);
                                continue;
                            }
                            mixed = true;
                        }
                    }
                    if (p.ShortReset != 0) shortReset = p.ShortReset;
                    if (balanceConflict) { conflict |= selected; p.Balance = Double.NaN; }
                    var capped = p.Used >= 100 || shortReset > at;
                    var until = p.Used >= 100 ? p.Reset : shortReset > at ? shortReset : p.Reset;
                    // A weekly-only peer cannot confirm that an expired 5h cap actually reset.
                    bool reached;
                    if (limits.TryGetValue(p.UtcTicks, out reached) && capped != reached) mixed = true;
                    var known = !mixed && (capped || (p.Reset > at && shortReset <= 0));
                    var kind = !known ? 2 : capped ? 1 : 0;
                    var reset = current != null && (deadline <= at || Math.Abs(deadline - until) > 1);
                    var changed = current == null || current.Kind != kind || reset || p.UtcTicks - current.Last > MaxGap;
                    var rising = lastBalance > 0 && p.Balance > previousBalance;
                    if (reported.Count > 0)
                    {
                        if (current != null && deadline > 0 && deadline <= at)
                            barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)deadline).UtcTicks);
                        if (kind != 1 || reset || rising || balanceConflict) barriers.Add(p.UtcTicks);
                    }
                    if (changed)
                    {
                        // A request reporting the first new reading may have straddled the change.
                        if (current != null && current.Kind == 0 && current.First <= current.Last) spans.Add(current);
                        current = new Span { First = p.UtcTicks + (current != null ? 1 : 0), Kind = kind };
                    }
                    current.Last = p.UtcTicks;
                    deadline = until;
                    // Require two distinct decreases while capped, and never charge the interval
                    // before the first decrease or extrapolate beyond the latest one.
                    if (paid != null && p.UtcTicks - Math.Max(paid.First, paid.Last) > MaxGap) paid = null;
                    // A temporary hold can also be released in full after several downward readings.
                    if (rising && !changed && paid != null && paid.Last > 0 && p.Balance == beforeDecline)
                        spans.RemoveAt(spans.Count - 1);
                    if (changed || rising || balanceConflict || p.UtcTicks - lastBalance > MaxGap)
                    {
                        paid = null;
                        lastBalance = 0;
                    }
                    if (!Double.IsNaN(p.Balance))
                    {
                        if (selected)
                        {
                            if (first == null) { first = at; opening = p.Balance; }
                            last = at; closing = p.Balance;
                        }
                        if (kind == 1 && lastBalance > 0 && p.Balance < previousBalance)
                        {
                            if (paid == null)
                            {
                                beforeDecline = previousBalance;
                                paid = new Span { First = p.UtcTicks, Kind = 1 };
                            }
                            else
                            {
                                if (paid.Last == 0) spans.Add(paid);
                                paid.Last = p.UtcTicks;
                            }
                        }
                        lastBalance = p.UtcTicks;
                        previousBalance = p.Balance;
                    }
                    if (selected)
                    {
                        state = kind == 0 ? "included" : kind == 2 ? "unknown" : "capped";
                        stateAt = at; stateTicks = p.UtcTicks; stateDeadline = deadline;
                    }
                }
                if (current != null && current.Kind == 0 && current.First <= current.Last) spans.Add(current);
                if (reported.Count > 0)
                {
                    var through = ContextEnd ?? end;
                    if (deadline > 0 && deadline <= through.ToUnixTimeSeconds())
                        barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)deadline).UtcTicks);
                    if (weekDeadline > 0 && weekDeadline <= through.ToUnixTimeSeconds())
                        barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)weekDeadline).UtcTicks);
                    barriers.Sort();
                    MergePaid(ContextStart ?? start, through, barriers);
                }
                limits.Clear();
                var paired = first.HasValue && last > first;
                Summary["firstAt"] = first;
                Summary["lastAt"] = last;
                Summary["balanceDrop"] = paired ? (double?)Math.Round(opening - closing, 6) : null;
                Summary["partial"] = !paired || conflict || first > start.ToUnixTimeSeconds() || last < end.ToUnixTimeSeconds();
                Summary["stateAt"] = stateAt;
                Summary["state"] = !stateAt.HasValue || stateDeadline <= end.ToUnixTimeSeconds() ||
                    end.UtcTicks - stateTicks > MaxGap ? "unknown" :
                    state == "capped" && Phase(stateTicks, stateTicks) == 1 ? "credits" : state;
                if (OnReadings != null) OnReadings(Points);
                OnReadings = null;
                Points = null;
                LoadHistory = null;
            }
        }
        private sealed class TurnRecord { public string Root, Thread, Response, Key; }
        private struct TurnActivity { public string Root; public bool Active; public DateTimeOffset? At; }
        // The promotion ends on a UTC five-minute boundary, so the same cutoff works
        // for local events and for peers' UTC buckets without changing the wire format.
        public struct PromoUltrafast
        {
            public static readonly long EndTicks = new DateTimeOffset(2027, 3, 1, 0, 0, 0, TimeSpan.Zero).UtcTicks;
            private long input, cached, output;
            public void Add(long inputTokens, long cachedTokens, long outputTokens)
            {
                checked { input += inputTokens; cached += cachedTokens; output += outputTokens; }
            }
            public void Attach(Dictionary<string, object> row, string model)
            {
                if (model == "gpt-6.2-astra" || model == "gpt-6.2-sol")
                    row["promoUltrafast"] = new Dictionary<string, object> {
                        { "inputTokens", input }, { "cachedInputTokens", cached }, { "outputTokens", output } };
            }
        }
        private sealed class ModelCounts
        {
            public readonly Counts Total = new Counts();
            public Counts[] ByTier;
            public PromoUltrafast Promo;
            public void Add(Counts usage, byte tier)
            {
                checked { Total.Input += usage.Input; Total.Cached += usage.Cached; Total.Written += usage.Written; Total.Output += usage.Output; }
                Total.WriteKnown &= usage.WriteKnown;
                if (tier > TierUltrafast) tier = TierDefault;
                if (ByTier == null) ByTier = new Counts[3];
                var bucket = ByTier[tier];
                if (bucket == null) ByTier[tier] = bucket = new Counts();
                checked { bucket.Input += usage.Input; bucket.Cached += usage.Cached; bucket.Written += usage.Written; bucket.Output += usage.Output; }
                bucket.WriteKnown &= usage.WriteKnown;
            }
        }
        private sealed class Bucket
        {
            private readonly SortedDictionary<string, ModelCounts> models = new SortedDictionary<string, ModelCounts>(StringComparer.Ordinal);
            private readonly SortedDictionary<string, Dictionary<string, object>> issues = new SortedDictionary<string, Dictionary<string, object>>(StringComparer.Ordinal);
            private int events;
            private bool partial;
            public void Add(Entry entry)
            {
                ModelCounts sum;
                if (!models.TryGetValue(entry.Model, out sum)) { sum = new ModelCounts(); models[entry.Model] = sum; }
                sum.Add(entry.Usage, entry.ServiceTier);
                if (entry.ServiceTier == TierUltrafast && entry.At.UtcTicks < PromoUltrafast.EndTicks)
                    sum.Promo.Add(entry.Usage.Input, entry.Usage.Cached, entry.Usage.Output);
                events++;
            }
            public void Add(Issue issue)
            {
                Dictionary<string, object> row;
                if (!issues.TryGetValue(issue.Code, out row))
                {
                    row = new Dictionary<string, object> { { "code", issue.Code }, { "count", 0 }, { "missingTokens", 0L },
                        { "affectsTotals", issue.AffectsTotals }, { "dateUnknown", false } };
                    issues.Add(issue.Code, row);
                }
                row["count"] = (int)row["count"] + 1;
                if (!issue.Missing.HasValue || issue.Before || !issue.Day.HasValue) row["missingTokens"] = null;
                else if (row["missingTokens"] != null) row["missingTokens"] = checked((long)row["missingTokens"] + issue.Missing.Value);
                row["dateUnknown"] = (bool)row["dateUnknown"] || !issue.Day.HasValue || issue.Before;
                partial |= issue.AffectsTotals;
            }
            private static Dictionary<string, object> CountsRow(Counts count)
            {
                return new Dictionary<string, object> { { "inputTokens", count.Input },
                    { "cachedInputTokens", count.Cached }, { "cacheWriteInputTokens", count.Written }, { "cacheWriteKnown", count.WriteKnown },
                    { "outputTokens", count.Output }, { "totalTokens", count.Total } };
            }
            public Dictionary<string, object> Payload()
            {
                var rows = new List<Dictionary<string, object>>();
                long grandTotal = 0;
                foreach (var model in models)
                {
                    var acc = model.Value;
                    var count = acc.Total;
                    checked { grandTotal += count.Total; }
                    if (grandTotal > 9007199254740991L) throw new InvalidDataException("Usage exceeds safe numeric range");
                    var row = CountsRow(count);
                    row["model"] = model.Key;
                    if (acc.ByTier != null && (acc.ByTier[TierFast] != null || acc.ByTier[TierUltrafast] != null))
                    {
                        var tiers = new Dictionary<string, object>();
                        for (byte t = 0; t < acc.ByTier.Length; t++)
                            if (acc.ByTier[t] != null) tiers[TierName(t)] = CountsRow(acc.ByTier[t]);
                        row["tiers"] = tiers;
                        if (acc.ByTier[TierUltrafast] != null) acc.Promo.Attach(row, model.Key);
                    }
                    rows.Add(row);
                }
                return new Dictionary<string, object> { { "models", rows }, { "eventCount", events }, { "partial", partial },
                    { "issues", new List<Dictionary<string, object>>(issues.Values) } };
            }
        }
        private static Bucket DayBucket(SortedDictionary<DateTime, Bucket> days, DateTime date)
        {
            Bucket bucket;
            if (!days.TryGetValue(date, out bucket)) { bucket = new Bucket(); days[date] = bucket; }
            return bucket;
        }
        private static readonly object Gate = new object();
        private static string Root;
        private static bool LocalOnly;
        private static TimeZoneInfo LocalZone;
        private static readonly Dictionary<string, string> WindowsTimeZones = new Dictionary<string, string>(StringComparer.Ordinal) {
            { "UTC", "UTC" },
            { "Asia/Shanghai", "China Standard Time" },
            { "Asia/Tokyo", "Tokyo Standard Time" },
            { "Asia/Singapore", "Singapore Standard Time" },
            { "Asia/Kolkata", "India Standard Time" },
            { "Europe/London", "GMT Standard Time" },
            { "Europe/Paris", "Romance Standard Time" },
            { "America/New_York", "Eastern Standard Time" },
            { "America/Chicago", "Central Standard Time" },
            { "America/Denver", "Mountain Standard Time" },
            { "America/Phoenix", "US Mountain Standard Time" },
            { "America/Los_Angeles", "Pacific Standard Time" },
            { "Australia/Sydney", "AUS Eastern Standard Time" },
            { "Pacific/Auckland", "New Zealand Standard Time" },
        };
        private static readonly Dictionary<string, Log> Logs = new Dictionary<string, Log>(StringComparer.OrdinalIgnoreCase);
        [ThreadStatic] private static JavaScriptSerializer parser;
        private static JavaScriptSerializer Parser { get { return parser ?? (parser = new JavaScriptSerializer { MaxJsonLength = 16777216 }); } }
        private static readonly System.Threading.Tasks.ParallelOptions ScanOptions = new System.Threading.Tasks.ParallelOptions { MaxDegreeOfParallelism = Math.Min(8, Environment.ProcessorCount) };
        private static long ScanVersion, MergedVersion = -1;
        private static bool LastScanComplete;
        private static string MergedAccountKey;
        private static Dictionary<string, Entry> Selected;
        private static Dictionary<string, string> History;
        private static HashSet<string> Inherited;
        private static Dictionary<string, DateTimeOffset> Snapshots;
        private static List<Issue> Issues;
        private static Entry[] Timeline;
        private static int BucketStart, BucketEnd;
        private static Dictionary<string, object> BucketRows;
        // Manual queries may reload the index long after the activity watcher went to sleep.
        private static bool Idle;
        private const int ManualCacheMs = 120000;
        private static long ManualCacheDue;
        private static readonly Timer ManualCacheTimer = new Timer(_ => ReleaseCache(true), null, Timeout.Infinite, Timeout.Infinite);

        public static bool Prewarm(string root, bool localOnly = false)
        {
            var thread = Thread.CurrentThread;
            var priority = thread.Priority;
            try
            {
                thread.Priority = ThreadPriority.BelowNormal;
                // Warm only the file index. The first real query determines the account and range.
                if (!Directory.Exists(root)) { ReleaseIdle(); return false; }
                lock (Gate)
                {
                    Idle = false;
                    ManualCacheTimer.Change(Timeout.Infinite, Timeout.Infinite);
                    var errors = new System.Collections.Concurrent.ConcurrentBag<string>();
                    RefreshLogs(Path.GetFullPath(root), localOnly, errors);
                    return errors.IsEmpty;
                }
            }
            finally { thread.Priority = priority; }
        }

        public static void ReleaseIdle()
        {
            ReleaseCache(false);
        }

        private static void ReleaseCache(bool timed)
        {
            lock (Gate)
            {
                if (timed)
                {
                    if (!Idle || Root == null) return;
                    var remaining = ManualCacheDue - IndexClock.ElapsedMilliseconds;
                    if (remaining > 0) { ManualCacheTimer.Change((int)remaining, Timeout.Infinite); return; }
                }
                Idle = true;
                if (Root == null) return;
                FinishIndexSession();
                Root = null;
                Logs.Clear();
                ScanDirectories = new string[0];
                MergedVersion = -1;
                MergedAccountKey = null;
                Selected = null;
                History = null;
                Inherited = null;
                Snapshots = null;
                Issues = null;
                Timeline = null;
                BucketRows = null;
            }
            GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, true, true);
        }

        private static string OriginalEventKey(Dictionary<string, string> history, string key)
        {
            string parent;
            if (!history.TryGetValue(key, out parent)) return key;
            var visited = new HashSet<string> { key };
            var original = key;
            while (history.TryGetValue(original, out parent))
            {
                if (!visited.Add(parent)) return key;
                original = parent;
            }
            return original;
        }
        private static DateTime Date(string value)
        {
            DateTime result;
            if (value == null || !Regex.IsMatch(value, @"\A\d{4}-\d{2}-\d{2}\z") ||
                !DateTime.TryParseExact(value, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out result))
                throw new ArgumentException("Invalid usage date");
            return result;
        }
        public static string LocalDateString(DateTimeOffset instant, string timeZone = null)
        {
            TimeZoneInfo.ClearCachedData();
            var zone = TimeZoneInfo.Local;
            if (timeZone != null)
            {
                string windowsId;
                if (!WindowsTimeZones.TryGetValue(timeZone, out windowsId)) throw new ArgumentException("Unknown statistics time zone");
                zone = TimeZoneInfo.FindSystemTimeZoneById(windowsId);
            }
            return TimeZoneInfo.ConvertTime(instant, zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
        }
        public static Dictionary<string, object> Read(string root, string start, string end)
        {
            return Read(root, start, end, DateTimeOffset.UtcNow);
        }
        public static Dictionary<string, object> Read(string root, string start, string end, DateTimeOffset now, string intervalStart = null,
            string intervalEnd = null, string[] turnIds = null, string[] conversationTurnIds = null, bool localOnly = false, string timeZone = null,
            bool syncBuckets = false, string accountKey = null, Billing billing = null)
        {
            TimeZoneInfo.ClearCachedData();
            var zone = syncBuckets && LocalZone != null ? LocalZone : TimeZoneInfo.Local;
            if (timeZone != null)
            {
                string windowsId;
                if (!WindowsTimeZones.TryGetValue(timeZone, out windowsId)) throw new ArgumentException("Unknown statistics time zone");
                zone = TimeZoneInfo.FindSystemTimeZoneById(windowsId);
            }
            var requestedIds = turnIds ?? conversationTurnIds;
            if ((turnIds != null && conversationTurnIds != null) || (requestedIds != null &&
                (requestedIds.Length == 0 || requestedIds.Length > 50 || requestedIds.Any(id => !ValidTurnId(id)) || requestedIds.Distinct().Count() != requestedIds.Length)))
                throw new ArgumentException("Invalid turn identifiers");
            var first = Date(start);
            var today = TimeZoneInfo.ConvertTime(now, zone).Date;
            var last = end == null && requestedIds != null ? today : Date(end);
            if (last < first || last > today || first.Year < 2022) throw new ArgumentException("Invalid usage range");
            var hasInterval = intervalStart != null || intervalEnd != null;
            var selectedStart = default(DateTimeOffset);
            var selectedEnd = default(DateTimeOffset);
            var intervalFirst = default(DateTime);
            var intervalLast = default(DateTime);
            if (hasInterval)
            {
                var formats = new[] { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", "yyyy-MM-dd'T'HH:mm:ss'Z'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz", "yyyy-MM-dd'T'HH:mm:sszzz" };
                if (!DateTimeOffset.TryParseExact(intervalStart, formats, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out selectedStart) ||
                    !DateTimeOffset.TryParseExact(intervalEnd, formats, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out selectedEnd) ||
                    selectedStart >= selectedEnd || selectedEnd > now)
                    throw new ArgumentException("Invalid usage interval");
                intervalFirst = TimeZoneInfo.ConvertTime(selectedStart, zone).Date;
                intervalLast = TimeZoneInfo.ConvertTime(selectedEnd, zone).Date;
                if (intervalFirst.Year < 2022) throw new ArgumentException("Invalid usage interval");
            }
            if (!hasInterval || localOnly || accountKey == null) billing = null;
            if (billing != null)
            {
                // Two successive debits can start before or finish after the displayed range.
                if (!billing.ContextStart.HasValue) billing.ContextStart = selectedStart.AddMinutes(-20);
                if (!billing.ContextEnd.HasValue) billing.ContextEnd = selectedEnd.AddMinutes(20);
                if (billing.ContextEnd > now) billing.ContextEnd = now;
                if (billing.LoadHistory != null) billing.LoadHistory(selectedStart, selectedEnd);
            }
            lock (Gate)
            {
                root = Path.GetFullPath(root);
                if (!localOnly && !Directory.Exists(root)) throw new DirectoryNotFoundException();
                LocalZone = zone;
                var readErrors = new System.Collections.Concurrent.ConcurrentBag<string>();
                var present = RefreshLogs(root, localOnly, readErrors);
                // A PUT replaces the entire remote snapshot. Never publish a partial filesystem scan.
                if (syncBuckets && !readErrors.IsEmpty) throw new IOException("Usage logs unavailable");
                if (MergedVersion != ScanVersion || MergedAccountKey != accountKey)
                    Merge(present, accountKey);
                var selected = Selected;
                var history = History;
                var inherited = Inherited;
                var snapshots = Snapshots;
                var queryIssues = new List<Issue>(Issues);
                foreach (var path in readErrors.OrderBy(path => path, StringComparer.OrdinalIgnoreCase))
                    queryIssues.Add(new Issue { Code = "FILE_UNREADABLE", Key = path });
                var firstObserved = Int64.MaxValue;
                var lastObserved = Int64.MinValue;
                double? lastObservedUsed = null;
                var startTicks = selectedStart.UtcTicks;
                var endTicks = selectedEnd.UtcTicks;
                var contextStart = billing == null ? startTicks : billing.ContextStart.Value.UtcTicks;
                var contextEnd = billing == null ? endTicks : billing.ContextEnd.Value.UtcTicks;
                if (hasInterval) foreach (var log in Logs.Values)
                {
                    if ((accountKey == null || log.AccountKey == accountKey) && log.WeeklySamples != null)
                    {
                        foreach (var sample in log.WeeklySamples)
                        {
                            if (billing != null && sample.UtcTicks >= contextStart && sample.UtcTicks <= contextEnd)
                                billing.Points.Add(sample);
                            if (sample.UtcTicks < startTicks || sample.UtcTicks > endTicks) continue;
                            if (Double.IsNaN(sample.Used)) continue;
                            firstObserved = Math.Min(firstObserved, sample.UtcTicks);
                            if (sample.UtcTicks > lastObserved)
                            {
                                lastObserved = sample.UtcTicks;
                                lastObservedUsed = sample.Used;
                            }
                            else if (sample.UtcTicks == lastObserved && lastObservedUsed != sample.Used) lastObservedUsed = null;
                        }
                    }
                }
                if (turnIds != null) return TurnPayload(turnIds, selected, present, queryIssues, history, inherited, snapshots);
                if (conversationTurnIds != null) return ConversationPayload(conversationTurnIds, selected, present, queryIssues, history, inherited, snapshots);
                var overall = new Bucket();
                var intervalBucket = hasInterval ? new Bucket() : null;
                var split = billing == null ? null : new[] { new Bucket(), new Bucket(), new Bucket() };
                if (billing != null) billing.Resolve(selectedStart, selectedEnd);
                var intervalDays = hasInterval ? new SortedDictionary<DateTime, Bucket>() : null;
                var days = new SortedDictionary<DateTime, Bucket>();
                var earliestDay = first.AddDays(-1).Ticks;
                var latestDay = last.AddDays(2).Ticks;
                var left = hasInterval ? Math.Min(earliestDay, selectedStart.UtcTicks) : earliestDay;
                var right = hasInterval ? Math.Max(latestDay, selectedEnd.UtcTicks + 1) : latestDay;
                if (!syncBuckets) for (int i = LowerBound(left), endIndex = LowerBound(right); i < endIndex; i++)
                {
                    var entry = Timeline[i];
                    var inInterval = hasInterval && entry.At > selectedStart && entry.At <= selectedEnd;
                    var entryDay = TimeZoneInfo.ConvertTime(entry.At, zone).Date;
                    if (inInterval)
                    {
                        intervalBucket.Add(entry);
                        DayBucket(intervalDays, entryDay).Add(entry);
                        if (billing != null) split[billing.Phase(entry.At.UtcTicks, entry.At.UtcTicks)].Add(entry);
                    }
                    if (!entry.Usage.WriteKnown && (inInterval || (entryDay >= first && entryDay <= last)))
                        queryIssues.Add(new Issue { Code = "CACHE_WRITE_UNRECORDED", Key = entry.Key,
                        Day = entryDay, At = entry.At, Missing = 0, AffectsTotals = false });
                    if (entryDay < first || entryDay > last) continue;
                    overall.Add(entry);
                    DayBucket(days, entryDay).Add(entry);
                }
                var issueKeys = new HashSet<string>();
                var syncPartial = syncBuckets ? new SortedSet<DateTime>() : null;
                foreach (var issue in queryIssues)
                {
                    var issueDay = issue.At != default(DateTimeOffset) ? TimeZoneInfo.ConvertTime(issue.At, zone).Date : issue.Day;
                    if (issueDay.HasValue && (issueDay.Value < first || (!issue.Before && issueDay.Value > last)) &&
                        !(hasInterval && (issue.Before ? issue.At >= selectedStart : issue.At > selectedStart && issue.At <= selectedEnd))) continue;
                    var key = OriginalEventKey(history, issue.Key);
                    if (ResolvedIssue(issue, key)) continue;
                    if (!issueKeys.Add(issue.Code + "/" + key)) continue;
                    if (syncBuckets)
                    {
                        if (issue.AffectsTotals)
                        {
                            var earliest = now.UtcDateTime.AddMinutes(-5).AddDays(-90).Date;
                            var latest = now.UtcDateTime.Date;
                            var lower = !issueDay.HasValue || issue.Before ? earliest : issue.At.UtcDateTime.Date;
                            var upper = issueDay.HasValue && issue.At.UtcDateTime.Date < latest ? issue.At.UtcDateTime.Date : latest;
                            for (var day = lower < earliest ? earliest : lower; day <= upper; day = day.AddDays(1)) syncPartial.Add(day);
                        }
                        continue;
                    }
                    if (hasInterval && (!issueDay.HasValue || (issue.Before ? issue.At >= selectedStart :
                        issue.At > selectedStart && issue.At <= selectedEnd)))
                    {
                        intervalBucket.Add(issue);
                        var affectedFirst = issueDay.HasValue && !issue.Before ? issueDay.Value : intervalFirst;
                        var affectedLast = issueDay.HasValue && issueDay.Value < intervalLast ? issueDay.Value : intervalLast;
                        for (var day = affectedFirst; day <= affectedLast; day = day.AddDays(1)) DayBucket(intervalDays, day).Add(issue);
                    }
                    if (issueDay.HasValue && (issueDay.Value < first || (!issue.Before && issueDay.Value > last))) continue;
                    overall.Add(issue);
                    var issueFirst = issueDay.HasValue && !issue.Before ? issueDay.Value : first;
                    var issueLast = issueDay.HasValue ? (issueDay.Value < last ? issueDay.Value : last) : last;
                    // Unknown dates affect every possibly covered day; issue-only days are never represented as confirmed zeroes.
                    for (var day = issueFirst; day <= issueLast; day = day.AddDays(1)) DayBucket(days, day).Add(issue);
                }
                if (syncBuckets)
                {
                    PrepareBuckets(now.AddMinutes(-5));
                    var result = new Dictionary<string, object>(BucketRows);
                    result["partialDays"] = syncPartial.Select(day => day.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)).ToArray();
                    return result;
                }
                var daily = new List<Dictionary<string, object>>();
                foreach (var day in days)
                {
                    var bucket = day.Value.Payload();
                    bucket["date"] = day.Key.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    daily.Add(bucket);
                }
                var payload = overall.Payload();
                payload["start"] = start;
                payload["end"] = end;
                payload["daily"] = daily;
                payload["hasLogs"] = present.Count > 0;
                payload["scannedAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                if (hasInterval)
                {
                    var local = intervalBucket.Payload();
                    local["start"] = intervalFirst.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    local["end"] = intervalLast.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    var intervalDaily = new List<Dictionary<string, object>>();
                    foreach (var day in intervalDays)
                    {
                        var bucket = day.Value.Payload();
                        bucket["date"] = day.Key.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                        intervalDaily.Add(bucket);
                    }
                    local["daily"] = intervalDaily;
                    local["hasLogs"] = present.Count > 0;
                    var interval = new Dictionary<string, object> { { "start", intervalStart }, { "end", intervalEnd }, { "local", local } };
                    if (lastObserved != Int64.MinValue)
                    {
                        interval["logQuota"] = new Dictionary<string, object> {
                            { "firstAt", new DateTimeOffset(firstObserved, TimeSpan.Zero).ToString("o", CultureInfo.InvariantCulture) },
                            { "lastAt", new DateTimeOffset(lastObserved, TimeSpan.Zero).ToString("o", CultureInfo.InvariantCulture) },
                            { "latestUsedPercent", lastObservedUsed }
                        };
                    }
                    if (billing != null)
                    {
                        var summary = billing.Summary;
                        summary["included"] = split[0].Payload()["models"];
                        summary["credits"] = split[1].Payload()["models"];
                        summary["unknown"] = split[2].Payload()["models"];
                        if ((bool)local["partial"]) summary["partial"] = true;
                        interval["billing"] = summary;
                    }
                    payload["interval"] = interval;
                }
                return payload;
            }
        }
        private static string[] ScanDirectories = new string[0];
        private static string SupplementalProfileHomeOverride = null;
        private static bool IsReparsePoint(FileSystemInfo info)
        {
            return info != null && (info.Attributes & FileAttributes.ReparsePoint) != 0;
        }
        private static string NormalizeDirectoryPath(string path)
        {
            var full = Path.GetFullPath(path);
            return full.Length > Path.GetPathRoot(full).Length
                ? full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) : full;
        }
        private static List<string> SupplementalSessionRoots(string root, System.Collections.Concurrent.ConcurrentBag<string> errors = null)
        {
            var extra = new List<string>();
            var home = SupplementalProfileHomeOverride;
            if (home == null)
            {
                if (!String.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("CODEX_HOME"))) return extra;
                home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            }
            if (String.IsNullOrWhiteSpace(home)) return extra;
            var defaultCodex = NormalizeDirectoryPath(Path.Combine(home, ".codex"));
            if (!String.Equals(NormalizeDirectoryPath(root), defaultCodex, StringComparison.OrdinalIgnoreCase)) return extra;
            var ageafRoot = Path.Combine(home, ".ageaf");
            var ageafCodex = Path.Combine(ageafRoot, "codex");
            var profiles = Path.Combine(ageafCodex, "profiles");
            try
            {
                foreach (var dirPath in new[] { ageafRoot, ageafCodex, profiles })
                {
                    var info = new DirectoryInfo(dirPath);
                    if (!info.Exists || IsReparsePoint(info)) return extra;
                }
                foreach (var profile in new DirectoryInfo(profiles).EnumerateDirectories())
                {
                    if (IsReparsePoint(profile)) continue;
                    extra.Add(profile.FullName);
                }
            }
            catch (IOException) { if (errors != null) errors.Add(profiles); }
            catch (UnauthorizedAccessException) { if (errors != null) errors.Add(profiles); }
            return extra;
        }
        private static bool IsUnderSupplemental(string path, List<string> supplementalRoots)
        {
            foreach (var r in supplementalRoots)
                if (path.Equals(r, StringComparison.OrdinalIgnoreCase) ||
                    (path.Length > r.Length && path.StartsWith(r, StringComparison.OrdinalIgnoreCase) &&
                     (path[r.Length] == Path.DirectorySeparatorChar || path[r.Length] == Path.AltDirectorySeparatorChar)))
                    return true;
            return false;
        }
        private static void ListFiles(string root, List<FileInfo> files, System.Collections.Concurrent.ConcurrentBag<string> errors)
        {
            var contents = new Dictionary<string, FileSystemInfo[]>(StringComparer.OrdinalIgnoreCase);
            var failures = new System.Collections.Concurrent.ConcurrentDictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            var supplementalRoots = SupplementalSessionRoots(root, errors);
            var activeSeeds = new List<string> { Path.Combine(root, "sessions") };
            var archivedSeeds = new List<string> { Path.Combine(root, "archived_sessions") };
            foreach (var profileRoot in supplementalRoots)
            {
                activeSeeds.Add(Path.Combine(profileRoot, "sessions"));
                archivedSeeds.Add(Path.Combine(profileRoot, "archived_sessions"));
            }
            var pendingSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var pendingList = new List<string>();
            foreach (var dir in ScanDirectories) if (pendingSet.Add(dir)) pendingList.Add(dir);
            foreach (var dir in activeSeeds) if (pendingSet.Add(dir)) pendingList.Add(dir);
            foreach (var dir in archivedSeeds) if (pendingSet.Add(dir)) pendingList.Add(dir);
            var pending = pendingList.ToArray();
            var visited = new List<string>();
            var level = new[] { activeSeeds, archivedSeeds };
            var archived = new List<FileInfo>();
            // Both trees are enumerated afresh. Last scan's directory names let independent directories start together.
            while (level[0].Count + level[1].Count != 0)
            {
                var found = new FileSystemInfo[pending.Length][];
                System.Threading.Tasks.Parallel.For(0, pending.Length, ScanOptions, i => {
                    try
                    {
                        var dirInfo = new DirectoryInfo(pending[i]);
                        if (IsUnderSupplemental(pending[i], supplementalRoots) && (!dirInfo.Exists || IsReparsePoint(dirInfo))) return;
                        found[i] = dirInfo.GetFileSystemInfos();
                    }
                    catch (DirectoryNotFoundException) { }
                    catch (IOException) { failures[pending[i]] = true; }
                    catch (UnauthorizedAccessException) { failures[pending[i]] = true; }
                });
                for (int i = 0; i < pending.Length; i++) contents[pending[i]] = found[i];
                var missing = new List<string>();
                for (int tree = 0; tree < level.Length; tree++)
                {
                    var next = new List<string>();
                    foreach (var path in level[tree])
                    {
                        visited.Add(path);
                        var isSupplemental = IsUnderSupplemental(path, supplementalRoots);
                        var children = contents[path];
                        if (children == null) { if (failures.ContainsKey(path)) errors.Add(path); continue; }
                        foreach (var child in children)
                        {
                            if (isSupplemental && IsReparsePoint(child)) continue;
                            if (child is DirectoryInfo)
                            {
                                next.Add(child.FullName);
                                if (!contents.ContainsKey(child.FullName)) missing.Add(child.FullName);
                            }
                            else if (child.Extension.Equals(".jsonl", StringComparison.OrdinalIgnoreCase))
                                (tree == 0 ? files : archived).Add((FileInfo)child);
                        }
                    }
                    level[tree] = next;
                }
                pending = missing.ToArray();
            }
            ScanDirectories = visited.ToArray();
            files.AddRange(archived);
        }
        // Caller holds Gate across the scan and any subsequent use of Logs.
        private static HashSet<string> RefreshLogs(string root, bool localOnly, System.Collections.Concurrent.ConcurrentBag<string> readErrors)
        {
            if (Idle)
            {
                ManualCacheDue = IndexClock.ElapsedMilliseconds + ManualCacheMs;
                ManualCacheTimer.Change(ManualCacheMs, Timeout.Infinite);
            }
            var reload = !String.Equals(Root, root, StringComparison.OrdinalIgnoreCase) || LocalOnly != localOnly;
            if (reload)
            {
                FinishIndexSession();
                Logs.Clear(); ScanDirectories = new string[0]; Root = root; LocalOnly = localOnly; MergedVersion = -1;
            }
            var files = new List<FileInfo>();
            var indexed = reload ? new Dictionary<string, Log>(StringComparer.Ordinal) : null;
            if (reload)
                System.Threading.Tasks.Parallel.Invoke(() => LoadIndex(indexed), () => ListFiles(root, files, readErrors));
            else ListFiles(root, files, readErrors);
            var changed = 0;
            var present = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            files.RemoveAll(file => !present.Add(file.FullName));
            foreach (var file in files)
            {
                if (Logs.ContainsKey(file.FullName)) continue;
                var id = PathId(file.FullName);
                Log log;
                if (indexed != null && indexed.TryGetValue(id, out log)) indexed.Remove(id);
                else { log = new Log { FileId = id, IndexDirty = true }; changed = 1; }
                log.FileKey = file.FullName;
                Logs.Add(file.FullName, log);
            }
            if (indexed != null && indexed.Count != 0) { RebuildIndex = true; changed = 1; }
            foreach (var removed in Logs.Keys.Where(path => !present.Contains(path)).ToArray())
            { Logs.Remove(removed); RebuildIndex = true; changed = 1; }
            System.Threading.Tasks.Parallel.ForEach(files, ScanOptions, file => {
                var log = Logs[file.FullName];
                try { if (Update(file, log)) { log.IndexDirty = true; Interlocked.Exchange(ref changed, 1); } }
                catch (IOException) { readErrors.Add(file.FullName); }
                catch (UnauthorizedAccessException) { readErrors.Add(file.FullName); }
            });
            foreach (var path in readErrors)
            {
                Log failed;
                if (Logs.TryGetValue(path, out failed) && failed.Updating)
                { Logs[path] = new Log { FileKey = path, FileId = failed.FileId }; changed = 1; }
            }
            if (changed != 0)
            {
                ScanVersion++;
                if (!IndexPending) ScheduleIndexWrite(IndexBytes == 0 && IndexClock.ElapsedMilliseconds >= NextIdleWrite ? 1000 : IndexIntervalMs);
            }
            LastScanComplete = readErrors.IsEmpty;
            return present;
        }

        // Caller holds Gate over the merged account index.
        private static bool ResolvedIssue(Issue issue, string key)
        {
            Entry entry;
            DateTimeOffset predecessor;
            return Inherited.Contains(issue.Key) || Inherited.Contains(key) ||
                issue.NeedsBaseline && !String.IsNullOrEmpty(issue.Session) && issue.BaselineKey != null &&
                    Snapshots.TryGetValue(issue.Session + "/" + issue.BaselineKey, out predecessor) && predecessor < issue.At ||
                issue.NeedsBaseline && Selected.TryGetValue(key, out entry) && entry.HasBaseline ||
                issue.Code == "SOURCE_UNCONFIRMED" && Selected.ContainsKey(key);
        }

        private static void Merge(HashSet<string> present, string accountKey)
        {
            var queryIssues = new List<Issue>();
            var logs = new List<Log>(present.Count);
            int entryCount = 0;
            var snapshots = new Dictionary<string, DateTimeOffset>();
            var threadTiers = new Dictionary<string, List<TierChange>>(StringComparer.Ordinal);
            var threadParents = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var file in present)
            {
                Log log;
                if (!Logs.TryGetValue(file, out log)) continue;
                if (accountKey != null && log.AccountKey != accountKey)
                {
                    if (log.AccountKey == null)
                        foreach (var entry in log.Entries)
                            queryIssues.Add(new Issue { Code = "ACCOUNT_UNCONFIRMED", Key = entry.Key, Day = entry.At.UtcDateTime.Date, At = entry.At });
                    continue;
                }
                // Baseline, replay and tier evidence must have the same owner as the selected usage.
                logs.Add(log);
                if (log.Thread != null)
                {
                    if (log.Subagent && log.Parent != null && log.Thread != log.Parent && !threadParents.ContainsKey(log.Thread))
                        threadParents[log.Thread] = log.Parent;
                    if (log.TierChanges != null && log.TierChanges.Count > 0)
                    {
                        List<TierChange> list;
                        if (!threadTiers.TryGetValue(log.Thread, out list)) threadTiers[log.Thread] = list = new List<TierChange>();
                        list.AddRange(log.TierChanges);
                    }
                }
                queryIssues.AddRange(log.Issues);
                if (log.Tail != null) queryIssues.Add(log.Tail);
                entryCount += log.Entries.Count;
            }
            foreach (var list in threadTiers.Values)
            {
                if (list.Count > 1) list.Sort((left, right) => left.UtcTicks.CompareTo(right.UtcTicks));
            }
            var history = new Dictionary<string, string>();
            var baselines = queryIssues.Where(issue => issue.NeedsBaseline && !String.IsNullOrEmpty(issue.Session) && issue.BaselineKey != null)
                .GroupBy(issue => issue.Session).ToDictionary(group => group.Key, group => new HashSet<string>(group.Select(issue => issue.BaselineKey)));
            var startups = new List<Snapshot>();
            foreach (var log in logs)
            foreach (var snapshot in log.Snapshots)
            {
                if (snapshot.HistoryKey != null) history[snapshot.EventKey] = snapshot.HistoryKey;
                else if (snapshot.Startup && snapshot.Fingerprint != null) startups.Add(snapshot);
                HashSet<string> keys;
                if (snapshot.Session == null || !baselines.TryGetValue(snapshot.Session, out keys) || !keys.Contains(snapshot.Key)) continue;
                var key = snapshot.Session + "/" + snapshot.Key;
                DateTimeOffset earliest;
                if (!snapshots.TryGetValue(key, out earliest) || snapshot.At < earliest) snapshots[key] = snapshot.At;
            }
            var inherited = new HashSet<string>();
            if (startups.Count != 0)
            {
                var starts = startups.ToLookup(snapshot => snapshot.Fingerprint, StringComparer.Ordinal);
                foreach (var log in logs)
                foreach (var prior in log.Snapshots)
                {
                    if (!prior.ConfirmedConsumption || prior.Startup || prior.Fingerprint == null) continue;
                    foreach (var startup in starts[prior.Fingerprint])
                        if (prior.At < startup.At && (prior.Thread == startup.Parent || prior.Parent == startup.Parent))
                            inherited.Add(startup.EventKey);
                }
            }
            var selected = new Dictionary<string, Entry>(entryCount);
            foreach (var log in logs)
            {
                foreach (var entry in log.Entries)
                {
                    if (accountKey != null && history.ContainsKey(entry.Key)) continue;
                    var key = accountKey == null ? OriginalEventKey(history, entry.Key) : entry.Key;
                    if (inherited.Contains(entry.Key) || (key != entry.Key && inherited.Contains(key))) continue;
                    var resolved = ResolveInheritedTier(entry, threadParents, threadTiers);
                    Entry existing;
                    if (!selected.TryGetValue(key, out existing)) selected[key] = resolved;
                    else selected[key] = !existing.HasBaseline && resolved.HasBaseline
                        ? resolved.WithDetailsFrom(existing) : existing.WithDetailsFrom(resolved);
                }
            }
            Selected = selected; History = history; Inherited = inherited; Snapshots = snapshots; Issues = queryIssues;
            Timeline = selected.Values.ToArray();
            Array.Sort(Timeline, (left, right) => left.At.UtcTicks.CompareTo(right.At.UtcTicks));
            BucketRows = null;
            MergedVersion = ScanVersion;
            MergedAccountKey = accountKey;
        }
        private static Entry ResolveInheritedTier(Entry entry, Dictionary<string, string> threadParents, Dictionary<string, List<TierChange>> threadTiers)
        {
            if (entry.Thread == null || threadParents.Count == 0 || threadTiers.Count == 0 || !threadParents.ContainsKey(entry.Thread)) return entry;
            var atTicks = entry.At.UtcTicks;
            var bestTicks = entry.TierAtTicks;
            var bestTier = entry.ServiceTier;
            string current = entry.Thread;
            var visited = new HashSet<string>(StringComparer.Ordinal) { current };
            for (int depth = 0; depth < 8; depth++)
            {
                string parent;
                if (!threadParents.TryGetValue(current, out parent) || !visited.Add(parent)) break;
                List<TierChange> changes;
                if (threadTiers.TryGetValue(parent, out changes) && changes.Count > 0)
                {
                    int low = 0, high = changes.Count;
                    while (low < high)
                    {
                        int mid = low + (high - low) / 2;
                        if (changes[mid].UtcTicks <= atTicks) low = mid + 1; else high = mid;
                    }
                    if (low > 0)
                    {
                        var candidate = changes[low - 1];
                        if (candidate.UtcTicks > bestTicks) { bestTicks = candidate.UtcTicks; bestTier = candidate.Tier; }
                    }
                }
                current = parent;
            }
            return entry.WithTier(bestTier, bestTicks);
        }
        public static IEnumerable<string> ActivityRoots(string root)
        {
            if (Directory.Exists(root)) yield return root;
            if (!String.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("CODEX_HOME"))) yield break;
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!String.Equals(root, Path.Combine(home, ".codex"), StringComparison.OrdinalIgnoreCase)) yield break;
            var path = home;
            foreach (var name in new[] { ".ageaf", "codex", "profiles" })
            {
                path = Path.Combine(path, name);
                if (!Directory.Exists(path) || IsReparsePoint(new DirectoryInfo(path))) yield break;
            }
            yield return path;
        }

        // Retain only scanner state across sleep. Never retain history or advance the durable index here.
        private static Log ActivityCursor(Log log)
        {
            return new Log {
                Offset = log.Offset, Length = log.Length, Anchor = log.Anchor, AnchorHashed = log.AnchorHashed,
                Written = log.Written, Created = log.Created, FileKey = log.FileKey, FileId = log.FileId,
                Provider = log.Provider, AccountKey = log.AccountKey, Previous = log.Previous, Line = log.Line,
                PendingRecord = log.PendingRecord, RecordLine = log.RecordLine, Compacted = log.Compacted,
                CompleteTokenTail = log.CompleteTokenTail, Subagent = log.Subagent, HistoryStart = log.HistoryStart,
                SeenCounts = log.SeenCounts, NewRequestSeen = log.NewRequestSeen, MetadataAt = log.MetadataAt,
                Model = log.Model, Session = log.Session, Thread = log.Thread, Parent = log.Parent,
                RootTurn = log.RootTurn, CurrentTurn = log.CurrentTurn, InTurn = log.InTurn, TurnSawToken = log.TurnSawToken
            };
        }

        public static Func<string, bool> ActivityProbe(string root, string key)
        {
            Dictionary<string, Log> cursors;
            lock (Gate) cursors = Logs.ToDictionary(pair => pair.Key, pair => ActivityCursor(pair.Value), Logs.Comparer);
            var prefix = NormalizeDirectoryPath(root) + Path.DirectorySeparatorChar;
            return path => {
                var file = new FileInfo(path);
                if (!file.Exists) return false;
                if (!path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                {
                    // A profile watcher also sees non-session files. Apply the same link exclusions as ListFiles.
                    if (IsReparsePoint(file)) return false;
                    var profile = SupplementalSessionRoots(root).FirstOrDefault(p =>
                        path.StartsWith(p + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase));
                    if (profile == null) return false;
                    var relative = path.Substring(profile.Length + 1);
                    if (!relative.StartsWith("sessions" + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) &&
                        !relative.StartsWith("archived_sessions" + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) return false;
                    for (var dir = file.Directory; !dir.FullName.Equals(profile, StringComparison.OrdinalIgnoreCase); dir = dir.Parent)
                        if (IsReparsePoint(dir)) return false;
                }
                lock (Gate)
                {
                    if (LocalOnly != (key == null)) return true;
                    Log log;
                    if (!cursors.TryGetValue(path, out log)) log = new Log { FileKey = path, FileId = PathId(path) };
                    Update(file, log);
                    cursors[path] = ActivityCursor(log);
                    var now = DateTimeOffset.UtcNow;
                    // Backdated appends can change a sync bucket without changing LastActivity.
                    var since = key == null ? now.AddMinutes(-10) : now.AddDays(-90);
                    return (key == null || log.AccountKey == key) &&
                        log.Entries.Any(e => e.At > since && e.At <= now.AddMinutes(5));
                }
            };
        }

        public static DateTimeOffset LastActivity(string key, DateTimeOffset now)
        {
            lock (Gate)
            {
                var latest = DateTimeOffset.MinValue;
                var upperBound = now.AddMinutes(5);
                foreach (var log in Logs.Values)
                {
                    if (key != null && log.AccountKey != key) continue;
                    // Appended history and clock jumps can put older or invalid timestamps at EOF.
                    foreach (var entry in log.Entries)
                        if (entry.At > latest && entry.At <= upperBound) latest = entry.At;
                }
                return latest > now ? now : latest;
            }
        }

        public static bool RefreshActivity(string root, DateTimeOffset now, string accountKey)
        {
            lock (Gate)
            {
                // A heartbeat racing idle cleanup must never reload a released or local-only index.
                if (Root == null || LocalOnly || String.IsNullOrEmpty(accountKey) ||
                    !String.Equals(Root, root, StringComparison.OrdinalIgnoreCase) || !Directory.Exists(root)) return false;
                RefreshLogs(root, false, new System.Collections.Concurrent.ConcurrentBag<string>());
                return LastActivity(accountKey, now) >= now.AddMinutes(-3);
            }
        }

        public static bool IsRecentlyActive(string root, DateTimeOffset now, string accountKey)
        {
            if (String.IsNullOrEmpty(root) || !Directory.Exists(root)) return false;
            lock (Gate)
                return !LocalOnly && !String.IsNullOrEmpty(accountKey) && String.Equals(Root, root, StringComparison.OrdinalIgnoreCase) &&
                    LastActivity(accountKey, now) >= now.AddMinutes(-3);
        }

        public static Dictionary<string, object> ReadSyncBuckets(string root, DateTimeOffset now, string accountKey = null)
        {
            var through = now.ToUniversalTime().AddMinutes(5);
            lock (Gate)
            {
                if (!Directory.Exists(root)) throw new DirectoryNotFoundException();
                var zone = LocalZone ?? TimeZoneInfo.Local;
                return Read(root, TimeZoneInfo.ConvertTime(now.AddDays(-90), zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                    TimeZoneInfo.ConvertTime(through, zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), through, localOnly: accountKey == null && String.Equals(Root, Path.GetFullPath(root), StringComparison.OrdinalIgnoreCase) && LocalOnly,
                    syncBuckets: true, accountKey: accountKey);
            }
        }

        private static int LowerBound(long utcTicks)
        {
            int low = 0, high = Timeline.Length;
            while (low < high)
            {
                int mid = low + (high-low)/2;
                if (Timeline[mid].At.UtcTicks < utcTicks) low = mid+1; else high = mid;
            }
            return low;
        }
        private static void PrepareBuckets(DateTimeOffset now)
        {
            int first = LowerBound(now.AddDays(-90).UtcTicks), end = LowerBound(now.AddMinutes(5).UtcTicks + 1);
            if (BucketRows != null && first == BucketStart && end == BucketEnd) return;
            var grouped = new SortedDictionary<string, Dictionary<long, long[]>>(StringComparer.Ordinal);
            var byModel = new Dictionary<string, Dictionary<long, long[]>>(StringComparer.Ordinal);
            for (int i = first; i < end; i++)
            {
                var entry = Timeline[i];
                var at = entry.At.ToUnixTimeSeconds() / 300 * 300;
                var tier = entry.ServiceTier <= TierUltrafast ? (long)entry.ServiceTier : TierDefault;
                Dictionary<long, long[]> buckets;
                if (!byModel.TryGetValue(entry.Model, out buckets))
                {
                    // Different private model paths all contribute to the same anonymous model.
                    var model = Regex.IsMatch(entry.Model, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z") ? entry.Model : "unknown";
                    if (!grouped.TryGetValue(model, out buckets)) grouped.Add(model, buckets = new Dictionary<long, long[]>());
                    byModel.Add(entry.Model, buckets);
                }
                var slotKey = checked(at * 4 + tier);
                long[] row;
                if (!buckets.TryGetValue(slotKey, out row)) buckets.Add(slotKey, row = new long[] { at, 0, 0, 0, 0, 1, 0, 0, tier });
                checked { row[2] += entry.Usage.Input; row[3] += entry.Usage.Cached; row[4] += entry.Usage.Written;
                    row[5] &= entry.Usage.WriteKnown ? 1 : 0; row[6] += entry.Usage.Output; row[7]++; }
            }
            var models = new List<string>();
            var rows = new List<long[]>();
            foreach (var model in grouped)
            {
                foreach (var row in model.Value.Values) { row[1] = models.Count; rows.Add(row); }
                models.Add(model.Key);
            }
            rows.Sort((left, right) => left[0] != right[0] ? left[0].CompareTo(right[0]) : left[1] != right[1] ? left[1].CompareTo(right[1]) : left[8].CompareTo(right[8]));
            BucketRows = new Dictionary<string, object> { { "models", models }, { "buckets", rows } };
            BucketStart = first; BucketEnd = end;
        }

        private static bool ValidTurnId(string id)
        {
            return !String.IsNullOrEmpty(id) && Regex.IsMatch(id, @"\A[A-Za-z0-9-]{1,80}\z");
        }
        private static void SetTurnActivity(Log log, string root, string operation, string timestamp, bool active)
        {
            var at = default(DateTimeOffset);
            var timed = Regex.IsMatch(timestamp, @"(?:Z|[+-]\d{2}:\d{2})\z", RegexOptions.IgnoreCase) &&
                DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out at);
            log.TurnActivities[root + "/" + operation] = new TurnActivity { Root = root, Active = active,
                At = timed ? (DateTimeOffset?)at : null };
        }
        private static Dictionary<string, object> ConversationPayload(string[] anchors, Dictionary<string, Entry> selected, HashSet<string> present, List<Issue> issues, Dictionary<string, string> history, HashSet<string> inherited, Dictionary<string, DateTimeOffset> snapshots)
        {
            var result = new Dictionary<string, object> { { "conversation", null } };
            var owners = new Dictionary<string, string>();
            var ambiguous = new HashSet<string>();
            var logs = present.Select(file => Logs[file]).ToArray();
            foreach (var log in logs)
            {
                if (log.Subagent || log.Thread == null) continue;
                foreach (var turn in log.StartedTurns)
                {
                    string existing;
                    if (!owners.TryGetValue(turn, out existing)) owners.Add(turn, log.Thread);
                    else if (existing != log.Thread) ambiguous.Add(turn);
                }
            }
            string owner;
            if (!owners.TryGetValue(anchors[0], out owner) || anchors.Any(anchor => ambiguous.Contains(anchor) ||
                !owners.ContainsKey(anchor) || owners[anchor] != owner) || logs.Any(log => log.Thread == owner && log.Subagent)) return result;
            var roots = owners.Where(pair => pair.Value == owner && !ambiguous.Contains(pair.Key)).Select(pair => pair.Key).ToArray();
            var wanted = new HashSet<string>(roots);
            // Child work must share an owned root and an explicit, unambiguous parent chain.
            var children = logs.Where(log => log.Thread != null).GroupBy(log => log.Thread)
                .Where(group => group.First().Parent != null && group.All(log => log.Subagent && log.Parent == group.First().Parent))
                .ToLookup(group => group.First().Parent, group => group.Key);
            var related = new HashSet<string> { owner };
            var pending = new Queue<string>(); pending.Enqueue(owner);
            while (pending.Count > 0)
                foreach (var child in children[pending.Dequeue()]) if (related.Add(child)) pending.Enqueue(child);
            var files = new HashSet<string>(logs.Where(log => related.Contains(log.Thread) &&
                (log.Thread != owner || !log.Subagent)).Select(log => log.FileKey), StringComparer.OrdinalIgnoreCase);
            var incomplete = ambiguous.Overlaps(logs.Where(log => log.Thread == owner && !log.Subagent).SelectMany(log => log.StartedTurns));
            var tracked = new Dictionary<string, Entry>();
            foreach (var pair in selected)
            {
                var entry = pair.Value;
                if (entry.RootTurn == null || !wanted.Contains(entry.RootTurn)) continue;
                if (related.Contains(entry.Thread)) tracked.Add(pair.Key, entry);
                else incomplete = true;
            }
            if (tracked.Count == 0) return result;
            var total = TurnPayload(roots, tracked, files, issues, history, inherited, snapshots, true, incomplete);
            result["conversation"] = total;
            return result;
        }
        private static Dictionary<string, object> TurnPayload(string[] ids, Dictionary<string, Entry> selected, HashSet<string> present, List<Issue> issues, Dictionary<string, string> history, HashSet<string> inherited, Dictionary<string, DateTimeOffset> snapshots, bool summarize = false, bool incomplete = false)
        {
            var wanted = new HashSet<string>(ids);
            var summary = summarize ? new Bucket() : null;
            var counted = summarize ? new HashSet<string>() : null;
            var buckets = summarize ? null : ids.ToDictionary(id => id, id => new Bucket());
            var started = new HashSet<string>();
            var completed = new HashSet<string>();
            var aborted = new HashSet<string>();
            var partial = new HashSet<string>();
            var active = new HashSet<string>();
            var activeOperations = new Dictionary<string, TurnActivity>();
            var endedOperations = new Dictionary<string, DateTimeOffset>();
            var records = new Dictionary<string, int>();
            var responses = new Dictionary<string, string>();
            foreach (var file in present)
            {
                Log log;
                if (!Logs.TryGetValue(file, out log)) continue;
                foreach (var id in log.StartedTurns) if (wanted.Contains(id)) started.Add(id);
                foreach (var id in log.CompletedTurns) if (wanted.Contains(id)) completed.Add(id);
                foreach (var id in log.AbortedTurns) if (wanted.Contains(id)) aborted.Add(id);
                foreach (var pair in log.TurnActivities)
                {
                    var activity = pair.Value;
                    if (!wanted.Contains(activity.Root)) continue;
                    var key = (log.Thread ?? log.FileKey) + "/" + pair.Key;
                    if (activity.Active)
                    {
                        TurnActivity existing;
                        if (!activeOperations.TryGetValue(key, out existing) ||
                            (existing.At.HasValue && (!activity.At.HasValue || activity.At.Value > existing.At.Value)))
                            activeOperations[key] = activity;
                    }
                    else if (activity.At.HasValue)
                    {
                        DateTimeOffset endedAt;
                        if (!endedOperations.TryGetValue(key, out endedAt) || activity.At.Value > endedAt)
                            endedOperations[key] = activity.At.Value;
                    }
                }
                foreach (var record in log.TurnRecords)
                {
                    if (!wanted.Contains(record.Root)) continue;
                    var key = record.Root + "/" + record.Thread + "/" + record.Key;
                    string existing;
                    if (responses.TryGetValue(record.Response, out existing))
                    {
                        if (existing != key) { partial.Add(record.Root); partial.Add(existing.Split('/')[0]); }
                        continue;
                    }
                    responses.Add(record.Response, key);
                    int count; records.TryGetValue(key, out count); records[key] = count + 1;
                }
            }
            // A conflicting active copy is resolved only by a strictly later, timestamped end.
            foreach (var pair in activeOperations)
            {
                DateTimeOffset endedAt;
                if (!pair.Value.At.HasValue || !endedOperations.TryGetValue(pair.Key, out endedAt) || pair.Value.At.Value >= endedAt)
                    active.Add(pair.Value.Root);
            }
            var issueKeys = new HashSet<string>();
            foreach (var issue in issues.Concat(present.SelectMany(file => Logs[file].TurnIssues)))
            {
                var issueKey = OriginalEventKey(history, issue.Key);
                if (inherited.Contains(issue.Key) || inherited.Contains(issueKey)) continue;
                Entry resolved; DateTimeOffset predecessor;
                if (issue.NeedsBaseline && !String.IsNullOrEmpty(issue.Session) && issue.BaselineKey != null &&
                    snapshots.TryGetValue(issue.Session + "/" + issue.BaselineKey, out predecessor) && predecessor < issue.At) continue;
                if (issue.NeedsBaseline && selected.TryGetValue(issueKey, out resolved) && resolved.HasBaseline) continue;
                if (issue.Code == "SOURCE_UNCONFIRMED" && selected.ContainsKey(issueKey)) continue;
                if (!issueKeys.Add(issue.Code + "/" + issueKey)) continue;
                if (issue.Code == "FILE_UNREADABLE") { partial.UnionWith(ids); continue; }
                if (issue.RootTurn != null && wanted.Contains(issue.RootTurn) && issue.AffectsTotals)
                { (summary ?? buckets[issue.RootTurn]).Add(issue); partial.Add(issue.RootTurn); }
            }
            long firstUsage = Int64.MaxValue, lastUsage = 0;
            foreach (var entry in selected.Values)
            {
                if (entry.RootTurn == null || !wanted.Contains(entry.RootTurn)) continue;
                firstUsage = Math.Min(firstUsage,entry.At.UtcTicks);
                lastUsage = Math.Max(lastUsage,entry.At.UtcTicks);
                (summary ?? buckets[entry.RootTurn]).Add(entry);
                if (counted != null) counted.Add(entry.RootTurn);
                var key = entry.RootTurn + "/" + entry.Thread + "/" + entry.LastKey;
                int count;
                if (entry.LastKey == null || entry.Usage.Key != entry.LastKey || entry.Thread == null || !records.TryGetValue(key, out count) || count == 0)
                    partial.Add(entry.RootTurn);
                else records[key] = count - 1;
            }
            foreach (var pair in records) if (pair.Value > 0) partial.Add(pair.Key.Split('/')[0]);
            if (summary != null)
            {
                var total = summary.Payload();
                total["firstUsageTicks"] = firstUsage; total["lastUsageTicks"] = lastUsage;
                total["partial"] = incomplete || (bool)total["partial"] || partial.Count > 0 || aborted.Count > 0 ||
                    active.Count > 0 || counted.Count != wanted.Count || !wanted.IsSubsetOf(completed);
                return total;
            }
            var turns = new List<Dictionary<string, object>>();
            foreach (var id in ids)
            {
                var row = buckets[id].Payload();
                row["turnId"] = id;
                row["partial"] = (bool)row["partial"] || partial.Contains(id) || aborted.Contains(id);
                var running = active.Contains(id) || (started.Contains(id) && !completed.Contains(id) && !aborted.Contains(id));
                row["status"] = running ? "running" : (int)row["eventCount"] == 0 ? "unavailable" :
                    completed.Contains(id) || aborted.Contains(id) ? "complete" : "running";
                if ((started.Contains(id) && !completed.Contains(id)) || active.Contains(id)) row["partial"] = true;
                turns.Add(row);
            }
            return new Dictionary<string, object> { { "turns", turns }, { "firstUsageTicks", firstUsage }, { "lastUsageTicks", lastUsage } };
        }
    }
}
