#!/usr/bin/env python3
"""Run isolated visible-window trials and verify the first actual presented response to each input."""

import argparse
from collections import defaultdict
import json
import math
from pathlib import Path
import subprocess

from analyze import analyze, parse_record, summary

STEPS = "I1 I2 I3 I4 F1 F2 F3 F4 F5 F7 F8 F9 F10 F11".split()
PRIMARY = [f"{a}-{b}" for a, b in zip(STEPS, STEPS[1:])]
SUPPLEMENTAL = "F5-F6 F6-F7 I1-F9 I1-F10 F1-F10 F10-gpuDone gpuDone-F11".split()
SCROLLING = dict.fromkeys(("a", "b", "c"), "")
VISIBLE = {"a": "", "paced": "--paced", "b": "", "change": "--on-change", "c": ""}
AFTER_PICTURE = {name: (flags + " --after-first-frame").strip() for name, flags in VISIBLE.items()}
QUALIFIED_SUITES = ("visible", "scrolling", "ready")
LAYER = {
    "3sync": "--triple --sync",
    "2sync": "--double --sync",
    "2async": "--double --nosync",
    "3async": "--triple --nosync",
}
PROBES = {"pressure": "--pressure", "cover": "--cover --paced"}
ENCODER = {
    "base": "",
    "ll": "--low-latency",
    "delay": "--zero-delay",
    "ll-delay": "--low-latency --zero-delay",
    "speed": "--speed",
    "all": "--speed --low-latency --zero-delay",
    "speed-delay": "--speed --zero-delay",
    "ll-speed": "--low-latency --speed",
}


def check(ok, why):
    if not ok:
        raise ValueError(why)


def read_json(path):
    return json.loads(path.read_text())


def interrupted(trial):
    return (
        trial.get("tail") is None
        or trial["tail"] >= 100
        or bool(trial["gaps"])
        or bool(trial.get("errors", {}).get("7"))
        or bool(trial.get("errors", {}).get("8"))
        or bool(trial.get("hidden", 0))
        or bool(trial.get("settings", {}).get("occlusions", 0))
    )


def direct_hardware(settings):
    e = settings.get("encoder", {})
    return (
        e.get("hardwareProperty") is True
        and settings.get("decoderHardware") is True
        and e.get("realTime") is True
        and e.get("reordering") is False
    )


def meets_target(stats):
    return stats["median"] <= 22 and stats["p95"] <= 28


def distribution(values):
    if not values:
        return None
    ordered = sorted(values)
    return dict(
        **summary(ordered),
        mean=round(math.fsum(ordered) / len(ordered), 6),
        minimum=round(ordered[0], 4),
        p01=round(ordered[math.ceil(len(ordered) / 100) - 1], 4),
    )


def first_paths(rows):
    """Nanoseconds in, milliseconds out. Follow an event, then the exact frame containing its visible marker."""
    inputs, frames = defaultdict(dict), defaultdict(dict)
    first = {}
    attempts = defaultdict(lambda: defaultdict(list))
    markers = {}
    for row in rows:
        s, t = row["stage"], row["ns"]
        if s.startswith("I"):
            inputs[row["event"]].setdefault(s, t)
        if "frame" in row:
            fid = row["frame"]
            frames[fid].setdefault(s, t)
            if s in ("F10", "gpuDone"):
                attempts[fid][s].append(t)
            if "event" in row and markers.setdefault(fid, row["event"]) != row["event"]:
                raise ValueError("inconsistent frame marker")
        if s == "F11" and "event" in row:
            key = row["event"]
            if key not in first or t < first[key][0]:
                first[key] = (t, row["frame"])
    values = defaultdict(list)
    for event, start in inputs.items():
        if "I1" not in start or event not in first:
            continue
        t, frame = first[event]
        instants = start | frames[frame] | {"F11": t}
        if len(attempts[frame]["F10"]) > 1:
            commits = [c for c in attempts[frame]["F10"] if c <= t]
            if not commits:
                continue
            instants["F10"] = max(commits)
            finishes = [c for c in attempts[frame]["gpuDone"] if instants["F10"] <= c <= t]
            instants.pop("gpuDone", None)
            if finishes:
                instants["gpuDone"] = max(finishes)
        if not all(k in instants for k in STEPS):
            continue
        if any(instants[a] > instants[b] for a, b in zip(STEPS, STEPS[1:])):
            continue
        for label in PRIMARY + ["I1-F11"] + SUPPLEMENTAL:
            a, b = label.split("-")
            if a in instants and b in instants:
                values[label].append((instants[b] - instants[a]) / 1e6)
    return values


def describe(values):
    return {k: distribution(v) for k, v in values.items() if v}


def inspect(path, retain=False):
    a = analyze(path)
    settings = path.with_name(path.stem + "-settings.json")
    trial = dict(
        events=a["counts"].get("I1", 0),
        misses=a["unmatched_present"],
        decodeMisses=a["unmatched_decode"],
        complete=a["response_path"]["complete"],
        errors=dict(a["error_categories"]),
        shown=a["counts"].get("F11", 0),
        submitted=a["counts"].get("F10", 0),
        hidden=a["counts"].get("hidden", 0),
        fps=a["unique_fps"],
        gaps=a["freeze_gaps_ms"],
        tail=a["tail_after_presentation_ms"],
        times=a["input_to_presented_ms"],
        draw=a.get("drawable_wait_ms"),
        settings=read_json(settings) if settings.exists() else {},
    )
    check(a["rate_endpoint"] == "F11" and trial["times"], "No drawable presentation in " + str(path))
    check(trial["misses"] + trial["times"]["n"] == trial["events"], "Input accounting")
    trial["interrupted"] = interrupted(trial)
    for key, label in [("I4-F1", "phase"), ("F3-F4", "encode"), ("F9-F10", "submit"), ("F10-F11", "display")]:
        trial[label] = a["response_path"]["intervals"].get(key)
    values = None
    if retain:
        with path.open() as source:
            rows = [parse_record(line) for line in source]
        values = first_paths(rows)
        check(len(values["I1-F11"]) == trial["complete"], "Different response populations")
        for k, v in a["response_path"]["intervals"].items():
            s = distribution(values[k])
            check(
                all(abs(s[f] - v[f]) <= 0.00011 for f in ("median", "p95", "p99", "mean")), k + " validation"
            )
        hidden_start = None
        hidden_time = 0
        for r in rows:
            if r["stage"] == "hidden" and hidden_start is None:
                hidden_start = r["ns"]
            if r["stage"] == "visible" and hidden_start is not None:
                hidden_time += r["ns"] - hidden_start
                hidden_start = None
        trial["hiddenMS"] = round(hidden_time / 1e6, 4) if hidden_start is None else None
        trial["firstInputNS"] = min(r["ns"] for r in rows if r["stage"] == "I1")
        trial["preInputDiscards"] = sum(
            r["stage"] == "failure" and r.get("count") == 2 and r["ns"] < trial["firstInputNS"] for r in rows
        )
        input_start = trial["firstInputNS"]
        if trial["settings"].get("afterFirstFrame"):
            first_picture = min(r["ns"] for r in rows if r["stage"] == "F11")
            first_sample = min(r["ns"] for r in rows if r["stage"] == "F1")
            trial["startupMS"] = round((first_picture - first_sample) / 1e6, 6)
            trial["leadMS"] = round((input_start - first_picture) / 1e6, 6)
        last_commit = {}
        trial["coldSubmissionsDiscarded"] = 0
        for r in rows:
            if r["stage"] == "F10":
                last_commit[r["frame"]] = r["ns"]
            elif r["stage"] == "failure" and r.get("count") == 2:
                if last_commit.get(r.get("frame"), input_start) < input_start:
                    trial["coldSubmissionsDiscarded"] += 1
        trial["f6AfterF7"] = sum(x < 0 for x in values["F6-F7"])
        trial["over28"] = sum(x > 28 for x in values["I1-F11"])
        trial["lateBeforeSubmit"] = sum(x > 28 for x in values["I1-F10"])
        trial["largestPayload"] = max(r.get("count", 0) for r in rows if r["stage"] == "F4")
        trial["peakPending"] = max((r["count"] for r in rows if r["stage"] == "queue"), default=0)
        trial["timeouts"] = a["error_categories"].get("8", 0)
        trial["busy"] = a["counts"].get("gpuBusy", 0)
        trial["retries"] = a["counts"].get("drawableRetry", 0)
        trial["fallback"] = a["counts"].get("displayFallback", 0)
    return trial, values


def visibility_recovery(rows):
    """Measure actual hidden spans without counting an older in-flight drawable as recovery."""
    timeline = sorted(rows, key=lambda r: r["ns"])
    states = [r for r in timeline if r["stage"] in ("visible", "hidden")]
    spans = []
    missing = {r["event"] for r in timeline if r["stage"] == "I1"} - {
        r.get("event") for r in timeline if r["stage"] == "F11"
    }
    for i, h in enumerate(states):
        if h["stage"] != "hidden":
            continue
        check(i + 1 < len(states) and states[i + 1]["stage"] == "visible", "visibility never restored")
        begin, end = h["ns"], states[i + 1]["ns"]
        hidden_frames = [r for r in timeline if begin <= r["ns"] < end and r["stage"] == "F9"]
        submitted = next((r for r in timeline if r["ns"] >= end and r["stage"] == "F10"), None)
        check(submitted is not None, "visibility restored but submission did not resume")
        available = max(r["frame"] for r in timeline if r["stage"] == "F9" and r["ns"] <= submitted["ns"])
        shown = next(
            (
                r
                for r in timeline
                if r["ns"] >= submitted["ns"] and r["stage"] == "F11" and r["frame"] >= submitted["frame"]
            ),
            None,
        )
        check(shown is not None, "newest submitted frame did not reach presentation")
        spans.append(
            dict(
                hiddenMS=round((end - begin) / 1e6, 4),
                frames=[r["frame"] for r in hidden_frames],
                unmatched=[
                    dict(event=r["event"], frame=r["frame"])
                    for r in hidden_frames
                    if r.get("event") in missing
                ],
                resumed=submitted["frame"],
                newest=available,
                submitMS=round((submitted["ns"] - end) / 1e6, 4),
                shownMS=round((shown["ns"] - end) / 1e6, 4),
            )
        )
    return spans


def intervention(path):
    data = read_json(path.with_name(path.stem + "-diagnostics.json"))
    with path.open() as source:
        rows = [parse_record(line) for line in source]
    resume = next(r for r in rows if r["stage"] == "F10" and r["ns"] > data["end"])
    newest = max(r["frame"] for r in rows if r["stage"] == "F9" and r["ns"] <= resume["ns"])
    first = next(
        r for r in rows if r["stage"] == "F11" and r["ns"] > data["end"] and r["frame"] >= resume["frame"]
    )
    return dict(
        held=data["held"],
        duration=round((data["end"] - data["start"]) / 1e6, 4),
        decoded=data["decodedAfter"] - data["decodedBefore"],
        sent=data["submittedAfter"] - data["submittedBefore"],
        mainGap=data["mainGapMS"],
        resumed=resume["frame"],
        newest=newest,
        behind=newest - resume["frame"],
        submitMS=round((resume["ns"] - data["end"]) / 1e6, 4),
        shownMS=round((first["ns"] - data["end"]) / 1e6, 4),
        tail=analyze(path)["tail_after_presentation_ms"],
    )


def run(output, binary, suite, enforce_goals=False):
    cases, n = {
        "visible": (VISIBLE, 1001),
        "scrolling": (SCROLLING, 1001),
        "ready": (AFTER_PICTURE, 1001),
        "layers": (LAYER, 201),
        "recovery": (PROBES, 151),
        "encoder": (ENCODER, 161),
    }[suite]
    binary = binary.resolve(strict=True)
    output.mkdir(parents=True, exist_ok=False)
    failures = []
    scrolling = []
    records = {}
    for label, flags in cases.items():
        run_dir = output / label
        run_dir.mkdir()
        events = 201 if label == "cover" else n
        args = [str(binary), "present", str(events), *flags.split()]
        print(label, " ".join(args[1:]), flush=True)
        try:
            with (run_dir / "out.log").open("w") as log:
                result = subprocess.run(args, cwd=run_dir, stdout=log, stderr=subprocess.STDOUT, timeout=150)
            (path,) = (run_dir / ".build").glob("*.jsonl")
            if suite == "recovery":
                data = intervention(path)
                check(
                    data["behind"] <= 1 and data["tail"] < 100 and data["decoded"] > 0, "Recovery was stale"
                )
                if label == "pressure":
                    check(data["mainGap"] < 100, "Drawable pressure blocked the main thread")
                check(result.returncode == 0, "Intervention failed")
                print(json.dumps(data), flush=True)
            else:
                t, values = inspect(path, retain=suite in QUALIFIED_SUITES)
                records[label] = t
                print(t["times"], "missed", t["misses"], "interrupted", t["interrupted"], flush=True)
                check(not t["interrupted"] and t["events"] == events, "Interrupted or incomplete trial")
                # Low latency VT variants are deliberately treated as probes when the hardware flag is unavailable.
                check(result.returncode == 0, "Benchmark command failed")
                if suite != "encoder" or "--low-latency" not in flags:
                    check(direct_hardware(t["settings"]), "Hardware readback missing")
                if suite in QUALIFIED_SUITES:
                    check(t["complete"] == events, "Missing response path")
                    if suite == "ready":
                        check(t.get("leadMS", 0) > 0 and t.get("startupMS", 0) > 0, "No picture before input")
                    check(
                        t["timeouts"] == 0
                        and t["busy"] == 0
                        and set(t["errors"]) <= {"2"}
                        and t["errors"].get("2", 0) == t["coldSubmissionsDiscarded"],
                        "Visible sequence had a rendering failure",
                    )
                    if label in SCROLLING:
                        scrolling.extend(values["I1-F11"])
        except (ValueError, OSError, StopIteration, subprocess.TimeoutExpired) as error:
            failures.append((label, str(error)))
    if suite in QUALIFIED_SUITES:
        ok = not failures and len(scrolling) == 3003
        stats = distribution(scrolling) if ok else None
        if stats is not None:
            print("Three scrolling trials pooled (ms)", stats, "22/28 goals met", meets_target(stats))
        record = dict(
            runs=records,
            failures=failures,
            eligible=ok,
            pooled=stats,
            goalsMet=meets_target(stats) if ok else None,
        )
        (output / "qualification.json").write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
        if not failures and not ok:
            raise SystemExit("Incorrect number of scrolling samples. See qualification.json.")
        if enforce_goals and ok and not meets_target(stats):
            raise SystemExit(
                "The clean presentation measurements exceed the 22/28 ms goal. See qualification.json."
            )
    if failures:
        raise SystemExit(f"Trial failures, all traces preserved in {output}: {failures}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=[*QUALIFIED_SUITES, "layers", "recovery", "encoder"])
    parser.add_argument(
        "output", type=Path, help="New directory for raw traces. Use a subdirectory of .build."
    )
    parser.add_argument("--binary", type=Path, default=Path(".build/native/nearview-lab"))
    parser.add_argument(
        "--check-goals",
        action="store_true",
        help="For visible, scrolling or ready, exit unsuccessfully when the pooled median exceeds 22 ms or p95 exceeds 28 ms.",
    )
    args = parser.parse_args()
    if args.check_goals and args.suite not in QUALIFIED_SUITES:
        parser.error("--check-goals requires the visible, scrolling or ready suite")
    run(args.output, args.binary, args.suite, args.check_goals)
