# Nearview software benchmarks

## Interactive video parity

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

The [per-trial CSV](Benchmarks/interactive.csv) contains 150 windows, including the separate delayed-ACK experiment below. In each round the original ran first, then the fixed build and its matched View Only control. `configs` and `syncs` are whole-session totals repeated on each row. `idr` counts syncs in one window. The tables give medians across five trials. Widths 2476 and 1672 correspond to heights 1600 and 1080. Target is the minimum network setting sampled per window, with the five-trial range in parentheses when it varied. The encoder could request less than that target during motion on the original build. Payload counts received compressed bytes for the matched pictures, excluding headers. The test verifies every count against the final encode attempt. Sync counts cover decoded pictures captured during the phase. Depth is time spent writing (F5–F6) divided by window duration. Peak was one active write and two unacknowledged pictures. Frame count is per window. Times use the middle sample per run in ms (upper middle for even counts) for encoding (F3–F4), decoding (F8–F9) and source to decode (F1–F9) on the same monotonic clock.

| Path | Build | Phase | Width | Min target kb/s | Payload kb/s | IDR | Depth | Frames | Encode | Decode | F1–F9 |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Direct | f135a3a8 | view | 2476 | 7000 | 1740 | 2 | 0.222 | 25 | 9.35 | 2.15 | 48.46 |
| Direct | f135a3a8 | idle | 2476 | 7000 | 1722 | 2 | 0.222 | 26 | 9.39 | 1.99 | 48.82 |
| Direct | f135a3a8 | moving | 2476 → 1672 | 7000 | 1919 | 1 | 0.236 | 34 | 6.55 | 1.74 | 55.98 |
| Direct | fixed | view | 2476 | 7000 | 1752 | 0 | 0.209 | 30 | 9.34 | 2.07 | 50.90 |
| Direct | fixed | idle | 2476 | 7000 | 1119 | 0 | 0.097 | 41 | 9.26 | 1.78 | 51.90 |
| Direct | fixed | moving | 2476 | 7000 | 885 | 0 | 0.052 | 43 | 9.31 | 1.84 | 47.93 |
| Relay | f135a3a8 | view | 2476 | 7000 | 1739 | 2 | 0.223 | 25 | 9.43 | 2.07 | 48.69 |
| Relay | f135a3a8 | idle | 2476 | 7000 | 1734 | 2 | 0.227 | 25 | 9.36 | 2.20 | 50.82 |
| Relay | f135a3a8 | moving | 2476 → 1672 | 7000 (4475–7000) | 1942 | 1 | 0.224 | 35 | 6.58 | 1.71 | 55.99 |
| Relay | fixed | view | 2476 | 7000 | 1725 | 0 | 0.208 | 30 | 9.36 | 2.11 | 49.91 |
| Relay | fixed | idle | 2476 | 7000 | 1133 | 0 | 0.102 | 41 | 9.33 | 1.79 | 51.50 |
| Relay | fixed | moving | 2476 | 7000 | 867 | 0 | 0.054 | 43 | 9.29 | 1.82 | 51.17 |

### Same-time View Only control

The fixed build repeated the same timeline with View Only throughout. Each cell shows early / middle / late windows. SSIM and mean absolute edge error compare one retained output per window against the exact generated input for its frame ID using [Fidelity](Sources/Verification/Fidelity.swift). A higher SSIM and lower edge error are better. Payload also fell in the control sessions as the sequence progressed. Byte use alone cannot diagnose a resolution or target drop.

| Path | Run | Payload kb/s | SSIM | Edge error | F1–F9 ms |
|---|---|---:|---:|---:|---:|
| Direct | fixed | 1752 / 1119 / 885 | 0.9975 / 0.9982 / 0.9982 | 3.32 / 2.98 / 3.09 | 50.90 / 51.90 / 47.93 |
| Direct | control | 1744 / 1091 / 872 | 0.9975 / 0.9982 / 0.9982 | 3.34 / 2.99 / 3.10 | 52.00 / 50.76 / 49.90 |
| Relay | fixed | 1725 / 1133 / 867 | 0.9975 / 0.9982 / 0.9982 | 3.34 / 2.97 / 3.09 | 49.91 / 51.50 / 51.17 |
| Relay | control | 1721 / 1084 / 846 | 0.9974 / 0.9981 / 0.9982 | 3.37 / 2.99 / 3.10 | 49.40 / 50.92 / 49.51 |

Across all ten original sessions, pointer travel coincided with a switch down and a return to the selected size. There were two new decoder configurations and 5 to 6 IDRs per session through drain. The median was 6. Entry and return required two of those IDRs. Recovery of discarded predictions explains why keyframes could also appear during View Only. All ten fixed sessions and their ten View Only controls held 7000 kb/s, the selected dimensions and zero additional configurations or IDRs. These short windows fall inside the normal keyframe interval. Loss, decoder refresh, an explicit display or quality change and periodic keyframes still apply.

In the fixed simulated relay sessions, median source-to-decode time was 49.91 / 51.50 / 51.17 ms for View Only / idle / movement. The all–View Only control measured 49.40 / 50.92 / 49.51 ms. Encode took 9.36 / 9.33 / 9.29 ms and decode took 2.11 / 1.79 / 1.82 ms. Average write depth during movement changed from 0.224 to 0.054 frames. The original host polled 30 times and sent 1 cursor update in the median idle window. The fixed host made zero idle reads or replies, then sent 27 changed positions in 1.5 s during movement.

### Isolating application feedback delay

In five more Release comparisons on the simulated relay, the [fixture](Tests/NearviewTests/CellularTests.swift) held the video path and transport RTT constant. Starting with the middle window, it delayed the application video ACK by 30 ms. The original controller fed that delay into rate decisions on capture ticks. The original **f135a3a8-view** and fixed **control** sessions both stayed in View Only with the same injected delay. Columns show the medians in chronological order. The last column covers the whole session after warm-up, including drain.

| Build | Minimum target kb/s | Payload kb/s | Mean send frames | F1–F9 ms | Extra configs / IDRs |
|---|---|---|---|---|---|
| f135a3a8 | 7000 / 1200 / 1200 | 1732 / 235 / 269 | 0.222 / 0.125 / 0.151 | 49.46 / 54.08 / 44.46 | 2 / 4 |
| f135a3a8-view | 7000 / 1200 / 1200 | 1734 / 241 / 238 | 0.221 / 0.129 / 0.129 | 51.23 / 53.28 / 54.58 | 0 / 2 |
| fixed | 7000 / 7000 / 7000 | 1729 / 1022 / 794 | 0.208 / 0.108 / 0.072 | 51.61 / 51.67 / 51.38 | 0 / 0 |
| control | 7000 / 7000 / 7000 | 1743 / 1035 / 800 | 0.210 / 0.118 / 0.078 | 50.87 / 54.09 / 51.48 | 0 / 0 |

All five original approved sessions reached the **1.2 Mb/s floor in idle**, before any pointer datagrams. So did all five original View Only controls in the middle window. All ten fixed sessions held 7 Mb/s in every window. Approval alone did not inject this delay. There is no phone trace to establish whether it occurred in the field. The smaller picture could decode faster at the cost of detail. These data do not demonstrate a reduction in physical input lag.

### Cached feedback during a still

The bridge retains the last video RTT for telemetry on a quiet screen. Testing the new filter exposed a second hazard. While a still refinement was pending, counting one cached 90 ms RTT over a 50 ms floor as a fresh reading every 100 ms cut a 7000 kb/s target to 1200 and kept the still blocked. This was a development regression, separate from the measurements of the original build. The [fixed-clock test](Tests/NearviewTests/PipelineTests.swift) now holds 7000 after one observation. Two distinct elevated observations cut to 4475. Neither cached result changes the target again. After 400 ms without new video the flight must still drain before the bounded refinement can run. A route change still resets the estimator immediately.

### Timing under competing work

The live assertions require an otherwise quiet Mac. In one separate Release run that overlapped a simulator build, a View Only session fell to 2225 kb/s and a different delayed-ACK session produced two recovery IDRs, one before approval and one in idle. No size changes occurred. The same tests passed in isolation without changing the code or assertions. The tests cannot apportion those stalls between scheduling, encoder, thermal or writer pressure. Keep competing builds separate when reproducing the table. The fixed policy still responds to real write stalls, heat and transport congestion. A separate [overlay test](Tests/NearviewTests/WANTests.swift) deliberately blocks video delivery on a loopback connection without iroh. It requires backoff to the 1.2 Mb/s floor during the stall and verifies that audio and key releases continue.

### Packet and queue checks

- View Only and idle offered zero motion datagrams. Movement uses a 25-byte cumulative position or delta. Buttons, keys, text, scroll, permission changes and final copies remain reliable. The [Rust send](Core/nearview-core/src/p2p/streams.rs) makes one nonblocking attempt. Both [Swift](Sources/ClientCore/Receiver.swift) and [Rust](Core/nearview-core/src/session.rs) stop attempting datagrams on refusal or sustained poor delivery. No new probes are required. The relay fixture also accepted sends locally while dropping all moves. The reliable path recovered the exact final position and key release. The [native Rust viewer](Tests/NearviewTests/NativeViewerTests.swift) retained datagrams through three connections with one in five lost, then switched to the stream when a fourth connection withheld every datagram.
- The former WAN controller could reuse application ACK delay and packet-count loss as transport pressure on capture ticks. No 1.2 Mb/s floor event was required to reproduce the size switches. For iroh WAN the new policy separates the application ACK admission limit from selected-path feedback. It uses byte loss with a minimum denominator and skips control-only observations. A real [loopback TLS relay](Core/nearview-core/src/p2p/relay_test.rs) with direct IP disabled checks host delay, its minimum, queue and loss across datagrams and cursor replies. Mixed traffic still shares a congestion-controlled path. The synthetic 50 ms test and the local relay do not predict a particular carrier.
- [Swift](Tests/NearviewTests/PipelineTests.swift) and [Rust](Core/nearview-core/tests/policies.rs) compare every admitted tick, ACK time, flight count, initial sync and rate with permission off, on without gestures, and on with 60 Hz moves. The schedules are exactly equal under the same synthetic clock. Live codec and queue timings vary. The [reproduction commands](TESTING.md#interactive-video-parity) use the current host. For the reference, use the same instrumentation and fixture in an isolated copy of `f135a3a8`, recording its output before the new assertions. Compare with `git diff 7e0ce7b3 f135a3a8 -- Sources/HostCore Apps/PhoneViewer Apps/AndroidViewer Core/nearview-core`. See the [attended checks](HUMAN_CHECKPOINTS.md#pointer-and-video-timing) for actual phone and network evidence.

## Historical pointer and video pipeline at `f135a3a8`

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

All four rows required hardware and reported reordering off. The bounded native encoder read back zero frame delay. The low-latency motion encoder did not expose its hardware or delay readback on this Mac. It completed each submitted timestamp synchronously. The decoder reported hardware throughout. The small timing difference between native rows is descriptive. The smaller encoder saved work by reducing coded size. The current host has removed that tradeoff.

## WAN control and LAN parity

### Modeled cellular links

The [30-second replays](Sources/Verification/WANChecks.swift) run the production classifier, delay controller and admission policy at a 1 ms clock. Each starts at 4.8 Mb/s with 1,800 captures. Generated motion sizes vary by ±15% around the 60 Hz target. The link reserves 96 kb/s for audio, adds 6% framing overhead and drains paced writes in order. Seed 731 is fixed. The relay-like run also coalesces ACKs into 25 ms batches during the first 100 ms of each 500 ms interval.

RTT inflation is smoothed RTT minus the 20-second minimum. It includes natural jitter. The model separately records how long the bytes in the simulated bottleneck would take to drain. Both series are sampled once per millisecond. Rates are decimal Mb/s. Delivered rate averages the last five seconds of modeled video payload.

| Path | RTT ± jitter (ms) | Capacity (Mb/s) | Target at 30 s | Delivered | RTT inflation p50 / p95 (ms) | Bottleneck p95 / peak (ms) | Sent / superseded / waiting | Peak in flight |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Direct | 40 ± 10 | 7 | 6.975 | 5.278 | 13.16 / 17.15 | 5.90 / 10.76 | 1420 / 380 / 0 | 3 |
| Bursty relay-like | 95 ± 25 | 2.75 | 2.800 | 1.770 | 31.36 / 43.09 | 17.78 / 47.25 | 1153 / 647 / 0 | 5 |
| Capacity step | 40 ± 4 | 8 → 2.5 → 8 | 7.625 | 4.977 | 7.03 / 13.11 | 6.43 / 102.37 | 1325 / 474 / 1 | 3 |

Capacity fell at 8 s. The first cut followed in **117 ms**. The target moved from 7.675 to 1.325 Mb/s by 9 s. Capacity returned at 16 s and the target reached 7.625 Mb/s by 22 s. Superseded captures were replaced before transmission. The last pending capture is counted separately. The model has no real mobile radio, TCP relay, QUIC loss recovery, codec or display.

The [hardware and queue tests](Tests/NearviewTests/WANTests.swift) separately exercise H.264 and HEVC, a held video callback, continued Opus and mock control, release of a held modifier, a stationary interval beyond the transport idle timeout and newest-only presentation. The WAN text budget permits at most 16,800 bytes and 20 ms of target delivery. An over-budget refinement is skipped. These are admission bounds, not end-to-end timing guarantees.

### Paired LAN loopbacks

[All 32 Release runs](Benchmarks/wan.json) used one Mac and the same generated 1080p60 workload with Opus, Text Priority and a 15 Mb/s ceiling over authenticated loopback. Each codec has 8 pairs, alternating the starting binary. The reference is `10cd86c0b9e1`. Latency is single-clock F1–F9 from synthetic source time to hardware decode, excluding warm-up. The table gives the medians of each run’s p50 and p95 and the median of within-pair changes. Frame rate uses the first 180 active decodes. The last column measures coded active bitrate for this content.

| Codec | Baseline p50 / p95 (ms) | Candidate p50 / p95 (ms) | Paired Δ p50 / p95 (ms) | Baseline → candidate fps | Active kb/s |
| --- | ---: | ---: | ---: | ---: | ---: |
| H.264 | 8.128 / 10.052 | 8.359 / 9.875 | +0.100 / +0.080 | 60.91 → 60.87 | 4594 → 4597 |
| HEVC | 9.533 / 10.728 | 8.619 / 9.444 | +0.022 / -0.162 | 60.83 → 60.81 | 4040 → 4042 |

**Both codecs passed the loopback regression check.** The preselected limits are p50 below 40 ms, paired p50 and p95 increases no larger than 1 ms or 10% of the reference, whichever is larger, and retention of at least 95% of fps and active kb/s. This measures local software performance. It does not establish physical Wi-Fi, cellular, screen-to-screen or input-to-photon latency. [Reproduction steps](TESTING.md#wan-and-lan-comparison).

## v0.2 audio, text and idle video

Apple M4 Pro · macOS 27.3 · Swift 6.4.4 · Release. [All 16 trials](Benchmarks/companion.json) used generated 1080p60 content, a 15 Mb/s target, Text Priority, hardware encode and decode, and two ephemeral peers on one Mac. Each codec ran four adjacent audio-off/on pairs, reversing order on alternate pairs. Each run waited for 180 decoded frames before settling. Video is fresh motion from source to decoder output (F1–F9), excluding the first ten frame IDs, refinement and wake.

**Median of each trial’s p50 / p95** in milliseconds. The change column uses the median of the within-pair differences (on minus off). Small differences in this short sample are consistent with run-to-run variation. These trials do not establish a speedup or predict cellular performance.

| Codec | Silent video (ms) | With audio (ms) | Paired change (ms) | Opus decode (ms) | Simulated output (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| H.264 | 6.664 / 7.642 | 6.637 / 7.704 | -0.001 / +0.069 | 0.240 / 0.312 | 20.566 / 22.334 |
| HEVC | 7.497 / 8.088 | 7.478 / 8.050 | -0.007 / -0.015 | 0.244 / 0.319 | 20.236 / 21.953 |

Across the audio runs, 3,618 matched stereo blocks took **0.241 / 0.315 ms** from a ready 10 ms block through AudioToolbox, a separate mTLS QUIC connection and decode. A simulated 10 ms consumer measured **20.352 / 21.965 ms** to the first ring read with signal (3,603 reads, 0 recorded drops). These intervals exclude acquiring the block, real ScreenCaptureKit delivery and speaker output. The clocks are shared only in this lab.

### Static interval and wake

| Codec | Active kb/s | Idle kb/s | Dirty callback to active (µs) | First changed frame to decode (ms) | Edge error, before → refined |
| --- | ---: | ---: | ---: | ---: | ---: |
| H.264 | 4,596 | 0 | 3.46 | 8.07 | 0.535 → 0.385 |
| HEVC | 4,044 | 0 | 3.88 | 9.02 | 0.390 → 0.342 |

All 16 trials sent one refinement after the 300 ms dwell. During at least 65 subsequent unchanged ticks per trial, the encoder produced **zero additional frames** and coded video fell **100%**. Active bytes include the refinement. Rates exclude QUIC overhead, probes, control and audio, which can continue through idle. Measuring battery savings requires a physical device.

Table entries are medians across both audio settings. The slowest transition from the first changed callback (F2) to active was 4.62 µs. The adjacent column includes source generation through F9. Edge error is mean absolute luma error at synthetic edges against the identical reference before and after refinement. Lower is better.

Each run also exercised bilateral clipboard consent, one in-memory transfer, echo prevention and revocation. The [runner](Scripts/companion.py) checks the redacted traces. To repeat from the project root, run

```sh
swift build -c release --product nearview-lab
python3 -B Scripts/companion.py "$(swift build -c release --show-bin-path)/nearview-lab"
```

Fresh aggregates stay in `.build/companion.json`.

### iOS 27.3 Simulator checks

Both [native runs](Benchmarks/ios-simulator-v02.json) launched Debug and Release. A separate fixture used the phone interface with generated video and muted stereo tones over loopback. H.264 ran in light appearance and HEVC in dark.

| Simulator | Codec | Verified frames | GPU completions | Opus sent / decoded | Tone markers | Drops | Idle kb/s |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| iPhone 18 Pro | H.264 | 511 | 511 | 1,448 / 1,448 | 1,448 | 0 | 0 |
| iPhone 18 Pro | HEVC | 497 | 496 | 1,373 / 1,373 | 1,373 | 0 | 0 |
| iPhone 17e | H.264 | 525 | 525 | 1,572 / 1,572 | 1,572 | 0 | 0 |
| iPhone 17e | HEVC | 494 | 493 | 1,480 / 1,480 | 1,480 | 0 | 0 |

Time from first decode to first Metal submission was 1.91–8.90 ms. During startup the longest gap between 8 ms main-actor checks was 257.03 ms (iPhone 17e, H.264). This check spans connection setup through first GPU completion and includes OS scheduling. It cannot measure steady-state frame pacing.

Every stream verified one refinement, zero repeated idle frames, QR decoding and private address review, portrait and landscape developer controls, macro persistence, View Only, background cover and disconnect with zero held keys. GPU counts measure completed command buffers. Simulator cannot establish physical presentation times, hardware decode, network roaming or speaker latency. See [additional runs under load](DESIGN.md#additional-iphone-17e-checks-under-load) and [device checks](HUMAN_CHECKPOINTS.md#v02-device-pass).

## v0.1 measurements

**Apple M4 Pro · macOS 27.3 · Swift 6.3.3 · macOS 26.5 SDK · optimized arm64** · The original matrix uses one Mac, one process and mutually authenticated QUIC over 127.0.0.1. See the [physical iPhone Wi-Fi measurements](#physical-iphone-18-pro-max-over-real-wi-fi) below for the two-device results. Both use generated content and simulated input.

## Latency audit · before and after

**39.27 → 21.14 ms median** (46.2% lower) and **46.82 → 34.87 ms p95** on the final renderer. The pooled median met 22 ms. The p95 was 6.87 ms over the 28 ms goal. The largest change was submission to reported presentation, from 23.51 to 3.51 ms median. These are synthetic loopback results. See the [separate Wi-Fi results](#physical-iphone-18-pro-max-over-real-wi-fi) for the phone. Optical latency remains unmeasured.

**Variation between runs.** In a [separate five-run check](#first-picture-before-mock-control) that waited for a first image, scrolling measured 29.47 ms median and 41.91 ms p95. Hardware encode and display both took longer. The 22 ms median is not consistent across all tests.

### Scrolling results including the post-endurance check

Three additional 1,001-event trials used the final renderer after the second ten-minute test. **0/3 were interrupted.** One unmarked drawable failed the separate startup check. The final-build rows combine its three interleaved and three consecutive trials, including this attempt. The last two rows cover all twelve scrolling attempts or their uninterrupted subset. Quantiles use individually matched responses. One input was superseded while the panel was hidden. The [per-stage comparison](#matched-stages-in-milliseconds) uses the final build with all six attempts.

| Build | Trial selection | Matched | Median ms | p95 | p99 | Encode p95 | F10 → F11 p95 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Original | Reference | 1,001/1,001 | 39.27 | 46.82 | 47.98 | 6.02 | 24.26 |
| Final build | All attempts | 6,005/6,006 | 21.14 | 34.87 | 43.95 | 12.11 | 12.29 |
| Final build | Uninterrupted | 5,005/5,005 | 21.24 | 34.94 | 42.83 | 12.24 | 12.14 |
| Across builds | All attempts | 12,011/12,012 | 21.87 | 35.78 | 43.64 | 12.14 | 12.94 |
| Across builds | Uninterrupted | 10,010/10,010 | 21.36 | 34.10 | 41.98 | 12.04 | 12.09 |

### Interruption accounting

Each attempt in these six sequences used 1,001 inputs. This table counts reliability across workloads. The latency comparison below uses a single workload. Shorter exploratory probes, speed-hint tests, forced pressure and intentional hiding are listed separately.

| Sequence | Runs | Interrupted | Hidden spans | Timeouts | Gaps ≥100 ms | Misses | Matched |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Initial with controls | 5 | 0 | 0 | 0 | 0 | 0 | 5005 |
| Repeat with controls | 5 | 1 | 1 | 0 | 0 | 0 | 5005 |
| Final with controls | 5 | 1 | 2 | 0 | 0 | 1 | 5004 |
| Post-endurance scrolling | 3 | 0 | 0 | 0 | 0 | 0 | 3003 |
| First picture before input | 5 | 0 | 0 | 0 | 0 | 4 | 5001 |
| Coding comparison | 4 | 1 | 1 | 0 | 0 | 0 | 4004 |
| Total | 27 | 3 | 4 | 0 | 0 | 5 | 27022 |

All recorded interruptions in these sequences coincided with AppKit coverage during Space changes. The runs resumed on the newest available decoded frame. The strict runner also rejects GPU admission refusals, late discarded drawables and unmatched markers. A zero in the interruption column alone does not qualify a run. The initial sequence passed all five presentation checks. Later failures are retained below.

### Three interleaved comparisons

**39.27 → 21.39 ms median** (45.5% lower) and **46.82 → 32.75 ms p95** (30.1% lower). The median passed the 22 ms goal. The p95 exceeded 28 ms by 4.75 ms. The largest change was F10 → F11, from 23.51 to 3.70 ms median. The initial set had 0/5 interrupted trials, the first clean rebuild had 1/5 and the final build had 1/5. One input was missed during a Space change. There were zero drawable timeouts and zero gaps of at least 100 ms in these sets.

The original reference is one 1,001-event run. Each of the three sets interleaved three scrolling trials with a paced control and a change-driven control. The interleaved comparison includes every complete scrolling run without an interruption in those sets (7,007 events). Including all nine of those scrolling runs regardless of visibility (9,008 matched responses from 9,009 inputs) gives **22.02 / 35.56 / 43.59 ms** at p50 / p95 / p99. Neither target holds consistently across runs.

The next table includes every scrolling response in each set, even on an occlusion. It counts interruptions and misses over all five trials per set. The repeat used a clean build with terminal mailbox closure. The final build also spaces retries for a discarded static frame and rejects errors from dismissed sessions. Both changes leave the normal immediate submission path intact.

| Set | Interrupted of 5 | Missed of 5,005 | Scrolling median ms | p95 | p99 | Encode median | p95 | F10 → F11 median | p95 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Initial | 0 | 0 | 21.06 | 32.15 | 41.43 | 5.83 | 10.39 | 3.21 | 10.85 |
| Repeat | 1 | 0 | 24.04 | 38.48 | 45.09 | 5.89 | 12.52 | 5.11 | 16.55 |
| Final | 1 | 1 | 20.90 | 32.32 | 43.65 | 5.82 | 6.02 | 4.25 | 12.54 |

The comparison uses 1920 × 1080 continuous synthetic scrolling at 60 Hz, 420v, H.264 RealTime at a 15 Mb/s ceiling, a mock input injector, authenticated loopback QUIC and a 480 × 270 pt Mac Metal surface. The lab waits for the exact previous decoded marker and then waits 3–15 ms before the next input in both versions. It follows each I1 to the first matching drawable presentation time. A command submission, GPU completion or unrelated later frame cannot collect credit. These results omit live desktop capture, Wi-Fi, a phone and optical response.

| Workload | Matched | Median ms | p95 | p99 | Unique fps | Missed | Gaps ≥100 ms | Tail ms | Cold discards | Hidden |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Initial · Scrolling A | 1,001/1,001 | 21.30 | 31.34 | 38.76 | 60.06 | 0 | 0 | 0.00 | 2 | 0 |
| Initial · CADisplayLink control | 1,001/1,001 | 45.02 | 52.92 | 53.36 | 59.52 | 0 | 0 | 0.00 | 1 | 0 |
| Initial · Scrolling B | 1,001/1,001 | 20.45 | 31.27 | 41.70 | 60.05 | 0 | 0 | 0.00 | 2 | 0 |
| Initial · Update on input | 1,001/1,001 | 12.63 | 21.43 | 30.39 | 50.86 | 0 | 0 | 0.00 | 1 | 0 |
| Initial · Scrolling C | 1,001/1,001 | 21.52 | 34.36 | 41.74 | 60.06 | 0 | 0 | 0.00 | 2 | 0 |
| Repeat · Scrolling A | 1,001/1,001 | 28.62 | 42.10 | 49.04 | 60.00 | 0 | 0 | 0.00 | 2 | 1 |
| Repeat · CADisplayLink control | 1,001/1,001 | 49.63 | 57.87 | 69.15 | 58.49 | 0 | 0 | 0.00 | 1 | 0 |
| Repeat · Scrolling B | 1,001/1,001 | 23.54 | 36.74 | 43.14 | 60.02 | 0 | 0 | 0.00 | 2 | 0 |
| Repeat · Update on input | 1,001/1,001 | 13.44 | 24.20 | 33.52 | 50.65 | 0 | 0 | 0.00 | 2 | 0 |
| Repeat · Scrolling C | 1,001/1,001 | 21.26 | 30.89 | 36.69 | 60.05 | 0 | 0 | 0.00 | 2 | 0 |
| Final · Scrolling A | 1,001/1,001 | 20.47 | 32.71 | 40.33 | 60.04 | 0 | 0 | 0.00 | 1 | 0 |
| Final · CADisplayLink control | 1,001/1,001 | 46.75 | 57.33 | 58.33 | 59.51 | 0 | 0 | 0.00 | 1 | 0 |
| Final · Scrolling B | 1,000/1,001 | 20.77 | 33.34 | 46.74 | 59.99 | 1 | 0 | 0.00 | 1 | 2 |
| Final · Update on input | 1,001/1,001 | 13.59 | 26.41 | 33.31 | 50.45 | 0 | 0 | 0.00 | 1 | 0 |
| Final · Scrolling C | 1,001/1,001 | 21.64 | 31.07 | 38.64 | 60.07 | 0 | 0 | 0.00 | 2 | 0 |

Across 15 trials, 15,014 of 15,015 inputs reached F11. 2 of 15 trials failed the interruption check. Repeat Scrolling A recorded 34.09 ms hidden during 1 Space change and missed 0 of 1,001 markers. Final Scrolling B recorded 75.55 ms hidden during 2 Space changes and missed 1 of 1,001 markers.

Metal discarded 23 drawables submitted before their trial’s first input. Of those callbacks, 2 arrived after I1. Each zero-time callback remains a category 2 error and never becomes F11. No input-bearing submission was discarded by Metal. A skipped mailbox frame is counted separately. No GPU admission was refused. The paced controls recorded 2 watchdog wake-ups in total.

### Space changes during the full trials

The verifier rejects the entire run on any occlusion. On return, the renderer selected the latest decoded frame in all three cases. In the 41.55 ms interval, marker 355 reached F9 on frame 596 while the panel was hidden. Frame 597 already carried 356 by the time it returned. Returning to 596 would have displayed stale input. The lost response is absent from the percentiles and remains in the miss count.

| Trial | Hidden ms | F9 while hidden | Marker missed | Newest F9 | First F10 | Resume F10 ms | Resume F11 ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| repeat-a | 34.09 | 306, 307 | — | 307 | 307 | 0.284 | 26.115 |
| final-b | 41.55 | 596, 597 | 355 | 597 | 597 | 0.334 | 21.838 |
| final-b | 34.00 | 1013, 1014 | — | 1014 | 1014 | 0.221 | 26.287 |

### Matched stages in milliseconds

Each row follows the same complete response paths in its column, using one host clock. The first columns show the original trial and the next three use 6,005 matched events across the six scrolling attempts on the final renderer. All post-endurance responses are included. The last two columns give the lowest observed value and the first percentile under the new settings. They describe this machine and workload. An absolute platform limit cannot be inferred from a finite sample.

| Interval | Operation | Before p50 | p95 | p99 | After p50 | p95 | p99 | After min | After p01 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| I1 → I2 | Prepare input | 0.007 | 0.016 | 0.024 | 0.006 | 0.021 | 0.048 | 0.0025 | 0.0035 |
| I2 → I3 | QUIC input | 0.142 | 0.314 | 0.899 | 0.122 | 0.444 | 1.040 | 0.0547 | 0.0691 |
| I3 → I4 | Validate and apply to mock | 0.007 | 0.010 | 0.012 | 0.006 | 0.018 | 0.024 | 0.0027 | 0.0037 |
| I4 → F1 | Next 60 Hz source sample | 8.789 | 15.789 | 16.431 | 7.951 | 15.832 | 17.121 | 0.0112 | 0.2251 |
| F1 → F2 | Generate NV12 frame | 0.086 | 0.109 | 0.127 | 0.081 | 0.322 | 0.542 | 0.0611 | 0.0665 |
| F2 → F3 | Hand off to encoder | 0.009 | 0.012 | 0.016 | 0.008 | 0.022 | 0.034 | 0.0038 | 0.0058 |
| F3 → F4 | Hardware H.264 encode | 5.837 | 6.024 | 6.449 | 5.831 | 12.109 | 13.350 | 5.2923 | 5.4352 |
| F4 → F5 | Prepare access unit | 0.006 | 0.010 | 0.013 | 0.005 | 0.018 | 0.033 | 0.0019 | 0.0027 |
| F5 → F7 | QUIC video, end to end | 0.165 | 0.213 | 0.277 | 0.150 | 0.440 | 0.740 | 0.0608 | 0.0841 |
| F5 → F6 | Sender completion¹ | 0.086 | 0.115 | 0.179 | 0.073 | 0.245 | 0.393 | 0.0301 | 0.0350 |
| F6 → F7 | Signed receive remainder¹ | 0.079 | 0.107 | 0.151 | 0.076 | 0.176 | 0.300 | 0.0295 | 0.0444 |
| F7 → F8 | Unpack | 0.004 | 0.007 | 0.009 | 0.004 | 0.012 | 0.017 | 0.0016 | 0.0021 |
| F8 → F9 | Hardware decode | 0.926 | 1.120 | 1.804 | 0.911 | 1.950 | 2.794 | 0.6537 | 0.7065 |
| F9 → F10 | Select, acquire, submit | 0.078 | 0.097 | 0.110 | 0.064 | 0.236 | 0.345 | 0.0343 | 0.0403 |
| F10 → F11 | Drawable reported visible | 23.506 | 24.256 | 24.580 | 3.513 | 12.293 | 22.953 | 1.8198 | 2.0462 |
| F10 → GPU | Submission to GPU finish² | — | — | — | 0.411 | 0.748 | 0.924 | 0.1123 | 0.1268 |
| GPU → F11 | GPU finish to display² | — | — | — | 3.116 | 11.892 | 22.576 | 1.4291 | 1.6456 |
| I1 → F9 | Input to decode | 16.105 | 23.082 | 23.893 | 16.041 | 24.730 | 30.448 | 6.6972 | 7.2852 |
| I1 → F10 | Input to submission | 16.182 | 23.170 | 23.972 | 16.116 | 24.872 | 30.802 | 6.7673 | 7.3512 |
| I1 → F11 | **Input to reported display** | 39.267 | 46.821 | 47.980 | 21.137 | 34.866 | 43.953 | 9.1728 | 10.1859 |

¹ F5 → F6 measures the sender’s content-processed callback. F6 can occur after reception, so the F6 → F7 difference is signed. F5 → F7 already covers both. Only this whole interval is included in the path sum. ² GPU end time splits F10 → F11. It was unavailable in the historical traces. The path means reconcile exactly before rounding. Percentiles cannot be added.

### What still costs time

Of 959 responses over 28 ms, 168 were already late at submission and 190 by GPU completion. The other 769 crossed the deadline between GPU completion and F11. The observed GPU-finish endpoint was 16.48 ms median and 25.44 ms p95. It sets a lower bound if only the final display wait can change. The waiting time after GPU completion includes compositor scheduling and display timing. These clocks cannot resolve panel scanout or the precise reason for an individual missed refresh.

| Per-event subtraction, other intervals held fixed | Median ms | p95 | p99 |
| --- | --- | --- | --- |
| Remove GPU finish → display | 16.48 | 25.44 | 31.56 |
| Remove the source phase | 11.14 | 24.90 | 31.71 |
| Remove encode | 14.89 | 26.07 | 35.68 |
| Remove both QUIC intervals | 20.75 | 34.24 | 43.41 |

These four calculations subtract a measured interval separately from every response and recompute the percentiles. They estimate sensitivity to each interval. The original recordings supply all timings. Even free transport would miss the p95 goal. The motion workload has one 16.67 ms source timer. Its sample time and marker are captured under one lock. The generator now copies the fixed header and the two wrapped body spans directly into the pooled NV12 buffer when strides allow. The live capture hands its original CVPixelBuffer to the encoder. There is no extra capture timer or full-frame staging image.

The separate change-driven test coalesces changes on one timer with a 60 Hz ceiling. It reached 12.63/21.43 ms median/p95 at 50.86 fps. This models an otherwise idle desktop. It cannot replace the 60 Hz motion comparison.

### Renderer and encoder controls

The selected Mac path draws immediately on a serial queue using two drawables, with transaction presentation disabled. **VSync** is off initially. Turn it on if you see tearing. The iPhone keeps platform synchronization and three drawables. Its separate physical results include an active ProMotion refresh request. The comparison controls use the same decoded frames, shader and Metal timestamps. Short probes are sensitive to display phase and machine load.

| Window probe | Events | I1 → F11 p50 | p95 | F9 → F10 p50 | F10 → F11 p50 | Status |
| --- | --- | --- | --- | --- | --- | --- |
| 3 drawables, sync | 201 | 38.86 | 45.24 | 0.174 | 21.03 | HW confirmed |
| 2 drawables, sync | 201 | 39.91 | 50.35 | 0.236 | 18.77 | HW confirmed |
| 2 drawables, sync off | 201 | 26.23 | 37.26 | 0.198 | 4.38 | HW confirmed |
| 3 drawables, sync off | 201 | 34.42 | 47.78 | 0.217 | 15.19 | HW confirmed |
| CAMetalDisplayLink, 2, sync | 251 | 64.84 | 71.46 | 6.718 | 41.58 | HW confirmed |
| CAMetalDisplayLink, 2, sync off | 251 | 46.49 | 54.40 | 6.482 | 24.94 | HW confirmed |
| Immediate control for Metal link | 251 | 26.23 | 43.97 | 0.092 | 4.91 | HW confirmed |
| Immediate with maximum refresh hint | 301 | 29.97 | 41.97 | 0.280 | 7.30 | HW confirmed |
| Adjacent no-hint control | 301 | 28.35 | 40.17 | 0.272 | 6.49 | HW confirmed |
| Encoder speed priority | 1001 | 27.01 | 40.09 | 0.149 | 9.55 | HW confirmed |

All 7 uninterrupted scrolling trials confirmed two drawables, sync off and no transaction wait. The longest of their p95 drawable acquisition times was 0.056 ms. The optional maximum-rate diagnostic averaged 121.0 callbacks/s. The measured control and CAMetalDisplayLink at one frame of requested latency gave no reason to make a display tick a prerequisite for presenting a decoded frame.

The selected sessions reported **UsingHardwareAcceleratedVideoEncoder = true**, hardware decode, **RealTime = true**, **AllowFrameReordering = false** and **MaxFrameDelayCount = 0**. The readback is from the same live session after the serial worker drains. The hardware requirement is set at session creation. The 12 ms callback fallback called CompleteFrames 11, 12, 23, 20, 12, 11, 11 times in the eligible scrolling trials in table order. Each encoder accepts a single in-flight sample. It can deliver before the next submission, so a pending look-ahead frame is unnecessary.

| H.264 probe | Low-latency RC | Speed set status | Delay set status | Delay readback | Encode p50 | p95 | p99 | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| base | No | — | — | 0 | 6.330 | 12.707 | 13.502 | HW confirmed |
| delay | No | — | -12900 | 0 | 6.320 | 12.820 | 13.926 | HW confirmed |
| ll | Yes | — | — | — | 6.208 | 7.287 | 7.652 | HW unconfirmed |
| ll-delay | Yes | — | -12900 | — | 6.827 | 7.714 | 9.741 | HW unconfirmed |
| speed | No | 0 | — | 0 | 6.367 | 12.108 | 13.548 | HW confirmed |
| all | Yes | -12900 | -12900 | — | 6.539 | 7.545 | 7.949 | HW unconfirmed |

Status 0 means accepted, −12900 means the setter was unsupported, and — means unrequested or unavailable. A readback of zero is distinct from a successful write. The ordinary encoder already reported zero maximum frame delay. Sessions created with low-latency rate control did not return the direct hardware flag here. Those probes remain diagnostic. Speed priority gave no repeatable overall win. The default stays H.264 RealTime without optional hints.

**Transport.** The measured input and video median transit intervals were 0.123 and 0.151 ms. Both include framing and dispatch. The UDP-based QUIC stream has no TCP Nagle switch. It can still experience pacing and ordered delivery stalls. The app schedules the first waiting packet immediately, reads from one byte up to 64 KiB per callback and uses 8 MiB initial stream and connection windows. Its largest encoded unit was 549,502 bytes and peak unacknowledged depth was 3. Loopback supplied no evidence of a systematic multi-millisecond batching delay. The reliable transport and input ordering stay intact.

### Does forcing encoder completion help?

An isolated copy of the lab compared seven settings, then reversed their order. Each run followed 251 inputs to decode with the same 60 Hz source. The encoder columns include every encoded frame, even frames without a new input. All seven configurations required H.264 hardware. These exploratory runs are separate from the full presentation trials.

| Change | Encode median A | p95 A | Encode median B | p95 B | I1 → F9 p95 A | p95 B |
| --- | --- | --- | --- | --- | --- | --- |
| Standard | 5.69 | 6.15 | 5.66 | 12.07 | 23.01 | 26.71 |
| Call CompleteFrames on every encode | 5.68 | 6.16 | 5.79 | 6.54 | 22.96 | 23.92 |
| 60 fps maximum hint | 5.70 | 6.16 | 9.48 | 12.58 | 23.27 | 29.73 |
| 120 fps maximum hint | 5.71 | 6.18 | 8.40 | 13.06 | 22.96 | 31.04 |
| Suggest zero look-ahead | 11.50 | 11.94 | 13.78 | 16.99 | 29.38 | 37.33 |
| Timer precision request | 5.68 | 6.18 | 10.29 | 13.10 | 23.26 | 30.24 |
| 120 hint, drain and timer request | 5.68 | 6.12 | 8.51 | 13.00 | 24.25 | 29.85 |

The maximum real-time frame rate hint set either 60 or 120. Both retained 60 as the expected rate and actual source cadence. The zero look-ahead suggestion was accepted but had higher median encode latency in both passes. The timer precision request used a process activity that allowed normal idle sleep. No system setting changed.

Four additional 501-event window runs compared the usual 12 ms fallback with calling CompleteFrames immediately after every submission. In order, they yielded the following milliseconds.

| Mode | Encode median | p95 | I1 → F9 p95 | I1 → F11 median | p95 | p99 |
| --- | --- | --- | --- | --- | --- | --- |
| Standard | 10.49 | 13.09 | 31.38 | 29.95 | 46.38 | 53.11 |
| Drain | 5.89 | 12.27 | 26.67 | 23.35 | 36.45 | 43.49 |
| Drain | 5.79 | 6.05 | 22.84 | 20.94 | 33.51 | 43.26 |
| Standard | 5.79 | 6.02 | 22.68 | 20.29 | 31.82 | 38.92 |

The last standard run beat both drain runs. The first standard run trailed both. This variation gives no consistent reason to force a drain or adopt extra power or rate hints in the apps.

### H.264 coding and reference frames

A second isolated copy of the lab varied H.264 entropy coding and the reference count before encoder preparation. Each row followed 251 inputs through hardware encode, authenticated loopback, hardware-required decode and marker recovery. The second pass reversed the first. A status of 0 means accepted. A dash means the setting was left alone. This encoder returned −12900 on every request for one reference frame. It identified CABAC as the default and returned CAVLC when requested.

| Pass | Request | Entropy status | Reference status | Readback | Encode median | p95 | I1 → F9 median | p95 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | Default | — | — | CABAC | 5.655 | 6.063 | 14.46 | 23.57 |
| 1 | CAVLC | 0 | — | CAVLC | 5.240 | 5.342 | 14.17 | 23.94 |
| 1 | One reference | — | -12900 | CABAC | 5.655 | 6.075 | 14.68 | 22.59 |
| 1 | Both | 0 | -12900 | CAVLC | 5.214 | 5.316 | 13.86 | 22.80 |
| 2 | Both | 0 | -12900 | CAVLC | 5.222 | 5.309 | 14.64 | 22.88 |
| 2 | One reference | — | -12900 | CABAC | 5.641 | 6.083 | 15.48 | 26.34 |
| 2 | CAVLC | 0 | — | CAVLC | 5.242 | 5.329 | 14.91 | 22.93 |
| 2 | Default | — | — | CABAC | 5.698 | 6.080 | 14.84 | 23.27 |

CAVLC reduced the median encoding time in both headless passes. The next four on-screen runs kept the original 60 Hz source, 15 Mb/s ceiling, 1,001 events, two drawables and immediate presentation. They are separate from the main comparison.

| Order | Readback | Encode median | p95 | F10 → F11 median | I1 → F11 median | p95 | p99 | Missed | Interrupted |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | CABAC | 5.81 | 5.99 | 4.65 | 20.64 | 32.97 | 39.47 | 0 | No |
| 2 | CAVLC | 5.23 | 5.35 | 5.43 | 22.13 | 39.54 | 45.46 | 0 | Yes |
| 3 | CAVLC | 5.21 | 5.29 | 3.43 | 20.46 | 29.99 | 33.63 | 0 | No |
| 4 | CABAC | 5.80 | 5.98 | 4.58 | 21.38 | 31.87 | 41.36 | 0 | No |

Run 2 logged a 40.94 ms Space-change occlusion. The first F10 on return used frame 404 against newest frame 404 and arrived after 0.575 ms. Its failure status remains separate from the other runs.

For quality, each condition used 30 warm-up and 180 measured frames on the reliable 1080p60 Metal path. Compare the actual payload rates at each requested level. Higher PSNR and SSIM and lower text-edge error are preferable. These draws were offscreen.

| Mb/s | CABAC rate | CAVLC rate | CABAC dB | CAVLC dB | CABAC SSIM | CAVLC SSIM | CABAC edge | CAVLC edge |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 6 | 3.22 | 3.76 | 51.16 | 50.36 | 0.99957 | 0.99948 | 1.180 | 1.302 |
| 10 | 3.53 | 3.89 | 53.58 | 52.92 | 0.99976 | 0.99971 | 0.876 | 0.953 |
| 15 | 3.98 | 4.63 | 55.03 | 55.01 | 0.99984 | 0.99984 | 0.742 | 0.744 |
| 20 | 4.90 | 5.67 | 56.63 | 56.63 | 0.99988 | 0.99989 | 0.589 | 0.589 |
| 30 | 6.96 | 8.18 | 59.30 | 58.96 | 0.99993 | 0.99993 | 0.380 | 0.404 |

Keep the hardware default. At the 15 Mb/s setting, CAVLC used 16.18% more payload (4.63 versus 3.98 Mb/s) for nearly identical luma quality. The lower-rate samples lost quality. The two visible CAVLC p95 measurements straddled the controls and both exceeded 28 ms. No entropy or reference-count override ships in the apps.

### Full media matrix on the rebuilt lab

The current lab repeated all 100 cases, with 3,000 warm-up and 18,000 measured source frames. Each profile ran at 6, 10, 15, 20 and 30 Mb/s with both renderers and both delivery policies. Metal used an offscreen texture. AVFoundation used immediate enqueue. F10 marks submission and these cells have no F11. The separate scrolling runs above measure actual drawable presentation.

| Renderer | Delivery | Cases | Submitted | Source | Submitted fps range | Expired | Recovered |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Metal | reliable | 25 | 4500 | 4500 | 57.16–60.00 | 0 | 0 |
| AVFoundation | reliable | 25 | 4500 | 4500 | 57.68–60.00 | 0 | 0 |
| Metal | deadline | 25 | 4350 | 4500 | 55.39–58.00 | 75 | 75 |
| AVFoundation | deadline | 25 | 4350 | 4500 | 55.76–58.00 | 75 | 75 |

All 100 decoder sessions reported hardware. 60 encoders confirmed hardware and 40 returned no hardware readback. Every encoder was created with the hardware requirement. E1 and E3 use RealTime H.264 and HEVC, respectively. E2 and E4 request low-latency rate control for those codecs. E5 converts to BGRA before H.264 RealTime. Both policies include three intentional 24 ms holds per case. Reliable delivery sends the delayed unit. The 20 ms deadline drops it, skips the dependent frame and requests a fresh IDR. The apps use reliable delivery.

The paired cells below use 15 Mb/s, reliable delivery and Metal. Values are F1 → F10 in milliseconds followed by the new quality samples. Each cell ran once on each build. Hardware scheduling and machine load can affect the differences.

| Profile | Before median | p95 | p99 | Rebuilt median | p95 | p99 | PSNR dB | SSIM | Edge error | Encoder HW |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| E1 | 6.76 | 7.76 | 35.69 | 6.41 | 7.15 | 35.62 | 55.03 | 0.99984 | 0.742 | true |
| E2 | 6.84 | 7.24 | 35.50 | 9.81 | 11.18 | 38.49 | 52.47 | 0.99966 | 0.992 | unknown |
| E3 | 7.28 | 7.80 | 36.14 | 9.73 | 16.45 | 36.91 | 57.16 | 0.99990 | 0.549 | true |
| E4 | 6.75 | 7.08 | 35.90 | 9.41 | 11.36 | 37.34 | 52.27 | 0.99973 | 1.039 | unknown |
| E5 | 8.28 | 9.08 | 37.13 | 12.84 | 20.32 | 40.95 | 51.68 | 0.99970 | 3.296 | true |

The [new quality and delivery CSV](Benchmarks/quality-audit.csv) and [new timing CSV](Benchmarks/stages-audit.csv) contain one row per case and one row per stage, respectively. The releaseMatrix array in the [audit measurements](Benchmarks/optimization.json) holds all original counters from this run. The earlier matrix and its CSVs are preserved below.

### Interrupted trials and recovery

The original paced trial kept decoding through frame 1827 at 30549.67 ms, but its last submission was frame 1682 at 28131.93 ms. Its last valid F11 was frame 1681. The next drawable returned a zero presentation time 900.66 ms after submission. This left 2410.10 ms of decoded output without presentation and 80 unmatched markers. The stall is localized downstream of decode. That recording lacked visibility and drawable-wait instrumentation, so the initiating cause cannot be reconstructed uniquely.

Both later interrupted traces recorded AppKit occlusion, including a comparable 898 ms invalid drawable callback. One lost 265 markers, the other 70. A covered surface can legitimately stop displaying. The old renderer also took a frame out of the mailbox **before** a blocking nextDrawable() call on the main thread. The controlled hold below reproduced that separate failure and measured exactly how stale its first submission was. There is no evidence of a texture-cache lifetime failure.

| Renderer | Intervention | Held ms | Decoded | Submitted | Main gap ms | Frames behind | Resume F10 ms | Resume F11 ms |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Original | pressure | 241.02 | 15 | 0 | 241.52 | 14 | 0.10 | 21.07 |
| Original | cover | 1263.08 | 76 | 0 | 12.81 | 0 | 25.13 | 82.71 |
| First fix | pressure | 241.82 | 15 | 0 | 9.92 | 0 | 0.29 | 26.14 |
| First fix | cover | 1271.36 | 76 | 6 | 15.90 | 0 | 34.22 | 91.09 |
| Animation disabled | pressure | 241.01 | 15 | 0 | 9.03 | 0 | 0.08 | 22.80 |
| Animation disabled | cover | 1253.05 | 75 | 0 | 26.11 | 0 | 28.32 | 85.89 |
| Rebuilt panel | pressure | 241.01 | 15 | 0 | 13.55 | 0 | 0.18 | 19.05 |
| Rebuilt panel | cover | 1255.18 | 75 | 0 | 9.85 | 0 | 34.05 | 91.62 |
| Final build | pressure | 242.01 | 14 | 0 | 13.56 | 0 | 0.14 | 23.85 |
| Final build | cover | 1254.17 | 75 | 0 | 23.94 | 0 | 29.89 | 87.46 |

Pressure holds two of three drawables for about 240 ms. Cover orders out only the synthetic window for 1.25 s. The main-queue probe fires every 8 ms. Frames behind compares the first post-release F10 with the newest F9 at that instant. The two recovery columns measure from release to that submission and the first reported presentation of that or a newer frame. The first revised covered run continued submitting briefly until AppKit delivered its visibility change. These deliberately interrupted experiments are never latency samples.

The Metal worker acquires the drawable while keeping the single waiting frame replaceable. It takes the newest frame only after acquisition, rechecks visibility and consumer identity, and checks for work again when disarming. Nil drawable and busy-GPU paths use bounded backoff. Only the latest unshown frame is retried. The final build spaces the two possible retries by 8 and 17 ms. A newer decoded frame bypasses the delay. A retried frame is attributed to the last F10 before its first valid F11 and the corresponding GPU timestamp. A missing display-link callback has a 36 ms fallback. Geometry changes invalidate the old subscriber. Stop closes the mailbox against late decodes. CVMetalTexture wrappers and their source pixel buffer live until GPU completion.

Before the final window configuration, 7 of 40 development probes were interrupted. The rejected probes were enc-ll-delay (4 missed), enc-speed (6 missed), final-a (32 missed), final-paced (69 missed), m2change (54 missed), m3async (34 missed), m3paced (60 missed). Their visibility records and metrics remain in [the audit data](Benchmarks/optimization.json). A later control sweep recorded 0 interruptions in 12 probes. The final test uses a nonactivating floating panel at the lower left that can follow application sets and Spaces. It never exempts a hidden interval. All five initial trials reported zero occlusions. The rebuilt and final sets each failed the visibility check once. All three brief hidden intervals were followed by fresh submissions. No run in these three sequences showed a gap ≥100 ms. The actual viewer still pauses when hidden. No test guarantees that a future window will stay visible.

### Repeat impairment and media checks

All 20 short matrix cells ran with the rebuilt pipeline. Reliable cells submitted 60 of 60 source frames. Every deliberately expired unit in the deadline controls recovered. The ten 600-second virtual scenarios ran twice each. Both 1,200-frame hardware loopbacks with modeled loss decoded the final frame. Their queue accounting is included in the audit data. The longer original comparison and fault-model details appear below.

| Protection | Source | Decoded | Superseded | Skipped | Expired | IDR repairs | Peak queued | Last ID |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| IDR only | 1200 | 502 | 436 | 152 | 110 | 41 | 3 | 1200 |
| All units | 1200 | 691 | 446 | 2 | 61 | 1 | 3 | 1200 |

### Post-change endurance

| Run | Seconds | Offscreen renders | fps | Peak pending | Errors | Gaps ≥100 ms | Max gap ms | RSS MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 600.0 | 36,000 | 59.998 | 3 | 0 | 0 | 49.49 | 48.7–53.0 |
| 2 | 600.0 | 35,992 | 59.985 | 3 | 0 | 0 | 52.64 | 52.6–57.3 |

Each run used real-time 1080p60 generation, hardware encode and decode, authenticated loopback and a completed **offscreen** Metal draw. Queue depth and RSS are sampled every 30 s. Per-frame gap accounting is continuous. Offscreen endurance supplies no F11 or optical timing.

### Three consecutive trials after the second endurance run

The same lab binary ran three consecutive 1,001-event scrolling trials, without a change-only or paced control between them. This follow-up is separate from the three five-run sequences above. Every attempt is included.

| Run | Matched | Missed | Occlusions | Drawable timeouts | Gaps ≥100 ms | Interrupted | Median ms | p95 ms | p99 ms |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| A | 1001 | 0 | 0 | 0 | 0 | No | 26.86 | 41.40 | 48.30 |
| B | 1001 | 0 | 0 | 0 | 0 | No | 19.07 | 28.18 | 33.06 |
| C | 1001 | 0 | 0 | 0 | 0 | No | 19.17 | 28.79 | 33.23 |

**0/3 interrupted** and 3,003/3,003 complete paths. Pooled median / p95 / p99 were **21.33 / 36.44 / 44.06 ms**. The strict sequence failed. The pooled times describe matched responses only.

The extra check rejects a zero-time drawable submitted after the first I1. In trial A, frame 3 was decoded 6.562 ms before I1, submitted 0.323 ms after I1 and discarded 0.637 ms after I1. It carried no input marker. The first event reached F11 on frame 7. The runner returned failure and retained the raw trace. This is a startup ordering issue distinct from a visibility interruption.

### First picture before mock control

A separate lab option waits up to two seconds for a real F11 before granting mock control. A timeout fails the run. The worker checks for the first callback before the timed sequence. No polling occurs in the renderer. All startup callbacks remain in the trace. The original test still starts on the grant without a presentation barrier. This diagnostic uses the same three scrolling runs interleaved with paced and change-driven controls. It is excluded from all cold-start summaries.

| Run | First F1 → F11 ms | F11 → first I1 ms | Cold discards | Missed | Interrupted | Median ms | p95 | p99 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Scrolling A | 126.03 | 0.49 | 2 | 0 | No | 29.47 | 42.64 | 53.07 |
| CADisplayLink | 117.73 | 1.55 | 1 | 4 | No | 57.37 | 66.58 | 72.06 |
| Scrolling B | 105.32 | 1.42 | 2 | 0 | No | 29.29 | 41.43 | 47.76 |
| Update on input | 102.55 | 1.62 | 1 | 0 | No | 20.80 | 35.83 | 42.44 |
| Scrolling C | 108.85 | 1.58 | 2 | 0 | No | 29.64 | 41.39 | 50.06 |

**0/5 interrupted**, 4 missing out of 5,005. The strict presentation check failed. Across the three scrolling trials, 3,003 matched responses measured **29.47 / 41.91 / 50.72 ms** at median / p95 / p99. Measuring after a visible frame separates startup from interactive use. It does not remove the first-picture delay.

Scrolling A also failed the GPU check. Both in-flight slots were occupied when frame 6 arrived. The pump returned that frame to the mailbox twice, 34.84 and 26.16 ms before the first I1. A newer decoded frame superseded it. This is recorded backpressure with no missing scrolling input or drawable timeout.

For the missing markers below, F9 had decoded the expected marker but the next F10 used a newer one that later reached F11. Both time differences start at the skipped marker’s last F9. The paced control waits for a display tick and samples only the latest available frame. The code retains no stale queue to replay these responses.

| Run | Marker | Frame | Replacement marker | Next submitted frame | Next F9 ms | Next F10 ms |
| --- | --- | --- | --- | --- | --- | --- |
| CADisplayLink | 26 | 52 | 27 | 53 | 15.244 | 16.100 |
| CADisplayLink | 30 | 58 | 31 | 59 | 15.584 | 16.842 |
| CADisplayLink | 845 | 1656 | 846 | 1657 | 14.535 | 15.256 |
| CADisplayLink | 936 | 1840 | 937 | 1841 | 13.581 | 13.921 |

The following intervals explain differences between the two scrolling populations. The startup wait ends before I1. The sets ran at different times. This comparison cannot attribute a change in the later stages to that wait.

| Stage | Original start p50 | p95 | After picture p50 | p95 |
| --- | --- | --- | --- | --- |
| I4-F1 | 7.95 | 15.83 | 8.49 | 15.76 |
| F3-F4 | 5.83 | 12.11 | 11.26 | 13.13 |
| F5-F7 | 0.15 | 0.44 | 0.49 | 0.76 |
| F8-F9 | 0.91 | 1.95 | 2.12 | 2.68 |
| I1-F10 | 16.12 | 24.87 | 23.00 | 31.56 |
| F10-F11 | 3.51 | 12.29 | 5.75 | 14.01 |
| I1-F11 | 21.14 | 34.87 | 29.47 | 41.91 |

### Repeat the checks

Run from the repository root with the built-in display awake. Use a fresh output directory for each trial set. Raw traces stay local. The runner preserves a failed attempt and returns an error for interruptions. Keep the test window visible and avoid switching Spaces. The visible, scrolling and ready suites each write a qualification.json summary. Add `--check-goals` to make a missed 22/28 ms target return failure independently of the visibility check.

~~~sh
python3 Scripts/build-local.py NearviewLab
python3 Scripts/latency.py visible .build/repeat/visible
python3 Scripts/latency.py scrolling .build/repeat/scrolling
python3 Scripts/latency.py ready .build/repeat/ready
python3 Scripts/latency.py recovery .build/repeat/recovery
python3 Scripts/latency.py layers .build/repeat/layers
python3 Scripts/latency.py encoder .build/repeat/encoder
python3 Scripts/analyze.py .build/repeat/visible/a/.build/presentation.jsonl
python3 Scripts/verify-report.py
~~~

The [timing data](Benchmarks/optimization.json) preserve the trial sequences, the per-stage aggregates, discarded and interrupted trials, controls, and 30 s endurance checkpoints. The offline verifier compares the saved reference and rebuilds the report. On the original machine, `python3 Scripts/verify-report.py --local-traces` independently joins the seven primary traces, recomputes all displayed percentiles and verifies the new matrix against the original local data. [The aggregation script](Scripts/optimization.py) additionally needs the original local traces and audit directory to recompute the pooled percentiles. The raw traces are intentionally ignored by Git.

## Original matrix and reference trials

The 100 matrix cells contain 18,000 measured source frames. Reliable delivery submitted 60.00 unique frames/s. With the same holds and a 20 ms deadline, the recovery policy submitted 56.58–58.00 frames/s. It recovered 150 of 150 expired access units through fresh IDRs. These rates measure submission to the renderer.

The isolated mock-input run decoded 101 distinct event markers with 0 unmatched. The median from I1 to F9 was **19.10 ms**. A 50 ms physical target remains untested.

## What to try first

Keep E1 at 15 Mb/s as the live baseline. In the matched 15 Mb/s Metal cells, E4 had the lowest F1–F10 p95 at 7.08 ms and E3 the lowest edge error at 0.55 levels. With one short run per cell, small rank differences do not justify a default change. This content used 3.98 Mb/s for E1. A busier desktop may use the full target.

BGRA added 1.52 ms to median F1–F10 in that comparison. Edge error was 3.30 versus 0.74 levels for 420v. E5 includes a synthetic Core Image conversion and does not isolate live ScreenCaptureKit conversion cost.

For the deadline cells, the median of per-cell median repair intervals was 48.24 ms, from the beginning of the imposed hold to the repaired IDR acknowledgment. This policy trades continuity for freshness and is experimental. The interactive apps use the reliable transport.

| 15 Mb/s, Metal | Payload Mb/s | F1–10 median ms | p95 ms | PSNR dB | SSIM | Edge error | Encoder HW |
|---|---|---|---|---|---|---|---|
| E1 | 3.98 | 6.76 | 7.76 | 55.03 | 0.99984 | 0.74 | true |
| E2 | 3.32 | 6.84 | 7.24 | 52.47 | 0.99966 | 0.99 | unknown |
| E3 | 3.57 | 7.28 | 7.80 | 57.16 | 0.99990 | 0.55 | true |
| E4 | 3.09 | 6.75 | 7.08 | 52.27 | 0.99973 | 1.04 | unknown |
| E5 | 4.14 | 8.28 | 9.08 | 51.68 | 0.99970 | 3.30 | true |

## Input and presentation

The interactive fixture uses the actual publisher, receiver and input lease with a mock injector. A synthetic source changes a coded event marker and flips a center patch. The analyzer joins each I1 to the first F9 or F11 carrying that exact event ID. All endpoints use one Mac clock. Decode and drawable presentation omit physical switch travel, input hardware and optical response.

The separate 480 × 270 Mac window used the Metal path on a 1080p source. Metal reported 1614 presentations and 60.06 distinct frames/s. Of 1001 initial markers, 0 had no matching presentation. No missing event is silently assigned to a later marker. The longest gap above the 100 ms threshold was 0.00 ms.

| Submission | Input events | F10 | F11 | Unmatched inputs | Trailing ms | F9–10 median ms | I1–11 median ms | p95 ms | p99 ms |
|---|---|---|---|---|---|---|---|---|---|
| Display link | 1001 | 1613 | 1612 | 0 | 0.00 | 3.971 | 41.93 | 51.56 | 52.44 |
| Fresh frame | 1001 | 1615 | 1614 | 0 | 0.00 | 0.077 | 39.27 | 46.82 | 47.98 |

The Metal path submits the newest decoded frame as soon as a main-thread wake-up can run. The comparison waited for a display link. The observed median I1–F11 difference (display link minus immediate) was 2.67 ms. The renderer uses the same synchronized drawable presentation in both runs. These are sequential trials. F10 without F11 includes superseded or unreported drawable presentations. Such frames are excluded from presentation timing. All event misses remain counted. Both trials give the last marker 125 ms to reach the display before shutdown. The input schedule waits for each decoded marker plus a deterministic 3–15 ms interval. This is a conditional latency distribution for synthetic interaction, not a raw human input rate.

| Interval | Count | Median ms | p95 ms | p99 ms | Max ms |
|---|---|---|---|---|---|
| I1 → F9 · decode-only run | 101 | 19.103 | 24.634 | 27.486 | 37.368 |
| I1 → F9 · window run | 1001 | 16.105 | 23.082 | 23.893 | 38.431 |
| I1 → F11 · window run | 1001 | 39.267 | 46.821 | 47.980 | 63.496 |
| F1-F2 | 1618 | 0.087 | 0.109 | 0.127 | 0.439 |
| F10-F11 | 1614 | 23.530 | 24.292 | 24.677 | 32.383 |
| F2-F3 | 1616 | 0.009 | 0.012 | 0.019 | 6.409 |
| F3-F4 | 1616 | 5.833 | 6.037 | 6.485 | 23.441 |
| F4-F5 | 1615 | 0.005 | 0.010 | 0.013 | 0.048 |
| F5-F6 | 1615 | 0.080 | 0.115 | 0.181 | 0.897 |
| F5-F7 | 1615 | 0.156 | 0.212 | 0.479 | 46.756 |
| F7-F8 | 1615 | 0.004 | 0.007 | 0.010 | 0.117 |
| F8-F9 | 1615 | 0.923 | 1.147 | 3.007 | 6.867 |
| F9-F10 | 1615 | 0.077 | 0.098 | 0.116 | 13.184 |
| I1-I2 | 1001 | 0.007 | 0.016 | 0.024 | 0.061 |
| I2-I3 | 1001 | 0.142 | 0.314 | 0.899 | 1.270 |
| I3-I4 | 1001 | 0.007 | 0.010 | 0.012 | 0.054 |

### Where the first visible response spent time

Each row uses the same 1,001 complete, time-ordered event paths in the immediate-submission trial. The join uses the frame ID of the first F11 that carried each event marker. Missing paths numbered 0 and reversed paths numbered 0. The means add to 39.02 ms before rounding. Percentiles cannot be added. F6 is excluded from this sum because it can occur after F7.

| Interval | Operation | Mean ms | Median ms | p95 ms | Share of mean |
|---|---|---|---|---|---|
| I1-I2 | Input to send call | 0.008 | 0.007 | 0.016 | 0.0% |
| I2-I3 | Input loopback | 0.165 | 0.142 | 0.314 | 0.4% |
| I3-I4 | Mock application | 0.007 | 0.007 | 0.010 | 0.0% |
| I4-F1 | Wait for matching source frame | 8.424 | 8.789 | 15.789 | 21.6% |
| F1-F2 | Generate and admit | 0.087 | 0.086 | 0.109 | 0.2% |
| F2-F3 | Wait for encoder | 0.009 | 0.009 | 0.012 | 0.0% |
| F3-F4 | Encode | 5.892 | 5.837 | 6.024 | 15.1% |
| F4-F5 | Prepare transport | 0.006 | 0.006 | 0.010 | 0.0% |
| F5-F7 | Media loopback | 0.167 | 0.165 | 0.213 | 0.4% |
| F7-F8 | Validate and admit | 0.005 | 0.004 | 0.007 | 0.0% |
| F8-F9 | Decode | 0.984 | 0.926 | 1.120 | 2.5% |
| F9-F10 | Schedule and submit | 0.076 | 0.077 | 0.097 | 0.2% |
| F10-F11 | Submit to reported presentation | 23.187 | 23.506 | 24.256 | 59.4% |
| I1-F11 | Complete matched response | 39.018 | 39.267 | 46.821 | 100.0% |

F1 in this fixture is the instant the generator samples the marker. A delayed presentation can select a later frame carrying the same marker. The F10–F11 interval includes OS compositor and scheduling behavior on this Mac. The display may have additional optical delay.

### Repeatability

| Trial | Matrix cases | E1 F1–10 median ms | E1 edge | Paced I1–11 median ms | Immediate median ms | Immediate p95 ms | Unmatched | Reversed paths |
|---|---|---|---|---|---|---|---|---|
| Initial software build | 100 | 6.50 | 0.74 | 45.23 | 39.85 | 47.44 | 0 | 3 |
| Reported build | 100 | 6.76 | 0.74 | 41.93 | 39.27 | 46.82 | 0 | 0 |

The archived [first run](Benchmarks/matrix-baseline.json) used Apple M4 Pro · macOS 27.3 · Swift 6.3.3 · macOS 26.5 SDK · optimized arm64. Both E1 columns refer to 15 Mb/s, Metal and reliable delivery. The first generator sampled its event marker after starting the pixel copy. In 3 immediate and 7 paced cases, the associated frame began just before the input was applied. The revised generator snapshots the event and F1 together. The direct I1 and F11 clock readings were independent of this bug. The current build also coalesces pending motion and suspends rendering while covered. The initial presentation pair used paced then immediate submission. The qualification pair reversed that order. These are separate sequential observations. They do not isolate the effect of any one change.

### Preserved interrupted trials

An additional [presentation pair](Benchmarks/cadence-review.json) ran after the timestamp fix. Immediate submission matched 1001 markers at 41.20 ms median. The paced arm matched 921 and missed 80. Decoding continued for 2410.10 ms after its final presentation. The cause of the interruption was not established. The earlier gap calculation looked only between consecutive presentations, so it could miss that trailing interval.

A diagnostic immediate-submission run recorded 2 AppKit window-cover notifications. It missed 265 markers. Its longest observed presentation gap was 8183.34 ms. The viewer resumed on the newest available frame. This separate observation does not prove why the preceding paced run stopped presenting.

A paced attempt recorded 2 AppKit window-cover notifications. Of 1001 markers, 931 reached a drawable and 70 went unmatched. The longest gap was 1008.33 ms.

The lab now rejects a covered window or a trailing interval of 100 ms or longer. The paced control keeps the display link active until two empty callbacks instead of pausing and resuming every frame. The uninterrupted comparison in the main table ran after these changes. No interrupted input is counted as a match.

## Encoder, bitrate and recovery comparison

Each case uses 1920 × 1080 at a paced 60 Hz with 30 warm-up frames followed by 180 measured frames. The main table shows one run per cell in a fixed interleaved order. The matrix uses one outstanding frame, an ACK after renderer submission and ID verification, and a synthetic scrolling text workload with color patches. The rate denominator includes the entire scheduled frame interval or a longer measured runtime. QoS, thermal state, background load and device differences limit reproducibility.

E1 is H.264 RealTime. E2 enables H.264 low-latency rate control. E3 and E4 are the HEVC counterparts. E5 feeds code-value-preserving BGRA into H.264 RealTime. Other cells use 420v. The H.264 SPS is checked for 1080p60 capacity. The hardware-required flag is set for every encoder. Unknown status in the data means the session property and encoder-list fallback could not independently confirm acceleration.

Both paths use the same ordered QUIC stream. At measured slots 30, 90 and every 60 slots thereafter with room for repair, a 24 ms application hold precedes transport submission. The reliable arm sends it. The deadline arm expires a late access unit before QUIC submission, detects the sequence gap, skips dependent content and requests an IDR over real QUIC. This does not model QUIC packet loss or a datagram API. No operating-system traffic control was used.

The Metal arm renders to a reusable offscreen target and waits for GPU completion before acknowledging. The AVFoundation arm enqueues a decoded sample for immediate display. F10 is measured just before commit or enqueue. Neither offscreen arm claims F11. The ACK paths have unequal completion costs. No idle-system isolation was enforced. Foreground activity and occasional build work were possible.

### Matched 15 Mb/s baseline

E1 with reliable delivery and Metal. F5–F7 is a same-process measurement from packet preparation through receipt. F6 is a sender-side completion callback that can race F7. It does not prove remote receipt.

| Interval | Count | Median ms | p95 ms | p99 ms | Max ms |
|---|---|---|---|---|---|
| F1-F10 | 180 | 6.763 | 7.758 | 35.692 | 35.740 |
| F1-F2 | 180 | 0.093 | 0.135 | 0.220 | 0.234 |
| F2-F3 | 180 | 0.000 | 0.000 | 0.000 | 0.000 |
| F3-F4 | 180 | 5.605 | 5.999 | 6.360 | 12.667 |
| F4-F5 | 180 | 0.010 | 0.019 | 28.018 | 29.029 |
| F5-F6 | 180 | 0.094 | 0.140 | 0.319 | 0.618 |
| F5-F7 | 180 | 0.175 | 0.236 | 0.375 | 0.809 |
| F7-F8 | 180 | 0.001 | 0.002 | 0.007 | 0.007 |
| F8-F9 | 180 | 0.812 | 1.171 | 3.221 | 5.481 |
| F9-F10 | 180 | 0.035 | 0.048 | 0.071 | 0.073 |
| submitGap | 179 | 16.523 | 19.139 | 44.607 | 45.318 |

### All 100 cases

PSNR is luma dB. SSIM is the mean of 8 × 8 luma windows with population variance, a 255 code range and constants 6.5025 and 58.5225. Edge error is the mean absolute Y, Cb and Cr error at horizontal luma steps above 32 below the top marker strip. The source is text in this region with a central marker. Metrics use frames 15, 45 and every 30 frames thereafter. Higher PSNR and SSIM and lower edge error are better. Measured Mb/s counts delivered access-unit bytes only. A target is not a throughput guarantee.

| Case | Target Mb/s | Renderer | Path | Sent Mb/s | F10/s | F1–10 median ms | p95 ms | p99 ms | PSNR | SSIM | Edge | IDRs after loss |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| E1 | 6 | AVFoundation | deadline | 4.75 | 58.00 | 6.66 | 7.64 | 16.53 | 50.69 | 0.99956 | 1.25 | 3 |
| E1 | 6 | AVFoundation | reliable | 3.22 | 60.00 | 6.58 | 7.41 | 35.69 | 51.16 | 0.99957 | 1.18 | 0 |
| E1 | 6 | Metal | deadline | 4.75 | 58.00 | 6.73 | 7.57 | 16.98 | 50.69 | 0.99956 | 1.25 | 3 |
| E1 | 6 | Metal | reliable | 3.22 | 60.00 | 7.06 | 9.42 | 34.74 | 51.16 | 0.99957 | 1.18 | 0 |
| E1 | 10 | AVFoundation | deadline | 5.16 | 58.00 | 6.39 | 7.01 | 18.63 | 52.93 | 0.99973 | 0.95 | 3 |
| E1 | 10 | AVFoundation | reliable | 3.53 | 60.00 | 6.51 | 7.29 | 35.38 | 53.58 | 0.99976 | 0.88 | 0 |
| E1 | 10 | Metal | deadline | 5.16 | 58.00 | 6.70 | 7.41 | 18.82 | 52.93 | 0.99973 | 0.95 | 3 |
| E1 | 10 | Metal | reliable | 3.53 | 60.00 | 6.70 | 7.47 | 33.91 | 53.58 | 0.99976 | 0.88 | 0 |
| E1 | 15 | AVFoundation | deadline | 5.90 | 58.00 | 6.73 | 7.73 | 18.62 | 54.59 | 0.99982 | 0.78 | 3 |
| E1 | 15 | AVFoundation | reliable | 3.98 | 60.00 | 9.45 | 15.88 | 36.83 | 55.03 | 0.99984 | 0.74 | 0 |
| E1 | 15 | Metal | deadline | 5.90 | 58.00 | 6.52 | 7.54 | 19.06 | 54.59 | 0.99982 | 0.78 | 3 |
| E1 | 15 | Metal | reliable | 3.98 | 60.00 | 6.76 | 7.76 | 35.69 | 55.03 | 0.99984 | 0.74 | 0 |
| E1 | 20 | AVFoundation | deadline | 6.96 | 58.00 | 8.56 | 13.51 | 23.70 | 56.57 | 0.99989 | 0.60 | 3 |
| E1 | 20 | AVFoundation | reliable | 4.90 | 60.00 | 6.87 | 7.75 | 34.46 | 56.63 | 0.99988 | 0.59 | 0 |
| E1 | 20 | Metal | deadline | 6.96 | 58.00 | 6.79 | 10.63 | 20.72 | 56.57 | 0.99989 | 0.60 | 3 |
| E1 | 20 | Metal | reliable | 4.90 | 60.00 | 6.58 | 7.39 | 35.29 | 56.63 | 0.99988 | 0.59 | 0 |
| E1 | 30 | AVFoundation | deadline | 9.40 | 58.00 | 7.01 | 8.46 | 21.85 | 59.18 | 0.99993 | 0.40 | 3 |
| E1 | 30 | AVFoundation | reliable | 6.96 | 60.00 | 6.82 | 7.72 | 34.56 | 59.30 | 0.99993 | 0.38 | 0 |
| E1 | 30 | Metal | deadline | 9.40 | 58.00 | 7.41 | 12.62 | 22.73 | 59.18 | 0.99993 | 0.40 | 3 |
| E1 | 30 | Metal | reliable | 6.96 | 60.00 | 6.97 | 7.83 | 34.56 | 59.30 | 0.99993 | 0.38 | 0 |
| E2 | 6 | AVFoundation | deadline | 5.75 | 58.00 | 6.69 | 7.25 | 12.14 | 49.18 | 0.99925 | 1.50 | 3 |
| E2 | 6 | AVFoundation | reliable | 3.76 | 60.00 | 6.94 | 7.45 | 33.84 | 51.03 | 0.99946 | 1.19 | 0 |
| E2 | 6 | Metal | deadline | 5.75 | 58.00 | 6.60 | 7.26 | 12.06 | 49.18 | 0.99925 | 1.50 | 3 |
| E2 | 6 | Metal | reliable | 3.76 | 60.00 | 6.48 | 7.05 | 34.99 | 51.03 | 0.99946 | 1.19 | 0 |
| E2 | 10 | AVFoundation | deadline | 5.52 | 58.00 | 6.55 | 7.42 | 12.26 | 52.28 | 0.99962 | 0.99 | 3 |
| E2 | 10 | AVFoundation | reliable | 3.38 | 60.00 | 9.17 | 10.73 | 38.20 | 52.33 | 0.99963 | 0.99 | 0 |
| E2 | 10 | Metal | deadline | 5.52 | 58.00 | 6.87 | 7.69 | 12.56 | 52.28 | 0.99962 | 0.99 | 3 |
| E2 | 10 | Metal | reliable | 3.38 | 60.00 | 6.64 | 7.32 | 35.78 | 52.33 | 0.99963 | 0.99 | 0 |
| E2 | 15 | AVFoundation | deadline | 5.43 | 58.00 | 6.73 | 7.57 | 12.89 | 52.47 | 0.99965 | 0.99 | 3 |
| E2 | 15 | AVFoundation | reliable | 3.32 | 60.00 | 6.80 | 7.15 | 35.68 | 52.47 | 0.99966 | 0.99 | 0 |
| E2 | 15 | Metal | deadline | 5.43 | 58.00 | 6.50 | 7.40 | 12.29 | 52.47 | 0.99965 | 0.99 | 3 |
| E2 | 15 | Metal | reliable | 3.32 | 60.00 | 6.84 | 7.24 | 35.50 | 52.47 | 0.99966 | 0.99 | 0 |
| E2 | 20 | AVFoundation | deadline | 5.47 | 58.00 | 6.52 | 7.32 | 12.31 | 52.49 | 0.99965 | 0.99 | 3 |
| E2 | 20 | AVFoundation | reliable | 3.35 | 60.00 | 9.28 | 10.60 | 35.77 | 52.49 | 0.99966 | 1.00 | 0 |
| E2 | 20 | Metal | deadline | 5.47 | 58.00 | 6.86 | 8.06 | 12.89 | 52.49 | 0.99965 | 0.99 | 3 |
| E2 | 20 | Metal | reliable | 3.35 | 60.00 | 6.49 | 7.05 | 35.53 | 52.49 | 0.99966 | 1.00 | 0 |
| E2 | 30 | AVFoundation | deadline | 5.46 | 58.00 | 6.62 | 7.64 | 12.33 | 52.51 | 0.99966 | 0.99 | 3 |
| E2 | 30 | AVFoundation | reliable | 3.33 | 60.00 | 6.48 | 6.87 | 35.74 | 52.53 | 0.99968 | 1.00 | 0 |
| E2 | 30 | Metal | deadline | 5.46 | 58.00 | 6.61 | 7.38 | 12.50 | 52.51 | 0.99966 | 0.99 | 3 |
| E2 | 30 | Metal | reliable | 3.33 | 60.00 | 6.73 | 7.74 | 35.83 | 52.53 | 0.99968 | 1.00 | 0 |
| E3 | 6 | AVFoundation | deadline | 4.17 | 58.00 | 7.28 | 7.80 | 10.32 | 52.09 | 0.99972 | 1.13 | 3 |
| E3 | 6 | AVFoundation | reliable | 2.72 | 60.00 | 7.53 | 8.08 | 36.51 | 52.06 | 0.99966 | 1.09 | 0 |
| E3 | 6 | Metal | deadline | 4.17 | 58.00 | 7.50 | 8.07 | 10.40 | 52.09 | 0.99972 | 1.13 | 3 |
| E3 | 6 | Metal | reliable | 2.72 | 60.00 | 8.91 | 10.13 | 36.65 | 52.06 | 0.99966 | 1.09 | 0 |
| E3 | 10 | AVFoundation | deadline | 4.68 | 58.00 | 7.49 | 8.04 | 11.37 | 54.62 | 0.99983 | 0.78 | 3 |
| E3 | 10 | AVFoundation | reliable | 3.09 | 60.00 | 7.23 | 7.83 | 36.27 | 54.49 | 0.99981 | 0.79 | 0 |
| E3 | 10 | Metal | deadline | 4.59 | 56.94 | 9.50 | 17.84 | 19.79 | 54.62 | 0.99983 | 0.78 | 3 |
| E3 | 10 | Metal | reliable | 3.09 | 60.00 | 7.34 | 7.85 | 36.21 | 54.49 | 0.99981 | 0.79 | 0 |
| E3 | 15 | AVFoundation | deadline | 5.40 | 58.00 | 7.46 | 8.04 | 11.53 | 57.76 | 0.99991 | 0.52 | 3 |
| E3 | 15 | AVFoundation | reliable | 3.57 | 60.00 | 7.36 | 7.97 | 35.97 | 57.16 | 0.99990 | 0.55 | 0 |
| E3 | 15 | Metal | deadline | 5.40 | 58.00 | 7.20 | 7.68 | 11.01 | 57.76 | 0.99991 | 0.52 | 3 |
| E3 | 15 | Metal | reliable | 3.57 | 60.00 | 7.28 | 7.80 | 36.14 | 57.16 | 0.99990 | 0.55 | 0 |
| E3 | 20 | AVFoundation | deadline | 6.19 | 57.88 | 9.46 | 17.05 | 19.00 | 60.35 | 0.99995 | 0.36 | 3 |
| E3 | 20 | AVFoundation | reliable | 4.11 | 60.00 | 7.40 | 8.08 | 36.31 | 59.79 | 0.99995 | 0.37 | 0 |
| E3 | 20 | Metal | deadline | 6.20 | 58.00 | 7.54 | 8.13 | 11.62 | 60.35 | 0.99995 | 0.36 | 3 |
| E3 | 20 | Metal | reliable | 4.11 | 60.00 | 7.31 | 7.93 | 36.39 | 59.79 | 0.99995 | 0.37 | 0 |
| E3 | 30 | AVFoundation | deadline | 7.26 | 58.00 | 7.30 | 7.87 | 12.11 | 66.57 | 0.99999 | 0.11 | 3 |
| E3 | 30 | AVFoundation | reliable | 4.78 | 60.00 | 7.33 | 7.81 | 33.53 | 65.88 | 0.99999 | 0.12 | 0 |
| E3 | 30 | Metal | deadline | 7.17 | 57.27 | 9.40 | 16.70 | 20.25 | 66.57 | 0.99999 | 0.11 | 3 |
| E3 | 30 | Metal | reliable | 4.78 | 60.00 | 7.48 | 8.27 | 32.63 | 65.88 | 0.99999 | 0.12 | 0 |
| E4 | 6 | AVFoundation | deadline | 4.87 | 58.00 | 6.80 | 7.25 | 8.61 | 49.95 | 0.99950 | 1.42 | 3 |
| E4 | 6 | AVFoundation | reliable | 3.22 | 60.00 | 6.96 | 7.29 | 36.04 | 51.27 | 0.99962 | 1.17 | 0 |
| E4 | 6 | Metal | deadline | 4.87 | 58.00 | 7.01 | 7.46 | 8.84 | 49.95 | 0.99950 | 1.42 | 3 |
| E4 | 6 | Metal | reliable | 3.22 | 60.00 | 6.79 | 7.32 | 35.82 | 51.27 | 0.99962 | 1.17 | 0 |
| E4 | 10 | AVFoundation | deadline | 4.98 | 58.00 | 7.16 | 7.84 | 9.29 | 52.36 | 0.99973 | 1.05 | 3 |
| E4 | 10 | AVFoundation | reliable | 3.10 | 60.00 | 6.91 | 7.39 | 35.85 | 52.13 | 0.99971 | 1.05 | 0 |
| E4 | 10 | Metal | deadline | 4.98 | 58.00 | 6.91 | 7.49 | 8.74 | 52.36 | 0.99973 | 1.05 | 3 |
| E4 | 10 | Metal | reliable | 3.10 | 60.00 | 7.24 | 7.64 | 34.75 | 52.13 | 0.99971 | 1.05 | 0 |
| E4 | 15 | AVFoundation | deadline | 4.99 | 58.00 | 9.02 | 10.99 | 13.08 | 52.39 | 0.99974 | 1.05 | 3 |
| E4 | 15 | AVFoundation | reliable | 3.09 | 60.00 | 6.94 | 7.34 | 34.47 | 52.27 | 0.99973 | 1.04 | 0 |
| E4 | 15 | Metal | deadline | 4.99 | 58.00 | 6.99 | 8.18 | 9.18 | 52.39 | 0.99974 | 1.05 | 3 |
| E4 | 15 | Metal | reliable | 3.09 | 60.00 | 6.75 | 7.08 | 35.90 | 52.27 | 0.99973 | 1.04 | 0 |
| E4 | 20 | AVFoundation | deadline | 4.98 | 58.00 | 6.81 | 7.41 | 8.65 | 52.45 | 0.99975 | 1.04 | 3 |
| E4 | 20 | AVFoundation | reliable | 3.07 | 60.00 | 10.11 | 11.65 | 36.76 | 52.40 | 0.99974 | 1.03 | 0 |
| E4 | 20 | Metal | deadline | 4.98 | 58.00 | 7.24 | 7.44 | 8.84 | 52.45 | 0.99975 | 1.04 | 3 |
| E4 | 20 | Metal | reliable | 3.07 | 60.00 | 7.13 | 7.40 | 32.55 | 52.40 | 0.99974 | 1.03 | 0 |
| E4 | 30 | AVFoundation | deadline | 4.97 | 58.00 | 7.27 | 7.71 | 9.29 | 52.50 | 0.99975 | 1.04 | 3 |
| E4 | 30 | AVFoundation | reliable | 3.07 | 60.00 | 7.23 | 7.53 | 34.77 | 52.54 | 0.99975 | 1.03 | 0 |
| E4 | 30 | Metal | deadline | 4.97 | 58.00 | 6.81 | 7.32 | 8.78 | 52.50 | 0.99975 | 1.04 | 3 |
| E4 | 30 | Metal | reliable | 3.07 | 60.00 | 8.55 | 10.95 | 37.55 | 52.54 | 0.99975 | 1.03 | 0 |
| E5 | 6 | AVFoundation | deadline | 4.63 | 58.00 | 8.17 | 9.02 | 16.83 | 49.23 | 0.99944 | 3.62 | 3 |
| E5 | 6 | AVFoundation | reliable | 3.17 | 60.00 | 11.78 | 18.67 | 38.81 | 49.45 | 0.99944 | 3.58 | 0 |
| E5 | 6 | Metal | deadline | 4.63 | 58.00 | 8.30 | 9.08 | 17.47 | 49.23 | 0.99944 | 3.62 | 3 |
| E5 | 6 | Metal | reliable | 3.17 | 60.00 | 8.19 | 9.88 | 37.15 | 49.45 | 0.99944 | 3.58 | 0 |
| E5 | 10 | AVFoundation | deadline | 5.15 | 58.00 | 8.59 | 10.22 | 19.14 | 50.54 | 0.99958 | 3.45 | 3 |
| E5 | 10 | AVFoundation | reliable | 3.56 | 60.00 | 8.20 | 9.05 | 36.79 | 50.93 | 0.99961 | 3.38 | 0 |
| E5 | 10 | Metal | deadline | 5.03 | 56.58 | 11.97 | 18.88 | 27.60 | 50.54 | 0.99958 | 3.45 | 3 |
| E5 | 10 | Metal | reliable | 3.56 | 60.00 | 8.79 | 9.78 | 37.40 | 50.93 | 0.99961 | 3.38 | 0 |
| E5 | 15 | AVFoundation | deadline | 5.91 | 58.00 | 8.22 | 9.41 | 19.38 | 51.48 | 0.99968 | 3.33 | 3 |
| E5 | 15 | AVFoundation | reliable | 4.14 | 60.00 | 9.00 | 9.98 | 37.30 | 51.68 | 0.99970 | 3.30 | 0 |
| E5 | 15 | Metal | deadline | 5.91 | 58.00 | 8.30 | 9.64 | 19.31 | 51.48 | 0.99968 | 3.33 | 3 |
| E5 | 15 | Metal | reliable | 4.14 | 60.00 | 8.28 | 9.08 | 37.13 | 51.68 | 0.99970 | 3.30 | 0 |
| E5 | 20 | AVFoundation | deadline | 7.02 | 58.00 | 11.34 | 13.98 | 23.82 | 52.35 | 0.99975 | 3.22 | 3 |
| E5 | 20 | AVFoundation | reliable | 5.10 | 60.00 | 8.38 | 9.16 | 37.38 | 52.38 | 0.99975 | 3.21 | 0 |
| E5 | 20 | Metal | deadline | 7.02 | 58.00 | 8.47 | 9.27 | 21.31 | 52.35 | 0.99975 | 3.22 | 3 |
| E5 | 20 | Metal | reliable | 5.10 | 60.00 | 8.24 | 9.94 | 36.94 | 52.38 | 0.99975 | 3.21 | 0 |
| E5 | 30 | AVFoundation | deadline | 9.62 | 58.00 | 8.93 | 10.17 | 24.37 | 53.18 | 0.99979 | 3.11 | 3 |
| E5 | 30 | AVFoundation | reliable | 7.31 | 60.00 | 9.25 | 11.22 | 35.77 | 53.22 | 0.99979 | 3.09 | 0 |
| E5 | 30 | Metal | deadline | 9.62 | 58.00 | 8.44 | 9.66 | 22.96 | 53.18 | 0.99979 | 3.11 | 3 |
| E5 | 30 | Metal | reliable | 7.31 | 60.00 | 8.51 | 9.35 | 37.73 | 53.22 | 0.99979 | 3.09 | 0 |

The [stage CSV](Benchmarks/stages.csv) includes per-cell p50, p95, p99, maxima, recovery time and inter-submission gaps. The [quality CSV](Benchmarks/quality.csv) includes samples, per-case hardware flags and dropped frames. [Aggregate JSON](Benchmarks/matrix.json) contains every unrounded measurement used above, excluding pixel and input content.

## Impairment and endurance

### Ten minutes of real-time synthetic streaming

The standard Publisher and Receiver used disposable identities, mutually authenticated loopback QUIC and 1920 × 1080 H.264 RealTime at a 15 Mb/s ceiling. Both VideoToolbox sessions reported hardware. The receiver read frame markers from decoded pixels and waited for an offscreen Metal draw to finish on each delivered frame. The timer begins on the first rendered frame. Counts include that first frame. Adjacent counters are sampled independently with work still in flight.

The 600.001 s run reached **60.003 completed draws/s** with 0 detected errors and 0 gaps of at least 100 ms. The longest completion gap was 37.03 ms. The peak sampled unacknowledged count was 3 of 3. Resident memory sampled every 30 s ranged from 46.88 to 52.61 MiB. The first and final readings were 52.61 and 51.53 MiB. This is sampled process RSS, excluding visibility into separate OS processes and any peaks between samples. It does not certify leak freedom or live ScreenCaptureKit memory use.

| Seconds | Source | Encoded | Decoded | Rendered | Peak pending | Mb/s setting | Thermal category | RSS MiB |
|---|---|---|---|---|---|---|---|---|
| 30 | 1805 | 1803 | 1803 | 1803 | 3 | 15 | 0 | 52.61 |
| 120 | 7205 | 7203 | 7203 | 7203 | 3 | 15 | 0 | 50.52 |
| 240 | 14405 | 14403 | 14403 | 14403 | 3 | 15 | 0 | 49.38 |
| 360 | 21605 | 21603 | 21603 | 21603 | 3 | 15 | 0 | 49.88 |
| 480 | 28805 | 28803 | 28803 | 28803 | 3 | 15 | 0 | 49.92 |
| 600 | 36005 | 36003 | 36003 | 36003 | 3 | 15 | 0 | 51.53 |

A [separate ten-minute run](Benchmarks/soak-baseline.json) before the outbound motion queue change recorded 36,003 draws, 0 errors and 0 gaps of at least 100 ms. Its longest gap was 44.37 ms. Both runs used synthetic desktop content. Neither applied real remote input.

See [all 20 checkpoints](Benchmarks/soak.json). These are software completion measurements. The run did not sample a phone display, capture the Mac desktop or measure optical response.

### Deterministic virtual replay

The deterministic virtual clock covered 10 scenarios × 600 seconds × 60 slots/s. Each ran twice from seed 0x4e56 with equal counters. These are simulated packet sizes and time, not a wall-clock hardware soak. The time course includes a final five-second clean interval. The measured queue limit is three waiting units and an independent 8 MiB byte ceiling. A separate capacity test rejected an oversized backlog. The loss model splits units into 1,100-byte segments.

A modeled loss of any unprotected segment drops its whole access unit. Protection adds one modeled repair delay and the missing bytes’ serialization time. It does not re-sample a second loss on that retry. The seed fixes virtual loss decisions. The wall-clock runs vary with actual encoder output, scheduling and queue occupancy. Each side of a paired scenario may submit a different number of segments.

| Virtual case | Slots | Usable | Pre-encode skips | Post-encode drops | Dependent skips | IDR repairs | Max gap ms | Peak queued | Min Mb/s |
|---|---|---|---|---|---|---|---|---|---|
| loss-0.1 | 36000 | 31822 | 0 | 985 | 3193 | 882 | 266.7 | 3 | 15 |
| loss-1 | 36000 | 28976 | 28 | 1494 | 5502 | 1238 | 300.0 | 3 | 2 |
| loss-3 | 36000 | 16894 | 1349 | 4162 | 13595 | 2078 | 350.0 | 3 | 2 |
| loss-3-protected | 36000 | 27482 | 8518 | 0 | 0 | 0 | 116.7 | 3 | 2 |
| burst | 36000 | 35987 | 0 | 11 | 2 | 2 | 183.3 | 2 | 2 |
| capacity | 36000 | 35911 | 89 | 0 | 0 | 0 | 50.0 | 3 | 4 |
| thermal | 36000 | 36000 | 0 | 0 | 0 | 0 | 33.3 | 2 | 2 |
| outage-1 | 36000 | 35939 | 0 | 61 | 0 | 1 | 1050.0 | 2 | 15 |
| outage-5 | 36000 | 35698 | 0 | 302 | 0 | 1 | 5050.0 | 3 | 15 |
| outage-15 | 36000 | 34954 | 143 | 903 | 0 | 1 | 15066.7 | 3 | 15 |

Independent loss uses 0.1%, 1% and 3% with added RTT and jitter pairs 10/2, 30/5 and 60/10 ms. The burst covers submitted units 120–131. The capacity case steps down from 30 to 10 to 5 Mb/s. The thermal case supplies a serious thermal category. Outages start at three seconds and last for 1, 5 or 15 seconds. The virtual media model continues after an outage to test resynchronization. The actual attended app ends a silent session and requires manual reconnection. A separate lease test forces every integral outage from 1 to 15 seconds. No held input survives the one-second expiry. A 10,000-request storm results in 40 sender refreshes over 10 virtual seconds.

### Wall-clock loopback with actual H.264 access units

The same pre-submit model wraps a live authenticated QUIC stream. A 1080p synthetic source runs at 60 nominal slots/s. The first 60 slots use 0.1% loss at 30 Mb/s with a six-unit burst. Through slot 165 the profile uses 1% loss at 10 Mb/s and a one-second outage starting 1.5 seconds after setup. The stress interval uses 3% loss at 5 Mb/s. The final 60 slots are clean. These conditions intentionally overload the media path. The fixture keeps the link alive through a media-only outage. Neither row is raw QUIC packet-loss telemetry.

| Protection | Slots | Decoded | Raw skips | Encoded drops | Dependent skips | Refresh requests | Repairs | Last ID | Peak units | Peak bytes |
|---|---|---|---|---|---|---|---|---|---|---|
| IDR only | 1200 | 513 | 406 | 122 | 159 | 44 | 43 | 1200 | 3 | 373375 |
| All units | 1200 | 692 | 445 | 61 | 2 | 1 | 1 | 1200 | 3 | 308730 |

Protecting all units decoded 692 frames compared with 513 with IDR-only protection. Both streams verified the final ID directly from decoded pixels. A second refresh can be issued while a repair is outstanding. A repair counts once when a fresh IDR resolves that wait. The impaired paths fall below 60 frames/s. No stuck input, leaked prediction or queue growth was accepted as a recovery.

Source counters are available for [the virtual runs](Benchmarks/impairment.json), [IDR-only loopback](Benchmarks/impaired-loop.json) and [protected loopback](Benchmarks/protected-loop.json).

From the repository root after building the lab, save a separate run under .build/repeat. Use a new directory for each repeat. The lab writes its counters relative to the current working directory.

~~~sh
(
set -e
repo=$PWD
mkdir -p .build/repeat
mkdir .build/repeat/resilience
cd .build/repeat/resilience
lab="$repo/.build/native/nearview-lab"
"$lab" soak 600
"$lab" faults 600
"$lab" impaired 1200
"$lab" impaired 1200 --protected
"$lab" revoke
"$lab" privacy
python3 "$repo/Scripts/impairment_report.py" --output ../Benchmarks
)
python3 Scripts/audit.py
~~~

## Reproduce

These commands exercise the original comparison settings with the current implementation. They cannot restore an earlier binary. Keep the original reference in Benchmarks and put the new aggregate in a separate directory. From the repository root, after the local build, run the commands below in order. The presentation step opens a synthetic Mac window and closes it on completion. Keep it visible. Preserve traces from any rejected runs separately before repeating. Use an odd event count so the test ends with one held mock key. The matrix normally takes several minutes. Add --resume only when continuing the same configuration after an interruption.

~~~sh
python3 Scripts/build-local.py
(
set -e
repo=$PWD
mkdir -p .build/repeat
mkdir .build/repeat/matrix
cd .build/repeat/matrix
lab="$repo/.build/native/nearview-lab"
"$lab" bench 180
"$lab" interact 101
"$lab" present 1001 --triple --sync
"$lab" present 1001 --paced
python3 "$repo/Scripts/results.py" --output ../Benchmarks --environment 'Describe the current Mac, OS and compiler' --presentation .build/presentation.jsonl --paced .build/paced.jsonl
)
python3 Scripts/quality.py
python3 Scripts/camera.py --self-test
~~~

The camera self-test generates a short coded video with known edge spacing, bounce and a missing response. Its timing is deliberately chosen and provides no device latency evidence. See [owner checks](HUMAN_CHECKPOINTS.md) for the optical measurement procedure.

## Runtime VSync comparison

Eight fresh, counterbalanced Mac loopback sessions on Apple M4 Pro, macOS 27.3, Swift 6.4.4. Each used 1,001 mock input markers after the first valid presentation, a 1920 × 1080 synthetic scrolling source at 60 Hz, H.264 RealTime at a 15 Mb/s ceiling, hardware encode and decode, authenticated QUIC and the same 480 × 270 pt visible Metal window. Two drawables, immediate submission, no transaction presentation. Session counters and clock probes were enabled. The SwiftUI HUD was absent during timing.

All times are milliseconds. I1–F11 ends at the first valid Metal presentation containing that input. F10–F11 is the submission-to-presentation delay for the same frame. Each percentile uses all matched markers from that mode, pooled before nearest-rank selection.

| VSync | Matched / sent | I1–F11 median | p95 | p99 | F10–F11 median | p95 | p99 | Interrupted |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Off | 4,004 / 4,004 | 21.53 | 34.65 | 42.16 | 3.49 | 10.42 | 16.82 | 0/4 |
| On | 4,004 / 4,004 | 37.20 | 51.02 | 56.07 | 17.84 | 24.83 | 25.55 | 0/4 |

On minus Off measured **+15.67 ms** at the median for I1–F11 and **+14.35 ms** for F10–F11. The two medians describe different distributions. This test cannot establish visible tearing, wireless performance or physical input-to-photon delay. The live HUD instead estimates source-to-presentation latency with clock probes because real sessions do not insert synthetic input markers.

| Trial | VSync | I1–F11 median | p95 | p99 | F10–F11 median | Encode p95 | Drains | Missed | Interrupted |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---|
| 1 | Off | 27.88 | 40.59 | 47.01 | 4.77 | 13.36 | 73 | 0 | No |
| 2 | On | 44.89 | 55.55 | 64.67 | 23.00 | 13.42 | 104 | 0 | No |
| 3 | On | 39.03 | 47.90 | 54.16 | 24.06 | 11.94 | 19 | 0 | No |
| 4 | Off | 19.62 | 27.60 | 32.58 | 3.25 | 5.98 | 13 | 0 | No |
| 5 | On | 34.23 | 41.22 | 47.47 | 17.43 | 5.99 | 12 | 0 | No |
| 6 | Off | 18.88 | 28.29 | 36.95 | 3.36 | 5.99 | 12 | 0 | No |
| 7 | Off | 20.54 | 30.12 | 34.06 | 3.64 | 5.99 | 11 | 0 | No |
| 8 | On | 33.53 | 41.14 | 47.92 | 17.53 | 6.00 | 11 | 0 | No |

Encode p95 measures F3–F4 on the matching responses. Drains count all calls to VTCompressionSessionCompleteFrames after a 12 ms wait for the encoder callback, including unmarked frames. They are distinct from drawable timeouts. Encoder time and input phase can vary between trials.

16 callbacks lacked a presentation timestamp, including 16 before the first input in their trial. Only valid timestamps count as presentations. The interruption check includes coverage, drawable timeouts, gaps of at least 100 ms and a stalled tail. Missing markers are counted separately.

See [the aggregate readbacks](Benchmarks/vsync.json). Reproduce in a fresh directory after building the lab. Keep the window visible throughout. A separate toggle check changes the same live layer twice.

~~~sh
python3 Scripts/vsync.py --run .build/repeat/vsync
(repo="$PWD" && mkdir -p .build/repeat/toggle && cd .build/repeat/toggle && "$repo/.build/native/nearview-lab" present 151 --double --nosync --toggle-sync --after-first-frame)
~~~

### Comparison before the clean rebuild

The initial eight trials used the same settings before the HUD began clearing old presentation samples on a live toggle. Neither timed series changed VSync within a trial. Keep the [initial readbacks](Benchmarks/vsync-first.json) separate to show run-to-run variation. The table above uses only the clean rebuild.

| VSync | Matched / sent | I1–F11 median | p95 | p99 | F10–F11 median | p95 | p99 | Interrupted |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Off | 4,004 / 4,004 | 24.01 | 36.19 | 42.53 | 4.41 | 11.11 | 17.85 | 0/4 |
| On | 4,004 / 4,004 | 37.74 | 45.52 | 47.27 | 22.04 | 23.55 | 23.98 | 0/4 |

## Physical iPhone 18 Pro Max over Real Wi-Fi

28 December 2026 · Apple M4 Pro, macOS 27.3 → iPhone 18 Pro Max, iOS 27.2.1. The Release test viewer used the production QUIC receiver, hardware-only VideoToolbox decoder, phone scene and Metal canvas. Both endpoints authenticated disposable certificates. The Mac bound its private Wi-Fi IPv4 address and the phone required a Wi-Fi path on the same subnet. USB handled deployment, public pin exchange and results. No media or marker traffic used USB or loopback.

### Response comparison

Times are median / p95 / p99 in milliseconds. The Mac rows reuse the [VSync runs](#runtime-vsync-comparison). The phone uses platform synchronization. Different displays, input scheduling and paths make these whole-system comparisons. Subtracting rows cannot isolate the cost of Wi-Fi.

| Path | Matched / missed | I1–F11 software response | F10–F11 Metal delay |
|---|---:|---:|---:|
| M4 Pro loopback · VSync Off | 4,004 / 0 | 21.53 / 34.65 / 42.16 | 3.49 / 10.42 / 16.82 |
| M4 Pro loopback · VSync On | 4,004 / 0 | 37.20 / 51.02 / 56.07 | 17.84 / 24.83 / 25.55 |
| Wi-Fi → iPhone · H.264 | 2,048 / 0 | **37.30 / 47.75 / 67.48** | 12.69 / 16.83 / 17.49 |
| Wi-Fi → iPhone · HEVC | 2,048 / 0 | **39.04 / 50.79 / 74.86** | 13.54 / 16.49 / 17.29 |

The **50 ms hypothesis** leaves **+12.70 / +2.25 / -17.48 ms** for H.264 and **+10.96 / -0.79 / -24.86 ms** for HEVC at those percentiles. A negative remainder means the software path alone exceeded 50 ms. I1 begins in the phone controller. F11 is the first positive `presentedTime` of a verified matching patch. Touch sensing, the real app and desktop capture path, OLED scanout and pixel response still need an [optical measurement](HUMAN_CHECKPOINTS.md#optional-240-fps-camera-test).

### Physical stages

Each codec has two independent runs of 1,024 alternating simulated button transitions. After seeing the current tag, the phone waited 3–15 ms before the next transition. The host used a mock input ledger. The phone checked frame ID, marker ID, patch polarity and six color patches after decode. Nearest ranks use pooled observations, with sample counts shown for each interval. Response and phase use the first visible frame per tag. Video stages include unmarked frames.

| Stage | H.264 n | H.264 ms | HEVC n | HEVC ms |
|---|---:|---:|---:|---:|
| Four-timestamp Wi-Fi RTT | 210 | 7.337 / 9.715 / 22.877 | 218 | 7.228 / 10.672 / 94.813 |
| I1–I2 · Prepare action | 2,048 | 0.015 / 0.018 / 0.024 | 2,048 | 0.015 / 0.019 / 0.025 |
| I2–I3 · Uplink estimate | 2,048 | 2.648 / 4.347 / 6.331 | 2,048 | 2.664 / 4.457 / 6.798 |
| I3–I4 · Validate and apply to mock | 2,048 | 0.006 / 0.011 / 0.015 | 2,048 | 0.006 / 0.028 / 0.042 |
| I4–F1 · Wait for matched source sample | 2,048 | 9.986 / 16.418 / 18.477 | 2,048 | 8.242 / 16.234 / 18.441 |
| F1–F2 · Generate and admit | 6,308 | 0.099 / 0.126 / 0.148 | 6,542 | 0.091 / 0.656 / 1.020 |
| F2–F3 · Wait for encoder | 6,231 | 0.010 / 0.018 / 0.022 | 6,440 | 0.009 / 0.040 / 0.062 |
| F3–F4 · Hardware encode | 6,231 | 4.774 / 4.894 / 5.050 | 6,440 | 5.059 / 11.816 / 12.105 |
| F4–F5 · Package and enqueue | 6,230 | 0.007 / 0.011 / 0.018 | 6,440 | 0.005 / 0.030 / 0.041 |
| F5–F6 · Sender completion¹ | 6,230 | 0.098 / 0.154 / 12.345 | 6,440 | 0.080 / 0.380 / 12.822 |
| F5–F7 · Transport and reassembly estimate | 6,230 | 5.247 / 6.607 / 28.011 | 6,439 | 5.031 / 6.085 / 28.966 |
| F7–F8 · Validate and enter decoder | 6,230 | 0.013 / 0.018 / 0.044 | 6,439 | 0.012 / 0.017 / 0.043 |
| F8–F9 · Hardware decode | 6,229 | 2.132 / 2.317 / 2.613 | 6,438 | 2.122 / 2.280 / 2.554 |
| F9–F10 · Prepare presentation | 6,227 | 0.158 / 0.195 / 0.261 | 6,436 | 0.158 / 0.193 / 0.246 |
| F10–GPU end¹ | 6,227 | 0.747 / 0.816 / 0.910 | 6,436 | 0.744 / 0.788 / 0.855 |
| F10–F11 · Metal presentation | 6,224 | 12.690 / 16.825 / 17.486 | 6,434 | 13.542 / 16.487 / 17.286 |
| **I1–F11 · Matched response** | 2,048 | 37.299 / 47.755 / 67.482 | 2,048 | 39.037 / 50.792 / 74.858 |
| ProMotion display-link interval¹ | 12,562 | 8.333 / 8.333 / 8.333 | 13,029 | 8.333 / 8.333 / 8.333 |

¹ Sender completion can follow receipt. GPU completion overlaps presentation. Display-link callbacks request cadence independently of Metal submissions. Percentiles cannot be added.

The phone times both I1 and F11 on its own monotonic clock. RTT removes processing time at the host. Only I2–I3 and F5–F7 use clock offsets. The analyzer selects the minimum-RTT probe per ten-second window, then the nearest such anchor to each phone timestamp. Half the largest selected RTT was 2.78 ms, an indication of possible one-way asymmetry before any clock drift. F5–F7 includes sender queueing, QUIC delivery and full application reassembly.

The phone advertised 120 Hz. Active display-link timestamp intervals corresponded to about 120 Hz at the median, with maxima of 16.667 and 16.667 ms. The source targets 60 unique frames/s. Display callbacks and positive drawable timestamps give separate software observations of pacing.

### Frame delivery and visual checks

1920 × 1080, 60 fps, video-range NV12, RealTime, no reordering, 15 Mb/s starting ceiling. Rate settings are adaptive. Payload is encoded picture bytes over the presentation span. The generated scene compresses below the selected rate. Omitted counts use source IDs without a positive unique F11, including admission skips and startup or shutdown boundaries.

| Run | I1–F11 ms | Settings / payload Mb/s | Source → shown fps | Source → shown IDs | Omitted (host skips) | Gaps ≥100 ms | Max gap ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| H.264 A | 36.08 / 48.70 / 66.38 | 10, 15 / 3.73 | 59.996 → 59.299 | 3,091 → 3,048 | 43 (39) | 5 | 150.00 |
| H.264 B | 38.39 / 45.34 / 67.50 | 10, 15 / 3.70 | 59.999 → 59.337 | 3,217 → 3,176 | 41 (38) | 5 | 145.83 |
| HEVC A | 37.36 / 46.06 / 57.75 | 10, 15 / 2.71 | 59.999 → 59.336 | 3,170 → 3,129 | 41 (38) | 5 | 141.67 |
| HEVC B | 40.43 / 52.24 / 83.82 | 6, 10, 15 / 2.58 | 59.998 → 58.912 | 3,372 → 3,305 | 67 (64) | 7 | 158.33 |
| H.264 endurance | — | 6, 10, 15 / 3.52 | 60.000 → 59.211 | 10,923 → 10,773 | 150 (147) | 20 | 158.33 |

Both `UsingHardwareAcceleratedVideoEncoder` on the M4 Pro and `UsingHardwareAcceleratedVideoDecoder` on the phone read back **true** for both codecs. The dedicated qualification runs checked consecutive source IDs through decode and GPU completion.

| Qualification | Decoded | Unique GPU completions | Longest consecutive IDs through GPU | Longest consecutive F11 IDs | Invalid / reversed | Maximum patch error / 255 |
|---|---:|---:|---:|---:|---:|---:|
| H.264 | 1,384 | 1,383 | 541 | 541 | 0 / 0 | 1 |
| HEVC | 2,423 | 2,421 | 501 | 501 | 0 / 0 | 0 |

The four timing runs recorded 9 unavailable drawable timestamps, 9 before the first F11. These were excluded from presentation timing. UIKit completed portrait → landscape left → landscape right → portrait with fresh frames in every orientation. A separate on-device XCUITest pinched, dragged and restored Fit. Backgrounding installed the opaque shield and ended the stream. Foregrounding returned to setup with no automatic reconnect.

### Pacing and bitrate experiments

The initial phone runs used immediate Metal submission without an active ProMotion request. A display link now requests the higher cadence while submissions are active and pauses after 250 ms idle. Metal submits immediately. The second change asks VideoToolbox to limit short LAN bursts to 375,000 bytes per 100 ms at this ceiling. The exploratory runs below are separate from the final timing pool. Wi-Fi conditions varied between runs.

| Configuration | Matched | I1–F11 ms | F10–F11 ms | Largest encoded frame, bytes |
|---|---:|---:|---:|---:|
| H.264 · Initial | 1,024 | 69.79 / 76.89 / 137.01 | 33.52 / 33.60 / 36.10 | 551,190 |
| H.264 · Refresh request | 1,024 | 41.32 / 57.67 / 88.25 | 11.00 / 16.83 / 17.34 | 510,371 |
| H.264 · Refresh + limit, final | 2,048 | 37.30 / 47.75 / 67.48 | 12.69 / 16.83 / 17.49 | 312,985 |
| HEVC · Initial | 1,024 | 67.05 / 85.44 / 123.26 | 31.20 / 33.60 / 36.17 | 540,883 |
| HEVC · Refresh request | 2,048 | 41.19 / 56.98 / 92.04 | 12.53 / 16.79 / 17.35 | 540,996 |
| HEVC · Burst limit pilot | 1,024 | 37.17 / 45.82 / 60.93 | 14.57 / 16.55 / 18.07 | 314,799 |
| HEVC · Refresh + limit, final | 2,048 | 39.04 / 50.79 / 74.86 | 13.54 / 16.49 / 17.29 | 314,863 |

The smaller bursts trade some fine-edge fidelity for lower peak frame sizes. On the M4 Pro, a separate 480-frame generated round trip at the 15 Mb/s setting increased mean keyframe edge error from 1.43 to 2.38 for H.264 and from 1.02 to 2.00 for HEVC. The ID and color checks do not settle how small scrolling text looks to an owner.

### Continuous Wi-Fi and recovery

- H.264 streamed for **181.925 s** between first and last fresh presentations. Of 10,923 source frames, 10,776 encoded, 10,775 decoded and 10,773 presented. The gap between fresh frames was 16.67 / 25.00 / 29.17 ms, worst **158.33 ms**.
- 19 receiver gaps reached 100 ms. In 19 of them the corresponding host sends were within 25 ms of one another. The median spacing was 9.98 s and at least 17 phone display callbacks continued in every gap. These observations cannot distinguish radio contention, OS scheduling and QUIC queueing.
- iPhone resident memory, MiB · first 30 samples 58.50, median after warm-up 58.80, last 30 samples 58.81, peak 59.52.
- Mac resident memory, MiB · first 30 samples 45.25, median after warm-up 38.48, last 30 samples 38.30, peak 45.83.
- Phone thermal state **nominal** over 179 samples. Mac **nominal**. Outstanding host frames peaked at 3 and drained to 0. The single-frame mailbox was empty at every poll at roughly one-second resolution. Total mailbox replacements were 1.
- 361 completed Network.framework reports counted 63,073 sent IP packets, 82,221,528 transport bytes, **0 reported retransmitted bytes** and 0 application refresh requests. These counters do not expose a raw Wi-Fi packet-loss rate.
- A normal disconnect and explicit reconnect with new keys preceded an abrupt host transport stop without an application close message. The mock ledger released its one held button, with zero failures and zero remaining holds. The phone stayed active with an empty mailbox, no canvas, reset viewport and no active controller.

The [analyzer](Scripts/wifi.py) checked 1,130,881 numeric records across 18 selected connections and matched each phone report against the allowed Markdown fields and counters. The [aggregate](Benchmarks/wifi.json) contains no device identifiers, addresses, pins or raw traces. Nearview Host’s read-only preflight returned Screen Recording false, Accessibility false, event posting false. The measurements used generated frames and mock input. Live capture was skipped.
