"""Schema, paired summaries and replay evidence for the WAN benchmark."""

from collections import Counter
import json
from pathlib import Path
import unittest

from wan import CODECS, PAIRS, compare, order, report, verify


class WANTests(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).resolve().parents[1] / "Benchmarks" / "wan.json"
        self.data = json.loads(path.read_text())

    def test_replay_and_balanced_pairs(self):
        generated = report(self.data)
        self.assertIn("RTT inflation", generated)
        self.assertIn("Superseded captures", generated)
        step = self.data["modeled"][2]
        self.assertIn(f"{step['firstCutMS']} ms", generated)
        self.assertEqual(set(Counter(list(order())[::2]).values()), {PAIRS // 2})
        for codec in CODECS:
            self.assertTrue(compare(self.data["loopback"], codec)["passes"])

    def test_current_startup_and_historical_evidence(self):
        self.assertIn("starts at 4.8 Mb/s", report(self.data))
        rows = self.data["modeled"]
        rows[0]["startKbps"] = 7000
        with self.assertRaises(ValueError):
            report(self.data)
        for row in rows:
            row["startKbps"] = 7000
        rows[0]["targetKbps"][0] = 15_000
        self.assertIn("starts at 7 Mb/s", report(self.data))
        rows[0]["targetKbps"][0] += 1
        with self.assertRaises(ValueError):
            verify(self.data)

    def test_regression_is_reported(self):
        rows = self.data["loopback"]
        for row in rows:
            if row["build"] == "candidate":
                row["p95"] *= 2
                row["fps"] *= 0.8
        for codec in CODECS:
            self.assertFalse(compare(rows, codec)["passes"])
        self.assertIn("missed", report(self.data))

    def test_reject_unexpected_fields(self):
        for obj in (self.data, self.data["modeled"][0], self.data["loopback"][0]):
            obj["address"] = "unexpected"
            with self.assertRaises(ValueError):
                verify(self.data)
            del obj["address"]

    def test_reject_unaccounted_drops_and_wrong_rates(self):
        direct, congested, step = self.data["modeled"]
        for obj, field, value in (
            (direct, "queueP95US", direct["queuePeakUS"] + 1),
            (direct, "waiting", 2),
            (step, "firstCutMS", True),
            (congested, "freshnessDrops", 0),
            (congested, "maxInFlight", 6),
            (step, "targetKbps", [14_001] * 30),
            (direct, "deliveredKbps", [1] * 29),
            (direct, "targetKbps", [True] * 30),
        ):
            original = obj[field]
            obj[field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                report(self.data)
            obj[field] = original

    def test_incomplete_or_unbalanced_pairs(self):
        rows = self.data["loopback"]
        rows[0]["p50"] = float("nan")
        with self.assertRaises(ValueError):
            verify(self.data)
        rows[0]["p50"] = 1
        rows[0], rows[1] = rows[1], rows[0]
        with self.assertRaises(ValueError):
            verify(self.data)
        rows.pop()
        with self.assertRaises(ValueError):
            verify(self.data)
