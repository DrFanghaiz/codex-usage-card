using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        private static bool Update(FileInfo file, Log log)
        {
            var path = file.FullName;
            var previousTail = log.Tail;
            var previousOffset = log.Offset;
            var same = log.Length == file.Length && log.Written == file.LastWriteTimeUtc && log.Created == file.CreationTimeUtc;
            bool reset;
            // Share one handle for identity verification and appended bytes, with no 4 KB read-ahead on a 64-byte check.
            using (var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1))
            {
                // A complete JSON record read at EOF can change if a writer continues that line.
                reset = file.Length < log.Offset ||
                    (log.Offset == file.Length && log.Written != file.LastWriteTimeUtc) ||
                    (log.Created != default(DateTime) && log.Created != file.CreationTimeUtc) || !AnchorMatches(input, log);
                if (same && !reset && log.Anchor != null && log.Offset == file.Length) return false;
                log.Updating = true;
                if (!reset && log.CompleteTokenTail && file.Length > log.Offset)
                {
                    // The final event was already counted. A separately flushed newline
                    // only terminates it; any other continuation needs a fresh parse.
                    input.Seek(log.Offset, SeekOrigin.Begin);
                    var next = input.ReadByte();
                    if (next == '\r') next = input.ReadByte();
                    if (next == '\n') { log.Offset = input.Position; log.CompleteTokenTail = false; }
                    else reset = true;
                }
                if (reset)
                {
                    log.Offset = 0; log.Anchor = null; log.Entries.Clear(); log.Issues.Clear(); log.Snapshots.Clear(); log.TurnRecords.Clear(); log.TurnIssues.Clear(); log.StartedTurns.Clear(); log.CompletedTurns.Clear(); log.AbortedTurns.Clear(); log.TurnActivities.Clear(); log.Previous = null; log.RootTurn = null;
                    log.Model = "unknown"; log.Provider = null; log.Session = null; log.Thread = null; log.Parent = null; log.CurrentTurn = null; log.HistoryStart = 0; log.Subagent = false; log.SeenCounts = false; log.NewRequestSeen = false; log.MetadataAt = null; log.Line = 0;
                    log.InTurn = false; log.TurnSawToken = false; log.PendingTier = TierDefault; log.ActiveTier = TierDefault; log.PendingTierTicks = 0; log.ActiveTierTicks = 0;
                    log.WeeklySamples = null;
                    log.TierChanges = null;
                    log.AccountKey = null;
                    log.PendingRecord = null;
                    log.Compacted = false;
                    log.CompleteTokenTail = false;
                }
                log.Tail = null;
                log.Length = file.Length;
                log.Created = file.CreationTimeUtc;
                log.Written = file.LastWriteTimeUtc;
                input.Seek(log.Offset, SeekOrigin.Begin);
                var buffer = new byte[65536];
                using (var line = new MemoryStream())
                {
                    int read, finalBlockSize = 0;
                    long position = log.Offset;
                    var oversized = false;
                    var skipped = false;
                    var inspected = false;
                    var prefix = new byte[512];
                    int held = 0;
                    string oversizedPrefix = null;
                    while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        finalBlockSize = read;
                        var index = 0;
                        while (index < read)
                        {
                            var newline = Array.IndexOf(buffer, (byte)10, index, read - index);
                            var count = (newline < 0 ? read : newline) - index;
                            if (!inspected)
                            {
                                var take = Math.Min(count, prefix.Length - held);
                                if (held == 0 && (newline >= 0 || take == prefix.Length))
                                    skipped = ResponsePrefix(buffer, index, take);
                                else
                                {
                                    Buffer.BlockCopy(buffer, index, prefix, held, take);
                                    held += take;
                                    if (newline < 0 && held < prefix.Length) { position += count; break; }
                                    skipped = ResponsePrefix(prefix, 0, held);
                                    if (!skipped) line.Write(prefix, 0, held);
                                    index += take; position += take; count -= take;
                                    held = 0;
                                }
                                inspected = true;
                            }
                            if (!skipped && !oversized && line.Length + count > 16777216)
                            {
                                oversized = true;
                                oversizedPrefix = Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)Math.Min(2048, line.Length)).TrimStart('\uFEFF');
                                line.SetLength(0);
                            }
                            if (!skipped && !oversized) line.Write(buffer, index, count);
                            position += count;
                            if (newline < 0) break;
                            position++;
                            log.Line++;
                            if (oversized)
                            {
                                if (IsTokenLine(oversizedPrefix)) log.Issues.Add(ParseIssue(oversizedPrefix, log, "INVALID_TOKEN_EVENT"));
                            }
                            else if (line.Length > 0)
                                Consume(Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)line.Length).TrimStart('\uFEFF'), log);
                            line.SetLength(0);
                            oversized = false;
                            skipped = false;
                            inspected = false;
                            log.Offset = position;
                            index = newline + 1;
                        }
                    }
                    if (held > 0 && !ResponsePrefix(prefix, 0, held)) line.Write(prefix, 0, held);
                    // Only an unfinished token event affects usage; a chat/tool line cannot change token totals.
                    if (oversized)
                    {
                        if (IsTokenLine(oversizedPrefix)) log.Tail = ParseIssue(oversizedPrefix, log, "INVALID_TOKEN_EVENT");
                    }
                    else if (line.Length != 0)
                    {
                        var text = Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)line.Length).TrimStart('\uFEFF');
                        if (IsTokenLine(text))
                        {
                            Dictionary<string, object> record = null;
                            try { record = Parser.DeserializeObject(text) as Dictionary<string, object>; }
                            catch (ArgumentException) { /* The writer may still be filling the record. */ }
                            if (record == null) log.Tail = ParseIssue(text, log, "INVALID_TOKEN_EVENT");
                            else
                            {
                                log.Line++;
                                Consume(text, log, record);
                                log.Offset = position;
                                log.CompleteTokenTail = true;
                            }
                        }
                    }
                    log.Length = Math.Max(log.Length, position);
                    log.AnchorHashed = false;
                    log.Anchor = new byte[(int)Math.Min(64, log.Offset)];
                    var anchorStart = log.Offset - log.Anchor.Length;
                    var blockStart = position - finalBlockSize;
                    if (anchorStart >= blockStart)
                    {
                        if (input.Length < log.Offset) throw new IOException("Usage file changed during scan");
                        Buffer.BlockCopy(buffer, (int)(anchorStart - blockStart), log.Anchor, 0, log.Anchor.Length);
                    }
                    else
                    {
                        input.Seek(anchorStart, SeekOrigin.Begin);
                        if (input.Read(log.Anchor, 0, log.Anchor.Length) != log.Anchor.Length) throw new IOException("Usage file changed during scan");
                    }
                }
            }
            log.Updating = false;
            return !same || reset || previousOffset != log.Offset || !SameTail(previousTail, log.Tail);
        }
        private static bool AnchorMatches(FileStream file, Log log)
        {
            if (log.Anchor == null || log.Offset == 0) return true;
            var tail = new byte[Math.Min(64, log.Offset)];
            file.Seek(log.Offset - tail.Length, SeekOrigin.Begin);
            if (file.Read(tail, 0, tail.Length) != tail.Length) return false;
            if (!log.AnchorHashed) return tail.SequenceEqual(log.Anchor);
            if (!Digest(tail).SequenceEqual(log.Anchor)) return false;
            log.Anchor = tail;
            log.AnchorHashed = false;
            return true;
        }
        private static bool SameTail(Issue a, Issue b)
        {
            return a == null || b == null ? a == b : a.Key == b.Key && a.Code == b.Code && a.At == b.At && a.RootTurn == b.RootTurn;
        }
        [ThreadStatic] private static System.Security.Cryptography.SHA256 threadHash;
        private static System.Security.Cryptography.SHA256 Hasher
        {
            get { return threadHash ?? (threadHash = new System.Security.Cryptography.SHA256CryptoServiceProvider()); }
        }
        private static byte[] Digest(byte[] value) { return Hasher.ComputeHash(value); }
        // Recognize ordinary rollout headers only. Nested, escaped and reordered forms fall back to the JSON parser.
        private static bool ResponsePrefix(byte[] bytes, int start, int count)
        {
            int i = start, end = i + count;
            if (count >= 3 && bytes[i] == 0xef && bytes[i+1] == 0xbb && bytes[i+2] == 0xbf) i += 3;
            if (!Take(bytes, ref i, end, '{')) return false;
            do
            {
                int key, keyLength;
                if (!StringToken(bytes, ref i, end, out key, out keyLength) || !Take(bytes, ref i, end, ':')) return false;
                if (!Literal(bytes, key, keyLength, "type"))
                {
                    if (!SkipHeaderValue(bytes, ref i, end)) return false;
                    continue;
                }
                int value, size;
                if (!StringToken(bytes, ref i, end, out value, out size)) return false;
                return Literal(bytes, value, size, "response_item");
            } while (Take(bytes, ref i, end, ','));
            return false;
        }
        private static bool SkipHeaderValue(byte[] bytes, ref int i, int end)
        {
            // Rollouts may put numeric sequence IDs or routing metadata before the record type.
            var depth = 0;
            var quoted = false;
            for (; i < end; i++)
            {
                var c = bytes[i];
                if (quoted)
                {
                    if (c == '\\') i++;
                    else if (c == '"') quoted = false;
                }
                else if (c == '"') quoted = true;
                else if (c == '{' || c == '[') depth++;
                else if (c == '}' || c == ']') { if (depth == 0) return false; depth--; }
                else if (c == ',' && depth == 0) return true;
            }
            return false;
        }
        private static bool Take(byte[] bytes, ref int i, int end, char c)
        {
            while (i < end && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\r')) i++;
            if (i == end || bytes[i] != c) return false;
            i++; return true;
        }
        private static bool StringToken(byte[] bytes, ref int i, int end, out int start, out int length)
        {
            start = i; length = 0;
            if (!Take(bytes, ref i, end, '"')) return false;
            start = i;
            while (i < end && bytes[i] != '"' && bytes[i] != '\\') i++;
            length = i - start;
            return i < end && bytes[i++] == '"';
        }
        private static bool Literal(byte[] bytes, int start, int length, string value)
        {
            if (length != value.Length) return false;
            for (int n = 0; n < length; n++) if (bytes[start+n] != value[n]) return false;
            return true;
        }
        private static bool IsTokenLine(string line)
        {
            return line != null && Regex.IsMatch(line, @"\A\s*\{[^\r\n]{0,256}""type""\s*:\s*""event_msg""") &&
                Regex.IsMatch(line, @"""payload""\s*:\s*\{\s*""type""\s*:\s*""token_count""");
        }
        private static DateTime? EventDay(string text)
        {
            DateTimeOffset time;
            return DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.None, out time)
                ? (DateTime?)time.UtcDateTime.Date : null;
        }
        private static Issue ParseIssue(string line, Log log, string code)
        {
            var match = Regex.Match(line ?? "", @"""timestamp""\s*:\s*""([^""]+)""");
            var day = match.Success ? EventDay(match.Groups[1].Value) : null;
            DateTimeOffset at;
            DateTimeOffset.TryParse(match.Success ? match.Groups[1].Value : null, CultureInfo.InvariantCulture, DateTimeStyles.None, out at);
            return new Issue { Code = code, Key = (log.Thread ?? "file:" + log.FileId) + "/" + log.Line.ToString(CultureInfo.InvariantCulture) + "/" + (match.Success ? Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(match.Groups[1].Value))) : "unknown"),
                Day = day, At = at, Line = log.Line, RootTurn = log.RootTurn };
        }
        private static bool OfficialWindow(object raw)
        {
            var window = raw as Dictionary<string, object>;
            if (window == null) return false;
            double used, minutes, reset;
            return Number(window, "used_percent", out used) && used >= 0 && used <= 100 &&
                Number(window, "window_minutes", out minutes) && (minutes == 300 || minutes == 10080) &&
                Number(window, "resets_at", out reset) && reset > 0;
        }
        private static bool Number(Dictionary<string, object> data, string key, out double value)
        {
            value = 0;
            object raw;
            if (!data.TryGetValue(key, out raw) || !(raw is int || raw is long || raw is decimal || raw is double)) return false;
            value = Convert.ToDouble(raw, CultureInfo.InvariantCulture);
            return !Double.IsNaN(value) && !Double.IsInfinity(value);
        }
        private static bool OfficialEvent(Log log, Dictionary<string, object> data, out bool excluded)
        {
            excluded = false;
            if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai") { excluded = true; return false; }
            if (log.Provider != "openai") return false;
            object raw;
            var limits = data.TryGetValue("rate_limits", out raw) ? raw as Dictionary<string, object> : null;
            var plan = limits == null ? "" : StringValue(limits, "plan_type");
            if (plan == "api" || plan == "apikey") { excluded = true; return false; }
            if (IsSubscriptionPlan(plan)) return true;
            // plan_type can be null while the same event still carries an explicit official Codex quota window.
            if (!String.IsNullOrEmpty(plan) || limits == null || StringValue(limits, "limit_id") != "codex") return false;
            return (limits.TryGetValue("primary", out raw) && OfficialWindow(raw)) ||
                (limits.TryGetValue("secondary", out raw) && OfficialWindow(raw));
        }
        private static bool IsSubscriptionPlan(string plan)
        {
            switch (plan)
            {
                case "free": case "go": case "plus": case "pro":
                case "team": case "business": case "enterprise": case "edu":
                    return true;
                default:
                    return false;
            }
        }
        private static bool TryLogWindow(Dictionary<string, object> limits, string slot, DateTimeOffset at, out double used, out double minutes, out double reset)
        {
            used = minutes = reset = 0;
            object raw;
            var window = limits.TryGetValue(slot, out raw) ? raw as Dictionary<string, object> : null;
            return window != null && Number(window, "window_minutes", out minutes) && (minutes == 10080 || minutes == 300) &&
                Number(window, "used_percent", out used) && used >= 0 && used <= 100 &&
                Number(window, "resets_at", out reset) && reset > at.ToUnixTimeSeconds();
        }
        private static void ObserveWeeklyLogQuota(Log log, Dictionary<string, object> data, string timestamp, DateTimeOffset at)
        {
            if (log.Provider != "openai" || (log.Subagent && !log.NewRequestSeen && log.HistoryStart >= log.Line)) return;
            object raw;
            var limits = data.TryGetValue("rate_limits", out raw) ? raw as Dictionary<string, object> : null;
            if (limits == null || StringValue(limits, "limit_id") != "codex") return;
            var plan = StringValue(limits, "plan_type");
            if ((!String.IsNullOrEmpty(plan) && !IsSubscriptionPlan(plan)) ||
                !Regex.IsMatch(timestamp, @"(?:Z|[+-]\d{2}:\d{2})\z", RegexOptions.IgnoreCase)) return;
            double primary, secondary, pm, sm, pr, sr;
            var hasPrimary = TryLogWindow(limits, "primary", at, out primary, out pm, out pr);
            var hasSecondary = TryLogWindow(limits, "secondary", at, out secondary, out sm, out sr);
            if (!hasPrimary && !hasSecondary || hasPrimary && hasSecondary && pm == sm) return;
            var sample = new WeeklyLogSample { UtcTicks = at.UtcTicks, Used = Double.NaN, Balance = Double.NaN };
            if (hasPrimary && pm == 10080) { sample.Used = primary; sample.Reset = pr; }
            if (hasSecondary && sm == 10080) { sample.Used = secondary; sample.Reset = sr; }
            if (hasPrimary && pm == 300) sample.ShortReset = primary >= 100 ? pr : -pr;
            if (hasSecondary && sm == 300) sample.ShortReset = secondary >= 100 ? sr : -sr;
            var credits = limits.TryGetValue("credits", out raw) ? raw as Dictionary<string, object> : null;
            double balance;
            if (log.AccountKey != null && credits != null && !(credits.TryGetValue("unlimited", out raw) && Object.Equals(raw, true)) &&
                (Number(credits, "balance", out balance) || Double.TryParse(StringValue(credits, "balance"),
                    NumberStyles.Float, CultureInfo.InvariantCulture, out balance)) && Math.Abs(balance) <= 9007199254740991L)
                sample.Balance = balance;
            var samples = log.WeeklySamples ?? (log.WeeklySamples = new List<WeeklyLogSample>());
            if (samples.Count == 0 || !samples[samples.Count - 1].Equals(sample))
                samples.Add(sample);
        }
        private static void ApplyServiceTier(Log log, byte tier, string timestamp)
        {
            DateTimeOffset at;
            log.PendingTier = tier;
            log.PendingTierTicks = DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ? at.UtcTicks : 0L;
            if (!log.InTurn || !log.TurnSawToken) ActivateServiceTier(log, timestamp);
        }
        private static void ActivateServiceTier(Log log, string timestamp)
        {
            if (log.ActiveTier == log.PendingTier && log.ActiveTierTicks == log.PendingTierTicks) return;
            log.ActiveTier = log.PendingTier;
            log.ActiveTierTicks = log.PendingTierTicks;
            // Descendants inherit the active tier at the time of their usage.
            DateTimeOffset at;
            if (!DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out at) || at.UtcTicks == 0) return;
            var changes = log.TierChanges ?? (log.TierChanges = new List<TierChange>());
            var change = new TierChange { UtcTicks = at.UtcTicks, Tier = log.ActiveTier };
            if (changes.Count > 0 && changes[changes.Count - 1].UtcTicks == change.UtcTicks)
                changes[changes.Count - 1] = change;
            else if (changes.Count == 0 || changes[changes.Count - 1].Tier != change.Tier)
                changes.Add(change);
        }
        private static readonly Regex UsageMarker = new Regex(@"""(?:session_meta|compacted|turn_(?:context|started|complete|aborted)|token_(?:count|usage_record)|task_(?:started|complete)|thread_settings_applied)""", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static void Consume(string line, Log log, Dictionary<string, object> record = null)
        {
            if (log.PendingRecord != null && log.Line != log.RecordLine + 1) log.PendingRecord = null;
            if (record == null && log.PendingRecord == null && !UsageMarker.IsMatch(line)) return;
            try
            {
                var root = record ?? Parser.DeserializeObject(line) as Dictionary<string, object>;
                if (root == null) return;
                object raw;
                var data = root.TryGetValue("payload", out raw) ? raw as Dictionary<string, object> : null;
                if (data == null) return;
                var type = StringValue(root, "type");
                var replayedHistory = log.Subagent && log.Line <= log.HistoryStart;
                Entry compression = null;
                if (log.PendingRecord != null)
                {
                    // Only the marker and Codex's context restoration records can bridge the
                    // response and the first post-compaction snapshot, even across file appends.
                    if (!log.Compacted && type == "compacted")
                    {
                        log.Compacted = true;
                        log.RecordLine = log.Line;
                        return;
                    }
                    if (log.Compacted && (type == "world_state" || type == "turn_context" ||
                        (type == "event_msg" && StringValue(data, "type") == "thread_settings_applied")))
                        log.RecordLine = log.Line;
                    else
                    {
                        if (log.Compacted) compression = log.PendingRecord;
                        log.PendingRecord = null;
                    }
                }
                if (type == "session_meta")
                {
                    // Replayed parent session_meta lines inside a subagent's declared history must not overwrite its own identity.
                    if (replayedHistory)
                    {
                        if (String.IsNullOrEmpty(log.Provider))
                        {
                            log.Provider = StringValue(data, "model_provider");
                            if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai") log.Provider = "other";
                        }
                        return;
                    }
                    log.Provider = StringValue(data, "model_provider");
                    // Paginated rollouts can omit account_scoped while retaining the original creator.
                    var creator = data.TryGetValue("creator_account_id", out raw) ? raw as string : null;
                    var scoped = data.TryGetValue("account_scoped", out raw) ? object.Equals(raw, true) : log.Provider == "openai";
                    var owner = scoped && !String.IsNullOrWhiteSpace(creator) ? AccountFingerprint(creator) : null;
                    if (log.Line == 1) log.AccountKey = owner;
                    else if (log.AccountKey != owner) log.AccountKey = null;
                    if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai") log.Provider = "other";
                    DateTimeOffset created;
                    log.MetadataAt = DateTimeOffset.TryParse(StringValue(data, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.None, out created) ? (DateTimeOffset?)created : null;
                    var session = StringValue(data, "session_id");
                    if (String.IsNullOrEmpty(session)) session = StringValue(data, "id");
                    log.Session = Regex.IsMatch(session, @"\A[A-Za-z0-9-]{1,80}\z") ? session : null;
                    var thread = StringValue(data, "id");
                    log.Thread = Regex.IsMatch(thread, @"\A[A-Za-z0-9-]{1,80}\z") ? thread : log.Session;
                    var parent = StringValue(data, "parent_thread_id");
                    log.Parent = Regex.IsMatch(parent, @"\A[A-Za-z0-9-]{1,80}\z") ? parent : null;
                    var source = data.TryGetValue("source", out raw) ? raw as Dictionary<string, object> : null;
                    log.Subagent = source != null && source.TryGetValue("subagent", out raw) && (raw is string || raw is Dictionary<string, object>);
                    double ordinal;
                    log.HistoryStart = Number(data, "subagent_history_start_ordinal", out ordinal) && ordinal >= 1 && ordinal <= Int32.MaxValue && ordinal == Math.Truncate(ordinal) ? (int)ordinal : 0;
                    var metaTier = StringValue(data, "service_tier");
                    if (!String.IsNullOrEmpty(metaTier)) ApplyServiceTier(log, ParseTier(metaTier), StringValue(root, "timestamp"));
                    return;
                }
                if (type == "event_msg" && StringValue(data, "type") == "thread_settings_applied")
                {
                    if (replayedHistory) return;
                    var settings = data.TryGetValue("thread_settings", out raw) ? raw as Dictionary<string, object> : null;
                    if (settings != null)
                    {
                        var rawTier = StringValue(settings, "service_tier");
                        if (!String.IsNullOrEmpty(rawTier)) ApplyServiceTier(log, ParseTier(rawTier), StringValue(root, "timestamp"));
                        if (log.Model == "unknown")
                        {
                            var settingsModel = StringValue(settings, "model");
                            if (Regex.IsMatch(settingsModel, @"\A[A-Za-z0-9._:/-]{1,100}\z")) log.Model = settingsModel;
                        }
                    }
                    return;
                }
                if (type == "turn_context")
                {
                    var model = StringValue(data, "model");
                    log.Model = Regex.IsMatch(model, @"\A[A-Za-z0-9._:/-]{1,100}\z") ? model : "unknown";
                    var rootTurn = StringValue(data, "root_turn_id");
                    if (ValidTurnId(rootTurn)) { log.RootTurn = rootTurn; log.StartedTurns.Add(rootTurn); }
                    var turnId = StringValue(data, "turn_id");
                    if (ValidTurnId(turnId) && turnId != log.CurrentTurn)
                    {
                        log.CurrentTurn = turnId;
                        log.InTurn = true;
                        log.TurnSawToken = false;
                        if (!replayedHistory) ActivateServiceTier(log, StringValue(root, "timestamp"));
                    }
                    var tcTier = StringValue(data, "service_tier");
                    if (String.IsNullOrEmpty(tcTier))
                    {
                        var collab = data.TryGetValue("collaboration_mode", out raw) ? raw as Dictionary<string, object> : null;
                        var collabSettings = collab != null && collab.TryGetValue("settings", out raw) ? raw as Dictionary<string, object> : null;
                        if (collabSettings != null) tcTier = StringValue(collabSettings, "service_tier");
                    }
                    if (!String.IsNullOrEmpty(tcTier) && !replayedHistory)
                        ApplyServiceTier(log, ParseTier(tcTier), StringValue(root, "timestamp"));
                    return;
                }
                if (type == "event_msg" && (StringValue(data, "type") == "task_started" || StringValue(data, "type") == "turn_started"))
                {
                    log.InTurn = true;
                    log.TurnSawToken = false;
                    if (!replayedHistory) ActivateServiceTier(log, StringValue(root, "timestamp"));
                    var rootTurn = StringValue(data, "root_turn_id");
                    log.RootTurn = ValidTurnId(rootTurn) ? rootTurn : null;
                    var operation = StringValue(data, "turn_id");
                    if (ValidTurnId(operation)) log.CurrentTurn = operation;
                    if (log.RootTurn != null) {
                        log.StartedTurns.Add(log.RootTurn);
                        if (ValidTurnId(operation)) SetTurnActivity(log, log.RootTurn, operation, StringValue(root, "timestamp"), true);
                    }
                    DateTimeOffset started;
                    if (log.MetadataAt.HasValue && DateTimeOffset.TryParse(StringValue(root, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.None, out started) && started >= log.MetadataAt.Value)
                        log.NewRequestSeen = true;
                    return;
                }
                if (type == "event_msg" && (StringValue(data, "type") == "task_complete" || StringValue(data, "type") == "turn_complete" || StringValue(data, "type") == "turn_aborted"))
                {
                    log.InTurn = false;
                    log.TurnSawToken = false;
                    if (!replayedHistory) ActivateServiceTier(log, StringValue(root, "timestamp"));
                    var rootTurn = StringValue(data, "root_turn_id");
                    var operation = StringValue(data, "turn_id");
                    if (ValidTurnId(rootTurn) && ValidTurnId(operation)) SetTurnActivity(log, rootTurn, operation, StringValue(root, "timestamp"), false);
                    if (ValidTurnId(rootTurn) && rootTurn == operation)
                    {
                        if (StringValue(data, "type") == "turn_aborted") log.AbortedTurns.Add(rootTurn);
                        else log.CompletedTurns.Add(rootTurn);
                    }
                    return;
                }
                if (type == "token_usage_record")
                {
                    log.PendingRecord = null;
                    log.Compacted = false;
                    var rootTurn = StringValue(data, "root_turn_id");
                    var thread = StringValue(data, "thread_id");
                    var response = data.TryGetValue("response_id", out raw) ? raw as string : null;
                    var usage = Counts.Parse(data.TryGetValue("usage", out raw) ? raw : null);
                    if (ValidTurnId(rootTurn) && ValidTurnId(thread) && !String.IsNullOrWhiteSpace(response) && response.Length <= 200 && usage != null)
                    {
                        var digest = Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(response)));
                        log.TurnRecords.Add(new TurnRecord { Root = rootTurn, Thread = thread, Response = digest, Key = usage.Key });
                        DateTimeOffset at;
                        if (!replayedHistory && thread == log.Thread && log.Previous != null && usage.Total > 0 &&
                            DateTimeOffset.TryParse(StringValue(root, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.None, out at))
                        {
                            var model = StringValue(data, "model");
                            log.RecordLine = log.Line;
                            log.PendingRecord = new Entry { At = at.ToUniversalTime(), Key = "compaction/" + digest, Usage = usage,
                                Model = Regex.IsMatch(model, @"\A[A-Za-z0-9._:/-]{1,100}\z") ? model : log.Model,
                                Thread = thread, RootTurn = rootTurn, LastKey = usage.Key, HasBaseline = true,
                                ServiceTier = log.ActiveTier, TierAtTicks = log.ActiveTierTicks };
                        }
                    }
                    else if (ValidTurnId(rootTurn)) log.TurnIssues.Add(new Issue { Code = "INVALID_TOKEN_EVENT", Key = log.FileId + "/turn/" + log.Line, RootTurn = rootTurn });
                    return;
                }
                if (type != "event_msg" || StringValue(data, "type") != "token_count") return;
                var timestamp = StringValue(root, "timestamp");
                DateTimeOffset stamp;
                var hasStamp = DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out stamp);
                if (hasStamp && !LocalOnly) ObserveWeeklyLogQuota(log, data, timestamp, stamp);
                var info = data.TryGetValue("info", out raw) ? raw as Dictionary<string, object> : null;
                if (info == null) return; // A limit-only update reports no token consumption.
                var day = hasStamp ? (DateTime?)stamp.UtcDateTime.Date : null;
                var total = Counts.Parse(info.TryGetValue("total_token_usage", out raw) ? raw : null);
                var current = Counts.Parse(info.TryGetValue("last_token_usage", out raw) ? raw : null);
                var previous = log.Previous;
                if (total == null) { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); return; }
                var totalKey = total.Key;
                var eventSuffix = (hasStamp ? timestamp : Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(timestamp)))) + "/" + totalKey;
                var eventKey = log.Thread == null ? eventSuffix : log.Thread + "/" + eventSuffix;
                // Only declared history from before the child existed belongs to its parent.
                var historyKey = log.Thread != null && log.Parent != null && log.Thread != log.Parent && log.Subagent &&
                    !log.NewRequestSeen && log.HistoryStart >= log.Line && hasStamp && log.MetadataAt.HasValue && stamp < log.MetadataAt.Value
                    ? log.Parent + "/" + eventSuffix : null;
                var fingerprintTotal = Counts.Fingerprint(info.TryGetValue("total_token_usage", out raw) ? raw : null, total);
                var fingerprintLast = Counts.Fingerprint(info.TryGetValue("last_token_usage", out raw) ? raw : null, current);
                var snapshot = new Snapshot { Session = log.Session, Thread = log.Thread, Parent = log.Parent, Key = totalKey, At = stamp, EventKey = eventKey, HistoryKey = historyKey,
                    Fingerprint = fingerprintTotal != null && fingerprintLast != null ? fingerprintTotal + fingerprintLast : null,
                    Startup = !log.SeenCounts && !log.NewRequestSeen && log.MetadataAt.HasValue && log.Thread != null && log.Parent != null && log.Parent != log.Thread && log.Subagent && log.HistoryStart >= log.Line };
                log.SeenCounts = true;
                if (hasStamp) log.Snapshots.Add(snapshot);
                log.Previous = total;
                if (previous != null && total.SameTokens(previous))
                {
                    // Compression can leave the cumulative counters unchanged. The reported last
                    // total may be the new context length, so check actual input/output instead.
                    bool ignored;
                    if (compression != null && current != null && current.Total == 0 && hasStamp && stamp >= compression.At &&
                        (LocalOnly || OfficialEvent(log, data, out ignored)) &&
                        !log.TurnRecords.Take(log.TurnRecords.Count - 1).Any(r => compression.Key.EndsWith(r.Response, StringComparison.Ordinal)))
                    {
                        log.Entries.Add(compression);
                        log.TurnSawToken = true;
                    }
                    return;
                }
                var hasBaseline = previous != null && total.Input >= previous.Input && total.Cached >= previous.Cached && total.Output >= previous.Output;
                Counts delta;
                if (hasBaseline)
                    delta = new Counts { Input = total.Input - previous.Input, Cached = total.Cached - previous.Cached, Output = total.Output - previous.Output,
                        Written = total.WriteKnown && previous.WriteKnown && total.Written >= previous.Written ? total.Written - previous.Written : 0,
                        WriteKnown = total.WriteKnown && previous.WriteKnown && total.Written >= previous.Written };
                else if (current != null) delta = current;
                else { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); return; }
                if (!delta.WriteKnown && current != null && current.WriteKnown && current.SameTokens(delta))
                { delta.Written = current.Written; delta.WriteKnown = true; }
                if (delta.Cached > delta.Input || delta.Written > delta.Input - delta.Cached) { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); return; }
                if (delta.Total == 0) return;
                var key = eventKey;
                bool excluded;
                if (!LocalOnly && !OfficialEvent(log, data, out excluded))
                {
                    if (!excluded) log.Issues.Add(new Issue { Code = "SOURCE_UNCONFIRMED", Key = key, Day = day, At = stamp, Missing = delta.Total, Line = log.Line, RootTurn = log.RootTurn });
                    return;
                }
                if (!day.HasValue) { log.Issues.Add(ParseIssue(line, log, "INVALID_TIMESTAMP")); return; }
                if (!hasBaseline && (current == null || !total.SameTokens(current)))
                    log.Issues.Add(new Issue { Code = "BASELINE_MISSING", Key = key, Day = day, Before = true, NeedsBaseline = true, Line = log.Line,
                        Missing = current == null ? (long?)null : Math.Max(0, total.Total - current.Total), Session = log.Session, At = stamp, RootTurn = log.RootTurn,
                        BaselineKey = current != null && total.Input >= current.Input && total.Cached >= current.Cached && total.Output >= current.Output ?
                            new Counts { Input = total.Input - current.Input, Cached = total.Cached - current.Cached, Output = total.Output - current.Output }.Key : null });
                snapshot.ConfirmedConsumption = true;
                log.TurnSawToken = true;
                log.Entries.Add(new Entry { At = stamp.ToUniversalTime(), Model = log.Model, Usage = delta, Key = key, HasBaseline = hasBaseline || (current != null && total.SameTokens(current)), RootTurn = log.RootTurn, Thread = log.Thread, LastKey = current == null ? null : current.Key, ServiceTier = log.ActiveTier, TierAtTicks = log.ActiveTierTicks });
            }
            catch (ArgumentException) { if (IsTokenLine(line)) log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); }
            catch (InvalidOperationException) { if (IsTokenLine(line)) log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); }
        }
    }
}
