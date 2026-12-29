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
        private const byte TierUnknown = 3;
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
                case "default":
                case "standard":
                    return TierDefault;
                default:
                    return TierUnknown;
            }
        }
        private static string TierName(byte tier)
        {
            return tier == TierFast ? "fast" : tier == TierUltrafast ? "ultrafast" : tier == TierDefault ? "default" : "unknown";
        }
        private struct TierChange { public long UtcTicks; public byte Tier; }
        internal sealed class Counts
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
            public Counts Minus(Counts previous)
            {
                if (previous == null || Input < previous.Input || Cached < previous.Cached || Output < previous.Output ||
                    Input - previous.Input < Cached - previous.Cached) return null;
                return new Counts { Input=Input-previous.Input, Cached=Cached-previous.Cached, Output=Output-previous.Output,
                    WriteKnown=false };
            }
        }
        internal sealed class Entry
        {
            public DateTimeOffset At;
            public string Model, Key, RootTurn, Thread, LastKey, Response;
            public Counts Usage;
            public bool HasBaseline;
            // Stored only in the neutral scanner frame. Classification never changes the counter chain.
            public byte Origin;
            public double Reset;
            public long ObservedAt;
            public byte ServiceTier;
            public long TierAtTicks, ResponseAt;

            // The last three fields of a token_count key are the cumulative counters.
            // Standalone compaction records have no place on this counter chain.
            public Counts Cumulative()
            {
                if (Thread==null || !Key.StartsWith(Thread+"/",StringComparison.Ordinal)) return null;
                return Counter(Key,5);
            }
            public static Counts Counter(string key,int minimum=3)
            {
                var fields=key.Split('/');
                if (fields.Length<minimum) return null;
                int i=fields.Length-3;
                return new Counts { Input=Int64.Parse(fields[i],CultureInfo.InvariantCulture),
                    Cached=Int64.Parse(fields[i+1],CultureInfo.InvariantCulture),
                    Output=Int64.Parse(fields[i+2],CultureInfo.InvariantCulture),WriteKnown=false };
            }
            public Entry AtReading(string key, DateTimeOffset at)
            {
                var copy=(Entry)MemberwiseClone();
                copy.Key=key;
                copy.At=at;
                return copy;
            }
            public Entry WithRange(Counts usage)
            {
                var copy=(Entry)MemberwiseClone();
                copy.HasBaseline=true;
                if (!usage.SameTokens(Usage))
                {
                    copy.Usage=usage;
                    copy.Response=null;
                    copy.ServiceTier=TierUnknown;
                }
                return copy;
            }

            public Entry PreferDetail(Entry other)
            {
                return other.HasBaseline && (!HasBaseline ||
                    other.Usage.Total<Usage.Total && Usage.Minus(other.Usage)!=null)
                    ? other.WithDetailsFrom(this) : WithDetailsFrom(other);
            }

            public Entry WithDetailsFrom(Entry other)
            {
                if (!Usage.SameTokens(other.Usage)) return this;
                // An exact response record outranks the surrounding turn context
                // whichever copy (active or archived) the scanner saw first.
                var model = Model == "unknown" || Response == null && other.Response != null && other.Model != "unknown"
                    ? other.Model : Model;
                var usage = !Usage.WriteKnown && other.Usage.WriteKnown ? other.Usage : Usage;
                bool richerTier = other.ServiceTier!=TierUnknown && (ServiceTier==TierUnknown || TierAtTicks==0 && other.TierAtTicks!=0);
                var tier = richerTier ? other.ServiceTier : ServiceTier;
                var tierAt = richerTier ? other.TierAtTicks : TierAtTicks;
                if (model == Model && usage == Usage && tier == ServiceTier && tierAt == TierAtTicks && (Response != null || other.Response == null)) return this;
                var copy = (Entry)MemberwiseClone();
                copy.Model = model;
                copy.Usage = usage;
                copy.ServiceTier = tier;
                copy.TierAtTicks = tierAt;
                copy.Response = Response ?? other.Response;
                if (Response == null && other.Response != null) copy.ResponseAt = other.ResponseAt;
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
        private sealed class PrefixRecord
        {
            public DateTimeOffset At;
            public string Model, RootTurn, Response;
            public Counts Usage;
            public bool Compacted;
        }
        private sealed class Snapshot
        {
            public string Session, Thread, Parent, Key, EventKey, HistoryKey, Fingerprint;
            public DateTimeOffset At;
            public bool Startup, ConfirmedConsumption;
            public byte ZeroOrigin;
            public long? TotalWritten, LastWritten;
            public int Line;
            public long EndOffset;
        }
        private sealed class Issue
        {
            public DateTime? Day;
            public string Code, Key, Session, BaselineKey, RootTurn;
            // Derived on merge, never taken from an old scanner frame.
            public string BaselineReason;
            public DateTimeOffset At;
            public long? Missing;
            public DateTimeOffset? Since;
            public bool Before, AffectsTotals = true, NeedsBaseline, Excluded, InitialBalance;
            public int Line;
            public Issue WithSince(DateTimeOffset since)
            {
                var copy = (Issue)MemberwiseClone();
                copy.Since = since;
                copy.InitialBalance = false;
                return copy;
            }
            public Issue WithoutSince()
            {
                if (!Since.HasValue) return this;
                var copy = (Issue)MemberwiseClone();
                copy.Since = null;
                copy.InitialBalance = false;
                return copy;
            }
            public Issue WithInitialBalance(bool initial)
            {
                if (InitialBalance == initial) return this;
                var copy = (Issue)MemberwiseClone();
                copy.InitialBalance = initial;
                if (!initial) copy.BaselineReason="conflicting-response";
                return copy;
            }
        }
        private sealed class Log
        {
            public long Offset, Length;
            // Last encoded sizes are allocation hints only. They are not part of the index schema.
            public int FrameLength, StringCount;
            // Prefix already durable in the immutable ledger page. A truncated
            // or rewritten file discards all four counts in Update.
            public int BaseEntries, BaseSnapshots, BaseRecords, BaseSamples, BaseLines;
            // Logical (uncompressed) JSONL line ends. A page may inherit through
            // a non-token line, even after its predecessor has continued writing.
            public List<long> LineEnds;
            public int PreviousEntries, PreviousSamples;
            public byte[] ColdFrame, CachedFrame;
            public DateTimeOffset ColdUntil;
            public bool AnchorHashed, Updating, IndexDirty;
            public byte[] Anchor;
            public List<ReadRange> Ranges = new List<ReadRange>();
            public long VerifyAfter;
            public string PendingFrame;
            public DateTime Written, Created;
            public string Model = "unknown", Provider, Session, Thread, PageId, Parent, ForkedFrom, HistoryBaseThread, HistoryBaseSession, FileKey, FileId, RootTurn, AccountKey, CurrentTurn;
            // Transient per-scan/per-projection helpers (never serialized into binary frames).
            public string RolloutThreadPrefix;
            public bool RolloutNameInvalid;
            public Log AliasedCanonical;
            public byte FrameExtVersion;
            public int HistoryStart;
            public long? HistoryEndOrdinal, HistoryEndOffset;
            public bool ReplayLegacyPrefix;
            public bool Subagent, LineageConflict, SeenCounts, NewRequestSeen, CompleteTokenTail, InTurn, TurnSawToken;
            public byte PendingTier, ActiveTier;
            public long PendingTierTicks, ActiveTierTicks;
            public DateTimeOffset? MetadataAt;
            public Counts Previous;
            public Entry PendingRecord;
            public bool PendingUsesTurnTier;
            public int RecordLine;
            public bool Compacted;
            public int Line;
            public Issue Tail;
            public List<PrefixRecord> PrefixRecords;
            public HashSet<string> PrefixResponseSet;
            public List<PrefixRecord> BaselineRecords;
            public bool PrefixCorrupt;
            public List<WeeklyLogSample> WeeklySamples;
            public List<TierChange> TierChanges;
            public bool LegacyOwner, Neutral;
            public readonly HashSet<string> OwnRoots = new HashSet<string>();
            public readonly HashSet<string> OfficialRoots = new HashSet<string>();
            public readonly HashSet<string> ExcludedRoots = new HashSet<string>();
            public readonly List<Entry> DeferredCompressions = new List<Entry>();
            public List<Entry> Entries = new List<Entry>();

            // A later call in this turn may provide the first subscription evidence.
            // Re-evaluate on merge, including after an API event or an index reload.
            public Log ResolveCompressions(List<Issue> issues)
            {
                if (DeferredCompressions.Count == 0) return this;
                var copy = (Log)MemberwiseClone();
                copy.Entries = new List<Entry>(Entries);
                foreach (var e in DeferredCompressions)
                {
                    if (e.Thread == Thread && OwnRoots.Contains(e.RootTurn) && !ExcludedRoots.Contains(e.RootTurn) &&
                        OfficialRoots.Contains(e.RootTurn)) copy.Entries.Add(e);
                    else issues.Add(Unconfirmed(e, "SOURCE_UNCONFIRMED"));
                }
                return copy;
            }
            public List<Issue> Issues = new List<Issue>();
            public List<Snapshot> Snapshots = new List<Snapshot>();

            // This view lives only for one fork. Keep the original page intact for
            // accounting, duplicate detection and other forks at different positions.
            public Log InheritedPrefix(Log child, int cut)
            {
                var forkAt = child.MetadataAt.Value;
                var bytes = child.HistoryEndOffset;
                if (cut <= 0 && (child.HistoryEndOrdinal.HasValue || bytes.HasValue)) return null;
                long? localRow = cut > 0 ? (long?)cut : null;

                var prefix = (Log)MemberwiseClone();
                prefix.Snapshots = new List<Snapshot>();
                var excludedKeys = new HashSet<string>(StringComparer.Ordinal);
                var excludedTimes = new HashSet<long>();
                foreach (var s in Snapshots)
                {
                    // Both coordinates describe the same cut. In particular, an
                    // exact row match cannot end one byte into the following row.
                    if (localRow.HasValue && s.Line <= 0 || bytes.HasValue && s.EndOffset <= 0) return null;
                    if (localRow.HasValue && bytes.HasValue &&
                        Math.Sign(s.Line - localRow.Value) != Math.Sign(s.EndOffset - bytes.Value)) return null;
                    if (s.Line > localRow || s.EndOffset > bytes)
                    {
                        if (s.EventKey != null) excludedKeys.Add(s.EventKey);
                        excludedTimes.Add(s.At.UtcTicks);
                        continue;
                    }
                    if (s.At >= forkAt)
                    {
                        if (localRow.HasValue || bytes.HasValue) return null;
                        continue;
                    }
                    prefix.Snapshots.Add(s);
                }
                // At a shared timestamp retain ambiguous evidence as a veto.
                foreach (var s in prefix.Snapshots)
                {
                    excludedKeys.Remove(s.EventKey);
                    excludedTimes.Remove(s.At.UtcTicks);
                }
                prefix.Entries = Entries.FindAll(e => e.At < forkAt && e.ObservedAt < forkAt.UtcTicks &&
                    !excludedKeys.Contains(e.Key) && !excludedTimes.Contains(e.ObservedAt));
                prefix.Issues = Issues.FindAll(i => i.At < forkAt && !(i.Line > localRow));
                if (WeeklySamples != null)
                    prefix.WeeklySamples = WeeklySamples.FindAll(s => s.UtcTicks < forkAt.UtcTicks && !excludedTimes.Contains(s.UtcTicks));
                return prefix;
            }

            public readonly List<TurnRecord> TurnRecords = new List<TurnRecord>();
            public readonly List<Issue> TurnIssues = new List<Issue>();
            public readonly HashSet<string> StartedTurns = new HashSet<string>();
            public readonly HashSet<string> CompletedTurns = new HashSet<string>();
            public readonly HashSet<string> AbortedTurns = new HashSet<string>();
            public readonly Dictionary<string, TurnActivity> TurnActivities = new Dictionary<string, TurnActivity>();
        }
        // ShortReset encodes the 5h deadline: positive when capped, negative when available, zero when absent.
        // Missing weekly readings and missing credit balances use NaN internally and never reach JSON.
        public struct WeeklyLogSample { public long UtcTicks; public double Used, Reset, ShortReset, Balance; public bool Official, PeerOnly, NoCredits; }
        public static long[][] PaidRanges(string accountKey, DateTimeOffset now, Billing billing = null, bool classifyBuckets = false)
        {
            if (String.IsNullOrEmpty(accountKey)) return new long[0][];
            var first = now.AddDays(classifyBuckets ? -90 : -14);
            if (billing == null) billing = new Billing();
            if (billing.ClockBoundary > first.UtcTicks) first = new DateTimeOffset(billing.ClockBoundary, TimeSpan.Zero);
            lock (Gate)
            {
                if (LocalOnly) return new long[0][];
                ResumeLogs();
                if (!UseLedger) RefreshCycles(accountKey);
                foreach (var log in Logs.Values)
                {
                    if (log.WeeklySamples == null) continue;
                    foreach (var point in log.WeeklySamples)
                        if (point.UtcTicks >= first.UtcTicks && point.UtcTicks <= now.UtcTicks && SampleOwner(log,point)==accountKey) billing.Points.Add(point);
                }
            }
            if (!classifyBuckets && !billing.Points.Any(p => p.Used >= 100 || p.ShortReset > 0)) return new long[0][];
            billing.Resolve(first, now);
            return billing.ConfirmedRanges(now.AddDays(-14).ToUnixTimeSeconds());
        }
        // One time line per account and selected interval. Only the compact ranges survive a panel refresh.
        public sealed class Billing
        {
            public Action<DateTimeOffset, DateTimeOffset> LoadHistory;
            public long FirstIncluded = Int64.MaxValue, PlanReferenceStart = 0;
            public readonly List<Tuple<long,long,Dictionary<string,object>>> PlanWindows = new List<Tuple<long,long,Dictionary<string,object>>>();
            // An empty resolved interval has no usable price. It must never fall
            // through to the legacy whole-interval rate in the renderer.
            public bool ResolvedPrices { get; set; }
            public string PriceError { get; set; }
            public readonly List<Tuple<long,long>> ConfirmedPeriods = new List<Tuple<long,long>>();
            internal readonly List<Entry> PlanEvents = new List<Entry>();
            internal readonly List<Entry> PlanBuckets = new List<Entry>();

            // Exact events only need an instant. Restored and remote five-minute
            // buckets must fit in one window, even if the sender knew their phase.
            public int PlanWindow(long first, long duration)
            {
                bool ignored;
                return PlanWindow(first,duration,out ignored);
            }

            public int PlanWindow(long first, long duration, out bool boundary)
            {
                int lo=0, hi=PlanWindows.Count;
                while (lo<hi)
                {
                    int mid=lo+(hi-lo)/2;
                    if (PlanWindows[mid].Item2<=first) lo=mid+1; else hi=mid;
                }
                boundary=false;
                if (lo==PlanWindows.Count) return -1;
                var window=PlanWindows[lo];
                if (first>=window.Item1 && first+duration<=window.Item2) return lo;
                boundary=first+duration>window.Item1;
                return -1;
            }

            public Dictionary<string,object> Slice(int index,object models)
            {
                var reference=PlanWindows[index].Item3;
                var slice=new Dictionary<string,object> { {"window",index},{"models",models},{"reference",reference} };
                object plan;
                if (reference.TryGetValue("selectedPlan",out plan)) slice["plan"]=plan;
                return slice;
            }

            public void Coverage(Dictionary<string,object> summary,long unpriced,long boundary,long missingAt)
            {
                if (unpriced==0) return;
                summary["unpricedTokens"]=unpriced;
                if (boundary>0) summary["boundaryTokens"]=boundary;
                summary["estimateReason"]=boundary==unpriced ? "boundary" : PriceError ??
                    (ConfirmedPeriods.Any(p=>p.Item1<=missingAt && missingAt<p.Item2) ? "quote_missing" : "cycle_pending");
            }

            public void ApplyPlanWindows()
            {
                if ((ResolvedPrices || PlanWindows.Count>0) && !Summary.ContainsKey("planSlices"))
                {
                    var groups=new Bucket[PlanWindows.Count];
                    long unpriced=0,boundary=0,missingAt=long.MaxValue;
                    foreach (var list in new[]{PlanEvents,PlanBuckets})
                    {
                        long duration=list==PlanEvents ? 1 : 300*TimeSpan.TicksPerSecond;
                        foreach (var entry in list)
                        {
                            bool crosses;
                            int i=PlanWindow(entry.At.UtcTicks,duration,out crosses);
                            if (i<0)
                            {
                                unpriced+=entry.Usage.Total;
                                if (crosses) boundary+=entry.Usage.Total;
                                else missingAt=Math.Min(missingAt,entry.At.UtcTicks);
                                continue;
                            }
                            if (groups[i]==null) groups[i]=new Bucket();
                            groups[i].Add(entry);
                        }
                    }
                    Summary["planSlices"]=groups.Select((group,i)=>group==null ? null : Slice(i,group.Payload()["models"]))
                        .Where(slice=>slice!=null).ToArray();
                    Coverage(Summary,unpriced,boundary,missingAt);
                }
                PlanEvents.Clear();
                PlanBuckets.Clear();
            }
            public Action<List<WeeklyLogSample>> OnReadings { get; set; }
            public DateTimeOffset? ContextStart { get; set; }
            public DateTimeOffset? ContextEnd { get; set; }
            public List<WeeklyLogSample> Points = new List<WeeklyLogSample>();
            public readonly Dictionary<string, object> Summary = new Dictionary<string, object>();
            public Dictionary<long,WeeklyClassification> WeekDecisions { get; set; }
            public long StateExpiresTicks { get; private set; }
            public bool ClockChanged { get; set; }
            private sealed class Span { public long First, Last; public int Kind; }
            private struct Decline
            {
                public long First, LastLow;
                public double Opening, Low;
                public int Lows;
            }
            private readonly List<Span> spans = new List<Span>();
            private List<Span> previous;

            private readonly List<Span> reported = new List<Span>();
            private readonly Dictionary<long, bool> limits = new Dictionary<long, bool>();
            private const long MaxGap = 2 * 300 * TimeSpan.TicksPerSecond;

            public long ClockBoundary { get; private set; }
            public void ObserveBoundary(long utcTicks) { ClockBoundary = utcTicks; }
            public void ObserveLimit(DateTimeOffset at, bool reached) { limits[at.UtcTicks] = reached; }

            public void ObservePaid(long startSeconds, long endSeconds, bool vetoOnly = false)
            {
                if (endSeconds <= startSeconds) return;
                reported.Add(new Span { First = DateTimeOffset.FromUnixTimeSeconds(startSeconds).UtcTicks,
                    Last = DateTimeOffset.FromUnixTimeSeconds(endSeconds).UtcTicks, Kind = vetoOnly ? 2 : 1 });
            }

            public long[][] ConfirmedRanges(long fromSeconds = 0, long throughSeconds = long.MaxValue)
            {
                // Round both endpoints inward. Only supported timestamps leave the device.
                var result = new List<long[]>();
                for (int i = spans.Count - 1; i >= 0 && result.Count < 2000; i--)
                {
                    var span = spans[i];
                    if (span.Kind != 1) continue;
                    long first = new DateTimeOffset(span.First, TimeSpan.Zero).ToUnixTimeSeconds();
                    if (span.First % TimeSpan.TicksPerSecond != 0) first++;
                    first = Math.Max(first, fromSeconds);
                    long last = Math.Min(throughSeconds,new DateTimeOffset(span.Last, TimeSpan.Zero).ToUnixTimeSeconds());
                    if (last > first) result.Add(new[] { first, last });
                }
                result.Reverse();
                return result.ToArray();
            }

            private List<Span> AcceptedReports(DateTimeOffset start, DateTimeOffset end, List<long> barriers)
            {
                // Do not allow a peer span to bridge local evidence of an available window,
                // a reset, a balance increase, or inconsistent observations.
                var accepted = new List<Span>();
                foreach (var range in reported)
                {
                    if (range.Kind != 1) continue; // Pre-rollback evidence can only veto training.
                    range.First = Math.Max(range.First, start.UtcTicks);
                    range.Last = Math.Min(range.Last, end.UtcTicks);
                    if (range.First >= range.Last || Phase(range.First, range.First) == 0) continue;
                    int pos = barriers.BinarySearch(range.First);
                    if (pos >= 0 || (~pos < barriers.Count && barriers[~pos] <= range.Last)) continue;
                    accepted.Add(range);
                }
                // Conflicting reports cannot establish payment, but still veto calibration.
                return accepted;
            }

            private static void Coalesce(List<Span> spans)
            {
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
                    ShortReset = shortReset, Balance = Double.NaN, Official = true });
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
                int lo = FirstOverlap(spans, first);
                return lo < spans.Count && spans[lo].First <= first && last <= spans[lo].Last ? spans[lo].Kind : 2;
            }

            // Sender evidence and a whole-slot reading must agree. Never apply
            // the known part of a mixed slot to its unclassified remainder.
            public int BucketPhase(long ticks, bool crosses, bool clockGap, int sent, bool mixed)
            {
                if (crosses) return 2;
                long last=ticks+300*TimeSpan.TicksPerSecond-1;
                int phase=clockGap ? 2 : Phase(ticks,last);
                if (sent<0) return phase;
                if (sent!=2) return phase==2 || phase==sent ? sent : 2;
                if (phase!=2 && (mixed || Conflicts.Any(t=>t>=ticks && t<=last) ||
                    phase==0 && ReportedPaid(ticks,last))) return 2;
                return phase;
            }

            public long[] BucketBoundaries()
            {
                var data = new long[spans.Count * 3];
                for (int i = 0; i < spans.Count; i++)
                {
                    data[i*3] = spans[i].First;
                    data[i*3+1] = spans[i].Last;
                    data[i*3+2] = spans[i].Kind;
                }
                return data;
            }

            public bool PreviouslyPaid(long ticks)
            {
                var ranges = previous ?? spans;
                int i = FirstOverlap(ranges, ticks);
                return i < ranges.Count && ranges[i].First <= ticks && ranges[i].Kind == 1;
            }

            public readonly List<long> SegmentStarts = new List<long>();
            public readonly HashSet<long> Conflicts = new HashSet<long>();
            public bool ReportedPaid(long first, long last)
            {
                return reported.Any(r => r.First <= last && r.Last >= first);
            }
            public readonly HashSet<long> WeeklyOnly = new HashSet<long>();
            public bool OverlapsPaid(long first, long last)
            {
                for (int i = FirstOverlap(spans, first); i < spans.Count && spans[i].First <= last; i++)
                    if (spans[i].Kind == 1) return true;
                return false;
            }

            private static int FirstOverlap(List<Span> spans, long first)
            {
                int lo = 0, hi = spans.Count;
                while (lo < hi)
                {
                    int mid = lo + (hi - lo) / 2;
                    if (spans[mid].Last < first) lo = mid + 1; else hi = mid;
                }
                return lo;
            }

            private struct BillingReading
            {
                public WeeklyLogSample Point;
                public bool WeekConflict, ShortConflict, BalanceConflict, PeerResetDrift;
                public int WeeklyIndex;
            }

            private WeeklyClassification[] ResolveWeeks(List<WeeklyObservation> observations)
            {
                if (WeekDecisions==null || WeekDecisions.Count==0) return WeeklyCycleEngine.Analyze(observations);
                // A ledger can add local balance/5h observations and more weekly
                // evidence. Keep those checks, but never bootstrap a new week from
                // a clipped conflict or let it anchor the following log readings.
                var projected=new WeeklyClassification[observations.Count];
                bool extra=false;
                for (int i=0;i<observations.Count;i++)
                {
                    var p=observations[i];
                    if (p.SameTimeConflict || !WeekDecisions.TryGetValue(p.UtcTicks,out projected[i]))
                    { extra=true; continue; }
                    var status=projected[i].Status;
                    if (status==WeeklySampleStatus.Pending || status==WeeklySampleStatus.Conflict || status==WeeklySampleStatus.Expired)
                    {
                        p.SameTimeConflict=true;
                        observations[i]=p;
                    }
                }
                if (!extra) return projected;
                var combined=WeeklyCycleEngine.Analyze(observations);
                for (int i=0;i<observations.Count;i++)
                {
                    var p=observations[i];
                    if (!WeekDecisions.ContainsKey(p.UtcTicks)) continue;
                    var state=projected[i];
                    if (state.Status==WeeklySampleStatus.Pending || state.Status==WeeklySampleStatus.Conflict ||
                        !p.SameTimeConflict && combined[i].Status==WeeklySampleStatus.Confirmed)
                        combined[i]=state;
                }
                return combined;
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
                var groups = new List<BillingReading>(Points.Count);
                var weeklyObs = new List<WeeklyObservation>();
                for (int i = 0; i < Points.Count; )
                {
                    var p = Points[i++];
                    var at = new DateTimeOffset(p.UtcTicks, TimeSpan.Zero).ToUnixTimeSeconds();
                    bool capConflict = false, balanceConflict = false;
                    double maxShort = p.ShortReset;
                    bool hasLocalWeek = !p.PeerOnly && p.Reset > 0;
                    double minLocalReset = hasLocalWeek ? p.Reset : 0, maxLocalReset = hasLocalWeek ? p.Reset : 0;
                    double localUsed = hasLocalWeek ? p.Used : Double.NaN;
                    bool hasPeerWeek = p.PeerOnly && p.Reset > 0;
                    double minPeerReset = hasPeerWeek ? p.Reset : 0, maxPeerReset = hasPeerWeek ? p.Reset : 0;
                    double peerUsed = hasPeerWeek ? p.Used : Double.NaN;
                    bool peerUsedConflict = false;
                    List<double> peerResets = null;
                    if (hasPeerWeek && p.Reset > at) peerResets = new List<double> { p.Reset };
                    while (i < Points.Count && Points[i].UtcTicks == p.UtcTicks)
                    {
                        var other = Points[i++];
                        p.PeerOnly &= other.PeerOnly;
                        p.NoCredits |= other.NoCredits;
                        if (other.Reset > 0)
                        {
                            if (p.Reset > 0 && (p.Used >= 100) != (other.Used >= 100)) capConflict = true;
                            p.Official |= other.Official;
                            if (!other.PeerOnly)
                            {
                                if (!hasLocalWeek)
                                {
                                    hasLocalWeek = true;
                                    minLocalReset = maxLocalReset = other.Reset;
                                    localUsed = other.Used;
                                }
                                else
                                {
                                    if (other.Reset < minLocalReset) minLocalReset = other.Reset;
                                    if (other.Reset > maxLocalReset) maxLocalReset = other.Reset;
                                    localUsed = Math.Min(localUsed, other.Used);
                                }
                            }
                            else
                            {
                                if (!hasPeerWeek)
                                {
                                    hasPeerWeek = true;
                                    minPeerReset = maxPeerReset = other.Reset;
                                    peerUsed = other.Used;
                                    if (other.Reset > at) peerResets = new List<double> { other.Reset };
                                }
                                else
                                {
                                    if (other.Used != peerUsed) peerUsedConflict = true;
                                    if (other.Reset < minPeerReset) minPeerReset = other.Reset;
                                    if (other.Reset > maxPeerReset) maxPeerReset = other.Reset;
                                    peerUsed = Math.Min(peerUsed, other.Used);
                                    if (other.Reset > at)
                                    {
                                        if (peerResets == null) peerResets = new List<double>();
                                        if (!peerResets.Contains(other.Reset)) peerResets.Add(other.Reset);
                                    }
                                }
                            }
                            p.Used = p.Reset == 0 ? other.Used : Math.Min(p.Used, other.Used);
                            p.Reset = p.Reset == 0 ? other.Reset : Math.Min(p.Reset, other.Reset);
                        }
                        if (other.ShortReset != 0)
                        {
                            maxShort = p.ShortReset == 0 ? other.ShortReset : Math.Max(maxShort, other.ShortReset);
                            p.ShortReset = p.ShortReset == 0 ? other.ShortReset : Math.Min(p.ShortReset, other.ShortReset);
                        }
                        if (!Double.IsNaN(other.Balance))
                        {
                            if (!Double.IsNaN(p.Balance) && p.Balance != other.Balance) balanceConflict = true;
                            p.Balance = other.Balance;
                        }
                    }
                    bool shortConflict = maxShort - p.ShortReset > 1;
                    bool weekConflict = capConflict;
                    bool peerResetDrift = false;
                    int weeklyIndex = -1;
                    if (p.Reset > 0)
                    {
                        if (hasLocalWeek)
                        {
                            if (maxLocalReset - minLocalReset > 1) weekConflict = true;
                            if (hasPeerWeek && (Math.Abs(minPeerReset - minLocalReset) > 1 || Math.Abs(maxPeerReset - minLocalReset) > 1))
                                peerResetDrift = true;
                            p.Reset = minLocalReset;
                            p.Used = localUsed;
                            weeklyIndex = weeklyObs.Count;
                            weeklyObs.Add(new WeeklyObservation {
                                UtcTicks = p.UtcTicks, AtSec = at, Used = localUsed, Reset = minLocalReset,
                                IsPeer = false, Official = p.Official, SameTimeConflict = weekConflict
                            });
                        }
                        else if (hasPeerWeek)
                        {
                            double[] altResets = null;
                            weekConflict |= peerUsedConflict;
                            if (maxPeerReset - minPeerReset > 1)
                            {
                                peerResetDrift = true;
                                if (peerUsedConflict || peerResets == null || peerResets.Count == 0) weekConflict = true;
                                else altResets = peerResets.ToArray();
                            }
                            p.Reset = minPeerReset;
                            p.Used = peerUsed;
                            weeklyIndex = weeklyObs.Count;
                            weeklyObs.Add(new WeeklyObservation {
                                UtcTicks = p.UtcTicks, AtSec = at, Used = peerUsed, Reset = minPeerReset,
                                AltResets = altResets, IsPeer = true, Official = false, SameTimeConflict = weekConflict
                            });
                        }
                    }
                    groups.Add(new BillingReading {
                        Point = p, WeekConflict = weekConflict, ShortConflict = shortConflict,
                        BalanceConflict = balanceConflict, PeerResetDrift = peerResetDrift, WeeklyIndex = weeklyIndex
                    });
                }
                var weeklyAnalysis = ResolveWeeks(weeklyObs);
                WeekDecisions=null;
                long? first = null, last = null, stateAt = null;
                double opening = 0, closing = 0, previousBalance = 0, shortReset = 0, deadline = 0;
                double weekDeadline = 0, weekUsed = Double.NaN, stateDeadline = 0, stateWeekDeadline = 0;
                long lastCreditBreak = 0;
                bool weekCapped = false;
                long stateTicks = 0;
                bool conflict = false;
                string state = "unknown";
                Span current = null;
                Span paid = null;
                // A single debit or a bouncing authorization is weak evidence. Require two
                // pairs of new lows to extend the legacy estimate across partial rebounds.
                var sustained = new List<Span>();
                var lowTicks = new List<long>();
                var reversals = new List<Span>();
                var declines = new Stack<Decline>();
                var exhausted = new Stack<Decline>();
                Span run = null;
                double baseline = 0, low = 0;
                int lows = 0;
                long observed = 0;
                double beforeDecline = Double.NaN;
                long lastBalance = 0;
                for (int gi = 0; gi < groups.Count; gi++)
                {
                    var group = groups[gi];
                    var p = group.Point;
                    bool balanceConflict = group.BalanceConflict;
                    int weeklyIndex = group.WeeklyIndex;
                    var at = new DateTimeOffset(p.UtcTicks, TimeSpan.Zero).ToUnixTimeSeconds();
                    var selected = p.UtcTicks >= start.UtcTicks && p.UtcTicks <= end.UtcTicks;
                    if (group.PeerResetDrift) Conflicts.Add(p.UtcTicks);
                    bool mixed = group.WeekConflict || group.ShortConflict;
                    bool newOfficialCap = false;
                    bool holdBadgeOnly = false;
                    // The first sample after weekly expiry may carry only the 5h window.
                    bool weekChanged = weekDeadline > 0 && weekDeadline <= at;
                    if (weekChanged)
                    {
                        if (reported.Count > 0) barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)weekDeadline).UtcTicks);
                        weekDeadline = 0;
                        weekCapped = false;
                    }
                    if (weeklyIndex >= 0)
                    {
                        var cls = weeklyAnalysis[weeklyIndex];
                        if (cls.Status == WeeklySampleStatus.Pending)
                        {
                            bool reachedCheck;
                            bool shortCapSame = p.ShortReset == 0 ||
                                ((p.ShortReset > at) == (shortReset > at) && (shortReset <= 0 || Math.Abs(p.ShortReset - shortReset) <= 1));
                            bool limitOk = !limits.TryGetValue(p.UtcTicks, out reachedCheck) || reachedCheck == (weekCapped || shortReset > at);
                            bool safePendingHold = weekDeadline > 0 && weekDeadline > at && !weekChanged && !mixed && !balanceConflict &&
                                !p.NoCredits && p.Balance != 0 && shortCapSame && limitOk &&
                                (cls.EffectiveUsed >= 100) == weekCapped && (Double.IsNaN(weekUsed) || cls.EffectiveUsed >= weekUsed);
                            // A non-overlapping official week rules out carrying the
                            // old debit. The cap itself can be displayed independently.
                            newOfficialCap = safePendingHold && p.Official && weekCapped && p.Reset - weekDeadline >= 7 * 86400;
                            // Still process this point as a gap for local debits and
                            // remote ranges. Only the previous badge and its expiry survive.
                            holdBadgeOnly = safePendingHold && !newOfficialCap;
                            mixed = true;
                        }
                        else if (cls.Status == WeeklySampleStatus.Conflict || cls.Status == WeeklySampleStatus.Expired)
                        {
                            mixed = true;
                        }
                        else
                        {
                            p.Used = cls.EffectiveUsed;
                            p.Reset = cls.ConfirmedReset;
                            bool transitionChanged = cls.Status == WeeklySampleStatus.Confirmed &&
                                (cls.Transition == WeeklyTransitionKind.WeeklyReset ||
                                 cls.Transition == WeeklyTransitionKind.EarlyReset ||
                                 cls.Transition == WeeklyTransitionKind.InCycleReset);
                            weekChanged |= transitionChanged || (weekDeadline > 0 && weekCapped && cls.EffectiveUsed < 100);
                            weekUsed = cls.EffectiveUsed;
                            weekDeadline = cls.ConfirmedReset;
                            weekCapped = cls.EffectiveUsed >= 100;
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
                    }
                    if (p.ShortReset != 0) shortReset = group.ShortConflict ? Double.NaN : p.ShortReset;
                    if (balanceConflict) { conflict |= selected; p.Balance = Double.NaN; }
                    // A 5h-only reading cannot change the still-active weekly cap's deadline.
                    var capped = weekCapped || shortReset > at;
                    var until = weekCapped ? weekDeadline : shortReset > at ? shortReset : p.Reset;
                    // A weekly-only peer cannot confirm that an expired 5h cap actually reset.
                    bool reached;
                    if (limits.TryGetValue(p.UtcTicks, out reached) && capped != reached) mixed = true;
                    if (mixed || balanceConflict) Conflicts.Add(p.UtcTicks);
                    var known = !mixed && (capped ? !p.NoCredits && (Double.IsNaN(p.Balance) || p.Balance > 0) : p.Reset > at && shortReset <= 0);
                    var kind = !known ? 2 : capped ? 1 : 0;
                    // The 5h cap may remain active across a weekly reset. Neither debits
                    // nor later releases can establish evidence across that boundary.
                    var reset = current != null && (weekChanged || deadline <= at || Math.Abs(deadline - until) > 1);
                    var changed = current == null || current.Kind != kind || reset || p.UtcTicks - current.Last > MaxGap;
                    var rising = lastBalance > 0 && p.Balance > previousBalance;
                    // Zero ends chargeable evidence, but under the same cap a hold can
                    // still be released. Keep its opening only for an exact reversal.
                    bool zero = capped && !mixed && p.Balance == 0;
                    bool interrupted = reset || balanceConflict || p.UtcTicks - observed > MaxGap;
                    // Expire the old debit before deciding whether this drop opens
                    // a separate hold. A direct drop to zero can open one too.
                    if (paid != null && p.UtcTicks - Math.Max(paid.First, paid.Last) > MaxGap) paid = null;
                    if (!interrupted && (kind == 1 || zero) && run != null && lastBalance > 0 && paid == null &&
                        p.Balance < previousBalance && previousBalance < baseline)
                        declines.Push(new Decline { First = p.UtcTicks, Opening = previousBalance,
                            Low = low, Lows = lows, LastLow = run.Last });
                    if (interrupted || (!zero && kind != 1)) exhausted.Clear();
                    else if (zero && run != null)
                    {
                        exhausted.Push(new Decline { First = lows == 0 ? p.UtcTicks : run.First, Opening = baseline });
                        foreach (var decline in declines.Reverse()) exhausted.Push(decline);
                    }
                    if (zero) observed = p.UtcTicks;
                    if (changed || interrupted)
                    {
                        run = null;
                        declines.Clear();
                    }
                    if (kind == 1 && !Double.IsNaN(p.Balance))
                    {
                        long reversedFrom = 0;
                        while (exhausted.Count != 0 && p.Balance >= exhausted.Peek().Opening)
                        {
                            var hold = exhausted.Pop();
                            if (p.Balance == hold.Opening) reversedFrom = hold.First;
                        }
                        if (run != null && p.Balance >= baseline && lows > 0)
                        {
                            // A top-up above the opening balance starts a new segment.
                            // Only an exact return can undo a prior authorization.
                            // After a partial release, two consecutive debits can
                            // confirm a paid span without setting another low.
                            if (p.Balance == baseline)
                            {
                                if (lows >= 4) sustained.RemoveAt(sustained.Count - 1);
                                reversedFrom = run.First;
                            }
                            declines.Clear();
                            run = null;
                        }
                        while (declines.Count != 0 && p.Balance >= declines.Peek().Opening)
                        {
                            var decline = declines.Pop();
                            if (p.Balance != decline.Opening) continue;
                            reversedFrom = decline.First;
                            // Released lows cannot turn a short hold into sustained spend.
                            if (lows >= 4 && decline.Lows < 4) sustained.RemoveAt(sustained.Count - 1);
                            low = decline.Low;
                            lows = decline.Lows;
                            run.Last = decline.LastLow;
                        }
                        if (reversedFrom != 0)
                        {
                            // A later outer release subsumes its nested releases.
                            while (reversals.Count != 0 && reversals[reversals.Count-1].First >= reversedFrom)
                                reversals.RemoveAt(reversals.Count-1);
                            reversals.Add(new Span { First = reversedFrom, Last = p.UtcTicks });
                        }
                        if (run == null || (lows == 0 && p.Balance > baseline))
                        {
                            run = new Span { Kind = 1 };
                            baseline = low = p.Balance;
                            lows = 0;
                        }
                        else if (p.Balance < low)
                        {
                            // Later lows may bridge a rebound, never the flat period before the first debit.
                            if (lows == 0) run.First = p.UtcTicks;
                            low = p.Balance;
                            run.Last = p.UtcTicks;
                            lowTicks.Add(p.UtcTicks);
                            if (++lows == 4) sustained.Add(run);
                        }
                        observed = p.UtcTicks;
                    }
                    if (reported.Count > 0)
                    {
                        if (current != null && deadline > 0 && deadline <= at)
                            barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)deadline).UtcTicks);
                        if (kind != 1 || reset || rising || balanceConflict) barriers.Add(p.UtcTicks);
                    }
                    // Points are chronological. Only the last contradiction through the selected
                    // endpoint can veto a recent badge. A top-up alone doesn't restore quota.
                    if (!holdBadgeOnly && p.UtcTicks <= end.UtcTicks && (kind != 1 || weekChanged || balanceConflict ||
                        (reset && current.Kind == 1))) lastCreditBreak = p.UtcTicks;
                    if (changed)
                    {
                        // A request reporting the first new reading may have straddled the change.
                        if (current != null && current.Kind == 0 && current.First <= current.Last) spans.Add(current);
                        current = new Span { First = p.UtcTicks + (current != null ? 1 : 0), Kind = kind };
                    }
                    current.Last = p.UtcTicks;
                    deadline = until;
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
                        // Require two capped decreases, counting only their observed interval.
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
                    if (selected && !holdBadgeOnly)
                    {
                        // Display cap status separately from whether Credits can be charged.
                        state = kind == 0 ? "included" : newOfficialCap || (!mixed && capped) ? "capped" : "unknown";
                        stateAt = at; stateTicks = p.UtcTicks; stateDeadline = deadline; stateWeekDeadline = weekDeadline;
                    }
                }
                if (current != null && current.Kind == 0 && current.First <= current.Last) spans.Add(current);
                List<Span> remote = null;
                if (reported.Count > 0)
                {
                    var through = ContextEnd ?? end;
                    if (deadline > 0 && deadline <= through.ToUnixTimeSeconds())
                        barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)deadline).UtcTicks);
                    if (weekDeadline > 0 && weekDeadline <= through.ToUnixTimeSeconds())
                        barriers.Add(DateTimeOffset.FromUnixTimeSeconds((long)weekDeadline).UtcTicks);
                    barriers.Sort();
                    remote = AcceptedReports(ContextStart ?? start, through, barriers);
                }
                if (sustained.Count != 0 || reversals.Count != 0)
                {
                    var original = remote == null ? spans : spans.Concat(remote);
                    previous = original.Select(s => new Span { First = s.First, Last = s.Last, Kind = s.Kind }).ToList();
                    if (remote != null) Coalesce(previous);
                    // A local reversal only withdraws locally inferred debit intervals.
                    int r = 0;
                    if (reversals.Count != 0) spans.RemoveAll(s => {
                        while (r < reversals.Count && reversals[r].Last < s.First) r++;
                        return s.Kind == 1 && r < reversals.Count && reversals[r].First <= s.First && s.Last <= reversals[r].Last;
                    });
                    // Require four fresh lows within each uninterrupted stretch.
                    // Flat samples can preserve reversal history, never debit continuity.
                    r = 0;
                    foreach (var range in sustained)
                    {
                        long from = range.First, through = 0;
                        int count = 0;
                        while (r < reversals.Count && reversals[r].Last < from) r++;
                        for (int j = lowTicks.BinarySearch(from); j < lowTicks.Count && lowTicks[j] <= range.Last; j++)
                        {
                            long tick = lowTicks[j];
                            int prior = r;
                            while (r < reversals.Count && reversals[r].Last < tick) r++;
                            if (count != 0 && (prior != r || tick - through > MaxGap))
                            {
                                if (count >= 4) spans.Add(new Span { First = from, Last = through, Kind = 1 });
                                count = 0;
                            }
                            if (r < reversals.Count && tick >= reversals[r].First) continue;
                            if (count++ == 0) from = tick;
                            through = tick;
                        }
                        if (count >= 4) spans.Add(new Span { First = from, Last = through, Kind = 1 });
                    }
                }
                if (remote != null) spans.AddRange(remote);
                if (remote != null || sustained.Count > 0) Coalesce(spans);
                limits.Clear();
                var paired = first.HasValue && last > first;
                Summary["firstAt"] = first;
                Summary["lastAt"] = last;
                Summary["balanceDrop"] = paired ? (double?)Math.Round(opening - closing, 6) : null;
                Summary["partial"] = !paired || conflict || first > start.ToUnixTimeSeconds() || last < end.ToUnixTimeSeconds();
                var endSeconds = end.ToUnixTimeSeconds();
                var maxSeconds = DateTimeOffset.MaxValue.ToUnixTimeSeconds();
                if (!stateAt.HasValue || !(stateDeadline > endSeconds && stateDeadline <= maxSeconds) ||
                    end.UtcTicks - stateTicks > MaxGap) state = "unknown";
                if (state != "unknown")
                {
                    // The reset instant is excluded, whereas MaxGap itself is still valid.
                    StateExpiresTicks = Math.Min(DateTimeOffset.FromUnixTimeSeconds((long)stateDeadline).UtcTicks - 1,
                        stateTicks + MaxGap);
                }
                if (state == "capped" && (stateWeekDeadline == 0 ||
                    (stateWeekDeadline > endSeconds && stateWeekDeadline <= maxSeconds)))
                {
                    // Use the final, non-revoked intervals. Never extend an interval or use a
                    // later reading as the timestamp of payment in a historical selection.
                    for (int i = spans.Count - 1; i >= 0; --i)
                    {
                        var span = spans[i];
                        if (span.Kind != 1 || span.First > end.UtcTicks) continue;
                        long paidEnd = Math.Min(span.Last, end.UtcTicks);
                        if (paidEnd <= lastCreditBreak || end.UtcTicks - paidEnd > MaxGap) break;
                        state = "credits";
                        StateExpiresTicks = Math.Min(StateExpiresTicks, paidEnd + MaxGap);
                        if (stateWeekDeadline > 0)
                            StateExpiresTicks = Math.Min(StateExpiresTicks, DateTimeOffset.FromUnixTimeSeconds((long)stateWeekDeadline).UtcTicks - 1);
                        break;
                    }
                }
                Summary["stateAt"] = stateAt;
                Summary["state"] = state;
                if (OnReadings != null) OnReadings(Points);
                OnReadings = null;
                Points = null;
                LoadHistory = null;
            }
        }
        private sealed class TurnRecord { public string Root, Thread, Response, Key; public int Line; }
        private struct TurnActivity { public string Root; public bool Active; public DateTimeOffset? At; }
        // The promotion ends on a UTC five-minute boundary, so the same cutoff works
        // for local events and for peers' UTC buckets without changing the wire format.
        public struct PromoUltrafast
        {
            public static readonly long EndTicks = new DateTimeOffset(2027, 3, 1, 8, 0, 0, TimeSpan.Zero).UtcTicks;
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
                if (ByTier == null) ByTier = new Counts[4];
                var bucket = ByTier[tier];
                if (bucket == null) ByTier[tier] = bucket = new Counts();
                checked { bucket.Input += usage.Input; bucket.Cached += usage.Cached; bucket.Written += usage.Written; bucket.Output += usage.Output; }
                bucket.WriteKnown &= usage.WriteKnown;
            }
        }
        public sealed class RetainedUsage
        {
            public string Checkpoint { get; set; }
            public readonly HashSet<long> Slots=new HashSet<long>();
            public readonly List<Tuple<string,long[],int>> Rows=new List<Tuple<string,long[],int>>();
        }
        private sealed class Bucket
        {
            private readonly SortedDictionary<string, ModelCounts> models = new SortedDictionary<string, ModelCounts>(StringComparer.Ordinal);
            private readonly SortedDictionary<string, Dictionary<string, object>> issues = new SortedDictionary<string, Dictionary<string, object>>(StringComparer.Ordinal);
            private int events;
            private bool partial;
            public void MarkPartial() { partial=true; }
            public long FirstUsage = Int64.MaxValue, FirstBillable = Int64.MaxValue, LastUsage;
            public void Add(Entry entry, int count=1, bool retained=false)
            {
                FirstUsage = Math.Min(FirstUsage, entry.At.UtcTicks);
                if (entry.Model!="codex-auto-review") FirstBillable=Math.Min(FirstBillable, entry.At.UtcTicks);
                LastUsage = Math.Max(LastUsage, entry.At.UtcTicks);
                ModelCounts sum;
                if (!models.TryGetValue(entry.Model, out sum)) { sum = new ModelCounts(); models[entry.Model] = sum; }
                sum.Add(entry.Usage, entry.ServiceTier);
                if (entry.ServiceTier == TierUltrafast && entry.At.UtcTicks < PromoUltrafast.EndTicks)
                    sum.Promo.Add(entry.Usage.Input, entry.Usage.Cached, entry.Usage.Output);
                events=checked(events+count);
                partial |= retained;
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
                    if (acc.ByTier != null && (acc.ByTier[TierFast] != null || acc.ByTier[TierUltrafast] != null || acc.ByTier[TierUnknown] != null))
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
        private static List<Issue> Issues;
        private static Entry[] Timeline;
        // Local only. 32 base64 characters hold the exact expiry timestamp
        // and a digest of the event and its accepted classification.
        private static string EventStamp(Entry e, string model, string response, byte? tier=null, Counts usage=null)
        {
            var value=String.Join("\0",e.Key,response,(usage??e.Usage).Key,model,(tier??e.ServiceTier).ToString(CultureInfo.InvariantCulture));
            var data=Digest(System.Text.Encoding.UTF8.GetBytes(value));
            BitConverter.GetBytes(e.At.UtcTicks).CopyTo(data,16);
            return Convert.ToBase64String(data,0,24);
        }
        private static string AcceptedStamp(Entry e)
        {
            // Catch-ups can span model changes. They are already unpriced
            // on the wire, regardless of the last visible model.
            return EventStamp(e,e.ServiceTier==TierUnknown && e.LastKey!=e.Usage.Key ? "unknown" : e.Model,e.Response);
        }
        internal sealed class SyncEvidence
        {
            public string Checkpoint, Echoes;
            public long LedgerRevision;
            public HashSet<string> Reassigned, Pending;
            public Func<int,Entry> ConfirmedAt;
            public IEnumerable<Tuple<long,string,long,long>> TierlessReadings;
            // Local-only companion to each 32-character stamp. Keep the counter
            // stream identifiable even when its endpoint disappears on rescan.
            public const int ChainWidth=12;
            public string Chains;
            public enum Match { None, Moved, Extended }
            public Func<int,long,string,Match> MatchReading;
            public Func<int,long,long[],HashSet<string>,Func<long,IEnumerable<long[]>>,bool> CoversRun;
            public readonly Dictionary<string,long> Repeated = new Dictionary<string,long>(StringComparer.Ordinal);
            public Lazy<Dictionary<string,string>> Corrections;
            public Func<string,long,HashSet<string>,Func<long,IEnumerable<string>>,Action<long,long>,bool> CoversCorrection;
            public bool Covers(string previous, DateTimeOffset cutoff, string priorEchoes=null,
                HashSet<long> gaps=null, Func<long,IEnumerable<string>> previousModels=null, Action<long,long> link=null,
                string previousChains=null, Func<long,IEnumerable<long[]>> previousRows=null)
            {
                if (previous.Length%32!=0) throw new InvalidDataException();
                if (Checkpoint.StartsWith(previous,StringComparison.Ordinal)) return true;
                var available=new HashSet<string>(StringComparer.Ordinal);
                var missingEnds=new Dictionary<string,long>(StringComparer.Ordinal);
                var lost=new List<int>();
                var legacyEnds=new HashSet<long>();
                for (int i=0;i<Checkpoint.Length;i+=32) available.Add(Checkpoint.Substring(i,32));
                // The archive may outlive the file containing the first reading.
                // Use only timestamp pairs verified together in the previous scan.
                var alternatives=new Dictionary<string,string>(StringComparer.Ordinal);
                if (priorEchoes!=null && priorEchoes.Length%64==0)
                    for (int i=0;i<priorEchoes.Length;i+=64)
                    {
                        string echo=priorEchoes.Substring(i+32,32);
                        if (available.Contains(echo)) alternatives[priorEchoes.Substring(i,32)]=echo;
                    }
                for (int i=0;i<previous.Length;i+=32)
                {
                    string id=previous.Substring(i,32), corrected;
                    if (available.Remove(id) || Reassigned!=null && Reassigned.Contains(id)) continue;
                    long ticks=BitConverter.ToInt64(Convert.FromBase64String(id),16);
                    if (ticks<cutoff.UtcTicks) continue;
                    // The exact original receipt still exists. Its missing owner
                    // freezes this slot, not the subsequent cumulative stream.
                    if (Pending!=null && Pending.Contains(id))
                    {
                        if (gaps==null) return false;
                        gaps.Add(new DateTimeOffset(ticks,TimeSpan.Zero).ToUnixTimeSeconds()/300*300);
                        continue;
                    }
                    long kept;
                    if (Repeated.TryGetValue(id,out kept))
                    {
                        if (link!=null) link(ticks,kept);
                        continue;
                    }
                    if (alternatives.TryGetValue(id,out corrected) && available.Remove(corrected) ||
                        Corrections.Value.TryGetValue(id,out corrected) && available.Remove(corrected))
                    {
                        if (link!=null) link(ticks,BitConverter.ToInt64(Convert.FromBase64String(corrected),16));
                        continue;
                    }
                    if (CoversCorrection(id,ticks,available,previousModels,link)) continue;
                    if (gaps==null) return false;
                    lost.Add(i);
                }
                // Only unmatched readings can replace a missing receipt. A shared
                // endpoint rules out earlier losses on this cumulative stream.
                var candidates=new List<int>();
                var lower=new Dictionary<int,long>();
                var anchors=new Dictionary<string,long>(StringComparer.Ordinal);
                if (lost.Count!=0 && available.Count!=0)
                {
                    for (int i=0;i<Checkpoint.Length;i+=32)
                    {
                        var stamp=Checkpoint.Substring(i,32);
                        var chain=Chains.Substring(i/32*ChainWidth,ChainWidth);
                        if (!available.Contains(stamp))
                            anchors[chain]=BitConverter.ToInt64(Convert.FromBase64String(stamp),16);
                        else
                        {
                            long anchor;
                            anchors.TryGetValue(chain,out anchor);
                            lower[i]=anchor;
                            candidates.Add(i);
                        }
                    }
                }
                var byStream=candidates.ToLookup(j=>Chains.Substring(j/32*ChainWidth,ChainWidth));
                if (previousRows!=null && previousChains!=null && lost.Count>1 && candidates.Count>0)
                {
                    // A single cumulative reading may replace several consecutive
                    // receipts. Require a shared starting point and all three
                    // counters to balance before retiring the old slots.
                    var original=new Lazy<HashSet<string>>(()=>new HashSet<string>(
                        Enumerable.Range(0,previous.Length/32).Select(k=>previous.Substring(k*32,32))));
                    foreach (var run in lost.Where(k=>previousChains[k/32*ChainWidth]!='-')
                        .GroupBy(k=>previousChains.Substring(k/32*ChainWidth,ChainWidth)).Where(g=>g.Count()>1).ToList())
                    {
                        if (!byStream.Contains(run.Key)) continue;
                        var times=run.Select(k=>BitConverter.ToInt64(Convert.FromBase64String(previous.Substring(k,32)),16)).ToArray();
                        int j=byStream[run.Key].First();
                        var stamp=Checkpoint.Substring(j,32);
                        long at=BitConverter.ToInt64(Convert.FromBase64String(stamp),16);
                        if (lower[j]==0 || times.Min()<=lower[j] || times.Max()>=at ||
                            !CoversRun(j/32,lower[j],times,original.Value,previousRows)) continue;
                        available.Remove(stamp);
                        foreach (long t in times) if (link!=null) link(t,at);
                        var accepted=new HashSet<int>(run);
                        lost.RemoveAll(accepted.Contains);
                    }
                }
                foreach (int i in lost)
                {
                    var id=previous.Substring(i,32);
                    long ticks=BitConverter.ToInt64(Convert.FromBase64String(id),16);
                    var chain=previousChains==null || previousChains[i/32*ChainWidth]=='-' ? null :
                        previousChains.Substring(i/32*ChainWidth,ChainWidth);
                    bool covered=false;
                    foreach (int j in chain==null ? candidates : byStream[chain])
                    {
                        if (ticks<lower[j]) continue;
                        var stamp=Checkpoint.Substring(j,32);
                        if (!available.Contains(stamp)) continue;
                        var match=MatchReading(j/32,ticks,id);
                        if (match==Match.None) continue;
                        // A shifted reading proves the endpoint, not the new
                        // timestamp. Keep the old slot until both copies agree.
                        if (match==Match.Moved) gaps.Add(new DateTimeOffset(ticks,TimeSpan.Zero).ToUnixTimeSeconds()/300*300);
                        available.Remove(stamp);
                        if (link!=null) link(ticks,BitConverter.ToInt64(Convert.FromBase64String(stamp),16));
                        covered=true;
                        break;
                    }
                    if (covered) continue;
                    gaps.Add(new DateTimeOffset(ticks,TimeSpan.Zero).ToUnixTimeSeconds()/300*300);
                    if (chain==null) legacyEnds.Add(ticks);
                    else
                    {
                        long last;
                        if (!missingEnds.TryGetValue(chain,out last) || last<ticks) missingEnds[chain]=ticks;
                    }
                }
                // Legacy checkpoints don't identify the counter stream. A
                // changed endpoint at the same instant can veto its new parts,
                // but a timestamp alone must never approve a replacement.
                if (link!=null && available.Count!=0 && legacyEnds.Count!=0)
                    for (int i=0;i<Checkpoint.Length;i+=32)
                    {
                        var stamp=Checkpoint.Substring(i,32);
                        if (!available.Contains(stamp)) continue;
                        long ticks=BitConverter.ToInt64(Convert.FromBase64String(stamp),16);
                        if (!legacyEnds.Contains(ticks)) continue;
                        string chain=Chains.Substring(i/32*ChainWidth,ChainWidth);
                        long last;
                        if (!missingEnds.TryGetValue(chain,out last) || last<ticks) missingEnds[chain]=ticks;
                    }
                // If both copies changed their intermediate counters, a direct
                // split may no longer be provable. Don't add new fragments on
                // top of an unmatched total from the same stream.
                if (link!=null && available.Count!=0 && missingEnds.Count!=0)
                {
                    for (int i=0;i<Checkpoint.Length;i+=32)
                    {
                        var chain=Chains.Substring(i/32*ChainWidth,ChainWidth);
                        long last;
                        if (!missingEnds.TryGetValue(chain,out last)) continue;
                        var stamp=Checkpoint.Substring(i,32);
                        long ticks=BitConverter.ToInt64(Convert.FromBase64String(stamp),16);
                        if (available.Contains(stamp)) link(last,ticks);
                        else if (ticks>last) missingEnds.Remove(chain);
                    }
                }
                return gaps==null || gaps.Count==0;
            }
        }
        private static List<KeyValuePair<Entry,Entry>> Reclassified;
        private static List<KeyValuePair<Entry,Entry>> RepeatedReadings;
        private enum PaginationLookupIssue { None, MissingPredecessor, CoordinateMismatch, CopyConflict }
        private static Dictionary<Issue, PaginatedReconciliationCandidate> PaginatedReconciliations;
        private static Dictionary<Issue, BoundedPriorUnknownCheck> BoundedPriorUnknowns;
        private static Dictionary<string, PaginationLookupIssue> PaginationSeamIssues;
        private static HashSet<string> PaginationClearedInMerge;
        private static HashSet<string> reassigned, pendingStamps;
        private static SyncEvidence Evidence;
        private static int BucketStart, BucketEnd;
        private static long[] BucketBoundaries;
        private static Dictionary<string, object> BucketRows;
        // Manual queries may reload the index long after the activity watcher went to sleep.
        private static bool Idle;
        private const int ManualCacheMs = 120000;
        private static long ManualCacheDue;
        private static readonly Timer ManualCacheTimer = new Timer(_ => ReleaseCache(true), null, Timeout.Infinite, Timeout.Infinite);

        private static void ClearMerged()
        {
            MergedVersion = -1;
            MergedAccountKey = null;
            Selected = null;
            History = null;
            Inherited = null;
            Issues = null;
            Timeline = null;
            reassigned = pendingStamps = null;
            Reclassified = null;
            RepeatedReadings = null;
            PaginatedReconciliations = null;
            BoundedPriorUnknowns = null;
            PaginationSeamIssues = null;
            PaginationClearedInMerge = null;
            Evidence = null;
            BucketRows = null;
            BucketBoundaries = null;
        }

        // Leave bursts of queries hot. Between bursts keep only memory-resident
        // index frames, without checkpointing, touching source files or losing tails.
        private const int CompactDelay=12000;
        private static long CompactDue;
        private static bool Dormant;
        private static readonly Timer CompactTimer=new Timer(_=>CompactAfterBurst(),null,Timeout.Infinite,Timeout.Infinite);

        private static void CompactAfterBurst()
        {
            lock (Gate)
            {
                if (Root==null || Dormant) return;
                long remaining=CompactDue-IndexClock.ElapsedMilliseconds;
                if (remaining>0) { CompactTimer.Change((int)remaining,Timeout.Infinite); return; }
                // In the host, only a foreground panel can own a local index.
                // Workers own the durable checkpoint, so drop this temporary view completely.
                if (ReadOnlyIndex && !WorkerIndex)
                {
                    if (UseLedger) CloseLedgerQuery();
                    Root=null;
                    Logs.Clear();
                    ScanDirectories=new string[0];
                    ClearMerged();
                }
                else CompactLogs();
            }
            System.Runtime.GCSettings.LargeObjectHeapCompactionMode=System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;
            GC.Collect(GC.MaxGeneration,GCCollectionMode.Forced,true,true);
        }

        private static void CompactLogs()
        {
            var logs=Logs.Values.Where(l=>l.ColdFrame==null && l.Anchor!=null && !l.Updating && l.VerifyAfter==0).ToArray();
            System.Threading.Tasks.Parallel.For(0,logs.Length,new System.Threading.Tasks.ParallelOptions { MaxDegreeOfParallelism=2 },i=>{
                var log=logs[i];
                if (log.CachedFrame!=null)
                {
                    var cursor=ActivityCursor(log);
                    cursor.ColdFrame=log.CachedFrame;
                    cursor.ColdUntil=DateTimeOffset.MaxValue;
                    cursor.IndexDirty=log.IndexDirty;
                    cursor.FrameLength=log.FrameLength;
                    logs[i]=cursor;
                }
                else logs[i]=PackSummary(log,DateTimeOffset.MaxValue);
            });
            foreach (var log in logs) Logs[log.FileKey]=log;
            ClearMerged();
            Dormant=true;
        }

        private static void ResumeLogs()
        {
            if (Dormant)
            {
                foreach (var cursor in Logs.Values.Where(l=>l.ColdUntil==DateTimeOffset.MaxValue).ToArray())
                {
                    var log=Expand(cursor);
                    log.CachedFrame=cursor.ColdFrame;
                    Logs[log.FileKey]=log;
                }
                Dormant=false;
            }
            if (!WorkerIndex && (ReadOnlyIndex || Logs.Count>=500 || IndexBytes>=16*1024*1024))
            {
                CompactDue=IndexClock.ElapsedMilliseconds+CompactDelay;
                CompactTimer.Change(CompactDelay,Timeout.Infinite);
            }
        }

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
                    if (UseLedger) { LocalOnly=localOnly; return ScanLedger(Path.GetFullPath(root)); }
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
                if (UseLedger) CloseLedgerQuery();
                if (Root == null) return;
                FinishIndexSession();
                Root = null;
                Logs.Clear();
                ScanDirectories = new string[0];
                CompactTimer.Change(Timeout.Infinite,Timeout.Infinite);
                Dormant=false;
                ClearMerged();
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
            bool syncBuckets = false, string accountKey = null, Billing billing = null, Billing syncBilling = null,
            Func<long,long,RetainedUsage> retained = null, Dictionary<string,object> quality = null)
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
            var earliestDay = first.AddDays(-1).Ticks;
            var latestDay = last.AddDays(2).Ticks;
            var left = hasInterval ? Math.Min(earliestDay, selectedStart.UtcTicks) : earliestDay;
            var right = hasInterval ? Math.Max(latestDay, selectedEnd.UtcTicks + 1) : latestDay;
            // Remote history is protected independently. Never use an old account's
            // aggregate to replace an exact local ledger query.
            var held=UseLedger || retained==null || syncBuckets || accountKey==null || localOnly ? null : retained(left,right);
            lock (Gate)
            {
                root = Path.GetFullPath(root);
                if (!localOnly && !Directory.Exists(root)) throw new DirectoryNotFoundException();
                LocalZone = zone;
                var readErrors = new System.Collections.Concurrent.ConcurrentBag<string>();
                HashSet<string> present;
                if (UseLedger) present=LoadLedger(root,accountKey,left,right,requestedIds,syncBuckets,quality,now);
                else
                {
                    present = RefreshLogs(root, localOnly, readErrors);
                    // A PUT replaces the entire remote snapshot. Never publish a partial filesystem scan.
                    if (syncBuckets && !readErrors.IsEmpty) throw new IOException("Usage logs unavailable");
                    RestoreArchives(accountKey==null || requestedIds!=null ? 0 : left);
                    if (accountKey!=null) RefreshCycles(accountKey);
                    if (MergedVersion != ScanVersion || MergedAccountKey != accountKey)
                        Merge(present, accountKey);
                }
                var selected = Selected;
                var history = History;
                var inherited = Inherited;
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
                    if (log.WeeklySamples != null)
                    {
                        foreach (var sample in log.WeeklySamples)
                        {
                            if (accountKey!=null && SampleOwner(log,sample)!=accountKey) continue;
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
                if (turnIds != null) return TurnPayload(turnIds, selected, present, queryIssues, history, inherited);
                if (conversationTurnIds != null) return ConversationPayload(conversationTurnIds, selected, present, queryIssues, history, inherited);
                var overall = new Bucket();
                var intervalBucket = hasInterval ? new Bucket() : null;
                var split = billing == null ? null : new[] { new Bucket(), new Bucket(), new Bucket() };
                var previousCredits = billing == null ? null : new Bucket();
                if (billing != null) billing.Resolve(selectedStart, selectedEnd);
                var intervalDays = hasInterval ? new SortedDictionary<DateTime, Bucket>() : null;
                var days = new SortedDictionary<DateTime, Bucket>();
                HashSet<Entry> verifiedInterval=null;
                if (held!=null)
                {
                    // A slot total cannot be prorated. Its individual receipts can
                    // still prove which original entries survived a partial restore.
                    var receipts=new Dictionary<long,Dictionary<string,long>>();
                    if (held.Checkpoint!=null) for (int i=0;i<held.Checkpoint.Length;i+=32)
                    {
                        var stamp=held.Checkpoint.Substring(i,32);
                        long ticks=BitConverter.ToInt64(Convert.FromBase64String(stamp),16);
                        long slot=new DateTimeOffset(ticks,TimeSpan.Zero).ToUnixTimeSeconds()/300*300;
                        if (!held.Slots.Contains(slot)) continue;
                        Dictionary<string,long> saved;
                        if (!receipts.TryGetValue(slot,out saved)) receipts[slot]=saved=new Dictionary<string,long>();
                        saved[stamp]=ticks;
                    }
                    verifiedInterval=new HashSet<Entry>();
                    var intervalSlots=new HashSet<long>();
                    var totals=held.Rows.GroupBy(r=>r.Item2[0]).ToDictionary(g=>g.Key,g=>g.Sum(r=>r.Item2[7]));
                    var verified=new Dictionary<long,List<Entry>>();
                    foreach (var slot in totals.Keys)
                    {
                        Dictionary<string,long> saved;
                        if (!receipts.TryGetValue(slot,out saved) || saved.Count!=totals[slot]) continue;
                        var at=DateTimeOffset.FromUnixTimeSeconds(slot);
                        var until=at.AddMinutes(5);
                        var exact=verified[slot]=new List<Entry>();
                        for (int i=LowerBound(at.UtcTicks);i<Timeline.Length && Timeline[i].At<until;i++)
                            if (saved.ContainsKey(AcceptedStamp(Timeline[i]))) exact.Add(Timeline[i]);
                    }
                    // Never replay a held aggregate that includes an event proven to
                    // belong to a different account. Keep unrelated gaps protected.
                    if (reassigned.Count>0)
                        foreach (var pair in receipts)
                            if (pair.Value.Keys.Any(reassigned.Contains)) held.Slots.Remove(pair.Key);
                    // Release a restored archive even while sharing is paused.
                    // Until then, an extra entry may be a move from another slot.
                    if (totals.Count>0 && totals.All(p=>verified.ContainsKey(p.Key) && verified[p.Key].Count==p.Value))
                        held.Slots.Clear();
                    foreach (var slot in held.Slots.ToArray())
                    {
                        var at=DateTimeOffset.FromUnixTimeSeconds(slot);
                        var until=at.AddMinutes(5);
                        List<Entry> matched;
                        if (verified.TryGetValue(slot,out matched))
                        {
                            var saved=receipts[slot];
                            if (matched.Count==saved.Count && LowerBound(until.UtcTicks)-LowerBound(at.UtcTicks)==matched.Count)
                            {
                                held.Slots.Remove(slot);
                                continue;
                            }
                            if (!hasInterval || at>selectedEnd || until<=selectedStart) continue;
                            int inside=saved.Values.Count(t=>t>startTicks && t<=endTicks);
                            if (inside==saved.Count) intervalSlots.Add(slot);
                            else
                            {
                                var exact=matched.Where(e=>e.At>selectedStart && e.At<=selectedEnd).ToList();
                                verifiedInterval.UnionWith(exact);
                                int live=LowerBound(Math.Min(until.UtcTicks,endTicks+1))-LowerBound(Math.Max(at.UtcTicks,startTicks+1));
                                if (exact.Count==inside && live==inside) continue;
                            }
                        }
                        else if (!hasInterval || at>=selectedEnd || until<=selectedStart) continue;
                        else if (at>selectedStart && until<=selectedEnd) intervalSlots.Add(slot);
                        intervalBucket.MarkPartial();
                        DayBucket(intervalDays,TimeZoneInfo.ConvertTime(at,zone).Date).MarkPartial();
                    }
                    var classified=new HashSet<long>(held.Rows.Where(r=>r.Item3!=2).Select(r=>r.Item2[0]));
                    foreach (var saved in held.Rows)
                    {
                        var r=saved.Item2;
                        if (!held.Slots.Contains(r[0])) continue;
                        var at=DateTimeOffset.FromUnixTimeSeconds(r[0]);
                        var day=TimeZoneInfo.ConvertTime(at,zone).Date;
                        var e=new Entry { At=at, Model=saved.Item1, ServiceTier=(byte)r[8],
                            Usage=new Counts { Input=r[2], Cached=r[3], Written=r[4], WriteKnown=r[5]==1, Output=r[6] } };
                        int count=checked((int)r[7]);
                        if (day>=first && day<=last)
                        {
                            overall.Add(e,count,true);
                            DayBucket(days,day).Add(e,count,true);
                        }
                        if (!intervalSlots.Contains(r[0])) continue;
                        intervalBucket.Add(e,count,true);
                        DayBucket(intervalDays,day).Add(e,count,true);
                        if (billing!=null)
                        {
                            int phase=billing.BucketPhase(at.UtcTicks,at.AddSeconds(300)>selectedEnd,false,
                                saved.Item3,classified.Contains(r[0]));
                            split[phase].Add(e,count,true);
                            if (phase==0 && e.Model!="codex-auto-review") billing.PlanBuckets.Add(e);
                        }
                    }
                }
                if (!syncBuckets) for (int i = LowerBound(left), endIndex = LowerBound(right); i < endIndex; i++)
                {
                    var entry = Timeline[i];
                    bool retainedSlot=held!=null && held.Slots.Contains(entry.At.ToUnixTimeSeconds()/300*300);
                    if (retainedSlot && !verifiedInterval.Contains(entry)) continue;
                    var inInterval = hasInterval && entry.At > selectedStart && entry.At <= selectedEnd;
                    var entryDay = TimeZoneInfo.ConvertTime(entry.At, zone).Date;
                    if (inInterval)
                    {
                        intervalBucket.Add(entry);
                        DayBucket(intervalDays, entryDay).Add(entry);
                        if (billing != null)
                        {
                            int phase=billing.Phase(entry.At.UtcTicks, entry.At.UtcTicks);
                            split[phase].Add(entry);
                            if (phase==0 && entry.Model!="codex-auto-review") billing.PlanEvents.Add(entry);
                            if (billing.PreviouslyPaid(entry.At.UtcTicks)) previousCredits.Add(entry);
                        }
                    }
                    if (!entry.Usage.WriteKnown && (inInterval || (entryDay >= first && entryDay <= last)))
                        queryIssues.Add(new Issue { Code = "CACHE_WRITE_UNRECORDED", Key = entry.Key,
                        Day = entryDay, At = entry.At, Missing = 0, AffectsTotals = false });
                    if (retainedSlot || entryDay < first || entryDay > last) continue;
                    overall.Add(entry);
                    DayBucket(days, entryDay).Add(entry);
                }
                // The same reading may be copied across sessions with different
                // predecessors. Report it once, using the widest unresolved range
                // (an unknown start sorts first), independent of file or SQL order.
                var baselines = new Dictionary<string, Issue>();
                foreach (var issue in queryIssues)
                {
                    if (!issue.NeedsBaseline) continue;
                    Issue prior;
                    if (!baselines.TryGetValue(issue.Key, out prior) ||
                        Nullable.Compare(issue.Since, prior.Since) < 0 ||
                        (Nullable.Compare(issue.Since, prior.Since) == 0 && !issue.InitialBalance && prior.InitialBalance))
                        baselines[issue.Key] = issue;
                }
                var issueKeys = new HashSet<string>();
                var wholeDays = syncBuckets ? new HashSet<DateTime>() : null;
                var explicitWholeDays = syncBuckets ? new SortedSet<DateTime>() : null;
                var gapSlots = syncBuckets ? new SortedSet<long>() : null;
                var exactGapSlots = syncBuckets ? new SortedSet<long>() : null;
                var boundedGapRanges = syncBuckets ? new List<long[]>() : null;
                var initialGapSlots = syncBuckets ? new SortedSet<long>() : null;
                long? hardOpenGapUntil = null;
                Action<DateTime> blockDay=day=>wholeDays.Add(day);
                Action<long> blockSlot=slot=>gapSlots.Add(new DateTimeOffset(slot*5*TimeSpan.TicksPerMinute,TimeSpan.Zero).ToUnixTimeSeconds());
                Action<long,long,bool,bool,bool> recordRange=(firstSlot,lastSlot,isPrefix,open,initial)=>{
                    const long width=5*TimeSpan.TicksPerMinute;
                    long to=new DateTimeOffset(lastSlot*width,TimeSpan.Zero).ToUnixTimeSeconds();
                    if (!isPrefix) exactGapSlots.Add(to);
                    else if (open)
                    {
                        if (initial) initialGapSlots.Add(to);
                        else hardOpenGapUntil=hardOpenGapUntil.HasValue ? Math.Max(hardOpenGapUntil.Value,to) : to;
                    }
                    else boundedGapRanges.Add(new[]{new DateTimeOffset(firstSlot*width,TimeSpan.Zero).ToUnixTimeSeconds(),to});
                };
                long accountTokens=0, sourceTokens=0, openBaselineTokens=0, boundedBaselineTokens=0;
                int accountEvents=0, sourceEvents=0, openBaselineGaps=0, boundedBaselineGaps=0;
                var gapReasons = syncBuckets && quality != null ? new Dictionary<string, int>(StringComparer.Ordinal) : null;
                Action<string> bumpGapReason = code => {
                    if (gapReasons == null) return;
                    int count;
                    gapReasons.TryGetValue(code, out count);
                    gapReasons[code] = count + 1;
                };
                var issueZone = syncBuckets ? TimeZoneInfo.Utc : zone;
                var syncStart = syncBuckets ? now.AddMinutes(-5).AddDays(-90) : default(DateTimeOffset);
                var issueFirstDay = syncBuckets ? syncStart.UtcDateTime.Date : first;
                var issueLastDay = syncBuckets ? now.UtcDateTime.Date : last;
                foreach (var issue in queryIssues)
                {
                    bool representative = !issue.NeedsBaseline || baselines[issue.Key]==issue;
                    if (!representative && !syncBuckets) continue;
                    var issueDay = issue.At != default(DateTimeOffset) ? TimeZoneInfo.ConvertTime(issue.At, issueZone).Date : issue.Day;
                    var lowerDay = issue.Since.HasValue ? TimeZoneInfo.ConvertTime(issue.Since.Value, issueZone).Date : issue.Before ? (DateTime?)null : issueDay;
                    bool inInterval = hasInterval && (!issueDay.HasValue || issue.At > selectedStart &&
                        (issue.Before ? !issue.Since.HasValue || issue.Since.Value < selectedEnd ||
                            (issue.Since.Value == issue.At && issue.At <= selectedEnd) : issue.At <= selectedEnd));
                    bool inRange = (!issueDay.HasValue || issueDay.Value >= issueFirstDay) && (!lowerDay.HasValue || lowerDay.Value <= issueLastDay);
                    if (!inRange && !inInterval) continue;

                    var key = OriginalEventKey(history, issue.Key);
                    if (ResolvedIssue(issue, key)) continue;
                    // Count a copied event once, but merge coverage from every
                    // copy: the same total may follow different observed counters.
                    bool firstIssue=representative && issueKeys.Add(issue.Code + "/" + key);
                    if (!firstIssue && !syncBuckets) continue;
                    if (syncBuckets)
                    {
                        if (issue.AffectsTotals)
                        {
                            var lower = lowerDay ?? issueFirstDay;
                            var upper = issueDay.HasValue && issueDay.Value < issueLastDay ? issueDay.Value : issueLastDay;
                            if (firstIssue && issue.At>=syncStart && issue.At<=now)
                            {
                                if (issue.Code=="ACCOUNT_UNCONFIRMED") { accountEvents++; accountTokens+=issue.Missing??0; bumpGapReason("account-unconfirmed"); }
                                else if (issue.Code=="SOURCE_UNCONFIRMED") { sourceEvents++; sourceTokens+=issue.Missing??0; bumpGapReason("source-unconfirmed"); }
                                else if (issue.NeedsBaseline)
                                {
                                    if (!issue.Since.HasValue)
                                    {
                                        openBaselineGaps++;
                                        openBaselineTokens += issue.Missing ?? 0;
                                        bumpGapReason(issue.BaselineKey != null && issue.Key != null && issue.Key.EndsWith("/" + issue.BaselineKey, StringComparison.Ordinal)
                                            ? "baseline-zero-last" : "baseline-open");
                                    }
                                    else
                                    {
                                        boundedBaselineGaps++;
                                        boundedBaselineTokens += issue.Missing ?? 0;
                                        bumpGapReason("baseline-bounded");
                                    }
                                }
                                else if (issue.Code=="INVALID_TOKEN_EVENT") bumpGapReason("invalid-token");
                                else if (issue.Code=="INVALID_TIMESTAMP") bumpGapReason("invalid-timestamp");
                                else if (issue.Code=="COUNTER_RESET") bumpGapReason("counter-reset");
                                else if (issue.Code=="MALFORMED_LINE") bumpGapReason("malformed-line");
                                else bumpGapReason("other");
                            }
                            if (ProjectGap(issue,syncStart,now,blockDay,blockSlot,
                                (a,b,isPrefix,open)=>recordRange(a,b,isPrefix,open,issue.InitialBalance))) continue;
                            for (var day = lower < issueFirstDay ? issueFirstDay : lower; day <= upper; day = day.AddDays(1))
                            {
                                wholeDays.Add(day);
                                explicitWholeDays.Add(day);
                            }
                        }
                        continue;
                    }
                    if (inInterval)
                    {
                        intervalBucket.Add(issue);
                        var affectedFirst = lowerDay.HasValue && lowerDay.Value > intervalFirst ? lowerDay.Value : intervalFirst;
                        var affectedLast = issueDay.HasValue && issueDay.Value < intervalLast ? issueDay.Value : intervalLast;
                        for (var day = affectedFirst; day <= affectedLast; day = day.AddDays(1)) DayBucket(intervalDays, day).Add(issue);
                    }
                    if (!inRange) continue;
                    overall.Add(issue);
                    var issueFirst = lowerDay.HasValue && lowerDay.Value > first ? lowerDay.Value : first;
                    var issueLast = issueDay.HasValue ? (issueDay.Value < last ? issueDay.Value : last) : last;
                    // Unknown dates affect every possibly covered day; issue-only days are never represented as confirmed zeroes.
                    for (var day = issueFirst; day <= issueLast; day = day.AddDays(1)) DayBucket(days, day).Add(issue);
                }
                if (syncBuckets)
                {
                    var asOf = now.AddMinutes(-5);
                    var paid = syncBilling == null ? null : PaidRanges(accountKey, asOf, syncBilling, classifyBuckets: true);
                    PrepareBuckets(asOf, syncBilling);
                    var result = new Dictionary<string, object>(BucketRows);
                    if (paid != null && paid.Length > 0) result["paidRanges"] = paid;
                    // Separate the extension so older receivers still validate the last 14 days.
                    if (syncBilling!=null)
                        result["priorRanges"]=syncBilling.ConfirmedRanges(asOf.AddDays(-30).ToUnixTimeSeconds(),asOf.AddDays(-14).ToUnixTimeSeconds());
                    // Only narrow a date if every missing record on that date is localized.
                    gapSlots.RemoveWhere(slot=>wholeDays.Contains(DateTimeOffset.FromUnixTimeSeconds(slot).UtcDateTime.Date));
                    var syncPartial=new SortedSet<DateTime>(wholeDays);
                    foreach (var slot in gapSlots) syncPartial.Add(DateTimeOffset.FromUnixTimeSeconds(slot).UtcDateTime.Date);
                    result["partialDays"] = syncPartial.Select(day => day.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)).ToArray();
                    if (gapSlots.Count>0) result["gapSlots"]=gapSlots.ToArray();
                    long? initialOpenUntil = initialGapSlots.Count > 0 ? (long?)initialGapSlots.Max : null;
                    if (initialGapSlots.Count > 512)
                    {
                        hardOpenGapUntil = hardOpenGapUntil.HasValue ? Math.Max(hardOpenGapUntil.Value, initialOpenUntil.Value) : initialOpenUntil.Value;
                        initialGapSlots.Clear();
                        initialOpenUntil = null;
                    }
                    long? openGapUntil = hardOpenGapUntil.HasValue && initialOpenUntil.HasValue
                        ? Math.Max(hardOpenGapUntil.Value, initialOpenUntil.Value)
                        : (hardOpenGapUntil ?? initialOpenUntil);
                    var mergedRanges=new List<long[]>();
                    if (boundedGapRanges.Count>0)
                    {
                        boundedGapRanges.Sort((a,b)=>a[0]!=b[0] ? a[0].CompareTo(b[0]) : a[1].CompareTo(b[1]));
                        foreach (var r in boundedGapRanges)
                        {
                            long a=r[0], b=r[1];
                            if (a>b) continue;
                            var prev=mergedRanges.Count>0 ? mergedRanges[mergedRanges.Count-1] : null;
                            if (prev!=null && a<=prev[1]+300) prev[1]=Math.Max(prev[1],b);
                            else mergedRanges.Add(new[]{a,b});
                        }
                    }
                    // Keep explicit localized gaps even under openUntil so receivers never
                    // lose real missing/unconfirmed intervals inside an initial-balance prefix.
                    foreach (var range in mergedRanges)
                        if (exactGapSlots.Count>0) exactGapSlots.GetViewBetween(range[0],range[1]).Clear();
                    if (exactGapSlots.Count>0 || mergedRanges.Count>0 || openGapUntil.HasValue || explicitWholeDays.Count>0)
                    {
                        var gapInfo=new Dictionary<string,object>{{"v",1}};
                        if (exactGapSlots.Count>0) gapInfo["slots"]=exactGapSlots.ToArray();
                        if (mergedRanges.Count>0) gapInfo["ranges"]=mergedRanges.ToArray();
                        if (openGapUntil.HasValue) gapInfo["openUntil"]=openGapUntil.Value;
                        if (explicitWholeDays.Count>0) gapInfo["wholeDays"]=explicitWholeDays.Select(d=>d.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)).ToArray();
                        result["gapInfo"]=gapInfo;
                    }
                    if (initialOpenUntil.HasValue && (!hardOpenGapUntil.HasValue || initialOpenUntil.Value > hardOpenGapUntil.Value))
                    {
                        var initialAboveHard = hardOpenGapUntil.HasValue
                            ? initialGapSlots.Where(s => s > hardOpenGapUntil.Value).ToArray()
                            : initialGapSlots.ToArray();
                        if (initialAboveHard.Length > 0)
                        {
                            var gapEvidence = new Dictionary<string, object> {
                                { "v", 1 },
                                { "initialSlots", initialAboveHard }
                            };
                            if (hardOpenGapUntil.HasValue) gapEvidence["hardOpenUntil"] = hardOpenGapUntil.Value;
                            result["gapEvidence"] = gapEvidence;
                        }
                    }
                    if (quality!=null)
                    {
                        quality["accountEvents"]=accountEvents; quality["accountTokens"]=accountTokens;
                        quality["sourceEvents"]=sourceEvents; quality["sourceTokens"]=sourceTokens;
                        quality["openBaselineGaps"]=openBaselineGaps; quality["openBaselineTokens"]=openBaselineTokens;
                        quality["boundedBaselineGaps"]=boundedBaselineGaps; quality["boundedBaselineTokens"]=boundedBaselineTokens;
                        if (gapReasons!=null && gapReasons.Count>0) quality["gapReasons"]=gapReasons;
                        quality["partialDays"]=syncPartial.Count;
                        quality["compressedFiles"]=UseLedger ? LedgerArchiveCount : present.Count(path=>path.EndsWith(".jsonl.zst",StringComparison.OrdinalIgnoreCase));
                    }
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
                if (accountKey != null && last == today && !zone.IsInvalidTime(today))
                    payload["todayStartTicks"] = TimeZoneInfo.ConvertTimeToUtc(today, zone).Ticks;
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
                        billing.FirstIncluded = split[0].FirstBillable;
                        summary["included"] = split[0].Payload()["models"];
                        summary["credits"] = split[1].Payload()["models"];
                        summary["previousCredits"] = previousCredits.Payload()["models"];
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
                            else if (child.Extension.Equals(".jsonl", StringComparison.OrdinalIgnoreCase) ||
                                child.Name.EndsWith(".jsonl.zst", StringComparison.OrdinalIgnoreCase))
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
                Dormant=false;
                CompactTimer.Change(Timeout.Infinite,Timeout.Infinite);
                ClearMerged();
                Logs.Clear(); ScanDirectories = new string[0]; Root = root; LocalOnly = localOnly;
            }
            else if (Dormant) ResumeLogs();
            var files = new List<FileInfo>();
            var indexed = reload ? new Dictionary<string, Log>(StringComparer.Ordinal) : null;
            if (reload)
                System.Threading.Tasks.Parallel.Invoke(() => LoadIndex(indexed), () => ListFiles(root, files, readErrors));
            else ListFiles(root, files, readErrors);
            var changed = 0;
            var present = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            files.RemoveAll(file => !present.Add(file.FullName));
            int newArchives = 0;
            foreach (var file in files)
            {
                if (Logs.ContainsKey(file.FullName)) continue;
                var id = PathId(file.FullName);
                Log log;
                if (indexed != null && indexed.TryGetValue(id, out log))
                {
                    indexed.Remove(id);
                    if (log.ColdFrame!=null && !file.Name.EndsWith(".jsonl.zst",StringComparison.OrdinalIgnoreCase))
                        log=Expand(log);
                }
                else
                {
                    log = new Log { FileId = id, IndexDirty = true }; changed = 1;
                    if (file.Name.EndsWith(".jsonl.zst", StringComparison.OrdinalIgnoreCase)) newArchives++;
                }
                log.FileKey = file.FullName;
                Logs.Add(file.FullName, log);
            }
            if (indexed != null && indexed.Count != 0) { RebuildIndex = true; changed = 1; }
            foreach (var removed in Logs.Keys.Where(path => !present.Contains(path)).ToArray())
            { Logs.Remove(removed); RebuildIndex = true; changed = 1; }
            // Bound concurrent decoder windows and large JSON buffers during archive backfill.
            var options = newArchives > 2 && ScanOptions.MaxDegreeOfParallelism > 2
                ? new System.Threading.Tasks.ParallelOptions { MaxDegreeOfParallelism = 2 } : ScanOptions;
            var packedLogs=new System.Collections.Concurrent.ConcurrentBag<Log>();
            var cutoff=DateTimeOffset.UtcNow.AddDays(-94);
            Action<FileInfo> scan=file => {
                var log = Logs[file.FullName];
                try
                {
                    if (Update(file, log))
                    {
                        log.CachedFrame=null; log.IndexDirty=true; Interlocked.Exchange(ref changed,1);
                        if (file.Name.EndsWith(".jsonl.zst",StringComparison.OrdinalIgnoreCase) && CanPack(log,cutoff))
                        {
                            packedLogs.Add(PackSummary(log,cutoff));
                        }
                    }
                }
                catch (IOException) { readErrors.Add(file.FullName); }
                catch (UnauthorizedAccessException) { readErrors.Add(file.FullName); }
            };
            // Drop expanded archive objects between batches. Do not collect on regular
            // incremental scans, even if a large account has a high live working set.
            if (WorkerIndex && reload && IndexBytes==0 && files.Count>128) BuildingIndex=true;
            int batch=newArchives>128 || BuildingIndex ? 128 : Math.Max(1,files.Count);
            for (int offset=0;offset<files.Count;offset+=batch)
            {
                System.Threading.Tasks.Parallel.For(offset,Math.Min(files.Count,offset+batch),options,i=>{
                    scan(files[i]);
                    if (WorkerProgress!=null) WorkerProgress();
                });
                Log packed;
                while (packedLogs.TryTake(out packed)) Logs[packed.FileKey]=packed;
                // Unscanned new logs have no anchor. A resumed, unchanged log is already
                // checkpointed, so each batch only appends newly completed frames.
                if (BuildingIndex && offset+batch<files.Count && readErrors.IsEmpty &&
                    files.GetRange(offset,batch).Exists(file=>Logs[file.FullName].IndexDirty))
                {
                    IndexPending=true;
                    SaveIndex();
                }
                if (newArchives>128 && GC.GetTotalMemory(false)>240L*1024*1024)
                    GC.Collect(GC.MaxGeneration,GCCollectionMode.Forced,true,true);
            }
            foreach (var path in readErrors)
            {
                Log failed;
                if (Logs.TryGetValue(path, out failed) && failed.Updating)
                { Logs[path] = new Log { FileKey = path, FileId = failed.FileId }; changed = 1; }
            }
            // A clean restart may already contain a child proving ownership.
            if (reload || changed!=0) RestoreArchives(Int64.MaxValue,true);
            if (changed != 0)
            {
                ScanVersion++;
                if (!IndexPending) ScheduleIndexWrite(IndexBytes == 0 && IndexClock.ElapsedMilliseconds >= NextIdleWrite ? 1000 : IndexIntervalMs);
            }
            ResumeLogs();
            LastScanComplete = readErrors.IsEmpty;
            return present;
        }

        // One coverage rule for local calibration and the v3 upload. A missing
        // predecessor leaves the left edge open, never the right edge. Encode
        // entire UTC dates once instead of sending 288 slots per interior day.
        private static bool ProjectGap(Issue issue, DateTimeOffset windowStart, DateTimeOffset windowEnd,
            Action<DateTime> wholeDay, Action<long> addSlot, Action<long,long,bool,bool> recordRange=null,
            Action<long,bool> openPrefix=null)
        {
            if (issue.At==default(DateTimeOffset) || (issue.Code!="BASELINE_MISSING" &&
                issue.Code!="ACCOUNT_UNCONFIRMED" && issue.Code!="SOURCE_UNCONFIRMED")) return false;
            const long width=5*TimeSpan.TicksPerMinute;
            const long perDay=TimeSpan.TicksPerDay/width;
            if (issue.At<windowStart) return true;
            bool open=issue.Before && (!issue.Since.HasValue || issue.Since.Value>issue.At);
            // Retain the real endpoint for proof checks. Only the legacy
            // wire calendar needs the prefix expanded to dates and slots.
            if (open && openPrefix!=null)
            {
                openPrefix(issue.At.UtcTicks/width,issue.InitialBalance);
                return true;
            }
            long from=issue.At.UtcTicks;
            if (issue.Before)
                from=open ? windowStart.UtcDateTime.Date.Ticks : Math.Max(issue.Since.Value.UtcTicks,windowStart.UtcTicks);
            if (from>windowEnd.UtcTicks) return true;
            long last=Math.Min(issue.At.UtcTicks,windowEnd.UtcTicks)/width;
            if (recordRange!=null) recordRange(from/width,last,issue.Before,open);
            for (long slot=from/width; slot<=last;)
            {
                if (slot%perDay==0 && last-slot>=perDay-1)
                {
                    wholeDay(new DateTime(slot*width,DateTimeKind.Utc));
                    slot+=perDay;
                }
                else addSlot(slot++);
            }
            return true;
        }
        private static Entry SnapshotEntry(Log log, Snapshot snapshot)
        {
            for (int i = 0; i < log.Entries.Count; i++)
                if (log.Entries[i].Key == snapshot.EventKey) return log.Entries[i];
            return null;
        }
        private static byte SnapshotOrigin(Log log, Snapshot snapshot)
        {
            if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai") return OtherOrigin;
            var entry = SnapshotEntry(log, snapshot);
            if (entry != null) return entry.Origin;
            if (snapshot.ZeroOrigin != UnknownOrigin) return snapshot.ZeroOrigin;
            if (log.Provider == "openai" && log.WeeklySamples != null)
                for (int i = 0; i < log.WeeklySamples.Count; i++)
                    if (log.WeeklySamples[i].UtcTicks == snapshot.At.UtcTicks) return OfficialOrigin;
            return UnknownOrigin;
        }
        private static bool IsPureOtherPage(Log log)
        {
            if (log.DeferredCompressions.Count != 0 || log.OfficialRoots.Count != 0) return false;
            if (log.WeeklySamples != null && log.WeeklySamples.Count != 0) return false;
            if (log.Snapshots.Any(s => s.HistoryKey != null)) return false;
            if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai")
                return log.Entries.All(e => e.Origin == OtherOrigin);
            if (log.Provider != "openai") return false;
            if (log.Entries.Any(e => e.Origin != OtherOrigin)) return false;
            if (log.Entries.Count == 0 && !log.Issues.Any(i => i.Excluded)) return false;
            if (log.Tail != null && !log.Tail.Excluded) return false;
            if (log.Issues.Any(i => !i.Excluded && (!i.NeedsBaseline || !log.Entries.Any(e => e.Key == i.Key)))) return false;
            return true;
        }
        private static bool IsPureOtherThread(Log log, IEnumerable<Log> allLogs)
        {
            if (!IsPureOtherPage(log)) return false;
            if (log.Thread == null) return true;
            foreach (var page in allLogs)
                if (page.Thread == log.Thread && !IsPureOtherPage(page)) return false;
            return true;
        }
        private static bool PageHasNonOfficialBefore(Log page, DateTimeOffset through, bool otherOnly = false, int? cutLine = null)
        {
            if (!String.IsNullOrEmpty(page.Provider) && page.Provider != "openai") return true;
            for (int i = 0; i < page.Entries.Count; i++)
            {
                var entry = page.Entries[i];
                if (entry.At <= through && (otherOnly ? entry.Origin == OtherOrigin : entry.Origin != OfficialOrigin) &&
                    (!cutLine.HasValue || EntryInCutPrefix(page, entry, cutLine.Value))) return true;
            }
            for (int i = 0; i < page.Snapshots.Count; i++)
            {
                var snap = page.Snapshots[i];
                if (snap.At <= through && snap.ZeroOrigin == OtherOrigin &&
                    (!cutLine.HasValue || snap.Line <= 0 || snap.Line <= cutLine.Value)) return true;
            }
            for (int i = 0; i < page.Issues.Count; i++)
            {
                var issue = page.Issues[i];
                if (issue.Excluded && (issue.At == default(DateTimeOffset) || issue.At <= through) &&
                    (!cutLine.HasValue || issue.Line <= 0 || issue.Line <= cutLine.Value)) return true;
            }
            return false;
        }

        private static bool SnapshotWritten(Snapshot s, bool isLast, out long written)
        {
            written = 0;
            var known = isLast ? s.LastWritten : s.TotalWritten;
            if (known.HasValue) { written = known.Value; return true; }
            // Older ledger pages stored these counters only in complete fingerprints.
            if (String.IsNullOrEmpty(s.Fingerprint)) return false;
            var parts = s.Fingerprint.Split('/');
            int idx = isLast ? 9 : 3;
            if (parts.Length <= idx || parts[idx] == "-") return false;
            return Int64.TryParse(parts[idx], NumberStyles.None, CultureInfo.InvariantCulture, out written) && written >= 0;
        }
        private static bool WrittenCompatible(Snapshot prior, Snapshot first, Entry last, Counts baseline, Counts priorCounts)
        {
            long total, tail, earlier;
            if (!SnapshotWritten(first, false, out total)) return true;
            bool known = SnapshotWritten(first, true, out tail);
            if (!known && last != null && last.Usage.WriteKnown) { known = true; tail = last.Usage.Written; }
            if (!known && first.ZeroOrigin != UnknownOrigin) { known = true; tail = 0; }
            if (known && tail > total) return false;
            if (!SnapshotWritten(prior, false, out earlier)) return true;
            // Missing writes can only come from uncached input between the readings.
            var delta = baseline.Minus(priorCounts);
            if (delta == null) return false;
            long maxTail = known ? tail : last != null ? last.Usage.Input - last.Usage.Cached : total;
            return total >= earlier + (known ? tail : 0) && total <= earlier + maxTail + delta.Input - delta.Cached;
        }
        private static bool IsDirectTrustedAnchor(Log page, Snapshot snapshot, Entry entry, DateTimeOffset? lastBadAt, bool machine, byte expectedOrigin)
        {
            if (snapshot.Key == "0/0/0" && snapshot.ZeroOrigin == expectedOrigin && expectedOrigin != UnknownOrigin)
                return !lastBadAt.HasValue || snapshot.At > lastBadAt.Value;
            if (!snapshot.ConfirmedConsumption) return false;
            if (entry == null) return !machine && !lastBadAt.HasValue;
            if (machine && entry.Origin != expectedOrigin) return false;
            if (!entry.HasBaseline)
            {
                // A confirmed existing cumulative snapshot that itself retains an
                // original BASELINE_MISSING on its own page can still anchor a later
                // continuation/fork without postponing the original gap forward.
                if (entry.LastKey == null || entry.LastKey != entry.Usage.Key) return false;
                if (!page.Issues.Any(i => i.NeedsBaseline && i.Key == snapshot.EventKey)) return false;
            }
            if (!lastBadAt.HasValue) return true;
            if (snapshot.At <= lastBadAt.Value) return false;
            // An exact single-response reading establishes a fresh anchor after an
            // older malformed event; a catch-up delta must start strictly after the fault.
            if (entry.LastKey != null && entry.LastKey == entry.Usage.Key) return true;
            int pos = page.Snapshots.IndexOf(snapshot);
            return pos > 0 && page.Snapshots[pos - 1].At > lastBadAt.Value;
        }
        private static bool SnapshotConfirmed(Log log, Snapshot snapshot, bool machine, byte expectedOrigin = OfficialOrigin)
        {
            if (!snapshot.ConfirmedConsumption) return false;
            if (!machine) return true;
            var entry = SnapshotEntry(log, snapshot);
            return entry == null ? expectedOrigin == OfficialOrigin && log.Provider == "openai" : entry.Origin == expectedOrigin;
        }
        private static string VerifiedSnapshotOwner(Log log, Snapshot snapshot)
        {
            if (log.Provider != "openai" || (log.AccountKey == null && !log.LegacyOwner)) return null;
            var entry = SnapshotEntry(log, snapshot);
            if (entry != null)
            {
                if (entry.Origin != OfficialOrigin) return null;
                if (entry.Reset > 0) return AuthenticatedOwner(log, entry.ObservedAt, entry.Reset);
            }
            if (log.WeeklySamples == null) return null;
            string verified = null;
            for (int i = 0; i < log.WeeklySamples.Count; i++)
            {
                var sample = log.WeeklySamples[i];
                if (sample.UtcTicks != snapshot.At.UtcTicks || sample.Reset <= 0) continue;
                var owner = AuthenticatedOwner(log, sample.UtcTicks, sample.Reset);
                if (owner == null || (verified != null && verified != owner)) return null;
                verified = owner;
            }
            return verified;
        }
        private static bool SnapshotContradictsAccount(Log log, Snapshot snapshot, string expected)
        {
            var active = ActiveLedgerOwner(snapshot.At.UtcTicks);
            if (active != null && active != expected) return true;
            var entry = SnapshotEntry(log, snapshot);
            return entry != null && entry.Origin != OfficialOrigin;
        }
        private static bool PageContradictsAccount(Log page, string expected, DateTimeOffset through)
        {
            string owner;
            if (page.WeeklySamples != null)
                for (int i = 0; i < page.WeeklySamples.Count; i++)
                {
                    var sample = page.WeeklySamples[i];
                    if (sample.UtcTicks <= through.UtcTicks && sample.Reset > 0 &&
                        cycles.TryGetValue(sample.Reset, out owner) && owner != expected) return true;
                }
            for (int i = 0; i < page.Entries.Count; i++)
            {
                var entry = page.Entries[i];
                if (entry.At <= through && entry.Reset > 0 &&
                    cycles.TryGetValue(entry.Reset, out owner) && owner != expected) return true;
            }
            return false;
        }
        private static bool SameBaselineAccount(Log log, Log page, bool machine, string accountKey)
        {
            if (accountKey != null) return log.AccountKey == accountKey && page.AccountKey == accountKey && log.Provider == page.Provider;
            if (!machine) return log.Provider == page.Provider && log.AccountKey == page.AccountKey &&
                (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai" || log.AccountKey != null || (log.LegacyOwner && page.LegacyOwner));
            if (log.Provider != "openai" || page.Provider != "openai") return false;
            if (log.AccountKey != null) return page.AccountKey == log.AccountKey;
            return page.AccountKey == null && log.LegacyOwner && page.LegacyOwner;
        }

        private static bool HasObservationConflictBetween(long startTicks, long endTicks)
        {
            if (observationConflicts.Contains(startTicks) || observationConflicts.Contains(endTicks)) return true;
            for (int i = NextObservation(startTicks); i < observations.Count && observations.Keys[i] <= endTicks; i++)
                if (observationConflicts.Contains(observations.Keys[i])) return true;
            return false;
        }

        // Stage 1 time-bound consistency: reject page-level account contradictions and
        // same-second auth conflicts, without letting unrelated account sampling in
        // history invalidate an independently proven response or cross-page time chain.
        private static bool BaselineTimeBoundConsistent(Log log, IEnumerable<Log> otherPages, DateTimeOffset startAt, DateTimeOffset endAt, out string expected)
        {
            string current = log.AccountKey;
            expected = null;
            Func<string, bool> accept = acct => {
                if (acct == null) return false;
                if (current == null) { current = acct; return true; }
                return current == acct;
            };
            Func<Log, bool> checkPage = page => {
                if (page.AccountKey != null && !accept(page.AccountKey)) return false;
                string owner;
                if (page.WeeklySamples != null)
                    for (int i = 0; i < page.WeeklySamples.Count; i++)
                    {
                        var sample = page.WeeklySamples[i];
                        if (sample.UtcTicks <= endAt.UtcTicks && sample.Reset > 0 &&
                            cycles.TryGetValue(sample.Reset, out owner) && !accept(owner)) return false;
                    }
                for (int i = 0; i < page.Entries.Count; i++)
                {
                    var entry = page.Entries[i];
                    if (entry.At <= endAt && entry.Reset > 0 &&
                        cycles.TryGetValue(entry.Reset, out owner) && !accept(owner)) return false;
                }
                return true;
            };
            if (!checkPage(log)) return false;
            if (otherPages != null)
                foreach (var page in otherPages)
                    if (!checkPage(page)) return false;
            if (HasObservationConflictBetween(startAt.UtcTicks, endAt.UtcTicks)) return false;
            expected = current;
            return true;
        }
        private static bool ValidBaselineRecords(Log log, Snapshot first, Entry last)
        {
            var records = log.BaselineRecords;
            if (records == null || records.Count == 0 || last == null || last.Response == null || last.ResponseAt == 0 ||
                log.Provider != "openai" || log.Subagent || log.Parent != null || log.TurnIssues.Count != 0 ||
                (log.AccountKey == null && !log.LegacyOwner)) return false;
            var firstCounts = Entry.Counter(first.Key);
            if (firstCounts == null) return false;
            foreach (var next in log.Snapshots.Skip(1))
            {
                if (next.At < first.At) return false;
                if (next.At != first.At) continue;
                var counts = Entry.Counter(next.Key);
                if (counts == null || counts.Minus(firstCounts) == null) return false;
            }
            var remaining = firstCounts.Minus(last.Usage);
            if (remaining == null || remaining.Total == 0) return false;
            var seen = new HashSet<string>(StringComparer.Ordinal) { last.Response };
            long prevTicks = long.MinValue;
            foreach (var r in records)
            {
                if (r == null || String.IsNullOrEmpty(r.Response) || r.Usage == null || r.Compacted ||
                    r.At.UtcTicks < prevTicks || r.At.UtcTicks > last.ResponseAt || r.At > first.At ||
                    !seen.Add(r.Response) || !log.OwnRoots.Contains(r.RootTurn) || log.ExcludedRoots.Contains(r.RootTurn))
                    return false;
                remaining = remaining.Minus(r.Usage);
                if (remaining == null) return false;
                prevTicks = r.At.UtcTicks;
            }
            return remaining.Total == 0;
        }
        private static bool HasBaselineRecordConflict(Log log, Snapshot first, Entry last, bool machine, string expectedOwner,
            Dictionary<string, List<Tuple<Entry, Log>>> responseEntries, ILookup<string,Tuple<PrefixRecord,Log>> prefixes)
        {
            var records = log.BaselineRecords;
            List<Tuple<Entry, Log>> copies;
            if (responseEntries != null && responseEntries.TryGetValue(last.Response, out copies))
            {
                foreach (var pair in copies)
                {
                    var e = pair.Item1;
                    var page = pair.Item2;
                    // An inherited prefix shares entries with its original page.
                    if (page == log || e == last) continue;
                    if (page.Subagent || page.Parent != null || e.RootTurn != last.RootTurn ||
                        (e.ResponseAt != 0 && e.ResponseAt != last.ResponseAt) || e.Model != last.Model ||
                        !e.Usage.SameTokens(last.Usage) ||
                        (e.Usage.WriteKnown && last.Usage.WriteKnown && e.Usage.Written != last.Usage.Written) ||
                        e.Key.StartsWith("compaction/", StringComparison.Ordinal) ||
                        (expectedOwner != null && page.AccountKey != null && page.AccountKey != expectedOwner))
                        return true;
                }
            }
            foreach (var r in records)
            foreach (var copy in prefixes[r.Response])
            {
                var other = copy.Item2;
                if (other == log) continue;
                var o = copy.Item1;
                if (o.RootTurn != r.RootTurn || o.At != r.At || o.Model != r.Model || !o.Usage.SameTokens(r.Usage) ||
                    (o.Usage.WriteKnown && r.Usage.WriteKnown && o.Usage.Written != r.Usage.Written) ||
                    (expectedOwner != null && other.AccountKey != null && other.AccountKey != expectedOwner))
                    return true;
            }
            if (responseEntries != null)
            {
                foreach (var r in records)
                {
                    if (!responseEntries.TryGetValue(r.Response, out copies)) continue;
                    foreach (var pair in copies)
                    {
                        var e = pair.Item1;
                        var page = pair.Item2;
                        if (page == log || e.Key == first.EventKey || page.Subagent || page.Parent != null ||
                            page.Thread != e.Thread || e.RootTurn != r.RootTurn ||
                            (e.ResponseAt != 0 && e.ResponseAt != r.At.UtcTicks) ||
                            e.Model != r.Model || !e.Usage.SameTokens(r.Usage) ||
                            (e.Usage.WriteKnown && r.Usage.WriteKnown && e.Usage.Written != r.Usage.Written) ||
                            e.At < r.At || e.At > first.At ||
                            e.Key.StartsWith("compaction/", StringComparison.Ordinal) ||
                            (expectedOwner != null && page.AccountKey != null && page.AccountKey != expectedOwner))
                            return true;
                        if (machine && e.Reset > 0)
                        {
                            string resetOwner;
                            if (cycles.TryGetValue(e.Reset, out resetOwner) && (resetOwner == null ||
                                (expectedOwner != null && resetOwner != expectedOwner)))
                                return true;
                        }
                    }
                }
            }
            return false;
        }
        private static bool HasProvenBaselineStart(Log page, Snapshot snapshot, DateTimeOffset? lastBadAt, bool machine, byte expectedOrigin,
            Dictionary<string, List<Tuple<Entry, Log>>> responseEntries, ILookup<string,Tuple<PrefixRecord,Log>> prefixes)
        {
            if (page.Snapshots.Count == 0 || page.Snapshots[0] != snapshot || page.BaselineRecords == null || page.BaselineRecords.Count == 0)
                return false;
            if (lastBadAt.HasValue && page.BaselineRecords[0].At <= lastBadAt.Value) return false;
            var entry = SnapshotEntry(page, snapshot);
            if (entry == null || (machine && (entry.Origin != expectedOrigin || expectedOrigin != OfficialOrigin))) return false;
            if (!ValidBaselineRecords(page, snapshot, entry)) return false;
            if (page.Issues.Any(b => (b.Code == "INVALID_TIMESTAMP" || b.Code == "INVALID_TOKEN_EVENT") &&
                (b.At == default(DateTimeOffset) || b.At <= snapshot.At))) return false;
            string expectedOwner = page.AccountKey;
            if (machine && (PageHasNonOfficialBefore(page, snapshot.At) ||
                !BaselineTimeBoundConsistent(page, null, page.BaselineRecords[0].At, snapshot.At, out expectedOwner)))
                return false;
            return !HasBaselineRecordConflict(page, snapshot, entry, machine, expectedOwner, responseEntries, prefixes);
        }

        // Stage 1 proves the independent time range [records[0].At, issue.At] without
        // requiring continuous authentication. Stage 2 strictly requires verified
        // ownership before reconciling or clearing any missing-baseline protection.
        private static bool ReconcileBaselineRecords(Log log, Issue issue, Snapshot first, Entry last,
            bool machine, string accountKey, Dictionary<string, List<Tuple<Entry, Log>>> responseEntries,
            ILookup<string,Tuple<PrefixRecord,Log>> prefixes, List<Log> allSessionPages, bool sessionMonotonic, bool hasUntimedBad,
            DateTimeOffset? lastBadAt, Snapshot sessionPrior, Counts sessionPriorCounts,
            out DateTimeOffset? since)
        {
            since = null;
            if (!ValidBaselineRecords(log, first, last) ||
                log.Session == null || log.Session != issue.Session || log.Thread == null || log.Thread != first.Thread ||
                log.Issues.Any(b => (b.Code == "INVALID_TIMESTAMP" || b.Code == "INVALID_TOKEN_EVENT") &&
                    (b.Line > 0 && b.Line < issue.Line || b.At == default(DateTimeOffset) || b.At <= issue.At)))
                return false;
            var records = log.BaselineRecords;
            if (allSessionPages != null && allSessionPages.Count > 0)
            {
                if (!sessionMonotonic || hasUntimedBad || lastBadAt.HasValue ||
                    machine && allSessionPages.Any(p => PageHasNonOfficialBefore(p, issue.At)) ||
                    sessionPrior != null && sessionPriorCounts != null && sessionPriorCounts.Total > 0 && sessionPrior.At < records[0].At)
                    return false;
            }
            string expectedOwner = log.AccountKey;
            if (machine && (SnapshotOrigin(log, first) != OfficialOrigin || PageHasNonOfficialBefore(log, issue.At) ||
                !BaselineTimeBoundConsistent(log, allSessionPages, records[0].At, issue.At, out expectedOwner)))
                return false;
            if (HasBaselineRecordConflict(log, first, last, machine, expectedOwner, responseEntries, prefixes))
                return false;

            // Stage 1 succeeded: the complete response chain independently proves the time lower bound.
            since = records[0].At;

            // Stage 2: strictly require continuous verified ownership before advancing past or retiring missing baselines.
            if (log.AccountKey == null) return false;
            var owner = machine ? VerifiedSnapshotOwner(log, first) : log.AccountKey;
            if (machine && (owner == null || owner != log.AccountKey ||
                PageContradictsAccount(log, owner, issue.At) || SnapshotContradictsAccount(log, first, owner) ||
                ActiveLedgerOwner(records[0].At.UtcTicks, true) != owner ||
                ObservationRun(records[0].At.UtcTicks, owner) != ObservationRun(issue.At.UtcTicks, owner)))
                return false;

            DateTimeOffset? firstUnmatched = null;
            foreach (var r in records)
            {
                List<Tuple<Entry, Log>> candidates;
                if (!responseEntries.TryGetValue(r.Response, out candidates))
                {
                    if (!firstUnmatched.HasValue) firstUnmatched = r.At;
                    continue;
                }
                foreach (var pair in candidates)
                {
                    var e = pair.Item1;
                    var page = pair.Item2;
                    if (e.ResponseAt == 0 || !page.OwnRoots.Contains(r.RootTurn) || page.ExcludedRoots.Contains(r.RootTurn) ||
                        !SameBaselineAccount(log, page, machine, accountKey) ||
                        !e.HasBaseline || e.LastKey != e.Usage.Key ||
                        machine && (e.Origin != OfficialOrigin || AuthenticatedOwner(page, e.ObservedAt, e.Reset) != owner ||
                            PageContradictsAccount(page, owner, issue.At) || PageHasNonOfficialBefore(page, issue.At)))
                        return false;
                }
            }
            since = firstUnmatched;
            return !since.HasValue;
        }

        // Caller holds Gate over the merged account index.
        private static bool ResolvedIssue(Issue issue, string key)
        {
            return Inherited.Contains(issue.Key) || Inherited.Contains(key) ||
                issue.Code == "SOURCE_UNCONFIRMED" && Selected.ContainsKey(key);
        }

        private static Issue Unconfirmed(Entry e, string reason)
        {
            return new Issue { Code = reason, Key = e.Key, Day = e.At.UtcDateTime.Date,
                At = e.At, Missing = e.Usage.Total, RootTurn = e.RootTurn };
        }

        // Only local authenticated quota readings can identify a cycle. Never use
        // peer data, session creator tags or the currently selected login as proof.
        private sealed class CycleDay
        {
            public long Size, Modified;
            public readonly List<KeyValuePair<long,double>> Changes = new List<KeyValuePair<long,double>>();
            public readonly List<string> Segments = new List<string>();
            public readonly List<double> Used = new List<double>();
        }
        private static Dictionary<string,CycleDay> cycleDays = new Dictionary<string,CycleDay>();
        private static Dictionary<double,string> cycles = new Dictionary<double,string>();
        private static SortedList<long,double> observations = new SortedList<long,double>();
        // Only the two endpoint percentages at a break are needed for the
        // independent per-call check. No account name or login token is stored.
        private static readonly Dictionary<long,Tuple<long,double,double>> cycleBreaks=new Dictionary<long,Tuple<long,double,double>>();
        private static HashSet<long> observationConflicts = new HashSet<long>();
        private static DateTime nextCycleRead;

        private static CycleDay ReadCycleDay(FileInfo file)
        {
            CycleDay day;
            if (cycleDays.TryGetValue(file.FullName,out day) && day.Size==file.Length &&
                day.Modified==file.LastWriteTimeUtc.Ticks) return day;
            day=new CycleDay { Size=file.Length, Modified=file.LastWriteTimeUtc.Ticks };
            using (var reader = new StreamReader(new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    Dictionary<string,object> row;
                    try { row = Parser.DeserializeObject(line) as Dictionary<string,object>; }
                    catch (ArgumentException) { continue; }
                    catch (InvalidOperationException) { continue; }
                    DateTimeOffset at;
                    double reset, used;
                    if (row == null || !DateTimeOffset.TryParseExact(StringValue(row,"at"),"o",CultureInfo.InvariantCulture,DateTimeStyles.None,out at) ||
                        at.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)+".jsonl" != file.Name ||
                        !Number(row,"used",out used) || used<0 || used>100 || !Number(row,"reset",out reset) ||
                        reset<=at.ToUnixTimeSeconds() || reset>at.ToUnixTimeSeconds()+604800) continue;
                    day.Changes.Add(new KeyValuePair<long,double>(at.UtcTicks,reset));
                    var segment=StringValue(row,"segment");
                    day.Segments.Add(segment.Length<=128 ? segment : "");
                    day.Used.Add(used);
                }
            }
            return day;
        }

        private static string cycleAccount;
        private static bool cycleLedger;
        private static void RefreshCycles(string keyForRead)
        {
            if (cycleAccount==keyForRead && cycleLedger==UseLedger && DateTime.UtcNow < nextCycleRead) return;
            var folder = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "account-usage-history");
            var days=new Dictionary<string,CycleDay>();
            if (Directory.Exists(folder))
            foreach (var dir in new DirectoryInfo(folder).EnumerateDirectories())
            {
                if (IsReparsePoint(dir) || !Regex.IsMatch(dir.Name, @"^[A-Za-z0-9_-]{43}$")) continue;
                var active=dir.EnumerateDirectories("clock-*").Where(d=>!IsReparsePoint(d) &&
                    Regex.IsMatch(d.Name,@"^clock-\d{8}-\d{19}$")).OrderByDescending(d=>d.Name).FirstOrDefault() ?? dir;
                foreach (var file in active.EnumerateFiles("*.jsonl"))
                    if (!IsReparsePoint(file)) days[file.FullName]=ReadCycleDay(file);
            }
            cycleAccount=keyForRead;
            nextCycleRead = DateTime.UtcNow.AddSeconds(30);
            if (cycleLedger==UseLedger && days.Count==cycleDays.Count && days.All(pair=>cycleDays.ContainsKey(pair.Key) && cycleDays[pair.Key]==pair.Value)) return;
            cycleLedger=UseLedger;
            var segments=new Dictionary<long,string>();
            var percentages=new Dictionary<long,double>();
            cycleBreaks.Clear();
            var found = new Dictionary<double,string>();
            var readings=new List<KeyValuePair<long,double>>();
            foreach (var pair in days)
            {
                var dir=Directory.GetParent(pair.Key);
                if (dir.Name.StartsWith("clock-",StringComparison.Ordinal)) dir=dir.Parent;
                var key=dir.Name.Replace('-', '+').Replace('_', '/') + "=";
                int index=0;
                foreach (var row in pair.Value.Changes)
                {
                    if (UseLedger)
                    {
                        string segment=pair.Value.Segments[index],existing;
                        double used=pair.Value.Used[index++],priorUsed;
                        segments[row.Key]=segments.TryGetValue(row.Key,out existing) && existing!=segment ? "" : segment;
                        percentages[row.Key]=percentages.TryGetValue(row.Key,out priorUsed) && priorUsed!=used ? double.NaN : used;
                    }
                    string prior;
                    found[row.Value]=found.TryGetValue(row.Value,out prior) && prior!=key ? null : key;
                    readings.Add(row);
                }
            }
            // Consecutive samples from one account/cycle have the same meaning.
            var timeline=new SortedList<long,double>();
            var conflicts=new HashSet<long>();
            long previous=0;
            foreach (var group in readings.GroupBy(r=>r.Key).OrderBy(g=>g.Key))
            {
                var reset=group.First().Value;
                if (group.Any(r=>r.Value!=reset)) { reset=0; conflicts.Add(group.Key); }
                // The history writer rotates segments on a login change,
                // restart or sampling failure, even for an identical deadline.
                bool boundary=UseLedger && previous!=0 && (segments[previous].Length==0 ||
                    segments[previous]!=segments[group.Key]);
                if (timeline.Count==0 || timeline.Values[timeline.Count-1]!=reset || boundary)
                {
                    if (UseLedger && previous!=0 && previous!=timeline.Keys[timeline.Count-1])
                        timeline.Add(previous,timeline.Values[timeline.Count-1]);
                    if (boundary && group.Key-previous>1)
                    {
                        timeline.Add(group.Key-1,0);
                        if (segments[previous].Length!=0 && segments[group.Key].Length!=0 &&
                            percentages[previous]<=percentages[group.Key])
                            cycleBreaks[previous]=Tuple.Create(group.Key,percentages[previous],percentages[group.Key]);
                    }
                    timeline.Add(group.Key,reset);
                }
                previous=group.Key;
            }
            // Keep both authenticated boundaries of each uninterrupted run.
            if (UseLedger && previous!=0 && previous!=timeline.Keys[timeline.Count-1])
                timeline.Add(previous,timeline.Values[timeline.Count-1]);
            cycleDays=days;
            if (found.Count==cycles.Count && found.All(pair=>cycles.ContainsKey(pair.Key) &&
                cycles[pair.Key]==pair.Value) && observations.SequenceEqual(timeline) &&
                conflicts.SetEquals(observationConflicts)) return;
            cycles=found;
            observations=timeline;
            observationConflicts=conflicts;
            MergedVersion=-1;
        }

        // A different creator can only be overridden when a unique weekly reset
        // agrees with the last authenticated account observation before this call.
        private static string SampleOwner(Log log, WeeklyLogSample sample)
        {
            if (UseLedger && !log.Neutral) return log.AccountKey;
            string owner;
            if (log.AccountKey==null && !log.LegacyOwner) return null;
            if (!cycles.TryGetValue(sample.Reset,out owner)) return log.AccountKey;
            if (owner==log.AccountKey || owner==null) return owner;
            int lo=0, hi=observations.Count;
            while (lo<hi)
            {
                int mid=(lo+hi)/2;
                if (observations.Keys[mid]<=sample.UtcTicks) lo=mid+1; else hi=mid;
            }
            return lo>0 && observations.Values[lo-1]==sample.Reset ? owner : null;
        }

        private sealed class Ownership
        {
            private readonly Dictionary<long,string> byTime=new Dictionary<long,string>();
            private readonly Dictionary<string,string> byTurn=new Dictionary<string,string>();
            public static Ownership Split(Log log)
            {
                if (log.WeeklySamples==null || cycles.Count==0 || !log.WeeklySamples.Any(p=>SampleOwner(log,p)!=log.AccountKey)) return null;
                var split=new Ownership();
                foreach (var point in log.WeeklySamples)
                {
                    if (point.Reset<=0) continue;
                    string prior, key=SampleOwner(log,point);
                    split.byTime[point.UtcTicks]=split.byTime.TryGetValue(point.UtcTicks,out prior) && prior!=key ? null : key;
                }
                foreach (var e in log.Entries)
                {
                    string prior,key;
                    if (e.RootTurn==null || !split.byTime.TryGetValue(e.At.UtcTicks,out key)) continue;
                    split.byTurn[e.RootTurn]=split.byTurn.TryGetValue(e.RootTurn,out prior) && prior!=key ? null : key;
                }
                return split;
            }
            public string Owner(Entry e)
            {
                string key;
                if (e.HasBaseline && e.LastKey!=e.Usage.Key) return null;
                if (byTime.TryGetValue(e.At.UtcTicks,out key)) return key;
                if (e.RootTurn!=null && byTurn.TryGetValue(e.RootTurn,out key)) return key;
                return null;
            }
        }

        // Use only direct, explicitly owned pages and children. An inferred owner
        // never becomes evidence for a second turn, another thread or another scan.
        private static Dictionary<string, string> TurnOwners(IEnumerable<Log> logs)
        {
            var owners = new Dictionary<string, string>(StringComparer.Ordinal);
            var wanted = new HashSet<string>(logs.Where(l => l.LegacyOwner && !l.Subagent && l.Thread != null).Select(l => l.Thread));
            if (wanted.Count == 0) return owners;
            foreach (var log in logs)
            {
                if (log.AccountKey == null || log.Provider != "openai" || log.Thread == null) continue;
                string thread = log.Subagent ? log.Parent : log.Thread;
                if (!wanted.Contains(thread) || log.Subagent && thread == log.Thread || Ownership.Split(log)!=null) continue;
                foreach (var root in log.OwnRoots)
                {
                    string key = thread + "/" + (log.Subagent ? "" : log.Session) + "/" + root, prior;
                    owners[key] = log.ExcludedRoots.Contains(root) || owners.TryGetValue(key, out prior) &&
                        prior != log.AccountKey ? null : log.AccountKey;
                }
            }
            return owners;
        }

        private static string LegacyTurnOwner(Log log, Entry e, Dictionary<string, string> owners)
        {
            if (!log.LegacyOwner || log.Subagent || log.Thread == null || log.Thread != e.Thread ||
                !log.OwnRoots.Contains(e.RootTurn) || log.ExcludedRoots.Contains(e.RootTurn) ||
                e.LastKey != e.Usage.Key) return null;
            string child, page;
            bool hasChild = owners.TryGetValue(log.Thread + "//" + e.RootTurn, out child);
            bool hasPage = owners.TryGetValue(log.Thread + "/" + log.Session + "/" + e.RootTurn, out page);
            if (hasChild && hasPage && child != page) return null;
            return hasChild ? child : page;
        }

        private sealed class ForkInheritanceCandidate
        {
            public Issue Pending;
            public Entry VerifiedEntry, AnchorEntry;
            public Snapshot AnchorSnapshot;
            public List<Log> AncestorPages;
        }

        private static ForkInheritanceCandidate TryBuildForkInheritanceCandidate(
            Log log, Issue pending, Snapshot first, Counts firstCounts, Entry entry, Entry verifiedEntry, Counts baseline,
            string accountKey, List<Log> allSessionPages, List<Tuple<Snapshot, Counts, Log>> sessionTimeline,
            HashSet<Entry> overlaps, Dictionary<string, List<Tuple<Entry, Log>>> responseEntries)
        {
            // A partially verified ancestor needs an explicit fork and a real position.
            // A timestamp alone cannot establish how much history was inherited.
            if (log.ForkedFrom == null || log.HistoryBaseThread != log.ForkedFrom ||
                !log.HistoryEndOrdinal.HasValue && !log.HistoryEndOffset.HasValue || sessionTimeline.Count == 0)
                return null;
            if (entry != null)
            {
                if (!first.ConfirmedConsumption || verifiedEntry == null || overlaps.Contains(entry) ||
                    entry.Origin != OfficialOrigin || entry.LastKey == null || entry.LastKey != entry.Usage.Key)
                    return null;
                var diff = firstCounts.Minus(entry.Usage);
                if (diff == null || !diff.SameTokens(baseline)) return null;
                List<Tuple<Entry, Log>> copies;
                if (verifiedEntry.Response != null && responseEntries.TryGetValue(verifiedEntry.Response, out copies))
                    foreach (var pair in copies)
                    {
                        var other = pair.Item2;
                        var oe = pair.Item1;
                        if (oe == verifiedEntry) continue;
                        if (other.Thread != log.Thread || !oe.Usage.SameTokens(verifiedEntry.Usage) ||
                            oe.Origin != OfficialOrigin || other.AccountKey != log.AccountKey ||
                            oe.Model != verifiedEntry.Model || oe.RootTurn != verifiedEntry.RootTurn ||
                            oe.ResponseAt != verifiedEntry.ResponseAt ||
                            oe.Usage.WriteKnown && verifiedEntry.Usage.WriteKnown && oe.Usage.Written != verifiedEntry.Usage.Written)
                            return null;
                    }
            }
            else
            {
                if (first.ZeroOrigin != OfficialOrigin || pending.BaselineKey != first.Key || !firstCounts.SameTokens(baseline))
                    return null;
            }
            foreach (var p in allSessionPages)
            {
                if (p.LineageConflict || p.PrefixCorrupt || !SameBaselineAccount(log, p, true, accountKey) ||
                    PageHasNonOfficialBefore(p, pending.At, otherOnly: true))
                    return null;
            }
            int firstMatch = sessionTimeline.FindIndex(item => item.Item2.SameTokens(baseline));
            int lastMatch = sessionTimeline.Count - 1;
            if (firstMatch < 0 || !sessionTimeline[lastMatch].Item2.SameTokens(baseline))
                return null;
            var owner = VerifiedSnapshotOwner(log, first);
            if (owner == null || PageContradictsAccount(log, owner, pending.At) || SnapshotContradictsAccount(log, first, owner))
                return null;
            foreach (var p in allSessionPages)
                if (PageContradictsAccount(p, owner, pending.At))
                    return null;
            Snapshot anchorSnap = null;
            Counts anchorCounts = null;
            Entry anchorEntry = null;
            for (int k = firstMatch; k <= lastMatch; k++)
            {
                var s = sessionTimeline[k].Item1;
                var c = sessionTimeline[k].Item2;
                var p = sessionTimeline[k].Item3;
                if (s.ZeroOrigin == OtherOrigin) return null;
                var activeAt = ActiveLedgerOwner(s.At.UtcTicks);
                if (activeAt != null && activeAt != owner) return null;
                long w;
                if (SnapshotWritten(s, false, out w) && !WrittenCompatible(s, first, verifiedEntry, baseline, c))
                    return null;
                if (!s.ConfirmedConsumption) continue;
                var pe = SnapshotEntry(p, s);
                if (pe == null || pe.Origin != OfficialOrigin || !IsDirectTrustedAnchor(p, s, pe, null, true, OfficialOrigin)) return null;
                if (VerifiedSnapshotOwner(p, s) != owner || SnapshotContradictsAccount(p, s, owner)) return null;
                if (anchorSnap != null && anchorSnap.At != s.At) return null;
                if (anchorSnap == null)
                {
                    anchorSnap = s;
                    anchorCounts = c;
                    anchorEntry = pe;
                }
            }
            if (anchorSnap == null || anchorEntry == null) return null;
            if (!WrittenCompatible(anchorSnap, first, verifiedEntry, baseline, anchorCounts)) return null;
            if (ObservationRun(anchorSnap.At.UtcTicks, owner) != ObservationRun(pending.At.UtcTicks, owner) ||
                HasObservationConflictBetween(anchorSnap.At.UtcTicks, pending.At.UtcTicks))
                return null;
            return new ForkInheritanceCandidate {
                Pending = pending,
                VerifiedEntry = verifiedEntry, AnchorEntry = anchorEntry, AnchorSnapshot = anchorSnap,
                AncestorPages = allSessionPages
            };
        }

        private static bool FinalizeForkInheritanceCandidate(ForkInheritanceCandidate cand,
            Dictionary<string, Entry> selected, Dictionary<string, string> history, HashSet<string> inherited,
            List<Issue> queryIssues)
        {
            if (cand.VerifiedEntry != null)
            {
                Entry childSel;
                if (!selected.TryGetValue(cand.Pending.Key, out childSel) || childSel.Origin != OfficialOrigin ||
                    !childSel.Usage.SameTokens(cand.VerifiedEntry.Usage))
                    return false;
                if (queryIssues.Any(q => q.Code == "INVALID_TOKEN_EVENT" && q.Key == cand.Pending.Key))
                    return false;
            }
            Entry anchorSel;
            bool anchorPresent = selected.TryGetValue(cand.AnchorSnapshot.EventKey, out anchorSel) &&
                anchorSel.Origin == OfficialOrigin && anchorSel.Usage.SameTokens(cand.AnchorEntry.Usage);
            if (!anchorPresent && cand.AnchorEntry.Response != null)
                anchorPresent = selected.Values.Any(e => e.Response == cand.AnchorEntry.Response &&
                    e.Origin == OfficialOrigin && e.Usage.SameTokens(cand.AnchorEntry.Usage));
            if (!anchorPresent) return false;

            Func<string, bool> hasUnresolvedIssue = key => queryIssues.Any(q =>
                q.Key == key && (q.Code == "SOURCE_UNCONFIRMED" || q.Code == "BASELINE_MISSING" || q.Code == "ACCOUNT_UNCONFIRMED") &&
                !inherited.Contains(q.Key) && !inherited.Contains(OriginalEventKey(history, q.Key)));

            foreach (var p in cand.AncestorPages)
            {
                foreach (var e in p.Entries)
                {
                    if (e.Origin == OtherOrigin) return false;
                    if (e.Origin == UnknownOrigin)
                    {
                        if (e.At == default(DateTimeOffset)) return false;
                        Entry sel;
                        bool protectedInTimeline = selected.TryGetValue(e.Key, out sel) &&
                            sel.Origin == UnknownOrigin && sel.At == e.At;
                        if (!protectedInTimeline && e.Response != null)
                            protectedInTimeline = selected.Values.Any(s => s.Response == e.Response &&
                                s.Origin == UnknownOrigin && s.At == e.At);
                        if (!protectedInTimeline && !hasUnresolvedIssue(e.Key))
                            return false;
                    }
                }
                Counts prevSnapCounts = null;
                foreach (var s in p.Snapshots)
                {
                    if (s.ZeroOrigin == OtherOrigin) return false;
                    var sc = Entry.Counter(s.Key);
                    if (sc == null) return false;
                    if (!s.ConfirmedConsumption && s.Key != "0/0/0")
                    {
                        if ((prevSnapCounts == null || !sc.SameTokens(prevSnapCounts)) && !hasUnresolvedIssue(s.EventKey))
                            return false;
                    }
                    prevSnapCounts = sc;
                }
                foreach (var qi in p.Issues)
                {
                    if (qi.Excluded || qi.Code == "INVALID_TIMESTAMP" || qi.Code == "INVALID_TOKEN_EVENT" ||
                        qi.Code == "COUNTER_RESET" || qi.Code == "MALFORMED_LINE")
                        return false;
                }
            }
            return true;
        }

        private sealed class BoundedPriorUnknownCheck
        {
            public DateTimeOffset PriorAt;
            public string ExpectedOwner;
            public List<Entry> PriorUnknowns;
            public Entry[] PlainEndpoints;
        }

        private sealed class PaginatedReconciliationCandidate
        {
            public Issue Pending;
            public Entry VerifiedEntry, PriorEntry;
            public Snapshot PriorSnapshot;
            public string Owner;
            public List<Entry> PriorUnknowns;
        }

        private static readonly Regex RolloutTimestampPrefixPattern = new Regex(
            @"^rollout-(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2})(?:\.\d+)?(?:Z|[+-]\d{2}-?\d{2})?-(.+)$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex RolloutSingleIdPattern = new Regex(
            @"^[A-Za-z0-9-]{1,80}$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex BareUuidPattern = new Regex(
            @"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex RolloutDoubleUuidPattern = new Regex(
            @"^([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})_([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex RolloutLikePrefixPattern = new Regex(
            @"^rollout-(?:\d|.*_)",
            RegexOptions.Compiled | RegexOptions.CultureInvariant | RegexOptions.IgnoreCase);

        private static void ParseRolloutName(string path, out string pageId, out string threadPrefix, out bool invalidRollout)
        {
            pageId = null;
            threadPrefix = null;
            invalidRollout = false;
            if (String.IsNullOrEmpty(path)) return;
            var name = Path.GetFileName(path);
            if (String.IsNullOrEmpty(name)) return;
            string stem;
            if (name.EndsWith(".jsonl.zst", StringComparison.OrdinalIgnoreCase)) stem = name.Substring(0, name.Length - 10);
            else if (name.EndsWith(".jsonl", StringComparison.OrdinalIgnoreCase)) stem = name.Substring(0, name.Length - 6);
            else return;
            var tsMatch = RolloutTimestampPrefixPattern.Match(stem);
            if (tsMatch.Success)
            {
                DateTime parsedTs;
                if (!DateTime.TryParseExact(tsMatch.Groups[1].Value, "yyyy-MM-dd'T'HH-mm-ss",
                    CultureInfo.InvariantCulture, DateTimeStyles.None, out parsedTs))
                {
                    invalidRollout = true;
                    return;
                }
                var rest = tsMatch.Groups[2].Value;
                if (rest.IndexOf('_') >= 0)
                {
                    var pair = RolloutDoubleUuidPattern.Match(rest);
                    if (pair.Success)
                    {
                        threadPrefix = pair.Groups[1].Value;
                        pageId = pair.Groups[2].Value;
                        return;
                    }
                    invalidRollout = true;
                    return;
                }
                if (RolloutSingleIdPattern.IsMatch(rest))
                {
                    pageId = rest;
                    return;
                }
                invalidRollout = true;
                return;
            }
            if (BareUuidPattern.IsMatch(stem))
            {
                pageId = stem;
                return;
            }
            if (RolloutLikePrefixPattern.IsMatch(stem))
            {
                invalidRollout = true;
                return;
            }
            int sep = stem.IndexOf('_');
            if (sep >= 0)
            {
                string left = stem.Substring(0, sep), right = stem.Substring(sep + 1);
                if (BareUuidPattern.IsMatch(left) || BareUuidPattern.IsMatch(right))
                    invalidRollout = true;
            }
        }

        private static string RolloutPageId(string path)
        {
            string pageId, threadPrefix;
            bool invalidRollout;
            ParseRolloutName(path, out pageId, out threadPrefix, out invalidRollout);
            return invalidRollout ? "" : pageId;
        }

        private struct PageOrdinalInfo { public bool Valid, VerifiedRoot; public long Start; }

        private static string PhysicalSourceId(Log page)
        {
            if (page == null || String.IsNullOrEmpty(page.FileId)) return null;
            if (!page.FileId.StartsWith("g:", StringComparison.Ordinal)) return page.FileId;
            var parts = page.FileId.Split(':');
            return parts.Length >= 3 ? parts[1] : page.FileId;
        }

        private static bool SamePhysicalPage(Log a, Log b)
        {
            if (a == null || b == null) return false;
            if (a == b) return true;
            string sa = PhysicalSourceId(a), sb = PhysicalSourceId(b);
            if (sa != null && sa == sb) return true;
            return !String.IsNullOrEmpty(a.PageId) && a.PageId == b.PageId;
        }

        private static long CutEndOffset(Log page, int cut)
        {
            if (page == null || cut <= 0) return -1;
            if (page.LineEnds != null) return cut <= page.LineEnds.Count ? page.LineEnds[cut - 1] : -1;
            var snap = page.Snapshots.Find(s => s.Line == cut);
            return snap != null && snap.EndOffset > 0 ? snap.EndOffset : -1;
        }

        private static bool MatchesHistoryBasePage(Log candidate, Log child)
        {
            if (candidate == null || child == null || candidate == child || child.HistoryBaseThread == null) return false;
            if (child.PageId != null && child.PageId.Length == 0) return false;
            if (candidate.PageId != null)
            {
                if (candidate.PageId.Length == 0) return false;
                if (child.PageId != null && candidate.PageId == child.PageId) return false;
                return candidate.PageId == child.HistoryBaseThread;
            }
            return candidate.Thread == child.HistoryBaseThread;
        }

        private static bool HasPageIdCollision(string targetPageId, Log child, string expectedSession, bool isFork, ILookup<string, Log> byPageId)
        {
            if (String.IsNullOrEmpty(targetPageId) || byPageId == null) return false;
            string firstThread = null, firstSession = null;
            foreach (var p in byPageId[targetPageId])
            {
                if (p == child || p.LineageConflict || p.PrefixCorrupt || p.Tail != null) return true;
                if (p.Provider != child.Provider || p.AccountKey != child.AccountKey || p.LegacyOwner != child.LegacyOwner) return true;
                if (!isFork)
                {
                    if (p.Thread != child.Thread || p.Session != expectedSession) return true;
                }
                else
                {
                    if (child.HistoryBaseSession != null && p.Session != child.HistoryBaseSession) return true;
                    if (firstThread == null) { firstThread = p.Thread; firstSession = p.Session; }
                    else if (p.Thread != firstThread || p.Session != firstSession) return true;
                }
            }
            return false;
        }

        private static bool EntryInCutPrefix(Log page, Entry entry, int cutLine)
        {
            if (cutLine <= 0) return true;
            if (entry.Key != null && entry.Key.StartsWith("compaction/", StringComparison.Ordinal))
            {
                if (!String.IsNullOrEmpty(entry.Response))
                {
                    bool sawLine = false;
                    for (int i = 0; i < page.TurnRecords.Count; i++)
                    {
                        var r = page.TurnRecords[i];
                        if (r.Response != entry.Response || r.Line <= 0) continue;
                        sawLine = true;
                        if (r.Line <= cutLine) return true;
                    }
                    if (sawLine) return false;
                }
                return true;
            }
            for (int i = 0; i < page.Snapshots.Count; i++)
            {
                var s = page.Snapshots[i];
                if (s.EventKey == entry.Key)
                    return s.Line <= 0 || s.Line <= cutLine;
            }
            return true;
        }

        private static bool TryCollectIsolatedPriorUnknowns(IEnumerable<Log> pages, Dictionary<Log, int> chainCuts,
            DateTimeOffset anchorAt, DateTimeOffset through, out List<Entry> unknowns)
        {
            unknowns = new List<Entry>();
            var seenKeys = new HashSet<string>(StringComparer.Ordinal);
            foreach (var p in pages)
            {
                int? cut = null;
                if (chainCuts != null)
                {
                    foreach (var pair in chainCuts)
                        if (SamePhysicalPage(p, pair.Key)) { cut = pair.Value; break; }
                }
                for (int i = 0; i < p.Entries.Count; i++)
                {
                    var e = p.Entries[i];
                    if (e.Origin != UnknownOrigin || e.At > through) continue;
                    if (cut.HasValue && !EntryInCutPrefix(p, e, cut.Value)) continue;
                    if (e.At == default(DateTimeOffset) || e.At >= anchorAt || !e.HasBaseline ||
                        (e.LastKey != null && e.LastKey != e.Usage.Key))
                        return false;
                    if (seenKeys.Add(e.Key)) unknowns.Add(e);
                }
                for (int i = 0; i < p.Issues.Count; i++)
                {
                    var iss = p.Issues[i];
                    if (iss.Code != "SOURCE_UNCONFIRMED") continue;
                    if (cut.HasValue && iss.Line > 0 && iss.Line > cut.Value) continue;
                    if (iss.At != default(DateTimeOffset) && iss.At > through) continue;
                    if (iss.At == default(DateTimeOffset) || iss.At >= anchorAt || iss.Before) return false;
                }
            }
            return true;
        }

        private static bool PriorUnknownsCleanInProjection(DateTimeOffset priorAt, string expectedOwner, List<Entry> unknowns,
            Dictionary<string, string> scoped, Dictionary<string, byte> finalSources, HashSet<string> emittedSourceUnconfirmed,
            HashSet<string> conflict)
        {
            if (unknowns == null || unknowns.Count == 0) return true;
            for (int i = 0; i < unknowns.Count; i++)
            {
                var u = unknowns[i];
                if (u == null || u.At == default(DateTimeOffset) || u.At >= priorAt || conflict.Contains(u.Key))
                    return false;
                byte src;
                if (!finalSources.TryGetValue(u.Key, out src) || src == OtherOrigin)
                    return false;
                string uOwner;
                scoped.TryGetValue(u.Key, out uOwner);
                if (src == OfficialOrigin)
                {
                    if (uOwner == null || (expectedOwner != null && uOwner != expectedOwner))
                        return false;
                }
                else
                {
                    if (uOwner != null || !emittedSourceUnconfirmed.Contains(u.Key))
                        return false;
                }
            }
            return true;
        }

        // Verify that every authenticated observation spanning [startTicks, endTicks]
        // belongs strictly to owner and that every break between them is a clean
        // same-account segment transition without conflicts or account switches.
        private static bool SameOwnerAcrossSegmentBreaks(long startTicks, long endTicks, string owner)
        {
            if (String.IsNullOrEmpty(owner) || startTicks >= endTicks || observations.Count == 0) return false;
            if (HasObservationConflictBetween(startTicks, endTicks)) return false;
            int startNext = NextObservation(startTicks);
            int endNext = NextObservation(endTicks);
            if (startNext <= 0 || endNext <= 0) return false;
            for (int i = startNext - 1; i < endNext; i++)
            {
                double v = observations.Values[i];
                if (v == 0)
                {
                    string left, right;
                    if (observationConflicts.Contains(observations.Keys[i]) || i == 0 || i + 1 >= observations.Count ||
                        observations.Keys[i] != observations.Keys[i + 1] - 1 ||
                        !cycles.TryGetValue(observations.Values[i - 1], out left) || left != owner ||
                        !cycles.TryGetValue(observations.Values[i + 1], out right) || right != owner)
                        return false;
                    long prevTicks = observations.Keys[i - 1];
                    long nextUnix = new DateTimeOffset(observations.Keys[i + 1], TimeSpan.Zero).ToUnixTimeSeconds();
                    bool sameCycleBreak = cycleBreaks.ContainsKey(prevTicks);
                    bool resetAdvance = observations.Values[i - 1] <= nextUnix && observations.Values[i + 1] > observations.Values[i - 1];
                    if (!sameCycleBreak && !resetAdvance) return false;
                    continue;
                }
                string seen;
                if (!cycles.TryGetValue(v, out seen) || seen != owner) return false;
            }
            return true;
        }

        // Resolve the two coordinates against the same physical page using verified
        // cumulative ordinals (or legacy local ordinals) and decompressed LineEnds.
        private static int PaginationCutWithStart(Log page, Log child, PageOrdinalInfo ord)
        {
            var row = child.HistoryEndOrdinal;
            var bytes = child.HistoryEndOffset;
            if (page.Line <= 0 || !row.HasValue && !bytes.HasValue) return 0;
            long start = ord.Valid ? ord.Start : 0;
            if (page.LineEnds != null && page.LineEnds.Count != page.Line) return 0;
            if (!bytes.HasValue)
            {
                if (row.Value <= 0) return 0;
                if (start <= 0) return row.Value <= page.Line ? (int)row.Value : 0;
                bool localFit = row.Value <= page.Line;
                bool globalFit = ord.Valid && ord.VerifiedRoot && row.Value > start && row.Value - start <= page.Line;
                if (localFit == globalFit) return 0;
                return globalFit ? (int)(row.Value - start) : (int)row.Value;
            }
            int byteLine;
            if (page.LineEnds != null)
                byteLine = page.LineEnds.BinarySearch(bytes.Value) + 1;
            else
            {
                // Older offline frames can vouch for a recorded logical token
                // boundary, never for a compressed file length.
                var exact = page.Snapshots.Find(s => s.EndOffset == bytes.Value);
                byteLine = exact == null ? 0 : exact.Line;
            }
            if (byteLine <= 0 || byteLine > page.Line) return 0;
            if (!row.HasValue || row.Value == byteLine || start > 0 && row.Value - start == byteLine)
                return byteLine;
            return 0;
        }

        private static PageOrdinalInfo ResolvePageStartOrdinal(Log page, ILookup<string, Log> byThread,
            ILookup<string, Log> byPageId, Dictionary<Log, PageOrdinalInfo> cache, HashSet<Log> visiting)
        {
            PageOrdinalInfo cached;
            if (cache.TryGetValue(page, out cached)) return cached;
            if (page.LineageConflict)
                return cache[page] = new PageOrdinalInfo { Valid = false };
            if (page.HistoryBaseThread == null)
                return cache[page] = new PageOrdinalInfo { Valid = true, VerifiedRoot = true, Start = 0 };
            if (!page.HistoryEndOrdinal.HasValue || page.HistoryEndOrdinal.Value <= 0)
                return cache[page] = new PageOrdinalInfo { Valid = false };
            if (!visiting.Add(page))
                return new PageOrdinalInfo { Valid = false };
            try
            {
                bool isFork = page.ForkedFrom != null || page.Parent != null;
                var target = page.HistoryBaseThread;
                string expectedSession = page.HistoryBaseSession ?? page.Session;
                if (page.PageId != null && page.PageId.Length == 0)
                    return cache[page] = new PageOrdinalInfo { Valid = false };
                var byId = byPageId[target];
                if (byId.Any() && HasPageIdCollision(target, page, expectedSession, isFork, byPageId))
                    return cache[page] = new PageOrdinalInfo { Valid = false };
                var pool = byId.Any() ? byId : byThread[target];
                var eligible = new List<Log>();
                foreach (var cand in pool)
                {
                    if (cand == page || cand.LineageConflict || !MatchesHistoryBasePage(cand, page)) continue;
                    if (!isFork)
                    {
                        if (cand.Thread != page.Thread || cand.Session != expectedSession) continue;
                    }
                    else if (page.HistoryBaseSession != null && cand.Session != page.HistoryBaseSession) continue;
                    eligible.Add(cand);
                }
                if (eligible.Count == 0)
                    return cache[page] = new PageOrdinalInfo { Valid = true, VerifiedRoot = false, Start = page.HistoryEndOrdinal.Value };
                Log matched = null;
                int matchedCut = 0;
                long matchedEndByte = -1;
                PageOrdinalInfo matchedOrd = default(PageOrdinalInfo);
                foreach (var cand in eligible)
                {
                    var candOrd = ResolvePageStartOrdinal(cand, byThread, byPageId, cache, visiting);
                    int cut = PaginationCutWithStart(cand, page, candOrd);
                    if (cut <= 0) continue;
                    long endByte = CutEndOffset(cand, cut);
                    if (matched != null)
                    {
                        if (!SamePhysicalPage(matched, cand) || cut != matchedCut || endByte != matchedEndByte)
                            return cache[page] = new PageOrdinalInfo { Valid = false };
                        if (candOrd.VerifiedRoot && !matchedOrd.VerifiedRoot) { matched = cand; matchedOrd = candOrd; }
                        continue;
                    }
                    matched = cand;
                    matchedCut = cut;
                    matchedEndByte = endByte;
                    matchedOrd = candOrd;
                }
                if (matched == null)
                    return cache[page] = new PageOrdinalInfo { Valid = false };
                bool isGlobal = matchedOrd.Valid && matchedOrd.Start + matchedCut == page.HistoryEndOrdinal.Value;
                if (!isGlobal)
                    return cache[page] = new PageOrdinalInfo { Valid = false };
                return cache[page] = new PageOrdinalInfo { Valid = true, VerifiedRoot = matchedOrd.VerifiedRoot, Start = page.HistoryEndOrdinal.Value };
            }
            finally { visiting.Remove(page); }
        }

        private static bool TryPaginationAnchorAtCut(Log page, int cut, out Snapshot anchor, out bool hasAnyBeforeCut)
        {
            anchor = null;
            hasAnyBeforeCut = false;
            if (cut <= 0) return false;
            foreach (var s in page.Snapshots)
            {
                if (s.Line <= 0 && cut != page.Line) return false;
                if (s.Line > cut) break;
                hasAnyBeforeCut = true;
                if (anchor != null && s.At < anchor.At) return false;
                anchor = s;
            }
            return true;
        }

        private static bool IsEmptyPrefixClean(Log page, int cut, DateTimeOffset childFirstAt)
        {
            if (page.LineageConflict || page.PrefixCorrupt || page.Tail != null) return false;
            if (PageHasNonOfficialBefore(page, childFirstAt, true, cut)) return false;
            for (int i = 0; i < page.TurnRecords.Count; i++)
                if (page.TurnRecords[i].Line <= 0 || page.TurnRecords[i].Line <= cut) return false;
            for (int i = 0; i < page.TurnIssues.Count; i++)
                if (page.TurnIssues[i].Line <= 0 || page.TurnIssues[i].Line <= cut) return false;
            for (int i = 0; i < page.Issues.Count; i++)
            {
                var iss = page.Issues[i];
                if (iss.At == default(DateTimeOffset) || iss.Line <= 0 || iss.Line <= cut) return false;
            }
            return true;
        }

        // The ledger retains a plain file when the completed page moves to an
        // archive. A shorter copy cannot vouch for the cut, but it need not veto
        // the archive if every recorded observation is the same prefix. Keep
        // both copies for ownership, duplicate checks and charge accounting.
        private static bool MatchesRetainedPrefix(Log prefix, Log page, int cut)
        {
            if (prefix.Line <= 0 || prefix.Line >= cut || prefix.LineEnds == null || page.LineEnds == null ||
                prefix.LineEnds.Count != prefix.Line || page.LineEnds.Count < cut ||
                String.IsNullOrEmpty(page.PageId) || prefix.PageId != page.PageId ||
                prefix.LineageConflict || prefix.PrefixCorrupt || prefix.Tail != null || prefix.TurnIssues.Count != 0 ||
                !SamePageMetadata(prefix, page) || prefix.Entries.Count > page.Entries.Count ||
                prefix.Snapshots.Count > page.Snapshots.Count || prefix.TurnRecords.Count > page.TurnRecords.Count ||
                prefix.Issues.Any(i => !i.NeedsBaseline || i.Excluded)) return false;
            for (int i = 0; i < prefix.Line; i++)
                if (prefix.LineEnds[i] != page.LineEnds[i]) return false;
            for (int i = 0; i < prefix.TurnRecords.Count; i++)
            {
                var a = prefix.TurnRecords[i];
                var b = page.TurnRecords[i];
                if (a.Line <= 0 || a.Line != b.Line || a.Response != b.Response || a.Key != b.Key ||
                    a.Thread != b.Thread || a.Root != b.Root) return false;
            }
            for (int i = 0; i < prefix.Snapshots.Count; i++)
            {
                var a = prefix.Snapshots[i];
                var b = page.Snapshots[i];
                if (a.Line <= 0 || a.Line != b.Line || a.EndOffset != b.EndOffset || a.ZeroOrigin != b.ZeroOrigin ||
                    !SameCounterReading(a, b)) return false;
            }
            bool aliased = prefix.AliasedCanonical == page;
            for (int i = 0; i < prefix.Entries.Count; i++)
                if (!(aliased ? SameAliasCompatibleEntry(prefix, prefix.Entries[i], page.Entries[i])
                    : SamePaginatedEntryDetail(prefix.Entries[i], page.Entries[i]))) return false;
            // A file may have stopped between token_usage_record and token_count.
            // TurnRecords alone do not contain the model or the response time.
            var pending = prefix.PendingRecord;
            if (pending != null)
            {
                if (prefix.Compacted || prefix.Entries.Count == page.Entries.Count ||
                    prefix.Snapshots.Count == page.Snapshots.Count) return false;
                var next = page.Snapshots[prefix.Snapshots.Count];
                var paired = page.Entries[prefix.Entries.Count];
                if (next.Line > cut || next.EventKey != paired.Key || paired.Response != pending.Response ||
                    paired.ResponseAt != pending.At.UtcTicks || paired.Model != pending.Model ||
                    paired.Thread != pending.Thread || paired.RootTurn != pending.RootTurn ||
                    paired.ServiceTier != pending.ServiceTier || !paired.Usage.SameTokens(pending.Usage) ||
                    pending.Usage.WriteKnown && (!paired.Usage.WriteKnown || paired.Usage.Written != pending.Usage.Written))
                    return false;
            }
            return (prefix.TurnRecords.Count == page.TurnRecords.Count || page.TurnRecords[prefix.TurnRecords.Count].Line > prefix.Line) &&
                (prefix.Snapshots.Count == page.Snapshots.Count || page.Snapshots[prefix.Snapshots.Count].Line > prefix.Line);
        }

        private static void ResolvePaginationPredecessor(Log child, DateTimeOffset childFirstAt,
            List<Log> initialCandidates, ILookup<string, Log> byThread, ILookup<string, Log> byPageId,
            Dictionary<Log, PageOrdinalInfo> ordinalCache,
            out Log anchorPage, out Snapshot anchor, out int anchorCut,
            out Dictionary<Log, int> chainCuts, out List<Log> anchorPrefixes, out bool ambiguous,
            out PaginationLookupIssue lookupIssue)
        {
            anchorPage = null;
            anchor = null;
            anchorCut = 0;
            chainCuts = new Dictionary<Log, int>();
            anchorPrefixes = null;
            ambiguous = false;
            lookupIssue = PaginationLookupIssue.None;
            var visited = new HashSet<Log> { child };
            var current = child;
            while (true)
            {
                if (current.PageId != null && current.PageId.Length == 0)
                {
                    ambiguous = true;
                    lookupIssue = PaginationLookupIssue.CopyConflict;
                    return;
                }
                string expectedSession = current.HistoryBaseSession ?? current.Session;
                var byId = byPageId[current.HistoryBaseThread];
                if (byId.Any() && HasPageIdCollision(current.HistoryBaseThread, current, expectedSession, false, byPageId))
                {
                    ambiguous = true;
                    lookupIssue = PaginationLookupIssue.CopyConflict;
                    return;
                }
                IEnumerable<Log> pool;
                if (current == child) pool = initialCandidates;
                else pool = byId.Any() ? byId : byThread[current.HistoryBaseThread];
                var matches = new List<Tuple<Log, int, long>>();
                var incomplete = new List<Log>();
                bool sawCandidate = false;
                foreach (var page in pool)
                {
                    if (page == current || page.Thread != current.Thread || page.Session != expectedSession ||
                        !MatchesHistoryBasePage(page, current))
                        continue;
                    // A prior-generation snapshot row emptied by ResolveGenerations was
                    // already superseded in full by the live revision of the same file.
                    if (page.FileId != null && page.FileId.StartsWith("g:", StringComparison.Ordinal) &&
                        page.Snapshots.Count == 0 && page.Entries.Count == 0 &&
                        (page.BaselineRecords == null || page.BaselineRecords.Count == 0) &&
                        page.Issues.Count == 0 && page.Tail == null)
                        continue;
                    sawCandidate = true;
                    if (page.LineageConflict || page.PrefixCorrupt || page.Tail != null)
                    {
                        ambiguous = true;
                        lookupIssue = PaginationLookupIssue.CopyConflict;
                        return;
                    }
                    var ord = ResolvePageStartOrdinal(page, byThread, byPageId, ordinalCache, new HashSet<Log>());
                    int cut = PaginationCutWithStart(page, current, ord);
                    if (cut <= 0)
                    {
                        if (!String.IsNullOrEmpty(page.PageId) && page.PageId == current.HistoryBaseThread) incomplete.Add(page);
                        continue;
                    }
                    matches.Add(Tuple.Create(page, cut, CutEndOffset(page, cut)));
                }
                if (matches.Count == 0)
                {
                    ambiguous = incomplete.Count != 0;
                    lookupIssue = sawCandidate ? PaginationLookupIssue.CoordinateMismatch : PaginationLookupIssue.MissingPredecessor;
                    return;
                }
                var best = matches[0];
                for (int i = 1; i < matches.Count; i++)
                {
                    var cand = matches[i];
                    if (cand.Item1.AliasedCanonical == null && best.Item1.AliasedCanonical != null ||
                        (cand.Item1.AliasedCanonical == null) == (best.Item1.AliasedCanonical == null) &&
                        cand.Item1.LineEnds != null && best.Item1.LineEnds == null)
                        best = cand;
                }
                Snapshot bestAnchor;
                bool bestHasSnap;
                // File order cannot decide whether the short copy is accepted.
                if (incomplete.Any(p => matches.Any(m => !MatchesRetainedPrefix(p, m.Item1, m.Item2))) ||
                    !TryPaginationAnchorAtCut(best.Item1, best.Item2, out bestAnchor, out bestHasSnap))
                {
                    ambiguous = true;
                    lookupIssue = PaginationLookupIssue.CopyConflict;
                    return;
                }
                for (int i = 0; i < matches.Count; i++)
                {
                    var m = matches[i];
                    if (m.Item1 == best.Item1) continue;
                    Snapshot mAnchor;
                    bool mHasSnap;
                    if (!SamePhysicalPage(best.Item1, m.Item1) || m.Item2 != best.Item2 || m.Item3 != best.Item3 ||
                        !TryPaginationAnchorAtCut(m.Item1, m.Item2, out mAnchor, out mHasSnap) ||
                        mHasSnap != bestHasSnap ||
                        (bestHasSnap && (mAnchor == null || bestAnchor == null || mAnchor.EventKey != bestAnchor.EventKey)))
                    {
                        ambiguous = true;
                        lookupIssue = PaginationLookupIssue.CopyConflict;
                        return;
                    }
                    if (m.Item1.HistoryBaseThread != best.Item1.HistoryBaseThread ||
                        m.Item1.HistoryBaseSession != best.Item1.HistoryBaseSession ||
                        m.Item1.HistoryEndOrdinal != best.Item1.HistoryEndOrdinal ||
                        m.Item1.HistoryEndOffset != best.Item1.HistoryEndOffset ||
                        !bestHasSnap && !IsEmptyPrefixClean(m.Item1, m.Item2, childFirstAt))
                    {
                        ambiguous = true;
                        lookupIssue = PaginationLookupIssue.CopyConflict;
                        return;
                    }
                }
                if (bestHasSnap)
                {
                    if (bestAnchor == null || bestAnchor.At >= childFirstAt || visited.Contains(best.Item1))
                    {
                        lookupIssue = PaginationLookupIssue.CopyConflict;
                        return;
                    }
                    chainCuts[best.Item1] = best.Item2;
                    anchorPage = best.Item1;
                    anchor = bestAnchor;
                    anchorCut = best.Item2;
                    anchorPrefixes = incomplete;
                    return;
                }
                // Empty intermediate page before the cut: verify cleanliness and walk backward.
                if (!IsEmptyPrefixClean(best.Item1, best.Item2, childFirstAt) ||
                    best.Item1.HistoryBaseThread == null ||
                    (!best.Item1.HistoryEndOrdinal.HasValue && !best.Item1.HistoryEndOffset.HasValue))
                {
                    lookupIssue = best.Item1.HistoryBaseThread == null ? PaginationLookupIssue.MissingPredecessor : PaginationLookupIssue.CopyConflict;
                    return;
                }
                if (!visited.Add(best.Item1))
                {
                    ambiguous = true;
                    lookupIssue = PaginationLookupIssue.CopyConflict;
                    return;
                }
                chainCuts[best.Item1] = best.Item2;
                current = best.Item1;
            }
        }

        private static bool SamePaginatedEntryDetail(Entry a, Entry b)
        {
            if (a == null || b == null) return false;
            return a.Key == b.Key && a.At == b.At && a.Thread == b.Thread && a.ServiceTier == b.ServiceTier &&
                a.Origin == b.Origin && a.Reset == b.Reset && a.LastKey == b.LastKey &&
                a.RootTurn == b.RootTurn && a.Response == b.Response && a.ResponseAt == b.ResponseAt &&
                a.Model == b.Model && a.Usage.SameTokens(b.Usage) &&
                (!a.Usage.WriteKnown || !b.Usage.WriteKnown || a.Usage.Written == b.Usage.Written);
        }

        private static bool SamePageMetadata(Log a, Log b)
        {
            return a.Session == b.Session && a.AccountKey == b.AccountKey && a.MetadataAt == b.MetadataAt &&
                a.Provider == b.Provider && a.Subagent == b.Subagent && a.Parent == b.Parent && a.ForkedFrom == b.ForkedFrom &&
                a.HistoryBaseThread == b.HistoryBaseThread && a.HistoryBaseSession == b.HistoryBaseSession &&
                a.HistoryEndOrdinal == b.HistoryEndOrdinal && a.HistoryEndOffset == b.HistoryEndOffset;
        }

        private static bool SameCounterReading(Snapshot a, Snapshot b)
        {
            return a.EventKey == b.EventKey && a.Key == b.Key && a.Fingerprint == b.Fingerprint &&
                a.TotalWritten == b.TotalWritten && a.LastWritten == b.LastWritten && a.ConfirmedConsumption == b.ConfirmedConsumption;
        }

        private static bool SamePaginatedSnapshotCopy(Log page, Snapshot snap, Log reference, Snapshot refSnap, Entry refEntry)
        {
            return SamePageMetadata(page, reference) && SameCounterReading(snap, refSnap) &&
                SnapshotOrigin(page, snap) == OfficialOrigin && SamePaginatedEntryDetail(SnapshotEntry(page, snap), refEntry);
        }

        private static bool ResponseHasConflict(Entry target, Log targetPage, bool disallowSameSessionPredecessor,
            int afterLine, int throughLine,
            List<Log> allSessionPages, DateTimeOffset issueAt, Snapshot disallowEvent,
            Dictionary<string, List<Tuple<Entry, Log>>> responseEntries, ILookup<string, Tuple<PrefixRecord, Log>> prefixes)
        {
            // Unmatched records can contradict this reading only inside its
            // response interval. Identity conflicts still veto across all pages.
            if (targetPage.TurnIssues.Any(q=>q.Line<=0 || q.Line>afterLine && q.Line<=throughLine)) return true;
            foreach (var record in targetPage.TurnRecords)
            {
                if (record.Response == target.Response)
                {
                    if (record.Key != target.Usage.Key || record.Thread != target.Thread ||
                        target.RootTurn != null && record.Root != target.RootTurn) return true;
                    continue;
                }
                if (record.Line>0 && (record.Line<=afterLine || record.Line>throughLine)) continue;
                if (disallowSameSessionPredecessor && target.Response != null)
                {
                    // On the new page the first identified response must be the one
                    // paired with the opening reading. Later turns are independent.
                    if (record.Line>0 || record == targetPage.TurnRecords[0]) return true;
                    continue;
                }
                List<Tuple<Entry, Log>> matched;
                if (responseEntries.TryGetValue(record.Response, out matched) &&
                    matched.Any(pair => pair.Item2 == targetPage && pair.Item1.Usage.Key == record.Key &&
                        pair.Item1.Thread == record.Thread)) continue;
                if (prefixes[record.Response].Any(pair => pair.Item2 == targetPage && pair.Item1.Usage.Key == record.Key))
                    continue;
                return true;
            }
            if (String.IsNullOrEmpty(target.Response)) return false;
            if (disallowSameSessionPredecessor && allSessionPages != null)
            {
                foreach (var p in allSessionPages)
                {
                    if (!p.Snapshots.Any(s => s.At < issueAt)) continue;
                    if (p.Entries.Any(e => e.Response == target.Response) ||
                        p.TurnRecords.Any(r => r.Response == target.Response) ||
                        (p.BaselineRecords != null && p.BaselineRecords.Any(r => r.Response == target.Response)))
                        return true;
                }
            }
            List<Tuple<Entry, Log>> copies;
            if (responseEntries.TryGetValue(target.Response, out copies))
            {
                foreach (var pair in copies)
                {
                    var oe = pair.Item1;
                    var other = pair.Item2;
                    if (oe == target) continue;
                    if (disallowEvent != null && oe.Key == disallowEvent.EventKey) return true;
                    if (other.Thread != targetPage.Thread || other.Session != targetPage.Session ||
                        other.AccountKey != targetPage.AccountKey || other.Subagent || other.Parent != null ||
                        other.ForkedFrom != null || oe.Origin != OfficialOrigin ||
                        !SamePaginatedEntryDetail(oe, target))
                        return true;
                }
            }
            if (prefixes != null)
            {
                foreach (var copy in prefixes[target.Response])
                {
                    var pr = copy.Item1;
                    var other = copy.Item2;
                    if (other.AccountKey != targetPage.AccountKey || pr.RootTurn != target.RootTurn ||
                        (target.ResponseAt != 0 && pr.At.UtcTicks != target.ResponseAt) ||
                        pr.Model != target.Model || !pr.Usage.SameTokens(target.Usage) ||
                        (pr.Usage.WriteKnown && target.Usage.WriteKnown && pr.Usage.Written != target.Usage.Written))
                        return true;
                }
            }
            return false;
        }

        private static PaginatedReconciliationCandidate TryBuildPaginatedReconciliationCandidate(
            Log log, Issue pending, Snapshot first, Counts firstCounts, Entry verifiedEntry, Counts baseline,
            Log priorPage, Snapshot prior, Counts priorCounts, int anchorCut, Dictionary<Log, int> chainCuts,
            List<Log> anchorPrefixes, List<Entry> priorUnknowns, string owner,
            List<Log> allSessionPages, IEnumerable<Log> threadPages, Dictionary<string, List<Tuple<Entry, Log>>> responseEntries,
            ILookup<string, Tuple<PrefixRecord, Log>> prefixes)
        {
            // Prove the declared seam independently of the login segment. This
            // proof can discharge the gap, never verify an entry.
            if (baseline == null || log.Subagent || log.Parent != null || log.ForkedFrom != null ||
                log.LineageConflict || log.PrefixCorrupt || log.BaselineRecords != null ||
                (log.PageId != null && log.PageId.Length == 0) ||
                !log.MetadataAt.HasValue || log.MetadataAt.Value > first.At ||
                first.Startup || first.HistoryKey != null ||
                pending.Code != "BASELINE_MISSING" || !pending.Before || !pending.NeedsBaseline || pending.Excluded ||
                !pending.Missing.HasValue || pending.Missing.Value != baseline.Total ||
                baseline.Total <= 0 || baseline.Cached > baseline.Input ||
                log.Provider != "openai" || log.AccountKey != owner || pending.Session != log.Session ||
                first.Thread != log.Thread || first.Session != log.Session ||
                log.HistoryBaseThread == null || anchorCut <= 0 || chainCuts == null || !chainCuts.ContainsKey(priorPage) ||
                (log.Tail != null && (log.Tail.At == default(DateTimeOffset) || log.Tail.At <= pending.At)))
                return null;

            foreach (var next in log.Snapshots.Skip(1))
            {
                if (next.At < first.At) return null;
                if (next.At != first.At) continue;
                var counts = Entry.Counter(next.Key);
                if (counts == null || counts.Minus(firstCounts) == null) return null;
            }

            if (verifiedEntry.Origin != OfficialOrigin || verifiedEntry.LastKey != verifiedEntry.Usage.Key ||
                verifiedEntry.Usage.Total <= 0)
                return null;
            var diff = firstCounts.Minus(verifiedEntry.Usage);
            if (diff == null || !diff.SameTokens(baseline) || !priorCounts.SameTokens(baseline))
                return null;
            long firstTotalW, firstLastW, priorTotalW;
            bool hasFirstTotalW = SnapshotWritten(first, false, out firstTotalW);
            bool hasSnapLastW = SnapshotWritten(first, true, out firstLastW);
            if (hasSnapLastW && verifiedEntry.Usage.WriteKnown && firstLastW != verifiedEntry.Usage.Written)
                return null;
            if (hasFirstTotalW)
            {
                // Old frames can retain the total but omit the write count carried
                // only by token_usage_record. Wait for the raw page in that case.
                if (!hasSnapLastW && !verifiedEntry.Usage.WriteKnown) return null;
                long earlier = firstTotalW - (hasSnapLastW ? firstLastW : verifiedEntry.Usage.Written);
                long priorLastW;
                if (earlier < 0 || earlier > priorCounts.Input - priorCounts.Cached ||
                    SnapshotWritten(prior, true, out priorLastW) && earlier < priorLastW ||
                    SnapshotWritten(prior, false, out priorTotalW) && earlier != priorTotalW)
                    return null;
            }

            string expectedPriorSession = log.HistoryBaseSession ?? log.Session;
            if (prior.At >= pending.At || !prior.ConfirmedConsumption ||
                !priorPage.MetadataAt.HasValue || priorPage.MetadataAt.Value > prior.At ||
                priorPage.Provider != "openai" || priorPage.AccountKey != owner ||
                priorPage.Thread != log.Thread || (chainCuts.Count == 1 && priorPage.Session != expectedPriorSession) ||
                priorPage.Subagent || priorPage.Parent != null || priorPage.ForkedFrom != null ||
                priorPage.LineageConflict || priorPage.PrefixCorrupt || priorPage.Tail != null ||
                PageHasNonOfficialBefore(priorPage, pending.At, true, anchorCut) ||
                PageContradictsAccount(priorPage, owner, pending.At))
                return null;
            for (int i = 0; i < priorPage.Issues.Count; i++)
            {
                var iss = priorPage.Issues[i];
                var code = iss.Code;
                if ((code == "INVALID_TIMESTAMP" || code == "INVALID_TOKEN_EVENT" ||
                     code == "COUNTER_RESET" || code == "MALFORMED_LINE") &&
                    (iss.Line <= 0 || iss.Line <= anchorCut || iss.At == default(DateTimeOffset) || iss.At <= pending.At))
                    return null;
            }
            var priorEntry = SnapshotEntry(priorPage, prior);
            if (priorEntry == null || priorEntry.Origin != OfficialOrigin ||
                priorEntry.LastKey == null || priorEntry.LastKey != priorEntry.Usage.Key ||
                !IsDirectTrustedAnchor(priorPage, prior, priorEntry, null, true, OfficialOrigin))
                return null;
            Snapshot recheckedAnchor;
            bool recheckedHasSnap;
            if (!TryPaginationAnchorAtCut(priorPage, anchorCut, out recheckedAnchor, out recheckedHasSnap) ||
                !recheckedHasSnap || recheckedAnchor != prior)
                return null;

            long priorCutByte = CutEndOffset(priorPage, anchorCut);
            var sessionSet = new HashSet<Log>(allSessionPages);
            foreach (var p in allSessionPages)
            {
                if (p.LineageConflict || p.PrefixCorrupt || p.Tail != null)
                    return null;
                if (p == priorPage) continue;
                bool isSamePhysicalPrior = SamePhysicalPage(p, priorPage);
                int pCut = 0;
                foreach (var pair in chainCuts)
                    if (SamePhysicalPage(p, pair.Key)) { pCut = pair.Value; break; }
                foreach (var s in p.Snapshots)
                {
                    if (pCut > 0 && s.Line > pCut) continue;
                    if (s.At < pending.At)
                    {
                        var sc = Entry.Counter(s.Key);
                        if (sc == null) return null;
                        if (s.At > prior.At) return null;
                        if (s.At == prior.At || sc.SameTokens(baseline))
                        {
                            Snapshot copyAnchor;
                            bool copyHasSnap;
                            if (!isSamePhysicalPrior || s.At != prior.At ||
                                (p.Line < anchorCut ? !anchorPrefixes.Contains(p) : CutEndOffset(p, anchorCut) != priorCutByte) ||
                                !SamePaginatedSnapshotCopy(p, s, priorPage, prior, priorEntry) ||
                                !TryPaginationAnchorAtCut(p, Math.Min(p.Line, anchorCut), out copyAnchor, out copyHasSnap) ||
                                !copyHasSnap || copyAnchor != s)
                                return null;
                        }
                    }
                    else if (s.At == pending.At)
                    {
                        if (p.Snapshots.Count == 0 || p.Snapshots[0] != s ||
                            (p.PageId != null && p.PageId.Length == 0) ||
                            (p.PageId != null && log.PageId != null && p.PageId != log.PageId) ||
                            !SamePaginatedSnapshotCopy(p, s, log, first, verifiedEntry))
                            return null;
                    }
                }
            }
            if (threadPages != null)
            {
                foreach (var other in threadPages)
                {
                    if (other == log || sessionSet.Contains(other)) continue;
                    // Rotating the session selects the prior session for the proof.
                    // An equivalent copy of the new page is not another predecessor.
                    if (log.HistoryBaseSession!=null && log.HistoryBaseSession!=log.Session &&
                        SamePhysicalPage(other,log) && !other.LineageConflict && !other.PrefixCorrupt && other.Tail==null &&
                        other.Snapshots.Count>0 && SamePaginatedSnapshotCopy(other,other.Snapshots[0],log,first,verifiedEntry))
                        continue;
                    if (other.Entries.Any(e => e.Key == first.EventKey) ||
                        other.Snapshots.Any(s => s.EventKey == first.EventKey))
                        return null;
                }
            }

            if (!SameOwnerAcrossSegmentBreaks(prior.At.UtcTicks, pending.At.UtcTicks, owner))
                return null;
            if (!String.IsNullOrEmpty(verifiedEntry.Response) && verifiedEntry.Response == priorEntry.Response)
                return null;
            int previousIndex=priorPage.Snapshots.IndexOf(prior)-1;
            int afterLine=previousIndex<0 ? 0 : priorPage.Snapshots[previousIndex].Line;
            if (ResponseHasConflict(verifiedEntry, log, true, 0, first.Line>0 ? first.Line : log.Line,
                allSessionPages, pending.At, prior, responseEntries, prefixes))
                return null;
            if (ResponseHasConflict(priorEntry, priorPage, false, afterLine, anchorCut,
                null, pending.At, first, responseEntries, prefixes))
                return null;

            return new PaginatedReconciliationCandidate {
                Pending = pending,
                VerifiedEntry = verifiedEntry,
                PriorEntry = priorEntry,
                PriorSnapshot = prior,
                Owner = owner,
                PriorUnknowns = priorUnknowns != null && priorUnknowns.Count > 0 ? priorUnknowns : null
            };
        }

        private static bool FinalizePaginatedReconciliation(PaginatedReconciliationCandidate cand,
            Dictionary<string, Entry> selected, Dictionary<string, string> scoped,
            Dictionary<string, byte> finalSources, HashSet<string> emittedSourceUnconfirmed,
            HashSet<string> conflict, List<Issue> queryIssues, out bool contradicted)
        {
            contradicted = false;
            if (cand == null || cand.Pending == null || cand.VerifiedEntry == null ||
                cand.PriorSnapshot == null || cand.PriorEntry == null || String.IsNullOrEmpty(cand.Owner))
                return false;
            if (!PriorUnknownsCleanInProjection(cand.PriorSnapshot.At, cand.Owner, cand.PriorUnknowns,
                scoped, finalSources, emittedSourceUnconfirmed, conflict))
            {
                contradicted = true;
                return false;
            }
            if (conflict.Contains(cand.Pending.Key) || conflict.Contains(cand.PriorSnapshot.EventKey))
                return false;
            Entry childSel, priorSel;
            if (!selected.TryGetValue(cand.Pending.Key, out childSel) ||
                !SamePaginatedEntryDetail(childSel, cand.VerifiedEntry))
                return false;
            if (!selected.TryGetValue(cand.PriorSnapshot.EventKey, out priorSel) ||
                !SamePaginatedEntryDetail(priorSel, cand.PriorEntry))
                return false;
            string childOwner, priorOwner;
            if (!scoped.TryGetValue(cand.Pending.Key, out childOwner) || childOwner != cand.Owner ||
                !scoped.TryGetValue(cand.PriorSnapshot.EventKey, out priorOwner) || priorOwner != cand.Owner)
                return false;
            for (int i = 0; i < queryIssues.Count; i++)
            {
                var q = queryIssues[i];
                if (q.Code == "INVALID_TOKEN_EVENT" &&
                    (q.Key == cand.Pending.Key || q.Key == cand.PriorSnapshot.EventKey))
                    return false;
                if (q != cand.Pending && q.NeedsBaseline && q.Key == cand.Pending.Key &&
                    (PaginatedReconciliations == null || !PaginatedReconciliations.ContainsKey(q)))
                    return false;
            }
            return true;
        }

        private static Dictionary<string,PaginatedReconciliationCandidate> Merge(HashSet<string> present, string accountKey, bool machine=false)
        {
            var queryIssues = new List<Issue>();
            var logs = new List<Log>(present.Count);
            int entryCount = 0;
            var threadTiers = new Dictionary<string, List<TierChange>>(StringComparer.Ordinal);
            var threadParents = new Dictionary<string, string>(StringComparer.Ordinal);
            var transfers=new HashSet<string>(StringComparer.Ordinal);
            var splitPages=new HashSet<Log>();
            var available = present.Where(Logs.ContainsKey).Select(file => Logs[file]).ToList();
            var owners = accountKey == null ? null : TurnOwners(available);
            foreach (var original in available)
            {
                var split=accountKey==null ? null : Ownership.Split(original);
                if (split==null && accountKey != null && original.AccountKey != null && original.AccountKey != accountKey) continue;
                var log = original.ResolveCompressions(queryIssues);
                if (accountKey != null && (log.AccountKey == null || split!=null))
                {
                    var scoped = new Log { Thread = log.Thread, PageId = log.PageId, Session = log.Session, AccountKey = accountKey, Provider = log.Provider,
                        Parent = log.Parent, Subagent = log.Subagent, ForkedFrom = log.ForkedFrom,
                        HistoryBaseThread = log.HistoryBaseThread, HistoryBaseSession = log.HistoryBaseSession,
                        HistoryEndOrdinal = log.HistoryEndOrdinal, HistoryEndOffset = log.HistoryEndOffset,
                        LineageConflict = log.LineageConflict, PrefixCorrupt = log.PrefixCorrupt,
                        BaselineRecords = log.BaselineRecords, Tail = log.Tail, MetadataAt = log.MetadataAt };
                    if (split!=null) splitPages.Add(scoped);
                    int snapshotIndex = 0;
                    foreach (var entry in log.Entries)
                    {
                        var owner = split==null ? log.AccountKey : split.Owner(entry);
                        if (log.LegacyOwner)
                        {
                            var linked=LegacyTurnOwner(log,entry,owners);
                            owner=owner==null ? linked : linked!=null && linked!=owner ? null : owner;
                        }
                        if (owner == accountKey) scoped.Entries.Add(log.LegacyOwner && entry.TierAtTicks == 0 ? entry.WithTier(TierUnknown, 0) : entry);
                        else if (owner!=null && log.AccountKey==accountKey && split!=null)
                        {
                            // Only an exact old receipt may leave its former account.
                            transfers.Add(AcceptedStamp(entry));
                        }
                        else if (owner == null)
                        {
                            var problem = Unconfirmed(entry, "ACCOUNT_UNCONFIRMED");
                            if (entry.HasBaseline && entry.LastKey != entry.Usage.Key)
                            {
                                // A catch-up covers a range. Do not limit the gap to its final five-minute slot.
                                problem.Before = true;
                                while (snapshotIndex < log.Snapshots.Count && log.Snapshots[snapshotIndex].EventKey != entry.Key)
                                    snapshotIndex++;
                                if (snapshotIndex > 0 && snapshotIndex < log.Snapshots.Count)
                                {
                                    var prior = log.Snapshots[snapshotIndex - 1];
                                    var baseline = Entry.Counter(log.Snapshots[snapshotIndex].Key).Minus(entry.Usage);
                                    if (baseline != null && baseline.Key == prior.Key && prior.At <= entry.At) problem.Since = prior.At;
                                }
                            }
                            queryIssues.Add(problem);
                        }
                    }
                    queryIssues.AddRange(log.Issues.Where(i => i.Code == "SOURCE_UNCONFIRMED"));
                    if (scoped.Entries.Count == 0) continue;
                    var keys = new HashSet<string>(scoped.Entries.Select(e => e.Key));
                    scoped.Snapshots.AddRange(log.Snapshots.Where(s => keys.Contains(s.EventKey)));
                    scoped.Issues.AddRange(log.Issues.Where(i => i.Code != "SOURCE_UNCONFIRMED" && keys.Contains(i.Key)));
                    log = scoped;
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
                if (log.Tail != null) queryIssues.Add(log.Tail);
                entryCount += log.Entries.Count;
            }
            var byThread = logs.Where(l=>l.Thread!=null).ToLookup(l=>l.Thread, StringComparer.Ordinal);
            var byPageId = logs.Where(l=>!String.IsNullOrEmpty(l.PageId)).ToLookup(l=>l.PageId, StringComparer.Ordinal);
            var pageOrdinalCache = new Dictionary<Log, PageOrdinalInfo>();
            // Only index pages actually used in a timeline. The first entry
            // for each event wins, exactly as in SnapshotEntry. A later merge
            // may include corrections or different generations of the file.
            var timelineEntries = new Dictionary<Log, Dictionary<string, Entry>>();
            var shared = byThread
                .Where(g=>g.Skip(1).Any()).ToDictionary(g=>g.Key);
            Dictionary<string, List<Tuple<Entry, Log>>> responseEntries = null;
            ILookup<string,Tuple<PrefixRecord,Log>> prefixes = null;
            if (logs.Any(l => l.BaselineRecords != null && l.BaselineRecords.Count > 0 ||
                machine && l.HistoryBaseThread != null && l.Issues.Any(i => i.NeedsBaseline)))
            {
                // Compare copies by response identity without rescanning every page for each record.
                prefixes = logs.Where(l => l.BaselineRecords != null)
                    .SelectMany(l => l.BaselineRecords, (l,r) => Tuple.Create(r,l))
                    .ToLookup(p => p.Item1.Response, StringComparer.Ordinal);
                responseEntries = new Dictionary<string, List<Tuple<Entry, Log>>>(StringComparer.Ordinal);
                foreach (var src in logs)
                foreach (var ent in src.Entries)
                {
                    if (String.IsNullOrEmpty(ent.Response)) continue;
                    List<Tuple<Entry, Log>> list;
                    if (!responseEntries.TryGetValue(ent.Response, out list))
                        responseEntries[ent.Response] = list = new List<Tuple<Entry, Log>>();
                    list.Add(Tuple.Create(ent, src));
                }
            }
            // Page evidence belongs only to this merge. Removing or replacing a
            // supporting page must not leave a certified entry in the file index.
            var verified = new HashSet<Entry>();
            var overlaps = new HashSet<Entry>();
            var pageReplays = new Dictionary<string,PaginatedReconciliationCandidate>(StringComparer.Ordinal);
            var pageOwners = new Dictionary<Issue,Log>();
            var forkCandidates = new List<ForkInheritanceCandidate>();
            var paginatedCandidates = machine ? new Dictionary<Issue, PaginatedReconciliationCandidate>() : null;
            var boundedUnknowns = machine ? new Dictionary<Issue, BoundedPriorUnknownCheck>() : null;
            var seamIssues = machine ? new Dictionary<string, PaginationLookupIssue>(StringComparer.Ordinal) : null;
            var clearedSeams = machine ? new HashSet<string>(StringComparer.Ordinal) : null;
            Action<string, PaginationLookupIssue> noteSeam = (seamKey, kind) => {
                if (seamIssues == null || String.IsNullOrEmpty(seamKey)) return;
                PaginationLookupIssue existing;
                if (!seamIssues.TryGetValue(seamKey, out existing) || kind > existing) seamIssues[seamKey] = kind;
            };
            foreach (var log in logs)
            foreach (var issue in log.Issues)
            {
                if (issue.NeedsBaseline && log.Snapshots.Count>0 && log.Snapshots[0].EventKey==issue.Key && issue.At!=default(DateTimeOffset))
                {
                    bool trackPaginationSeam = machine && !log.Subagent && log.Parent == null && log.HistoryBaseThread != null;
                    var seamDiag = PaginationLookupIssue.None;
                    var first=log.Snapshots[0];
                    var firstCounts=Entry.Counter(first.Key);
                    var entry=first.ConfirmedConsumption ? log.Entries.FirstOrDefault(e=>e.Key==issue.Key) : null;
                    var baseline=issue.BaselineKey!=null ? Entry.Counter(issue.BaselineKey) : null;
                    var pending=issue;
                    byte firstOrigin=machine ? SnapshotOrigin(log,first) : OfficialOrigin;
                    var verifiedEntry=machine && entry!=null && entry.Origin!=firstOrigin ? null : entry;
                    List<Log> allSessionPages=null;
                    bool sessionMonotonic=true;
                    bool hasUntimedBad=false;
                    DateTimeOffset? lastBadAt=null;
                    Snapshot sessionPrior=null;
                    Counts sessionPriorCounts=null;
                    bool fork=false, inheritedPage=false, rejectedAncestor=false;
                    List<Tuple<Snapshot,Counts,Log>> sessionTimeline=null;
                    if (issue.Session!=null && log.Thread!=null && !log.LineageConflict)
                    {
                        allSessionPages=byThread[log.Thread].Where(p=>p!=log && p.Session==issue.Session).ToList();
                        // A copied fork or rotated-session page starts at the same reading, not at a predecessor.
                        // Check each copy against the parent separately. Never let an
                        // inconsistent declaration fall back to an ordinary opening balance.
                        if (machine && (log.ForkedFrom!=null || log.HistoryBaseSession!=null && log.HistoryBaseSession!=issue.Session))
                        {
                            for (int k=allSessionPages.Count-1;k>=0;k--)
                            {
                                var copy=allSessionPages[k];
                                if (copy.Snapshots.Count==0 || copy.Snapshots[0].At!=first.At ||
                                    !copy.Issues.Any(i=>i.NeedsBaseline && i.At==first.At)) continue;
                                var other=copy.Snapshots[0];
                                var copiedEntry=SnapshotEntry(copy,other);
                                if (copy.LineageConflict || copy.PrefixCorrupt || copy.MetadataAt!=log.MetadataAt ||
                                    (copy.PageId!=null && copy.PageId.Length==0) || (log.PageId!=null && log.PageId.Length==0) ||
                                    (copy.PageId!=null && log.PageId!=null && copy.PageId!=log.PageId) ||
                                    copy.ForkedFrom!=log.ForkedFrom || copy.HistoryBaseThread!=log.HistoryBaseThread ||
                                    copy.HistoryBaseSession!=log.HistoryBaseSession || copy.HistoryEndOrdinal!=log.HistoryEndOrdinal ||
                                    copy.HistoryEndOffset!=log.HistoryEndOffset || !SameBaselineAccount(log,copy,true,accountKey) ||
                                    other.EventKey!=first.EventKey || other.Fingerprint!=first.Fingerprint ||
                                    (copiedEntry==null)!=(entry==null) || copiedEntry!=null &&
                                    (copiedEntry.Response!=entry.Response || copiedEntry.ResponseAt!=entry.ResponseAt ||
                                     copiedEntry.RootTurn!=entry.RootTurn || copiedEntry.Model!=entry.Model ||
                                     copiedEntry.Reset!=entry.Reset || copiedEntry.LastKey!=entry.LastKey) ||
                                    other.TotalWritten!=first.TotalWritten || other.LastWritten!=first.LastWritten ||
                                    SnapshotOrigin(copy,other)!=firstOrigin)
                                {
                                    rejectedAncestor=true;
                                    seamDiag=PaginationLookupIssue.CopyConflict;
                                }
                                else allSessionPages.RemoveAt(k);
                            }
                        }
                        // Use one proof path for both a continuation and a declared ancestor.
                        // A competing local predecessor must be resolved on its own timeline.
                        var target=log.HistoryBaseThread ?? log.ForkedFrom ?? log.Parent;
                        if (!rejectedAncestor && target!=null && first.HistoryKey==null &&
                            (target!=log.Thread || log.HistoryBaseSession!=null && log.HistoryBaseSession!=issue.Session) &&
                            !allSessionPages.Any(p=>p.Snapshots.Any(s=>s.At<=first.At) ||
                                p.Issues.Any(i=>i.At==default(DateTimeOffset) || i.At<=first.At)))
                        {
                            fork=log.Parent!=null || log.ForkedFrom!=null;
                            var byId=byPageId[target];
                            bool hasById=byId.Any();
                            bool pageIdCollision=hasById && log.HistoryBaseThread!=null &&
                                HasPageIdCollision(target,log,log.HistoryBaseSession ?? log.Session,fork,byPageId);
                            var targetPool = hasById ? byId : byThread[target];
                            var candidates=pageIdCollision ? new List<Log>() : targetPool.Where(p=>p!=log &&
                                (log.HistoryBaseSession==null || p.Session==log.HistoryBaseSession) &&
                                (log.HistoryBaseThread!=null ? MatchesHistoryBasePage(p,log) : p.PageId==null || p.PageId.Length>0)).ToList();
                            if (candidates.Count>0 && candidates[0].Session!=null &&
                                candidates.All(p=>p.Session==candidates[0].Session && !p.LineageConflict &&
                                    p.Parent!=log.Thread && p.ForkedFrom!=log.Thread &&
                                    (String.IsNullOrEmpty(log.PageId) || p.HistoryBaseThread!=log.PageId) &&
                                    (target==log.Thread || p.Thread==log.Thread || p.HistoryBaseThread!=log.Thread)) &&
                                (!fork || log.MetadataAt.HasValue && log.MetadataAt.Value<=first.At && baseline!=null) &&
                                (verifiedEntry==null || verifiedEntry.Response==null ||
                                    !candidates.Any(p=>p.Entries.Any(e=>e.Response==verifiedEntry.Response) ||
                                        p.TurnRecords.Any(r=>r.Response==verifiedEntry.Response) ||
                                        (p.BaselineRecords!=null && p.BaselineRecords.Any(r=>r.Response==verifiedEntry.Response)))))
                            {
                                bool forkCutFailed = false;
                                if (fork) candidates=candidates.ConvertAll(p=>{
                                    var ord=ResolvePageStartOrdinal(p,byThread,byPageId,pageOrdinalCache,new HashSet<Log>());
                                    int cut=PaginationCutWithStart(p,log,ord);
                                    if (cut<=0 && (log.HistoryEndOrdinal.HasValue || log.HistoryEndOffset.HasValue)) forkCutFailed=true;
                                    return p.InheritedPrefix(log,cut);
                                });
                                if (candidates.Contains(null))
                                {
                                    rejectedAncestor=true;
                                    seamDiag=forkCutFailed ? PaginationLookupIssue.CoordinateMismatch : PaginationLookupIssue.CopyConflict;
                                    fork=false;
                                }
                                else
                                {
                                    allSessionPages=candidates;
                                    inheritedPage=true;
                                }
                            }
                            else
                            {
                                if (pageIdCollision || candidates.Count>0 || fork && (hasById || byThread[target].Any(p=>p!=log)))
                                {
                                    rejectedAncestor=true;
                                    seamDiag=PaginationLookupIssue.CopyConflict;
                                }
                                else if (log.HistoryBaseThread!=null) seamDiag=PaginationLookupIssue.MissingPredecessor;
                                fork=false;
                            }
                        }
                        else if (trackPaginationSeam && allSessionPages.Count==0 && seamDiag==PaginationLookupIssue.None)
                            seamDiag=PaginationLookupIssue.MissingPredecessor;
                    }
                    else if (trackPaginationSeam && log.LineageConflict)
                        seamDiag=PaginationLookupIssue.CopyConflict;
                    if (allSessionPages!=null && allSessionPages.Count>0)
                    {
                    // Collect malformed events up to issue.At on this session. An older
                    // malformed event before a trusted anchor must not disable overlap
                    // protection or invalidate a clean counter segment strictly after it.
                    Action<Issue> recordBad=bad=>{
                        if (bad.At==default(DateTimeOffset)) hasUntimedBad=true;
                        else if (!lastBadAt.HasValue || bad.At>lastBadAt.Value) lastBadAt=bad.At;
                    };
                    foreach (var bad in log.Issues)
                        if ((bad.Code=="INVALID_TIMESTAMP" || bad.Code=="INVALID_TOKEN_EVENT" ||
                             bad.Code=="COUNTER_RESET" || bad.Code=="MALFORMED_LINE") &&
                            (bad.Line>0 && bad.Line<issue.Line || bad.At==default(DateTimeOffset) || bad.At<=issue.At))
                            recordBad(bad);
                    foreach (var page in allSessionPages)
                        foreach (var bad in page.Issues)
                            if ((bad.Code=="INVALID_TIMESTAMP" || bad.Code=="INVALID_TOKEN_EVENT" ||
                                 bad.Code=="COUNTER_RESET" || bad.Code=="MALFORMED_LINE") &&
                                (bad.At==default(DateTimeOffset) || bad.At<=issue.At))
                                recordBad(bad);

                    // Verify a single monotonic, conflict-free and reset-free session counter
                    // chain up to issue.At before accepting baseline proof or overlap vetoes.
                    sessionTimeline=new List<Tuple<Snapshot,Counts,Log>>();
                    sessionMonotonic=firstCounts!=null && !allSessionPages.Any(p=>p.LineageConflict ||
                        (trackPaginationSeam && p.PageId!=null && p.PageId.Length==0));
                    bool positioned=machine && !fork && !log.Subagent && log.Parent==null &&
                        log.HistoryBaseThread!=null && (log.HistoryEndOrdinal.HasValue || log.HistoryEndOffset.HasValue);
                    Log predecessor=null;
                    Snapshot cutAnchor=null;
                    int anchorCut=0;
                    Dictionary<Log, int> chainCuts=null;
                    List<Log> anchorPrefixes=null;
                    if (positioned)
                    {
                        bool ambiguousPred;
                        PaginationLookupIssue predIssue;
                        // Locate the cut before comparing amounts. A real residual
                        // must never be compared with the independent suffix.
                        ResolvePaginationPredecessor(log, issue.At, allSessionPages, byThread, byPageId, pageOrdinalCache,
                            out predecessor, out cutAnchor, out anchorCut, out chainCuts, out anchorPrefixes, out ambiguousPred, out predIssue);
                        if (ambiguousPred) { rejectedAncestor = true; sessionMonotonic = false; }
                        if (predIssue > seamDiag) seamDiag = predIssue;
                        if (predecessor != null && !allSessionPages.Contains(predecessor))
                        {
                            allSessionPages = new List<Log>(allSessionPages);
                            foreach (var cp in chainCuts.Keys)
                                if (cp != log && !allSessionPages.Contains(cp)) allSessionPages.Add(cp);
                        }
                    }
                    foreach (var page in allSessionPages)
                    {
                        // This is a view for the proof only. Keep the full page
                        // for accounting, duplicate checks and subsequent pages.
                        if (predecessor!=null && page!=predecessor) continue;
                        bool hasBefore=false, hasEqual=false;
                        Snapshot after=null;
                        foreach (var s in page.Snapshots)
                        {
                            if (cutAnchor!=null && s.Line>cutAnchor.Line) break;
                            if (cutAnchor==null && !fork && inheritedPage && (log.HistoryEndOrdinal.HasValue || log.HistoryEndOffset.HasValue))
                            {
                                // Counted lines are one-based. For older pages without per-reading
                                // positions only a fully covered page can vouch for a reading.
                                if (log.HistoryEndOrdinal.HasValue && (s.Line>0 ? s.Line : page.Line)>log.HistoryEndOrdinal.Value ||
                                    log.HistoryEndOffset.HasValue && (s.EndOffset>0 ? s.EndOffset>log.HistoryEndOffset.Value :
                                        page.Offset!=log.HistoryEndOffset.Value)) continue;
                            }
                            if (s.At<issue.At) { hasBefore=true; sessionTimeline.Add(Tuple.Create(s,Entry.Counter(s.Key),page)); }
                            else if (s.At==issue.At)
                            {
                                hasEqual=true;
                                if (s.Key!=first.Key) { sessionMonotonic=false; break; }
                            }
                            else if (after==null || s.At<after.At) after=s;
                        }
                        if (!sessionMonotonic) break;
                        if (hasBefore && !hasEqual && after!=null)
                        {
                            var afterCounts=Entry.Counter(after.Key);
                            if (afterCounts==null || afterCounts.Minus(firstCounts)==null) { sessionMonotonic=false; break; }
                        }
                    }
                    if (sessionMonotonic && sessionTimeline.Count>0)
                    {
                        sessionTimeline.Sort((a,b)=>a.Item1.At.CompareTo(b.Item1.At));
                        long previousWrites=-1;
                        Snapshot lastWritten=null;
                        for (int i=0;i<sessionTimeline.Count;i++)
                        {
                            var s=sessionTimeline[i].Item1;
                            var c=sessionTimeline[i].Item2;
                            if (c==null) { sessionMonotonic=false; break; }
                            long writes;
                            if (SnapshotWritten(s,false,out writes))
                            {
                                if (lastWritten!=null)
                                {
                                    var change=c.Minus(Entry.Counter(lastWritten.Key));
                                    if (change==null || writes<previousWrites || writes-previousWrites>change.Input-change.Cached)
                                    { sessionMonotonic=false; break; }
                                }
                                lastWritten=s; previousWrites=writes;
                            }
                            if (sessionPrior!=null && s.At==sessionPrior.At)
                            {
                                if (s.Key!=sessionPrior.Key) { sessionMonotonic=false; break; }
                                continue;
                            }
                            if (sessionPrior!=null && c.Minus(sessionPriorCounts)==null) { sessionMonotonic=false; break; }
                            sessionPrior=s; sessionPriorCounts=c;
                        }
                    }
                    // When a predecessor cut is located, unaliased sibling copies in the
                    // same session that directly contradict counters or response identity
                    // at/before the cut still veto the timeline, while non-conflicting
                    // early pages or independent post-cut suffixes do not widen a valid bound.
                    if (sessionMonotonic && predecessor != null && cutAnchor != null && sessionPriorCounts != null)
                    {
                        Dictionary<string, Entry> predEntries = null;
                        foreach (var other in allSessionPages)
                        {
                            if (other == predecessor || SamePhysicalPage(other, predecessor)) continue;
                            for (int si = 0; si < other.Snapshots.Count; si++)
                            {
                                var os = other.Snapshots[si];
                                if (os.At == cutAnchor.At)
                                {
                                    if (os.Key != cutAnchor.Key) { sessionMonotonic = false; break; }
                                }
                                else if (os.At == issue.At)
                                {
                                    if (os.Key != first.Key) { sessionMonotonic = false; break; }
                                }
                            }
                            if (!sessionMonotonic) { seamDiag = PaginationLookupIssue.CopyConflict; break; }
                            if (other.Entries.Count > 0 && predecessor.Entries.Count > 0)
                            {
                                if (predEntries == null)
                                {
                                    predEntries = new Dictionary<string, Entry>(predecessor.Entries.Count, StringComparer.Ordinal);
                                    for (int ei = predecessor.Entries.Count - 1; ei >= 0; ei--)
                                    {
                                        var pe = predecessor.Entries[ei];
                                        if (pe.At <= cutAnchor.At && EntryInCutPrefix(predecessor, pe, anchorCut))
                                            predEntries[pe.Key] = pe;
                                    }
                                }
                                for (int ei = 0; ei < other.Entries.Count; ei++)
                                {
                                    var oe = other.Entries[ei];
                                    if (oe.At > cutAnchor.At) continue;
                                    Entry pe;
                                    if (predEntries.TryGetValue(oe.Key, out pe) &&
                                        (oe.Origin != pe.Origin || oe.Reset != pe.Reset || !oe.Usage.SameTokens(pe.Usage) ||
                                         oe.Response != null && pe.Response != null && oe.Response != pe.Response))
                                    {
                                        sessionMonotonic = false;
                                        seamDiag = PaginationLookupIssue.CopyConflict;
                                        break;
                                    }
                                }
                                if (!sessionMonotonic) break;
                            }
                        }
                    }

                    // Positive baseline proof and gap bounding stay strictly isolated by source.
                    // Explicit API/other-provider records veto unconditionally; isolated, localized
                    // UnknownOrigin entries strictly before the trusted anchor are verified later in ProjectFamily.
                    bool pureOther=machine && firstOrigin==OtherOrigin && IsPureOtherPage(log) &&
                        allSessionPages.All(p=>p.Provider==log.Provider && IsPureOtherPage(p));
                    List<Log> pages;
                    if (machine)
                    {
                        if (pureOther) pages=allSessionPages;
                        else if (firstOrigin==OfficialOrigin && !PageHasNonOfficialBefore(log,issue.At) &&
                            !allSessionPages.Any(p=>{
                                int? pCut=null;
                                if (chainCuts!=null) foreach (var pair in chainCuts) if (SamePhysicalPage(p,pair.Key)) { pCut=pair.Value; break; }
                                return PageHasNonOfficialBefore(p,issue.At,true,pCut);
                            }))
                            pages=allSessionPages.Where(p=>SameBaselineAccount(log,p,machine,accountKey)).ToList();
                        else pages=new List<Log>();
                    }
                    else pages=allSessionPages.Where(p=>SameBaselineAccount(log,p,machine,accountKey)).ToList();

                    var timeline=new List<Tuple<Snapshot,Counts,Log>>();
                    bool chainValid=sessionMonotonic && !hasUntimedBad && firstCounts!=null && pages.Count>0 &&
                        (!inheritedPage || pages.Count==allSessionPages.Count);
                    // A fork is not a linear continuation. Only an exact pre-fork
                    // counter can identify which part of its parent was inherited.
                    var chainSource=sessionTimeline;
                    if (chainValid && fork)
                    {
                        int end=sessionTimeline.FindLastIndex(item=>item.Item2.SameTokens(baseline));
                        if (end<0 || ((log.HistoryEndOrdinal.HasValue || log.HistoryEndOffset.HasValue) && end!=sessionTimeline.Count-1))
                            chainValid=false;
                        else chainSource=sessionTimeline.GetRange(0,end+1);
                    }
                    if (chainValid)
                    {
                        var allowed=new HashSet<Log>(pages);
                        foreach (var item in chainSource)
                            if (allowed.Contains(item.Item3)) timeline.Add(item);
                    }
                    Snapshot prior=null;
                    Counts priorCounts=null;
                    Log priorPage=null;
                    bool priorAnchored=false;
                    bool timeAnchored=false;
                    DateTimeOffset? timeAnchorStart=null;
                    if (chainValid && timeline.Count>0)
                    {
                        // Fork views are transient slices. Do not retain all of
                        // their indexes until every other branch has finished.
                        var pageEntries = fork ? new Dictionary<Log, Dictionary<string, Entry>>() : timelineEntries;
                        for (int i=0;i<timeline.Count; )
                        {
                            var at=timeline[i].Item1.At;
                            var c=timeline[i].Item2;
                            Snapshot stepSnap=timeline[i].Item1;
                            Log stepPage=timeline[i].Item3;
                            bool stepAnchored=false;
                            bool stepTimeAnchored=false;
                            DateTimeOffset? stepStart=null;
                            while (i<timeline.Count && timeline[i].Item1.At==at)
                            {
                                var s=timeline[i].Item1;
                                var p=timeline[i].Item3;
                                Dictionary<string, Entry> entries;
                                if (!pageEntries.TryGetValue(p, out entries))
                                {
                                    entries = new Dictionary<string, Entry>(p.Entries.Count, StringComparer.Ordinal);
                                    for (int k = p.Entries.Count - 1; k >= 0; k--)
                                        entries[p.Entries[k].Key] = p.Entries[k];
                                    pageEntries.Add(p, entries);
                                }
                                Entry pe;
                                entries.TryGetValue(s.EventKey, out pe);
                                bool direct=IsDirectTrustedAnchor(p,s,pe,lastBadAt,machine,firstOrigin);
                                bool chained=false;
                                if (!direct && priorAnchored && priorCounts!=null && (!lastBadAt.HasValue || prior.At>lastBadAt.Value))
                                {
                                    if (s.ConfirmedConsumption && pe!=null && pe.LastKey!=null && (!machine || pe.Origin==firstOrigin))
                                    {
                                        var prev=c.Minus(Entry.Counter(pe.LastKey));
                                        chained=prev!=null && priorCounts.SameTokens(prev);
                                    }
                                    else if (c.SameTokens(priorCounts) && (!machine || SnapshotOrigin(p,s)==firstOrigin))
                                        chained=true;
                                }
                                bool ok=direct || chained;
                                bool timeOk=ok;
                                DateTimeOffset? candidateStart=ok ? s.At : (DateTimeOffset?)null;
                                if (!timeOk)
                                {
                                    if (HasProvenBaselineStart(p,s,lastBadAt,machine,firstOrigin,responseEntries,prefixes))
                                    {
                                        timeOk=true;
                                        candidateStart=p.BaselineRecords[0].At;
                                    }
                                    else if (timeAnchored && priorCounts!=null && (!lastBadAt.HasValue || prior.At>lastBadAt.Value))
                                    {
                                        if (s.ConfirmedConsumption && pe!=null && pe.LastKey!=null && (!machine || pe.Origin==firstOrigin))
                                        {
                                            var prev=c.Minus(Entry.Counter(pe.LastKey));
                                            if (prev!=null && priorCounts.SameTokens(prev)) { timeOk=true; candidateStart=timeAnchorStart ?? prior.At; }
                                        }
                                        else if (c.SameTokens(priorCounts) && (!machine || SnapshotOrigin(p,s)==firstOrigin))
                                        { timeOk=true; candidateStart=timeAnchorStart ?? prior.At; }
                                    }
                                }
                                if (ok && (!stepAnchored || SnapshotConfirmed(p,s,machine,firstOrigin) && !SnapshotConfirmed(stepPage,stepSnap,machine,firstOrigin)))
                                {
                                    stepSnap=s; stepPage=p; stepAnchored=true; stepTimeAnchored=true; stepStart=s.At;
                                }
                                else if (!stepAnchored && timeOk && (!stepTimeAnchored || SnapshotConfirmed(p,s,machine,firstOrigin) && !SnapshotConfirmed(stepPage,stepSnap,machine,firstOrigin)))
                                {
                                    stepSnap=s; stepPage=p; stepTimeAnchored=true; stepStart=candidateStart;
                                }
                                else if (!stepAnchored && !stepTimeAnchored && SnapshotConfirmed(p,s,machine,firstOrigin))
                                {
                                    stepSnap=s; stepPage=p;
                                }
                                i++;
                            }
                            prior=stepSnap; priorCounts=c; priorPage=stepPage; priorAnchored=stepAnchored; timeAnchored=stepTimeAnchored; timeAnchorStart=stepStart;
                        }
                    }
                    bool authChainValid = chainValid && prior!=null && priorAnchored && (!lastBadAt.HasValue || prior.At>lastBadAt.Value);
                    bool timeChainValid = chainValid && prior!=null && timeAnchored && (!lastBadAt.HasValue || prior.At>lastBadAt.Value);
                    List<Entry> priorUnknowns = null;
                    bool hasPriorUnknown = false;
                    Entry[] plainEndpoints = null;
                    string paginationOwner = null;
                    string consistentBoundOwner = null;
                    bool allowIsolatedPriorUnknown = positioned && !fork && predecessor != null && prior == cutAnchor &&
                        !log.PrefixCorrupt && !allSessionPages.Any(p => p.PrefixCorrupt);
                    if ((authChainValid || timeChainValid) && machine && !pureOther)
                    {
                        if (!TryCollectIsolatedPriorUnknowns(allSessionPages, chainCuts, prior.At, issue.At, out priorUnknowns))
                        {
                            authChainValid = false;
                            timeChainValid = false;
                        }
                        else
                        {
                            hasPriorUnknown = priorUnknowns.Count > 0;
                            if (hasPriorUnknown && !allowIsolatedPriorUnknown)
                            {
                                // On a linear, same-session continuation an exact official
                                // count after the isolated source is still a time anchor.
                                // It cannot authorize retiring either missing amount.
                                authChainValid = false;
                                var anchor = SnapshotEntry(priorPage, prior);
                                timeChainValid = timeChainValid && !fork && !inheritedPage && !rejectedAncestor &&
                                    !lastBadAt.HasValue && first.HistoryKey == null && prior.HistoryKey == null &&
                                    log.AccountKey != null && pages.Count == allSessionPages.Count &&
                                    prior.ConfirmedConsumption && anchor != null && anchor.HasBaseline &&
                                    anchor.Origin == OfficialOrigin && anchor.LastKey == anchor.Usage.Key &&
                                    verifiedEntry != null && verifiedEntry.LastKey == verifiedEntry.Usage.Key &&
                                    baseline != null && baseline.Minus(priorCounts) != null &&
                                    !pages.Concat(new[]{log}).Any(p => p.HistoryBaseThread != null || p.ForkedFrom != null ||
                                        p.Parent != null || p.Subagent || p.PrefixCorrupt || p.LineageConflict || p.PageId == "" ||
                                        p.Entries.Any(e => e.Key == anchor.Key && !SamePaginatedEntryDetail(e,anchor) ||
                                            e.Key == verifiedEntry.Key && !SamePaginatedEntryDetail(e,verifiedEntry)));
                                if (timeChainValid) plainEndpoints = new[]{anchor,verifiedEntry};
                            }
                        }
                    }
                    if ((authChainValid || timeChainValid) && machine && !pureOther)
                    {
                        if (authChainValid)
                        {
                            var owner=VerifiedSnapshotOwner(log,first);
                            bool endpointsVerified = owner!=null && VerifiedSnapshotOwner(priorPage,prior)==owner &&
                                !observationConflicts.Contains(prior.At.UtcTicks) && !observationConflicts.Contains(issue.At.UtcTicks) &&
                                !PageContradictsAccount(log,owner,issue.At) && !allSessionPages.Any(p=>PageContradictsAccount(p,owner,issue.At)) &&
                                !SnapshotContradictsAccount(log,first,owner) && !SnapshotContradictsAccount(priorPage,prior,owner);
                            // A zero-last compaction has no billable child entry
                            // to finalize. Only an exact, continuously authenticated
                            // cut with no intervening response can prove it.
                            bool zeroAtCut=positioned && !rejectedAncestor && !hasPriorUnknown && prior==cutAnchor &&
                                first.ZeroOrigin==OfficialOrigin && entry==null && priorCounts.SameTokens(firstCounts) &&
                                !lastBadAt.HasValue && !log.PrefixCorrupt && !priorPage.PrefixCorrupt &&
                                !log.TurnRecords.Any(r=>r.Line<=0 || first.Line<=0 || r.Line<=first.Line) &&
                                !log.TurnIssues.Any(q=>q.Line<=0 || first.Line<=0 || q.Line<=first.Line) &&
                                !priorPage.TurnRecords.Any(r=>r.Line<=0 || r.Line>prior.Line && r.Line<=anchorCut);
                            if (!endpointsVerified || positioned && !zeroAtCut || hasPriorUnknown ||
                                ObservationRun(prior.At.UtcTicks,owner)!=ObservationRun(issue.At.UtcTicks,owner))
                            {
                                if (endpointsVerified) paginationOwner = owner;
                                authChainValid=false;
                            }
                        }
                        if (!authChainValid && timeChainValid)
                        {
                            var checkFrom = timeAnchorStart.HasValue && timeAnchorStart.Value < prior.At ? timeAnchorStart.Value : prior.At;
                            if (!BaselineTimeBoundConsistent(log, allSessionPages, checkFrom, issue.At, out consistentBoundOwner))
                                timeChainValid=false;
                        }
                    }
                    if ((authChainValid || timeChainValid) && prior!=null)
                    {
                        var growth=firstCounts.Minus(priorCounts);
                        if (growth!=null)
                        {
                            if (authChainValid && (baseline!=null && priorCounts.SameTokens(baseline) && WrittenCompatible(prior,first,verifiedEntry,baseline,priorCounts) ||
                                !issue.Missing.HasValue && priorCounts.SameTokens(firstCounts) && WrittenCompatible(prior,first,verifiedEntry,firstCounts,priorCounts) && SnapshotConfirmed(priorPage,prior,machine,firstOrigin)))
                            {
                                if (verifiedEntry!=null) verified.Add(verifiedEntry);
                                if (trackPaginationSeam) { noteSeam(issue.Key, PaginationLookupIssue.None); clearedSeams.Add(issue.Key); }
                                continue;
                            }
                            if (baseline!=null)
                            {
                                if (baseline.Minus(priorCounts)!=null && WrittenCompatible(prior,first,verifiedEntry,baseline,priorCounts))
                                    pending=issue.WithSince(prior.At);
                                // The reported last response overlaps work already
                                // counted on another page. Do not invent a smaller
                                // response from the remaining difference.
                                else if (verifiedEntry!=null && growth.Total>0 && growth.Total<verifiedEntry.Usage.Total &&
                                    priorCounts.Minus(baseline)!=null)
                                {
                                    overlaps.Add(verifiedEntry);
                                    // Old ledger frames store the raw counter difference.
                                    // Impossible cached counts still veto overlapping usage
                                    // but cannot establish a reliable time boundary.
                                    if (baseline.Cached<=baseline.Input) pending=issue.WithSince(prior.At);
                                }
                                // A uniquely located paginated cut whose opening reading repeats the exact
                                // prior cumulative total and last_token_usage without any new response record
                                // must not bill the already-counted response again, while keeping conservative
                                // bounded gap protection from prior.At.
                                else if (paginationOwner!=null && positioned && !rejectedAncestor && predecessor!=null && prior==cutAnchor &&
                                    SameOwnerAcrossSegmentBreaks(prior.At.UtcTicks,issue.At.UtcTicks,paginationOwner) &&
                                    !lastBadAt.HasValue && verifiedEntry!=null && verifiedEntry.Origin==OfficialOrigin &&
                                    verifiedEntry.Response==null && verifiedEntry.LastKey!=null && verifiedEntry.LastKey==verifiedEntry.Usage.Key &&
                                    growth.Total==0 && firstCounts.SameTokens(priorCounts) &&
                                    !log.LineageConflict && !log.PrefixCorrupt && !priorPage.LineageConflict && !priorPage.PrefixCorrupt &&
                                    !log.TurnRecords.Any(r=>r.Line<=0 || first.Line<=0 || r.Line<=first.Line) &&
                                    !log.TurnIssues.Any(q=>q.Line<=0 || first.Line<=0 || q.Line<=first.Line) &&
                                    !priorPage.TurnRecords.Any(r=>r.Line<=0 || r.Line>prior.Line && r.Line<=anchorCut) &&
                                    !priorPage.TurnIssues.Any(q=>q.Line<=0 || q.Line>prior.Line && q.Line<=anchorCut) &&
                                    WrittenCompatible(prior,first,null,firstCounts,priorCounts))
                                {
                                    var priorEnt = SnapshotEntry(priorPage, prior);
                                    bool replayCopiesOk = priorEnt != null && priorEnt.Origin == OfficialOrigin &&
                                        priorEnt.LastKey == verifiedEntry.LastKey && priorEnt.Usage.SameTokens(verifiedEntry.Usage) &&
                                        allSessionPages.All(p => p == priorPage || !SamePhysicalPage(p,priorPage) ||
                                            (p.Line < prior.Line && anchorPrefixes.Contains(p)) ||
                                            p.Snapshots.Any(s => s.Line == prior.Line && SamePaginatedSnapshotCopy(p,s,priorPage,prior,priorEnt))) &&
                                        allSessionPages.All(p => !p.Snapshots.Any(s => s.At == issue.At) ||
                                            (p.Snapshots.Count > 0 && p.Snapshots[0].At == issue.At &&
                                             (p.PageId == null || p.PageId.Length > 0) &&
                                             (log.PageId == null || log.PageId.Length > 0) &&
                                             (p.PageId == null || log.PageId == null || p.PageId == log.PageId) &&
                                             SamePaginatedSnapshotCopy(p, p.Snapshots[0], log, first, verifiedEntry)));
                                    if (replayCopiesOk)
                                    {
                                        // Keep both records until selection. An overlap veto alone
                                        // would strand the old upload's receipt during an upgrade.
                                        pageReplays[verifiedEntry.Key] = new PaginatedReconciliationCandidate {
                                            VerifiedEntry=verifiedEntry, PriorEntry=priorEnt,
                                            Owner=paginationOwner, PriorUnknowns=priorUnknowns
                                        };
                                        if (baseline.Cached <= baseline.Input) pending = issue.WithSince(prior.At);
                                    }
                                }
                            }
                            else if (!issue.Missing.HasValue && (growth.Total>0 ||
                                priorCounts.SameTokens(firstCounts) && SnapshotConfirmed(priorPage,prior,machine,firstOrigin)))
                                pending=issue.WithSince(prior.At);
                        }
                    }
                    else if (!fork && sessionMonotonic && sessionPrior!=null && entry!=null && baseline!=null)
                    {
                        // Even when cross-page evidence cannot verify or narrow the gap
                        // (e.g. an intervening account switch, mixed source, or unverified baseline),
                        // conservatively withhold a last_token_usage that overlaps an earlier counter.
                        var growth=firstCounts.Minus(sessionPriorCounts);
                        if (growth!=null && growth.Total>0 && growth.Total<entry.Usage.Total &&
                            sessionPriorCounts.Minus(baseline)!=null)
                            overlaps.Add(entry);
                    }
                    // A confirmed copy may cover only the last response.
                    if (authChainValid || timeChainValid)
                    {
                        var since = pages.SelectMany(p=>p.Issues).Where(i=>i.Code=="SOURCE_UNCONFIRMED" && i.Key==issue.Key)
                            .Min(i=>i.Since);
                        if (since.HasValue && (!pending.Since.HasValue || since<pending.Since)) pending=issue.WithSince(since.Value);
                    }
                    if (paginationOwner != null && !fork && !rejectedAncestor && !lastBadAt.HasValue &&
                        predecessor != null && prior == cutAnchor &&
                        pages.Count == allSessionPages.Count && verifiedEntry != null && !overlaps.Contains(verifiedEntry) &&
                        pending.Since == prior.At)
                    {
                        var candidate = TryBuildPaginatedReconciliationCandidate(log, pending, first, firstCounts,
                            verifiedEntry, baseline, priorPage, prior, priorCounts, anchorCut, chainCuts,
                            anchorPrefixes, priorUnknowns, paginationOwner,
                            allSessionPages, byThread[log.Thread], responseEntries, prefixes);
                        if (candidate != null) paginatedCandidates[pending] = candidate;
                    }
                    if (machine && hasPriorUnknown && pending.Since.HasValue &&
                        (paginatedCandidates == null || !paginatedCandidates.ContainsKey(pending)))
                    {
                        boundedUnknowns[pending] = new BoundedPriorUnknownCheck {
                            PriorAt = prior.At,
                            PlainEndpoints = plainEndpoints,
                            ExpectedOwner = consistentBoundOwner ?? paginationOwner ?? log.AccountKey,
                            PriorUnknowns = priorUnknowns
                        };
                    }
                    }
                    if (log.BaselineRecords != null && log.BaselineRecords.Count > 0 && baseline != null && !overlaps.Contains(entry))
                    {
                        DateTimeOffset? since;
                        if (ReconcileBaselineRecords(log,issue,first,verifiedEntry,machine,accountKey,responseEntries,
                            prefixes,allSessionPages,sessionMonotonic,hasUntimedBad,lastBadAt,sessionPrior,sessionPriorCounts,out since))
                        {
                            verified.Add(verifiedEntry);
                            continue;
                        }
                        if (since.HasValue && !pending.Since.HasValue) pending = pending.WithSince(since.Value);
                    }
                    if (!pending.Since.HasValue || (machine && fork && inheritedPage && firstOrigin == OfficialOrigin))
                    {
                        bool hasBadOnLog = log.Tail != null && (log.Tail.At == default(DateTimeOffset) || log.Tail.At <= issue.At);
                        if (!hasBadOnLog)
                            foreach (var bad in log.Issues)
                                if ((bad.Code == "INVALID_TIMESTAMP" || bad.Code == "INVALID_TOKEN_EVENT" ||
                                     bad.Code == "COUNTER_RESET" || bad.Code == "MALFORMED_LINE") &&
                                    (bad.Line > 0 && bad.Line < issue.Line || bad.At == default(DateTimeOffset) || bad.At <= issue.At))
                                { hasBadOnLog = true; break; }
                        // Keep the diagnosis on the actual eligibility path: the
                        // first failed prerequisite determines the local reason.
                        string barrier = rejectedAncestor ? "ancestor-conflict" :
                            pending.Code!="BASELINE_MISSING" || !pending.Before || !pending.NeedsBaseline ||
                            pending.Excluded ? "excluded" :
                            firstCounts==null || baseline==null || !pending.Missing.HasValue ? "missing-counters" :
                            baseline.Total<=0 || baseline.Cached>baseline.Input ||
                            pending.Missing.Value!=baseline.Total ? "inconsistent-counters" :
                            first.Startup || first.HistoryKey!=null ? "replayed-history" :
                            log.Provider!="openai" ? "unknown-source" :
                            log.AccountKey==null && !log.LegacyOwner ? "unknown-owner" :
                            log.LineageConflict ? "lineage-conflict" : log.PrefixCorrupt ? "prefix-corrupt" :
                            log.BaselineRecords!=null ? "incomplete-responses" :
                            splitPages.Contains(log) ? "unresolved-seam" :
                            hasBadOnLog || hasUntimedBad || lastBadAt.HasValue ? "damaged-prefix" :
                            !sessionMonotonic ? "counter-regression" :
                            PageHasNonOfficialBefore(log,issue.At) ? "unknown-source" : null;
                        if (barrier==null && machine && fork && inheritedPage && firstOrigin == OfficialOrigin)
                        {
                            var candidate = TryBuildForkInheritanceCandidate(log, pending, first, firstCounts, entry,
                                verifiedEntry, baseline, accountKey, allSessionPages, sessionTimeline, overlaps, responseEntries);
                            if (candidate != null) forkCandidates.Add(candidate);
                        }
                        if (barrier==null && !pending.Since.HasValue)
                            barrier=inheritedPage ? "unverified-inheritance" :
                                sessionPrior!=null ? "unverified-prior" :
                                allSessionPages!=null && allSessionPages.Any(p => p.LineageConflict || p.PrefixCorrupt ||
                                    PageHasNonOfficialBefore(p,issue.At) || p.Snapshots.Any(s => s.At>=issue.At &&
                                    (Entry.Counter(s.Key)==null || Entry.Counter(s.Key).Minus(firstCounts)==null)))
                                    ? "conflicting-copy" : null;
                        bool pureInitial=barrier==null && !pending.Since.HasValue;
                        if (pureInitial)
                        {
                            if (entry != null)
                            {
                                var diff = firstCounts.Minus(entry.Usage);
                                pureInitial = first.ConfirmedConsumption && verifiedEntry != null && !overlaps.Contains(entry) &&
                                    entry.Origin == OfficialOrigin && entry.LastKey != null && entry.LastKey == entry.Usage.Key &&
                                    diff != null && diff.Total > 0 && diff.Total == pending.Missing.Value &&
                                    (machine || accountKey == null || log.AccountKey == accountKey);
                            }
                            else
                            {
                                pureInitial = first.ZeroOrigin == OfficialOrigin && pending.BaselineKey == first.Key &&
                                    firstCounts.Total == pending.Missing.Value &&
                                    (machine || accountKey == null || log.AccountKey == accountKey);
                            }
                        }
                        if (pureInitial) pending = pending.WithInitialBalance(true);
                        else if (machine && !pending.Since.HasValue)
                            pending.BaselineReason = barrier ?? (entry==null ? "unverified-zero-last" : "unverified-response");
                    }
                    // Track sparse copies even if all other pages belong to different sessions.
                    if (log.Thread!=null && shared.ContainsKey(log.Thread)) pageOwners[pending]=log;
                    if (trackPaginationSeam) noteSeam(pending.Key, seamDiag);
                    queryIssues.Add(pending);
                    continue;
                }
                if (issue.NeedsBaseline && log.Thread!=null && shared.ContainsKey(log.Thread))
                    pageOwners[issue]=log;
                queryIssues.Add(issue);
            }
            foreach (var list in threadTiers.Values)
            {
                if (list.Count > 1) list.Sort((left, right) => left.UtcTicks.CompareTo(right.UtcTicks));
            }
            var history = new Dictionary<string, string>();
            var startups = new List<Snapshot>();
            foreach (var log in logs)
            foreach (var snapshot in log.Snapshots)
            {
                if (snapshot.HistoryKey != null) history[snapshot.EventKey] = snapshot.HistoryKey;
                else if (snapshot.Startup && snapshot.Fingerprint != null) startups.Add(snapshot);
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
            var priorEntries = new List<Entry>();
            foreach (var log in logs)
            {
                foreach (var entry in log.Entries)
                {
                    if (overlaps.Contains(entry) || (machine || accountKey != null) && history.ContainsKey(entry.Key)) continue;
                    var key = accountKey == null ? OriginalEventKey(history, entry.Key) : entry.Key;
                    if (inherited.Contains(entry.Key) || (key != entry.Key && inherited.Contains(key))) continue;
                    var resolved = ResolveInheritedTier(entry, threadParents, threadTiers, accountKey==null && !machine ? null : priorEntries);
                    if (verified.Contains(entry)) resolved=resolved.WithRange(resolved.Usage);
                    Entry existing;
                    if (!selected.TryGetValue(key, out existing)) selected[key] = resolved;
                    else selected[key] = existing.PreferDetail(resolved);
                }
            }
            var repeats=new List<KeyValuePair<Entry,Entry>>();
            // Independent starts can have identical totals. Keep the original
            // session timestamp for copies that start at the first reading.
            var echoes=new Dictionary<string,Snapshot>();
            var preceding=new Dictionary<string,string>();
            var origins=new Dictionary<string,Log>();
            foreach (var log in logs)
            {
                Snapshot previous=null;
                foreach (var sample in log.Snapshots)
                {
                    if (sample.Thread!=null && shared.ContainsKey(sample.Thread) && sample.ConfirmedConsumption)
                        origins[sample.EventKey]=log;
                    if (previous!=null && previous.Key==sample.Key && previous.Thread==sample.Thread &&
                        sample.At>previous.At && previous.ConfirmedConsumption)
                    {
                        echoes[sample.EventKey]=previous;
                        // A legacy checkpoint may still include a second charge
                        // after the sparse copy has been removed.
                        Entry first;
                        if ((machine || accountKey!=null) && sample.Fingerprint!=null && sample.Fingerprint==previous.Fingerprint &&
                            selected.TryGetValue(previous.EventKey,out first) && first.Response==null)
                            repeats.Add(new KeyValuePair<Entry,Entry>(first.AtReading(sample.EventKey,sample.At),first));
                    }
                    else
                    {
                        if (previous!=null && sample.Thread!=null && shared.ContainsKey(sample.Thread) &&
                            previous.Thread==sample.Thread && sample.ConfirmedConsumption)
                            preceding[sample.EventKey]=previous.EventKey;
                        previous=sample;
                    }
                }
            }
            if (shared.Count!=0)
            foreach (var thread in selected.Where(p=>shared.ContainsKey(p.Value.Thread)).GroupBy(p=>p.Value.Thread))
            {
                // A fragment can start in the middle of a verified catch-up.
                // Only bridge its missing baseline when a source spans the gap.
                var spans=shared[thread.Key].SelectMany(l=>l.Entries)
                    .Where(e=>e.HasBaseline && e.LastKey!=e.Usage.Key && selected.ContainsKey(e.Key))
                    .Select(e=>new {e.At, End=e.Cumulative(), e.Usage}).Where(x=>x.End!=null)
                    .Select(x=>new {x.At,x.End,Start=x.End.Minus(x.Usage)}).ToList();
                Counts previous=null;
                string priorKey=null;
                foreach (var item in thread.Select(p=>new { p.Key, Event=p.Value, End=p.Value.Cumulative() })
                    .Where(x=>x.End!=null).OrderBy(x=>x.Event.At).ThenBy(x=>x.End.Total))
                {
                    var e=item.Event;
                    var delta=item.End.Minus(previous);
                    if (delta!=null && delta.Total==0 && !pageReplays.ContainsKey(e.Key))
                    {
                        // A sparse copy may treat the later reading of the same
                        // cumulative counters as a new request. Keep the first
                        // timestamp, without merging distinct confirmed responses.
                        var prior=selected[priorKey];
                        Snapshot source;
                        string left,right;
                        Log a,b;
                        // A counter can be echoed after a turn boundary, even without
                        // last_token_usage. Shared origin and equal cumulative counters
                        // establish the same step until the next observed counter reset.
                        bool sameStep=origins.TryGetValue(prior.Key,out a) && origins.TryGetValue(e.Key,out b) &&
                            a!=b && a.Session==b.Session &&
                            (a.MetadataAt.HasValue && a.MetadataAt==b.MetadataAt ||
                             a.Snapshots[0].EventKey==b.Snapshots[0].EventKey ||
                             prior.RootTurn!=null && prior.RootTurn==e.RootTurn && e.LastKey!=null &&
                             e.LastKey==prior.LastKey && e.LastKey!=item.End.Key);
                        if ((echoes.TryGetValue(e.Key,out source) && source.EventKey==prior.Key ||
                            sameStep && (prior.Response==null || e.Response==null) ||
                            preceding.TryGetValue(e.Key,out left) && preceding.TryGetValue(prior.Key,out right) &&
                            left==right && prior.LastKey==e.LastKey) &&
                            (prior.Response==null || e.Response==null || prior.Response==e.Response))
                        {
                            var chosen=prior.PreferDetail(e.AtReading(prior.Key,prior.At));
                            selected[priorKey]=chosen;
                            selected.Remove(item.Key);
                            repeats.Add(new KeyValuePair<Entry,Entry>(e,chosen));
                            if (chosen.HasBaseline) inherited.Add(item.Key);
                            continue;
                        }
                    }
                    else if (delta!=null && delta.Total>0 && (!e.HasBaseline || !e.Usage.SameTokens(delta)) &&
                        spans.Any(s=>s.At>=e.At && previous.Minus(s.Start)!=null && s.End.Minus(item.End)!=null))
                        selected[item.Key]=e.WithRange(delta);
                    priorKey=item.Key;
                    previous=item.End;
                }
            }
            // A replay can have a new timestamp and cumulative counter. Only deduplicate
            // verified one-response deltas within the selected account, never by amount.
            var moves=new List<KeyValuePair<Entry,Entry>>();
            if (machine || accountKey != null)
            {
                var seen = new Dictionary<string, string>(StringComparer.Ordinal);
                foreach (var pair in selected.Where(p => p.Value.Response != null).ToArray())
                {
                    var e = pair.Value;
                    string key;
                    if (!seen.TryGetValue(e.Response, out key)) { seen.Add(e.Response, pair.Key); continue; }
                    var prior = selected[key];
                    if (!prior.Usage.SameTokens(e.Usage))
                    {
                        queryIssues.Add(new Issue { Code = "INVALID_TOKEN_EVENT", Key = e.Key, Day = e.At.UtcDateTime.Date, At = e.At });
                        for (int qi = 0; qi < queryIssues.Count; qi++)
                            if (queryIssues[qi].InitialBalance && (queryIssues[qi].Key == e.Key || queryIssues[qi].Key == prior.Key))
                                queryIssues[qi] = queryIssues[qi].WithInitialBalance(false);
                    }
                    else priorEntries.Add(e.At < prior.At ? prior : e);
                    if (e.At < prior.At) { selected.Remove(key); seen[e.Response] = pair.Key; }
                    else selected.Remove(pair.Key);
                }
                foreach (var prior in priorEntries)
                {
                    string key=prior.Key;
                    if (prior.Response!=null && !seen.TryGetValue(prior.Response,out key)) continue;
                    Entry current;
                    if (!selected.TryGetValue(key,out current) || !prior.Usage.SameTokens(current.Usage) ||
                        prior.ServiceTier>TierUltrafast || current.ServiceTier>TierUltrafast) continue;
                    moves.Add(new KeyValuePair<Entry,Entry>(prior,current));
                }
            }
            // Finalize strictly proven structural fork inheritances only after
            // timeline deduplication confirms every ancestor risk stays protected.
            foreach (var cand in forkCandidates)
            {
                if (!FinalizeForkInheritanceCandidate(cand, selected, history, inherited, queryIssues)) continue;
                if (cand.VerifiedEntry != null)
                {
                    Entry childSel;
                    if (selected.TryGetValue(cand.Pending.Key, out childSel))
                        selected[cand.Pending.Key] = childSel.WithRange(childSel.Usage);
                }
                if (clearedSeams != null && seamIssues != null && seamIssues.ContainsKey(cand.Pending.Key))
                    clearedSeams.Add(cand.Pending.Key);
                queryIssues.Remove(cand.Pending);
            }
            // Resolve the same sparse reading consistently for totals, turns,
            // sync and training. Event keys contain the thread but not the
            // session, so a different session cannot vouch for a duplicate.
            queryIssues.RemoveAll(issue=>{
                if (!issue.NeedsBaseline) return false;
                Entry complete;
                if (!selected.TryGetValue(OriginalEventKey(history,issue.Key),out complete) || !complete.HasBaseline) return false;
                Log owner;
                if (!pageOwners.TryGetValue(issue,out owner)) return true;
                var pages=shared[owner.Thread];
                if (machine)
                {
                    if (owner.Snapshots.Count==0) return false;
                    var first=owner.Snapshots.FirstOrDefault(s=>s.EventKey==issue.Key) ?? owner.Snapshots[0];
                    var firstOrigin=SnapshotOrigin(owner,first);
                    if (firstOrigin==OtherOrigin)
                    {
                        if (!IsPureOtherPage(owner)) return false;
                        var sessionPages=pages.Where(p=>p!=owner && p.Session==owner.Session).ToList();
                        if (sessionPages.Count==0 || !sessionPages.All(p=>p.Provider==owner.Provider && IsPureOtherPage(p))) return false;
                        return sessionPages.Any(p=>p.Entries.Any(e=>e.Key==issue.Key && e.Origin==OtherOrigin &&
                            (e.HasBaseline || verified.Contains(e))));
                    }
                    if (firstOrigin!=OfficialOrigin || PageHasNonOfficialBefore(owner,issue.At)) return false;
                    var verifiedOwner=VerifiedSnapshotOwner(owner,first);
                    if (verifiedOwner==null || PageContradictsAccount(owner,verifiedOwner,issue.At)) return false;
                    var officialPages=pages.Where(p=>p!=owner && p.Session==owner.Session).ToList();
                    if (officialPages.Any(p=>PageHasNonOfficialBefore(p,issue.At) || PageContradictsAccount(p,verifiedOwner,issue.At)))
                        return false;
                    return officialPages.Any(p=>SameBaselineAccount(owner,p,machine,accountKey) &&
                        p.Entries.Any(e=>e.Key==issue.Key && e.Origin==OfficialOrigin && (e.HasBaseline || verified.Contains(e)) &&
                            AuthenticatedOwner(p,e.ObservedAt,e.Reset)==verifiedOwner));
                }
                return pages.All(p=>SameBaselineAccount(owner,p,machine,accountKey) && p.Session==owner.Session) ||
                    pages.Any(p=>SameBaselineAccount(owner,p,machine,accountKey) && p.Session==owner.Session &&
                        p.Entries.Any(e=>e.Key==issue.Key && (e.HasBaseline || verified.Contains(e))));
            });
            reassigned=transfers;
            Reclassified=moves;
            RepeatedReadings=repeats.Where(pair=>{
                Entry kept;
                return selected.TryGetValue(pair.Value.Key,out kept) && kept==pair.Value;
            }).ToList();
            Evidence=null;
            Selected = selected; History = history; Inherited = inherited; Issues = queryIssues;
            PaginatedReconciliations = paginatedCandidates != null && paginatedCandidates.Count > 0 ? paginatedCandidates : null;
            BoundedPriorUnknowns = boundedUnknowns != null && boundedUnknowns.Count > 0 ? boundedUnknowns : null;
            PaginationSeamIssues = seamIssues != null && seamIssues.Count > 0 ? seamIssues : null;
            PaginationClearedInMerge = clearedSeams != null && clearedSeams.Count > 0 ? clearedSeams : null;
            Timeline = selected.Values.ToArray();
            SortTimeline();
            BucketRows = null;
            BucketBoundaries = null;
            MergedVersion = ScanVersion;
            MergedAccountKey = accountKey;
            return pageReplays;
        }
        private static void SortTimeline()
        {
            Array.Sort(Timeline, (left, right) => {
                int order=left.At.UtcTicks.CompareTo(right.At.UtcTicks);
                if (order!=0) return order;
                order=String.CompareOrdinal(left.Thread,right.Thread);
                if (order!=0) return order;
                var a=left.Cumulative();
                var b=right.Cumulative();
                return (a==null ? 0 : a.Total).CompareTo(b==null ? 0 : b.Total);
            });
        }
        private static Entry ResolveInheritedTier(Entry entry, Dictionary<string, string> threadParents,
            Dictionary<string, List<TierChange>> threadTiers, List<Entry> priorEntries)
        {
            if (entry.Thread == null || threadParents.Count == 0 || threadTiers.Count == 0 || !threadParents.ContainsKey(entry.Thread)) return entry;
            var atTicks = entry.At.UtcTicks;
            var bestTicks = entry.TierAtTicks;
            var bestTier = entry.ServiceTier;
            int priorTiers=0;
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
                        // Each previously visible prefix could have supplied the
                        // uploaded tier. Never use a setting before the child's
                        // override or after this event.
                        if (priorEntries!=null)
                            for (int i=low-1;i>=0 && changes[i].UtcTicks>entry.TierAtTicks;i--)
                                if (changes[i].Tier<=TierUltrafast) priorTiers |= 1<<changes[i].Tier;
                    }
                }
                current = parent;
            }
            if (priorEntries!=null && bestTicks>entry.TierAtTicks)
            {
                if (bestTier!=entry.ServiceTier) priorEntries.Add(entry);
                for (byte tier=0;tier<=TierUltrafast;tier++)
                    if (tier!=bestTier && tier!=entry.ServiceTier && (priorTiers & (1<<tier))!=0)
                        priorEntries.Add(entry.WithTier(tier,entry.TierAtTicks));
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
                Ranges = new List<ReadRange>(log.Ranges), VerifyAfter = log.VerifyAfter,
                Written = log.Written, Created = log.Created, FileKey = log.FileKey, FileId = log.FileId,
                Provider = log.Provider, AccountKey = log.AccountKey, LegacyOwner = log.LegacyOwner, Previous = log.Previous, Line = log.Line,
                PendingRecord = log.PendingRecord, PendingUsesTurnTier = log.PendingUsesTurnTier, RecordLine = log.RecordLine, Compacted = log.Compacted,
                CompleteTokenTail = log.CompleteTokenTail, Subagent = log.Subagent, HistoryStart = log.HistoryStart,
                SeenCounts = log.SeenCounts, NewRequestSeen = log.NewRequestSeen, MetadataAt = log.MetadataAt,
                Model = log.Model, Session = log.Session, Thread = log.Thread, PageId = log.PageId, Parent = log.Parent,
                RootTurn = log.RootTurn, CurrentTurn = log.CurrentTurn, InTurn = log.InTurn, TurnSawToken = log.TurnSawToken
            };
        }

        public static Func<string, bool> ActivityProbe(string root, string key)
        {
            Dictionary<string, Log> cursors;
            var baseline = new Dictionary<string, FileInfo>(Logs.Comparer);
            lock (Gate)
            {
                if (ReadOnlyIndex && !WorkerIndex)
                {
                    // The worker owns the index. Snapshot lengths before its final scan;
                    // rebuild a scanner cursor lazily only for files that actually change.
                    cursors = new Dictionary<string, Log>(Logs.Comparer);
                    var files = new List<FileInfo>();
                    ListFiles(root, files, new System.Collections.Concurrent.ConcurrentBag<string>());
                    foreach (var file in files)
                        if (file.Extension.Equals(".jsonl", StringComparison.OrdinalIgnoreCase))
                            baseline[file.FullName] = file;
                }
                else cursors = Logs.ToDictionary(pair => pair.Key, pair => ActivityCursor(pair.Value), Logs.Comparer);
            }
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
                    if (UseLedger) return true;
                    Log log;
                    long scanned = 0;
                    if (!cursors.TryGetValue(path, out log))
                    {
                        FileInfo prior;
                        if (baseline.TryGetValue(path, out prior) && prior.CreationTimeUtc == file.CreationTimeUtc)
                        {
                            if (prior.Length < file.Length) scanned = prior.Length;
                        }
                        log = new Log { FileKey = path, FileId = PathId(path) };
                    }
                    // The UI may have loaded the other index mode since the watcher was armed.
                    var previousMode = LocalOnly;
                    LocalOnly = key == null;
                    try { Update(file, log, scanned); }
                    finally { LocalOnly = previousMode; }
                    cursors[path] = ActivityCursor(log);
                    var now = DateTimeOffset.UtcNow;
                    // Backdated appends can change a sync bucket without changing LastActivity.
                    var since = key == null ? now.AddMinutes(-10) : now.AddDays(-90);
                    // Waking requests a real scan. Only Merge may assign a legacy turn.
                    if (key!=null) RefreshCycles(key);
                    var split=key==null ? null : Ownership.Split(log);
                    return (key == null || log.AccountKey == key || log.LegacyOwner || split!=null) &&
                        log.Entries.Concat(log.DeferredCompressions).Any(e => e.At > since && e.At <= now.AddMinutes(5) && (split==null || log.LegacyOwner || split.Owner(e)==key));
                }
            };
        }

        public static DateTimeOffset LastActivity(string key, DateTimeOffset now)
        {
            lock (Gate)
            {
                if (UseLedger)
                {
                    if (Root==null) return DateTimeOffset.MinValue;
                    using (var db=new LedgerDb(LedgerPath(Root),true))
                    using (var r=db.Prepare("SELECT max(at) FROM events WHERE at<=?"+(key==null ? "" : " AND owner=?")))
                    {
                        if (key==null) r.Bind(now.AddMinutes(5).UtcTicks);
                        else r.Bind(now.AddMinutes(5).UtcTicks,key);
                        return r.Step() && !r.Null(0) ? new DateTimeOffset(r.Int(0),TimeSpan.Zero) : DateTimeOffset.MinValue;
                    }
                }
                ResumeLogs();
                RestoreArchives(key==null ? 0 : now.UtcTicks);
                if (key!=null) RefreshCycles(key);
                var latest = DateTimeOffset.MinValue;
                var upperBound = now.AddMinutes(5);
                Dictionary<string, string> owners = null;
                foreach (var log in Logs.Values)
                {
                    var split=key==null ? null : Ownership.Split(log);
                    if (split==null && key != null && log.AccountKey != key && !log.LegacyOwner) continue;
                    // Appended history and clock jumps can put older or invalid timestamps at EOF.
                    IEnumerable<Entry> entries = log.Entries;
                    if (log.DeferredCompressions.Count != 0)
                        entries = entries.Concat(log.DeferredCompressions.Where(e => log.OfficialRoots.Contains(e.RootTurn) &&
                            !log.ExcludedRoots.Contains(e.RootTurn) && log.Thread == e.Thread));
                    foreach (var entry in entries)
                    {
                        if (entry.At <= latest || entry.At > upperBound) continue;
                        if (split!=null && log.AccountKey!=null && split.Owner(entry)!=key) continue;
                        if (key != null && log.AccountKey == null)
                        {
                            if (owners == null) owners = TurnOwners(Logs.Values);
                            var linked=LegacyTurnOwner(log,entry,owners);
                            var observed=split==null ? null : split.Owner(entry);
                            if ((observed ?? linked)!=key || linked!=null && linked!=key) continue;
                        }
                        latest = entry.At;
                    }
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
                if (!UseLedger) RefreshLogs(root, false, new System.Collections.Concurrent.ConcurrentBag<string>());
                return LastActivity(accountKey, now) >= now.AddMinutes(-3);
            }
        }

        private static string workerAccount;
        private static DateTimeOffset workerActivity;
        public static void SetWorkerActivity(string key,DateTimeOffset at)
        {
            lock (Gate) { workerAccount=key; workerActivity=at; }
        }
        public static bool IsRecentlyActive(string root, DateTimeOffset now, string accountKey)
        {
            if (String.IsNullOrEmpty(root) || !Directory.Exists(root)) return false;
            lock (Gate)
                if (ReadOnlyIndex && !WorkerIndex && accountKey!=null && accountKey==workerAccount)
                    return workerActivity>=now.AddMinutes(-3) && workerActivity<=now.AddMinutes(5);
            lock (Gate)
                return !LocalOnly && !String.IsNullOrEmpty(accountKey) && String.Equals(Root, root, StringComparison.OrdinalIgnoreCase) &&
                    LastActivity(accountKey, now) >= now.AddMinutes(-3);
        }

        public static Dictionary<string, object> ReadSyncBuckets(string root, DateTimeOffset now, string accountKey = null, Billing syncBilling = null, Action<SyncEvidence> capture = null, Dictionary<string,object> quality = null)
        {
            var through = now.ToUniversalTime().AddMinutes(5);
            lock (Gate)
            {
                if (!Directory.Exists(root)) throw new DirectoryNotFoundException();
                var zone = LocalZone ?? TimeZoneInfo.Local;
                var result = Read(root, TimeZoneInfo.ConvertTime(now.AddDays(-90), zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                    TimeZoneInfo.ConvertTime(through, zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), through, localOnly: accountKey == null && String.Equals(Root, Path.GetFullPath(root), StringComparison.OrdinalIgnoreCase) && LocalOnly,
                    syncBuckets: true, accountKey: accountKey, syncBilling: syncBilling, quality: quality);
                if (capture!=null && Evidence==null)
                {
                    var events=Timeline;
                    var moves=Reclassified;
                    var repeats=RepeatedReadings;
                    int first=BucketStart, end=BucketEnd;
                    var stamps=new System.Text.StringBuilder((end-first)*32);
                    var proof=new SyncEvidence { Reassigned=reassigned, Pending=pendingStamps, LedgerRevision=UseLedger ? ScanVersion : 0 };
                    if (UseLedger) proof.ConfirmedAt=index=>events[first+index];
                    // v3.3.3 grouped these single responses by model. Keep that
                    // evidence local so older readers never price an unknown tier.
                    proof.TierlessReadings=events.Skip(first).Take(end-first)
                        .Where(e=>e.ServiceTier==TierUnknown && e.TierAtTicks==0 && e.LastKey==e.Usage.Key &&
                            e.Model!="unknown" && e.Model!="codex-auto-review")
                        .Select(e=>Tuple.Create(e.At.ToUnixTimeSeconds()/300*300,e.Model,e.Usage.Input,e.Usage.Output));
                    var chains=new System.Text.StringBuilder((end-first)*SyncEvidence.ChainWidth);
                    var streams=new Dictionary<string,string>(StringComparer.Ordinal);
                    for (int i=first;i<end;i++)
                    {
                        var e=events[i];
                        stamps.Append(AcceptedStamp(e));
                        string stream=e.Thread??e.Key, code;
                        if (!streams.TryGetValue(stream,out code))
                            streams[stream]=code=Convert.ToBase64String(Digest(System.Text.Encoding.UTF8.GetBytes(stream)),0,9);
                        chains.Append(code);
                    }
                    // Ordinary appends never need the alternate classifications.
                    // Capture this immutable scan, not the next scan's static fields.
                    proof.Checkpoint=stamps.ToString();
                    proof.Chains=chains.ToString();
                    proof.CoversRun=(index,anchor,times,original,previousRows)=>{
                        var e=events[first+index];
                        if (!e.HasBaseline || e.LastKey==null || e.LastKey==e.Usage.Key) return false;
                        var total=e.Cumulative();
                        var before=total==null ? null : total.Minus(e.Usage);
                        var missing=e.Usage.Minus(Entry.Counter(e.LastKey));
                        if (before==null || missing==null || missing.Total==0) return false;
                        int p=first+index-1;
                        while (p>=first && events[p].Thread!=e.Thread) p--;
                        var shared=p<first ? null : events[p].Cumulative();
                        if (shared==null || events[p].At.UtcTicks!=anchor || !before.SameTokens(shared) ||
                            !original.Contains(AcceptedStamp(events[p]))) return false;
                        var sum=new Counts();
                        foreach (var slot in times.GroupBy(t=>new DateTimeOffset(t,TimeSpan.Zero).ToUnixTimeSeconds()/300*300))
                        {
                            long count=0;
                            foreach (var r in previousRows(slot.Key))
                            {
                                sum.Input+=r[2]; sum.Cached+=r[3]; sum.Output+=r[6]; count+=r[7];
                            }
                            // Remove the unchanged events sharing this five-minute slot.
                            long start=DateTimeOffset.FromUnixTimeSeconds(slot.Key).UtcTicks;
                            for (int lo=Math.Max(first,LowerBound(start,events));lo<end && events[lo].At.UtcTicks<start+300*TimeSpan.TicksPerSecond;lo++)
                            {
                                var kept=events[lo];
                                if (!original.Contains(AcceptedStamp(kept))) continue;
                                sum.Input-=kept.Usage.Input; sum.Cached-=kept.Usage.Cached; sum.Output-=kept.Usage.Output; count--;
                            }
                            if (count!=slot.Count()) return false;
                        }
                        return sum.SameTokens(missing);
                    };
                    proof.MatchReading=(index,ticks,prior)=>{
                        var e=events[first+index];
                        var total=e.Cumulative();
                        if (total==null) return SyncEvidence.Match.None;
                        var at=new DateTimeOffset(ticks,TimeSpan.Zero);
                        // A catch-up can cover the old endpoint plus one new request.
                        // Subtract the recorded last request from both counters.
                        Counts endpoint=null, delta=null;
                        if (e.HasBaseline && e.LastKey!=null && e.Usage.Key!=e.LastKey && at<e.At)
                        {
                            var last=Entry.Counter(e.LastKey);
                            endpoint=total.Minus(last);
                            delta=e.Usage.Minus(last);
                        }
                        // The timestamp string is part of the old event key. Try
                        // the native UTC format and the precision used by this log.
                        var time=e.Key.Substring(e.Thread.Length+1).Split('/')[0];
                        var timestamps=new List<string> { at.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",CultureInfo.InvariantCulture),at.ToString("o") };
                        DateTimeOffset source;
                        if (time!=e.At.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",CultureInfo.InvariantCulture) &&
                            time!=e.At.ToString("o") && DateTimeOffset.TryParse(time,CultureInfo.InvariantCulture,DateTimeStyles.None,out source))
                        {
                            int dot=time.IndexOf('.');
                            int digits=dot<0 ? 0 : time.Skip(dot+1).TakeWhile(Char.IsDigit).Count();
                            var format="yyyy-MM-dd'T'HH:mm:ss"+(digits>0 ? "."+new string('f',Math.Min(7,digits))+new string('0',Math.Max(0,digits-7)) : "")+
                                (time.EndsWith("Z",StringComparison.Ordinal) ? "'Z'" : "zzz");
                            timestamps.Add(at.ToOffset(source.Offset).ToString(format,CultureInfo.InvariantCulture));
                        }
                        foreach (var timestamp in timestamps)
                        {
                            var prefix=e.Thread+"/"+timestamp+"/";
                            if (AcceptedStamp(e.AtReading(prefix+total.Key,at))==prior) return SyncEvidence.Match.Moved;
                            if (endpoint==null || delta==null || delta.Total==0) continue;
                            var previous=e.AtReading(prefix+endpoint.Key,at);
                            for (byte tier=TierDefault;tier<=TierUnknown;tier++)
                                if (EventStamp(previous,e.Model,null,tier,delta)==prior) return SyncEvidence.Match.Extended;
                        }
                        return SyncEvidence.Match.None;
                    };
                    var pairs=new System.Text.StringBuilder();
                    foreach (var pair in repeats)
                    {
                        var old=pair.Key;
                        var kept=pair.Value;
                        if (old.At==kept.At || kept.At<now.AddDays(-90) || kept.At>through || old.At>through) continue;
                        var id=AcceptedStamp(old);
                        // A removed catch-up can correct a legacy overlap, but it
                        // cannot stand in for one smaller delta after rotation.
                        if (proof.Repeated.ContainsKey(id)) continue;
                        proof.Repeated[id]=kept.At.UtcTicks;
                        if (old.Usage.SameTokens(kept.Usage))
                            pairs.Append(AcceptedStamp(kept)).Append(id);
                    }
                    if (pairs.Length>0) proof.Echoes=pairs.ToString();
                    proof.Corrections=new Lazy<Dictionary<string,string>>(()=>{
                        var aliases=new Dictionary<string,string>(StringComparer.Ordinal);
                        foreach (var pair in moves)
                        {
                            var prior=pair.Key;
                            var current=pair.Value;
                            if (current.At>=now.AddDays(-90) && current.At<=through)
                                aliases[EventStamp(prior,prior.Model,prior.Response)]=EventStamp(current,current.Model,current.Response);
                        }
                        return aliases;
                    });
                    // Only a missing checkpoint needs this index. A split must reproduce
                    // the old endpoint AND the exact input, cache and output delta.
                    // Earlier stamps can already be present in a legacy overlapping
                    // upload. Each replacement still needs its own unused endpoint.
                    var byTime=new Lazy<ILookup<long,int>>(()=>Enumerable.Range(first,end-first).ToLookup(i=>events[i].At.UtcTicks));
                    // Older checkpoints retained the last visible model even
                    // on unpriced spans. Only try models observed in this thread.
                    var priorModels=new Lazy<ILookup<string,string>>(()=>events.Select(e=>new { e.Thread,e.Model })
                        .Distinct().ToLookup(x=>x.Thread,x=>x.Model));
                    proof.CoversCorrection=(id,ticks,available,previousModels,link)=>{
                        foreach (int i in byTime.Value[ticks])
                        {
                            var e=events[i];
                            var stamp=proof.Checkpoint.Substring((i-first)*32,32);
                            if (!available.Contains(stamp)) continue;
                            // Only compare classifications at this instant. An absent
                            // archive must not cause every live event to be rehashed.
                            if (e.ServiceTier==TierUnknown && e.LastKey!=e.Usage.Key &&
                                EventStamp(e,e.Model,e.Response)==id) return available.Remove(stamp);
                            foreach (byte tier in e.ServiceTier==TierUnknown ? new[]{TierUnknown} : new[]{e.ServiceTier,TierUnknown})
                            {
                                if (tier!=e.ServiceTier && EventStamp(e,e.Model,e.Response,tier)==id ||
                                    e.Model!="unknown" && EventStamp(e,"unknown",e.Response,tier)==id ||
                                    e.Response!=null && (EventStamp(e,e.Model,null,tier)==id || EventStamp(e,"unknown",null,tier)==id))
                                    return available.Remove(stamp);
                            }
                            if (!e.HasBaseline) continue;
                            // A late response may identify both the model and the
                            // response. It cannot replace a different known response.
                            if (previousModels!=null && e.Model!="unknown" && e.LastKey==e.Usage.Key &&
                                previousModels(ticks).Any(m=>EventStamp(e,m,e.Response)==id ||
                                    e.Response!=null && (EventStamp(e,m,null)==id || EventStamp(e,m,null,TierUnknown)==id)))
                                return available.Remove(stamp);
                            var total=e.Cumulative();
                            if (total==null) continue;
                            var before=total.Minus(e.Usage);
                            for (int j=i-1;j>=first && before!=null && before.Total>0;j--)
                            {
                                var part=events[j];
                                if (part.Thread!=e.Thread) continue;
                                var prior=part.Cumulative();
                                if (prior==null) continue;
                                if (!before.SameTokens(prior)) break;
                                before=prior.Minus(part.Usage);
                                var combined=total.Minus(before);
                                if (combined==null) break;
                                if (EventStamp(e,"unknown",null,TierUnknown,combined)==id ||
                                    EventStamp(e,e.Model,null,e.ServiceTier,combined)==id ||
                                    priorModels.Value[e.Thread].Any(m=>EventStamp(e,m,null,TierUnknown,combined)==id))
                                {
                                    // A catch-up can split across several five-minute slots.
                                    // Replacing just one side creates or loses usage.
                                    if (link!=null) for (int k=j;k<i;k++)
                                        if (events[k].Thread==e.Thread) link(ticks,events[k].At.UtcTicks);
                                    return available.Remove(stamp);
                                }
                            }
                        }
                        return false;
                    };
                    Evidence=proof;
                }
                if (capture!=null) capture(Evidence);
                return result;
            }
        }

        private static int LowerBound(long utcTicks,Entry[] timeline=null)
        {
            if (timeline==null) timeline=Timeline;
            int low = 0, high = timeline.Length;
            while (low < high)
            {
                int mid = low + (high-low)/2;
                if (timeline[mid].At.UtcTicks < utcTicks) low = mid+1; else high = mid;
            }
            return low;
        }
        private static void PrepareBuckets(DateTimeOffset now, Billing billing)
        {
            int first = LowerBound(now.AddDays(-90).UtcTicks), end = LowerBound(now.AddMinutes(5).UtcTicks + 1);
            if (first!=BucketStart || end!=BucketEnd) Evidence=null;
            // Changes to the official history can reclassify an existing row without a new token event.
            var boundaries = billing == null ? null : billing.BucketBoundaries();
            if (BucketRows != null && first == BucketStart && end == BucketEnd &&
                (boundaries == null ? BucketBoundaries == null : BucketBoundaries != null && boundaries.SequenceEqual(BucketBoundaries))) return;
            BucketRows = BuildBuckets(Timeline, first, end, billing);
            BucketBoundaries = boundaries;
            BucketStart = first; BucketEnd = end;
        }

        public static Dictionary<string,object> BuildBuckets(Entry[] events, int first, int end, Billing billing)
        {
            var grouped = new SortedDictionary<string, Dictionary<long, long[]>>(StringComparer.Ordinal);
            var byModel = new Dictionary<string, Dictionary<long, long[]>>(StringComparer.Ordinal);
            for (int i = first; i < end; i++)
            {
                var entry = events[i];
                var at = entry.At.ToUnixTimeSeconds() / 300 * 300;
                var supported = entry.ServiceTier <= TierUltrafast;
                var tier = supported ? (long)entry.ServiceTier : TierDefault;
                var name = supported || entry.Model == "codex-auto-review" ? entry.Model : "unknown";
                Dictionary<long, long[]> buckets;
                if (!byModel.TryGetValue(name, out buckets))
                {
                    // Different private model paths all contribute to the same anonymous model.
                    var model = Regex.IsMatch(name, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z") ? name : "unknown";
                    if (!grouped.TryGetValue(model, out buckets)) grouped.Add(model, buckets = new Dictionary<long, long[]>());
                    byModel.Add(name, buckets);
                }
                var phase = billing == null ? 2 : billing.Phase(entry.At.UtcTicks, entry.At.UtcTicks);
                var slotKey = checked((at * 4 + tier) * 3 + phase);
                long[] row;
                if (!buckets.TryGetValue(slotKey, out row)) buckets.Add(slotKey, row = new long[] { at, 0, 0, 0, 0, 1, 0, 0, tier * 3 + phase });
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
            var result = new Dictionary<string, object> { { "models", models }, { "buckets", rows } };
            // Keep the v3 tier column intact on the wire. Only clients reading the
            // authenticated attachment can distinguish different phases in one bucket.
            var phases = new char[rows.Count];
            for (int i = 0; i < rows.Count; i++)
            {
                phases[i] = (char)('0' + rows[i][8] % 3);
                rows[i][8] /= 3;
            }
            if (billing != null && rows.Count > 0) result["phases"] = new string(phases);
            return result;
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
        private static Dictionary<string, object> ConversationPayload(string[] anchors, Dictionary<string, Entry> selected, HashSet<string> present, List<Issue> issues, Dictionary<string, string> history, HashSet<string> inherited)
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
            var total = TurnPayload(roots, tracked, files, issues, history, inherited, true, incomplete);
            result["conversation"] = total;
            return result;
        }
        private static Dictionary<string, object> TurnPayload(string[] ids, Dictionary<string, Entry> selected, HashSet<string> present, List<Issue> issues, Dictionary<string, string> history, HashSet<string> inherited, bool summarize = false, bool incomplete = false)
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
                if (issue.Code == "SOURCE_UNCONFIRMED" && selected.ContainsKey(issueKey)) continue;
                if (!issueKeys.Add(issue.Code + "/" + issueKey)) continue;
                if (issue.Code == "FILE_UNREADABLE") { partial.UnionWith(ids); continue; }
                if (issue.RootTurn != null && wanted.Contains(issue.RootTurn) && issue.AffectsTotals)
                { (summary ?? buckets[issue.RootTurn]).Add(issue); partial.Add(issue.RootTurn); }
            }
            foreach (var entry in selected.Values)
            {
                if (entry.RootTurn == null || !wanted.Contains(entry.RootTurn)) continue;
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
                total["firstUsageTicks"] = summary.FirstUsage; total["lastUsageTicks"] = summary.LastUsage;
                total["partial"] = incomplete || (bool)total["partial"] || partial.Count > 0 || aborted.Count > 0 ||
                    active.Count > 0 || counted.Count != wanted.Count || !wanted.IsSubsetOf(completed);
                return total;
            }
            var turns = new List<Dictionary<string, object>>();
            foreach (var id in ids)
            {
                var row = buckets[id].Payload();
                row["firstUsageTicks"] = buckets[id].FirstUsage;
                row["lastUsageTicks"] = buckets[id].LastUsage;
                row["turnId"] = id;
                row["partial"] = (bool)row["partial"] || partial.Contains(id) || aborted.Contains(id);
                var running = active.Contains(id) || (started.Contains(id) && !completed.Contains(id) && !aborted.Contains(id));
                row["status"] = running ? "running" : (int)row["eventCount"] == 0 ? "unavailable" :
                    completed.Contains(id) || aborted.Contains(id) ? "complete" : "running";
                if ((started.Contains(id) && !completed.Contains(id)) || active.Contains(id)) row["partial"] = true;
                turns.Add(row);
            }
            return new Dictionary<string, object> { { "turns", turns } };
        }
    }
}
