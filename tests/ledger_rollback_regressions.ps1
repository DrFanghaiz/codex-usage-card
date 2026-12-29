# Isolated SQLite ledger backup & rollback regressions: uses disposable temp directories,
# real winsqlite3.dll databases, and mocked tasks/processes/shortcuts. Never touches real installs.
param([string]$PreviousHelper)
$ErrorActionPreference = 'Stop'
$workspace = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$installerSource = Join-Path $workspace 'skills\codex-usage-card\scripts\install.ps1'
$testRoot = Join-Path $workspace ('.runtime-test\ledger-rollback-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)

function Assert($Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

function Get-RealSha256([string]$Path) {
  $sha = [Security.Cryptography.SHA256]::Create()
  $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  try { return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
  finally { $stream.Dispose(); $sha.Dispose() }
}

$sqliteSource = [IO.File]::ReadAllText((Join-Path $workspace 'native-patch\helper\LedgerSqlite.cs'))
$sqliteSource += @'

internal static partial class CodexNativeQuotaPatch
{
    public static void SeedLedger(string path, int rev, int rules, string eventKey, long tokens) { LocalUsage.SeedLedger(path, rev, rules, eventKey, tokens); }
    public static void SeedUncheckpointedWal(string path, int baseRev, int walRev, int rules, string baseKey, string walKey) { LocalUsage.SeedUncheckpointedWal(path, baseRev, walRev, rules, baseKey, walKey); }
    public static void MigrateLedger(string path, int newRev, int newRules, string newEventKey, bool keepWal) { LocalUsage.MigrateLedger(path, newRev, newRules, newEventKey, keepWal); }
    public static string ReadAsV371(string path, bool readOnly) { return LocalUsage.ReadAsV371(path, readOnly); }
    public static string ReadAsRules(string path, int maxRules, bool readOnly) { return LocalUsage.ReadAsRules(path, maxRules, readOnly); }
    public static IDisposable OpenWriterLock(string path) { return LocalUsage.OpenWriterLock(path); }
    public static void StagePreviousWal(string path, int rules) { LocalUsage.StagePreviousWal(path, rules); }

    private static partial class LocalUsage
    {
        // Retain the real worker's schema and evidence. Put the event itself,
        // not just a revision marker, exclusively in the committed WAL.
        public static void StagePreviousWal(string path, int rules)
        {
            var stage=path+".seed";
            File.Copy(path,stage);
            using (var db=new LedgerDb(stage))
            {
                db.Exec("PRAGMA wal_autocheckpoint=0; UPDATE meta SET rules="+rules+"; "+
                    "CREATE TEMP TABLE saved AS SELECT * FROM events; DELETE FROM events; "+
                    "PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO events SELECT * FROM saved;");
                File.Copy(stage,path,true);
                File.Copy(stage+"-wal",path+"-wal",true);
                File.Copy(stage+"-shm",path+"-shm",true);
            }
        }
        public static void SeedLedger(string path, int rev, int rules, string eventKey, long tokens)
        {
            using (var db = new LedgerDb(path))
            {
                db.Exec("CREATE TABLE IF NOT EXISTS meta(rev INTEGER NOT NULL, rules INTEGER NOT NULL);");
                db.Exec("CREATE TABLE IF NOT EXISTS events(k TEXT PRIMARY KEY, tokens INTEGER NOT NULL);");
                db.Exec("BEGIN IMMEDIATE; DELETE FROM meta; INSERT INTO meta VALUES(" + rev + "," + rules + ");");
                using (var ins = db.Prepare("INSERT OR REPLACE INTO events VALUES(?,?)")) ins.Run(eventKey, tokens);
                db.Exec("COMMIT;");
                db.Exec("PRAGMA wal_checkpoint(TRUNCATE);");
            }
        }

        // Creates a stopped-after-crash WAL state: committed walRev + walKey live ONLY in -wal,
        // alongside -shm, as if a running v3.7.1 worker were abruptly killed before checkpoint.
        public static void SeedUncheckpointedWal(string path, int baseRev, int walRev, int rules, string baseKey, string walKey)
        {
            string stage = path + ".seed-stage";
            using (var db = new LedgerDb(stage))
            {
                db.Exec("PRAGMA wal_autocheckpoint=0;");
                db.Exec("CREATE TABLE meta(rev INTEGER NOT NULL, rules INTEGER NOT NULL);");
                db.Exec("CREATE TABLE events(k TEXT PRIMARY KEY, tokens INTEGER NOT NULL);");
                db.Exec("BEGIN IMMEDIATE; INSERT INTO meta VALUES(" + baseRev + "," + rules + ");");
                using (var ins = db.Prepare("INSERT INTO events VALUES(?,?)")) ins.Run(baseKey, 100L);
                db.Exec("COMMIT;");
                db.Exec("PRAGMA wal_checkpoint(TRUNCATE);");
                db.Exec("BEGIN IMMEDIATE; DELETE FROM meta; INSERT INTO meta VALUES(" + walRev + "," + rules + ");");
                using (var ins = db.Prepare("INSERT INTO events VALUES(?,?)")) ins.Run(walKey, 250L);
                db.Exec("COMMIT;");
                // Copy raw main + WAL + SHM before clean close checkpoints the WAL.
                File.Copy(stage, path, true);
                File.Copy(stage + "-wal", path + "-wal", true);
                if (File.Exists(stage + "-shm")) File.Copy(stage + "-shm", path + "-shm", true);
            }
            foreach (var s in new[] { "", "-wal", "-shm", "-journal" })
                if (File.Exists(stage + s)) File.Delete(stage + s);
        }

        public static void MigrateLedger(string path, int newRev, int newRules, string newEventKey, bool keepWal)
        {
            using (var db = new LedgerDb(path))
            {
                if (keepWal) db.Exec("PRAGMA wal_autocheckpoint=0;");
                db.Exec("CREATE TABLE IF NOT EXISTS meta(rev INTEGER NOT NULL, rules INTEGER NOT NULL);");
                db.Exec("CREATE TABLE IF NOT EXISTS events(k TEXT PRIMARY KEY, tokens INTEGER NOT NULL);");
                db.Exec("BEGIN IMMEDIATE; DELETE FROM meta; INSERT INTO meta VALUES(" + newRev + "," + newRules + ");");
                using (var ins = db.Prepare("INSERT OR REPLACE INTO events VALUES(?,?)")) ins.Run(newEventKey, 999L);
                db.Exec("COMMIT;");
                if (keepWal)
                {
                    // Leave a non-empty WAL + SHM snapshot on disk (like an abruptly stopped new worker).
                    string snap = path + ".migrated";
                    File.Copy(path, snap, true);
                    if (File.Exists(path + "-wal")) File.Copy(path + "-wal", snap + "-wal", true);
                    if (File.Exists(path + "-shm")) File.Copy(path + "-shm", snap + "-shm", true);
                    db.Dispose();
                    File.Copy(snap, path, true);
                    if (File.Exists(snap + "-wal")) File.Copy(snap + "-wal", path + "-wal", true);
                    if (File.Exists(snap + "-shm")) File.Copy(snap + "-shm", path + "-shm", true);
                    foreach (var s in new[] { "", "-wal", "-shm", "-journal" })
                        if (File.Exists(snap + s)) File.Delete(snap + s);
                }
            }
        }

        public static string ReadAsV371(string path, bool readOnly)
        {
            return ReadAsRules(path, 11, readOnly);
        }

        public static string ReadAsRules(string path, int maxRules, bool readOnly)
        {
            try
            {
                using (var db = new LedgerDb(path, readOnly))
                {
                    long rev, rules;
                    using (var r = db.Prepare("SELECT rev, rules FROM meta"))
                    {
                        if (!r.Step()) throw new IOException("Missing meta");
                        rev = r.Int(0);
                        rules = r.Int(1);
                    }
                    if (rules > maxRules) throw new IOException("Usage ledger migration required");
                    var keys = new System.Collections.Generic.List<string>();
                    using (var e = db.Prepare("SELECT k FROM events ORDER BY k"))
                        while (e.Step()) keys.Add(e.Text(0));
                    return "OK rev=" + rev + " rules=" + rules + " events=" + string.Join(",", keys.ToArray());
                }
            }
            catch (IOException ex)
            {
                return "LEDGER_IO: " + ex.Message;
            }
        }

        public static IDisposable OpenWriterLock(string path)
        {
            var db = new LedgerDb(path, false);
            db.Exec("BEGIN IMMEDIATE;");
            return db;
        }
    }
}

public static class LedgerRollbackSqlite
{
    public static void StagePreviousWal(string path, int rules) { CodexNativeQuotaPatch.StagePreviousWal(path, rules); }
    public static void SeedLedger(string path, int rev, int rules, string eventKey, long tokens) { CodexNativeQuotaPatch.SeedLedger(path, rev, rules, eventKey, tokens); }
    public static void SeedUncheckpointedWal(string path, int baseRev, int walRev, int rules, string baseKey, string walKey) { CodexNativeQuotaPatch.SeedUncheckpointedWal(path, baseRev, walRev, rules, baseKey, walKey); }
    public static void MigrateLedger(string path, int newRev, int newRules, string newEventKey, bool keepWal) { CodexNativeQuotaPatch.MigrateLedger(path, newRev, newRules, newEventKey, keepWal); }
    public static string ReadAsV371(string path, bool readOnly) { return CodexNativeQuotaPatch.ReadAsV371(path, readOnly); }
    public static string ReadAsRules(string path, int maxRules, bool readOnly) { return CodexNativeQuotaPatch.ReadAsRules(path, maxRules, readOnly); }
    public static IDisposable OpenWriterLock(string path) { return CodexNativeQuotaPatch.OpenWriterLock(path); }
}
'@
if (-not ('LedgerRollbackSqlite' -as [type])) {
  Add-Type -TypeDefinition $sqliteSource
}

$passed = 0
$ledgerId1 = 'A' * 43
$ledgerId2 = 'B' * 43
$ledgerName1 = "machine-usage.$ledgerId1.v1.sqlite"
$ledgerName2 = "machine-usage.$ledgerId2.v1.sqlite"
$fileNames = @('CodexNativeQuotaPatch.cs', 'CodexNativeQuotaPatch.next.exe', 'native_patch.js')

function Invoke-RollbackScan([string]$Worker,[string]$FixtureHome) {
  $info=[Diagnostics.ProcessStartInfo]::new($Worker,'--usage-worker')
  $info.UseShellExecute=$false
  $info.CreateNoWindow=$true
  $info.RedirectStandardInput=$info.RedirectStandardOutput=$true
  $info.EnvironmentVariables['CODEX_HOME']=$FixtureHome
  $process=[Diagnostics.Process]::Start($info)
  try {
    $process.StandardInput.WriteLine('{"key":null,"kind":"ledger-scan"}')
    $process.StandardInput.WriteLine('-')
    $process.StandardInput.WriteLine('-')
    $process.StandardInput.Close()
    $output=$process.StandardOutput.ReadToEndAsync()
    if (!$process.WaitForExit(20000)) { $process.Kill(); throw 'Rollback scan timed out' }
    $result=($output.Result -split '\r?\n')[0] | ConvertFrom-Json
    Assert ($process.ExitCode -eq 0 -and $result.complete) 'Rollback worker did not complete'
    return $result
  } finally { $process.Dispose() }
}

function New-IsolatedCase([string]$Name, [bool]$HasExistingInstall = $true, [bool]$DoctorFails = $true) {
  $caseRoot = Join-Path $testRoot $Name
  $installed = Join-Path $caseRoot 'installed'
  $runtime = Join-Path $installed 'native-patch'
  $scripts = Join-Path $caseRoot 'skill\scripts'
  $assets = Join-Path $caseRoot 'skill\assets\native-patch'
  New-Item -ItemType Directory -Path $runtime, $scripts, $assets -Force | Out-Null
  foreach ($f in $fileNames) {
    Set-Content -LiteralPath (Join-Path $assets $f) -Value ('v3.8.0 ' + $f)
    if ($HasExistingInstall) {
      Set-Content -LiteralPath (Join-Path $runtime $f) -Value ('v3.7.1 ' + $f)
    }
  }
  if ($HasExistingInstall) {
    New-Item -ItemType Directory -Path (Join-Path $installed 'scripts') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $installed 'scripts\doctor.ps1') -Value 'v3.7.1 doctor'
    Set-Content -LiteralPath (Join-Path $installed 'scripts\official_shortcuts.ps1') -Value 'v3.7.1 shortcuts'
    Set-Content -LiteralPath (Join-Path $installed 'scripts\configure_network.ps1') -Value 'v3.7.1 network'
  }
  Set-Content -LiteralPath (Join-Path $scripts 'configure_network.ps1') -Value 'v3.8.0 network'
  Set-Content -LiteralPath (Join-Path $scripts 'official_shortcuts.ps1') -Value @'
function Install-CodexOfficialShortcuts { param($InstallRoot, $BackupDirectory) [pscustomobject]@{Status='NotFound';ConfiguredCount=0;AlreadyConfiguredCount=0;Paths=@()} }
function Undo-CodexOfficialShortcutInstall { param($Transaction) }
function Limit-CodexBackups { param($InstallRoot, $Keep = 5) }
'@
  if ($DoctorFails) {
    Set-Content -LiteralPath (Join-Path $scripts 'doctor.ps1') -Value "param(`$TaskName, `$InstallRoot); throw 'Injected post-startup doctor failure'"
  } else {
    Set-Content -LiteralPath (Join-Path $scripts 'doctor.ps1') -Value "param(`$TaskName, `$InstallRoot); [pscustomobject]@{ ActivationState = 'Active' }"
  }
  $installerText = [IO.File]::ReadAllText($installerSource)
  $mutexName = 'Local\CodexUsageCard.LedgerFixture.' + [Guid]::NewGuid().ToString('N')
  $installerText = $installerText.Replace("'Local\CodexUsageCard.OfficialShortcuts'", ("'" + $mutexName + "'"))
  [IO.File]::WriteAllText((Join-Path $scripts 'install.ps1'), $installerText, [Text.UTF8Encoding]::new($false))
  return [pscustomobject]@{
    CaseRoot = $caseRoot
    InstallRoot = $installed
    Runtime = $runtime
    Scripts = $scripts
    Assets = $assets
    Executable = (Join-Path $runtime 'CodexNativeQuotaPatch.next.exe')
    ShortcutPath = (Join-Path $caseRoot 'unused.lnk')
  }
}

function Seed-UnrelatedBusinessState([string]$Runtime) {
  $files = [ordered]@{}
  $specs = @(
    @{ Rel = 'machine-usage.mine.v1.sqlite'; Body = 'unrelated sqlite file' },
    @{ Rel = 'user-notes.txt'; Body = 'keep user notes' },
    @{ Rel = 'sync-config.json'; Body = '{"version":1,"accounts":{}}' },
    @{ Rel = 'local-usage-index.v1.bin'; Body = 'legacy-index-bytes' },
    @{ Rel = 'modeldial-state.json'; Body = '{"checked":true}' },
    @{ Rel = ('account-usage-history\' + ('C' * 43) + '\2026-12-20.jsonl'); Body = '{"used":12}' },
    @{ Rel = ('account-calibration\' + ('C' * 43) + '\pro200\rolling-v1.json'); Body = '{"Zone":"UTC"}' },
    @{ Rel = ('sync-cache\' + ('C' * 43) + '.json'); Body = '{"groupId":"g1"}' }
  )
  foreach ($s in $specs) {
    $path = Join-Path $Runtime $s.Rel
    New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    [IO.File]::WriteAllText($path, $s.Body, [Text.UTF8Encoding]::new($false))
    $files[$path] = Get-RealSha256 $path
  }
  return $files
}

function Assert-UnrelatedPreserved($ExpectedHashes) {
  foreach ($path in $ExpectedHashes.Keys) {
    Assert ([IO.File]::Exists($path)) "Unrelated business file removed: $path"
    Assert ((Get-RealSha256 $path) -ceq $ExpectedHashes[$path]) "Unrelated business file modified: $path"
  }
}

# Shared mocks controlled by $global:ledgerTest_ctx
$global:ledgerTest_ctx = $null
function Get-ScheduledTask {
  param($TaskPath, $TaskName, $ErrorAction)
  if ($TaskName -eq 'Codex Quota Card Repair') { return $null }
  if (-not $global:ledgerTest_ctx.HasTask -and -not $global:ledgerTest_ctx.Registered) { return $null }
  [pscustomobject]@{
    Actions = @([pscustomobject]@{
      Execute = $global:ledgerTest_ctx.Executable
      WorkingDirectory = $global:ledgerTest_ctx.Runtime
      Arguments = ''
    })
    State = 'Running'
  }
}
function Export-ScheduledTask { param($TaskPath, $TaskName) '<Task>v3.7.1-task</Task>' }
function Stop-ScheduledTask {
  param($TaskPath, $TaskName)
  $global:ledgerTest_ctx.Events.Add('stop-task')
  $global:ledgerTest_ctx.StopTaskCount++
  $global:ledgerTest_ctx.Running = $false
  if ($global:ledgerTest_ctx.OnStopTask) { & $global:ledgerTest_ctx.OnStopTask }
}
function Start-ScheduledTask {
  param($TaskPath, $TaskName)
  $global:ledgerTest_ctx.Events.Add('start-task')
  $global:ledgerTest_ctx.StartTaskCount++
  $global:ledgerTest_ctx.Running = $true
  if ($global:ledgerTest_ctx.OnStartTask) { & $global:ledgerTest_ctx.OnStartTask $global:ledgerTest_ctx.StartTaskCount }
}
function Register-ScheduledTask {
  param($TaskPath, $TaskName, $Action, $Trigger, $Principal, $Settings, $Description, [switch]$Force, $Xml)
  $global:ledgerTest_ctx.Registered = $true
  if ($Xml) { $global:ledgerTest_ctx.RestoredXml = $Xml }
}
function Unregister-ScheduledTask {
  param($TaskPath, $TaskName, $Confirm, $ErrorAction)
  $global:ledgerTest_ctx.UnregisteredCount++
}
function New-ScheduledTaskAction { param($Execute, $WorkingDirectory) [pscustomobject]@{ Execute = $Execute } }
function New-ScheduledTaskTrigger { param([switch]$AtLogOn, $User) 'trigger' }
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) 'principal' }
function New-ScheduledTaskSettingsSet { param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable, $MultipleInstances, $RestartCount, $RestartInterval, $ExecutionTimeLimit) 'settings' }
function Start-Sleep {
  param($Milliseconds)
  $ctx=$global:ledgerTest_ctx
  if ($ctx.ExecutableLock) {
    $ctx.ExecutableLock.Dispose()
    $ctx.ExecutableLock=$null
    $ctx.LockReleased=$true
  } elseif ($ctx.Migrated) {
    Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $Milliseconds
  }
}
function Get-CimInstance {
  param($ClassName)
  if ($global:ledgerTest_ctx.CimProcesses) {
    return & $global:ledgerTest_ctx.CimProcesses
  }
  if ($global:ledgerTest_ctx.Running) {
    return @([pscustomobject]@{
      ExecutablePath = $global:ledgerTest_ctx.Executable
      ProcessId = 4100
      CreationDate = $global:ledgerTest_ctx.StartStamp
      CommandLine = "`"$($global:ledgerTest_ctx.Executable)`""
    })
  }
  return @()
}
function Get-Process {
  param($Id, $ErrorAction)
  if ($global:ledgerTest_ctx.GetProcessHook) { return & $global:ledgerTest_ctx.GetProcessHook $Id }
  $p = [pscustomobject]@{
    Id = $Id
    HasExited = $false
    Handle = [IntPtr]1
    StartTime = $global:ledgerTest_ctx.StartStamp
    MainModule = [pscustomobject]@{ FileName = $global:ledgerTest_ctx.Executable }
    MainWindowHandle = 0
    MainWindowTitle = ''
  }
  $p | Add-Member ScriptMethod Kill {
    $this.HasExited = $true
    $global:ledgerTest_ctx.KilledPids.Add($this.Id)
    $global:ledgerTest_ctx.Running = $false
  }
  $p | Add-Member ScriptMethod WaitForExit { param($ms) return $true }
  $p | Add-Member ScriptMethod Dispose {}
  return $p
}

try {
  # ---------------------------------------------------------------------------
  # 1. Upgrade v3.7.1 (rules=11, clean DB) -> v3.8 (rules=12 + WAL/SHM) -> fail -> rollback
  #    Verifies writer stopped before backup, new writer stopped before restore,
  #    stale sidecars removed, v3.7.1 reads cleanly (no LEDGER_IO), unrelated data intact.
  # ---------------------------------------------------------------------------
  $c = New-IsolatedCase 'rules12-clean-rollback' $true $true
  $db1 = Join-Path $c.Runtime $ledgerName1
  [LedgerRollbackSqlite]::SeedLedger($db1, 5, 11, 'ev-v371', 500)
  $origHash = Get-RealSha256 $db1
  $unrelated = Seed-UnrelatedBusinessState $c.Runtime
  $now = [DateTime]::UtcNow
  $global:ledgerTest_ctx = [pscustomobject]@{
    HasTask = $true; Registered = $false; Running = $true; StartStamp = $now
    Executable = $c.Executable; Runtime = $c.Runtime
    StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
    Events = (New-Object 'System.Collections.Generic.List[string]')
    KilledPids = (New-Object 'System.Collections.Generic.List[int]')
    ActiveOldWriter = ([LedgerRollbackSqlite]::OpenWriterLock($db1))
    ActiveNewWriter = $null
    WorkerRunning = $true
    Db1 = $db1
    OnStopTask = {
      # Old scheduled task stop does NOT kill orphan worker yet; $stopExactProcesses must kill it before backup!
    }
    OnStartTask = {
      param($n)
      $ctx = $global:ledgerTest_ctx
      if ($n -eq 1) {
        # New v3.8 helper starts, migrates DB to rules=12 leaving WAL+SHM, and spawns a new active worker.
        [LedgerRollbackSqlite]::MigrateLedger($ctx.Db1, 6, 12, 'ev-v38-r12', $true)
        $ctx.ActiveNewWriter = [LedgerRollbackSqlite]::OpenWriterLock($ctx.Db1)
      } elseif ($n -eq 2) {
        # When old task restarts after rollback, ledger MUST ALREADY be back at rules=11 with zero stale sidecars!
        Assert (-not [IO.File]::Exists($ctx.Db1 + '-wal')) 'Stale -wal existed when v3.7.1 restarted'
        Assert (-not [IO.File]::Exists($ctx.Db1 + '-shm')) 'Stale -shm existed when v3.7.1 restarted'
        Assert (-not [IO.File]::Exists($ctx.Db1 + '-journal')) 'Stale -journal existed when v3.7.1 restarted'
        # Opening even a read-only connection can recreate an empty WAL and SHM.
        $check = [LedgerRollbackSqlite]::ReadAsV371($ctx.Db1, $true)
        Assert ($check -ceq 'OK rev=5 rules=11 events=ev-v371') "v3.7.1 saw bad ledger on restart: $check"
      }
    }
    CimProcesses = {
      $ctx = $global:ledgerTest_ctx
      if ($ctx.WorkerRunning) {
        return @([pscustomobject]@{
          ExecutablePath = $ctx.Executable; ProcessId = 5001; CreationDate = $ctx.StartStamp
          CommandLine = "`"$($ctx.Executable)`" --usage-worker"
        })
      }
      if ($ctx.Running -or $ctx.ActiveNewWriter) {
        $list = @()
        if ($ctx.Running) { $list += [pscustomobject]@{
          ExecutablePath = $ctx.Executable; ProcessId = 5100; CreationDate = $ctx.StartStamp
          CommandLine = "`"$($ctx.Executable)`""
        } }
        if ($ctx.ActiveNewWriter) {
          $list += [pscustomobject]@{
            ExecutablePath = $ctx.Executable; ProcessId = 5101; CreationDate = $ctx.StartStamp
            CommandLine = "`"$($ctx.Executable)`" --usage-worker"
          }
        }
        return $list
      }
      return @()
    }
    GetProcessHook = {
      param($Id)
      $ctx = $global:ledgerTest_ctx
      $p = [pscustomobject]@{
        Id = $Id; HasExited = $false; Handle = [IntPtr]1; StartTime = $ctx.StartStamp
        MainModule = [pscustomobject]@{ FileName = $ctx.Executable }
        MainWindowHandle = 0; MainWindowTitle = ''
      }
      $p | Add-Member ScriptMethod Kill {
        $ctx = $global:ledgerTest_ctx
        $this.HasExited = $true
        $ctx.KilledPids.Add($this.Id)
        if ($this.Id -eq 5001) {
          $ctx.WorkerRunning = $false
          if ($ctx.ActiveOldWriter) { $ctx.ActiveOldWriter.Dispose(); $ctx.ActiveOldWriter = $null }
        }
        if ($this.Id -eq 5100) { $ctx.Running = $false }
        if ($this.Id -eq 5101) {
          if ($ctx.ActiveNewWriter) { $ctx.ActiveNewWriter.Dispose(); $ctx.ActiveNewWriter = $null }
        }
      }
      $p | Add-Member ScriptMethod WaitForExit { param($ms) return $true }
      $p | Add-Member ScriptMethod Dispose {}
      return $p
    }
  }
  $err = $null
  try { & (Join-Path $c.Scripts 'install.ps1') -InstallRoot $c.InstallRoot -ShortcutPath $c.ShortcutPath | Out-Null }
  catch { $err = $_.Exception.Message }
  finally {
    if ($global:ledgerTest_ctx.ActiveOldWriter) { $global:ledgerTest_ctx.ActiveOldWriter.Dispose() }
    if ($global:ledgerTest_ctx.ActiveNewWriter) { $global:ledgerTest_ctx.ActiveNewWriter.Dispose() }
  }
  Assert ($err -like '*Injected post-startup doctor failure*') "Scenario 1 unexpected error: $err"
  Assert ($global:ledgerTest_ctx.KilledPids -contains 5001) 'Old usage-worker was not stopped before backup'
  Assert ($global:ledgerTest_ctx.KilledPids -contains 5101) 'New usage-worker was not stopped before rollback'
  Assert ((Get-Content -LiteralPath $c.Executable -Raw).Trim() -ceq 'v3.7.1 CodexNativeQuotaPatch.next.exe') 'Binary not restored'
  Assert ((Get-RealSha256 $db1) -ceq $origHash) 'Restored DB hash does not match pre-upgrade snapshot'
  Assert (([LedgerRollbackSqlite]::ReadAsV371($db1, $false)) -ceq 'OK rev=5 rules=11 events=ev-v371') 'v3.7.1 RW open failed after rollback'
  Assert ($global:ledgerTest_ctx.StartTaskCount -eq 2 -and $global:ledgerTest_ctx.RestoredXml -ceq '<Task>v3.7.1-task</Task>') 'Old task not restored and restarted'
  Assert-UnrelatedPreserved $unrelated
  $passed++

  # ---------------------------------------------------------------------------
  # 2. Upgrade v3.7.1 (uncheckpointed WAL + SHM) -> v3.8 (rules=13 + second new DB) -> rollback
  #    Verifies WAL consistency preserved, stale SHM & second new DB removed, RO+RW v3.7.1 succeed.
  # ---------------------------------------------------------------------------
  $c = New-IsolatedCase 'rules13-wal-and-second-db' $true $true
  $db1 = Join-Path $c.Runtime $ledgerName1
  $db2 = Join-Path $c.Runtime $ledgerName2
  [LedgerRollbackSqlite]::SeedUncheckpointedWal($db1, 1, 2, 11, 'ev-base', 'ev-wal-only')
  Assert ([IO.File]::Exists($db1 + '-wal') -and [IO.File]::Exists($db1 + '-shm')) 'Fixture did not create WAL + SHM'
  $origDbHash = Get-RealSha256 $db1
  $origWalHash = Get-RealSha256 ($db1 + '-wal')
  $unrelated = Seed-UnrelatedBusinessState $c.Runtime
  $now = [DateTime]::UtcNow
  $global:ledgerTest_ctx = [pscustomobject]@{
    HasTask = $true; Registered = $false; Running = $false; StartStamp = $now
    Executable = $c.Executable; Runtime = $c.Runtime
    StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
    Events = (New-Object 'System.Collections.Generic.List[string]')
    KilledPids = (New-Object 'System.Collections.Generic.List[int]')
    Db1 = $db1; Db2 = $db2
    OnStopTask = $null; CimProcesses = $null; GetProcessHook = $null
    OnStartTask = {
      param($n)
      $ctx = $global:ledgerTest_ctx
      if ($n -eq 1) {
        [LedgerRollbackSqlite]::MigrateLedger($ctx.Db1, 9, 13, 'ev-v38-r13', $true)
        [LedgerRollbackSqlite]::MigrateLedger($ctx.Db2, 1, 13, 'ev-new-root', $true)
      }
    }
  }
  $err = $null
  try { & (Join-Path $c.Scripts 'install.ps1') -InstallRoot $c.InstallRoot -ShortcutPath $c.ShortcutPath | Out-Null }
  catch { $err = $_.Exception.Message }
  Assert ($err -like '*Injected post-startup doctor failure*') "Scenario 2 unexpected error: $err"
  Assert ((Get-RealSha256 $db1) -ceq $origDbHash) 'Main DB bytes changed after WAL rollback'
  Assert ([IO.File]::Exists($db1 + '-wal') -and (Get-RealSha256 ($db1 + '-wal')) -ceq $origWalHash) 'WAL bytes not consistently restored'
  Assert (-not [IO.File]::Exists($db1 + '-shm')) 'Stale -shm was not removed on rollback'
  foreach ($suffix in @('', '-wal', '-shm', '-journal')) {
    Assert (-not [IO.File]::Exists($db2 + $suffix)) "Newly created second DB file survived rollback: $suffix"
  }
  # First open READ-ONLY (as host preview does), then READ-WRITE (as worker does).
  Assert (([LedgerRollbackSqlite]::ReadAsV371($db1, $true)) -ceq 'OK rev=2 rules=11 events=ev-base,ev-wal-only') 'v3.7.1 RO open lost WAL data or failed'
  Assert (([LedgerRollbackSqlite]::ReadAsV371($db1, $false)) -ceq 'OK rev=2 rules=11 events=ev-base,ev-wal-only') 'v3.7.1 RW open lost WAL data or failed'
  Assert-UnrelatedPreserved $unrelated
  $passed++

  # ---------------------------------------------------------------------------
  # 3. Backup failure (active lock on ledger or WAL) MUST abort without touching installed files
  #    and MUST restart the stopped running task without leaking ledger filename.
  # ---------------------------------------------------------------------------
  $c = New-IsolatedCase 'backup-blocked-aborts' $true $false
  $db1 = Join-Path $c.Runtime $ledgerName1
  [LedgerRollbackSqlite]::SeedLedger($db1, 3, 11, 'ev-keep', 300)
  $origHash = Get-RealSha256 $db1
  $now = [DateTime]::UtcNow
  $global:ledgerTest_ctx = [pscustomobject]@{
    HasTask = $true; Registered = $false; Running = $false; StartStamp = $now
    Executable = $c.Executable; Runtime = $c.Runtime
    StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
    Events = (New-Object 'System.Collections.Generic.List[string]')
    KilledPids = (New-Object 'System.Collections.Generic.List[int]')
    OnStopTask = $null; OnStartTask = $null; CimProcesses = $null; GetProcessHook = $null
  }
  $externalLock = [LedgerRollbackSqlite]::OpenWriterLock($db1)
  $err = $null
  try { & (Join-Path $c.Scripts 'install.ps1') -InstallRoot $c.InstallRoot -ShortcutPath $c.ShortcutPath | Out-Null }
  catch { $err = $_.Exception.Message }
  finally { $externalLock.Dispose() }
  Assert ($err -like '*Usage ledger backup failed; installation aborted without modifying installed files*') "Backup failure did not abort cleanly: $err"
  Assert ($err -notlike "*$ledgerId1*") 'Backup error leaked ledger root hash'
  Assert ((Get-Content -LiteralPath $c.Executable -Raw).Trim() -ceq 'v3.7.1 CodexNativeQuotaPatch.next.exe') 'Backup failure overwrote helper binary'
  Assert (-not $global:ledgerTest_ctx.Registered) 'Backup failure still registered task'
  Assert ($global:ledgerTest_ctx.StartTaskCount -eq 1) 'Backup failure did not restart the previously running task'
  Assert (([LedgerRollbackSqlite]::ReadAsV371($db1, $false)) -ceq 'OK rev=3 rules=11 events=ev-keep') 'Live ledger was altered after backup failure'
  $passed++

  # ---------------------------------------------------------------------------
  # 4. Fresh install (no old DB) -> new Helper creates DB + WAL + SHM + journal -> fail -> rollback
  #    Verifies newly created DB and all sidecars are completely cleaned up.
  # ---------------------------------------------------------------------------
  $c = New-IsolatedCase 'fresh-install-cleanup' $false $true
  $db1 = Join-Path $c.Runtime $ledgerName1
  $now = [DateTime]::UtcNow
  $global:ledgerTest_ctx = [pscustomobject]@{
    HasTask = $false; Registered = $false; Running = $false; StartStamp = $now
    Executable = $c.Executable; Runtime = $c.Runtime
    StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
    Events = (New-Object 'System.Collections.Generic.List[string]')
    KilledPids = (New-Object 'System.Collections.Generic.List[int]')
    Db1 = $db1
    OnStopTask = $null; CimProcesses = $null; GetProcessHook = $null
    OnStartTask = {
      param($n)
      $ctx = $global:ledgerTest_ctx
      [LedgerRollbackSqlite]::MigrateLedger($ctx.Db1, 1, 12, 'ev-fresh', $true)
      [IO.File]::WriteAllText($ctx.Db1 + '-journal', 'stale-journal')
    }
  }
  $err = $null
  try { & (Join-Path $c.Scripts 'install.ps1') -InstallRoot $c.InstallRoot -ShortcutPath $c.ShortcutPath | Out-Null }
  catch { $err = $_.Exception.Message }
  Assert ($err -like '*Injected post-startup doctor failure*') "Scenario 4 unexpected error: $err"
  Assert ($global:ledgerTest_ctx.UnregisteredCount -eq 1) 'Fresh install rollback did not unregister new task'
  Assert (-not [IO.File]::Exists($c.Executable)) 'Fresh install rollback left helper binary'
  foreach ($suffix in @('', '-wal', '-shm', '-journal')) {
    Assert (-not [IO.File]::Exists($db1 + $suffix)) "Fresh install rollback left ledger file: $suffix"
  }
  $passed++

  # ---------------------------------------------------------------------------
  # 5. Upgrade from pre-ledger install (existing helper, NO old DB) -> new DB created -> rollback
  #    Verifies old helper restored, new DB + sidecars removed, unrelated data preserved.
  # ---------------------------------------------------------------------------
  $c = New-IsolatedCase 'pre-ledger-upgrade-cleanup' $true $true
  $db1 = Join-Path $c.Runtime $ledgerName1
  $unrelated = Seed-UnrelatedBusinessState $c.Runtime
  $now = [DateTime]::UtcNow
  $global:ledgerTest_ctx = [pscustomobject]@{
    HasTask = $true; Registered = $false; Running = $false; StartStamp = $now
    Executable = $c.Executable; Runtime = $c.Runtime
    StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
    Events = (New-Object 'System.Collections.Generic.List[string]')
    KilledPids = (New-Object 'System.Collections.Generic.List[int]')
    Db1 = $db1
    OnStopTask = $null; CimProcesses = $null; GetProcessHook = $null
    OnStartTask = {
      param($n)
      $ctx = $global:ledgerTest_ctx
      if ($n -eq 1) {
        [LedgerRollbackSqlite]::MigrateLedger($ctx.Db1, 1, 12, 'ev-first-ledger', $true)
      }
    }
  }
  $err = $null
  try { & (Join-Path $c.Scripts 'install.ps1') -InstallRoot $c.InstallRoot -ShortcutPath $c.ShortcutPath | Out-Null }
  catch { $err = $_.Exception.Message }
  Assert ($err -like '*Injected post-startup doctor failure*') "Scenario 5 unexpected error: $err"
  Assert ((Get-Content -LiteralPath $c.Executable -Raw).Trim() -ceq 'v3.7.1 CodexNativeQuotaPatch.next.exe') 'Pre-ledger helper not restored'
  foreach ($suffix in @('', '-wal', '-shm', '-journal')) {
    Assert (-not [IO.File]::Exists($db1 + $suffix)) "Upgrade without old DB left new ledger file: $suffix"
  }
  Assert-UnrelatedPreserved $unrelated
  $passed++

  # ---------------------------------------------------------------------------
  # 6. -SkipTaskRegistration (standalone self-update path):
  #    Stops orphan --usage-worker before backup, does not touch tasks, backs up ledger.
  # ---------------------------------------------------------------------------
  $c = New-IsolatedCase 'skip-task-orphan-worker' $true $false
  $db1 = Join-Path $c.Runtime $ledgerName1
  [LedgerRollbackSqlite]::SeedLedger($db1, 4, 11, 'ev-standalone', 400)
  $now = [DateTime]::UtcNow
  $global:ledgerTest_ctx = [pscustomobject]@{
    HasTask = $false; Registered = $false; Running = $false; StartStamp = $now
    Executable = $c.Executable; Runtime = $c.Runtime
    StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
    Events = (New-Object 'System.Collections.Generic.List[string]')
    KilledPids = (New-Object 'System.Collections.Generic.List[int]')
    OrphanWorkerAlive = $true
    OrphanLock = ([LedgerRollbackSqlite]::OpenWriterLock($db1))
    OnStopTask = $null; OnStartTask = $null
    CimProcesses = {
      $ctx = $global:ledgerTest_ctx
      if ($ctx.OrphanWorkerAlive) {
        return @([pscustomobject]@{
          ExecutablePath = $ctx.Executable; ProcessId = 6001; CreationDate = $ctx.StartStamp
          CommandLine = "`"$($ctx.Executable)`" --usage-worker"
        })
      }
      return @()
    }
    GetProcessHook = {
      param($Id)
      $ctx = $global:ledgerTest_ctx
      $p = [pscustomobject]@{
        Id = $Id; HasExited = $false; Handle = [IntPtr]1; StartTime = $ctx.StartStamp
        MainModule = [pscustomobject]@{ FileName = $ctx.Executable }
        MainWindowHandle = 0; MainWindowTitle = ''
      }
      $p | Add-Member ScriptMethod Kill {
        $ctx = $global:ledgerTest_ctx
        $this.HasExited = $true
        $ctx.KilledPids.Add($this.Id)
        $ctx.OrphanWorkerAlive = $false
        if ($ctx.OrphanLock) { $ctx.OrphanLock.Dispose(); $ctx.OrphanLock = $null }
      }
      $p | Add-Member ScriptMethod WaitForExit { param($ms) return $true }
      $p | Add-Member ScriptMethod Dispose {}
      return $p
    }
  }
  try {
    & (Join-Path $c.Scripts 'install.ps1') -InstallRoot $c.InstallRoot -SkipTaskRegistration | Out-Null
  } finally {
    if ($global:ledgerTest_ctx.OrphanLock) { $global:ledgerTest_ctx.OrphanLock.Dispose() }
  }
  Assert ($global:ledgerTest_ctx.KilledPids -contains 6001) '-SkipTaskRegistration did not stop orphan --usage-worker before backup'
  Assert ($global:ledgerTest_ctx.StopTaskCount -eq 0 -and -not $global:ledgerTest_ctx.Registered) '-SkipTaskRegistration touched scheduled tasks'
  Assert ((Get-Content -LiteralPath $c.Executable -Raw).Trim() -ceq 'v3.8.0 CodexNativeQuotaPatch.next.exe') '-SkipTaskRegistration did not deploy update'
  $backupFiles = @(Get-ChildItem -LiteralPath (Join-Path $c.InstallRoot 'backups') -Filter $ledgerName1 -File -Recurse)
  Assert ($backupFiles.Count -eq 1) '-SkipTaskRegistration did not create verified ledger backup'
  $passed++

  # ---------------------------------------------------------------------------
  # 7. Rollback failure (ledger locked during rollback):
  #    MUST refuse to restart old v3.7.1 helper, report Rollback also failed,
  #    preserve backup without .complete, and not leak ledger root hash.
  # ---------------------------------------------------------------------------
  $c = New-IsolatedCase 'rollback-locked-refuses-restart' $true $true
  $db1 = Join-Path $c.Runtime $ledgerName1
  [LedgerRollbackSqlite]::SeedLedger($db1, 7, 11, 'ev-r11', 700)
  $origHash = Get-RealSha256 $db1
  $now = [DateTime]::UtcNow
  $global:ledgerTest_ctx = [pscustomobject]@{
    HasTask = $true; Registered = $false; Running = $false; StartStamp = $now
    Executable = $c.Executable; Runtime = $c.Runtime
    StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
    Events = (New-Object 'System.Collections.Generic.List[string]')
    KilledPids = (New-Object 'System.Collections.Generic.List[int]')
    Db1 = $db1; RogueLock = $null
    OnStopTask = $null; CimProcesses = $null; GetProcessHook = $null
    OnStartTask = {
      param($n)
      $ctx = $global:ledgerTest_ctx
      if ($n -eq 1) {
        [LedgerRollbackSqlite]::MigrateLedger($ctx.Db1, 8, 12, 'ev-r12', $true)
        # Hold an unkillable external lock on the migrated ledger so rollback MUST fail.
        $ctx.RogueLock = [LedgerRollbackSqlite]::OpenWriterLock($ctx.Db1)
      }
    }
  }
  $err = $null
  try { & (Join-Path $c.Scripts 'install.ps1') -InstallRoot $c.InstallRoot -ShortcutPath $c.ShortcutPath | Out-Null }
  catch { $err = $_.Exception.Message }
  finally { if ($global:ledgerTest_ctx.RogueLock) { $global:ledgerTest_ctx.RogueLock.Dispose() } }
  Assert ($err -like '*Rollback also failed*Usage ledger rollback failed*') "Rollback failure was not reported: $err"
  Assert ($err -notlike "*$ledgerId1*") 'Rollback failure leaked ledger root hash'
  Assert ($global:ledgerTest_ctx.StartTaskCount -eq 1) 'Installer restarted v3.7.1 after ledger rollback failed!'
  $backupDirs = @(Get-ChildItem -LiteralPath (Join-Path $c.InstallRoot 'backups') -Directory)
  Assert ($backupDirs.Count -eq 1 -and -not [IO.File]::Exists((Join-Path $backupDirs[0].FullName '.complete'))) 'Failed rollback backup was marked complete'
  $savedLedger = Join-Path $backupDirs[0].FullName ('ledger\' + $ledgerName1)
  Assert ([IO.File]::Exists($savedLedger) -and (Get-RealSha256 $savedLedger) -ceq $origHash) 'Retained backup ledger does not match original snapshot'
  $passed++

  # ---------------------------------------------------------------------------
  # 8. Production $stopExactProcesses kills main helper BEFORE --usage-worker
  #    and catches a late-spawned worker on the next pass.
  # ---------------------------------------------------------------------------
  & {
    $src = [IO.File]::ReadAllText($installerSource)
    $start = $src.IndexOf('$stopExactProcesses = {')
    $end = $src.IndexOf('$taskActionMatches = {', $start)
    Assert ($start -ge 0 -and $end -gt $start) 'Could not locate $stopExactProcesses'
    $block = $src.Substring($start, $end - $start) + "`n& `$stopExactProcesses `$targetExe"
    $targetExe = Join-Path $testRoot 'stop-order\CodexNativeQuotaPatch.next.exe'
    $stamp = [DateTime]::UtcNow
    $state = [pscustomobject]@{
      Pass = 0
      Killed = (New-Object 'System.Collections.Generic.List[int]')
      Active = [System.Collections.Generic.HashSet[int]]::new([int[]]@(201, 100))
      SpawnedLate = $false
    }
    function Get-CimInstance {
      param($ClassName)
      $state.Pass++
      $rows = @()
      if ($state.Active.Contains(201)) {
        $rows += [pscustomobject]@{ ExecutablePath = $targetExe; ProcessId = 201; CreationDate = $stamp; CommandLine = "`"$targetExe`" --usage-worker" }
      }
      if ($state.Active.Contains(100)) {
        $rows += [pscustomobject]@{ ExecutablePath = $targetExe; ProcessId = 100; CreationDate = $stamp; CommandLine = "`"$targetExe`"" }
      }
      if ($state.Active.Contains(202)) {
        $rows += [pscustomobject]@{ ExecutablePath = $targetExe; ProcessId = 202; CreationDate = $stamp; CommandLine = "`"$targetExe`" --usage-worker" }
      }
      return $rows
    }
    function Get-Process {
      param($Id, $ErrorAction)
      $p = [pscustomobject]@{
        Id = $Id; HasExited = $false; Handle = [IntPtr]1; StartTime = $stamp
        MainModule = [pscustomobject]@{ FileName = $targetExe }
      }
      $p | Add-Member ScriptMethod Kill {
        $this.HasExited = $true
        $state.Killed.Add($this.Id)
        [void]$state.Active.Remove($this.Id)
        if ($this.Id -eq 100 -and -not $state.SpawnedLate) {
          $state.SpawnedLate = $true
          [void]$state.Active.Add(202)
        }
      }
      $p | Add-Member ScriptMethod WaitForExit { param($ms) return $true }
      $p | Add-Member ScriptMethod Dispose {}
      return $p
    }
    & ([scriptblock]::Create($block))
    Assert (($state.Killed -join ',') -ceq '100,201,202') ("Unexpected stop order: " + ($state.Killed -join ','))
  }
  $passed++

  # ---------------------------------------------------------------------------
  # 9. End-to-end root install.ps1 (offline archive) -> nested install.ps1 -> rollback
  #    Verifies both SkillRoot and InstallRoot (binary + SQLite ledger) roll back together.
  # ---------------------------------------------------------------------------
  & {
    Import-Module Microsoft.PowerShell.Archive
    $caseRoot = Join-Path $testRoot 'root-installer-e2e'
    $skillRoot = Join-Path $caseRoot 'skill-installed'
    $installRoot = Join-Path $caseRoot 'runtime-installed'
    $runtime = Join-Path $installRoot 'native-patch'
    $pkgRoot = Join-Path $caseRoot 'pkg\codex-usage-card'
    New-Item -ItemType Directory -Path $runtime, (Join-Path $installRoot 'scripts') -Force | Out-Null

    $skillRelFiles = @(
      'SKILL.md', 'agents\openai.yaml', 'scripts\install.ps1', 'scripts\doctor.ps1',
      'scripts\configure_network.ps1', 'scripts\official_shortcuts.ps1', 'scripts\uninstall.ps1',
      'assets\native-patch\CodexNativeQuotaPatch.cs', 'assets\native-patch\CodexNativeQuotaPatch.next.exe',
      'assets\native-patch\native_patch.js'
    )
    foreach ($rel in $skillRelFiles) {
      $oldPath = Join-Path $skillRoot $rel
      $newPath = Join-Path $pkgRoot $rel
      New-Item -ItemType Directory -Path (Split-Path -Parent $oldPath), (Split-Path -Parent $newPath) -Force | Out-Null
      Set-Content -LiteralPath $oldPath -Value ('v3.7.1 ' + $rel)
      Set-Content -LiteralPath $newPath -Value ('v3.8.0 ' + $rel)
    }
    foreach ($f in $fileNames) { Set-Content -LiteralPath (Join-Path $runtime $f) -Value ('v3.7.1 ' + $f) }
    Set-Content -LiteralPath (Join-Path $installRoot 'scripts\doctor.ps1') -Value 'v3.7.1 doctor'
    Set-Content -LiteralPath (Join-Path $installRoot 'scripts\official_shortcuts.ps1') -Value 'v3.7.1 shortcuts'
    Set-Content -LiteralPath (Join-Path $installRoot 'scripts\configure_network.ps1') -Value 'v3.7.1 network'

    # Embed the real updated skills/codex-usage-card/scripts/install.ps1 with an isolated mutex name
    $nestedText = [IO.File]::ReadAllText($installerSource).Replace("'Local\CodexUsageCard.OfficialShortcuts'", ("'Local\CodexUsageCard.E2E." + [Guid]::NewGuid().ToString('N') + "'"))
    [IO.File]::WriteAllText((Join-Path $pkgRoot 'scripts\install.ps1'), $nestedText, [Text.UTF8Encoding]::new($false))
    Set-Content -LiteralPath (Join-Path $pkgRoot 'scripts\official_shortcuts.ps1') -Value @'
function Install-CodexOfficialShortcuts { param($InstallRoot, $BackupDirectory) [pscustomobject]@{Status='NotFound';ConfiguredCount=0;AlreadyConfiguredCount=0;Paths=@()} }
function Undo-CodexOfficialShortcutInstall { param($Transaction) }
function Limit-CodexBackups { param($InstallRoot, $Keep = 5) }
'@
    Set-Content -LiteralPath (Join-Path $pkgRoot 'scripts\doctor.ps1') -Value "param(`$TaskName, `$InstallRoot); throw 'Injected e2e doctor failure'"

    $zipPath = Join-Path $caseRoot 'codex-usage-card.skill.zip'
    Compress-Archive -Path $pkgRoot -DestinationPath $zipPath
    $zipSha = Get-RealSha256 $zipPath
    $rootInstallerCopy = Join-Path $caseRoot 'install.ps1'
    $rootText = [IO.File]::ReadAllText((Join-Path $workspace 'install.ps1'))
    $rootText = [regex]::Replace($rootText, "\`$expectedSha256 = '[0-9A-Fa-f]{64}'", ("`$expectedSha256 = '{0}'" -f $zipSha), 1)
    [IO.File]::WriteAllText($rootInstallerCopy, $rootText, [Text.UTF8Encoding]::new($false))

    $db1 = Join-Path $runtime $ledgerName1
    [LedgerRollbackSqlite]::SeedLedger($db1, 10, 11, 'ev-e2e-old', 1000)
    $origHash = Get-RealSha256 $db1
    $now = [DateTime]::UtcNow
    $global:ledgerTest_ctx = [pscustomobject]@{
      HasTask = $true; Registered = $false; Running = $false; StartStamp = $now
      Executable = (Join-Path $runtime 'CodexNativeQuotaPatch.next.exe'); Runtime = $runtime
      StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
      Events = (New-Object 'System.Collections.Generic.List[string]')
      KilledPids = (New-Object 'System.Collections.Generic.List[int]')
      Db1 = $db1
      OnStopTask = $null; CimProcesses = $null; GetProcessHook = $null
      OnStartTask = {
        param($n)
        $ctx = $global:ledgerTest_ctx
        if ($n -eq 1) {
          [LedgerRollbackSqlite]::MigrateLedger($ctx.Db1, 11, 12, 'ev-e2e-new', $true)
        }
      }
    }
    $err = $null
    try { & $rootInstallerCopy -SkillRoot $skillRoot -InstallRoot $installRoot -ArchivePath $zipPath | Out-Null }
    catch { $err = $_.Exception.Message }
    Assert ($err -like '*Injected e2e doctor failure*') "Root installer E2E unexpected error: $err"
    Assert ((Get-Content -LiteralPath (Join-Path $skillRoot 'SKILL.md') -Raw).Trim() -ceq 'v3.7.1 SKILL.md') 'SkillRoot was not rolled back'
    Assert ((Get-Content -LiteralPath (Join-Path $runtime 'CodexNativeQuotaPatch.next.exe') -Raw).Trim() -ceq 'v3.7.1 CodexNativeQuotaPatch.next.exe') 'Runtime binary was not rolled back'
    Assert ((Get-RealSha256 $db1) -ceq $origHash) 'E2E ledger was not rolled back'
    Assert (-not [IO.File]::Exists($db1 + '-wal') -and -not [IO.File]::Exists($db1 + '-shm')) 'E2E left stale sidecars'
    Assert (([LedgerRollbackSqlite]::ReadAsV371($db1, $false)) -ceq 'OK rev=10 rules=11 events=ev-e2e-old') 'E2E v3.7.1 read failed after rollback'
  }
  $passed++

  # ---------------------------------------------------------------------------
  # Rules 13 -> 14 upgrade with uncheckpointed WAL rollback & post-rollback write
  # ---------------------------------------------------------------------------
  & {
    $case = New-IsolatedCase 'rules13-to-14-wal-rollback'
    $db = Join-Path $case.Runtime $ledgerName1
    [LedgerRollbackSqlite]::SeedUncheckpointedWal($db, 20, 21, 13, 'ev-r13-base', 'ev-r13-wal')
    $now = [DateTime]::UtcNow
    $global:ledgerTest_ctx = [pscustomobject]@{
      HasTask = $true; Registered = $false; Running = $false; StartStamp = $now
      Executable = $case.Executable; Runtime = $case.Runtime
      StopTaskCount = 0; StartTaskCount = 0; UnregisteredCount = 0; RestoredXml = $null
      Events = (New-Object 'System.Collections.Generic.List[string]')
      KilledPids = (New-Object 'System.Collections.Generic.List[int]')
      Db = $db
      OnStopTask = $null; CimProcesses = $null; GetProcessHook = $null
      OnStartTask = {
        param($n)
        $ctx = $global:ledgerTest_ctx
        if ($n -eq 1) {
          [LedgerRollbackSqlite]::MigrateLedger($ctx.Db, 22, 14, 'ev-r14-migrated', $true)
        }
      }
    }
    $err = $null
    try { & (Join-Path $case.Scripts 'install.ps1') -InstallRoot $case.InstallRoot -ShortcutPath $case.ShortcutPath | Out-Null }
    catch { $err = $_.Exception.Message }
    Assert ($err -like '*Injected post-startup doctor failure*') "Rules 13->14 rollback unexpected error: $err"
    Assert (([LedgerRollbackSqlite]::ReadAsRules($db, 13, $false)) -ceq 'OK rev=21 rules=13 events=ev-r13-base,ev-r13-wal') 'Rules 13 rollback lost WAL-committed data or left rules 14'
    [LedgerRollbackSqlite]::MigrateLedger($db, 22, 13, 'ev-r13-new', $false)
    Assert (([LedgerRollbackSqlite]::ReadAsRules($db, 13, $true)) -ceq 'OK rev=22 rules=13 events=ev-r13-base,ev-r13-new,ev-r13-wal') 'Old rules 13 could not append new log after rollback'
  }
  $passed++

  & {
    $case=New-IsolatedCase 'previous-real-worker'
    $worker=Join-Path $workspace 'skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe'
    $seed=if ($PreviousHelper) { $PreviousHelper } else { $worker }
    Copy-Item -LiteralPath $seed -Destination $case.Executable -Force
    Copy-Item -LiteralPath $worker -Destination $case.Assets -Force
    $fixtureHome=Join-Path $case.CaseRoot 'home'
    $sessions=New-Item -ItemType Directory -Path "$fixtureHome\sessions" -Force
    $sample=@'
{"timestamp":"2026-12-22T11:01:00Z","type":"session_meta","payload":{"id":"fixture-one","model_provider":"openai","account_scoped":true,"creator_account_id":"fixture"}}
{"timestamp":"2026-12-22T11:02:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"cached_input_tokens":0,"output_tokens":0,"total_tokens":30},"last_token_usage":{"input_tokens":30,"cached_input_tokens":0,"output_tokens":0,"total_tokens":30}},"rate_limits":{"limit_id":"codex","plan_type":"pro"}}}
'@
    [IO.File]::WriteAllText("$sessions\first.jsonl",$sample+[char]10)
    Assert ((Invoke-RollbackScan $case.Executable $fixtureHome).Events -eq 1) 'Missing initial event'
    $db=(Get-ChildItem -LiteralPath $case.Runtime -Filter 'machine-usage.*.v1.sqlite').FullName
    $before=[LedgerRollbackSqlite]::ReadAsRules($db,24,$true)
    if ($PreviousHelper) {
      Assert ($before -match ' rules=(14|15|16|17|18|19|20|21|22|23) ') 'Expected a worker with ledger rules 14 through 23'
      $oldRules=[int]$Matches[1]
    } else {
      Assert ($before -match ' rules=24 ') 'Unexpected current ledger rules'
      $oldRules=23
    }
    [LedgerRollbackSqlite]::StagePreviousWal($db,$oldRules)
    $expected=$before.Replace('rules=24',"rules=$oldRules")
    Assert (([LedgerRollbackSqlite]::ReadAsRules($db,$oldRules,$true)) -ceq $expected) 'Failed to stage previous WAL'
    $calRoot=Join-Path $case.Runtime ('account-calibration\' + ('B' * 43))
    $calFiles=@('team-rates.json','plan-changes.json','pro200\rolling-v1.json','pro200\weekly-1800000000.json','pro200\prices-1799395200.json','plus\rolling-legacy-v1.json')
    foreach($name in $calFiles) {
      $target=Join-Path $calRoot $name
      [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
      [IO.File]::WriteAllText($target,'{"snapshot":"previous"}')
    }
    [IO.File]::WriteAllText((Join-Path $calRoot 'pro200\notes.json'),'keep')
    [void][IO.Directory]::CreateDirectory((Join-Path $calRoot 'pro100'))
    $newAccount=Join-Path $case.Runtime ('account-calibration\' + ('C' * 43))
    $global:ledgerTest_ctx = [pscustomobject]@{
      HasTask=$true; Registered=$false; Running=$false; StartStamp=[DateTime]::UtcNow
      Executable=$case.Executable; Runtime=$case.Runtime; FixtureHome=$fixtureHome; Db=$db
      Calibration=$calRoot; CalibrationFiles=$calFiles; NewAccount=$newAccount
      StopTaskCount=0; StartTaskCount=0; UnregisteredCount=0; RestoredXml=$null
      Events=(New-Object 'System.Collections.Generic.List[string]')
      KilledPids=(New-Object 'System.Collections.Generic.List[int]')
      CimProcesses=$null; GetProcessHook=$null; Migrated=$false
      ExecutableLock=$null; LockReleased=$false
      OnStopTask={
        $ctx=$global:ledgerTest_ctx
        if ($ctx.Migrated) {
          # A reader outlives the failed startup. Release it on the first rollback wait.
          $ctx.ExecutableLock=[IO.File]::Open($ctx.Executable,'Open','Read','Read')
        }
      }
      OnStartTask={
        param($n)
        $ctx=$global:ledgerTest_ctx
        if ($n -eq 1) {
          $result=Invoke-RollbackScan $ctx.Executable $ctx.FixtureHome
          $ctx.Migrated=$result.Events -eq 1 -and $result.Tokens -eq 30 -and [LedgerRollbackSqlite]::ReadAsRules($ctx.Db,24,$true) -match ' rules=24 '
          foreach($name in $ctx.CalibrationFiles) {
            [IO.File]::WriteAllText((Join-Path $ctx.Calibration $name),'{"snapshot":"updated"}')
          }
          [IO.File]::WriteAllText((Join-Path $ctx.Calibration 'pro200\early-1800000001.json'),'{}')
          [IO.File]::WriteAllText((Join-Path $ctx.Calibration 'pro200\prices-1800000001.json'),'{}')
          [void][IO.Directory]::CreateDirectory((Join-Path $ctx.Calibration 'pro500'))
          [IO.File]::WriteAllText((Join-Path $ctx.Calibration 'pro500\rolling-v1.json'),'{}')
          $partial='pro500\rolling-v1.json.' + [guid]::NewGuid().ToString('N')
          foreach ($ext in '.tmp','.bak') { [IO.File]::WriteAllText((Join-Path $ctx.Calibration ($partial + $ext)),'incomplete') }
          [void][IO.Directory]::CreateDirectory((Join-Path $ctx.NewAccount 'pro100'))
          [void][IO.Directory]::CreateDirectory((Join-Path $ctx.NewAccount 'pro200'))
          [IO.File]::WriteAllText((Join-Path $ctx.NewAccount 'plan-changes.json'),'[{"Plan":"pro200","At":0}]')
          [IO.File]::WriteAllText((Join-Path $ctx.NewAccount 'membership.json'),'keep')
          [IO.File]::WriteAllText((Join-Path $ctx.NewAccount 'pro200\notes.json'),'keep')
          [IO.File]::WriteAllText((Join-Path $ctx.NewAccount 'pro200\notes.tmp'),'keep')
        }
      }
    }
    $err=$null
    try { & (Join-Path $case.Scripts 'install.ps1') -InstallRoot $case.InstallRoot -ShortcutPath $case.ShortcutPath | Out-Null }
    catch { $err=$_.Exception.Message }
    finally { if ($global:ledgerTest_ctx.ExecutableLock) { $global:ledgerTest_ctx.ExecutableLock.Dispose() } }
    Assert ($err -like '*Injected post-startup doctor failure*' -and $global:ledgerTest_ctx.Migrated) "Expected worker migration before installation failure. $err"
    Assert ($err -like 'Installation failed; previous files and task restored:*') "Installer did not complete rollback. $err"
    Assert $global:ledgerTest_ctx.LockReleased 'Rollback did not wait for the transient executable lock'
    Assert ((Get-RealSha256 $case.Executable) -eq (Get-RealSha256 $seed)) 'Wrong worker restored'
    $restored=[LedgerRollbackSqlite]::ReadAsRules($db,$oldRules,$true)
    Assert ($restored -ceq $expected) "Rule $oldRules ledger differs after rollback. Expected [$expected], got [$restored]. $err"
    foreach($name in $calFiles) {
      Assert ([IO.File]::ReadAllText((Join-Path $calRoot $name)) -ceq '{"snapshot":"previous"}') "Rollback lost calibration state $name"
    }
    Assert (-not [IO.File]::Exists((Join-Path $calRoot 'pro200\early-1800000001.json'))) 'Rollback left a new cycle quote in the previous version'
    Assert (-not [IO.File]::Exists((Join-Path $calRoot 'pro200\prices-1800000001.json'))) 'Rollback left display prices from the failed startup'
    Assert ([IO.Directory]::Exists((Join-Path $calRoot 'pro100'))) 'Rollback must preserve pre-existing empty plan directories'
    Assert (-not [IO.Directory]::Exists((Join-Path $calRoot 'pro500'))) 'Rollback left false Pro500 plan evidence after moving the new book'
    Assert (-not [IO.Directory]::Exists((Join-Path $newAccount 'pro100'))) 'Rollback left an empty plan created during startup'
    Assert (-not [IO.File]::Exists((Join-Path $newAccount 'plan-changes.json'))) 'Rollback left a new plan history in the previous version'
    Assert ([IO.File]::ReadAllText((Join-Path $newAccount 'membership.json')) -ceq 'keep') 'Rollback removed a membership boundary'
    Assert ([IO.File]::ReadAllText((Join-Path $newAccount 'pro200\notes.json')) -ceq 'keep') 'Rollback removed a user file in a new directory'
    Assert ([IO.File]::ReadAllText((Join-Path $newAccount 'pro200\notes.tmp')) -ceq 'keep') 'Rollback removed unrelated temporary files'
    Assert ([IO.File]::ReadAllText((Join-Path $calRoot 'pro200\notes.json')) -ceq 'keep') 'Rollback changed an unrelated file'
    [IO.File]::WriteAllText("$sessions\later.jsonl",$sample.Replace('fixture-one','fixture-two').Replace('11:02','11:04')+[char]10)
    $again=Invoke-RollbackScan $case.Executable $fixtureHome
    Assert ($again.Events -eq 2 -and $again.Tokens -eq 60) 'Restored worker failed to append the next log'
    if ($PreviousHelper) {
      Assert (([LedgerRollbackSqlite]::ReadAsRules($db,$oldRules,$true)) -match " rules=$oldRules ") 'Restored worker changed rules'
      Write-Output "Verified with the previous rule $oldRules executable."
    }
  }
  $passed++
  Write-Output ("Ledger rollback regressions: {0} scenarios passed, 0 failed." -f $passed)
} finally {
  Remove-Variable -Name ledgerTest_ctx -Scope Global -ErrorAction SilentlyContinue
  $resolved = [IO.Path]::GetFullPath($testRoot)
  if (-not $resolved.StartsWith($workspace + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe test cleanup path' }
  if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
