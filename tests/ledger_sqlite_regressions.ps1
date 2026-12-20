# Exercise the system SQLite ABI in Windows PowerShell and PowerShell 7.
$ErrorActionPreference = 'Stop'
$source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../native-patch/helper/LedgerSqlite.cs'))
$source += @'

internal static partial class CodexNativeQuotaPatch
{
    public static void Test(string path) { LocalUsage.Test(path); }
    private static partial class LocalUsage
    {
        private static void Check(bool passed, string message)
        {
            if (!passed) throw new InvalidDataException(message);
        }
        private static void Reject(Action operation)
        {
            try { operation(); }
            catch (IOException) { return; }
            throw new InvalidDataException("Expected SQLite error");
        }
        public static void Test(string path)
        {
            Reject(() => new LedgerDb(path, true).Dispose());
            Check(!File.Exists(path), "Read-only mode created a database");
            const string value = "a\0\u4f7f\ud83d\udc08'--";
            using (var writer = new LedgerDb(path))
            {
                writer.Exec("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, payload BLOB, amount REAL, flag INTEGER); BEGIN IMMEDIATE;");
                using (var insert = writer.Prepare("INSERT INTO t VALUES(?,?,?,?,?)"))
                {
                    byte[] payload = {0, 1, 255};
                    insert.Bind(long.MaxValue, value, payload, 1.25, true);
                    payload[1] = 0;
                    Check(!insert.Step() && !insert.Step(), "Statement ran twice");
                    Reject(() => insert.Run(long.MaxValue, value, payload, 1.25, true));
                    insert.Run(2, null, null, null, false);
                    insert.Run(3, "", new byte[0], 0.0, (byte)1);
                }
                writer.Exec("COMMIT;");
                using (var reader = new LedgerDb(path, true))
                using (var query = reader.Prepare("SELECT * FROM t WHERE id=?"))
                {
                    Check(query.Bind(long.MaxValue).Step() && query.Int(0) == long.MaxValue && query.Text(1) == value &&
                        query.Blob(2)[1] == 1 && query.Real(3) == 1.25 && query.Int(4) == 1, "Values did not round-trip");
                    Check(query.Bind(2).Step() && query.Text(1) == null && query.Blob(2) == null &&
                        query.Null(3) && query.Int(4) == 0, "Null values");
                    Check(query.Bind(3).Step() && query.Text(1) == "" && query.Blob(2).Length == 0 && !query.Step(), "Empty values");
                    Reject(() => reader.Exec("DELETE FROM t;"));
                    reader.Exec("BEGIN;");
                    Check(query.Bind(2).Step(), "Snapshot missing");
                    writer.Exec("DELETE FROM t WHERE id=2;");
                    Check(query.Bind(2).Step() && !query.Step(), "Torn read");
                    reader.Exec("COMMIT;");
                    Check(!query.Bind(2).Step(), "Stale snapshot");
                }
                writer.Exec("BEGIN IMMEDIATE; DELETE FROM t;");
            }
            using (var reader = new LedgerDb(path, true))
            using (var rows = reader.Prepare("SELECT count(*) FROM t"))
                Check(rows.Step() && rows.Int(0) == 2, "Uncommitted transaction survived close");
        }
    }
}
public class LedgerSqliteTests { public static void Run(string path) { CodexNativeQuotaPatch.Test(path); } }
'@
Add-Type -TypeDefinition $source
$stage = Join-Path ([IO.Path]::GetTempPath()) ('ledger-test-' + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $stage
$db = Join-Path $stage ("sample-$([char]0x4f7f).sqlite")
try {
    [LedgerSqliteTests]::Run($db)
    Write-Host 'SQLite bindings, WAL snapshots, read-only access and rollback passed'
} finally {
    foreach ($suffix in @('', '-wal', '-shm', '-journal')) {
        $path = $db + $suffix
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    [IO.Directory]::Delete($stage)
}
