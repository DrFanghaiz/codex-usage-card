using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        private static string IndexPath { get { return Path.Combine(AppDomain.CurrentDomain.BaseDirectory,
            LocalOnly ? "local-usage-index.local.v1.bin" : "local-usage-index.v1.bin"); } }
        private const int IndexIntervalMs = 10 * 60 * 1000;
        private static readonly System.Diagnostics.Stopwatch IndexClock = System.Diagnostics.Stopwatch.StartNew();
        private static readonly long[] IdleWriteLimits = new long[2];
        private static readonly string[] IdleRoots = new string[2];
        // Remember only verified frame digests while an idle write is throttled.
        // The next wake still checks file identity, timestamps and the tail.
        private static readonly HashSet<string>[] VerifiedFrames = { new HashSet<string>(), new HashSet<string>() };
        private static long NextIdleWrite
        {
            get
            {
                int mode = LocalOnly ? 1 : 0;
                return String.Equals(Root, IdleRoots[mode], StringComparison.OrdinalIgnoreCase) ? IdleWriteLimits[mode] : 0;
            }
        }
        private static long IndexBytes, IndexDue;
        private static bool IndexPending, RebuildIndex;
        private static readonly Timer IndexTimer = new Timer(_ => {
            lock (Gate)
            {
                if (!IndexPending) return;
                // Ignore a callback queued before a mode switch or idle cleanup.
                var remaining = IndexDue - IndexClock.ElapsedMilliseconds;
                if (remaining > 0) IndexTimer.Change((int)remaining, Timeout.Infinite);
                else SaveIndex();
            }
        }, null, Timeout.Infinite, Timeout.Infinite);

        private static void FinishIndexSession()
        {
            // Rapid mode switches or brief wakes must not force a write each time.
            // Uncheckpointed tails remain in the source logs and are replayed on load.
            if (IndexPending && IndexClock.ElapsedMilliseconds >= NextIdleWrite) SaveIndex();
            else if (IndexPending)
                foreach (var log in Logs.Values)
                    if (log.PendingFrame!=null && log.VerifyAfter==0)
                        VerifiedFrames[LocalOnly ? 1 : 0].Add(log.PendingFrame);
            IndexTimer.Change(Timeout.Infinite, Timeout.Infinite);
            IndexPending = false;
        }

        private static void ScheduleIndexWrite(int delay)
        {
            IndexPending = true;
            IndexDue = IndexClock.ElapsedMilliseconds + delay;
            IndexTimer.Change(delay, Timeout.Infinite);
        }
        // Version 8 conflated untimed unsupported tiers with absent tiers.
        private const int IndexMagic = 0x42555143;

        // Both directions traverse the same explicit schema. Only identifiers, counters and times belong here.
        private sealed class IndexCodec
        {
            private readonly BinaryReader reader;
            private readonly BinaryWriter writer;
            private readonly Dictionary<string, int> ids;
            private readonly List<string> strings;
            private readonly bool legacy;
            public IndexCodec(BinaryReader input, bool legacy) { this.legacy = legacy; reader = input; strings = new List<string>(); }
            public IndexCodec(BinaryWriter output, int capacity)
            {
                writer = output;
                ids = new Dictionary<string, int>(capacity, StringComparer.Ordinal);
            }
            private void Field(ref long v) { if (reader == null) writer.Write(v); else v = reader.ReadInt64(); }
            private void Field(ref int v) { if (reader == null) writer.Write(v); else v = reader.ReadInt32(); }
            private void Field(ref byte v) { if (reader == null) writer.Write(v); else v = reader.ReadByte(); }
            private void Field(ref bool v) { if (reader == null) writer.Write(v); else v = reader.ReadBoolean(); }
            private void Field(ref double v) { if (reader == null) writer.Write(v); else v = reader.ReadDouble(); }
            private void Field(ref string v)
            {
                if (reader != null)
                {
                    int id = reader.ReadInt32();
                    if (id == strings.Count) strings.Add(reader.ReadString());
                    if (id < -1 || id >= strings.Count) throw new InvalidDataException();
                    v = id == -1 ? null : strings[id];
                    return;
                }
                if (v == null) { writer.Write(-1); return; }
                int existing;
                if (ids.TryGetValue(v, out existing)) { writer.Write(existing); return; }
                writer.Write(ids.Count);
                ids.Add(v, ids.Count);
                writer.Write(v);
            }
            private void Field(ref DateTimeOffset v)
            {
                var ticks = v.UtcTicks; Field(ref ticks);
                if (reader != null) v = new DateTimeOffset(ticks, TimeSpan.Zero);
            }
            private void Field(ref DateTime v)
            {
                var ticks = v.Ticks; Field(ref ticks);
                if (reader != null) v = new DateTime(ticks, DateTimeKind.Utc);
            }
            private void Field(ref DateTimeOffset? v)
            {
                var value = v.GetValueOrDefault(); var has = v.HasValue; Field(ref has);
                if (has) { Field(ref value); v = value; }
            }
            private void Field(ref DateTime? v)
            {
                var value = v.GetValueOrDefault(); var has = v.HasValue; Field(ref has);
                if (has) { Field(ref value); v = value; }
            }
            private void Field(ref long? v)
            {
                var value = v.GetValueOrDefault(); var has = v.HasValue; Field(ref has);
                if (has) { Field(ref value); v = value; }
            }
            private delegate void Item<T>(ref T value);
            private void Items<T>(ICollection<T> list, Item<T> scan)
            {
                var count = list.Count; Field(ref count);
                if (reader != null)
                {
                    if (count < 0 || count > reader.BaseStream.Length - reader.BaseStream.Position) throw new InvalidDataException();
                    for (int i = 0; i < count; i++) { T row = default(T); scan(ref row); list.Add(row); }
                }
                else foreach (var item in list) { var row = item; scan(ref row); }
            }
            private void Field(ref Counts v)
            {
                var has = v != null; Field(ref has);
                if (!has) return;
                if (reader != null) v = new Counts();
                Field(ref v.Input); Field(ref v.Cached); Field(ref v.Written); Field(ref v.Output); Field(ref v.WriteKnown);
            }
            private void Field(ref Issue v)
            {
                if (reader != null) v = new Issue();
                Field(ref v.Day); Field(ref v.At); Field(ref v.Code); Field(ref v.Key); Field(ref v.Session);
                Field(ref v.BaselineKey); Field(ref v.RootTurn); Field(ref v.Missing); Field(ref v.Line);
                Field(ref v.Before); Field(ref v.AffectsTotals); Field(ref v.NeedsBaseline);
                if (!legacy && v.Before && v.Code=="SOURCE_UNCONFIRMED") Field(ref v.Since);
            }
            private void Field(ref Entry v)
            {
                if (reader != null) v = new Entry();
                Field(ref v.At); Field(ref v.Model); Field(ref v.Key); Field(ref v.RootTurn); Field(ref v.Thread);
                Field(ref v.LastKey); Field(ref v.Usage); Field(ref v.HasBaseline);
                Field(ref v.ServiceTier); Field(ref v.TierAtTicks); Field(ref v.Response);
            }
            private void Field(ref Snapshot v)
            {
                if (reader != null) v = new Snapshot();
                Field(ref v.Session); Field(ref v.Thread); Field(ref v.Parent); Field(ref v.Key); Field(ref v.EventKey);
                Field(ref v.HistoryKey); Field(ref v.Fingerprint); Field(ref v.At); Field(ref v.Startup); Field(ref v.ConfirmedConsumption);
            }
            private void Field(ref TurnRecord v)
            {
                if (reader != null) v = new TurnRecord();
                Field(ref v.Root); Field(ref v.Thread); Field(ref v.Response); Field(ref v.Key);
            }
            private void Field(ref WeeklyLogSample v) { Field(ref v.UtcTicks); Field(ref v.Used); Field(ref v.Reset); Field(ref v.ShortReset); Field(ref v.Balance); Field(ref v.NoCredits); }
            private void Field(ref TierChange v) { Field(ref v.UtcTicks); Field(ref v.Tier); }
            public void FileSummary(Log log)
            {
                Field(ref log.FileId); Field(ref log.Offset); Field(ref log.Length); Field(ref log.Created); Field(ref log.Written);
                // The tail can contain chat or a secret. Persist only its digest.
                if (reader != null) { log.Anchor = reader.ReadBytes(32); log.AnchorHashed = true; }
                else writer.Write(log.AnchorHashed ? log.Anchor : Digest(log.Anchor ?? new byte[0]));
                Field(ref log.Model); Field(ref log.Provider); Field(ref log.Session); Field(ref log.Thread); Field(ref log.Parent);
                Field(ref log.AccountKey); Field(ref log.RootTurn); Field(ref log.CurrentTurn); Field(ref log.HistoryStart); Field(ref log.Line); Field(ref log.Subagent); Field(ref log.SeenCounts);
                Field(ref log.NewRequestSeen); Field(ref log.CompleteTokenTail); Field(ref log.InTurn); Field(ref log.TurnSawToken);
                Field(ref log.PendingTier); Field(ref log.ActiveTier); Field(ref log.PendingTierTicks); Field(ref log.ActiveTierTicks);
                Field(ref log.MetadataAt); Field(ref log.Previous);
                var pending = log.PendingRecord != null; Field(ref pending);
                if (pending) { Field(ref log.PendingRecord); Field(ref log.RecordLine); Field(ref log.Compacted); }
                var tail = log.Tail != null; Field(ref tail); if (tail) Field(ref log.Tail);
                Items(log.Entries, Field); Items(log.Issues, Field); Items(log.Snapshots, Field); Items(log.TurnRecords, Field);
                Items(log.TurnIssues, Field); Items(log.StartedTurns, Field); Items(log.CompletedTurns, Field); Items(log.AbortedTurns, Field);
                var weekly = log.WeeklySamples != null; Field(ref weekly);
                if (weekly) { if (reader != null) log.WeeklySamples = new List<WeeklyLogSample>(); Items(log.WeeklySamples, Field); }
                var tiers = log.TierChanges != null; Field(ref tiers);
                if (tiers) { if (reader != null) log.TierChanges = new List<TierChange>(); Items(log.TierChanges, Field); }
                var n = log.TurnActivities.Count; Field(ref n);
                if (reader != null)
                {
                    if (n < 0) throw new InvalidDataException();
                    for (int i = 0; i < n; i++) {
                        string key = null; var v = new TurnActivity();
                        Field(ref key); Field(ref v.Root); Field(ref v.Active); Field(ref v.At); log.TurnActivities.Add(key, v);
                    }
                }
                else foreach (var pair in log.TurnActivities) {
                    var key = pair.Key; var v = pair.Value;
                    Field(ref key); Field(ref v.Root); Field(ref v.Active); Field(ref v.At);
                }
                // Optional suffix for old indexes. Unchanged files can still use
                // their previous summaries; the first growth rebuilds the proof.
                if (reader == null)
                {
                    writer.Write(log.VerifyAfter);
                    foreach (var range in log.Ranges) { writer.Write(range.End); writer.Write(range.Hash); }
                }
                else if (reader.BaseStream.Position < reader.BaseStream.Length)
                {
                    log.VerifyAfter = reader.ReadInt64();
                    long start = 0;
                    while (reader.BaseStream.Position < reader.BaseStream.Length)
                    {
                        var range = new ReadRange { End = reader.ReadInt64(), Hash = reader.ReadBytes(32) };
                        if (range.End <= start || range.End > log.Length || range.Hash.Length != 32) throw new InvalidDataException();
                        log.Ranges.Add(range);
                        start = range.End;
                    }
                }
                log.StringCount = reader != null ? strings.Count : ids.Count;
                log.FrameLength = checked((int)(reader != null ? reader.BaseStream.Position : writer.BaseStream.Position));
            }
        }

        private static string PathId(string path)
        {
            return Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(path.ToUpperInvariant())));
        }
        private static void LoadIndex(Dictionary<string, Log> indexed)
        {
            try
            {
                IndexBytes = 0;
                RebuildIndex = true;
                var bytes = File.ReadAllBytes(IndexPath);
                using (var stream = new MemoryStream(bytes, false))
                using (var r = new BinaryReader(stream))
                {
                    int magic=r.ReadInt32();
                    if ((magic != IndexMagic && magic != 0x41555143 && magic != 0x39555143 && magic != 0x38555143) || r.ReadString() != PathId(Root + (LocalOnly ? "\0local" : "\0account"))) return;
                    // The first field of every frame is its interned file ID. Only the latest
                    // frame for a session is needed, even after many incremental checkpoints.
                    var latest = new Dictionary<string, ArraySegment<byte>>(StringComparer.Ordinal);
                    while (stream.Position < stream.Length)
                    {
                        var length = r.ReadInt32();
                        if (length <= 0 || length > stream.Length-stream.Position-32) throw new InvalidDataException();
                        stream.Position += 32;
                        var offset = (int)stream.Position;
                        if (r.ReadInt32() != 0) throw new InvalidDataException();
                        var id = r.ReadString();
                        if (id.Length != 44 || stream.Position > offset + length) throw new InvalidDataException();
                        latest[id] = new ArraySegment<byte>(bytes, offset, length);
                        stream.Position = offset + length;
                    }
                    var frames = latest.Values.ToList();
                    frames.Sort((a,b) => b.Count.CompareTo(a.Count));
                    var hydrated = new Log[frames.Count];
                    System.Threading.Tasks.Parallel.For(0, frames.Count, ScanOptions, i => {
                        var frame = frames[i];
                        var checksum = Hasher.ComputeHash(bytes, frame.Offset, frame.Count);
                        for (int n = 0; n < checksum.Length; n++)
                            if (checksum[n] != bytes[frame.Offset - checksum.Length + n]) throw new InvalidDataException();
                        using (var part = new MemoryStream(frame.Array, frame.Offset, frame.Count, false))
                        using (var input = new BinaryReader(part))
                        {
                            var log = new Log(); new IndexCodec(input, magic!=IndexMagic).FileSummary(log);
                            if (part.Position != part.Length || log.Offset < 0 || log.Offset > log.Length) throw new InvalidDataException();
                            if (log.VerifyAfter!=0) log.PendingFrame=Convert.ToBase64String(checksum);
                            hydrated[i] = log;
                        }
                    });
                    foreach (var log in hydrated)
                    {
                        // Versions 8/9 could omit the initial baseline gap for an
                        // unconfirmed event. Reuse unaffected frames unchanged.
                        if (magic!=IndexMagic)
                        {
                            if (log.Issues.Any(issue=>issue.Code=="SOURCE_UNCONFIRMED")) continue;
                            // Before B, a changed cumulative count with zero last usage
                            // could be silently skipped. Idle repeats need no rescan.
                            bool rescan = false;
                            for (int i=0; i<log.Snapshots.Count; i++)
                            {
                                var s = log.Snapshots[i];
                                if (!s.ConfirmedConsumption && s.Key!="0/0/0" && (i==0 || s.Key!=log.Snapshots[i-1].Key))
                                { rescan = true; break; }
                            }
                            if (rescan) continue;
                        }
                        if (magic==0x38555143 && (log.PendingTier==TierUnknown && log.PendingTierTicks==0 ||
                            log.ActiveTier==TierUnknown && log.ActiveTierTicks==0 ||
                            log.Entries.Any(e=>e.ServiceTier==TierUnknown && e.TierAtTicks==0))) continue;
                        indexed.Add(log.FileId, log);
                    }
                    IndexBytes = bytes.Length;
                    RebuildIndex = magic!=IndexMagic;
                }
            }
            catch (AggregateException error)
            {
                error.Handle(e => e is IOException || e is ArgumentException || e is InvalidDataException || e is FormatException);
                indexed.Clear();
            }
            catch (IOException) { indexed.Clear(); }
            catch (InvalidDataException) { indexed.Clear(); }
            catch (ArgumentException) { indexed.Clear(); }
            catch (FormatException) { indexed.Clear(); }
            catch (UnauthorizedAccessException) { indexed.Clear(); }
        }

        // All index mutations are serialized with RefreshLogs and ReleaseIdle.
        private static void SaveIndex()
        {
            lock (Gate)
            {
                if (!IndexPending || Root == null) return;
                IndexPending = false;
                IndexTimer.Change(Timeout.Infinite, Timeout.Infinite);
                var path = IndexPath;
                string tmp = null;
                IdleRoots[LocalOnly ? 1 : 0] = Root;
                IdleWriteLimits[LocalOnly ? 1 : 0] = IndexClock.ElapsedMilliseconds + IndexIntervalMs;
                try
                {
                    var file = new FileInfo(path);
                    // Compact stale frames once they exceed the space occupied by live entries.
                    var replace = RebuildIndex || !file.Exists || file.Length != IndexBytes ||
                        IndexBytes > 2 * Logs.Values.Sum(log => (long)log.FrameLength + 36);
                    var logs = Logs.Values.Where(log => log.Anchor != null && (replace || log.IndexDirty)).ToArray();
                    if (replace) tmp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
                    using (var stream = new FileStream(replace ? tmp : path, replace ? FileMode.CreateNew : FileMode.Append, FileAccess.Write, FileShare.None))
                    using (var w = new BinaryWriter(stream))
                    {
                        if (replace) { w.Write(IndexMagic); w.Write(PathId(Root + (LocalOnly ? "\0local" : "\0account"))); }
                        using (var frame = new MemoryStream(logs.Length == 0 ? 0 : logs.Max(log => log.FrameLength)))
                        using (var output = new BinaryWriter(frame))
                        foreach (var log in logs)
                        {
                            frame.SetLength(0);
                            new IndexCodec(output, log.StringCount).FileSummary(log);
                            output.Flush();
                            w.Write((int)frame.Length);
                            var checksum=Hasher.ComputeHash(frame.GetBuffer(), 0, (int)frame.Length);
                            log.PendingFrame=log.VerifyAfter==0 ? null : Convert.ToBase64String(checksum);
                            w.Write(checksum);
                            w.Write(frame.GetBuffer(), 0, (int)frame.Length);
                        }
                    }
                    if (replace)
                    {
                        if (file.Exists) File.Replace(tmp, path, null);
                        else File.Move(tmp, path);
                    }
                    IndexBytes = new FileInfo(path).Length;
                    RebuildIndex = false;
                    VerifiedFrames[LocalOnly ? 1 : 0].Clear();
                    foreach (var log in logs) log.IndexDirty = false;
                }
                catch (IOException)
                {
                    // A partial append invalidates the optional cache, never the source logs.
                    RebuildIndex = true;
                    ScheduleIndexWrite(IndexIntervalMs);
                }
                catch (UnauthorizedAccessException) { RebuildIndex = true; ScheduleIndexWrite(IndexIntervalMs); }
                finally { try { if (tmp != null) File.Delete(tmp); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
            }
        }
    }
}
