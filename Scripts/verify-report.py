#!/usr/bin/env python3
"""Verify saved measurements and reconstruct Markdown and CSV in a temporary folder."""

import argparse
from collections import defaultdict

import csv
import json
import math
import pathlib
import tempfile

from impairment_report import build
from results import check, report, validate

P = pathlib.Path
root = P(__file__).resolve().parents[1]
folder = root / "Benchmarks"


def read(path):
    return json.loads(path.read_text())


def verify_presentation(item):
    n = item["counts"]["I1"]
    p = item["input_to_presented_ms"]
    check(item["unmatched_present"] + p["n"] == n, "unaccounted input marker")
    check(0 < p["median"] <= p["p95"] <= p["p99"] <= p["max"], "presentation percentiles")
    check(p["n"] <= item["counts"]["F11"] <= item["counts"]["F10"], "drawable counts")
    path = item["response_path"]
    check(path["complete"] + path["incomplete"] + path["reversed_time"] == n, "path counts")
    check(all(row["n"] == path["complete"] for row in path["intervals"].values()), "matched path population")
    if path["complete"]:
        pieces = math.fsum(row["mean"] for key, row in path["intervals"].items() if key != "I1-F11")
        check(abs(pieces - path["intervals"]["I1-F11"]["mean"]) < 0.001, "response timing sum")


def direct_intervals(paths, expected):
    """Independent nearest-rank replay of the primary table, without the report analyzer."""
    observations = defaultdict(list)
    missing = []
    for label, path in paths:
        inputs, frames, marker, seen = defaultdict(dict), defaultdict(dict), {}, {}
        with path.open() as f:
            for line in f:
                r = json.loads(line)
                stage, ns = r["stage"], r["ns"]
                if stage in ("I1", "I2", "I3", "I4"):
                    check(stage not in inputs[r["event"]], "repeated input stage")
                    inputs[r["event"]][stage] = ns
                elif stage in ("F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "gpuDone"):
                    frame = r["frame"]
                    if stage == "F9":
                        marker[frame] = r.get("event")
                    if stage == "F11" and r.get("event"):
                        event = r["event"]
                        if event not in seen or ns < seen[event][0]:
                            seen[event] = (ns, frame)
                    frames[frame][stage] = ns
        check(len(inputs) == 1001 and set(seen).issubset(inputs), "unexpected marker population")
        for event, start in inputs.items():
            if event not in seen:
                missing.append((label, event))
                continue
            shown, frame = seen[event]
            check(marker[frame] == event and frames[frame]["F11"] == shown, "presentation marker mismatch")
            chain = {**start, **frames[frame]}
            for pair in expected:
                a, b = pair.split("-")
                duration = chain[b] - chain[a]
                check(pair == "F6-F7" or duration >= 0, "backward primary path")
                observations[pair].append(duration)
    for pair, values in observations.items():
        values.sort()
        saved = expected[pair]
        check(len(values) == saved["n"], "different interval count")
        for metric, q in (("p01", 0.01), ("median", 0.5), ("p95", 0.95), ("p99", 0.99), ("max", 1)):
            nearest = values[math.ceil(len(values) * q) - 1] / 1e6
            check(abs(nearest - saved[metric]) < 0.00011, "mismatched percentile " + pair + " " + metric)
        check(
            abs(values[0] / 1e6 - saved["minimum"]) < 0.00011
            and abs(sum(values) / len(values) / 1e6 - saved["mean"]) < 0.0000011,
            "mismatched floor or mean",
        )
    return missing


def verify_local(source, audit):
    check(
        not direct_intervals([("reference", source / "original/presentation.jsonl")], audit["before"]),
        "incomplete reference",
    )
    paths = [
        (name + "-" + key, source / folder / key / ".build/presentation.jsonl")
        for name, folder in [("final", "qualification/visible"), ("post", "post-soak")]
        for key in "abc"
    ]
    missing = direct_intervals(paths, audit["lastBuild"]["all"]["paths"])
    check(missing == [("final-b", 355)], "different missing response")
    if "releaseMatrix" in audit:
        source_rows = [
            json.loads(x) for x in (source / "final-matrix/.build/matrix.jsonl").read_text().splitlines()
        ]
        check(
            sorted(source_rows, key=lambda r: (r["profile"], r["target"], r["renderer"], r["path"]))
            == audit["releaseMatrix"],
            "release rows differ from lab",
        )
    print(
        "Replayed 1,001 reference and 6,005 final responses independently. One unmatched final input (355)."
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--local-traces",
        type=P,
        nargs="?",
        const=root / ".build/audit",
        help="Also replay the ignored local audit recordings if available.",
    )
    args = parser.parse_args()
    current = read(folder / "matrix.json")
    for name in ("matrix.json", "matrix-baseline.json"):
        path = folder / name
        if not path.exists():
            continue
        d = read(path)
        validate(d["rows"])
        for k in ("presentation", "paced"):
            if d.get(k):
                verify_presentation(d[k])
                if name == "matrix.json":
                    check(d[k]["tail_after_presentation_ms"] < 100, "incomplete presentation tail")
                    check(d[k].get("error_categories", {}).get("7", 0) == 0, "covered qualification window")
    if (folder / "cadence-review.json").exists():
        for item in read(folder / "cadence-review.json").values():
            verify_presentation(item)
    for name in ("soak.json", "soak-baseline.json"):
        path = folder / name
        if not path.exists():
            continue
        data = read(path)
        check(len(data) == 20 and data[-1]["seconds"] >= 600, "incomplete ten-minute run")
        check(all(r["errors"] == 0 and r["peakPending"] <= 3 for r in data), "endurance failure")
    with (folder / "quality.csv").open() as f:
        q = list(csv.DictReader(f))
    with (folder / "stages.csv").open() as f:
        s = list(csv.DictReader(f))
    check(len(q) == len(current["rows"]) == 100, "quality table shape")
    check(len(s) == sum(len(row["timings"]) for row in current["rows"]), "stage table shape")
    from optimization import verify

    audit = read(folder / "optimization.json")
    verify(audit, current)
    from vsync import collect as collect_sync, trials, verify as verify_sync

    for filename, subdir in (("vsync-first.json", "vsync"), ("vsync.json", "final-vsync")):
        sync = read(folder / filename)
        verify_sync(sync)
        if not args.local_traces:
            continue
        recordings = args.local_traces.parent / "polish" / subdir
        check(collect_sync(recordings) == sync, "VSync aggregates differ from traces")
        for mode, stats in sync["pooled"].items():
            recordings_for_mode = [
                (p.parent.parent.name, p) for name, p in trials(recordings) if name == mode
            ]
            misses = direct_intervals(recordings_for_mode, stats)
            check(
                len(misses) + stats["I1-F11"]["n"] == 1001 * len(recordings_for_mode),
                "VSync replay population",
            )
            print(
                "Independent VSync",
                filename,
                mode,
                "replay matched",
                stats["I1-F11"]["n"],
                "markers, missed",
                len(misses),
            )
    from wifi import collect as collect_wifi, read as read_wifi, verify as verify_wifi

    physical = read_wifi(folder / "wifi.json")
    verify_wifi(physical)
    if args.local_traces:
        selection = args.local_traces.parent / "reports" / "wifi-index.json"
        if selection.exists():
            check(collect_wifi(selection) == physical, "Physical Wi-Fi aggregates differ from traces")
            print("Physical Wi-Fi replay matched all selected sessions and redacted reports.")
        verify_local(args.local_traces, audit)
    if "releaseMatrix" in audit:
        with (folder / "quality-audit.csv").open() as f:
            extra = list(csv.DictReader(f))
        with (folder / "stages-audit.csv").open() as f:
            intervals = list(csv.DictReader(f))
        check(len(extra) == 100 and len(intervals) == 1200, "post-audit matrix dimensions")
        print(f"Rebuilt lab matrix has {len(extra)} conditions and {len(intervals)} stage rows.")
    with tempfile.TemporaryDirectory() as tmp:
        target = P(tmp) / "Benchmarks"
        target.mkdir()
        for name in [
            "matrix-baseline.json",
            "soak-baseline.json",
            "cadence-review.json",
            "optimization.json",
            "vsync-first.json",
            "vsync.json",
            "wifi.json",
            "companion.json",
            "wan.json",
            "ios-simulator-v02.json",
            "interactive.csv",
        ]:
            if (folder / name).exists():
                (target / name).write_bytes((folder / name).read_bytes())
        build(target, folder)
        report(current, target)
        for path in target.iterdir():
            original = folder / path.name
            check(original.read_bytes() == path.read_bytes(), f"stale generated file {path.name}")
        check(
            (root / "BENCHMARKS.md").read_bytes() == (target.parent / "BENCHMARKS.md").read_bytes(),
            "stale benchmark report",
        )
    print(
        f"Verified saved aggregates and regenerated the report byte for byte. "
        f"{len(q)} comparison rows, {len(s)} stage rows and {len(audit['endurance'])} audit endurance runs."
    )


if __name__ == "__main__":
    main()
