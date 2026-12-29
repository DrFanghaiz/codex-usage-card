"""Replay an explicit offline Plus snapshot. Never locate a running installation."""
import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
EXE = "CodexNativeQuotaPatch.next.exe"
MODEL = "gpt-6.2-sol"
UTC = timezone.utc


def instant(ticks):
    if not ticks:
        return None
    return (datetime(1, 1, 1, tzinfo=UTC) + timedelta(microseconds=ticks // 10)).astimezone().isoformat()


def inspect(db, key):
    with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as c:
        if c.execute("PRAGMA quick_check").fetchone() != ("ok",):
            raise ValueError("SQLite quick_check failed")
        rev, rules = c.execute("SELECT rev,rules FROM meta").fetchone()
        if rules not in (23, 24) or c.execute("SELECT 1 FROM staging UNION ALL SELECT 1 FROM scan_errors").fetchone():
            raise ValueError("Expected a completed rule 23 or 24 ledger")
        count, tokens = c.execute("SELECT count(*),coalesce(sum(input+output),0) FROM events WHERE owner=?", (key,)).fetchone()
        opened = c.execute("SELECT untilAt FROM gaps WHERE at=0 AND untilAt>0 AND (scope IS NULL OR scope=?) ORDER BY untilAt", (key,))
        summary = dict(revision=rev, rules=rules, ownedEvents=count, ownedTokens=tokens,
                       openRows=[instant(t) for t, in opened])
        if rules == 24:
            rows = c.execute("""SELECT d.at,d.untilAt,d.kind,d.reason,d.attribution FROM baseline_diag d
                WHERE EXISTS (SELECT 1 FROM gaps g WHERE g.family=d.family AND g.at=d.at AND g.untilAt=d.untilAt
                AND (g.scope IS NULL OR g.scope=?)) ORDER BY d.untilAt,d.at,d.kind""", (key,))
            summary["baselines"] = [dict(since=instant(a), until=instant(b), kind=k, reason=r, scope=s)
                                    for a, b, k, r, s in rows]
        # Compare every stored event and the evidence used for attribution without
        # including any keys, file names, or account hashes in the output.
        events = {k: hashlib.sha256(repr(values).encode()).digest() for k, *values in c.execute("SELECT * FROM events")}
        evidence = {table: set(c.execute("SELECT * FROM " + table)) for table in ("evidence", "breaks")}
    return summary, events, evidence


def book_summary(file):
    if not file.exists():
        return None
    book = json.loads(file.read_text(encoding="utf-8-sig"))
    result = {}
    for name in ("Days", "SuspendedDays", "Holdouts", "SuspendedHoldouts"):
        rows = book.get(name, [])
        focus = [r for r in rows if r["Model"] == MODEL]
        result[name] = dict(records=len(rows), proven=sum(bool(r.get("Proof")) for r in rows),
                            modelDays=len({r["Day"] for r in focus}), modelPp=sum(r["EffectivePoints"] for r in focus))
        if name.startswith("Suspended"):
            result[name]["intervals"] = [
                dict(first=instant(row["First"]), last=instant(row["Last"]), proof=bool(row.get("Proof")),
                     focus=row["Model"] == MODEL, reason=row.get("PauseReason") or "legacy") for row in rows
            ]
    result["forecasts"] = len(book["Forecasts"])
    result["model"] = MODEL
    result["lastForecast"] = next(({k: row[k] for k in ("Days", "Points", "Weekly", "RecentWeight", "HistoryWeight", "DialWeight")}
        for row in reversed(book["Forecasts"]) if row["Model"] == MODEL and row["Start"] == book["CycleStart"]
        and row["Reset"] == book["CycleReset"]), None)
    result["lastPredictionAt"] = instant(max((r["At"] for r in book["Forecasts"]), default=0))
    return result


def replay(src, assets, root, at, account):
    ledgers = list(src.glob("machine-usage.*.v1.sqlite"))
    if len(ledgers) != 1 or any((src / f).exists() for f in (EXE, "auth.json", "sync-config.json")):
        raise ValueError("Select a snapshot directory containing one backup, not a live install")
    accounts = [p for p in (src / "account-calibration").iterdir()
                if re.fullmatch(r"[\w-]{43}", p.name, re.ASCII) and (p / "plus").is_dir()
                and (not account or p.name == account)]
    if len(accounts) != 1:
        raise ValueError("Select a single Plus calibration folder using --account")
    account_dir = accounts[0]
    key = account_dir.name.replace("-", "+").replace("_", "/") + "="
    home = root / "home"
    home.mkdir()
    env = dict(os.environ, CODEX_HOME=str(home), TEMP=str(root), TMP=str(root))

    def run(args, data=None):
        proc = subprocess.run(args, cwd=root, env=env, input=data, capture_output=True, timeout=300,
                              creationflags=subprocess.CREATE_NO_WINDOW)
        if proc.returncode:
            raise RuntimeError(Path(args[0]).name + " failed, exit " + str(proc.returncode))
        return proc.stdout.decode("utf-8-sig")

    for filename in (EXE, "native_patch.js"):
        shutil.copyfile(assets / filename, root / filename)
    # Ask the packaged worker for an empty local ledger, so the ledger identity
    # matches the isolated CODEX_HOME even when the backup came from another path.
    def scan():
        raw = run([str(root / EXE), "--usage-worker"], b'{"kind":"ledger-scan","key":null}\n-\n-\n')
        if not json.loads(raw.splitlines()[0]).get("complete"):
            raise ValueError("Worker reported incomplete scan")

    scan()
    db, = root.glob("machine-usage.*.v1.sqlite")
    with closing(sqlite3.connect(ledgers[0].as_uri() + "?mode=ro", uri=True)) as source, closing(sqlite3.connect(db)) as target:
        source.backup(target)
    before, events, auth = inspect(db, key)
    # All official histories are needed to detect login switches. Only copy
    # recognized sample files, never auth, sync configuration or session logs.
    for f in (src / "account-usage-history").rglob("*.jsonl"):
        relative = f.relative_to(src)
        if re.fullmatch(r"account-usage-history/[\w-]{43}/(?:clock-\d{8}-\d{19}/)?\d{4}-\d\d-\d\d\.jsonl", relative.as_posix(), re.ASCII):
            (root / relative.parent).mkdir(parents=True, exist_ok=True)
            shutil.copyfile(f, root / relative)
    if not (root / "account-usage-history" / account_dir.name).is_dir():
        raise ValueError("Missing official history for the selected account")
    scan()
    after, current, auth_now = inspect(db, key)
    if after["rules"] != 24:
        raise ValueError("Helper did not upgrade to rule 24")
    report = dict(at=at.isoformat(), before=before, after=after, sameLoginEvidence=auth == auth_now,
                  removed=len(events.keys() - current.keys()), added=len(current.keys() - events.keys()),
                  changed=sum(events[k] != current[k] for k in events.keys() & current.keys()))
    if auth != auth_now:
        report["unverified"] = "Authentication evidence changed. Check that all official histories match the backup."
        return report

    cal = root / account_dir.relative_to(src)
    (cal / "plus").mkdir(parents=True)
    for f in (account_dir / "plus").glob("*.json"):
        if re.fullmatch(r"(?:rolling(?:-legacy)?-v1|(?:early|weekly|in_cycle|prices)-\d+)\.json", f.name):
            shutil.copyfile(f, cal / "plus" / f.name)
    for name in ("membership.json", "plan-changes.json"):
        if (account_dir / name).is_file():
            shutil.copyfile(account_dir / name, cal / name)
    book = cal / "plus" / "rolling-v1.json"
    report["priorBook"] = book_summary(book)
    if report["priorBook"] and report["priorBook"]["lastPredictionAt"] and datetime.fromisoformat(report["priorBook"]["lastPredictionAt"]) > at:
        report["unverified"] = "Later forecasts exist. Use a time-matched snapshot."
        return report
    if not (src / "modeldial-state.json").is_file():
        report["unverified"] = "ModelDial snapshot missing. Ledger diagnostics only."
        return report
    shutil.copyfile(src / "modeldial-state.json", root / "modeldial-state.json")
    (root / "replay.json").write_text(json.dumps(dict(key=key, at=at.isoformat())), encoding="ascii")
    compiler = Path(os.environ["WINDIR"]) / "Microsoft.NET/Framework64/v4.0.30319/csc.exe"
    run([str(compiler), "/nologo", "/r:System.Web.Extensions.dll", "/out:PlusReplay.exe", str(HERE / "PlusReplay.cs")])
    run([str(root / "PlusReplay.exe")])
    report["currentBook"] = book_summary(book)
    report["usage"] = json.loads(run(["node.exe", str(HERE / "plus_pricing.cjs")]))
    return report


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--snapshot", type=Path, required=True)
    cli.add_argument("--assets", type=Path, default=HERE / "../../skills/codex-usage-card/assets/native-patch")
    cli.add_argument("--at", type=datetime.fromisoformat, required=True, help="ISO date/time with offset on the same machine")
    cli.add_argument("--account", help="Local folder name if more than one Plus account is present")
    cli.add_argument("--work-root", type=Path)
    args = cli.parse_args()
    if args.at.tzinfo is None or args.at.utcoffset() != args.at.astimezone().utcoffset():
        cli.error("Use the local UTC offset for --at")
    parents = [args.work_root] if args.work_root else [Path(tempfile.gettempdir()), Path(os.environ["LOCALAPPDATA"]) / "Temp"]
    parent = next((p.resolve() for p in parents if p.is_dir() and len(str(p.resolve())) <= 97), None)
    if parent is None:
        cli.error("Choose a short existing folder with --work-root")
    with tempfile.TemporaryDirectory(prefix="r24-", dir=parent) as scratch:
        root = Path(scratch).resolve()
        if root.parent != parent:
            raise RuntimeError("Unexpected working directory")
        report = replay(args.snapshot.resolve(), args.assets.resolve(), root, args.at, args.account)
    print(json.dumps(report, indent=2, allow_nan=False))
    if report.get("unverified"):
        raise SystemExit(2)


if __name__ == "__main__":
    main()
