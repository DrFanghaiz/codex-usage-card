using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        // The host, worker and offline replay select the backend before opening a root.
        public static bool UseLedger { get; set; }
        private const byte UnknownOrigin=0, OfficialOrigin=1, OtherOrigin=2;

        private static string LedgerPath(string root)
        {
            string id=PathId(NormalizeDirectoryPath(root)).Replace('/','_').Replace('+','-').TrimEnd('=');
            return Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"machine-usage."+id+".v1.sqlite");
        }

        // A frame is the filtered observation stream of a single physical page,
        // including its cursor. IndexCodec never serializes chat text or raw tails.
        // The staging area is resumable and invisible to normal readers.
        // Rule 23 parses Codex's <ThreadUUID>_<PageUUID> rollout filenames, validates
        // the thread prefix, and verifies offline legacy plain frames against their
        // compressed archives. Force an on-disk rescan so PageId and links are rebuilt.
        // Rule 24 reprojects the stored frames. The wire format and page
        // coordinates have not changed; offline sources remain available.
        private const int RulesVersion=24;
        private const int PageCoordinatesVersion=23;
        private const string LedgerSchema=@"
CREATE TABLE IF NOT EXISTS meta(rev INTEGER NOT NULL, rules INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS archives(id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS scan_errors(failed INTEGER PRIMARY KEY);
CREATE TABLE IF NOT EXISTS staging(id TEXT PRIMARY KEY, size INTEGER, created INTEGER, written INTEGER, verify INTEGER, frame BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS sources(id TEXT PRIMARY KEY, size INTEGER, created INTEGER, written INTEGER, verify INTEGER, family TEXT, firstAt INTEGER, lastAt INTEGER);
CREATE INDEX IF NOT EXISTS families ON sources(family);
CREATE TABLE IF NOT EXISTS observations(id TEXT PRIMARY KEY, frame BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS tails(id TEXT PRIMARY KEY, frame BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS links(link TEXT, id TEXT, PRIMARY KEY(link,id)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS links_by_file ON links(id);
CREATE TABLE IF NOT EXISTS evidence(at INTEGER, reset REAL, owner TEXT, PRIMARY KEY(at,reset)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS breaks(firstAt INTEGER PRIMARY KEY,lastAt INTEGER,firstUsed REAL,lastUsed REAL);
CREATE TABLE IF NOT EXISTS events(k TEXT PRIMARY KEY, family TEXT, at INTEGER, origin INTEGER, owner TEXT, reason TEXT,
    input INTEGER, cached INTEGER, output INTEGER, model TEXT, tier INTEGER, turn TEXT, stamp TEXT, payload BLOB);
CREATE INDEX IF NOT EXISTS timeline ON events(at);
CREATE INDEX IF NOT EXISTS scoped ON events(owner,at);
CREATE INDEX IF NOT EXISTS by_family ON events(family);
CREATE INDEX IF NOT EXISTS by_turn ON events(turn);
CREATE TABLE IF NOT EXISTS gaps(family TEXT, at INTEGER, untilAt INTEGER, scope TEXT, payload BLOB);
CREATE INDEX IF NOT EXISTS gaps_family ON gaps(family);
CREATE INDEX IF NOT EXISTS gaps_until ON gaps(untilAt);
CREATE TABLE IF NOT EXISTS baseline_diag(family TEXT, at INTEGER, untilAt INTEGER, kind TEXT, reason TEXT, attribution TEXT);
CREATE INDEX IF NOT EXISTS baseline_family ON baseline_diag(family);
CREATE TABLE IF NOT EXISTS samples(family TEXT, at INTEGER, owner TEXT, used REAL, reset REAL, shortReset REAL, balance REAL, noCredits INTEGER);
CREATE INDEX IF NOT EXISTS samples_family ON samples(family);
CREATE INDEX IF NOT EXISTS samples_owner ON samples(owner,at);
CREATE UNIQUE INDEX IF NOT EXISTS sample_identity ON samples(family,at,owner,ifnull(used,-1),reset,shortReset,ifnull(balance,1e20),noCredits);
CREATE TABLE IF NOT EXISTS corrections(family TEXT, kind INTEGER, owner TEXT, at INTEGER, prior BLOB, current BLOB);
CREATE INDEX IF NOT EXISTS corrections_family ON corrections(family);
CREATE TABLE IF NOT EXISTS changes(owner TEXT, slot INTEGER, rev INTEGER, PRIMARY KEY(owner,slot)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS transfers(owner TEXT, stamp TEXT, k TEXT, at INTEGER, PRIMARY KEY(owner,stamp)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS page_aliases(id TEXT PRIMARY KEY, canonical TEXT NOT NULL, line_limit INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS page_aliases_canonical ON page_aliases(canonical);
CREATE TABLE IF NOT EXISTS page_diag(family TEXT PRIMARY KEY, unrecognized INTEGER NOT NULL, missing INTEGER NOT NULL, mismatch INTEGER NOT NULL, conflict INTEGER NOT NULL, bounded INTEGER NOT NULL, reconciled INTEGER NOT NULL);";

        private static byte[] LedgerBytes(Log log=null,Entry entry=null,Issue issue=null,bool suffix=false)
        {
            using (var data=new MemoryStream())
            using (var writer=new BinaryWriter(data))
            {
                var codec=new IndexCodec(writer,log==null ? 8 : log.StringCount){LedgerFrame=true};
                if (log!=null) codec.FileSummary(log,suffix);
                else if (entry!=null) codec.Field(ref entry);
                else codec.Field(ref issue);
                writer.Flush();
                if (log==null) return data.ToArray();
                using (var packed=new MemoryStream())
                {
                    // An IndexCodec file starts with string id zero. A negative
                    // prefix distinguishes compressed frames from the initial import.
                    packed.WriteByte(255);
                    using (var stream=new System.IO.Compression.DeflateStream(packed,System.IO.Compression.CompressionLevel.Fastest,true))
                        stream.Write(data.GetBuffer(),0,(int)data.Length);
                    return packed.ToArray();
                }
            }
        }

        private static Log ReadFrame(string id,byte[] bytes)
        {
            var log=new Log {FileKey=id,Neutral=true};
            if (bytes.Length==0) throw new InvalidDataException("Empty usage ledger page");
            using (var frame=new MemoryStream())
            {
                if (bytes[0]==255)
                {
                    using (var stream=new System.IO.Compression.DeflateStream(new MemoryStream(bytes,1,bytes.Length-1,false),System.IO.Compression.CompressionMode.Decompress))
                        stream.CopyTo(frame);
                    frame.Position=0;
                }
                using (var reader=new BinaryReader(bytes[0]==255 ? frame : new MemoryStream(bytes,false)))
                    new IndexCodec(reader){LedgerFrame=true}.FileSummary(log);
            }
            if (log.FileId!=id) throw new InvalidDataException("Usage ledger page mismatch");
            return log;
        }

        // The scanner only appends these four streams. All replaceable state,
        // including turn sets, pending compacted records and hashes, lives in
        // the most recent frame. There is never a chain of unbounded deltas.
        private static Log LedgerPage(string id,byte[] frame,byte[] tail)
        {
            var prefix=ReadFrame(id,frame);
            var log=tail==null ? prefix : ReadFrame(id,tail);
            log.BaseEntries=prefix.Entries.Count;
            log.BaseSnapshots=prefix.Snapshots.Count;
            log.BaseRecords=prefix.TurnRecords.Count;
            log.BaseLines=prefix.Line;
            log.BaseSamples=prefix.WeeklySamples==null ? 0 : prefix.WeeklySamples.Count;
            if (tail!=null)
            {
                // v3.6.0 could fill in an imported page's missing creation time
                // with a metadata-only tail. Never splice a different file or
                // any new events onto an unidentified prefix.
                bool restored=prefix.Created==default(DateTime) && log.Created!=default(DateTime) &&
                    log.Offset==prefix.Offset && log.Length==prefix.Length && log.Written==prefix.Written &&
                    log.Thread==prefix.Thread && log.AccountKey==prefix.AccountKey && log.Anchor.SequenceEqual(prefix.Anchor) &&
                    log.Entries.Count==0 && log.Snapshots.Count==0 && log.TurnRecords.Count==0 &&
                    (log.WeeklySamples==null || log.WeeklySamples.Count==0);
                if (log.Offset<prefix.Offset || (log.Created!=prefix.Created && !restored) || log.BaseSamples>0 && log.WeeklySamples==null)
                    throw new InvalidDataException("Inconsistent usage ledger tail");
                if (restored) log.BaseEntries=0; // Fold the repaired pair on its next write.
                log.Entries.InsertRange(0,prefix.Entries);
                log.Snapshots.InsertRange(0,prefix.Snapshots);
                log.TurnRecords.InsertRange(0,prefix.TurnRecords);
                if (log.LineEnds!=null && prefix.Line>1)
                {
                    if (prefix.LineEnds==null || prefix.LineEnds.Count!=prefix.Line)
                        throw new InvalidDataException("Missing ledger line positions");
                    log.LineEnds.InsertRange(0,prefix.LineEnds.Take(prefix.Line-1));
                }
                if (log.BaselineRecords == null && prefix.BaselineRecords != null) log.BaselineRecords = prefix.BaselineRecords;
                if (log.PageId == null && prefix.PageId != null) log.PageId = prefix.PageId;
                if (prefix.FrameExtVersion > 0 && (log.FrameExtVersion == 0 || prefix.FrameExtVersion < log.FrameExtVersion))
                    log.FrameExtVersion = prefix.FrameExtVersion;
                if (log.ForkedFrom == null && prefix.ForkedFrom != null) log.ForkedFrom = prefix.ForkedFrom;
                if (log.HistoryBaseThread == null && prefix.HistoryBaseThread != null) log.HistoryBaseThread = prefix.HistoryBaseThread;
                if (log.HistoryBaseSession == null && prefix.HistoryBaseSession != null) log.HistoryBaseSession = prefix.HistoryBaseSession;
                log.HistoryEndOrdinal=prefix.HistoryEndOrdinal;
                log.HistoryEndOffset=prefix.HistoryEndOffset;
                if (!log.LineageConflict && prefix.LineageConflict) log.LineageConflict = true;
                if (!log.PrefixCorrupt && prefix.PrefixCorrupt) log.PrefixCorrupt = true;
                if (log.BaseSamples>0) log.WeeklySamples.InsertRange(0,prefix.WeeklySamples);
            }
            if (log.LineEnds!=null && log.LineEnds.Count!=log.Line)
                throw new InvalidDataException("Inconsistent ledger line positions");
            return log;
        }

        private static Entry LedgerEntry(byte[] bytes)
        {
            Entry entry=null;
            using (var reader=new BinaryReader(new MemoryStream(bytes,false)))
                new IndexCodec(reader){LedgerFrame=true}.Field(ref entry);
            return entry;
        }

        // Only checksum-verified, otherwise missing pages are candidates. The
        // previous local index had no source evidence; never promote its totals
        // into an account. Force a fresh parse if the original path reappears.
        private static void ImportOrphanFrames(List<FileInfo> files,Dictionary<string,long[]> cursors,List<Log> batch)
        {
            var known=new HashSet<string>(files.Select(f=>PathId(f.FullName)));
            known.UnionWith(cursors.Keys);
            var originalMode=LocalOnly;
            try
            {
                foreach (bool local in new[]{false,true})
                {
                    LocalOnly=local;
                    if (!File.Exists(IndexPath)) continue;
                    var orphaned=new Dictionary<string,Log>();
                    ReadIndexFrames(IndexPath,orphaned,known);
                    foreach (var page in orphaned.Values)
                    {
                        var log=page.ColdFrame==null ? page : Expand(page);
                        if (log.Thread==null || log.Entries.Count==0) continue;
                        log.Neutral=true;
                        log.Created=DateTime.MinValue;
                        log.Entries.RemoveAll(e=>!e.HasBaseline || e.Usage.Key!=e.LastKey);
                        var samples=(log.WeeklySamples??new List<WeeklyLogSample>()).ToLookup(p=>p.UtcTicks);
                        foreach (var e in log.Entries)
                        {
                            e.Origin=local ? UnknownOrigin : OfficialOrigin;
                            e.ObservedAt=e.At.UtcTicks;
                            var matching=samples[e.ObservedAt].Select(s=>s.Reset).Distinct().ToArray();
                            if (matching.Length==1) e.Reset=matching[0];
                        }
                        batch.Add(log);
                        known.Add(log.FileId);
                    }
                }
            }
            finally { LocalOnly=originalMode; RebuildIndex=false; IndexBytes=0; }
        }

        // Upload acknowledgements are tied to one account and one immutable
        // revision. A scan completing during a network round trip stays pending.
        public static void CheckLedgerUpload(string root,string key,long revision,bool acknowledge,object[] heldSlots=null)
        {
            if (revision==0) return;
            using (var db=new LedgerDb(LedgerPath(root),!acknowledge))
            {
                if (acknowledge)
                {
                    // The server may have acknowledged a mixed snapshot with
                    // old protected slots. Only the fresh slots have advanced.
                    if (heldSlots!=null && heldSlots.Length!=0)
                    {
                        db.Exec("CREATE TEMP TABLE held(slot INTEGER PRIMARY KEY)");
                        using (var keep=db.Prepare("INSERT OR IGNORE INTO held VALUES(?)"))
                            foreach (var slot in heldSlots) keep.Run(Convert.ToInt64(slot)/300);
                    }
                    var filter=heldSlots!=null && heldSlots.Length!=0 ? " AND slot NOT IN (SELECT slot FROM held)" : "";
                    using (var ack=db.Prepare("DELETE FROM changes WHERE owner=? AND rev<=?"+filter))
                        ack.Run(key,revision);
                    return;
                }
                using (var r=db.Prepare("SELECT rev FROM meta WHERE NOT EXISTS(SELECT 1 FROM staging) AND NOT EXISTS(SELECT 1 FROM scan_errors)"))
                    if (!r.Step() || r.Int(0)!=revision) throw new IOException("Usage ledger revision changed");
            }
        }

        public static long PendingObservation(string root,DateTimeOffset now)
        {
            // A request can wake the ordinary quota sampler without marking
            // this login as the owner or advertising activity to peers.
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare(@"SELECT max(at) FROM events WHERE owner IS NULL AND origin=1 AND at>? AND at<=?
AND reason IN ('no-history','no-confirmation','login-mismatch','unseen-reset')"))
            {
                r.Bind(now.AddMinutes(-10).UtcTicks,now.UtcTicks);
                return r.Step() && !r.Null(0) ? r.Int(0) : 0;
            }
        }

        public static Dictionary<string,object> LedgerSummary(string root)
        {
            using (var db=new LedgerDb(LedgerPath(root),true))
            using (var r=db.Prepare(@"SELECT rev,(SELECT count(*) FROM sources WHERE id NOT LIKE 'g:%'),(SELECT count(*) FROM archives),
(SELECT count(*) FROM gaps WHERE scope IS NOT '?'),(SELECT count(*) FROM transfers),
(SELECT count(*) FROM changes),count(*),coalesce(sum(input+output),0),
coalesce(sum(owner IS NULL AND origin<>2),0),coalesce(sum(CASE WHEN owner IS NULL AND origin<>2 THEN input+output ELSE 0 END),0),
(SELECT count(*) FROM sources WHERE id LIKE 'g:%'),
(SELECT count(*) FROM gaps WHERE scope IS NOT '?' AND scope IS NOT '!' AND at=0 AND untilAt>0),
(SELECT count(*) FROM gaps WHERE scope IS NOT '?' AND scope IS NOT '!' AND at>0 AND at<untilAt)
FROM events CROSS JOIN meta"))
            {
                if (!r.Step()) throw new IOException("Ledger summary unavailable");
                string[] names={"Revision","Sources","Archives","Gaps","Transfers","ChangedSlots","Events","Tokens","PendingEvents","PendingTokens","ArchivedGenerations","OpenGaps","BoundedGaps"};
                var result=new Dictionary<string,object>();
                for (int i=0;i<names.Length;i++) result[names[i]]=r.Int(i);
                return result;
            }
        }

        private static List<string> LegacyPlainCandidateIds(FileInfo zstFile)
        {
            var ids = new List<string>();
            if (zstFile == null || !zstFile.Name.EndsWith(".jsonl.zst", StringComparison.OrdinalIgnoreCase)) return ids;
            string full = zstFile.FullName;
            string plainFull = full.Substring(0, full.Length - 4);
            var seen = new HashSet<string>(StringComparer.Ordinal);
            Action<string> addPath = p => {
                var id = PathId(p);
                if (seen.Add(id)) ids.Add(id);
            };
            addPath(plainFull);
            var dir = zstFile.Directory;
            for (int depth = 0; depth < 4 && dir != null; depth++, dir = dir.Parent)
            {
                if (!String.Equals(dir.Name, "archived_sessions", StringComparison.OrdinalIgnoreCase) || dir.Parent == null) continue;
                string plainName = Path.GetFileName(plainFull);
                string sessionsDir = Path.Combine(dir.Parent.FullName, "sessions");
                addPath(Path.Combine(sessionsDir, plainName));
                var dateMatch = System.Text.RegularExpressions.Regex.Match(plainName, @"^rollout-(\d{4})-(\d{2})-(\d{2})T",
                    System.Text.RegularExpressions.RegexOptions.CultureInvariant);
                if (dateMatch.Success)
                    addPath(Path.Combine(sessionsDir, dateMatch.Groups[1].Value, dateMatch.Groups[2].Value, dateMatch.Groups[3].Value, plainName));
                break;
            }
            return ids;
        }

        private static bool SameAliasCompatibleEntry(Log legacy, Entry a, Entry b)
        {
            if (a == null || b == null) return false;
            if (a.Key != b.Key || a.At != b.At || a.Thread != b.Thread ||
                a.Origin != b.Origin || a.Reset != b.Reset || a.ObservedAt != b.ObservedAt ||
                a.LastKey != b.LastKey || a.RootTurn != b.RootTurn || a.HasBaseline != b.HasBaseline ||
                !a.Usage.SameTokens(b.Usage) ||
                (a.Usage.WriteKnown && b.Usage.WriteKnown && a.Usage.Written != b.Usage.Written))
                return false;
            if (a.Response != null)
                return a.Response == b.Response && (a.ResponseAt == 0 || a.ResponseAt == b.ResponseAt) &&
                    a.Model == b.Model && a.ServiceTier == b.ServiceTier;
            if (a.ResponseAt != 0) return false;
            if (b.Response == null)
                return a.Model == b.Model && a.ServiceTier == b.ServiceTier;
            // Older frames (pre-Rule 20) could lose response pairing across an
            // intervening settings update while retaining the TurnRecord on identical bytes.
            if (a.Model != b.Model && a.Model != "unknown") return false;
            if (a.ServiceTier != b.ServiceTier && a.ServiceTier != TierUnknown && a.ServiceTier != TierDefault) return false;
            for (int i = 0; i < legacy.TurnRecords.Count; i++)
            {
                var tr = legacy.TurnRecords[i];
                if (tr.Response == b.Response && tr.Thread == a.Thread && tr.Key == a.Usage.Key &&
                    (a.RootTurn == null || tr.Root == a.RootTurn))
                    return true;
            }
            return false;
        }

        private static bool LegacyCompatibleWithArchive(Log legacy, Log canonical)
        {
            if (legacy == null || canonical == null || legacy == canonical) return false;
            if (legacy.PageId != null || String.IsNullOrEmpty(canonical.PageId)) return false;
            if (legacy.FrameExtVersion < 3 || canonical.LineEnds == null || canonical.LineEnds.Count != canonical.Line) return false;
            if (legacy.LineageConflict || legacy.PrefixCorrupt || legacy.Tail != null || legacy.TurnIssues.Count != 0) return false;
            if (canonical.LineageConflict || canonical.PrefixCorrupt || canonical.Tail != null || canonical.TurnIssues.Count != 0) return false;
            if (legacy.Line <= 0 || legacy.Line > canonical.Line || legacy.Length <= 0 || legacy.Offset <= 0 || legacy.Offset > legacy.Length) return false;
            if (legacy.Offset != canonical.LineEnds[legacy.Line - 1]) return false;
            if (legacy.Length > legacy.Offset && legacy.Line < canonical.Line && legacy.Length >= canonical.LineEnds[legacy.Line]) return false;
            if (legacy.Thread == null || legacy.Thread != canonical.Thread || legacy.Session == null ||
                !SamePageMetadata(legacy, canonical) || legacy.LegacyOwner != canonical.LegacyOwner) return false;
            if (legacy.LineEnds != null)
            {
                if (legacy.LineEnds.Count != legacy.Line) return false;
                for (int i = 0; i < legacy.Line; i++)
                    if (legacy.LineEnds[i] != canonical.LineEnds[i]) return false;
            }
            int lineLimit = legacy.Line;
            int snapCount = 0;
            for (int i = 0; i < canonical.Snapshots.Count; i++)
            {
                var b = canonical.Snapshots[i];
                if (b.Line <= 0) return false;
                if (b.Line > lineLimit) break;
                if (snapCount >= legacy.Snapshots.Count) return false;
                var a = legacy.Snapshots[snapCount++];
                if (a.Line != b.Line || a.EndOffset != b.EndOffset || a.At != b.At ||
                    a.EventKey != b.EventKey || a.Key != b.Key || a.Fingerprint != b.Fingerprint ||
                    a.ConfirmedConsumption != b.ConfirmedConsumption || a.ZeroOrigin != b.ZeroOrigin ||
                    a.Startup != b.Startup || a.HistoryKey != b.HistoryKey ||
                    a.TotalWritten != b.TotalWritten ||
                    (a.LastWritten.HasValue ? a.LastWritten != b.LastWritten : snapCount > 1 && b.LastWritten.HasValue))
                    return false;
            }
            if (snapCount != legacy.Snapshots.Count) return false;
            int turnCount = 0;
            for (int i = 0; i < canonical.TurnRecords.Count; i++)
            {
                var b = canonical.TurnRecords[i];
                if (b.Line <= 0) return false;
                if (b.Line > lineLimit) break;
                if (turnCount >= legacy.TurnRecords.Count) return false;
                var a = legacy.TurnRecords[turnCount++];
                if ((a.Line > 0 && a.Line != b.Line) || a.Root != b.Root || a.Thread != b.Thread ||
                    a.Response != b.Response || a.Key != b.Key)
                    return false;
            }
            if (turnCount != legacy.TurnRecords.Count) return false;
            int entryCount = 0;
            for (int i = 0; i < canonical.Entries.Count; i++)
            {
                var b = canonical.Entries[i];
                if (!EntryInCutPrefix(canonical, b, lineLimit)) continue;
                if (entryCount >= legacy.Entries.Count) return false;
                if (!SameAliasCompatibleEntry(legacy, legacy.Entries[entryCount++], b)) return false;
            }
            if (entryCount != legacy.Entries.Count) return false;
            int issueCount = 0;
            for (int i = 0; i < canonical.Issues.Count; i++)
            {
                var b = canonical.Issues[i];
                if (b.Line > 0 && b.Line > lineLimit) continue;
                if (issueCount >= legacy.Issues.Count) return false;
                var a = legacy.Issues[issueCount++];
                if (a.Code != b.Code || a.Key != b.Key || a.At != b.At || a.Missing != b.Missing ||
                    a.Excluded != b.Excluded || a.NeedsBaseline != b.NeedsBaseline || a.Before != b.Before ||
                    a.BaselineKey != b.BaselineKey)
                    return false;
            }
            if (issueCount != legacy.Issues.Count) return false;
            if (legacy.PendingRecord != null)
            {
                if (lineLimit == canonical.Line)
                {
                    var cp = canonical.PendingRecord;
                    if (cp == null || legacy.Compacted != canonical.Compacted ||
                        legacy.PendingRecord.Response != cp.Response || legacy.PendingRecord.At != cp.At ||
                        legacy.PendingRecord.Model != cp.Model || legacy.PendingRecord.Thread != cp.Thread ||
                        legacy.PendingRecord.RootTurn != cp.RootTurn || legacy.PendingRecord.ServiceTier != cp.ServiceTier ||
                        !legacy.PendingRecord.Usage.SameTokens(cp.Usage))
                        return false;
                }
                else
                {
                    if (legacy.Compacted || legacy.Entries.Count >= canonical.Entries.Count ||
                        legacy.Snapshots.Count >= canonical.Snapshots.Count)
                        return false;
                    var pending = legacy.PendingRecord;
                    var next = canonical.Snapshots[legacy.Snapshots.Count];
                    var paired = canonical.Entries[legacy.Entries.Count];
                    if (next.EventKey != paired.Key || paired.Response != pending.Response ||
                        paired.ResponseAt != pending.At.UtcTicks || paired.Model != pending.Model ||
                        paired.Thread != pending.Thread || paired.RootTurn != pending.RootTurn ||
                        paired.ServiceTier != pending.ServiceTier || !paired.Usage.SameTokens(pending.Usage) ||
                        (pending.Usage.WriteKnown && (!paired.Usage.WriteKnown || paired.Usage.Written != pending.Usage.Written)))
                        return false;
                }
            }
            if (legacy.WeeklySamples != null && legacy.WeeklySamples.Count > 0)
            {
                if (canonical.WeeklySamples == null || legacy.WeeklySamples.Count > canonical.WeeklySamples.Count)
                    return false;
                for (int i = 0; i < legacy.WeeklySamples.Count; i++)
                    if (!legacy.WeeklySamples[i].Equals(canonical.WeeklySamples[i])) return false;
            }
            return true;
        }

        private sealed class LegacyArchiveVerifier : IDisposable
        {
            public readonly Log Legacy;
            public readonly System.Security.Cryptography.SHA256 Hash;
            public readonly byte[] AnchorBuf;
            public int AnchorFilled;
            public int RangeIndex;
            public bool Failed;
            public LegacyArchiveVerifier(Log legacy)
            {
                Legacy = legacy;
                Hash = new System.Security.Cryptography.SHA256CryptoServiceProvider();
                AnchorBuf = new byte[(int)Math.Min(AnchorBytes, legacy.Offset)];
            }
            public void Dispose() { Hash.Dispose(); }
        }

        // Stream the decompressed archive once and verify every stored SHA-256
        // segment digest and tail anchor of each offline legacy plain-file candidate.
        private static List<Log> VerifyArchiveLegacyCandidates(string zstPath, Log zstLog, List<Log> candidates)
        {
            var verified = new List<Log>();
            if (candidates == null || candidates.Count == 0) return verified;
            var active = new List<LegacyArchiveVerifier>();
            try
            {
                foreach (var legacy in candidates)
                {
                    if (!LegacyCompatibleWithArchive(legacy, zstLog)) continue;
                    if (legacy.Ranges == null || legacy.Ranges.Count == 0 ||
                        legacy.Ranges[legacy.Ranges.Count - 1].End != legacy.Length) continue;
                    if (legacy.Anchor == null || legacy.Anchor.Length != 32 || !legacy.AnchorHashed) continue;
                    long prevEnd = 0;
                    bool rangesOk = true;
                    for (int i = 0; i < legacy.Ranges.Count; i++)
                    {
                        var r = legacy.Ranges[i];
                        if (r.End <= prevEnd || r.Hash == null || r.Hash.Length != 32) { rangesOk = false; break; }
                        prevEnd = r.End;
                    }
                    if (!rangesOk) continue;
                    active.Add(new LegacyArchiveVerifier(legacy));
                }
                if (active.Count == 0) return verified;
                var buffer = new byte[65536];
                long pos = 0;
                using (var archive = new ZstdReader(zstPath))
                {
                    int read;
                    while ((read = archive.Read(buffer)) > 0)
                    {
                        long chunkStart = pos;
                        long chunkEnd = pos + read;
                        for (int i = 0; i < active.Count; i++)
                        {
                            var v = active[i];
                            if (v.Failed) continue;
                            if (chunkStart < v.Legacy.Offset)
                            {
                                long anchorStart = v.Legacy.Offset - v.AnchorBuf.Length;
                                long ovStart = Math.Max(chunkStart, anchorStart);
                                long ovEnd = Math.Min(chunkEnd, v.Legacy.Offset);
                                if (ovEnd > ovStart)
                                {
                                    int copyLen = (int)(ovEnd - ovStart);
                                    Buffer.BlockCopy(buffer, (int)(ovStart - chunkStart), v.AnchorBuf, (int)(ovStart - anchorStart), copyLen);
                                    v.AnchorFilled += copyLen;
                                }
                            }
                            int offsetInChunk = 0;
                            while (v.RangeIndex < v.Legacy.Ranges.Count && chunkStart + offsetInChunk < chunkEnd)
                            {
                                long rangeEnd = v.Legacy.Ranges[v.RangeIndex].End;
                                long remainingChunk = chunkEnd - (chunkStart + offsetInChunk);
                                long remainingRange = rangeEnd - (chunkStart + offsetInChunk);
                                if (remainingRange <= 0) { v.Failed = true; break; }
                                int take = (int)Math.Min(remainingChunk, remainingRange);
                                v.Hash.TransformBlock(buffer, offsetInChunk, take, null, 0);
                                offsetInChunk += take;
                                if (chunkStart + offsetInChunk == rangeEnd)
                                {
                                    v.Hash.TransformFinalBlock(buffer, 0, 0);
                                    if (!v.Hash.Hash.SequenceEqual(v.Legacy.Ranges[v.RangeIndex].Hash))
                                    {
                                        v.Failed = true;
                                        break;
                                    }
                                    v.RangeIndex++;
                                    if (v.RangeIndex < v.Legacy.Ranges.Count) v.Hash.Initialize();
                                }
                            }
                        }
                        pos = chunkEnd;
                    }
                }
                long totalDecompressed = pos;
                for (int i = 0; i < active.Count; i++)
                {
                    var v = active[i];
                    if (v.Failed || v.RangeIndex != v.Legacy.Ranges.Count || v.Legacy.Length > totalDecompressed) continue;
                    if (v.Legacy.Line == zstLog.Line && v.Legacy.Length != totalDecompressed) continue;
                    if (v.AnchorFilled != v.AnchorBuf.Length) continue;
                    bool anchorOk = Digest(v.AnchorBuf).SequenceEqual(v.Legacy.Anchor) ||
                        (v.AnchorBuf.Length > 64 && Digest(v.AnchorBuf.Skip(v.AnchorBuf.Length - 64).ToArray()).SequenceEqual(v.Legacy.Anchor));
                    if (!anchorOk) continue;
                    verified.Add(v.Legacy);
                }
            }
            catch (IOException) { verified.Clear(); }
            catch (UnauthorizedAccessException) { verified.Clear(); }
            finally
            {
                for (int i = 0; i < active.Count; i++) active[i].Dispose();
            }
            return verified;
        }

        private static bool ScanLedger(string root)
        {
            var path=LedgerPath(root);
            using (var mutex=new System.Threading.Mutex(false,"Local\\CodexUsageLedger-"+Path.GetFileName(path)))
            {
                try { if (!mutex.WaitOne(3000)) throw new IOException("Usage scan already running"); }
                catch (System.Threading.AbandonedMutexException) { /* SQLite rolls back the uncommitted batch. */ }
                try
                {
                    using (var db=new LedgerDb(path))
                    {
                        db.Exec(LedgerSchema);
                        Root=root;
                        LastScanComplete=false;
                        var files=new List<FileInfo>();
                        var errors=new System.Collections.Concurrent.ConcurrentBag<string>();
                        ListFiles(root,files,errors);
                        if (!errors.IsEmpty)
                        {
                            db.Exec("INSERT OR IGNORE INTO scan_errors VALUES(1)");
                            return false;
                        }
                        var cursors=new Dictionary<string,long[]>();
                        using (var rows=db.Prepare("SELECT id,size,created,written,verify FROM sources UNION ALL SELECT id,size,created,written,verify FROM staging"))
                            while (rows.Step()) cursors[rows.Text(0)]=new[]{rows.Int(1),rows.Int(2),rows.Int(3),rows.Int(4)};
                        // Any page can become the predecessor of a future continuation.
                        // Rebuild line positions, rollout page IDs and links once on upgrade.
                        long currentRules;
                        long stagingRules = 0;
                        using (var uv=db.Prepare("PRAGMA user_version"))
                            if (uv.Step()) stagingRules=uv.Int(0);
                        // A fresh database has no committed revision yet, but it can
                        // already contain a checkpoint from an interrupted first scan.
                        using (var version=db.Prepare("SELECT rules FROM meta"))
                            currentRules=version.Step() ? version.Int(0) : 0;
                        if (currentRules>RulesVersion) throw new IOException("Usage ledger migration required");
                        if (currentRules<PageCoordinatesVersion)
                        {
                            cursors.Clear();
                            // Only resume checkpoints produced by this rule. Older
                            // frames may contain line ends but lack the page identity.
                            if (stagingRules==RulesVersion)
                                using (var rows=db.Prepare("SELECT id,size,created,written,verify,frame FROM staging WHERE verify>=0"))
                                    while (rows.Step())
                                    {
                                        var staged=ReadFrame(rows.Text(0),rows.Blob(5));
                                        if (staged.LineEnds!=null && staged.FrameExtVersion>=5)
                                            cursors[rows.Text(0)]=new[]{rows.Int(1),rows.Int(2),rows.Int(3),rows.Int(4)};
                                    }
                        }
                        var onDiskIds=new HashSet<string>(files.Select(f=>PathId(f.FullName)),StringComparer.Ordinal);
                        var seen=new HashSet<string>();
                        var archives=new HashSet<string>();
                        var batch=new List<Log>();
                        var batchAliases=new List<Tuple<string,string,long>>();
                        bool stagingPrepared=stagingRules==RulesVersion;
                        long batchBytes=0;
                        using (var get=db.Prepare(@"SELECT frame,NULL,1 FROM staging WHERE id=?1
UNION ALL SELECT o.frame,t.frame,0 FROM observations o LEFT JOIN tails t USING(id) WHERE id=?1 LIMIT 1"))
                        using (var getOffline=db.Prepare(@"SELECT verify,frame,NULL FROM staging WHERE id=?1
UNION ALL SELECT s.verify,o.frame,t.frame FROM sources s JOIN observations o USING(id) LEFT JOIN tails t USING(id) WHERE s.id=?1 AND s.id NOT LIKE 'g:%' LIMIT 1"))
                        using (var put=db.Prepare("INSERT OR REPLACE INTO staging VALUES(?,?,?,?,?,?)"))
                        using (var dropAliasId=db.Prepare("DELETE FROM page_aliases WHERE id=?"))
                        using (var dropAliasCanon=db.Prepare("DELETE FROM page_aliases WHERE canonical=?"))
                        using (var putAlias=db.Prepare("INSERT OR REPLACE INTO page_aliases VALUES(?,?,?)"))
                        {
                            Action flush=()=>{
                                if (batch.Count==0) return;
                                db.Exec("BEGIN IMMEDIATE");
                                if (currentRules<PageCoordinatesVersion && !stagingPrepared)
                                {
                                    db.Exec("UPDATE staging SET verify=-1");
                                    db.Exec("PRAGMA user_version="+RulesVersion.ToString(CultureInfo.InvariantCulture));
                                    stagingPrepared=true;
                                }
                                foreach (var item in batch)
                                {
                                    put.Run(item.FileId,item.Length,item.Created.Ticks,item.Written.Ticks,item.VerifyAfter,LedgerBytes(item));
                                    dropAliasId.Run(item.FileId);
                                    dropAliasCanon.Run(item.FileId);
                                }
                                foreach (var a in batchAliases) putAlias.Run(a.Item1,a.Item2,a.Item3);
                                db.Exec("COMMIT");
                                batch.Clear();
                                batchAliases.Clear();
                                batchBytes=0;
                            };
                            using (var built=db.Prepare("SELECT 1 FROM meta"))
                                if (!built.Step()) ImportOrphanFrames(files,cursors,batch);
                            foreach (var file in files.OrderByDescending(f=>f.LastWriteTimeUtc))
                            {
                                var id=PathId(file.FullName);
                                if (!seen.Add(id)) continue;
                                if (file.Name.EndsWith(".jsonl.zst",StringComparison.OrdinalIgnoreCase)) archives.Add(id);
                                long[] c;
                                if (cursors.TryGetValue(id,out c) && c[0]==file.Length && c[1]==file.CreationTimeUtc.Ticks &&
                                    c[2]==file.LastWriteTimeUtc.Ticks && (c[3]==0 || c[3]>DateTime.UtcNow.Ticks) &&
                                    (DateTime.UtcNow-file.LastWriteTimeUtc).Duration()>=TimeSpan.FromSeconds(2)) continue;
                                var log=c==null || c[1]==0 || c[3]<0 || !get.Bind(id).Step() ? new Log {FileId=id,Neutral=true} :
                                    get.Int(2)==1 ? ReadFrame(id,get.Blob(0)) : LedgerPage(id,get.Blob(0),get.Blob(1));
                                log.FileKey=file.FullName;
                                log.PreviousEntries=log.Tail==null ? log.Entries.Count : 0;
                                log.PreviousSamples=log.WeeklySamples==null ? 0 : log.WeeklySamples.Count;
                                bool changed;
                                try { changed=Update(file,log); }
                                catch (IOException) { db.Exec("INSERT OR IGNORE INTO scan_errors VALUES(1)"); throw; }
                                catch (UnauthorizedAccessException) { db.Exec("INSERT OR IGNORE INTO scan_errors VALUES(1)"); throw; }
                                if (changed)
                                {
                                    if (file.Name.EndsWith(".jsonl.zst",StringComparison.OrdinalIgnoreCase) &&
                                        !String.IsNullOrEmpty(log.PageId) && !log.LineageConflict && !log.PrefixCorrupt &&
                                        log.Tail==null && log.LineEnds!=null && log.LineEnds.Count==log.Line)
                                    {
                                        var candIds=LegacyPlainCandidateIds(file);
                                        var candLogs=new List<Log>();
                                        foreach (var candId in candIds)
                                        {
                                            if (onDiskIds.Contains(candId)) continue;
                                            if (!getOffline.Bind(candId).Step()) continue;
                                            long candVerify=getOffline.Int(0);
                                            if (candVerify>=0 && currentRules>=PageCoordinatesVersion) continue;
                                            try
                                            {
                                                var candLog=LedgerPage(candId,getOffline.Blob(1),getOffline.Blob(2));
                                                if (candLog.PageId==null) candLogs.Add(candLog);
                                            }
                                            catch (InvalidDataException) { }
                                        }
                                        if (candLogs.Count>0)
                                            foreach (var verifiedLegacy in VerifyArchiveLegacyCandidates(file.FullName,log,candLogs))
                                                batchAliases.Add(Tuple.Create(verifiedLegacy.FileId,log.FileId,(long)verifiedLegacy.Line));
                                    }
                                    batch.Add(log);
                                    batchBytes+=log.Length;
                                    if (batch.Count>=48 || batchBytes>=32*1024*1024 && (batch.Count>1 || log.BaseEntries==0)) flush();
                                }
                                if (WorkerProgress!=null) WorkerProgress();
                            }
                            // Only backfills need a durable intermediate checkpoint.
                            // The small final batch goes straight into the publish transaction.
                        }
                        nextCycleRead=DateTime.MinValue;
                        // A separate reader must not publish yesterday's ownership
                        // while the current authentication history is unavailable.
                        try { RefreshCycles(null); }
                        catch (IOException) { db.Exec("INSERT OR IGNORE INTO scan_errors VALUES(1)"); throw; }
                        catch (UnauthorizedAccessException) { db.Exec("INSERT OR IGNORE INTO scan_errors VALUES(1)"); throw; }
                        PublishLedger(db,archives,batch,batchAliases);
                        LastScanComplete=true;
                        return true;
                    }
                }
                finally
                {
                    mutex.ReleaseMutex();
                    Logs.Clear();
                    ClearMerged();
                }
            }
        }

        private static bool PriorGenerationClean(Log prior)
        {
            if (prior.Thread == null || prior.Session == null || prior.Snapshots.Count == 0 || prior.Tail != null || prior.LineageConflict)
                return false;
            for (int i = 0; i < prior.Issues.Count; i++)
            {
                var code = prior.Issues[i].Code;
                if (code == "INVALID_TIMESTAMP" || code == "INVALID_TOKEN_EVENT" || code == "COUNTER_RESET" || code == "MALFORMED_LINE")
                    return false;
            }
            Snapshot prevS = null;
            Counts prevC = null;
            bool hasVerifiable = false;
            for (int i = 0; i < prior.Snapshots.Count; i++)
            {
                var s = prior.Snapshots[i];
                var c = Entry.Counter(s.Key);
                if (c == null) return false;
                if (s.ConfirmedConsumption || s.Key == "0/0/0" && s.ZeroOrigin != UnknownOrigin) hasVerifiable = true;
                if (prevS != null)
                {
                    if (s.At < prevS.At) return false;
                    if (s.At == prevS.At && s.Key != prevS.Key) return false;
                    if (c.Minus(prevC) == null) return false;
                }
                prevS = s; prevC = c;
            }
            return hasVerifiable;
        }
        private static bool SameSnapshotDetail(Snapshot a, Entry ea, Snapshot b, Entry eb)
        {
            if (a.Key != b.Key || a.ConfirmedConsumption != b.ConfirmedConsumption || a.ZeroOrigin != b.ZeroOrigin)
                return false;
            long left,right;
            if (SnapshotWritten(a,false,out left) && SnapshotWritten(b,false,out right) && left!=right ||
                SnapshotWritten(a,true,out left) && SnapshotWritten(b,true,out right) && left!=right) return false;
            if (ea == null && eb == null) return true;
            if (ea == null || eb == null) return false;
            return ea.Origin == eb.Origin && ea.Reset == eb.Reset && ea.LastKey == eb.LastKey &&
                ea.RootTurn == eb.RootTurn && ea.Response == eb.Response && ea.ResponseAt == eb.ResponseAt &&
                ea.Model == eb.Model && ea.Usage.SameTokens(eb.Usage) &&
                (!ea.Usage.WriteKnown || !eb.Usage.WriteKnown || ea.Usage.Written==eb.Usage.Written);
        }
        // A truncation can be observed between two writes to the same file. Apply the
        // same replacement rule whether or not a scan saw that intermediate page.
        private static void RemoveReplacedReadings(Log prior, Dictionary<long,string> newer)
        {
            if (prior.Snapshots.Count==0 || newer.Count==0) return;
            var replaced=new HashSet<string>();
            var times=new HashSet<long>();
            foreach (var s in prior.Snapshots)
            {
                string key;
                if (newer.TryGetValue(s.At.UtcTicks,out key) && key!=s.EventKey)
                {
                    replaced.Add(s.EventKey);
                    times.Add(s.At.UtcTicks);
                }
            }
            if (replaced.Count==0) return;
            if (replaced.Contains(prior.Snapshots[0].EventKey)) prior.BaselineRecords=null;
            prior.Snapshots.RemoveAll(s=>replaced.Contains(s.EventKey));
            prior.Entries.RemoveAll(e=>replaced.Contains(e.Key));
            prior.Issues.RemoveAll(i=>replaced.Contains(i.Key));
            if (prior.WeeklySamples!=null) prior.WeeklySamples.RemoveAll(s=>times.Contains(s.UtcTicks));
        }

        // Only the working copies are filtered. Keep archived evidence intact on disk.
        private static void ResolveGenerations(Dictionary<string,long> revisions)
        {
            if (revisions.Count==0) return;
            foreach (var pages in Logs.Values.GroupBy(l=>new {
                Source=revisions.ContainsKey(l.FileId) ? l.FileId.Split(':')[1] : l.FileId,
                l.Thread,l.Session,l.Provider,l.AccountKey,l.Parent,l.Subagent,l.LegacyOwner
            }))
            {
                if (pages.Count()<2) continue;
                var newest=new Dictionary<long,string>();
                foreach (var page in pages.OrderByDescending(l=>revisions.ContainsKey(l.FileId) ? revisions[l.FileId] : long.MaxValue))
                {
                    RemoveReplacedReadings(page,newest);
                    foreach (var s in page.Snapshots) newest[s.At.UtcTicks]=s.EventKey;
                }
            }
        }

        private static bool ShouldArchivePriorGeneration(Log prior, Log current)
        {
            if (!PriorGenerationClean(prior)) return false;
            // Pure truncation to an empty file preserves the committed prior generation.
            if (current.Length == 0 && current.Thread == null && current.Session == null &&
                current.Snapshots.Count == 0 && current.Entries.Count == 0 && current.Issues.Count == 0)
                return true;
            if (current.Thread != prior.Thread || current.Session != prior.Session || current.Provider != prior.Provider ||
                current.Subagent != prior.Subagent || current.Parent != prior.Parent ||
                current.AccountKey != prior.AccountKey || current.LegacyOwner != prior.LegacyOwner ||
                current.LineageConflict ||
                (prior.ForkedFrom != null && current.ForkedFrom != null && prior.ForkedFrom != current.ForkedFrom) ||
                (prior.HistoryBaseThread != null && current.HistoryBaseThread != null && prior.HistoryBaseThread != current.HistoryBaseThread) ||
                (prior.HistoryBaseSession != null && current.HistoryBaseSession != null && prior.HistoryBaseSession != current.HistoryBaseSession))
                return false;
            for (int i = 0; i < current.Issues.Count; i++)
            {
                var code = current.Issues[i].Code;
                if (code == "INVALID_TIMESTAMP" || code == "INVALID_TOKEN_EVENT" || code == "COUNTER_RESET")
                    return false;
            }
            var curByTime = new Dictionary<long, List<Snapshot>>();
            foreach (var s in current.Snapshots)
            {
                List<Snapshot> list;
                if (!curByTime.TryGetValue(s.At.UtcTicks, out list)) curByTime[s.At.UtcTicks] = list = new List<Snapshot>();
                list.Add(s);
            }
            RemoveReplacedReadings(prior,curByTime.ToDictionary(p=>p.Key,p=>p.Value[0].EventKey));
            if (prior.Snapshots.Count==0) return false;
            // A rewritten page can share thousands of readings with its previous version.
            var oldEntries = prior.Entries.ToLookup(e=>e.Key);
            var newEntries = current.Entries.ToLookup(e=>e.Key);
            bool hasMissingSnapshot = false;
            foreach (var ps in prior.Snapshots)
            {
                List<Snapshot> matches;
                if (!curByTime.TryGetValue(ps.At.UtcTicks, out matches)) { hasMissingSnapshot = true; continue; }
                foreach (var cs in matches)
                    if (!SameSnapshotDetail(ps,oldEntries[ps.EventKey].FirstOrDefault(),cs,newEntries[cs.EventKey].FirstOrDefault())) return false;
            }
            bool hasMissingPrefix = prior.BaselineRecords != null && prior.BaselineRecords.Count > 0 &&
                (current.BaselineRecords == null || current.BaselineRecords.Count == 0);
            if (!hasMissingSnapshot && !hasMissingPrefix) return false;
            if (prior.BaselineRecords != null && current.BaselineRecords != null &&
                prior.Snapshots.Count > 0 && current.Snapshots.Count > 0 &&
                prior.Snapshots[0].At == current.Snapshots[0].At)
            {
                if (prior.BaselineRecords.Count != current.BaselineRecords.Count) return false;
                for (int i = 0; i < prior.BaselineRecords.Count; i++)
                {
                    var pr = prior.BaselineRecords[i];
                    var cr = current.BaselineRecords[i];
                    if (pr.Response != cr.Response || pr.At != cr.At || pr.RootTurn != cr.RootTurn ||
                        pr.Model != cr.Model || !pr.Usage.SameTokens(cr.Usage))
                        return false;
                }
            }
            var combined = new List<Tuple<Snapshot, Counts>>();
            foreach (var s in prior.Snapshots) combined.Add(Tuple.Create(s, Entry.Counter(s.Key)));
            foreach (var s in current.Snapshots)
            {
                var c = Entry.Counter(s.Key);
                if (c == null) return false;
                combined.Add(Tuple.Create(s, c));
            }
            combined.Sort((a, b) => a.Item1.At.CompareTo(b.Item1.At));
            for (int i = 1; i < combined.Count; i++)
            {
                if (combined[i].Item1.At == combined[i - 1].Item1.At)
                {
                    if (combined[i].Item1.Key != combined[i - 1].Item1.Key) return false;
                    continue;
                }
                if (combined[i].Item2.Minus(combined[i - 1].Item2) == null) return false;
            }
            var priorResponses = new Dictionary<string, Entry>(StringComparer.Ordinal);
            foreach (var e in prior.Entries)
                if (!String.IsNullOrEmpty(e.Response) && !priorResponses.ContainsKey(e.Response))
                    priorResponses[e.Response] = e;
            foreach (var e in current.Entries)
            {
                Entry pe;
                if (!String.IsNullOrEmpty(e.Response) && priorResponses.TryGetValue(e.Response, out pe))
                {
                    if (pe.Origin != e.Origin || pe.RootTurn != e.RootTurn || pe.Model != e.Model ||
                        pe.ResponseAt != e.ResponseAt || !pe.Usage.SameTokens(e.Usage))
                        return false;
                }
            }
            return true;
        }
        private static void WriteSourceLinks(LedgerDb.Statement link, string id, Log log)
        {
            if (log.Thread != null) link.Run("t" + log.Thread, id);
            if (log.Parent != null) link.Run("t" + log.Parent, id);
            if (log.ForkedFrom != null) link.Run("t" + log.ForkedFrom, id);
            if (log.HistoryBaseThread != null) link.Run("t" + log.HistoryBaseThread, id);
            if (!String.IsNullOrEmpty(log.PageId)) link.Run("p" + log.PageId, id);
            if (log.Parent != null) link.Run("p" + log.Parent, id);
            if (log.ForkedFrom != null) link.Run("p" + log.ForkedFrom, id);
            if (log.HistoryBaseThread != null) link.Run("p" + log.HistoryBaseThread, id);
            foreach (var response in log.Entries.Where(e => e.Response != null).Select(e => e.Response).Distinct())
                link.Run("r" + response, id);
            if (log.BaselineRecords != null)
                foreach (var response in log.BaselineRecords.Where(r => r.Response != null).Select(r => r.Response).Distinct())
                    link.Run("r" + response, id);
            foreach (var root in log.StartedTurns) link.Run("u" + root, id);
        }
        private static void ComputeSourceSpan(Log log, out long firstAt, out long lastAt)
        {
            var ticks = log.Entries.Select(e => e.At.UtcTicks)
                .Concat(log.Entries.Where(e => e.ObservedAt > 0).Select(e => e.ObservedAt))
                .Concat(log.Entries.Where(e => e.ResponseAt > 0).Select(e => e.ResponseAt))
                .Concat((log.BaselineRecords ?? new List<PrefixRecord>()).Select(r => r.At.UtcTicks))
                .Concat((log.WeeklySamples ?? new List<WeeklyLogSample>()).Select(s => s.UtcTicks))
                .Concat(log.Snapshots.Select(s => s.At.UtcTicks))
                .Concat(log.Issues.Where(i => i.At != default(DateTimeOffset)).Select(i => i.At.UtcTicks))
                .DefaultIfEmpty(0).ToArray();
            firstAt = log.Issues.Any(i => i.At == default(DateTimeOffset)) ? 0 : ticks.Min();
            lastAt = ticks.Max();
        }

        // A source can be related by rollout page, subagent ancestry or response.
        // Relink both sides on replacement; a missing file alone never deletes usage.
        private static void PublishLedger(LedgerDb db,HashSet<string> archives,List<Log> batch,List<Tuple<string,string,long>> batchAliases=null)
        {
            bool reproject=false;
            long rev=0, prevRules=0, stagingRules=0;
            using (var uv=db.Prepare("PRAGMA user_version"))
                if (uv.Step()) stagingRules=uv.Int(0);
            using (var r=db.Prepare("SELECT rev,rules FROM meta"))
                if (r.Step())
                {
                    rev=r.Int(0);
                    prevRules=r.Int(1);
                    if (prevRules>RulesVersion) throw new IOException("Usage ledger migration required");
                    if (prevRules<RulesVersion) reproject=true;
                }
            var dirty=new HashSet<string>(batch.Select(log=>log.FileId));
            using (var r=db.Prepare("SELECT id FROM staging")) while (r.Step()) dirty.Add(r.Text(0));
            if (reproject)
                using (var r=db.Prepare("SELECT id FROM sources")) while (r.Step()) dirty.Add(r.Text(0));
            var old=new Dictionary<double,string>();
            var before=new SortedList<long,double>();
            using (var r=db.Prepare("SELECT at,reset,owner FROM evidence ORDER BY at"))
                while (r.Step())
                {
                    if (r.Int(0)>0) before.Add(r.Int(0),r.Real(1));
                    else old.Add(r.Real(1),r.Text(2));
                }
            var oldBreaks=new Dictionary<long,Tuple<long,double,double>>();
            using (var r=db.Prepare("SELECT firstAt,lastAt,firstUsed,lastUsed FROM breaks"))
                while (r.Step()) oldBreaks.Add(r.Int(0),Tuple.Create(r.Int(1),r.Real(2),r.Real(3)));
            var changedBreaks=oldBreaks.Except(cycleBreaks).Concat(cycleBreaks.Except(oldBreaks)).ToArray();
            bool evidenceChanged=changedBreaks.Length!=0 || !before.SequenceEqual(observations) || old.Count!=cycles.Count ||
                cycles.Any(p=>!old.ContainsKey(p.Key) || old[p.Key]!=p.Value);
            var existing=new HashSet<string>();
            using (var r=db.Prepare("SELECT id FROM archives")) while (r.Step()) existing.Add(r.Text(0));
            if (rev>0 && !reproject && dirty.Count==0 && !evidenceChanged && existing.SetEquals(archives))
            {
                using (var error=db.Prepare("SELECT 1 FROM scan_errors"))
                    if (!error.Step()) return;
            }
            db.Exec("BEGIN IMMEDIATE");
            // Missing files keep their last known frame. Leave a durable rescan
            // request even if the file returns with its original timestamps.
            // Publishing a newly scanned page below replaces the marker.
            if (reproject && prevRules<PageCoordinatesVersion) db.Exec("UPDATE sources SET verify=-1 WHERE id NOT LIKE 'g:%'");
            var live=batch.ToDictionary(log=>log.FileId);
            var appendSamples=new Dictionary<string,int>();
            using (var discard=db.Prepare("DELETE FROM staging WHERE id=?"))
                foreach (var id in live.Keys) discard.Run(id);
            using (var del=db.Prepare("DELETE FROM archives WHERE id=?")) foreach (var id in existing.Except(archives)) del.Run(id);
            using (var add=db.Prepare("INSERT INTO archives VALUES(?)")) foreach (var id in archives.Except(existing)) add.Run(id);
            if (evidenceChanged)
            {
                // Invalidate only pages whose observed intervals overlap a changed
                // cycle. An appended identical quota reading needs no write.
                var resets=new HashSet<double>(cycles.Keys.Concat(old.Keys).Where(k=>!old.ContainsKey(k) || !cycles.ContainsKey(k) || old[k]!=cycles[k]));
                var priorEnd=before.LastOrDefault();
                var nextEnd=observations.LastOrDefault();
                // A routine confirmation only changes coverage since the old end.
                bool extend=priorEnd.Value>0 && nextEnd.Value==priorEnd.Value && nextEnd.Key>priorEnd.Key &&
                    before.Take(before.Count-1).SequenceEqual(observations.Take(observations.Count-1));
                using (var r=db.Prepare("SELECT id FROM sources WHERE lastAt>=? AND firstAt<=?"))
                using (var spans=db.Prepare(@"SELECT family FROM sources GROUP BY family
HAVING count(*)>1 AND min(firstAt)<=? AND (max(lastAt)>=? OR min(firstAt)=0)"))
                {
                    foreach (var pair in changedBreaks)
                    {
                        r.Bind(pair.Key,pair.Value.Item1);
                        while (r.Step()) dirty.Add(r.Text(0));
                        spans.Bind(pair.Value.Item1,pair.Key);
                        while (spans.Step()) dirty.Add(spans.Text(0));
                    }
                    if (extend)
                    {
                        r.Bind(priorEnd.Key,nextEnd.Key);
                        while (r.Step()) dirty.Add(r.Text(0));
                    }
                    else if (rev>0 && !reproject)
                    {
                        // Inserting or removing a switch can change the evidence
                        // on BOTH sides, even when the two resets differ by days.
                        var changed=before.Except(observations).Concat(observations.Except(before)).Select(p=>p.Key).ToArray();
                        if (changed.Length!=0)
                        {
                            var all=before.Keys.Concat(observations.Keys);
                            long first=changed.Min(),last=changed.Max();
                            r.Bind(all.Where(t=>t<first).DefaultIfEmpty(0).Max(),
                                all.Where(t=>t>last).DefaultIfEmpty(DateTime.MaxValue.Ticks).Min());
                            while (r.Step()) dirty.Add(r.Text(0));
                            // A corrected login may lie entirely between two pages.
                            // Recheck their shared counter chain even if neither file
                            // has an event during that login. Ordinary appends skip this.
                            spans.Bind(last,first);
                            while (spans.Step()) dirty.Add(spans.Text(0));
                        }
                    }
                    foreach (double reset in resets)
                    {
                        var end=reset>0 ? DateTimeOffset.FromUnixTimeSeconds((long)reset).UtcTicks : DateTime.MaxValue.Ticks;
                        var start=reset>0 ? end-TimeSpan.TicksPerDay*7 : 0;
                        r.Bind(start,end);
                        while (r.Step()) dirty.Add(r.Text(0));
                        spans.Bind(end,start);
                        while (spans.Step()) dirty.Add(spans.Text(0));
                    }
                }
                using (var remove=db.Prepare("DELETE FROM breaks WHERE firstAt=?"))
                using (var save=db.Prepare("INSERT INTO breaks VALUES(?,?,?,?)"))
                {
                    foreach (var row in oldBreaks.Except(cycleBreaks)) remove.Run(row.Key);
                    foreach (var row in cycleBreaks.Except(oldBreaks))
                        save.Run(row.Key,row.Value.Item1,row.Value.Item2,row.Value.Item3);
                }
                using (var remove=db.Prepare("DELETE FROM evidence WHERE at=? AND reset=?"))
                using (var save=db.Prepare("INSERT INTO evidence VALUES(?,?,?)"))
                {
                    foreach (var p in before.Except(observations)) remove.Run(p.Key,p.Value);
                    foreach (var p in observations.Except(before)) save.Run(p.Key,p.Value,null);
                    foreach (var reset in resets)
                    {
                        remove.Run(0,reset);
                        if (cycles.ContainsKey(reset)) save.Run(0,reset,cycles[reset]);
                    }
                }
            }
            using (var stage=db.Prepare("SELECT id,frame,verify FROM staging"))
            using (var loadExisting=db.Prepare("SELECT o.frame,t.frame FROM observations o LEFT JOIN tails t USING(id) WHERE id=?"))
            using (var existsObs=db.Prepare("SELECT 1 FROM observations WHERE id=?"))
            using (var basePage=db.Prepare("INSERT OR REPLACE INTO observations VALUES(?,?)"))
            using (var tail=db.Prepare("INSERT OR REPLACE INTO tails VALUES(?,?)"))
            using (var dropTail=db.Prepare("DELETE FROM tails WHERE id=?"))
            using (var prior=db.Prepare("SELECT id FROM sources WHERE family=(SELECT family FROM sources WHERE id=?)"))
            using (var clear=db.Prepare("DELETE FROM links WHERE id=?"))
            using (var link=db.Prepare("INSERT OR IGNORE INTO links VALUES(?,?)"))
            using (var save=db.Prepare("INSERT OR REPLACE INTO sources VALUES(?,?,?,?,?,?,?,?)"))
            using (var dropAliasId=db.Prepare("DELETE FROM page_aliases WHERE id=?"))
            using (var dropAliasCanon=db.Prepare("DELETE FROM page_aliases WHERE canonical=?"))
            using (var putAlias=db.Prepare("INSERT OR REPLACE INTO page_aliases VALUES(?,?,?)"))
            {
                int index=0;
                while (index<batch.Count || stage.Step())
                {
                    bool fromLive=index<batch.Count;
                    long stageVerify=fromLive ? 0L : stage.Int(2);
                    var log=fromLive ? batch[index++] : ReadFrame(stage.Text(0),stage.Blob(1));
                    var id=log.FileId;
                    log.FileKey=id;
                    if (log.BaseEntries>0 && log.Entries.Count-log.BaseEntries<128 &&
                        log.Snapshots.Count-log.BaseSnapshots<256 && log.TurnRecords.Count-log.BaseRecords<256)
                        tail.Run(id,LedgerBytes(log,suffix:true));
                    else
                    {
                        // Preserve committed verifiable prior-generation cumulative evidence on same-path
                        // overwrite, head compaction, truncation or upgrade rescan in an isolated generation row.
                        if (log.BaseEntries==0 && loadExisting.Bind(id).Step())
                        {
                            var oldLog=LedgerPage(id,loadExisting.Blob(0),loadExisting.Blob(1));
                            if (ShouldArchivePriorGeneration(oldLog,log))
                            {
                                // Rewriting the same page changes filesystem metadata, not its evidence.
                                oldLog.Created=oldLog.Written=default(DateTime);
                                oldLog.VerifyAfter=0;
                                var genId="g:"+id+":"+Convert.ToBase64String(Digest(LedgerBytes(oldLog)));
                                if (!existsObs.Bind(genId).Step())
                                {
                                    oldLog.FileId=genId;
                                    oldLog.FileKey=genId;
                                    oldLog.BaseEntries=oldLog.BaseSnapshots=oldLog.BaseRecords=oldLog.BaseSamples=0;
                                    basePage.Run(genId,LedgerBytes(oldLog));
                                    WriteSourceLinks(link,genId,oldLog);
                                }
                                // Frozen sources use the publishing revision as their logical write time.
                                // A returned page becomes the latest again without creating another copy.
                                long genFirst,genLast;
                                ComputeSourceSpan(oldLog,out genFirst,out genLast);
                                save.Run(genId,oldLog.Length,0L,rev+1,0L,genId,genFirst,genLast);
                                dirty.Add(genId);
                            }
                        }
                        dropTail.Run(id);
                        basePage.Run(id,fromLive ? LedgerBytes(log) : stage.Blob(1));
                    }
                    prior.Bind(id);
                    int previousPages=0;
                    while (prior.Step()) { dirty.Add(prior.Text(0)); previousPages++; }
                    if (!reproject && !evidenceChanged && previousPages==1 && log.BaseEntries>0 && log.BaseSamples>0)
                        appendSamples[id]=log.PreviousSamples;
                    clear.Run(id);
                    WriteSourceLinks(link,id,log);
                    if (fromLive)
                    {
                        dropAliasId.Run(id);
                        dropAliasCanon.Run(id);
                    }
                    long firstAt,lastAt;
                    ComputeSourceSpan(log,out firstAt,out lastAt);
                    // A staged legacy page can be absent throughout the upgrade.
                    // Keep its receipts, and still rescan if it returns unchanged.
                    bool staleStage=!fromLive && prevRules<PageCoordinatesVersion && (stagingRules!=RulesVersion || stageVerify<0);
                    long verify=staleStage || log.LineEnds==null || log.FrameExtVersion<5 ? -1 : log.VerifyAfter;
                    save.Run(id,log.Length,log.Created.Ticks,log.Written.Ticks,verify,id,firstAt,lastAt);
                }
                if (batchAliases!=null)
                    foreach (var a in batchAliases)
                    {
                        putAlias.Run(a.Item1,a.Item2,a.Item3);
                        dirty.Add(a.Item1);
                        dirty.Add(a.Item2);
                    }
            }
            db.Exec("DELETE FROM staging; PRAGMA user_version=0; DELETE FROM page_aliases WHERE id NOT IN (SELECT id FROM sources) OR canonical NOT IN (SELECT id FROM sources)");
            var visited=new HashSet<string>();
            var groups=new List<List<string>>();
            using (var adjacent=db.Prepare(@"SELECT DISTINCT b.id FROM links a JOIN links b ON a.link=b.link WHERE a.id=?1 AND a.id<>b.id
UNION SELECT canonical FROM page_aliases WHERE id=?1
UNION SELECT id FROM page_aliases WHERE canonical=?1"))
            foreach (var id in dirty)
            {
                if (!visited.Add(id)) continue;
                var group=new List<string>{id};
                for (int i=0;i<group.Count;i++)
                {
                    adjacent.Bind(group[i]);
                    while (adjacent.Step()) if (visited.Add(adjacent.Text(0))) group.Add(adjacent.Text(0));
                }
                group.Sort(StringComparer.Ordinal);
                groups.Add(group);
            }
            // Keep existing receipts for a strictly verified extension of an
            // isolated stream. All linkage, evidence and recovery cases below
            // still reproject the complete affected family.
            using (var prior=db.Prepare("SELECT count(*),max(at),sum(reason<>'cycle') FROM events WHERE family=?"))
            foreach (var group in groups)
            {
                string id=group[0];
                if (group.Count!=1 || !appendSamples.ContainsKey(id)) continue;
                var log=live[id];
                int start=log.PreviousEntries;
                if (log.Thread==null || log.Subagent || log.Parent!=null || log.ForkedFrom!=null ||
                    log.HistoryBaseThread!=null || log.LineageConflict || log.Tail!=null || log.Issues.Count!=0 ||
                    log.Snapshots.Count!=log.Entries.Count || start==0 || start>=log.Entries.Count) continue;
                if (!prior.Bind(id).Step() || prior.Int(0)!=start || prior.Int(2)!=0) continue;
                long last=prior.Int(1);
                var suffix=new Log {FileId=id,FileKey=id,Neutral=true,Session=log.Session,Thread=log.Thread,PageId=log.PageId,
                    Provider=log.Provider,AccountKey=log.AccountKey,LegacyOwner=log.LegacyOwner,WeeklySamples=log.WeeklySamples};
                var responses=new HashSet<string>();
                for (int i=start;i<log.Entries.Count;i++)
                {
                    var e=log.Entries[i];
                    if (e.At.UtcTicks<=last || !e.HasBaseline || e.LastKey!=e.Usage.Key || e.Origin!=OfficialOrigin ||
                        log.Snapshots[i].EventKey!=e.Key || AuthenticatedOwner(log,e.ObservedAt,e.Reset)==null ||
                        e.Response!=null && !responses.Add(e.Response)) break;
                    suffix.Entries.Add(e);
                    suffix.Snapshots.Add(log.Snapshots[i]);
                    last=e.At.UtcTicks;
                }
                if (start+suffix.Entries.Count!=log.Entries.Count || responses.Count!=0 &&
                    log.Entries.Take(start).Any(e=>e.Response!=null && responses.Contains(e.Response))) continue;
                live[id]=suffix;
                visited.Remove(id);
            }
            // Remember old receipts before replacing any family. One page can join
            // two old families, or a rewritten page can disconnect them.
            db.Exec(@"CREATE TEMP TABLE old_events(k TEXT PRIMARY KEY,owner TEXT,stamp TEXT,at INTEGER);
CREATE TEMP TABLE affected(id TEXT PRIMARY KEY);");
            using (var a=db.Prepare("INSERT INTO affected VALUES(?)")) foreach (var id in visited) a.Run(id);
            db.Exec(@"INSERT INTO old_events SELECT k,owner,stamp,at FROM events WHERE family IN (SELECT id FROM affected);
DELETE FROM gaps WHERE family IN (SELECT id FROM affected);
DELETE FROM baseline_diag WHERE family IN (SELECT id FROM affected);
DELETE FROM page_diag WHERE family IN (SELECT id FROM affected);
CREATE TEMP TABLE kept_samples(rowid INTEGER PRIMARY KEY);
DELETE FROM corrections WHERE family IN (SELECT id FROM affected);");
            using (var get=db.Prepare("SELECT o.frame,t.frame,written FROM observations o JOIN sources USING(id) LEFT JOIN tails t USING(id) WHERE id=?"))
            using (var getAliases=db.Prepare("SELECT id,canonical,line_limit FROM page_aliases WHERE id=?"))
            using (var set=db.Prepare("UPDATE sources SET family=? WHERE id=? AND family<>?"))
            using (var spanStart=db.Prepare("UPDATE sources SET firstAt=? WHERE id=? AND firstAt>?"))
            foreach (var group in groups)
            {
                Logs.Clear(); ClearMerged();
                var revisions=new Dictionary<string,long>();
                foreach (var id in group)
                {
                    Log log;
                    if (!live.TryGetValue(id,out log))
                    {
                        if (!get.Bind(id).Step()) throw new InvalidDataException("Missing usage ledger observations");
                        log=LedgerPage(id,get.Blob(0),get.Blob(1));
                        if (id.StartsWith("g:",StringComparison.Ordinal)) revisions.Add(id,get.Int(2));
                        if (reproject)
                        {
                            long earliest=long.MaxValue;
                            if (log.BaselineRecords!=null)
                                foreach (var rec in log.BaselineRecords) if (rec.At.UtcTicks<earliest) earliest=rec.At.UtcTicks;
                            foreach (var e in log.Entries) if (e.ResponseAt>0 && e.ResponseAt<earliest) earliest=e.ResponseAt;
                            if (earliest<long.MaxValue) spanStart.Run(earliest,id,earliest);
                        }
                    }
                    Logs.Add(id,log);
                    set.Run(group[0],id,group[0]);
                }
                ResolveGenerations(revisions);
                foreach (var id in group)
                {
                    getAliases.Bind(id);
                    while (getAliases.Step())
                    {
                        Log legacy, canonical;
                        string aliasId=getAliases.Text(0), canonId=getAliases.Text(1);
                        long lineLimit=getAliases.Int(2);
                        if (!Logs.TryGetValue(aliasId,out legacy) || !Logs.TryGetValue(canonId,out canonical)) continue;
                        if (legacy.Line!=lineLimit || !LegacyCompatibleWithArchive(legacy,canonical)) continue;
                        legacy.PageId=canonical.PageId;
                        if (legacy.LineEnds==null)
                            legacy.LineEnds=canonical.LineEnds.Count==legacy.Line
                                ? canonical.LineEnds : canonical.LineEnds.GetRange(0,legacy.Line);
                        int ti=0;
                        for (int k=0;k<canonical.TurnRecords.Count && ti<legacy.TurnRecords.Count;k++)
                        {
                            var ctr=canonical.TurnRecords[k];
                            if (ctr.Line>legacy.Line) break;
                            if (legacy.TurnRecords[ti].Line<=0) legacy.TurnRecords[ti].Line=ctr.Line;
                            ti++;
                        }
                        legacy.AliasedCanonical=canonical;
                    }
                }
                int kept;
                if (group.Count!=1 || !appendSamples.TryGetValue(group[0],out kept)) kept=0;
                ProjectFamily(db,group[0],kept);
                if (WorkerProgress!=null) WorkerProgress();
            }
            db.Exec(@"DELETE FROM samples WHERE family IN (SELECT id FROM affected) AND rowid NOT IN (SELECT rowid FROM kept_samples);
DELETE FROM events WHERE k IN (SELECT k FROM old_events);
INSERT OR REPLACE INTO changes SELECT owner,(at-621355968000000000)/3000000000,"+(rev+1).ToString(CultureInfo.InvariantCulture)+@" FROM old_events WHERE owner IS NOT NULL;
DELETE FROM scan_errors; DELETE FROM meta;");
            using (var save=db.Prepare("INSERT INTO meta VALUES(?,?)")) save.Run(rev+1,RulesVersion);
            db.Exec("COMMIT");
            ScanVersion++;
        }

        // Reset is corroborating evidence, not a login id. A switch requires a
        // matching authenticated observation preceding this specific reading.
        private static string AuthenticatedOwner(Log log,long at,double reset,string witnessedOwner=null)
        {
            string owner;
            if (log.Provider!="openai" || log.AccountKey==null && !log.LegacyOwner ||
                reset<=0 || !cycles.TryGetValue(reset,out owner) || owner==null) return null;
            var second=new DateTimeOffset(at,TimeSpan.Zero).ToUnixTimeSeconds();
            if (reset<=second || reset>second+604800) return null;
            if (ActiveLedgerOwner(at,true)==owner) return owner;
            // A verified child can supply a missing legacy creator only. The
            // call's own deadline and percentage must still match both sides.
            if (log.WeeklySamples==null || log.AccountKey!=owner && !(log.LegacyOwner && witnessedOwner==owner)) return null;
            int next=NextObservation(at);
            Tuple<long,double,double> range;
            string left,right;
            if (next==0 || !cycleBreaks.TryGetValue(observations.Keys[next-1],out range) ||
                !cycles.TryGetValue(observations.Values[next-1],out left) || left!=owner ||
                !cycles.TryGetValue(observations[range.Item1],out right) || right!=owner) return null;
            long first=new DateTimeOffset(observations.Keys[next-1],TimeSpan.Zero).ToUnixTimeSeconds();
            long last=new DateTimeOffset(range.Item1,TimeSpan.Zero).ToUnixTimeSeconds();
            if (observations.Values[next-1]<=last || reset<=last || reset>first+604800 ||
                observations[range.Item1]>first+604800) return null;
            double used=double.NaN;
            foreach (var sample in log.WeeklySamples)
            {
                if (sample.UtcTicks!=at || sample.Reset!=reset) continue;
                if (!(sample.Used>=range.Item2 && sample.Used<=range.Item3) ||
                    !double.IsNaN(used) && used!=sample.Used) return null;
                used=sample.Used;
            }
            return double.IsNaN(used) ? null : owner;
        }

        private static int NextObservation(long at)
        {
            int lo=0,hi=observations.Count;
            while (lo<hi)
            {
                int mid=(lo+hi)/2;
                if (observations.Keys[mid]<=at) lo=mid+1; else hi=mid;
            }
            return lo;
        }

        private static string ActiveLedgerOwner(long at,bool confirmed=false)
        {
            int lo=NextObservation(at);
            var second=new DateTimeOffset(at,TimeSpan.Zero).ToUnixTimeSeconds();
            if (lo==0) return null;
            // Codex can report two different reset seconds for the same owner.
            // Accept only exact, independently authenticated keys. Never round an
            // unknown reset or let a future sample overrule another active owner.
            var prior=observations.Values[lo-1];
            string active;
            if (prior<=second || !cycles.TryGetValue(prior,out active) || active==null) return null;
            if (!confirmed || observations.Keys[lo-1]==at) return active;
            string next;
            return lo<observations.Count && cycles.TryGetValue(observations.Values[lo],out next) && next==active
                ? active : null;
        }

        // A long turn may straddle a restart. Keep only the verified anchors
        // within this uninterrupted login, even if another run has the same owner.
        private static int ObservationRun(long at,string owner)
        {
            int i=NextObservation(at);
            string seen;
            while (i>0 && cycles.TryGetValue(observations.Values[i-1],out seen) && seen==owner) i--;
            return i;
        }

        private static void ProjectFamily(LedgerDb db,string family,int previousSamples)
        {
            var pageReplays=Merge(new HashSet<string>(Logs.Keys),null,true);
            var replayRoots=new Dictionary<string,Entry>();
            var turns=new Dictionary<string,string>();
            var bounds=new Dictionary<Tuple<string,int>,Tuple<long,long>>();
            var signals=new Dictionary<string,Entry>();
            var links=new Dictionary<string,string>();
            var childOwners=new Dictionary<string,string>();
            var childBreaks=new HashSet<Tuple<string,int>>();
            bool needsWitness=cycleBreaks.Count>0 && Logs.Values.Any(l=>l.LegacyOwner && !l.Subagent);
            var facts=new Dictionary<string,Log>();
            var conflict=new HashSet<string>();
            Action<Dictionary<string,string>,string,string> observe=(map,key,owner)=>{
                string prior;
                map[key]=map.TryGetValue(key,out prior) && prior!=owner ? null : owner;
            };
            // With one unchanged page identity and identical authentication
            // history, the prefix samples cannot change ownership.
            if (previousSamples>0)
                using (var retain=db.Prepare("INSERT OR IGNORE INTO kept_samples SELECT rowid FROM samples WHERE family=?"))
                    retain.Run(family);
            using (var sample=db.Prepare("INSERT OR IGNORE INTO samples VALUES(?,?,?,?,?,?,?,?)"))
            using (var keep=db.Prepare(@"INSERT OR IGNORE INTO kept_samples SELECT rowid FROM samples WHERE family=? AND at=? AND owner=?
AND ifnull(used,-1)=ifnull(?,-1) AND reset=? AND shortReset=? AND ifnull(balance,1e20)=ifnull(?,1e20) AND noCredits=?"))
            foreach (var log in Logs.Values)
            {
                // A guardian can report a weekly limit with no token event. Its
                // samples have no turn field, so only a single own root qualifies.
                // Conflicting children veto this path, including limit-only ones.
                string childRoot=null;
                if (needsWitness && log.Subagent && log.Parent!=null && log.Thread!=null && log.Parent!=log.Thread)
                foreach (var root in log.OwnRoots)
                {
                    observe(childOwners,log.Parent+"/"+root,log.ExcludedRoots.Contains(root) ? null : log.AccountKey);
                    if (log.OwnRoots.Count==1 && log.NewRequestSeen && log.MetadataAt.HasValue && log.AccountKey!=null)
                        childRoot=root;
                }
                if (log.WeeklySamples!=null)
                for (int i=previousSamples;i<log.WeeklySamples.Count;i++)
                {
                    var p=log.WeeklySamples[i];
                    var owner=AuthenticatedOwner(log,p.UtcTicks,p.Reset);
                    if (childRoot!=null && p.Reset>0 && p.UtcTicks>=log.MetadataAt.Value.UtcTicks)
                    {
                        int next=NextObservation(p.UtcTicks);
                        if (next>0 && observations.Keys[next-1]<p.UtcTicks && cycleBreaks.ContainsKey(observations.Keys[next-1]))
                        {
                            var id=log.Parent+"/"+childRoot;
                            observe(childOwners,id,owner);
                            // The frame stores the latest start or end for each task.
                            if (owner==log.AccountKey && log.TurnActivities.Values.Any(a=>a.Root==childRoot && a.At.HasValue &&
                                (a.Active ? a.At.Value.UtcTicks<=p.UtcTicks : a.At.Value.UtcTicks>=p.UtcTicks)))
                                childBreaks.Add(Tuple.Create(id,next));
                        }
                    }
                    if (owner==null) continue;
                    var fields=new object[]{family,p.UtcTicks,owner,p.Used,p.Reset,p.ShortReset,p.Balance,p.NoCredits};
                    sample.Run(fields);
                    keep.Run(fields);
                }
                foreach (var e in log.Entries)
                {
                    Log other;
                    if (facts.TryGetValue(e.Key,out other) && (other.AccountKey!=log.AccountKey || other.Provider!=log.Provider ||
                        other.LegacyOwner!=log.LegacyOwner)) conflict.Add(e.Key);
                    Entry previous;
                    if (signals.TryGetValue(e.Key,out previous) && (previous.Origin!=e.Origin || previous.Reset!=e.Reset ||
                        !previous.Usage.SameTokens(e.Usage))) conflict.Add(e.Key);
                    signals[e.Key]=e;
                    facts[e.Key]=log;
                    if (e.RootTurn==null || !log.OwnRoots.Contains(e.RootTurn) || e.Origin!=OfficialOrigin ||
                        !e.HasBaseline || e.Usage.Key!=e.LastKey || log.ExcludedRoots.Contains(e.RootTurn)) continue;
                    var owner=AuthenticatedOwner(log,e.ObservedAt,e.Reset);
                    string candidate;
                    if (e.Reset==0 || !cycles.TryGetValue(e.Reset,out candidate)) continue;
                    var turnId=log.FileId+"/"+e.RootTurn;
                    // An unconfirmed second account can veto inheritance but can
                    // never establish it. Only bracketed calls expand the bounds.
                    observe(turns,turnId,candidate==ActiveLedgerOwner(e.ObservedAt) ? candidate : null);
                    if (owner==null) continue;
                    Tuple<long,long> range;
                    var run=Tuple.Create(turnId,ObservationRun(e.ObservedAt,owner));
                    bounds[run]=bounds.TryGetValue(run,out range)
                        ? Tuple.Create(Math.Min(range.Item1,e.ObservedAt),Math.Max(range.Item2,e.ObservedAt))
                        : Tuple.Create(e.ObservedAt,e.ObservedAt);
                    if (log.AccountKey!=null && owner==log.AccountKey && (!log.Subagent || log.Parent!=null))
                        observe(links,(log.Subagent ? log.Parent : log.Thread)+"/"+e.RootTurn,owner);
                }
            }
            var scoped=new Dictionary<string,string>();
            var finalSources=new Dictionary<string,byte>();
            var emittedSourceUnconfirmed=new HashSet<string>(StringComparer.Ordinal);
            using (var gap=db.Prepare("INSERT INTO gaps VALUES(?,?,?,?,?)"))
            using (var decision=db.Prepare("INSERT INTO baseline_diag VALUES(?,?,?,?,?,?)"))
            using (var old=db.Prepare(@"SELECT o.owner,o.stamp,o.at,e.family=? AND e.origin=? AND e.reason=? AND e.payload=?
FROM old_events o JOIN events e ON o.k=e.k WHERE o.k=?"))
            using (var forget=db.Prepare("DELETE FROM old_events WHERE k=?"))
            using (var change=db.Prepare("INSERT OR REPLACE INTO changes VALUES(?,?,(SELECT coalesce(max(rev),0)+1 FROM meta))"))
            using (var moved=db.Prepare("INSERT OR REPLACE INTO transfers VALUES(?,?,?,?)"))
            using (var write=db.Prepare(@"INSERT INTO events VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(k) DO UPDATE SET family=excluded.family,at=excluded.at,origin=excluded.origin,owner=excluded.owner,
reason=excluded.reason,input=excluded.input,cached=excluded.cached,output=excluded.output,model=excluded.model,
tier=excluded.tier,turn=excluded.turn,stamp=excluded.stamp,payload=excluded.payload
WHERE events.family<>excluded.family OR events.origin<>excluded.origin OR events.owner IS NOT excluded.owner
OR events.reason<>excluded.reason OR events.payload<>excluded.payload"))
            {
                foreach (var e in Timeline)
                {
                    var log=facts[e.Key];
                    string owner=null;
                    bool blocked=log.AccountKey==null && !log.LegacyOwner || conflict.Contains(e.Key);
                    bool aggregate=e.HasBaseline && e.LastKey!=e.Usage.Key;
                    byte source=e.Origin;
                    string reason=source==OtherOrigin ? "other" : "source";
                    if (source!=OtherOrigin && !blocked && !aggregate)
                    {
                        string turn=null;
                        Tuple<long,long> span=null;
                        if (e.RootTurn!=null && log.OwnRoots.Contains(e.RootTurn) && !log.ExcludedRoots.Contains(e.RootTurn))
                        {
                            var turnId=log.FileId+"/"+e.RootTurn;
                            if (turns.TryGetValue(turnId,out turn) && turn!=null && ActiveLedgerOwner(e.ObservedAt)==turn)
                                bounds.TryGetValue(Tuple.Create(turnId,ObservationRun(e.ObservedAt,turn)),out span);
                        }
                        if (source==UnknownOrigin && span!=null && log.Provider=="openai" &&
                            e.Key.StartsWith("compaction/",StringComparison.Ordinal)) source=OfficialOrigin;
                        if (source==OfficialOrigin)
                        {
                            owner=AuthenticatedOwner(log,e.ObservedAt,e.Reset);
                            reason="cycle";
                            if (owner==null && childBreaks.Count>0 && turn!=null && log.LegacyOwner &&
                                !log.Subagent && log.Thread==e.Thread && e.HasBaseline)
                            {
                                var id=log.Thread+"/"+e.RootTurn;
                                string creator;
                                if (childOwners.TryGetValue(id,out creator) && creator==turn &&
                                    childBreaks.Contains(Tuple.Create(id,NextObservation(e.ObservedAt))))
                                {
                                    owner=AuthenticatedOwner(log,e.ObservedAt,e.Reset,creator);
                                    reason="linked";
                                }
                            }
                            if (span!=null && owner==null)
                            {
                                // A deadline not seen in authenticated history is never
                                // rounded. Independent verified calls must bracket it
                                // in this exact turn, with no conflicting account.
                                string candidate;
                                bool known=cycles.TryGetValue(e.Reset,out candidate);
                                bool inside=e.Reset<=0 || !known && span.Item1<e.ObservedAt && e.ObservedAt<span.Item2;
                                bool tail=known && candidate==turn && span.Item1<e.ObservedAt &&
                                    e.Reset>new DateTimeOffset(e.ObservedAt,TimeSpan.Zero).ToUnixTimeSeconds();
                                if (inside || tail)
                                { owner=turn; reason="turn"; }
                            }
                            string linked;
                            if (log.LegacyOwner && !log.Subagent && e.RootTurn!=null && log.OwnRoots.Contains(e.RootTurn) &&
                                !log.ExcludedRoots.Contains(e.RootTurn) && links.TryGetValue(log.Thread+"/"+e.RootTurn,out linked))
                            {
                                if (owner==null && e.Reset<=0 && ActiveLedgerOwner(e.ObservedAt,true)==linked) { owner=linked; reason="linked"; }
                                else if (owner!=linked) owner=null;
                            }
                        }
                    }
                    // The timeline is ordered. Only retire an old charge after the
                    // kept event and all earlier source decisions are known. Chain
                    // several replays to the actual retained receipt, not each other.
                    PaginatedReconciliationCandidate replay;
                    Entry kept;
                    string priorOwner;
                    if (owner!=null && pageReplays.TryGetValue(e.Key,out replay) && owner==replay.Owner &&
                        SamePaginatedEntryDetail(e,replay.VerifiedEntry) &&
                        (replayRoots.TryGetValue(replay.PriorEntry.Key,out kept) ||
                            Selected.TryGetValue(replay.PriorEntry.Key,out kept) && SamePaginatedEntryDetail(kept,replay.PriorEntry)) &&
                        scoped.TryGetValue(kept.Key,out priorOwner) && priorOwner==owner &&
                        PriorUnknownsCleanInProjection(replay.PriorEntry.At,owner,replay.PriorUnknowns,
                            scoped,finalSources,emittedSourceUnconfirmed,conflict))
                    {
                        replayRoots[e.Key]=kept;
                        RepeatedReadings.Add(new KeyValuePair<Entry,Entry>(e,kept));
                        continue;
                    }
                    if (owner==null && source!=OtherOrigin)
                    {
                        string candidate;
                        reason=blocked ? "blocked" : aggregate ? "aggregate" : source==UnknownOrigin ? "source" :
                            observations.Count==0 || e.ObservedAt<observations.Keys[0] ? "no-history" :
                            e.Reset<=0 ? "no-reset" : !cycles.TryGetValue(e.Reset,out candidate) ? "unseen-reset" :
                            candidate==null ? "ambiguous-reset" : ActiveLedgerOwner(e.ObservedAt)!=candidate ? "login-mismatch" :
                            ActiveLedgerOwner(e.ObservedAt,true)==null ? "no-confirmation" : "account";
                        var issue=Unconfirmed(e,source==UnknownOrigin ? "SOURCE_UNCONFIRMED" : "ACCOUNT_UNCONFIRMED");
                        if (aggregate)
                        {
                            issue.Before=true;
                            int pos=log.Snapshots.FindIndex(s=>s.EventKey==e.Key);
                            if (pos>0 && log.Snapshots[pos-1].At<=e.At) issue.Since=log.Snapshots[pos-1].At;
                        }
                        if (source==UnknownOrigin && !aggregate) emittedSourceUnconfirmed.Add(e.Key);
                        gap.Run(family,issue.Since.HasValue ? issue.Since.Value.UtcTicks : issue.Before ? 0 : e.At.UtcTicks,
                            e.At.UtcTicks,"?",LedgerBytes(issue:issue));
                    }
                    scoped[e.Key]=owner;
                    finalSources[e.Key]=source;
                    var payload=LedgerBytes(entry:e);
                    bool existing=old.Bind(family,source,reason,payload,e.Key).Step();
                    var prior=existing ? old.Text(0) : null;
                    if (existing && prior==owner && old.Int(3)!=0)
                    {
                        forget.Run(e.Key);
                        continue;
                    }
                    var stamp=AcceptedStamp(e);
                    bool same=false;
                    if (existing)
                    {
                        same=prior==owner && old.Text(1)==stamp;
                        if (!same && prior!=null)
                        {
                            change.Run(prior,(old.Int(2)-621355968000000000L)/3000000000L);
                            if (owner!=null && owner!=prior && stamp==old.Text(1)) moved.Run(prior,stamp,e.Key,e.At.UtcTicks);
                        }
                        forget.Run(e.Key);
                    }
                    if (!same && owner!=null)
                    {
                        change.Run(owner,e.At.ToUnixTimeSeconds()/300);
                        if (log.AccountKey!=null && log.AccountKey!=owner) moved.Run(log.AccountKey,stamp,e.Key,e.At.UtcTicks);
                    }
                    write.Run(e.Key,family,e.At.UtcTicks,source,owner,reason,e.Usage.Input,e.Usage.Cached,e.Usage.Output,
                        e.Model,e.ServiceTier,e.RootTurn,stamp,payload);
                }
                var pureOtherLogs=new HashSet<Log>();
                foreach (var log in Logs.Values)
                    if (IsPureOtherThread(log,Logs.Values)) pureOtherLogs.Add(log);
                var seamCleared=new HashSet<string>(StringComparer.Ordinal);
                if (PaginationClearedInMerge!=null) seamCleared.UnionWith(PaginationClearedInMerge);
                var seamUnresolved=new HashSet<string>(StringComparer.Ordinal);
                var seamUnbounded=new HashSet<string>(StringComparer.Ordinal);
                var seamFinalKind=new Dictionary<string,PaginationLookupIssue>(StringComparer.Ordinal);
                if (PaginationSeamIssues!=null)
                    foreach (var kv in PaginationSeamIssues) seamFinalKind[kv.Key]=kv.Value;
                foreach (var issue in Issues)
                {
                    if (ResolvedIssue(issue,OriginalEventKey(History,issue.Key))) continue;
                    var projected = issue;
                    bool trackedSeam = PaginationSeamIssues != null && PaginationSeamIssues.ContainsKey(issue.Key);
                    PaginatedReconciliationCandidate paginated;
                    if (PaginatedReconciliations != null && PaginatedReconciliations.TryGetValue(issue, out paginated))
                    {
                        bool contradicted;
                        if (FinalizePaginatedReconciliation(paginated, Selected, scoped, finalSources, emittedSourceUnconfirmed, conflict, Issues, out contradicted))
                        {
                            if (trackedSeam) seamCleared.Add(issue.Key);
                            continue;
                        }
                        if (contradicted) projected = projected.WithoutSince();
                        if (trackedSeam && (contradicted || !projected.Since.HasValue))
                            seamFinalKind[issue.Key] = PaginationLookupIssue.CopyConflict;
                    }
                    else if (BoundedPriorUnknowns != null && projected.Since.HasValue)
                    {
                        BoundedPriorUnknownCheck boundCheck;
                        if (BoundedPriorUnknowns.TryGetValue(issue, out boundCheck) &&
                            (boundCheck.PlainEndpoints != null && boundCheck.PlainEndpoints.Any(endpoint => {
                                Entry kept;
                                return conflict.Contains(endpoint.Key) || !Selected.TryGetValue(endpoint.Key, out kept) ||
                                    !SamePaginatedEntryDetail(endpoint, kept);
                            }) ||
                            !PriorUnknownsCleanInProjection(boundCheck.PriorAt, boundCheck.ExpectedOwner, boundCheck.PriorUnknowns,
                                scoped, finalSources, emittedSourceUnconfirmed, conflict)))
                        {
                            projected = projected.WithoutSince();
                            if (trackedSeam) seamFinalKind[issue.Key] = PaginationLookupIssue.CopyConflict;
                        }
                    }
                    if (trackedSeam)
                    {
                        seamUnresolved.Add(issue.Key);
                        if (!projected.Since.HasValue) seamUnbounded.Add(issue.Key);
                    }
                    string owner=null;
                    bool pureOther=false;
                    if (projected.Code!="ACCOUNT_UNCONFIRMED" && projected.Code!="SOURCE_UNCONFIRMED" && pureOtherLogs.Count>0)
                    {
                        bool matched=false, pure=true;
                        foreach (var log in Logs.Values)
                        {
                            if (log.Tail!=null && log.Tail.Key==projected.Key && log.Tail.Code==projected.Code ||
                                log.Issues.Any(i=>i.Key==projected.Key && i.Code==projected.Code))
                            {
                                matched=true;
                                if (!pureOtherLogs.Contains(log)) { pure=false; break; }
                            }
                        }
                        if (matched && pure) { owner="!"; pureOther=true; }
                    }
                    string attribution = "unattributed";
                    if (!pureOther && scoped.TryGetValue(projected.Key,out owner) && owner!=null)
                    {
                        // Ownership of the final response alone does not prove the missing
                        // baseline or range before issue.At belonged solely to that account.
                        // Keep scope=NULL so all possible accounts stay protected unless
                        // continuous uninterrupted authentication covers [Since, At].
                        if (projected.NeedsBaseline || projected.Before)
                        {
                            Log issueLog;
                            attribution = !projected.Since.HasValue ? "unknown-start" :
                                projected.At==default(DateTimeOffset) || !facts.TryGetValue(projected.Key, out issueLog) ||
                                issueLog.AccountKey!=owner || PageContradictsAccount(issueLog,owner,projected.At)
                                    ? "owner-conflict" :
                                ActiveLedgerOwner(projected.Since.Value.UtcTicks,true)!=owner ||
                                ActiveLedgerOwner(projected.At.UtcTicks,true)!=owner ? "unconfirmed-endpoints" :
                                ObservationRun(projected.Since.Value.UtcTicks,owner)!=ObservationRun(projected.At.UtcTicks,owner) ||
                                HasObservationConflictBetween(projected.Since.Value.UtcTicks,projected.At.UtcTicks)
                                    ? "interrupted-auth" : "account";
                            if (attribution!="account") owner=null;
                        }
                    }
                    if (projected.InitialBalance)
                    {
                        bool ok = !pureOther && !conflict.Contains(projected.Key) &&
                            !observationConflicts.Contains(projected.At.UtcTicks);
                        string verifiedOwner = null;
                        Log issueLog;
                        if (ok && scoped.TryGetValue(projected.Key, out verifiedOwner))
                        {
                            ok = verifiedOwner != null && facts.TryGetValue(projected.Key, out issueLog) &&
                                !PageContradictsAccount(issueLog, verifiedOwner, projected.At);
                        }
                        else if (ok)
                        {
                            bool matchedZero = false;
                            string firstZeroOwner = null;
                            foreach (var candidate in Logs.Values)
                            {
                                if (candidate.Snapshots.Count == 0 || candidate.Snapshots[0].EventKey != projected.Key) continue;
                                matchedZero = true;
                                var candidateOwner = VerifiedSnapshotOwner(candidate, candidate.Snapshots[0]);
                                if (candidateOwner == null || (firstZeroOwner != null && firstZeroOwner != candidateOwner) ||
                                    PageContradictsAccount(candidate, candidateOwner, projected.At) ||
                                    SnapshotContradictsAccount(candidate, candidate.Snapshots[0], candidateOwner))
                                { ok = false; break; }
                                firstZeroOwner = candidateOwner;
                            }
                            if (!matchedZero) ok = false;
                        }
                        if (!ok) projected = projected.WithInitialBalance(false);
                    }
                    long left = projected.Since.HasValue ? projected.Since.Value.UtcTicks : projected.Before ? 0 : projected.At.UtcTicks;
                    long right = projected.At==default(DateTimeOffset) ? DateTime.MaxValue.Ticks : projected.At.UtcTicks;
                    gap.Run(family,left,right,owner,LedgerBytes(issue:projected));
                    // Local diagnostics follow the same family transaction as the
                    // gap. No identity, raw response, or source path is exported.
                    if (projected.NeedsBaseline && projected.AffectsTotals && !pureOther)
                    {
                        string kind=projected.InitialBalance ? "initial" : projected.Since.HasValue ? "bounded" : "open";
                        string reason=projected.InitialBalance ? "verified-initial" :
                            projected.Since.HasValue ? "prior-counter" :
                            issue.Since.HasValue ? "conflicting-copy" :
                            issue.InitialBalance ? "owner-conflict" :
                            projected.BaselineReason ?? "missing-prior";
                        decision.Run(family,left,right,kind,reason,attribution);
                    }
                }
                long diagUnrecognized=0, diagMissing=0, diagMismatch=0, diagConflict=0, diagBounded=0, diagReconciled=0;
                foreach (var log in Logs.Values)
                    if (!log.FileId.StartsWith("g:",StringComparison.Ordinal) && log.PageId!=null && log.PageId.Length==0)
                        diagUnrecognized++;
                if (PaginationSeamIssues!=null)
                    foreach (var seamKey in PaginationSeamIssues.Keys)
                    {
                        if (seamUnresolved.Contains(seamKey))
                        {
                            var kind=seamFinalKind[seamKey];
                            if (kind==PaginationLookupIssue.CopyConflict) diagConflict++;
                            else if (kind==PaginationLookupIssue.CoordinateMismatch) diagMismatch++;
                            else if (!seamUnbounded.Contains(seamKey)) diagBounded++;
                            else if (kind==PaginationLookupIssue.MissingPredecessor) diagMissing++;
                        }
                        else if (seamCleared.Contains(seamKey)) diagReconciled++;
                    }
                if (diagUnrecognized+diagMissing+diagMismatch+diagConflict+diagBounded+diagReconciled>0)
                    using (var pd=db.Prepare("INSERT OR REPLACE INTO page_diag VALUES(?,?,?,?,?,?,?)"))
                        pd.Run(family,diagUnrecognized,diagMissing,diagMismatch,diagConflict,diagBounded,diagReconciled);
            }
            using (var save=db.Prepare("INSERT INTO corrections VALUES(?,?,?,?,?,?)"))
            foreach (var kind in new[]{0,1})
            foreach (var row in kind==0 ? Reclassified : RepeatedReadings)
            {
                string owner;
                if (scoped.TryGetValue(row.Value.Key,out owner) && owner!=null)
                    save.Run(family,kind,owner,row.Value.At.UtcTicks,LedgerBytes(entry:row.Key),LedgerBytes(entry:row.Value));
            }
        }

        private static int LedgerArchiveCount;
        private static long ledgerLeft,ledgerRight;
        private static bool reusableLedgerView;
        private static LedgerDb queryConnection;
        private static string queryPath;

        // Reuse SQLite's bounded page cache during a burst, never a transaction.
        // A released view must not leave an old WAL snapshot pinned.
        public static void CloseLedgerQuery()
        {
            if (queryConnection!=null) queryConnection.Dispose();
            queryConnection=null;
            queryPath=null;
            reusableLedgerView=false;
        }

        // Lightweight metadata check for visible-panel refreshes without scanning logs.
        public static string LedgerRevision(string root)
        {
            if (!UseLedger)
            {
                lock (Gate) { return "scan:" + ScanVersion.ToString(CultureInfo.InvariantCulture); }
            }
            try
            {
                var path = LedgerPath(Path.GetFullPath(root));
                if (!File.Exists(path)) return "missing";
                using (var db = new LedgerDb(path, true))
                using (var r = db.Prepare("SELECT rev,EXISTS(SELECT 1 FROM staging) OR EXISTS(SELECT 1 FROM scan_errors) FROM meta"))
                    return r.Step()
                        ? "ledger:" + r.Int(0).ToString(CultureInfo.InvariantCulture) + "/" + r.Int(1).ToString(CultureInfo.InvariantCulture)
                        : "empty";
            }
            catch (IOException) { return "io"; }
            catch (UnauthorizedAccessException) { return "io"; }
        }

        private static HashSet<string> LoadLedger(string root,string key,long left,long right,string[] turns=null,bool sync=false,
            Dictionary<string,object> quality=null,DateTimeOffset through=default(DateTimeOffset))
        {
            // One SQLite read transaction binds totals, proof and quality to one revision.
            var present=new HashSet<string>();
            var path=LedgerPath(root);
            if (queryPath!=path) CloseLedgerQuery();
            if (queryConnection==null)
            {
                queryConnection=new LedgerDb(path,true);
                queryPath=path;
            }
            var db=queryConnection;
            try
            {
                db.Exec("BEGIN");
                long ledgerRules=0;
                using (var r=db.Prepare("SELECT rev,EXISTS(SELECT 1 FROM sources),EXISTS(SELECT 1 FROM staging) OR EXISTS(SELECT 1 FROM scan_errors),rules FROM meta"))
                {
                    if (!r.Step()) throw new IOException("Usage ledger not yet built");
                    ScanVersion=r.Int(0);
                    LastScanComplete=r.Int(2)==0;
                    ledgerRules=r.Int(3);
                    if (sync && !LastScanComplete) throw new IOException("Incomplete usage scan");
                    if (r.Int(1)!=0 && turns==null) present.Add("summary");
                }
                bool cacheable=!sync && turns==null && right-left<=TimeSpan.TicksPerDay*10;
                if (cacheable && reusableLedgerView && String.Equals(Root,root,StringComparison.OrdinalIgnoreCase) &&
                    ledgerLeft==left && ledgerRight==right && MergedVersion==ScanVersion && MergedAccountKey==key && Timeline!=null)
                {
                    db.Exec("COMMIT");
                    return present;
                }
                reusableLedgerView=false;
                Logs.Clear();
                ClearMerged();
                Root=root;
                LocalOnly=key==null;
                History=new Dictionary<string,string>();
                Inherited=new HashSet<string>();
                Selected=new Dictionary<string,Entry>();
                Issues=new List<Issue>();
                Reclassified=new List<KeyValuePair<Entry,Entry>>();
                RepeatedReadings=new List<KeyValuePair<Entry,Entry>>();
                reassigned=new HashSet<string>();
                if (sync)
                    using (var r=db.Prepare("SELECT count(*) FROM archives"))
                        if (r.Step()) LedgerArchiveCount=(int)r.Int(0);
                string filter="at>=? AND at<?";
                var args=new List<object>{left,right};
                string issueFilter="at<? AND untilAt>=?";
                var issueArgs=new List<object>{right,left};
                if (turns!=null)
                {
                    string marks=String.Join(",",turns.Select(t=>"?"));
                    filter="family IN (SELECT family FROM sources JOIN links ON sources.id=links.id WHERE link IN ("+marks+") UNION SELECT family FROM events WHERE turn IN ("+marks+"))";
                    args=turns.Select(t=>(object)("u"+t)).Concat(turns.Cast<object>()).ToList();
                    issueFilter=filter;
                    issueArgs=new List<object>(args);
                    var revisions=new Dictionary<string,long>();
                    using (var r=db.Prepare("SELECT id,o.frame,t.frame,written FROM observations o JOIN sources USING(id) LEFT JOIN tails t USING(id) WHERE "+filter).Bind(args.ToArray()))
                        while (r.Step())
                        {
                            var id=r.Text(0);
                            var log=LedgerPage(id,r.Blob(1),r.Blob(2));
                            log.WeeklySamples=null;
                            Logs.Add(id,log); present.Add(id);
                            if (id.StartsWith("g:",StringComparison.Ordinal)) revisions.Add(id,r.Int(3));
                        }
                    ResolveGenerations(revisions);
                }
                if (key!=null) { filter+=" AND owner=?"; args.Add(key); }
                using (var r=db.Prepare("SELECT payload FROM events WHERE "+filter).Bind(args.ToArray()))
                    while (r.Step())
                    {
                        var entry=LedgerEntry(r.Blob(0));
                        Selected.Add(entry.Key,entry);
                    }
                if (key!=null) issueArgs.Add(key);
                using (var r=db.Prepare("SELECT payload FROM gaps WHERE "+issueFilter+
                    (key==null ? " AND (scope IS NULL OR scope<>'?')" : " AND (scope IS NULL OR scope='?' OR scope=?)")))
                {
                    r.Bind(issueArgs.ToArray());
                    while (r.Step())
                    {
                        Issue issue=null;
                        using (var reader=new BinaryReader(new MemoryStream(r.Blob(0),false)))
                            new IndexCodec(reader){LedgerFrame=true}.Field(ref issue);
                        Issues.Add(issue);
                    }
                }
                if (key!=null && turns==null)
                {
                    var log=new Log {AccountKey=key,WeeklySamples=new List<WeeklyLogSample>()};
                    Logs.Add("summary",log);
                    using (var r=db.Prepare("SELECT at,used,reset,shortReset,balance,noCredits FROM samples WHERE owner=? AND at>=? AND at<? ORDER BY at").Bind(key,left,right))
                        while (r.Step()) log.WeeklySamples.Add(new WeeklyLogSample{UtcTicks=r.Int(0),Used=r.Null(1)?double.NaN:r.Real(1),
                            Reset=r.Real(2),ShortReset=r.Real(3),Balance=r.Null(4)?double.NaN:r.Real(4),NoCredits=r.Int(5)!=0});
                    using (var r=db.Prepare("SELECT t.stamp FROM transfers t JOIN events e ON t.k=e.k AND t.stamp=e.stamp WHERE t.owner=? AND t.at>=? AND t.at<? AND e.owner<>t.owner").Bind(key,left,right))
                        while (r.Step()) reassigned.Add(r.Text(0));
                    if (sync)
                    {
                        pendingStamps=new HashSet<string>(StringComparer.Ordinal);
                        var reasons=new Dictionary<string,int>();
                        long start=through.UtcTicks-TimeSpan.FromDays(90).Ticks-TimeSpan.FromMinutes(5).Ticks;
                        using (var r=db.Prepare("SELECT stamp,reason,at FROM events WHERE owner IS NULL AND origin<>2 AND at>=? AND at<?").Bind(left,right))
                            while (r.Step())
                            {
                                pendingStamps.Add(r.Text(0));
                                if (quality==null || r.Int(2)<start || r.Int(2)>through.UtcTicks) continue;
                                string reason=r.Text(1);
                                int count;
                                reasons.TryGetValue(reason,out count);
                                reasons[reason]=count+1;
                            }
                        if (quality!=null)
                        {
                            quality["pendingReasons"]=reasons;
                            if (ledgerRules>=RulesVersion)
                                using (var pd=db.Prepare("SELECT coalesce(sum(unrecognized),0),coalesce(sum(missing),0),coalesce(sum(mismatch),0),coalesce(sum(conflict),0),coalesce(sum(bounded),0),coalesce(sum(reconciled),0) FROM page_diag"))
                                    if (pd.Step())
                                        quality["pagination"]=new Dictionary<string,object> {
                                            {"unrecognizedFiles",pd.Int(0)},
                                            {"missingPredecessor",pd.Int(1)},
                                            {"coordinateMismatch",pd.Int(2)},
                                            {"copyConflict",pd.Int(3)},
                                            {"bounded",pd.Int(4)},
                                            {"reconciled",pd.Int(5)}
                                        };
                        }
                        using (var r=db.Prepare("SELECT kind,prior,current FROM corrections WHERE owner=? AND at>=? AND at<?").Bind(key,left,right))
                            while (r.Step()) (r.Int(0)==0 ? Reclassified : RepeatedReadings).Add(new KeyValuePair<Entry,Entry>(LedgerEntry(r.Blob(1)),LedgerEntry(r.Blob(2))));
                    }
                }
                db.Exec("COMMIT");
                ledgerLeft=left;
                ledgerRight=right;
                reusableLedgerView=cacheable;
            }
            catch
            {
                CloseLedgerQuery();
                throw;
            }
            Timeline=Selected.Values.ToArray();
            SortTimeline();
            MergedVersion=ScanVersion;
            MergedAccountKey=key;
            if (ReadOnlyIndex && !WorkerIndex)
            {
                CompactDue=IndexClock.ElapsedMilliseconds+CompactDelay;
                CompactTimer.Change(CompactDelay,System.Threading.Timeout.Infinite);
            }
            return present;
        }
    }
}
