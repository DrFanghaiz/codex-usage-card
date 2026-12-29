"""Compare public weekly reference coverage. Never read client state or produce prices."""
import argparse
from datetime import date, datetime, timezone
import http.client
import json
from pathlib import Path
import re
import tempfile
from urllib.parse import urlsplit


ENDPOINTS = {
    "aicharts": "https://aicharts.io/api/subscriptions",
    "valuerank": "https://valuerank.alolabs.dev/data/plans.json",
}
DEFAULT_CACHE = Path(__file__).resolve().parents[2] / ".runtime-test" / "reference-audit"
LIMIT = 2 * 1024 * 1024
PLANS = {"ChatGPT Plus": "plus", **{f"ChatGPT Pro {n}": str(n) for n in (100, 200, 500)}}
MODEL = re.compile(r"gpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol)")


def now_utc():
    return datetime.now(timezone.utc).isoformat()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def amount(value, maximum=10_000_000):
    require(type(value) in (int, float) and 0 < value <= maximum, "invalid amount")
    return value


def day(value):
    d = date.fromisoformat(value)
    require(d.isoformat() == value and d <= datetime.now(timezone.utc).date(), "invalid date")
    return value


def unique_object(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON key")
    return result


def decode(stream, limit=LIMIT):
    raw = stream.read(limit + 1)
    require(len(raw) <= limit, "payload too large")
    data = json.loads(raw.decode("utf-8-sig"), object_pairs_hook=unique_object)
    require(isinstance(data, dict), "expected a JSON object")
    return data


def modeldial(data):
    require(type(data["schemaVersion"]) is int and data["schemaVersion"] == 1
            and data["period"] == "week" and data["source"] == "modeldial"
            and data.get("currency", "USD") == "USD", "expected ModelDial weekly v1")
    origin = data["catalogSourceUrl"]
    require(origin == "https://modeldial.com/subscriptions?period=week&view=insights" or
            re.fullmatch(r"https://modeldial\.com/_next/static/chunks/[A-Za-z0-9_-]+\.js", origin), "invalid catalog URL")
    stamp = datetime.fromisoformat(data["lastSuccessAt"].replace("Z", "+00:00"))
    require(stamp.tzinfo and stamp <= datetime.now(timezone.utc), "invalid ModelDial check time")
    tokens, prices = data["plans"], data.get("apiPlans")
    tiers = set(PLANS.values())
    require(set(tokens) == tiers and (prices is None or set(prices) == tiers), "incomplete current plans")
    rows = []
    for tier, models in tokens.items():
        usd = {} if prices is None else prices[tier]
        require(isinstance(models, dict) and isinstance(usd, dict) and usd.keys() <= models.keys() and
                all(any(re.fullmatch(r"gpt-6(?:\.[0-9]+)?-" + family, m) for m in models)
                    for family in ("astra", "sol")), "incomplete current models")
        for model, value in models.items():
            require(MODEL.fullmatch(model), "invalid catalog model")
            rows.append((tier, model, dict(weeklyTokens=amount(value, 10**13),
                                          weeklyUsd=amount(usd[model]) if model in usd else None)))
    # The export check time is not the date of an underlying experiment.
    return dict(url=origin, checkedAt=data["lastSuccessAt"], sourceDate=None, rows=rows)


def public_report(name, data):
    ai = name == "aicharts"
    report = dict(asOf=day(data["asOf"]), url=ENDPOINTS[name], rows=[])
    if ai:
        require(data["schema"] == "vaportown.harness-windows.v1", "unknown AICharts schema")
        report["feedCheckedAt"] = day(data["checkedAt"])
        if "study" in data:
            report["studyAsOf"] = day(data["study"]["asOf"])
            require(report["studyAsOf"] <= report["feedCheckedAt"], "study after check date")
    records = data["aggregates" if ai else "routes"]
    require(isinstance(records, list), "invalid rows")
    ids, keys = set(), set()
    for row in records:
        if row["provider"] != ("Codex" if ai else "OpenAI"):
            continue
        rid = row["id"]
        require(isinstance(rid, str) and rid and rid not in ids, "invalid or duplicate source id")
        ids.add(rid)
        fee = row["feeUsd" if ai else "planFeeUsd"]
        label = row["plan"] if ai else row["planLabel"].split(" · ")[0].removesuffix(" $" + str(fee))
        tier = PLANS.get(label)
        require(tier and fee == (20 if tier == "plus" else int(tier)), "plan and fee mismatch")
        if ai:
            model = row["model"]
            require(row.get("period", "week") == "week" and row.get("currency", "USD") == "USD",
                    "expected weekly USD")
            require(row["brandProvider"] == "openai" and MODEL.fullmatch(model) and (tier, model) not in keys,
                    "invalid or duplicate Codex model")
            keys.add((tier, model))
            cycles = row["cycles"]
            require(type(cycles) is int and cycles > 0 and row["confidence"] in ("solid", "partial", "early")
                    and (row["variantNote"] is None or isinstance(row["variantNote"], str)),
                    "invalid sample coverage")
            points = amount(row["measuredPp"], cycles * 100)
            cutoff = day(row["asOf"]) if row.get("asOf") is not None else None
            require(not cutoff or cutoff <= report["asOf"], "sample after feed date")
            # A vendor's confidence label alone does not establish a complete or single-model week.
            sample = dict(weeklyUsd=amount(row["weeklyUsd"]), cycles=cycles, measuredPp=points,
                          partialMeter=points < cycles * 100, variantNote=row["variantNote"],
                          reportedConfidence=row["confidence"], sourceDate=cutoff,
                          reason="agent scope and workload not matched")
            report["rows"].append((tier, model, sample))
        else:
            origin, grade = row["sourceUrl"], row["grade"]
            link = urlsplit(origin)
            require(link.scheme == "https" and link.hostname and link.username is None and
                    (row["sourceModel"] is None or isinstance(row["sourceModel"], str)) and
                    grade in ("measured", "assumption") and isinstance(row["modelSlugs"], list),
                    "invalid route provenance")
            # Keep only provenance. The API equivalent here is monthly and sometimes transferred.
            evidence = dict(sourceUrl=origin, sourceDate=day(row["sourceDate"]), grade=grade,
                            sourceModel=row["sourceModel"], reason="monthly route, provenance only")
            require(evidence["sourceDate"] <= report["asOf"], "route after feed date")
            for slug in row["modelSlugs"]:
                model = re.sub(r"^gpt-(\d+)-(\d+)-", r"gpt-\1.\2-", slug)
                if MODEL.fullmatch(model):
                    require((rid, model) not in keys, "duplicate target model")
                    keys.add((rid, model))
                    report["rows"].append((tier, model, evidence))
    require(report["rows"], "no supported OpenAI plan and model")
    return report


def fetch(name, previous):
    url = urlsplit(ENDPOINTS[name])
    headers = {"Accept": "application/json"}
    if previous and previous.get("etag"):
        headers["If-None-Match"] = previous["etag"]
    # No cookies, credentials, redirects or requests to URLs found inside a feed.
    conn = http.client.HTTPSConnection(url.hostname, timeout=10)
    try:
        conn.request("GET", url.path, headers=headers)
        res = conn.getresponse()
        if res.status == 304 and "If-None-Match" in headers:
            return dict(previous, status="unchanged", checkedAt=now_utc())
        require(res.status == 200, f"HTTP {res.status}")
        mime = res.getheader("Content-Type", "").split(";")[0].lower().strip()
        require(mime == "application/json", "unexpected content type")
        data = public_report(name, decode(res))
        require(not previous or data["asOf"] >= previous["asOf"], "older feed")
        stamp = now_utc()
        return dict(data, status="fresh", etag=res.getheader("ETag"), checkedAt=stamp, retrievedAt=stamp)
    finally:
        conn.close()


def cached_report(cache, name):
    if not cache.exists():
        return None
    try:
        with cache.open("rb") as stream:
            data = decode(stream)
        if (data["url"] == ENDPOINTS[name] and day(data["asOf"]) and data["rows"]
                and all(t in PLANS.values() and MODEL.fullmatch(m) and isinstance(row, dict)
                        for t, m, row in data["rows"])):
            return data
    except (KeyError, TypeError, ValueError, RecursionError):
        # Malformed cache cannot support conditional GET. Request a full replacement.
        return None


def run(files, *, online, cache_dir=DEFAULT_CACHE, since=None):
    sources, coverage = {}, {}
    requested = dict(files)
    if online:
        requested.update(dict.fromkeys(ENDPOINTS))
    for name, file in requested.items():
        previous = None
        try:
            if file is not None:
                with file.open("rb") as stream:
                    feed = decode(stream, 524288 if name == "modeldial" else LIMIT)
                result = modeldial(feed) if name == "modeldial" else public_report(name, feed)
                result["status"] = "offline"
            else:
                cache = cache_dir / f"{name}.audit.json"
                previous = cached_report(cache, name)
                result = fetch(name, previous)
                cache_dir.mkdir(parents=True, exist_ok=True)
                payload = json.dumps(result, allow_nan=False)
                require(len(payload) <= LIMIT, "report too large")
                with tempfile.TemporaryDirectory(dir=cache_dir) as tmp:
                    staged = Path(tmp) / cache.name
                    staged.write_text(payload, encoding="utf-8")
                    staged.replace(cache)
        except (OSError, http.client.HTTPException, KeyError, TypeError, ValueError, AttributeError, RecursionError) as exc:
            result = dict(previous or {}, status="stale" if previous else "error", error=str(exc))
        rows = result.pop("rows", [])
        sources[name] = result
        for tier, model, details in rows:
            slot = coverage.setdefault((tier, model), dict(tier=tier, model=model))
            # Re-evaluate on every invocation, including a 304. The download
            # time and a study-wide cutoff cannot date a particular model.
            if since:
                stamp = details.get("sourceDate")
                details["dateScope"] = "unknown" if not stamp else "older" if stamp < since else "in_range"
            if name == "valuerank":
                routes = slot.setdefault(name, [])
                if details not in routes:
                    routes.append(details)
            else:
                slot[name] = details
    return dict(purpose="coverage only, no automatic pricing", since=since, sources=sources,
                manual=dict(wokey="https://wokey.ai/codex-usage-limits?lang=zh", scope="mixed models"),
                coverage=[coverage[k] for k in sorted(coverage)])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--online", action="store_true", help="Check AICharts and ValueRank anonymously")
    parser.add_argument("--cache-dir", type=Path, default=DEFAULT_CACHE, help="Directory for online audit results only")
    parser.add_argument("--since", type=day, help="Flag evidence predating a known metering change (YYYY-MM-DD)")
    parser.add_argument("--modeldial", type=Path, help="Local public modeldial-weekly-v1.json export")
    for name in ENDPOINTS:
        parser.add_argument("--" + name, type=Path, help="Local public JSON (offline)")
    args = parser.parse_args()
    files = {name: getattr(args, name) for name in ("modeldial", *ENDPOINTS) if getattr(args, name)}
    if args.online and files.keys() & ENDPOINTS.keys():
        parser.error("use either --online or offline AICharts/ValueRank inputs")
    if not files and not args.online:
        parser.error("provide a public JSON file or specify --online")
    report = run(files, online=args.online, cache_dir=args.cache_dir, since=args.since)
    print(json.dumps(report, indent=2, allow_nan=False))
    return int(any("error" in state for state in report["sources"].values()))


if __name__ == "__main__":
    raise SystemExit(main())
