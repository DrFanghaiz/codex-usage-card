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
                        // Leave room for the 28 local days, UTC overlap and coverage endpoints.
                        if (HistoryDays.Count >= 32)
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

        private static bool SameDeadline(Sample previous, Sample current, DateTimeOffset epoch)
        {
            var stillActive = previous.Reset > (current.At - epoch).TotalSeconds;
            return current.Reset == previous.Reset || (stillActive && Math.Abs(current.Reset - previous.Reset) <= 1);
        }

        private static bool IsMidCycleReset(Sample previous, Sample current, DateTimeOffset epoch)
        {
            var stillActive = previous.Reset > (current.At - epoch).TotalSeconds;
            return stillActive && SameDeadline(previous, current, epoch) && IsWeeklyProgressReset(previous.Used, current.Used);
        }

        // Interval usage and cycle selection must agree about stale peer readings.
        private static bool ConflictsWithLocalResets(List<Sample> samples, List<Sample> peers, DateTimeOffset epoch)
        {
            Sample previous = null;
            for (int i = 0; i < samples.Count; i++)
            {
                var current = samples[i];
                if (current.Reset <= (current.At - epoch).TotalSeconds) continue;
                var before = previous;
                previous = current;
                if (before == null || (SameDeadline(before, current, epoch) && !IsMidCycleReset(before, current, epoch))) continue;

                var peak = current.Used;
                var last = current;
                for (int j = i + 1; j < samples.Count; j++)
                {
                    var next = samples[j];
                    if (next.Reset <= (next.At - epoch).TotalSeconds) continue;
                    if (!SameDeadline(last, next, epoch) || IsMidCycleReset(last, next, epoch)) break;
                    peak = Math.Max(peak, next.Used);
                    last = next;
                }
                var sawLow = false;
                foreach (var peer in peers)
                {
                    if (peer.At < current.At || peer.Reset <= (peer.At - epoch).TotalSeconds) continue;
                    if (!SameDeadline(current, peer, epoch))
                    {
                        if (SameDeadline(before, peer, epoch)) return true;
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

        public static object[][] SharedSamples(string root, string accountKey, DateTimeOffset now,
            Action<DateTimeOffset, double, double, double> observe = null, Action<DateTimeOffset, bool> observeLimit = null,
            Action<long> observeBoundary = null, Action<long> priorIncomplete = null)
        {
            var epoch = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
            // Keep the shared weekly readings at 14 days. Older readings are
            // local context for the encrypted billing intervals only.
            var cutoff = now.AddDays(-14);
            var first = priorIncomplete==null ? cutoff : now.AddDays(-30);
            var ordered = new List<Sample>();
            lock (Gate)
            {
                int revision;
                long boundary;
                var folder = ClockFolder(Folder(root, accountKey), now.UtcTicks, out revision, out boundary);
                if (observeBoundary != null) observeBoundary(boundary);
                for (var date = first.UtcDateTime.Date; date <= now.UtcDateTime.Date; date = date.AddDays(1))
                {
                    var path = Path.Combine(folder, date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + ".jsonl");
                    if (!File.Exists(path)) continue;
                    string error;
                    var samples = ReadFile(path, out error);
                    if (error!=null && date<cutoff.UtcDateTime.Date)
                    {
                        priorIncomplete(new DateTimeOffset(date).ToUnixTimeSeconds());
                        continue;
                    }
                    if (error != null) throw new IOException(error);
                    foreach (var sample in samples)
                    {
                        if (sample.At < first || sample.At > now || sample.At.UtcTicks < boundary) continue;
                        ordered.Add(sample);
                    }
                }
            }
            var subCycles = new int[ordered.Count];
            var cycle = 0;
            Sample prevActive = null;
            for (int i = 0; i < ordered.Count; i++)
            {
                var sample = ordered[i];
                if (observe != null) observe(sample.At, sample.Used, sample.Reset, sample.ShortReset);
                if (observeLimit != null && sample.LimitReached.HasValue) observeLimit(sample.At, sample.LimitReached.Value);
                if (sample.Reset <= (sample.At - epoch).TotalSeconds) { subCycles[i] = -1; continue; }
                if (prevActive != null && (!SameDeadline(prevActive, sample, epoch) || IsMidCycleReset(prevActive, sample, epoch))) cycle++;
                subCycles[i] = cycle;
                prevActive = sample;
            }
            var rows = new List<object[]>();
            var next = (long)(now - epoch).TotalSeconds;
            Sample lastEmitted = null;
            var lastEmittedCycle = -1;
            for (int i = ordered.Count - 1; i >= 0 && rows.Count < 2000; i--)
            {
                var sample = ordered[i];
                var seconds = (long)(sample.At - epoch).TotalSeconds;
                if (sample.At<cutoff) break;
                if (seconds > next) continue;
                // Never emit an earlier same-deadline pre-reset sample that would hide an in-cycle reset from peers.
                if (lastEmitted != null && subCycles[i] >= 0 && lastEmittedCycle >= 0 && subCycles[i] != lastEmittedCycle &&
                    SameDeadline(sample, lastEmitted, epoch) && !IsMidCycleReset(sample, lastEmitted, epoch)) continue;
                rows.Add(new object[] { seconds, sample.Used, (long)sample.Reset });
                lastEmitted = sample;
                lastEmittedCycle = subCycles[i];
                next = seconds - 300;
            }
            rows.Reverse();
            return rows.ToArray();
        }

        public static Dictionary<string, object> Read(string root, string accountKey, DateTimeOffset start, DateTimeOffset end,
            IEnumerable<object[]> external = null, Action<DateTimeOffset, double, double, double> observe = null,
            Action<DateTimeOffset, bool> observeLimit = null, Action<long> observeBoundary = null, Action<long> observeGap = null)
        {
            var result = new Dictionary<string, object> { { "requestedStartAt", start.ToString("o", CultureInfo.InvariantCulture) },
                { "requestedEndAt", end.ToString("o", CultureInfo.InvariantCulture) },
                { "sampledStartAt", null }, { "sampledEndAt", null }, { "usedPercent", null }, { "status", "insufficient_history" },
                { "coveredSeconds", 0d }, { "fullWindow", false }, { "coverageStartAt", null }, { "coverageEndAt", null },
                { "hasGaps", false }, { "historyError", null }, { "crossReset", false }, { "weeklyReset", false }, { "earlyReset", false }, { "resetAdjusted", false }, { "inCycleReset", false }, { "clockChanged", false },
                { "segments", new List<Dictionary<string, object>>() } };
            if (String.IsNullOrEmpty(accountKey)) { result["status"] = "unavailable"; return result; }
            var account = Folder(root, accountKey);
            lock (Gate)
            {
                if (WriteFailures.Contains(account)) { result["historyError"] = "HISTORY_WRITE_FAILED"; result["hasGaps"] = true; result["status"] = "unavailable"; }
                string[] files;
                try
                {
                    int revision;
                    long boundary;
                    // Measurements before and after a backward clock jump cannot share a UTC timeline.
                    var folder = ClockFolder(account, end.UtcTicks, out revision, out boundary);
                    if (observeBoundary != null) observeBoundary(boundary);
                    if (boundary > start.UtcTicks) { result["hasGaps"] = true; result["clockChanged"] = true; }
                    files = Directory.GetFiles(folder, "????-??-??.jsonl");
                }
                catch (DirectoryNotFoundException) { files = new string[0]; }
                catch (IOException) { result["historyError"] = "HISTORY_READ_FAILED"; result["status"] = "unavailable"; return result; }
                catch (UnauthorizedAccessException) { result["historyError"] = "HISTORY_READ_FAILED"; result["status"] = "unavailable"; return result; }
                catch (System.Security.SecurityException) { result["historyError"] = "HISTORY_READ_FAILED"; result["status"] = "unavailable"; return result; }
                Array.Sort(files, StringComparer.Ordinal);
                var samples = new List<Sample>();
                var firstDay = start.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                var lastDay = end.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                bool selectedDamaged = false;
                for (int i = 0; i < files.Length; i++)
                {
                    var day = Path.GetFileNameWithoutExtension(files[i]);
                    var selected = String.CompareOrdinal(day, firstDay) >= 0 && String.CompareOrdinal(day, lastDay) <= 0;
                    if (!selected && result["coverageStartAt"] != null && i != files.Length - 1) continue;
                    string error;
                    var saved = ReadFile(files[i], out error);
                    if (error != null && selected)
                    {
                        result["historyError"] = error; result["hasGaps"] = true;
                        selectedDamaged = true;
                    }
                    if (saved.Count > 0)
                    {
                        if (result["coverageStartAt"] == null) result["coverageStartAt"] = saved[0].At.ToString("o", CultureInfo.InvariantCulture);
                        if (i == files.Length - 1) result["coverageEndAt"] = saved[saved.Count - 1].At.ToString("o", CultureInfo.InvariantCulture);
                        if (selected) foreach (var sample in saved) if (sample.At >= start && sample.At <= end) samples.Add(sample);
                    }
                }
                if (result["coverageStartAt"] != null && result["coverageEndAt"] == null)
                {
                    for (var i = files.Length - 2; i >= 0; i--)
                    {
                        string ignored;
                        var saved = ReadFile(files[i], out ignored);
                        if (saved.Count == 0) continue;
                        result["coverageEndAt"] = saved[saved.Count - 1].At.ToString("o", CultureInfo.InvariantCulture);
                        break;
                    }
                }
                if (selectedDamaged) { result["status"] = "unavailable"; return result; }
                if ((observe != null || observeLimit != null) && !(bool)result["clockChanged"])
                    foreach (var sample in samples)
                    {
                        if (observe != null) observe(sample.At, sample.Used, sample.Reset, sample.ShortReset);
                        if (observeLimit != null && sample.LimitReached.HasValue) observeLimit(sample.At, sample.LimitReached.Value);
                    }
                if (external != null && !(bool)result["clockChanged"] && result["historyError"] == null)
                {
                    var origin = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
                    var extList = new List<Sample>();
                    foreach (var row in external)
                    {
                        var at = origin.AddSeconds(Convert.ToInt64(row[0]));
                        if (at < start || at > end) continue;
                        extList.Add(new Sample { At = at, Used = Convert.ToDouble(row[1]), Reset = Convert.ToDouble(row[2]) });
                    }
                    extList.Sort((a, b) => a.At.CompareTo(b.At));
                    var extResets = new List<Tuple<Sample, Sample>>();
                    Sample ep = null;
                    foreach (var s in extList)
                    {
                        if (s.Reset <= (s.At - origin).TotalSeconds) continue;
                        if (ep != null && (!SameDeadline(ep, s, origin) || IsMidCycleReset(ep, s, origin))) extResets.Add(Tuple.Create(ep, s));
                        ep = s;
                    }
                    var resetConflict = ConflictsWithLocalResets(samples, extList, origin);
                    if (!resetConflict) foreach (var er in extResets)
                    {
                        foreach (var ls in samples)
                        {
                            if (ls.At < er.Item2.At || ls.Reset <= (ls.At - origin).TotalSeconds) continue;
                            if (!SameDeadline(er.Item2, ls, origin) && SameDeadline(er.Item1, ls, origin)) { resetConflict = true; break; }
                            if (SameDeadline(er.Item2, ls, origin) && (ls.At - er.Item2.At).TotalSeconds < 300 &&
                                IsWeeklyProgressReplay(er.Item1.Used, er.Item2.Used, ls.Used)) { resetConflict = true; break; }
                        }
                        if (resetConflict) break;
                    }
                    if (!resetConflict)
                    {
                        var timeline = new SortedDictionary<DateTimeOffset, Sample>();
                        foreach (var sample in samples) timeline.Add(sample.At, sample);
                        foreach (var es in extList)
                        {
                            Sample existing;
                            if (timeline.TryGetValue(es.At, out existing))
                            {
                                if (existing.Used != es.Used || existing.Reset != es.Reset) return result;
                            }
                            else timeline.Add(es.At, es);
                        }
                        samples = new List<Sample>(timeline.Values);
                        string segment = null;
                        foreach (var sample in samples) if (sample.Segment != null) { segment = sample.Segment; break; }
                        foreach (var sample in samples)
                        {
                            if (sample.Segment == null) sample.Segment = segment;
                            else segment = sample.Segment;
                        }
                        if (samples.Count > 0)
                        {
                            var lower = samples[0].At;
                            var upper = samples[samples.Count - 1].At;
                            if (result["coverageStartAt"] == null || lower < DateTimeOffset.Parse((string)result["coverageStartAt"], CultureInfo.InvariantCulture))
                                result["coverageStartAt"] = lower.ToString("o", CultureInfo.InvariantCulture);
                            if (result["coverageEndAt"] == null || upper > DateTimeOffset.Parse((string)result["coverageEndAt"], CultureInfo.InvariantCulture))
                                result["coverageEndAt"] = upper.ToString("o", CultureInfo.InvariantCulture);
                        }
                    }
                }
                if (samples.Count == 0) return result;
                var first = samples[0]; var last = samples[samples.Count - 1];
                result["sampledStartAt"] = first.At.ToString("o", CultureInfo.InvariantCulture);
                result["sampledEndAt"] = last.At.ToString("o", CultureInfo.InvariantCulture);
                result["coveredSeconds"] = (last.At - first.At).TotalSeconds;
                if (last.At <= first.At) return result;
                var epoch = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
                Sample previous = null, periodStart = null;
                var periods = new List<Tuple<Sample, Sample>>();
                var crossed = false;
                var expired = false;
                foreach (var sample in samples)
                {
                    if (sample.Reset <= (sample.At - epoch).TotalSeconds)
                    {
                        if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                        periodStart = null;
                        expired = true; result["hasGaps"] = true;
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
                        var stillActive = previous.Reset > (sample.At - epoch).TotalSeconds;
                        var sameDeadline = SameDeadline(previous, sample, epoch);
                        var midCycleReset = IsMidCycleReset(previous, sample, epoch);
                        var sameCycle = sameDeadline && !midCycleReset;
                        if (!sameCycle)
                        {
                            crossed = true; result["crossReset"] = true;
                            var adjusted = midCycleReset || sample.Reset <= previous.Reset || stillActive;
                            if (adjusted) result["resetAdjusted"] = true;
                            else result["weeklyReset"] = true;
                            if (midCycleReset) result["inCycleReset"] = true;
                            else if (adjusted) result["earlyReset"] = true;
                            if (periodStart != null && periodStart.At < previous.At) periods.Add(Tuple.Create(periodStart, previous));
                            periodStart = null;
                        }
                        else if (sample.Used < previous.Used) { result["status"] = "counter_decreased"; return result; }
                    }
                    if (periodStart == null) periodStart = sample;
                    previous = sample;
                }
                if (crossed || expired)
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
                result["usedPercent"] = last.Used - first.Used;
                // Classify coverage at the renderer's timestamp precision after exact sample selection.
                var full = (first.At - start).Ticks < TimeSpan.TicksPerMillisecond && (end - last.At).Ticks < TimeSpan.TicksPerMillisecond &&
                    !(bool)result["hasGaps"] && result["historyError"] == null;
                result["status"] = full ? "ok" : "partial"; result["fullWindow"] = full;
                return result;
            }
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

        // Read only the current clock generation. Never bridge a damaged UTC day,
        // a reset with the same deadline, or a counter that moved backwards.
        public static List<List<Sample>> ClosedCycles(string root,string key,DateTimeOffset from,DateTimeOffset until,DateTimeOffset now)
        {
            var cycles=new List<List<Sample>>();
            var epoch=new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero);
            lock (Gate)
            {
                int revision;
                long boundary;
                var folder=ClockFolder(Folder(root,key),now.UtcTicks,out revision,out boundary);
                Sample previous=null;
                List<Sample> current=null;
                // Enumerating distinguishes an absent day from an inaccessible folder.
                var files=new HashSet<string>(Directory.GetFiles(folder,"????-??-??.jsonl"),StringComparer.OrdinalIgnoreCase);
                for (var date=from.UtcDateTime.Date;date<=until.UtcDateTime.Date;date=date.AddDays(1))
                {
                    var path=Path.Combine(folder,date.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)+".jsonl");
                    if (!files.Contains(path)) continue;
                    string error;
                    var saved=ReadFile(path,out error);
                    if (error=="HISTORY_READ_FAILED") return null;
                    if (error!=null) { previous=null; continue; }
                    foreach (var p in saved)
                    {
                        if (p.At<from || p.At>=until || p.At.UtcTicks<boundary) continue;
                        if (p.Reset<=(p.At-epoch).TotalSeconds) { previous=null; continue; }
                        if (previous==null || !SameDeadline(previous,p,epoch) || IsMidCycleReset(previous,p,epoch))
                        {
                            current=new List<Sample>();
                            cycles.Add(current);
                        }
                        else if (p.Used<previous.Used && current!=null)
                        {
                            // Match Read's counter_decreased veto through the next real reset.
                            cycles.RemoveAt(cycles.Count-1);
                            current=null;
                        }
                        if (current!=null) current.Add(p);
                        previous=p;
                    }
                }
            }
            return cycles;
        }

        public static Dictionary<string, object> CurrentCycle(string root, string accountKey, DateTimeOffset now,
            double? officialResetAt = null, IEnumerable<object[]> external = null)
        {
            if (String.IsNullOrEmpty(accountKey)) return null;
            var origin = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
            var nowSec = (now - origin).TotalSeconds;
            var lookback = now.AddDays(-14);
            var samples = new List<Sample>();
            var clockChanged = false;
            var account = Folder(root, accountKey);
            lock (Gate)
            {
                string[] files;
                try
                {
                    int revision;
                    long boundary;
                    var folder = ClockFolder(account, now.UtcTicks, out revision, out boundary);
                    if (boundary > lookback.UtcTicks) { clockChanged = true; lookback = new DateTimeOffset(boundary, TimeSpan.Zero); }
                    files = Directory.GetFiles(folder, "????-??-??.jsonl");
                }
                catch (DirectoryNotFoundException) { files = new string[0]; }
                catch (IOException) { files = new string[0]; }
                catch (UnauthorizedAccessException) { files = new string[0]; }
                catch (System.Security.SecurityException) { files = new string[0]; }
                Array.Sort(files, StringComparer.Ordinal);
                var firstDay = lookback.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                var lastDay = now.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                for (int i = 0; i < files.Length; i++)
                {
                    var day = Path.GetFileNameWithoutExtension(files[i]);
                    if (String.CompareOrdinal(day, firstDay) < 0 || String.CompareOrdinal(day, lastDay) > 0) continue;
                    string error;
                    var saved = ReadFile(files[i], out error);
                    if (error != null) continue;
                    foreach (var s in saved) if (s.At >= lookback && s.At <= now) samples.Add(s);
                }
            }
            if (external != null && !clockChanged)
            {
                var extList = new List<Sample>();
                foreach (var row in external)
                {
                    if (row == null || row.Length < 3) continue;
                    var at = origin.AddSeconds(Convert.ToInt64(row[0]));
                    if (at < lookback || at > now) continue;
                    extList.Add(new Sample { At = at, Used = Convert.ToDouble(row[1]), Reset = Convert.ToDouble(row[2]) });
                }
                extList.Sort((a, b) => a.At.CompareTo(b.At));
                if (!ConflictsWithLocalResets(samples, extList, origin))
                {
                    var timeline = new SortedDictionary<DateTimeOffset, Sample>();
                    foreach (var s in samples) timeline[s.At] = s;
                    foreach (var es in extList)
                        if (!timeline.ContainsKey(es.At)) timeline[es.At] = es;
                    samples = new List<Sample>(timeline.Values);
                }
            }
            var activeReset = officialResetAt.HasValue && !Double.IsNaN(officialResetAt.Value) && !Double.IsInfinity(officialResetAt.Value) && officialResetAt.Value > nowSec
                ? officialResetAt.Value : 0d;
            if (activeReset <= 0)
            {
                for (int i = samples.Count - 1; i >= 0; i--)
                {
                    if (samples[i].Reset > nowSec) { activeReset = samples[i].Reset; break; }
                }
            }
            if (activeReset <= 0) return null;
            var naturalStart = origin.AddSeconds(activeReset - 7d * 86400d);
            Sample prev = null;
            Sample currentCycleFirst = null;
            DateTimeOffset? transitionStart = null;
            string transitionKind = null;
            foreach (var s in samples)
            {
                var sec = (s.At - origin).TotalSeconds;
                if (s.Reset <= sec) continue;
                var inActiveCycle = Math.Abs(s.Reset - activeReset) <= 1 || s.Reset == activeReset;
                if (prev != null)
                {
                    var sameDeadline = SameDeadline(prev, s, origin);
                    var midCycle = IsMidCycleReset(prev, s, origin);
                    if (!sameDeadline || midCycle)
                    {
                        if (inActiveCycle)
                        {
                            currentCycleFirst = s;
                            if (midCycle)
                            {
                                transitionKind = "in_cycle";
                                transitionStart = s.At;
                            }
                            else if (prev.Reset > sec || s.Reset <= prev.Reset)
                            {
                                transitionKind = "early";
                                transitionStart = naturalStart > prev.At && naturalStart <= s.At ? naturalStart : s.At;
                            }
                            else
                            {
                                transitionKind = "weekly";
                                transitionStart = naturalStart >= prev.At && naturalStart <= s.At ? naturalStart : (naturalStart < now ? naturalStart : s.At);
                            }
                        }
                    }
                }
                if (inActiveCycle && currentCycleFirst == null) currentCycleFirst = s;
                prev = s;
            }
            DateTimeOffset startAt;
            string kind;
            if (transitionStart.HasValue && transitionStart.Value < now)
            {
                startAt = transitionStart.Value;
                kind = transitionKind;
            }
            else if (naturalStart < now && naturalStart.Year >= 2022)
            {
                startAt = naturalStart;
                kind = "weekly";
            }
            else if (currentCycleFirst != null && currentCycleFirst.At < now)
            {
                startAt = currentCycleFirst.At;
                kind = "weekly";
            }
            else return null;
            return new Dictionary<string, object> {
                { "startAt", startAt.ToString("o", CultureInfo.InvariantCulture) },
                { "resetAt", activeReset },
                { "kind", kind }
            };
        }
    }
    #endregion
}
