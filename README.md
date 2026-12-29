# Nearview

Nearview shares one Mac window or display with one viewer. The v0.2 release supports Mac and iPhone over a private network. Sessions are attended. The host starts each share and keeps a floating **Stop** button on screen. A new connection always starts **View Only**.

**Nearview v0.2** supports private LAN and overlay connections. Start with the [Mac and iPhone downloads](#install-v02) or [build in Xcode](#run-locally). A v0.1 peer can still connect with the older feature set.

<!-- Demo slot: docs/media/nearview-cellular-audio.mp4. Replace this comment with the reviewed 10–15 second live recording when available. -->

[Roadmap](ROADMAP.md) · [Architecture](ARCHITECTURE.md) · [Wire protocol](PROTOCOL.md) · [Security](SECURITY.md) · [Benchmarks](BENCHMARKS.md) · [Contributing](CONTRIBUTING.md)

**v0.3 development** adds [Direct P2P (No VPN)](PROTOCOL.md#endpoint-pairing-and-transport-v3) from a Mac to iPhone or [Android](Apps/AndroidViewer/README.md). Auto uses external lookup and encrypted relay fallback when a direct path is unavailable. Review the [network boundary](SECURITY.md#network-boundary) before choosing it. The private v0.2.0 downloads remain unchanged.

## How a frame gets to the viewer

ScreenCaptureKit captures the selected source. VideoToolbox encodes H.264 or HEVC in hardware. Private-address sessions use Network.framework and mutually authenticated QUIC. Direct P2P uses iroh with separate streams for video, control, audio and clipboard. Apple viewers decode with VideoToolbox and present through Metal. Android sends coded frames to MediaCodec for direct presentation on a SurfaceView. Bounded queues let the viewer show the freshest available decoded frame when it falls behind.

## What changed in v0.2

- **Pair by QR code.** Scan the two-minute invitation, compare both device codes and approve on the Mac. Choose a LAN or Tailscale / Overlay address on the host. The viewer accepts private IPv4, shared-space IPv4, ULA IPv6 and explicit private names such as a MagicDNS name. Set up the private VPN separately. Nearview provides no public relay or unattended access.
- **Adapt to cellular.** On a private VPN over cellular, delay-based adaptive bitrate (ABR) cuts the target as queues grow and restores quality as they drain. Automatic encoding keeps H.264 on LAN and prefers HEVC on a compatible overlay. Open the Mac telemetry HUD or iPhone **Audio and clipboard → Session activity** for the link class, delay, target and skipped frames. **High RTT / Possible Relay** flags elevated latency. Check the VPN separately to confirm its route. See [WAN behavior and local comparisons](BENCHMARKS.md#wan-control-and-lan-parity).
- **Listen in stereo.** Native Opus carries system audio at 48 kHz. Share system audio defaults on where supported. Switch it off before starting a share if other apps might play private sound. The viewer’s **Audio and clipboard** menu controls Mute and Volume. A same-Mac preview starts muted. On iPhone, playback starts unmuted at full app volume and works in Silent Mode. Use **Session activity** to check audio delivery and the output route. The microphone stays off.
- **Share text deliberately.** Both sides must enable **Sync clipboard text** for the current session. New plain text up to 256 KiB replaces the other clipboard. Use **Send Clipboard** for existing text and the native Paste button on iPhone. Clipboard sharing can work in View Only. Check [what gets filtered](SECURITY.md#clipboard-and-macros) before opting in.
- **Use the Dev and Macro bar.** After local control approval, tap **Dev** for Esc, Tab, Ctrl+C, Enter, arrows and sticky modifiers. A highlighted, underlined modifier stays down until released. Open **Manage macros** to edit, drag to reorder in Edit mode, swipe to delete or add a shortcut or snippet. Snippets never append Return. Release extra modifiers before running a named shortcut.
- **Keep small text clear.** Balanced is the default. Choose **Text Priority** on the host for a single higher-quality frame after 300 ms of quiet. On WAN a busy path can delay or skip that optional update. In the idle trials both profiles reached **0 kb/s encoded video**. Suppressing repeat frames saves encoding work. Probes and optional audio continue.
- **Return from another app.** The phone covers the desktop and disconnects on backgrounding. On return it automatically reconnects in View Only if the Mac is still waiting. The owner can end the share at any time with Stop.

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
- Each side checks the other device’s pinned certificate for private-address sessions or its Ed25519 endpoint key for Direct P2P. Pairing alone grants no control.
- A remote display share needs local **Allow control** approval and macOS Accessibility access. **Return to view only** revokes control. A display grant can affect the entire signed-in desktop.
- The host keeps a floating **Stop** button visible throughout sharing. Losing the indicator ends the session. System overlays can obscure the panel. Stop before leaving or locking the Mac.
- On cutoff the host refuses new input, then attempts to release held buttons, keys and modifiers from its safety ledger. A cleared ledger cannot confirm delivery to every app. See [safety limits and recovery](SECURITY.md#attended-control).

## Install v0.2

Sign in with an account that has access to the [private releases](https://github.com/JJEERRRRYYXXUU/nearview/releases). Download the files for one tag and `SHA256SUMS.txt`. In the download folder run `shasum -a 256 -c SHA256SUMS.txt` with all listed files present. For a single file, compare its `shasum -a 256` output with the corresponding entry before opening.

### Mac archives

On Apple Silicon with macOS 14 or later, expand `NearviewHost-<tag>-macos.zip` on the sharing Mac or `NearviewMac-<tag>-macos.zip` on the viewing Mac. Move the app into Applications and open it. These ad-hoc builds lack Developer ID notarization. If Gatekeeper blocks an unidentified developer, first verify the source and checksum. Only if you trust that build, try opening it once and use **System Settings → Privacy & Security → Open Anyway** for that app. Stop on a malware or damaged-file warning. Keep system protections enabled. See [Apple’s first-launch guidance](https://support.apple.com/en-us/102445).

### iPhone archive and source

Use iOS 17.4 or later. The `NearviewPhone-<tag>-unsigned.ipa` requires signing on installation. Set up [AltStore Classic](https://faq.altstore.io/altstore-classic/how-to-install-altstore-macos) with its AltServer or [SideStore](https://docs.sidestore.io/) first. Transfer the verified IPA to Files, open **My Apps → +** in the installer, select the IPA and follow its signing and refresh instructions. Enable Developer Mode if required. Allow Local Network access to connect and Camera only for QR scanning.

For source installs, the [v2 feed](https://raw.githubusercontent.com/JJEERRRRYYXXUU/nearview/main/altstore-source.json) points to the same private release assets. **GitHub requires access to both the feed and the downloads.** A normal anonymous installer cannot fetch them. Use the verified file import above unless your client can access both URLs. Never put a GitHub token in a source URL. With authenticated access, add that feed under **Browse → Sources → +** in AltStore Classic or via [SideStore’s Add an AltSource](https://docs.sidestore.io/docs/advanced/url-schema), review Nearview’s permissions and select Install. Each release includes its own matching JSON for inspection. See [how packages and permissions are verified](TESTING.md#private-release-rehearsal).

## Run locally

Use an Apple Silicon Mac running macOS 14 or later, full Xcode with its command-line tools selected, and Python 3. The private-address Swift build stands alone. For Direct P2P, run the [Rust and Apple build steps](TESTING.md#shared-core-and-android) first. The [Swift package](Package.swift) detects the local XCFramework during package resolution.

For a first cellular test, select **Direct P2P (No VPN)** and **Auto** on both development builds, create a code on the Mac and compare both fingerprints. Choose a display, **Start sharing** on the Mac and connect from the phone. Follow the [attended checklist](HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off) to check the actual route, media and control cutoffs. Live carrier behavior remains unverified.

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
2. Open the project in a local working copy. Select **NearviewPhone → Signing & Capabilities**. Use automatic signing, your team and a unique bundle identifier. The [shared defaults](Apps/PhoneViewer/Signing.xcconfig) deliberately leave the team blank. Keep personal changes out of commits. Command-line builds can supply a private configuration with `xcodebuild -xcconfig` or `XCODE_XCCONFIG_FILE`.
3. Choose the **NearviewPhone** scheme and phone, then **Product → Run**. Confirm the signing identity and allow Local Network access when prompted.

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
