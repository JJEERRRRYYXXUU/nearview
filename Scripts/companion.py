#!/usr/bin/env python3
"""Paired one-clock Release trials. Store only numeric aggregates and fixed codec names."""

import json
import math
from pathlib import Path
from statistics import median
import subprocess
import sys

from analyze import analyze
from audit import audit, source_scan

CODECS = (("h264_realtime", "H.264"), ("hevc_realtime", "HEVC"))
PAIRS = 4


def check(test, message):
    if not test:
        raise ValueError(message)


def order():
    # Counterbalance the order within each pair. Alternate the first codec, too.
    for pair in range(PAIRS):
        for codec, _ in CODECS[:: -1 if pair % 2 else 1]:
            for enabled in (bool(pair % 2), not bool(pair % 2)):
                yield codec, enabled


def numeric(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def verify(runs):
    fields = {
        "activeKbps", "idleKbps", "idleFrames", "idleCallbacks", "refinementCount", "audioDrops",
        "dirtyToActiveMS", "dirtyToDecodeMS", "finalMotionEdgeMAE", "refinedEdgeMAE",
    }
    check(isinstance(runs, list) and len(runs) == 4 * PAIRS, "Incomplete paired run")
    for row, (codec, enabled) in zip(runs, order()):
        times = {"videoMS"} | ({"opusDecodeMS", "simulatedRenderMS"} if enabled else set())
        check(isinstance(row, dict) and set(row) == fields | times | {"codec"} and row["codec"] == codec, "Trial schema")
        check(all(numeric(row[name]) for name in fields), "Expected nonnegative scalar")
        check(row["activeKbps"] > 0 and row["idleKbps"] == row["idleFrames"] == 0, "Unexpected idle video")
        check(row["refinementCount"] == 1 and row["idleCallbacks"] >= 65, "Incomplete static trial")
        check(row["dirtyToActiveMS"] < 1000 / 60 and row["dirtyToDecodeMS"] > 0, "Late wake")
        for field in times:
            item = row[field]
            check(isinstance(item, dict) and set(item) == {"n", "p50", "p95"}
                  and type(item["n"]) is int and all(map(numeric, item.values())), "Timing fields")
            check(item["n"] >= (168 if field == "videoMS" else 100) and 0 < item["p50"] <= item["p95"],
                  "Incomplete timing population")


def collect(lab):
    runs = []
    directory = Path(".build")
    source_scan()
    for codec, enabled in order():
        args = [lab, "companion", "180"]
        if codec.startswith("hevc"):
            args.append("--hevc")
        if not enabled:
            args.append("--silent")
        output = subprocess.check_output(args, text=True, timeout=35)
        row = json.loads(output)
        paths = [directory / ("companion-" + role + ".jsonl") for role in ("host", "viewer")]
        records = audit(paths)
        host, viewer = map(analyze, paths)
        activity = host["video_activity"]
        check(activity["refinements"] == activity["idle_entries"] == 1 and activity["seconds"]["idle"] >= 1,
              "Missing static interval")
        check(activity["bytes"]["idle"] == 0 and activity["saving_percent"] == 100, "Idle bitrate")
        check(host["clipboard"]["sent"] == viewer["clipboard"]["received"] == 1, "Clipboard consent check")
        check("audio" in host and "audio" in viewer if enabled else "audio" not in host and "audio" not in viewer,
              "Audio toggle mismatch")
        if enabled:
            check(viewer["audio"]["depth_ms"]["max"] <= 60 and viewer["audio"]["decoded"] >= 100,
                  "Audio buffering")
        runs.append(row)
        print(len(runs), codec, "Opus" if enabled else "silent", row["videoMS"], records, "records", flush=True)
    verify(runs)
    (directory / "companion.json").write_text(json.dumps(runs, sort_keys=True, indent=2) + "\n")


def report(runs):
    """Every number shown here is derived from the strict aggregate schema."""
    verify(runs)

    def timings(rows, field):
        return " / ".join(f"{median(r[field][p] for r in rows):.3f}" for p in ("p50", "p95"))

    def video_delta(silent, audible):
        return " / ".join(
            f"{median(b['videoMS'][p] - a['videoMS'][p] for a, b in zip(silent, audible)):+.3f}"
            for p in ("p50", "p95")
        )

    audio = [r for r in runs if "opusDecodeMS" in r]
    video_table = [
        "| Codec | Silent video (ms) | With audio (ms) | Paired change (ms) | Opus decode (ms) | Simulated output (ms) |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    idle_table = [
        "| Codec | Active kb/s | Idle kb/s | Dirty callback to active (µs) | First changed frame to decode (ms) | Edge error, before → refined |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for codec, label in CODECS:
        rows = [r for r in runs if r["codec"] == codec]
        silent = [r for r in rows if "opusDecodeMS" not in r]
        audible = [r for r in rows if "opusDecodeMS" in r]
        video_table.append(
            f"| {label} | {timings(silent, 'videoMS')} | {timings(audible, 'videoMS')} | "
            f"{video_delta(silent, audible)} | {timings(audible, 'opusDecodeMS')} | "
            f"{timings(audible, 'simulatedRenderMS')} |"
        )
        avg = {name: median(r[name] for r in rows) for name in (
            "activeKbps", "idleKbps", "dirtyToActiveMS", "dirtyToDecodeMS", "finalMotionEdgeMAE", "refinedEdgeMAE"
        )}
        idle_table.append(
            f"| {label} | {avg['activeKbps']:,.0f} | {avg['idleKbps']:,.0f} | {avg['dirtyToActiveMS'] * 1000:.2f} | "
            f"{avg['dirtyToDecodeMS']:.2f} | {avg['finalMotionEdgeMAE']:.3f} → {avg['refinedEdgeMAE']:.3f} |"
        )

    return "\n\n".join([
        "## v0.2 audio, text and idle video",
        f"Apple M4 Pro · macOS 27.3 · Swift 6.4.4 · Release. [All {len(runs)} trials](Benchmarks/companion.json) "
        "used generated 1080p60 content, a 15 Mb/s target, Text Priority, hardware encode and decode, and two "
        "ephemeral peers on one Mac. Each codec ran four adjacent audio-off/on pairs, reversing order on "
        "alternate pairs. Each run waited for 180 decoded frames before settling. Video is fresh motion "
        "from source to decoder output (F1–F9), excluding the first ten frame IDs, refinement and wake.",
        "**Median of each trial’s p50 / p95** in milliseconds. The change column uses the median of the "
        "within-pair differences (on minus off). Small differences in this short sample are consistent with "
        "run-to-run variation. These trials do not establish a speedup or predict cellular performance.",
        "\n".join(video_table),
        f"Across the audio runs, {sum(r['opusDecodeMS']['n'] for r in audio):,} matched stereo blocks took "
        f"**{timings(audio, 'opusDecodeMS')} ms** from a ready 10 ms block through AudioToolbox, a separate mTLS "
        f"QUIC connection and decode. A simulated 10 ms consumer measured **{timings(audio, 'simulatedRenderMS')} ms** "
        f"to the first ring read with signal ({sum(r['simulatedRenderMS']['n'] for r in audio):,} reads, "
        f"{sum(r['audioDrops'] for r in audio)} recorded drops). These intervals exclude acquiring the block, "
        "real ScreenCaptureKit delivery and speaker output. The clocks are shared only in this lab.",
        "### Static interval and wake",
        "\n".join(idle_table),
        f"All {len(runs)} trials sent one refinement after the 300 ms dwell. During at least "
        f"{min(r['idleCallbacks'] for r in runs)} subsequent unchanged ticks per trial, the encoder produced "
        "**zero additional frames** and coded video fell **100%**. Active bytes include the refinement. "
        "Rates exclude QUIC overhead, probes, control and audio, which can continue through idle. "
        "Measuring battery savings requires a physical device.",
        "Table entries are medians across both audio settings. The slowest transition from the first "
        f"changed callback (F2) to active was {max(r['dirtyToActiveMS'] for r in runs) * 1000:.2f} µs. "
        "The adjacent column includes source generation through F9. Edge error is mean absolute luma error "
        "at synthetic edges against the identical reference before and after refinement. Lower is better.",
        "Each run also exercised bilateral clipboard consent, one in-memory transfer, echo prevention and "
        "revocation. The [runner](Scripts/companion.py) checks the redacted traces. To repeat from the project root, run",
        "```sh\nswift build -c release --product nearview-lab\n"
        'python3 -B Scripts/companion.py "$(swift build -c release --show-bin-path)/nearview-lab"\n```',
        "Fresh aggregates stay in `.build/companion.json`.",
    ])


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Pass the optimized nearview-lab executable")
    collect(sys.argv[1])
