#!/usr/bin/env python3
"""Build the benchmark report from typed records, reject incomplete matrices, retain no content."""

import argparse
import csv
import itertools
import json
import math
import pathlib
import statistics

from analyze import analyze

P = pathlib.Path


def check(condition, message):
    if not condition:
        raise ValueError(message)


def validate(rows):
    keys = {(r["profile"], r["target"], r["renderer"], r["path"]) for r in rows}
    expected = set(
        itertools.product(
            ["E1", "E2", "E3", "E4", "E5"],
            [6, 10, 15, 20, 30],
            ["Metal", "AVFoundation"],
            ["reliable", "deadline"],
        )
    )
    check(len(rows) == 100 and keys == expected, "matrix incomplete or duplicate")
    check(len({r["frames"] for r in rows}) == len({r["warmup"] for r in rows}) == 1, "mixed workloads")
    for row in rows:
        check(row["decoded"] + row["expired"] + row["skipped"] == row["frames"], "frame accounting")
        check(row["submitted"] <= row["decoded"] and row["submitted"] > 0, "submitted count")
        check(row["recovered"] == row["expired"] and row["requests"] == row["recovered"], "missing recovery")
        check(row["timings"]["F1-F10"]["n"] == row["submitted"], "trace count")
        check(row["maxPatch"] <= 16 and -1 <= row["ssim"] <= 1 and row["edge"] >= 0, "quality bounds")
        check(all(math.isfinite(v) for v in row.values() if isinstance(v, (int, float))), "non-finite value")
        check(row["samples"] > 0 and row["durationMS"] > 0 and row["actualMbps"] > 0, "empty trial")
        check(
            abs(1000 * row["submitted"] / row["durationMS"] - row["uniqueFPS"]) < 1e-6,
            "throughput accounting",
        )
        for timing in row["timings"].values():
            stats = [timing[k] for k in ["median", "p95", "p99", "maximum"]]
            check(
                0 <= timing["n"] <= row["frames"]
                and sorted(stats) == stats
                and all(math.isfinite(s) and s >= 0 for s in stats),
                "invalid per-stage statistics",
            )


def collect(matrix, interaction, presentation, hardware, paced=None):
    rows = [json.loads(line) for line in matrix.read_text().splitlines()]
    validate(rows)

    return dict(
        environment=hardware,
        rows=sorted(rows, key=lambda r: (r["profile"], r["target"], r["renderer"], r["path"])),
        interaction=analyze(interaction),
        presentation=analyze(presentation) if presentation else None,
        paced=analyze(paced) if paced else None,
    )


def table(headers, rows):
    return "\n".join(
        ["| " + " | ".join(headers) + " |", "|" + "|".join(["---"] * len(headers)) + "|"]
        + ["| " + " | ".join(str(x) for x in row) + " |" for row in rows]
    )


def fmt(v, n=2):
    return f"{v:.{n}f}" if v is not None else "—"


def span(rs, key):
    a = [x[key] for x in rs]
    return f"{a[0]:.2f}" if min(a) == max(a) else f"{min(a):.2f}–{max(a):.2f}"


def summary_row(name, stats):
    return [
        name,
        stats["n"],
        fmt(stats["median"], 3),
        fmt(stats["p95"], 3),
        fmt(stats["p99"], 3),
        fmt(stats.get("max", stats.get("maximum")), 3),
    ]


def path_breakdown(visible):
    analysis = visible.get("response_path", {})
    records = analysis.get("intervals", {})
    if not records:
        return []
    names = {
        "I1-I2": "Input to send call",
        "I2-I3": "Input loopback",
        "I3-I4": "Mock application",
        "I4-F1": "Wait for matching source frame",
        "F1-F2": "Generate and admit",
        "F2-F3": "Wait for encoder",
        "F3-F4": "Encode",
        "F4-F5": "Prepare transport",
        "F5-F7": "Media loopback",
        "F7-F8": "Validate and admit",
        "F8-F9": "Decode",
        "F9-F10": "Schedule and submit",
        "F10-F11": "Submit to reported presentation",
        "I1-F11": "Complete matched response",
    }
    check(set(names) == set(records), "unexpected response interval")
    sum_means = math.fsum(records[name]["mean"] for name in names if name != "I1-F11")
    total = records["I1-F11"]["mean"]
    check(abs(sum_means - total) < 0.001, "non-additive response path")
    check(
        analysis["complete"] + analysis["incomplete"] + analysis["reversed_time"] == visible["counts"]["I1"],
        "matched marker accounting",
    )
    return [
        "### Where the first visible response spent time",
        f"Each row uses the same {analysis['complete']:,} complete, time-ordered event paths in the immediate-submission trial. The join uses the frame ID of the first F11 that carried each event marker. Missing paths numbered {analysis['incomplete']} and reversed paths numbered {analysis['reversed_time']}. The means add to {total:.2f} ms before rounding. Percentiles cannot be added. F6 is excluded from this sum because it can occur after F7.",
        table(
            ["Interval", "Operation", "Mean ms", "Median ms", "p95 ms", "Share of mean"],
            [
                [
                    key,
                    label,
                    fmt(records[key]["mean"], 3),
                    fmt(records[key]["median"], 3),
                    fmt(records[key]["p95"], 3),
                    f"{100 * records[key]['mean'] / total:.1f}%",
                ]
                for key, label in names.items()
            ],
        ),
        "F1 in this fixture is the instant the generator samples the marker. A delayed presentation can select a later frame carrying the same marker. The F10–F11 interval includes OS compositor and scheduling behavior on this Mac. The display may have additional optical delay.",
    ]


def replication(data, folder):
    previous = folder / "matrix-baseline.json"
    if (
        not previous.exists()
        or not data.get("presentation")
        or not data.get("paced")
        or "response_path" not in data["presentation"]
    ):
        return []
    original = json.loads(previous.read_text())
    validate(original["rows"])

    def describe(label, d):
        sample = next(
            x
            for x in d["rows"]
            if x["profile"] == "E1"
            and x["target"] == 15
            and x["path"] == "reliable"
            and x["renderer"] == "Metal"
        )
        response = d["presentation"]
        return [
            label,
            len(d["rows"]),
            fmt(sample["timings"]["F1-F10"]["median"]),
            fmt(sample["edge"]),
            fmt(d["paced"]["input_to_presented_ms"]["median"]),
            fmt(response["input_to_presented_ms"]["median"]),
            fmt(response["input_to_presented_ms"]["p95"]),
            response["unmatched_present"],
            response["response_path"]["reversed_time"],
        ]

    return [
        "### Repeatability",
        table(
            [
                "Trial",
                "Matrix cases",
                "E1 F1–10 median ms",
                "E1 edge",
                "Paced I1–11 median ms",
                "Immediate median ms",
                "Immediate p95 ms",
                "Unmatched",
                "Reversed paths",
            ],
            [describe("Initial software build", original), describe("Reported build", data)],
        ),
        f"The archived [first run](Benchmarks/matrix-baseline.json) used {original['environment']}. Both E1 columns refer to 15 Mb/s, Metal and reliable delivery. The first generator sampled its event marker after starting the pixel copy. In {original['presentation']['response_path']['reversed_time']} immediate and {original['paced']['response_path']['reversed_time']} paced cases, the associated frame began just before the input was applied. The revised generator snapshots the event and F1 together. The direct I1 and F11 clock readings were independent of this bug. The current build also coalesces pending motion and suspends rendering while covered. The initial presentation pair used paced then immediate submission. The qualification pair reversed that order. These are separate sequential observations. They do not isolate the effect of any one change.",
    ]


def cadence_review(folder):
    path = folder / "cadence-review.json"
    if not path.exists():
        return []
    data = json.loads(path.read_text())
    failed = data["paced"]
    immediate = data["immediate"]
    return [
        "### Preserved interrupted trials",
        f"An additional [presentation pair](Benchmarks/cadence-review.json) ran after the timestamp fix. Immediate submission matched {immediate['input_to_presented_ms']['n']} markers at {fmt(immediate['input_to_presented_ms']['median'])} ms median. The paced arm matched {failed['input_to_presented_ms']['n']} and missed {failed['unmatched_present']}. Decoding continued for {fmt(failed['tail_after_presentation_ms'])} ms after its final presentation. The cause of the interruption was not established. The earlier gap calculation looked only between consecutive presentations, so it could miss that trailing interval.",
        f"A diagnostic immediate-submission run recorded {data['occluded']['error_categories']['7']} AppKit window-cover notifications. It missed {data['occluded']['unmatched_present']} markers. Its longest observed presentation gap was {max(data['occluded']['freeze_gaps_ms']):.2f} ms. The viewer resumed on the newest available frame. This separate observation does not prove why the preceding paced run stopped presenting.",
        *[
            f"A paced attempt recorded {trial['error_categories']['7']} AppKit window-cover notifications. Of {trial['counts']['I1']} markers, {trial['input_to_presented_ms']['n']} reached a drawable and {trial['unmatched_present']} went unmatched. The longest gap was {fmt(max(trial['freeze_gaps_ms'], default=0))} ms."
            for key, trial in data.items()
            if key.startswith("occluded_paced")
        ],
        "The lab now rejects a covered window or a trailing interval of 100 ms or longer. The paced control keeps the display link active until two empty callbacks instead of pausing and resuming every frame. The uninterrupted comparison in the main table ran after these changes. No interrupted input is counted as a match.",
    ]


def validate_trials(data):
    """Reject incomplete or hidden-window trials before replacing any saved evidence."""
    visible, paced = data.get("presentation"), data.get("paced")
    check(visible or not paced, "paced comparison requires an immediate trial")
    for trial in (visible, paced):
        if trial is None:
            continue
        check(trial.get("input_to_presented_ms"), "no actual presentation markers")
        check(trial.get("error_categories", {}).get("7", 0) == 0, "covered window during presentation")
        check(not trial.get("freeze_gaps_ms"), "internal presentation gap")
        check(not trial.get("counts", {}).get("hidden", 0), "window hidden during presentation")
        check(not trial.get("error_categories", {}).get("8", 0), "drawable unavailable during trial")
        tail = trial.get("tail_after_presentation_ms")
        check(tail is not None and 0 <= tail < 100, "unfinished presentation tail")
        check(
            trial["input_to_presented_ms"]["n"] + trial["unmatched_present"] == trial["counts"]["I1"],
            "marker accounting",
        )
    if paced:
        check(paced["counts"]["I1"] == visible["counts"]["I1"], "pacing cohorts differ")


def export_matrix(rows, folder, suffix=""):
    with (folder / f"stages{suffix}.csv").open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(
            [
                "profile",
                "target_mbps",
                "renderer",
                "path",
                "stage",
                "count",
                "median_ms",
                "p95_ms",
                "p99_ms",
                "max_ms",
            ]
        )
        for r in rows:
            for stage, s in sorted(r["timings"].items()):
                w.writerow(
                    [r["profile"], r["target"], r["renderer"], r["path"], stage, s["n"]]
                    + [s[k] if s["n"] else "" for k in ("median", "p95", "p99", "maximum")]
                )
    with (folder / f"quality{suffix}.csv").open("w", newline="") as f:
        w = csv.writer(f)
        keys = "profile target renderer path hardwareEncode hardwareDecode frames decoded submitted uniqueFPS actualMbps samples psnr ssim edge maxPatch expired skipped recovered requests".split()
        w.writerow(keys)
        w.writerows([[r[k] for k in keys] for r in rows])


def report(data, folder):
    rows = data["rows"]
    validate(rows)
    validate_trials(data)
    folder.mkdir(exist_ok=True, parents=True)
    (folder / "matrix.json").write_text(json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n")
    export_matrix(rows, folder)
    interaction = data["interaction"]
    visible = data.get("presentation")
    reliable = [r for r in rows if r["path"] == "reliable"]
    impaired = [r for r in rows if r["path"] == "deadline"]
    base = next(
        r for r in reliable if r["profile"] == "E1" and r["target"] == 15 and r["renderer"] == "Metal"
    )
    warmup, frames = base["warmup"], base["frames"]
    input_metric = interaction["input_to_decoded_ms"]
    matched = [r for r in reliable if r["renderer"] == "Metal" and r["target"] == 15]
    fastest = min(matched, key=lambda r: r["timings"]["F1-F10"]["p95"])
    sharpest = min(matched, key=lambda r: r["edge"])
    bgra = next(r for r in matched if r["profile"] == "E5")
    recoveries = [r["timings"]["recovery"]["median"] for r in impaired if r["timings"]["recovery"]["n"]]
    lines = [
        "# Nearview v0.1 software benchmarks",
        f"**{data['environment']}** · The original matrix uses one Mac, one process and mutually authenticated QUIC over 127.0.0.1. See the [physical iPhone Wi-Fi measurements](#physical-iphone-18-pro-max-over-real-wi-fi) below for the two-device results. Both use generated content and simulated input.",
        f"The 100 matrix cells contain {frames * 100:,} measured source frames. Reliable delivery submitted {span(reliable, 'uniqueFPS')} unique frames/s. With the same holds and a 20 ms deadline, the recovery policy submitted {span(impaired, 'uniqueFPS')} frames/s. It recovered {sum(r['recovered'] for r in impaired)} of {sum(r['expired'] for r in impaired)} expired access units through fresh IDRs. These rates measure submission to the renderer.",
        f"The isolated mock-input run decoded {input_metric['n']} distinct event markers with {interaction['unmatched_decode']} unmatched. The median from I1 to F9 was **{fmt(input_metric['median'])} ms**. A 50 ms physical target remains untested.",
        "## What to try first",
        f"Keep E1 at 15 Mb/s as the live baseline. In the matched 15 Mb/s Metal cells, {fastest['profile']} had the lowest F1–F10 p95 at {fmt(fastest['timings']['F1-F10']['p95'])} ms and {sharpest['profile']} the lowest edge error at {fmt(sharpest['edge'])} levels. With one short run per cell, small rank differences do not justify a default change. This content used {fmt(base['actualMbps'])} Mb/s for E1. A busier desktop may use the full target.",
        f"BGRA added {fmt(bgra['timings']['F1-F10']['median'] - base['timings']['F1-F10']['median'])} ms to median F1–F10 in that comparison. Edge error was {fmt(bgra['edge'])} versus {fmt(base['edge'])} levels for 420v. E5 includes a synthetic Core Image conversion and does not isolate live ScreenCaptureKit conversion cost.",
        f"For the deadline cells, the median of per-cell median repair intervals was {fmt(statistics.median(recoveries)) if recoveries else 'unavailable'} ms, from the beginning of the imposed hold to the repaired IDR acknowledgment. This policy trades continuity for freshness and is experimental. The interactive apps use the reliable transport.",
        table(
            [
                "15 Mb/s, Metal",
                "Payload Mb/s",
                "F1–10 median ms",
                "p95 ms",
                "PSNR dB",
                "SSIM",
                "Edge error",
                "Encoder HW",
            ],
            [
                [
                    r["profile"],
                    fmt(r["actualMbps"]),
                    fmt(r["timings"]["F1-F10"]["median"]),
                    fmt(r["timings"]["F1-F10"]["p95"]),
                    fmt(r["psnr"]),
                    fmt(r["ssim"], 5),
                    fmt(r["edge"]),
                    r["hardwareEncode"],
                ]
                for r in matched
            ],
        ),
        "## Input and presentation",
        "The interactive fixture uses the actual publisher, receiver and input lease with a mock injector. A synthetic source changes a coded event marker and flips a center patch. The analyzer joins each I1 to the first F9 or F11 carrying that exact event ID. All endpoints use one Mac clock. Decode and drawable presentation omit physical switch travel, input hardware and optical response.",
    ]
    if visible:
        p = visible["input_to_presented_ms"]
        lines.append(
            f"The separate 480 × 270 Mac window used the Metal path on a 1080p source. Metal reported {visible['counts'].get('F11', 0)} presentations and {fmt(visible['unique_fps'])} distinct frames/s. Of {visible['counts']['I1']} initial markers, {visible['unmatched_present']} had no matching presentation. No missing event is silently assigned to a later marker. The longest gap above the 100 ms threshold was {fmt(max(visible['freeze_gaps_ms'], default=0))} ms."
        )
        input_rows = [
            summary_row("I1 → F9 · decode-only run", input_metric),
            summary_row("I1 → F9 · window run", visible["input_to_decoded_ms"]),
            summary_row("I1 → F11 · window run", p),
        ]
        input_rows.extend(summary_row(s, v) for s, v in sorted(visible["ms"].items()) if v)
        paced = data.get("paced")
        if paced:
            compare = [("Display link", paced), ("Fresh frame", visible)]
            fields = [
                "Submission",
                "Input events",
                "F10",
                "F11",
                "Unmatched inputs",
                "Trailing ms",
                "F9–10 median ms",
                "I1–11 median ms",
                "p95 ms",
                "p99 ms",
            ]
            lines.append(
                table(
                    fields,
                    [
                        [
                            label,
                            x["counts"]["I1"],
                            x["counts"]["F10"],
                            x["counts"]["F11"],
                            x["unmatched_present"],
                            fmt(x.get("tail_after_presentation_ms")),
                            fmt(x["ms"]["F9-F10"]["median"], 3),
                            *[fmt(x["input_to_presented_ms"][key]) for key in ("median", "p95", "p99")],
                        ]
                        for label, x in compare
                    ],
                )
            )
            reduction = paced["input_to_presented_ms"]["median"] - p["median"]
            lines.append(
                f"The Metal path submits the newest decoded frame as soon as a main-thread wake-up can run. The comparison waited for a display link. The observed median I1–F11 difference (display link minus immediate) was {fmt(reduction)} ms. The renderer uses the same synchronized drawable presentation in both runs. These are sequential trials. F10 without F11 includes superseded or unreported drawable presentations. Such frames are excluded from presentation timing. All event misses remain counted. Both trials give the last marker 125 ms to reach the display before shutdown. The input schedule waits for each decoded marker plus a deterministic 3–15 ms interval. This is a conditional latency distribution for synthetic interaction, not a raw human input rate."
            )
    else:
        input_rows = [summary_row("I1 → F9", input_metric)]
        lines.append("A true F11 timestamp was unavailable for this run.")
    header = ["Interval", "Count", "Median ms", "p95 ms", "p99 ms", "Max ms"]
    lines += [
        table(header, input_rows),
        *path_breakdown(visible or {}),
        *replication(data, folder),
        *cadence_review(folder),
        "## Encoder, bitrate and recovery comparison",
        f"Each case uses 1920 × 1080 at a paced 60 Hz with {warmup} warm-up frames followed by {frames} measured frames. The main table shows one run per cell in a fixed interleaved order. The matrix uses one outstanding frame, an ACK after renderer submission and ID verification, and a synthetic scrolling text workload with color patches. The rate denominator includes the entire scheduled frame interval or a longer measured runtime. QoS, thermal state, background load and device differences limit reproducibility.",
        "E1 is H.264 RealTime. E2 enables H.264 low-latency rate control. E3 and E4 are the HEVC counterparts. E5 feeds code-value-preserving BGRA into H.264 RealTime. Other cells use 420v. The H.264 SPS is checked for 1080p60 capacity. The hardware-required flag is set for every encoder. Unknown status in the data means the session property and encoder-list fallback could not independently confirm acceleration.",
        "Both paths use the same ordered QUIC stream. At measured slots 30, 90 and every 60 slots thereafter with room for repair, a 24 ms application hold precedes transport submission. The reliable arm sends it. The deadline arm expires a late access unit before QUIC submission, detects the sequence gap, skips dependent content and requests an IDR over real QUIC. This does not model QUIC packet loss or a datagram API. No operating-system traffic control was used.",
        "The Metal arm renders to a reusable offscreen target and waits for GPU completion before acknowledging. The AVFoundation arm enqueues a decoded sample for immediate display. F10 is measured just before commit or enqueue. Neither offscreen arm claims F11. The ACK paths have unequal completion costs. No idle-system isolation was enforced. Foreground activity and occasional build work were possible.",
        "### Matched 15 Mb/s baseline",
        "E1 with reliable delivery and Metal. F5–F7 is a same-process measurement from packet preparation through receipt. F6 is a sender-side completion callback that can race F7. It does not prove remote receipt.",
        table(
            header,
            [summary_row(name, stats) for name, stats in sorted(base["timings"].items()) if stats["n"]],
        ),
        "### All 100 cases",
        "PSNR is luma dB. SSIM is the mean of 8 × 8 luma windows with population variance, a 255 code range and constants 6.5025 and 58.5225. Edge error is the mean absolute Y, Cb and Cr error at horizontal luma steps above 32 below the top marker strip. The source is text in this region with a central marker. Metrics use frames 15, 45 and every 30 frames thereafter. Higher PSNR and SSIM and lower edge error are better. Measured Mb/s counts delivered access-unit bytes only. A target is not a throughput guarantee.",
        table(
            [
                "Case",
                "Target Mb/s",
                "Renderer",
                "Path",
                "Sent Mb/s",
                "F10/s",
                "F1–10 median ms",
                "p95 ms",
                "p99 ms",
                "PSNR",
                "SSIM",
                "Edge",
                "IDRs after loss",
            ],
            [
                [
                    r["profile"],
                    r["target"],
                    r["renderer"],
                    r["path"],
                    fmt(r["actualMbps"]),
                    fmt(r["uniqueFPS"]),
                    *[fmt(r["timings"]["F1-F10"][s]) for s in ("median", "p95", "p99")],
                    fmt(r["psnr"]),
                    fmt(r["ssim"], 5),
                    fmt(r["edge"]),
                    r["recovered"],
                ]
                for r in rows
            ],
        ),
        "The [stage CSV](Benchmarks/stages.csv) includes per-cell p50, p95, p99, maxima, recovery time and inter-submission gaps. The [quality CSV](Benchmarks/quality.csv) includes samples, per-case hardware flags and dropped frames. [Aggregate JSON](Benchmarks/matrix.json) contains every unrounded measurement used above, excluding pixel and input content.",
        "## Reproduce",
        "These commands exercise the original comparison settings with the current implementation. They cannot restore an earlier binary. Keep the original reference in Benchmarks and put the new aggregate in a separate directory. From the repository root, after the local build, run the commands below in order. The presentation step opens a synthetic Mac window and closes it on completion. Keep it visible. Preserve traces from any rejected runs separately before repeating. Use an odd event count so the test ends with one held mock key. The matrix normally takes several minutes. Add --resume only when continuing the same configuration after an interruption.",
        '~~~sh\npython3 Scripts/build-local.py\n(\nset -e\nrepo=$PWD\nmkdir -p .build/repeat\nmkdir .build/repeat/matrix\ncd .build/repeat/matrix\nlab="$repo/.build/native/nearview-lab"\n"$lab" bench '
        + str(frames)
        + '\n"$lab" interact '
        + str(interaction["counts"]["I1"])
        + ('\n"$lab" present ' + str(visible["counts"]["I1"]) + " --triple --sync" if visible else "")
        + ('\n"$lab" present ' + str(data["paced"]["counts"]["I1"]) + " --paced" if data.get("paced") else "")
        + "\npython3 \"$repo/Scripts/results.py\" --output ../Benchmarks --environment 'Describe the current Mac, OS and compiler'"
        + (" --presentation .build/presentation.jsonl" if visible else "")
        + (" --paced .build/paced.jsonl" if data.get("paced") else "")
        + "\n)\npython3 Scripts/quality.py\npython3 Scripts/camera.py --self-test\n~~~",
        "The camera self-test generates a short coded video with known edge spacing, bounce and a missing response. Its timing is deliberately chosen and provides no device latency evidence. See [owner checks](HUMAN_CHECKPOINTS.md) for the optical measurement procedure.",
    ]
    if (folder / "optimization.json").is_file():
        from audit_section import report as audit_report

        audit = json.loads((folder / "optimization.json").read_text())
        lines.insert(2, audit_report(audit, data))
        if "releaseMatrix" in audit:
            export_matrix(audit["releaseMatrix"], folder, "-audit")
    if (folder / "impairment.md").exists():
        lines.insert(
            lines.index("## Reproduce"),
            (folder / "impairment.md").read_text().strip().replace("](", "](Benchmarks/"),
        )
    if (folder / "vsync.json").is_file():
        from vsync import report as vsync_report

        first_path = folder / "vsync-first.json"
        first = json.loads(first_path.read_text()) if first_path.exists() else None
        lines.append(vsync_report(json.loads((folder / "vsync.json").read_text()), first=first))
    if (folder / "wifi.json").is_file():
        from wifi_report import report as wifi_report

        lines.append(
            wifi_report(
                json.loads((folder / "wifi.json").read_text()),
                json.loads((folder / "vsync.json").read_text()),
            )
        )
    if (folder / "companion.json").is_file():
        from companion import report as companion_report
        from simulator import simulator_report

        lines[:1] = [
            "# Nearview software benchmarks",
            companion_report(json.loads((folder / "companion.json").read_text())),
            simulator_report(json.loads((folder / "ios-simulator-v02.json").read_text())),
            "## v0.1 measurements",
        ]
    if (folder / "wan.json").is_file():
        from wan import report as wan_report

        lines.insert(1, wan_report(json.loads((folder / "wan.json").read_text())))
    if (folder / "interactive.csv").is_file():
        from interactive_report import report as interactive_report

        lines.insert(1, interactive_report(folder / "interactive.csv"))
    (folder.parent / "BENCHMARKS.md").write_text("\n\n".join(lines) + "\n")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--matrix", type=P, default=P(".build/matrix.jsonl"))
    p.add_argument("--interaction", type=P, default=P(".build/interactive.jsonl"))
    p.add_argument("--presentation", type=P)
    p.add_argument("--paced", type=P)
    p.add_argument("--environment", default="Local Apple Silicon Mac")
    p.add_argument(
        "--output",
        type=P,
        help="Defaults to .build/repeat/Benchmarks for fresh measurements, Benchmarks for --rebuild",
    )
    p.add_argument(
        "--rebuild", action="store_true", help="use existing aggregate JSON instead of fresh traces"
    )
    args = p.parse_args()
    if args.output is None:
        args.output = P("Benchmarks") if args.rebuild else P(".build/repeat/Benchmarks")
    data = (
        json.loads((args.output / "matrix.json").read_text())
        if args.rebuild
        else collect(args.matrix, args.interaction, args.presentation, args.environment, args.paced)
    )
    report(data, args.output)
    print("Wrote", args.output.parent / "BENCHMARKS.md")
