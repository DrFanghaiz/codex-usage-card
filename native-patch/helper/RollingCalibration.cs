using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class UsageSync
    {
        private static volatile string lastHistoryScan;
        // Only accessed under ReferenceGate. Use the machine's calendar consistently
        // in the scheduler and the panel, regardless of the selected display zone.
        private sealed class SampleProof
        {
            public int Version;
            public string Plan, GroupId, OwnerId;
            public long MembershipFrom, PlanChangeAt, VerifiedAt;
            public Dictionary<string, long> MemberCoverage = new Dictionary<string, long>();
            public Dictionary<string, string> MemberHashes = new Dictionary<string, string>();
            public string OfficialHash;
            public SampleProof Copy()
            {
                return new SampleProof {
                    Version = Version, Plan = Plan, GroupId = GroupId, OwnerId = OwnerId,
                    MembershipFrom = MembershipFrom, PlanChangeAt = PlanChangeAt, VerifiedAt = VerifiedAt,
                    MemberCoverage = MemberCoverage == null ? null : new Dictionary<string, long>(MemberCoverage, StringComparer.Ordinal),
                    MemberHashes = MemberHashes == null ? null : new Dictionary<string, string>(MemberHashes, StringComparer.Ordinal),
                    OfficialHash = OfficialHash
                };
            }
        }
        private sealed class ProofContext
        {
            public string Plan, GroupId, OwnerId, SelfKey;
            public long MembershipFrom, PlanChangeAt, VerifiedAt;
            public string[] RosterKeys;
            public Dictionary<string, long> MemberCoverage;
        }
        private sealed class MeterDay
        {
            public int Day;
            public long Start, Reset, First, Last;
            public string Model;
            public bool Recovered, CoverageOnly;
            public string PauseReason;
            // Diagnostic only. A label must never supply missing proof or
            // change the price carry decision, and old books may omit it.
            public MeterDay Reviewed(string reason, bool coverageOnly=false)
            {
                if (reason==PauseReason && coverageOnly==CoverageOnly) return this;
                var d=Copy();
                d.PauseReason=reason;
                d.CoverageOnly=coverageOnly;
                return d;
            }
            public double Points, Cost, LowerCost, UpperCost, EffectivePoints, EffectiveCost;
            public SampleProof Proof;
            public MeterDay Copy()
            {
                var copy = (MeterDay)MemberwiseClone();
                if (Proof != null) copy.Proof = Proof.Copy();
                return copy;
            }
        }
        private sealed class Forecast
        {
            public int Day, Days;
            public long Start, Reset, At;
            public string Model;
            public double Points, Recent, History, Dial, Weekly;
            public double RecentWeight, HistoryWeight, DialWeight;
            // Local experiment only. RollingSelection never reads these rates.
            public Dictionary<string,double> FixedWeekly;
        }
        private sealed class AccuracySample
        {
            public int Day;
            public long Start, Reset, First, Last, ForecastAt;
            public string Model;
            public double Points, Cost, Weekly, Dial;
        }
        private sealed class AccuracySnapshot
        {
            public int AsOfDay;
            public string AsOf, GroupId, MemberId;
            // Local evidence only. The owner UI receives only aggregate errors.
            public Dictionary<string,long> Coverage = new Dictionary<string,long>();
            public long ComputedAt, CycleStart, CycleReset, MembershipFrom, PlanChangeAt;
            public int SampleCount;
            public double RollingMaePp, ModelDialMaePp;
            public List<AccuracySample> Samples = new List<AccuracySample>();
        }
        private sealed class RollingBook
        {
            public TokenStudy TokenExperiment;
            public string Zone;
            public string CoverageScope;
            public long CycleStart, CycleReset;
            public string[] Suspect = new string[0];
            // A correction can pause or restore today's external quote without
            // changing the saved prediction used for historical scoring.
            public int QuoteDay;
            public Dictionary<string,bool> QuoteOverrides = new Dictionary<string,bool>();
            public RollingBook CopyForDiagnosis() { return (RollingBook)MemberwiseClone(); }
            // Older multi-tier ledgers did not record switch boundaries. Keep
            // the measured totals separate from work after the first known switch.
            public List<MeterDay> MigratedDays = new List<MeterDay>();
            public List<MeterDay> MigratedHoldouts = new List<MeterDay>();
            public List<MeterDay> Days = new List<MeterDay>();
            public List<Forecast> Forecasts = new List<Forecast>();
            public List<MeterDay> Holdouts = new List<MeterDay>();
            // Only intervals whose original roster is no longer available need
            // a reversible veto. Live intervals are rebuilt from source.
            public List<MeterDay> SuspendedDays = new List<MeterDay>();
            public List<MeterDay> SuspendedHoldouts = new List<MeterDay>();
            public AccuracySnapshot LastAccuracy;
            public string ComparedOn;
            public Map Comparison = new Map();
            public Dictionary<string,int> Rejections = new Dictionary<string,int>();
            public Dictionary<string,int> ClosedRejections = new Dictionary<string,int>();
            // Read-only prior predictions from installations that pinned 20x separately.
            [System.Web.Script.Serialization.ScriptIgnore]
            public RollingBook Prior;
        }
        private static RollingBook book;
        private static string bookPath;
        // Bind diagnostic counts even when there were no comparable holdouts.
        // The directory already isolates the account, plan and reference type.
        private static string CoverageScope(Map cfg,IEnumerable<Map> peers,long membership,long plan,long start,long reset)
        {
            if (Str(cfg,"role")!="admin") return null;
            return ContentHash(new Map {
                ["group"]=Str(cfg,"groupId"), ["owner"]=Str(cfg,"memberId"),
                ["peers"]=peers.Select(p=>Str(p,"memberId")).OrderBy(id=>id,StringComparer.Ordinal).ToArray(),
                ["membership"]=membership, ["plan"]=plan, ["start"]=start, ["reset"]=reset
            });
        }
        private static bool SameCycle(Forecast f, long start, long reset)
        {
            // Old ledgers only recorded the timestamp of the pin.
            return Math.Abs(f.Reset-reset)<=1 && (f.Start==0
                ? f.At>=Epoch.UtcTicks+start*TimeSpan.TicksPerSecond
                : Math.Abs(f.Start-start)<=1);
        }
        private static int CalendarDay(long utcTicks)
        {
            return (int)(new DateTime(utcTicks, DateTimeKind.Utc).ToLocalTime().Ticks / TimeSpan.TicksPerDay);
        }

        private sealed class ClosedPeriod
        {
            public Trial Trial;
            public List<LocalUsage.WeeklyLogSample> Samples;
            public LocalUsage.Billing Billing;
            public List<Charge> Rows;
            public HashSet<string> Partial;
            public long Reset;
        }

        private static bool TryReadClosedPeriods(string root,string logs,string key,PeerView view,
            DateTimeOffset from,DateTimeOffset until,DateTimeOffset now,List<PlanChange> changes,string plan,out List<ClosedPeriod> periods)
        {
            periods=null;
            var timeline=new RecentUsage.Timeline(root,key,from,now);
            var cycles=timeline.Closed(from,until);
            if (cycles==null) return false;
            var quotes=view.ConfigData==null ? timeline.Prices(from,until) : null;
            periods=new List<ClosedPeriod>();
            foreach (var cycle in cycles)
            {
                if (cycle.Count<2) continue;
                var first=cycle[0].At;
                var last=cycle.Last().At;
                long reset=Convert.ToInt64(cycle.Last().Reset);
                var billing=new LocalUsage.Billing { WeekDecisions=cycle.ToDictionary(p=>p.At.UtcTicks,p=>p.State) };
                string segment=null;
                foreach (var p in cycle)
                {
                    if (segment!=null && segment!=p.Segment) billing.SegmentStarts.Add(p.At.UtcTicks);
                    segment=p.Segment;
                    billing.Observe(p.At,p.Used,p.Reset,p.ShortReset);
                    if (p.LimitReached.HasValue) billing.ObserveLimit(p.At,p.LimitReached.Value);
                }
                var trial=new Trial { Official=billing.Points.ToList(), Complete=true };
                ScopePlan(trial,billing,changes,plan);
                view.AddEvidence(billing,first,last);
                var partial=CalibrationGaps(view.CacheData);
                var rows=LocalUsage.CalibrationRows(logs,key,first,last,billing,partial,SelfKey(view.ConfigData));
                if (rows==null) return false;
                var samples=billing.Points;
                billing.Resolve(first,last);
                // Re-evaluate against this period's own pin, never today's catalog.
                var quote=quotes?.FirstOrDefault(q=>Math.Abs(q.Reset-reset)<=1 && q.From<=first && first<q.Until);
                Map original=null;
                if (quote!=null)
                {
                    var dir=Path.Combine(root,"account-calibration",AccountHash(key),plan);
                    try { original=Field(ReadCyclePin(dir,plan,quote),"reference") as Map; }
                    catch (Exception e) when (e is IOException || e is UnauthorizedAccessException ||
                        e is ArgumentException || e is InvalidOperationException || e is InvalidDataException ||
                        e is FormatException || e is OverflowException || e is KeyNotFoundException)
                    {
                        // Freeze the comparison until history is readable. The live
                        // cycle can still use its own independent locked price.
                        LogStartup("calibration-archive-unavailable",0,e);
                        return false;
                    }
                }
                if (StandaloneQuote(view.ConfigData,original))
                {
                    var measured=Measure(samples,billing,rows,view.Members,true,reset,partial,trial);
                    ScreenStandalone(trial,original,rows,measured);
                }
                else trial.Through=MergeCharges(rows,view.Members,partial,first.UtcTicks,last.UtcTicks,ref trial.Complete);
                if (!trial.Complete) return false;
                periods.Add(new ClosedPeriod { Trial=trial, Samples=samples, Billing=billing, Rows=rows, Partial=partial, Reset=reset });
            }
            return true;
        }

        private static HashSet<long> CutSlots(List<Charge> rows)
        {
            var cut=new HashSet<long>();
            foreach (var row in rows) if (row.End>row.Start) cut.Add(row.Start/(300*TimeSpan.TicksPerSecond));
            return cut;
        }

        private static int FirstReadingAtOrAfter(List<LocalUsage.WeeklyLogSample> official, long ticks)
        {
            int lo=0,hi=official.Count;
            while (lo<hi)
            {
                int mid=(lo+hi)/2;
                if (official[mid].UtcTicks<ticks) lo=mid+1; else hi=mid;
            }
            return lo;
        }

        private static bool ConflictingReading(LocalUsage.WeeklyLogSample p, LocalUsage.Billing billing, long reset,
            List<LocalUsage.WeeklyLogSample> official)
        {
            long at=(p.UtcTicks-Epoch.UtcTicks)/TimeSpan.TicksPerSecond;
            if (billing.Conflicts.Contains(p.UtcTicks) || p.Used>=100 || p.ShortReset>at) return true;
            if (!(p.Reset>0) || Math.Abs(p.Reset-reset)<=1) return false;
            // Only secondary countdowns can drift. Never merge official reset segments.
            if (p.Official || Math.Abs(p.Reset-reset)>3 || Math.Min(p.Reset,reset)<=at+3) return true;
            int lo=FirstReadingAtOrAfter(official,p.UtcTicks);
            if (lo==0 || lo==official.Count) return true;
            var a=official[lo-1]; var z=official[lo];
            return Math.Abs(a.Reset-reset)>1 || !ContinuesRun(a,z,reset) || !(p.Used>=a.Used && p.Used<=z.Used);
        }

        private static bool InvalidSavedDay(MeterDay d, LocalUsage.Billing billing, List<LocalUsage.WeeklyLogSample> points, bool weeklyOnly, List<LocalUsage.WeeklyLogSample> official)
        {
            // Match DailyWork's (First, Last] rule even after the original
            // contributors have left and we can no longer recompute their cost.
            if (billing.SegmentStarts.Any(t=>t>d.First && t<=d.Last)) return true;
            // A late cap before the opening reading can change the entire run.
            if (!weeklyOnly && billing.Phase(d.First+1,d.Last)!=0) return true;
            int lo=0, hi=points.Count;
            while (lo<hi)
            {
                int mid=(lo+hi)/2;
                if (points[mid].UtcTicks<d.First) lo=mid+1;
                else hi=mid;
            }
            for (; lo<points.Count && points[lo].UtcTicks<=d.Last; lo++)
                if (ConflictingReading(points[lo],billing,d.Reset,official)) return true;
            return false;
        }

        private static bool ContinuesRun(LocalUsage.WeeklyLogSample previous, LocalUsage.WeeklyLogSample point, long reset)
        {
            return point.Used>=previous.Used && point.Used<100 && Math.Abs(point.Reset-reset)<=1 &&
                point.UtcTicks-previous.UtcTicks<=2*TimeSpan.TicksPerHour;
        }

        private static bool InvalidFrozenInterval(MeterDay d, ClosedPeriod period, bool weeklyOnly, bool suspended)
        {
            var billing=period.Billing;
            if (billing.OverlapsPaid(d.First+1,d.Last) || billing.ReportedPaid(d.First+1,d.Last) ||
                InvalidSavedDay(d,billing,period.Samples,weeklyOnly,period.Trial.Official)) return true;
            // A scan that spans the saved run must still prove its measured delta.
            // Log and peer readings can veto the run but cannot replace official endpoints.
            var official=period.Trial.Official;
            if (official[0].UtcTicks<=d.First && official.Last().UtcTicks>=d.Last)
            {
                int first=FirstReadingAtOrAfter(official,d.First);
                var a=official[first];
                if (a.UtcTicks!=d.First || !(a.Used>=0 && a.Used<100) || Math.Abs(a.Reset-period.Reset)>1) return true;
                int last=first;
                while (last+1<official.Count && official[last+1].UtcTicks<=d.Last)
                {
                    if (!ContinuesRun(official[last],official[last+1],period.Reset)) return true;
                    last++;
                }
                // An active interval can lose a redundant final plateau reading.
                // Reinstating a suspended interval requires both original endpoints.
                if (suspended && official[last].UtcTicks!=d.Last ||
                    d.Last-official[last].UtcTicks>2*TimeSpan.TicksPerHour ||
                    Math.Abs(official[last].Used-a.Used-d.Points)>1e-9) return true;
            }

            // Surviving charges are a lower bound, never a replacement total.
            // Allow missing peers but reject impossible totals or model shares.
            var rows=period.Rows;
            int lo=0, hi=rows.Count;
            while (lo<hi)
            {
                int mid=(lo+hi)/2;
                if (rows[mid].Start<=d.First-300*TimeSpan.TicksPerSecond) lo=mid+1;
                else hi=mid;
            }
            double visible=0, minority=0, edges=0, minorityEdges=0;
            for (; lo<rows.Count && rows[lo].Start<=d.Last; lo++)
            {
                var r=rows[lo];
                if (r.End<=d.First) continue;
                if (!(r.Cost>=0) || r.LegacyBucket && !weeklyOnly) return true;
                if (r.Start<=d.First || r.End>d.Last)
                {
                    edges+=r.Cost;
                    if (r.Model!=d.Model) minorityEdges+=r.Cost;
                    continue;
                }
                visible+=r.Cost;
                if (r.Model!=d.Model) minority+=r.Cost;
            }
            // A wider range would invalidate the saved midpoint and weight.
            // Holdouts have zero edge allowance. Use DailyWork's worst-case mix.
            return visible>d.LowerCost+1e-9 || edges>d.UpperCost-d.LowerCost+1e-9 ||
                d.LowerCost-minority+1e-9<.95*(d.LowerCost+minorityEdges);
        }

        // Each segment contributes one difference. Use only official endpoints,
        // preferring clean inner endpoints. Bounded costs are training-only.
        private static List<MeterDay> DailyWork(Trial trial, List<LocalUsage.WeeklyLogSample> samples,
            LocalUsage.Billing billing, List<Charge> rows, HashSet<string> partialDays, long reset, bool weeklyOnly, int today,
            HashSet<long> cut, List<MeterDay> migrated, Dictionary<int,long> after = null, Dictionary<string,int> rejected = null)
        {
            var days = new List<MeterDay>();
            const long slot = 300 * TimeSpan.TicksPerSecond;
            var official = trial.Official;
            Action<string> reject=reason=>{
                if (rejected==null) return;
                int count;
                rejected.TryGetValue(reason,out count);
                rejected[reason]=count+1;
            };
            int gap = 0, cursor = 0, sample = 0, badRow=0, badSample=0;
            // Both inputs are time-sorted. Advance once per invalid record, even if
            // a five-minute bucket crosses several consecutive official readings.
            Func<long,long,string> barrier=(start,end)=>{
                if (MissingUsage(partialDays,start,end)) return "partial";
                while (badRow<rows.Count)
                {
                    var row=rows[badRow];
                    if (row.Start>end) break;
                    if (row.End>start && (!(row.Cost>=0) || row.LegacyBucket && !weeklyOnly)) return "invalid";
                    badRow++;
                }
                while (badSample<samples.Count && samples[badSample].UtcTicks<=end)
                {
                    var reading=samples[badSample];
                    if (reading.UtcTicks>=start && ConflictingReading(reading,billing,reset,official)) return "conflict";
                    badSample++;
                }
                if (billing.OverlapsPaid(start+1,end) || billing.ReportedPaid(start+1,end)) return "paid";
                if (trial.Unexplained(start,end)) return "unattributed";
                return null;
            };
            for (int i = 0; i < official.Count; )
            {
                var a = official[i++];
                int day = CalendarDay(a.UtcTicks);
                if (day > today || a.UtcTicks>trial.Through) break;
                long saved;
                if (after!=null && (!after.TryGetValue(day,out saved) || a.UtcTicks<=saved)) continue;
                if (a.UtcTicks<trial.MembershipFrom) continue;
                // A pre-switch ledger establishes the candidate interval only.
                // Recompute measurements with the same checks as new observations.
                MeterDay prior=null;
                if (trial.Owns!=null && !trial.Owns(a.UtcTicks))
                {
                    if (a.UtcTicks>=trial.KnownFrom) continue;
                    prior=migrated.FirstOrDefault(d=>d.First==a.UtcTicks && d.Day==day &&
                        Math.Abs(d.Reset-reset)<=1 && d.Last<trial.KnownFrom && d.Last<=trial.Through);
                    if (prior==null) continue;
                }
                if (!(a.Used >= 0 && a.Used < 100) || Math.Abs(a.Reset-reset)>1) continue;
                while (gap < billing.SegmentStarts.Count && billing.SegmentStarts[gap] <= a.UtcTicks) gap++;
                int first = i-1;
                var z = a;
                while (i < official.Count)
                {
                    var p = official[i];
                    if (p.UtcTicks>trial.Through || prior!=null && p.UtcTicks>prior.Last ||
                        CalendarDay(p.UtcTicks) != day || (gap < billing.SegmentStarts.Count && billing.SegmentStarts[gap] <= p.UtcTicks) ||
                        !ContinuesRun(official[i-1],p,reset)) break;
                    // A new included span starts one tick after its opening reading.
                    // Close the previous run before a gap and try p as the next opener.
                    if (!weeklyOnly && billing.Phase(a.UtcTicks+1,p.UtcTicks)!=0) break;
                    var reason=barrier(z.UtcTicks,p.UtcTicks);
                    if (reason!=null) { if (p.Used>z.Used) reject(reason); break; }
                    z = p;
                    i++;
                }
                int left=first, right=i-1;
                while (left<=right && cut.Contains(official[left].UtcTicks/slot)) left++;
                while (right>=left && cut.Contains(official[right].UtcTicks/slot)) right--;
                // Trim idle edges of a single step only when the full step remains.
                // Never downgrade a larger bounded interval to a single step.
                double innerPoints=left<right ? official[right].Used-official[left].Used : 0;
                if (innerPoints>=2 || innerPoints==1 && z.Used-a.Used==1 && after==null && prior==null)
                {
                    a=official[left];
                    z=official[right];
                }
                else if (after!=null) continue;
                if (prior!=null && (a.UtcTicks!=prior.First || z.UtcTicks!=prior.Last)) continue;
                double points = z.Used-a.Used;
                if (points<=0 || z.UtcTicks>trial.Through) continue;
                if (points<2 && (points!=1 || after!=null || prior!=null)) { reject("small"); continue; }
                if (MissingUsage(partialDays,a.UtcTicks,z.UtcTicks)) { reject("partial"); continue; }
                bool valid = true;
                // Only the weekly-only Pro case can infer plan usage between sparse
                // official samples. A 5h limit needs continuous evidence as well.
                while (sample < samples.Count && samples[sample].UtcTicks < a.UtcTicks) sample++;
                for (int j=sample; j<samples.Count && samples[j].UtcTicks<=z.UtcTicks; j++)
                {
                    if (ConflictingReading(samples[j],billing,reset,official)) { valid=false; break; }
                }
                if (!valid) { reject("conflict"); continue; }
                var costs = new Dictionary<string,double>();
                var edges = new Dictionary<string,double>();
                while (cursor < rows.Count && rows[cursor].End <= a.UtcTicks) cursor++;
                for (int j=cursor; j<rows.Count && rows[j].Start<=z.UtcTicks; j++)
                {
                    var row = rows[j];
                    if (row.End <= a.UtcTicks) continue;
                    bool edge=row.Start<=a.UtcTicks || row.End>z.UtcTicks;
                    // Only work inside the checked interval can contribute. For older
                    // senders the same weekly-only inference applies to that portion.
                    if (!(row.Cost>=0) || (row.LegacyBucket && !weeklyOnly) || (edge && after!=null))
                    { valid=false; break; }
                    var target=edge ? edges : costs;
                    double value;
                    target.TryGetValue(row.Model,out value);
                    target[row.Model]=value+row.Cost;
                }
                if (!valid || costs.Count == 0) { reject(valid?"empty":"invalid"); continue; }
                double total = costs.Values.Sum();
                var main = costs.OrderByDescending(k=>k.Value).First();
                // Attribute a near-single-model workload only to its dominant model.
                // The minor models never acquire its coefficient.
                // Worst case: every minority edge is included and every main edge is outside.
                double minority=edges.Where(e=>e.Key!=main.Key).Sum(e=>e.Value);
                if (total <= 0 || main.Value < .95*(total+minority)) { reject("mixed"); continue; }
                double uncertain=edges.Values.Sum();
                // Old aggregate intervals can enclose another plan's work. Do
                // not absorb it when the original cost bounds cannot be matched.
                if (prior!=null && (prior.Model!=main.Key || Math.Abs(total-prior.LowerCost)>1e-9 ||
                    Math.Abs(total+uncertain-prior.UpperCost)>1e-9)) continue;
                // Edge buckets can contribute anything from zero to their full cost.
                // Never infer the distribution of different models inside a bucket.
                double midpoint=total+uncertain/2;
                double radius=uncertain/(2*midpoint);
                if (radius>.10 || points<2 && (uncertain>0 || costs.Count!=1)) { reject("edge"); continue; }
                // Half the normal 2pp resolution gives a quarter of the weight.
                double weight=points<2 ? .25 : uncertain>0 ? .5-2.5*radius : 1;
                // Save each checked run separately. Later evidence in an idle
                // gap must not invalidate either run, or affect the day's score.
                days.Add(new MeterDay {
                    Day=day, Reset=reset, Model=main.Key, First=a.UtcTicks, Last=z.UtcTicks,
                    LowerCost=total, UpperCost=total+uncertain, Cost=midpoint, Points=points,
                    EffectiveCost=midpoint*weight, EffectivePoints=points*weight
                });
            }
            foreach (var d in IncompleteSteps(days)) { days.Remove(d); reject("small"); }
            return days;
        }

        // A later scan can revoke one part of a previously valid group. A larger
        // interval, a different cycle or a duplicate cannot replace that part.
        private static List<MeterDay> IncompleteSteps(List<MeterDay> days)
        {
            var excluded=new List<MeterDay>();
            foreach (var group in days.Where(d=>d.Points<2).GroupBy(d=>new {d.Day,d.Model,d.Start,d.Reset}))
            {
                long end=0;
                int count=0;
                foreach (var d in group.OrderBy(d=>d.First))
                {
                    if (d.Points!=1 || d.First<end || d.Last<=d.First) { count=0; break; }
                    end=d.Last;
                    count++;
                }
                if (count<3) excluded.AddRange(group);
            }
            return excluded;
        }

        // Keep the original intervals on disk. Only combine disjoint
        // (First, Last] intervals for the daily fit and its out-of-sample score.
        private static IEnumerable<MeterDay> CombineDayParts(IEnumerable<MeterDay> rows)
        {
            foreach (var group in rows.GroupBy(d=>new { d.Day, d.Model }))
            {
                MeterDay total=null;
                foreach (var d in group.OrderBy(d=>d.First))
                {
                    if (total==null || total.Start==0 || Math.Abs(total.Start-d.Start)>1 ||
                        Math.Abs(total.Reset-d.Reset)>1 || total.Last<=total.First ||
                        d.First<total.Last || d.Last<=d.First)
                    {
                        if (total!=null) yield return total;
                        total=d.Copy();
                        continue;
                    }
                    total.Last=d.Last;
                    total.Points+=d.Points;
                    total.Cost+=d.Cost;
                    total.LowerCost+=d.LowerCost;
                    total.UpperCost+=d.UpperCost;
                    total.EffectivePoints+=d.EffectivePoints;
                    total.EffectiveCost+=d.EffectiveCost;
                }
                if (total!=null) yield return total;
            }
        }

        // Score each source against disjoint days using only forecasts saved
        // before the first reading. Overlapping three-day fits are never votes.
        private static double Reliability(List<MeterDay> days, Dictionary<int,Forecast> forecasts, Func<Forecast,double> rate)
        {
            double error=0, points=0;
            int high=0, low=0;
            foreach (var day in days)
            {
                Forecast f;
                if (!forecasts.TryGetValue(day.Day,out f) || f==null || rate(f)<=0) continue;
                double delta=day.Cost*100/rate(f)-day.Points;
                // Ignore one percentage point of endpoint quantization.
                error+=Math.Max(0,Math.Abs(delta)-1);
                points+=day.Points;
                if (delta>Math.Max(1,day.Points*.35)) high++;
                if (delta< -Math.Max(1,day.Points*.35)) low++;
            }
            if (high>=2 || low>=2) return 0;
            return points>0 ? 1/(1+5*error/points) : 1;
        }

        private static double WeightedMedian(List<MeterDay> days,Func<MeterDay,double> value)
        {
            // Cap leverage at one minimum fit's worth of evidence per day.
            double remaining=days.Sum(d=>Math.Min(8,d.EffectivePoints))/2;
            foreach (var d in days.OrderBy(value))
            {
                remaining-=Math.Min(8,d.EffectivePoints);
                if (remaining<=0) return value(d);
            }
            throw new InvalidOperationException("Empty calibration sample");
        }

        private static List<MeterDay> Inliers(List<MeterDay> days)
        {
            if (days.Count<3) return days;
            // Log ratios treat a doubling and a halving symmetrically.
            Func<MeterDay,double> rate=d=>Math.Log(d.EffectiveCost/d.EffectivePoints);
            double center=WeightedMedian(days,rate);
            Func<MeterDay,double> deviation=d=>Math.Abs(rate(d)-center);
            double mad=WeightedMedian(days,deviation);
            double limit=Math.Max(Math.Log(1.5),Math.Min(Math.Log(2),3*1.4826*mad));
            return days.Where(d=>deviation(d)<=limit+1e-12).ToList();
        }

        private static Forecast Predict(string model, List<MeterDay> days, List<MeterDay> holdouts, int today, long start, long reset, long now, double dial,bool compareDays=true)
        {
            var f = new Forecast { Model=model, Day=today, Start=start, Reset=reset, At=now, Dial=dial };
            // Fix the three denominators together, before any usage being scored.
            // No expansion, historical blend or external quote in these controls.
            if (compareDays) for (int width=3; width<=5; width++)
            {
                var sample=days.Where(d=>d.Day>=today-width).ToList();
                double points=sample.Sum(d=>d.EffectivePoints);
                if (sample.Count<2 || points<8) continue;
                if (f.FixedWeekly==null) f.FixedWeekly=new Dictionary<string,double>();
                f.FixedWeekly[width.ToString(CultureInfo.InvariantCulture)]=sample.Sum(d=>d.EffectiveCost)*100/points;
            }
            days=Inliers(days);
            int length=3;
            while (length<7 && (days.Where(d=>d.Day>=today-length).Sum(d=>d.EffectivePoints)<10 ||
                days.Count(d=>d.Day>=today-length)<2)) length++;
            var recent=days.Where(d=>d.Day>=today-length).ToList();
            var history=days.Where(d=>d.Day<today-length).ToList();
            var scored=holdouts.Where(d=>d.Model==model && d.Day>=today-14 && d.Day<today)
                .GroupBy(d=>d.Day).Select(g=>g.OrderByDescending(d=>d.Points).First()).ToList();
            var forecasts=scored.ToDictionary(d=>d.Day,d=>book.Forecasts.LastOrDefault(p=>
                p.Model==model && p.Day==d.Day && SameCycle(p,d.Start,d.Reset) && p.At<d.First));
            var prior=days.Where(d=>d.Day>=today-14).ToList();
            // Combine predicted percentage points, not denominators. A shallow
            // history starts with less influence than a mature 60:35:5 blend.
            double rp=recent.Sum(d=>d.EffectivePoints), hp=history.Sum(d=>d.EffectivePoints);
            if (recent.Count>=2 && rp>=8)
            {
                f.Recent=recent.Sum(d=>d.EffectiveCost)*100/rp;
                f.RecentWeight=.60*Math.Min(1,rp/20)*Reliability(scored,forecasts,p=>p.Recent);
            }
            if (history.Count>=2 && hp>=10)
            {
                f.History=history.Sum(d=>d.EffectiveCost)*100/hp;
                f.HistoryWeight=.35*Math.Min(1,hp/40)*Reliability(scored,forecasts,p=>p.History);
            }
            if (dial>0 && prior.Count(d=>d.LowerCost*100/dial-d.Points>Math.Max(1,d.Points*.35))<2 &&
                prior.Count(d=>d.Points-d.UpperCost*100/dial>Math.Max(1,d.Points*.35))<2)
            {
                double local=f.RecentWeight+f.HistoryWeight;
                // External-only is a cold start, never a substitute for a suspended fit.
                if (local>0 || (f.Recent==0 && f.History==0))
                    f.DialWeight=(local>0 ? local/19 : .05)*Reliability(scored,forecasts,p=>p.Dial);
            }
            double sum=f.RecentWeight+f.HistoryWeight+f.DialWeight;
            if (sum==0) return f;
            f.RecentWeight/=sum; f.HistoryWeight/=sum; f.DialWeight/=sum;
            double k=(f.RecentWeight>0?f.RecentWeight/f.Recent:0)+(f.HistoryWeight>0?f.HistoryWeight/f.History:0)+
                (f.DialWeight>0?f.DialWeight/f.Dial:0);
            if (k>1e-9) f.Weekly=1/k;
            if (f.RecentWeight==0 && f.HistoryWeight==0) return f;
            // Restrict both tests to the days that actually contributed to the fit.
            // A rejected outlier or a zero-weight window cannot re-enter a refit.
            var contributors=f.RecentWeight==0 ? history : f.HistoryWeight==0 ? recent : days;
            f.Days=contributors.Count;
            f.Points=(f.RecentWeight>0?rp:0)+(f.HistoryWeight>0?hp:0);
            // The same two-day validity test applies to each leave-one-out estimate.
            bool unstable=f.Days==2 &&
                contributors.Max(d=>d.EffectiveCost/d.EffectivePoints)>2*contributors.Min(d=>d.EffectiveCost/d.EffectivePoints);
            if (compareDays && f.Days>2)
            {
                foreach (var omitted in contributors)
                {
                    var alternate=Predict(model,contributors.Where(d=>d!=omitted).ToList(),holdouts,today,start,reset,now,dial,false);
                    if (alternate.Days==0 || alternate.Weekly<=0) continue;
                    // Both the weekly capacity and the percentage per unit must be stable.
                    if (Math.Max(alternate.Weekly,f.Weekly)>1.25*Math.Min(alternate.Weekly,f.Weekly))
                    { unstable=true; break; }
                }
            }
            if (unstable)
            {
                f.Weekly=0;
                f.RecentWeight=f.HistoryWeight=f.DialWeight=0;
            }
            return f;
        }

        // Rebuild from paired, closed days. Upload corrections replace outcomes,
        // never predictions. A reset day can contribute at most one vote per model.
        private static Map CompareWindows(RollingBook ledger, int today)
        {
            var comparison=new Map();
            var pairs=from d in CombineDayParts(ledger.Holdouts)
                      where d.Day>=today-14 && d.Day<today
                      join f in ledger.Forecasts on new {d.Model,d.Day} equals new {f.Model,f.Day}
                      where f.FixedWeekly!=null && f.FixedWeekly.Count==3 && f.At<d.First && SameCycle(f,d.Start,d.Reset)
                      select new {Actual=d, Rates=f.FixedWeekly};
            foreach (var model in pairs.GroupBy(p=>p.Actual.Model))
            {
                var matched=model.GroupBy(p=>p.Actual.Day).Select(g=>g.OrderByDescending(p=>p.Actual.Points).First()).ToList();
                int different=matched.Count(p=>p.Rates.Values.Max()-p.Rates.Values.Min()>1e-9);
                var windows=new Map();
                double sum=0;
                foreach (var key in new[]{"3","4","5"})
                {
                    var errors=matched.Select(p=>p.Actual.Cost*100/p.Rates[key]-p.Actual.Points).ToArray();
                    double mae=errors.Average(e=>Math.Abs(e));
                    windows[key]=new Map { ["maePp"]=mae, ["biasPp"]=errors.Average() };
                    // A one-point floor reflects the resolution of the readings.
                    sum+=1/(1+mae);
                }
                if (different>0)
                    foreach (Map stats in windows.Values) stats["weight"]=1/(1+(double)stats["maePp"])/sum;
                comparison[model.Key]=new Map { ["pairedDays"]=matched.Count, ["differentDays"]=different,
                    ["points"]=matched.Sum(p=>p.Actual.Points), ["windows"]=windows };
            }
            return comparison;
        }

        // Score the two actual quotes known before the first reading, on exactly
        // the same eligible work. A carried quote is never a new forecast.
        private static AccuracySnapshot BuildAccuracySnapshot(List<MeterDay> holdouts, List<Forecast> forecasts, int today,
            string date, long nowTicks, long cycleStart, long cycleReset, long membershipFrom, long planChangeAt, PeerView view)
        {
            var pairs=(from d in CombineDayParts(holdouts)
                       where d.Day>=today-14 && d.Day<today
                       join f in forecasts on new {d.Model,d.Day} equals new {f.Model,f.Day}
                       where f.At>=membershipFrom && f.At>=planChangeAt &&
                           f.Days>0 && f.Weekly>0 && f.Weekly<1e9 && f.Dial>0 && f.Dial<1e9 &&
                           f.At<d.First && SameCycle(f,d.Start,d.Reset)
                       group new {d,f} by new {d.Model,d.Day} into day
                       select day.OrderByDescending(p=>p.d.Points).First())
                       .OrderBy(p=>p.d.Day).ThenBy(p=>p.d.Model,StringComparer.Ordinal).ToList();
            if (pairs.Count==0) return null;
            return new AccuracySnapshot {
                AsOfDay=today,
                AsOf=date,
                GroupId=Str(view?.ConfigData,"groupId"),
                MemberId=Str(view?.ConfigData,"memberId"),
                Coverage=(view?.Members ?? new Map[0]).ToDictionary(p=>Str(p,"memberId"),Coverage),
                ComputedAt=nowTicks,
                CycleStart=cycleStart,
                CycleReset=cycleReset,
                MembershipFrom=membershipFrom,
                PlanChangeAt=planChangeAt,
                SampleCount=pairs.Count,
                RollingMaePp=pairs.Average(p=>Math.Abs(p.d.Cost*100/p.f.Weekly-p.d.Points)),
                ModelDialMaePp=pairs.Average(p=>Math.Abs(p.d.Cost*100/p.f.Dial-p.d.Points)),
                Samples=pairs.Select(p=>new AccuracySample {
                    Day=p.d.Day, Start=p.d.Start, Reset=p.d.Reset, First=p.d.First, Last=p.d.Last,
                    ForecastAt=p.f.At, Model=p.d.Model, Points=p.d.Points, Cost=p.d.Cost,
                    Weekly=p.f.Weekly, Dial=p.f.Dial
                }).ToList()
            };
        }

        private static bool SameAccuracySnapshot(AccuracySnapshot a, AccuracySnapshot b)
        {
            if (ReferenceEquals(a, b)) return true;
            if (a == null || b == null) return false;
            if (a.AsOfDay != b.AsOfDay || a.AsOf != b.AsOf || a.GroupId != b.GroupId || a.MemberId != b.MemberId ||
                Math.Abs(a.CycleStart-b.CycleStart)>1 || Math.Abs(a.CycleReset-b.CycleReset)>1 ||
                a.Coverage==null || b.Coverage==null || !new HashSet<string>(a.Coverage.Keys).SetEquals(b.Coverage.Keys) ||
                a.MembershipFrom != b.MembershipFrom || a.PlanChangeAt != b.PlanChangeAt ||
                a.SampleCount != b.SampleCount ||
                Math.Abs(a.RollingMaePp - b.RollingMaePp) > 1e-12 ||
                Math.Abs(a.ModelDialMaePp - b.ModelDialMaePp) > 1e-12 ||
                (a.Samples?.Count ?? 0) != (b.Samples?.Count ?? 0)) return false;
            for (int i = 0; i < a.Samples.Count; i++)
            {
                var x = a.Samples[i]; var y = b.Samples[i];
                if (x.Day != y.Day || x.Model != y.Model || x.First != y.First || x.Last != y.Last ||
                    x.ForecastAt != y.ForecastAt || Math.Abs(x.Start - y.Start) > 1 || Math.Abs(x.Reset - y.Reset) > 1 ||
                    Math.Abs(x.Points - y.Points) > 1e-9 || Math.Abs(x.Cost - y.Cost) > 1e-9 ||
                    Math.Abs(x.Weekly - y.Weekly) > 1e-9 || Math.Abs(x.Dial - y.Dial) > 1e-9) return false;
            }
            return true;
        }

        private static bool AccuracyScopeMatches(AccuracySnapshot snap, Map cfg, IEnumerable<Map> peers,
            DateTimeOffset now, long cycleStart, long reset, long membershipFrom, long planChangeAt)
        {
            if (snap==null || snap.Coverage==null || snap.Samples==null || snap.SampleCount<=0 ||
                snap.SampleCount!=snap.Samples.Count || snap.ComputedAt<=0 || snap.ComputedAt>now.UtcTicks ||
                snap.GroupId!=Str(cfg,"groupId") || snap.MemberId!=Str(cfg,"memberId") ||
                Math.Abs(snap.CycleStart-cycleStart)>1 || Math.Abs(snap.CycleReset-reset)>1 ||
                snap.MembershipFrom!=membershipFrom || snap.PlanChangeAt!=planChangeAt ||
                !new HashSet<string>(snap.Coverage.Keys).SetEquals(peers.Select(p=>Str(p,"memberId")))) return false;
            var at=new DateTime(snap.ComputedAt,DateTimeKind.Utc).ToLocalTime();
            return snap.AsOfDay==at.Ticks/TimeSpan.TicksPerDay && snap.AsOf==at.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture) &&
                snap.Samples.All(s=>s!=null && s.Day>=snap.AsOfDay-14 && s.Day<snap.AsOfDay &&
                    s.Day>=CalendarDay(now.UtcTicks)-28 && s.ForecastAt<s.First && s.First<s.Last && s.Last<=snap.ComputedAt &&
                    s.ForecastAt>=membershipFrom && s.ForecastAt>=planChangeAt && s.Points>0 && s.Cost>0 &&
                    s.Weekly>0 && s.Weekly<1e9 && s.Dial>0 && s.Dial<1e9) &&
                Math.Abs(snap.RollingMaePp-snap.Samples.Average(s=>Math.Abs(s.Cost*100/s.Weekly-s.Points)))<1e-9 &&
                Math.Abs(snap.ModelDialMaePp-snap.Samples.Average(s=>Math.Abs(s.Cost*100/s.Dial-s.Points)))<1e-9;
        }

        private static bool PartOfSample(MeterDay d, AccuracySample s)
        {
            return d.Model == s.Model && d.Day == s.Day && Math.Abs(d.Reset - s.Reset) <= 1 &&
                (s.Start == 0 || Math.Abs(d.Start - s.Start) <= 1) && d.First >= s.First && d.Last <= s.Last;
        }

        private static bool ReproducesSample(IEnumerable<MeterDay> parts, AccuracySample s)
        {
            var combined = CombineDayParts(parts).FirstOrDefault(c => c.First == s.First && c.Last == s.Last);
            return combined != null && Math.Abs(combined.Points - s.Points) <= 1e-9 && Math.Abs(combined.Cost - s.Cost) <= 1e-9;
        }

        private static bool CanRetainAccuracySnapshot(AccuracySnapshot snap, List<Forecast> forecasts,
            List<MeterDay> holdouts, List<MeterDay> suspendedHoldouts, List<ClosedPeriod> periods, ClosedPeriod live,
            HashSet<string> partialDays, Trial trial)
        {
            var allPeriods = (periods ?? new List<ClosedPeriod>()).Concat(new[] { live }).ToList();
            foreach (var s in snap.Samples)
            {
                if (trial.Owns != null && (!trial.Owns(s.First) || !trial.Owns(s.Last) || !trial.Owns(s.ForecastAt)))
                    return false;
                bool hasForecast = forecasts.Any(f => f.Model == s.Model && f.Day == s.Day && f.At == s.ForecastAt &&
                    f.Days > 0 && SameCycle(f, s.Start, s.Reset) &&
                    Math.Abs(f.Weekly - s.Weekly) < 1e-9 && Math.Abs(f.Dial - s.Dial) < 1e-9);
                if (!hasForecast) return false;
                var scan = allPeriods.FirstOrDefault(p => Math.Abs(p.Reset - s.Reset) <= 1 &&
                    p.Trial.Official.First().UtcTicks <= s.Last && p.Trial.Official.Last().UtcTicks >= s.First);
                var parts = holdouts.Where(d => PartOfSample(d, s)).ToList();
                var suspParts = suspendedHoldouts.Where(d => PartOfSample(d, s)).ToList();
                if (suspParts.Any(d => !d.CoverageOnly)) return false;
                // Reused closed periods do not put local gaps into the live set.
                // A confirmed correction still vetoes retention via CoverageOnly.
                bool missing = (periods==null && scan==null && suspParts.Count>0) ||
                    MissingUsage(partialDays, s.First, s.Last) ||
                    (scan != null && scan != live && MissingUsage(scan.Partial, s.First, s.Last));
                if (missing) parts.AddRange(suspParts);
                if (!ReproducesSample(parts, s)) return false;
                // The daily score combines disjoint (First, Last] measurements.
                // A paid interval in a break never contributed to that score.
                if (scan != null && parts.Any(d => scan.Billing.OverlapsPaid(d.First + 1, d.Last) ||
                    scan.Billing.ReportedPaid(d.First + 1, d.Last))) return false;
            }
            return true;
        }

        private static Map EstimateAccuracy(RollingBook ledger, int today)
        {
            var snap = BuildAccuracySnapshot(ledger.Holdouts, ledger.Forecasts, today,
                new DateTime(today * TimeSpan.TicksPerDay).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                0, 0, 0, ledger.LastAccuracy?.MembershipFrom ?? 0, ledger.LastAccuracy?.PlanChangeAt ?? 0, null);
            if (snap == null) return null;
            return new Map {
                ["status"]="current",
                ["asOf"]=snap.AsOf,
                ["sampleCount"]=snap.SampleCount,
                ["rollingMaePp"]=snap.RollingMaePp,
                ["modelDialMaePp"]=snap.ModelDialMaePp
            };
        }

        private static ProofContext BuildProofContext(string plan, Map cfg, Map[] peers, long membershipFrom, long planChangeAt, DateTimeOffset now)
        {
            if (String.IsNullOrEmpty(plan)) return null;
            bool syncActive = cfg != null && Object.Equals(Field(cfg, "enabled"), true);
            string groupId = syncActive ? Str(cfg, "groupId") : null;
            string ownerId = syncActive ? Str(cfg, "memberId") : null;
            if (syncActive && (String.IsNullOrEmpty(groupId) || String.IsNullOrEmpty(ownerId))) return null;
            string selfKey = SelfKey(cfg);
            var roster = new List<string> { selfKey };
            var coverage = new Dictionary<string, long>(StringComparer.Ordinal) { [selfKey] = now.ToUnixTimeSeconds() };
            if (peers != null)
            {
                foreach (var peer in peers)
                {
                    var id = Str(peer, "memberId");
                    if (String.IsNullOrEmpty(id)) return null;
                    var pKey = PeerKey(id);
                    if (coverage.ContainsKey(pKey)) return null;
                    long cov = Coverage(peer);
                    if (cov <= 0) return null;
                    roster.Add(pKey);
                    coverage[pKey] = cov;
                }
            }
            roster.Sort(StringComparer.Ordinal);
            return new ProofContext {
                Plan = plan, GroupId = groupId, OwnerId = ownerId, SelfKey = selfKey,
                MembershipFrom = membershipFrom, PlanChangeAt = planChangeAt,
                VerifiedAt = now.UtcTicks, RosterKeys = roster.ToArray(), MemberCoverage = coverage
            };
        }

        private static string ComputeOfficialHash(List<LocalUsage.WeeklyLogSample> official, long reset, long first, long last, bool weeklyOnly)
        {
            if (official == null || official.Count == 0) return null;
            var sb = new System.Text.StringBuilder();
            sb.Append("v1|").Append(reset).Append('|').Append(first).Append('|').Append(last).Append('|').Append(weeklyOnly ? '1' : '0');
            for (int i = 0; i < official.Count; i++)
            {
                var p = official[i];
                if (p.UtcTicks < first || p.UtcTicks > last) continue;
                sb.Append(';').Append(p.UtcTicks).Append(',')
                    .Append(BitConverter.DoubleToInt64Bits(Double.IsNaN(p.Used) ? Double.NaN : p.Used)).Append(',')
                    .Append(BitConverter.DoubleToInt64Bits(Double.IsNaN(p.Reset) ? Double.NaN : p.Reset)).Append(',')
                    .Append(BitConverter.DoubleToInt64Bits(Double.IsNaN(p.ShortReset) ? Double.NaN : p.ShortReset)).Append(',')
                    .Append(BitConverter.DoubleToInt64Bits(Double.IsNaN(p.Balance) ? 0d : p.Balance)).Append(',')
                    .Append(p.NoCredits ? '1' : '0');
            }
            return B64(DigestBlob(sb.ToString()));
        }

        private static string HashCharges(List<Charge> list)
        {
            if (list == null || list.Count == 0) return "-";
            list.Sort((a, b) => {
                int c = a.Start.CompareTo(b.Start);
                if (c != 0) return c;
                c = a.End.CompareTo(b.End);
                if (c != 0) return c;
                c = String.CompareOrdinal(a.Model, b.Model);
                if (c != 0) return c;
                c = a.Tier.CompareTo(b.Tier);
                if (c != 0) return c;
                c = a.Tokens.CompareTo(b.Tokens);
                if (c != 0) return c;
                c = a.Input.CompareTo(b.Input);
                if (c != 0) return c;
                c = a.Cached.CompareTo(b.Cached);
                if (c != 0) return c;
                long ca = BitConverter.DoubleToInt64Bits(Double.IsNaN(a.Cost) ? Double.NaN : a.Cost);
                long cb = BitConverter.DoubleToInt64Bits(Double.IsNaN(b.Cost) ? Double.NaN : b.Cost);
                c = ca.CompareTo(cb);
                if (c != 0) return c;
                return a.LegacyBucket.CompareTo(b.LegacyBucket);
            });
            // Keep one digest per occupied slot. A partially missing member may
            // still supply a correction elsewhere, even at the same total cost.
            const long width = 5 * TimeSpan.TicksPerMinute;
            var result = new System.Text.StringBuilder();
            var sb = new System.Text.StringBuilder();
            for (int i = 0; i < list.Count; i++)
            {
                var r = list[i];
                sb.Append('|').Append(r.Start).Append(',').Append(r.End).Append(',')
                    .Append(r.Model ?? "").Append(',').Append(r.Tier).Append(',').Append(r.Tokens).Append(',')
                    .Append(r.Input).Append(',').Append(r.Cached).Append(',')
                    .Append(BitConverter.DoubleToInt64Bits(Double.IsNaN(r.Cost) ? Double.NaN : r.Cost)).Append(',')
                    .Append(r.LegacyBucket ? '1' : '0');
                if (i + 1 < list.Count && list[i + 1].Start / width == r.Start / width) continue;
                if (result.Length > 0) result.Append(',');
                result.Append(r.Start / width).Append(':').Append(B64(DigestBlob(sb.ToString())));
                sb.Clear();
            }
            return result.ToString();
        }

        // This exception is for dated carry / historical accuracy only. Training
        // and validation always require the exact full contribution.
        private static bool OnlyMissingSlots(string expected, string actual, long first, long last,
            GapDays gaps, GapDays other = null)
        {
            if (expected == actual) return true;
            if (String.IsNullOrEmpty(actual) || String.IsNullOrEmpty(expected) || expected == "-" ||
                (gaps == null && other == null)) return false;
            var missing = new HashSet<string>(expected.Split(','), StringComparer.Ordinal);
            if (actual != "-")
                foreach (var entry in actual.Split(','))
                    if (!missing.Remove(entry)) return false;
            const long width = 5 * TimeSpan.TicksPerMinute;
            foreach (var entry in missing)
            {
                long slot;
                int separator = entry.IndexOf(':');
                if (separator <= 0 || !Int64.TryParse(entry.Substring(0, separator), NumberStyles.None,
                    CultureInfo.InvariantCulture, out slot) || slot < (first + 1) / width || slot > last / width)
                    return false;
                long a = Math.Max(first, slot * width - 1), b = Math.Min(last, (slot + 1) * width - 1);
                if ((gaps == null || !MissingHardUsage(gaps, a, b)) &&
                    (other == null || !MissingHardUsage(other, a, b))) return false;
            }
            return true;
        }

        private static string ComputeMemberChargeHash(List<Charge> rows, string source, long first, long last)
        {
            var matched = new List<Charge>();
            // MergeCharges sorts by start. Only a peer bucket can straddle first.
            int lo=0, hi=rows.Count;
            while (lo<hi)
            {
                int mid=(lo+hi)/2;
                if (rows[mid].Start<=first-5*TimeSpan.TicksPerMinute) lo=mid+1;
                else hi=mid;
            }
            for (;lo<rows.Count && rows[lo].Start<=last;lo++)
                if (rows[lo].End>first && rows[lo].Source==source) matched.Add(rows[lo]);
            return HashCharges(matched);
        }

        private static bool DictEquals<T>(Dictionary<string, T> a, Dictionary<string, T> b)
        {
            if (ReferenceEquals(a, b)) return true;
            if (a == null || b == null || a.Count != b.Count) return false;
            var cmp = EqualityComparer<T>.Default;
            foreach (var kv in a)
            {
                T other;
                if (!b.TryGetValue(kv.Key, out other) || !cmp.Equals(kv.Value, other)) return false;
            }
            return true;
        }

        private static bool SameSampleProof(SampleProof a, SampleProof b)
        {
            if (ReferenceEquals(a, b)) return true;
            if (a == null || b == null) return false;
            return a.Version == b.Version && a.Plan == b.Plan && a.GroupId == b.GroupId && a.OwnerId == b.OwnerId &&
                a.MembershipFrom == b.MembershipFrom && a.PlanChangeAt == b.PlanChangeAt && a.VerifiedAt == b.VerifiedAt &&
                a.OfficialHash == b.OfficialHash &&
                DictEquals(a.MemberCoverage, b.MemberCoverage) && DictEquals(a.MemberHashes, b.MemberHashes);
        }

        private static bool ProofMatchesScope(SampleProof proof, ProofContext ctx, long end, bool forCarry = false)
        {
            if (proof == null || ctx == null || proof.Version != 1 ||
                proof.Plan != ctx.Plan || proof.GroupId != ctx.GroupId || proof.OwnerId != ctx.OwnerId ||
                proof.MembershipFrom != ctx.MembershipFrom || proof.PlanChangeAt != ctx.PlanChangeAt ||
                proof.VerifiedAt <= 0 || String.IsNullOrEmpty(proof.OfficialHash) ||
                proof.MemberCoverage == null || proof.MemberHashes == null ||
                proof.MemberCoverage.Count != proof.MemberHashes.Count ||
                (!forCarry && proof.MemberHashes.Count != ctx.RosterKeys.Length))
                return false;
            long endSec = (end - Epoch.UtcTicks) / TimeSpan.TicksPerSecond;
            foreach (var key in proof.MemberHashes.Keys)
            {
                long cov;
                if (!ctx.MemberCoverage.ContainsKey(key) || !proof.MemberCoverage.TryGetValue(key, out cov) ||
                    cov <= 0 || cov < endSec || String.IsNullOrEmpty(proof.MemberHashes[key]))
                    return false;
            }
            return proof.MemberHashes.ContainsKey(ctx.SelfKey);
        }

        private static bool InitialSlotsSafeForProof(HashSet<string> partialDays, SampleProof proof, long first, long last)
        {
            var gaps = partialDays as GapDays;
            if (gaps == null || gaps.InitialSlotsByMember.Count == 0) return true;
            if (proof == null || proof.MemberCoverage == null) return false;
            const long width = 5 * TimeSpan.TicksPerMinute;
            long s0 = (first + 1) / width, s1 = last / width;
            foreach (var kv in gaps.InitialSlotsByMember)
            {
                long cov;
                if (!proof.MemberCoverage.TryGetValue(kv.Key, out cov) || cov <= 0) return false;
                foreach (long slotIdx in kv.Value)
                {
                    if (slotIdx < s0) continue;
                    // Reject if the initial balance occurred inside [s0, s1] OR
                    // backdated inside the window already attested to by cov.
                    if (slotIdx <= s1) return false;
                    long slotStartSec = (slotIdx * width - Epoch.UtcTicks) / TimeSpan.TicksPerSecond;
                    // We only know the five-minute slot. It must begin strictly
                    // after the attested scan, including its final partial slot.
                    if (slotStartSec <= cov) return false;
                }
            }
            return true;
        }

        private static bool AllMemberHashesMatch(List<Charge> rows, ProofContext ctx, SampleProof proof, long first, long last)
        {
            if (proof == null || ctx == null || proof.MemberHashes == null) return false;
            for (int i = 0; i < ctx.RosterKeys.Length; i++)
            {
                string key = ctx.RosterKeys[i];
                string expected;
                if (!proof.MemberHashes.TryGetValue(key, out expected)) return false;
                string actual = ComputeMemberChargeHash(rows, key == ctx.SelfKey ? null : key, first, last);
                if (actual != expected) return false;
            }
            return true;
        }

        private static SampleProof MintOrReuseProof(MeterDay d, ProofContext ctx, List<LocalUsage.WeeklyLogSample> official,
            List<Charge> rows, bool weeklyOnly, List<MeterDay> priorPool)
        {
            if (d == null || ctx == null || d.Last <= d.First || d.Points <= 0 || d.Cost <= 0) return null;
            long endSec = (d.Last - Epoch.UtcTicks) / TimeSpan.TicksPerSecond;
            for (int i = 0; i < ctx.RosterKeys.Length; i++)
                if (ctx.MemberCoverage[ctx.RosterKeys[i]] < endSec) return null;
            var officialHash = ComputeOfficialHash(official, d.Reset, d.First, d.Last, weeklyOnly);
            if (String.IsNullOrEmpty(officialHash)) return null;
            var memberHashes = new Dictionary<string, string>(StringComparer.Ordinal);
            for (int i = 0; i < ctx.RosterKeys.Length; i++)
            {
                string key = ctx.RosterKeys[i];
                memberHashes[key] = ComputeMemberChargeHash(rows, key == ctx.SelfKey ? null : key, d.First, d.Last);
            }
            if (priorPool != null)
            {
                for (int i = 0; i < priorPool.Count; i++)
                {
                    var old = priorPool[i];
                    if (old == null || old.Proof == null) continue;
                    if (old.Day != d.Day || old.Model != d.Model || old.First != d.First || old.Last != d.Last ||
                        Math.Abs(old.Reset - d.Reset) > 1 || old.Points != d.Points ||
                        Math.Abs(old.LowerCost - d.LowerCost) >= 1e-9 || Math.Abs(old.UpperCost - d.UpperCost) >= 1e-9 ||
                        Math.Abs(old.EffectivePoints - d.EffectivePoints) >= 1e-9 || Math.Abs(old.EffectiveCost - d.EffectiveCost) >= 1e-9)
                        continue;
                    if (ProofMatchesScope(old.Proof, ctx, d.Last) &&
                        old.Proof.OfficialHash == officialHash &&
                        DictEquals(old.Proof.MemberHashes, memberHashes))
                        return old.Proof.Copy();
                }
            }
            return new SampleProof {
                Version = 1, Plan = ctx.Plan, GroupId = ctx.GroupId, OwnerId = ctx.OwnerId,
                MembershipFrom = ctx.MembershipFrom, PlanChangeAt = ctx.PlanChangeAt, VerifiedAt = ctx.VerifiedAt,
                MemberCoverage = new Dictionary<string, long>(ctx.MemberCoverage, StringComparer.Ordinal),
                MemberHashes = memberHashes,
                OfficialHash = officialHash
            };
        }

        private static bool VerifySampleProof(MeterDay d, ProofContext ctx, ClosedPeriod period, bool weeklyOnly,
            HashSet<string> livePartial, long end, Predicate<long> owns, out bool dataChanged)
        {
            dataChanged = false;
            if (d == null || d.Proof == null || ctx == null || period == null) return false;
            if (owns != null && (!owns(d.First) || !owns(end))) return false;
            if (end < ctx.MembershipFrom) return false;
            if (!ProofMatchesScope(d.Proof, ctx, end)) return false;
            var official = period.Trial.Official;
            if (official == null || official.Count == 0 ||
                official[0].UtcTicks > d.First || official[official.Count - 1].UtcTicks < end ||
                period.Trial.Through < end)
                return false;
            if (InvalidFrozenInterval(d, period, weeklyOnly, true)) { dataChanged = true; return false; }
            if (ComputeOfficialHash(official, d.Reset, d.First, end, weeklyOnly) != d.Proof.OfficialHash) { dataChanged = true; return false; }
            if (!AllMemberHashesMatch(period.Rows, ctx, d.Proof, d.First, end)) { dataChanged = true; return false; }
            if (!InitialSlotsSafeForProof(livePartial, d.Proof, d.First, end)) return false;
            if (period.Partial != livePartial && !InitialSlotsSafeForProof(period.Partial, d.Proof, d.First, end)) return false;
            return true;
        }

        private static bool HasSameMeterInterval(List<MeterDay> list, MeterDay candidate)
        {
            for (int i = 0; i < list.Count; i++)
            {
                var item = list[i];
                if (item.Day == candidate.Day && item.Model == candidate.Model &&
                    item.First == candidate.First && item.Last == candidate.Last &&
                    Math.Abs(item.Reset - candidate.Reset) <= 1)
                    return true;
            }
            return false;
        }

        private static void AddObservations(Trial trial,List<LocalUsage.WeeklyLogSample> samples,LocalUsage.Billing billing,
            List<Charge> rows,HashSet<string> partialDays,long reset,long cycleStart,bool plus,int today,bool recovered,
            List<Forecast> forecasts,List<MeterDay> retained,List<MeterDay> holdouts,
            List<MeterDay> migratedDays,List<MeterDay> migratedHoldouts,Dictionary<string,int> rejected,
            ProofContext proofCtx = null, List<MeterDay> priorDays = null, List<MeterDay> priorHoldouts = null)
        {
            var cut=CutSlots(rows);
            bool weeklyOnly=!plus && !samples.Any(p=>p.ShortReset!=0);
            var fresh=DailyWork(trial,samples,billing,rows,partialDays,reset,weeklyOnly,today,cut,migratedDays,rejected:rejected);
            foreach (var d in fresh)
            {
                if (HasSameMeterInterval(retained, d)) continue;
                d.Start=cycleStart; d.Recovered=recovered;
                if (proofCtx!=null && trial.Complete)
                    d.Proof=MintOrReuseProof(d,proofCtx,trial.Official,rows,weeklyOnly,priorDays);
                retained.Add(d);
            }
            // A closed period may start at its first surviving reading, after the
            // original pin. Never score across a mid-cycle reset with the same deadline.
            var paired=forecasts.Where(f=>f.Day<=today && (recovered ?
                Math.Abs(f.Reset-reset)<=1 && f.At>=trial.Official.First().UtcTicks && f.At<trial.Through :
                SameCycle(f,cycleStart,reset))).ToList();
            // Most models share one save time per date. Only split the
            // pass when a model joined later, e.g. after a feed retry.
            var batches=paired.GroupBy(f=>f.Day).SelectMany(day=>day.GroupBy(f=>f.At)
                .Select((pins,index)=>new {index,day=day.Key,pins})).GroupBy(item=>item.index);
            foreach (var batch in batches)
            {
                var pins=batch.ToDictionary(item=>item.day,item=>item.pins);
                var after=pins.ToDictionary(pair=>pair.Key,pair=>pair.Value.Key);
                foreach (var d in DailyWork(trial,samples,billing,rows,partialDays,reset,weeklyOnly,today,cut,migratedHoldouts,after))
                {
                    var pin=pins[d.Day].FirstOrDefault(f=>f.Model==d.Model);
                    if (pin==null || HasSameMeterInterval(holdouts, d)) continue;
                    d.Start=pin.Start==0 ? cycleStart : pin.Start;
                    if (proofCtx!=null && trial.Complete)
                        d.Proof=MintOrReuseProof(d,proofCtx,trial.Official,rows,weeklyOnly,priorHoldouts);
                    holdouts.Add(d);
                }
            }
        }

        private static Map RollingReference(string dir, Map original, HashSet<string> suspect, DateTimeOffset start,
            DateTimeOffset now, DateTimeOffset from, long reset, Trial trial, List<LocalUsage.WeeklyLogSample> samples,
            LocalUsage.Billing billing, List<Charge> rows, HashSet<string> partialDays, List<ClosedPeriod> periods, bool multiplePlans,
            PeerView view = null, long planChangeAt = 0, Map[] peers = null, Predicate<long> planOwns = null)
        {
            var legacyPath=Path.Combine(dir,"rolling-legacy-v1.json");
            var path=Str(original,"referenceKind")=="legacy20x" && Field(original,"provisional")==null ?
                legacyPath : Path.Combine(dir,"rolling-v1.json");
            var zone=TimeZoneInfo.Local.Id;
            if (bookPath!=path || book==null || book.Zone!=zone)
            {
                var stored=File.Exists(path)?Json.Deserialize<RollingBook>(File.ReadAllText(path,Utf8)):null;
                book=stored!=null && stored.Zone==zone ? stored : new RollingBook { Zone=zone };
                // Earlier ledgers only accepted exact intervals.
                foreach (var d in book.Days.Concat(book.Holdouts).Concat(book.SuspendedDays).Concat(book.SuspendedHoldouts)
                    .Where(d=>d.EffectivePoints==0))
                {
                    d.EffectivePoints=d.Points;
                    d.LowerCost=d.UpperCost=d.EffectiveCost=d.Cost;
                }
                bookPath=path;
            }
            long cycleStart=from.ToUnixTimeSeconds();
            bool currentCycle=trial!=null && now.ToUnixTimeSeconds()<reset;
            int today=CalendarDay(now.UtcTicks);
            // Midnight cannot validate a suspended price or invalidate a recovery.
            // Carry the decision with its forecast until a complete scan replaces it.
            int quoteDay=book.QuoteDay;
            var quotes=Math.Abs(book.CycleStart-cycleStart)<=1 && Math.Abs(book.CycleReset-reset)<=1
                ? book.QuoteOverrides : new Dictionary<string,bool>();
            RollingBook revised=null;
            if (!PanelReader && currentCycle && trial.Complete && trial.Official.Count>0)
            {
                var latest=trial.Official.Last();
                if (!book.Forecasts.Any(p=>p.At>now.UtcTicks))
                {
                    var forecasts=book.Forecasts.Where(f=>f.Day>=today-28).ToList();
                    // When a complete historical scan is available it supersedes both
                    // imported and previously live observations, including withdrawals.
                    bool plus=Str(original,"selectedPlan")=="plus";
                    if (partialDays==null) partialDays=new HashSet<string>();
                    var suspendedDays=new List<MeterDay>();
                    var suspendedHoldouts=new List<MeterDay>();
                    var live=new ClosedPeriod { Trial=trial, Samples=samples, Billing=billing, Rows=rows, Partial=partialDays, Reset=reset };
                    var scans=(periods ?? new List<ClosedPeriod>()).Concat(new[]{live})
                        .Select(p=>new { Period=p, First=p.Trial.Official.First().UtcTicks, Last=p.Trial.Official.Last().UtcTicks,
                            WeeklyOnly=!plus && !p.Samples.Any(s=>s.ShortReset!=0) }).ToList();
                    var proofCtx = BuildProofContext(Str(original, "selectedPlan"), view?.ConfigData,
                        peers ?? view?.Members, trial.MembershipFrom, planChangeAt, now);
                    var priorDaysPool = book.Days.Concat(book.SuspendedDays).ToList();
                    var priorHoldoutsPool = book.Holdouts.Concat(book.SuspendedHoldouts).ToList();
                    Func<List<MeterDay>,List<MeterDay>,List<MeterDay>,List<MeterDay>> previous=(accepted,blocked,suspended)=>{
                        var active=new List<MeterDay>();
                        for (int i=0;i<accepted.Count+blocked.Count;i++)
                        {
                            bool veto=i>=accepted.Count;
                            var d=veto ? blocked[i-accepted.Count] : accepted[i];
                            if (d.Day<today-28) continue;
                            long end=d.Last==0 ? d.First : d.Last;
                            // An unchanged closed scan must preserve its veto too.
                            // Local gaps in that period need not appear in the live scan.
                            bool hardLive=MissingHardUsage(partialDays,d.First,end);
                            bool missing=hardLive || MissingUsage(partialDays,d.First,end);
                            if (periods==null && end<from.UtcTicks-TimeSpan.TicksPerSecond)
                            {
                                if (!veto && missing && !hardLive &&
                                    ProofMatchesScope(d.Proof, proofCtx, end) &&
                                    (trial.Owns == null || (trial.Owns(d.First) && trial.Owns(end))) &&
                                    InitialSlotsSafeForProof(partialDays, d.Proof, d.First, end))
                                {
                                    active.Add(d.Reviewed(null));
                                }
                                else if (veto) suspended.Add(d);
                                else if (missing) suspended.Add(d.Reviewed(hardLive ? "hard-gap" : "proof-unverified",d.CoverageOnly));
                                else active.Add(d);
                                continue;
                            }
                            // A closed week can span a missing day or endpoint.
                            // Rebuilding a run needs both official readings. A
                            // frozen prior roster uses InvalidFrozenInterval's
                            // own plateau and reinstatement checks below.
                            bool rebuild = end>=trial.MembershipFrom;
                            var scan=scans.FirstOrDefault(p=>Math.Abs(p.Period.Reset-d.Reset)<=1 &&
                                p.First<=end && p.Last>=d.First && (!rebuild ||
                                d.First<=end && p.First<=d.First && p.Last>=end &&
                                p.Period.Trial.Official[FirstReadingAtOrAfter(p.Period.Trial.Official,d.First)].UtcTicks==d.First &&
                                p.Period.Trial.Official[FirstReadingAtOrAfter(p.Period.Trial.Official,end)].UtcTicks==end));
                            bool hardScan=scan!=null && scan.Period!=live && MissingHardUsage(scan.Period.Partial,d.First,end);
                            bool anyScan=hardScan || scan!=null && scan.Period!=live && MissingUsage(scan.Period.Partial,d.First,end);
                            bool hardMissing=hardLive || hardScan;
                            if (!hardMissing && scan!=null && scan.Period.Trial.Unexplained(d.First,end))
                            {
                                suspended.Add(d.Reviewed("unattributed"));
                                continue;
                            }
                            // Missing coverage disqualifies unproven intervals for training.
                            // Independently proven intervals survive unrelated pure initial
                            // balances only when scope, roster, official readings and member
                            // contributions all re-verify cleanly without hard gaps.
                            // A missing official segment cannot be reconstructed by DailyWork.
                            // Keep its original proof for a later recheck, without allowing
                            // the absent measurements to qualify for training, scoring or carry.
                            if (scan==null || missing || anyScan)
                            {
                                bool dataChanged = false;
                                if (!hardMissing && scan != null &&
                                    VerifySampleProof(d, proofCtx, scan.Period, scan.WeeklyOnly, partialDays, end, trial.Owns, out dataChanged))
                                {
                                    active.Add(d.Reviewed(null));
                                    continue;
                                }
                                bool coverageOnly = !dataChanged && scan!=null && scan.First<=d.First && scan.Last>=end &&
                                    scan.Period.Trial.Through>=end && !InvalidFrozenInterval(d,scan.Period,scan.WeeklyOnly,true);
                                // Missing peer identity/coverage cannot certify a new
                                // sample. It also cannot by itself revoke a dated local fit.
                                if (coverageOnly && d.Proof != null && (proofCtx != null || d.Proof.GroupId != null))
                                {
                                    coverageOnly = ProofMatchesScope(d.Proof, proofCtx, end, forCarry:true) &&
                                        ComputeOfficialHash(scan.Period.Trial.Official, d.Reset, d.First, end, scan.WeeklyOnly) == d.Proof.OfficialHash;
                                    if (coverageOnly)
                                    {
                                        var liveGapObj = partialDays as GapDays;
                                        var scanGapObj = scan.Period.Partial as GapDays;
                                        var rosterPeers = peers ?? view?.Members ?? new Map[0];
                                        for (int k = 0; k < proofCtx.RosterKeys.Length; k++)
                                        {
                                            string mk = proofCtx.RosterKeys[k];
                                            bool local = mk == proofCtx.SelfKey;
                                            var actual = ComputeMemberChargeHash(scan.Period.Rows, local ? null : mk, d.First, end);
                                            // A coverage-only report from another device can
                                            // suspend the sample but must not redate the price.
                                            // Any newly reported usage still invalidates carry.
                                            string expected;
                                            if (!d.Proof.MemberHashes.TryGetValue(mk, out expected)) expected = "-";
                                            if (actual == expected) continue;
                                            var memberGaps = local ? liveGapObj?.LocalHard : new GapDays();
                                            if (!local)
                                            {
                                                var mp = rosterPeers.FirstOrDefault(p => PeerKey(Str(p, "memberId")) == mk);
                                                if (mp != null) AddCalibrationGapsForMember(mp, memberGaps, mk);
                                            }
                                            if (!OnlyMissingSlots(expected, actual, d.First, end, memberGaps, local ? scanGapObj?.LocalHard : null))
                                            { coverageOnly = false; break; }
                                        }
                                    }
                                }
                                string reason = hardMissing ? "hard-gap" : scan==null ? "official-missing" :
                                    dataChanged ? "evidence-changed" : d.Proof==null ? "proof-missing" : "proof-unverified";
                                suspended.Add(d.Reviewed(reason,coverageOnly));
                                continue;
                            }
                            if (rebuild) continue;
                            var period=scan.Period;
                            var ownsPlan = period==live ? planOwns : period.Trial.Owns;
                            if (scan.First>d.First || scan.Last<end ||
                                ownsPlan!=null && (!ownsPlan(d.First) || !ownsPlan(end)) ||
                                InvalidFrozenInterval(d,period,scan.WeeklyOnly,veto)) veto=true;
                            else if (period.Trial.Through>=end) veto=false;
                            (veto ? suspended : active).Add(d.Reviewed(veto ? "frozen-unverified" : null));
                        }
                        return active;
                    };
                    var retained=previous(book.Days,book.SuspendedDays,suspendedDays);
                    var holdouts=previous(book.Holdouts,book.SuspendedHoldouts,suspendedHoldouts);
                    Func<List<MeterDay>,List<MeterDay>,List<MeterDay>> migrate=(archive,current)=>
                        (archive.Count>0 ? archive : current).Where(d=>multiplePlans && d.Day>=today-28 &&
                            d.Last>d.First && d.Last<trial.KnownFrom).ToList();
                    var migratedDays=migrate(book.MigratedDays,book.Days.Concat(book.SuspendedDays).ToList());
                    var migratedHoldouts=migrate(book.MigratedHoldouts,book.Holdouts.Concat(book.SuspendedHoldouts).ToList());
                    var closed=periods==null ? book.ClosedRejections : new Dictionary<string,int>();
                    if (periods!=null) foreach (var p in periods)
                    {
                        p.Trial.MembershipFrom=trial.MembershipFrom;
                        // A live day used the weekly boundary, while a closed period
                        // starts at its first surviving reading. Give frozen training
                        // rows the same identity only inside this exact reset segment.
                        // Backfill can move that reading earlier, damage can move
                        // it later. Holdouts keep their original forecast's start.
                        long first=p.Trial.Official.First().UtcTicks, last=p.Trial.Official.Last().UtcTicks;
                        long periodStart=(first-Epoch.UtcTicks)/TimeSpan.TicksPerSecond;
                        for (int i=0;i<retained.Count;i++)
                        {
                            var d=retained[i];
                            if (d.First<first || d.Last>last || d.Last<=d.First ||
                                d.Start<=0 || Math.Abs(d.Start-periodStart)<=1 || Math.Abs(d.Reset-p.Reset)>1) continue;
                            retained[i]=d.Copy();
                            retained[i].Start=periodStart;
                        }
                        AddObservations(p.Trial,p.Samples,p.Billing,p.Rows,p.Partial,p.Reset,periodStart,
                            plus,today,true,forecasts,retained,holdouts,migratedDays,migratedHoldouts,closed,
                            proofCtx,priorDaysPool,priorHoldoutsPool);
                    }
                    var rejected=new Dictionary<string,int>(closed);
                    AddObservations(trial,samples,billing,rows,partialDays,reset,
                        cycleStart,plus,today,false,forecasts,retained,holdouts,migratedDays,migratedHoldouts,rejected,
                        proofCtx,priorDaysPool,priorHoldoutsPool);
                    // Preserve frozen evidence for reinstatement after the missing
                    // interval is verified again, but keep it out of every fit.
                    foreach (var d in IncompleteSteps(retained))
                    {
                        retained.Remove(d);
                        suspendedDays.Add(d.Reviewed("small"));
                    }
                    // Temporary catalog prices are display-only. Keep using this plan's own history.
                    var rates=Field(original,"provisional")!=null ? new Map() : Field(original,"apiModels") as Map ?? new Map();
                    // Freeze during a cap. Completed pre-cap observations can still
                    // be recovered on first install and used in a later cycle.
                    if (latest.Used<100 && latest.ShortReset<=0 && !billing.Conflicts.Contains(latest.UtcTicks) &&
                        !billing.OverlapsPaid(latest.UtcTicks,now.UtcTicks) && !billing.ReportedPaid(latest.UtcTicks,now.UtcTicks) &&
                        !samples.Any(s=>s.UtcTicks>=latest.UtcTicks && (s.Used>=100 || s.ShortReset>now.ToUnixTimeSeconds())))
                    {
                        // Provisional observations cannot train or score a same-day pin.
                        Func<MeterDay,bool> eligible=d=>d.Day<today &&
                            (Math.Abs(d.Reset-reset)>1 || Math.Abs(d.Start-cycleStart)<=1);
                        var training=CombineDayParts(retained.Where(eligible)).ToList();
                        var validation=CombineDayParts(holdouts.Where(eligible)).ToList();
                        quoteDay=today;
                        quotes=new Dictionary<string,bool>();
                        // A complete rescan can withdraw every sample for a model
                        // with no API quote. Supersede yesterday's fit with an empty
                        // forecast instead of silently carrying it into another day.
                        var previousFits=forecasts.Where(f=>f.Day<today && SameCycle(f,cycleStart,reset))
                            .GroupBy(f=>f.Model).Select(g=>g.Last()).Where(f=>f.Days>0).ToDictionary(f=>f.Model);
                        foreach (var name in training.Select(d=>d.Model).Concat(rates.Keys).Concat(previousFits.Keys).Distinct())
                        {
                            var existing=forecasts.FirstOrDefault(f=>f.Day==today && SameCycle(f,cycleStart,reset) && f.Model==name);
                            if (existing!=null && existing.Weekly>0 && existing.Days>0) continue;
                            var days=training.Where(d=>d.Model==name)
                                .GroupBy(d=>d.Day).Select(g=>g.OrderByDescending(d=>d.EffectivePoints).First()).ToList();
                            double dial;
                            if (suspect.Contains(name) || !NumberValue(rates,name,out dial) || dial>=1e9) dial=0;
                            var candidate=Predict(name,days,validation,today,cycleStart,reset,now.UtcTicks,dial);
                            // A blind rescan is not a new price. Leave the last actual
                            // pin in place (including its date), never score a copy.
                            // A real withdrawal, rejected fit or reset breaks the chain.
                            Forecast prior;
                            if (candidate.Recent==0 && candidate.History==0 && (dial==0 || candidate.Weekly>0) &&
                                !suspect.Contains(name) && previousFits.TryGetValue(name,out prior) && prior.Weekly>0 &&
                                prior.At>trial.MembershipFrom && (trial.Owns==null || trial.Owns(prior.At)) &&
                                (existing==null || existing.Recent==0 && existing.History==0 && existing.Weekly>0))
                            {
                                var lost=suspendedDays.Where(d=>d.Model==name && eligible(d) && d.Day<prior.Day).ToList();
                                // Partial recovery can restore a day before there is
                                // enough evidence to fit. Never count a split day twice.
                                if (lost.Count>0 && lost.All(d=>d.CoverageOnly) &&
                                    lost.Concat(days.Where(d=>d.Day<prior.Day)).Select(d=>d.Day).Distinct().Count()>=prior.Days)
                                {
                                    // v3.7.2 may already have written today's external-only fallback.
                                    if (existing!=null)
                                    {
                                        forecasts.Remove(existing);
                                        holdouts.RemoveAll(d=>d.Day==today && d.Model==name && SameCycle(existing,d.Start,d.Reset));
                                        suspendedHoldouts.RemoveAll(d=>d.Day==today && d.Model==name && SameCycle(existing,d.Start,d.Reset));
                                    }
                                    continue;
                                }
                            }
                            if (existing!=null)
                            {
                                if (existing.Recent==0 && existing.History==0 && candidate.Recent==0 && candidate.History==0)
                                {
                                    if (dial>0 && ((candidate.Weekly>0)!=(existing.Weekly>0) || existing.Dial==0))
                                        quotes[name]=candidate.Weekly>0;
                                    continue;
                                }
                                // A rejected fit can recover on new evidence. Repeated
                                // rejections must never move the original timestamp.
                                if (candidate.Recent==0 && candidate.History==0) continue;
                                if (candidate.Weekly<=0 && (existing.Recent>0 || existing.History>0)) continue;
                                forecasts.Remove(existing);
                                holdouts.RemoveAll(d=>d.Day==today && d.Model==name && SameCycle(existing,d.Start,d.Reset));
                                suspendedHoldouts.RemoveAll(d=>d.Day==today && d.Model==name && SameCycle(existing,d.Start,d.Reset));
                            }
                            forecasts.Add(candidate);
                        }
                    }
                    // Rebuild the active cycle from the latest complete snapshot.
                    // Late arrivals change future fits, never a saved forecast.
                    string date=now.LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                    var nextAccuracy=BuildAccuracySnapshot(holdouts,forecasts,today,date,now.UtcTicks,cycleStart,reset,
                        trial.MembershipFrom,planChangeAt,view);
                    if (AccuracyScopeMatches(book.LastAccuracy,view?.ConfigData,view?.Members ?? new Map[0],now,
                        cycleStart,reset,trial.MembershipFrom,planChangeAt) &&
                        (SameAccuracySnapshot(book.LastAccuracy,nextAccuracy) || nextAccuracy==null &&
                        CanRetainAccuracySnapshot(book.LastAccuracy,forecasts,holdouts,suspendedHoldouts,periods,live,partialDays,trial)))
                        nextAccuracy=book.LastAccuracy;
                    var scope=CoverageScope(view?.ConfigData,view?.Members ?? new Map[0],trial.MembershipFrom,planChangeAt,cycleStart,reset);
                    if (book.CoverageScope!=scope || book.ComparedOn!=date || book.LastAccuracy!=nextAccuracy || !book.Rejections.SequenceEqual(rejected) || !book.ClosedRejections.SequenceEqual(closed) || !book.MigratedDays.SequenceEqual(migratedDays) ||
                        !book.SuspendedDays.SequenceEqual(suspendedDays,MeterComparer.Instance) ||
                        !book.SuspendedHoldouts.SequenceEqual(suspendedHoldouts,MeterComparer.Instance) ||
                        !book.MigratedHoldouts.SequenceEqual(migratedHoldouts) || !book.Holdouts.SequenceEqual(holdouts,MeterComparer.Instance) ||
                        book.Forecasts.Count!=forecasts.Count || (forecasts.Count>0 && forecasts.Last()!=book.Forecasts.Last()) ||
                        !book.Days.SequenceEqual(retained,MeterComparer.Instance))
                    {
                        revised=new RollingBook { Zone=zone, CoverageScope=scope,
                            Rejections=rejected, ClosedRejections=closed, MigratedDays=migratedDays, MigratedHoldouts=migratedHoldouts,
                            SuspendedDays=suspendedDays, SuspendedHoldouts=suspendedHoldouts, LastAccuracy=nextAccuracy,
                            Days=retained, Forecasts=forecasts, Holdouts=holdouts, ComparedOn=date, Prior=book.Prior };
                        revised.Comparison=CompareWindows(revised,today);
                    }
                    var current=(revised ?? book).CopyForDiagnosis();
                    current.QuoteDay=quoteDay;
                    current.QuoteOverrides=quotes;
                    var reference=RollingSelection(current,original,suspect,now,cycleStart,reset,today);
                    var study=MeasureTokens(book.TokenExperiment,periods,live,cycleStart,now,plus,reference);
                    if (revised!=null || Json.Serialize(study)!=Json.Serialize(book.TokenExperiment))
                    {
                        if (revised==null) revised=book.CopyForDiagnosis();
                        revised.TokenExperiment=study;
                    }
                }
            }
            // Even without enough synchronized data to train, RollingSelection
            // already uses the new cycle and suspension state. Keep Doctor aligned.
            if (revised!=null || !PanelReader && currentCycle && (Math.Abs(book.CycleStart-cycleStart)>1 ||
                Math.Abs(book.CycleReset-reset)>1 || !suspect.SetEquals(book.Suspect) ||
                !book.QuoteOverrides.SequenceEqual(quotes)))
            {
                if (revised==null)
                {
                    // A measurement starts at its first usable reading, which can be
                    // later than the cycle start. Rebind the preview, keep the evidence.
                    revised=book.CopyForDiagnosis();
                    if (Math.Abs(book.CycleStart-cycleStart)>1 || Math.Abs(book.CycleReset-reset)>1)
                        revised.CoverageScope=null;
                }
                if (revised.LastAccuracy!=null && (Math.Abs(revised.LastAccuracy.CycleStart-cycleStart)>1 ||
                    Math.Abs(revised.LastAccuracy.CycleReset-reset)>1)) revised.LastAccuracy=null;
                revised.CycleStart=cycleStart;
                revised.CycleReset=reset;
                revised.Suspect=suspect.ToArray();
                revised.QuoteDay=quotes.Count==0 ? 0 : quoteDay;
                revised.QuoteOverrides=quotes;
                WriteCalibration(path,revised);
                book=revised;
            }
            var previousQuote=Field(original,"previousQuote") as Map;
            if (previousQuote!=null && Field(previousQuote,"provisional")==null && book.Prior==null)
            {
                var archived=File.Exists(legacyPath)?Json.Deserialize<RollingBook>(File.ReadAllText(legacyPath,Utf8)):null;
                book.Prior=archived!=null && archived.Zone==zone ? archived : new RollingBook();
            }
            return RollingSelection(book,original,suspect,start,cycleStart,reset,currentCycle ? today : -1);
        }

        private sealed class MeterComparer : IEqualityComparer<MeterDay>
        {
            public static readonly MeterComparer Instance=new MeterComparer();
            public bool Equals(MeterDay a,MeterDay b)
            {
                // A later idle reading with unchanged points and cost does not
                // invalidate the earlier measured endpoint or require a disk write,
                // unless its verification proof changed.
                return a.PauseReason==b.PauseReason && a.Recovered==b.Recovered && a.CoverageOnly==b.CoverageOnly && a.Day==b.Day && a.Model==b.Model && a.First==b.First &&
                    ((a.Proof==null && b.Proof==null) || a.Last==b.Last) &&
                    Math.Abs(a.Start-b.Start)<=1 && Math.Abs(a.Reset-b.Reset)<=1 &&
                    a.Points==b.Points && Math.Abs(a.LowerCost-b.LowerCost)<1e-9 && Math.Abs(a.UpperCost-b.UpperCost)<1e-9 &&
                    Math.Abs(a.EffectivePoints-b.EffectivePoints)<1e-9 && Math.Abs(a.EffectiveCost-b.EffectiveCost)<1e-9 &&
                    SameSampleProof(a.Proof,b.Proof);
            }
            public int GetHashCode(MeterDay d) { return d.Day; }
        }

        private static Map RollingSelection(RollingBook ledger, Map original, HashSet<string> suspect, DateTimeOffset when, long cycleStart, long reset, int? liveDay=null)
        {
            int day=CalendarDay(when.UtcTicks);
            var previous=Field(original,"previousQuote") as Map;
            if (previous!=null && day<Count(original["quoteDay"]))
            {
                original=previous;
                if (Field(previous,"provisional")==null) ledger=ledger.Prior;
                suspect=new HashSet<string>(ArrayField(previous,"suspect").Cast<string>());
            }
            var api=new Map(Field(original,"apiModels") as Map ?? new Map());
            var details=new Map();
            var blocked=new HashSet<string>(suspect);
            foreach (var f in ledger.Forecasts.Where(f=>SameCycle(f,cycleStart,reset) && f.Day<=day)
                .GroupBy(f=>f.Model).Select(g=>g.Last()))
            {
                bool allowed;
                if (f.Day==ledger.QuoteDay && day==(liveDay ?? CalendarDay(DateTime.UtcNow.Ticks)) &&
                    ledger.QuoteOverrides.TryGetValue(f.Model,out allowed))
                {
                    if (!allowed) blocked.Add(f.Model);
                    continue;
                }
                if (!(f.Weekly>0))
                {
                    if (f.Dial>0 || f.Recent>0 || f.History>0) blocked.Add(f.Model);
                    continue;
                }
                if (f.Days==0) continue;
                api[f.Model]=f.Weekly;
                details[f.Model]=new Map {
                    ["weekly"]=f.Weekly, ["days"]=f.Days, ["points"]=f.Points,
                    ["asOf"]=new DateTime(f.Day*TimeSpan.TicksPerDay).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture),
                    ["weights"]=new Map { ["recent"]=f.RecentWeight, ["history"]=f.HistoryWeight, ["modeldial"]=f.DialWeight }
                };
                if (f.Day<day) ((Map)details[f.Model])["carried"]=true;
            }
            var result=new Map(original) {
                ["apiModels"]=api, ["rollingEvidence"]=details, ["calibrated"]=details.Keys.ToArray(),
                ["suspect"]=blocked.ToArray(), ["basis"]=details.Count>0?"account":"cycle"
            };
            if (details.Count>0 && Str(result,"status")=="unavailable") result["status"]="ok";
            return result;
        }
    }
}
