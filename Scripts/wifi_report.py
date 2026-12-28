"""Render the physical comparison from privacy-reviewed local aggregates."""

from wifi import PROFILES, sessions, verify

LABELS = {"h264": "H.264", "hevc": "HEVC"}
STAGES = (
    ("Four-timestamp Wi-Fi RTT", "rtt"),
    ("I1–I2 · Prepare action", "prepare"),
    ("I2–I3 · Uplink estimate", "uplink"),
    ("I3–I4 · Validate and apply to mock", "apply"),
    ("I4–F1 · Wait for matched source sample", "phase"),
    ("F1–F2 · Generate and admit", "capture"),
    ("F2–F3 · Wait for encoder", "queue"),
    ("F3–F4 · Hardware encode", "encode"),
    ("F4–F5 · Package and enqueue", "package"),
    ("F5–F6 · Sender completion¹", "processed"),
    ("F5–F7 · Transport and reassembly estimate", "network"),
    ("F7–F8 · Validate and enter decoder", "parse"),
    ("F8–F9 · Hardware decode", "decode"),
    ("F9–F10 · Prepare presentation", "render"),
    ("F10–GPU end¹", "gpu"),
    ("F10–F11 · Metal presentation", "metal"),
    ("**I1–F11 · Matched response**", "total"),
    ("ProMotion display-link interval¹", "cadence"),
)


def triple(row, digits=2, signed=False):
    flag = "+" if signed else ""
    return " / ".join(f"{row[k]:{flag}.{digits}f}" for k in ("median", "p95", "p99"))


def thermal(states):
    return " → ".join(("nominal", "fair", "serious", "critical")[k] for k in states)


def report(data, vsync):
    verify(data)
    h, v = [data[c]["measured"] for c in PROFILES]
    trials = h["trials"] + v["trials"]
    e = data["endurance"]
    rows = list(sessions(data))
    output = [
        "## Physical iPhone 18 Pro Max over Real Wi-Fi",
        "",
        "28 December 2026 · Apple M4 Pro, macOS 27.3 → iPhone 18 Pro Max, iOS 27.2.1. "
        "The Release test viewer used the production QUIC receiver, hardware-only VideoToolbox decoder, phone scene and Metal canvas. "
        "Both endpoints authenticated disposable certificates. The Mac bound its private Wi-Fi IPv4 address and the phone required a Wi-Fi path on the same subnet. "
        "USB handled deployment, public pin exchange and results. No media or marker traffic used USB or loopback.",
        "",
        "### Response comparison",
        "",
        "Times are median / p95 / p99 in milliseconds. The Mac rows reuse the [VSync runs](#runtime-vsync-comparison). "
        "The phone uses platform synchronization. Different displays, input scheduling and paths make these whole-system comparisons. Subtracting rows cannot isolate the cost of Wi-Fi.",
        "",
        "| Path | Matched / missed | I1–F11 software response | F10–F11 Metal delay |",
        "|---|---:|---:|---:|",
    ]
    for mode in ("off", "on"):
        m = vsync["pooled"][mode]
        output.append(
            f"| M4 Pro loopback · VSync {mode.title()} | {m['I1-F11']['n']:,} / 0 | {triple(m['I1-F11'])} | {triple(m['F10-F11'])} |"
        )
    for codec in PROFILES:
        m = data[codec]["measured"]
        output.append(
            f"| Wi-Fi → iPhone · {LABELS[codec]} | {m['total']['n']:,} / {m['misses']} | **{triple(m['total'])}** | {triple(m['metal'])} |"
        )

    output += [
        "",
        f"The **50 ms hypothesis** leaves **{triple(h['budget'], signed=True)} ms** for H.264 and **{triple(v['budget'], signed=True)} ms** for HEVC at those percentiles. "
        "A negative remainder means the software path alone exceeded 50 ms. I1 begins in the phone controller. F11 is the first positive `presentedTime` of a verified matching patch. "
        "Touch sensing, the real app and desktop capture path, OLED scanout and pixel response still need an [optical measurement](HUMAN_CHECKPOINTS.md#optional-240-fps-camera-test).",
        "",
        "### Physical stages",
        "",
        "Each codec has two independent runs of 1,024 alternating simulated button transitions. After seeing the current tag, the phone waited 3–15 ms before the next transition. "
        "The host used a mock input ledger. The phone checked frame ID, marker ID, patch polarity and six color patches after decode. "
        "Nearest ranks use pooled observations, with sample counts shown for each interval. Response and phase use the first visible frame per tag. Video stages include unmarked frames.",
        "",
        "| Stage | H.264 n | H.264 ms | HEVC n | HEVC ms |",
        "|---|---:|---:|---:|---:|",
    ]
    for label, field in STAGES:
        output.append(
            f"| {label} | {h[field]['n']:,} | {triple(h[field], 3)} | {v[field]['n']:,} | {triple(v[field], 3)} |"
        )
    output += [
        "",
        "¹ Sender completion can follow receipt. GPU completion overlaps presentation. Display-link callbacks request cadence independently of Metal submissions. Percentiles cannot be added.",
        "",
        "The phone times both I1 and F11 on its own monotonic clock. RTT removes processing time at the host. Only I2–I3 and F5–F7 use clock offsets. "
        "The analyzer selects the minimum-RTT probe per ten-second window, then the nearest such anchor to each phone timestamp. "
        f"Half the largest selected RTT was {max(r['halfRTT']['max'] for r in trials):.2f} ms, an indication of possible one-way asymmetry before any clock drift. "
        "F5–F7 includes sender queueing, QUIC delivery and full application reassembly.",
        "",
        f"The phone advertised 120 Hz. Active display-link timestamp intervals corresponded to about 120 Hz at the median, with maxima of {h['cadence']['max']:.3f} and {v['cadence']['max']:.3f} ms. "
        "The source targets 60 unique frames/s. Display callbacks and positive drawable timestamps give separate software observations of pacing.",
        "",
        "### Frame delivery and visual checks",
        "",
        "1920 × 1080, 60 fps, video-range NV12, RealTime, no reordering, 15 Mb/s starting ceiling. Rate settings are adaptive. Payload is encoded picture bytes over the presentation span. "
        "The generated scene compresses below the selected rate. Omitted counts use source IDs without a positive unique F11, including admission skips and startup or shutdown boundaries.",
        "",
        "| Run | I1–F11 ms | Settings / payload Mb/s | Source → shown fps | Source → shown IDs | Omitted (host skips) | Gaps ≥100 ms | Max gap ms |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]

    def delivery(name, r):
        target = ", ".join(str(n) for n in r["rates"])
        ms = triple(r["total"]) if "total" in r else "—"
        return (
            f"| {name} | {ms} | {target} / {r['payloadMbps']:.2f} | {r['sourceFPS']:.3f} → {r['presentFPS']:.3f} | "
            f"{r['source']:,} → {r['presented']:,} | {r['omitted']} ({r['hostDrops']}) | {r['freezes']} | {r['gaps']['max']:.2f} |"
        )

    for c in PROFILES:
        for label, trial in zip("AB", data[c]["measured"]["trials"]):
            output.append(delivery(LABELS[c] + " " + label, trial))
    output.append(delivery("H.264 endurance", e))
    output += [
        "",
        "Both `UsingHardwareAcceleratedVideoEncoder` on the M4 Pro and `UsingHardwareAcceleratedVideoDecoder` on the phone read back **true** for both codecs. The dedicated qualification runs checked consecutive source IDs through decode and GPU completion.",
        "",
        "| Qualification | Decoded | Unique GPU completions | Longest consecutive IDs through GPU | Longest consecutive F11 IDs | Invalid / reversed | Maximum patch error / 255 |",
        "|---|---:|---:|---:|---:|---:|---:|",
    ]
    for c in PROFILES:
        r = data[c]["check"]
        output.append(
            f"| {LABELS[c]} | {r['decoded']:,} | {r['uniqueGPU']:,} | {r['sourceStreak']} | {r['shownStreak']} | {r['invalid']} / {r['orderErrors']} | {r['patchMax']} |"
        )
    output += [
        "",
        f"The four timing runs recorded {sum(r['discarded'] for r in trials)} unavailable drawable timestamps, {sum(r['startupDiscards'] for r in trials)} before the first F11. These were excluded from presentation timing. "
        "UIKit completed portrait → landscape left → landscape right → portrait with fresh frames in every orientation. A separate on-device XCUITest pinched, dragged and restored Fit. "
        "Backgrounding installed the opaque shield and ended the stream. Foregrounding returned to setup with no automatic reconnect.",
        "",
        "### Pacing and bitrate experiments",
        "",
        "The initial phone runs used immediate Metal submission without an active ProMotion request. A display link now requests the higher cadence while submissions are active and pauses after 250 ms idle. "
        "Metal submits immediately. The second change asks VideoToolbox to limit short LAN bursts to 375,000 bytes per 100 ms at this ceiling. "
        "The exploratory runs below are separate from the final timing pool. Wi-Fi conditions varied between runs.",
        "",
        "| Configuration | Matched | I1–F11 ms | F10–F11 ms | Largest encoded frame, bytes |",
        "|---|---:|---:|---:|---:|",
    ]
    for c in PROFILES:
        group = data[c]
        comparisons = [("Initial", group["pilot"]), ("Refresh request", group["uncapped"])]
        if c == "hevc":
            comparisons.append(("Burst limit pilot", group["cappedProbe"]))
        comparisons.append(("Refresh + limit, final", group["measured"]))
        for label, cohort in comparisons:
            peak = max(x["peakFrameBytes"] for x in cohort.get("trials", [cohort]))
            output.append(
                f"| {LABELS[c]} · {label} | {cohort['total']['n']:,} | {triple(cohort['total'])} | {triple(cohort['metal'])} | {peak:,} |"
            )
    output += [
        "",
        "The smaller bursts trade some fine-edge fidelity for lower peak frame sizes. On the M4 Pro, a separate 480-frame generated round trip at the 15 Mb/s setting increased mean keyframe edge error from 1.43 to 2.38 for H.264 and from 1.02 to 2.00 for HEVC. "
        "The ID and color checks do not settle how small scrolling text looks to an owner.",
        "",
        "### Continuous Wi-Fi and recovery",
        "",
        f"- H.264 streamed for **{e['duration']:.3f} s** between first and last fresh presentations. Of {e['source']:,} source frames, {e['encoded']:,} encoded, {e['decoded']:,} decoded and {e['presented']:,} presented. "
        f"The gap between fresh frames was {triple(e['gaps'])} ms, worst **{e['gaps']['max']:.2f} ms**.",
        f"- {e['arrivalGaps']} receiver gaps reached 100 ms. In {e['sentWithin25']} of them the corresponding host sends were within 25 ms of one another. "
        + (
            f"The median spacing was {e['gapSpacing']['median']:.2f} s and at least {e['minGapTicks']} phone display callbacks continued in every gap. "
            if e["gapSpacing"]
            else ""
        )
        + "These observations cannot distinguish radio contention, OS scheduling and QUIC queueing.",
    ]
    for name, key in (("iPhone", "phoneMiB"), ("Mac", "hostMiB")):
        r = e[key]
        output.append(
            f"- {name} resident memory, MiB · first 30 samples {r['first30']:.2f}, median after warm-up {r['steady']:.2f}, last 30 samples {r['last30']:.2f}, peak {r['peak']:.2f}."
        )
    x = e["transfer"]
    access = data["permissions"]
    status = ", ".join(
        f"{name} {str(access[key]).lower()}"
        for name, key in (
            ("Screen Recording", "screen"),
            ("Accessibility", "accessibility"),
            ("event posting", "post"),
        )
    )
    output += [
        f"- Phone thermal state **{thermal(e['thermal'])}** over {e['samples']} samples. Mac **{thermal(e['hostThermal'])}**. Outstanding host frames peaked at {e['maxQueue']} and drained to {e['pending']}. "
        f"The single-frame mailbox was {'empty at every poll' if e['peakMailboxSampled'] == 0 else 'occupied at one or more polls'} at roughly one-second resolution. Total mailbox replacements were {e['replaced']}.",
        f"- {x['reports']} completed Network.framework reports counted {x['packets']:,} sent IP packets, {x['sent']:,} transport bytes, **{x['resent']:,} reported retransmitted bytes** and {e['refreshes']} application refresh requests. "
        "These counters do not expose a raw Wi-Fi packet-loss rate.",
        "- A normal disconnect and explicit reconnect with new keys preceded an abrupt host transport stop without an application close message. The mock ledger released its one held button, with zero failures and zero remaining holds. "
        "The phone stayed active with an empty mailbox, no canvas, reset viewport and no active controller.",
        "",
        f"The [analyzer](Scripts/wifi.py) checked {sum(r['traceRows'] for r in rows):,} numeric records across {len(rows)} selected connections and matched each phone report against the allowed Markdown fields and counters. "
        "The [aggregate](Benchmarks/wifi.json) contains no device identifiers, addresses, pins or raw traces. "
        f"Nearview Host’s read-only preflight returned {status}. The measurements used generated frames and mock input. Live capture was skipped.",
    ]
    return "\n".join(output)
