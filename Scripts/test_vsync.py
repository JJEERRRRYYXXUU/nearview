import json
from pathlib import Path
from unittest import TestCase
from unittest.mock import patch

from vsync import EVENTS, ORDER, collect, report, verify


class SyncComparisonTests(TestCase):
    def setUp(self):
        path = Path(__file__).resolve().parents[1] / "Benchmarks/vsync.json"
        self.data = json.loads(path.read_text())

    def test_report_distinguishes_response_and_presentation(self):
        text = report(self.data)
        self.assertNotIn("Apple M4 Pro", text)
        self.assertNotIn("Comparison before", text)
        for label in ("I1–F11 median", "F10–F11 median", "Matched / sent", "Interrupted"):
            self.assertIn(label, text)
        for mode in ("off", "on"):
            ms = self.data["pooled"][mode]
            self.assertIn(f"{ms['I1-F11']['median']:.2f}", text)
            self.assertIn(f"{ms['F10-F11']['p99']:.2f}", text)

    def test_rejects_mixed_layer_and_pipeline(self):
        settings = self.data["runs"][0]["settings"]
        for key, bad in (
            ("displaySync", True),
            ("drawableCount", 3),
            ("decoderHardware", False),
            ("paced", True),
            ("afterFirstFrame", False),
            ("sessionMetrics", False),
            ("withTransaction", True),
            ("onChange", True),
            ("liveChanges", 2),
        ):
            with self.subTest(key=key), patch.dict(settings, {key: bad}), self.assertRaises(ValueError):
                verify(self.data)

    def test_accounting_rejects_silent_trial_loss(self):
        row = self.data["runs"][2]
        for key, bad in (("complete", EVENTS - 1), ("hidden", 1), ("decodeMisses", 1), ("leadMS", 0)):
            with self.subTest(key=key), patch.dict(row, {key: bad}), self.assertRaises(ValueError):
                verify(self.data)
        self.data["pooled"]["off"]["I1-F11"]["n"] -= 1
        with self.assertRaises(ValueError):
            verify(self.data)

    def test_percentiles_pool_individual_observations(self):
        # Half the Off runs are 1 ms and half are 30 ms. The nearest-rank
        # median across markers is 1 ms. Averaging the medians would give 15.5.
        rows = self.data["runs"]
        fake = []
        for i, mode in enumerate(ORDER):
            value = 1 if i < 4 and mode == "off" else 30
            row = rows[i]
            n = row["complete"]
            fake.append((row, {"I1-F11": [value] * n, "F10-F11": [1] * n}))
        with patch("vsync.inspect", side_effect=fake):
            measured = collect(Path("."))
        self.assertEqual(measured["pooled"]["off"]["I1-F11"]["median"], 1)
        self.assertEqual(measured["pooled"]["off"]["I1-F11"]["p99"], 30)
