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

        public static bool ReadOnlyIndex, WorkerIndex;
        public static Action WorkerProgress { get; set; }
        private static bool BuildingIndex;
        public static void StartWorkerIndex(bool local)
        {
            WorkerIndex=true;
            LocalOnly=local;
            var path=IndexPath;
            if (File.Exists(path) && File.GetLastWriteTimeUtc(path)>DateTime.UtcNow.AddMilliseconds(-IndexIntervalMs))
                ReadOnlyIndex=true;
        }
        public static void FinishWorkerIndex()
        {
            lock (Gate)
            {
                SaveIndex();
                if (!BuildingIndex || !LastScanComplete || IndexPending || RebuildIndex) return;
                // Publish the resumable cache only after every source was checked.
                var path=IndexPath;
                try
                {
                    if (File.Exists(path)) File.Replace(path+".resume",path,null);
                    else File.Move(path+".resume",path);
                    BuildingIndex=false;
                }
                catch (IOException) { } // Keep the checkpoint while a reader holds the index.
                catch (UnauthorizedAccessException) { }
            }
        }
        private static void ScheduleIndexWrite(int delay)
        {
            if (ReadOnlyIndex && !RebuildIndex) return;
            if (ReadOnlyIndex && !WorkerIndex) return;
            IndexPending = true;
            IndexDue = IndexClock.ElapsedMilliseconds + delay;
            IndexTimer.Change(delay, Timeout.Infinite);
        }
        // Version 8 conflated untimed unsupported tiers with absent tiers.
        private const int IndexMagic = 0x43555143;

        // Both directions traverse the same explicit schema. Only identifiers, counters and times belong here.
        private sealed class IndexCodec
        {
            private readonly BinaryReader reader;
            public bool LedgerFrame;
            private readonly BinaryWriter writer;
            private readonly Dictionary<string, int> ids;
            private readonly List<string> strings;
            public IndexCodec(BinaryReader input) { reader = input; strings = new List<string>(); }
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
            private void Items<T>(ICollection<T> list, Item<T> scan, int start=0)
            {
                var count = list.Count-start; Field(ref count);
                if (reader != null)
                {
                    if (count < 0 || count > reader.BaseStream.Length - reader.BaseStream.Position) throw new InvalidDataException();
                    for (int i = 0; i < count; i++) { T row = default(T); scan(ref row); list.Add(row); }
                }
                else if (start==0) foreach (var item in list) { var row = item; scan(ref row); }
                else
                {
                    var rows=(List<T>)list;
                    for (int i=start;i<rows.Count;i++) { var row=rows[i]; scan(ref row); }
                }
            }
            private void Field(ref Counts v)
            {
                var has = v != null; Field(ref has);
                if (!has) return;
                if (reader != null) v = new Counts();
                Field(ref v.Input); Field(ref v.Cached); Field(ref v.Written); Field(ref v.Output); Field(ref v.WriteKnown);
            }
            public void Field(ref Issue v)
            {
                if (reader != null) v = new Issue();
                // A malformed or cumulative-only API record has no Entry to carry
                // its origin. Tag its code so older frames keep their layout.
                var code = LedgerFrame ? (v.Excluded ? "other:" + v.Code : v.InitialBalance ? "initial:" + v.Code : v.Code) : v.Code;
                Field(ref v.Day); Field(ref v.At); Field(ref code); Field(ref v.Key); Field(ref v.Session);
                if (reader != null)
                {
                    v.Excluded = LedgerFrame && code != null && code.StartsWith("other:", StringComparison.Ordinal);
                    v.InitialBalance = LedgerFrame && !v.Excluded && code != null && code.StartsWith("initial:", StringComparison.Ordinal);
                    v.Code = v.Excluded ? code.Substring(6) : v.InitialBalance ? code.Substring(8) : code;
                }
                Field(ref v.BaselineKey); Field(ref v.RootTurn); Field(ref v.Missing); Field(ref v.Line);
                Field(ref v.Before); Field(ref v.AffectsTotals); Field(ref v.NeedsBaseline);
                if (LedgerFrame || v.Before && v.Code=="SOURCE_UNCONFIRMED") Field(ref v.Since);
            }
            public void Field(ref Entry v)
            {
                if (reader != null) v = new Entry();
                Field(ref v.At); Field(ref v.Model); Field(ref v.Key); Field(ref v.RootTurn); Field(ref v.Thread);
                Field(ref v.LastKey); Field(ref v.Usage); Field(ref v.HasBaseline);
                Field(ref v.ServiceTier); Field(ref v.TierAtTicks); Field(ref v.Response);
                if (LedgerFrame) { Field(ref v.Origin); Field(ref v.Reset); Field(ref v.ObservedAt); }
            }
            private void Field(ref PrefixRecord v)
            {
                if (reader != null) v = new PrefixRecord();
                Field(ref v.At); Field(ref v.Model); Field(ref v.RootTurn); Field(ref v.Response); Field(ref v.Usage); Field(ref v.Compacted);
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
            public void FileSummary(Log log,bool suffix=false)
            {
                Field(ref log.FileId); Field(ref log.Offset); Field(ref log.Length); Field(ref log.Created); Field(ref log.Written);
                // The tail can contain chat or a secret. Persist only its digest.
                if (reader != null) { log.Anchor = reader.ReadBytes(32); log.AnchorHashed = true; }
                else writer.Write(log.AnchorHashed ? log.Anchor : Digest(log.Anchor ?? new byte[0]));
                Field(ref log.Model); Field(ref log.Provider); Field(ref log.Session); Field(ref log.Thread); Field(ref log.Parent);
                Field(ref log.LegacyOwner); Items(log.OwnRoots, Field); Items(log.OfficialRoots, Field); Items(log.ExcludedRoots, Field); Items(log.DeferredCompressions, Field);
                Field(ref log.AccountKey); Field(ref log.RootTurn); Field(ref log.CurrentTurn); Field(ref log.HistoryStart); Field(ref log.Line); Field(ref log.Subagent); Field(ref log.SeenCounts);
                Field(ref log.NewRequestSeen); Field(ref log.CompleteTokenTail); Field(ref log.InTurn); Field(ref log.TurnSawToken);
                Field(ref log.PendingTier); Field(ref log.ActiveTier); Field(ref log.PendingTierTicks); Field(ref log.ActiveTierTicks);
                Field(ref log.MetadataAt); Field(ref log.Previous);
                var pending = log.PendingRecord != null; Field(ref pending);
                if (pending) { Field(ref log.PendingRecord); Field(ref log.RecordLine); Field(ref log.Compacted); }
                var tail = log.Tail != null; Field(ref tail); if (tail) Field(ref log.Tail);
                Items(log.Entries, Field,suffix ? log.BaseEntries : 0); Items(log.Issues, Field);
                Items(log.Snapshots, Field,suffix ? log.BaseSnapshots : 0);
                Items(log.TurnRecords, Field,suffix ? log.BaseRecords : 0);
                Items(log.TurnIssues, Field); Items(log.StartedTurns, Field); Items(log.CompletedTurns, Field); Items(log.AbortedTurns, Field);
                var weekly = log.WeeklySamples != null; Field(ref weekly);
                if (weekly) { if (reader != null) log.WeeklySamples = new List<WeeklyLogSample>(); Items(log.WeeklySamples, Field,suffix ? log.BaseSamples : 0); }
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
                // Rule 15 could have discarded an unfinished prefix at 512 records.
                if (reader != null) log.ReplayLegacyPrefix = !log.SeenCounts;
                if (reader == null)
                {
                    writer.Write(log.VerifyAfter);
                    foreach (var range in log.Ranges) { writer.Write(range.End); writer.Write(range.Hash); }
                    int snapStart = suffix ? log.BaseSnapshots : 0;
                    var zeroOrigins = new List<Tuple<int, byte>>();
                    for (int i = snapStart; i < log.Snapshots.Count; i++)
                        if (log.Snapshots[i].ZeroOrigin != UnknownOrigin)
                            zeroOrigins.Add(Tuple.Create(i - snapStart, log.Snapshots[i].ZeroOrigin));
                    // The worker may restart between the per-response events and the
                    // first cumulative counter. Persist pending evidence and vetoes, too.
                    var records = suffix ? null : log.SeenCounts ? log.BaselineRecords : log.PrefixRecords;
                    int entryStart = suffix ? log.BaseEntries : 0;
                    bool responseTimes = false;
                    for (int i = entryStart; i < log.Entries.Count; i++)
                        if (log.Entries[i].ResponseAt != 0) { responseTimes = true; break; }
                    bool hasLineage = !suffix && (log.ForkedFrom != null || log.HistoryBaseThread != null ||
                        log.HistoryBaseSession != null || log.LineageConflict);
                    bool positions = LedgerFrame && log.LineEnds != null;
                    bool hasPageId = LedgerFrame && !suffix && log.PageId != null;
                    bool v5 = hasPageId || positions && log.FrameExtVersion >= 5;
                    bool extended = v5 || positions || pending && log.PendingUsesTurnTier;
                    if (extended || records != null || log.PrefixCorrupt || responseTimes || hasLineage || log.Snapshots.Count>snapStart)
                    {
                        writer.Write(-1L);
                        writer.Write((byte)(v5 ? 5 : extended ? 4 : 3));
                        writer.Write(log.PrefixCorrupt);
                        Items(records ?? new List<PrefixRecord>(), Field);
                        writer.Write(zeroOrigins.Count);
                        foreach (var z in zeroOrigins) { writer.Write(z.Item1); writer.Write(z.Item2); }
                        for (int i = entryStart; i < log.Entries.Count; i++)
                            if (log.Entries[i].Response != null) writer.Write(log.Entries[i].ResponseAt);
                        string forked = suffix ? null : log.ForkedFrom;
                        string baseTh = suffix ? null : log.HistoryBaseThread;
                        string baseSe = suffix ? null : log.HistoryBaseSession;
                        bool conflict = !suffix && log.LineageConflict;
                        Field(ref forked);
                        Field(ref baseTh);
                        Field(ref baseSe);
                        Field(ref conflict);
                        Field(ref log.HistoryEndOrdinal);
                        Field(ref log.HistoryEndOffset);
                        for (int i = snapStart; i < log.Snapshots.Count; i++)
                        {
                            Field(ref log.Snapshots[i].Line);
                            Field(ref log.Snapshots[i].EndOffset);
                            Field(ref log.Snapshots[i].TotalWritten);
                            Field(ref log.Snapshots[i].LastWritten);
                        }
                        if (extended)
                        {
                            if (pending) Field(ref log.PendingUsesTurnTier);
                            writer.Write(positions);
                        }
                        if (positions)
                        {
                            // A separately flushed newline can change the last prefix end.
                            Items<long>(log.LineEnds, Field, suffix ? Math.Max(0,log.BaseLines-1) : 0);
                            for (int i = suffix ? log.BaseRecords : 0; i < log.TurnRecords.Count; i++)
                                Field(ref log.TurnRecords[i].Line);
                        }
                        if (v5)
                        {
                            string pageId = suffix ? null : log.PageId;
                            Field(ref pageId);
                        }
                    }
                }
                else if (reader.BaseStream.Position < reader.BaseStream.Length)
                {
                    log.VerifyAfter = reader.ReadInt64();
                    long start = 0;
                    while (reader.BaseStream.Position < reader.BaseStream.Length)
                    {
                        long end = reader.ReadInt64();
                        if (end == -1L)
                        {
                            byte extVersion = reader.ReadByte();
                            if (extVersion < 2 || extVersion > 5) throw new InvalidDataException();
                            log.FrameExtVersion = extVersion;
                            log.PrefixCorrupt = reader.ReadBoolean();
                            var records = new List<PrefixRecord>();
                            Items(records, Field);
                            // Every prefix record must have a corresponding turn record on this page.
                            if (records.Count > log.TurnRecords.Count) throw new InvalidDataException();
                            if (records.Count > 0)
                            {
                                if (log.SeenCounts) log.BaselineRecords = records;
                                else log.PrefixRecords = records;
                            }
                            int zCount = reader.ReadInt32();
                            if (zCount < 0 || zCount > log.Snapshots.Count) throw new InvalidDataException();
                            for (int i = 0; i < zCount; i++)
                            {
                                int idx = reader.ReadInt32();
                                byte origin = reader.ReadByte();
                                if (idx < 0 || idx >= log.Snapshots.Count || origin > OtherOrigin) throw new InvalidDataException();
                                log.Snapshots[idx].ZeroOrigin = origin;
                            }
                            foreach (var e in log.Entries)
                                if (e.Response != null) e.ResponseAt = reader.ReadInt64();
                            if (extVersion >= 3)
                            {
                                log.ReplayLegacyPrefix = false;
                                Field(ref log.ForkedFrom);
                                Field(ref log.HistoryBaseThread);
                                Field(ref log.HistoryBaseSession);
                                Field(ref log.LineageConflict);
                                Field(ref log.HistoryEndOrdinal);
                                Field(ref log.HistoryEndOffset);
                                foreach (var snapshot in log.Snapshots)
                                {
                                    Field(ref snapshot.Line);
                                    Field(ref snapshot.EndOffset);
                                    Field(ref snapshot.TotalWritten);
                                    Field(ref snapshot.LastWritten);
                                }
                            }
                            if (extVersion >= 4)
                            {
                                if (pending) Field(ref log.PendingUsesTurnTier);
                                if (reader.ReadBoolean())
                                {
                                    log.LineEnds = new List<long>();
                                    Items<long>(log.LineEnds, Field);
                                    foreach (var record in log.TurnRecords) Field(ref record.Line);
                                }
                            }
                            if (extVersion >= 5)
                            {
                                Field(ref log.PageId);
                            }
                            break;
                        }
                        var range = new ReadRange { End = end, Hash = reader.ReadBytes(32) };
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
        // Old, unowned archives cannot contribute to an account until a matching
        // thread supplies proof. Keep their exact index frame, never conversation text.
        // Leave two extra local dates on either side of the 90-day UTC sync range.
        private static bool CanPack(Log log, DateTimeOffset cutoff)
        {
            return !LocalOnly && log.AccountKey==null && log.VerifyAfter==0 &&
                log.Entries.Count!=0 && log.Entries.All(e=>e.At<cutoff) &&
                log.DeferredCompressions.All(e=>e.At<cutoff) &&
                log.Issues.All(i=>i.Code!="SOURCE_UNCONFIRMED" || i.At!=default(DateTimeOffset) && i.At<cutoff);
        }

        private static Log PackSummary(Log log, DateTimeOffset cutoff)
        {
            using (var frame=new MemoryStream())
            using (var writer=new BinaryWriter(frame))
            {
                new IndexCodec(writer,log.StringCount).FileSummary(log);
                writer.Flush();
                return Pack(log,frame.GetBuffer(),(int)frame.Length,cutoff);
            }
        }

        private static Log Pack(Log log, byte[] frame, int length, DateTimeOffset cutoff)
        {
            var cursor=ActivityCursor(log);
            cursor.IndexDirty=log.IndexDirty;
            cursor.FrameLength=length;
            cursor.ColdUntil=cutoff;
            using (var bytes=new MemoryStream())
            {
                using (var zipped=new System.IO.Compression.DeflateStream(bytes,System.IO.Compression.CompressionLevel.Fastest,true))
                    zipped.Write(frame,0,length);
                cursor.ColdFrame=bytes.ToArray();
            }
            return cursor;
        }

        private static Log Expand(Log cursor)
        {
            using (var source=new MemoryStream(cursor.ColdFrame,false))
            using (var zipped=new System.IO.Compression.DeflateStream(source,System.IO.Compression.CompressionMode.Decompress))
            using (var frame=new MemoryStream(cursor.FrameLength))
            using (var reader=new BinaryReader(frame))
            {
                zipped.CopyTo(frame);
                frame.Position=0;
                var log=new Log { FileKey=cursor.FileKey, IndexDirty=cursor.IndexDirty };
                new IndexCodec(reader).FileSummary(log);
                log.Anchor=cursor.Anchor;
                log.AnchorHashed=cursor.AnchorHashed;
                return log;
            }
        }

        private static void RestoreArchives(long first, bool checkOwners=false)
        {
            HashSet<string> proof=null;
            foreach (var cursor in Logs.Values.Where(l=>l.ColdFrame!=null).ToArray())
            {
                if (first>=cursor.ColdUntil.UtcTicks)
                {
                    if (!checkOwners || !cursor.LegacyOwner || cursor.Subagent || cursor.Thread==null) continue;
                    if (proof==null) proof=new HashSet<string>(Logs.Values.Where(l=>l.AccountKey!=null)
                        .Select(l=>l.Subagent ? l.Parent : l.Thread),StringComparer.Ordinal);
                    if (!proof.Contains(cursor.Thread)) continue;
                }
                Logs[cursor.FileKey]=Expand(cursor);
                MergedVersion=-1;
            }
        }

        private static void LoadIndex(Dictionary<string, Log> indexed)
        {
            BuildingIndex=false;
            ReadIndexFrames(IndexPath,indexed);
            if (!WorkerIndex || !RebuildIndex) return;
            // Validate incomplete builds with the same checksum, identity and tail checks.
            ReadOnlyIndex=false;
            if (!File.Exists(IndexPath+".resume")) return;
            ReadIndexFrames(IndexPath+".resume",indexed);
            BuildingIndex=!RebuildIndex;
        }

        private static void ReadIndexFrames(string path, Dictionary<string, Log> indexed, HashSet<string> skip=null)
        {
            try
            {
                IndexBytes = 0;
                RebuildIndex = true;
                using (var stream = new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read,65536))
                using (var r = new BinaryReader(stream))
                {
                    int magic=r.ReadInt32();
                    // Earlier summaries cannot identify real (non-replayed) turns or missing compactions.
                    if (magic != IndexMagic || r.ReadString() != PathId(Root + (LocalOnly ? "\0local" : "\0account"))) return;
                    // The first field of every frame is its interned file ID. Only the latest
                    // frame for a session is needed, even after many incremental checkpoints.
                    var latest = new Dictionary<string, long>(StringComparer.Ordinal);
                    while (stream.Position < stream.Length)
                    {
                        var start=stream.Position;
                        var length=r.ReadInt32();
                        if (length<=0 || length>stream.Length-stream.Position-32) throw new InvalidDataException();
                        stream.Position+=32;
                        var end=stream.Position+length;
                        if (r.ReadInt32()!=0) throw new InvalidDataException();
                        var id=r.ReadString();
                        if (id.Length!=44 || stream.Position>end) throw new InvalidDataException();
                        latest[id]=start;
                        stream.Position=end;
                    }
                    // Reuse one frame buffer. An incremental index can be twice the live size.
                    var buffer=new byte[0];
                    var cutoff=DateTimeOffset.UtcNow.AddDays(-94);
                    foreach (var pair in latest.OrderBy(p=>p.Value))
                    {
                        if (skip!=null && skip.Contains(pair.Key)) continue;
                        if (stream.Position!=pair.Value) stream.Position=pair.Value;
                        int length=r.ReadInt32();
                        var checksum=r.ReadBytes(32);
                        if (length>buffer.Length) buffer=new byte[length];
                        if (r.Read(buffer,0,length)!=length || !checksum.SequenceEqual(Hasher.ComputeHash(buffer,0,length)))
                            throw new InvalidDataException();
                        using (var part=new MemoryStream(buffer,0,length,false))
                        using (var input=new BinaryReader(part))
                        {
                            var log=new Log(); new IndexCodec(input).FileSummary(log);
                            if (part.Position!=part.Length || log.Offset<0 || log.Offset>log.Length) throw new InvalidDataException();
                            if (log.VerifyAfter!=0) log.PendingFrame=Convert.ToBase64String(checksum);
                            if (CanPack(log,cutoff)) log=Pack(log,buffer,length,cutoff);
                            indexed.Add(log.FileId,log);
                        }
                    }
                    IndexBytes=stream.Length;
                    RebuildIndex = false;
                }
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
                var path = BuildingIndex ? IndexPath+".resume" : IndexPath;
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
                            if (log.ColdFrame==null) new IndexCodec(output, log.StringCount).FileSummary(log);
                            else using (var source=new MemoryStream(log.ColdFrame,false))
                                using (var zipped=new System.IO.Compression.DeflateStream(source,System.IO.Compression.CompressionMode.Decompress))
                                    zipped.CopyTo(frame);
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
