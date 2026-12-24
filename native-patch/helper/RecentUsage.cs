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
        private static bool ConflictsWithLocalResets(List<Sample> samples, List<Sample> peers, DateTimeOffset epoch)
        {
            if (samples.Count < 2 || peers.Count == 0) return false;
            var analysis = AnalyzeSamples(samples, epoch);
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

        private static List<Sample> MergeWithExternal(List<Sample> localSamples, IEnumerable<object[]> external,
            DateTimeOffset start, DateTimeOffset end, DateTimeOffset origin, bool abortOnUsedMismatch, out bool aborted)
        {
            aborted = false;
            var extList = GroupExternalSamples(external, start, end, origin);
            if (extList.Count == 0) return localSamples;
            if (ConflictsWithLocalResets(localSamples, extList, origin) ||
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
                        if (abortOnUsedMismatch) { aborted = true; return null; }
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
            for (int i = 0; i < ordered.Count; i++)
            {
                var sample = ordered[i];
                if (observe != null) observe(sample.At, sample.Used, sample.Reset, sample.ShortReset);
                if (observeLimit != null && sample.LimitReached.HasValue) observeLimit(sample.At, sample.LimitReached.Value);
            }
            var analysis = AnalyzeSamples(ordered, epoch);
            var rows = new List<object[]>();
            var next = (long)(now - epoch).TotalSeconds;
            Sample lastEmitted = null;
            var lastEmittedCycle = -1;
            var lastEmittedReset = 0d;
            for (int i = ordered.Count - 1; i >= 0 && rows.Count < 2000; i--)
            {
                var sample = ordered[i];
                var cls = analysis[i];
                var seconds = (long)(sample.At - epoch).TotalSeconds;
                if (sample.At<cutoff) break;
                if (seconds > next) continue;
                // Withhold unconfirmed, isolated drifted, or conflicting readings from peers while preserving raw local history.
                if (cls.Status != WeeklySampleStatus.Confirmed && cls.Status != WeeklySampleStatus.Expired) continue;
                var subCycle = cls.Status == WeeklySampleStatus.Confirmed ? cls.CycleId : -1;
                // Never emit an earlier same-deadline pre-reset sample that would hide an in-cycle reset from peers.
                if (lastEmitted != null && subCycle >= 0 && lastEmittedCycle >= 0 && subCycle != lastEmittedCycle &&
                    Math.Abs(cls.ConfirmedReset - lastEmittedReset) <= 1 && !IsWeeklyProgressReset(sample.Used, lastEmitted.Used)) continue;
                rows.Add(new object[] { seconds, sample.Used, (long)(subCycle >= 0 ? cls.ConfirmedReset : sample.Reset) });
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
                    bool aborted;
                    var merged = MergeWithExternal(samples, external, start, end, origin, true, out aborted);
                    if (aborted) return result;
                    if (!ReferenceEquals(merged, samples))
                    {
                        samples = merged;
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
                var analysis = AnalyzeSamples(samples, epoch);
                Sample previous = null, periodStart = null;
                var periods = new List<Tuple<Sample, Sample>>();
                var crossed = false;
                var expired = false;
                var disputedGap = false;
                for (int i = 0; i < samples.Count; i++)
                {
                    var sample = samples[i];
                    var cls = analysis[i];
                    // Only the newly materialized peer readings can be stale replays.
                    // Leave stored local evidence unchanged.
                    if (sample.IsPeer) sample.Used = cls.EffectiveUsed;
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
                            cls.Transition != WeeklyTransitionKind.None && cls.Transition != WeeklyTransitionKind.Initial)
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

        // Read only the current clock generation. Never bridge a damaged UTC day,
        // a reset with the same deadline, or a counter that moved backwards.
        public static List<List<Sample>> ClosedCycles(string root,string key,DateTimeOffset from,DateTimeOffset until,DateTimeOffset now)
        {
            var cycles=new List<List<Sample>>();
            var epoch=new DateTimeOffset(1970,1,1,0,0,0,TimeSpan.Zero);
            Action<List<Sample>> flushStretch=stretch=>{
                if (stretch.Count==0) return;
                var analysis=AnalyzeSamples(stretch,epoch);
                List<Sample> current=null;
                int activeCycleId=-1;
                bool vetoed=false;
                for (int i=0;i<stretch.Count;i++)
                {
                    var p=stretch[i];
                    var cls=analysis[i];
                    if (cls.Status==WeeklySampleStatus.Expired || cls.Status==WeeklySampleStatus.Pending || cls.Status==WeeklySampleStatus.Conflict)
                    {
                        current=null;
                        if (!vetoed) activeCycleId=-1;
                        continue;
                    }
                    if (cls.Status==WeeklySampleStatus.ResolvedDrift)
                    {
                        // Preserve raw drifted sample inside the intact cycle so calibration still sees it.
                        if (!vetoed && current!=null) current.Add(p);
                        continue;
                    }
                    if (activeCycleId!=cls.CycleId)
                    {
                        activeCycleId=cls.CycleId;
                        vetoed=false;
                        current=new List<Sample>();
                        cycles.Add(current);
                    }
                    else if (cls.CounterDecreased && !vetoed)
                    {
                        // Match Read's counter_decreased veto through the next real reset.
                        vetoed=true;
                        if (current!=null)
                        {
                            cycles.RemoveAt(cycles.Count-1);
                            current=null;
                        }
                    }
                    if (!vetoed && current!=null) current.Add(p);
                }
                stretch.Clear();
            };
            lock (Gate)
            {
                int revision;
                long boundary;
                var folder=ClockFolder(Folder(root,key),now.UtcTicks,out revision,out boundary);
                // Enumerating distinguishes an absent day from an inaccessible folder.
                var files=new HashSet<string>(Directory.GetFiles(folder,"????-??-??.jsonl"),StringComparer.OrdinalIgnoreCase);
                var stretch=new List<Sample>();
                for (var date=from.UtcDateTime.Date;date<=until.UtcDateTime.Date;date=date.AddDays(1))
                {
                    var path=Path.Combine(folder,date.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)+".jsonl");
                    if (!files.Contains(path)) continue;
                    string error;
                    var saved=ReadFile(path,out error);
                    if (error=="HISTORY_READ_FAILED") return null;
                    if (error!=null) { flushStretch(stretch); continue; }
                    foreach (var p in saved)
                    {
                        if (p.At<from || p.At>=until || p.At.UtcTicks<boundary) continue;
                        stretch.Add(p);
                    }
                }
                flushStretch(stretch);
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
                bool ignored;
                samples = MergeWithExternal(samples, external, lookback, now, origin, false, out ignored);
            }
            var analysis = AnalyzeSamples(samples, origin);
            int lastConfirmedIdx = -1;
            for (int i = samples.Count - 1; i >= 0; i--)
            {
                if (analysis[i].Status == WeeklySampleStatus.Confirmed && analysis[i].ConfirmedReset > nowSec)
                {
                    lastConfirmedIdx = i;
                    break;
                }
            }
            if (lastConfirmedIdx < 0)
            {
                var fallbackReset = officialResetAt.HasValue && !Double.IsNaN(officialResetAt.Value) &&
                    !Double.IsInfinity(officialResetAt.Value) && officialResetAt.Value > nowSec
                    ? officialResetAt.Value : 0d;
                if (fallbackReset <= 0) return null;
                var fallbackStart = origin.AddSeconds(fallbackReset - 7d * 86400d);
                if (fallbackStart >= now || fallbackStart.Year < 2022) return null;
                return new Dictionary<string, object> {
                    { "startAt", fallbackStart.ToString("o", CultureInfo.InvariantCulture) },
                    { "resetAt", fallbackReset },
                    { "kind", "weekly" }
                };
            }
            var activeReset = analysis[lastConfirmedIdx].ConfirmedReset;
            var targetCycleId = analysis[lastConfirmedIdx].CycleId;
            int firstInCycleIdx = lastConfirmedIdx;
            for (int i = lastConfirmedIdx - 1; i >= 0; i--)
            {
                if (analysis[i].Status == WeeklySampleStatus.Confirmed && analysis[i].CycleId == targetCycleId)
                    firstInCycleIdx = i;
            }
            int prevConfirmedIdx = -1;
            for (int i = firstInCycleIdx - 1; i >= 0; i--)
            {
                if (analysis[i].Status == WeeklySampleStatus.Confirmed) { prevConfirmedIdx = i; break; }
            }
            var firstSample = samples[firstInCycleIdx];
            var transition = analysis[firstInCycleIdx].Transition;
            var naturalStart = origin.AddSeconds(activeReset - 7d * 86400d);
            DateTimeOffset startAt;
            string kind;
            if (transition == WeeklyTransitionKind.InCycleReset)
            {
                kind = "in_cycle";
                startAt = firstSample.At;
            }
            else if (transition == WeeklyTransitionKind.EarlyReset)
            {
                kind = "early";
                startAt = prevConfirmedIdx >= 0 && naturalStart > samples[prevConfirmedIdx].At && naturalStart <= firstSample.At
                    ? naturalStart : firstSample.At;
            }
            else if (transition == WeeklyTransitionKind.WeeklyReset)
            {
                kind = "weekly";
                startAt = prevConfirmedIdx >= 0 && naturalStart >= samples[prevConfirmedIdx].At && naturalStart <= firstSample.At
                    ? naturalStart : (naturalStart < now ? naturalStart : firstSample.At);
            }
            else
            {
                kind = "weekly";
                startAt = naturalStart < now && naturalStart.Year >= 2022 ? naturalStart : firstSample.At;
            }
            if (startAt > now)
            {
                if (naturalStart < now && naturalStart.Year >= 2022)
                {
                    startAt = naturalStart;
                    kind = "weekly";
                }
                else if (firstSample.At < now)
                {
                    startAt = firstSample.At;
                    kind = "weekly";
                }
                else return null;
            }
            return new Dictionary<string, object> {
                { "startAt", startAt.ToString("o", CultureInfo.InvariantCulture) },
                { "resetAt", activeReset },
                { "kind", kind }
            };
        }
    }
    #endregion
}
