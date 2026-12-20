# Offline replay. First run with -Freeze before editing the helper. Subsequent
# runs compare against that immutable input, without contacting a relay.
[CmdletBinding()]
param(
    [switch]$Freeze,
    [switch]$Legacy,
    [switch]$MeasureQueries,
    [switch]$MeasureAppends,
    [string]$LogRoot = $(if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }),
    [string]$Fixture = 'ledger-replay',
    [DateTimeOffset]$From,
    [DateTimeOffset]$Until
)
$ErrorActionPreference = 'Stop'
if ($Fixture -notmatch '^[a-zA-Z0-9_-]+$') { throw 'Expected a local fixture name.' }
. (Join-Path $PSScriptRoot 'lib/helper_harness.ps1')
$stage = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "../.runtime-test/$Fixture"))
$src = Join-Path $stage 'base-src'
$helper = Join-Path $PSScriptRoot '../native-patch/helper'
$installed = Join-Path $env:LOCALAPPDATA 'CodexUsageCard/native-patch'
$legacyPath = $Freeze -or $Legacy
if ($MeasureAppends -and ($legacyPath -or $MeasureQueries)) { throw 'Run append measurements separately against a completed ledger.' }
if ($MeasureQueries -and $legacyPath) { throw 'Measure against a completed ledger replay.' }
if ($Freeze) {
    if (Test-Path -LiteralPath (Join-Path $stage 'manifest.tsv')) { throw 'Fixture exists. Select a new -Fixture.' }
    if (-not (Test-Path -LiteralPath $src)) {
        New-Item -ItemType Directory -Path $src | Out-Null
        Get-ChildItem -LiteralPath $helper -Filter '*.cs' -File | Copy-Item -Destination $src
    }
    if (-not $PSBoundParameters.ContainsKey('Until')) { $Until = [DateTimeOffset]::UtcNow }
    if (-not $PSBoundParameters.ContainsKey('From')) { $From = $Until.AddHours(-1) }
    if ($From -ge $Until -or $Until -gt [DateTimeOffset]::UtcNow) { throw 'Expected a completed interval.' }
    [IO.File]::WriteAllLines((Join-Path $stage 'window.txt'),@($From.ToString('o'),$Until.ToString('o'),[DateTimeOffset]::UtcNow.ToString('o')))
    foreach ($name in 'local-usage-index.v1.bin','local-usage-index.local.v1.bin') {
        $index = Join-Path $installed $name
        if (Test-Path -LiteralPath $index) { Copy-Item -LiteralPath $index -Destination $stage }
    }
} elseif (-not (Test-Path -LiteralPath (Join-Path $stage 'manifest.tsv'))) { throw 'First run with -Freeze.' }

$modules = 'LocalUsage','LocalUsageIndex','LocalUsageScanner','JsonHelpers'
if ($legacyPath) { $helper = $src }
if (Test-Path -LiteralPath (Join-Path $helper 'MachineLedger.cs')) { $modules += 'LedgerSqlite','MachineLedger' }
$files = foreach ($name in $modules) {
    $path = Join-Path $helper "$name.cs"
    # Use production parsers and merge logic. Restrict only directory membership
    # and visible EOF so that an active conversation can grow during the replay.
    if ($name -in 'LocalUsage','LocalUsageScanner','MachineLedger') {
        $source = [IO.File]::ReadAllText($path)
        if ($name -eq 'LocalUsage') {
            if (-not $source.Contains('files.AddRange(archived);')) { throw 'Review replay enumeration hook.' }
            $source = $source.Replace('files.AddRange(archived);','files.AddRange(archived); LimitFiles(files);')
        } elseif ($name -eq 'MachineLedger') {
            $source = $source.Replace('file.Length','ReplayLength(file)').Replace('file.LastWriteTimeUtc','ReplayWritten(file)')
        } else {
            if (-not $source.Contains('input.Read(buffer, 0, buffer.Length)')) { throw 'Review replay EOF hook.' }
            $source = $source.Replace('file.Length','ReplayLength(file)').Replace('file.LastWriteTimeUtc','ReplayWritten(file)').Replace('input.Read(buffer, 0, buffer.Length)','input.Read(buffer, 0, (int)Math.Min(buffer.Length,log.Length-input.Position))')
        }
        $path = Join-Path $stage "$name.cs"
        [IO.File]::WriteAllText($path,$source)
    }
    $path
}
$probe = @'
using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Collections.Generic;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Security.Cryptography;
using Map = System.Collections.Generic.Dictionary<string,object>;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        static readonly Dictionary<string,long> Sizes = new Dictionary<string,long>(StringComparer.OrdinalIgnoreCase);
        // Freeze the timestamp as well as EOF. A growing live file must not
        // look like a same-size rewrite in an otherwise frozen benchmark.
        static readonly Dictionary<string,DateTime> Written = new Dictionary<string,DateTime>(StringComparer.OrdinalIgnoreCase);
        static DateTime ReplayWritten(FileInfo file) { return file.FullName==appendPath ? file.LastWriteTimeUtc : Written[file.FullName]; }
        static string appendPath;
        static long ReplayLength(FileInfo file) { return file.FullName==appendPath ? file.Length : Sizes[file.FullName]; }
        static void LimitFiles(List<FileInfo> files)
        {
            if (Sizes.Count == 0) return;
            files.RemoveAll(f=>!Sizes.ContainsKey(f.FullName));
            if (files.Count!=Sizes.Count) throw new IOException("Incomplete replay inputs");
            if (appendPath!=null) files.Add(new FileInfo(appendPath));
        }
        static string PrefixDigest(FileInfo file, long size)
        {
            using (var s=new FileStream(file.FullName,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete))
            using (var h=SHA256.Create())
            {
                byte[] buffer=new byte[65536];
                while (size>0)
                {
                    int n=s.Read(buffer,0,(int)Math.Min(size,buffer.Length));
                    if (n==0) throw new EndOfStreamException();
                    h.TransformBlock(buffer,0,n,null,0);
                    size-=n;
                }
                h.TransformFinalBlock(buffer,0,0);
                return Convert.ToBase64String(h.Hash);
            }
        }
        static void Manifest(string root,bool freeze)
        {
            var files=new List<FileInfo>();
            var errors=new ConcurrentBag<string>();
            ListFiles(root,files,errors);
            if (!errors.IsEmpty || files.Count==0) throw new IOException("Cannot enumerate input files");
            var lookup=files.ToDictionary(f=>PathId(f.FullName));
            if (freeze)
                File.WriteAllLines("manifest.tsv",lookup.Select(p=>String.Join("\t",p.Key,p.Value.Length,
                    p.Value.LastWriteTimeUtc.Ticks,p.Value.Extension==".zst"?"-":PrefixDigest(p.Value,p.Value.Length))));
            foreach (var row in File.ReadLines("manifest.tsv"))
            {
                var cells=row.Split('\t');
                FileInfo f;
                if (!lookup.TryGetValue(cells[0],out f)) throw new IOException("Frozen file no longer available");
                long size=long.Parse(cells[1]);
                if (cells[3]=="-" ? f.Length!=size || f.LastWriteTimeUtc.Ticks!=long.Parse(cells[2]) :
                    !freeze && PrefixDigest(f,size)!=cells[3]) throw new IOException("Frozen content changed");
                Sizes.Add(f.FullName,size);
                Written.Add(f.FullName,new DateTime(long.Parse(cells[2]),DateTimeKind.Utc));
            }
            Console.WriteLine("files={0} bytes={1}",Sizes.Count,Sizes.Values.Sum());
        }
        static string Stamp(string value) { return Convert.ToBase64String(Digest(Encoding.UTF8.GetBytes(value??""))); }
        static void Save(string label, string suffix, IEnumerable<string> rows, bool freeze)
        {
            string name=label+"."+suffix;
            if (freeze) { File.WriteAllLines("base."+name,rows); return; }
            var current=rows.ToArray();
            File.WriteAllLines("new."+name,current);
            var old=File.ReadAllLines("base."+name);
            if (!old.SequenceEqual(current))
            {
                Console.WriteLine("  {0} changed, old-only={1} new-only={2}",suffix,old.Except(current).Count(),current.Except(old).Count());
                if (suffix=="buckets.tsv")
                {
                    // Keys are UTC slot, model and tier. Keep count changes visible
                    // even when multiple transfers cancel out in the total.
                    Func<string,string> key=row=>String.Join("\t",row.Split('\t').Take(3));
                    var prior=old.ToDictionary(key);
                    var after=current.ToDictionary(key);
                    var keys=prior.Keys.Union(after.Keys).OrderBy(k=>k,StringComparer.Ordinal);
                    using (var report=File.CreateText("diff."+name))
                    foreach (var k in keys)
                    {
                        string a,b;
                        if (!prior.TryGetValue(k,out a)) a=k+"\t0\t0\t0\t0\t0\t0";
                        if (!after.TryGetValue(k,out b)) b=k+"\t0\t0\t0\t0\t0\t0";
                        if (a!=b) report.WriteLine(a+"\t"+String.Join("\t",b.Split('\t').Skip(3)));
                    }
                }
                Environment.ExitCode=2;
            }
        }
#if LEDGER
        [System.Runtime.InteropServices.DllImport("kernel32.dll",SetLastError=true)]
        static extern bool GetProcessIoCounters(IntPtr handle,[System.Runtime.InteropServices.Out] ulong[] values);

        // Existing sessions remain read-only. Add one independently identifiable
        // session and two authenticated anchors exclusively in the disposable copy.
        static void MeasureAppends(string root, DateTimeOffset now)
        {
            var key=AccountFingerprint("replay-append");
            var from=now.ToUniversalTime().AddMinutes(1);
            var until=from.AddMinutes(2);
            var reset=until.AddDays(4).ToUnixTimeSeconds();
            var dir=Directory.CreateDirectory(Path.Combine("account-usage-history",key.TrimEnd('=').Replace('+','-').Replace('/','_')));
            foreach(var at in new[]{from,until})
                File.AppendAllText(Path.Combine(dir.FullName,at.ToString("yyyy-MM-dd")+".jsonl"),
                    Json.Serialize(new{at=at.ToString("o"),used=10,reset,segment="append"})+"\n");
            appendPath=Path.GetFullPath("isolated-append.jsonl");
            File.WriteAllText(appendPath,Json.Serialize(new{type="session_meta",payload=new{
                id="replay-append",model_provider="openai",creator_account_id="replay-append",account_scoped=true}})+"\n"+
                Json.Serialize(new{type="turn_context",payload=new{model="gpt-6.1-sol"}})+"\n");
            Func<int,object> tokens=n=>new{input_tokens=100*n,cached_input_tokens=40*n,output_tokens=5*n,total_tokens=105*n};
            var first=from.LocalDateTime.ToString("yyyy-MM-dd");
            var last=until.LocalDateTime.ToString("yyyy-MM-dd");
            var durations=new List<double>();
            var process=Process.GetCurrentProcess();
            var before=new ulong[6];
            var after=new ulong[6];
            ulong reads=0, writes=0;
            for (int i=0;i<=100;i++)
            {
                if (i>0) File.AppendAllText(appendPath,Json.Serialize(new{type="event_msg",timestamp=from.AddSeconds(i).ToString("o"),
                    payload=new{type="token_count",info=new{total_token_usage=tokens(i),last_token_usage=tokens(1)},
                    rate_limits=new{limit_id="codex",plan_type="pro",secondary=new{used_percent=10,window_minutes=10080,resets_at=reset}}}})+"\n");
                if (!GetProcessIoCounters(process.Handle,before)) throw new System.ComponentModel.Win32Exception();
                var watch=Stopwatch.StartNew();
                if (!Prewarm(root,false)) throw new IOException("Incomplete scan");
                var result=Read(root,first,last,until,from.ToString("o"),until.ToString("o"),accountKey:key);
                watch.Stop();
                if (!GetProcessIoCounters(process.Handle,after)) throw new System.ComponentModel.Win32Exception();
                var local=(Map)((Map)result["interval"])["local"];
                if (Convert.ToInt32(local["eventCount"])!=i || ((List<Map>)local["models"]).Sum(m=>Convert.ToInt64(m["totalTokens"]))!=105*i)
                    throw new InvalidDataException("Unexpected append result at "+i);
                if (i==0) continue;
                durations.Add(watch.Elapsed.TotalMilliseconds);
                reads+=after[3]-before[3]; writes+=after[4]-before[4];
            }
            CloseLedgerQuery();
            durations.Sort();
            process.Refresh();
            Console.WriteLine("Full scan + append + read n=100 medianMs={0:F2} p95Ms={1:F2} readBytes={2} writeBytes={3} privateMiB={4:F2} peakWsMiB={5:F2}",
                (durations[49]+durations[50])/2,durations[94],reads,writes,process.PrivateMemorySize64/1048576.0,process.PeakWorkingSet64/1048576.0);
        }
#endif
        public static void Run(string[] args)
        {
            bool freeze=args[1]=="freeze";
            string root=args[0];
            var dates=File.ReadAllLines("window.txt");
            var now=DateTimeOffset.Parse(dates[2]);
            var history="account-usage-history";
            if (freeze)
            {
                Directory.CreateDirectory(history);
                // Only quota observations are required. Do not copy credentials,
                // sync state, configuration or user conversation content.
                if (Directory.Exists(args[2]))
                foreach (var account in new DirectoryInfo(args[2]).GetDirectories())
                {
                    if (!System.Text.RegularExpressions.Regex.IsMatch(account.Name,@"^[A-Za-z0-9_-]{43}$") || IsReparsePoint(account)) continue;
                    var active=account.GetDirectories("clock-*").Where(d=>!IsReparsePoint(d)).OrderByDescending(d=>d.Name).FirstOrDefault()??account;
                    var target=Directory.CreateDirectory(Path.Combine(history,account.Name));
                    foreach (var source in active.GetFiles("????-??-??.jsonl").Where(f=>!IsReparsePoint(f)))
                        File.Copy(source.FullName,Path.Combine(target.FullName,source.Name));
                }
            }
#if LEDGER
            if (args[1]=="query")
            {
                UseLedger=true;
                string key=Path.GetFileName(Directory.GetDirectories(history).OrderBy(n=>n,StringComparer.Ordinal).First())
                    .Replace('-','+').Replace('_','/')+"=";
                var start=Stopwatch.StartNew();
                var result=Read(root,DateTimeOffset.Parse(dates[0]).ToLocalTime().ToString("yyyy-MM-dd"),
                    DateTimeOffset.Parse(dates[1]).ToLocalTime().ToString("yyyy-MM-dd"),now,dates[0],dates[1],accountKey:key);
                start.Stop();
                if (Json.Serialize(((Map)result["interval"])["local"])!=File.ReadAllLines("new.account1.interval").Single())
                    throw new InvalidDataException("Cold query changed the result");
                Console.WriteLine(start.Elapsed.TotalMilliseconds.ToString("F3",System.Globalization.CultureInfo.InvariantCulture));
                return;
            }
#endif
            Manifest(root,freeze);
            var accounts=Directory.GetDirectories(history).OrderBy(n=>n,StringComparer.Ordinal)
                .Select(name=>Path.GetFileName(name).Replace('-','+').Replace('_','/')+"=").Concat(new string[]{null}).ToArray();
            var clock=Stopwatch.StartNew();
#if LEDGER
            const bool UseNew=true;
            UseLedger=true;
            if (args[1]=="append") { MeasureAppends(root,now); return; }
            if (!Prewarm(root,false)) throw new IOException("Ledger scan incomplete");
            Console.WriteLine("prewarm={0}ms",clock.ElapsedMilliseconds);
#else
            const bool UseNew=false;
            ReadOnlyIndex=true;
#endif
            int i=0;
#if LEDGER
            var reasons=new Dictionary<string,string>();
            using (var ledger=new LedgerDb(LedgerPath(root),true))
            using (var r=ledger.Prepare("SELECT k,reason FROM events"))
                while (r.Step()) reasons.Add(Stamp(r.Text(0)),r.Text(1));
            var owned=new HashSet<string>();
#endif
            foreach (var key in accounts)
            {
                string label=key==null?"machine":"account"+(++i);
                clock.Restart();
                var result=Read(root,DateTimeOffset.Parse(dates[0]).ToLocalTime().ToString("yyyy-MM-dd"),DateTimeOffset.Parse(dates[1]).ToLocalTime().ToString("yyyy-MM-dd"),
                    now,dates[0],dates[1],accountKey:key,localOnly:key==null);
                var window=(Map)((Map)result["interval"])["local"];
                var models=(IEnumerable<Map>)window["models"];
                long tokens=models.Sum(m=>Convert.ToInt64(m["totalTokens"]));
                Console.WriteLine("{0} interval events={1} tokens={2} elapsed={3}ms",label,window["eventCount"],tokens,clock.ElapsedMilliseconds);
                Save(label,"interval",new[]{Json.Serialize(window)},freeze);
#if LEDGER
                var timings=new List<double>();
                var firstDay=DateTimeOffset.Parse(dates[0]).ToLocalTime().ToString("yyyy-MM-dd");
                var lastDay=DateTimeOffset.Parse(dates[1]).ToLocalTime().ToString("yyyy-MM-dd");
                for (int j=0;j<100;j++)
                {
                    clock.Restart();
                    var repeated=Read(root,firstDay,lastDay,now,dates[0],dates[1],accountKey:key,localOnly:key==null);
                    timings.Add(clock.Elapsed.TotalMilliseconds);
                    if (Json.Serialize(((Map)repeated["interval"])["local"])!=Json.Serialize(window)) throw new Exception("Warm view differs");
                }
                Console.WriteLine("  warm p95={0:F2}ms",timings.OrderBy(n=>n).ElementAt(94));
#endif
                var quality=new Map();
                SyncEvidence evidence=null;
                var sync=ReadSyncBuckets(root,now,key,capture:e=>evidence=e,quality:quality);
                // Event digests locate changed ownership even when two changes
                // cancel out in one bucket. No raw turn or account id leaves memory.
                var details=Timeline.Skip(BucketStart).Take(BucketEnd-BucketStart)
                    .Select(e=>String.Join("\t",Stamp(e.Key),e.At.ToUnixTimeSeconds()/300*300,e.Usage.Input,e.Usage.Cached,e.Usage.Output,AcceptedStamp(e)));
                var eventFile=label+".events.tsv";
                File.WriteAllLines((UseNew ? "new." : "old.")+eventFile,details);
#if LEDGER
                if (File.Exists("old."+eventFile))
                {
                    var priorEvents=File.ReadAllLines("old."+eventFile).ToDictionary(x=>x.Split('\t')[0]);
                    var latest=File.ReadAllLines("new."+eventFile).ToDictionary(x=>x.Split('\t')[0]);
                    var removed=priorEvents.Keys.Except(latest.Keys).ToArray();
                    var added=latest.Keys.Except(priorEvents.Keys).ToArray();
                    var changed=priorEvents.Keys.Intersect(latest.Keys).Where(k=>priorEvents[k]!=latest[k]).ToArray();
                    Console.WriteLine("  old only={0}, new only={1}, modified={2}",removed.Length,added.Length,changed.Length);
                    // One row per difference. Keep the stable digest, UTC slot,
                    // independent token counters and decision, never the raw key.
                    using (var report=File.CreateText("diff."+eventFile))
                    {
                        foreach (var id in removed.Concat(added).Concat(changed))
                        {
                            string why;
                            if (!reasons.TryGetValue(id,out why)) why="not-in-machine";
                            report.WriteLine((!latest.ContainsKey(id)?"removed":!priorEvents.ContainsKey(id)?"added":"modified")+
                                "\t"+why+"\t"+(latest.ContainsKey(id)?latest[id]:priorEvents[id]));
                        }
                    }
                    if (key!=null)
                    {
                        foreach (var id in latest.Keys)
                            if (!owned.Add(id)) throw new InvalidDataException("Event included in multiple accounts");
                    }
                    else
                    {
                        if (!owned.IsSubsetOf(latest.Keys)) throw new InvalidDataException("Account event absent from machine");
                        foreach (var group in latest.Keys.Except(owned).GroupBy(id=>reasons[id]).OrderBy(g=>g.Key))
                            Console.WriteLine("  unassigned {0} events={1} tokens={2}",group.Key,group.Count(),
                                group.Sum(id=>{var row=latest[id].Split('\t'); return long.Parse(row[2])+long.Parse(row[4]);}));
                    }
                    if (removed.Length+added.Length+changed.Length!=0) Environment.ExitCode=2;
                }
#endif
                var names=((IEnumerable<string>)sync["models"]).ToArray();
                var rows=((IEnumerable<long[]>)sync["buckets"]).ToArray();
                Console.WriteLine("  90d events={0} tokens={1} buckets={2} quality={3}",rows.Sum(r=>r[7]),rows.Sum(r=>r[2]+r[6]),rows.Length,Json.Serialize(quality));
                Save(label,"buckets.tsv",rows.Select(r=>String.Join("\t",r[0],names[r[1]],r[8],r[2],r[3],r[4],r[5],r[6],r[7])),freeze);
                Save(label,"gaps",new[]{ Json.Serialize(quality),Json.Serialize(sync["partialDays"]),
                    sync.ContainsKey("gapSlots")?Json.Serialize(((IEnumerable<long>)sync["gapSlots"]).OrderBy(n=>n)):"[]" },freeze);
                Save(label,"proof",new[]{Stamp(evidence.Checkpoint),Stamp(evidence.Chains),Stamp(evidence.Echoes)},freeze);
            }
        }
    }
    public static void Main(string[] args)
    {
        try { LocalUsage.Run(args); }
        catch(Exception ex)
        {
            Console.Error.WriteLine(ex.GetType().Name);
            Console.Error.WriteLine(ex.Message);
            Console.Error.WriteLine(ex.StackTrace);
            Environment.ExitCode=1;
        }
    }
}
'@
$program = Join-Path $stage 'Replay.cs'
$exe = Join-Path $stage 'Replay.exe'
[IO.File]::WriteAllText($program,$probe)
$csc = Resolve-RoslynCsc
$flags = @('/nologo','/optimize+','/debug:pdbonly','/codepage:65001','/r:System.Web.Extensions.dll')
if (-not $legacyPath) { $flags += '/define:LEDGER' }
& $csc @flags "/out:$exe" $files $program
if ($LASTEXITCODE) { throw 'Offline replay did not compile.' }
$mode = if ($Freeze) { 'freeze' } else { 'compare' }
$root = (Resolve-Path -LiteralPath $LogRoot).Path
Push-Location -LiteralPath $stage
try {
    if ($MeasureAppends) {
        $db=@(Get-ChildItem -LiteralPath $stage -File -Filter 'machine-usage.*.sqlite')
        $wal=Get-ChildItem -LiteralPath $stage -File -Filter '*.sqlite-wal' | Where-Object Length -gt 0
        if ($db.Count -ne 1 -or $wal) { throw 'Use one completed, checkpointed offline replay.' }
        $tmp=New-Item -ItemType Directory -Path (Join-Path $stage ('append-'+[guid]::NewGuid().ToString('N')))
        try {
            Copy-Item -LiteralPath @($db[0].FullName,$exe,'window.txt','manifest.tsv','account-usage-history') -Destination $tmp.FullName -Recurse
            Push-Location -LiteralPath $tmp.FullName
            try {
                & (Join-Path $tmp.FullName 'Replay.exe') $root append
                if ($LASTEXITCODE) { throw 'Offline append measurement failed.' }
            } finally { Pop-Location }
        } finally {
            if ($tmp.Parent.FullName -eq $stage -and $tmp.Name -match '^append-[a-f0-9]{32}$') {
                Remove-Item -LiteralPath $tmp.FullName -Force -Recurse
            }
        }
        return
    }
    if ($MeasureQueries) {
        $elapsed = @()
        $queries = foreach ($i in 1..20) {
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $value = & $exe $root query
            $elapsed += $timer.Elapsed.TotalMilliseconds
            if ($LASTEXITCODE) { throw "Ledger query $i failed." }
            [double]::Parse($value, [Globalization.CultureInfo]::InvariantCulture)
        }
        foreach ($sample in 'queries','elapsed') {
            $values = Get-Variable -Name $sample -ValueOnly | Sort-Object
            '{0} n=20 medianMs={1:F3} p95Ms={2:F3}' -f $sample,(($values[9]+$values[10])/2),$values[18]
        }
        return
    }
    & $exe $root $mode (Join-Path $installed 'account-usage-history')
    if ($LASTEXITCODE -eq 2) { throw 'Differences require review. See base.* and new.* in the isolated fixture.' }
    if ($LASTEXITCODE) { throw 'Offline replay failed.' }
} finally { Pop-Location }
