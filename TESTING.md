# Testing Nearview

Run the [standard suite](README.md#verification) before the optional checks below. Start each command group in the repository root. Use a fresh run directory for each lab pass. Keep traces and screenshots under the ignored `.build/` directory. The optional image-quality cross-check uses NumPy. The camera analyzer also needs OpenCV.

## Mac session diagnostics

| Toolbar or Session menu | Shortcut | What to look for |
|---|---|---|
| VSync | ⌥⌘V | **Off (Lowest Latency)** is the initial setting. Choose **On (Tear-Free)** while scrolling. The Metal layer changes in place and the preference survives relaunch. |
| Show Telemetry HUD | ⌥⌘I | Compare unique source fps, actual Metal fps, RTT, estimated median software latency, codec, hardware decode, size, VSync and access. Clicks on the HUD stay local. |
| Export Session Report | ⇧⌘E | Either Mac saves a Markdown report during the session or after Stop, until the next attempt. Look for the checkmark. No clipboard or trace recording is needed. |

**Latency p50** estimates source to presentation from matching frames and clock probes. The last 300 valid samples are used at most. VSync changes start a fresh presentation timing window while cumulative counters continue. Give the HUD a couple of seconds to populate. A dash means unavailable. AVFoundation is a comparison renderer with no Metal presentation measurement or VSync control.

Find the report in `.build/reports/nearview-session-<UTC timestamp>.md` with `open .build/reports` after stopping. An app moved outside `.build/apps/` offers a save panel. Permission readings belong to the exporting app. Peer counts can trail by one exchange. Use the stopped host report for final cleanup counts. Review the [report fields](SECURITY.md#data-and-diagnostics) before sharing.

## Studio controls and typing

Run `python3 -B Scripts/simulator_controls.py --dock` on a disposable iPhone. It places the mock cursor inside the measured dock after rotation. A tap in the former Keyboard bounds must deliver exactly one primary click and leave the keyboard closed. Check the edge restore and the leave-and-reenter path. The same run opens the real keyboard with a three-finger tap and checks the Metal layer before and after each change.

Use `python3 -B Scripts/simulator_controls.py --keyboard-cycles` to present and dismiss the actual keyboard ten times. Alternate the dock and three-finger shortcut, tap the system C key, double-tap Command, then dismiss with the lock held. Require ten ordered text/down/up triples at the mock host, no extra events, a clean ledger, and unchanged drawable dimensions on both sides of each dismissal. XCTest waits for animations between these taps.

Run `python3 -B Scripts/simulator_controls.py --rapid` separately on an idle Mac, then repeat with `--dark --accessibility-type --reduce-motion`. [The native probe](Tests/Fixtures/Simulator/RapidKeyboardProbe.swift) sends ten immediate reversals and ten reopens across genuine editor resignations. The test checks actual focus, committed text, a locked Command chord, the release ledger and stable native dimensions on each callback, bracketed by real software-key taps. Measure the initial open separately from each repeated request. Use `--pan-probe` for restoration, pointer alignment, CPU and display-link timings. Keep any video recording separate from the timing run. Use `--audit` in both appearances to open Audio, Clipboard and Report separately, then check macro entry and keyboard clearance.

Run `python3 -B Scripts/simulator_controls.py --p2p` for setup. Repeat with `--dark --accessibility-type --reduce-motion` on the default model and with `--model 'iPhone SE 3rd generation'`. The [setup test](Tests/Fixtures/Simulator/Gestures.swift) uses an in-memory identity. It checks camera fallback, invalid codes, saved relay drafts, both orientations and Settings after dismissal. Both device IDs must show all eight groups together between the fixed controls. Scroll to the comparison hint and check that the actions remain reachable. Inspect the cancellation and save paths separately before removing the disposable Mac.

If Xcode reports a missing animation-completion notification, check the recorded screen and the test runner’s wait before attributing the delay to editor focus. Record the timeout and rerun on a fresh device. Keep the accessibility audit, the first-character timing limit and all keyboard edge assertions enabled.

## Negotiated gestures

Build the native bridge first. Run these cases separately and keep the [device checklist](HUMAN_CHECKPOINTS.md#trackpad-on-a-paired-computer) for physical feedback, reserved iPadOS swipes and app-specific shortcuts.

    cargo test --locked --manifest-path Core/nearview-core/Cargo.toml -p nearview-core --test trackpad
    bash Scripts/swift-local.sh test -c release --filter 'trackpad|Trackpad|liveDisplayStreamSurvivesResizeSameSizeAndUnplug'
    python3 -B Scripts/simulator_controls.py --trackpad
    python3 -B Scripts/simulator_controls.py --trackpad --dark --accessibility-type --reduce-motion
    python3 -B Scripts/simulator_controls.py --trackpad --model iPad-Pro-13-inch-M5-12GB --dark
    python3 -B Scripts/simulator_controls.py --trackpad --model iPad-mini-A17-Pro --dark
    bash Scripts/check-shared.sh --apk

The [Rust tests](Core/nearview-core/tests/trackpad.rs) cover phase validation, coalescing, direction, cancellation, momentum and HID plans for multiple systems. The [Swift tests](Tests/NearviewTests/TrackpadTests.swift) also cover a rejected lease, partial posting failure and the Quartz event fields. XCUITest taps with two fingers and pinches on the real UIKit surface, then checks the mock authority and drawable. It changes the pinch target, three-finger tap and speed slider. After relaunch with a simulated Windows peer, those choices must persist and Automatic must change from Switch Spaces to Switch Windows. The same run checks the Windows keyboard strip. The [Android tests](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/PreviewTest.kt) deliver multi-pointer events through the production adapter and check both guides, shortcut strips, settings and surface identity.

The pinch tests replay 200 samples at 120 Hz. Rust checks both hosts against a local monotonic clock, including reversals, invalid samples, rapid re-entry and idle expiry. Swift records the actual Quartz key pairs on the input queue without posting to the desktop. The [Windows tests](Apps/WindowsHost/src/control.rs) interrupt each Ctrl and wheel edge and check release retries. The [Android tests](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/TrackpadTest.kt) check staggered contacts, log scale, cadence, scroll exclusion and terminal phases. A batched MotionEvent test checks that an extrapolated span of 148 dp does not override a recent 132 dp pair. A historical pair older than 16 ms must yield to current positions.

On each of six live connections, the [phone fixture](Tests/Fixtures/PeerSession/Phone.swift) also feeds synthetic contacts to the negotiated recognizer. The [test host](Tests/Fixtures/PeerSession/Host.swift) checks the exact right-click edges, diagonal scroll, cancelled window switch, Space change and subsequent keyboard input. It records events in memory so the test leaves the local desktop alone.

The iPad session test reveals the system resize handle with a short edge stroke, then drags the corner while it is visible. The app must stay in front and the backing dimensions must change. A smaller thumbnail in the app switcher cannot satisfy that check.

### Local macOS execution check

With Accessibility and event posting enabled, a temporary app drove the [host injector](Sources/HostCore/MacInput.swift) through a test lease. It used two disposable windows, a separate full-screen Space and a second test process. The public Control-arrow chords produced distinct Mission Control and App Exposé layouts. Both windows moved out of view on extended F11 and returned to their original positions. Left and right switched the active Space. Cancelling the Command-Tab sequence kept the first app active and completing it selected the second. A four-finger tap sent Fn-N and opened Notification Center. A second tap closed it, as verified by the count of visible panels without recording their contents.

A local event observer saw the primary down, drag and up, secondary and middle click edges, matching double-click counts and a two-axis pixel scroll of 17 and −26. The held ledger finished empty. A focused PDFKit test window with standard Command-equals and Command-minus menu actions stayed at 100% for a small pinch, reached 118.92% for a larger spread and returned to 100% on reversal. These observations cover the local shortcut configuration. Check individual applications, physical touch feel and Windows execution on the [device checklist](HUMAN_CHECKPOINTS.md#trackpad-on-a-paired-computer).

## Interactive video parity

After building the Apple bridge, run these commands separately so timing tests have the machine to themselves.

    bash Scripts/swift-local.sh test -c release --filter 'interactiveScheduleMatchesViewOnly|quietPeerCannotReplayTheLastVideoDelay|peerWriterBackoffUsesDistinctWrites|interactiveVideoParity|viewOnlyVideoControl|delayedApplicationACKsDoNotCutVideoRate|irohSwiftHostAndNativeRustViewer'
    cargo test --locked --manifest-path Core/nearview-core/Cargo.toml -p nearview-core input_independent_video_schedule
    python3 -B Scripts/simulator_controls.py --metal-parity
    python3 -B Scripts/simulator_controls.py --metal-parity --dark --accessibility-type --reduce-motion

Each run checks the first 60 decoded pictures separately. These cover one second of WAN codec timestamps. A cold VideoToolbox session can exceed its rate hint on a predicted frame, including a 105,896-byte attempt against a 104,400-byte limit. The [boundary test](Tests/NearviewTests/WANTests.swift) exercises rejection at that exact size. Startup permits at most one recovery, requires the rejected oversized attempt in the trace, and checks every delivered size, resolution, budget and configuration. Any recovery or additional keyframe from the end of startup through the measured phases fails the test.

The delayed-ACK test first records 90 healthy ticks in View Only at the original target. It then adds 30 ms to application video ACKs before the four measured windows and checks that the delay is applied in each one. Keep the transport, source and delay identical when comparing View Only, idle Control, moving and Trackpad. Each scenario runs four pairs. A is the full timeline in View Only. B starts in View Only, grants Control before idle, moves the pointer and uses Trackpad. Run AB, BA, BA, AB in that order. Each pair shares authenticated endpoints. Compute B minus A for the matching window medians of capture-to-decode, encode and decode. Log all four differences per metric and phase. Their median (mean of the two middle differences) must be strictly below +15, +5 and +3 ms, respectively.

The schedule balances order effects when the runner changes speed between sessions. The test checks every run for geometry, delivery, fidelity, recovery and input bounds. No runs are retried or discarded. The timing statistic measures reproducible overhead. Inspect individual differences in the log for transient stalls. The older [benchmark series](BENCHMARKS.md#interactive-video-parity) changed ACK delay at the start of idle, so its first window had a different network condition.

Compare the [measured stages and scope](BENCHMARKS.md#interactive-video-parity) with the [attended hardware checks](HUMAN_CHECKPOINTS.md#pointer-and-video-timing). The Metal test reads the actual canvas and layer on an isolated Simulator, including content scale, pixel bounds and object identity. It checks that opening the keyboard releases a drag. It then exercises Live and Compose on the native keyboard, checks repeated keys and sticky shortcuts with a mock authority, and rotates both ways without a new session. The fixed-clock relay test distinguishes fresh video delay from a retained telemetry reading. The video comparison uses a generated desktop and a mock injector. A fourth 90-tick window sends scroll and pinch through the negotiated stream, checks the resulting displacement and balanced zoom keys and repeats the same video timeline with View Only. A classified local path does not exercise a public relay.

### Local trackpad timing

Five pairs of Release runs alternated the starting build between `d90983fb` and the gesture build. The [video test](Tests/NearviewTests/InteractiveVideoTests.swift) exercised direct, relay-classified and delayed-acknowledgment connections on the same Mac. Each entry below is the median of 15 window medians in milliseconds. Capture to decode runs from F1 to F9, before presentation.

| Test window | Encode | Decode | Capture to decode |
|---|---:|---:|---:|
| Baseline with pointer movement | 9.82 | 2.55 | 53.77 |
| Updated build with pointer movement | 9.83 | 2.50 | 53.66 |
| Updated build in View Only during the fourth window | 9.85 | 2.56 | 54.57 |
| Updated build with scroll and pinch | 9.82 | 2.54 | 54.26 |

Across 210 windows and 6,667 matched frames, the HEVC stream stayed at 2476 × 1600 with a 7 Mbps target, at most two frames in flight and no extra keyframes or reconfiguration. Every active pointer window sent 90 datagrams. All per-window latency and image-quality checks passed. Across the 15 paired pointer windows, the median change in capture-to-decode time was +0.11 ms and the largest increase was 6.71 ms. The runs used a recording injector on the host input queue. They did not measure display scanout, a physical phone, public relay transit or target application response time.

## v0.3 development checks

Build the [native Apple library](Scripts/build-apple-core.sh) with `bash Scripts/build-apple-core.sh` before running Swift tests on Apple Silicon. Run `bash Scripts/check-shared.sh --apk` with the [Android SDK and NDK](Apps/AndroidViewer/README.md#build-a-debug-apk) for the Rust, binding, JVM and packaged app checks. An Apple checkout without the XCFramework can still run the private-address suite. Check that the v3 test names below actually run when qualifying a native build. The Swift peer tests bind the production UDP port 49515. Run them with the Mac listener stopped and finish one suite before starting another.

- [Peer setup](Tests/NearviewTests/PeerPairingTests.swift) and [shared vectors](Tests/Fixtures/CoreParity.json) check the invitation, policy, approval and endpoint keys. [Rust integration](Core/nearview-core/tests/p2p.rs) tests admission, reconnect and stream independence. A [loopback relay](Core/nearview-core/src/p2p/relay_test.rs) uses test-only trust roots and disables direct IP transport.
- `irohArmedViewerCycles` runs the [armed-host suite](Tests/NearviewTests/ReturnTests.swift) over v3. The [native viewer test](Tests/NearviewTests/NativeViewerTests.swift) exercises the Android-facing bridge from Swift on macOS. Both use synthetic media and an input recorder. A green run leaves real OS input, carrier routing and physical sound open for the [device checks](HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off).
- Use `python3 -B Scripts/simulator_controls.py --p2p` for the pairing form. Repeat with `--dark --accessibility-type --reduce-motion` for AX5. These runs use a disposable in-memory identity and never enroll a phone.

## Tablet windows and input

Use installed Simulator device type suffixes for `--model`. Run each job separately. The [control runner](Scripts/simulator_controls.py) creates and deletes a disposable device. Its Release fixtures use generated identities, a test screen and a recording input handler. For compact windows, use a runtime that provides a draggable window corner.

    python3 -B Scripts/simulator_controls.py --tablet-home --model iPad-mini-A17-Pro
    python3 -B Scripts/simulator_controls.py --tablet-home --model iPad-Air-11-inch-M4 --dark --accessibility-type --reduce-motion
    python3 -B Scripts/simulator_controls.py --tablet-session --model iPad-Pro-13-inch-M5-12GB
    python3 -B Scripts/simulator_controls.py --rapid --model iPad-Air-11-inch-M4 --dark --reduce-motion
    python3 -B Scripts/simulator_controls.py --keyboard-cycles --model iPad-Air-11-inch-M4
    python3 -B Scripts/simulator_peer.py --model iPad-Air-11-inch-M4

The Home case covers saved and nearby cards, scanning without a camera, invalid paste recovery, ID review and Settings. After closing the keyboard and rotating, check the visible destructive label in both forms. A button can still appear hittable to XCTest while its pixels are covered. Cancel the confirmation and verify that both computers remain. Shrink the window with an unfinished code. Review should report a malformed code. An empty field means the draft was lost.

The session case checks Metal, input projection, hardware key events, the software keyboard and all four rotations. The narrow-window checks measure the Home emblem and session status beside the system window controls. Tap the status to open and close Stats after resizing. The [live peer fixture](Tests/Fixtures/PeerSession/Phone.swift) also resizes an actual streaming iPad window, checks receiver continuity and exercises foreground returns. Reserve the host port for that test.

On Android, run `bash Scripts/check-shared.sh --apk`. The [activity tests](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/ActivityTest.kt) include enrollment and wake recovery. The [configuration test](Apps/AndroidViewer/app/src/uiTest/kotlin/local/nearview/viewer/OrientationTest.kt) checks the same Activity, worker and surface through window changes. [Compose and input checks](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/PreviewTest.kt) exercise widths around 600 dp and motion events. The [APK audit](Scripts/check-android-apk.py) checks the packaged manifest, permissions, ABIs and native libraries. Finish with the [hardware checklist](HUMAN_CHECKPOINTS.md#tablets-and-foldables).

## Multi-device pairing and computer discovery

The [host regressions](Tests/NearviewTests/DesktopExperienceTests.swift) check empty, migrated, connected and removed records, one sheet coordinator, platform copy and initial preview selection. The [live tests](Tests/NearviewTests/ReturnTests.swift) exercise a second enrollment during playback, a seven-second human approval delay, a blocked concurrent session, a View Only handoff and held-input release. [Peer pairing](Tests/NearviewTests/PeerPairingTests.swift) renders the real dark-mode host card at 1× and 2×, compares Core Image output with a private test pasteboard and enrolls three viewers through the production phone and desktop model.

On macOS, `bash Scripts/check-shared.sh --apk` also sends an expired [golden vector](Tests/Fixtures/CoreParity.json) rendered by SwiftUI to Android’s production luminance decoder. The [Android activity tests](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/ActivityTest.kt) check its exact bytes, fingerprint and platform at the vector’s reference time. The ignored temporary frame is removed on exit. No camera is required. See the [attended checks](HUMAN_CHECKPOINTS.md#one-scan-and-three-viewers) for optical focus, haptics and the physical handoff.

A local ARM64 AOSP 35 run used the assembled dual-ABI APK. An image-backed camera delivered the dark SwiftUI card through [Camera2](Apps/AndroidViewer/app/src/main/kotlin/local/nearview/viewer/PairCamera.kt). **Scan QR** enrolled Mac and Windows PC profiles. **Paste Code** enrolled Linux PC and Computer profiles. All four were synthetic identities on a loopback Swift host. Both IDs matched before each approval, and each card survived relaunch. The same run exercised camera denial, **Open Settings** and invalid entry. Replay, expiry and cancelling a replacement preserved the saved pairing. After **Forget Computer**, the list stayed empty on relaunch.

A separate Release XCUITest ran the shipping iPhone entry point in a disposable Simulator. After checking the camera-unavailable message, it entered the decoded dark-mode QR text in **Paste Code**. Both displayed IDs matched before a direct-only test host approved the request. The sheet closed and **Connect** appeared. The saved card and both IDs survived relaunch. Removing the test host left the list empty after a second relaunch.

Build the native fixtures and run them one at a time on a logged-in Mac. Each uses generated content and disposable pairing records. The host fixture clicks the dashboard controls and checks cancellation, removal and reload. The status item and **Session** menu open the same pairing sheet in Ready and Live. Check ⇧⌘N, View Only and Stop from the fixture’s own menus. The desktop viewer checks two saved computers and verifies that Escape restores the selected route even with only one saved computer.

    python3 -B Scripts/build-local.py --fixtures NearviewHost NearviewMac
    .build/fixtures/NearviewHost --fixture --studio --ready --verify-layout --device-actions --pair
    .build/fixtures/NearviewHost --fixture --studio --session --viewing --multi --verify-layout --pair
    .build/fixtures/NearviewHost --fixture --studio --session --viewing --multi --verify-layout --pair --session-menu --menu-stop
    .build/fixtures/NearviewHost --fixture --studio --session --multi --verify-layout --session-menu --menu-stop
    .build/fixtures/NearviewHost --fixture --studio --ready --multi --large --pair --approval
    .build/fixtures/NearviewMac --fixture --studio --ready --verify-layout --sheets
    .build/fixtures/NearviewMac --fixture --studio --ready --single --verify-layout --sheets

## v0.2 companion checks

The Swift suite negotiates each wire revision, round-trips QR data, verifies a one-use enrollment proof and exercises approval, refusal, expiry and route switches. It tests native planar and packed PCM assembly, multi-block capture bursts, stereo Opus, a bounded jitter buffer, independent 120 ms media stalls, silence beyond the QUIC idle timeout and AVAudioEngine offline rendering. The quiet-screen test requests one recovery IDR without a new capture. Clipboard cases use two uniquely named, disposable AppKit boards or in-memory channels. No test needs the general pasteboard.

Run `python3 -B Scripts/check-compatibility.py` with the local v0.1.0 tag, the v0.2 baseline at `10cd86c0b9e1`, the WAN baseline at `7a17337dfe2a` and the frozen v0.2.0 and v0.3.0 tags. The driver builds unmodified historical libraries and the working sources in separate temporary directories. Twenty hardware loopbacks exercise each codec in each direction against each peer. Each requires 60 decoded frames, View Only and the expected legacy capabilities. The WAN baseline also checks audio and feedback without the newer sharing messages. No branch switch or fetch occurs.

[Return tests](Tests/NearviewTests/ReturnTests.swift) drive five pause/return cycles, a timeout, a manual reconnection and a terminal Stop on one bound listener. For the final Stop on LAN and iroh, the viewer sends another key after the host releases its ledger. The test holds the teardown callback open for 75 ms to expose the race. The viewer must receive the terminal notice and cancel its return intent. The tests also check clipboard consent, video and audio restart, peak capture count, port reuse and refusal of an old generation. [Audio tests](Tests/NearviewTests/AudioTests.swift) feed variable planar CoreMedia buffers through native Opus and pinned QUIC to an offline AVAudioSourceNode at 48 and 44.1 kHz. They measure stereo separation and check both ends of the report. Real speakers, ScreenCaptureKit permissions, physical input cleanup and cellular transitions need [owner checks](HUMAN_CHECKPOINTS.md#return-and-audio-check).

[Interactive tests](Tests/NearviewTests/ReturnTests.swift) also exercise a single approval over five LAN and direct returns, manual reconnection, display replacement, opt-out, permission loss, explicit View Only and Stop. The recording injector must receive every expected release. [Clarity tests](Tests/NearviewTests/ClarityTests.swift) exercise three live presets, the unnegotiated fallback, bounded still pictures, decoded edge error, report fields and 2× and 3× pixel alignment. [WAN tests](Tests/NearviewTests/WANTests.swift) replay ±25 ms cellular variation and modeled queue pressure as separate cases. A 60 Hz producer on a 24 Mb/s link also checks that in-flight frames do not block the climb from 7 to 20 Mb/s. The three historical benchmark profiles keep their original schema.

## WAN and LAN comparison

The [WAN tests](Tests/NearviewTests/WANTests.swift) replay direct cellular, bursty high-RTT and stepped links with a fixed seed and nine additional deterministic sequences. They also hold a real QUIC video callback during synthetic input, Opus and lease cleanup. The hardware check inspects both codecs, rejects oversized refinements and verifies that the next motion has room. A separate presentation test withholds a drawable callback and replaces 99 obsolete frames.

For a model-only replay, run `swift run -c release nearview-lab wan` and read `.build/wan.json`. To repeat the [paired comparison](BENCHMARKS.md#wan-control-and-lan-parity), run the following in the project root without concurrent hardware tests. Use a fresh output folder on each run. These commands leave previous measurements alone.

~~~sh
set -e
repo="$PWD"
mkdir -p .build
out="$(mktemp -d "$repo/.build/wan-compare.XXXXXX")"
mkdir "$out/reference"
git archive 10cd86c0b9e1 | tar -xf - -C "$out/reference"
(
  cd "$out/reference"
  swift build -c release --product nearview-lab
)
swift build -c release --product nearview-lab --scratch-path "$out/current"
(
  cd "$out"
  python3 -B "$repo/Scripts/wan.py" \
    --baseline "$out/reference/.build/release/nearview-lab" \
    --candidate "$out/current/release/nearview-lab"
)
~~~

The [comparison driver](Scripts/wan.py) validates both trace streams, balances trial order and emits numeric aggregates at `$out/.build/wan-report.json`. The saved [WAN aggregate](Benchmarks/wan.json) feeds `python3 -B Scripts/results.py --rebuild`. Run `python3 -B Scripts/verify-report.py` to verify the generated tables. A passing loopback result does not rule out regressions on a particular radio or display.

For repeatable one-clock measurements using generated pixels and tones, run

```sh
swift build -c release --product nearview-lab
lab="$(swift build -c release --show-bin-path)/nearview-lab"
python3 -B Scripts/companion.py "$lab"
python3 -B Scripts/audit.py .build/companion-host.jsonl .build/companion-viewer.jsonl
python3 -B Scripts/analyze.py .build/companion-host.jsonl
```

The runner checks the two redacted traces after every trial and leaves the final pair and numeric aggregates under `.build/`. It requires one settled update, at least 65 unchanged callbacks, zero additional video units and immediate state wake. A synthetic clipboard canary is checked in memory. The final pair can be silent. For a single audio run use `"$lab" companion 180`, optionally with `--hevc`. See the [paired results](BENCHMARKS.md#v02-audio-text-and-idle-video) for denominators and timing bounds.

The analyzer reports host idle intervals in milliseconds relative to that trace’s origin, coded bytes and average bits per second for each state. It subtracts only documented idle intervals from gaps on the same clock. A separate viewer trace can show gaps during a motionless screen. Compare with the host’s state before interpreting those gaps as freezes.

The active HUD and Session Report distinguish audio blocks captured, encoded and decoded, recent buffer depth, observed drops, refinement count, idle entries and average video rates. Trace records for text use four coarse size buckets. Reports include a transfer count. No audio samples, text, macros or hashes should appear. Mute clears the viewer buffer. End the session before testing a different host audio setting.

## Synthetic lab checks

Build the native lab and run a mock interactive session without enabling desktop capture or Accessibility. VideoToolbox, IOSurface, Metal and loopback networking must be available.

```sh
python3 Scripts/check-project.py
python3 Scripts/build-local.py
(
set -e
repo=$PWD
mkdir -p .build/repeat
mkdir .build/repeat/checks
cd .build/repeat/checks
lab="$repo/.build/native/nearview-lab"
"$lab" media 180
"$lab" network 120
"$lab" pipeline
"$lab" render
"$lab" viewport
"$lab" input
"$lab" interact 101
"$lab" privacy
"$lab" revoke
"$lab" faults 600
"$lab" impaired 1200
"$lab" impaired 1200 --protected
python3 "$repo/Scripts/analyze.py" .build/interactive.jsonl
)
python3 Scripts/audit.py --local-research
python3 -m unittest discover -s Scripts -p 'test_*.py' -q
python3 Scripts/quality.py
python3 Scripts/camera.py --self-test
```

For the full matrix, see [reproduction steps](BENCHMARKS.md#reproduce). To compare presentation timing and recovery, keep the test window visible and run the following commands after the native build. The `ready` sequence waits for the first reported picture. Use `--check-goals` to require the scrolling targets of 22 ms median and 28 ms p95.

```sh
.build/native/nearview-lab --help
(
set -e
lab="$PWD/.build/native/nearview-lab"
mkdir -p .build/repeat
mkdir .build/repeat/stream
cd .build/repeat/stream
"$lab" bench 60 --smoke
"$lab" soak 600
)
python3 Scripts/latency.py visible .build/repeat/visible
python3 Scripts/latency.py scrolling .build/repeat/scrolling
python3 Scripts/latency.py ready .build/repeat/ready
python3 Scripts/latency.py recovery .build/repeat/recovery
```

## App bundles and isolated previews

The product check verifies Mac signatures, expected symbols, fixture exclusions and Git-visible files. It uses Catalyst for the phone cross-check. Use `python3 -B Scripts/check-products.py --mac-only` with just the two Mac bundles.

~~~sh
python3 Scripts/build-local.py --rebuild
python3 Scripts/bundle.py
python3 Scripts/build-local.py --rebuild NearviewPhone
python3 Scripts/check-products.py
~~~

For local previews only, build the separate fixture targets. Run from the project root. Preview images and traces stay under `.build/`. The production executables have no fixture switch. The Mac viewer fixture uses a generated localhost stream and checks the toolbar, menu, reports and Escape. Its simulated permission readings go only to `.build/fixture-reports/`.

~~~sh
python3 Scripts/build-local.py --fixtures
.build/fixtures/NearviewHost --fixture --session
.build/fixtures/NearviewMac --fixture --session
.build/fixtures/NearviewMac --fixture --session --avfoundation --hevc
python3 Scripts/build-local.py --fixtures NearviewPhone
python3 Scripts/catalyst-preview.py
.build/catalyst-fixtures/NearviewPhone.app/Contents/MacOS/NearviewPhone --fixture
~~~

### Unsigned physical-target build

The following builds for the iPhone SDK without deploying, signing or selecting a personal team. Run the Mac and Catalyst commands above first. The product check verifies camera and audio symbols, hardware decoder linkage and fixture exclusions. Hardware readback still requires a real device.

```sh
xcodebuild -project Nearview.xcodeproj -scheme NearviewPhone -sdk iphoneos \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$PWD/.build/unsigned" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  -disableAutomaticPackageResolution build
python3 -B Scripts/check-products.py --iphoneos
```

## Simulator

Run from the project root on Apple Silicon with Xcode and the iOS 27.3 Simulator runtime installed.

```sh
xcrun python3 -B Scripts/simulator.py
xcrun python3 -B Scripts/simulator.py --model 'iPhone 17e'
xcrun python3 -B Scripts/simulator.py --model 'iPhone 17e' --large-type
xcrun python3 -B Scripts/simulator.py --model 'iPhone 17e' --accessibility-type
xcrun python3 -B Scripts/simulator_controls.py
xcrun python3 -B Scripts/simulator_controls.py --audit
xcrun python3 -B Scripts/simulator_controls.py --audit --accessibility-type --dark --reduce-motion
```

Each default streaming run creates a fresh iPhone, tests both production configurations and the isolated stream, then removes the temporary device. Xcode signs the Simulator viewers ad hoc without a team or provisioning profile. The runner checks the simulated application identifier so saved-device lookup can use the fresh simulated Keychain. The stream fixture uses in-memory identity storage and stays unsigned. H.264 runs in light appearance and HEVC in dark. The fixture rejects production loopback, verifies a Core Image QR round-trip and checks address entry, decoded tone energy, metadata, visible frame markers, zoom and rotation. A command from the isolated driver enables a mock input ledger only after View Only checks. It then checks the Dev bar, snippet persistence and order, one refinement, idle suppression, input wake and an opaque shield with Cmd held. While local settings and macro editing are active, the input model receives simulated keyboard, pointer and shortcut events. None may reach the send path. The system camera, real tunnel and host desktop are outside the fixture.

The separate Release XCUITest taps the actual settings and Dev bar controls using a test-only input authority. It verifies volume, mute and one-sided text consent, 44 pt key targets, sticky Ctrl+C, Enter, a new snippet, landscape arrows and Disconnect with Cmd held. It types the snippet across portrait and landscape, moves the caret with a local Command–Right Arrow and checks the field’s accessible label after rotation. Both the active field and Disconnect must stay tappable above the software keyboard when present. Both larger-type runs apply Increase Contrast only to a disposable device. Use `--large-type` for the largest standard Dynamic Type size and `--accessibility-type` for the maximum accessibility size.

The additional `--audit` runs save native screenshots and check touch targets, clipping, contrast and accessible descriptions. These runs require the Simulator software keyboard. The editor audit rotates with the snippet field already active. It checks for a visible landscape keyboard, reserves its full area and prediction strip through Command–Right Arrow, then requires the next character to arrive in the same field without another tap. While typing it asserts the individual field names, since blank system prediction buttons supply no descriptions. The mock app checks UIKit's effective AX5 and Reduce Motion settings when requested. These checks do not exercise spoken VoiceOver or a physical keyboard.

The runner prints the results directory under `.build/ios-pass/`. Screenshots stay local. The [v0.2 results](Benchmarks/ios-simulator-v02.json) and [original v0.1 results](Benchmarks/ios-simulator.json) retain measurements, layout coordinates and status only. Use `--build-only` to skip launching or `--device <Simulator-UDID>` for an existing disposable Simulator. The latter leaves the Release build there and skips production screenshots.

## Attended Wi-Fi benchmark

Keep the Mac and iPhone unlocked on the same private Wi-Fi subnet. Stop other Nearview shares first. Install the [regular viewer](README.md#physical-iphone-setup). Set `PHONE_UDID` to the hardware identifier in Xcode’s Devices and Simulators window. Use `--interface` with the Wi-Fi interface name if it differs from the default. The [driver](Scripts/device.py) signs a separate `.checks` app. The [gesture test](Scripts/device_gestures.py) also provisions a temporary XCUITest runner. Allow Local Network on the test app if prompted. These use Apple development signing resources.

```sh
python3 -B Scripts/build-local.py NearviewLab
python3 -B Scripts/device.py --device "$PHONE_UDID" --install
for codec in h264 hevc; do
  for mode in check measure measure; do
    python3 -B Scripts/device.py --device "$PHONE_UDID" --run "$mode" --codec "$codec" || break 2
  done
done
for mode in background stop endurance; do
  python3 -B Scripts/device.py --device "$PHONE_UDID" --run "$mode" || break
done
python3 -B Scripts/device_gestures.py --device "$PHONE_UDID"
python3 -B Scripts/device.py --device "$PHONE_UDID" --uninstall
```

Each run prints a directory name under `.build/reports/`. Analyze one with `python3 -B Scripts/wifi.py --session .build/reports/<printed-directory>`. Keep the raw files private. The [published aggregate](Benchmarks/wifi.json) also includes the pre-fix experiments. Raw replay requires a local session index and the matching private traces. The release contains only aggregates. Uninstall removes only the test viewer and reopens the regular app. Test enrollment never pairs the regular app.

## Shared core and Android

Run `bash Scripts/check-shared.sh` for the [shared workspace](Core/nearview-core/README.md) and [Android JVM checks](Apps/AndroidViewer/README.md). Use `--apk` only after installing the specified platform, build tools, NDK and Rust targets. A Mac run additionally requires the same Swift toolchain and hardware video encoder used by the Apple tests. Generated bindings, native libraries, desktop test results and previews remain ignored.

| Check | What it establishes |
|---|---|
| [Golden vectors](Tests/Fixtures/CoreParity.json) | Swift and Rust process all 37 kinds at every split, reject 15 invalid streams, check legacy and multi-relay codes, display bodies and viewport projection, and agree on enrollment, held releases, prediction recovery, path estimates, pacing budgets and a 21-step LAN to WAN and back trace |
| [Swift peer](Tests/Fixtures/CorePeer/CorePeer.swift) and [Rust driver](Core/nearview-core/src/session/swift_peer.rs) | Loopback tests cover fresh display IDRs without loss of Opus, pinned QUIC, wrong-leaf rejection in each direction, enrollment, a legacy peer, attended H.264 and HEVC sessions, stale shares, revocation, reapproval and input cutoffs. The armed host emits real video and Opus from generated content. The viewer inspects coded samples and acknowledges them. Input is mock only |
| [Swift binding](Tests/Fixtures/Bindings/Smoke.swift) and [Kotlin binding](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/BindingTest.kt) | The standalone Swift executable and desktop JNA each load the built bridge and exercise identity and private-endpoint validation |
| [JVM and native graphics tests](Apps/AndroidViewer/host-tests) | API 35 source compilation and layouts, API 28, 29 and 35 secure startup with missing and simulated key storage, pairing review and cancellation, encrypted restore, corruption and reset, input and session policies, audio queue and route logic, macro validation and QR filtering |
| [Android media](Apps/AndroidViewer/host-tests/src/test/kotlin/local/nearview/viewer/AndroidMediaTest.kt) | API 28 and 35 simulated codecs exercise H.264 and HEVC buffer coalescing, dependency recovery, software exclusion, PCM priming, partial writes, mute and output route loss |
| [Endpoint tests](Core/nearview-core/tests/p2p.rs) and [local relay](Core/nearview-core/src/p2p/relay_test.rs) | Reject unknown keys and spent credentials, cycle one armed host, hold video while delivering Opus and control, close and rebind, then disable direct transports, test an unreachable first origin, stop the selected relay during an input grant, reject the stale grant, reconnect in View Only on the surviving local TLS relay, use the same approval to issue a fresh grant, verify an empty ledger and reject the old epoch again, then receive audio and Stop |
| [Apple return](Tests/NearviewTests/ReturnTests.swift) and [native viewer](Tests/NearviewTests/NativeViewerTests.swift) | A synthetic Mac publisher sends real video and stereo Opus to Swift and Rust viewers. Verify hardware decode on the test Mac, mock input and releases, both unapproved View Only and approved Interactive rejoin and rejection of stale sharing state |
| [APK verifier](Scripts/check-android-apk.py) | Validate actual manifest and permissions, DEX, generic signature, ABI, 16 KB alignment, matching bridge exports and privacy inside the final archive |
| [Bridge check](Scripts/bridge_audit.py) | Match generated Kotlin and Swift external declarations. The NDK build checks CPU, load alignment and all expected dynamic definitions in each stripped shared library |
| [Dependency audit](Scripts/audit-core-licenses.py) | Permissive core closure and a named UniFFI 0.33.0 MPL-2.0 exception in the bridge and generator. Use `--strict` to see the unresolved permissive-only constraint |

For full Apple checks on Apple Silicon with Xcode, install Rust 1.91 or newer, add the three targets and generate the framework **before opening Xcode or resolving SwiftPM**. Without this local dependency, legacy builds remain available and the native suite is conditional. Confirm the native return and viewer tests appear in the output.

```sh
rustup component add llvm-tools-preview
rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
bash Scripts/build-apple-core.sh
bash Scripts/swift-local.sh test -c debug
bash Scripts/swift-local.sh test -c release
python3 -B Scripts/check-compatibility.py
xcrun python3 -B Scripts/simulator_controls.py --p2p
xcrun python3 -B Scripts/simulator_controls.py --p2p --dark --accessibility-type --reduce-motion
python3 -B Scripts/simulator_peer.py
```

The [v3 Simulator check](Scripts/simulator_peer.py) needs a reachable private interface, the matching simulator runtime and a free UDP port 49515. Select another installed device with `--model` and `--runtime`. The check creates a disposable iPhone, compares the temporary keys, verifies an initially View Only share, one local test approval, six clean input ledgers, decoded Opus and Metal completions, switches generated displays four times and quality six times around five foreground returns and requires a terminal Stop. It uses generated content and in-memory identities. No screen recording, phone signing or public relay is needed.

The [Android preview](Apps/AndroidViewer/README.md#build-a-debug-apk) was linked with SDK 35 and NDK 27.2.12479018 for arm64-v8a and x86_64. The package audit checks both stripped bridges, including all generated entry points. The JVM suite loads the desktop bridge. Lint and native graphics checks complement that suite. An earlier v0.3 [ARM64 emulator pass](Apps/AndroidViewer/README.md#android-35-emulator-check) ran both APK variants against the synthetic Mac host. The v0.3 physical iPhone no-VPN session passed owner testing. Android radios, physical hardware codecs, speaker output, live input and real network handoff remain [owner checks](HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off). The private overlay fixture sets a policy on loopback. The v3 relay test uses a local test server, a temporary CA in the test endpoints and no public lookup.

### v0.4 verification

Build the Apple bridge first. Run each UI check on a disposable device. The iOS production target contains no fixture entry points.

~~~sh
python3 -B Scripts/simulator_controls.py --metal-parity
python3 -B Scripts/simulator_controls.py --metal-parity --dark --accessibility-type --reduce-motion
python3 -B Scripts/simulator_controls.py --metal-parity --model 'iPhone SE 3rd generation' --dark --accessibility-type --reduce-motion
python3 -B Scripts/simulator_controls.py --metal-parity --model 'iPhone 18 Pro Max' --dark --accessibility-type --reduce-motion
python3 -B Scripts/simulator_controls.py --pan-probe
python3 -B Scripts/simulator_controls.py --pan-probe --dark --accessibility-type --reduce-motion
~~~

The [drawable test](Tests/Fixtures/Simulator/Gestures.swift) compares the actual layer and view identities with the window in backing pixels through approval, pause, zoom, HUD, collapse, the software keyboard, Compose and Rotate. The [pan probe](Tests/Fixtures/Simulator/PanProbe.swift) checks interruptions and reports display callbacks during idle, visible travel, all keyboard transitions and Trackpad reversals. Each group gives count, median, p95, maximum milliseconds and the number of callbacks exceeding 1.5 times the idle median. Callback times measure event scheduling. They cannot establish physical input-to-photon delay. The [Metal readback test](Tests/NearviewTests/ClarityTests.swift) checks crop alignment and the exact letterbox color on a shared offscreen target. It also renders single-pixel checks from a 2476 × 1600 frame into an odd 1179 × 1437 target and verifies every pixel, including across row boundaries.

Use the host fixture with **--fixture --session --local-clicks --panel-stop** and the Mac viewer with **--fixture --session --displays --local-clicks --pacing**. These switches belong only to the [isolated fixtures](Tests/Fixtures/Shared/DesktopPreview.swift). They exercise local controls without granting production access.

The APK path also runs **:app:lintDebug** and the native-graphics activity and Compose tests. Inspect their local captures under the Android app’s build/previews folder. See the separate [AOSP 35 device check](Apps/AndroidViewer/README.md#earlier-v04-android-playback-and-input-check) for measured surface bounds, real IME clearance and input cutoffs. Physical MediaCodec throughput and third-party keyboards remain device checks.

Run `python3 -B Scripts/simulator_controls.py --precision` and repeat with `--dark --accessibility-type --reduce-motion`. Use `--p2p --audit` for the relay editor. The fixtures use generated pixels, in-memory identities and a mock injector. The [stream tests](Tests/NearviewTests/DisplayTests.swift) check a single still picture per display, active-screen removal, negative logical origins, bounded scaling, real hardware loopback, Opus progress and control cleanup. The stream-update recorder verifies API ordering without capturing the desktop.

The LAN checks above cover both directions through v0.3. For direct sessions, `python3 -B Scripts/simulator_peer.py --v03` builds the local v0.3.0 tag and its own native bridge in a separate temporary directory. First build the current bridge and cache the locked Rust dependencies. The comparison uses offline Cargo, two disposable simulators and the v0.3.0 single-display assertions against each host. Each direction requires fresh pairing, Opus, Metal, five View Only returns and a terminal Stop.

With a locally built iroh-relay 1.7.0 executable, `python3 -B Scripts/check-relay.py` checks the example schema and an isolated manual TLS configuration on ephemeral ports. The [owner checklist](HUMAN_CHECKPOINTS.md#v04-live-displays-relays-and-mobile-input) covers what requires physical devices and public infrastructure.

## Windows and Android packaging

Run the [native Windows checks](Apps/WindowsHost/README.md#build-from-a-checkout) on x64 Windows. The [Windows workflow](.github/workflows/windows-host.yml) uses MSVC and the static C runtime. It checks a headless D3D11 context and the native H.264 encoder when installed. The Local Wi-Fi tests require a private network interface and exclusive use of UDP 48515 on Windows. They exercise pairing and sharing on the same fixed port as the release app. Check a downloaded artifact with `python3 -B Scripts/check-windows-zip.py nearview-host-windows.zip` from a checkout of the same revision. The check reads the archive without executing the program. It verifies the GUI binary, required API names, package inventory and notices. Compare the digest against the job log. Use the [hardware checklist](Apps/WindowsHost/README.md#hardware-acceptance) for graphics drivers, desktop switches, audio and physical input.

Follow the [Android release checks](Apps/AndroidViewer/README.md#release-builds) for both build variants. Test the signed minified package on an isolated device. Pair using **Scan QR** and **Paste Code** in separate runs. Compare both fingerprints and confirm **Windows PC**, View Only and fresh video after a resize. Relaunch and check the saved computer. Exercise the [relay kit](Deploy/iroh-relay/README.md#local-checks) on loopback before a separate external connectivity check.

## Local source handoff

Run `python3 Scripts/handoff.py` in the reviewed Git checkout when the index matches the working tree and there are no untracked project files. It checks the source inventory, extracts a fresh copy, verifies the benchmark report, reruns Python tests, rebuilds the lab and both Mac apps and checks their signatures before replacing `.build/handoff/Nearview-v0.5-dev-source.zip`. Verify with `(cd .build/handoff && shasum -a 256 -c Nearview-v0.5-dev-source.zip.sha256)`. The local source ZIP includes the checked wrapper and Cargo lockfile. Its isolated rebuild covers the Apple tools. Run the shared checks separately. The ZIP omits toolchains, private traces, reports, signing records, build products and Git history.

## Public release checks

The [Windows workflow](.github/workflows/windows-host.yml) builds and verifies the x64 ZIP. The [Apple and Android workflow](.github/workflows/ci.yml) verifies the mobile packages and Mac apps. Both support manual runs on `main`. Confirm the commit on both runs before downloading the Windows ZIP. Compare the downloaded ZIP with the workflow digest and run `python3 -B Scripts/check-windows-zip.py` with its path.

For v0.5.0, publish the verified Windows ZIP, the locally signed Android Release APK and their SHA-256 manifest. Keep the signing files local. Check the APK signature and permissions, then verify the downloaded release files against the manifest. Apple users build this version from source. The AltStore feed continues to list the older unsigned iPhone archives.

## Private release rehearsal

The [legacy release workflow](.github/workflows/release.yml) handles the earlier seven-file distribution format and stays disabled on public repositories. Both tag pushes and manual runs require a private repository, a tag that points into main history and an exact marketing version. A checkout with full history is required for the compatibility checks. Only the publication job has repository write permission. GitHub supplies the default token. Release builds need no Apple certificate, provisioning profile, team setting or custom secret. The Android runner creates a disposable debug key.

For a new version, update the generated project and its version checks. From the repository root, use empty output directories and a UTC release date. The [source generator](Scripts/update-altstore-source.py) takes the bundle version, build, minimum OS, permissions and size from the actual unsigned IPA. Its [AltStore v2 metadata](https://faq.altstore.io/developers/make-a-source) lists every usage description and requires an empty entitlement set. A signature, entitlement section, extra app, profile, unexpected library or missing hardware decoder symbol fails verification.

```sh
tag=v0.3.0
bash Scripts/build-apple-core.sh
bash Scripts/check-shared.sh --apk
python3 -B Scripts/release.py "$tag" --phone-only --out .build/phone
ipa=".build/phone/NearviewPhone-$tag-unsigned.ipa"
python3 -B Scripts/update-altstore-source.py --ipa "$ipa" --tag "$tag" \
  --date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --description "Release notes for this version"
NEARVIEW_IPA="$ipa" python3 -B -m unittest discover -s Scripts -p 'test_altstore.py'
python3 -B Scripts/release.py "$tag" --out .build/rehearsal
```

To reproduce an existing entry, omit the date and description. Different Xcode versions can produce different sizes. Main CI checks all four packages with `--preflight` using the current app version. When it is newer than the feed, CI verifies the unsigned IPA and the archived feed separately. For a matching version, CI reports any hosted byte-count difference. Preflight leaves the checked-in feed unchanged. A legacy publication build must match it byte for byte, including the prior versions.

The [CI workflow](.github/workflows/ci.yml) runs the Android and Apple checks in parallel. Android uses an installed 27.x NDK and installs missing SDK components only when necessary. Its result includes the SHA-256 of the verified standard APK. Apple builds all three native slices before resolving the Swift package, requires the live v3 tests and checks legacy interop. Packaging verifies the incoming hashes from both jobs. The legacy publisher requires an annotated tag and a private repository.

The release has seven files. The checksum list covers the unsigned phone IPA, both ad-hoc Mac ZIPs, the debug-signed preview APK, the source JSON and the PNG. The publisher compares the downloaded list with the one produced by the build, then checks every download. For an independent check, use the matching revision with the Android SDK, NDK 27.x and Rust toolchain available. The verifier also needs the generated bindings from `bash Scripts/generate-uniffi-bindings.sh` or the shared check above.

```sh
gh release download "$tag" --dir .build/download
python3 -B Scripts/release.py "$tag" --verify --out .build/download
(cd .build/download && shasum -a 256 -c SHA256SUMS.txt)
```

See [v0.3.0 installation](README.md#install-v030) for the archived feed and file import options. The package checks establish the hardware requirement in the device build. Actual hardware-use readback needs a connected iPhone.
