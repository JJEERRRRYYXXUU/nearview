#!/usr/bin/env python3
import csv
import json
import pathlib
import tempfile
import unittest

from analyze import COUNTS, SHAPES, STAGES, analyze, parse_record, summary
from camera import measure, transitions
from interactive_report import report as interactive_report
from results import collect, validate_trials


class AnalysisTests(unittest.TestCase):
    def read(self, rows, strict=False):
        with tempfile.TemporaryDirectory() as td:
            p = pathlib.Path(td) / "trace.jsonl"
            p.write_text("".join(json.dumps(x) + "\n" for x in rows))
            return analyze(p, require_media=strict)

    def test_path_feedback_and_counters(self):
        rows = [dict(ns=i, stage=stage, count=value) for i, (stage, value) in enumerate([
            ("linkClass", 0), ("targetKbps", 15000), ("linkClass", 1), ("targetKbps", 4800),
            ("queueDelayUS", 123), ("srttUS", 95_100), ("rttUS", 102_400), ("minRTTUS", 74_400),
            ("jitterUS", 4200), ("queueDelayUS", 20_700), ("highRTT", 1), ("targetKbps", 3450),
            ("targetKbps", 3450), ("targetKbps", 3725), ("wanBudget", 72_000), ("codedAttemptBytes", 80_000),
            ("freshnessTotal", 17),
        ])]
        rows += [dict(ns=100, stage=s) for s in ("freshnessDrop", "freshnessDrop", "refinementDeferred",
                                                  "refinementSkipped", "recoveryRequested", "encoderSkipped")]
        p = self.read(rows[::-1])["path"]
        self.assertEqual(p["link"], "WAN / Overlay")
        self.assertTrue(p["high_rtt_possible_relay"])
        self.assertEqual((p["target_kbps"]["latest"], p["rate_cuts"], p["rate_increases"]), (3725, 2, 1))
        self.assertEqual((p["rtt_ms"]["latest"], p["queue_delay_ms"]["p95"]), (102.4, 20.7))
        self.assertEqual(p["srtt_ms"]["median"], 95.1)
        self.assertEqual((p["reported_freshness_total"], p["local_freshness_drops"]), (17, 2))
        self.assertEqual((p["deferred_refinements"], p["skipped_refinements"], p["recoveries"]), (1, 1, 1))
        self.assertEqual(p["window_bytes"]["latest"], 72_000)

    def test_interactive_video_evidence(self):
        path = pathlib.Path(__file__).resolve().parents[1] / "Benchmarks" / "interactive.csv"
        with path.open(newline="") as file:
            rows = list(csv.DictReader(file))
        self.assertEqual(len(rows), 150)
        self.assertIn("Interactive video parity", interactive_report(path))
        idle = next(i for i, row in enumerate(rows) if row["scenario"] == "steady" and
                    row["build"] == "fixed" and row["phase"] == "idle" and row["trial"] == "1")
        invalid = dict(target=1200, flight=3, depth=1.2, scaled=1, datagrams=60, reads=5, syncs=1,
                       latency="nan", trial=2, ssim="", frames=20.5, payload=0, omit=None)
        with tempfile.TemporaryDirectory() as td:
            altered = pathlib.Path(td) / path.name
            for key, value in invalid.items():
                with self.subTest(key=key):
                    sample = rows.copy()
                    if key == "omit":
                        sample.pop(idle)
                    else:
                        sample[idle] = rows[idle] | {key: value}
                    with altered.open("w", newline="") as file:
                        writer = csv.DictWriter(file, fieldnames=list(rows[0]))
                        writer.writeheader()
                        writer.writerows(sample)
                    with self.assertRaises(ValueError):
                        interactive_report(altered)

    def test_missing_path_sample_is_not_zero(self):
        p = self.read([dict(stage="linkClass", count=0, ns=0)])["path"]
        self.assertEqual(p["link"], "LAN")
        self.assertIsNone(p["queue_delay_ms"])
        self.assertIsNone(p["high_rtt_possible_relay"])
        self.assertNotIn("path", self.read([dict(stage="probe", ns=1, count=140)]))

    def test_path_records_are_closed(self):
        for stage, count in (("highRTT", 2), ("linkClass", True), ("targetKbps", 0), ("freshnessTotal", 2**32),
                             ("srttUS", 0), ("rttUS", "name"), ("queueDelayUS", 30_000_001),
                             ("wanBudget", 19000), ("encoderSkipped", 1)):
            with self.subTest(stage=stage), self.assertRaises(ValueError):
                self.read([dict(stage=stage, count=count, ns=0)])
        with self.assertRaises(ValueError):
            self.read([dict(stage="linkClass", count=1, ns=0, address="hidden")])

    def test_opus_and_idle_counters(self):
        result = self.read([
            dict(stage="videoActive", ns=0),
            dict(stage="videoBytes", ns=500, count=1024),
            dict(stage="audioCapture", ns=1000, frame=1),
            dict(stage="audioEncode", ns=501000, frame=1),
            dict(stage="audioReceive", ns=601000, frame=1),
            dict(stage="audioDecode", ns=651000, frame=1),
            dict(stage="audioDrop", ns=700000, count=4),
            dict(stage="audioDepth", ns=710000, count=20),
            dict(stage="refined", ns=720000, frame=7),
            dict(stage="videoIdle", ns=1_000_000_000),
            dict(stage="videoEnd", ns=3_000_000_000),
        ])
        self.assertEqual(result["audio"]["depth_ms"]["max"], 20)
        self.assertEqual(result["audio"]["drops"], 4)
        self.assertEqual(result["ms"]["audioCapture-audioEncode"]["median"], 0.5)
        self.assertEqual(result["ms"]["audioReceive-audioDecode"]["median"], 0.05)
        self.assertEqual(result["video_activity"]["bits_per_second"], dict(active=8192, idle=0))
        self.assertEqual(result["video_activity"]["saving_percent"], 100)
        self.assertEqual(result["video_activity"]["refinements"], 1)

    def test_idle_does_not_hide_adjacent_freezes(self):
        rows = [
            dict(stage="videoActive", ns=0),
            dict(stage="F9", ns=0, frame=1),
            dict(stage="videoIdle", ns=120_000_000),
            dict(stage="videoActive", ns=880_000_000),
            dict(stage="F9", ns=1_100_000_000, frame=2),
            dict(stage="videoIdle", ns=1_110_000_000),
            dict(stage="videoActive", ns=2_100_000_000),
            dict(stage="F9", ns=2_110_000_000, frame=3),
        ]
        result = self.read(rows)
        self.assertEqual(result["video_activity"]["idle_intervals_ms"], [[120, 880], [1110, 2100]])
        self.assertEqual(result["freeze_gaps_ms"], [120, 220])
        self.assertEqual(result["freeze_total_ms"], 340)
        # A separate viewer clock contains no authoritative host transitions.
        self.assertEqual(self.read([r for r in rows if r["stage"] == "F9"])["freeze_gaps_ms"], [1100, 1010])

    def test_text_and_audio_redaction(self):
        rows = [dict(stage=stage, ns=10, count=2) for stage in ("textSent", "textReceived")]
        self.assertEqual(self.read(rows)["clipboard"]["size_buckets"], {"2": 2})
        for extra in [dict(text="canary"), dict(hash="digest"), dict(count=1234), dict(event=17), dict(frame=42)]:
            with self.assertRaises(ValueError):
                self.read([{**rows[0], **extra}])
        for stage in ["audioCapture", "audioEncode", "audioDecode"]:
            for key in ["pcm", "opus", "samples", "count", "text"]:
                with self.assertRaises(ValueError):
                    self.read([dict(stage=stage, ns=10, frame=1, **{key: 111})])

    def test_percentiles(self):
        self.assertEqual(summary(list(range(1, 101))), dict(n=100, median=50, p95=95, p99=99, max=100))
        self.assertIsNone(summary([]))

    def test_duplicates_and_freeze(self):
        rows = [
            dict(stage="I1", ns=0, event=5),
            dict(stage="I1", ns=1_000_000, event=6),
            dict(stage="F9", frame=4, event=6, ns=2_000_000),
            dict(stage="F11", frame=4, event=6, ns=5_000_000),
            dict(stage="F11", frame=4, event=6, ns=6_000_000),
            dict(stage="F11", frame=5, event=6, ns=205_000_000),
        ]
        a = self.read(rows)
        self.assertEqual(a["freeze_gaps_ms"], [200])
        self.assertEqual(a["unique_fps"], 5)
        self.assertEqual(a["unmatched_present"], 1)
        self.assertEqual(a["unmatched_decode"], 1)
        self.assertEqual(a["input_to_presented_ms"]["median"], 4)

    def test_trace_privacy(self):
        for k in ["key", "text", "pixel", "name", "window", "address", "command", "phone", "ip"]:
            with self.assertRaises(ValueError):
                self.read([dict(stage="I3", ns=0, **{k: "private-test"})])
        with self.assertRaises(ValueError):
            self.read([dict(stage="failure", ns=0, count="not a number")])
        with self.assertRaises(ValueError):
            self.read([dict(stage="source", ns=0, frame=1)], True)

    def test_scoped_telemetry(self):
        self.assertEqual(set(SHAPES), STAGES)
        for stage, (required, optional) in SHAPES.items():
            sample = dict(stage=stage, ns=0, **dict.fromkeys(required | optional, 2))
            if stage in COUNTS:
                for boundary in COUNTS[stage]:
                    sample["count"] = boundary
                    self.assertEqual(sample, parse_record(json.dumps(sample)))
                sample["count"] += 1
                with self.assertRaises(ValueError):
                    parse_record(json.dumps(sample))
            else:
                self.assertEqual(sample, parse_record(json.dumps(sample)))
                with self.assertRaises(ValueError):
                    parse_record(json.dumps(dict(sample, count=1)))
        for malformed in [
            '{"stage":"I1","ns":1,"event":"content","event":2}',
            '{"stage":"F4","ns":0}',
            '{"stage":"F9","ns":0,"frame":0}',
        ]:
            with self.assertRaises(ValueError):
                parse_record(malformed)

    def test_clock_reversal(self):
        report = self.read([dict(stage="I1", event=1, ns=10), dict(stage="F9", frame=1, event=1, ns=1)])
        self.assertEqual(report["unmatched_decode"], 1)
        self.assertIsNone(report["input_to_decoded_ms"])

    def test_camera_hysteresis(self):
        self.assertEqual(
            transitions([0, 0, 225, 121, 0, 225, 225, 129, 226, 1, 1], 55, 180), [(5, 1), (9, 0)]
        )
        led = [0, 0, 255, 255, 0, 0, 255, 255, 0, 0]
        patch = [0] * 7 + [245] * 3
        m = measure(led, patch, 240)
        self.assertEqual(m["unmatched"], 1)
        self.assertAlmostEqual(m["led_to_patch_ms"]["median"], 4.1667)
        self.assertEqual(measure(led, patch, 240, max_ms=2)["unmatched"], 2)
        for fps in [0, float("nan"), -1]:
            with self.assertRaises(ValueError):
                measure(led, patch, fps)

    def test_trailing_gap(self):
        result = self.read(
            [dict(stage="F11", frame=1, ns=10_000_000), dict(stage="F9", frame=2, ns=175_000_000)]
        )
        self.assertEqual(result["tail_after_presentation_ms"], 165)
        self.assertEqual(result["freeze_gaps_ms"], [])

    def test_strict_units_and_domains(self):
        for row in [
            dict(stage="I1", event=0, ns=0),
            dict(stage="I3", event=1, ns=12, count=48),
            dict(stage="I4", event=1, ns=2**64),
            dict(stage="F1", frame=-1, ns=0),
            dict(stage="F2", frame=1, ns=True),
            dict(stage=[], ns=0),
        ]:
            with self.assertRaises(ValueError):
                self.read([row])
        for bad in [0, -1, float("inf"), float("nan")]:
            with self.assertRaises(ValueError):
                analyze("unused", freeze_ms=bad)

    def test_matching_same_clock(self):
        times = [dict(stage=f"I{n}", event=9, ns=n * 1_000_000) for n in range(1, 5)]
        times.extend([dict(stage="F5", ns=6_000_000, frame=99), dict(stage="F7", ns=9_000_000, frame=99)])
        a = self.read(times)
        self.assertEqual(a["ms"]["I2-I3"]["median"], 1)
        self.assertEqual(a["ms"]["F5-F7"]["median"], 3)

    def test_first_matching_frame(self):
        events = [dict(stage=f"I{n}", event=5, ns=n * 1_000_000) for n in range(1, 5)]
        stages = ["F1", "F2", "F3", "F4", "F5", "F7", "F8", "F9", "F10", "F11"]
        frames = [dict(stage=stage, frame=42, ns=(n + 5) * 1_000_000) for n, stage in enumerate(stages)]
        frames[-1]["event"] = 5
        # A later frame for the same event is announced out of order.
        extra = dict(stage="F11", frame=43, event=5, ns=26_000_000)
        report = self.read(events + [extra] + frames)["response_path"]
        self.assertEqual(report["complete"], 1)
        self.assertEqual(report["intervals"]["I1-F11"]["mean"], 13)
        self.assertEqual(report["intervals"]["I4-F1"]["mean"], 1)
        self.assertEqual(self.read(events + frames[1:])["response_path"]["incomplete"], 1)
        frames[3]["ns"] = 1
        self.assertEqual(self.read(events + frames)["response_path"]["reversed_time"], 1)

    def test_window_trial_qualification(self):
        case = dict(
            input_to_presented_ms={"n": 4},
            unmatched_present=1,
            counts={"I1": 5},
            tail_after_presentation_ms=0,
        )
        validate_trials(dict(presentation=case, paced=case))
        for problem in [
            dict(error_categories={"7": 1}),
            dict(error_categories={"8": 1}),
            dict(counts={"I1": 5, "hidden": 1}),
            dict(freeze_gaps_ms=[125]),
            dict(tail_after_presentation_ms=100),
            dict(tail_after_presentation_ms=None),
            dict(unmatched_present=0),
            dict(input_to_presented_ms=None),
        ]:
            with self.assertRaises(ValueError):
                validate_trials(dict(presentation=case, paced=case | problem))
        with self.assertRaises(ValueError):
            validate_trials(dict(paced=case))

    def test_incomplete_matrix(self):
        with tempfile.TemporaryDirectory() as td:
            p = pathlib.Path(td) / "trial.jsonl"
            p.write_text("")
            with self.assertRaisesRegex(ValueError, "incomplete"):
                collect(p, p, None, "fixture")


if __name__ == "__main__":
    unittest.main()
