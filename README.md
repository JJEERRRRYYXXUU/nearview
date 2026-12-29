# Nearview

Nearview shares one Mac window or display with one Mac or iPhone over a private network. Sessions are attended. The host starts each share and keeps a floating **Stop** button on screen. A new connection always starts **View Only**.

**v0.2 is a local development build.** It adds direct private VPN connections, two-minute QR pairing, system audio, opt-in text clipboard sync, a mobile Dev bar and a Text Priority profile. The two endpoints can still use the v0.1 protocol. New features require compatible peers.

[Roadmap](ROADMAP.md) · [Architecture](ARCHITECTURE.md) · [Wire protocol](PROTOCOL.md) · [Security](SECURITY.md) · [Benchmarks](BENCHMARKS.md) · [Contributing](CONTRIBUTING.md)

## How a frame gets to the viewer

ScreenCaptureKit captures the selected source. VideoToolbox encodes H.264 or HEVC in hardware. Network.framework carries video, control and input over QUIC with mutual TLS. The viewer decodes with VideoToolbox and presents through Metal. Bounded queues let the viewer show the freshest available decoded frame when it falls behind.

## What changed in v0.2

- **Pair away from the LAN.** Choose a LAN or Tailscale / Overlay address on the host. The viewer accepts private IPv4, shared-space IPv4, ULA IPv6 and explicit private names such as a MagicDNS name. Set up the private VPN separately. Nearview provides no public relay or unattended access.
- **Check the connection.** Automatic encoding keeps H.264 on LAN and prefers HEVC on a compatible overlay. Open the Mac telemetry HUD or iPhone **Audio and clipboard → Session activity** for the link class, delay, target and skipped frames. **High RTT / Possible Relay** flags elevated latency. Check the VPN separately to confirm its route. See [WAN behavior and local comparisons](BENCHMARKS.md#wan-control-and-lan-parity).
- **Listen or mute.** Share system audio defaults on where supported. Switch it off before starting a share if other apps might play private sound. The viewer’s **Audio and clipboard** menu controls Mute and Volume. A same-Mac preview starts muted. On iPhone, playback starts unmuted at full app volume and works in Silent Mode. Use **Session activity** to check audio delivery and the output route. The microphone stays off.
- **Share text deliberately.** Both sides must enable **Sync clipboard text** for the current session. New plain text up to 256 KiB replaces the other clipboard. Use **Send Clipboard** for existing text and the native Paste button on iPhone. Clipboard sharing can work in View Only. Check [what gets filtered](SECURITY.md#clipboard-and-macros) before opting in.
- **Use a terminal on iPhone.** After local control approval, tap **Dev** for Esc, Tab, Ctrl+C, Enter, arrows and sticky modifiers. A highlighted, underlined modifier stays down until released. Open **Manage macros** to edit, drag to reorder in Edit mode, swipe to delete or add a shortcut or snippet. Snippets never append Return. Release extra modifiers before running a named shortcut.
- **Keep small text clear.** Balanced is the default. Choose **Text Priority** on the host for a single higher-quality frame after 300 ms of quiet. On WAN a busy path can delay or skip that optional update. Both profiles stop redundant video when idle. Probes and optional audio continue.

In [16 matched Release trials](BENCHMARKS.md#v02-audio-text-and-idle-video), the median time from a ready Opus source block to simulated output was about 20 ms. Idle encoded video fell to zero with both codecs. The [physical checks](HUMAN_CHECKPOINTS.md#v02-device-pass) cover VPN handoff, live sound, clipboard permission prompts and thumb reach.

## Measured over Wi-Fi

**v0.1.0 · Apple M4 Pro → iPhone 18 Pro Max** at 1920 × 1080, 60 fps, H.264 RealTime and a 15 Mb/s starting ceiling. Both devices reported hardware acceleration.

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
- A remote display share needs local **Allow control** approval and macOS Accessibility access. **Return to view only** revokes control. A display grant can affect the entire signed-in desktop.
- The host keeps a floating **Stop** button visible throughout sharing. Losing the indicator ends the session. System overlays can obscure the panel. Stop before leaving or locking the Mac.
- On cutoff the host refuses new input, then attempts to release held buttons, keys and modifiers from its safety ledger. A cleared ledger cannot confirm delivery to every app. See [safety limits and recovery](SECURITY.md#attended-control).

## Run locally

Use an Apple Silicon Mac running macOS 14 or later, full Xcode with its command-line tools selected, and Python 3. The [Swift package](Package.swift) has no external dependencies. Use v0.2 at both ends to enable all five [negotiated features](PROTOCOL.md#negotiation-and-geometry).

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

1. On the host choose one private address and **Create pairing code**. For a remote connection, keep both devices on the same trusted overlay and permit the selected peer to reach UDP 49514. No Bonjour setup is needed.
2. On iPhone use **Scan host QR code**. On Mac use **Scan QR image…** with a local copy. On either viewer you can paste the compact code and choose **Review**. Compare every group of the host fingerprint with the Mac. Choose **Request pairing**, compare the viewer fingerprint on the host and choose **Approve viewer**. The code expires after two minutes.
3. As a fallback, choose **Open my device code** at each end and enter the two fingerprints manually. This also works with **This Mac only** and **This Mac** for loopback. Enter the private host address when needed. The iPhone rejects loopback.
4. On the host, load sources and select a harmless window. Grant Screen Recording and relaunch if asked. Check audio and quality, then choose **Start sharing**. Use **Connect to Mac** on iPhone or **Connect** on Mac. Use **Stop** on the host to finish.
5. To enable control, start a fresh **Display** share and follow the [attended control checks](HUMAN_CHECKPOINTS.md#interactive-safety). The phone supports trackpad, direct touch, keyboard and text input. The Mac viewer supports primary clicks after viewer opt-in and host approval.
6. When you switch apps, the phone shields its screen and disconnects. The Mac keeps **Stop** visible and waits without capturing. Return to the phone app to reconnect automatically in View Only. Short network drops also trigger retries. Control and clipboard require fresh approval. **Disconnect** cancels automatic return and leaves the Mac ready for a manual connection. Choose **Stop** on the Mac to end sharing. See [return and audio checks](HUMAN_CHECKPOINTS.md#return-and-audio-check).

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
