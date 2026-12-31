# Nearview

**Nearview v0.4-dev** shares one Mac window or display at a time with one viewer. The latest private release remains v0.3.0. Connect an iPhone or the native [Android preview](Apps/AndroidViewer/README.md) over Wi-Fi or cellular with **Direct P2P (No VPN)**. The Apple Silicon Mac host uses the shared Rust [nearview-core](Core/nearview-core/README.md) and iroh 1.7.0 for authenticated QUIC. **Auto** tries a direct route and can use an end-to-end encrypted relay when networks block it.

Every share is attended. The host starts sharing, keeps a floating **Stop** button visible and decides locally whether to allow control. Every new share starts **View Only**.

[Install v0.3.0](#install-v030) · [First cellular session](#first-cellular-session) · [Build from source](#run-locally) · [Private release](https://github.com/JJEERRRRYYXXUU/nearview/releases/tag/v0.3.0)

<!-- Demo slot: docs/media/nearview-cellular-audio.mp4. Replace this comment with a reviewed 10–15 second recording, at most 1920 px on the long edge. -->

[Roadmap](ROADMAP.md) · [Architecture](ARCHITECTURE.md) · [Wire protocol](PROTOCOL.md) · [Security](SECURITY.md) · [Benchmarks](BENCHMARKS.md) · [Contributing](CONTRIBUTING.md)

## First cellular session

1. Turn off the VPN on both devices. On the Mac choose **Direct P2P (No VPN)** and **Auto**. On the viewer, check that you want the same relay policy before approving.
2. On the Mac select **Create pairing code**. Scan the QR code or enter the invitation within two minutes. Compare the Mac fingerprint before requesting pairing, then compare the viewer fingerprint on the Mac before choosing **Approve viewer**.
3. Pick a safe window or display, check whether system audio is appropriate and select **Start sharing**. Leave **Stop** visible. With the phone on cellular, tap **Connect** on the saved Mac card. Older viewers may say **Connect to Mac** or **Connect in View Only**.
4. Check **LAN**, **Direct P2P**, **Custom Relay** or **Public Relay** in development builds. The v0.3 release uses **Encrypted Relay** for both relay types. The route can change during a share. End with **Stop** on the Mac.

Auto can publish a stable endpoint identifier and relay information to external discovery services. Operators can observe timing and network metadata. For a reachable private route without directory or relay use, select **Direct only** on both devices. Review the [network boundary](SECURITY.md#network-boundary) and [cellular test record](HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off).

## How a frame gets to the viewer

ScreenCaptureKit captures the selected source. VideoToolbox encodes H.264 or HEVC in hardware. Private-address sessions use Network.framework and mutually authenticated QUIC. Direct P2P uses iroh with separate streams for video, control, audio and clipboard. Apple viewers decode with VideoToolbox and present through Metal. Android sends coded frames to MediaCodec for direct presentation on a SurfaceView. Bounded queues let the viewer show the freshest available decoded frame when it falls behind.

## In v0.4-dev

- **Change displays.** Select a display on the Mac, enable **Allow switching between all displays** and start sharing. This includes screens you connect later. When two or more are available, open the display menu on Mac, iPhone or Android and select a screen. Switching resets zoom and releases all held input. An existing approval can restore Interactive after the new picture and mapping are ready. If the active screen goes away, the primary becomes visible.
- **Share and stop.** The host dashboard shows access, permissions, paired devices and relay checks. Use its menu bar item to reopen the window, create a code, switch to View Only or stop sharing. Keep the red Stop panel visible.
- **Connect again.** Choose a card in **Saved Macs**. A route badge shows the last observed path when available. Open settings to manage the pairing or relays. The Mac viewer also supports Direct P2P when built with the native bridge. Move to the top edge for display, quality, audio, clipboard, HUD, input and full-screen controls.
- **Choose a phone view.** Portrait opens at **Readable** (twice Fit). **Rotate** switches orientation. Landscape opens at **Fit** for the whole desktop. Tap the current mode to cycle through Fit, Readable and **1×** for native detail. Pinch from 1× to 4× relative to Fit. The arrow or a two-finger double tap folds the controls. Tap the edge tab to bring them back.
- **Point and pan.** View Only supports local zoom and pan. With control, **Touch** maps taps to the desktop. Double tap in Touch or View Only to toggle zoom. **Trackpad** follows the cursor near an edge. Tap to click, tap with two fingers to right-click, or double-tap and drag to hold. Two fingers pan when magnified and scroll in Trackpad at Fit.
- **Type on the phone.** In Interactive, tap **Keyboard**. Tap Command or Control for quick actions. Tap a modifier once for the next key, twice to lock, and again to release. Scroll for arrows, Tab, Esc, Forward Delete and Fn. Hold navigation keys to repeat. **Compose / Dictate** keeps text local until you tap **Send**. Native dictation depends on your keyboard. Line breaks and tabs press Return and Tab on the Mac, so review terminal commands before sending. No final Return is added.
- **Use your relays.** Choose **Custom Relays**, enter one to eight trusted HTTPS origins and use **Test Relays**. A fresh code fills in the list for the mobile viewer to review before pairing. Use a single relay for v0.3 compatibility. See the [deployment kit](Deploy/iroh-relay/README.md) and [device checklist](HUMAN_CHECKPOINTS.md#v04-live-displays-relays-and-mobile-input).

## Everyday controls

- **Adapt to cellular.** Delay-based adaptive bitrate (ABR) cuts the target as queues grow and restores quality as they drain. Check route, RTT, queue delay, target and skipped frames in the host HUD. Freshness limits discard old frames instead of extending the queue. See [WAN behavior and local comparisons](BENCHMARKS.md#wan-control-and-lan-parity).
- **Listen in stereo.** Native Opus carries system audio at 48 kHz. Share system audio defaults on where supported. Switch it off before starting a share if other apps might play private sound. The viewer’s **Audio and clipboard** menu controls Mute and Volume. A same-Mac preview starts muted. On iPhone, playback starts unmuted at full app volume and works in Silent Mode. Use **Session activity** to check audio delivery and the output route. The microphone stays off.
- **Share text on Apple devices.** Both sides must enable **Sync clipboard text** for the current session. New plain text up to 256 KiB replaces the other clipboard. Use **Send Clipboard** for existing text and the native Paste button on iPhone. Clipboard sharing can work in View Only. Check [what gets filtered](SECURITY.md#clipboard-and-macros) before opting in.
- **Use the thumb-zone Dev and Macro bar.** On iPhone, after local control approval, open **More controls** then **Dev bar** for Esc, Tab, Ctrl+C, Enter, arrows and sticky modifiers. A highlighted, underlined modifier stays down until released. Open **Manage macros** to edit, drag to reorder in Edit mode, swipe to delete or add a shortcut or snippet. Snippets never append Return. Release extra modifiers before running a named shortcut.
- **Keep small text clear.** In a current viewer open **Video quality**. Sharp Text uses up to 2560 × 1600 and 20 Mb/s. Balanced uses up to 1920 × 1080 and 10 Mb/s. Both add a bounded still update. Data Saver uses up to 1280 × 720 and 6 Mb/s without refinement. The Mac’s ceiling still applies. Tap the iPhone telemetry control to check actual resolution, codec, rate and detail. On phones, tap the status dot to open the HUD. [Pointer travel](BENCHMARKS.md#interactive-video-parity) keeps the same coded size as View Only. See [physical checks](HUMAN_CHECKPOINTS.md#clarity-on-a-real-display).
- **Return from another app.** The phone shields the desktop and disconnects on backgrounding. The Mac releases held keys and buttons. After local approval, **Keep Interactive across reconnects** defaults on for the same paired viewer and the same running share. **View Only** or **Stop** on the Mac cancels it. Clipboard consent never returns automatically.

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
- A remote display share needs local **Allow Interactive** approval and macOS Accessibility access. **Switch to View Only** revokes control. A display grant can affect the entire signed-in desktop.
- The host keeps a floating **Stop** button visible throughout sharing. Losing the indicator ends the session. System overlays can obscure the panel. Stop before leaving or locking the Mac.
- On cutoff the host refuses new input, then attempts to release held buttons, keys and modifiers from its safety ledger. A cleared ledger cannot confirm delivery to every app. See [safety limits and recovery](SECURITY.md#attended-control).

## Install v0.3.0

Sign in with an account that has access to the [private v0.3.0 release](https://github.com/JJEERRRRYYXXUU/nearview/releases/tag/v0.3.0). Download the files for one tag and `SHA256SUMS.txt`. In the download folder run `shasum -a 256 -c SHA256SUMS.txt` with all listed files present. For a single file, compare its `shasum -a 256` output with the corresponding entry before opening.

### Mac archives

On Apple Silicon with macOS 14 or later, expand `NearviewHost-v0.3.0-macos.zip` on the sharing Mac or `NearviewMac-v0.3.0-macos.zip` on the viewing Mac. Move the app into Applications and open it. These ad-hoc builds lack Developer ID notarization. If Gatekeeper blocks an unidentified developer, first verify the source and checksum. Only if you trust that build, try opening it once and use **System Settings → Privacy & Security → Open Anyway** for that app. Stop on a malware or damaged-file warning. Keep system protections enabled. See [Apple’s first-launch guidance](https://support.apple.com/en-us/102445).

### iPhone archive and source

Use iOS 17.4 or later. The `NearviewPhone-v0.3.0-unsigned.ipa` requires signing on installation. Set up [AltStore Classic](https://faq.altstore.io/altstore-classic/how-to-install-altstore-macos) with its AltServer or [SideStore](https://docs.sidestore.io/) first. Transfer the verified IPA to Files, open **My Apps → +** in the installer, select the IPA and follow its signing and refresh instructions. Enable Developer Mode if required. Allow Local Network access to connect and Camera only for QR scanning.

For source installs, the [v2 feed](https://raw.githubusercontent.com/JJEERRRRYYXXUU/nearview/main/altstore-source.json) points to the same private release assets. **GitHub requires access to both the feed and the downloads.** A normal anonymous installer cannot fetch them. Use the verified file import above unless your client can access both URLs. Never put a GitHub token in a source URL. With authenticated access, add that feed under **Browse → Sources → +** in AltStore Classic or via [SideStore’s Add an AltSource](https://docs.sidestore.io/docs/advanced/url-schema), review Nearview’s permissions and select Install. Each release includes its own matching JSON for inspection. See [how packages and permissions are verified](TESTING.md#private-release-rehearsal).

### Android preview

On Android 9 (API 28) or newer, use `NearviewAndroid-v0.3.0-debug.apk` on an arm64-v8a or x86_64 device. Verify its checksum, open the file on the phone, allow the chosen installer to install unknown apps if prompted, then revoke that permission. The APK requests Internet and Camera only. Manual code entry works without camera access. Hardware MediaCodec playback requires a compatible device.

The preview uses a disposable Android debug signature so CI needs no private signing key. A rebuild or a [source build](Apps/AndroidViewer/README.md#build-a-debug-apk) can have a different key. Android may require removal of the old preview first, which erases the local pairing and macros. This preview has no clipboard sync. Physical Android playback still needs [device testing](Apps/AndroidViewer/README.md#physical-verification-still-required).

## Run locally

Use an Apple Silicon Mac running macOS 14 or later, full Xcode with its command-line tools selected, and Python 3. The private-address Swift build stands alone. For Direct P2P, run the [Rust and Apple build steps](TESTING.md#shared-core-and-android) first. The [Swift package](Package.swift) detects the local XCFramework during package resolution.

For VPN-free sessions, build the native framework first and use the Xcode schemes. The standalone Swift build below is for private-address development.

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

Use the [cellular instructions](#first-cellular-session) for the mobile v3 transport. For an older v0.1 or v0.2 peer or a separately configured private VPN, use LAN or overlay mode.

1. On the host choose one private address and **Create pairing code**. For a remote connection, keep both devices on the same trusted overlay and permit the selected peer to reach UDP 49514. No Bonjour setup is needed.
2. On iPhone use **Scan QR to Pair**. On Mac use **Scan QR image…** with a local copy. On either viewer you can paste the compact code and choose **Review**. Compare every group of the host fingerprint with the Mac. Choose **Request pairing**, compare the viewer fingerprint on the host and choose **Approve viewer**. The code expires after two minutes.
3. As a fallback, choose **Open my device code** at each end and enter the two fingerprints manually. This also works with **This Mac only** and **This Mac** for loopback. Enter the private host address when needed. The iPhone rejects loopback.
4. On the host, load sources and select a harmless window. Grant Screen Recording and relaunch if asked. Check audio and quality, then choose **Start sharing**. Choose **Connect** on the saved Mac card. Use **Stop** on the host to finish.
5. To enable control, start a fresh **Display** share and follow the [attended control checks](HUMAN_CHECKPOINTS.md#interactive-safety). The phone supports trackpad, direct touch, keyboard and text input. The Mac viewer supports keyboard and trackpad control after viewer opt-in and host approval.
6. Switching apps shields the phone screen and disconnects. The Mac keeps **Stop** visible and waits without capturing. Foregrounding or a brief transport failure can reconnect. **Disconnect** cancels automatic return. Manual reconnection can still recover Interactive while the Mac keeps that approval. Choose **Switch to View Only** to revoke it or **Stop** to end the share. See [return and audio checks](HUMAN_CHECKPOINTS.md#return-and-audio-check).

### Native iPhone Simulator

With the iOS Simulator SDK installed, `python3 -B Scripts/simulator.py --build-only` builds the Debug and Release viewers with local ad hoc Simulator signatures and a separate unsigned test fixture. No device profile is needed. See the [test guide](TESTING.md) for Simulator runs, hardware checks and local diagnostics.

## Verification

Build the XCFramework before SwiftPM resolves the package. The shared check uses the Android SDK and an installed NDK 27.x. See the [full verification steps](TESTING.md#shared-core-and-android).

```sh
bash Scripts/build-apple-core.sh
bash Scripts/check-shared.sh --apk
swift test -c debug
swift test -c release
python3 -B -m unittest discover -s Scripts -p 'test_*.py'
python3 -B Scripts/check-project.py
python3 -B Scripts/verify-report.py
```

The Swift suite needs Metal, VideoToolbox and localhost access. It uses generated frames, disposable identities and mock input. The report verifier rebuilds the tables from [aggregate measurements](Benchmarks). Keep raw traces, session reports and signing material local.

[Apache License 2.0](LICENSE) · [Third-party notices and UniFFI bridge licensing](NOTICE)
