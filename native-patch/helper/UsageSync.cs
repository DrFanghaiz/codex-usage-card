using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class UsageSync
    {
        private const string InvitePrefix = "codexbar-sync://v1/";
        private const int MaxPlaintext = 2 * 1024 * 1024;
        private const long MaxCount = 9007199254740991L;
        private const int DefaultSyncIntervalMinutes = 5;
        private static readonly int[] AllowedSyncIntervals = new[] { 0, 2, 5, 15, 30 };
        private static readonly DateTimeOffset Epoch = new DateTimeOffset(1970, 1, 1, 0, 0, 0, TimeSpan.Zero);
        private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
        private static readonly object StoreGate = new object();
        private static readonly Dictionary<string, object> Operations = new Dictionary<string, object>();
        private static readonly Dictionary<string, Task> Background = new Dictionary<string, Task>();
        private static readonly Dictionary<string, Map> Caches = new Dictionary<string, Map>();
        private static readonly Dictionary<string, Action> Schedulers = new Dictionary<string, Action>(StringComparer.Ordinal);

        private sealed class SyncError : Exception
        {
            public readonly string Code;
            public readonly string Detail;
            public SyncError(string code, string detail=null) { Code = code; Detail = detail; }
        }
        private static string ErrorCode(Exception error)
        {
            return error is SyncError ? ((SyncError)error).Code : "SYNC_NETWORK_ERROR";
        }
        private static string SyncStatus(Map cache, string detail)
        {
            // Older relays accept only the existing error codes. Never advertise
            // OK while a failed upload is still awaiting reconciliation.
            if (detail==null && cache.ContainsKey("uploadPending")) detail=Str(cache,"syncDetail") ?? "NETWORK";
            DateTimeOffset scanned;
            var at = DateTimeOffset.TryParseExact(Str(cache,"lastScannedAt"),"o",CultureInfo.InvariantCulture,DateTimeStyles.None,out scanned)
                ? scanned.ToUnixTimeSeconds() : 0;
            return ProductVersion + ":" + (detail ?? "OK") + ":" + at.ToString(CultureInfo.InvariantCulture);
        }
        private static void ReadStatus(Map entry, string status)
        {
            if (status==null || !Regex.IsMatch(status,@"\A\d{1,5}\.\d{1,5}\.\d{1,5}:(?:READ|HISTORY|CONFLICT|NETWORK|TIMEOUT|AUTH|OTHER|OK):(?:0|\d{10})\z")) return;
            var parts=status.Split(':');
            entry["clientVersion"]=parts[0];
            if (parts[1]!="OK") entry["syncError"]=parts[1];
            if (parts[2]!="0") entry["scannedAt"]=long.Parse(parts[2],CultureInfo.InvariantCulture);
        }
        private static object Field(Map map, string name)
        {
            object value;
            return map != null && map.TryGetValue(name, out value) ? value : null;
        }
        private static string Str(Map map, string name) { return Field(map, name) as string; }
        private static object[] ArrayField(Map map, string name) { return Field(map, name) as object[] ?? new object[0]; }
        private static string AccountHash(string key)
        {
            if (key == null || !Regex.IsMatch(key, @"\A[A-Za-z0-9+/]{43}=\z")) throw new SyncError("SYNC_ACCOUNT_REQUIRED");
            return key.Replace('+', '-').Replace('/', '_').TrimEnd('=');
        }
        private static bool SafeId(string id) { return id != null && Regex.IsMatch(id, @"\A[A-Za-z0-9_-]{1,128}\z"); }
        private static string Label(string label)
        {
            if (label == null || label.Length > 64 || label.Any(Char.IsControl) || label.Count(c => !Char.IsLowSurrogate(c)) > 32)
                throw new InvalidDataException("Invalid nickname");
            return label;
        }
        internal static string RelayUrl(string raw)
        {
            Uri uri;
            if (String.IsNullOrEmpty(raw) || raw.Length > 256 || raw.Trim() != raw || raw.Any(Char.IsControl) ||
                raw.IndexOfAny(new[] { '?', '#', '\\' }) >= 0 || !Uri.TryCreate(raw, UriKind.Absolute, out uri) ||
                uri.Host.Length == 0 || uri.HostNameType == UriHostNameType.IPv6 || uri.UserInfo.Length != 0 || raw.Split('/').Take(3).Any(part => part.Contains("@")) ||
                !(uri.Scheme == "https" || (uri.Scheme == "http" &&
                    Regex.IsMatch(raw, @"\Ahttp://(?:localhost|127\.0\.0\.1)(?::[0-9]+)?(?:/|\z)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant))))
                throw new SyncError("SYNC_RELAY_URL_INVALID");
            return raw.TrimEnd('/');
        }
        // Separate local identity normalization for legacy v3.7.10 configs (including IPv6 literals)
        // so leaving a legacy group preserves its original local retirement/handoff/held/pending paths
        // without ever permitting network requests to IPv6 literals.
        internal static string LegacyRelayUrl(string raw)
        {
            Uri uri;
            if (String.IsNullOrEmpty(raw) || raw.Length > 256 || raw.Trim() != raw || raw.Any(Char.IsControl) ||
                raw.IndexOfAny(new[] { '?', '#', '\\' }) >= 0 || !Uri.TryCreate(raw, UriKind.Absolute, out uri) ||
                uri.Host.Length == 0 || uri.UserInfo.Length != 0 || raw.Split('/').Take(3).Any(part => part.Contains("@")) ||
                !(uri.Scheme == "https" || (uri.Scheme == "http" &&
                    Regex.IsMatch(raw, @"\Ahttp://(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]+)?(?:/|\z)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant))))
                throw new SyncError("SYNC_RELAY_URL_INVALID");
            return raw.TrimEnd('/');
        }
        private static bool IsSupportedRelayUrl(string raw)
        {
            try { RelayUrl(raw); return true; }
            catch (SyncError) { return false; }
        }
        private static string B64(byte[] value) { return Convert.ToBase64String(value).TrimEnd('=').Replace('+', '-').Replace('/', '_'); }
        private static byte[] Un64(string value)
        {
            if (String.IsNullOrEmpty(value) || !Regex.IsMatch(value, @"\A[A-Za-z0-9_-]+\z")) throw new FormatException();
            var bytes = Convert.FromBase64String(value.Replace('-', '+').Replace('_', '/').PadRight((value.Length + 3) / 4 * 4, '='));
            if (B64(bytes) != value) throw new FormatException();
            return bytes;
        }
        private static byte[] RandomBytes(int length)
        {
            var bytes = new byte[length];
            using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(bytes);
            return bytes;
        }
        private static byte[] Derive(byte[] key, string purpose)
        {
            if (key.Length != 32) throw new CryptographicException();
            using (var hash = SHA256.Create()) return hash.ComputeHash(Utf8.GetBytes("codex-bar-sync-" + purpose + "-v1:").Concat(key).ToArray());
        }
        private static byte[] Mac(byte[] key, string group, string member, byte[] iv, byte[] cipher)
        {
            using (var mac = new HMACSHA256(Derive(key, "mac")))
                return mac.ComputeHash(Utf8.GetBytes("v1|" + group + "|" + member + "|").Concat(iv).Concat(cipher).ToArray());
        }
        private static AesManaged Aes(byte[] key, byte[] iv)
        {
            return new AesManaged { KeySize = 256, BlockSize = 128, Mode = CipherMode.CBC, Padding = PaddingMode.PKCS7,
                Key = Derive(key, "enc"), IV = iv };
        }
        internal static string Encrypt(string json, byte[] key, string group, string member)
        {
            var bytes = Utf8.GetBytes(json);
            if (bytes.Length > MaxPlaintext) throw new InvalidDataException("Sync snapshot too large");
            var iv = RandomBytes(16);
            using (var packed = new MemoryStream())
            using (var aes = Aes(key, iv))
            using (var encrypt = aes.CreateEncryptor())
            {
                using (var gzip = new System.IO.Compression.GZipStream(packed, System.IO.Compression.CompressionMode.Compress, true))
                    gzip.Write(bytes, 0, bytes.Length);
                var cipher = encrypt.TransformFinalBlock(packed.GetBuffer(), 0, checked((int)packed.Length));
                return "e1." + B64(iv) + "." + B64(cipher) + "." + B64(Mac(key, group, member, iv, cipher));
            }
        }
        private static byte[] ReadBounded(Stream input, int limit)
        {
            using (var output = new MemoryStream())
            {
                var buffer = new byte[8192];
                int count;
                while ((count = input.Read(buffer, 0, buffer.Length)) > 0)
                {
                    if (output.Length + count > limit) throw new InvalidDataException("Sync response too large");
                    output.Write(buffer, 0, count);
                }
                return output.ToArray();
            }
        }
        internal static Map Decrypt(string blob, byte[] key, string group, string member, string account)
        {
            var snapshot = OpenEnvelope(blob, key, group, member);
            ValidateSnapshot(snapshot, account, member);
            return snapshot;
        }
        private static Map OpenEnvelope(string blob, byte[] key, string group, string member)
        {
            if (blob == null || blob.Length > 524288) throw new InvalidDataException();
            var parts = blob.Split('.');
            if (parts.Length != 4 || parts[0] != "e1") throw new InvalidDataException();
            var iv = Un64(parts[1]); var cipher = Un64(parts[2]); var supplied = Un64(parts[3]);
            if (iv.Length != 16 || cipher.Length == 0 || cipher.Length % 16 != 0 || supplied.Length != 32) throw new InvalidDataException();
            var expected = Mac(key, group, member, iv, cipher);
            int difference = 0;
            for (int i = 0; i < expected.Length; i++) difference |= expected[i] ^ supplied[i];
            if (difference != 0) throw new CryptographicException();
            using (var aes = Aes(key, iv))
            using (var decrypt = aes.CreateDecryptor())
            using (var stream = new MemoryStream(decrypt.TransformFinalBlock(cipher, 0, cipher.Length)))
            using (var gzip = new System.IO.Compression.GZipStream(stream, System.IO.Compression.CompressionMode.Decompress))
            {
                return Json.DeserializeObject(Utf8.GetString(ReadBounded(gzip, MaxPlaintext))) as Map;
            }
        }
        // Bind the optional encrypted time ranges to this exact snapshot. Legacy clients still read v3.
        private static Map OpenAttachment(string blob, string paidBlob, byte[] key, string group, string member)
        {
            if (paidBlob == null) return null;
            if (paidBlob.Length > 131072 || paidBlob.Length + blob.Length > 524288) throw new InvalidDataException();
            var extra = OpenEnvelope(paidBlob, key, group, member);
            if (extra == null || Str(extra, "snapshot") != B64(DigestBlob(blob)) || !(Field(extra,"ranges") is object[]))
                throw new InvalidDataException();
            return extra;
        }
        internal static void AttachPaid(Map peer, string blob, string paidBlob, byte[] key, string group, string member)
        {
            var extra=OpenAttachment(blob,paidBlob,key,group,member);
            if (extra==null) return;
            if (Field(extra,"teamRates") is Map) peer["teamRates"]=extra["teamRates"];
            var tag=Str(extra,"retireTag");
            if (tag!=null && tag.Length==43 && SafeId(tag)) peer["retireTag"]=tag;
            var retired=Field(extra,"retired") as Map;
            if (retired!=null && retired.Count<=32 && retired.All(p=>SafeId(p.Key) && SafeId(p.Value as string)))
                peer["retired"]=retired;
            long updated=Count(peer["updatedAt"]), cutoff=updated-14*86400L;
            long clock=Count(Field(extra,"clockFrom") ?? 0);
            if (clock>updated+1) throw new InvalidDataException();
            if (clock>0) peer["clockFrom"]=clock;
            if (extra.ContainsKey("gapSlots"))
            {
                var slots=extra["gapSlots"] as object[];
                var days=new HashSet<string>(ArrayField(peer,"partialDays").Cast<string>());
                long previous=updated-91*86400L;
                if (slots==null || slots.Length>92*288) throw new InvalidDataException();
                foreach (var raw in slots)
                {
                    long slot=Count(raw);
                    if (slot<=previous || slot%300!=0 || slot>updated+300 || slot>253402300799L ||
                        !days.Contains(Epoch.AddSeconds(slot).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)))
                        throw new InvalidDataException();
                    previous=slot;
                }
                peer["gapSlots"]=slots;
            }
            if (extra.ContainsKey("gapInfo"))
                peer["gapInfo"]=ValidateGapInfo(extra["gapInfo"],updated,new HashSet<string>(ArrayField(peer,"partialDays").Cast<string>()));
            if (extra.ContainsKey("gapEvidence"))
                peer["gapEvidence"]=ValidateGapEvidence(extra["gapEvidence"],Field(peer,"gapInfo") as Map,updated,
                    new HashSet<string>(ArrayField(peer,"partialDays").Cast<string>()));
            if (Object.Equals(Field(extra,"identityOnly"),true)) return;
            var recent=ReadRanges(extra["ranges"],Math.Max(clock,cutoff),updated);
            long covered=recent.Length==2000 ? Count(((object[])recent[0])[0]) : Math.Max(0,cutoff);
            var ranges=recent;
            if (extra.ContainsKey("priorRanges"))
            {
                var prior=ReadRanges(extra["priorRanges"],Math.Max(clock,updated-30*86400L),cutoff);
                peer["priorPaidFrom"]=prior.Length==2000 ? Count(((object[])prior[0])[0]) : Math.Max(0,updated-30*86400L);
                ranges=prior.Concat(recent).ToArray();
            }
            if (extra.ContainsKey("priorGaps"))
            {
                var gaps=extra["priorGaps"] as object[];
                long previous=updated-31*86400L;
                if (!extra.ContainsKey("priorRanges") || gaps==null || gaps.Length>16) throw new InvalidDataException();
                foreach (var item in gaps)
                {
                    long day=Count(item);
                    if (day%86400!=0 || day<=previous || day+86400>cutoff) throw new InvalidDataException();
                    previous=day;
                }
                peer["priorGaps"]=gaps;
            }
            if (extra.ContainsKey("phases")) peer["phases"] = ValidatePhases(peer, extra["phases"]);
            peer["paidRanges"] = ranges;
            peer["paidFrom"]=covered;
        }

        private static Map ValidateGapInfo(object raw, long updated, HashSet<string> days)
        {
            var info = raw as Map;
            if (info == null || Count(Field(info, "v")) != 1 ||
                info.Keys.Except(new[] { "v", "slots", "ranges", "openUntil", "held", "wholeDays" }).Any())
                throw new InvalidDataException();
            var normalized = new Map { { "v", 1 } };
            Func<object, bool, object[]> readSlots = (arrRaw, requireDay) => {
                var slots = arrRaw as object[];
                if (slots == null || slots.Length > 92 * 288) throw new InvalidDataException();
                long prev = updated - 91 * 86400L;
                foreach (var item in slots)
                {
                    long slot = Count(item);
                    if (slot <= prev || slot % 300 != 0 || slot > updated + 300 || slot > 253402300799L ||
                        requireDay && !days.Contains(Epoch.AddSeconds(slot).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)))
                        throw new InvalidDataException();
                    prev = slot;
                }
                return slots;
            };
            if (info.ContainsKey("slots")) normalized["slots"] = readSlots(info["slots"],true);
            if (info.ContainsKey("held")) normalized["held"] = readSlots(info["held"],false);
            if (info.ContainsKey("ranges"))
            {
                var ranges = info["ranges"] as object[];
                // Disjoint ranges cannot outnumber the slots validated below.
                if (ranges == null || ranges.Length > 92 * 288) throw new InvalidDataException();
                long prevEnd = updated - 91 * 86400L;
                foreach (var item in ranges)
                {
                    var pair = item as object[];
                    if (pair == null || pair.Length != 2) throw new InvalidDataException();
                    long a = Count(pair[0]), b = Count(pair[1]);
                    if (a % 300 != 0 || b % 300 != 0 || a > b || a <= prevEnd || b > updated + 300 || b > 253402300799L)
                        throw new InvalidDataException();
                    var firstDay = Epoch.AddSeconds(a).UtcDateTime.Date;
                    var lastDay = Epoch.AddSeconds(b).UtcDateTime.Date;
                    for (var d = firstDay; d <= lastDay; d = d.AddDays(1))
                        if (!days.Contains(d.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)))
                            throw new InvalidDataException();
                    prevEnd = b;
                }
                normalized["ranges"] = ranges;
            }
            if (info.ContainsKey("openUntil"))
            {
                long until = Count(info["openUntil"]);
                if (until % 300 != 0 || until <= updated - 91 * 86400L || until > updated + 300 || until > 253402300799L)
                    throw new InvalidDataException();
                var startDay = Epoch.AddSeconds(Math.Max(0, updated - 90 * 86400L)).UtcDateTime.Date;
                var endDay = Epoch.AddSeconds(until).UtcDateTime.Date;
                for (var d = startDay; d <= endDay; d = d.AddDays(1))
                    if (!days.Contains(d.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)))
                        throw new InvalidDataException();
                normalized["openUntil"] = until;
            }
            if (info.ContainsKey("wholeDays"))
            {
                var whole = info["wholeDays"] as object[];
                if (whole == null || whole.Length > 93) throw new InvalidDataException();
                string prevDay = null;
                DateTime parsed;
                foreach (var item in whole)
                {
                    var day = item as string;
                    if (day == null || !DateTime.TryParseExact(day, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out parsed) ||
                        !days.Contains(day) || (prevDay != null && String.CompareOrdinal(day, prevDay) <= 0))
                        throw new InvalidDataException();
                    prevDay = day;
                }
                normalized["wholeDays"] = whole;
            }
            return normalized;
        }

        private static Map ValidateGapEvidence(object raw, Map gapInfo, long updated, HashSet<string> days)
        {
            var ev = raw as Map;
            if (gapInfo == null || !gapInfo.ContainsKey("openUntil") || ev == null ||
                Count(Field(ev, "v")) != 1 ||
                ev.Keys.Except(new[] { "v", "initialSlots", "hardOpenUntil" }).Any() ||
                !ev.ContainsKey("initialSlots"))
                throw new InvalidDataException();
            long openUntil = Count(gapInfo["openUntil"]);
            var slots = ev["initialSlots"] as object[];
            if (slots == null || slots.Length == 0 || slots.Length > 512) throw new InvalidDataException();
            long prev = updated - 91 * 86400L;
            long firstInit = -1;
            foreach (var item in slots)
            {
                long slot = Count(item);
                if (slot <= prev || slot % 300 != 0 || slot > updated + 300 || slot > 253402300799L ||
                    !days.Contains(Epoch.AddSeconds(slot).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)))
                    throw new InvalidDataException();
                if (firstInit < 0) firstInit = slot;
                prev = slot;
            }
            if (prev != openUntil) throw new InvalidDataException();
            var normalized = new Map { { "v", 1 }, { "initialSlots", slots } };
            if (ev.ContainsKey("hardOpenUntil"))
            {
                long hard = Count(ev["hardOpenUntil"]);
                if (hard % 300 != 0 || hard <= updated - 91 * 86400L || hard >= firstInit ||
                    hard > updated + 300 || hard > 253402300799L)
                    throw new InvalidDataException();
                var startDay = Epoch.AddSeconds(Math.Max(0, updated - 90 * 86400L)).UtcDateTime.Date;
                var endDay = Epoch.AddSeconds(hard).UtcDateTime.Date;
                for (var d = startDay; d <= endDay; d = d.AddDays(1))
                    if (!days.Contains(d.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)))
                        throw new InvalidDataException();
                normalized["hardOpenUntil"] = hard;
            }
            return normalized;
        }

        private static bool TryReadGapEvidence(Map peer, Map gapInfo, out long[] initialSlots, out long? hardOpenUntil)
        {
            initialSlots = null;
            hardOpenUntil = null;
            if (peer == null || gapInfo == null || !gapInfo.ContainsKey("openUntil")) return false;
            var ev = Field(peer, "gapEvidence") as Map;
            if (ev == null) return false;
            try
            {
                if (Count(Field(ev, "v")) != 1 ||
                    ev.Keys.Except(new[] { "v", "initialSlots", "hardOpenUntil" }).Any() ||
                    !ev.ContainsKey("initialSlots")) return false;
                long openUntil = Count(gapInfo["openUntil"]);
                if (openUntil % 300 != 0) return false;
                var list = LongsField(ev, "initialSlots").ToArray();
                if (list.Length == 0 || list.Length > 512) return false;
                long prev = -1;
                for (int i = 0; i < list.Length; i++)
                {
                    if (list[i] % 300 != 0 || list[i] <= prev || list[i] > 253402300799L) return false;
                    prev = list[i];
                }
                if (prev != openUntil) return false;
                if (ev.ContainsKey("hardOpenUntil"))
                {
                    long hard = Count(ev["hardOpenUntil"]);
                    if (hard % 300 != 0 || hard >= list[0] || hard > 253402300799L) return false;
                    hardOpenUntil = hard;
                }
                initialSlots = list;
                return true;
            }
            catch (InvalidDataException) { return false; }
        }

        private static bool HasFullOpenPrefix(ICollection<long> gapSlots, long openUntil)
        {
            if (gapSlots == null || gapSlots.Count == 0 || openUntil % 300 != 0) return false;
            long dayStart = openUntil - ((openUntil % 86400L + 86400L) % 86400L);
            long expected = (openUntil - dayStart) / 300L + 1;
            if (gapSlots.Count < expected) return false;
            var seen = new HashSet<long>();
            foreach (var s in gapSlots)
                if (s >= dayStart && s <= openUntil && s % 300 == 0) seen.Add(s);
            return seen.Count == expected;
        }

        private static object[] ReadRanges(object raw,long previous,long through)
        {
            var ranges=raw as object[];
            if (ranges==null || ranges.Length>2000) throw new InvalidDataException();
            foreach (var item in ranges)
            {
                var pair=item as object[];
                if (pair==null || pair.Length!=2 || Count(pair[0])<previous ||
                    Count(pair[0])>=Count(pair[1]) || Count(pair[1])>through) throw new InvalidDataException();
                previous=Count(pair[1]);
            }
            return ranges;
        }

        // Missing attachments, range limits and an old sender's rolling cutoff
        // cannot withdraw an observed debit. Only replace what it actually covered.
        internal static void RetainPaid(Map peer, Map old)
        {
            if (old==null || !AccountScopedSnapshot(peer) || !AccountScopedSnapshot(old)) return;
            long end=Count(peer["updatedAt"]), floor=end-30*86400L;
            // An unavailable clock segment cannot cancel a debit observed before
            // the rollback. Preserve it as a veto, never as fresh evidence of spend.
            long cutoff=end-14*86400L;
            long clock=Count(Field(peer,"clockFrom") ?? 0);
            if (clock==0 && !peer.ContainsKey("priorPaidFrom") && old.ContainsKey("clockFrom"))
            {
                long retainedClock=Math.Min(peer.ContainsKey("paidFrom") ? cutoff : end,Count(old["clockFrom"]));
                if (retainedClock>floor) peer["clockFrom"]=clock=retainedClock;
            }
            if (!peer.ContainsKey("priorPaidFrom") && old.ContainsKey("priorGaps"))
            {
                var missing=ArrayField(old,"priorGaps").Where(d=>Count(d)+86400>floor &&
                    (!peer.ContainsKey("paidFrom") || Count(d)<cutoff)).ToArray();
                if (missing.Length>0) peer["priorGaps"]=missing;
            }
            long covered=peer.ContainsKey("paidFrom") ? Math.Max(clock,Count(peer["paidFrom"])) : end;
            long prior=peer.ContainsKey("priorPaidFrom") ? Math.Min(cutoff,Math.Max(clock,Count(peer["priorPaidFrom"]))) : cutoff;
            var gaps=ArrayField(peer,"priorGaps").Select(Count).ToArray();
            var keep=new List<object[]>();
            foreach (object[] pair in ArrayField(old,"paidRanges"))
            {
                long a=Math.Max(floor,Count(pair[0])), b=Math.Min(end,Count(pair[1]));
                foreach (long day in gaps)
                {
                    long left=Math.Max(a,day), right=Math.Min(Math.Min(b,day+86400),cutoff);
                    if (left<right) keep.Add(new object[]{left,right});
                }
                if (a<Math.Min(prior,b)) keep.Add(new object[]{a,Math.Min(prior,b)});
                if (Math.Max(cutoff,a)<Math.Min(covered,b))
                    keep.Add(new object[]{Math.Max(cutoff,a),Math.Min(covered,b)});
            }
            if (keep.Count==0) return;
            var combined=new List<object[]>();
            foreach (var pair in keep.Concat(ArrayField(peer,"paidRanges").Cast<object[]>()).OrderBy(r=>Count(r[0])))
            {
                var last=combined.LastOrDefault();
                if (last==null || Count(last[1])<Count(pair[0]) || (Count(last[0])<clock && Count(pair[0])>=clock)) combined.Add(new object[]{pair[0],pair[1]});
                else last[1]=Math.Max(Count(last[1]),Count(pair[1]));
            }
            peer["paidRanges"]=combined.ToArray();
        }

        private static string ValidatePhases(Map peer, object value)
        {
            var phases = value as string;
            if (SnapshotVersion(peer) != TierAwareSnapshotVersion || phases == null ||
                phases.Length != ArrayField(peer, "buckets").Length || phases.Any(x => x < '0' || x > '2'))
                throw new InvalidDataException();
            return phases;
        }
        internal static byte[] DigestBlob(string blob)
        {
            using (var sha = SHA256.Create()) return sha.ComputeHash(Utf8.GetBytes(blob));
        }
        private static long Count(object value)
        {
            if (!(value is int || value is long)) throw new InvalidDataException("Invalid integer");
            var count = Convert.ToInt64(value);
            if (count < 0 || count > MaxCount) throw new InvalidDataException("Invalid count");
            return count;
        }
        private const int AccountScopedSnapshotVersion = 2;
        private const int TierAwareSnapshotVersion = 3;
        private static long SnapshotVersion(Map snapshot)
        {
            var version = Field(snapshot, "v");
            if (version is int) return (int)version;
            if (version is long) return (long)version;
            return 0;
        }
        private static bool AccountScopedSnapshot(Map snapshot)
        {
            var version = SnapshotVersion(snapshot);
            return version == AccountScopedSnapshotVersion || version == TierAwareSnapshotVersion;
        }
        private static void ValidateSnapshot(Map s, string account, string member)
        {
            var version = Count(Field(s, "v"));
            if (Str(s, "format") != "codex-bar-sync" || !(version == 1 || version == AccountScopedSnapshotVersion || version == TierAwareSnapshotVersion) || Str(s, "accountHash") != account ||
                Str(s, "memberId") != member || Count(Field(s, "bucketSeconds")) != 300 || Count(Field(s, "retentionDays")) != 90 ||
                Count(Field(s, "updatedAt")) > 253402300799L) throw new InvalidDataException();
            Label(Str(s, "nickname"));
            // Never persist unrecognized peer fields, even in an authenticated envelope.
            if (s.Keys.Except(new[] { "format","v","accountHash","memberId","nickname","bucketSeconds","updatedAt","retentionDays",
                "models","buckets","partialDays","accountSamples" }).Any()) throw new InvalidDataException();
            foreach (var name in new[] { "models", "buckets", "partialDays", "accountSamples" })
                if (!(Field(s, name) is object[]) && (name != "accountSamples" || s.ContainsKey(name))) throw new InvalidDataException();
            var models = ArrayField(s, "models");
            if (models.Any(m => !(m is string) || !Regex.IsMatch((string)m, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z")) ||
                models.Distinct().Count() != models.Length) throw new InvalidDataException();
            var updated = Count(s["updatedAt"]);
            long total = 0, events = 0;
            var expectedColumns = version == TierAwareSnapshotVersion ? 9 : 8;
            foreach (var raw in ArrayField(s, "buckets"))
            {
                var row = raw as object[];
                if (row == null || row.Length != expectedColumns) throw new InvalidDataException();
                var values = row.Select(Count).ToArray();
                if (values[0] + 300 <= updated - 90 * 86400L || values[0] > updated + 300 || values[0] % 300 != 0 ||
                    values[1] >= models.Length || values[3] > values[2] ||
                    values[4] > values[2] - values[3] || values[5] > 1 || values[7] == 0 ||
                    (expectedColumns == 9 && values[8] > 2)) throw new InvalidDataException();
                total += values[2] + values[6]; events += values[7];
                if (total > MaxCount || events > MaxCount) throw new InvalidDataException();
            }
            DateTime date;
            foreach (var day in ArrayField(s, "partialDays"))
                if (!DateTime.TryParseExact(day as string, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out date))
                    throw new InvalidDataException();
            var points = ArrayField(s, "accountSamples");
            if (points.Length > 2000) throw new InvalidDataException();
            long previous = -300;
            foreach (var raw in points)
            {
                var row = raw as object[];
                if (row == null || row.Length != 3 || Count(row[0]) < updated - 14 * 86400L || Count(row[0]) > updated ||
                    Count(row[2]) > 253402300799L ||
                    Count(row[0]) - previous < 300 || !(row[1] is int || row[1] is long || row[1] is double || row[1] is decimal))
                    throw new InvalidDataException();
                previous = Count(row[0]);
                var used = Convert.ToDouble(row[1]);
                if (!(used >= 0 && used <= 100)) throw new InvalidDataException();
            }
        }
        internal static Map DecodeInvite(string code, string account)
        {
            try
            {
                if (code == null || code.Length > 4096 || !code.StartsWith(InvitePrefix, StringComparison.Ordinal)) throw new FormatException();
                var invite = Json.DeserializeObject(Utf8.GetString(Un64(code.Substring(InvitePrefix.Length)))) as Map;
                if (Count(Field(invite, "v")) != 1 || !SafeId(Str(invite, "g")) || !SafeId(Str(invite, "m")) ||
                    !SafeId(Str(invite, "t")) || !Regex.IsMatch(Str(invite, "a") ?? "", @"\A[A-Za-z0-9_-]{43}\z") ||
                    Un64(Str(invite, "k")).Length != 32 || Str(invite, "u") == null) throw new FormatException();
                Label(Str(invite, "n"));
                invite["u"] = RelayUrl(Str(invite, "u"));
                if (Str(invite, "a") != account) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                return invite;
            }
            catch (SyncError) { throw; }
            catch (Exception e) when (e is ArgumentException || e is IOException || e is InvalidDataException || e is FormatException || e is InvalidOperationException)
            { throw new SyncError("SYNC_INVITE_INVALID"); }
        }
        private static Map Request(string url, string method, string token, Map body = null, string etag = null, string activity = null)
        {
            string unused;
            return Request(url, method, token, body, etag, activity, out unused);
        }
        private static Map Request(string url, string method, string token, Map body, string etag, string activity, out string presenceHeader, string scanReceipt = null, string joinBlob = null, string syncStatus = null)
        {
            presenceHeader = null;
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.AllowAutoRedirect = false;
            req.Method = method;
            req.Proxy = SettingsProxy(ReadNetworkSettings(), null);
            req.Timeout = req.ReadWriteTimeout = IoDeadlineMilliseconds;
            req.Headers[HttpRequestHeader.Authorization] = "Bearer " + token;
            var snapshots = method == "GET" && url.EndsWith("/snapshots", StringComparison.Ordinal);
            if (snapshots) req.Headers["X-Codex-Update-Hint"] = "1";
            if (snapshots && syncStatus != null) req.Headers["X-Codex-Sync"] = syncStatus;
            if (snapshots && scanReceipt != null) req.Headers["X-Codex-Scan"] = scanReceipt;
            if (snapshots && joinBlob != null) req.Headers["X-Codex-Join"] = joinBlob;
            if (etag != null) req.Headers[HttpRequestHeader.IfNoneMatch] = etag;
            if (activity == "active" || activity == "idle") req.Headers["X-Codex-Activity"] = activity;
            using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
            using (deadline.Token.Register(req.Abort))
            {
                try
                {
                    if (body != null)
                    {
                        var bytes = Utf8.GetBytes(Json.Serialize(body));
                        req.ContentType = "application/json; charset=utf-8"; req.ContentLength = bytes.Length;
                        using (var stream = req.GetRequestStream()) stream.Write(bytes, 0, bytes.Length);
                    }
                    using (var response = (HttpWebResponse)req.GetResponse())
                    using (var stream = response.GetResponseStream())
                    {
                        presenceHeader = response.Headers["X-Codex-Presence"];
                        if ((int)response.StatusCode == 304 && etag != null)
                        {
                            if (snapshots) NotifyUpdateHint(response.Headers["X-Codex-Required-Version"]);
                            return null;
                        }
                        if ((int)response.StatusCode != (method == "POST" ? 201 : 200)) throw new InvalidDataException();
                        var serializer = new JavaScriptSerializer { MaxJsonLength = 17 * 1024 * 1024 };
                        var result = serializer.DeserializeObject(Utf8.GetString(ReadBounded(stream,
                            snapshots ? serializer.MaxJsonLength : 65536))) as Map;
                        if (!object.Equals(Field(result, "ok"), true)) throw new InvalidDataException();
                        if (snapshots) NotifyUpdateHint(response.Headers["X-Codex-Required-Version"]);
                        return result;
                    }
                }
                catch (WebException e)
                {
                    using (var response = e.Response as HttpWebResponse)
                    {
                        if (deadline.IsCancellationRequested || e.Status == WebExceptionStatus.Timeout) throw new SyncError("REQUEST_TIMEOUT");
                        var code = response == null ? 0 : (int)response.StatusCode;
                        if (code == 304 && etag != null)
                        {
                            presenceHeader = response.Headers["X-Codex-Presence"];
                            if (snapshots) NotifyUpdateHint(response.Headers["X-Codex-Required-Version"]);
                            return null;
                        }
                        if (code == 412 && method == "PUT") throw new SyncError("LOCAL_USAGE_UNAVAILABLE","CONFLICT");
                        throw new SyncError(code == 401 || code == 403 ? "SYNC_AUTH_FAILED" : code == 409 ? "SYNC_MEMBER_LIMIT" : "SYNC_NETWORK_ERROR");
                    }
                }
                catch (IOException) { throw new SyncError(deadline.IsCancellationRequested ? "REQUEST_TIMEOUT" : "SYNC_NETWORK_ERROR"); }
            }
        }
        private static string Stamp(object milliseconds)
        {
            return milliseconds == null ? null : Epoch.AddMilliseconds(Count(milliseconds)).ToString("o", CultureInfo.InvariantCulture);
        }
        private static string Protect(string secret)
        {
            return Convert.ToBase64String(ProtectedData.Protect(Utf8.GetBytes(secret), null, DataProtectionScope.CurrentUser));
        }
        private static string Secret(Map cfg, string key)
        {
            return Utf8.GetString(ProtectedData.Unprotect(Convert.FromBase64String((string)cfg[key + "Protected"]), null, DataProtectionScope.CurrentUser));
        }
        private static void WriteText(string path, string content, string backup = null)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            var temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllText(temp, content, Utf8);
                if (File.Exists(path)) File.Replace(temp, path, backup); else File.Move(temp, path);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
        private static void Write(string path, object map)
        {
            var serializer = new JavaScriptSerializer { MaxJsonLength = 72 * 1024 * 1024 };
            WriteText(path, serializer.Serialize(map));
        }
        private static Map Accounts(string root)
        {
            var path = Path.Combine(root, "sync-config.json");
            if (!File.Exists(path)) return new Map();
            var document = Json.DeserializeObject(File.ReadAllText(path, Utf8)) as Map;
            var accounts = Field(document, "accounts") as Map;
            if (Count(Field(document, "version")) != 1 || accounts == null) throw new InvalidDataException();
            return accounts;
        }
        private static Map Config(string root, string account)
        {
            lock (StoreGate) return Field(Accounts(root), account) as Map;
        }
        private static void SaveConfig(string root, string account, Map cfg)
        {
            lock (StoreGate)
            {
                var accounts = Accounts(root);
                if (cfg == null) accounts.Remove(account); else accounts[account] = cfg;
                Write(Path.Combine(root, "sync-config.json"), new Map { { "version", 1 }, { "accounts", accounts } });
            }
        }
        private static string CachePath(string root, string account) { return Path.Combine(root, "sync-cache", account + ".json"); }
        private static Map Cache(string path, Map cfg)
        {
            lock (StoreGate)
            {
                Map cache;
                if (!Caches.TryGetValue(path, out cache) && File.Exists(path))
                {
                    cache = new JavaScriptSerializer { MaxJsonLength = 72 * 1024 * 1024 }.DeserializeObject(File.ReadAllText(path, Utf8)) as Map;
                    if (cache.ContainsKey("uploadPending") && Str(cache,"lastError")==null) cache["lastError"]="UPLOAD_PENDING";
                    foreach (var peer in Peers(cache))
                        if (peer.ContainsKey("phases")) ValidatePhases(peer, peer["phases"]);
                    Caches[path] = cache;
                }
                return cache != null && Str(cache, "groupId") == Str(cfg, "groupId") && Str(cache, "memberId") == Str(cfg, "memberId")
                    ? new Map(cache) : new Map { { "groupId", cfg["groupId"] }, { "memberId", cfg["memberId"] } };
            }
        }
        // 304 heartbeats only update memory. Pass just the observations needed by
        // the in-app doctor, never a full cache, config, scan receipt or payload.
        internal static Map DiagnosisSnapshot(string root, string key)
        {
            if (String.IsNullOrEmpty(key)) return null;
            var account = AccountHash(key);
            Map cache;
            lock (StoreGate)
                if (!Caches.TryGetValue(CachePath(root,account),out cache)) return null;
            var snapshot = new Map { { "account",account } };
            foreach (var name in new[] { "memberId","groupId","lastError","syncDetail","localIncomplete","uploadPending",
                "heldDays","usageQuality","historyError","billingOmitted","priorIncomplete","presenceReceivedAt","presenceSkewSeconds",
                "lastSyncAt","lastScannedAt","lastUploadAt","conditionalWrites" })
                snapshot[name]=Field(cache,name);
            var presence = new Map();
            var entries = Field(cache,"presence") as Map;
            if (entries!=null) foreach (var pair in entries)
            {
                var row = pair.Value as Map;
                if (row!=null) presence[pair.Key]=new[] { "lastSeenAt","activity","syncError","clientVersion","scannedAt" }
                    .ToDictionary(name=>name,name=>Field(row,name));
            }
            snapshot["presence"]=presence;
            snapshot["peers"]=Peers(cache).Select(peer=>new[] { "memberId","relayUpdatedAt","updatedAt","scanClaim","scannedThrough" }
                .ToDictionary(name=>name,name=>Field(peer,name))).ToArray();
            return snapshot;
        }
        private static void SaveCache(string path, Map cache)
        {
            lock (StoreGate)
            {
                if (cache == null) { if (File.Exists(path)) File.Delete(path); Caches.Remove(path); }
                else { Write(path, cache); Caches[path] = new Map(cache); }
            }
        }
        private static object Operation(string path)
        {
            lock (StoreGate)
            {
                object op;
                if (!Operations.TryGetValue(path, out op)) Operations[path] = op = new object();
                return op;
            }
        }
        private static IEnumerable<Map> Peers(Map cache) { return ArrayField(cache, "peers").Cast<Map>(); }
        // A membership can only supersede an earlier slot by revealing the proof
        // committed in that slot. No host ID, member token or matching by nickname.
        private static string RetirementPath(string root,string account,Map cfg)
        {
            return Path.Combine(root,"sync-retired",account,B64(DigestBlob(GroupIdentityUrl(cfg)))+".json");
        }
        // Before the first join request reaches the relay, only this Windows
        // profile can link the old slot to a reinstall. Keep just its proofs,
        // outside the install tree. Different Codex homes stay independent.
        private static string HandoffPath(string logs,string account,Map cfg)
        {
            var home=Path.GetFullPath(logs).TrimEnd('\\','/').ToUpperInvariant();
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "CodexUsageCard-Handoffs", B64(DigestBlob(account+"|"+GroupIdentityUrl(cfg)+"|"+home))+".json");
        }
        private static void SaveHandoff(string logs,string account,Map cfg,Map proofs)
        {
            Write(HandoffPath(logs,account,cfg),new Map{{"proofsProtected",Protect(Json.Serialize(proofs))}});
        }
        // Unlike the proof, retained usage stays inside the installation. Scope
        // it to this account, relay group and log root, not the next invite.
        private static string HeldPath(string root,string logs,string account,Map cfg)
        {
            return Path.Combine(root,"sync-retired",account,Path.GetFileNameWithoutExtension(HandoffPath(logs,account,cfg))+".held");
        }
        // Before scan receipts existed, the relay could not remember an
        // unfinished invitation. Keep a non-secret commitment per invitation
        // so a different log root cannot lose its chain and upload it again.
        private static string ClaimPath(string account,Map cfg)
        {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "CodexUsageCard-Handoffs", B64(DigestBlob(account+"|"+GroupIdentityUrl(cfg)+"|invite|"+Str(cfg,"memberId")))+".pending");
        }
        private static string RetirementProof(Map cfg)
        {
            // A rejoin can retain the original proof even though DPAPI encrypts
            // the same invitation token differently each time.
            if (cfg.ContainsKey("retirementProofProtected")) return Secret(cfg,"retirementProof");
            return B64(DigestBlob("retire-v1|"+Str(cfg,"memberTokenProtected")));
        }
        private static string PendingProof(Map cfg)
        {
            // Until the first PUT succeeds, reusing the same invitation still
            // refers to the earlier commitment, even across another leave.
            return Str(Field(cfg,"retired") as Map,Str(cfg,"memberId")) ?? RetirementProof(cfg);
        }
        private static string RetirementTag(string member,string proof)
        {
            return B64(DigestBlob(member+"|"+proof));
        }
        private static Dictionary<string,Map> SnapshotRows(Map pulled,string group)
        {
            if (Str(pulled,"groupId")!=group || Stamp(pulled["serverTime"])==null || !(Field(pulled,"snapshots") is object[]) ||
                !Regex.IsMatch(Str(pulled,"etag") ?? "", "\\A\"[a-f0-9]{32}\"\\z") || ArrayField(pulled,"snapshots").Length>32)
                throw new InvalidDataException();
            var rows=new Dictionary<string,Map>(StringComparer.Ordinal);
            foreach (Map row in ArrayField(pulled,"snapshots"))
            {
                string id=Str(row,"memberId");
                if (!SafeId(id) || rows.ContainsKey(id)) throw new InvalidDataException();
                rows.Add(id,row);
            }
            return rows;
        }
        private static Map OpenSnapshot(Map row,byte[] key,string group,string account)
        {
            string id=Str(row,"memberId");
            var peer=Decrypt(Str(row,"blob"),key,group,id,account);
            AttachPaid(peer,Str(row,"blob"),Str(row,"paidBlob"),key,group,id);
            return peer;
        }
        // Timestamp zero is never a scan. Before the first PUT the relay can
        // carry a commitment to this join in its existing per-member receipt.
        private const string PendingPrefix="0000000000.";
        private static Map PendingTags(Map pulled, Dictionary<string,Map> slots)
        {
            var tags=new Map();
            foreach (var row in ArrayField(pulled,"presence").OfType<Map>())
            {
                var id=Str(row,"memberId");
                var scan=Str(row,"scan");
                if (SafeId(id) && !slots.ContainsKey(id) && scan!=null && scan.Length==54 && scan.StartsWith(PendingPrefix,StringComparison.Ordinal))
                    tags[id]=scan.Substring(PendingPrefix.Length);
            }
            return tags;
        }
        private static IEnumerable<Map> VerifiedSlots(Dictionary<string,Map> rows,Map proofs,byte[] key,string group,string account,Map pending)
        {
            if (proofs==null) yield break;
            foreach (var id in pending.Keys)
            {
                var proof=Str(proofs,id);
                if (proof!=null && Str(pending,id)==RetirementTag(id,proof)) yield return new Map { {"memberId",id} };
            }
            foreach (var entry in rows)
            {
                string proof=Str(proofs,entry.Key);
                if (proof==null) continue;
                var slot=OpenSnapshot(entry.Value,key,group,account);
                if (Str(slot,"retireTag")==RetirementTag(entry.Key,proof)) yield return slot;
            }
        }
        // A replacement proves which prior slot it superseded. Do not let
        // an old invitation rotate that slot's tag and undo the proof.
        private static void CheckCurrentSlot(Dictionary<string,Map> slots, string member, byte[] key, string group, Map pending)
        {
            Map own;
            var tag=slots.TryGetValue(member,out own)
                ? Str(OpenAttachment(Str(own,"blob"),Str(own,"paidBlob"),key,group,member),"retireTag")
                : Str(pending,member);
            if (tag==null) return;
            foreach (var row in slots.Values)
            {
                if (row==own || Str(row,"paidBlob")==null) continue;
                var peer=OpenAttachment(Str(row,"blob"),Str(row,"paidBlob"),key,group,Str(row,"memberId"));
                var proof=Str(Field(peer,"retired") as Map,member);
                if (proof!=null && RetirementTag(member,proof)==tag) throw new SyncError("SYNC_AUTH_FAILED");
            }
        }
        private static void CollapseRejoins(Map cache,Map cfg,List<Map> peers,Map pending)
        {
            var retired=new Map(Field(cache,"retiredTags") as Map ?? new Map());
            foreach (var source in peers.Concat(new[]{cfg}))
                foreach (var pair in Field(source,"retired") as Map ?? new Map())
                {
                    var old=peers.FirstOrDefault(p=>Str(p,"memberId")==pair.Key);
                    var tag=old==null ? Str(pending,pair.Key) : Str(old,"retireTag");
                    if (old==source || tag!=RetirementTag(pair.Key,(string)pair.Value)) continue;
                    retired[pair.Key]=tag;
                    if (source!=cfg && old!=null) RetainPaid(source,old);
                }
            // Revoking the replacement must not resurrect the retired slot.
            foreach (var id in retired.Keys.ToArray())
                if (Str(pending,id)!=Str(retired,id) && !peers.Any(p=>Str(p,"memberId")==id && Str(p,"retireTag")==Str(retired,id))) retired.Remove(id);
            peers.RemoveAll(p=>retired.ContainsKey(Str(p,"memberId")));
            cache["retiredTags"]=retired;
        }
        internal static bool ReplacePeers(string root,string account,Map cache,Map[] next,DateTimeOffset now)
        {
            // Do not reprice past account deltas from a smaller set of device logs.
            var present=new HashSet<string>(next.Select(p=>Str(p,"memberId")));
            var retired=Field(cache,"retiredTags") as Map;
            var changed=Peers(cache).Any(p=>!present.Contains(Str(p,"memberId")) && Field(retired,Str(p,"memberId"))==null);
            if (changed)
                Write(Path.Combine(root,"account-calibration",account,"membership.json"),new Map { ["changedAt"]=now.UtcTicks });
            cache["peers"]=next;
            return changed;
        }
        private static bool BillingIncomplete(Map cache)
        {
            return object.Equals(Field(cache,"billingOmitted"),true) || object.Equals(Field(cache,"priorIncomplete"),true) ||
                Peers(cache).Any(p=>p.ContainsKey("priorGaps"));
        }
        // The invitation validation GET deliberately sends no activity. Even
        // older relays record a timestamp for it, before the user has joined.
        private static IEnumerable<string> MissingMembers(Map cache, string self)
        {
            var seen = Field(cache,"presence") as Map;
            var missing = new HashSet<string>();
            if (seen != null)
                foreach (var entry in seen)
                    if (Str(entry.Value as Map,"lastSeenAt") != null &&
                        (Str(entry.Value as Map,"activity")!=null || Str(entry.Value as Map,"scan")!=null))
                        missing.Add(entry.Key);
            foreach (Map row in ArrayField(cache,"roster"))
                if (Field(row,"revokedAt") == null && Field(row,"updatedAt") != null)
                    missing.Add(Str(row,"memberId"));
            missing.Remove(self);
            var retired=Field(cache,"retiredTags") as Map;
            if (retired!=null) missing.ExceptWith(retired.Keys);
            foreach (var peer in Peers(cache)) missing.Remove(Str(peer,"memberId"));
            return missing;
        }
        private static Map Member(string id, string label, bool local, object at, object revoked = null)
        {
            return new Map { { "memberId", id }, { "nickname", label }, { "isLocal", local }, { "updatedAt", at }, { "revokedAt", revoked } };
        }
        private static int SyncIntervalMinutes(Map cfg)
        {
            var raw = Field(cfg, "syncIntervalMinutes");
            if (raw is int || raw is long)
            {
                var minutes = Convert.ToInt32(raw, CultureInfo.InvariantCulture);
                if (AllowedSyncIntervals.Contains(minutes)) return minutes;
            }
            return DefaultSyncIntervalMinutes;
        }
        private static int ParseSyncIntervalMinutes(object raw)
        {
            if (raw is int || raw is long)
            {
                var minutes = Convert.ToInt32(raw, CultureInfo.InvariantCulture);
                if (AllowedSyncIntervals.Contains(minutes)) return minutes;
            }
            throw new InvalidDataException();
        }
        private static void Reschedule(string account)
        {
            Action arm;
            lock (StoreGate) Schedulers.TryGetValue(account, out arm);
            if (arm != null) arm();
        }
        private static string NormalizeActivity(object value)
        {
            var text = value as string;
            if (text == "active" || text == "a") return "active";
            if (text == "idle" || text == "i") return "idle";
            return null;
        }
        private static void StorePresence(Map cache, Map entries, object serverTimeMs, DateTimeOffset receivedAt)
        {
            if (entries == null) return;
            cache["presence"] = entries;
            cache["presenceReceivedAt"] = receivedAt.ToString("o", CultureInfo.InvariantCulture);
            if (serverTimeMs != null)
            {
                try
                {
                    var server = Epoch.AddMilliseconds(Count(serverTimeMs));
                    var skew = (server - receivedAt).TotalSeconds;
                    cache["presenceSkewSeconds"] = Math.Abs(skew) < 30 ? 0d : Math.Max(-86400d, Math.Min(86400d, skew));
                }
                catch { }
            }
        }
        private static void ApplyPresenceFromBody(Map cache, Map pulled, DateTimeOffset receivedAt)
        {
            var rows = Field(pulled, "presence") as object[];
            if (rows == null || rows.Length > 32) return;
            var entries = new Map();
            foreach (var item in rows)
            {
                var row = item as Map;
                var id = Str(row, "memberId");
                if (!SafeId(id)) continue;
                string seen = null;
                try { seen = Stamp(Field(row, "lastSeenAt")); } catch { }
                entries[id] = new Map { { "lastSeenAt", seen }, { "activity", NormalizeActivity(Field(row, "activity")) }, { "scan", Str(row,"scan") },
                    { "scanReceivedAt", Field(row,"scanReceivedAt") } };
                ReadStatus((Map)entries[id],Str(row,"status"));
            }
            StorePresence(cache, entries, Field(pulled, "serverTime"), receivedAt);
        }
        private static void ApplyPresenceFromHeader(Map cache, string header, DateTimeOffset receivedAt)
        {
            if (String.IsNullOrEmpty(header) || header.Length > 8192) return;
            try
            {
                var doc = Json.DeserializeObject(Utf8.GetString(Un64(header.Trim()))) as Map;
                var rows = Field(doc, "presence") as object[];
                if (rows == null || rows.Length > 32) return;
                var entries = new Map();
                foreach (var item in rows)
                {
                    var row = item as object[];
                    if (row == null || row.Length < 3) continue;
                    var id = row[0] as string;
                    if (!SafeId(id)) continue;
                    string seen = null;
                    try { seen = Stamp(row[1]); } catch { }
                    entries[id] = new Map { { "lastSeenAt", seen }, { "activity", NormalizeActivity(row[2]) }, { "scan", row.Length > 3 ? row[3] as string : null },
                        { "scanReceivedAt", row.Length > 4 ? row[4] : null } };
                    ReadStatus((Map)entries[id],row.Length > 5 ? row[5] as string : null);
                }
                StorePresence(cache, entries, Field(doc, "serverTime"), receivedAt);
            }
            catch { /* Ignore malformed optional presence headers from third-party proxies or legacy relays. */ }
        }
        private static bool PresenceFresh(Map cfg, Map cache, DateTimeOffset now)
        {
            // A failed local scan can still have a successful relay GET and fresh peer presence.
            var error = Str(cache, "lastError");
            return object.Equals(Field(cfg, "enabled"), true) && (error == null || error == "LOCAL_USAGE_UNAVAILABLE" || error == "UPLOAD_PENDING") &&
                !Due(cache, "presenceReceivedAt", now, 720) &&
                System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable();
        }
        private static void AttachPresence(Map item, Map cache, bool isLocal, bool localActive, DateTimeOffset now, bool fresh)
        {
            var id = Str(item, "memberId");
            var map = Field(cache, "presence") as Map;
            if (map == null && !isLocal) return;
            var entry = id == null ? null : Field(map, id) as Map;
            var seen = Str(entry, "lastSeenAt");
            item["lastSeenAt"] = seen;
            item["clientVersion"] = isLocal ? ProductVersion : Str(entry,"clientVersion");
            item["syncError"] = isLocal ? Str(cache,"syncDetail") : Str(entry,"syncError");
            if (!isLocal) item["scannedAt"] = Field(entry,"scannedAt");
            if (!fresh || (isLocal && seen == null))
            {
                item["presence"] = "unknown";
                return;
            }
            DateTimeOffset at;
            if (seen == null || !DateTimeOffset.TryParseExact(seen, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at))
            {
                item["presence"] = "offline";
                return;
            }
            double skew = 0;
            if (cache != null) NumberValue(cache, "presenceSkewSeconds", out skew);
            var ageSeconds = (now.AddSeconds(skew) - at).TotalSeconds;
            if (ageSeconds >= -300 && ageSeconds <= 720)
                item["presence"] = (isLocal ? localActive : Str(entry, "activity") == "active" && ageSeconds <= 420)
                    ? "active" : "online";
            else
                item["presence"] = "offline";
        }
        private static bool EstimateOwner(Map cfg,Map cache)
        {
            var owner=Str(cache,"ownerMemberId");
            return Str(cfg,"role")=="admin" && (owner==null || owner==Str(cfg,"memberId")) &&
                Str(cache,"lastError")!="SYNC_AUTH_FAILED";
        }
        // Retain only local coverage for the owner's status between scans. Training
        // still reads the ledger. Normalize typed slot arrays as on a received snapshot.
        private static Map LocalGapSnapshot(Map snapshot)
        {
            var local=new Map();
            foreach (var name in new[]{"partialDays","gapSlots","gapInfo","gapEvidence","priorGaps","paidRanges","priorRanges"})
                if (snapshot.ContainsKey(name)) local[name]=snapshot[name];
            return (Map)Json.DeserializeObject(Json.Serialize(local));
        }

        private static void DescribeOpenGap(Map member,Map snapshot,DateTimeOffset now)
        {
            var info=Field(snapshot,"gapInfo") as Map;
            if (Field(info,"openUntil")==null) return;
            // openUntil is the start of the final five-minute slot, not an
            // event timestamp. Only show gaps still in the training window.
            var end=Epoch.AddSeconds(Count(info["openUntil"])+300);
            if (end.LocalDateTime>now.LocalDateTime.Date.AddDays(-28))
                member["gapBefore"]=end.ToString("o",CultureInfo.InvariantCulture);
        }
        private static Map Status(string root, string action, Map cfg, Map cache, string logs, string accountKey)
        {
            var members = new Dictionary<string, Map>(StringComparer.Ordinal);
            if (cfg != null)
            {
                var now = DateTimeOffset.UtcNow;
                var fresh = PresenceFresh(cfg, cache, now);
                var localActive = fresh && LocalUsage.IsRecentlyActive(logs, now, accountKey);
                var local = Str(cfg, "memberId");
                foreach (Map m in ArrayField(cache, "roster"))
                {
                    var copy = new Map(m);
                    if (Field(copy, "revokedAt") == null) AttachPresence(copy, cache, Str(copy, "memberId") == local, localActive, now, fresh);
                    members[Str(copy, "memberId")] = copy;
                }
                foreach (var p in Peers(cache))
                {
                    var peerItem = Member(Str(p, "memberId"), Str(p, "nickname"), false, p["relayUpdatedAt"]);
                    peerItem["usageThrough"] = Epoch.AddSeconds(Coverage(p)).ToString("o",CultureInfo.InvariantCulture);
                    AttachPresence(peerItem, cache, false, localActive, now, fresh);
                    members[Str(p, "memberId")] = peerItem;
                }
                var selfItem = Member(local, Str(cfg, "nickname"), true, Field(cache, "lastUploadAt"));
                selfItem["usageThrough"] = Field(cache,"lastScannedAt");
                AttachPresence(selfItem, cache, true, localActive, now, fresh);
                members[local] = selfItem;
            }
            var result = new Map { { "ok", true }, { "action", action }, { "configured", cfg != null }, { "enabled", object.Equals(Field(cfg, "enabled"), true) },
                { "role", Str(cfg,"role") }, { "relayUrl", Str(cfg,"relayUrl") }, { "groupId", Str(cfg,"groupId") }, { "memberId", Str(cfg,"memberId") },
                { "nickname", Str(cfg,"nickname") }, { "shareSamples", cfg != null },
                { "syncIntervalMinutes", SyncIntervalMinutes(cfg) },
                { "lastSyncAt", Field(cache,"lastSyncAt") }, { "lastError", Str(cache,"lastError") }, { "syncDetail", Str(cache,"syncDetail") },
                { "historyError", Str(cache,"historyError") }, { "billingOmitted", BillingIncomplete(cache) },
                { "members", members.Values.ToArray() } };
            if (cfg != null && !IsSupportedRelayUrl(Str(cfg, "relayUrl")))
                result["relayIncompatible"] = true;
            if (Object.Equals(result["enabled"],true) && Str(cache,"lastError")!="SYNC_AUTH_FAILED")
            {
                var account=AccountHash(accountKey);
                var now=DateTimeOffset.UtcNow;
                if (EstimateOwner(cfg,cache))
                {
                    result["estimateMode"]=EstimateMode(cfg,now);
                    foreach (var peer in Peers(cache))
                        DescribeOpenGap(members[Str(peer,"memberId")],peer,now);
                    DescribeOpenGap(members[Str(cfg,"memberId")],Field(cache,"localGaps") as Map,now);
                    result["estimateAccuracy"]=OwnerAccuracy(root,account,accountKey,now,cfg,cache,members,result);
                }
                else
                {
                    var rates=VerifiedRates(cfg,cache,account);
                    var plan=Str(rates,"plan");
                    if (plan!=null && (plan=="plus" || plan==ReferencePlans.Read(root,accountKey)) &&
                        NumberValue(rates,"reset",out double reset) && reset>now.ToUnixTimeSeconds())
                    {
                        var quote=TeamReference(rates,new Map{{"selectedPlan",plan}},now,(long)reset);
                        if (Str(quote,"basis")!=null) result["estimateMode"]=Str(quote,"estimateMode") ?? "rolling";
                    }
                }
            }
            return result;
        }
        private static string GroupsUrl(Map cfg)
        {
            var group = Str(cfg, "groupId");
            if (!SafeId(group)) throw new InvalidDataException();
            return RelayUrl(Str(cfg, "relayUrl")) + "/v1/groups/" + group;
        }
        private static string GroupIdentityUrl(Map cfg)
        {
            var group = Str(cfg, "groupId");
            if (!SafeId(group)) throw new InvalidDataException();
            return LegacyRelayUrl(Str(cfg, "relayUrl")) + "/v1/groups/" + group;
        }
        private static void CheckLogin(Func<bool> active)
        {
            if (!active()) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
        }
        public static Map Handle(string root, string logs, string key, Map query, Func<bool> active)
        {
            var action = Str(query, "action");
            Map cfg = null, cache = null;
            try
            {
                var account = AccountHash(key);
                var path = CachePath(root, account);
                if (action == "status")
                {
                    cfg = Config(root, account);
                    return Status(root, action, cfg, cfg == null ? null : Cache(path, cfg), logs, key);
                }
                lock (Operation(path))
                {
                    CheckLogin(active);
                    cfg = Config(root, account);
                    if (cfg != null) cache = Cache(path, cfg);
                    string invitation = null, invitedMemberId = null;
                    bool changedMode=false, needOffer=false;
                    if (action == "create_group" || action == "join_invite")
                    {
                        if (cfg != null) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                        var admin = action == "create_group";
                        var invite = admin ? null : DecodeInvite(Str(query, "inviteCode"), account);
                        var url = admin ? RelayUrl(Str(query, "relayUrl")) : Str(invite, "u");
                        var requestedNick = Str(query, "nickname");
                        var fallbackNick = admin ? "Owner" : (String.IsNullOrWhiteSpace(Str(invite, "n")) ? "Member" : Str(invite, "n"));
                        var nick = Label(String.IsNullOrWhiteSpace(requestedNick) ? fallbackNick : requestedNick.Trim());
                        var secret = (Str(query, "adminSecret") ?? "").Trim();
                        if (admin && (String.IsNullOrWhiteSpace(secret) || secret.Any(Char.IsWhiteSpace))) throw new SyncError("SYNC_AUTH_FAILED");
                        var receipt = admin ? Request(url + "/v1/groups", "POST", secret, new Map { { "accountHash", account }, { "ownerLabel", nick } }) : null;
                        if (admin && Str(receipt, "accountHash") != account) throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                        var group = admin ? Str(receipt, "groupId") : Str(invite, "g");
                        var member = admin ? Str(receipt, "memberId") : Str(invite, "m");
                        var token = admin ? Str(receipt, "memberToken") : Str(invite, "t");
                        if (!SafeId(group) || !SafeId(member) || !SafeId(token)) throw new InvalidDataException();
                        var created = new Map { { "role", admin ? "admin" : "member" }, { "relayUrl", url }, { "groupId", group }, { "memberId", member },
                            { "nickname", nick }, { "enabled", true }, { "shareSamples", true },
                            { "syncIntervalMinutes", DefaultSyncIntervalMinutes },
                            { "memberTokenProtected", Protect(token) }, { "groupKeyProtected", Protect(admin ? B64(RandomBytes(32)) : Str(invite, "k")) } };
                        if (admin) created["adminSecretProtected"] = Protect(secret);
                        var retiredPath=RetirementPath(root,account,created);
                        if (!admin)
                        {
                            var handoff=HandoffPath(logs,account,created);
                            var retired=File.Exists(handoff)
                                ? Json.Deserialize<Map>(Secret(Json.Deserialize<Map>(File.ReadAllText(handoff,Utf8)),"proofs"))
                                : File.Exists(retiredPath) ? Json.Deserialize<Map>(File.ReadAllText(retiredPath,Utf8)) : null;
                            if (retired!=null && retired.Count>0) created["retired"]=retired;
                        }
                        CheckLogin(active);
                        SaveCache(path, null);
                        Action confirm=()=>{
                            if (cfg!=null) return;
                            CheckLogin(active);
                            SaveConfig(root,account,created);
                            cfg=created;
                        };
                        if (admin) confirm(); // the group creation POST already succeeded
                        cache = Cache(path, created);
                        try { Sync(root, logs, key, account, path, created, cache, true, active, newGroup: admin, confirmJoin:admin ? null : confirm); }
                        catch (Exception e) when (!admin && (cfg==null || ErrorCode(e)=="SYNC_AUTH_FAILED"))
                        {
                            if (cfg!=null) SaveConfig(root,account,null);
                            SaveCache(path,null);
                            cfg=cache=null;
                            throw;
                        }
                        catch { /* Config is already persisted; cache.lastError records any transient initial sync error. */ }
                        Reschedule(account);
                    }
                    else
                    {
                        if (cfg == null) throw new SyncError("SYNC_ACCOUNT_REQUIRED");
                        if (action == "leave_group")
                        {
                            var retired=new Map(Field(cfg,"retired") as Map ?? new Map());
                            retired[Str(cfg,"memberId")]=PendingProof(cfg);
                            SaveHandoff(logs,account,cfg,retired);
                            Write(RetirementPath(root,account,cfg),retired);
                            if (cache.ContainsKey("heldDays"))
                            {
                                var held=new Map();
                                foreach (var name in new[]{"memberId","ownBlob","eventCheckpoint","eventChains","eventEchoes","ownPhases","heldDays","heldSlots"})
                                    if (cache.ContainsKey(name)) held[name]=cache[name];
                                Write(HeldPath(root,logs,account,cfg),held);
                            }
                            // Readers must see either the old group or the completed leave. Delete
                            // the cache last so a failed write never destroys the only usable copy.
                            lock (StoreGate)
                            {
                                var membership=Path.Combine(root,"account-calibration",account,"membership.json");
                                var prior=Peers(cache).Any() && File.Exists(membership) ? File.ReadAllText(membership,Utf8) : null;
                                var changed=false;
                                SaveConfig(root,account,null);
                                try
                                {
                                    changed=ReplacePeers(root,account,new Map(cache),new Map[0],DateTimeOffset.UtcNow);
                                    SaveCache(path,null);
                                }
                                catch
                                {
                                    SaveConfig(root,account,cfg);
                                    if (changed)
                                    {
                                        if (prior==null) File.Delete(membership);
                                        else WriteText(membership,prior);
                                    }
                                    throw;
                                }
                            }
                            cfg = cache = null; Reschedule(account);
                        }
                        else if (action == "set_estimate_mode")
                        {
                            if (!EstimateOwner(cfg,cache)) throw new SyncError("SYNC_AUTH_FAILED");
                            if (!Object.Equals(Field(cfg,"enabled"),true)) throw new SyncError("SYNC_DISABLED");
                            if (Str(query,"groupId")!=Str(cfg,"groupId") || Str(query,"memberId")!=Str(cfg,"memberId"))
                                throw new SyncError("SYNC_ACCOUNT_MISMATCH");
                            var mode=Str(query,"estimateMode");
                            if (mode!="rolling" && mode!="modeldial") throw new SyncError("SYNC_ESTIMATE_INVALID");
                            var now=DateTimeOffset.UtcNow;
                            if (EstimateMode(cfg,now)!=mode)
                            {
                                lock (ReferenceGate)
                                {
                                    CheckLogin(active);
                                    var history=new Map(Field(cfg,"estimateModes") as Map ?? new Map());
                                    history[now.LocalDateTime.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture)]=mode;
                                    var next=new Map(cfg) { ["estimateModes"]=history };
                                    needOffer=!CurrentEstimate(root,account,key,now);
                                    if (!needOffer)
                                        SaveOffer(root,key,next,BuildTeamRates(key,Str(next,"groupId"),activeReference,now,next));
                                    SaveConfig(root,account,next);
                                    cfg=next;
                                    Interlocked.Increment(ref workerRevision);
                                    changedMode=true;
                                }
                                Reschedule(account);
                            }
                        }
                        else if (action == "update_settings")
                        {
                            if (query.ContainsKey("enabled")) { if (!(query["enabled"] is bool)) throw new InvalidDataException(); cfg["enabled"] = query["enabled"]; }
                            if (query.ContainsKey("shareSamples") && !(query["shareSamples"] is bool)) throw new InvalidDataException();
                            cfg["shareSamples"] = true;
                            if (query.ContainsKey("nickname")) cfg["nickname"] = Label(Str(query, "nickname"));
                            if (query.ContainsKey("syncIntervalMinutes")) cfg["syncIntervalMinutes"] = ParseSyncIntervalMinutes(query["syncIntervalMinutes"]);
                            SaveConfig(root, account, cfg);
                            Reschedule(account);
                        }
                        else if (action == "sync_now")
                        {
                            if (object.Equals(cfg["enabled"], true))
                            {
                                Sync(root, logs, key, account, path, cfg, cache, true, active);
                                Reschedule(account);
                            }
                            else throw new SyncError("SYNC_DISABLED");
                        }
                        else
                        {
                            if (Str(cfg, "role") != "admin") throw new SyncError("SYNC_AUTH_FAILED");
                            var url = GroupsUrl(cfg) + "/members";
                            var token = Secret(cfg, "adminSecret");
                            if (action == "create_invite")
                            {
                                var label = Label(Str(query, "label") ?? "");
                                var added = Request(url, "POST", token, new Map { { "label", label } });
                                if (Str(added, "groupId") != Str(cfg, "groupId") || !SafeId(Str(added, "memberId")) || !SafeId(Str(added, "memberToken")))
                                    throw new InvalidDataException();
                                invitation = InvitePrefix + B64(Utf8.GetBytes(Json.Serialize(new Map { { "v", 1 }, { "u", cfg["relayUrl"] }, { "g", cfg["groupId"] },
                                    { "a", account }, { "m", added["memberId"] }, { "t", added["memberToken"] }, { "k", Secret(cfg, "groupKey") }, { "n", label } })));
                                invitedMemberId = Str(added, "memberId");
                                cache["roster"] = ArrayField(cache, "roster").Cast<Map>().Concat(new[] { Member(invitedMemberId, label, false, null) }).ToArray();
                            }
                            else if (action == "list_members")
                            {
                                var list = Request(url, "GET", token);
                                if (Str(list, "groupId") != Str(cfg, "groupId") || !(Field(list,"members") is object[])) throw new InvalidDataException();
                                var members = new List<Map>();
                                var presence = new Map();
                                var hasPresenceField = false;
                                foreach (Map m in ArrayField(list, "members"))
                                {
                                    var id = Str(m, "memberId");
                                    if (!SafeId(id)) throw new InvalidDataException();
                                    members.Add(Member(id, Label(Str(m, "label")), id == Str(cfg, "memberId"), Stamp(m["lastSyncedAt"]), Stamp(m["revokedAt"])));
                                    if (m.ContainsKey("lastSeenAt"))
                                    {
                                        hasPresenceField = true;
                                        if (m["revokedAt"] == null)
                                        {
                                            presence[id] = new Map { { "lastSeenAt", Stamp(Field(m, "lastSeenAt")) }, { "activity", NormalizeActivity(Field(m, "activity")) } };
                                            ReadStatus((Map)presence[id],Str(m,"status"));
                                        }
                                    }
                                }
                                if (hasPresenceField) StorePresence(cache, presence, Field(list, "serverTime"), DateTimeOffset.UtcNow);
                                cache["roster"] = members.ToArray();
                                var valid = new HashSet<string>(members.Where(m => m["revokedAt"] == null).Select(m => Str(m, "memberId")));
                                ReplacePeers(root,account,cache,Peers(cache).Where(p => valid.Contains(Str(p, "memberId"))).ToArray(),DateTimeOffset.UtcNow);
                            }
                            else if (action == "revoke_member")
                            {
                                var id = Str(query, "memberId");
                                if (!SafeId(id) || id == Str(cfg, "memberId")) throw new SyncError("SYNC_AUTH_FAILED");
                                // Read the current chain even if this admin missed the rejoin.
                                // Remove verified former slots first. Until the last DELETE succeeds
                                // the replacement still carries the proof needed for a retry.
                                var group=Str(cfg,"groupId");
                                var groupKey=Un64(Secret(cfg,"groupKey"));
                                var pulled=Request(GroupsUrl(cfg)+"/snapshots","GET",Secret(cfg,"memberToken"));
                                var slots=SnapshotRows(pulled,group);
                                Map target;
                                var remove=new List<string>();
                                if (slots.TryGetValue(id,out target))
                                {
                                    var proofs=Field(OpenSnapshot(target,groupKey,group,account),"retired") as Map;
                                    remove.AddRange(VerifiedSlots(slots,proofs,groupKey,group,account,PendingTags(pulled,slots))
                                        .Select(p=>Str(p,"memberId")).Where(old=>old!=id && old!=Str(cfg,"memberId")));
                                }
                                remove.Add(id);
                                foreach (var slot in remove)
                                {
                                    CheckLogin(active);
                                    var revoked=Request(url+"/"+slot,"DELETE",token);
                                    if (Str(revoked,"memberId")!=slot || Str(revoked,"groupId")!=group || Stamp(revoked["revokedAt"])==null)
                                        throw new InvalidDataException();
                                }
                                ReplacePeers(root,account,cache,Peers(cache).Where(p=>!remove.Contains(Str(p,"memberId"))).ToArray(),DateTimeOffset.UtcNow);
                                cache["roster"]=ArrayField(cache,"roster").Cast<Map>().Where(m=>!remove.Contains(Str(m,"memberId"))).ToArray();
                                var presenceMap=Field(cache,"presence") as Map;
                                if (presenceMap!=null) foreach (var slot in remove) presenceMap.Remove(slot);
                                cache.Remove("etag");
                            }
                            else throw new SyncError("SYNC_INVITE_INVALID");
                            SaveCache(path, cache);
                        }
                    }
                    var result = Status(root, action, cfg, cache, logs, key);
                    if (changedMode) result["estimateChanged"]=true;
                    if (needOffer) result["needOffer"]=true;
                    if (invitation != null) { result["inviteCode"] = invitation; result["invitedMemberId"] = invitedMemberId; }
                    return result;
                }
            }
            catch (Exception error)
            {
                var result = Status(root, action, cfg, cache, logs, key);
                result["ok"] = false; result["errorCode"] = ErrorCode(error);
                return result;
            }
        }
        private static bool Due(Map cache, string key, DateTimeOffset now, int seconds)
        {
            DateTimeOffset at;
            return !DateTimeOffset.TryParseExact(Str(cache, key), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ||
                at > now || (now - at).TotalSeconds >= seconds;
        }
        // A receipt authenticates a successful scan of this exact encrypted snapshot.
        // Heartbeats may repeat it, but cannot move its timestamp.
        internal static string ScanReceipt(byte[] key, string group, string member, string binding, long seconds)
        {
            if (binding == null) return null;
            string at = seconds.ToString(CultureInfo.InvariantCulture);
            using (var mac = new HMACSHA256(Derive(key, "scan")))
                return at + "." + B64(mac.ComputeHash(Utf8.GetBytes(group + "|" + member + "|" + binding + "|" + at)));
        }
        internal static long Coverage(Map peer)
        {
            // A fast sender cannot attest to usage beyond the relay's receipt time.
            DateTimeOffset relayed;
            long through = DateTimeOffset.TryParseExact(Str(peer,"relayUpdatedAt"),"o",CultureInfo.InvariantCulture,
                DateTimeStyles.None,out relayed) ? Math.Min(Count(peer["updatedAt"]),relayed.ToUnixTimeSeconds()) : 0;
            // Legacy cached scans have not yet been checked against relay time.
            return peer.ContainsKey("scanClaim") ? Math.Max(through,Count(Field(peer,"scannedThrough") ?? 0)) : through;
        }
        internal static void ApplyScans(Map cache, byte[] key, string group, DateTimeOffset now)
        {
            var presence = Field(cache,"presence") as Map;
            if (presence == null) return;
            var peers = Peers(cache).ToArray();
            bool changed = false;
            for (int i=0; i<peers.Length; i++)
            {
                var peer = peers[i];
                string id = Str(peer,"memberId");
                var row = Field(presence,id) as Map;
                string scan = Str(row,"scan");
                DateTimeOffset seen;
                long at;
                if (scan == null || scan.Length != 54 || scan[10] != '.' ||
                    !long.TryParse(scan.Substring(0,10), NumberStyles.None, CultureInfo.InvariantCulture, out at) ||
                    at == 0 || at == Count(Field(peer,"scanClaim") ?? 0) || at > now.ToUnixTimeSeconds() ||
                    !DateTimeOffset.TryParseExact(Str(row,"lastSeenAt"),"o",CultureInfo.InvariantCulture,DateTimeStyles.None,out seen) ||
                    scan != ScanReceipt(key,group,id,Str(peer,"scanBinding"),at)) continue;
                long through = Math.Min(at,seen.ToUnixTimeSeconds());
                var receipt=Field(row,"scanReceivedAt");
                if (receipt is long || receipt is int)
                    through=Math.Min(through,Convert.ToInt64(receipt)/1000);
                else
                {
                    // Older relays only expose the latest heartbeat. Discount any
                    // sender clock lead already visible when this snapshot arrived.
                    DateTimeOffset arrived;
                    if (DateTimeOffset.TryParseExact(Str(peer,"relayUpdatedAt"),"o",CultureInfo.InvariantCulture,DateTimeStyles.None,out arrived))
                        through=Math.Min(through,at-Math.Max(0,Count(peer["updatedAt"])-arrived.ToUnixTimeSeconds()));
                }
                // The first receipt after a PUT verifies the scan that produced
                // the snapshot. Remember it for idle display, without moving
                // coverage past the snapshot's original relay timestamp.
                var covered = Coverage(peer);
                if (at == Count(peer["updatedAt"])) through = Math.Min(through, covered);
                if (through <= 0 || through < covered || (through == covered && peer.ContainsKey("scanClaim"))) continue;
                // Idle heartbeats repeat the same signed scan with a newer lastSeenAt.
                peers[i] = new Map(peer) { ["scannedThrough"] = through, ["scanClaim"] = at };
                changed = true;
            }
            if (changed) cache["peers"] = peers;
        }

        private static string ContentHash(Map snapshot)
        {
            using (var sha = SHA256.Create())
                return BitConverter.ToString(sha.ComputeHash(Utf8.GetBytes(Json.Serialize(snapshot)))).Replace("-", "").ToLowerInvariant();
        }
        public static Func<string,string,Map,Func<Map>,Map> Compute;
        public static Map ComputeUpload(string root,string logs,string key,Map request,Func<Map> open)
        {
            var at=new DateTimeOffset(Convert.ToInt64(request["at"]),TimeSpan.Zero);
            var upload=new Upload(root,logs,key,at);
            var previous=Str(request,"eventCheckpoint");
            bool accepted=previous==null || upload.Reconcile(request,previous,open);
            return new Map {
                {"ok",accepted},{"snapshot",upload.Snapshot},{"quality",upload.Quality},{"ledgerRevision",upload.Evidence.LedgerRevision},
                {"checkpoint",upload.Checkpoint},{"chains",upload.Chains},{"echoes",upload.Evidence.Echoes},
                {"tiers",upload.Evidence.TierlessReadings.Select(t=>new object[]{t.Item1,t.Item2,t.Item3,t.Item4}).ToArray()},
                {"hash",upload.BucketHash},{"history",upload.HistoryError},{"days",upload.HeldDays},
                {"slots",upload.HeldSlots},{"held",upload.HeldScan},{"from",upload.HeldFrom}
            };
        }

        private static Upload ScanUpload(string root,string logs,string key,DateTimeOffset now,Map cache,Func<Map> open)
        {
            if (Compute==null) return new Upload(root,logs,key,now);
            var request=new Map { {"kind","upload"},{"key",key},{"at",now.UtcTicks} };
            if (open!=null)
                foreach (var name in new[]{"eventCheckpoint","eventChains","eventEchoes","heldSlots","heldDays","ownPhases"})
                    if (cache.ContainsKey(name)) request[name]=cache[name];
            return new Upload(Compute(root,logs,request,open),now);
        }

        private sealed class Upload
        {
            public readonly Map Snapshot;
            public readonly Map Quality=new Map();
            private readonly LocalUsage.Billing billing;
            public LocalUsage.SyncEvidence Evidence { get; private set; }
            public readonly string HistoryError;
            public string BucketHash, Checkpoint, Chains;
            public string HeldScan;
            public long HeldFrom;
            // Recheck slots protected under the old all-or-nothing policy once, even when idle.
            public string ScanFingerprint() { return "3."+B64(DigestBlob(BucketHash+Evidence.Checkpoint)); }
            public string[] HeldDays = new string[0];
            public object[] HeldSlots;
            public readonly DateTimeOffset ScannedAt;
            public bool? Reconciled;
            public Upload(Map result,DateTimeOffset now)
            {
                ScannedAt=now;
                Snapshot=(Map)result["snapshot"];
                Snapshot["models"]=ArrayField(Snapshot,"models").Cast<string>().ToList();
                Snapshot["buckets"]=ArrayField(Snapshot,"buckets").Cast<object[]>().Select(row=>row.Select(Count).ToArray()).ToList();
                Quality=(Map)result["quality"];
                BucketHash=Str(result,"hash");
                Checkpoint=Str(result,"checkpoint");
                Chains=Str(result,"chains");
                HistoryError=Str(result,"history");
                HeldDays=ArrayField(result,"days").Cast<string>().ToArray();
                HeldSlots=Field(result,"slots") as object[];
                HeldScan=Str(result,"held");
                HeldFrom=Convert.ToInt64(result["from"]);
                Reconciled=(bool)result["ok"];
                Evidence=new LocalUsage.SyncEvidence { Checkpoint=Checkpoint,Chains=Chains,Echoes=Str(result,"echoes"),
                    LedgerRevision=Convert.ToInt64(Field(result,"ledgerRevision")),
                    TierlessReadings=ArrayField(result,"tiers").Cast<object[]>().Select(t=>Tuple.Create(Count(t[0]),(string)t[1],Count(t[2]),Count(t[3]))) };
            }
            public Upload(string root, string logs, string accountKey, DateTimeOffset now)
            {
                ScannedAt = now;
                // Do not relay another member's paid evidence back as our own.
                var timeline = new LocalUsage.Billing();
                object[][] readings;
                var gaps=new List<long>();
                try { readings = RecentUsage.SharedSamples(root, accountKey, now,
                    timeline.Observe, timeline.ObserveLimit, timeline.ObserveBoundary, gaps.Add); }
                catch (Exception error) when (error is IOException || error is UnauthorizedAccessException || error is System.Security.SecurityException)
                {
                    HistoryError = error.Message == "HISTORY_CORRUPT" ? "HISTORY_CORRUPT" : "HISTORY_READ_FAILED";
                    readings = new object[0][];
                    timeline = null;
                }
                billing=timeline;
                Snapshot = LocalUsage.ReadSyncBuckets(logs, now, accountKey, timeline, proof=>Evidence=proof, quality:Quality);
                Checkpoint = Evidence.Checkpoint;
                Chains = Evidence.Chains;
                if (timeline!=null)
                {
                    if (gaps.Count>0) Snapshot["priorGaps"]=gaps.ToArray();
                    if (timeline.ClockBoundary>now.AddDays(-30).UtcTicks)
                    {
                        long boundary=timeline.ClockBoundary;
                        Snapshot["clockFrom"]=new DateTimeOffset(boundary,TimeSpan.Zero).ToUnixTimeSeconds()+
                            (boundary%TimeSpan.TicksPerSecond==0 ? 0 : 1);
                    }
                }
                Snapshot["accountSamples"] = readings;
                BucketHash = ContentHash(Snapshot);
            }

            // Only extend a protected slot when every previous receipt still exists
            // unchanged, either confirmed or awaiting attribution in this ledger.
            // A correction, disappearance or linked move keeps the whole slot frozen.
            private List<int> HeldAdditions(string previous,HashSet<long> gaps,Dictionary<long,List<long>> links,
                ILookup<long,object[]> prior,DateTimeOffset cutoff,out bool exact)
            {
                var add=new List<int>();
                exact=false;
                if (Evidence.ConfirmedAt==null || Evidence.Pending==null) return add;
                var old=new Dictionary<long,HashSet<string>>();
                var unsafeSlots=new HashSet<long>(links.Keys);
                for (int i=0;i<previous.Length;i+=32)
                {
                    string stamp=previous.Substring(i,32);
                    long ticks=BitConverter.ToInt64(Convert.FromBase64String(stamp),16);
                    long slot=(ticks-Epoch.UtcTicks)/TimeSpan.TicksPerSecond/300*300;
                    if (!gaps.Contains(slot)) continue;
                    HashSet<string> receipts;
                    if (!old.TryGetValue(slot,out receipts)) old.Add(slot,receipts=new HashSet<string>());
                    if (ticks<cutoff.UtcTicks || !receipts.Add(stamp)) unsafeSlots.Add(slot);
                }
                foreach (long slot in gaps)
                    if (!old.ContainsKey(slot) || old[slot].Count!=prior[slot].Sum(r=>Count(r[7]))) unsafeSlots.Add(slot);

                var extra=new List<int>();
                for (int i=0;i<Checkpoint.Length/32;i++)
                {
                    var entry=Evidence.ConfirmedAt(i);
                    long slot=entry.At.ToUnixTimeSeconds()/300*300;
                    if (!gaps.Contains(slot)) continue;
                    if (old.ContainsKey(slot) && old[slot].Remove(Checkpoint.Substring(i*32,32))) continue;
                    extra.Add(i);
                }
                foreach (var pair in old)
                    if (pair.Value.Count==0 || !pair.Value.IsSubsetOf(Evidence.Pending)) unsafeSlots.Add(pair.Key);
                long deferred=0;
                foreach (int i in extra)
                {
                    var entry=Evidence.ConfirmedAt(i);
                    if (unsafeSlots.Contains(entry.At.ToUnixTimeSeconds()/300*300)) deferred+=entry.Usage.Total;
                    else add.Add(i);
                }
                Quality["deferredEvents"]=extra.Count-add.Count;
                Quality["deferredTokens"]=deferred;
                Quality["heldSlots"]=gaps.Count;
                exact=add.Count>0 && !gaps.Overlaps(unsafeSlots);
                return add;
            }

            // The relay replaces the entire snapshot. Keep original rows and
            // phases intact. Never add an overlapping subtotal from the new scan.
            public bool Reconcile(Map cache, string previous, Func<Map> open)
            {
                var old=new Lazy<Map>(open);
                var previousRows=new Lazy<ILookup<long,object[]>>(()=>ArrayField(old.Value,"buckets")
                    .Cast<object[]>().ToLookup(r=>Count(r[0])));
                var modelsAt=new Lazy<ILookup<long,string>>(()=>{
                    var names=ArrayField(old.Value,"models");
                    return ArrayField(old.Value,"buckets").Cast<object[]>().ToLookup(
                        r=>Count(r[0]),r=>(string)names[Count(r[1])]);
                });
                var cutoff=ScannedAt.AddDays(-90);
                var gaps=new HashSet<long>();
                var links=new Dictionary<long,List<long>>();
                const int width=LocalUsage.SyncEvidence.ChainWidth;
                var previousChains=Str(cache,"eventChains");
                if (previousChains!=null && previousChains.Length!=previous.Length/32*width) throw new InvalidDataException();
                Action<long,long> connect=(a,b)=>{
                    if (a==b) return;
                    List<long> next;
                    if (!links.TryGetValue(a,out next)) links[a]=next=new List<long>();
                    next.Add(b);
                };
                if (Evidence.Covers(previous,cutoff,Str(cache,"eventEchoes"),gaps,
                    ticks=>modelsAt.Value[new DateTimeOffset(ticks,TimeSpan.Zero).ToUnixTimeSeconds()/300*300],
                    (from,to)=>{
                        long a=(from-Epoch.UtcTicks)/TimeSpan.TicksPerSecond/300*300;
                        long b=(to-Epoch.UtcTicks)/TimeSpan.TicksPerSecond/300*300;
                        connect(a,b); connect(b,a);
                },previousChains,slot=>previousRows.Value[slot].Select(r=>r.Select(Count).ToArray()))) return true;
                // Keep all sides of a split or move on the same revision. A new
                // slot linked to a held slot may have been empty on that revision.
                var missing=new HashSet<long>(gaps);
                var pending=new Queue<long>(gaps);
                while (pending.Count>0)
                {
                    List<long> next;
                    if (links.TryGetValue(pending.Dequeue(),out next))
                        foreach (long t in next) if (gaps.Add(t)) pending.Enqueue(t);
                }
                var fresh=(List<long[]>)Snapshot["buckets"];
                if (fresh.Count==0) return false;
                var prior=ArrayField(old.Value,"buckets").Cast<object[]>().ToArray();
                if (prior.Length==0) return false;
                long priorEnd=prior.Max(r=>Count(r[0]));
                bool exact;
                var additions=HeldAdditions(previous,gaps,links,previousRows.Value,cutoff,out exact);
                // A displaced endpoint can be the newest row. Keep its entire
                // linked component frozen, but publish later independent work.
                if (!exact && gaps.Max()>=fresh.Last()[0] &&
                    !fresh.Any(r=>r[0]>priorEnd && !gaps.Contains(r[0])) &&
                    !gaps.SetEquals(ArrayField(cache,"heldSlots").Select(Count))) return false;
                // A replacement in the current scan is not proof of new work.
                // Wait for a later slot before advancing past a fresh loss.
                if (!exact && !cache.ContainsKey("heldDays") && fresh.Last()[0]<=priorEnd &&
                    gaps.Max()>=ScannedAt.AddDays(-1).ToUnixTimeSeconds()) return false;
                var models=new List<string>((List<string>)Snapshot["models"]);
                var phases=Str(Snapshot,"phases");
                var saved=Str(cache,"ownPhases");
                var rows=new List<long[]>();
                var labels=new StringBuilder();
                int j=0;
                var restored=new HashSet<long>();
                var namesOld=ArrayField(old.Value,"models");
                var extraRows=new Dictionary<long,List<Tuple<long[],char>>>();
                if (additions.Count>0)
                {
                    var events=additions.Select(Evidence.ConfirmedAt).ToArray();
                    var delta=LocalUsage.BuildBuckets(events,0,events.Length,billing);
                    var names=(List<string>)delta["models"];
                    var split=Str(delta,"phases");
                    int index=0;
                    foreach (var row in (List<long[]>)delta["buckets"])
                    {
                        row[1]=models.IndexOf(names[(int)row[1]]);
                        List<Tuple<long[],char>> batch;
                        if (!extraRows.TryGetValue(row[0],out batch)) extraRows[row[0]]=batch=new List<Tuple<long[],char>>();
                        batch.Add(Tuple.Create(row,split==null?'2':split[index++]));
                    }
                }
                for (int i=0;i<prior.Length;i++)
                {
                    long slot=Count(prior[i][0]);
                    if (!gaps.Contains(slot)) continue;
                    while (j<fresh.Count && fresh[j][0]<=slot)
                    {
                        if (!gaps.Contains(fresh[j][0])) { rows.Add(fresh[j]); labels.Append(phases==null?'2':phases[j]); }
                        j++;
                    }
                    var row=prior[i].Select(Count).ToArray();
                    if (row.Length!=9) return false;
                    var model=(string)namesOld[row[1]];
                    if (!models.Contains(model)) models.Add(model);
                    row[1]=models.IndexOf(model);
                    rows.Add(row);
                    labels.Append(saved!=null && saved.Length==prior.Length ? saved[i] : '2');
                    restored.Add(slot);
                    List<Tuple<long[],char>> batch;
                    if ((i+1==prior.Length || Count(prior[i+1][0])!=slot) && extraRows.TryGetValue(slot,out batch))
                        foreach (var part in batch)
                        {
                            var delta=part.Item1;
                            int k=rows.Count-1;
                            while (k>=0 && rows[k][0]==slot &&
                                (rows[k][1]!=delta[1] || rows[k][8]!=delta[8] || labels[k]!=part.Item2)) k--;
                            if (k<0 || rows[k][0]!=slot) { rows.Add(delta); labels.Append(part.Item2); }
                            else
                            {
                                var target=rows[k];
                                checked {
                                    target[2]+=delta[2]; target[3]+=delta[3]; target[4]+=delta[4];
                                    target[5]&=delta[5]; target[6]+=delta[6]; target[7]+=delta[7];
                                }
                            }
                        }
                }
                if (!restored.IsSupersetOf(missing)) return false;
                HeldSlots=gaps.OrderBy(t=>t).Cast<object>().ToArray();
                HeldFrom=gaps.Min();
                HeldScan=ScanFingerprint();
                for (;j<fresh.Count;j++) if (!gaps.Contains(fresh[j][0]))
                { rows.Add(fresh[j]); labels.Append(phases==null?'2':phases[j]); }
                Snapshot["models"]=models;
                Snapshot["buckets"]=rows;
                Snapshot["phases"]=labels.ToString();
                HeldDays=gaps.Select(t=>Epoch.AddSeconds(t).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture))
                    .Distinct().OrderBy(d=>d,StringComparer.Ordinal).ToArray();
                var partial=(string[])Snapshot["partialDays"];
                var precise=(long[])Field(Snapshot,"gapSlots") ?? new long[0];
                var broad=new HashSet<string>(partial,StringComparer.Ordinal);
                foreach (var slot in precise) broad.Remove(Epoch.AddSeconds(slot).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                var existingGapInfo = Field(Snapshot,"gapInfo") as Map;
                var wholeDays = new SortedSet<string>(broad,StringComparer.Ordinal);
                if (existingGapInfo != null)
                {
                    foreach (var s in LongsField(existingGapInfo,"slots"))
                        wholeDays.Remove(Epoch.AddSeconds(s).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                    foreach (var item in ArrayField(existingGapInfo,"ranges"))
                    {
                        var pair = item as System.Collections.IList;
                        if (pair == null || pair.Count != 2) continue;
                        var firstDay = Epoch.AddSeconds(Count(pair[0])).UtcDateTime.Date;
                        var lastDay = Epoch.AddSeconds(Count(pair[1])).UtcDateTime.Date;
                        for (var d = firstDay; d <= lastDay; d = d.AddDays(1))
                            wholeDays.Remove(d.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                    }
                    if (existingGapInfo.ContainsKey("openUntil"))
                    {
                        var untilDay = Epoch.AddSeconds(Count(existingGapInfo["openUntil"])).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                        foreach (var day in partial)
                            if (String.CompareOrdinal(day,untilDay) <= 0) wholeDays.Remove(day);
                    }
                    foreach (var wd in StringsField(existingGapInfo,"wholeDays"))
                        wholeDays.Add(wd);
                }
                var narrowed=precise.Union(gaps.Where(t=>!broad.Contains(Epoch.AddSeconds(t).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture))))
                    .OrderBy(t=>t).ToArray();
                if (narrowed.Length>0) Snapshot["gapSlots"]=narrowed;
                var gapInfo = existingGapInfo != null ? new Map(existingGapInfo) : new Map { { "v", 1 } };
                // Every currently frozen component also has unresolved receipts.
                // Keep the veto explicit even if the legacy slot list is omitted.
                gapInfo["held"] = HeldSlots;
                var unresolved = LongsField(gapInfo,"slots").ToArray();
                gapInfo["slots"] = unresolved.Union(gaps).OrderBy(t=>t).ToArray();
                if (wholeDays.Count > 0) gapInfo["wholeDays"] = wholeDays.ToArray();
                Snapshot["gapInfo"] = gapInfo;
                Snapshot["partialDays"]=partial.Union(HeldDays).ToArray();
                Quality["partialDays"]=((string[])Snapshot["partialDays"]).Length;
                BucketHash=ContentHash(Snapshot);
                var stamps=new StringBuilder();
                var chains=new StringBuilder();
                foreach (bool held in new[]{false,true})
                {
                    string source=held ? previous : Checkpoint;
                    string ids=held ? previousChains : Chains;
                    for (int i=0;i<source.Length;i+=32)
                    {
                        var stamp=source.Substring(i,32);
                        var at=new DateTimeOffset(BitConverter.ToInt64(Convert.FromBase64String(stamp),16),TimeSpan.Zero);
                        if (at<cutoff || gaps.Contains(at.ToUnixTimeSeconds()/300*300)!=held) continue;
                        stamps.Append(stamp);
                        if (ids==null) chains.Append('-',width);
                        else chains.Append(ids,i/32*width,width);
                    }
                }
                foreach (int index in additions)
                {
                    stamps.Append(Checkpoint,index*32,32);
                    chains.Append(Chains,index*width,width);
                }
                Checkpoint=stamps.ToString();
                Chains=chains.ToString();
                return true;
            }

            // No local checkpoint on upgrade or first join. Compare the sum of all
            // phases, independently for each five-minute model and tier.
            public bool Covers(Map old)
            {
                var balance=new Dictionary<Tuple<long,string,long>,long[]>();
                var models=(List<string>)Snapshot["models"];
                foreach (var b in (List<long[]>)Snapshot["buckets"])
                {
                    var slot=Tuple.Create(b[0],models[(int)b[1]],b[8]);
                    long[] sum;
                    if (!balance.TryGetValue(slot,out sum)) balance.Add(slot,sum=new long[3]);
                    sum[0]+=b[7]; sum[1]+=b[2]; sum[2]+=b[6];
                }
                var names=ArrayField(old,"models");
                var cutoff=ScannedAt.AddDays(-90);
                foreach (var b in ArrayField(old,"buckets").Cast<object[]>())
                {
                    long at=Count(b[0]);
                    if (DateTimeOffset.FromUnixTimeSeconds(at)<cutoff) continue;
                    var slot=Tuple.Create(at,(string)names[Count(b[1])],b.Length>8 ? Count(b[8]) : 0L);
                    long[] sum;
                    if (!balance.TryGetValue(slot,out sum)) balance.Add(slot,sum=new long[3]);
                    sum[0]-=Count(b[7]); sum[1]-=Count(b[2]); sum[2]-=Count(b[6]);
                }
                // Match v3.3.3 model rows without spending the same anonymous
                // usage twice. The published snapshot stays unpriced.
                if (balance.Any(p=>p.Key.Item2!="unknown" && p.Value.Any(v=>v<0)))
                    foreach (var reading in Evidence.TierlessReadings)
                    {
                        long[] known;
                        if (!balance.TryGetValue(Tuple.Create(reading.Item1,reading.Item2,0L),out known)) continue;
                        var anonymous=balance[Tuple.Create(reading.Item1,"unknown",0L)];
                        known[0]++; known[1]+=reading.Item3; known[2]+=reading.Item4;
                        anonymous[0]--; anonymous[1]-=reading.Item3; anonymous[2]-=reading.Item4;
                    }
                foreach (var pair in balance)
                    if (pair.Key.Item2!="unknown" && pair.Value.Any(v=>v<0)) return false;
                // Unknown model rows can become known, but only use the remainder
                // after all known subtotals in that time interval have been paid.
                return !names.Contains("unknown") || balance.GroupBy(p=>p.Key.Item1)
                    .All(g=>g.Sum(p=>p.Value[0])>=0 && g.Sum(p=>p.Value[1])>=0 && g.Sum(p=>p.Value[2])>=0);
            }
        }
        private static IEnumerable<long> LongsField(Map map, string name)
        {
            var raw = Field(map, name);
            if (raw is long[]) return (long[])raw;
            var arr = raw as System.Collections.IEnumerable;
            if (arr == null || raw is string) return Enumerable.Empty<long>();
            var list = new List<long>();
            foreach (var item in arr) list.Add(Count(item));
            return list;
        }
        private static IEnumerable<string> StringsField(Map map, string name)
        {
            var raw = Field(map, name);
            if (raw is string[]) return (string[])raw;
            var arr = raw as object[];
            return arr != null ? arr.OfType<string>() : Enumerable.Empty<string>();
        }
        private static Map CompactGapInfo(Map snapshot)
        {
            var partialDays = new HashSet<string>(StringsField(snapshot,"partialDays"),StringComparer.Ordinal);
            var narrowedDays = new HashSet<string>(StringComparer.Ordinal);
            var wholeDays = new SortedSet<string>(StringComparer.Ordinal);
            var held = new SortedSet<long>();
            var intervals = new List<long[]>();
            long? openUntil = null;
            var existing = Field(snapshot,"gapInfo") as Map;
            long[] initialSlots;
            long? hardOpenUntil;
            bool hasEvidence = TryReadGapEvidence(snapshot, existing, out initialSlots, out hardOpenUntil);
            if (existing != null)
            {
                if (existing.ContainsKey("openUntil"))
                {
                    openUntil = Count(existing["openUntil"]);
                    string untilDay = Epoch.AddSeconds(openUntil.Value).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
                    foreach (var d in partialDays)
                        if (String.CompareOrdinal(d,untilDay) <= 0) narrowedDays.Add(d);
                }
                foreach (var s in LongsField(existing,"slots"))
                {
                    intervals.Add(new[]{s,s});
                    narrowedDays.Add(Epoch.AddSeconds(s).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                }
                foreach (var item in ArrayField(existing,"ranges"))
                {
                    var pair = item as System.Collections.IList;
                    if (pair == null || pair.Count != 2) continue;
                    long a = Count(pair[0]), b = Count(pair[1]);
                    if (a > b) continue;
                    intervals.Add(new[]{a,b});
                    for (var d = Epoch.AddSeconds(a).UtcDateTime.Date; d <= Epoch.AddSeconds(b).UtcDateTime.Date; d = d.AddDays(1))
                        narrowedDays.Add(d.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                }
                foreach (var h in LongsField(existing,"held")) held.Add(h);
                foreach (var d in StringsField(existing,"wholeDays")) wholeDays.Add(d);
            }
            var rawGapSlots = LongsField(snapshot,"gapSlots").ToArray();
            bool skipOpenPrefix = hasEvidence && openUntil.HasValue && HasFullOpenPrefix(rawGapSlots, openUntil.Value);
            long prefixDayStart = openUntil.HasValue ? openUntil.Value - ((openUntil.Value % 86400L + 86400L) % 86400L) : 0;
            foreach (var s in rawGapSlots)
            {
                narrowedDays.Add(Epoch.AddSeconds(s).ToString("yyyy-MM-dd",CultureInfo.InvariantCulture));
                if (skipOpenPrefix && s >= prefixDayStart && s <= openUntil.Value) continue;
                intervals.Add(new[]{s,s});
            }
            // Any partialDays date not localized by either gapInfo or gapSlots stays whole-day.
            foreach (var d in partialDays)
                if (!narrowedDays.Contains(d)) wholeDays.Add(d);

            // Coalesce overlapping/adjacent explicit intervals without folding them
            // away under openUntil so real gaps beneath an initial balance survive.
            var merged = new List<long[]>();
            if (intervals.Count > 0)
            {
                intervals.Sort((x,y) => x[0] != y[0] ? x[0].CompareTo(y[0]) : x[1].CompareTo(y[1]));
                foreach (var r in intervals)
                {
                    long a = r[0], b = r[1];
                    if (a > b) continue;
                    var prev = merged.Count > 0 ? merged[merged.Count - 1] : null;
                    if (prev != null && a <= prev[1] + 300) prev[1] = Math.Max(prev[1],b);
                    else merged.Add(new[]{a,b});
                }
            }
            var slots = new List<long>();
            var ranges = new List<long[]>();
            foreach (var r in merged)
            {
                if (r[0] == r[1]) slots.Add(r[0]);
                else ranges.Add(r);
            }
            var compact = new Map { { "v", 1 } };
            if (slots.Count > 0) compact["slots"] = slots.ToArray();
            if (ranges.Count > 0) compact["ranges"] = ranges.ToArray();
            if (openUntil.HasValue) compact["openUntil"] = openUntil.Value;
            if (held.Count > 0) compact["held"] = held.ToArray();
            if (wholeDays.Count > 0) compact["wholeDays"] = wholeDays.ToArray();
            return compact;
        }
        internal static Map UploadBody(Map snapshot, long updated, byte[] key, string group, string member, string previous, out bool omitted)
        {
            return UploadBodyCore(snapshot, updated, key, group, member, previous, out omitted, false);
        }
        private static Map UploadBodyCore(Map snapshot, long updated, byte[] key, string group, string member, string previous, out bool omitted, bool compacted)
        {
            // Compare content independently of upload time and random encryption IVs.
            omitted = false;
            var hash = ContentHash(snapshot);
            if (hash == previous) return null;
            var phases = Str(snapshot, "phases");
            var paid = Field(snapshot, "paidRanges");
            var core = new Map(snapshot);
            core.Remove("teamRates");
            core.Remove("phases");
            core.Remove("paidRanges");
            core.Remove("priorRanges");
            core.Remove("priorGaps");
            core.Remove("gapSlots");
            core.Remove("gapInfo");
            core.Remove("gapEvidence");
            core.Remove("clockFrom");
            core.Remove("retireTag");
            core.Remove("retired");
            core["updatedAt"] = updated;
            var blob = Encrypt(Json.Serialize(core), key, group, member);
            var body = new Map { { "contentHash", hash }, { "blob", blob } };
            if (!snapshot.ContainsKey("teamRates") && phases == null && paid == null && !snapshot.ContainsKey("priorRanges") && !snapshot.ContainsKey("retireTag") && !snapshot.ContainsKey("gapSlots") && !snapshot.ContainsKey("gapInfo") && !snapshot.ContainsKey("gapEvidence")) return body;
            var extra = new Map { { "snapshot", B64(DigestBlob(blob)) }, { "ranges", paid ?? new long[0][] } };
            if (phases != null) extra["phases"] = phases;
            if (paid==null && phases==null && (snapshot.ContainsKey("retireTag") || snapshot.ContainsKey("gapSlots") || snapshot.ContainsKey("gapInfo") || snapshot.ContainsKey("gapEvidence"))) extra["identityOnly"]=true;
            foreach (var field in new[]{"priorRanges","priorGaps","gapSlots","gapInfo","gapEvidence","clockFrom","retireTag","retired","teamRates"})
                if (snapshot.ContainsKey(field)) extra[field]=snapshot[field];
            var attachment = Json.Serialize(extra);
            bool plainOverflow = Utf8.GetByteCount(attachment) > MaxPlaintext;
            string paidBlob = plainOverflow ? null : Encrypt(attachment, key, group, member);
            bool sizeOverflow = plainOverflow || paidBlob.Length > 131072 || blob.Length + paidBlob.Length > 524288;
            // Optional rates never displace usage, identity or billing evidence.
            if (sizeOverflow && snapshot.ContainsKey("teamRates"))
            {
                var usageOnly=new Map(snapshot);
                usageOnly.Remove("teamRates");
                return UploadBodyCore(usageOnly,updated,key,group,member,previous,out omitted,compacted);
            }
            if (sizeOverflow && !compacted && (snapshot.ContainsKey("gapSlots") || snapshot.ContainsKey("gapInfo") || snapshot.ContainsKey("gapEvidence")))
            {
                // Merge both gap formats losslessly and coalesce contiguous slots into
                // compact gapInfo ranges before ever dropping expanded gapSlots.
                var coarse=new Map(snapshot);
                coarse.Remove("gapSlots");
                var mergedGap=CompactGapInfo(snapshot);
                if (mergedGap.Count > 1) coarse["gapInfo"]=mergedGap;
                else coarse.Remove("gapInfo");
                if (!mergedGap.ContainsKey("openUntil")) coarse.Remove("gapEvidence");
                return UploadBodyCore(coarse,updated,key,group,member,previous,out omitted,true);
            }
            if (sizeOverflow && snapshot.ContainsKey("gapEvidence"))
            {
                // Conservatively degrade openUntil to a hard open gap before dropping gapInfo.
                var conservative=new Map(snapshot);
                conservative.Remove("gapEvidence");
                return UploadBodyCore(conservative,updated,key,group,member,previous,out omitted,true);
            }
            if (sizeOverflow && snapshot.ContainsKey("gapInfo"))
            {
                // Fall back to the same conservative day-level gaps legacy clients see.
                var coarse=new Map(snapshot);
                coarse.Remove("gapInfo");
                coarse.Remove("gapSlots");
                coarse.Remove("gapEvidence");
                return UploadBodyCore(coarse,updated,key,group,member,previous,out omitted,true);
            }
            if (sizeOverflow && extra.ContainsKey("priorRanges"))
            {
                // Prioritize current billing and phases when the extension would exceed the relay limit.
                var recentOnly=new Map(snapshot);
                recentOnly.Remove("priorRanges");
                recentOnly.Remove("priorGaps");
                var reduced=UploadBodyCore(recentOnly,updated,key,group,member,previous,out omitted,compacted);
                omitted=true;
                return reduced;
            }
            if (!sizeOverflow)
                body["paidBlob"] = paidBlob;
            else
            {
                omitted = true;
                if (snapshot.ContainsKey("retireTag"))
                {
                    // Keep the identity even when phases do not fit. No ranges
                    // were sent, so never report an empty confirmed billing window.
                    var minimal=new Map(snapshot);
                    minimal.Remove("phases"); minimal.Remove("paidRanges"); minimal.Remove("clockFrom");
                    if (minimal.Count==snapshot.Count) throw new InvalidDataException();
                    var reduced=UploadBodyCore(minimal,updated,key,group,member,previous,out omitted,compacted);
                    omitted=true;
                    return reduced;
                }
                core.Remove("updatedAt");
                hash = ContentHash(core);
                if (hash == previous) return null;
                body["contentHash"] = hash;
            }
            return body;
        }
        private static void Sync(string root, string logs, string accountKey, string account, string path, Map cfg, Map cache, bool manual, Func<bool> active,
            bool scheduled = false, bool waking = false, bool membersOnly = false, bool idle = false, Upload upload = null, bool newGroup = false,
            Action confirmJoin = null)
        {
            if (!manual && Str(cache, "lastError") == "SYNC_AUTH_FAILED") return;
            var now = DateTimeOffset.UtcNow;
            var intervalSeconds = SyncIntervalMinutes(cfg) * 60;
            var attemptCooldown = manual ? 0 : (scheduled && intervalSeconds > 0 ? Math.Max(30, intervalSeconds - 5) : 60);
            var uploadCooldown = manual ? 0 : (scheduled && intervalSeconds > 0 ? Math.Min(115, Math.Max(30, intervalSeconds - 5)) : 120);
            // Activity is detectable for three minutes. Probe every two without moving the upload deadline.
            var heartbeat = !manual && !Due(cache, "lastAttemptAt", now, attemptCooldown);
            if (membersOnly)
            {
                if (!Due(cache, "lastPanelAttemptAt", now, 60) || !Due(cache, "lastSyncAt", now, 60)) return;
                cache["lastPanelAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
            }
            else if (!idle)
            {
                if (heartbeat && !waking && (!scheduled || intervalSeconds <= 120 || !Due(cache, "lastProbeAt", now, 115))) return;
                if (!heartbeat) cache["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                cache["lastProbeAt"] = now.ToString("o", CultureInfo.InvariantCulture);
            }
            var persist = false;
            string heldPath=null;
            bool incomplete=cache.ContainsKey("localIncomplete") || Str(cache,"lastError")=="LOCAL_USAGE_UNAVAILABLE";
            bool awaitingWrite=false;
            try
            {
                CheckLogin(active);
                var group = Str(cfg, "groupId"); var member = Str(cfg, "memberId");
                var url = GroupsUrl(cfg); var token = Secret(cfg, "memberToken");
                string presenceHeader = String.Empty;
                var receipt=Str(cache,"scanReceipt");
                string joinBlob=null;
                bool unpublished=Str(cache,"lastUploadHash")==null && Str(cfg,"role")=="member";
                if (idle)
                {
                    // A wildcard touches presence without downloading snapshots or advancing lastSyncAt.
                    Request(url + "/snapshots", "GET", token, null, "*", unpublished ? null : "idle", out presenceHeader, receipt, null, SyncStatus(cache,incomplete ? Str(cache,"syncDetail") : null));
                    ApplyPresenceFromHeader(cache, presenceHeader, DateTimeOffset.UtcNow);
                    var remaining=incomplete ? "LOCAL_USAGE_UNAVAILABLE" : cache.ContainsKey("uploadPending") ? "UPLOAD_PENDING" : null;
                    if (Str(cache,"lastError")!=remaining) { cache["lastError"]=remaining; persist=true; }
                    return;
                }
                var key = Un64(Secret(cfg, "groupKey"));
                var scan = !membersOnly && !heartbeat && (manual || Due(cache, cache.ContainsKey("lastUploadAttemptAt") ? "lastUploadAttemptAt" : "lastUploadAt", now, uploadCooldown));
                // A missing activity header would keep renewing an old "active" state on every panel pull.
                var recentlyActive = membersOnly ? LocalUsage.IsRecentlyActive(logs, now, accountKey)
                    : !scan && (Compute==null ? LocalUsage.RefreshActivity(logs, now, accountKey)
                        : new DateTimeOffset(Convert.ToInt64(Compute(root,logs,new Map {{"kind","scan"},{"key",accountKey}},null)["last"]),TimeSpan.Zero)>=now.AddMinutes(-3));
                var localActivity = unpublished ? null : recentlyActive ? "active" : "idle";
                // A first GET with a receipt can replace the only evidence of
                // an abandoned join. Check it before writing anything, including
                // on a reinstall that has no local history of the group.
                if (unpublished && !cache.ContainsKey("etag"))
                {
                    var existing=Request(url+"/snapshots","GET",token,null,null,null,out presenceHeader);
                    var rows=SnapshotRows(existing,group);
                    var pending=PendingTags(existing,rows);
                    CheckCurrentSlot(rows,member,key,group,pending);
                    if (!rows.ContainsKey(member))
                    {
                        // Preserve the predecessor proofs across a failed first PUT.
                        // The relay returns this envelope only to this invitation.
                        var tag=Str(pending,member);
                        var proof=PendingProof(cfg);
                        if (tag==null)
                        {
                            var prior=new Map(Field(cfg,"retired") as Map ?? new Map());
                            receipt=PendingPrefix+RetirementTag(member,proof);
                            var claim=ClaimPath(account,cfg);
                            if (File.Exists(claim) && Str(Json.Deserialize<Map>(File.ReadAllText(claim,Utf8)),"receipt")!=receipt)
                                throw new SyncError("SYNC_AUTH_FAILED");
                            foreach (var id in prior.Keys.ToArray())
                                if (!rows.ContainsKey(id) && !pending.ContainsKey(id)) prior.Remove(id);
                            prior[member]=proof;
                            SaveHandoff(logs,account,cfg,prior);
                            if (!object.Equals(Field(existing,"conditionalWrites"),true))
                                Write(claim,new Map{{"receipt",receipt}});
                            else localActivity=recentlyActive ? "active" : "idle";
                            joinBlob=Encrypt(Json.Serialize(prior),key,group,member);
                        }
                        else if (tag!=RetirementTag(member,proof))
                        {
                            // Old relays cannot recover the chain. Never let a fresh
                            // installation overwrite that commitment with a new one.
                            var saved=Str(existing,"joinBlob");
                            if (saved==null || saved.Length>8192) throw new SyncError("SYNC_AUTH_FAILED");
                            var prior=OpenEnvelope(saved,key,group,member);
                            if (prior==null || prior.Count>32 || !prior.All(p=>SafeId(p.Key) && SafeId(p.Value as string)) ||
                                Str(prior,member)==null || RetirementTag(member,Str(prior,member))!=tag)
                                throw new SyncError("SYNC_AUTH_FAILED");
                            var restored=new Map(Field(cfg,"retired") as Map ?? new Map());
                            foreach (var pair in prior) restored[pair.Key]=pair.Value;
                            cfg["retired"]=restored;
                            CheckLogin(active);
                            if (confirmJoin==null) SaveConfig(root,account,cfg);
                        }
                    }
                }
                // A snapshot replaces all previous buckets. A failed scan must still allow
                // peer downloads, but cannot establish a new local upload checkpoint.
                var unavailable = false;
                string detail = "HISTORY";
                if (scan && upload == null)
                {
                    try
                    {
                        var blob=Str(cache,"ownBlob");
                        // Retiring a different device can require a second, independent reconciliation.
                        if (blob==null && Field(cfg,"retired")!=null) upload=new Upload(root,logs,accountKey,now);
                        else upload=ScanUpload(root,logs,accountKey,now,cache,blob==null || newGroup ? null :
                            new Func<Map>(()=>Decrypt(blob,key,group,member,account)));
                    }
                    catch (IOException error)
                    {
                        detail = "READ";
                        // A newly joined device may have no Codex directory yet.
                        unavailable = !(error is DirectoryNotFoundException) || Str(cache, "lastUploadHash") != null || cfg.ContainsKey("retired");
                    }
                }
                // A reused invitation may already have a snapshot even on a clean
                // installation. Check the relay before the first replacement or retry.
                Map preflight=null;
                var proofs=Field(cfg,"retired") as Map;
                var previousBlob=Str(cache,"ownBlob");
                var expectedHash=Str(cache,"lastUploadHash");
                bool retry=cache.ContainsKey("uploadPending");
                if (upload!=null && !newGroup)
                {
                    var checkpoint=Str(cache,"eventCheckpoint");
                    if (previousBlob!=null && (checkpoint!=null
                        ? !(upload.Reconciled ?? upload.Reconcile(cache,checkpoint,()=>Decrypt(previousBlob,key,group,member,account)))
                        : upload.BucketHash!=Str(cache,"lastBucketHash") && !upload.Covers(Decrypt(previousBlob,key,group,member,account))))
                        unavailable=true;
                    bool changed=upload.BucketHash!=Str(cache,"lastBucketHash");
                    bool verify=previousBlob==null || retry || (proofs!=null && proofs.Count>32);
                    // Older relays cannot compare and write atomically. Revalidate
                    // the cached revision immediately before a changed upload.
                    bool legacy=!object.Equals(Field(cache,"conditionalWrites"),true);
                    bool memberWrite=Str(cfg,"role")=="member";
                    bool writing=changed || Str(cfg,"nickname")!=Str(cache,"uploadedNickname");
                    awaitingWrite=writing;
                    if (!unavailable && (verify || ((legacy || memberWrite) && writing)))
                    {
                        preflight=Request(url+"/snapshots","GET",token,null,verify?null:Str(cache,"etag"),localActivity,out presenceHeader,receipt,joinBlob,SyncStatus(cache,Str(cache,"syncDetail")));
                        if (preflight!=null && memberWrite)
                        {
                            var rows=SnapshotRows(preflight,group);
                            var pending=PendingTags(preflight,rows);
                            CheckCurrentSlot(rows,member,key,group,pending);
                            if (pending.ContainsKey(member) && Str(pending,member)!=RetirementTag(member,PendingProof(cfg)))
                                throw new SyncError("SYNC_AUTH_FAILED");
                            if (confirmJoin!=null && (rows.ContainsKey(member) || pending.ContainsKey(member) ||
                                !object.Equals(Field(preflight,"conditionalWrites"),true))) confirmJoin();
                        }
                        // A conditional relay checks our own revision on PUT. The
                        // group check above also catches retirement by another slot.
                        if (!verify && !legacy) preflight=null;
                    }
                    if (preflight!=null)
                    {
                        var slots=SnapshotRows(preflight,group);
                        Map own;
                        slots.TryGetValue(member,out own);
                        expectedHash=Str(own,"contentHash");
                        if (verify || previousBlob!=Str(own,"blob"))
                        {
                            var candidates=new Map(proofs ?? new Map());
                            var pending=PendingTags(preflight,slots);
                            // Bridge an explicit leave only after the original slot
                            // proves ownership. A reply lost after PUT may leave a
                            // newer relay revision, which must still pass Covers.
                            string reconciled=null;
                            if (previousBlob==null && proofs!=null)
                            {
                                heldPath=HeldPath(root,logs,account,cfg);
                                if (File.Exists(heldPath))
                                {
                                    var held=new JavaScriptSerializer { MaxJsonLength=72*1024*1024 }
                                        .DeserializeObject(File.ReadAllText(heldPath,Utf8)) as Map;
                                    var source=Str(held,"memberId");
                                    Map row;
                                    if (source!=null && Str(proofs,source)!=null && slots.TryGetValue(source,out row) &&
                                        Str(OpenSnapshot(row,key,group,account),"retireTag")==RetirementTag(source,Str(proofs,source)))
                                    {
                                        var blob=Str(held,"ownBlob");
                                        if (!upload.Reconcile(held,Str(held,"eventCheckpoint"),()=>Decrypt(blob,key,group,source,account)))
                                            unavailable=true;
                                        else if (blob==Str(row,"blob")) reconciled=source;
                                    }
                                }
                            }
                            string ownTag=Str(pending,member);
                            Map accepted=null;
                            if (own!=null)
                            {
                                var prior=OpenSnapshot(own,key,group,account);
                                ownTag=Str(prior,"retireTag");
                                if (member!=reconciled && (previousBlob!=Str(own,"blob") || checkpoint==null) && !upload.Covers(prior)) unavailable=true;
                                // A clean reinstall has no local retirement chain.
                                // Recover only commitments verified against live slots.
                                accepted=Field(prior,"retired") as Map;
                                foreach (var pair in accepted ?? new Map())
                                    candidates[pair.Key]=pair.Value;
                            }
                            // Keep a verified commitment stable across PUT. If the
                            // reply is lost, both possible relay states then accept
                            // the same handoff. Never publish our own proof.
                            var original=Str(proofs,member);
                            if (original!=null && RetirementTag(member,original)==ownTag)
                                cfg["retirementProofProtected"]=Protect(original);
                            candidates.Remove(member);
                            var retained=new Map();
                            var verified=VerifiedSlots(slots,candidates,key,group,account,pending).ToList();
                            foreach (var old in verified)
                            {
                                var id=Str(old,"memberId");
                                retained[id]=candidates[id];
                                // A verified successor already covered this slot at
                                // handoff. Its later corrections supersede the old
                                // classification, including on a retry or third join.
                                if (Str(accepted,id)==Str(candidates,id) || verified.Any(next=>next!=old &&
                                    Str(Field(next,"retired") as Map,id)==Str(candidates,id))) continue;
                                if (id!=reconciled && !upload.Covers(old)) unavailable=true;
                            }
                            if (proofs!=null || retained.Count>0) proofs=retained;
                            retry=retry || expectedHash!=Str(cache,"lastUploadHash") || own==null ||
                                (previousBlob!=null && previousBlob!=Str(own,"blob"));
                            previousBlob=Str(own,"blob");
                        }
                        if (!unavailable) preflight=null;
                    }
                }
                if (unavailable) { upload=null; incomplete=true; }
                if (upload != null)
                {
                    var snapshot = upload.Snapshot;
                    localActivity = LocalUsage.IsRecentlyActive(logs, now, accountKey) ? "active" : "idle";
                    snapshot["format"] = "codex-bar-sync"; snapshot["v"] = TierAwareSnapshotVersion;
                    snapshot["accountHash"] = account; snapshot["memberId"] = member; snapshot["nickname"] = cfg["nickname"];
                    snapshot["retireTag"]=RetirementTag(member,RetirementProof(cfg));
                    var offer=LocalOffer(root,account,accountKey,cfg,now);
                    if (offer!=null) snapshot["teamRates"]=offer;
                    if (proofs!=null && proofs.Count!=0) snapshot["retired"]=proofs;
                    snapshot["bucketSeconds"] = 300; snapshot["retentionDays"] = 90;
                    if (upload.HistoryError != Str(cache, "historyError"))
                    {
                        cache["historyError"] = upload.HistoryError;
                        persist = true;
                    }
                    bool omitted;
                    var body = UploadBody(snapshot, upload.ScannedAt.ToUnixTimeSeconds(), key, group, member,
                        Str(cache,"scanBinding") == null || retry ? null : expectedHash, out omitted);
                    if (body != null)
                    {
                        var hash = Str(body,"contentHash");
                        CheckLogin(active);
                        cache["lastUploadAttemptAt"] = DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture);
                        cache["uploadPending"]=true;
                        persist=true;
                        body["expectedHash"]=expectedHash;
                        LocalUsage.CheckLedgerUpload(logs,accountKey,upload.Evidence.LedgerRevision,false);
                        var sent = Request(url + "/snapshot", "PUT", token, body, null, localActivity);
                        if (Str(sent, "groupId") != group || Str(sent, "memberId") != member || Str(sent, "contentHash") != hash ||
                            Stamp(sent["updatedAt"]) == null) throw new InvalidDataException();
                        if (confirmJoin!=null) confirmJoin();
                        cache.Remove("uploadPending");
                        previousBlob=Str(body,"blob");
                        cache["scanBinding"] = B64(DigestBlob(Str(body,"blob") + "|" + Str(body,"paidBlob")));
                        cache.Remove("scanReceipt");
                        if (proofs!=null && proofs!=Field(cfg,"retired"))
                        {
                            // Keep the original proof through any failed attempt.
                            CheckLogin(active);
                            if (proofs.Count==0) cfg.Remove("retired"); else cfg["retired"]=proofs;
                            SaveConfig(root,account,cfg);
                        }
                        cache["lastUploadHash"] = hash; cache["lastUploadAt"] = Stamp(sent["updatedAt"]);
                        persist = true;
                    }
                    awaitingWrite=false;
                    // Keep the current, acknowledged identity across uninstall.
                    // This also seeds existing installs on upgrade and refreshes
                    // a rotated proof after recovery with the same invitation.
                    if (Str(cfg,"role")=="member" && Str(cache,"handoffTag")!=Str(snapshot,"retireTag"))
                    {
                        var saved=new Map(proofs ?? new Map());
                        saved[member]=RetirementProof(cfg);
                        SaveHandoff(logs,account,cfg,saved);
                        var claim=ClaimPath(account,cfg);
                        if (File.Exists(claim)) File.Delete(claim);
                        cache["handoffTag"]=snapshot["retireTag"];
                        persist=true;
                    }
                    var rateHash=offer==null ? null : ContentHash(offer);
                    if (rateHash!=Str(cache,"sentRates"))
                    {
                        if (rateHash==null) cache.Remove("sentRates"); else cache["sentRates"]=rateHash;
                        persist=true;
                    }
                    // The signed attachment describes exactly which prior days
                    // are missing. It can still acknowledge a complete token scan.
                    bool gaps=snapshot.ContainsKey("priorGaps");
                    if (omitted != object.Equals(Field(cache,"billingOmitted"), true) ||
                        gaps != object.Equals(Field(cache,"priorIncomplete"),true))
                    {
                        cache["priorIncomplete"] = gaps;
                        cache["billingOmitted"] = omitted;
                        persist = true;
                    }
                    if (upload.BucketHash != Str(cache, "lastBucketHash") || previousBlob!=Str(cache,"ownBlob")) persist = true;
                    if (Json.Serialize(Field(cache,"usageQuality"))!=Json.Serialize(upload.Quality)) persist=true;
                    cache["usageQuality"]=upload.Quality;
                    if (Str(cfg,"role")=="admin" && (upload.BucketHash!=Str(cache,"lastBucketHash") || !cache.ContainsKey("localGaps")))
                    {
                        cache["localGaps"]=LocalGapSnapshot(snapshot);
                        persist=true;
                    }
                    cache["lastBucketHash"] = upload.BucketHash;
                    cache["ownBlob"] = previousBlob;
                    if (Str(cache,"eventCheckpoint")!=upload.Checkpoint) persist=true;
                    cache["eventCheckpoint"]=upload.Checkpoint;
                    if (Str(cache,"eventChains")!=upload.Chains) persist=true;
                    cache["eventChains"]=upload.Chains;
                    cache["ownPhases"]=Str(snapshot,"phases");
                    if (upload.HeldScan!=Str(cache,"heldScan") || (upload.HeldSlots!=null && !cache.ContainsKey("heldSlots"))) persist=true;
                    if (upload.HeldDays.Length>0)
                    {
                        cache["heldDays"]=upload.HeldDays;
                        cache["heldSlots"]=upload.HeldSlots;
                        cache["heldScan"]=upload.HeldScan;
                        cache["heldFrom"]=upload.HeldFrom;
                    }
                    else { cache.Remove("heldDays"); cache.Remove("heldSlots"); cache.Remove("heldScan"); cache.Remove("heldFrom"); }
                    if (Str(cache,"eventEchoes")!=upload.Evidence.Echoes)
                    {
                        if (upload.Evidence.Echoes==null) cache.Remove("eventEchoes");
                        else cache["eventEchoes"]=upload.Evidence.Echoes;
                        persist=true;
                    }
                    if (Str(cache,"uploadedNickname")!=Str(cfg,"nickname")) persist=true;
                    cache["uploadedNickname"]=cfg["nickname"];
                    if (upload.HistoryError == null && !omitted)
                        cache["scanReceipt"] = ScanReceipt(key,group,member,Str(cache,"scanBinding"),upload.ScannedAt.ToUnixTimeSeconds());
                    cache["lastScannedAt"] = upload.ScannedAt.ToString("o", CultureInfo.InvariantCulture);
                }
                CheckLogin(active);
                var pulled = preflight ?? Request(url + "/snapshots", "GET", token, null, Str(cache, "etag"), localActivity, out presenceHeader,
                    Str(cache,"lastUploadHash")==null ? receipt : Str(cache,"scanReceipt"),Str(cache,"lastUploadHash")==null ? joinBlob : null,
                    SyncStatus(cache,unavailable ? detail : upload==null && incomplete ? Str(cache,"syncDetail") : null));
                var receivedAt = DateTimeOffset.UtcNow;
                if (pulled != null)
                {
                    var peers = new List<Map>();
                    var slots=SnapshotRows(pulled,group);
                    cache["conditionalWrites"]=object.Equals(Field(pulled,"conditionalWrites"),true);
                    var pending=PendingTags(pulled,slots);
                    if (Str(cfg,"role")=="member") CheckCurrentSlot(slots,member,key,group,pending);
                    if (confirmJoin!=null)
                    {
                        if (pending.ContainsKey(member) && Str(pending,member)!=RetirementTag(member,PendingProof(cfg)))
                            throw new SyncError("SYNC_AUTH_FAILED");
                        confirmJoin();
                    }
                    foreach (var row in slots.Values)
                    {
                        var id = Str(row, "memberId");
                        if (id == member)
                        {
                            // A restored installation can still hold the same invite.
                            // Never acknowledge its newer data using our stale scan.
                            if (Str(row,"contentHash")!=Str(cache,"lastUploadHash"))
                            {
                                cache["uploadPending"]=true;
                                cache.Remove("scanReceipt");
                                if (!unavailable) detail="CONFLICT";
                                unavailable=true;
                            }
                            continue;
                        }
                        var peer=OpenSnapshot(row,key,group,account);
                        var previous = Peers(cache).FirstOrDefault(p=>Str(p,"memberId")==id);
                        RetainPaid(peer,previous);
                        peer["scanBinding"] = B64(DigestBlob(Str(row,"blob") + "|" + Str(row,"paidBlob")));
                        peer["relayUpdatedAt"] = Stamp(row["updatedAt"]);
                        if (Str(previous,"scanBinding") == Str(peer,"scanBinding") && previous.ContainsKey("scanClaim"))
                        {
                            peer["scannedThrough"] = previous["scannedThrough"];
                            peer["scanClaim"] = previous["scanClaim"];
                        }
                        peers.Add(peer);
                    }
                    var removed = new HashSet<string>(Peers(cache).Select(p => Str(p, "memberId")).Where(id => !slots.ContainsKey(id)));
                    cache["roster"] = ArrayField(cache, "roster").Cast<Map>().Where(m => !removed.Contains(Str(m, "memberId"))).ToArray();
                    CollapseRejoins(cache,cfg,peers,pending);
                    ReplacePeers(root,account,cache,peers.ToArray(),receivedAt);
                    cache["ownerMemberId"]=Str(pulled,"ownerMemberId");
                    cache["etag"] = pulled["etag"];
                    ApplyPresenceFromBody(cache, pulled, receivedAt);
                    persist = true;
                }
                else
                {
                    ApplyPresenceFromHeader(cache, presenceHeader, receivedAt);
                }
                ApplyScans(cache,key,group,receivedAt);
                if (unavailable) throw new SyncError("LOCAL_USAGE_UNAVAILABLE",detail);
                if (upload!=null && upload.Evidence.LedgerRevision!=0 &&
                    !cache.ContainsKey("uploadPending") && Str(cache,"eventCheckpoint")==upload.Checkpoint)
                {
                    CheckLogin(active);
                    LocalUsage.CheckLedgerUpload(logs,accountKey,upload.Evidence.LedgerRevision,true,upload.HeldSlots);
                }
                cache["lastSyncAt"] = receivedAt.ToString("o", CultureInfo.InvariantCulture);
                if (upload!=null) incomplete=false;
                var outstanding=incomplete ? "LOCAL_USAGE_UNAVAILABLE" : cache.ContainsKey("uploadPending") ? "UPLOAD_PENDING" : null;
                if (Str(cache,"lastError")!=outstanding) { cache["lastError"]=outstanding; persist=true; }
            }
            catch (Exception e)
            {
                var code = ErrorCode(e);
                // Member preflight can fail before the PUT itself starts.
                if (awaitingWrite && !cache.ContainsKey("uploadPending") &&
                    (code=="SYNC_NETWORK_ERROR" || code=="REQUEST_TIMEOUT"))
                {
                    cache["uploadPending"]=true;
                    persist=true;
                }
                if (code=="LOCAL_USAGE_UNAVAILABLE") incomplete=true;
                var detail=(e is SyncError ? ((SyncError)e).Detail : null) ?? (code=="SYNC_AUTH_FAILED" ? "AUTH" :
                    code=="REQUEST_TIMEOUT" ? "TIMEOUT" : e is WebException || e is SyncError && code=="SYNC_NETWORK_ERROR" ? "NETWORK" : "OTHER");
                if (!incomplete || code=="LOCAL_USAGE_UNAVAILABLE" || Str(cache,"syncDetail")==null)
                {
                    if (Str(cache,"syncDetail")!=detail) persist=true;
                    cache["syncDetail"]=detail;
                }
                if (Str(cache, "lastError") != code) persist = true;
                cache["lastError"] = code;
                if (code == "SYNC_AUTH_FAILED")
                {
                    ReplacePeers(root,account,cache,new Map[0],DateTimeOffset.UtcNow);
                    cache.Remove("peers"); cache.Remove("roster"); cache.Remove("etag");
                    cache.Remove("presence"); cache.Remove("presenceReceivedAt"); cache.Remove("presenceSkewSeconds");
                }
                throw;
            }
            finally
            {
                // A transport failure can temporarily mask an incomplete scan.
                // Only a successful full scan can release the calibration block.
                if (Str(cache,"lastError")==null && cache.Remove("syncDetail")) persist=true;
                if (incomplete!=cache.ContainsKey("localIncomplete"))
                {
                    if (incomplete) cache["localIncomplete"]=true; else cache.Remove("localIncomplete");
                    persist=true;
                }
                // Presence and timing changes on 304 only need to live for this process.
                if (persist) SaveCache(path, cache);
                else lock (StoreGate) Caches[path] = new Map(cache);
                if (heldPath!=null && Str(cache,"ownBlob")!=null && File.Exists(heldPath)) File.Delete(heldPath);
            }
        }
        private static void RecordIdleReadFailure(string path, Map cache)
        {
            if (Str(cache,"syncDetail")=="READ" && cache.ContainsKey("localIncomplete") && Str(cache,"lastError")=="LOCAL_USAGE_UNAVAILABLE") return;
            cache["localIncomplete"]=true;
            cache["syncDetail"]="READ";
            cache["lastError"]="LOCAL_USAGE_UNAVAILABLE";
            SaveCache(path,cache);
        }
        public static bool FlushBeforeIdle(string root, string logs, string key, DateTimeOffset last, Func<bool> active, bool online, Action scheduleCheck = null, bool scanComplete = true)
        {
            if (String.IsNullOrEmpty(key) || !active()) return false;
            var account = AccountHash(key);
            var path = CachePath(root, account);
            lock (Operation(path))
            {
                var cfg = Config(root, account);
                if (cfg == null || !active() || !object.Equals(cfg["enabled"], true) || SyncIntervalMinutes(cfg) <= 0) return false;
                var cache = Cache(path, cfg);
                if (Str(cache, "lastError") == "SYNC_AUTH_FAILED") return false;
                if (scheduleCheck != null) scheduleCheck();
                if (!scanComplete)
                {
                    RecordIdleReadFailure(path,cache);
                    return true;
                }
                DateTimeOffset scanned;
                Upload upload = null;
                var changedRates=RatesPending(root,account,key,cfg,cache);
                if (!changedRates && DateTimeOffset.TryParseExact(Str(cache, "lastScannedAt") ?? Str(cache, "lastUploadAt"), "o",
                    CultureInfo.InvariantCulture, DateTimeStyles.None, out scanned))
                {
                    if (last <= scanned)
                    {
                        // Old events can arrive late or be recovered by a parser upgrade.
                        try { upload = ScanUpload(root,logs,key,DateTimeOffset.UtcNow,cache,null); }
                        catch (IOException error)
                        {
                            LogStartup("usage-sync-idle-read-failed", 0, error);
                            if (active()) RecordIdleReadFailure(path,cache);
                            return true;
                        }
                        bool unchanged=cache.ContainsKey("heldScan")
                            ? cache.ContainsKey("heldSlots") && Count(cache["heldFrom"])>upload.ScannedAt.AddDays(-90).ToUnixTimeSeconds() && upload.ScanFingerprint()==Str(cache,"heldScan")
                            : upload.BucketHash==Str(cache,"lastBucketHash") && upload.Checkpoint==Str(cache,"eventCheckpoint");
                        if (unchanged && !cache.ContainsKey("localIncomplete") && !cache.ContainsKey("uploadPending") && Str(cache,"scanBinding") != null && upload.Evidence.Echoes==Str(cache,"eventEchoes") && Str(cache, "lastError") != "LOCAL_USAGE_UNAVAILABLE" &&
                            upload.HistoryError == null && Str(cache, "historyError") == null)
                        {
                            if (!object.Equals(Field(cache,"billingOmitted"),true))
                            {
                                cache["scanReceipt"] = ScanReceipt(Un64(Secret(cfg,"groupKey")), Str(cfg,"groupId"),
                                    Str(cfg,"memberId"), Str(cache,"scanBinding"), upload.ScannedAt.ToUnixTimeSeconds());
                                cache["lastScannedAt"] = upload.ScannedAt.ToString("o",CultureInfo.InvariantCulture);
                                if (Str(cfg,"role")=="admin" && !cache.ContainsKey("localGaps") && upload.BucketHash==Str(cache,"lastBucketHash"))
                                    cache["localGaps"]=LocalGapSnapshot(upload.Snapshot);
                                lock (StoreGate) Caches[path] = new Map(cache);
                            }
                            return false;
                        }
                    }
                }
                // A legacy upload without a timestamp gives no basis for replaying
                // old activity. A new member still needs its first (possibly empty) snapshot.
                else if (!changedRates && Str(cache,"lastUploadHash") != null && last < DateTimeOffset.UtcNow.AddDays(-1)) return false;
                if (!online)
                {
                    if (!cache.ContainsKey("uploadPending") && active())
                    {
                        cache["uploadPending"]=true;
                        if (Str(cache,"lastError")==null) cache["lastError"]="UPLOAD_PENDING";
                        SaveCache(path,cache);
                    }
                    return true;
                }
                try
                {
                    Sync(root, logs, key, account, path, cfg, cache, true, active, upload: Compute==null ? upload : null);
                    return false;
                }
                catch (SyncError e)
                {
                    LogStartup("usage-sync-idle-failed", 0, e);
                    return e.Code == "SYNC_NETWORK_ERROR" || e.Code == "REQUEST_TIMEOUT" || e.Code == "LOCAL_USAGE_UNAVAILABLE";
                }
            }
        }
        private sealed class NoopDisposable : IDisposable
        {
            public static readonly NoopDisposable Instance = new NoopDisposable();
            public void Dispose() { }
        }
        private sealed class SyncScheduler : IDisposable
        {
            private readonly string root, logs, key, account, path;
            private readonly Func<bool> active;
            private readonly int initialGraceMs;
            private readonly bool idle;
            private readonly int? testIntervalMs;
            private readonly object gate = new object();
            private readonly Timer timer;
            private readonly Action reschedule;
            private volatile bool disposed;
            private int networkFailures;
            private bool waking;
            // A large snapshot temporarily holds the old and new JSON buffers.
            // Only trim after the operation drops both, outside the sync lock.
            // The worker host normally retains only the relay cache, not the full index.
            private long trimAt = (Compute==null ? 192L : 40L) * 1024 * 1024;
            private void TrimSnapshotBuffers(bool largeTransfer)
            {
                if (!largeTransfer && GC.GetTotalMemory(false)<trimAt) return;
                System.Runtime.GCSettings.LargeObjectHeapCompactionMode =
                    System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;
                GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, true, true);
                // A legitimately large live index should not trigger collections on every heartbeat.
                trimAt=Compute==null ? Math.Max(192L*1024*1024,GC.GetTotalMemory(false)+64L*1024*1024)
                    : Math.Max(40L*1024*1024,GC.GetTotalMemory(false)+16L*1024*1024);
            }

            public SyncScheduler(string root, string logs, string key, string account, Func<bool> active, int initialGraceMs, int? testIntervalMs, bool idle, Action onEnabled)
            {
                this.root = root; this.logs = logs; this.key = key; this.account = account;
                this.path = CachePath(root, account);
                this.active = active;
                this.initialGraceMs = Math.Max(10, initialGraceMs);
                this.testIntervalMs = testIntervalMs;
                this.idle = idle;
                timer = new Timer(Tick, null, Timeout.Infinite, Timeout.Infinite);
                reschedule = () => Arm(false,onEnabled);
                lock (StoreGate) Schedulers[account] = reschedule;
                Arm(true);
            }

            private void Arm(bool initial, Action onEnabled = null)
            {
                lock (gate)
                {
                    if (disposed) return;
                    if (!active()) { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    Map cfg;
                    try { cfg = Config(root, account); }
                    catch { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    if (cfg == null || !object.Equals(cfg["enabled"], true)) { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    var minutes = SyncIntervalMinutes(cfg);
                    if (minutes <= 0) { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    Map cache;
                    try { cache = Cache(path, cfg); }
                    catch { timer.Change(testIntervalMs ?? 120000, Timeout.Infinite); return; }
                    if (Str(cache, "lastError") == "SYNC_AUTH_FAILED") { timer.Change(Timeout.Infinite, Timeout.Infinite); return; }
                    if (idle)
                    {
                        if (onEnabled != null) onEnabled();
                        var delay = initial ? initialGraceMs : (testIntervalMs ?? (networkFailures > 0 ? 600000 : 300000));
                        timer.Change(delay, Timeout.Infinite);
                        return;
                    }
                    var intervalMs = testIntervalMs ?? (minutes * 60 * 1000);
                    var now = DateTimeOffset.UtcNow;
                    var delayMs = initial ? Math.Min(initialGraceMs, intervalMs) : intervalMs;
                    try
                    {
                        DateTimeOffset last;
                        if (DateTimeOffset.TryParseExact(Str(cache, "lastAttemptAt"), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out last) && last <= now)
                        {
                            var remaining = intervalMs - (long)(now - last).TotalMilliseconds;
                            delayMs = remaining <= 0 ? (initial ? Math.Min(initialGraceMs, intervalMs) : (testIntervalMs ?? 1000))
                                : (int)Math.Min(int.MaxValue, remaining);
                        }
                        if (minutes > 2 && !testIntervalMs.HasValue)
                        {
                            var heartbeatMs = initial ? initialGraceMs : 1000;
                            if (DateTimeOffset.TryParseExact(Str(cache, "lastProbeAt"), "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out last) && last <= now)
                                heartbeatMs = (int)Math.Max(heartbeatMs, 120000 - (now - last).TotalMilliseconds);
                            delayMs = Math.Min(delayMs, heartbeatMs);
                        }
                        // A short session after sleep can finish before the next scheduled upload.
                        if (initial && Str(Field(Field(cache, "presence") as Map, Str(cfg, "memberId")) as Map, "activity") == "idle")
                        {
                            waking = true;
                            delayMs = Math.Min(delayMs, initialGraceMs);
                        }
                        if (!initial && Str(cache, "lastError") != null)
                            delayMs = Math.Max(delayMs, testIntervalMs ?? Math.Max(Math.Min(intervalMs, 300000),
                                Math.Min(900000, 120000 << Math.Max(0, networkFailures - 1))));
                    }
                    catch { delayMs = Math.Max(delayMs, testIntervalMs ?? (initial ? initialGraceMs : 120000)); }
                    timer.Change(Math.Max(10, delayMs), Timeout.Infinite);
                }
            }

            private void Tick(object state)
            {
                lock (gate) { if (disposed || !active()) return; }
                if (idle)
                {
                    try
                    {
                        if (!System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()) return;
                        lock (Operation(path))
                        {
                            var cfg = Config(root, account);
                            if (disposed || !active() || cfg == null || !object.Equals(cfg["enabled"], true) || SyncIntervalMinutes(cfg) <= 0) return;
                            var saved=Cache(path,cfg);
                            var publish=RatesPending(root,account,key,cfg,saved);
                            Sync(root, logs, key, account, path, cfg, saved, publish, active, idle: !publish);
                            networkFailures = 0;
                        }
                    }
                    catch (Exception error)
                    {
                        if (networkFailures++ == 0) LogStartup("usage-idle-heartbeat-failed", 0, error);
                    }
                    finally { Arm(false); }
                    return;
                }
                var finished = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                lock (StoreGate)
                {
                    if (!Background.ContainsKey(path)) Background.Add(path, finished.Task);
                    else finished = null;
                }
                if (finished == null) { Arm(false); return; }
                bool largeTransfer=false;
                try
                {
                    lock (Operation(path))
                    {
                        var current = Config(root, account);
                        if (!disposed && current != null && active() && object.Equals(current["enabled"], true) && SyncIntervalMinutes(current) > 0)
                        {
                            var announce = waking;
                            waking = false;
                            var cached=Cache(path,current);
                            var before=Str(cached,"lastScannedAt");
                            Sync(root, logs, key, account, path, current, cached, false, active, scheduled: true, waking: announce);
                            largeTransfer=Compute!=null && before!=Str(cached,"lastScannedAt") &&
                                (Str(cached,"eventCheckpoint")??"").Length>=1024*1024;
                            networkFailures = 0;
                        }
                    }
                }
                catch (Exception e)
                {
                    var code = ErrorCode(e);
                    if (code == "SYNC_NETWORK_ERROR" || code == "REQUEST_TIMEOUT")
                        networkFailures = Math.Min(4, networkFailures + 1);
                    LogStartup("usage-sync-scheduled-failed", 0, e);
                }
                finally
                {
                    lock (StoreGate) Background.Remove(path);
                    finished.SetResult(true);
                    Arm(false);
                    TrimSnapshotBuffers(largeTransfer);
                }
            }

            public void Dispose()
            {
                lock (StoreGate)
                {
                    Action current;
                    if (Schedulers.TryGetValue(account, out current) && ReferenceEquals(current, reschedule))
                        Schedulers.Remove(account);
                }
                lock (gate)
                {
                    if (disposed) return;
                    disposed = true;
                    timer.Dispose();
                }
            }
        }
        public static IDisposable StartScheduler(string root, string logs, string key, Func<bool> active, int initialGraceMs = 15000, int? testIntervalMs = null, bool idle = false, Action onEnabled = null)
        {
            if (String.IsNullOrWhiteSpace(key)) return NoopDisposable.Instance;
            return new SyncScheduler(root, logs, key, AccountHash(key), active, initialGraceMs, testIntervalMs, idle, onEnabled);
        }
        private static Task TriggerBackgroundSync(string root, string logs, string key, string account, string path, Map cfg, Map cache, Func<bool> active)
        {
            lock (StoreGate)
            {
                Task pending;
                if (Background.TryGetValue(path, out pending)) return pending;
                if (Str(cache, "lastError") == "SYNC_AUTH_FAILED" || !Due(cache, "lastAttemptAt", DateTimeOffset.UtcNow, 60)) return null;
                pending = Task.Run(() => {
                    try
                    {
                        lock (Operation(path))
                        {
                            var current = Config(root, account);
                            if (current != null && active() && object.Equals(current["enabled"], true) && Str(current,"memberId") == Str(cfg,"memberId"))
                                Sync(root, logs, key, account, path, current, Cache(path, current), false, active);
                        }
                    }
                    catch (Exception e) { LogStartup("usage-sync-failed", 0, e); }
                    finally { lock (StoreGate) Background.Remove(path); }
                });
                Background.Add(path, pending);
                return pending;
            }
        }
        public static void RefreshMembersCache(string root, string logs, string key, Func<bool> active)
        {
            if (!System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable()) return;
            try
            {
                var account = AccountHash(key);
                var cfg = Config(root, account);
                if (cfg == null || !object.Equals(cfg["enabled"], true)) return;
                var path = CachePath(root, account);
                lock (Operation(path))
                {
                    cfg = Config(root, account);
                    if (cfg == null || !object.Equals(cfg["enabled"], true) || !active()) return;
                    var cache = Cache(path, cfg);
                    try { Sync(root, logs, key, account, path, cfg, cache, false, active, membersOnly: true); }
                    catch (Exception e) { LogStartup("usage-members-pull-failed", 0, e); }
                }
            }
            catch (Exception e) { LogStartup("usage-members-cache-failed", 0, e); }
        }
        public static Task AttachInterval(string root, string logs, string key, Map interval, DateTimeOffset start, DateTimeOffset end, Func<bool> active, bool refresh = true, bool membersOnly = false, LocalUsage.Billing billing = null, PeerView view = null)
        {
            Task pending = null;
            try
            {
                var account = AccountHash(key);
                if (refresh && membersOnly)
                {
                    RefreshMembersCache(root, logs, key, active);
                    if (!active()) return null;
                    view = null;
                }
                if (view != null && view.Error != null)
                {
                    interval["group"] = new Map { { "enabled", true }, { "lastError", view.Error } };
                    return null;
                }
                var cfg = view == null ? Config(root, account) : view.ConfigData;
                if (cfg == null || !object.Equals(cfg["enabled"], true)) return null;
                var path = CachePath(root, account);
                var cache = view == null ? Cache(path, cfg) : view.CacheData;
                if (refresh && !membersOnly) pending = TriggerBackgroundSync(root, logs, key, account, path, cfg, cache, active);
                interval["group"] = BuildGroupPayload(cfg, cache, (Map)interval["local"], start, end, logs, key, billing);
                if (membersOnly) return pending;
                var local = (Map)interval["account"];
                if (Str(local,"status") == "partial" || Str(local,"status") == "insufficient_history" || Str(local,"status") == "reset")
                {
                    var points = Peers(cache).SelectMany(p => ArrayField(p,"accountSamples")).Cast<object[]>().ToArray();
                    if (points.Length == 0) return pending;
                    var merged = RecentUsage.Read(root, key, start, end, points);
                    if (merged["usedPercent"] != null && (local["usedPercent"] == null ||
                        (double)merged["coveredSeconds"] > (double)local["coveredSeconds"] || (bool)merged["fullWindow"] && !(bool)local["fullWindow"]))
                    { merged["mergedFromSync"] = true; interval["account"] = merged; }
                }
            }
            catch (Exception e) { interval["group"] = new Map { { "enabled", true }, { "lastError", ErrorCode(e) } }; }
            return pending;
        }
        private sealed class Totals
        {
            private sealed class ModelTotals
            {
                public readonly long[] Total = new long[] { 0, 0, 0, 1, 0 };
                public long[][] ByTier;
                public LocalUsage.PromoUltrafast Promo;
                public void Add(long input, long cached, long written, bool known, long output, int tier)
                {
                    Total[0] += input; Total[1] += cached; Total[2] += written; Total[3] &= known ? 1 : 0; Total[4] += output;
                    if (ByTier == null) ByTier = new long[4][];
                    var bucket = ByTier[tier];
                    if (bucket == null) ByTier[tier] = bucket = new long[] { 0, 0, 0, 1, 0 };
                    bucket[0] += input; bucket[1] += cached; bucket[2] += written; bucket[3] &= known ? 1 : 0; bucket[4] += output;
                }
            }
            private readonly SortedDictionary<string, ModelTotals> models = new SortedDictionary<string, ModelTotals>(StringComparer.Ordinal);
            private long events;
            private long total;
            private bool partial;
            private static string TierName(int tier) { return tier == 0 ? "default" : tier == 1 ? "fast" : tier == 2 ? "ultrafast" : "unknown"; }
            private static int TierCode(string tier) { return tier == "default" ? 0 : tier == "fast" ? 1 : tier == "ultrafast" ? 2 : 3; }
            private static Map CountsMap(long[] v)
            {
                return new Map { { "inputTokens", v[0] }, { "cachedInputTokens", v[1] }, { "cacheWriteInputTokens", v[2] },
                    { "cacheWriteKnown", v[3] == 1 }, { "outputTokens", v[4] }, { "totalTokens", v[0] + v[4] } };
            }
            public void AddModel(string model, long input, long cached, long written, bool known, long output, int tier, long? bucketTicks = null)
            {
                ModelTotals row;
                if (!models.TryGetValue(model, out row)) models[model] = row = new ModelTotals();
                row.Add(input, cached, written, known, output, tier);
                if (tier == 2 && bucketTicks < LocalUsage.PromoUltrafast.EndTicks)
                    row.Promo.Add(input, cached, output);
                total += input + output;
                if (total > MaxCount) throw new InvalidDataException();
            }
            public void AddModelRow(Map row)
            {
                var model = Str(row, "model");
                var tiers = Field(row, "tiers") as Map;
                if (tiers != null && tiers.Count > 0)
                {
                    foreach (var pair in tiers)
                    {
                        var sub = pair.Value as Map;
                        if (sub == null) continue;
                        AddModel(model, Count(sub["inputTokens"]), Count(sub["cachedInputTokens"]), Count(sub["cacheWriteInputTokens"]),
                            (bool)sub["cacheWriteKnown"], Count(sub["outputTokens"]), TierCode(pair.Key));
                    }
                    var promo = Field(row, "promoUltrafast") as Map;
                    if (promo != null) models[model].Promo.Add(Count(promo["inputTokens"]), Count(promo["cachedInputTokens"]), Count(promo["outputTokens"]));
                    return;
                }
                AddModel(model, Count(row["inputTokens"]), Count(row["cachedInputTokens"]), Count(row["cacheWriteInputTokens"]),
                    (bool)row["cacheWriteKnown"], Count(row["outputTokens"]), 0);
            }
            public void AddEvents(long value, bool incomplete)
            {
                events += value; partial |= incomplete;
                if (events > MaxCount) throw new InvalidDataException();
            }
            public Map Payload()
            {
                var list = new List<Map>();
                foreach (var m in models)
                {
                    var item = CountsMap(m.Value.Total);
                    item["model"] = m.Key;
                    if (m.Value.ByTier != null && (m.Value.ByTier[1] != null || m.Value.ByTier[2] != null || m.Value.ByTier[3] != null))
                    {
                        var tiers = new Map();
                        for (int t = 0; t < m.Value.ByTier.Length; t++)
                            if (m.Value.ByTier[t] != null) tiers[TierName(t)] = CountsMap(m.Value.ByTier[t]);
                        item["tiers"] = tiers;
                        if (m.Value.ByTier[2] != null) m.Value.Promo.Attach(item, m.Key);
                    }
                    list.Add(item);
                }
                return new Map { { "models", list.ToArray() }, { "eventCount", events }, { "partial", partial } };
            }
        }
        private static bool IsStale(string stamp, DateTimeOffset end, DateTimeOffset now, int minutes = 10)
        {
            DateTimeOffset at;
            return end <= now && (!DateTimeOffset.TryParseExact(stamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out at) ||
                at < end.AddMinutes(-minutes));
        }
        internal static Map BuildGroupPayload(Map cfg, Map cache, Map local, DateTimeOffset start, DateTimeOffset end, string logs = null, string accountKey = null, LocalUsage.Billing billing = null)
        {
            var now = DateTimeOffset.UtcNow;
            var fresh = PresenceFresh(cfg, cache, now);
            var localActive = fresh && LocalUsage.IsRecentlyActive(logs, now, accountKey);
            var self = Member(Str(cfg,"memberId"), Str(cfg,"nickname"), true, Field(cache,"lastUploadAt"));
            self["usageThrough"] = Field(cache,"lastScannedAt");
            AttachPresence(self, cache, true, localActive, now, fresh);
            self["stale"] = false;
            foreach (var key in new[] { "models","eventCount","partial" }) self[key] = local[key];
            if (cache.ContainsKey("localIncomplete") || cache.ContainsKey("uploadPending") || Str(cache,"lastError")=="LOCAL_USAGE_UNAVAILABLE") self["partial"]=true;
            if (end>start && MissingUsage(CalibrationGaps(cache),start.UtcTicks-1,end.UtcTicks-1)) self["partial"]=true;
            if (billing != null) self["billing"] = new Map { { "included", billing.Summary["included"] },
                { "currentPlan", billing.PlanReferenceStart>0 && billing.FirstIncluded>=billing.PlanReferenceStart && billing.FirstIncluded<=end.UtcTicks },
                { "credits", billing.Summary["credits"] }, { "unknown", billing.Summary["unknown"] } };
            if (billing!=null && billing.Summary.ContainsKey("planSlices"))
                ((Map)self["billing"])["planSlices"]=billing.Summary["planSlices"];
            var members = new List<Map> { self };
            const long bucketTicks = 300 * TimeSpan.TicksPerSecond;
            foreach (var peer in Peers(cache))
            {
                var id = Str(peer,"memberId");
                var stats = new Totals();
                var split = billing == null ? null : new[] { new Totals(), new Totals(), new Totals() };
                var slices = billing==null || billing.PlanWindows.Count==0 ? null : new Totals[billing.PlanWindows.Count];
                var scoped = AccountScopedSnapshot(peer);
                var partial = !scoped || start.ToUnixTimeSeconds() < Count(peer["updatedAt"]) - 90 * 86400L;
                var names = ArrayField(peer,"models");
                var phases = Str(peer,"phases");
                var clockFrom = Count(Field(peer,"clockFrom") ?? 0);
                var buckets = ArrayField(peer,"buckets");
                // A sender split one bucket by event. Do not use coarse evidence
                // to fill just the unresolved part of that split.
                HashSet<long> classified = null;
                if (billing != null && phases != null && phases.IndexOf('2') >= 0)
                    for (int i = 0; i < phases.Length; i++)
                        if (phases[i] != '2')
                        {
                            if (classified == null) classified = new HashSet<long>();
                            classified.Add(Count(((object[])buckets[i])[0]));
                        }
                int index = -1;
                long boundaryExcluded = 0, boundaryIncluded = 0, firstIncluded = Int64.MaxValue;
                // Legacy peers may have uploaded mixed-account totals. Their member identity and official samples remain usable.
                if (scoped) foreach (object[] row in buckets)
                {
                    index++;
                    var seconds = Count(row[0]);
                    var ticks = Epoch.UtcTicks + seconds * TimeSpan.TicksPerSecond;
                    if (ticks + bucketTicks <= start.UtcTicks || ticks >= end.UtcTicks) continue;
                    // Assign a bucket only to the interval containing its start. Both
                    // sides of a cut are approximate, including the side that omits it.
                    if (ticks < start.UtcTicks) { partial = true; boundaryExcluded += Count(row[2]) + Count(row[6]); continue; }
                    bool crosses = ticks + bucketTicks > end.UtcTicks;
                    if (crosses) { partial = true; boundaryIncluded += Count(row[2]) + Count(row[6]); }
                    var tier = row.Length >= 9 ? (int)Count(row[8]) : 0;
                    var model = (string)names[Count(row[1])];
                    var input = Count(row[2]); var cached = Count(row[3]); var written = Count(row[4]);
                    var writeKnown = Count(row[5]) == 1; var output = Count(row[6]);
                    stats.AddModel(model, input, cached, written, writeKnown, output, tier, ticks);
                    if (billing != null)
                    {
                        int phase=billing.BucketPhase(ticks,crosses,seconds<clockFrom,
                            phases==null ? -1 : phases[index]-'0',classified!=null && classified.Contains(seconds));
                        // Sender phases cannot locate an event within a five-minute reset bucket.
                        if (phase==0 && model!="codex-auto-review") firstIncluded=Math.Min(firstIncluded,ticks);
                        split[phase].AddModel(model, input, cached, written, writeKnown, output, tier, ticks);
                        if (slices!=null && phase==0 && model!="codex-auto-review")
                        {
                            int i=billing.PlanWindow(ticks,bucketTicks);
                            if (i>=0)
                            {
                                if (slices[i]==null) slices[i]=new Totals();
                                slices[i].AddModel(model,input,cached,written,writeKnown,output,tier,ticks);
                            }
                        }
                    }
                    stats.AddEvents(Count(row[7]), false);
                }
                var gaps=new GapDays();
                AddPeerGaps(peer,gaps);
                if (end>start && MissingUsage(gaps,start.UtcTicks-1,end.UtcTicks-1)) partial=true;
                stats.AddEvents(0, partial);
                var item = stats.Payload();
                item["usageThrough"] = Epoch.AddSeconds(Coverage(peer)).ToString("o", CultureInfo.InvariantCulture);
                item["boundaryExcludedTokens"] = boundaryExcluded;
                item["boundaryIncludedTokens"] = boundaryIncluded;
                item["billingSource"] = phases != null ? "sender" : "bucket";
                if (billing != null) item["billing"] = new Map { { "included", split[0].Payload()["models"] },
                    { "currentPlan", billing.PlanReferenceStart>0 && firstIncluded>=billing.PlanReferenceStart && firstIncluded<=end.UtcTicks },
                    { "credits", split[1].Payload()["models"] }, { "unknown", split[2].Payload()["models"] } };
                if (slices!=null)
                    ((Map)item["billing"])["planSlices"]=slices.Select((slice,i)=>slice==null ? null : new Map {
                        {"models",slice.Payload()["models"]},{"reference",billing.PlanWindows[i].Item3}
                    }).Where(slice=>slice!=null).ToArray();
                item["memberId"] = id; item["nickname"] = peer["nickname"]; item["isLocal"] = false;
                item["updatedAt"] = peer["relayUpdatedAt"];
                AttachPresence(item, cache, false, localActive, now, fresh);
                // The idle scanner runs hourly. Only change the display tolerance,
                // never extend the coverage used by calibration.
                var verifiedScan = peer.ContainsKey("scanClaim") && peer.ContainsKey("scannedThrough");
                var verifiedIdle = verifiedScan && Str(item,"presence") == "online" &&
                    Str(Field(Field(cache,"presence") as Map,id) as Map,"activity") == "idle";
                item["stale"] = (Str(item,"syncError")!=null && end>Epoch.AddSeconds(Coverage(peer))) ||
                    (!verifiedScan && IsStale(Str(peer,"relayUpdatedAt"), end, now)) ||
                    IsStale(Str(item,"usageThrough"), end, now, verifiedIdle ? 70 : 10);
                members.Add(item);
            }
            foreach (var id in MissingMembers(cache,Str(cfg,"memberId")))
            {
                var m = ArrayField(cache,"roster").Cast<Map>().FirstOrDefault(row=>Str(row,"memberId")==id);
                var waiting = m == null ? Member(id,null,false,null) : new Map(m);
                waiting["stale"] = true;
                waiting["partial"] = true; waiting["eventCount"] = 0; waiting["models"] = new Map[0];
                AttachPresence(waiting, cache, false, localActive, now, fresh);
                members.Add(waiting);
            }
            var combined = new Totals();
            foreach (var m in members)
            {
                foreach (Map row in (IEnumerable<Map>)m["models"])
                    combined.AddModelRow(row);
                combined.AddEvents(Count(m["eventCount"]), (bool)m["partial"] || (bool)m["stale"]);
            }
            var totals = combined.Payload();
            totals["staleMembers"] = members.Count(m => (bool)m["stale"]);
            return new Map { { "enabled", true }, { "groupId", cfg["groupId"] }, { "selfMemberId", cfg["memberId"] },
                { "lastSyncAt", Field(cache,"lastSyncAt") }, { "lastError", Str(cache,"lastError") }, { "syncDetail", Str(cache,"syncDetail") },
                { "historyError", Str(cache,"historyError") }, { "billingOmitted", BillingIncomplete(cache) }, { "bucketSeconds", 300 },
                { "members", members }, { "combined", totals } };
        }
    }
}
