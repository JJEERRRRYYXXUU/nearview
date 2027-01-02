# Nearview

**Nearview v0.5-dev** lets you view and control a Mac or Windows PC from an iPhone, iPad, Android phone or tablet, or another Mac. A Mac can share one window or display. A Windows PC shares one display. Both hosts use the Rust [nearview-core](Core/nearview-core/README.md) and iroh 1.7.0 for authenticated QUIC with end-to-end encryption.

This repository is private while we validate the development builds. The latest private release is [v0.3.0](#install-v030). The [Windows host](Apps/WindowsHost/README.md) is new. Test it with a harmless desktop first.

Every share is attended. The host starts sharing, keeps a floating **Stop** button visible and decides locally whether to allow control. Every new share starts **View Only**.

[Install the development build](#install-the-development-build) · [First cellular session](#first-cellular-session) · [Build from source](#run-locally) · [Private release](https://github.com/JJEERRRRYYXXUU/nearview/releases/tag/v0.3.0)

<!-- Demo slot: docs/media/nearview-cellular-audio.mp4. Replace this comment with a reviewed 10–15 second recording, at most 1920 px on the long edge. -->

[Roadmap](ROADMAP.md) · [Architecture](ARCHITECTURE.md) · [Wire protocol](PROTOCOL.md) · [Security](SECURITY.md) · [Benchmarks](BENCHMARKS.md) · [Contributing](CONTRIBUTING.md)

## Install the development build

A paid Apple Developer Program membership is optional for local development. Sign in with repository access. For downloads, choose a successful `v0.5-dev` push and check the revision and SHA-256 in the workflow before running a build. Artifacts expire. Build from source if the download is unavailable.

| Device | How to start |
| --- | --- |
| Windows 10 or 11 x64 host | Download `nearview-host-windows.zip` from [Windows host runs](https://github.com/JJEERRRRYYXXUU/nearview/actions/workflows/windows-host.yml?query=branch%3Av0.5-dev). Extract it and launch `nearview-host-windows.exe` as a standard user. See [hardware requirements and Cargo build](Apps/WindowsHost/README.md). |
| Android phone or tablet | Download `NearviewAndroid-debug.apk` from [Nearview CI](https://github.com/JJEERRRRYYXXUU/nearview/actions/workflows/ci.yml?query=branch%3Av0.5-dev). This single test APK includes arm64-v8a and x86_64. Use `adb install -r NearviewAndroid-debug.apk`. Different debug keys can prevent updates. Read the [signing and installation guide](Apps/AndroidViewer/README.md#release-builds) before replacing an existing install. |
| Apple Silicon Mac host or viewer | Use Xcode on macOS 14 or later. [Build the shared framework](TESTING.md#shared-core-and-android), then run **NearviewHost** or **NearviewMac** on My Mac from [the Xcode project](Nearview.xcodeproj). See [Mac setup](#mac-host-and-viewer). |
| iPhone or iPad | Use the same framework and a free Apple Account in Xcode. Choose your Personal Team, a unique local bundle ID and **NearviewPhone**. [Run on a paired device](#physical-iphone-setup). Free provisioning requires rebuilding about every seven days. |

Windows development builds are unsigned. Mac downloads are not notarized. Keep operating system protections enabled. If Gatekeeper blocks a Mac archive, verify the source and build locally in Xcode. For a trusted, verified app, review the per-app exception in **System Settings → Privacy & Security**. Never disable Gatekeeper globally.

## First cellular session

1. On the host choose **Anywhere** and **Relay · Auto**. For a private relay, follow [Self-hosting a relay](docs/SELF_HOSTING_RELAY.md). Check the same policy on the viewer. No VPN is required.
2. Choose **Pair Device**. Scan the QR code with Nearview or paste the invitation within two minutes. Compare the host fingerprint on the viewer and the viewer fingerprint on the host. Approve the matching device locally. Treat copied codes as secrets.
3. Pick a safe source, review the preview and audio setting and select **Start Sharing**. Leave **Stop** visible. On cellular, tap **Connect** under **Saved Computers**. Pairing alone cannot start a share.
4. Check the route while you watch. A direct path can change to an encrypted relay during a session. End with **Stop** on the host. The older v0.3 Apple interface calls the network mode **Direct P2P (No VPN)**.

Auto can publish a stable endpoint identifier and relay information to external discovery services. Operators can observe timing and network metadata. For a reachable private route without directory or relay use, select **Direct only** on both devices. Review the [network boundary](SECURITY.md#network-boundary) and [cellular test record](HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off).

## How a frame gets to the viewer

On a Mac, ScreenCaptureKit captures the selected source and VideoToolbox encodes H.264 or HEVC in hardware. The Windows host captures through DXGI Desktop Duplication, prefers a hardware Media Foundation encoder and falls back to H.264 in software when available. Apple private-address sessions use Network.framework and mutually authenticated QUIC. Direct P2P uses iroh with separate streams for video, control, audio and clipboard. Apple viewers decode with VideoToolbox and present through Metal. Android sends coded frames to MediaCodec for direct presentation on a SurfaceView. Bounded queues let the viewer show the freshest available decoded frame when it falls behind.

## Viewer and host controls

- **Get ready.** Choose a harmless source and check the thumbnail before sharing. The Mac needs Screen Recording access for its display or window preview. On Windows, select a display on the unlocked desktop. Use **Refresh** for a new preview.
- **Pair a device.** Choose **Pair Device** on the dashboard, in the Mac menu bar or in the Windows tray. Pairing on Windows revokes Control and requires a private pairing window during a live share. On your phone or tablet tap **Scan QR** and point at the code. You can also use **Copy Code** and **Paste Code**. Compare the host ID before requesting pairing, then verify the viewer ID and approve on the host. A code lasts two minutes and works once. The host keeps the other devices. Use **Verify ID** or **Remove** on the matching row.
- **Switch viewers.** Disconnect the current viewer before connecting the next. The next device starts in View Only. Removing a device drops its trust and disconnects it immediately. The Mac ends the share when the active viewer is removed. Windows can keep the share open for the remaining trusted viewers. Use **Stop** to end it for everyone.
- **Share and stop.** Check the source, then choose Start Sharing. Use the red Stop button at any time. The menu bar or tray also offers Open Host, View Only, Pair Device and Stop Sharing. Once the host approves Control, the viewer can pause and resume input. Choose **View Only** on the host to revoke the grant.
- **Change displays.** Enable **Allow display switching** to let the viewer choose another display. Windows stops sharing when the display configuration changes. Review the new preview before starting again. Open Display on the Mac viewer or More → Display on the phone. A change resets zoom and releases held input. Window shares stay view-only.
- **Connect again.** Select **Connect** under **Saved Computers**. The platform label identifies a Mac, Windows PC, Linux PC or generic computer. The route badge describes the last connection when available. **Nearby Computers** suggests addresses on request. **Pair Computer** and Settings are in the desktop titlebar. Linux is a metadata label for future compatibility.
- **Choose a view.** A compact portrait phone opens in Readable at twice Fit. Tablets, landscape windows and wider layouts open in Fit. Tap the view to cycle Readable → Fit → 1:1. Rotate requests the opposite orientation. Fold or reveal the controls with the edge handle. Tap the live indicator for Stats.
- **Point and pan.** Touch maps a tap to the desktop. In Touch or View, double tap to zoom. Trackpad follows the cursor near an edge. Tap to click, tap with two fingers to right-click or double-tap and drag to hold. With an updated host, two fingers scroll at any zoom. Pinch to zoom the remote app, or select local zoom in **Settings → Trackpad Gestures**. See **More → Gestures** for the connected computer’s three- and four-finger actions. As the cursor moves behind the dock, the buttons dim and pass clicks through. Move away or tap the edge to restore them.
- **Work on a tablet.** Open Saved Computers and Nearby Computers side by side. Narrow windows stack the cards. The session controls stay centered as the window changes size. With Control active, use a hardware keyboard, mouse or trackpad directly. A pen points at the desktop. System shortcuts stay local. See [tablet checks](HUMAN_CHECKPOINTS.md#tablets-and-foldables).
- **Type on the phone.** After approval, tap Keyboard. In Touch, you can also tap with three fingers. Trackpad uses three fingers for middle click unless you choose Keyboard or Search. Command and Control reveal shortcuts. Tap a modifier once for the next key, twice to lock, and again to release. Hold arrows, Tab, Esc or Del to repeat. Fn opens more keys. Type / Dictate keeps text local until Send. Swipe typing and dictation depend on the system keyboard. Embedded newlines and tabs press Return or Tab on the Mac. Review the draft before sending. Dismissal discards it and releases held keys.
- **Use your relays.** Choose **Custom Relays**, enter one to eight trusted HTTPS origins and use **Test Relays**. A fresh code fills in the list for the mobile viewer to review before pairing. Use a single relay for v0.3 compatibility. See the [deployment kit](Deploy/iroh-relay/README.md) and [device checklist](HUMAN_CHECKPOINTS.md#v04-live-displays-relays-and-mobile-input).

## Everyday controls

- **Adapt to cellular.** Delay-based adaptive bitrate (ABR) cuts the target as queues grow and restores quality as they drain. Check route, RTT, queue delay, target and skipped frames in the host HUD. Freshness limits discard old frames instead of extending the queue. See [WAN behavior and local comparisons](BENCHMARKS.md#wan-control-and-lan-parity).
- **Listen in stereo.** Native Opus carries system audio at 48 kHz. The Mac starts with **Share system audio** enabled where available. Windows starts with **Share audio** off. Keep it off if other apps might play private sound. Use **Audio** on the Mac viewer or **More → Audio** on a phone for mute and volume. A same-Mac preview starts muted. On iPhone, playback starts unmuted at full app volume and works in Silent Mode. On iPhone tap the status pill and choose **Report** to check audio delivery and the output route. The microphone stays off.
- **Share text on Apple devices.** On iPhone open **More → Clipboard**. Both Apple devices must enable **Sync clipboard text** for the current session. New plain text up to 256 KiB replaces the other clipboard. Use **Send Clipboard** for existing text and the native Paste button on iPhone. Clipboard sharing can work in View Only. Check [what gets filtered](SECURITY.md#clipboard-and-macros) before opting in.
- **Use the thumb-zone Dev and Macro bar.** On iPhone, after local control approval, open **More controls** then **Dev bar** for Esc, Tab, Ctrl+C, Enter, arrows and sticky modifiers. A highlighted, underlined modifier stays down until released. Open **Manage macros** to edit, drag to reorder in Edit mode, swipe to delete or add a shortcut or snippet. Snippets never append Return. Release extra modifiers before running a named shortcut.
- **Keep small text clear.** In a current viewer open **Quality**. Sharp Text uses up to 2560 × 1600 and 20 Mb/s. Balanced uses up to 1920 × 1080 and 10 Mb/s. Both add a bounded still update. Data Saver uses up to 1280 × 720 and 6 Mb/s without refinement. The Mac’s ceiling still applies. Tap the iPhone telemetry control to check actual resolution, codec, rate and detail. On phones, tap the status dot to open the HUD. [Pointer travel](BENCHMARKS.md#interactive-video-parity) keeps the same coded size as View Only. See [physical checks](HUMAN_CHECKPOINTS.md#clarity-on-a-real-display).
- **Return from another app.** The phone shields the desktop and disconnects on backgrounding. The host releases held keys and buttons. Windows requires new approval after reconnecting or changing display geometry. On a Mac, after local approval, **Keep Control on Reconnect** defaults on for the same paired viewer and the same running share. **View Only** or **Stop** on the Mac cancels it. Clipboard consent never returns automatically.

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

## Who can control the computer?

- The host must be present and start each share. Sessions begin **View Only**. Mac window shares and same-Mac sessions stay view only.
- Each side checks the other device’s pinned certificate for private-address sessions or its Ed25519 endpoint key for Direct P2P. Pairing alone grants no control.
- A remote display share needs local **Control** approval. On macOS, grant Accessibility access. Windows input requires the current unlocked desktop. **View Only** revokes control. A display grant can affect the entire signed-in desktop.
- The host keeps a floating **Stop** button visible throughout sharing. Losing the indicator ends the session. System overlays can obscure the panel. Stop before leaving or locking the computer.
- On cutoff the host refuses new input, then attempts to release held buttons, keys and modifiers from its safety ledger. A cleared ledger cannot confirm delivery to every app. See [safety limits and recovery](SECURITY.md#attended-control).

## Support Nearview

[Support Nearview on GitHub Sponsors](https://github.com/sponsors/JJEERRRRYYXXUU) with a one-time or monthly contribution. Our first **US$99/year** goes toward [Apple Developer Program](https://developer.apple.com/programs/whats-included/) membership. Our goal is to offer notarized macOS builds and one-tap TestFlight installs on iPhone and iPad.

Nearview is free and open source under the [Apache License 2.0](LICENSE). All features are available without sponsoring. [How funding helps](docs/FUNDING_SETUP.md#support-nearview).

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

1. Install the iOS platform in Xcode. Add your Apple account in Xcode Settings and pair an unlocked iPhone or iPad running iOS or iPadOS 17.4 or later with Developer Mode enabled.
2. Open the project in a local working copy. Select **NearviewPhone → Signing & Capabilities**. Use automatic signing, your team and a unique bundle identifier. The [shared defaults](Apps/PhoneViewer/Signing.xcconfig) deliberately leave the team blank. Keep personal changes out of commits. Command-line builds can supply a private configuration with `xcodebuild -xcconfig` or `XCODE_XCCONFIG_FILE`.
3. Choose the **NearviewPhone** scheme and the connected device, then **Product → Run**. Both device families use the same app identifier. Confirm the signing identity and allow Local Network access when prompted.

### Pair and share

Use the [cellular instructions](#first-cellular-session) for mobile v3 and the [Windows guide](Apps/WindowsHost/README.md) for PC hosts. These manual address steps apply to the Mac host. For an older v0.1 or v0.2 peer or a separately configured private VPN, use LAN or overlay mode.

1. Choose **Local Wi-Fi** and **Pair Device** on the host. It suggests an available private route. Check the address before proceeding. For a remote connection, keep both devices on the same trusted overlay and permit the selected peer to reach UDP 49514. No Bonjour setup is needed.
2. On iPhone or iPad use **Scan QR**. On the desktop viewer use **Pair Computer** and open a local QR image. On either viewer you can paste the compact code and choose **Review**. Compare every group of the host fingerprint with the Mac. Choose **Request pairing**, compare the viewer fingerprint on the host and choose **Approve**. The code expires after two minutes.
3. For an older viewer, use **Device Codes** on the idle host’s Local Wi-Fi pairing sheet. Use **Device Codes** in the desktop viewer or **Open my device code** on iPhone or iPad and compare both fingerprints in person. Switching to manual entry cancels the QR code. Enter the private host address when needed. The iPhone rejects loopback.
4. On the host, load sources and select a harmless window. Grant Screen Recording and relaunch if asked. Check audio and quality, then choose **Start sharing**. Choose **Connect** under **Saved Computers**. Use **Stop** on the host to finish.
5. To enable control, start a fresh **Display** share and follow the [attended control checks](HUMAN_CHECKPOINTS.md#interactive-safety). The phone supports trackpad, direct touch, keyboard and text input. The Mac viewer supports keyboard and trackpad control after viewer opt-in and host approval.
6. Switching apps shields the phone screen and disconnects. The Mac keeps **Stop** visible and waits without capturing. Foregrounding or a brief transport failure can reconnect. **Disconnect** cancels automatic return. Manual reconnection can still recover Interactive while the Mac keeps that approval. Choose **View Only** on the Mac to revoke it or **Stop** to end the share. See [return and audio checks](HUMAN_CHECKPOINTS.md#return-and-audio-check).

### Native iPhone Simulator

With the iOS Simulator SDK installed, `python3 -B Scripts/simulator.py --build-only` builds the Debug and Release viewers with local ad hoc Simulator signatures and a separate unsigned test fixture. No device profile is needed. The same universal app runs on iPad Simulator. See the [test guide](TESTING.md) for Simulator runs, hardware checks and local diagnostics.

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
