using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

internal static partial class CodexNativeQuotaPatch
{
    private static partial class LocalUsage
    {
        // Each worker owns its connection. Keep statement bindings alive only until
        // SQLite has made its copy, and let close_v2 wait for outstanding statements.
        private sealed class LedgerDb : SafeHandleZeroOrMinusOneIsInvalid
        {
            private const string Library = "winsqlite3.dll";
            private const CallingConvention Cdecl = CallingConvention.Cdecl;
            private static readonly IntPtr Transient = new IntPtr(-1);

            public LedgerDb(string path, bool readOnly = false) : base(true)
            {
                const int read = 1, write = 2, create = 4;
                try
                {
                    IntPtr db;
                    int rc = sqlite3_open_v2(Encoding.UTF8.GetBytes(path + "\0"), out db, readOnly ? read : write | create, IntPtr.Zero);
                    SetHandle(db);
                    Check(rc);
                    Check(sqlite3_busy_timeout(this, 3000));
                    if (!readOnly)
                    {
                        // A new ledger touches several short indexes per commit.
                        // Existing WAL databases retain their original page size.
                        if (new FileInfo(path).Length==0) Exec("PRAGMA page_size=2048");
                        using (var mode = Prepare("PRAGMA journal_mode=WAL"))
                            if (!mode.Step() || mode.Text(0) != "wal") throw new IOException("Usage ledger requires WAL");
                        Exec("PRAGMA synchronous=FULL");
                    }
                    Exec("PRAGMA temp_store=MEMORY; PRAGMA cache_size=-2048; PRAGMA foreign_keys=ON");
                }
                catch (DllNotFoundException ex) { Dispose(); throw new IOException("System SQLite unavailable", ex); }
                catch (EntryPointNotFoundException ex) { Dispose(); throw new IOException("System SQLite incompatible", ex); }
                catch { Dispose(); throw; }
            }

            protected override bool ReleaseHandle() { return sqlite3_close_v2(handle) == 0; }

            private void Check(int rc)
            {
                if (rc != 0)
                    throw new IOException("Usage ledger SQLite error " + rc + (IsInvalid ? "" : ": " + Marshal.PtrToStringUni(sqlite3_errmsg16(this))));
            }

            // Only static SQL goes through exec. Bind all log data in prepared statements.
            public void Exec(string sql)
            {
                Check(sqlite3_exec(this, Encoding.UTF8.GetBytes(sql + "\0"), IntPtr.Zero, IntPtr.Zero, IntPtr.Zero));
            }
            public Statement Prepare(string sql) { return new Statement(this, sql); }

            public sealed class Statement : SafeHandleZeroOrMinusOneIsInvalid
            {
                private readonly LedgerDb db;
                private readonly int parameters;
                private bool done;
                internal Statement(LedgerDb db, string sql) : base(true)
                {
                    this.db = db;
                    IntPtr stmt;
                    db.Check(sqlite3_prepare16_v2(db, sql, sql.Length * 2, out stmt, IntPtr.Zero));
                    SetHandle(stmt);
                    if (IsInvalid) throw new ArgumentException("Empty SQL statement");
                    parameters = sqlite3_bind_parameter_count(this);
                }

                protected override bool ReleaseHandle()
                {
                    // finalize also returns the previous step error, already reported by Step().
                    sqlite3_finalize(handle);
                    return true;
                }

                public Statement Bind(params object[] args)
                {
                    if (args == null) args = new object[] { null };
                    if (args.Length != parameters) throw new ArgumentException("Wrong number of SQL parameters");
                    // reset reports the last step result. Every slot is replaced below.
                    sqlite3_reset(this);
                    done = false;
                    for (int i = 1; i <= parameters; i++)
                    {
                        object value = args[i - 1];
                        int rc;
                        if (value == null) rc = sqlite3_bind_null(this, i);
                        else if (value is string)
                        {
                            var text = (string)value;
                            rc = sqlite3_bind_text16(this, i, text, checked(text.Length * 2), Transient);
                        }
                        else if (value is byte[])
                        {
                            var bytes = (byte[])value;
                            rc = bytes.Length == 0 ? sqlite3_bind_zeroblob(this, i, 0) :
                                sqlite3_bind_blob(this, i, bytes, bytes.Length, Transient);
                        }
                        else if (value is double || value is float) rc = sqlite3_bind_double(this, i, Convert.ToDouble(value));
                        else if (value is long || value is int || value is bool || value is byte || value is short)
                            rc = sqlite3_bind_int64(this, i, Convert.ToInt64(value));
                        else throw new ArgumentException("Unsupported SQL parameter type " + value.GetType().Name);
                        db.Check(rc);
                    }
                    return this;
                }
                public bool Step()
                {
                    if (done) return false;
                    int rc = sqlite3_step(this);
                    if (rc == 100) return true; // SQLITE_ROW
                    done = true;
                    if (rc != 101) db.Check(rc); // SQLITE_DONE
                    return false;
                }
                public void Run(params object[] args)
                {
                    if (Bind(args).Step()) throw new InvalidOperationException("Unexpected SQL result row");
                }
                public bool Null(int col) { return sqlite3_column_type(this, col) == 5; }
                public long Int(int col) { return sqlite3_column_int64(this, col); }
                public double Real(int col) { return sqlite3_column_double(this, col); }
                public string Text(int col)
                {
                    IntPtr p = sqlite3_column_text16(this, col);
                    return p == IntPtr.Zero ? null : Marshal.PtrToStringUni(p, sqlite3_column_bytes16(this, col) / 2);
                }
                public byte[] Blob(int col)
                {
                    if (Null(col)) return null;
                    IntPtr p = sqlite3_column_blob(this, col);
                    var bytes = new byte[sqlite3_column_bytes(this, col)];
                    if (bytes.Length != 0) Marshal.Copy(p, bytes, 0, bytes.Length);
                    return bytes;
                }
            }

            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_open_v2(byte[] path, out IntPtr db, int flags, IntPtr vfs);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_close_v2(IntPtr db);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern IntPtr sqlite3_errmsg16(LedgerDb db);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_busy_timeout(LedgerDb db, int ms);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_exec(LedgerDb db, byte[] sql, IntPtr callback, IntPtr context, IntPtr error);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true, CharSet=CharSet.Unicode)]
            private static extern int sqlite3_prepare16_v2(LedgerDb db, string sql, int size, out IntPtr stmt, IntPtr tail);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_bind_parameter_count(Statement stmt);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_bind_null(Statement stmt, int index);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_bind_int64(Statement stmt, int index, long value);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_bind_double(Statement stmt, int index, double value);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true, CharSet=CharSet.Unicode)]
            private static extern int sqlite3_bind_text16(Statement stmt, int index, string value, int size, IntPtr destructor);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_bind_blob(Statement stmt, int index, byte[] value, int size, IntPtr destructor);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_bind_zeroblob(Statement stmt, int index, int size);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_reset(Statement stmt);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_step(Statement stmt);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_finalize(IntPtr stmt);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_column_type(Statement stmt, int col);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern long sqlite3_column_int64(Statement stmt, int col);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern double sqlite3_column_double(Statement stmt, int col);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern IntPtr sqlite3_column_text16(Statement stmt, int col);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_column_bytes16(Statement stmt, int col);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern IntPtr sqlite3_column_blob(Statement stmt, int col);
            [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library, CallingConvention=Cdecl, ExactSpelling=true)]
            private static extern int sqlite3_column_bytes(Statement stmt, int col);
        }
    }
}
