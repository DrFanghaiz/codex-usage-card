using System;
using System.Collections.Generic;
using System.Linq;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class UsageSync
    {
        // Local shadow experiment. Rates are tokens per percentage point, never dollars.
        private sealed class TokenRun
        {
            public long First, Last, Tokens, Reset;
            public string Model;
            public int Tier;
            public double Points, Cost;
        }
        private sealed class TokenPin
        {
            public string Model;
            public int Tier;
            public long At, Reset, Start;
            public double PerPoint, ApiWeekly;
        }
        private sealed class TokenStudy
        {
            public List<TokenRun> Runs = new List<TokenRun>();
            public List<TokenPin> Pins = new List<TokenPin>();
            public List<Map> Rates = new List<Map>();
            public int Pairs;
            public double TokenMAE, ApiMAE;
        }

        // Reuse the already merged account stream. A cut through a peer's five-minute
        // bucket cannot be an endpoint. Keep flat steps inside the run, including
        // their tokens. A cap, missing slot or contradictory sample breaks the run.
        private static IEnumerable<TokenRun> TokenRuns(ClosedPeriod period, bool plus, long floor)
        {
            var trial=period.Trial;
            if (!trial.Complete || period.Rows==null) yield break;
            var billing=period.Billing;
            var rows=period.Rows;
            var cut=CutSlots(rows);
            bool weeklyOnly=!plus && !period.Samples.Any(s=>s.ShortReset!=0);
            var anchor=-1;
            int cursor=0, sample=0, gap=0;
            TokenRun run=null;
            for (int i=0;i<trial.Official.Count;i++)
            {
                var z=trial.Official[i];
                long end=z.UtcTicks;
                if (end>trial.Through) break;
                bool valid=end>=floor && end>=trial.MembershipFrom && (trial.Owns==null || trial.Owns(end)) &&
                    z.Used>=0 && z.Used<100 && Math.Abs(z.Reset-period.Reset)<=1 &&
                    !ConflictingReading(z,billing,period.Reset,trial.Official);
                long before=i==0 ? end : trial.Official[i-1].UtcTicks;
                bool broken=!valid || i==0 || !ContinuesRun(trial.Official[i-1],z,period.Reset);
                while (gap<billing.SegmentStarts.Count && billing.SegmentStarts[gap]<=end)
                    if (billing.SegmentStarts[gap++]>before) broken=true;
                while (sample<period.Samples.Count && period.Samples[sample].UtcTicks<=end)
                {
                    var p=period.Samples[sample++];
                    if (p.UtcTicks>before && ConflictingReading(p,billing,period.Reset,trial.Official)) broken=true;
                }
                if (!broken && (MissingUsage(period.Partial,before,end) || trial.Unexplained(before,end) ||
                    !weeklyOnly && billing.Phase(before+1,end)!=0 ||
                    billing.OverlapsPaid(before+1,end) || billing.ReportedPaid(before+1,end))) broken=true;
                if (broken)
                {
                    if (run!=null && run.Points>=2) yield return run;
                    run=null;
                    anchor=-1;
                }
                if (!valid || cut.Contains(end/(300*TimeSpan.TicksPerSecond))) continue;
                if (anchor<0) { anchor=i; continue; }
                var a=trial.Official[anchor];
                anchor=i;
                while (cursor<rows.Count && rows[cursor].End<=a.UtcTicks) cursor++;
                TokenRun step=null;
                bool usable=true;
                while (cursor<rows.Count && rows[cursor].Start<=end)
                {
                    var r=rows[cursor++];
                    if (r.Start<=a.UtcTicks || r.End>end || !(r.Cost>=0) || r.LegacyBucket ||
                        r.Tokens<=0 || (step!=null && (step.Model!=r.Model || step.Tier!=r.Tier)))
                    { usable=false; continue; }
                    if (step==null) step=new TokenRun { Model=r.Model,Tier=(int)r.Tier,First=a.UtcTicks,Reset=period.Reset };
                    step.Tokens+=r.Tokens;
                    step.Cost+=r.Cost;
                }
                double delta=z.Used-a.Used;
                if (step==null && delta>0) usable=false;
                if (!usable || run!=null && step!=null && (run.Model!=step.Model || run.Tier!=step.Tier))
                {
                    if (run!=null && run.Points>=2) yield return run;
                    run=null;
                    if (!usable) continue;
                }
                if (run==null) run=step;
                else if (step!=null) { run.Tokens+=step.Tokens; run.Cost+=step.Cost; }
                if (run==null) continue;
                if (step!=null || delta>0) run.Last=end;
                run.Points+=delta;
                if (run.Points>=20) { yield return run; run=null; }
            }
            if (run!=null && run.Points>=2) yield return run;
        }

        private static TokenStudy MeasureTokens(TokenStudy prior, List<ClosedPeriod> closed, ClosedPeriod live,
            long cycleStart, DateTimeOffset now, bool plus, Map reference)
        {
            var study=new TokenStudy();
            long floor=now.AddDays(-14).UtcTicks;
            long start=Epoch.UtcTicks+cycleStart*TimeSpan.TicksPerSecond;
            if (prior!=null)
            {
                study.Pins.AddRange(prior.Pins.Where(p=>p.At>=floor && p.At<=now.UtcTicks));
                if (closed==null) study.Runs.AddRange(prior.Runs.Where(r=>r.First>=floor && r.Last<start));
            }
            if (closed!=null) foreach (var period in closed)
                study.Runs.AddRange(TokenRuns(period,plus,floor).Where(r=>r.Last<start));
            study.Runs.AddRange(TokenRuns(live,plus,Math.Max(start,floor)));
            var blocked=new HashSet<string>(ArrayField(reference,"suspect").OfType<string>());
            foreach (var group in study.Runs.GroupBy(r=>new {r.Model,r.Tier}))
            {
                string model=group.Key.Model;
                int tier=group.Key.Tier;
                var pins=study.Pins.Where(p=>p.Model==model && p.Tier==tier).OrderByDescending(p=>p.At).ToList();
                double points=0;
                long tokens=0,first=0,last=0;
                foreach (var r in group.OrderByDescending(x=>x.Last))
                {
                    // Only score a prediction that existed before the first measurement.
                    var pin=pins.FirstOrDefault(p=>p.At<=r.First && Math.Abs((double)p.Reset-r.Reset)<=1);
                    if (pin!=null && pin.ApiWeekly>0 && pin.PerPoint>0)
                    {
                        study.TokenMAE+=Math.Abs(r.Tokens/pin.PerPoint-r.Points);
                        study.ApiMAE+=Math.Abs(100*r.Cost/pin.ApiWeekly-r.Points);
                        study.Pairs++;
                    }
                    if (points>=100) continue;
                    if (last==0) last=r.Last;
                    first=r.First;
                    points+=r.Points;
                    tokens+=r.Tokens;
                }
                double perPoint=tokens/points;
                study.Rates.Add(new Map { {"Model",model},{"Tier",tier},{"Points",points},
                    {"First",first},{"Last",last},{"PerPoint",points>=10 ? perPoint : 0} });
                if (points<20 || pins.Any(p=>CalendarDay(p.At)==CalendarDay(now.UtcTicks) &&
                    Math.Abs(p.Start-cycleStart)<=1 && Math.Abs(p.Reset-live.Reset)<=1)) continue;
                double old;
                if (!NumberValue(Field(reference,"apiModels") as Map ?? new Map(),model,out old) ||
                    blocked.Contains(model) && !ArrayField(reference,"calibrated").Contains(model)) old=0;
                study.Pins.Add(new TokenPin { Model=model,Tier=tier,At=now.UtcTicks,Start=cycleStart,Reset=live.Reset,
                    PerPoint=perPoint,ApiWeekly=old });
            }
            if (study.Pairs>0) { study.TokenMAE/=study.Pairs; study.ApiMAE/=study.Pairs; }
            return study;
        }
    }
}
