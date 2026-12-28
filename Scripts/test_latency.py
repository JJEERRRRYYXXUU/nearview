import contextlib
import io
import json
import subprocess
from unittest import mock
import pathlib
import tempfile
import unittest

from analyze import analyze, parse_record
from audit import audit, research_traces
from latency import run, visibility_recovery
from latency import STEPS, describe, direct_hardware, first_paths, interrupted, meets_target
from optimization import check_paths, discarded_submissions, superseded_inputs, tail_costs


def response(event=1, frame=4):
    out = []
    for index, name in enumerate(STEPS):
        row = dict(stage=name, ns=index * 1_000_000)
        if name.startswith("I") or name in ("F9", "F10", "F11"):
            row["event"] = event
        if name.startswith("F"):
            row["frame"] = frame
        out.append(row)
    out.append(dict(stage="gpuDone", ns=12_450_000, frame=frame))
    out.append(dict(stage="F6", ns=9_500_000, frame=frame))
    return out


class LatencyTests(unittest.TestCase):
    def test_sender_completion_can_follow_receive(self):
        values = first_paths(response())
        self.assertEqual(values["F6-F7"], [-0.5])
        self.assertEqual(values["F5-F7"], [1])
        self.assertEqual(values["I1-F11"], [13])
        self.assertEqual(values["F10-gpuDone"], [0.45])
        self.assertEqual(values["gpuDone-F11"], [0.55])
        check_paths(describe(values), 1)

    def test_hidden_interval_joins_newest_submission(self):
        data = [
            dict(stage="I1", event=1, ns=50),
            dict(stage="I1", event=2, ns=90),
            dict(stage="hidden", ns=100),
            dict(stage="F9", event=1, frame=9, ns=120),
            dict(stage="F9", event=2, frame=10, ns=145),
            dict(stage="visible", ns=200),
            dict(stage="F10", event=2, frame=10, ns=300),
            dict(stage="F11", frame=8, ns=310),
            dict(stage="F11", event=2, frame=10, ns=900),
        ]
        result = visibility_recovery(list(reversed(data)))
        self.assertEqual(len(result), 1)
        span = result[0]
        self.assertEqual(span["unmatched"], [{"event": 1, "frame": 9}])
        self.assertEqual(span["newest"], span["resumed"])
        self.assertEqual(span["frames"], [9, 10])
        self.assertEqual(span["shownMS"], 0.0007)

    def test_hidden_tail_needs_a_fresh_presentation(self):
        rows = [
            dict(stage="hidden", ns=10),
            dict(stage="F9", frame=7, ns=11),
            dict(stage="visible", ns=12),
            dict(stage="F10", frame=7, ns=13),
            dict(stage="F11", frame=6, ns=14),
        ]
        for count in (2, 3, 5):
            with self.assertRaises(ValueError):
                visibility_recovery(rows[:count])

    def test_research_audit_rejects_bad_rows_and_deduplicates_backups(self):
        with tempfile.TemporaryDirectory() as root:
            build = pathlib.Path(root)
            nested = build / "audit" / "test"
            nested.mkdir(parents=True)
            row = json.dumps(dict(stage="F9", frame=7, ns=11)) + "\n"
            (build / "sample.jsonl").write_text(row)
            (nested / "copy.jsonl").write_text(row)
            (nested / "smoke.jsonl").write_text("{}\n")
            self.assertEqual(audit(list(research_traces(build))), 1)
            repeated = build / "repeat" / "visible" / "a" / ".build"
            repeated.mkdir(parents=True)
            (repeated / "presentation.jsonl").write_text(row + row)
            self.assertEqual(audit(list(research_traces(build))), 3)
            (nested / "new.jsonl").write_text(
                row + json.dumps(dict(stage="I1", event=3, ns=1, text="forbidden"))
            )
            with self.assertRaises(ValueError):
                audit(list(research_traces(build)))

    def test_retry_uses_successful_commit_and_its_gpu_completion(self):
        discarded = [
            dict(stage="F10", frame=4, event=1, ns=11_100_000),
            dict(stage="gpuDone", frame=4, ns=11_400_000),
        ]
        rows = discarded + response() + [dict(stage="F10", frame=4, event=1, ns=14_000_000)]
        path = first_paths(rows)
        self.assertEqual(path["F9-F10"], [1])
        self.assertEqual(path["F10-gpuDone"], [0.45])
        self.assertEqual(path["gpuDone-F11"], [0.55])

        def trace(items):
            with tempfile.TemporaryDirectory() as tmp:
                f = pathlib.Path(tmp) / "retry.jsonl"
                f.write_text("".join(json.dumps(r) + "\n" for r in items))
                return analyze(f)

        self.assertEqual(trace(rows)["ms"]["F10-gpuDone"]["median"], 0.45)
        missing = [r for r in rows if r["ns"] != 12_450_000]
        self.assertNotIn("F10-gpuDone", first_paths(missing))
        self.assertNotIn("F10-gpuDone", trace(missing)["ms"])

    def test_inconsistent_marker_never_produces_a_join(self):
        rows = [dict(r, event=9) if r["stage"] == "F9" else r for r in response()]
        with self.assertRaises(ValueError):
            first_paths(rows)
        with tempfile.TemporaryDirectory() as tmp:
            f = pathlib.Path(tmp) / "invalid.jsonl"
            f.write_text("".join(json.dumps(r) + "\n" for r in rows))
            with self.assertRaises(ValueError):
                analyze(f)

    def test_device_configuration_must_be_observed(self):
        snapshot = dict(
            encoder=dict(hardwareProperty=True, realTime=True, reordering=False), decoderHardware=True
        )
        self.assertTrue(direct_hardware(snapshot))
        for wrong in [
            {"hardwareProperty": None, "hardware": True},
            {"hardwareProperty": False},
            {"realTime": False},
            {"reordering": True},
        ]:
            self.assertFalse(direct_hardware(snapshot | dict(encoder=snapshot["encoder"] | wrong)))
        self.assertFalse(direct_hardware(snapshot | dict(decoderHardware=False)))
        self.assertFalse(direct_hardware({}))

    def test_presentation_cannot_be_inferred_from_submission_or_gpu(self):
        self.assertFalse(first_paths([r for r in response() if r["stage"] != "F11"]))
        self.assertFalse(first_paths([r for r in response() if r["stage"] != "F9"]))
        self.assertFalse(first_paths([r if r["stage"] != "F3" else dict(r, ns=1) for r in response()]))
        self.assertFalse(first_paths([r if r["stage"] != "F11" else dict(r, frame=22) for r in response()]))

    def test_first_visible_marker_wins_even_if_callback_order_differs(self):
        first = response()
        late = [dict(r, ns=r["ns"] + 5_000_000) for r in response(frame=5) if r["stage"].startswith("F")]
        self.assertEqual(first_paths(late + first)["I1-F11"], [13])
        self.assertEqual(first_paths(late + first[:-3] + first[-2:])["I1-F11"], [18])

    def test_interruption_and_missing_display_detection(self):
        ok = dict(tail=0, gaps=[], errors={"2": 1})
        self.assertFalse(interrupted(ok))
        for issue in [
            dict(tail=None),
            dict(tail=100),
            dict(gaps=[125]),
            dict(hidden=1),
            dict(errors={"7": 1}),
            dict(errors={"8": 1}),
            dict(settings={"occlusions": 1}),
        ]:
            self.assertTrue(interrupted(ok | issue))

    def test_missing_event_needs_a_decoded_and_presented_replacement(self):
        rows = [
            dict(stage="I1", event=1, ns=0),
            dict(stage="F9", frame=5, event=1, ns=2_000_000),
            dict(stage="I1", event=2, ns=3_000_000),
            dict(stage="F9", frame=6, event=2, ns=5_000_000),
            dict(stage="F10", frame=6, event=2, ns=6_000_000),
            dict(stage="F11", frame=6, event=2, ns=9_000_000),
        ]
        self.assertEqual(
            superseded_inputs(rows),
            [dict(event=1, frame=5, replacement=2, nextFrame=6, decodeMS=3, submitMS=4)],
        )
        with self.assertRaises(ValueError):
            superseded_inputs(rows[:-1])
        with self.assertRaises(ValueError):
            superseded_inputs(rows + [dict(stage="F10", event=1, frame=5, ns=2_500_000)])

    def test_startup_discard_references_the_last_submit(self):
        rows = [
            dict(stage="F1", frame=5, ns=0),
            dict(stage="F9", frame=5, ns=10),
            dict(stage="F10", frame=5, ns=15),
            dict(stage="failure", frame=5, count=2, ns=16),
            dict(stage="I1", event=1, ns=20),
            dict(stage="F10", frame=5, ns=25),
            dict(stage="failure", frame=5, count=2, ns=26),
        ]
        before, after = discarded_submissions(rows)
        self.assertLess(before["submittedMS"], 0)
        self.assertGreater(after["submittedMS"], 0)
        self.assertIsNone(after["event"])
        self.assertLess(after["decodedMS"], 0)
        with self.assertRaises(ValueError):
            discarded_submissions(rows + [rows[-1]])

    def test_time_unit_and_retry_accounting(self):
        rows = [
            dict(stage="drawableWait", frame=1, count=1245, ns=3),
            dict(stage="drawableRetry", frame=1, ns=5),
            dict(stage="gpuBusy", frame=1, ns=6),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "t.jsonl"
            path.write_text("".join(json.dumps(r) + "\n" for r in rows))
            d = analyze(path)
            self.assertEqual(d["drawable_wait_ms"]["median"], 1.245)
            self.assertEqual(d["counts"]["gpuBusy"], 1)
            self.assertIsNone(d["input_to_presented_ms"])
        for invalid in [
            dict(rows[0], count=-1),
            dict(rows[0], count=60_000_001),
            dict(rows[1], key=1),
            dict(stage="hidden", ns=4, window=7),
        ]:
            with self.assertRaises(ValueError):
                parse_record(json.dumps(invalid))

    def check_suite_failure(self, timeout=False):
        def launch(args, cwd, **options):
            if timeout and cwd.name == "b":
                raise subprocess.TimeoutExpired(args, 150)
            (cwd / ".build").mkdir()
            (cwd / ".build" / "presentation.jsonl").touch()
            return subprocess.CompletedProcess(args, 0)

        settings = dict(
            decoderHardware=True, encoder=dict(hardwareProperty=True, realTime=True, reordering=False)
        )
        fake = dict(
            times={},
            misses=0,
            interrupted=False,
            events=1001,
            complete=1001,
            timeouts=0,
            busy=0,
            settings=settings,
            errors={},
            coldSubmissionsDiscarded=0,
        )
        # The median passes, but the tail is just over budget.
        values = {"I1-F11": [20.0] * 940 + [28.1] * 61}
        with (
            tempfile.TemporaryDirectory() as tmp,
            contextlib.redirect_stdout(io.StringIO()),
            mock.patch("latency.subprocess.run", side_effect=launch),
            mock.patch("latency.inspect", return_value=(fake, values)),
        ):
            folder = pathlib.Path(tmp) / "run"
            with self.assertRaises(SystemExit):
                run(folder, pathlib.Path(__file__), "scrolling", enforce_goals=True)
            with self.assertRaises(FileExistsError):
                run(folder, pathlib.Path(__file__), "scrolling")
            return json.loads((folder / "qualification.json").read_text())

    def test_strict_latency_limit_fails_a_clean_sequence(self):
        record = self.check_suite_failure()
        self.assertTrue(record["eligible"])
        self.assertFalse(record["goalsMet"])
        self.assertEqual(record["pooled"]["n"], 3003)
        self.assertEqual(record["pooled"]["p95"], 28.1)

    def test_timeout_preserves_the_other_runs_and_fails_closed(self):
        record = self.check_suite_failure(timeout=True)
        self.assertFalse(record["eligible"])
        self.assertIsNone(record["goalsMet"])
        self.assertIsNone(record["pooled"])
        self.assertEqual(record["failures"][0][0], "b")
        self.assertEqual(set(record["runs"]), {"a", "c"})

    def test_both_goal_bounds_are_inclusive(self):
        self.assertTrue(meets_target(dict(median=22, p95=28)))
        self.assertFalse(meets_target(dict(median=22.001, p95=28)))
        self.assertFalse(meets_target(dict(median=21, p95=28.001)))

    def test_per_event_sensitivity_and_aggregate_validation(self):
        samples = first_paths(response() + response(event=2, frame=5))
        costs = tail_costs(samples)
        self.assertEqual(costs["noTransport"]["p95"], 11)
        self.assertEqual(costs["preGPUFinish"]["p95"], 12.45)
        report = describe(samples)
        check_paths(report, 2)
        report["F6-F7"]["mean"] = 99
        with self.assertRaises(ValueError):
            check_paths(report, 2)


if __name__ == "__main__":
    unittest.main()
