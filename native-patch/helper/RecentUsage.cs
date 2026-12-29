using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

internal static partial class CodexNativeQuotaPatch
{
    #region Reference plans
    private static class ReferencePlans
    {
        private static readonly object Gate = new object();
        private static string PathFor(string root, string accountKey)
        {
            if (accountKey == null || !Regex.IsMatch(accountKey, @"\A[A-Za-z0-9+/]{43}=\z")) throw new ArgumentException("Invalid account key");
            return Path.Combine(root, "account-reference-plans", accountKey.Replace('+', '-').Replace('/', '_').TrimEnd('=') + ".txt");
        }
        private static string Normalize(string plan) { return plan == "pro200-current" ? "pro200" : plan; }
        private static bool Valid(string plan) { return plan == "" || plan == "pro100" || plan == "pro200" || plan == "pro500"; }
        public static string Tier(string plan) { plan = Normalize(plan); return !String.IsNullOrEmpty(plan) && Valid(plan) ? plan.Substring(3) : ""; }
        public static string Read(string root, string accountKey)
        {
            if (accountKey == null) return "";
            lock (Gate)
            {
                try { var plan = Normalize(File.ReadAllText(PathFor(root, accountKey), Encoding.UTF8).Trim()); return Valid(plan) ? plan : ""; }
                catch (IOException) { return ""; }
                catch (UnauthorizedAccessException) { return ""; }
            }
        }
        public static void Write(string root, string accountKey, string plan)
        {
            plan = Normalize(plan);
            if (!Valid(plan)) throw new ArgumentException("Invalid reference plan");
            lock (Gate)
            {
                var path = PathFor(root, accountKey);
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
                try
                {
                    File.WriteAllText(temporary, plan, new UTF8Encoding(false));
                    if (File.Exists(path)) File.Replace(temporary, path, null); else File.Move(temporary, path);
                }
                finally { if (File.Exists(temporary)) File.Delete(temporary); }
            }
        }
    }
    #endregion

    #region Account history
    private static class RecentUsage
    {
        public sealed class Sample
        {
            public DateTimeOffset At;
            public double Used, Reset, ShortReset;
            public bool? LimitReached;
            public string Segment;
            public bool IsPeer;
            public bool SameTimeConflict;
            public double[] AltResets;
            public WeeklyClassification State;
            public Sample Classified(WeeklyClassification state)
            {
                var copy=(Sample)MemberwiseClone();
                copy.State=state;
                if (IsPeer) copy.Used=state.EffectiveUsed;
                return copy;
            }
        }
        private static readonly object Gate = new object();
        private static readonly Dictionary<string, Sample> Latest = new Dictionary<string, Sample>(StringComparer.OrdinalIgnoreCase);
        private static readonly HashSet<string> WriteFailures = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private static string ActiveScope, Segment = Guid.NewGuid().ToString("N");

        private static string Folder(string root, string accountKey)
        {
            return Path.Combine(root, "account-usage-history", accountKey.Replace('+', '-').Replace('/', '_').TrimEnd('='));
        }

        private static string ClockFolder(string account, long through, out int revision, out long boundary)
        {
            revision = 0;
            boundary = 0;
            var folder = account;
            if (!Directory.Exists(account)) return folder;
            foreach (var candidate in Directory.EnumerateDirectories(account, "clock-*"))
            {
                var parts = Path.GetFileName(candidate).Split('-');
                int ordinal;
                long start;
                if (parts.Length != 3 || parts[0] != "clock" || parts[1].Length != 8 || parts[2].Length != 19 ||
                    !Int32.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out ordinal) || ordinal <= revision ||
                    !Int64.TryParse(parts[2], NumberStyles.None, CultureInfo.InvariantCulture, out start) || start <= 0 || start > through) continue;
                revision = ordinal;
                boundary = start;
                folder = candidate;
            }
            return folder;
        }

        public static void Break(string scope)
        {
            lock (Gate) if (ActiveScope == scope) Segment = Guid.NewGuid().ToString("N");
        }

        // Read, CurrentCycle and SharedSamples share these immutable days under Gate.
        // Open before reuse so an unreadable file still invalidates the measurement.
        private static long lastAccess;
        private sealed class HistoryDay { public long Size, Modified, Access; public List<Sample> Rows; }
        private static readonly Dictionary<string,HistoryDay> HistoryDays = new Dictionary<string,HistoryDay>();
        private static List<Sample> ReadFile(string path, out string error)
        {
            error = null;
            var samples = new List<Sample>();
            try
            {
                using (var reader = new StreamReader(path, Encoding.UTF8, true))
                {
                    var size = reader.BaseStream.Length;
                    var modified = File.GetLastWriteTimeUtc(path).Ticks;
                    HistoryDay cached;
                    if (HistoryDays.TryGetValue(path, out cached) && cached.Size == size && cached.Modified == modified)
                    { cached.Access=++lastAccess; return cached.Rows; }
                    HistoryDays.Remove(path);
                    string line;
                    while ((line = reader.ReadLine()) != null)
                    {
                        if (line.Length == 0) { error = "HISTORY_CORRUPT"; continue; }
                        Dictionary<string, object> row = null;
                        try { row = Json.DeserializeObject(line) as Dictionary<string, object>; }
                        catch (ArgumentException) { }
                        catch (InvalidOperationException) { }
                        DateTimeOffset at;
                        double used, reset;
                        var segment = row == null ? "" : StringValue(row, "segment");
                        if (row == null || !DateTimeOffset.TryParseExact(StringValue(row, "at"), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ||
                            at.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) != Path.GetFileNameWithoutExtension(path) ||
                            !NumberValue(row, "used", out used) || used < 0 || used > 100 ||
                            !NumberValue(row, "reset", out reset) || reset < 0 || segment.Length == 0 || segment.Length > 128 ||
                            (samples.Count > 0 && samples[samples.Count - 1].At >= at))
                        { error = "HISTORY_CORRUPT"; continue; }
                        double shortReset;
                        NumberValue(row, "shortReset", out shortReset);
                        object reached;
                        samples.Add(new Sample { At = at, Used = used, Reset = reset, Segment = segment, ShortReset = shortReset,
                            LimitReached = row.TryGetValue("limitReached", out reached) && reached is bool ? (bool?)reached : null });
                    }
                    if (error == null && samples.Count <= 2048)
                    {
                        // 28 training days, 14 days of classification context,
                        // UTC overlap, sharing history and coverage endpoints.
                        if (HistoryDays.Count >= 48)
                        {
                            string oldest=null;
                            foreach (var pair in HistoryDays)
                                if (oldest==null || pair.Value.Access<HistoryDays[oldest].Access) oldest=pair.Key;
                            HistoryDays.Remove(oldest);
                        }
                        HistoryDays[path] = new HistoryDay { Size = size, Modified = modified, Rows = samples, Access=++lastAccess };
                    }
                }
            }
            catch (IOException) { error = "HISTORY_READ_FAILED"; }
            catch (UnauthorizedAccessException) { error = "HISTORY_READ_FAILED"; }
            catch (System.Security.SecurityException) { error = "HISTORY_READ_FAILED"; }
            return samples;
        }

        public static string Record(string root, string accountKey, string scope, Dictionary<string, object> payload, DateTimeOffset now,
            bool observeClock = false, bool? limitReached = null)
        {
            var windows = payload["windows"] as List<object>;
            if (windows == null) return "missing-windows";
            Dictionary<string, object> weekly = null;
            foreach (var raw in windows)
            {
                var window = raw as Dictionary<string, object>;
                if (window != null && StringValue(window, "label") == "Weekly") { weekly = window; break; }
            }
            if (weekly == null) return "missing-weekly";
            var account = Folder(root, accountKey);
            lock (Gate)
            {
                if (ActiveScope != scope) { ActiveScope = scope; Segment = Guid.NewGuid().ToString("N"); }
                try
                {
                    int revision;
                    long boundary;
                    var folder = ClockFolder(account, DateTimeOffset.MaxValue.UtcTicks, out revision, out boundary);
                    Sample latest;
                    if (!Latest.TryGetValue(folder, out latest))
                    {
                        if (Directory.Exists(folder))
                        {
                            var files = Directory.GetFiles(folder, "????-??-??.jsonl");
                            Array.Sort(files, StringComparer.Ordinal);
                            for (var index = files.Length - 1; index >= 0 && latest == null; index--)
                            {
                                string ignored;
                                var saved = ReadFile(files[index], out ignored);
                                if (ignored == "HISTORY_READ_FAILED") { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); return "read-failed"; }
                                if (saved.Count > 0) latest = saved[saved.Count - 1];
                            }
                        }
                        Latest[folder] = latest;
                    }
                    if (latest != null && latest.At == now) return "duplicate";
                    if ((latest != null && latest.At > now) || boundary > now.UtcTicks)
                    {
                        if (!observeClock) return "clock";
                        Latest.Remove(folder);
                        Segment = Guid.NewGuid().ToString("N");
                        folder = Path.Combine(account, String.Format(CultureInfo.InvariantCulture, "clock-{0:D8}-{1:D19}", revision + 1, now.UtcTicks));
                    }
                    var sample = new Sample { At = now.ToUniversalTime(), Used = Convert.ToDouble(weekly["usedPercent"], CultureInfo.InvariantCulture),
                        Reset = Convert.ToDouble(weekly["resetAt"], CultureInfo.InvariantCulture), Segment = Segment };
                    Directory.CreateDirectory(folder);
                    var path = Path.Combine(folder, sample.At.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + ".jsonl");
                    var record = new Dictionary<string, object> {
                        { "at", sample.At.ToString("o", CultureInfo.InvariantCulture) }, { "used", sample.Used }, { "reset", sample.Reset }, { "segment", sample.Segment } };
                    if (limitReached.HasValue) record["limitReached"] = limitReached.Value;
                    foreach (var raw in windows)
                    {
                        var window = raw as Dictionary<string, object>;
                        double used, reset;
                        if (window != null && StringValue(window, "label") == "5h" && NumberValue(window, "usedPercent", out used) &&
                            NumberValue(window, "resetAt", out reset) && reset > now.ToUnixTimeSeconds())
                            record["shortReset"] = used >= 100 ? reset : -reset;
                    }
                    var bytes = new UTF8Encoding(false).GetBytes(Json.Serialize(record) + "\n");
                    using (var stream = new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read))
                    {
                        if (stream.Length > 0)
                        {
                            stream.Seek(-1, SeekOrigin.End);
                            if (stream.ReadByte() != 10) stream.WriteByte(10);
                        }
                        stream.Seek(0, SeekOrigin.End);
                        stream.Write(bytes, 0, bytes.Length);
                        stream.Flush(true);
                    }
                    Latest[folder] = sample;
                    WriteFailures.Remove(account);
                    return "saved";
                }
                catch (IOException) { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); }
                catch (UnauthorizedAccessException) { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); }
                catch (System.Security.SecurityException) { WriteFailures.Add(account); Segment = Guid.NewGuid().ToString("N"); }
                return "write-failed";
            }
        }

        private static WeeklyClassification[] AnalyzeSamples(List<Sample> samples, DateTimeOffset epoch)
        {
            var obs = new WeeklyObservation[samples.Count];
            for (int i = 0; i < samples.Count; i++)
            {
                var s = samples[i];
                obs[i] = new WeeklyObservation {
                    UtcTicks = s.At.UtcTicks,
                    AtSec = (s.At - epoch).TotalSeconds,
                    Used = s.Used,
                    Reset = s.Reset,
                    AltResets = s.AltResets,
                    IsPeer = s.IsPeer,
                    Official = !s.IsPeer,
                    SameTimeConflict = s.SameTimeConflict
                };
            }
            return WeeklyCycleEngine.Analyze(obs);
        }

        private static List<Sample> GroupExternalSamples(IEnumerable<object[]> external, DateTimeOffset start, DateTimeOffset end, DateTimeOffset origin)
        {
            var raw = new List<Sample>();
            foreach (var row in external)
            {
                if (row == null || row.Length < 3) continue;
                var at = origin.AddSeconds(Convert.ToInt64(row[0]));
                if (at < start || at > end) continue;
                raw.Add(new Sample { At = at, Used = Convert.ToDouble(row[1]), Reset = Convert.ToDouble(row[2]), IsPeer = true });
            }
            raw.Sort((a, b) => {
                int order = a.At.CompareTo(b.At);
                if (order == 0) order = a.Reset.CompareTo(b.Reset);
                return order != 0 ? order : a.Used.CompareTo(b.Used);
            });
            var grouped = new List<Sample>();
            for (int i = 0; i < raw.Count; )
            {
                var first = raw[i++];
                var atSec = (first.At - origin).TotalSeconds;
                bool usedConflict = false;
                double minReset = first.Reset, maxReset = first.Reset;
                List<double> distinctResets = null;
                while (i < raw.Count && raw[i].At == first.At)
                {
                    var other = raw[i++];
                    if (other.Used != first.Used) usedConflict = true;
                    if (other.Reset != first.Reset)
                    {
                        if (distinctResets == null)
                        {
                            distinctResets = new List<double>();
                            if (first.Reset > atSec) distinctResets.Add(first.Reset);
                        }
                        if (other.Reset > atSec && !distinctResets.Contains(other.Reset))
                            distinctResets.Add(other.Reset);
                    }
                    if (other.Reset < minReset) minReset = other.Reset;
                    if (other.Reset > maxReset) maxReset = other.Reset;
                }
                if (usedConflict)
                {
                    first.SameTimeConflict = true;
                }
                else if (distinctResets != null && maxReset - minReset > 1)
                {
                    first.AltResets = distinctResets.ToArray();
                }
                grouped.Add(first);
            }
            return grouped;
        }

        // Interval usage and cycle selection must agree about stale peer readings.
        private static bool ConflictsWithLocalResets(List<Sample> samples, List<Sample> peers, DateTimeOffset epoch, WeeklyClassification[] analysis)
        {
            if (samples.Count < 2 || peers.Count == 0) return false;
            int lastConfirmedIdx = -1;
            for (int i = 0; i < samples.Count; i++)
            {
                var a = analysis[i];
                if (a.Status != WeeklySampleStatus.Confirmed) continue;
                var beforeIdx = lastConfirmedIdx;
                lastConfirmedIdx = i;
                if (beforeIdx < 0 || a.Transition == WeeklyTransitionKind.None || a.Transition == WeeklyTransitionKind.Initial) continue;
                var before = samples[beforeIdx];
                var beforeReset = analysis[beforeIdx].ConfirmedReset;
                var current = samples[i];
                var currentReset = a.ConfirmedReset;
                var peak = current.Used;
                for (int j = i + 1; j < samples.Count; j++)
                {
                    var next = analysis[j];
                    if (next.Status != WeeklySampleStatus.Confirmed) continue;
                    if (next.CycleId != a.CycleId) break;
                    peak = Math.Max(peak, samples[j].Used);
                }
                var sawLow = false;
                foreach (var peer in peers)
                {
                    var peerSec = (peer.At - epoch).TotalSeconds;
                    if (peer.SameTimeConflict || peer.AltResets != null || peer.At < current.At || peer.Reset <= peerSec) continue;
                    var sameCurrent = Math.Abs(peer.Reset - currentReset) <= 1;
                    var sameBefore = Math.Abs(peer.Reset - beforeReset) <= 1;
                    if (!sameCurrent)
                    {
                        if (sameBefore) return true;
                        continue;
                    }
                    if ((peer.At - current.At).TotalSeconds < 300 &&
                        IsWeeklyProgressReplay(before.Used, current.Used, peer.Used)) return true;
                    // An unconfirmed old high followed by a low local sample would invent another reset.
                    if (peer.Used <= 10 && peer.Used < before.Used) sawLow = true;
                    else if (!sawLow && peer.Used >= before.Used && peer.Used > peak) return true;
                }
            }
            return false;
        }

        private static bool ConflictsWithExternalResets(List<Sample> samples, List<Sample> peers, DateTimeOffset epoch)
        {
            if (peers.Count < 2 || samples.Count == 0) return false;
            var analysis = AnalyzeSamples(peers, epoch);
            int lastConfirmedIdx = -1;
            for (int i = 0; i < peers.Count; i++)
            {
                var a = analysis[i];
                if (a.Status != WeeklySampleStatus.Confirmed) continue;
                var beforeIdx = lastConfirmedIdx;
                lastConfirmedIdx = i;
                if (beforeIdx < 0 || a.Transition == WeeklyTransitionKind.None || a.Transition == WeeklyTransitionKind.Initial) continue;
                var before = peers[beforeIdx];
                var beforeReset = analysis[beforeIdx].ConfirmedReset;
                var current = peers[i];
                var currentReset = a.ConfirmedReset;
                foreach (var ls in samples)
                {
                    var lsSec = (ls.At - epoch).TotalSeconds;
                    if (ls.At < current.At || ls.Reset <= lsSec) continue;
                    var sameCurrent = Math.Abs(ls.Reset - currentReset) <= 1;
                    var sameBefore = Math.Abs(ls.Reset - beforeReset) <= 1;
                    if (!sameCurrent && sameBefore) return true;
                    if (sameCurrent && (ls.At - current.At).TotalSeconds < 300 &&
                        IsWeeklyProgressReplay(before.Used, current.Used, ls.Used)) return true;
                }
            }
            return false;
        }

        // Both directions use the same v3 representation. A confirmed
        // observation can have a different raw and canonical deadline.
        private static long? SharedReset(Sample sample, WeeklyClassification state)
        {
            if (state.Status==WeeklySampleStatus.Confirmed && state.CycleId>=0) return (long)state.ConfirmedReset;
            if (state.Status==WeeklySampleStatus.Expired) return (long)sample.Reset;
            return null;
        }

        private static List<Sample> MergeWithExternal(List<Sample> localSamples, IEnumerable<object[]> external,
            DateTimeOffset start, DateTimeOffset end, DateTimeOffset origin, WeeklyClassification[] localStates,
            List<long> collisions, HashSet<long> wireCopies)
        {
            var extList = GroupExternalSamples(external, start, end, origin);
            // SharedSamples transmits whole seconds. Do not move a precise local
            // reading backwards or count its wire copy as another confirmation.
            int index=0;
            extList.RemoveAll(peer=>{
                if (peer.SameTimeConflict || peer.AltResets!=null) return false;
                while (index<localSamples.Count && localSamples[index].At<peer.At) index++;
                if (index<localSamples.Count && localSamples[index].At==peer.At) return false;
                for (int i=index;i<localSamples.Count && localSamples[i].At.ToUnixTimeSeconds()==peer.At.ToUnixTimeSeconds();i++)
                    if (localSamples[i].Used==peer.Used &&
                        (localSamples[i].Reset==peer.Reset || SharedReset(localSamples[i],localStates[i])==peer.Reset))
                    {
                        wireCopies.Add(peer.At.UtcTicks);
                        return true;
                    }
                return false;
            });
            if (extList.Count == 0) return localSamples;
            if (ConflictsWithLocalResets(localSamples, extList, origin, localStates) ||
                ConflictsWithExternalResets(localSamples, extList, origin))
                return localSamples;
            var timeline = new SortedDictionary<DateTimeOffset, Sample>();
            foreach (var s in localSamples) timeline[s.At] = s;
            foreach (var es in extList)
            {
                Sample existing;
                if (timeline.TryGetValue(es.At, out existing))
                {
                    if (existing.Used != es.Used || es.SameTimeConflict)
                    {
                        collisions.Add(es.At.UtcTicks);
                    }
                    // Local reading wins when timestamps collide with matching usage (even if peer reset drifted).
                    continue;
                }
                timeline.Add(es.At, es);
            }
            return new List<Sample>(timeline.Values);
        }

        public static object[][] SharedSamples(string root, string accountKey, DateTimeOffset now,
            Action<DateTimeOffset, double, double, double> observe = null, Action<DateTimeOffset, bool> observeLimit = null,
            Action<long> observeBoundary = null, Action<long> priorIncomplete = null,
            Action<long,WeeklyClassification> classify = null)
        {
            // Keep the shared weekly readings at 14 days. Older readings are
            // local context for the encrypted billing intervals only.
            var cutoff = now.AddDays(-14);
            var first = priorIncomplete==null ? cutoff : now.AddDays(-30);
            var timeline=new Timeline(root,accountKey,first,now);
            if (observeBoundary!=null) observeBoundary(timeline.Boundary);
            var ordered=timeline.ForSharing(first,cutoff,priorIncomplete);
            for (int i = 0; i < ordered.Count; i++)
            {
                var sample = ordered[i];
                if (classify!=null) classify(sample.At.UtcTicks,sample.State);
                if (observe != null) observe(sample.At, sample.Used, sample.Reset, sample.ShortReset);
                if (observeLimit != null && sample.LimitReached.HasValue) observeLimit(sample.At, sample.LimitReached.Value);
            }
            var rows = new List<object[]>();
            var next = now.ToUnixTimeSeconds();
            Sample lastEmitted = null;
            var lastEmittedCycle = -1;
            var lastEmittedReset = 0d;
            for (int i = ordered.Count - 1; i >= 0 && rows.Count < 2000; i--)
            {
                var sample = ordered[i];
                var cls = sample.State;
                var seconds = sample.At.ToUnixTimeSeconds();
                if (sample.At<cutoff) break;
                if (seconds > next) continue;
                // Withhold unconfirmed, isolated drifted, or conflicting readings from peers while preserving raw local history.
                var reset = SharedReset(sample,cls);
                if (!reset.HasValue) continue;
                var subCycle = cls.Status == WeeklySampleStatus.Confirmed ? cls.CycleId : -1;
                // Never emit an earlier same-deadline pre-reset sample that would hide an in-cycle reset from peers.
                if (lastEmitted != null && subCycle >= 0 && lastEmittedCycle >= 0 && subCycle != lastEmittedCycle &&
                    Math.Abs(cls.ConfirmedReset - lastEmittedReset) <= 1 && !IsWeeklyProgressReset(sample.Used, lastEmitted.Used)) continue;
                rows.Add(new object[] { seconds, sample.Used, reset.Value });
                lastEmitted = sample;
                lastEmittedCycle = subCycle;
                lastEmittedReset = cls.ConfirmedReset;
                next = seconds - 300;
            }
            rows.Reverse();
            return rows.ToArray();
        }

        public static Dictionary<string, object> Read(string root, string accountKey, DateTimeOffset start, DateTimeOffset end,
            IEnumerable<object[]> external = null, Action<DateTimeOffset, double, double, double> observe = null,
            Action<DateTimeOffset, bool> observeLimit = null, Action<long> observeBoundary = null, Action<long> observeGap = null)
        {
            var history=new Timeline(root,accountKey,start,end,external);
            var result=history.Measure(start,end,external!=null,observe,observeLimit,observeBoundary,observeGap);
            if (String.IsNullOrEmpty(accountKey)) result["status"]="unavailable";
            return result;
        }

        // A repaired, added or removed official day also invalidates a completed
        // history scan. Directory enumeration supplies metadata without opening logs.
        public static string ClosedRevision(string root,string key,DateTimeOffset from,DateTimeOffset until,DateTimeOffset now)
        {
            lock (Gate)
            {
                int revision;
                long boundary;
                var folder=ClockFolder(Folder(root,key),now.UtcTicks,out revision,out boundary);
                var first=from.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                var last=until.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                var version=new StringBuilder().Append(revision).Append('/').Append(boundary);
                foreach (var file in new DirectoryInfo(folder).EnumerateFiles("????-??-??.jsonl"))
                {
                    string date=Path.GetFileNameWithoutExtension(file.Name);
                    if (String.CompareOrdinal(date,first)<0 || String.CompareOrdinal(date,last)>0) continue;
                    version.Append('/').Append(date).Append(':').Append(file.Length).Append(':').Append(file.LastWriteTimeUtc.Ticks);
                }
                return version.ToString();
            }
        }

        // Lightweight official-history metadata check (no file opens) for visible-panel refreshes.
        public static string HistoryRevision(string root, string key, DateTimeOffset from, DateTimeOffset untilLimit, DateTimeOffset now)
        {
            if (String.IsNullOrEmpty(key)) return "none";
            var account = Folder(root, key);
            var until = untilLimit < now ? untilLimit : now;
            lock (Gate)
            {
                int revision;
                long boundary;
                var folder = ClockFolder(account, until.UtcTicks, out revision, out boundary);
                var first = from.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                var last = until.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                var version = new StringBuilder()
                    .Append(WriteFailures.Contains(account) ? "1/" : "0/")
                    .Append(revision).Append('/').Append(boundary);
                try
                {
                    if (Directory.Exists(folder))
                    {
                        var files = new DirectoryInfo(folder).GetFiles("????-??-??.jsonl");
                        Array.Sort(files, (a, b) => StringComparer.Ordinal.Compare(a.Name, b.Name));
                        foreach (var file in files)
                        {
                            string date = Path.GetFileNameWithoutExtension(file.Name);
                            if (String.CompareOrdinal(date, first) < 0 || String.CompareOrdinal(date, last) > 0) continue;
                            version.Append('/').Append(date).Append(':').Append(file.Length).Append(':').Append(file.LastWriteTimeUtc.Ticks);
                        }
                    }
                }
                catch (IOException) { version.Append("/io"); }
                catch (UnauthorizedAccessException) { version.Append("/io"); }
                catch (System.Security.SecurityException) { version.Append("/io"); }
                return version.ToString();
            }
        }

        private static DateTimeOffset CycleStart(WeeklyTransitionKind transition, DateTimeOffset natural, DateTimeOffset first,
            DateTimeOffset? previous, DateTimeOffset now, out string kind)
        {
            if (transition == WeeklyTransitionKind.InCycleReset)
            {
                kind = "in_cycle";
                return first;
            }
            if (transition == WeeklyTransitionKind.EarlyReset)
            {
                kind = "early";
                return previous.HasValue && natural > previous.Value && natural <= first ? natural : first;
            }
            kind = "weekly";
            if (transition == WeeklyTransitionKind.WeeklyReset)
                return natural < now || (previous.HasValue && natural >= previous.Value && natural <= first) ? natural : first;
            return natural < now && natural.Year >= 2022 ? natural : first;
        }

        // Start and Reset identify a pinned quote. From and Until are its usable half-open
        // interval, which can be shorter after a reset or split by a disputed reading.
        public sealed class QuoteCycle
        {
            public DateTimeOffset Start, From, Until;
            public long Reset;
            public string Kind;
        }

        // A projection keeps the original observation's decision. In particular,
        // trimming off its predecessor must never promote a conflict to Initial.
        // Civil dates, UI ranges and the current cycle are consumers of this snapshot.
        public sealed class Timeline
        {
            private static readonly DateTimeOffset Epoch=DateTimeOffset.FromUnixTimeSeconds(0);
            private readonly List<Sample> local=new List<Sample>();
            private readonly List<Sample> merged=new List<Sample>();
            private readonly List<QuoteCycle> prices=new List<QuoteCycle>();
            private readonly SortedDictionary<DateTimeOffset,string> damaged=new SortedDictionary<DateTimeOffset,string>();
            private readonly List<long> peerCollisions=new List<long>();
            private readonly HashSet<long> wireCopies=new HashSet<long>();
            public bool IsWireCopy(long at) { return wireCopies.Contains(at); }
            private DateTimeOffset? oldest, newest;
            private string readError;
            private QuoteCycle current;
            private readonly DateTimeOffset asOf;
            private readonly DateTimeOffset contextStart;
            public long Boundary { get; private set; }
            public bool Covers(DateTimeOffset from,DateTimeOffset now)
            {
                return asOf==now && contextStart<=ContextStart(from,now);
            }

            private static DateTimeOffset ContextStart(DateTimeOffset from,DateTimeOffset now)
            {
                // All short reads, including the whole live cycle, have the same
                // evidence horizon. Long ranges need context before their left edge.
                return (from<now.AddDays(-7) ? from : now).AddDays(-14);
            }

            public Timeline(string root,string key,DateTimeOffset from,DateTimeOffset now,IEnumerable<object[]> external=null)
            {
                asOf=now;
                contextStart=ContextStart(from,now);
                if (String.IsNullOrEmpty(key)) return;
                var raw=new List<Sample>();
                var account=Folder(root,key);
                lock (Gate)
                {
                    if (WriteFailures.Contains(account)) readError="HISTORY_WRITE_FAILED";
                    string[] files;
                    try
                    {
                        int revision;
                        long boundary;
                        var folder=ClockFolder(account,now.UtcTicks,out revision,out boundary);
                        Boundary=boundary;
                        files=Directory.GetFiles(folder,"????-??-??.jsonl");
                    }
                    catch (DirectoryNotFoundException) { files=new string[0]; }
                    catch (IOException) { readError="HISTORY_READ_FAILED"; return; }
                    catch (UnauthorizedAccessException) { readError="HISTORY_READ_FAILED"; return; }
                    catch (System.Security.SecurityException) { readError="HISTORY_READ_FAILED"; return; }
                    Array.Sort(files,StringComparer.Ordinal);
                    // Keep the coverage endpoints without using out-of-scope samples as measurements.
                    var first=contextStart.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                    var last=now.UtcDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                    for (int i=0;i<files.Length;i++)
                    {
                        string day=Path.GetFileNameWithoutExtension(files[i]);
                        bool use=String.CompareOrdinal(day,first)>=0 && String.CompareOrdinal(day,last)<=0;
                        if (!use && oldest.HasValue && i!=files.Length-1) continue;
                        string error;
                        var rows=ReadFile(files[i],out error);
                        if (rows.Count!=0)
                        {
                            if (!oldest.HasValue) oldest=rows[0].At;
                            if (i==files.Length-1) newest=rows[rows.Count-1].At;
                        }
                        if (!use) continue;
                        if (error!=null)
                        {
                            DateTimeOffset bad;
                            if (DateTimeOffset.TryParseExact(day,"yyyy-MM-dd",CultureInfo.InvariantCulture,DateTimeStyles.AssumeUniversal,out bad))
                                damaged[bad]=error;
                            continue;
                        }
                        foreach (var p in rows)
                            if (p.At>=contextStart && p.At<=now && p.At.UtcTicks>=Boundary) raw.Add(p);
                    }
                    if (oldest.HasValue && !newest.HasValue)
                        for (int i=files.Length-2;i>=0;i--)
                        {
                            string ignored;
                            var rows=ReadFile(files[i],out ignored);
                            if (rows.Count>0) { newest=rows[rows.Count-1].At; break; }
                        }
                }
                var lower=contextStart;
                if (lower.UtcTicks<Boundary)
                {
                    lower=new DateTimeOffset(Boundary,TimeSpan.Zero);
                    external=null;
                }
                if (external!=null && damaged.Count!=0) external=new List<object[]>(external);
                int cursor=0;
                foreach (var upper in damaged.Keys)
                {
                    if (upper>lower)
                    {
                        int index=cursor;
                        while (cursor<raw.Count && raw[cursor].At<upper) cursor++;
                        AddStretch(raw.GetRange(index,cursor-index),external,lower,upper);
                    }
                    lower=upper.AddDays(1);
                }
                if (lower<=now) AddStretch(cursor==0 ? raw : raw.GetRange(cursor,raw.Count-cursor),external,lower,DateTimeOffset.MaxValue);
            }

            // Local-only and merged evidence have different trust rules. Classify
            // each once, partitioned at damaged UTC days and clock generations.
            private void AddStretch(List<Sample> raw,IEnumerable<object[]> external,DateTimeOffset lower,DateTimeOffset upper)
            {
                var localStates=AnalyzeSamples(raw,Epoch);
                var samples=external==null ? raw : MergeWithExternal(raw,external,lower,
                    upper<=asOf ? upper.AddTicks(-1) : asOf,Epoch,localStates,peerCollisions,wireCopies);
                var states=ReferenceEquals(raw,samples) ? localStates : AnalyzeSamples(samples,Epoch);
                // CycleId is local to a classification run. A damaged day starts a
                // new partition even when the advertised deadline is unchanged.
                int offset=local.Count;
                for (int i=0;i<raw.Count;i++)
                {
                    var state=localStates[i];
                    if (state.CycleId>=0) state.CycleId+=offset;
                    local.Add(raw[i].Classified(state));
                }
                string segment=null;
                foreach (var p in raw) if (p.Segment!=null) { segment=p.Segment; break; }
                DateTimeOffset? previous=null, disputed=lower>contextStart ? lower : (DateTimeOffset?)null;
                QuoteCycle window=null;
                int cycleId=-1;
                for (int i=0;i<samples.Count;i++)
                {
                    var cls=states[i];
                    var p=ReferenceEquals(raw,samples) ? local[offset+i] : samples[i].Classified(cls);
                    if (p.Segment==null) p.Segment=segment;
                    else segment=p.Segment;
                    merged.Add(p);
                    if (cls.Status==WeeklySampleStatus.ResolvedDrift) continue;
                    if (cls.Status!=WeeklySampleStatus.Confirmed || cls.CounterDecreased)
                    {
                        if (window!=null && window.Until>p.At) window.Until=p.At;
                        disputed=p.At;
                        if (cls.CounterDecreased) previous=p.At;
                        continue;
                    }
                    if (cycleId!=cls.CycleId || disputed.HasValue)
                    {
                        var deadline=Epoch.AddSeconds(cls.ConfirmedReset);
                        string kind;
                        DateTimeOffset identity;
                        bool newCycle=cycleId!=cls.CycleId;
                        if (newCycle)
                            identity=CycleStart(cls.Transition,deadline.AddDays(-7),p.At,previous,asOf,out kind);
                        else
                        {
                            identity=window.Start;
                            kind=window.Kind;
                        }
                        // The old allowance ends at the new identity even if a
                        // disputed prefix delays the first usable new price.
                        if (newCycle && window!=null && window.Until>identity) window.Until=identity;
                        var safe=identity<lower ? lower : identity;
                        if (disputed.HasValue && identity<=disputed.Value) safe=p.At;
                        if (window!=null && cls.Transition==WeeklyTransitionKind.WeeklyReset && safe<window.Until)
                            safe=window.Until;
                        window=new QuoteCycle { Start=identity,From=safe,Until=deadline<upper ? deadline : upper,
                            Reset=Convert.ToInt64(cls.ConfirmedReset),Kind=kind };
                        prices.Add(window);
                        if (upper==DateTimeOffset.MaxValue) current=deadline>asOf && p.At>=asOf.AddDays(-14) ? window : null;
                        cycleId=cls.CycleId;
                        disputed=null;
                    }
                    previous=p.At;
                }
            }

            public List<QuoteCycle> Prices(DateTimeOffset start,DateTimeOffset end)
            {
                if (readError!=null || start>=end || start>=asOf) return new List<QuoteCycle>();
                return prices.FindAll(c=>c.From<c.Until && c.From<end && c.Until>start);
            }

            public Dictionary<long,WeeklyClassification> Decisions(DateTimeOffset from,DateTimeOffset to)
            {
                var result=new Dictionary<long,WeeklyClassification>();
                foreach (var p in merged)
                    if (p.At>=from && p.At<=to) result.Add(p.At.UtcTicks,p.State);
                return result;
            }

            // A preview cannot read the ledger or sample history. Cache only
            // the usable parts of the active cycle when it has interruptions.
            public long[][] PreviewWindows()
            {
                if (current==null) return null;
                var windows=new List<long[]>();
                foreach (var c in prices)
                    if (c.Start==current.Start && c.Reset==current.Reset && c.From<c.Until)
                        windows.Add(new[]{c.From.UtcTicks,c.Until.UtcTicks});
                if (windows.Count==1 && windows[0][0]==current.Start.UtcTicks &&
                    windows[0][1]==DateTimeOffset.FromUnixTimeSeconds(current.Reset).UtcTicks) return null;
                return windows.ToArray();
            }

            public Dictionary<string,object> Current(double? officialResetAt=null)
            {
                if (current!=null)
                    return new Dictionary<string,object> {
                        {"startAt",current.Start.ToString("o",CultureInfo.InvariantCulture)},
                        {"resetAt",(double)current.Reset},{"kind",current.Kind}
                    };
                if (!officialResetAt.HasValue || Double.IsNaN(officialResetAt.Value) || Double.IsInfinity(officialResetAt.Value) ||
                    officialResetAt.Value<=(asOf-Epoch).TotalSeconds) return null;
                var fallback=Epoch.AddSeconds(officialResetAt.Value-7d*86400d);
                if (fallback>=asOf || fallback.Year<2022) return null;
                return new Dictionary<string,object> {
                    {"startAt",fallback.ToString("o",CultureInfo.InvariantCulture)},{"resetAt",officialResetAt.Value},{"kind","weekly"}
                };
            }

            public Dictionary<string,object> Measure(DateTimeOffset start,DateTimeOffset end,bool includePeers=false,
                Action<DateTimeOffset,double,double,double> observe=null,Action<DateTimeOffset,bool> observeLimit=null,
                Action<long> observeBoundary=null,Action<long> observeGap=null)
            {
                var result=new Dictionary<string,object> { { "requestedStartAt", start.ToString("o", CultureInfo.InvariantCulture) },
                    { "requestedEndAt", end.ToString("o", CultureInfo.InvariantCulture) },
                    { "sampledStartAt", null }, { "sampledEndAt", null }, { "usedPercent", null }, { "status", "insufficient_history" },
                    { "coveredSeconds", 0d }, { "fullWindow", false }, { "coverageStartAt", null }, { "coverageEndAt", null },
                    { "hasGaps", false }, { "historyError", null }, { "crossReset", false }, { "weeklyReset", false }, { "earlyReset", false }, { "resetAdjusted", false }, { "inCycleReset", false }, { "clockChanged", false },
                    { "segments", new List<Dictionary<string, object>>() } };
                if (observeBoundary!=null) observeBoundary(Boundary);
                bool rollback=Boundary>start.UtcTicks;
                if (rollback) { result["hasGaps"]=true; result["clockChanged"]=true; }
                if (oldest.HasValue) result["coverageStartAt"]=oldest.Value.ToString("o",CultureInfo.InvariantCulture);
                if (newest.HasValue) result["coverageEndAt"]=newest.Value.ToString("o",CultureInfo.InvariantCulture);
                string error=readError;
                foreach (var bad in damaged)
                    if (bad.Key.UtcDateTime.Date>=start.UtcDateTime.Date && bad.Key.UtcDateTime.Date<=end.UtcDateTime.Date)
                        error=bad.Value;
                if (error!=null)
                {
                    result["status"]="unavailable"; result["hasGaps"]=true; result["historyError"]=error;
                    return result;
                }
                if ((observe!=null || observeLimit!=null) && !rollback)
                    foreach (var sample in local)
                    {
                        if (sample.At<start || sample.At>end) continue;
                        if (observe!=null) observe(sample.At,sample.Used,sample.Reset,sample.ShortReset);
                        if (observeLimit!=null && sample.LimitReached.HasValue) observeLimit(sample.At,sample.LimitReached.Value);
                    }
                if (includePeers && !rollback && peerCollisions.Exists(t=>t>=start.UtcTicks && t<=end.UtcTicks)) return result;
                var samples=(includePeers && !rollback ? merged : local).FindAll(p=>p.At>=start && p.At<=end);
                if (samples.Count==0) return result;
                var first=samples[0];
                var last=samples[samples.Count-1];
                if (!oldest.HasValue || first.At<oldest.Value) result["coverageStartAt"]=first.At.ToString("o",CultureInfo.InvariantCulture);
                if (!newest.HasValue || last.At>newest.Value) result["coverageEndAt"]=last.At.ToString("o",CultureInfo.InvariantCulture);
                result["sampledStartAt"]=first.At.ToString("o", CultureInfo.InvariantCulture);
                result["sampledEndAt"]=last.At.ToString("o", CultureInfo.InvariantCulture);
                result["coveredSeconds"]=(last.At-first.At).TotalSeconds;
                Sample previous = null, periodStart = null;
                var periods = new List<Tuple<Sample, Sample>>();
                var crossed = false;
                var expired = false;
                var disputedGap = false;
                for (int i = 0; i < samples.Count; i++)
                {
                    var sample = samples[i];
                    var cls = sample.State;
                    if (cls.Status == WeeklySampleStatus.Expired)
                    {
                        if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                        periodStart = null;
                        expired = true; result["hasGaps"] = true;
                        if (observeGap != null) observeGap(sample.At.UtcTicks);
                        continue;
                    }
                    if (cls.Status == WeeklySampleStatus.Pending || cls.Status == WeeklySampleStatus.Conflict)
                    {
                        if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                        periodStart = null;
                        disputedGap = true; result["hasGaps"] = true;
                        if (observeGap != null) observeGap(sample.At.UtcTicks);
                        continue;
                    }
                    if (previous != null)
                    {
                        if (sample.Segment != previous.Segment)
                        {
                            result["hasGaps"] = true;
                            if (observeGap != null) observeGap(sample.At.UtcTicks);
                        }
                        if (cls.Status == WeeklySampleStatus.Confirmed &&
                            cls.CycleId != previous.State.CycleId)
                        {
                            crossed = true; result["crossReset"] = true;
                            if (cls.Transition == WeeklyTransitionKind.InCycleReset)
                            {
                                result["resetAdjusted"] = true;
                                result["inCycleReset"] = true;
                            }
                            else if (cls.Transition == WeeklyTransitionKind.EarlyReset)
                            {
                                result["resetAdjusted"] = true;
                                result["earlyReset"] = true;
                            }
                            else
                            {
                                result["weeklyReset"] = true;
                            }
                            if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                            periodStart = null;
                        }
                        else if (cls.Status == WeeklySampleStatus.Confirmed && cls.CounterDecreased)
                        {
                            result["status"] = "counter_decreased";
                            return result;
                        }
                    }
                    if (periodStart == null) periodStart = sample;
                    previous = sample;
                }
                if (crossed || expired || disputedGap)
                {
                    if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                    if (periods.Count == 0)
                    {
                        if (crossed) result["status"] = "reset";
                        return result;
                    }
                    var segments = (List<Dictionary<string, object>>)result["segments"];
                    double observed = 0, seconds = 0;
                    foreach (var period in periods)
                    {
                        var amount = period.Item2.Used - period.Item1.Used;
                        observed += amount; seconds += (period.Item2.At - period.Item1.At).TotalSeconds;
                        segments.Add(new Dictionary<string, object> { { "startAt", period.Item1.At.ToString("o", CultureInfo.InvariantCulture) },
                            { "endAt", period.Item2.At.ToString("o", CultureInfo.InvariantCulture) }, { "usedPercent", amount } });
                    }
                    result["sampledStartAt"] = segments[0]["startAt"]; result["sampledEndAt"] = segments[segments.Count - 1]["endAt"];
                    result["coveredSeconds"] = seconds;
                    result["usedPercent"] = observed; result["status"] = "partial";
                    return result;
                }
                if (last.At<=first.At) return result;
                result["usedPercent"] = last.Used - first.Used;
                // Classify coverage at the renderer's timestamp precision after exact sample selection.
                var full = (first.At - start).Ticks < TimeSpan.TicksPerMillisecond && (end - last.At).Ticks < TimeSpan.TicksPerMillisecond &&
                    !(bool)result["hasGaps"] && result["historyError"] == null;
                result["status"] = full ? "ok" : "partial"; result["fullWindow"] = full;
                return result;
            }

            public List<List<Sample>> Closed(DateTimeOffset from,DateTimeOffset until)
            {
                if (readError!=null) return null;
                foreach (var bad in damaged)
                    if (bad.Value=="HISTORY_READ_FAILED" && bad.Key.UtcDateTime.Date>=from.UtcDateTime.Date &&
                        bad.Key.UtcDateTime.Date<=until.UtcDateTime.Date) return null;
                var cycles=new List<List<Sample>>();
                List<Sample> currentGroup=null;
                int activeCycleId=-1;
                bool vetoed=false;
                foreach (var p in local)
                {
                    if (p.At<from || p.At>=until) continue;
                    var cls=p.State;
                    if (cls.Status==WeeklySampleStatus.Expired || cls.Status==WeeklySampleStatus.Pending || cls.Status==WeeklySampleStatus.Conflict)
                    {
                        currentGroup=null;
                        if (!vetoed) activeCycleId=-1;
                        continue;
                    }
                    if (cls.Status==WeeklySampleStatus.ResolvedDrift)
                    {
                        if (!vetoed && currentGroup!=null) currentGroup.Add(p);
                        continue;
                    }
                    if (activeCycleId!=cls.CycleId)
                    {
                        activeCycleId=cls.CycleId;
                        vetoed=false;
                        currentGroup=new List<Sample>();
                        cycles.Add(currentGroup);
                    }
                    if (cls.CounterDecreased && !vetoed)
                    {
                        vetoed=true;
                        if (currentGroup!=null)
                        {
                            cycles.RemoveAt(cycles.Count-1);
                            currentGroup=null;
                        }
                    }
                    if (!vetoed && currentGroup!=null) currentGroup.Add(p);
                }
                return cycles;
            }

            public List<Sample> ForSharing(DateTimeOffset first,DateTimeOffset cutoff,Action<long> priorIncomplete)
            {
                if (readError!=null) throw new IOException(readError);
                foreach (var bad in damaged)
                {
                    if (bad.Key.UtcDateTime.Date<first.UtcDateTime.Date) continue;
                    if (bad.Key.UtcDateTime.Date>=cutoff.UtcDateTime.Date || priorIncomplete==null)
                        throw new IOException(bad.Value);
                    priorIncomplete(bad.Key.ToUnixTimeSeconds());
                }
                return local.FindAll(p=>p.At>=first);
            }
        }

        public static List<List<Sample>> ClosedCycles(string root,string key,DateTimeOffset from,DateTimeOffset until,DateTimeOffset now)
        {
            return new Timeline(root,key,from,now).Closed(from,until);
        }

        public static List<QuoteCycle> QuoteCycles(string root,string accountKey,DateTimeOffset start,DateTimeOffset end,
            DateTimeOffset now,IEnumerable<object[]> external)
        {
            return new Timeline(root,accountKey,start,now,external).Prices(start,end);
        }

        public static Dictionary<string,object> CurrentCycle(string root,string accountKey,DateTimeOffset now,
            double? officialResetAt=null,IEnumerable<object[]> external=null)
        {
            if (String.IsNullOrEmpty(accountKey)) return null;
            return new Timeline(root,accountKey,now,now,external).Current(officialResetAt);
        }
    }
    #endregion
}
