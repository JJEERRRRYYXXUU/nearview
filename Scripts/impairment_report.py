#!/usr/bin/env python3
"""Validate and merge impairment measurements with the baseline software report."""

import argparse
import json
import pathlib

from results import check, fmt, report, table

P = pathlib.Path


def endurance(source, folder):
    path = source / "soak-600.json"
    if not path.exists():
        path = source / "soak.json"
    samples = json.loads(path.read_text())
    check(len(samples) == 20, "expected 20 endurance checkpoints")
    for i, x in enumerate(samples, 1):
        check(30 * i <= x["seconds"] < 30 * i + 3, "invalid checkpoint cadence")
        check(0 < x["peakPending"] <= 3 and x["errors"] == 0 and x["rssBytes"] > 0, "endurance errors")
        check(
            x["rendered"] > 0 and x["rendered"] <= x["decoded"] and x["decoded"] <= x["source"] + 2,
            "endurance accounting",
        )
        if i > 1:
            check(x["rendered"] > samples[i - 2]["rendered"], "stalled rendering")
    start = samples[0]
    end = samples[-1]
    rss = [x["rssBytes"] / 1048576 for x in samples]
    rate = (end["rendered"] - 1) / end["seconds"]
    (folder / "soak.json").write_text(json.dumps(samples, indent=2, sort_keys=True) + "\n")
    historical = []
    if (folder / "soak-baseline.json").exists():
        earlier = json.loads((folder / "soak-baseline.json").read_text())[-1]
        historical.append(
            f"A [separate ten-minute run](Benchmarks/soak-baseline.json) before the outbound motion queue change recorded {earlier['rendered']:,} draws, {earlier['errors']} errors and {earlier['freezes']} gaps of at least 100 ms. Its longest gap was {earlier['maxGapMS']:.2f} ms. Both runs used synthetic desktop content. Neither applied real remote input."
        )
    return [
        "### Ten minutes of real-time synthetic streaming",
        "The standard Publisher and Receiver used disposable identities, mutually authenticated loopback QUIC and 1920 × 1080 H.264 RealTime at a 15 Mb/s ceiling. Both VideoToolbox sessions reported hardware. The receiver read frame markers from decoded pixels and waited for an offscreen Metal draw to finish on each delivered frame. The timer begins on the first rendered frame. Counts include that first frame. Adjacent counters are sampled independently with work still in flight.",
        f"The {end['seconds']:.3f} s run reached **{rate:.3f} completed draws/s** with {end['errors']} detected errors and {end['freezes']} gaps of at least 100 ms. The longest completion gap was {end['maxGapMS']:.2f} ms. The peak sampled unacknowledged count was {end['peakPending']} of 3. Resident memory sampled every 30 s ranged from {min(rss):.2f} to {max(rss):.2f} MiB. The first and final readings were {rss[0]:.2f} and {rss[-1]:.2f} MiB. This is sampled process RSS, excluding visibility into separate OS processes and any peaks between samples. It does not certify leak freedom or live ScreenCaptureKit memory use.",
        table(
            [
                "Seconds",
                "Source",
                "Encoded",
                "Decoded",
                "Rendered",
                "Peak pending",
                "Mb/s setting",
                "Thermal category",
                "RSS MiB",
            ],
            [
                [
                    round(x["seconds"]),
                    x["source"],
                    x["encoded"],
                    x["decoded"],
                    x["rendered"],
                    x["peakPending"],
                    x["mbps"],
                    x["thermal"],
                    fmt(x["rssBytes"] / 1048576),
                ]
                for x in samples
                if x is start or round(x["seconds"]) % 120 == 0
            ],
        ),
        *historical,
        "See [all 20 checkpoints](Benchmarks/soak.json). These are software completion measurements. The run did not sample a phone display, capture the Mac desktop or measure optical response.",
    ]


def build(folder, source):
    cases = json.loads((source / "impairment.json").read_text())
    actual = [
        json.loads((source / (name + ".json")).read_text()) for name in ["impaired-loop", "protected-loop"]
    ]
    check(len(cases) == 10 and len(set(x["name"] for x in cases)) == 10, "missing virtual scenarios")
    check(actual[0]["protected"] is False and actual[1]["protected"] is True, "incorrect policy pair")
    for x in cases + actual:
        stats = x["stats"]
        check(stats["peakUnits"] <= 3 and stats["peakBytes"] <= 8 * 1024 * 1024, "queue bounds")
        frames = x["source"] if "source" in x else x["frames"]
        usable = x["usable"] if "usable" in x else x["decoded"]
        check(usable + x["rawSuperseded"] + stats["dropped"] + x["skipped"] == frames, "unit accounting")
        if "lastID" in x:
            check(x["lastID"] == frames and x["recoveries"] > 0, "recovery")
    folder.mkdir(exist_ok=True, parents=True)
    for name, payload in [("impairment", cases), ("impaired-loop", actual[0]), ("protected-loop", actual[1])]:
        (folder / (name + ".json")).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
    seconds = cases[0]["seconds"]
    soak = endurance(source, folder)
    lines = [
        "## Impairment and endurance",
        *soak,
        "### Deterministic virtual replay",
        f"The deterministic virtual clock covered {len(cases)} scenarios × {seconds} seconds × 60 slots/s. Each ran twice from seed 0x4e56 with equal counters. These are simulated packet sizes and time, not a wall-clock hardware soak. The time course includes a final five-second clean interval. The measured queue limit is three waiting units and an independent 8 MiB byte ceiling. A separate capacity test rejected an oversized backlog. The loss model splits units into 1,100-byte segments.",
        "A modeled loss of any unprotected segment drops its whole access unit. Protection adds one modeled repair delay and the missing bytes’ serialization time. It does not re-sample a second loss on that retry. The seed fixes virtual loss decisions. The wall-clock runs vary with actual encoder output, scheduling and queue occupancy. Each side of a paired scenario may submit a different number of segments.",
        table(
            [
                "Virtual case",
                "Slots",
                "Usable",
                "Pre-encode skips",
                "Post-encode drops",
                "Dependent skips",
                "IDR repairs",
                "Max gap ms",
                "Peak queued",
                "Min Mb/s",
            ],
            [
                [
                    x["name"],
                    x["source"],
                    x["usable"],
                    x["rawSuperseded"],
                    x["stats"]["dropped"],
                    x["skipped"],
                    x["repairs"],
                    fmt(x["maxGapMS"], 1),
                    x["stats"]["peakUnits"],
                    x["minimumMbps"],
                ]
                for x in cases
            ],
        ),
        "Independent loss uses 0.1%, 1% and 3% with added RTT and jitter pairs 10/2, 30/5 and 60/10 ms. The burst covers submitted units 120–131. The capacity case steps down from 30 to 10 to 5 Mb/s. The thermal case supplies a serious thermal category. Outages start at three seconds and last for 1, 5 or 15 seconds. The virtual media model continues after an outage to test resynchronization. The actual attended app ends a silent session and requires manual reconnection. A separate lease test forces every integral outage from 1 to 15 seconds. No held input survives the one-second expiry. A 10,000-request storm results in 40 sender refreshes over 10 virtual seconds.",
        "### Wall-clock loopback with actual H.264 access units",
        "The same pre-submit model wraps a live authenticated QUIC stream. A 1080p synthetic source runs at 60 nominal slots/s. The first 60 slots use 0.1% loss at 30 Mb/s with a six-unit burst. Through slot 165 the profile uses 1% loss at 10 Mb/s and a one-second outage starting 1.5 seconds after setup. The stress interval uses 3% loss at 5 Mb/s. The final 60 slots are clean. These conditions intentionally overload the media path. The fixture keeps the link alive through a media-only outage. Neither row is raw QUIC packet-loss telemetry.",
        table(
            [
                "Protection",
                "Slots",
                "Decoded",
                "Raw skips",
                "Encoded drops",
                "Dependent skips",
                "Refresh requests",
                "Repairs",
                "Last ID",
                "Peak units",
                "Peak bytes",
            ],
            [
                [
                    "All units" if x["protected"] else "IDR only",
                    x["frames"],
                    x["decoded"],
                    x["rawSuperseded"],
                    x["stats"]["dropped"],
                    x["skipped"],
                    x["requests"],
                    x["recoveries"],
                    x["lastID"],
                    x["stats"]["peakUnits"],
                    x["stats"]["peakBytes"],
                ]
                for x in actual
            ],
        ),
        f"Protecting all units decoded {actual[1]['decoded']} frames compared with {actual[0]['decoded']} with IDR-only protection. Both streams verified the final ID directly from decoded pixels. A second refresh can be issued while a repair is outstanding. A repair counts once when a fresh IDR resolves that wait. The impaired paths fall below 60 frames/s. No stuck input, leaked prediction or queue growth was accepted as a recovery.",
        "Source counters are available for [the virtual runs](Benchmarks/impairment.json), [IDR-only loopback](Benchmarks/impaired-loop.json) and [protected loopback](Benchmarks/protected-loop.json).",
        "From the repository root after building the lab, save a separate run under .build/repeat. Use a new directory for each repeat. The lab writes its counters relative to the current working directory.",
        '~~~sh\n(\nset -e\nrepo=$PWD\nmkdir -p .build/repeat\nmkdir .build/repeat/resilience\ncd .build/repeat/resilience\nlab="$repo/.build/native/nearview-lab"\n"$lab" soak 600\n"$lab" faults '
        + str(seconds)
        + '\n"$lab" impaired '
        + str(actual[0]["frames"])
        + '\n"$lab" impaired '
        + str(actual[1]["frames"])
        + ' --protected\n"$lab" revoke\n"$lab" privacy\npython3 "$repo/Scripts/impairment_report.py" --output ../Benchmarks\n)\npython3 Scripts/audit.py\n~~~',
    ]
    (folder / "impairment.md").write_text("\n\n".join(lines).replace("](Benchmarks/", "](") + "\n")
    return lines


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=P, default=P(".build"))
    parser.add_argument("--output", type=P, default=P(".build/repeat/Benchmarks"))
    args = parser.parse_args()
    build(args.output, args.source)
    if (args.output / "matrix.json").is_file():
        report(json.loads((args.output / "matrix.json").read_text()), args.output)
    print("Impairment counters verified")
