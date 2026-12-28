import json
from pathlib import Path
import unittest

from companion import order, report, verify


class CompanionTests(unittest.TestCase):
    def setUp(self):
        self.rows = json.loads((Path(__file__).resolve().parents[1] / "Benchmarks/companion.json").read_text())

    def test_balanced_shape_and_report(self):
        verify(self.rows)
        self.assertEqual([("opusDecodeMS" in r) for r in self.rows], [enabled for _, enabled in order()])
        summary = report(self.rows)
        self.assertIn("F1–F9", summary)
        self.assertIn("zero additional frames", summary)

    def test_reject_content_or_incomplete_data(self):
        for key, value in (
            ("text", "content"), ("audio", [2]), ("codec", "unspecified"),
            ("activeKbps", -2), ("idleFrames", 1), ("dirtyToActiveMS", 17),
            ("audioDrops", True), ("refinementCount", 0), ("refinedEdgeMAE", float("nan")),
        ):
            with self.subTest(field=key), self.assertRaises(ValueError):
                report([dict(self.rows[0], **{key: value})] + self.rows[1:])
        with self.assertRaises(ValueError):
            verify(self.rows[:-1])
        self.rows[1]["opusDecodeMS"]["content"] = "unexpected"
        with self.assertRaises(ValueError):
            verify(self.rows)
