#!/usr/bin/env python3
"""Counterbalanced Metal A/B. Keep all runs, recompute percentiles from individual marker paths."""

import argparse
import json
from pathlib import Path
import subprocess

from latency import check, direct_hardware, distribution, inspect, interrupted

ORDER = ("off", "on", "on", "off", "on", "off", "off", "on")
STAGES = ("I1-F11", "F10-F11")
EVENTS = 1001
ROOT = Path(__file__).resolve().parents[1]


def trials(folder):
    for i, mode in enumerate(ORDER, 1):
        yield mode, folder / f"{i:02d}-{mode}" / ".build/presentation.jsonl"


def run(folder):
    lab = ROOT / ".build/native/nearview-lab"
    check(lab.is_file(), "Build NearviewLab first")
    folder.mkdir(parents=True, exist_ok=False)
    for mode, path in trials(folder):
        work = path.parent.parent
        work.mkdir()
        print(work.name, flush=True)
        command = [
            str(lab),
            "present",
            str(EVENTS),
            "--double",
            "--after-first-frame",
            "--session-metrics",
            "--sync" if mode == "on" else "--nosync",
        ]
        result = subprocess.run(command, cwd=work, check=False, timeout=150)
        check(result.returncode == 0, f"Trial {work.name} failed. Keep this directory for investigation.")


def collect(folder):
    pooled = {mode: {k: [] for k in STAGES} for mode in set(ORDER)}
    runs = []
    for mode, path in trials(folder):
        row, values = inspect(path, retain=True)
        for k in STAGES:
            pooled[mode][k].extend(values[k])
        runs.append(
            {
                k: row[k]
                for k in (
                    "events",
                    "misses",
                    "decodeMisses",
                    "complete",
                    "times",
                    "display",
                    "encode",
                    "errors",
                    "settings",
                    "gaps",
                    "tail",
                    "interrupted",
                    "hidden",
                    "shown",
                    "submitted",
                    "preInputDiscards",
                    "leadMS",
                    "fps",
                )
            }
        )
    data = {
        "runs": runs,
        "pooled": {
            mode: {k: distribution(values) for k, values in group.items()} for mode, group in pooled.items()
        },
    }
    verify(data)
    return data


def verify(data):
    rows = data["runs"]
    check(len(rows) == len(ORDER), "Incomplete VSync comparison")
    check(len({r["settings"]["screenCeiling"] for r in rows}) == 1, "Display changed")

    def population(stats, n):
        ranked = [stats[k] for k in ("median", "p95", "p99", "max")]
        check(
            stats["n"] == n and 0 < ranked[0] and ranked == sorted(ranked) and ranked[-1] < 30000,
            "Bad percentiles",
        )

    for mode, row in zip(ORDER, rows):
        cfg = row["settings"]
        check(
            cfg["displaySync"] is (mode == "on") and cfg["drawableCount"] == 2 and not cfg["withTransaction"],
            "Wrong layer settings",
        )
        check(
            direct_hardware(cfg)
            and cfg["afterFirstFrame"]
            and cfg["sessionMetrics"]
            and not any(cfg.get(k) for k in ("liveChanges", "onChange", "metalLink", "paced"))
            and not cfg["encoder"]["lowLatencyRequested"],
            "Unmatched pipeline",
        )
        check(row["leadMS"] > 0 and cfg["events"] == row["events"] == EVENTS, "Unmatched workload")
        check(row["complete"] + row["misses"] == EVENTS and row["decodeMisses"] == 0, "Unaccounted markers")
        check(
            row["complete"] <= row["shown"] <= row["submitted"] and interrupted(row) == row["interrupted"],
            "Presentation accounting",
        )
        check(0 <= row["preInputDiscards"] <= row["errors"].get("2", 0), "Startup accounting")
        check(cfg["encoder"]["completedForTimeout"] >= 0, "Missing encoder wait count")
        for k in ("times", "display", "encode"):
            population(row[k], row["complete"])
    for mode in ("off", "on"):
        n = sum(r["complete"] for label, r in zip(ORDER, rows) if mode == label)
        for k in STAGES:
            population(data["pooled"][mode][k], n)


def report(data, *, first=None):
    verify(data)
    runs, pooled = data["runs"], data["pooled"]

    def values(q):
        return " | ".join(f"{q[k]:.2f}" for k in ("median", "p95", "p99"))

    environment = " on Apple M4 Pro, macOS 27.3, Swift 6.4.4" if first is not None else ""

    def comparison(batch):
        result = [
            "| VSync | Matched / sent | I1–F11 median | p95 | p99 | F10–F11 median | p95 | p99 | Interrupted |",
            "|---|---:|---:|---:|---:|---:|---:|---:|---:|",
        ]
        for mode in ("off", "on"):
            total = batch["pooled"][mode]
            rows = [row for key, row in zip(ORDER, batch["runs"]) if key == mode]
            result.append(
                f"| {mode.title()} | {total['I1-F11']['n']:,} / {len(rows) * EVENTS:,} | {values(total['I1-F11'])} | "
                f"{values(total['F10-F11'])} | {sum(r['interrupted'] for r in rows)}/{len(rows)} |"
            )
        return result

    lines = [
        "## Runtime VSync comparison",
        "",
        f"Eight fresh, counterbalanced Mac loopback sessions{environment}. Each used "
        "1,001 mock input markers after the first valid presentation, a 1920 × 1080 synthetic scrolling source at "
        "60 Hz, H.264 RealTime at a 15 Mb/s ceiling, hardware encode and decode, authenticated QUIC and the same "
        "480 × 270 pt visible Metal window. Two drawables, immediate submission, no transaction presentation. "
        "Session counters and clock probes were enabled. The SwiftUI HUD was absent during timing.",
        "",
        "All times are milliseconds. I1–F11 ends at the first valid Metal presentation containing that input. "
        "F10–F11 is the submission-to-presentation delay for the same frame. Each percentile uses all matched "
        "markers from that mode, pooled before nearest-rank selection.",
        "",
        *comparison(data),
    ]
    response, presentation = (pooled["on"][k]["median"] - pooled["off"][k]["median"] for k in STAGES)
    discards = sum(r["errors"].get("2", 0) for r in runs)
    cold = sum(r["preInputDiscards"] for r in runs)
    lines += [
        "",
        f"On minus Off measured **{response:+.2f} ms** at the median for I1–F11 and **{presentation:+.2f} ms** "
        "for F10–F11. The two medians describe different distributions. This test cannot establish visible tearing, "
        "wireless performance or physical input-to-photon delay. The live HUD instead estimates source-to-presentation "
        "latency with clock probes because real sessions do not insert synthetic input markers.",
        "",
        "| Trial | VSync | I1–F11 median | p95 | p99 | F10–F11 median | Encode p95 | Drains | Missed | Interrupted |",
        "|---:|---|---:|---:|---:|---:|---:|---:|---:|---|",
    ]
    for i, (mode, row) in enumerate(zip(ORDER, runs), 1):
        lines.append(
            f"| {i} | {mode.title()} | {values(row['times'])} | {row['display']['median']:.2f} | "
            f"{row['encode']['p95']:.2f} | {row['settings']['encoder']['completedForTimeout']} | "
            f"{row['misses']} | {'Yes' if row['interrupted'] else 'No'} |"
        )
    lines += [
        "",
        "Encode p95 measures F3–F4 on the matching responses. Drains count all calls to "
        "VTCompressionSessionCompleteFrames after a 12 ms wait for the encoder callback, including unmarked "
        "frames. They are distinct from drawable timeouts. Encoder time and input phase can vary between trials.",
        "",
        f"{discards} callbacks lacked a presentation timestamp, including {cold} before the first input in their "
        "trial. Only valid timestamps count as presentations. The interruption check includes coverage, drawable "
        "timeouts, gaps of at least 100 ms and a stalled tail. Missing markers are counted separately.",
        "",
        "See [the aggregate readbacks](Benchmarks/vsync.json). Reproduce in a fresh directory after building the lab. "
        "Keep the window visible throughout. A separate toggle check changes the same live layer twice.",
        "",
        "~~~sh",
        "python3 Scripts/vsync.py --run .build/repeat/vsync",
        '(repo="$PWD" && mkdir -p .build/repeat/toggle && cd .build/repeat/toggle && '
        '"$repo/.build/native/nearview-lab" present 151 --double --nosync --toggle-sync --after-first-frame)',
        "~~~",
    ]
    if first is not None:
        verify(first)
        preflight = [
            "### Comparison before the clean rebuild",
            "",
            "The initial eight trials used the same settings before the HUD began clearing old presentation samples on a live toggle. "
            "Neither timed series changed VSync within a trial. Keep the [initial readbacks](Benchmarks/vsync-first.json) "
            "separate to show run-to-run variation. The table above uses only the clean rebuild.",
            "",
            *comparison(first),
        ]
        lines.extend(["", *preflight])
    return "\n".join(lines)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--run", action="store_true", help="Measure into a previously unused directory.")
    args = parser.parse_args()
    if args.run:
        run(args.folder)
    data = collect(args.folder)
    (args.folder / "vsync.json").write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    print(report(data))
