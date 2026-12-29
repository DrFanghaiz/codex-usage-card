import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

from scripts.diagnostics import audit_weekly_references as audit


MODEL = "gpt-6.2-sol"
ASTRA = "gpt-6.3-astra"
AS_OF = "2025-01-13"
ROW = dict(id="pro-astra", provider="Codex", brandProvider="openai", plan="ChatGPT Pro 200",
           feeUsd=200, model=ASTRA, weeklyUsd=2300, cycles=5, measuredPp=21,
           confidence="solid", variantNote="incl. subagents")
AI = dict(schema="vaportown.harness-windows.v1", asOf=AS_OF, checkedAt=AS_OF, aggregates=[ROW])
ROUTE = dict(id="plus-sol", provider="OpenAI", planLabel="ChatGPT Plus $20 · transfer", planFeeUsd=20,
             sourceDate="2025-01-02", sourceUrl="https://example.org/study", sourceModel="GPT-6 Astra",
             modelSlugs=["gpt-6-2-sol", "gpt-6-2-sol-high"], grade="assumption", apiEquivalentUsd=222)
VR = dict(asOf=AS_OF, routes=[ROUTE])
MD = dict(schemaVersion=1, period="week", source="modeldial", lastSuccessAt=AS_OF + "T09:00:00.0000000+00:00",
          catalogSourceUrl="https://modeldial.com/subscriptions?period=week&view=insights",
          plans={tier: {ASTRA: 8800, MODEL: 6000} for tier in ("plus", "100", "200", "500")},
          apiPlans={tier: {ASTRA: 1700, MODEL: 64} for tier in ("plus", "100", "200", "500")})


def response(data=None, status=200, mime="application/json"):
    body = data if isinstance(data, bytes) else json.dumps(data).encode()
    message = io.BytesIO(body)
    message.status = status
    message.getheader = {"Content-Type": mime, "ETag": 'W/"v1"'}.get
    return message


class ReferenceAuditTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.cache = self.home / "cache"
        connect = patch.object(audit.http.client, "HTTPSConnection")
        self.http = connect.start()
        self.addCleanup(connect.stop)

    def local(self, **feeds):
        files = {}
        for name, data in feeds.items():
            files[name] = self.home / (name + ".json")
            files[name].write_text(json.dumps(data), encoding="utf-8")
        return audit.run(files, online=False, cache_dir=self.cache)

    def online(self, first, second):
        conns = [MagicMock(), MagicMock()]
        for conn, result in zip(conns, [first, second]):
            conn.getresponse.return_value = result
        self.http.side_effect = conns
        result = audit.run({}, online=True, cache_dir=self.cache)
        return result["sources"], conns

    def test_coverage_reports_only_exact_matches_and_units(self):
        report = self.local(modeldial=MD, aicharts=AI, valuerank=VR)
        self.http.assert_not_called()
        self.assertFalse(self.cache.exists())
        entries = {(row["tier"], row["model"]): row for row in report["coverage"]}
        plus = entries["plus", MODEL]
        self.assertEqual(plus["modeldial"]["weeklyUsd"], 64)
        self.assertNotIn("aicharts", plus)
        route, = plus["valuerank"]
        self.assertEqual(route["grade"], "assumption")
        self.assertEqual(route["sourceModel"], "GPT-6 Astra")
        self.assertEqual(route["sourceDate"], "2025-01-02")
        self.assertNotIn("weeklyUsd", route)
        sample = entries["200", ASTRA]["aicharts"]
        self.assertEqual(sample["measuredPp"], 21)
        self.assertEqual(sample["weeklyUsd"], 2300)
        self.assertTrue(sample["partialMeter"])
        self.assertIsNone(sample["sourceDate"])
        self.assertEqual(sample["variantNote"], "incl. subagents")
        self.assertNotIn("weeklyTokens", sample)
        self.assertNotIn("aicharts", entries["100", ASTRA])

    def test_shared_origin_is_not_counted_twice_or_used_as_missing_usd(self):
        report = self.local(modeldial=dict(MD, apiPlans=None), valuerank=dict(VR, routes=[ROUTE, dict(ROUTE, id="mirror")]))
        plus = next(row for row in report["coverage"] if row["tier"] == "plus" and row["model"] == MODEL)
        self.assertEqual(len(plus["valuerank"]), 1)
        self.assertEqual(plus["modeldial"], {"weeklyTokens": 6000, "weeklyUsd": None})

    def test_change_date_applies_to_evidence_not_download_or_study_date(self):
        old = dict(ROW, asOf="2025-01-04")
        fresh = dict(ROW, model="gpt-6.2-astra", id="second", asOf="2025-01-05")
        missing = dict(ROW, model="gpt-6.1-sol", id="third")
        feed = dict(AI, study={"asOf": AS_OF}, aggregates=[old, fresh, missing])
        self.online(response(feed), response(VR))
        self.http.return_value.getresponse.return_value = response(status=304)
        self.http.side_effect = None
        report = audit.run({}, online=True, cache_dir=self.cache, since="2025-01-05")
        samples = {row["model"]: row["aicharts"] for row in report["coverage"] if "aicharts" in row}
        self.assertEqual(samples[ASTRA]["dateScope"], "older")
        self.assertEqual(samples["gpt-6.2-astra"]["dateScope"], "in_range")
        self.assertEqual(samples["gpt-6.1-sol"]["dateScope"], "unknown")
        self.assertEqual(next(row["valuerank"] for row in report["coverage"] if "valuerank" in row)[0]["dateScope"], "older")

    def test_bad_feed_does_not_affect_other_sources(self):
        for bad in [dict(AI, schema="future"), dict(AI, asOf="2999-12-12"),
                    dict(AI, aggregates=[ROW, dict(ROW, id="conflict", weeklyUsd=3000)]),
                    *[dict(AI, aggregates=[dict(ROW, **change)]) for change in
                      (dict(feeUsd=100), dict(weeklyUsd=True), dict(weeklyUsd=None, monthlyUsd=600),
                       dict(currency="EUR"), dict(period="month"), dict(asOf="2025-01-14"),
                       dict(weeklyUsd=float("inf")), dict(measuredPp=800), dict(confidence="unknown"))]]:
            with self.subTest(feed=bad):
                report = self.local(aicharts=bad, valuerank=VR)
                self.assertEqual(report["sources"]["aicharts"]["status"], "error")
                self.assertEqual(len(report["coverage"]), 1)
                self.assertIn("valuerank", report["coverage"][0])

    def test_rejects_legacy_unknown_snapshot_duplicate_and_bad_provenance(self):
        for md, vr in [(dict(MD, period="month"), dict(VR, routes=[ROUTE, ROUTE])),
                       (dict(MD, plans={"200": MD["plans"]["200"]}),
                        dict(VR, routes=[dict(ROUTE, sourceDate="2999-01-01")])),
                       (dict(MD, catalogSourceUrl="https://example.org/"),
                        dict(VR, routes=[dict(ROUTE, sourceUrl="file:///path")]))]:
            result = self.local(modeldial=md, valuerank=vr)
            self.assertEqual(result["coverage"], [])
            self.assertTrue(all(s["status"] == "error" for s in result["sources"].values()))

    def test_http_cache_retains_last_success_when_redirect_or_older_data_arrives(self):
        with patch.object(audit, "now_utc", return_value="2025-12-31T00:00:00+00:00"):
            fresh, _ = self.online(response(AI), response(VR))
        self.assertEqual([c.args[0] for c in self.http.call_args_list], ["aicharts.io", "valuerank.alolabs.dev"])
        with patch.object(audit, "now_utc", return_value="2026-01-01T00:00:00+00:00"):
            stale, conns = self.online(response(status=302), response(status=304))
        self.assertEqual(self.http.call_count, 4)
        for conn in conns:
            self.assertEqual(conn.request.call_args.kwargs["headers"]["If-None-Match"], 'W/"v1"')
        self.assertEqual(stale["aicharts"]["status"], "stale")
        self.assertEqual(stale["aicharts"]["checkedAt"], fresh["aicharts"]["checkedAt"])
        self.assertEqual(stale["valuerank"]["status"], "unchanged")
        self.assertNotEqual(stale["valuerank"]["checkedAt"], fresh["valuerank"]["checkedAt"])
        self.assertEqual(stale["valuerank"]["asOf"], AS_OF)
        self.assertEqual(stale["valuerank"]["retrievedAt"], fresh["valuerank"]["retrievedAt"])
        older, _ = self.online(response(dict(AI, asOf="2025-01-01")), response(VR))
        self.assertEqual(older["aicharts"]["status"], "stale")
        self.assertEqual(older["aicharts"]["asOf"], AS_OF)

    def test_corrupt_cache_gets_unconditional_refresh_isolated_from_peer(self):
        self.online(response(AI), response(VR))
        (self.cache / "aicharts.audit.json").write_bytes(b"{")
        sources, conns = self.online(response(AI), response(status=304))
        self.assertNotIn("If-None-Match", conns[0].request.call_args.kwargs["headers"])
        self.assertEqual(sources["aicharts"]["status"], "fresh")
        self.assertEqual(sources["valuerank"]["status"], "unchanged")

    def test_rejects_oversized_or_wrong_mime_and_304_without_cache(self):
        for first in [response(b" " * 2097153 + json.dumps(AI).encode()), response(AI, mime="text/html"),
                      response(b'{"schema":null,' + json.dumps(AI).encode()[1:])]:
            sources, _ = self.online(first, response(status=304))
            self.assertEqual([s["status"] for s in sources.values()], ["error", "error"])
