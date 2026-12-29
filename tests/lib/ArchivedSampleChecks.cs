    private static partial class UsageSync
    {
        public static void ArchivedSampleChecks(string root)
        {
            // Four 4-pp days followed by a reset, with no work in the new cycle.
            const string model = "gpt-6.2-sol";
            var now = new DateTimeOffset(DateTime.Today.AddHours(11));
            var first = now.AddDays(-9).AddHours(-2);
            var active = now.AddHours(-1);
            long reset = first.AddDays(7).ToUnixTimeSeconds(), liveReset = active.AddDays(7).ToUnixTimeSeconds();
            long later = now.AddHours(1).UtcTicks / (5 * TimeSpan.TicksPerMinute);
            foreach (var plan in new[] { "plus", "pro200" })
            {
                var dir = Directory.CreateDirectory(Path.Combine(root,plan)).FullName;
                var path = Path.Combine(dir,"rolling-v1.json");
                var source = new Map { {"selectedPlan",plan},{"apiModels",new Map{{model,52.8}}},{"status","ok"} };
                var original = new Forecast { Model=model, Start=first.ToUnixTimeSeconds(), Reset=reset,
                    Day=CalendarDay(first.AddDays(2).UtcTicks), At=first.AddDays(2).AddMinutes(-5).UtcTicks,
                    Days=2, Points=8, Weekly=49, Dial=52.8 };
                Write(path,new RollingBook { Zone=TimeZoneInfo.Local.Id, Forecasts=new List<Forecast>{original} });
                var closed = new ClosedPeriod { Reset=reset, Billing=new LocalUsage.Billing(), Rows=new List<Charge>() };
                for (int i=0; i<4; i++)
                {
                    var at = first.AddDays(i);
                    closed.Billing.Observe(at,i*4,reset,-1);
                    closed.Billing.Observe(at.AddMinutes(4),i*4+4,reset,-1);
                    closed.Rows.Add(new Charge(at.AddMinutes(1).UtcTicks,model,960000,0,0,0,0));
                }
                closed.Samples = closed.Billing.Points;
                closed.Trial = new Trial { Complete=true, Through=closed.Samples.Last().UtcTicks,
                    Official=new List<LocalUsage.WeeklyLogSample>(closed.Samples) };
                closed.Billing.Resolve(first,now);
                var live = new LocalUsage.Billing();
                live.Observe(active,0,liveReset,-1);
                live.Observe(now,0,liveReset,-1);
                var liveSamples=live.Points;
                var trial = new Trial { Complete=true, Through=now.UtcTicks, Official=new List<LocalUsage.WeeklyLogSample>(liveSamples) };
                live.Resolve(active,now);
                var liveGaps=new GapDays();
                var liveRows=new List<Charge>();
                Func<DateTimeOffset,GapDays,RollingBook> replay = (at,gaps)=>{
                    bookPath=null; book=null;
                    var periods=new List<ClosedPeriod>();
                    if (gaps!=null) { closed.Partial=gaps; periods.Add(closed); }
                    RollingReference(dir,source,new HashSet<string>(),at,at,active,liveReset,trial,liveSamples,live,
                        liveRows,liveGaps,periods,false);
                    return Json.Deserialize<RollingBook>(File.ReadAllText(path,Utf8));
                };
                var baseline=replay(now,new GapDays());
                Check(baseline.Days.Count==4 && baseline.Holdouts.Count==1 &&
                    baseline.Days.Concat(baseline.Holdouts).All(d=>d.Proof!=null) &&
                    baseline.Forecasts.Last().Days==2,plan+" closed-day fixture");
                var missing=replay(now.AddMinutes(1),null);
                Check(missing.Days.Count==0 && missing.Holdouts.Count==0 &&
                    missing.SuspendedDays.Count==4 && missing.SuspendedHoldouts.Count==1 &&
                    missing.SuspendedDays.Concat(missing.SuspendedHoldouts).All(d=>d.Proof!=null && !d.CoverageOnly && d.PauseReason=="official-missing"),
                    plan+" missing official history must suspend archived records without losing proofs");
                var initial=new GapDays();
                initial.AddInitialSlot("self:",later);
                var restored=replay(now.AddHours(2),initial);
                Check(restored.Days.Count==4 && restored.Holdouts.Count==1 &&
                    restored.Days.Concat(restored.Holdouts).All(d=>d.Proof.VerifiedAt==now.UtcTicks),
                    plan+" restoring official history can recheck the original pre-balance proof");

                // Neighboring days can still span a missing day of the same closed week.
                var full=closed.Trial.Official;
                closed.Trial.Official=full.Where(p=>CalendarDay(p.UtcTicks)!=original.Day).ToList();
                var partial=replay(now.AddHours(2).AddMinutes(1),new GapDays());
                Check(partial.Days.Count==3 && partial.Holdouts.Count==0 &&
                    partial.SuspendedDays.Count==1 && partial.SuspendedHoldouts.Count==1 &&
                    partial.SuspendedHoldouts[0].Proof.VerifiedAt==now.UtcTicks,
                    plan+" one missing archived day preserves its own proof, not a score");
                closed.Trial.Official=full;
                restored=replay(now.AddHours(2).AddMinutes(2),initial);
                Check(restored.Days.Count==4 && restored.Holdouts.Count==1 &&
                    restored.SuspendedDays.Count==0 && restored.SuspendedHoldouts.Count==0,
                    plan+" a recovered day needs its original proof when an initial balance remains");

                // One surviving endpoint cannot verify a delta. Do not discard
                // the pre-gap attestation when just the last reading is absent.
                var savedLast=restored.Holdouts.Single().Last;
                closed.Trial.Official=full.Where(p=>p.UtcTicks!=savedLast).ToList();
                var edge=replay(now.AddHours(2).AddMinutes(3),new GapDays());
                Check(edge.Holdouts.Count==0 && edge.SuspendedHoldouts.Count==1 &&
                    edge.SuspendedHoldouts[0].Proof.VerifiedAt==now.UtcTicks &&
                    edge.SuspendedDays.Any(d=>d.Last==savedLast && d.Proof.VerifiedAt==now.UtcTicks),
                    plan+" missing final endpoint did not retain the original evidence");
                closed.Trial.Official=full;
                restored=replay(now.AddHours(2).AddMinutes(4),initial);
                Check(restored.Days.Count==4 && restored.Holdouts.Count==1 &&
                    restored.SuspendedDays.Count==0 && restored.SuspendedHoldouts.Count==0,
                    plan+" restored final endpoint revalidates the original evidence");

                // Model a previous install with no proof and no current-cycle forecast.
                baseline.Forecasts.RemoveAll(f=>f.Reset==liveReset);
                foreach (var d in baseline.Days.Concat(baseline.Holdouts)) d.Proof=null;
                Write(path,baseline);
                var hard=new GapDays();
                hard.AddHardOpenUntil(first.AddDays(4).UtcTicks/(5*TimeSpan.TicksPerMinute));
                var paused=replay(now.AddHours(2),hard);
                Check(paused.SuspendedDays.Count==4 && paused.SuspendedHoldouts.Count==1 &&
                    paused.Forecasts.Last().Days==0 && paused.Forecasts.Last().Weekly==52.8,
                    plan+" hard gap cannot trigger a legacy proof upgrade");
                paused=replay(now.AddHours(2).AddMinutes(1),initial);
                Check(paused.SuspendedDays.Count==4 && paused.SuspendedHoldouts.Count==1 &&
                    paused.SuspendedDays.Concat(paused.SuspendedHoldouts).All(d=>d.Proof==null),
                    plan+" an initial balance alone cannot attest unproven history");
                var cleanAt=now.AddHours(2).AddMinutes(2);
                var migrated=replay(cleanAt,new GapDays());
                Check(migrated.Days.Count==4 && migrated.Holdouts.Count==1 &&
                    migrated.Days.Concat(migrated.Holdouts).All(d=>d.Proof!=null && d.Proof.VerifiedAt==cleanAt.UtcTicks) &&
                    migrated.Forecasts.Count==2 && migrated.Forecasts.Last().Days==2 && migrated.Forecasts.Last().At==cleanAt.UtcTicks &&
                    Json.Serialize(migrated.Forecasts.First())==Json.Serialize(original),
                    plan+" complete coverage alone can migrate proof and replace today's initial forecast");
                var late=replay(cleanAt.AddMinutes(1),initial);
                Check(late.Days.Count==0 && late.SuspendedDays.Count==4 && late.Holdouts.Count==0 &&
                    late.SuspendedHoldouts.Count==1,plan+" newly minted proof cannot clear a backdated balance");

                // A sample after today's initial quote but before a replacement fit
                // cannot validate that fit, even if a missing slot temporarily hid it.
                Write(path,paused);
                var morning=now.AddHours(2).AddMinutes(5);
                live=new LocalUsage.Billing();
                live.Observe(morning,0,liveReset,-1);
                live.Observe(morning.AddMinutes(4),4,liveReset,-1);
                liveRows.Add(new Charge(morning.AddMinutes(2).UtcTicks,model,960000,0,0,0,0));
                trial.Official=liveSamples=live.Points;
                trial.Through=morning.AddMinutes(4).UtcTicks;
                live.Resolve(active,morning.AddMinutes(4));
                var initialDay=replay(morning.AddMinutes(4),hard);
                Check(initialDay.Holdouts.Count==1 && initialDay.Forecasts.Last().Days==0,
                    plan+" today's provisional holdout belongs to the initial forecast only");
                liveGaps.Slots.Add(morning.AddMinutes(1).UtcTicks/(5*TimeSpan.TicksPerMinute));
                var replaced=replay(morning.AddMinutes(5),new GapDays());
                liveGaps.Slots.Clear();
                liveGaps.AddInitialSlot("self:",now.AddHours(3).UtcTicks/(5*TimeSpan.TicksPerMinute));
                var checkedAgain=replay(now.AddHours(3).AddMinutes(10),new GapDays());
                Check(replaced.Forecasts.Last().Days==2 && checkedAgain.Holdouts.Count==1 &&
                    checkedAgain.Holdouts[0].Reset==reset && checkedAgain.SuspendedHoldouts.Count==0,
                    plan+" replacing a forecast cannot revive an earlier suspended holdout");
            }
            Console.WriteLine("PASS missing official history, legacy sample migration, locked forecasts and proof chronology");
        }
    }
