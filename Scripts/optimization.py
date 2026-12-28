#!/usr/bin/env python3
"""Aggregate the audit's isolated runs. Only timing, counters and configuration leave .build."""

import argparse
from collections import defaultdict
import json
import math
from pathlib import Path

from latency import (
    PRIMARY,
    SCROLLING,
    meets_target,
    VISIBLE,
    check,
    describe,
    direct_hardware,
    distribution,
    inspect,
    intervention,
    interrupted,
    read_json,
    visibility_recovery,
)
from analyze import analyze, parse_record

P = Path
METRICS = ["median", "p95", "p99"]
COMPARISON = list(SCROLLING)
HISTORICAL = ("paced-interrupted", "immediate-occlusion", "extra-occlusion")


def forensic(path):
    with path.open() as f:
        rows = [parse_record(line) for line in f]
    result = {
        s: {"frame": last["frame"], "ms": round(last["ns"] / 1e6, 4)}
        for s in ("F9", "F10", "F11")
        for last in [max((r for r in rows if r["stage"] == s), key=lambda r: r["ns"])]
    }
    sends = {r["frame"]: r["ns"] for r in rows if r["stage"] == "F10"}
    result["zeroTime"] = [
        {"frame": r["frame"], "afterSubmit": round((r["ns"] - sends[r["frame"]]) / 1e6, 4)}
        for r in rows
        if r["stage"] == "failure" and r["count"] == 2 and r["frame"] in sends
    ]
    result["occlusionMS"] = [
        round(r["ns"] / 1e6, 4) for r in rows if r["stage"] == "failure" and r["count"] == 7
    ]
    t, _ = inspect(path)
    result.update({k: t[k] for k in ("misses", "events", "gaps", "tail", "interrupted")})
    return result


def superseded_inputs(rows):
    """Find missing markers whose replacement reached the next real Metal submit."""
    sent = {r["event"] for r in rows if r["stage"] == "I1"}
    shown = {r.get("event") for r in rows if r["stage"] == "F11"}
    timeline = sorted(rows, key=lambda r: r["ns"])
    result = []
    for event in sorted(sent - shown):
        frames = [r for r in timeline if r["stage"] == "F9" and r.get("event") == event]
        check(frames, "missing decoder evidence for unshown input")
        last = frames[-1]
        check(
            not any(r["stage"] == "F10" and r.get("event") == event for r in timeline),
            "unshown input was submitted",
        )
        next_submit = next(r for r in timeline if r["stage"] == "F10" and r["ns"] > last["ns"])
        changed = next(r for r in timeline if r["stage"] == "F9" and r["frame"] == next_submit["frame"])
        check(
            last["ns"] < changed["ns"] <= next_submit["ns"]
            and changed.get("event", 0) > event
            and changed.get("event") == next_submit.get("event")
            and next_submit["event"] in shown,
            "unproven supersession",
        )
        result.append(
            dict(
                event=event,
                frame=last["frame"],
                replacement=changed["event"],
                nextFrame=changed["frame"],
                decodeMS=round((changed["ns"] - last["ns"]) / 1e6, 6),
                submitMS=round((next_submit["ns"] - last["ns"]) / 1e6, 6),
            )
        )
    return result


def discarded_submissions(rows):
    """Account for invalid drawable times even if the decoded frame predates I1."""
    first = min(r["ns"] for r in rows if r["stage"] == "I1")
    generated, received, submitted, events = {}, {}, {}, []
    for row in rows:
        f = row.get("frame")
        if row["stage"] == "F1":
            generated[f] = row["ns"]
        elif row["stage"] == "F9":
            received[f] = row
        elif row["stage"] == "F10":
            submitted[f] = row["ns"]
        elif row["stage"] == "failure" and row.get("count") == 2:
            check(f in generated and f in received and f in submitted, "unmatched discarded frame")
            events.append(
                dict(
                    frame=f,
                    event=received[f].get("event"),
                    generatedMS=round((generated[f] - first) / 1e6, 6),
                    decodedMS=round((received[f]["ns"] - first) / 1e6, 6),
                    submittedMS=round((submitted.pop(f) - first) / 1e6, 6),
                    failureMS=round((row["ns"] - first) / 1e6, 6),
                )
            )
    return events


def summary_experiment(path):
    t, _ = inspect(path)
    for k in ("phase", "encode", "submit", "display", "times", "draw"):
        if t[k]:
            t[k] = {metric: t[k][metric] for metric in METRICS}
    return t


def tail_costs(pooled):
    total = pooled["I1-F11"]
    out = {}
    for label, pieces in {
        "preGPUFinish": ["gpuDone-F11"],
        "noPhase": ["I4-F1"],
        "noEncode": ["F3-F4"],
        "noTransport": ["I2-I3", "F5-F7"],
    }.items():
        check(all(len(pooled[k]) == len(total) for k in pieces), "missing quantity for " + label)
        out[label] = distribution([t - sum(pooled[k][i] for k in pieces) for i, t in enumerate(total)])
    out["over28"] = sum(t > 28 for t in total)
    out["overAtGPU"] = sum(t - post > 28 for t, post in zip(total, pooled["gpuDone-F11"]))
    out["overAtF10"] = sum(t > 28 for t in pooled["I1-F10"])
    return out


def qualify(folder, *populations, cases=VISIBLE):
    pooled = defaultdict(list)
    runs = {}
    for label in cases:
        (path,) = (folder(label) / ".build").glob("*.jsonl")
        record, values = inspect(path, retain=True)
        runs[label] = record
        if label in COMPARISON:
            for k, v in values.items():
                pooled[k].extend(v)
                for pools in populations:
                    pools["all"][k].extend(v)
                    if not record["interrupted"]:
                        pools["visible"][k].extend(v)
    return dict(runs=runs, after=describe(pooled), tailCosts=tail_costs(pooled))


def collect(root):
    historical = root / "original"
    trials = root / "trials"
    original, paths = inspect(historical / "presentation.jsonl", retain=True)
    result = dict(
        before=describe(paths),
        original=original,
        history={name: forensic(historical / (name + ".jsonl")) for name in HISTORICAL},
    )
    pools = {k: defaultdict(list) for k in ["all", "visible"]}
    current = {k: defaultdict(list) for k in ["all", "visible"]}
    result.update(qualify(lambda label: trials / ("panel-" + label), pools))
    repeated = root / "recheck" / "visible"
    if repeated.is_dir():
        result["repeat"] = qualify(lambda label: repeated / label, pools)
        final = root / "qualification" / "visible"
        if (final / "qualification.json").exists():
            result["final"] = qualify(lambda label: final / label, pools, current)
            saved = read_json(final / "qualification.json")
            check(saved["runs"] == result["final"]["runs"], "independent presentation records differ")
            if saved["eligible"]:
                check(saved["pooled"] == result["final"]["after"]["I1-F11"], "saved presentation population")
        result["pooled"] = {k: dict(paths=describe(v), costs=tail_costs(v)) for k, v in pools.items()}
    post = root / "post-soak"
    if (post / "qualification.json").exists():
        confirmation = qualify(lambda label: post / label, pools, current, cases=SCROLLING)
        saved = read_json(post / "qualification.json")
        check(saved["runs"] == confirmation["runs"], "post-soak records differ")
        if saved["eligible"]:
            check(saved["pooled"] == confirmation["after"]["I1-F11"], "post-soak population mismatch")
        confirmation.update(
            eligible=saved["eligible"], goalsMet=saved["goalsMet"], failures=saved["failures"]
        )
        confirmation["discards"] = {}
        for label in SCROLLING:
            with (post / label / ".build/presentation.jsonl").open() as f:
                confirmation["discards"][label] = discarded_submissions([parse_record(line) for line in f])
        result["postSoak"] = confirmation
        for cohort, samples in [("allRuns", pools), ("lastBuild", current)]:
            result[cohort] = {k: dict(paths=describe(v), costs=tail_costs(v)) for k, v in samples.items()}
    ready = root / "ready"
    if (ready / "qualification.json").exists():
        saved = read_json(ready / "qualification.json")
        confirmed = qualify(lambda label: ready / label)
        check(saved["runs"] == confirmed["runs"], "first-picture records differ")
        if saved["eligible"]:
            check(saved["pooled"] == confirmed["after"]["I1-F11"], "first-picture population mismatch")
        confirmed.update(eligible=saved["eligible"], goalsMet=saved["goalsMet"], failures=saved["failures"])
        confirmed["superseded"] = {}
        confirmed["pressure"] = {}
        for label, trial in confirmed["runs"].items():
            if trial["busy"]:
                (path,) = (ready / label / ".build").glob("*.jsonl")
                with path.open() as f:
                    timeline = [parse_record(line) for line in f]
                first = trial["firstInputNS"]
                confirmed["pressure"][label] = [
                    dict(frame=r["frame"], beforeMS=round((first - r["ns"]) / 1e6, 6))
                    for r in timeline
                    if r["stage"] == "gpuBusy"
                ]
            if trial["misses"] and not trial["hidden"]:
                (path,) = (ready / label / ".build").glob("*.jsonl")
                with path.open() as f:
                    confirmed["superseded"][label] = superseded_inputs([parse_record(line) for line in f])
        result["afterPicture"] = confirmed
    result["coverage"] = {}
    for group, folder in [
        ("repeat", "recheck/visible"),
        ("final", "qualification/visible"),
        ("postSoak", "post-soak"),
        ("afterPicture", "ready"),
    ]:
        if group not in result:
            continue
        for key, trial in result[group]["runs"].items():
            if not trial["hidden"]:
                continue
            (p,) = (root / folder / key / ".build").glob("*.jsonl")
            with p.open() as f:
                result["coverage"][f"{group}-{key}"] = visibility_recovery([parse_record(line) for line in f])
    result["stress"] = {
        label: {
            name: intervention(trials / label / ".build" / (name + ".jsonl"))
            for name in ["pressure", "cover"]
        }
        for label in ("before", "after", "recovery")
    }
    experiments = {}
    for item in sorted(trials.iterdir()):
        if item.name.startswith(("q", "m", "enc-", "refresh-", "long-", "final-")):
            found = list((item / ".build").glob("*.jsonl"))
            if not found:
                continue
            (path,) = found
            experiments[item.name] = summary_experiment(path)
    result["experiments"] = experiments
    for name in ["layers", "recovery", "encoder"]:
        folder = root / "recheck" / name
        if not folder.is_dir():
            continue
        if name == "recovery":
            result["stress"]["recheck"] = {
                n: intervention(folder / n / ".build" / (n + ".jsonl")) for n in ("pressure", "cover")
            }
        else:
            for path in sorted(folder.glob("*/.build/*.jsonl")):
                experiments["recheck-" + name + "-" + path.parents[1].name] = summary_experiment(path)
    final_recovery = root / "qualification" / "recovery"
    if (final_recovery / "cover" / ".build" / "cover-diagnostics.json").exists():
        result["stress"]["final"] = {
            k: intervention(final_recovery / k / ".build" / (k + ".jsonl")) for k in ("pressure", "cover")
        }
    probe_path = root / "scheduling-lab" / "trials"
    result["schedule"] = {}
    for file in sorted(probe_path.glob("*/summary.json")):
        rec = read_json(file)
        result["schedule"][file.parent.name] = {
            k: rec[k]
            for k in ("mode", "events", "visible", "input", "misses", "encode", "display", "return", "gaps")
        }
    codec_probe = root / "codec-lab" / "trials"
    if codec_probe.is_dir():
        result["codecProbes"] = {}
        for path in sorted(codec_probe.glob("*/summary.json")):
            rec = read_json(path)
            trace = analyze(path.parent / ".build" / "interactive.jsonl")
            check(
                rec["encode"] == trace["ms"]["F3-F4"]
                and rec["received"] == trace["input_to_decoded_ms"]
                and rec["missing"] == trace["unmatched_decode"],
                "codec readback differs from trace",
            )
            result["codecProbes"][path.parent.name] = rec
    windows = root / "codec-lab" / "visible"
    if windows.is_dir():
        result["codecWindows"] = {}
        for path in sorted(windows.glob("*/data.json")):
            doc = read_json(path)
            raw = path.parent / ".build/presentation.jsonl"
            replay, _ = inspect(raw, retain=True)
            check(doc["result"] == replay, "window trace does not match readback")
            if replay["hidden"]:
                with raw.open() as f:
                    doc["coverage"] = visibility_recovery([parse_record(line) for line in f])
            result["codecWindows"][path.parent.name] = doc
    quality = root / "codec-lab" / "quality"
    if quality.is_dir():
        result["codecQuality"] = {}
        for trial in sorted(quality.glob("*/quality.json")):
            records = read_json(trial)
            original = [
                json.loads(x) for x in (trial.parent / ".build/matrix.jsonl").read_text().splitlines()
            ]
            check(
                original == [{k: v for k, v in row.items() if k != "encoder"} for row in records],
                "fidelity samples changed",
            )
            result["codecQuality"][trial.parent.name] = sorted(records, key=lambda r: r["target"])
    extra = root / "hardening" / ".build"
    if extra.is_dir():
        items = [read_json(extra / (name + "-loop.json")) for name in ("impaired", "protected")]
        rows = [json.loads(line) for line in (extra / "smoke.jsonl").read_text().splitlines()]
        result["hardening"] = dict(
            loss=items,
            virtual=read_json(extra / "impairment.json"),
            smoke=[
                {
                    k: r[k]
                    for k in (
                        "profile",
                        "renderer",
                        "target",
                        "path",
                        "frames",
                        "submitted",
                        "decoded",
                        "expired",
                        "recovered",
                        "skipped",
                        "hardwareDecode",
                        "hardwareEncode",
                    )
                }
                for r in rows
            ],
        )
    matrix_file = root / "final-matrix/.build/matrix.jsonl"
    if matrix_file.is_file():
        result["releaseMatrix"] = sorted(
            [json.loads(line) for line in matrix_file.read_text().splitlines()],
            key=lambda r: (r["profile"], r["target"], r["renderer"], r["path"]),
        )
    result["endurance"] = []
    for path in sorted(trials.glob("endurance*/.build/soak-600.json")):
        samples = read_json(path)
        if len(samples) == 20 and samples[-1]["seconds"] >= 600:
            result["endurance"].append(samples)
    return result


def check_paths(paths, count):
    check(all(k in paths for k in PRIMARY + ["I1-F11", "F5-F6", "F6-F7", "I1-F10"]), "missing latency stage")
    for label, stats in paths.items():
        check(stats["n"] == count, f"unmatched {label}")
        quantiles = [stats[q] for q in ["minimum", "p01", "median", "p95", "p99", "max"]]
        check(
            quantiles == sorted(quantiles)
            and all(math.isfinite(x) for x in quantiles)
            and (label == "F6-F7" or quantiles[0] >= 0),
            "bad distribution " + label,
        )
        check(quantiles[0] - 0.0001 <= stats["mean"] <= quantiles[-1] + 0.0001, "mean outside distribution")
    check(
        abs(math.fsum(paths[k]["mean"] for k in PRIMARY) - paths["I1-F11"]["mean"]) < 0.0001,
        "mean decomposition",
    )
    check(
        abs(paths["F5-F6"]["mean"] + paths["F6-F7"]["mean"] - paths["F5-F7"]["mean"]) < 0.0001,
        "sender completion accounting",
    )
    if "gpuDone-F11" in paths:
        check(
            abs(paths["F10-gpuDone"]["mean"] + paths["gpuDone-F11"]["mean"] - paths["F10-F11"]["mean"])
            < 0.0001,
            "GPU/display timing decomposition",
        )


def verify(result, matrix, complete=True):
    check_paths(result["before"], 1001)
    check_paths(result["after"], 3003)
    baseline = matrix["presentation"]["response_path"]["intervals"]
    for k, row in baseline.items():
        check(
            all(abs(result["before"][k][m] - row[m]) < 0.00011 for m in METRICS + ["mean"]),
            "changed original " + k,
        )
    check(
        set(result["history"]) == set(HISTORICAL)
        and all(x["interrupted"] for x in result["history"].values()),
        "missing historical interruptions",
    )
    check(set(result["runs"]) == set(VISIBLE), "missing audit trial")
    for k, r in result["runs"].items():
        s = r["settings"]
        check(
            not interrupted(r)
            and not r["interrupted"]
            and r["misses"] == r["decodeMisses"] == 0
            and r["complete"] == r["events"] == s["events"] == r["times"]["n"] == 1001,
            "incomplete trial " + k,
        )
        check(r["shown"] <= r["submitted"] and r["shown"] >= 1001 and r["peakPending"] <= 3, "invalid counts")
        check(
            direct_hardware(s)
            and not s["encoder"]["lowLatencyRequested"]
            and not s["withTransaction"]
            and s["encoder"].get("maxDelay") == 0
            and s["onChange"] == (k == "change")
            and s["paced"] == (k == "paced")
            and not s["metalLink"]
            and s["displaySync"] == (k == "paced")
            and s["drawableCount"] == (3 if k == "paced" else 2),
            "wrong test conditions " + k,
        )
        check(
            r["errors"].get("2", 0) == r["preInputDiscards"]
            and set(r["errors"]) <= {"2"}
            and r["timeouts"] == r["busy"] == 0,
            "unexpected test-window errors " + k,
        )
    if complete:
        check("repeat" in result and "final" in result, "missing full evaluation")
    for name in ("repeat", "final", "postSoak", "afterPicture"):
        if name not in result:
            continue
        repeat = result[name]
        check_paths(repeat["after"], sum(repeat["runs"][k]["complete"] for k in COMPARISON))
        expected = SCROLLING if name == "postSoak" else VISIBLE
        check(set(repeat["runs"]) == set(expected), "missing repeat")
        if name in ("postSoak", "afterPicture"):
            clean = not repeat["failures"] and all(
                not t["interrupted"] and t["complete"] == 1001 for t in repeat["runs"].values()
            )
            check(clean == repeat["eligible"], name + " eligibility")
            verdict = meets_target(repeat["after"]["I1-F11"]) if clean else None
            check(repeat["goalsMet"] == verdict, name + " performance verdict")
            check(
                repeat["tailCosts"]["over28"] == sum(repeat["runs"][key]["over28"] for key in SCROLLING),
                name + " tail count",
            )
        for key, t in repeat["runs"].items():
            previous = result["runs"][key]
            s = t["settings"]
            check(t["interrupted"] == interrupted(t), "recheck classification")
            if name == "afterPicture":
                check(
                    s.get("afterFirstFrame") is True and t["leadMS"] > 0 and t["startupMS"] > 0,
                    "first frame diagnostic",
                )
            else:
                check(not s.get("afterFirstFrame", False), "unexpected startup wait")
            check(
                all(
                    s[f] == previous["settings"][f]
                    for f in (
                        "events",
                        "drawableCount",
                        "displaySync",
                        "onChange",
                        "withTransaction",
                        "paced",
                        "metalLink",
                    )
                ),
                "repeat configuration",
            )
            check(
                direct_hardware(s)
                and t["events"] == t["complete"] + t["misses"] == 1001
                and t["complete"] == t["times"]["n"]
                and not t["decodeMisses"],
                "incomplete repeat",
            )
            # This checks report accounting. The runner still fails every covered trial.
            spans = result["coverage"].get(f"{name}-{key}", [])
            check(
                len(spans) == t["hidden"] == s["occlusions"] and bool(spans) == t["interrupted"],
                "unexplained interruption",
            )
            lost = {r["event"] for span in spans for r in span["unmatched"]}
            if name == "afterPicture" and key in repeat["superseded"]:
                items = repeat["superseded"][key]
                check(
                    not spans
                    and not repeat["eligible"]
                    and [key, "Missing response path"] in repeat["failures"],
                    "missing response did not fail the diagnostic",
                )
                for item in items:
                    check(
                        0 < item["event"] < item["replacement"] <= t["events"]
                        and item["frame"] < item["nextFrame"]
                        and 0 < item["decodeMS"] <= item["submitMS"],
                        "invalid supersession",
                    )
                    lost.add(item["event"])
            check(len(lost) == t["misses"], "input miss without a recorded cause")
            check(abs(sum(r["hiddenMS"] for r in spans) - t["hiddenMS"]) < 0.001, "hidden duration mismatch")
            check(
                all(0 <= r["newest"] - r["resumed"] <= 1 and r["shownMS"] < 100 for r in spans),
                "stale resume",
            )
            late = 0
            pressure = repeat.get("pressure", {}).get(key, [])
            if pressure:
                check(
                    name == "afterPicture"
                    and not repeat["eligible"]
                    and [key, "Visible sequence had a rendering failure"] in repeat["failures"],
                    "GPU backpressure must fail qualification",
                )
                check(
                    all(r["beforeMS"] > 0 and r["frame"] > 0 for r in pressure),
                    "GPU saturation during interactive use",
                )
            if name == "postSoak":
                discards = repeat["discards"][key]
                check(len(discards) == t["errors"].get("2", 0), "unaccounted zero-time callback")
                check(
                    all(
                        d["event"] is None
                        and d["generatedMS"] <= d["decodedMS"] < 0
                        and d["decodedMS"] <= d["submittedMS"] <= d["failureMS"]
                        for d in discards
                    ),
                    "discard after first input decode",
                )
                late = sum(d["submittedMS"] >= 0 for d in discards)
                if late:
                    check(
                        [key, "Visible sequence had a rendering failure"] in repeat["failures"]
                        and not repeat["eligible"],
                        "late submit must fail qualification",
                    )
            check(
                t["errors"].get("2", 0) == t["coldSubmissionsDiscarded"] + late
                and set(t["errors"]) <= {"2", "7"}
                and t["busy"] == len(pressure)
                and not t["timeouts"],
                "unexpected repeat error",
            )
    primary = [result["runs"]] + [result[k]["runs"] for k in ("repeat", "final") if k in result]
    groups = {"pooled": primary} if "pooled" in result else {}
    if "postSoak" in result:
        groups.update(
            allRuns=primary + [result["postSoak"]["runs"]],
            lastBuild=[result["final"]["runs"], result["postSoak"]["runs"]],
        )
    for cohort, records in groups.items():
        check(set(result[cohort]) == {"all", "visible"}, "missing visibility cohort")
        for label, pooled in result[cohort].items():
            runs = [r[k] for r in records for k in COMPARISON if label == "all" or not r[k]["interrupted"]]
            check_paths(pooled["paths"], sum(r["complete"] for r in runs))
            check(pooled["costs"]["over28"] == sum(r["over28"] for r in runs), "joint tail count")
            for interval in ("I1-F11", "F10-F11", "F3-F4"):
                selector = {"I1-F11": "times", "F10-F11": "display", "F3-F4": "encode"}[interval]
                for metric in METRICS:
                    per_run = [r[selector][metric] for r in runs]
                    check(
                        min(per_run) - 0.00011 <= pooled["paths"][interval][metric] <= max(per_run) + 0.00011,
                        "pooled percentile outside constituent runs",
                    )
    for label, t in result["experiments"].items():
        check(
            interrupted(t) == t["interrupted"] and t["complete"] + t["misses"] <= t["events"],
            "misclassified " + label,
        )
    for label, group in result["stress"].items():
        for kind, item in group.items():
            check(
                item["decoded"] > 0 and item["tail"] < 100 and item["shownMS"] >= 0,
                "failed to resume " + label,
            )
            if kind == "pressure":
                if label == "before":
                    check(item["behind"] > 0 and item["mainGap"] > 200, "old stall not reproduced")
                else:
                    check(
                        item["behind"] <= 1 and item["mainGap"] < 100, "new main thread stall or stale submit"
                    )
    check(
        result["tailCosts"]["over28"] == sum(result["runs"][k]["over28"] for k in COMPARISON),
        "tail attribution",
    )
    check(
        result["tailCosts"]["overAtF10"] <= result["tailCosts"]["overAtGPU"] <= result["tailCosts"]["over28"],
        "impossible deadline counts",
    )
    if "releaseMatrix" in result:
        from results import validate

        release = result["releaseMatrix"]
        validate(release)
        for r in release:
            check(r["frames"] == 180 and r["warmup"] == 30 and r["samples"] == 6, "rebuild frame count")
            check(
                r["hardwareDecode"] == "true"
                and (r["profile"] in ("E2", "E4") or r["hardwareEncode"] == "true"),
                "release hardware status",
            )
            check(
                r["hardwareEncode"] in ("unknown", "true") and r["submitted"] == r["decoded"],
                "release rendering",
            )
            check(r["expired"] == (0 if r["path"] == "reliable" else 3), "unaccounted expiry")
            if r["path"] == "reliable":
                check(r["submitted"] == 180, "lost reliable frame")
    if complete:
        if "codecProbes" in result:
            probes = result["codecProbes"]
            names = ("default", "cavlc", "one", "both")
            check(set(probes) == {f"{i}-{mode}" for i in range(2) for mode in names}, "missing H.264 trial")
            for key, r in probes.items():
                settings = r["setting"]
                mode = r["mode"]
                check(
                    key[2:] == mode
                    and r["events"] == r["received"]["n"] == 251
                    and r["missing"] == 0
                    and r["encode"]["n"] >= 251,
                    "codec probe count",
                )
                check(
                    settings["hardwareProperty"] is True
                    and settings["realTime"] is True
                    and settings["reordering"] is False,
                    "codec probe flags",
                )
                check(
                    ("studyEntropyStatus" in settings) == (mode in ("cavlc", "both"))
                    and ("studyReferenceStatus" in settings) == (mode in ("one", "both")),
                    "wrong H.264 probe",
                )
                for signal in ("encode", "received"):
                    times = [r[signal][k] for k in ("median", "p95", "p99", "max")]
                    check(
                        min(times) > 0 and times == sorted(times) and all(math.isfinite(x) for x in times),
                        "invalid H.264 quantiles",
                    )
        if "codecWindows" in result:
            windows = result["codecWindows"]
            check(
                set(windows) == {"0-default", "1-cavlc", "2-cavlc", "3-default"},
                "missing H.264 window trials",
            )
            for label, doc in windows.items():
                t = doc["result"]
                s = t["settings"]
                spans = doc.get("coverage", [])
                check(
                    len(spans) == t["hidden"] and all(0 <= d["newest"] - d["resumed"] <= 1 for d in spans),
                    "unexplained codec occlusion or stale picture",
                )
                check(
                    s["encoder"]["entropyCode"] == (1 if label.endswith("cavlc") else 2)
                    and direct_hardware(s),
                    "unconfirmed entropy settings",
                )
                check(
                    s["events"] == t["events"] == 1001 == t["complete"] + t["misses"]
                    and t["decodeMisses"] == 0,
                    "H.264 window accounting",
                )
                check(
                    not s["paced"]
                    and not s["displaySync"]
                    and not s["onChange"]
                    and s["drawableCount"] == 2
                    and not s["afterFirstFrame"],
                    "unexpected window mode",
                )
                check(
                    interrupted(t) == t["interrupted"] and (doc["exit"] == 0 or t["interrupted"]),
                    "unexpected screen result",
                )
        if "codecQuality" in result:
            check(set(result["codecQuality"]) == {"default", "cavlc"}, "missing quality pair")
            for mode, items in result["codecQuality"].items():
                check([r["target"] for r in items] == [6, 10, 15, 20, 30], "missing bitrate")
                for r in items:
                    check(
                        r["encoder"]["entropyCode"] == (1 if mode == "cavlc" else 2)
                        and r["hardwareEncode"] == r["hardwareDecode"] == "true",
                        "fidelity mode",
                    )
                    check(
                        r["profile"] == "E1"
                        and r["renderer"] == "Metal"
                        and r["path"] == "reliable"
                        and r["warmup"] == 30
                        and r["frames"] == r["decoded"] == r["submitted"] == 180,
                        "fidelity setup",
                    )
                    check(
                        r["samples"] > 0
                        and 0 < r["ssim"] <= 1
                        and 0 < r["psnr"] < 120
                        and r["edge"] >= 0
                        and r["actualMbps"] > 0,
                        "fidelity results",
                    )
        study = result["schedule"]
        check(len(study) == 18 and sum(t["visible"] for t in study.values()) == 4, "scheduling runs")
        for t in study.values():
            check(
                t["input"]["n"] == t["events"] and t["misses"] == 0 and not t["return"],
                "incomplete scheduler readback",
            )
            if t["visible"]:
                check(t["display"]["n"] == 501 and not t["gaps"], "incomplete scheduler display")
        hardening = result["hardening"]
        check(
            len(hardening["loss"]) == 2 and {x["protected"] for x in hardening["loss"]} == {True, False},
            "impairment pair",
        )
        check(
            len(hardening["virtual"]) == len(set(t["name"] for t in hardening["virtual"])) == 10,
            "replay coverage",
        )
        for case in hardening["virtual"] + hardening["loss"]:
            stats = case["stats"]
            check(
                stats["peakUnits"] <= 3 and stats["peakBytes"] <= 8 * 1024 * 1024 and stats["overflow"] == 0,
                "queue bound exceeded",
            )
            used = case.get("usable", case.get("decoded"))
            check(
                used + case["rawSuperseded"] + case["skipped"] + stats["dropped"]
                == case.get("frames", case.get("source")),
                "missing unit",
            )
            if "lastID" in case:
                check(
                    case["lastID"] == case["frames"] == 1200 and case["recoveries"] > 0,
                    "missing final keyframe recovery",
                )
            else:
                check(case["seconds"] == 600, "wrong replay duration")
        rows = hardening["smoke"]
        check(
            len(rows) == len({(r["profile"], r["renderer"], r["path"]) for r in rows}) == 20,
            "smoke test conditions",
        )
        for r in rows:
            check(
                r["frames"] == 60 == r["decoded"] + r["expired"] + r["skipped"]
                and r["submitted"] == r["decoded"]
                and r["recovered"] == r["expired"],
                "smoke frame count",
            )
        check(bool(result["endurance"]), "ten-minute post-change run missing")
        for samples in result["endurance"]:
            check(len(samples) == 20 and samples[-1]["seconds"] >= 600, "short endurance run")
            check(
                all(
                    a["seconds"] < b["seconds"] and a["rendered"] < b["rendered"]
                    for a, b in zip(samples, samples[1:])
                ),
                "stale endurance samples",
            )
            check(
                all(
                    x["errors"] == x["freezes"] == 0
                    and 0 < x["maxGapMS"] < 100
                    and 0 < x["peakPending"] <= 3
                    and 0 < x["rendered"] <= x["decoded"] <= x["source"] + 2
                    and x["rssBytes"] > 0
                    and 30 * i <= x["seconds"] < 30 * i + 3
                    for i, x in enumerate(samples, 1)
                ),
                "endurance hardware or queue error",
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=P, default=P(".build/audit"))
    parser.add_argument("--output", type=P, default=P("Benchmarks/optimization.json"))
    parser.add_argument(
        "--draft", action="store_true", help="check in memory without saving or requiring the full soak"
    )
    args = parser.parse_args()
    result = collect(args.source)
    verify(result, read_json(P("Benchmarks/matrix.json")), not args.draft)
    if not args.draft:
        args.output.write_text(json.dumps(result, sort_keys=True, indent=2, allow_nan=False) + "\n")
    print(
        "Interleaved runs",
        sum(
            len(d["runs"]) for d in [result, result.get("repeat", {}), result.get("final", {})] if "runs" in d
        ),
        "post-soak and first-picture runs",
        sum(len(result.get(key, {}).get("runs", {})) for key in ("postSoak", "afterPicture")),
        "development runs",
        len(result["experiments"]),
        "endurance runs",
        len(result["endurance"]),
        "pooled ms",
        result["pooled"]["visible"]["paths"]["I1-F11"],
    )
