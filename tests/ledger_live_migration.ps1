#requires -Version 7.0
# Opt-in only. Compare the installed helper's last locally acknowledged snapshot
# to a private ledger. No HTTP client, scheduled task, desktop or update loop.
[CmdletBinding()]
param([switch]$Live)
$ErrorActionPreference='Stop'
if (!$Live) { throw 'Use -Live to compare this user''s actual Codex logs and local sync cache.' }
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$installed=Join-Path $env:LOCALAPPDATA 'CodexUsageCard/native-patch'
$logs=if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$stage=Join-Path ([IO.Path]::GetTempPath()) ('card-migration-'+[guid]::NewGuid().ToString('N'))
$probe=@'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using Map = System.Collections.Generic.Dictionary<string,object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class UsageSync
    {
        static HashSet<string> Stamps(string value)
        {
            if (value.Length%32!=0) throw new InvalidDataException("Invalid checkpoint");
            var result=new HashSet<string>();
            for (int i=0;i<value.Length;i+=32)
                if (!result.Add(value.Substring(i,32))) throw new InvalidDataException("Duplicate receipt");
            return result;
        }
        static long Ticks(string stamp) { return BitConverter.ToInt64(Convert.FromBase64String(stamp),16); }
        static long Slot(string stamp) { return new DateTimeOffset(Ticks(stamp),TimeSpan.Zero).ToUnixTimeSeconds()/300*300; }
        static IEnumerable<string> Rows(Map snap,Func<long,bool> match)
        {
            var names=((System.Collections.IEnumerable)snap["models"]).Cast<string>().ToArray();
            foreach(var row in (System.Collections.IEnumerable)snap["buckets"])
            {
                var fields=row as long[] ?? ((object[])row).Select(Count).ToArray();
                if (match(fields[0])) yield return fields[0]+"/"+names[fields[1]]+"/"+String.Join("/",fields.Skip(2));
            }
        }
        static void CheckDay(string logs,string key,DateTimeOffset now,DateTime day,HashSet<string> fresh)
        {
            var date=day.ToString("yyyy-MM-dd",CultureInfo.InvariantCulture);
            var result=LocalUsage.Read(logs,date,date,now,accountKey:key);
            var start=new DateTimeOffset(day).UtcTicks;
            var end=new DateTimeOffset(day.AddDays(1)).UtcTicks;
            var count=fresh.Count(s=>Ticks(s)>=start && Ticks(s)<end);
            long tokens=((List<Map>)result["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]));
            Console.WriteLine("localDay={0} panel={1} proofs={2} tokens={3}",date,result["eventCount"],count,tokens);
            if (Convert.ToInt32(result["eventCount"])!=count) throw new InvalidDataException("Local day differs from receipts");
        }
        public static bool Compare(string installed,string logs)
        {
            var root=AppDomain.CurrentDomain.BaseDirectory;
            LocalUsage.UseLedger=true;
            LocalUsage.ReadOnlyIndex=true;
            var now=DateTimeOffset.UtcNow;
            // Freeze the prior upload in memory before rebuilding. The installed
            // helper can continue synchronizing while the test reads the logs.
            var baselines=new Dictionary<string,Tuple<Map,Map>>();
            foreach (var file in Directory.GetFiles(Path.Combine(installed,"sync-cache"),"*.json"))
            {
                var account=Path.GetFileNameWithoutExtension(file);
                if (account.Length!=43 || !Directory.Exists(Path.Combine(root,"account-usage-history",account))) continue;
                var cfg=Config(installed,account);
                if (cfg==null || !object.Equals(Field(cfg,"enabled"),true)) continue;
                var cache=Cache(file,cfg);
                if (Str(cache,"eventCheckpoint")==null || Str(cache,"ownBlob")==null) continue;
                if (cache.ContainsKey("uploadPending")) throw new InvalidDataException("Unacknowledged local upload");
                baselines.Add(account,Tuple.Create(cfg,cache));
            }
            if (baselines.Count==0) throw new InvalidDataException("No local synchronized accounts");
            if (!LocalUsage.Prewarm(logs)) throw new IOException("Incomplete ledger scan");
            var meta=LocalUsage.LedgerSummary(logs);
            Console.WriteLine("ledger at={0:o} rev={1} sources={2} events={3} tokens={4}",now,meta["Revision"],meta["Sources"],meta["Events"],meta["Tokens"]);
            int groups=0;
            bool ready=true;
            foreach (var entry in baselines)
            {
                var account=entry.Key;
                var key=account.Replace('-','+').Replace('_','/')+"=";
                var cache=entry.Value.Item2;
                var cfg=entry.Value.Item1;
                var before=Decrypt(Str(cache,"ownBlob"),Un64(Secret(cfg,"groupKey")),Str(cfg,"groupId"),Str(cfg,"memberId"),account);
                var prior=Stamps(Str(cache,"eventCheckpoint"));
                var upload=new Upload(root,logs,key,now);
                if (upload.HistoryError!=null) throw new InvalidDataException("History unavailable");
                var fresh=Stamps(upload.Checkpoint);
                var freshSnapshot=new Map(upload.Snapshot);
                var today=new DateTimeOffset(now.LocalDateTime.Date);
                CheckDay(logs,key,now,now.LocalDateTime.Date.AddDays(-1),fresh);
                CheckDay(logs,key,now,now.LocalDateTime.Date,fresh);
                var from=now.AddDays(-7);
                var charges=LocalUsage.CalibrationRows(logs,key,from,now,new LocalUsage.Billing(),new GapDays());
                var week=LocalUsage.Read(logs,from.LocalDateTime.ToString("yyyy-MM-dd"),now.LocalDateTime.ToString("yyyy-MM-dd"),
                    now,from.ToString("o"),now.ToString("o"),accountKey:key);
                var range=(Map)((Map)week["interval"])["local"];
                var models=(List<Map>)range["models"];
                if (charges.Sum(c=>c.Tokens)!=models.Where(m=>Str(m,"model")!="codex-auto-review").Sum(m=>Convert.ToInt64(m["totalTokens"])))
                    throw new InvalidDataException("Calibration input differs from the selected week");
                Console.WriteLine("group={0} syncedAt={1} prior={2} confirmed={3} oldOnly={4} newOnly={5} charges7d={6} tokens7d={7}",
                    ++groups,Str(cache,"lastUploadAt"),prior.Count,fresh.Count,prior.Except(fresh).Count(),fresh.Except(prior).Count(),charges.Count,charges.Sum(c=>c.Tokens));
                Console.WriteLine("priorToday={0} confirmedToday={1} previousRows={2} freshRows={3}",
                    prior.Count(s=>Slot(s)>=today.ToUnixTimeSeconds()),fresh.Count(s=>Slot(s)>=today.ToUnixTimeSeconds()),Rows(before,_=>true).Count(),Rows(freshSnapshot,_=>true).Count());
                // The installed process keeps advancing. Compare only through its
                // last receipt, never against a possibly different server clock.
                if (prior.Count>0)
                {
                    var last=prior.Max(Ticks);
                    var first=last-TimeSpan.TicksPerHour;
                    var recent=new HashSet<string>(prior.Where(s=>Ticks(s)>first));
                    var observed=fresh.Where(s=>Ticks(s)>first && Ticks(s)<=last).ToArray();
                    Console.WriteLine("lastHour prior={0} matched={1} oldOnly={2} newOnly={3}",
                        recent.Count,recent.Intersect(observed).Count(),recent.Except(observed).Count(),observed.Except(recent).Count());
                }
                if (!upload.Reconcile(cache,Str(cache,"eventCheckpoint"),()=>before))
                {
                    Console.WriteLine("No replacement allowed with current evidence.");
                    ready=false;
                    continue;
                }
                var held=new HashSet<long>((upload.HeldSlots??new object[0]).Select(Count));
                var final=Stamps(upload.Checkpoint);
                prior.RemoveWhere(s=>Ticks(s)<now.AddDays(-90).UtcTicks);
                var retained=prior.Where(s=>held.Contains(Slot(s))).ToArray();
                var expected=new HashSet<string>(retained.Concat(fresh.Where(s=>!held.Contains(Slot(s)))));
                // Held intervals can now grow by individually verified events.
                // Derive their expected token delta from the original scan,
                // independently of the reconciler's bucket grouping.
                var mixed=new Dictionary<long,long[]>();
                var additions=new HashSet<string>(final.Except(expected));
                var proof=upload.Evidence;
                for (int i=0;additions.Count>0 && i<proof.Checkpoint.Length/32;i++)
                {
                    var stamp=proof.Checkpoint.Substring(i*32,32);
                    if (!additions.Remove(stamp)) continue;
                    long slot=Slot(stamp);
                    if (!held.Contains(slot)) throw new InvalidDataException("Unexpected receipt outside held slot");
                    long[] delta;
                    if (!mixed.TryGetValue(slot,out delta)) mixed[slot]=delta=new long[5];
                    var usage=proof.ConfirmedAt(i).Usage;
                    delta[0]+=usage.Input; delta[1]+=usage.Cached; delta[2]+=usage.Written; delta[3]+=usage.Output; delta[4]++;
                    expected.Add(stamp);
                }
                foreach (var stamp in retained)
                    if (mixed.ContainsKey(Slot(stamp)) && !fresh.Contains(stamp) && !proof.Pending.Contains(stamp))
                        throw new InvalidDataException("Added usage beside a missing receipt");
                foreach (var pair in mixed)
                {
                    var previous=ArrayField(before,"buckets").Cast<object[]>().Where(r=>Count(r[0])==pair.Key).ToArray();
                    var current=((List<long[]>)upload.Snapshot["buckets"]).Where(r=>r[0]==pair.Key).ToArray();
                    var changes=new[]{2,3,4,6,7}.Select(k=>current.Sum(r=>r[k])-previous.Sum(r=>Count(r[k])));
                    if (!changes.SequenceEqual(pair.Value)) throw new InvalidDataException("Incorrect held-slot delta");
                }
                var expectedRows=Rows(before,t=>held.Contains(t) && !mixed.ContainsKey(t)).Concat(Rows(freshSnapshot,t=>!held.Contains(t))).OrderBy(x=>x);
                var actualRows=Rows(upload.Snapshot,_=>true).OrderBy(x=>x).ToArray();
                bool rowsMatch=expectedRows.SequenceEqual(Rows(upload.Snapshot,t=>!mixed.ContainsKey(t)).OrderBy(x=>x));
                Console.WriteLine("held={0} days={1} retained={2} projected={3} lost={4} added={5} deferredNew={6} rows={7} rowsMatch={8} proofsMatch={9}",
                    held.Count,upload.HeldDays.Length,retained.Length,final.Count,prior.Except(final).Count(),final.Except(prior).Count(),
                    fresh.Except(prior).Except(final).Count(),actualRows.Length,rowsMatch,expected.SetEquals(final));
                if (prior.Except(final).Any() || !expected.SetEquals(final) || !rowsMatch) throw new InvalidDataException("Reconciled contents mismatch");
                // Use a disposable key for the in-memory wire round trip. No HTTP or relay writes.
                var tempKey=new byte[32];
                using(var rng=System.Security.Cryptography.RandomNumberGenerator.Create()) rng.GetBytes(tempKey);
                const string member="shadow-test";
                const string group="local-test";
                var snapshot=new Map(upload.Snapshot) {
                    {"format","codex-bar-sync"},{"v",TierAwareSnapshotVersion},{"accountHash",account},
                    {"memberId",member},{"nickname","probe"},{"bucketSeconds",300},{"retentionDays",90}
                };
                bool omitted;
                var packet=UploadBody(snapshot,now.ToUnixTimeSeconds(),tempKey,group,member,null,out omitted);
                packet["memberId"]=member;
                var restored=OpenSnapshot(packet,tempKey,group,account);
                if (omitted || !Rows(restored,_=>true).OrderBy(x=>x).SequenceEqual(actualRows) ||
                    Str(snapshot,"phases")!=Str(restored,"phases") ||
                    !ArrayField(restored,"gapSlots").Select(Count).SequenceEqual(Field(snapshot,"gapSlots") as long[] ?? new long[0]))
                    throw new InvalidDataException("Wire round trip changed usage or evidence");
                var retry=new Upload(root,logs,key,now);
                var saved=new Map { {"eventChains",upload.Chains},{"eventEchoes",upload.Evidence.Echoes},
                    {"ownPhases",Str(snapshot,"phases")},{"heldSlots",upload.HeldSlots},{"heldDays",upload.HeldDays} };
                if (!retry.Reconcile(saved,upload.Checkpoint,()=>restored) || retry.Checkpoint!=upload.Checkpoint ||
                    retry.BucketHash!=upload.BucketHash || retry.Chains!=upload.Chains)
                    throw new InvalidDataException("Second reconciliation changed the result");
                Console.WriteLine("wireOK=true retryOK=true");
            }
            LocalUsage.CloseLedgerQuery();
            return ready;
        }
    }
    public static bool CompareLive(string installed,string logs) { return UsageSync.Compare(installed,logs); }
}

internal static class LiveComparison
{
    public static int Main(string[] args)
    {
        try {
            return CodexNativeQuotaPatch.CompareLive(args[0],args[1]) ? 0 : 2;
        }
        catch (Exception e)
        {
            // Only these diagnostic codes are safe to print. Never echo paths,
            // account identifiers, configuration or decrypted snapshots.
            Console.Error.WriteLine(e.GetType().Name+" at "+e.TargetSite.Name);
            return 1;
        }
    }
}
'@
$null=New-Item -ItemType Directory -Path $stage
try {
    $source=Join-Path $stage 'check.cs'
    $exe=Join-Path $stage 'check.exe'
    [IO.File]::WriteAllText($source,$probe)
    $modules=(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '../native-patch/helper') -Filter '*.cs' -File).FullName
    $compiler=Resolve-RoslynCsc
    $refs='System.Management.dll','System.Net.Http.dll','System.Web.Extensions.dll','System.Security.dll','System.Runtime.Serialization.dll' |
        ForEach-Object { '/reference:'+$_ }
    & $compiler /nologo /codepage:65001 /optimize+ /main:LiveComparison "/out:$exe" $refs $modules $source
    if ($LASTEXITCODE) { throw 'Live probe compilation failed.' }
    Copy-Item -LiteralPath (Join-Path $installed 'account-usage-history') -Destination $stage -Recurse
    $old=Join-Path $installed 'local-usage-index.v1.bin'
    if (Test-Path -LiteralPath $old) { Copy-Item -LiteralPath $old -Destination $stage }
    & $exe $installed $logs
    if ($LASTEXITCODE -eq 2) { throw 'Old snapshot protected. Retry after the next official sample.' }
    if ($LASTEXITCODE) { throw 'Offline migration failed.' }
} finally {
    $path=[IO.Path]::GetFullPath($stage)
    if ([IO.Path]::GetDirectoryName($path) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($path) -match '^card-migration-[a-f0-9]{32}$') {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
