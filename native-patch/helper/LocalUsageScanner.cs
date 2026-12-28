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
        // A token_count line often ends in the same rate-limit JSON. Include
        // the counters and timestamp in the normal bounded append check.
        private const int AnchorBytes = 1024;
        private struct ReadRange { public long End; public byte[] Hash; }
        // An unchanged tail does not prove that an append left earlier counters
        // intact. Recheck small files on growth. For large files schedule one
        // pass per index interval, without postponing it on further appends.
        private static bool PrefixMatches(FileStream input, Log log, bool checkNow)
        {
            if (log.Length == 0 || (!checkNow && log.VerifyAfter == 0)) return true;
            if (log.Ranges.Count == 0 || log.Ranges[log.Ranges.Count-1].End != log.Length) return false;
            bool headerOnly = false;
            if (log.Length > 1024*1024)
            {
                long now = DateTime.UtcNow.Ticks;
                long delay = IndexIntervalMs * TimeSpan.TicksPerMillisecond;
                if (log.VerifyAfter == 0) log.VerifyAfter = now + delay;
                headerOnly = log.VerifyAfter > now && log.VerifyAfter <= now + delay;
                if (headerOnly && !checkNow) return true;
            }
            var buffer = new byte[Math.Min(log.Length,65536)];
            input.Position = 0;
            using (var hash = new System.Security.Cryptography.SHA256CryptoServiceProvider())
            foreach (var range in log.Ranges)
            {
                if (headerOnly && range.End > 65536) return true;
                hash.Initialize();
                while (input.Position < range.End)
                {
                    int size = input.Read(buffer,0,(int)Math.Min(buffer.Length,range.End-input.Position));
                    if (size == 0) return false;
                    hash.TransformBlock(buffer,0,size,null,0);
                }
                hash.TransformFinalBlock(buffer,0,0);
                if (!range.Hash.SequenceEqual(hash.Hash)) return false;
            }
            log.VerifyAfter = 0;
            return true;
        }
        // Read a single raw byte stream via Windows 11's system libarchive. Do not
        // extract paths or permit libarchive's external decompressor fallback.
        private sealed class ZstdReader : IDisposable
        {
            private IntPtr handle;
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern IntPtr archive_read_new();
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern int archive_read_support_filter_zstd(IntPtr reader);
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern int archive_read_support_format_raw(IntPtr reader);
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern int archive_read_open_filename_w(IntPtr reader, [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] string path, UIntPtr size);
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern int archive_read_next_header(IntPtr reader, out IntPtr entry);
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern int archive_filter_code(IntPtr reader, int index);
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern IntPtr archive_read_data(IntPtr reader, [System.Runtime.InteropServices.Out] byte[] buffer, UIntPtr size);
            [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
            [System.Runtime.InteropServices.DllImport("archiveint.dll", CallingConvention=System.Runtime.InteropServices.CallingConvention.Cdecl, ExactSpelling=true)]
            private static extern int archive_read_free(IntPtr reader);
            public ZstdReader(string path)
            {
                try
                {
                    handle = archive_read_new();
                    IntPtr entry;
                    if (handle == IntPtr.Zero || archive_read_support_filter_zstd(handle) != 0 ||
                        archive_read_support_format_raw(handle) != 0 ||
                        archive_read_open_filename_w(handle, path, new UIntPtr(65536u)) != 0 ||
                        archive_read_next_header(handle, out entry) != 0 || archive_filter_code(handle, 0) != 14)
                        throw new IOException("Invalid Zstandard session");
                }
                catch (DllNotFoundException error) { throw new IOException("Zstandard reader unavailable", error); }
                catch (EntryPointNotFoundException error) { Dispose(); throw new IOException("Zstandard reader unavailable", error); }
                catch (IOException) { Dispose(); throw; }
            }
            public int Read(byte[] buffer)
            {
                var read = archive_read_data(handle, buffer, new UIntPtr((uint)buffer.Length)).ToInt64();
                if (read < 0) throw new IOException("Damaged Zstandard session");
                return (int)read;
            }
            public void Dispose()
            {
                if (handle != IntPtr.Zero) archive_read_free(handle);
                handle = IntPtr.Zero;
            }
        }
        private static bool Update(FileInfo file, Log log, long activityBaseline = 0)
        {
            var path = file.FullName;
            var previousTail = log.Tail;
            var previousOffset = log.Offset;
            var pendingVerification = log.VerifyAfter != 0;
            var same = log.Length == file.Length && log.Written == file.LastWriteTimeUtc && log.Created == file.CreationTimeUtc;
            bool reset;
            bool packed = path.EndsWith(".jsonl.zst", StringComparison.OrdinalIgnoreCase);
            // Codex publishes immutable compressed files. Check the saved physical
            // tail once on index reload; never seek inside a compressed frame.
            if (packed && same && log.Anchor != null && !log.AnchorHashed &&
                (DateTime.UtcNow-log.Written).Duration() >= TimeSpan.FromSeconds(2)) return false;
            // Share one handle for identity verification and appended bytes without read-ahead.
            using (var input = new FileStream(path, FileMode.Open, FileAccess.Read, packed ? FileShare.Read : FileShare.ReadWrite | FileShare.Delete, 1))
            {
                // A complete JSON record read at EOF can change if a writer continues that line.
                // Two rapid same-size rewrites can share a filesystem timestamp.
                // Recheck recent files while that timestamp is still ambiguous.
                var recent = same && (DateTime.UtcNow-log.Written).Duration() < TimeSpan.FromSeconds(2);
                if (same && !recent && pendingVerification && log.PendingFrame!=null &&
                    VerifiedFrames[LocalOnly ? 1 : 0].Contains(log.PendingFrame)) log.VerifyAfter=0;
                reset = packed ? (!same || log.Anchor == null || !AnchorMatches(input, log, true)) : file.Length < log.Length ||
                    (log.Offset == file.Length && log.Written != file.LastWriteTimeUtc) ||
                    (log.Created != default(DateTime) && log.Created != file.CreationTimeUtc) || !AnchorMatches(input, log, same) ||
                    !PrefixMatches(input, log, recent || file.Length > log.Length);
                // An older frame can remember a pending response but not its predecessors.
                if (!log.SeenCounts && file.Length>log.Length && (log.ReplayLegacyPrefix ||
                    log.TurnRecords.Count>0 && log.PrefixRecords==null && !log.PrefixCorrupt)) reset=true;
                // Persist a completed deferred pass even when no bytes were appended.
                if (same && !reset && log.Anchor != null && log.Offset == file.Length)
                    return pendingVerification && log.VerifyAfter == 0;
                log.PendingFrame=null;
                log.Updating = true;
                if (!reset && log.CompleteTokenTail && file.Length > log.Offset)
                {
                    // The final event was already counted. A separately flushed newline
                    // only terminates it; any other continuation needs a fresh parse.
                    input.Seek(log.Offset, SeekOrigin.Begin);
                    var next = input.ReadByte();
                    if (next == '\r') next = input.ReadByte();
                    if (next == '\n')
                    {
                        log.Offset = input.Position;
                        log.CompleteTokenTail = false;
                        if (log.LineEnds != null) log.LineEnds[log.Line-1] = log.Offset;
                    }
                    else reset = true;
                }
                string parsedPageId, parsedThreadPrefix;
                bool invalidRollout;
                ParseRolloutName(path, out parsedPageId, out parsedThreadPrefix, out invalidRollout);
                if (reset)
                {
                    log.ColdFrame=null;
                    log.BaseEntries=log.BaseSnapshots=log.BaseRecords=log.BaseSamples=0;
                    log.BaseLines=0;
                    log.LineEnds=null;
                    log.Ranges.Clear();
                    log.VerifyAfter = 0;
                    log.Length = 0;
                    log.Offset = 0; log.Anchor = null; log.Entries.Clear(); log.Issues.Clear(); log.Snapshots.Clear(); log.TurnRecords.Clear(); log.TurnIssues.Clear(); log.StartedTurns.Clear(); log.CompletedTurns.Clear(); log.AbortedTurns.Clear(); log.TurnActivities.Clear(); log.Previous = null; log.RootTurn = null;
                    log.Model = "unknown"; log.Provider = null; log.Session = null; log.Thread = null; log.PageId = invalidRollout ? "" : parsedPageId; log.Parent = null; log.ForkedFrom = null; log.HistoryBaseThread = null; log.HistoryBaseSession = null; log.LineageConflict = false; log.CurrentTurn = null; log.HistoryStart = 0; log.Subagent = false; log.SeenCounts = false; log.NewRequestSeen = false; log.MetadataAt = null; log.Line = 0;
                    log.InTurn = false; log.TurnSawToken = false; log.PendingTier = TierDefault; log.ActiveTier = TierDefault; log.PendingTierTicks = 0; log.ActiveTierTicks = 0;
                    log.WeeklySamples = null;
                    log.TierChanges = null;
                    log.AccountKey = null;
                    log.LegacyOwner = false;
                    log.OwnRoots.Clear(); log.OfficialRoots.Clear(); log.ExcludedRoots.Clear(); log.DeferredCompressions.Clear();
                    log.PendingRecord = null;
                    log.PendingUsesTurnTier = false;
                    log.PrefixRecords = null;
                    log.PrefixResponseSet = null;
                    log.BaselineRecords = null;
                    log.PrefixCorrupt = false;
                    log.ReplayLegacyPrefix = false;
                    log.HistoryEndOrdinal = log.HistoryEndOffset = null;
                    log.Compacted = false;
                    log.CompleteTokenTail = false;
                }
                log.RolloutThreadPrefix = parsedThreadPrefix;
                log.RolloutNameInvalid = invalidRollout;
                if (log.PageId == null) log.PageId = invalidRollout ? "" : parsedPageId;
                if (log.Neutral) log.FrameExtVersion = 5;
                if (log.Neutral && log.Line==0) log.LineEnds=new List<long>();
                log.Tail = null;
                var previousLength = log.Length;
                log.Length = file.Length;
                log.Created = file.CreationTimeUtc;
                log.Written = file.LastWriteTimeUtc;
                input.Seek(log.Offset, SeekOrigin.Begin);
                var buffer = new byte[65536];
                using (var archive = packed ? new ZstdReader(path) : null)
                using (var line = new MemoryStream())
                using (var rangeHash = new System.Security.Cryptography.SHA256CryptoServiceProvider())
                {
                    // CompleteTokenTail consumed a separate CRLF or LF above.
                    if (log.Offset > previousLength)
                    {
                        int length = (int)(log.Offset - previousLength);
                        rangeHash.TransformBlock(new byte[]{13,10},2-length,length,null,0);
                    }
                    int read, finalBlockSize = 0;
                    long position = log.Offset;
                    var oversized = false;
                    var skipped = false;
                    var inspected = false;
                    var prefix = new byte[512];
                    int held = 0;
                    string oversizedPrefix = null;
                    while ((read = packed ? archive.Read(buffer) : input.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        // An unfinished previous line is parsed again but was already hashed.
                        int skip = (int)Math.Min(read,Math.Max(0,previousLength-position));
                        if (!packed && skip < read) rangeHash.TransformBlock(buffer,skip,read-skip,null,0);
                        // Keep the session owner and initial model cheaply verifiable
                        // even when the rest of this rollout spans many megabytes.
                        if (!packed && log.Ranges.Count == 0 && position == 0)
                        {
                            rangeHash.TransformFinalBlock(buffer,0,0);
                            log.Ranges.Add(new ReadRange { End=read, Hash=rangeHash.Hash });
                            rangeHash.Initialize();
                        }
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
                            if (log.LineEnds!=null) log.LineEnds.Add(position);
                            if (oversized)
                            {
                                if (IsTokenLine(oversizedPrefix)) log.Issues.Add(ParseIssue(oversizedPrefix, log, "INVALID_TOKEN_EVENT"));
                            }
                            else if (line.Length > 0)
                                Consume(Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)line.Length).TrimStart('\uFEFF'), log, position);
                            // Reconstruct cumulative counters and pending compaction state,
                            // but only newly completed lines may wake an idle worker.
                            if (position <= activityBaseline)
                            {
                                log.Entries.Clear();
                                log.DeferredCompressions.Clear();
                            }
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
                                if (log.LineEnds!=null) log.LineEnds.Add(position);
                                Consume(text, log, position, record);
                                log.Offset = position;
                                log.CompleteTokenTail = true;
                            }
                        }
                    }
                    if (log.RolloutThreadPrefix != null && (log.Line > 0 || log.Tail != null) && log.Thread != log.RolloutThreadPrefix)
                    {
                        log.LineageConflict = true;
                        log.PageId = "";
                        log.ForkedFrom = null;
                        log.HistoryBaseThread = null;
                        log.HistoryBaseSession = null;
                    }
                    if (packed)
                    {
                        // Persist physical offsets so subsequent scans reuse the same index.
                        log.Offset = log.Length;
                        log.AnchorHashed = false;
                        log.Anchor = new byte[(int)Math.Min(AnchorBytes, log.Length)];
                        input.Seek(-log.Anchor.Length, SeekOrigin.End);
                        if (input.Length != log.Length || input.Read(log.Anchor, 0, log.Anchor.Length) != log.Anchor.Length)
                            throw new IOException("Usage archive changed during scan");
                        log.Updating = false;
                        return true;
                    }
                    if (position < log.Length) throw new IOException("Usage file changed during scan");
                    log.Length = position;
                    if (position > previousLength && log.Ranges[log.Ranges.Count-1].End != position)
                    {
                        rangeHash.TransformFinalBlock(buffer,0,0);
                        log.Ranges.Add(new ReadRange { End=position, Hash=rangeHash.Hash });
                    }
                    log.AnchorHashed = false;
                    log.Anchor = new byte[(int)Math.Min(AnchorBytes, log.Offset)];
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
        private static bool AnchorMatches(FileStream file, Log log, bool unchanged)
        {
            if (log.Anchor == null || log.Offset == 0) return true;
            var tail = new byte[Math.Min(AnchorBytes, log.Offset)];
            file.Seek(log.Offset - tail.Length, SeekOrigin.Begin);
            if (file.Read(tail, 0, tail.Length) != tail.Length) return false;
            if (!log.AnchorHashed) return tail.SequenceEqual(log.Anchor);
            // Reuse a legacy 64-byte digest only if the file has not grown or changed.
            if (!Digest(tail).SequenceEqual(log.Anchor) && !(unchanged && tail.Length>64 &&
                Digest(tail.Skip(tail.Length-64).ToArray()).SequenceEqual(log.Anchor))) return false;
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
        private static Issue ParseIssue(string line, Log log, string code, bool excluded = false)
        {
            var match = Regex.Match(line ?? "", @"""timestamp""\s*:\s*""([^""]+)""");
            var day = match.Success ? EventDay(match.Groups[1].Value) : null;
            DateTimeOffset at;
            DateTimeOffset.TryParse(match.Success ? match.Groups[1].Value : null, CultureInfo.InvariantCulture, DateTimeStyles.None, out at);
            return new Issue { Code = code, Key = (log.Thread ?? "file:" + log.FileId) + "/" + log.Line.ToString(CultureInfo.InvariantCulture) + "/" + (match.Success ? Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(match.Groups[1].Value))) : "unknown"),
                Day = day, At = at, Line = log.Line, RootTurn = log.RootTurn, Excluded = excluded };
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
        private static double ObserveWeeklyLogQuota(Log log, Dictionary<string, object> data, string timestamp, DateTimeOffset at)
        {
            if (log.Provider != "openai" || (log.Subagent && !log.NewRequestSeen && log.HistoryStart >= log.Line)) return 0;
            object raw;
            var limits = data.TryGetValue("rate_limits", out raw) ? raw as Dictionary<string, object> : null;
            if (limits == null || StringValue(limits, "limit_id") != "codex") return 0;
            var plan = StringValue(limits, "plan_type");
            if ((!String.IsNullOrEmpty(plan) && !IsSubscriptionPlan(plan)) ||
                !Regex.IsMatch(timestamp, @"(?:Z|[+-]\d{2}:\d{2})\z", RegexOptions.IgnoreCase)) return 0;
            double primary, secondary, pm, sm, pr, sr;
            var hasPrimary = TryLogWindow(limits, "primary", at, out primary, out pm, out pr);
            var hasSecondary = TryLogWindow(limits, "secondary", at, out secondary, out sm, out sr);
            if (!hasPrimary && !hasSecondary || hasPrimary && hasSecondary && pm == sm) return 0;
            var sample = new WeeklyLogSample { UtcTicks = at.UtcTicks, Used = Double.NaN, Balance = Double.NaN };
            if (hasPrimary && pm == 10080) { sample.Used = primary; sample.Reset = pr; }
            if (hasSecondary && sm == 10080) { sample.Used = secondary; sample.Reset = sr; }
            if (hasPrimary && pm == 300) sample.ShortReset = primary >= 100 ? pr : -pr;
            if (hasSecondary && sm == 300) sample.ShortReset = secondary >= 100 ? sr : -sr;
            var credits = limits.TryGetValue("credits", out raw) ? raw as Dictionary<string, object> : null;
            sample.NoCredits = credits != null && ((credits.TryGetValue("has_credits", out raw) && Object.Equals(raw, false)) ||
                (credits.TryGetValue("unlimited", out raw) && Object.Equals(raw, true)));
            double balance;
            if (log.AccountKey != null && credits != null && !(credits.TryGetValue("unlimited", out raw) && Object.Equals(raw, true)) &&
                (Number(credits, "balance", out balance) || Double.TryParse(StringValue(credits, "balance"),
                    NumberStyles.Float, CultureInfo.InvariantCulture, out balance)) && Math.Abs(balance) <= 9007199254740991L)
                sample.Balance = balance;
            var samples = log.WeeklySamples ?? (log.WeeklySamples = new List<WeeklyLogSample>());
            if (samples.Count == 0 || !samples[samples.Count - 1].Equals(sample))
                samples.Add(sample);
            return sample.Reset;
        }
        private static void ApplyServiceTier(Log log, byte tier, string timestamp)
        {
            DateTimeOffset at;
            log.PendingTier = tier;
            log.PendingTierTicks = DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ? at.UtcTicks : 0L;
            // Reserve zero for absent tier evidence on legacy account logs.
            if (tier==TierUnknown && log.PendingTierTicks==0) log.PendingTierTicks=-1;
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
        private static void Consume(string line, Log log, long endOffset, Dictionary<string, object> record = null)
        {
            if (log.Compacted && log.Line != log.RecordLine + 1)
            {
                log.PendingRecord = null;
                log.Compacted = false;
            }
            if (record == null && !log.Compacted && !UsageMarker.IsMatch(line)) return;
            try
            {
                var root = record ?? Parser.DeserializeObject(line) as Dictionary<string, object>;
                if (root == null) return;
                object raw;
                var data = root.TryGetValue("payload", out raw) ? raw as Dictionary<string, object> : null;
                if (data == null) return;
                var type = StringValue(root, "type");
                var replayedHistory = log.Subagent && log.Line <= log.HistoryStart;
                bool settingsUpdate = type == "event_msg" && StringValue(data, "type") == "thread_settings_applied";
                Entry compression = null, responseUsage = null;
                if (log.PendingRecord != null)
                {
                    // Only the marker and Codex's context restoration records can bridge the
                    // response and the first post-compaction snapshot, even across file appends.
                    if (!log.Compacted && type == "compacted" && log.Line == log.RecordLine + 1)
                    {
                        log.Compacted = true;
                        log.RecordLine = log.Line;
                        if (!log.SeenCounts && log.PrefixRecords != null && log.PrefixRecords.Count > 0 &&
                            log.PrefixRecords[log.PrefixRecords.Count - 1].Response == log.PendingRecord.Response)
                            log.PrefixRecords[log.PrefixRecords.Count - 1].Compacted = true;
                        return;
                    }
                    if (log.Compacted && (type == "world_state" || type == "turn_context" ||
                        settingsUpdate))
                        log.RecordLine = log.Line;
                    // An ordinary settings notification does not consume a response.
                    else if (log.Compacted || type != "response_item" && !settingsUpdate)
                    {
                        if (log.Compacted) compression = log.PendingRecord;
                        else responseUsage = log.PendingRecord;
                        log.PendingRecord = null;
                        log.Compacted = false;
                    }
                }
                if (type == "session_meta")
                {
                    // A later metadata record may change the source or parent.
                    if (!log.SeenCounts && log.Line != 1) { log.PrefixCorrupt = true; log.PrefixRecords = null; log.PrefixResponseSet = null; }
                    log.BaseEntries=0;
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
                    string prevThread = log.Thread, prevSession = log.Session, prevParent = log.Parent;
                    string prevForked = log.ForkedFrom, prevBaseThread = log.HistoryBaseThread, prevBaseSession = log.HistoryBaseSession;
                    bool prevSubagent = log.Subagent;
                    log.Provider = StringValue(data, "model_provider");
                    // Paginated rollouts can omit account_scoped while retaining the original creator.
                    var creator = data.TryGetValue("creator_account_id", out raw) ? raw as string : null;
                    var scoped = data.TryGetValue("account_scoped", out raw) ? object.Equals(raw, true) : log.Provider == "openai";
                    var owner = scoped && !String.IsNullOrWhiteSpace(creator) ? AccountFingerprint(creator) : null;
                    log.LegacyOwner = log.Line == 1 && scoped && log.Provider == "openai" && !data.ContainsKey("creator_account_id");
                    if (log.Line == 1) log.AccountKey = owner;
                    else if (log.AccountKey != owner) log.AccountKey = null;
                    if (!String.IsNullOrEmpty(log.Provider) && log.Provider != "openai") log.Provider = "other";
                    DateTimeOffset created;
                    log.MetadataAt = DateTimeOffset.TryParse(StringValue(data.ContainsKey("timestamp") ? data : root, "timestamp"),
                        CultureInfo.InvariantCulture, DateTimeStyles.None, out created) ? (DateTimeOffset?)created : null;
                    var session = StringValue(data, "session_id");
                    if (String.IsNullOrEmpty(session)) session = StringValue(data, "id");
                    log.Session = Regex.IsMatch(session, @"\A[A-Za-z0-9-]{1,80}\z") ? session : null;
                    var thread = StringValue(data, "id");
                    bool hasValidThread = Regex.IsMatch(thread, @"\A[A-Za-z0-9-]{1,80}\z");
                    log.Thread = hasValidThread ? thread : log.Session;
                    object rawParent = null;
                    bool parentPresent = data.TryGetValue("parent_thread_id", out rawParent) && rawParent != null;
                    var parent = rawParent as string ?? "";
                    var validParent = Regex.IsMatch(parent, @"\A[A-Za-z0-9-]{1,80}\z") ? parent : null;
                    var source = data.TryGetValue("source", out raw) ? raw as Dictionary<string, object> : null;
                    object subRaw = null;
                    log.Subagent = source != null && source.TryGetValue("subagent", out subRaw) && (subRaw is string || subRaw is Dictionary<string, object>);
                    string spawnParent = null;
                    bool spawnParentPresent = false;
                    var subDict = subRaw as Dictionary<string, object>;
                    if (subDict != null && subDict.TryGetValue("thread_spawn", out raw) && raw is Dictionary<string, object>)
                    {
                        var spawnDict = (Dictionary<string, object>)raw;
                        object rawSpawnParent;
                        if (spawnDict.TryGetValue("parent_thread_id", out rawSpawnParent) && rawSpawnParent != null)
                        {
                            spawnParentPresent = true;
                            var sp = rawSpawnParent as string ?? "";
                            spawnParent = Regex.IsMatch(sp, @"\A[A-Za-z0-9-]{1,80}\z") ? sp : null;
                        }
                    }
                    bool lineageConflict = log.LineageConflict;
                    if (parentPresent && validParent == null) lineageConflict = true;
                    if (spawnParentPresent && spawnParent == null) lineageConflict = true;
                    bool parentMismatch = validParent != null && spawnParent != null && validParent != spawnParent;
                    if (parentMismatch) lineageConflict = true;
                    log.Parent = parentMismatch ? null : (validParent ?? spawnParent);
                    if (log.Parent != null && log.Thread != null && log.Parent == log.Thread) lineageConflict = true;

                    string forked = null;
                    if (data.ContainsKey("forked_from_id"))
                    {
                        var rawFork = data["forked_from_id"];
                        if (rawFork != null)
                        {
                            var fk = rawFork as string;
                            if (fk == null || !Regex.IsMatch(fk, @"\A[A-Za-z0-9-]{1,80}\z") || (log.Thread != null && fk == log.Thread))
                                lineageConflict = true;
                            else forked = fk;
                        }
                    }
                    string baseThread = null, baseSession = null;
                    long? endOrdinal = null, endByte = null;
                    if (data.ContainsKey("history_base") && data["history_base"] != null)
                    {
                        var hb = data["history_base"] as Dictionary<string, object>;
                        if (hb == null) lineageConflict = true;
                        else
                        {
                            var hbTh = StringValue(hb, "thread_id");
                            if (!Regex.IsMatch(hbTh, @"\A[A-Za-z0-9-]{1,80}\z")) lineageConflict = true;
                            else baseThread = hbTh;
                            if (hb.ContainsKey("session_id") && hb["session_id"] != null)
                            {
                                var hbSe = StringValue(hb, "session_id");
                                if (!Regex.IsMatch(hbSe, @"\A[A-Za-z0-9-]{1,80}\z")) lineageConflict = true;
                                else baseSession = hbSe;
                            }
                            double hbNum;
                            if (hb.ContainsKey("end_ordinal_exclusive") && hb["end_ordinal_exclusive"] != null)
                            {
                                if (!Number(hb,"end_ordinal_exclusive",out hbNum) || hbNum<=0 || hbNum>Int32.MaxValue ||
                                    hbNum!=Math.Truncate(hbNum)) lineageConflict=true;
                                else endOrdinal=(long)hbNum;
                            }
                            if (hb.ContainsKey("end_byte_offset") && hb["end_byte_offset"] != null)
                            {
                                if (!Number(hb,"end_byte_offset",out hbNum) || hbNum<=0 || hbNum>9007199254740991L ||
                                    hbNum!=Math.Truncate(hbNum)) lineageConflict=true;
                                else endByte=(long)hbNum;
                            }
                        }
                    }
                    if (log.Parent != null && forked != null && log.Parent != forked) lineageConflict = true;
                    if (baseThread != null && log.Parent != null && baseThread != log.Parent) lineageConflict = true;
                    if (baseThread != null && forked != null && baseThread != forked) lineageConflict = true;
                    bool hadMeta = prevThread != null || prevSession != null || prevParent != null ||
                        prevForked != null || prevBaseThread != null || prevSubagent;
                    if (hadMeta && (prevThread != log.Thread || prevSession != log.Session ||
                        prevParent != log.Parent || prevForked != forked || prevBaseThread != baseThread ||
                        prevBaseSession != baseSession || prevSubagent != log.Subagent ||
                        log.HistoryEndOrdinal!=endOrdinal || log.HistoryEndOffset!=endByte))
                        lineageConflict = true;
                    bool filenameConflict = false;
                    if (log.RolloutThreadPrefix != null && (!hasValidThread || thread != log.RolloutThreadPrefix))
                        filenameConflict = true;
                    if (!String.IsNullOrEmpty(log.PageId) && (baseThread == log.PageId || forked == log.PageId || log.Parent == log.PageId))
                        filenameConflict = true;
                    if (log.RolloutNameInvalid && (baseThread != null || forked != null || log.Parent != null ||
                        StringValue(data, "history_mode") == "paginated"))
                        filenameConflict = true;
                    if (filenameConflict) lineageConflict = true;
                    log.HistoryEndOrdinal=endOrdinal;
                    log.HistoryEndOffset=endByte;
                    log.LineageConflict = lineageConflict;
                    if (lineageConflict)
                    {
                        log.ForkedFrom = null;
                        log.HistoryBaseThread = null;
                        log.HistoryBaseSession = null;
                        if (filenameConflict || log.RolloutThreadPrefix != null || log.RolloutNameInvalid)
                            log.PageId = "";
                    }
                    else
                    {
                        log.ForkedFrom = forked;
                        log.HistoryBaseThread = baseThread;
                        log.HistoryBaseSession = baseSession;
                    }
                    double ordinal;
                    log.HistoryStart = Number(data, "subagent_history_start_ordinal", out ordinal) && ordinal >= 1 && ordinal <= Int32.MaxValue && ordinal == Math.Truncate(ordinal) ? (int)ordinal : 0;
                    var metaTier = StringValue(data, "service_tier");
                    if (log.Line == 1 && owner != null) log.PendingTier = log.ActiveTier = TierUnknown;
                    if (!String.IsNullOrEmpty(metaTier)) ApplyServiceTier(log, ParseTier(metaTier), StringValue(root, "timestamp"));
                    return;
                }
                if (settingsUpdate)
                {
                    if (replayedHistory) return;
                    var settings = data.TryGetValue("thread_settings", out raw) ? raw as Dictionary<string, object> : null;
                    if (settings != null)
                    {
                        var rawTier = StringValue(settings, "service_tier");
                        if (!String.IsNullOrEmpty(rawTier)) ApplyServiceTier(log, ParseTier(rawTier), StringValue(root, "timestamp"));
                        // An explicit response tier wins. Without one, preserve
                        // the existing turn latch, including startup settings
                        // received before the first token_count.
                        if (log.PendingRecord!=null && !log.Compacted && log.PendingUsesTurnTier)
                        {
                            log.PendingRecord.ServiceTier=log.ActiveTier;
                            log.PendingRecord.TierAtTicks=log.ActiveTierTicks;
                        }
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
                        if (!ValidTurnId(rootTurn)) log.RootTurn = null;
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
                        if (!replayedHistory && ValidTurnId(operation)) log.OwnRoots.Add(log.RootTurn);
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
                        log.TurnRecords.Add(new TurnRecord { Root = rootTurn, Thread = thread, Response = digest, Key = usage.Key, Line = log.Line });
                        var recTimestamp = StringValue(root, "timestamp");
                        DateTimeOffset at;
                        if (!replayedHistory && thread == log.Thread && usage.Total > 0 &&
                            DateTimeOffset.TryParse(recTimestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out at))
                        {
                            var model = StringValue(data, "model");
                            var tier = StringValue(data, "service_tier");
                            log.RecordLine = log.Line;
                            log.PendingUsesTurnTier = String.IsNullOrEmpty(tier);
                            log.PendingRecord = new Entry { At = at.ToUniversalTime(), Key = "compaction/" + digest, Usage = usage,
                                Model = Regex.IsMatch(model, @"\A[A-Za-z0-9._:/-]{1,100}\z") ? model : log.Model,
                                Thread = thread, RootTurn = rootTurn, LastKey = usage.Key, HasBaseline = true,
                                Response = digest, ServiceTier = log.PendingUsesTurnTier ? log.ActiveTier : ParseTier(tier),
                                TierAtTicks = log.PendingUsesTurnTier ? log.ActiveTierTicks : at.UtcTicks };
                            if (!log.SeenCounts && !log.PrefixCorrupt)
                            {
                                var list = log.PrefixRecords ?? (log.PrefixRecords = new List<PrefixRecord>());
                                var seen = log.PrefixResponseSet;
                                if (seen == null)
                                {
                                    seen = new HashSet<string>(StringComparer.Ordinal);
                                    for (int i = 0; i < list.Count; i++) seen.Add(list[i].Response);
                                    log.PrefixResponseSet = seen;
                                }
                                if (!log.InTurn || log.RootTurn != rootTurn || !log.OwnRoots.Contains(rootTurn) ||
                                    !Regex.IsMatch(recTimestamp, @"(?:Z|[+-]\d{2}:\d{2})\z", RegexOptions.IgnoreCase) ||
                                    !seen.Add(digest) || list.Count > 0 && list[list.Count-1].At > at)
                                { log.PrefixCorrupt = true; log.PrefixRecords = null; log.PrefixResponseSet = null; }
                                else list.Add(new PrefixRecord { At = at.ToUniversalTime(), RootTurn = rootTurn, Response = digest,
                                    Model = log.PendingRecord.Model, Usage = usage });
                            }
                        }
                        else if (!log.SeenCounts) { log.PrefixCorrupt = true; log.PrefixRecords = null; log.PrefixResponseSet = null; }
                    }
                    else
                    {
                        if (!log.SeenCounts) { log.PrefixCorrupt = true; log.PrefixRecords = null; log.PrefixResponseSet = null; }
                        if (ValidTurnId(rootTurn)) log.TurnIssues.Add(new Issue { Code = "INVALID_TOKEN_EVENT", Key = log.FileId + "/turn/" + log.Line, RootTurn = rootTurn, Line = log.Line });
                    }
                    return;
                }
                if (type != "event_msg" || StringValue(data, "type") != "token_count") return;
                var timestamp = StringValue(root, "timestamp");
                DateTimeOffset stamp;
                var hasStamp = DateTimeOffset.TryParse(timestamp, CultureInfo.InvariantCulture, DateTimeStyles.None, out stamp);
                bool excluded = false;
                bool confirmed = !log.Neutral && LocalOnly || OfficialEvent(log, data, out excluded);
                if (excluded && !replayedHistory && log.InTurn && log.RootTurn != null) log.ExcludedRoots.Add(log.RootTurn);
                if (excluded && !log.SeenCounts) { log.PrefixCorrupt = true; log.PrefixRecords = null; log.PrefixResponseSet = null; }
                var resetAt = hasStamp && (log.Neutral || !LocalOnly) ? ObserveWeeklyLogQuota(log, data, timestamp, stamp) : 0;
                var origin = excluded ? OtherOrigin : confirmed ? OfficialOrigin : UnknownOrigin;
                var info = data.TryGetValue("info", out raw) ? raw as Dictionary<string, object> : null;
                if (info == null) return; // A limit-only update reports no token consumption.
                var day = hasStamp ? (DateTime?)stamp.UtcDateTime.Date : null;
                var total = Counts.Parse(info.TryGetValue("total_token_usage", out raw) ? raw : null);
                var current = Counts.Parse(info.TryGetValue("last_token_usage", out raw) ? raw : null);
                var previous = log.Previous;
                if (total == null)
                {
                    if (!log.SeenCounts) { log.PrefixCorrupt = true; log.PrefixRecords = null; log.PrefixResponseSet = null; }
                    log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT", excluded));
                    return;
                }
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
                    Line = log.Line, EndOffset = endOffset,
                    TotalWritten = total.WriteKnown ? (long?)total.Written : null,
                    LastWritten = current != null && current.WriteKnown ? (long?)current.Written : null,
                    Fingerprint = fingerprintTotal != null && fingerprintLast != null ? fingerprintTotal + fingerprintLast : null,
                    Startup = !log.SeenCounts && !log.NewRequestSeen && log.MetadataAt.HasValue && log.Thread != null && log.Parent != null && log.Parent != log.Thread && log.Subagent && log.HistoryStart >= log.Line,
                    ZeroOrigin = !replayedHistory && current != null && current.Total == 0 &&
                        (total.Total == 0 ? !log.Subagent && log.Parent == null && log.Provider == "openai" : !String.IsNullOrEmpty(log.Provider))
                        ? origin : UnknownOrigin };
                bool firstCountInFile = !log.SeenCounts;
                var candidatePrefix = firstCountInFile ? log.PrefixRecords : null;
                log.PrefixRecords = null;
                log.PrefixResponseSet = null;
                log.SeenCounts = true;
                if (hasStamp) log.Snapshots.Add(snapshot);
                log.Previous = total;
                if (previous != null && total.SameTokens(previous))
                {
                    // Compression can leave the cumulative counters unchanged. The reported last
                    // total may be the new context length, so check actual input/output instead.
                    if ((log.Neutral || !excluded) && compression != null && current != null && current.Total == 0 && hasStamp && stamp >= compression.At &&
                        !log.TurnRecords.Take(log.TurnRecords.Count - 1).Any(r => compression.Key.EndsWith(r.Response, StringComparison.Ordinal)))
                    {
                        if (log.Neutral)
                        {
                            compression.Origin = origin;
                            compression.Reset = resetAt;
                            compression.ObservedAt = stamp.UtcTicks;
                            log.Entries.Add(compression);
                        }
                        else if (confirmed) log.Entries.Add(compression);
                        else if (log.Provider == "openai" && log.InTurn && compression.RootTurn == log.RootTurn &&
                            (!data.TryGetValue("rate_limits", out raw) || raw == null))
                            log.DeferredCompressions.Add(compression);
                        else log.Issues.Add(Unconfirmed(compression, "SOURCE_UNCONFIRMED"));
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
                else if (current != null || total.Total > 0) delta = current ?? new Counts();
                else { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT", excluded)); return; }
                if (!delta.WriteKnown && current != null && current.WriteKnown && current.SameTokens(delta))
                { delta.Written = current.Written; delta.WriteKnown = true; }
                if (delta.Cached > delta.Input || delta.Written > delta.Input - delta.Cached) { log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT", excluded)); return; }
                if (delta.Total == 0 && (hasBaseline || total.Total == 0)) return;
                var key = eventKey;
                if (excluded && !log.Neutral) return;
                // An unknown source and a missing predecessor are independent. A later
                // matching snapshot may resolve one without resolving the other.
                if (!day.HasValue) { log.Issues.Add(ParseIssue(line, log, "INVALID_TIMESTAMP", excluded)); return; }
                if (!hasBaseline && (current == null || !total.SameTokens(current)))
                {
                    var rawBaseline = current != null && total.Input >= current.Input && total.Cached >= current.Cached && total.Output >= current.Output
                        ? new Counts { Input = total.Input - current.Input, Cached = total.Cached - current.Cached, Output = total.Output - current.Output } : null;
                    var baselineCounts = current != null ? total.Minus(current) : null;
                    log.Issues.Add(new Issue { Code = "BASELINE_MISSING", Key = key, Day = day, Before = true, NeedsBaseline = true, Line = log.Line, Excluded = excluded,
                        Missing = current == null ? (long?)null : Math.Max(0, total.Total - current.Total), Session = log.Session, At = stamp, RootTurn = log.RootTurn,
                        BaselineKey = rawBaseline != null ? rawBaseline.Key : null });
                    // A list of matching amounts alone is ambiguous. Require an adjacent,
                    // identified final response and a complete, ordered chain of owned turns.
                    if (firstCountInFile && candidatePrefix != null && candidatePrefix.Count > 1 &&
                        origin == OfficialOrigin && log.Provider == "openai" &&
                        Regex.IsMatch(timestamp, @"(?:Z|[+-]\d{2}:\d{2})\z", RegexOptions.IgnoreCase) &&
                        baselineCounts != null && !replayedHistory && !log.Subagent && log.Parent == null &&
                        log.ForkedFrom == null && !log.LineageConflict &&
                        log.Session != null && !log.PrefixCorrupt && log.TurnIssues.Count == 0 &&
                        responseUsage != null && responseUsage.Response == candidatePrefix.Last().Response &&
                        !candidatePrefix.Last().Compacted && responseUsage.At <= stamp && log.RootTurn == responseUsage.RootTurn &&
                        responseUsage.Usage.SameTokens(current) &&
                        !(responseUsage.Usage.WriteKnown && current.WriteKnown && responseUsage.Usage.Written != current.Written) &&
                        !candidatePrefix.Any(r => log.ExcludedRoots.Contains(r.RootTurn)))
                    {
                        candidatePrefix.RemoveAt(candidatePrefix.Count-1);
                        var remaining = baselineCounts;
                        // A missing write count can only account for that response's
                        // uncached input. Either copy can establish the last count.
                        var tail = current.WriteKnown ? current : responseUsage.Usage;
                        long minWrites = tail.WriteKnown ? tail.Written : 0;
                        long maxWrites = tail.WriteKnown ? tail.Written : tail.Input - tail.Cached;
                        foreach (var r in candidatePrefix)
                        {
                            if (r.Compacted) continue;
                            remaining = remaining.Minus(r.Usage);
                            if (remaining == null) break;
                            if (r.Usage.WriteKnown) minWrites += r.Usage.Written;
                            maxWrites += r.Usage.WriteKnown ? r.Usage.Written : r.Usage.Input - r.Usage.Cached;
                        }
                        if (remaining != null && remaining.Total == 0 &&
                            (!total.WriteKnown || total.Written >= minWrites && total.Written <= maxWrites))
                        {
                            log.BaselineRecords = candidatePrefix.Where(r => !r.Compacted).ToList();
                            foreach (var comp in candidatePrefix.Where(r => r.Compacted))
                                log.Issues.Add(new Issue { Code = "SOURCE_UNCONFIRMED", Key = "compaction/" + comp.Response,
                                    Day = comp.At.UtcDateTime.Date, At = comp.At, Missing = comp.Usage.Total, RootTurn = comp.RootTurn, Line = log.Line });
                        }
                    }
                }
                if (delta.Total == 0) return;
                if (!confirmed && !log.Neutral)
                {
                    // A catch-up covers the entire interval from the previous
                    // counter. Never attribute it just to the final request.
                    bool catchUp = hasBaseline && (current == null || !current.SameTokens(delta));
                    var prior = catchUp && log.Snapshots.Count >= 2 ? log.Snapshots[log.Snapshots.Count - 2] : null;
                    log.Issues.Add(new Issue { Code = "SOURCE_UNCONFIRMED", Key = key, Day = day, At = stamp,
                        Before = catchUp, Since = prior != null && prior.Key == previous.Key && prior.At < stamp ? prior.At : (DateTimeOffset?)null,
                        Missing = delta.Total, Line = log.Line, RootTurn = log.RootTurn });
                    return;
                }
                if (confirmed && !replayedHistory && log.InTurn && log.OwnRoots.Contains(log.RootTurn) &&
                    current != null && current.SameTokens(delta)) log.OfficialRoots.Add(log.RootTurn);
                snapshot.ConfirmedConsumption = true;
                log.TurnSawToken = true;
                // A cumulative catch-up may cover several responses. Never give such a
                // delta the identity (or the price) of the last response alone.
                bool paired = responseUsage != null && stamp >= responseUsage.At &&
                    (log.RootTurn == null || log.RootTurn == responseUsage.RootTurn) &&
                    current != null && current.SameTokens(delta) && responseUsage.Usage.SameTokens(delta) &&
                    !(responseUsage.Usage.WriteKnown && current.WriteKnown && responseUsage.Usage.Written != current.Written);
                // The response may be the only source of the opening cache-write
                // count. Keep it on the snapshot for reconciliation, not on the bill.
                if (firstCountInFile && paired && log.HistoryBaseThread != null && !log.LineageConflict &&
                    !snapshot.LastWritten.HasValue && responseUsage.Usage.WriteKnown)
                    snapshot.LastWritten = responseUsage.Usage.Written;
                bool aggregate = hasBaseline && current != null && !current.SameTokens(delta);
                log.Entries.Add(new Entry { At = stamp.ToUniversalTime(), Model = paired ? responseUsage.Model : log.Model,
                    Usage = delta, Key = key, Origin = origin, Reset = resetAt, ObservedAt = stamp.UtcTicks, HasBaseline = hasBaseline || (current != null && total.SameTokens(current)),
                    RootTurn = log.LegacyOwner && !log.InTurn ? null : log.RootTurn, Thread = log.Thread, LastKey = current == null ? null : current.Key,
                    Response = paired ? responseUsage.Response : null, ResponseAt = paired ? responseUsage.At.UtcTicks : 0,
                    ServiceTier = aggregate ? TierUnknown : paired ? responseUsage.ServiceTier : log.ActiveTier,
                    TierAtTicks = aggregate ? stamp.UtcTicks : paired ? responseUsage.TierAtTicks : log.ActiveTierTicks });
            }
            catch (ArgumentException) { if (IsTokenLine(line)) log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); }
            catch (InvalidOperationException) { if (IsTokenLine(line)) log.Issues.Add(ParseIssue(line, log, "INVALID_TOKEN_EVENT")); }
        }
    }
}
