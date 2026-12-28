# Nearview

Nearview is an open-source, productivity-first remote desktop for Mac and iPhone. It targets ultra-low latency for reading code, editing text and working on a trusted local network. The host shares one window or display with one viewer at a time.

**v0.1.0** supports attended sessions on Apple devices. Live Mac-to-iPhone viewing and interactive control have been confirmed in use. The timing results below come from separate, repeatable hardware tests.

[Roadmap](ROADMAP.md) · [Architecture](ARCHITECTURE.md) · [Wire protocol](PROTOCOL.md) · [Security](SECURITY.md) · [Benchmarks](BENCHMARKS.md) · [Contributing](CONTRIBUTING.md)

## How a frame gets to the viewer

ScreenCaptureKit captures the selected source. VideoToolbox encodes H.264 or HEVC in hardware. Network.framework carries video, control and input over QUIC with mutual TLS. The viewer decodes with VideoToolbox and presents through Metal. Bounded queues let the viewer show the freshest available decoded frame when it falls behind.

## Measured over Wi-Fi

**Apple M4 Pro → iPhone 18 Pro Max** at 1920 × 1080, 60 fps, H.264 RealTime and a 15 Mb/s starting ceiling. Both devices reported hardware acceleration.

| Measurement | Result |
| --- | ---: |
| Median software response | **37.30 ms** |
| p95 / p99 software response | 47.75 / 67.48 ms |
| Median hardware encode / decode | 4.77 ms / 2.13 ms |
| Peak sampled iPhone resident memory | 59.5 MiB |
| Unique presentations in the three-minute run | 59.21 fps |
| Stuck inputs after abrupt transport stop, mock ledger | **0** |

All 2,048 simulated H.264 actions matched a presented frame. The phone measured from a controller event to the first matching Metal presentation of a generated patch. Touch sensing, live desktop capture and panel response fall outside that interval. A [240 fps camera test](HUMAN_CHECKPOINTS.md#optional-240-fps-camera-test) remains open.

- **Periodic hitch.** The endurance run recorded 19 receive gaps of at least 100 ms, spaced about 10 seconds apart. The longest gap between fresh presentations was 158.33 ms. Apple Wireless Direct Link (AWDL) activity is one possible cause. The data cannot separate it from other radio activity, OS scheduling or QUIC queueing.
- **Presentation delay.** Metal submission to reported presentation took 12.69 ms at the median. GPU work took about 0.75 ms. The next experiment is to measure how submission timing lines up with display refresh. The entire interval cannot be assumed recoverable.

See the [hardware results and methods](BENCHMARKS.md#physical-iphone-18-pro-max-over-real-wi-fi) for stage distributions, HEVC, interruptions and recovery.

## Who can control the Mac?

- The host must be present and start each share. Sessions begin **View Only**. Windows and same-Mac sessions stay view only.
- Both peers verify pinned certificates with mutual TLS. Pairing alone grants no control.
- A LAN display share needs local **Allow control** approval and macOS Accessibility access. **Return to view only** revokes control. A display grant can affect the entire signed-in desktop.
- The host keeps a floating **Stop** button visible throughout sharing. Losing the indicator ends the session. System overlays can obscure the panel. Stop before leaving or locking the Mac.
- On cutoff the host refuses new input, then attempts to release held buttons, keys and modifiers from its safety ledger. A cleared ledger cannot confirm delivery to every app. See [safety limits and recovery](SECURITY.md#attended-control).

## Run locally

Use an Apple Silicon Mac running macOS 14 or later, full Xcode with its command-line tools selected, and Python 3. The [Swift package](Package.swift) has no external dependencies. Use the same version at each end.

### Mac host and viewer

Open [Nearview.xcodeproj](Nearview.xcodeproj) and run the **NearviewHost** or **NearviewMac** scheme on My Mac. To build both local app bundles from the repository root instead, run

```sh
python3 -B Scripts/build-local.py
python3 -B Scripts/bundle.py
open .build/apps/NearviewHost.app
open .build/apps/NearviewMac.app
```

### Physical iPhone setup

1. Install the iOS platform in Xcode. Add your Apple account in Xcode Settings and pair an unlocked iPhone running iOS 17.4 or later with Developer Mode enabled.
2. Select **NearviewPhone → Signing & Capabilities** and keep automatic signing enabled. The [shared defaults](Apps/PhoneViewer/Signing.xcconfig) use `com.example.nearview.ios` and a blank team. Put your Personal Team ID and a unique bundle ID in the ignored file `Apps/PhoneViewer/Signing.local.xcconfig`. Replace both example values.

   ```xcconfig
   DEVELOPMENT_TEAM[sdk=iphoneos*] = YOURTEAMID
   PRODUCT_BUNDLE_IDENTIFIER[sdk=iphoneos*] = com.example.yourname.nearview
   ```

3. Choose the **NearviewPhone** scheme and the physical phone, confirm Xcode shows your team and bundle ID, then choose **Product → Run**. Allow Local Network access on the phone when prompted. Keep signing changes out of the shared project.

### Pair and share

1. On each device choose **Open my device code**. Enter the other device’s code and compare all eight groups in person in both directions.
2. Choose **Window → Load sources** on the host. Grant Screen Recording and relaunch if macOS asks. Select a harmless window.
3. Choose the Mac’s private address and enter it in the viewer on the same subnet. The phone needs Wi-Fi. For a single-Mac trial choose **This Mac only** on the host and **This Mac** in the viewer.
4. Select **Start sharing**, then **Connect to Mac** on iPhone or **Connect** on Mac. Use **Stop** on the host to finish.
5. For interactive testing, start a fresh **Display** share and follow the [attended control checks](HUMAN_CHECKPOINTS.md#interactive-safety). The phone supports trackpad, direct touch, keyboard and text input. The Mac viewer supports primary clicks after viewer opt-in and host approval.

### Native iPhone Simulator

With the iOS Simulator SDK installed, `python3 -B Scripts/simulator.py --build-only` builds the unsigned Debug and Release viewers and the isolated test fixture. See the [test guide](TESTING.md) for Simulator runs, hardware checks and local diagnostics.

## Verification

```sh
swift test -c debug
swift test -c release
python3 -B -m unittest discover -s Scripts -p 'test_*.py'
python3 -B Scripts/check-project.py
python3 -B Scripts/verify-report.py
```

The Swift suite needs Metal, VideoToolbox and localhost access. It uses generated frames, disposable identities and mock input. The report verifier rebuilds the tables from [aggregate measurements](Benchmarks). Keep raw traces, session reports and signing material local.

[Apache License 2.0](LICENSE)
