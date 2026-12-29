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
        // Preserve the full interval of each price. An event has an exact instant,
        // but a five-minute bucket must fit entirely within a single price.
        private static void PriceDays(LocalUsage.Billing selection,DateTimeOffset from,DateTimeOffset until,
            DateTimeOffset start,DateTimeOffset end,long reset,Map team,Func<DateTimeOffset,Map> local)
        {
            var restrictions=RateWindows(team);
            for (var date=from; date<until && date<end;)
            {
                var next=new DateTimeOffset(date.LocalDateTime.Date.AddDays(1));
                if (next>until) next=until;
                foreach (var day in ArrayField(team,"days").OfType<Map>().Take(9))
                    foreach (var edge in new[]{"from","to"})
                        if (NumberValue(day,edge,out double seconds) && seconds>date.ToUnixTimeSeconds() && seconds<next.ToUnixTimeSeconds())
                            next=DateTimeOffset.FromUnixTimeSeconds((long)seconds);
                if (next<=date) break;
                if (next>start)
                {
                    var price=TeamReference(team,local(date),date,reset);
                    if (Str(price,"basis")!="unverified" && HasQuote(price))
                    {
                        if (restrictions==null)
                            selection.PlanWindows.Add(Tuple.Create(date.UtcTicks,next.UtcTicks,price));
                        else foreach (var window in restrictions)
                        {
                            long a=Math.Max(date.UtcTicks,window.Item1), z=Math.Min(next.UtcTicks,window.Item2);
                            if (a<z && a<end.UtcTicks && z>start.UtcTicks)
                                selection.PlanWindows.Add(Tuple.Create(a,z,price));
                        }
                    }
                }
                date=next;
            }
        }

        // The selected interval may be entirely historical. Do not call ApplyCycle
        // repeatedly: that path updates the active book and preview.
        private static Map PriceInterval(string root,string key,Map source,PeerView view,DateTimeOffset start,
            DateTimeOffset end,DateTimeOffset now,Map current,LocalUsage.Billing selection,
            List<RecentUsage.QuoteCycle> portions,Map reference,Map fallback)
        {
            var live=selection.PlanWindows.ToArray();
            selection.PlanWindows.Clear();
            var account=AccountHash(key);
            var folder=Path.Combine(root,"account-calibration",account);
            var selected=Str(source,"selectedPlan");
            var plans=PlanHistory(folder,selected,now);
            if (plans==null || portions.Count==0) return fallback;
            var books=new Dictionary<string,RollingBook>();
            var active=current==null ? 0 : DateTimeOffset.Parse(Str(current,"startAt"),CultureInfo.InvariantCulture).ToUnixTimeSeconds();
            var joined=Object.Equals(Field(view.ConfigData,"enabled"),true);
            var member=joined && Str(view.ConfigData,"role")=="member";
            var group=joined ? Str(view.ConfigData,"groupId") : null;
            var owner=member ? Str(view.CacheData,"ownerMemberId") : joined ? Str(view.ConfigData,"memberId") : null;
            var team=view.TeamRates;
            if (member && team==null && SafeId(owner))
                team=Field(view.Members.FirstOrDefault(m=>Str(m,"memberId")==owner),"priorTeamRates") as Map;
            bool readOffer=joined && !member;
            foreach (var cycle in portions)
            {
                bool currentCycle=current!=null && Math.Abs(cycle.Start.ToUnixTimeSeconds()-active)<=1 &&
                    Math.Abs(cycle.Reset-Convert.ToInt64(current["resetAt"]))<=1;
                for (int i=0;i<plans.Count;i++)
                {
                    string plan=plans[i].Plan;
                    if (plan!="plus" && plan!="pro100" && plan!="pro200" && plan!="pro500") continue;
                    var left=Math.Max(cycle.From.UtcTicks,plans[i].At);
                    var right=cycle.Until.UtcTicks;
                    if (i+1<plans.Count) right=Math.Min(right,plans[i+1].At);
                    if (left>=right || right<=start.UtcTicks || left>=end.UtcTicks) continue;
                    if (currentCycle && plan==selected)
                    {
                        foreach (var w in live)
                        {
                            var a=Math.Max(left,w.Item1);
                            var z=Math.Min(right,w.Item2);
                            if (a<z && a<end.UtcTicks && z>start.UtcTicks)
                                selection.PlanWindows.Add(Tuple.Create(a,z,w.Item3));
                        }
                        continue;
                    }
                    // A bad or missing old pin affects only its own slice.
                    int initial=selection.PlanWindows.Count;
                    try
                    {
                        if (readOffer)
                        {
                            team=ReadOffer(root,account,group,owner);
                            readOffer=false;
                        }
                        var rates=FindOffer(team,cycle,plan,account,group,owner);
                        var from=new DateTimeOffset(left,TimeSpan.Zero);
                        var stop=new DateTimeOffset(right,TimeSpan.Zero);
                        var dir=Path.Combine(folder,plan);
                        var file=CyclePin(dir,"prices",cycle.Start.ToUnixTimeSeconds());
                        if (rates==null && File.Exists(file))
                        {
                            rates=FindOffer(Json.DeserializeObject(File.ReadAllText(file,Utf8)) as Map,cycle,plan,account,group,owner);
                            if (rates==null) continue;
                        }
                        if (rates!=null)
                        {
                            PriceDays(selection,from,stop,start,end,cycle.Reset,rates,
                                date=>new Map { ["selectedPlan"]=plan, ["planName"]=plan=="plus" ? "plus" : "pro", ["basis"]="unverified" });
                            continue;
                        }
                        if (member) continue;
                        PriceSavedCycle(dir,plan,cycle,from,stop,start,end,view.ConfigData,source,selection,books);
                    }
                    catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                        e is InvalidOperationException || e is FormatException || e is InvalidCastException ||
                        e is KeyNotFoundException || e is OverflowException || e is InvalidDataException)
                    {
                        selection.PlanWindows.RemoveRange(initial,selection.PlanWindows.Count-initial);
                        LogStartup("history-quote-unavailable",0,e);
                    }
                }
            }
            if (portions.Count!=1 || portions[0].From>start || portions[0].Until<end ||
                selection.PlanWindows.Count==0 || selection.PlanWindows[0].Item1>start.UtcTicks ||
                selection.PlanWindows.Any(w=>Str(w.Item3,"selectedPlan")!=selected))
                return fallback;
            return Str(reference,"basis")=="unverified" ? selection.PlanWindows[0].Item3 : reference;
        }

        private static Map ReadCyclePin(string dir,string plan,RecentUsage.QuoteCycle cycle)
        {
            long first=cycle.Start.ToUnixTimeSeconds();
            var id=cycle.Kind=="weekly" ? cycle.Reset : first;
            var path=CyclePin(dir,cycle.Kind,id);
            if (!File.Exists(path)) return null;
            var pin=Json.DeserializeObject(File.ReadAllText(path,Utf8)) as Map;
            var original=Field(pin,"reference") as Map;
            if (Str(original,"selectedPlan")!=plan || Math.Abs(Count(pin["reset"])-cycle.Reset)>1 ||
                Math.Abs(Count(pin["start"])-first)>1) return null;
            return pin;
        }

        private static void PriceSavedCycle(string dir,string plan,RecentUsage.QuoteCycle cycle,DateTimeOffset from,
            DateTimeOffset stop,DateTimeOffset start,DateTimeOffset end,Map cfg,Map source,LocalUsage.Billing selection,
            Dictionary<string,RollingBook> books)
        {
            var pin=ReadCyclePin(dir,plan,cycle);
            if (pin==null) return;
            var original=(Map)pin["reference"];
            long first=cycle.Start.ToUnixTimeSeconds();
            // Upgrade path for older installs. Use only this exact cycle's dated
            // forecasts and original feed, never a prediction from today's book.
            var legacy=Path.Combine(dir,"rolling-legacy-v1.json");
            var bookFile=Str(original,"referenceKind")=="legacy20x" && Field(original,"provisional")==null
                ? legacy : Path.Combine(dir,"rolling-v1.json");
            if (!books.TryGetValue(bookFile,out var ledger))
            {
                ledger=ReadQuoteBook(bookFile);
                books[bookFile]=ledger;
            }
            if (Field(original,"previousQuote") is Map old && Field(old,"provisional")==null && ledger.Prior==null)
                ledger.Prior=ReadQuoteBook(legacy);
            var warnings=new HashSet<string>(ArrayField(pin,"suspect").Cast<string>());
            PriceDays(selection,from,stop,start,end,cycle.Reset,null,date=>DisplayQuote(cfg,original,
                RollingSelection(ledger,original,warnings,date,first,cycle.Reset,-1),source,date,warnings));
        }

        private static RollingBook ReadQuoteBook(string path)
        {
            if (!File.Exists(path)) return new RollingBook();
            var stored=Json.Deserialize<RollingBook>(File.ReadAllText(path,Utf8));
            if (stored==null || stored.Zone!=TimeZoneInfo.Local.Id || stored.Forecasts==null)
                throw new InvalidDataException("Invalid forecast history");
            return stored;
        }

        private static string CyclePin(string dir,string kind,long identity)
        {
            var path=Path.Combine(dir,kind+"-"+identity+".json");
            if (!File.Exists(path))
                foreach (int offset in new[]{-1,1})
                {
                    var adjacent=Path.Combine(dir,kind+"-"+(identity+offset)+".json");
                    if (File.Exists(adjacent)) return adjacent;
                }
            return path;
        }

        private static bool RateScope(Map offer,string account,string group,string owner)
        {
            return offer!=null && Str(offer,"account")==account && Str(offer,"group")==group &&
                (!offer.ContainsKey("owner") || Str(offer,"owner")==owner);
        }

        private static Map ReadOffer(string root,string account,string group,string owner)
        {
            var path=OfferPath(root,account);
            if (!File.Exists(path)) return null;
            try
            {
                var saved=Json.DeserializeObject(File.ReadAllText(path,Utf8)) as Map;
                return RateScope(saved,account,group,owner) ? saved : null;
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException ||
                e is ArgumentException || e is InvalidOperationException)
            {
                LogStartup("history-offer-unavailable",0,e);
                return null;
            }
        }

        // The first day of a v3 offer starts at the cycle boundary. Matching just
        // the deadline is insufficient for reset cards sharing a deadline.
        private static bool RatePeriod(Map rates,out long start,out long reset)
        {
            start=reset=0;
            var days=ArrayField(rates,"days");
            if (days.Length==0 || days.Length>9 || !(days[0] is Map head) ||
                !NumberValue(head,"from",out double first) || first<1 || first>253402300799 || first%1!=0 ||
                !NumberValue(rates,"reset",out double last) || last<=first || last-first>604801 || last%1!=0)
                return false;
            start=(long)first;
            reset=(long)last;
            return true;
        }

        private static Map FindOffer(Map rates,RecentUsage.QuoteCycle cycle,string plan,string account,string group,string owner)
        {
            if (!RateScope(rates,account,group,owner)) return null;
            foreach (var candidate in new[]{rates}.Concat(ArrayField(rates,"history").OfType<Map>().Take(180)))
                if (RateScope(candidate,account,group,owner) && Str(candidate,"plan")==plan &&
                    RatePeriod(candidate,out long first,out long reset) && Math.Abs(reset-cycle.Reset)<=1 &&
                    Math.Abs(first-cycle.Start.ToUnixTimeSeconds())<=1)
                    return candidate;
            return null;
        }

        private static bool MatchesCycle(Map rates,string plan,DateTimeOffset start,long reset)
        {
            return rates!=null && Str(rates,"plan")==plan && RatePeriod(rates,out long first,out long last) &&
                Math.Abs(first-start.ToUnixTimeSeconds())<=1 && Math.Abs(last-reset)<=1;
        }

        // v3 only shares confirmed readings. Optional bounds can restrict an
        // owner's quote but can never extend a member's locally supported range.
        // Absent means a legacy/full offer. An explicit empty set prices nothing.
        private static List<Tuple<long,long>> RateWindows(Map rates)
        {
            if (rates==null || !rates.ContainsKey("priceWindows")) return null;
            var windows=new List<Tuple<long,long>>();
            long previous=0;
            foreach (var raw in ArrayField(rates,"priceWindows"))
            {
                var row=raw as Map;
                if (!(Field(row,"from") is long first) || !(Field(row,"until") is long until) ||
                    first<previous || until<=first || until>DateTimeOffset.MaxValue.UtcTicks)
                    return new List<Tuple<long,long>>();
                windows.Add(Tuple.Create(first,until));
                previous=until;
            }
            return windows;
        }

        // Optional display-only v3 data. Carry closed offers through an offline
        // member's next snapshot, independently of the rolling training horizon.
        private static Map WithRateHistory(Map latest,Map prior,string account,string group,string owner,DateTimeOffset now)
        {
            if (!RateScope(latest,account,group,owner) || !RateScope(prior,account,group,owner) ||
                !RatePeriod(latest,out long start,out long reset)) return latest;
            var seen=new HashSet<string>();
            var history=new List<Map>();
            var candidates=ArrayField(latest,"history").OfType<Map>().Take(180)
                .Concat(new[]{prior}).Concat(ArrayField(prior,"history").OfType<Map>().Take(180));
            foreach (var offer in candidates)
            {
                var plan=Str(offer,"plan");
                if (!RateScope(offer,account,group,owner) ||
                    !RatePeriod(offer,out long first,out long until) || first>start+1 || until<=now.ToUnixTimeSeconds()-90*86400L ||
                    plan==Str(latest,"plan") && Math.Abs(first-start)<=1 && Math.Abs(until-reset)<=1 ||
                    !seen.Add(plan+"/"+first+"/"+until)) continue;
                var closed=new Map(offer);
                closed.Remove("history");
                history.Add(closed);
                if (history.Count==180) break;
            }
            if (history.Count==0) return latest;
            return new Map(latest) { ["history"]=history.ToArray() };
        }

        internal static void RetainTeamPrices(Map peer,Map previous,string account,string group,string owner,DateTimeOffset now)
        {
            var prior=(Field(previous,"teamRates") ?? Field(previous,"priorTeamRates")) as Map;
            if (!RateScope(prior,account,group,owner)) return;
            if (Field(peer,"teamRates") is Map current && RateScope(current,account,group,owner))
                peer["teamRates"]=WithRateHistory(current,prior,account,group,owner,now);
            else
                // A missing attachment is not a current offer. Retain only for past queries.
                peer["priorTeamRates"]=prior;
        }
    }
}
