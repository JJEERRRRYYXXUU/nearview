#!/usr/bin/env python3
"""Replay the WAN model and pair Release loopbacks for the two hardware codecs."""

import argparse
import json
import math
from pathlib import Path
from statistics import median
import subprocess

from analyze import analyze, parse_record, unique_fields
from audit import audit

CODECS = {"h264_realtime": "H.264", "hevc_realtime": "HEVC"}
PROFILES = {"direct": "Direct", "congested": "Bursty relay-like", "step": "Capacity step"}
PAIRS = 8
FRAMES = 180
OUT = Path(".build")


def check(value, message):
    if not value:
        raise ValueError(message)


def order():
    """Alternate both the starting binary within each pair and first codec."""
    for index in range(PAIRS):
        for position, codec in enumerate(list(CODECS)[:: -1 if (index // 2) % 2 else 1]):
            for build in ("baseline", "candidate")[:: -1 if (index + position) % 2 else 1]:
                yield codec, build


def validate_model(rows):
    check(type(rows) is list and len(rows) == len(PROFILES), "Missing model run")
    counts = {
        "captures", "sent", "freshnessDrops", "waiting", "maxInFlight", "startKbps", "queueP50US",
        "queueP95US", "queuePeakUS", "bottleneckP95US", "bottleneckPeakUS",
    }
    # Accept the two recorded controller generations separately. Mixed
    # starting policies would make a single comparison misleading.
    startup = rows[0].get("startKbps") if type(rows[0]) is dict else None
    check(startup in (4800, 7000), "Unknown startup policy")
    ceiling = 14_000 if startup == 4800 else 15_000
    for row, label in zip(rows, PROFILES):
        required = counts | ({"firstCutMS"} if label == "step" else set())
        check(type(row) is dict and set(row) == required | {"profile", "targetKbps", "deliveredKbps"}
              and row["profile"] == label, "Unexpected model schema")
        check(all(type(row[k]) is int and 0 <= row[k] <= 30_000_000 for k in required), "Bad count")
        check(row["captures"] == 1800 == row["sent"] + row["freshnessDrops"] + row["waiting"]
              and 0 < row["sent"] < 1800 and row["waiting"] <= 1, "Capture accounting")
        check(1 <= row["maxInFlight"] <= 5 and row["startKbps"] == startup, "Flight or startup policy")
        check(row["queueP50US"] <= row["queueP95US"] <= row["queuePeakUS"]
              and row["bottleneckP95US"] <= row["bottleneckPeakUS"], "Delay ordering")
        for name, floor in (("targetKbps", 1200), ("deliveredKbps", 0)):
            series = row[name]
            check(type(series) is list and len(series) == 30
                  and all(type(x) is int and floor <= x <= ceiling for x in series), "Rate sequence")
        if label == "step":
            check(row["firstCutMS"] < 8000 and row["targetKbps"][8] < row["targetKbps"][7]
                  and row["targetKbps"][22] > row["targetKbps"][15], "Missing backoff or recovery")


def validate_trials(rows):
    check(type(rows) is list and len(rows) == PAIRS * 4, "Missing paired runs")
    fields = {"n", "fps", "p50", "p95", "activeKbps"}
    for row, (codec, build) in zip(rows, order()):
        check(type(row) is dict and set(row) == fields | {"codec", "build"}
              and row["codec"] == codec and row["build"] == build, "Unexpected trial schema or order")
        check(all(type(row[k]) in (int, float) and math.isfinite(row[k]) and 0 < row[k] < 1_000_000
                  for k in fields), "Bad numeric trial field")
        check(type(row["n"]) is int and FRAMES - 12 <= row["n"] <= FRAMES + 30
              and row["p50"] <= row["p95"] < 2000 and row["fps"] <= 90, "Incomplete timing population")


def verify(data):
    check(type(data) is dict and set(data) == {"modeled", "loopback"}, "Unexpected aggregate schema")
    validate_model(data["modeled"])
    validate_trials(data["loopback"])


def trial(lab, codec, build):
    args = [lab, "companion", str(FRAMES)]
    if codec == "hevc_realtime":
        args.append("--hevc")
    result = json.loads(subprocess.check_output(args, text=True, timeout=35), object_pairs_hook=unique_fields)
    host, viewer = (OUT / f"companion-{role}.jsonl" for role in ("host", "viewer"))
    audit([host, viewer])
    sent, received = analyze(host), analyze(viewer)
    check(result["codec"] == codec and result["idleKbps"] == 0 and result["refinementCount"] == 1
          and received["audio"]["decoded"] >= 100, "Different workload")
    if build == "candidate":
        for analysis in (sent, received):
            path = analysis["path"]
            check(path["link"] == "LAN" and path["target_kbps"]["latest"] == 15_000
                  and path["window_bytes"] is None, "WAN policy on healthy local loopback")
    with viewer.open() as f:
        ends = [r["ns"] for r in map(parse_record, f) if r["stage"] == "F9"][:FRAMES]
    check(len(ends) == FRAMES and ends[-1] > ends[0], "Missing active decodes")
    fps = round((FRAMES - 1) * 1e9 / (ends[-1] - ends[0]), 4)
    return dict(codec=codec, build=build, fps=fps, activeKbps=result["activeKbps"], **result["videoMS"])


def collect(baseline, candidate):
    check(not baseline.samefile(candidate), "Use distinct Release binaries")
    subprocess.run([candidate, "wan"], check=True, timeout=30)
    runs = json.loads((OUT / "wan.json").read_text(), object_pairs_hook=unique_fields)
    validate_model(runs)
    paired = []
    for codec, build in order():
        row = trial(baseline if build == "baseline" else candidate, codec, build)
        paired.append(row)
        print(len(paired), codec, build, row["p50"], row["p95"], row["fps"], flush=True)
    data = dict(modeled=runs, loopback=paired)
    verify(data)
    (OUT / "wan-report.json").write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    return data


def compare(rows, codec):
    def sample(build):
        return [r for r in rows if r["codec"] == codec and r["build"] == build]

    base, new = sample("baseline"), sample("candidate")
    result = {}
    for field in ("p50", "p95", "fps", "activeKbps"):
        result[field] = (median(r[field] for r in base), median(r[field] for r in new),
                         median(b[field] - a[field] for a, b in zip(base, new)))
    # Predefined practical tolerances for repeated short runs. This is not
    # a claim of identical timings, statistical significance or Wi-Fi parity.
    result["passes"] = (result["p50"][1] < 40
                        and all(result[k][2] <= max(1, result[k][0] * 0.10) for k in ("p50", "p95"))
                        and all(result[k][1] >= result[k][0] * 0.95 for k in ("fps", "activeKbps")))
    return result


def report(data):
    verify(data)
    body = [
        "## WAN control and LAN parity",
        "",
        "### Modeled cellular links",
        "",
        "The [30-second replays](Sources/Verification/WANChecks.swift) run the production classifier, "
        "delay controller and admission policy at a 1 ms clock. "
        f"Each starts at {data['modeled'][0]['startKbps']/1000:g} Mb/s with 1,800 captures. "
        "Generated motion sizes vary by ±15% around the 60 Hz target. The link reserves 96 kb/s for audio, "
        "adds 6% framing overhead and drains paced writes in order. Seed 731 is fixed. The relay-like run "
        "also coalesces ACKs into 25 ms batches during the first 100 ms of each 500 ms interval.",
        "",
        "RTT inflation is smoothed RTT minus the 20-second minimum. It includes natural jitter. "
        "The model separately records how long the bytes in the simulated bottleneck would take to drain. "
        "Both series are sampled once per millisecond. Rates are decimal Mb/s. Delivered rate averages the "
        "last five seconds of modeled video payload.",
        "",
        "| Path | RTT ± jitter (ms) | Capacity (Mb/s) | Target at 30 s | Delivered | RTT inflation p50 / p95 (ms) "
        "| Bottleneck p95 / peak (ms) | Sent / superseded / waiting | Peak in flight |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    settings = [("40 ± 10", "7"), ("95 ± 25", "2.75"), ("40 ± 4", "8 → 2.5 → 8")]
    for row, (rtt, capacity) in zip(data["modeled"], settings):
        goodput = sum(row["deliveredKbps"][-5:]) / 5000
        body.append(
            f"| {PROFILES[row['profile']]} | {rtt} | {capacity} | {row['targetKbps'][-1]/1000:.3f} | {goodput:.3f} | "
            f"{row['queueP50US']/1000:.2f} / {row['queueP95US']/1000:.2f} | "
            f"{row['bottleneckP95US']/1000:.2f} / {row['bottleneckPeakUS']/1000:.2f} | "
            f"{row['sent']} / {row['freshnessDrops']} / {row['waiting']} | {row['maxInFlight']} |"
        )
    step = data["modeled"][2]
    rates = step["targetKbps"]
    body.extend([
        "",
        f"Capacity fell at 8 s. The first cut followed in **{step['firstCutMS']} ms**. "
        f"The target moved from {rates[7]/1000:.3f} to {rates[8]/1000:.3f} Mb/s by 9 s. "
        f"Capacity returned at 16 s and the target reached {rates[21]/1000:.3f} Mb/s by 22 s. "
        "Superseded captures were replaced before transmission. The last pending capture is counted separately. "
        "The model has no real mobile radio, TCP relay, QUIC loss recovery, codec or display.",
        "",
        "The [hardware and queue tests](Tests/NearviewTests/WANTests.swift) separately exercise H.264 and HEVC, "
        "a held video callback, continued Opus and mock control, release of a held modifier, a stationary interval "
        "beyond the transport idle timeout and newest-only presentation. "
        "The WAN text budget permits at most 16,800 bytes and 20 ms of target delivery. An over-budget refinement "
        "is skipped. These are admission bounds, not end-to-end timing guarantees.",
        "",
        "### Paired LAN loopbacks",
        "",
        f"[All {4 * PAIRS} Release runs](Benchmarks/wan.json) used one Mac and the same generated 1080p60 "
        "workload with Opus, Text Priority and a 15 Mb/s ceiling over authenticated loopback. "
        f"Each codec has {PAIRS} pairs, alternating the starting binary. The reference is `10cd86c0b9e1`. "
        "Latency is single-clock F1–F9 from synthetic source time to hardware decode, excluding warm-up. "
        "The table gives the medians of each run’s p50 and p95 and the median of within-pair changes. "
        "Frame rate uses the first 180 active decodes. The last column measures coded active bitrate for this content.",
        "",
        "| Codec | Baseline p50 / p95 (ms) | Candidate p50 / p95 (ms) | Paired Δ p50 / p95 (ms) "
        "| Baseline → candidate fps | Active kb/s |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ])
    passing = True
    for key, label in CODECS.items():
        comparisons = compare(data["loopback"], key)
        passing &= comparisons["passes"]
        latency = [f"{comparisons['p50'][i]:.3f} / {comparisons['p95'][i]:.3f}" for i in range(2)]
        change = f"{comparisons['p50'][2]:+.3f} / {comparisons['p95'][2]:+.3f}"
        fps, rate = comparisons["fps"], comparisons["activeKbps"]
        body.append(f"| {label} | {latency[0]} | {latency[1]} | {change} | "
                    f"{fps[0]:.2f} → {fps[1]:.2f} | {rate[0]:.0f} → {rate[1]:.0f} |")
    verdict = "Both codecs passed" if passing else "At least one codec missed"
    body.extend([
        "",
        f"**{verdict} the loopback regression check.** The preselected limits are p50 below 40 ms, "
        "paired p50 and p95 increases no larger than 1 ms or 10% of the reference, whichever is larger, "
        "and retention of at least 95% of fps and active kb/s. "
        "This measures local software performance. It does not establish physical Wi-Fi, cellular, "
        "screen-to-screen or input-to-photon latency. [Reproduction steps](TESTING.md#wan-and-lan-comparison).",
    ])
    return "\n".join(body)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    args = parser.parse_args()
    result = collect(args.baseline.resolve(), args.candidate.resolve())
    for codec in CODECS:
        print(codec, compare(result["loopback"], codec))
