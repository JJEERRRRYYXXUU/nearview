"""Validate anonymous paired playback samples and render the v0.4 comparison."""

import csv
import math
from statistics import median

from results import check

MODES = ("view", "idle", "moving")
ROUTES = ("direct", "relay")
STEADY = ("f135a3a8", "fixed", "control")
DELAYED = ("f135a3a8", "f135a3a8-view", "fixed", "control")
FIELDS = ("trial", "scaled", "target", "payload", "idr", "flight", "depth", "frames",
          "encode", "decode", "latency", "datagrams", "reads", "cursor", "configs", "syncs", "ssim", "edge")


def samples(path):
    groups = {(case, build, route, phase): []
              for case, builds, routes in (("steady", STEADY, ROUTES), ("ack30", DELAYED, ("relay",)))
              for build in builds for route in routes for phase in MODES}
    with path.open(newline="") as file:
        rows = csv.DictReader(file)
        check(rows.fieldnames == ["scenario", "build", "route", "phase", *FIELDS], "parity columns")
        for row in rows:
            key = row["scenario"], row["build"], row["route"], row["phase"]
            check(key in groups and None not in row and None not in row.values(), "parity class")
            case, build, route, phase = key
            original = build.startswith("f135a3a8")
            moving = phase == "moving" and build not in ("control", "f135a3a8-view")
            if original:
                check(row["ssim"] == row["edge"] == "", "no archived fidelity sample")
            values = {k: float(row[k]) for k in FIELDS if not original or k not in ("ssim", "edge")}
            check(all(math.isfinite(v) and v >= 0 for v in values.values()), "parity ranges")
            counts = ("trial", "scaled", "target", "payload", "idr", "flight", "frames",
                      "datagrams", "reads", "cursor", "configs", "syncs")
            check(all(values[key].is_integer() for key in counts) and values["payload"] > 0, "parity counters")
            check(values["scaled"] == int(original and moving), "parity coded size")
            check(values["datagrams"] == (90 if moving else 0), "actual pointer offers")
            check(1200 <= values["target"] <= 7000 and values["frames"] >= 10, "parity target and sample size")
            check(0 < values["flight"] <= 2 and values["depth"] <= 1, "parity send admission")
            check(0 < values["decode"] <= values["latency"] and 0 < values["encode"] <= values["latency"],
                  "codec timings")
            check(values["idr"] <= values["syncs"] and values["configs"] <= values["syncs"], "sync count")
            if original:
                check(values["configs"] == (2 if build == "f135a3a8" else 0), "reference format switches")
                if case == "ack30" and phase == "idle":
                    check(values["target"] == 1200, "reference delayed ACK floor")
            else:
                check(values["target"] == 7000, "input-independent rate")
                check(values["syncs"] == 0, "stable prediction chain")
                check(0 < values["ssim"] <= 1 and values["edge"] <= 255, "parity fidelity")
                check(values["cursor"] <= values["reads"] <= (30 if moving else 0), "cursor silence")
            groups[key].append(values)
    for group in groups.values():
        group.sort(key=lambda r: r["trial"])
        check([row["trial"] for row in group] == [1, 2, 3, 4, 5], "five independent trials per phase")
    for (case, build, route, phase), group in groups.items():
        if phase == "view":
            for index, row in enumerate(group):
                run = [groups[case, build, route, period][index] for period in MODES]
                check(all(r["configs"] == row["configs"] and r["syncs"] == row["syncs"] for r in run),
                      "inconsistent session totals")
                check(sum(r["idr"] for r in run) <= row["syncs"], "phase IDRs exceed session count")
    return groups


def mid(group, field):
    return median(row[field] for row in group)


def target(group):
    values = [row["target"] for row in group]
    spread = f" ({min(values):.0f}–{max(values):.0f})" if min(values) < max(values) else ""
    return f"{median(values):.0f}" + spread


def series(groups, field, digits=0):
    return " / ".join(f"{mid(group, field):.{digits}f}" for group in groups)


def report(path):
    groups = samples(path)
    table, control, delayed = [], [], []
    for route in ROUTES:
        for build in STEADY[:2]:
            for phase in MODES:
                group = groups["steady", build, route, phase]
                size = "2476 → 1672" if mid(group, "scaled") else "2476"
                table.append(
                    f"| {route.title()} | {build} | {phase} | {size} | {target(group)} | {mid(group, 'payload'):.0f} "
                    f"| {mid(group, 'idr'):.0f} | {mid(group, 'depth'):.3f} | {mid(group, 'frames'):.0f} "
                    f"| {mid(group, 'encode'):.2f} | {mid(group, 'decode'):.2f} | {mid(group, 'latency'):.2f} |"
                )
        for build in STEADY[1:]:
            windows = [groups["steady", build, route, phase] for phase in MODES]
            control.append(
                f"| {route.title()} | {build} | {series(windows, 'payload')} | {series(windows, 'ssim', 4)} "
                f"| {series(windows, 'edge', 2)} | {series(windows, 'latency', 2)} |"
            )
    for build in DELAYED:
        windows = [groups["ack30", build, "relay", phase] for phase in MODES]
        delayed.append(
            f"| {build} | {series(windows, 'target')} | {series(windows, 'payload')} | {series(windows, 'depth', 3)} "
            f"| {series(windows, 'latency', 2)} | {mid(windows[0], 'configs'):.0f} / {mid(windows[0], 'syncs'):.0f} |"
        )
    return "\n\n".join([AUDIT, VIDEO + "\n" + "\n".join(table), MATCHED + "\n" + "\n".join(control),
                        recovery(groups), ACK + "\n" + "\n".join(delayed), MECHANISM, HISTORY])


AUDIT = """## Interactive video parity

The comparison starts at `f135a3a8`, whose parent is `7e0ce7b3`. The diff added a motion encoder, a two-picture flight limit, pointer datagrams, cursor replies and a viewer pause button. The layout’s conditional input row and the use of application feedback age as a congestion signal predate that revision. Simply granting control could shrink the **visible iPhone drawable**. Continuous movement could also shrink the **encoded image**. Neither test established what happened on the reported phone or its network.

### What changed on approval

The old [phone layout](Apps/PhoneViewer/NearviewPhone.swift) inserted a row inside the vertical stack. On the iPhone 17e Simulator with a 1920 × 1080 source, Fit in landscape changed from **1504 × 846** to **1226 × 690** in Touch and Trackpad, about one third fewer drawable pixels. Pausing restored it. The view and layer stayed at 3×. Portrait stayed at 1170 × 659. No pointer was necessary. The phone now reserves one control row in both modes. Extra rows use only the black margin, leaving zoomed or tall content clear. HUD, Dev, gesture and keyboard state update outside an equatable video view. A separate UIKit layer paints the local marker. Its display link sleeps once pending motion and corrections end. The [Metal pump](Sources/ClientCore/PresentationPump.swift) still acquires drawables off the main thread. The [probe](Tests/Fixtures/Simulator/Interaction.swift) checks object identity and actual pixel dimensions on the live VideoCanvas and CAMetalLayer. [XCUITest](Tests/Fixtures/Simulator/Gestures.swift) now sees the same dimensions across modes, including Dev, HUD, rotation and zoom at the same magnification.

In the [Android fixture](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/PreviewTest.kt), nested input padding also reduced the landscape surface from 455 × 256 to 437 × 246. The same toolbar change on a tall source reduced portrait Fit from 382 × 679 to 354 × 630. The shared inset, a reserved approval-label height and single-row controls for tall sources now keep both sizes stable. MediaCodec still outputs directly to the same SurfaceView. Android hardware remains an attended check.

[Grant and pause](PROTOCOL.md#pointer-and-pipeline-negotiation) use reliable control messages. A grant adds a 250 ms lease challenge and heartbeat. Authorized pause keeps the lease. Clock probes, echoes, video ACKs, negotiated path, audio and pipeline reports already run in View Only. Idle produced **zero pointer datagrams** on both builds. A 50 ms watchdog made 30 cursor reads in a 1.5 s idle phase and sent one initial position in the original delayed-ACK trial. Sequence changes could also produce duplicate positions. The new [Mac queue](Sources/HostCore/MacInput.swift) schedules one delayed read only after accepted relative travel, coalesces reads at least 52 ms apart and suppresses unchanged positions. It posted no idle reads or feedback. Reliable transitions drain this queue, including synchronous release on local revocation. The safety watchdog remains independent of capture and encoding.

| State | Viewer → host | Host → viewer |
|---|---|---|
| All negotiated modes | Probe or metrics probe, video ACK with thermal level, pipeline reply and optional media reports | Echo or metrics echo, feature and pipeline reports, negotiated media, status and video on change |
| First approval or return | Heartbeat for each challenge | Fresh grant or paused grant, followed by challenges |
| Pausing or resuming | Ordered viewer input state. Pausing discards pending travel and releases held input. | Challenges continue until revoke or expiration. No format change. |
| Touch or Trackpad | Absolute points or cumulative deltas on the negotiated lane. An edge, mode fence or 65 ms of quiet sends the reliable tail. | Only accepted relative motion requests cursor feedback. Corrections update local projections and cannot enqueue movement. |
| Buttons, keys, text and scroll | Ordered input, subject to the current grant and geometry | Changed pixels use the ordinary video path. |
| Cutoff | Release on local exit where possible | Immediate local ledger cleanup and revoke where possible |

The [Swift receiver](Sources/ClientCore/Receiver.swift) and [Rust session](Core/nearview-core/src/session.rs) keep the same 250 ms probe period on iroh. No new stream opens on approval. The [phone](Apps/PhoneViewer/TouchControls.swift) sends motion only from a pending gesture. The marker has no outbound callback. The [Android viewer](Apps/AndroidViewer/app/src/main/kotlin/local/nearview/viewer/SessionScreen.kt) also separates pointer drawing from the video surface.

### What changed on movement

The previous host counted a busy writer or two in-flight frames as a one-second overrun, even at normal RTT. Two misses during continuous motion enabled a second VideoToolbox chain. Updates inside 110 ms could keep it active indefinitely. The motion encoder took 85% of path target for Sharp Text, 75% for Balanced and 65% for Data Saver, subject to the bitrate floor. At a 7000 kb/s path target Sharp Text therefore requested only 5950 kb/s. Sharp Text could switch from 2476 × 1600 to 1672 × 1080, losing 54% of the coded pixels. Balanced could drop to 1114 × 720. Data Saver stayed at its selected size. Entering and leaving the scaled chain required new decoder configurations and IDRs. The return path prepared a fresh native encoder at 35% and limited the first residual to 55% of path target. WAN capture cadence could also fall from 60 to 30 fps. The backing capture itself did not resize on a move.

The [publisher](Sources/HostCore/Publisher.swift) now keeps one chain at the selected size. Capture timing follows sustained path pressure. Only dirty content arms a bounded still pass. No pointer signal changes rate, dimensions or keyframe policy. The [generated desktop](Tests/NearviewTests/CellularTests.swift) also exposed an independent recovery problem. A predicted frame could be discarded after encoding when the byte estimate was too low, or when encoding exceeded 33 ms and a newer raw frame arrived. A 91,879-byte picture had just 80,495 bytes available in the 104,400-byte window. Under competing builds, valid 33–46 ms predictions were discarded. Either loss forced a recovery IDR even in View Only. The publisher now replaces superseded raw work before encoding. For an eligible coded reference it waits at most 75 ms total for the previous ACK or window credit on the sole encoder worker. The byte, write and flight caps stay in force.

### Five alternating Release comparisons

The [live test](Tests/NearviewTests/InteractiveVideoTests.swift) used authenticated local iroh, generated scrolling text, HEVC hardware encode and decode on one Mac, mock input, Sharp Text, a 20 Mb/s ceiling and a 7 Mb/s path target. Both route labels use **simulated** 25 ms propagation each way, fixed 50 ms transport RTT, zero queue inflation and a 0.5% loss signal to hold probing steady. Every fifth datagram was discarded. Each session ran three 1.5 s windows in order after warm-up. The Interactive viewer offered 90 moves at 60 Hz in the last window. The fixed build’s checks after the windows covered final travel, a frozen source, silent loss, ordered key release, clamped positions, pause, resume and revoke. No physical phone, public relay, real carrier, CGEvent injection or optical timing entered the numbers.

The [per-trial CSV](Benchmarks/interactive.csv) contains 150 windows, including the separate delayed-ACK experiment below. In each round the original ran first, then the fixed build and its matched View Only control. `configs` and `syncs` are whole-session totals repeated on each row. `idr` counts syncs in one window. The tables give medians across five trials. Widths 2476 and 1672 correspond to heights 1600 and 1080. Target is the minimum network setting sampled per window, with the five-trial range in parentheses when it varied. The encoder could request less than that target during motion on the original build. Payload counts received compressed bytes for the matched pictures, excluding headers. The test verifies every count against the final encode attempt. Sync counts cover decoded pictures captured during the phase. Depth is time spent writing (F5–F6) divided by window duration. Peak was one active write and two unacknowledged pictures. Frame count is per window. Times use the middle sample per run in ms (upper middle for even counts) for encoding (F3–F4), decoding (F8–F9) and source to decode (F1–F9) on the same monotonic clock."""

VIDEO = """| Path | Build | Phase | Width | Min target kb/s | Payload kb/s | IDR | Depth | Frames | Encode | Decode | F1–F9 |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"""

MATCHED = """### Same-time View Only control

The fixed build repeated the same timeline with View Only throughout. Each cell shows early / middle / late windows. SSIM and mean absolute edge error compare one retained output per window against the exact generated input for its frame ID using [Fidelity](Sources/Verification/Fidelity.swift). A higher SSIM and lower edge error are better. Payload also fell in the control sessions as the sequence progressed. Byte use alone cannot diagnose a resolution or target drop.

| Path | Run | Payload kb/s | SSIM | Edge error | F1–F9 ms |
|---|---|---:|---:|---:|---:|"""

MECHANISM = """All five original approved sessions reached the **1.2 Mb/s floor in idle**, before any pointer datagrams. So did all five original View Only controls in the middle window. All ten fixed sessions held 7 Mb/s in every window. Approval alone did not inject this delay. There is no phone trace to establish whether it occurred in the field. The smaller picture could decode faster at the cost of detail. These data do not demonstrate a reduction in physical input lag.

### Cached feedback during a still

The bridge retains the last video RTT for telemetry on a quiet screen. Testing the new filter exposed a second hazard. While a still refinement was pending, counting one cached 90 ms RTT over a 50 ms floor as a fresh reading every 100 ms cut a 7000 kb/s target to 1200 and kept the still blocked. This was a development regression, separate from the measurements of the original build. The [fixed-clock test](Tests/NearviewTests/PipelineTests.swift) now holds 7000 after one observation. Two distinct elevated observations cut to 4475. Neither cached result changes the target again. After 400 ms without new video the flight must still drain before the bounded refinement can run. A route change still resets the estimator immediately.

### Timing under competing work

The live assertions require an otherwise quiet Mac. In one separate Release run that overlapped a simulator build, a View Only session fell to 2225 kb/s and a different delayed-ACK session produced two recovery IDRs, one before approval and one in idle. No size changes occurred. The same tests passed in isolation without changing the code or assertions. The tests cannot apportion those stalls between scheduling, encoder, thermal or writer pressure. Keep competing builds separate when reproducing the table. The fixed policy still responds to real write stalls, heat and transport congestion. A separate [overlay test](Tests/NearviewTests/WANTests.swift) deliberately blocks video delivery on a loopback connection without iroh. It requires backoff to the 1.2 Mb/s floor during the stall and verifies that audio and key releases continue.

### Packet and queue checks

- View Only and idle offered zero motion datagrams. Movement uses a 25-byte cumulative position or delta. Buttons, keys, text, scroll, permission changes and final copies remain reliable. The [Rust send](Core/nearview-core/src/p2p/streams.rs) makes one nonblocking attempt. Both [Swift](Sources/ClientCore/Receiver.swift) and [Rust](Core/nearview-core/src/session.rs) stop attempting datagrams on refusal or sustained poor delivery. No new probes are required. The relay fixture also accepted sends locally while dropping all moves. The reliable path recovered the exact final position and key release. The [native Rust viewer](Tests/NearviewTests/NativeViewerTests.swift) retained datagrams through three connections with one in five lost, then switched to the stream when a fourth connection withheld every datagram.
- The former WAN controller could reuse application ACK delay and packet-count loss as transport pressure on capture ticks. No 1.2 Mb/s floor event was required to reproduce the size switches. For iroh WAN the new policy separates the application ACK admission limit from selected-path feedback. It uses byte loss with a minimum denominator and skips control-only observations. A real [loopback TLS relay](Core/nearview-core/src/p2p/relay_test.rs) with direct IP disabled checks host delay, its minimum, queue and loss across datagrams and cursor replies. Mixed traffic still shares a congestion-controlled path. The synthetic 50 ms test and the local relay do not predict a particular carrier.
- [Swift](Tests/NearviewTests/PipelineTests.swift) and [Rust](Core/nearview-core/tests/policies.rs) compare every admitted tick, ACK time, flight count, initial sync and rate with permission off, on without gestures, and on with 60 Hz moves. The schedules are exactly equal under the same synthetic clock. Live codec and queue timings vary. The [reproduction commands](TESTING.md#interactive-video-parity) use the current host. For the reference, use the same instrumentation and fixture in an isolated copy of `f135a3a8`, recording its output before the new assertions. Compare with `git diff 7e0ce7b3 f135a3a8 -- Sources/HostCore Apps/PhoneViewer Apps/AndroidViewer Core/nearview-core`. See the [attended checks](HUMAN_CHECKPOINTS.md#pointer-and-video-timing) for actual phone and network evidence."""

HISTORY = """## Historical pointer and video pipeline at `f135a3a8`

### Delay and loss on a local connection

The [cellular fixture](Tests/NearviewTests/CellularTests.swift) runs a Swift host and viewer through authenticated local iroh. It uses a generated 2476 × 1600 desktop, HEVC, Sharp Text, a 20 Mb/s ceiling and a 7 Mb/s starting target. A two-second drag offers 120 moves to a mock input sink. Each direction adds 25 ms of propagation. Every fifth move is lost on the datagram lane. The ordered stream models recovery with an extra 50 ms delay on every fifth motion read. Probe RTT includes actual processing and any ordered delay. These are software measurements. Physical radio loss, OS event posting and glass-to-glass delay need [owner checks](HUMAN_CHECKPOINTS.md#pointer-and-video-timing).

Three alternating Release trials used the original sources at `7e0ce7b3` with an adapted stream-only harness and `f135a3a8` with both lanes. Values are medians of per-run statistics. Send depth is the time integral from write start to completion (F5–F6) divided by drag duration. The flight column counts outstanding pictures awaiting acknowledgment, including the active write. Gap measures time between applied moves at the host. Native and refinement times start at the last move submitted by the viewer and end at decode.

| Build and lane | Probe RTT ms | Mean send frames | Peak write / flight | Move gap p95 ms | Native return ms | Refined ms |
|---|---:|---:|---:|---:|---:|---:|
| `7e0ce7b3` stream | 62.1 | 0.503 | 1 / 4 | 69.2 | Always native | 308.6 |
| `f135a3a8` datagram | 56.2 | 0.247 | 1 / 2 | 35.7 | 149.6 | 254.2 |
| `f135a3a8` fallback stream | 78.0 | 0.246 | 1 / 2 | 69.8 | 182.3 | 294.3 |

During the drag the datagram lane reported 57–59 Hz. The host applied 97 motion updates including the reliable final copy. The longest gap was 39.4 ms. Every run recovered the full 120 units of travel and all button and key edges in order. With datagrams, the first restored native picture decoded in 140–186 ms and the extra text refinement in 238–288 ms. On a congested path the refinement can arrive later or be skipped. The fallback stream retains ordered recovery delays.

The archived WAN replays below use their original modeled flight limits. The `f135a3a8` publisher admits at most two outstanding pictures and only one active write.

The independent [Rust viewer test](Tests/NearviewTests/NativeViewerTests.swift) ran three connections with video and Opus. Its 50 ms of added delay is all on the host receive side. The final reliable copy or the next cumulative move repairs travel omitted by loss. Button and key edges remain ordered.

### Apple Silicon stage timings

For each row, encode and immediately decode 135 generated pictures locally, omit the first 15 and report median / p95 in milliseconds. The two native trials use the same 7 Mb/s target. Motion tests transfer that same source to the smaller pixel buffer before encoding at 85% or 75% of target. Transfer time is separate. The trial includes neither QUIC nor presentation.

| HEVC path | Coded pixels | Scale ms | Encode ms | Decode ms |
|---|---|---:|---:|---:|
| `7e0ce7b3` native | 2476 × 1600 | — | 8.93 / 9.14 | 1.21 / 1.67 |
| `f135a3a8` native | 2476 × 1600 | — | 8.79 / 8.88 | 1.02 / 1.18 |
| Sharp Text motion | 1672 × 1080 | 1.57 / 1.63 | 5.33 / 5.46 | 0.64 / 0.75 |
| Balanced motion | 1114 × 720 | 1.59 / 1.66 | 3.01 / 3.25 | 0.53 / 0.71 |

All four rows required hardware and reported reordering off. The bounded native encoder read back zero frame delay. The low-latency motion encoder did not expose its hardware or delay readback on this Mac. It completed each submitted timestamp synchronously. The decoder reported hardware throughout. The small timing difference between native rows is descriptive. The smaller encoder saved work by reducing coded size. The current host has removed that tradeoff."""

def recovery(groups):
    def relay(build):
        return [groups["steady", build, "relay", phase] for phase in MODES]

    original, fixed, controls = [relay(build) for build in STEADY]
    syncs = [row["syncs"] for route in ROUTES for row in groups["steady", "f135a3a8", route, "view"]]
    return f"""Across all ten original sessions, pointer travel coincided with a switch down and a return to the selected size. There were two new decoder configurations and {min(syncs):.0f} to {max(syncs):.0f} IDRs per session through drain. The median was {median(syncs):g}. Entry and return required two of those IDRs. Recovery of discarded predictions explains why keyframes could also appear during View Only. All ten fixed sessions and their ten View Only controls held 7000 kb/s, the selected dimensions and zero additional configurations or IDRs. These short windows fall inside the normal keyframe interval. Loss, decoder refresh, an explicit display or quality change and periodic keyframes still apply.

In the fixed simulated relay sessions, median source-to-decode time was {series(fixed, 'latency', 2)} ms for View Only / idle / movement. The all–View Only control measured {series(controls, 'latency', 2)} ms. Encode took {series(fixed, 'encode', 2)} ms and decode took {series(fixed, 'decode', 2)} ms. Average write depth during movement changed from {mid(original[2], 'depth'):.3f} to {mid(fixed[2], 'depth'):.3f} frames. The original host polled {mid(original[1], 'reads'):.0f} times and sent {mid(original[1], 'cursor'):.0f} cursor update in the median idle window. The fixed host made zero idle reads or replies, then sent {mid(fixed[2], 'cursor'):.0f} changed positions in 1.5 s during movement."""


ACK = """### Isolating application feedback delay

In five more Release comparisons on the simulated relay, the [fixture](Tests/NearviewTests/CellularTests.swift) held the video path and transport RTT constant. Starting with the middle window, it delayed the application video ACK by 30 ms. The original controller fed that delay into rate decisions on capture ticks. The original **f135a3a8-view** and fixed **control** sessions both stayed in View Only with the same injected delay. Columns show the medians in chronological order. The last column covers the whole session after warm-up, including drain.

| Build | Minimum target kb/s | Payload kb/s | Mean send frames | F1–F9 ms | Extra configs / IDRs |
|---|---|---|---|---|---|"""
