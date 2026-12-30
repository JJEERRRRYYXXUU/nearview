# Nearview owner checks

## v0.4 live displays, relays and mobile input

**Physical qualification pending.** The [display tests](Tests/NearviewTests/DisplayTests.swift) use generated panels, hardware codecs, a stream-update recorder and a mock input sink. The [iPhone Simulator](Scripts/simulator_peer.py) exercises real iroh transport, Opus, Metal, display changes and foreground return. The [relay tests](Core/nearview-core/src/p2p/relay_test.rs) use isolated local TLS servers. No physical unplug, public certificate issuance, real keyboard delivery or device latency follows from these results.

### Pause at the viewer, revoke at the Mac

1. Begin an attended display share and verify **View Only (Approve on Mac)** cannot be activated on a new phone. On the Mac viewer, opt into clicks before connecting. Keep the Mac **Stop** visible throughout.
2. Approve Interactive once on the host. Hold a harmless modifier and a drag, tap **Interactive** on the viewer and check that the Mac releases both. In **View Only**, try a click and a key, then pan and pinch locally. Nothing should be posted on the Mac. Tap **View Only** to resume. Repeat five times.
3. Pause again, switch displays and return from the background with **Keep Interactive across reconnects** enabled. Expect a fresh picture and an enabled View Only button. Check that one tap restores input with no replay. Repeat with retention off and expect a new Mac approval.
4. Revoke on the Mac while the viewer is paused. Check that the button becomes read-only and that neither a reconnect nor a delayed tap can restore control. Repeat with Stop, lock, permission loss and removal of the pairing.

### Pointer and video timing

1. In Trackpad, follow the local marker over a grid at 1×, 2× and 4×, after panning, in both orientations and after switching displays. Hold a drag across fast reversals. Check the actual click target after settling. Repeat with Reduce Motion and with direct Touch. No local marker should cover View Only or Touch.
2. Compare LAN, direct cellular and a known relay. Record the classified path, RTT, pointer lane and Hz, encoder and decoder ms, send queue in frames, stale drops, fps, coded size and measured Mb/s. Keep hostnames, addresses, keys and images out of the report. Verify the stream fallback with a peer without datagrams. Audio and releases should continue while video slows.
3. With Sharp Text and a 20 Mb/s ceiling, use a cleared 2476 × 1600 desktop with small terminal text and a repeatable scroll. Keep the same display, zoom, route and orientation. Run View Only, Interactive without touching the screen, then Trackpad travel at about 60 Hz. Repeat the time sequence entirely in View Only. Let the one-second pointer counter expire between phases. Compare recent payload separately from the target. Record thermal state and any change of route.
4. On the previous build, the landscape controls could reduce the drawable even at 3×. During movement normal in-flight video could engage a 1672 × 1080 encoder and force keyframes on the way in and out. A discarded coded prediction could force another keyframe. The [paired software measurements](BENCHMARKS.md#interactive-video-parity) are the reference. Expect 2476 × 1600 in all three phases, no input-triggered reconfiguration or IDR, zero idle pointer Hz and at most one write with two pictures awaiting ACKs. Inspect actual coded size and all available timings. Verify keyframes from an instrumented run only. A periodic sync, actual loss, display switch or explicit quality change has a separate cause.
5. Rotate both ways, switch Touch and Trackpad, open Dev and the HUD, pause and resume. Keep text at the same magnification and check the usable desktop never jumps when toggling. Stop scrolling, move across mostly static text and let the display settle. Expect a single bounded residual after about 180 ms when delivery permits, with no resolution restoration step. Record deferred or skipped detail. The [local fixture](Tests/NearviewTests/InteractiveVideoTests.swift) measures capture to decode on one machine. Use an external high-speed camera and a harmless grid for actual input-to-photon delay.

#### Software comparison for the attended check

Use the [full measurements](BENCHMARKS.md#interactive-video-parity) as a local reference. The iPhone 17e Simulator reproduced a 1504 × 846 to 1226 × 690 landscape change in the earlier build. The same layer now holds 1504 × 846 at 3×. The five local 50 ms simulated-relay trials used three consecutive 1.5 s windows. Values below are medians. Source-to-decode excludes display and optical delay.

| Host | Width in View Only / idle / moving | Target Mb/s | IDRs through drain | Mean active writes | Source-to-decode ms |
|---|---|---|---:|---|---|
| `f135a3a8` | 2476 / 2476 / 2476 → 1672 | 7 / 7 / 7 | 6 | 0.223 / 0.227 / 0.224 | 48.69 / 50.82 / 55.99 |
| Fixed | 2476 / 2476 / 2476 | 7 / 7 / 7 | 0 | 0.208 / 0.102 / 0.054 | 49.91 / 51.50 / 51.17 |

The old motion encoder requested 5.95 Mb/s at a 7 Mb/s path target. Both hosts peaked at one active write and two pictures in flight. Both offered zero movement datagrams while idle. The fixed host also stopped polling for cursor feedback while idle. In a separate trial, 30 ms of extra application ACK delay drove the earlier build to 1.2 Mb/s even when it stayed in View Only. Across five rounds with that delay the fixed host kept the 7 Mb/s target, with or without approval. This controlled failure does not establish the cause on a particular phone.

### One approval and five returns

1. Keep a person at the Mac. Use a disposable editor and clear every shared display of personal information. On a new display share, verify **View Only**, the floating **Stop** and no clipboard consent. Pairing alone must never permit input. A window stays View Only.
2. Choose **Allow Interactive** at the Mac. Check the **Interactive** badge and the checked **Keep Interactive across reconnects** in the host panel. With a harmless modifier and drag held, switch away from the phone. Verify that the app switcher is covered, all keys and buttons are up on the Mac, capture pauses and **Stop** stays reachable.
3. Return five times, including once after a minute. Check fresh pixels, a working pointer, Trackpad or Touch, the Dev bar and no replay of held input. For an active viewer, confirm Interactive returns only after the host recognizes the same viewer and receives its first picture signal. Clipboard must remain off after each reconnect. Repeat across a brief cellular or relay interruption.
4. Tap **Disconnect**. The app must remain disconnected when foregrounded. Reconnect manually to the same share. Expect the previous viewer mode only if the host kept approval. Disable retention on the Mac, disconnect and reconnect. Expect View Only. Repeat after **Switch to View Only** both during a connection and in the gap between connections.
5. In separate trials use **Stop**, quit, lock, remove the viewer, revoke Accessibility and change the paired viewer. Verify that no approval can be reused. After any new Start, even with the original phone, expect View Only. Check for stuck input in the Mac app and release locally if necessary.

### Clarity on a real display

1. Use the same generated text, thin lines and menu labels for all runs. Record the source’s logical size and backing resolution. Set the host ceiling to 20 Mb/s. In **Video quality** compare Sharp Text, Balanced and Data Saver. A 2880 × 1800 source should show decode sizes 2560 × 1600, 1728 × 1080 and 1152 × 720. Check that smaller sources stay native.
2. Tap the iPhone telemetry control in the footer or, during landscape Interactive, in the top row. On Mac use the gauge or **⌥⌘I**. On Android use **Quality → Show telemetry**. Record codec, capture and decode sizes, preset, target, recent kb/s and refinement status from the local **Session Report**. Exclude identifiers, desktop content and clipboard data.
3. Check static text, slow scrolling and a sudden stop. Expect a single still pass after about 180–230 ms plus delivery time on a clear path. Recent traffic may then reach zero. Data Saver shows refinement off. Repeat on Direct P2P and a known relay. Observe the target back off on sustained congestion, then recover with active motion. Record any repeated deferral or skip with the route, RTT and queue delay.
4. Compare Fit, 2×, 3× and 4× in portrait and both landscape orientations. Inspect static text during zoom without moving the source. Check edge alignment, letterboxes and pointer mapping. Verify physical iOS hardware decode separately. Record Android hardware decode and SurfaceView output separately from JVM results. See [measurement boundaries](ARCHITECTURE.md#owner-measurements).

### Display change and cutoff

1. Use two cleared displays with different scales and aspect ratios. Place the second left of or above the primary. Start with switching off. Confirm that a window, single-source session and older viewer each have no switcher. A viewer cannot expand access.
2. End sharing and choose **Display → Allow switching between all displays**. This includes screens attached later. Enable safe system audio and keep the floating **Stop** in reach. On each current viewer confirm View Only. Select the other display, then switch back. Check the active label, correct aspect fit, uninterrupted audio, immediate fresh pixels, same session and visible Stop. Repeat with a still screen and two displays of equal size.
3. With local approval and the toggle on, check center and corners at 1× and 4×. Hold a drag and a modifier while switching. Both must release on the old display. Input must stay blocked until the new image and coordinate mapping are active, then Interactive must return. Check OS state independently of counters. Repeat with the toggle off and expect View Only. Compare the display number in the floating panel and viewer menu.
4. Attach another cleared screen. Select it, then unplug it. Confirm the inventory updates, the primary appears and input stays gated until mapped under the same approval. Record any loss of video or audio, app reconnect or failure of Stop. Cancel immediately if content outside the approved set appears. Stop sharing and confirm that all-display access is off at the next Start. Check the original single-source cutoff separately.

### Relay and mobile checks

1. Follow the [relay kit](Deploy/iroh-relay/README.md) on an authorized deployment. Check renewal state, firewall, admission policy and HTTPS health on two distinct origins. Create a multi-relay code. Scan and compare the populated order and both fingerprints before approval. **Test Relays** should show RTT or an unreachable row without leaking a host in an exported report. Try one invalid entry, cancel edits and reopen. Cancel a scanned invitation and confirm the previous policy returns. Repeat with one origin and a v0.3 viewer.
2. With direct paths unavailable, check **Custom Relay** and fail the serving region in a controlled test. Verify the alternate works without re-pairing. Distinguish an uninterrupted session from a reconnect that requires fresh authentication and a new grant. Check **Public Relay** only with Auto, and verify **Direct only** never falls back to a relay. Compare **LAN** and **Direct P2P** with known routes. Keep all real identifiers and server logs private.
3. In View Only, pinch, pan and reset with **1×**. Confirm zero remote input. With local approval use **Touch** to tap targets beside each letterbox edge, pan with two fingers and rotate the device. In **Trackpad** check one-finger movement, left tap, two-finger right tap, horizontal and vertical scrolling, and double-tap-and-drag. Check that opening controls or changing mode releases a drag.
4. With Bluetooth and USB keyboards, check Cmd, Ctrl, Option, Shift, arrows, Esc, Tab and F1–F12 in a harmless editor. Note shortcuts reserved by the local OS. Hold multiple keys and a drag during background, lock, lost link and Stop. Verify no stuck controls, no replay on return, and no return after Stop. Check VoiceOver and TalkBack in both orientations. Record hardware decoder status separately from visible output.

## v0.3 cellular with VPN off

**Physical iPhone pass reported by the owner.** At `v0.3-dev` revision `49f92e2a`, a real Mac and iPhone streamed over cellular with the VPN off using **Direct P2P (No VPN) → Auto**. The owner confirmed audio, acceptable latency and automatic reconnect after switching apps. This is a functional pass. No numeric timing, selected route, relay transition or full set of cutoff results was recorded. Android hardware qualification remains open.

### Repeat the test

Use v0.3.0 or matching development builds on both devices. Leave the Mac awake, online and attended. Use a disposable test display without private content. Turn off Tailscale and other VPNs on both sides for this test. A v0.2 build has no v3 option. Review the [network boundary](SECURITY.md#network-boundary) before using Auto.

1. On the Mac choose **Listen on → Direct P2P (No VPN)**, **Auto** and **Create pairing code**. On iPhone choose **Direct P2P (No VPN)** and scan or paste the code. On Android choose **Scan QR code** or **Enter pairing code**. Choose Auto. Compare every group of the Mac fingerprint before requesting pairing. Compare the viewer’s fingerprint at the Mac before **Approve viewer**. Check rejection, a two-minute expiry and single use with separate codes. Do not record or share a real code.
2. Choose a display and **Start sharing** on the Mac. Confirm the floating **Stop** panel stays visible. Tap **Connect to Mac** on current viewers or **Connect in View Only** on v0.3 Android. Check the initial state is View Only, clipboard off and no held input. A paired viewer alone cannot start capture.
3. On Wi-Fi, record the observed route and RTT. Turn off Wi-Fi on the phone and confirm it has carrier data. Test a fresh connection with Wi-Fi still off, then switch Wi-Fi on and off during playback. **LAN**, **Direct P2P** and **Encrypted Relay** are observed routes. A relay may appear before a direct path. A migration may keep the same session. For the v0.3 baseline expect View Only. For a current approved share check the [return matrix](#one-approval-and-five-returns). Record time to picture and sound, minimum RTT, queue delay and any interruption. Do not infer a relay from latency.
4. Repeat [five returns and audio](#return-and-audio-check) and [held-input cutoffs](#interactive-safety) on cellular. Verify a shield in the app switcher, no background playback, no stale frame and no replayed input. Try Stop while the phone is offline, start a different share and verify automatic return cannot join it. A deliberate Disconnect must stay disconnected.
5. On a suitable restricted network, check Auto with a relay path. Separately try **Direct only** on the same LAN, then away from it. Without a reachable private hint expect failure and no fallback. For **Custom relay**, use the same trusted HTTPS origin on both devices. Check an invalid origin, an unreachable relay without a direct path and a return to Auto. Do not publish server names or any network addresses.
6. On physical iPhone verify hardware VideoToolbox decode, stereo speaker and Bluetooth recovery, the Dev bar and clipboard with consent on both ends. On physical Android check hardware MediaCodec to SurfaceView, stereo AudioTrack, TalkBack, rotation, screen lock, manual input release and default-network changes. Test the standard and [callback variants](Apps/AndroidViewer/README.md#build-a-debug-apk) separately. Android does not request clipboard consent.
7. Export a local [Session Report](TESTING.md#mac-session-diagnostics). Check it contains route labels and measurements only. Share no raw logs, captures, keys, device labels, addresses or relay URLs.

## v0.2 device pass

Use two devices you control and disposable, non-sensitive content. Keep someone at the host with Stop visible. End the session before changing the source or permission settings. These physical checks remain open.

1. **Pair and switch networks.** Select the Mac’s Tailscale or WireGuard address, scan its QR with the iPhone and compare both fingerprints. Try a denied camera permission and the manual fallback. Check the same code cannot be reused. Verify private numeric routing and MagicDNS. While viewing over the VPN, switch Wi-Fi → cellular and back. Expect a fresh connection to the same armed host when the private route returns. Expect View Only and clipboard off. Repeat with the VPN disconnected and confirm no public fallback.
2. **Check native codecs and audio.** Use H.264 and HEVC separately. Verify hardware encode and decode on the physical devices. With harmless sound, compare a synchronized flash and click, check volume, mute, headphones and a quiet interval followed by sound. Check Silent Mode, system audio permissions, and the scope of the system mix with a selected window. Start another share with host audio off and verify silence. Record any dropouts or accumulated delay.
3. **Check clipboard consent.** Use a fresh harmless string. Enable one side first, then both. Check foreground auto-sync, iOS Allow and Deny, the manual Paste action, both directions, an excluded pasteboard type and immediate revocation. Ensure a remote click cannot authorize host opt-in. Review local reports and traces for content before sharing any evidence.
4. **Check one-handed development.** In a disposable editor, try the Dev bar in both orientations with and without an external keyboard. Add, edit, reorder and delete a macro. Try sticky Ctrl+C, Cmd+K, all arrows and an inert snippet. Verify the snippet adds no Return. Check Disconnect and Stop stay reachable, including with the software keyboard open in the macro editor. With an external keyboard attached, make sure local sheet interactions produce no remote input. Repeat the [safety cutoffs](#interactive-safety) for modifiers, backgrounding, display sleep, link loss and host lock. Confirm no held keys remain at the OS.
5. **Check text and power.** Compare Balanced with Text Priority on small terminal text. Let a static build sit, inspect idle bitrate and audio continuity, then move the pointer or type once. Check first-frame recovery on live capture, battery and thermal behavior, VoiceOver, toolbar contrast in both appearances, Reduce Motion and the actual app-switcher snapshot. The lab’s zero idle video bytes do not establish radio or battery savings.

## Return and audio check

1. Keep someone at the Mac. Silence sensitive apps and choose a disposable window that plays a harmless stereo clip. A window selection can still capture other system audio. Keep **Share system audio** on, start sharing once and connect the paired iPhone on the selected private route. Leave control and clipboard off.
2. Open **Audio and clipboard → Session activity** on the phone and **Session details** on the Mac. With Silent Mode enabled and media volume audible, confirm **Audio QUIC connected**, increasing non-silent capture and sent/received Opus packet counts, increasing decoded, rendered and non-silent output frames, a running engine, the expected route and Unmuted. Check actual sound by ear. Peer readings can lag a probe.
3. Mute, unmute and vary volume. Confirm the local buffer clears and capture continues. Try speakers, wired or Bluetooth headphones, an interruption and a quiet interval followed by sound. Note the active rate and verify left/right placement with a known stereo clip. Never include raw media or device names in results.
4. Switch apps and return five times, once after a minute. Inspect the switcher for the opaque shield. The Mac should stay at **Waiting for paired viewer to reconnect** with **Stop** visible. Check idle load and the end of capture. Return should show **Reconnecting…**, then fresh video and sound in View Only with clipboard off. Test the separate [input safety steps](#interactive-safety) with harmless content.
5. Choose **Disconnect** on the phone, switch apps and return. Expect no attempt. Connect manually without restarting the host. Choose **Stop** on the Mac and confirm the phone stays disconnected. Repeat with Stop while the phone is away, then start a new share. The previous intent must not enter it. Stop sharing at the end.

If sound is missing, locate the first stalled counter while the clip plays. Zero non-silent capture points to the source, permissions or capture format. A gap before received packets calls for checking audio negotiation and the private route. Received packets without decoded frames call for checking drops and codec errors. Decoded frames without output call for checking mute, gain, engine and route. Non-silent output with no audible sound requires checking the actual device output and media volume. See [audio architecture](ARCHITECTURE.md#independent-audio-path).

## Live desktop feel

The [Wi-Fi benchmark](BENCHMARKS.md#physical-iphone-18-pro-max-over-real-wi-fi) used generated frames and mock input. Live Mac-to-iPhone interactive control was confirmed separately for v0.1. Use this checklist to repeat the test on each OS and device combination.

1. On the attended Mac, open `.build/apps/NearviewHost.app`. Choose **Window → Load sources** and grant Screen Recording to **Nearview Host**. Reopen it if macOS asks. Select a harmless window with scrolling text and the Mac’s private Wi-Fi address.
2. Open the installed **Nearview** on the phone. The regular app has its own permission and pairing. Allow Local Network if prompted. Compare and exchange all eight code groups in person using [the pairing steps](README.md#run-locally). Start sharing, then connect in **View only**.
3. Look at small text, scrolling, zoom and responsiveness. Note any recurring pauses. On a Mac viewer, compare **VSync Off / On** with ⌥⌘V for tearing and delay. The phone uses platform synchronization. Stop sharing when finished.

## Interactive safety

Only if testing control, select a display cleared of sensitive material and connect the phone again in view-only mode. A window always stays view only. Enable **Nearview Host** under **System Settings → Privacy & Security → Accessibility**, then approve **Allow Interactive** locally. Check pointer accuracy and keyboard input in a disposable document. With a harmless drag or Shift held, use **Stop**, then repeat with **Lock Screen** in a fresh session. Confirm the view clears, the Mac has no stuck keys or buttons, and control requires new approval. If anything sticks, release it locally and leave control off.

## Owner Test Feedback Template

```text
Build, policy, route before and after Wi-Fi changes, time to recovery ___
Live ScreenCaptureKit and permissions [Pass / Fail] ___
Five returns, shield, Stop and manual Disconnect ___
Audio counters, route class, Silent Mode and audible stereo ___
Small text, scrolling and pauses ___
Mac VSync Off vs On, tearing and delay ___
Pointer and keyboard accuracy ___
Stop / Lock Screen, any stuck inputs or stale view ___
Reviewed counters from a local session report, if relevant ___
```

Leave out addresses, device codes, window titles and typed content.

## Optional 240 fps camera test

Film a physical input indicator and the matching phone patch together at a verified 240 fps. Use an original, unretimed clip, count misses and compare at least 100 isolated events. Each frame spans about 4.17 ms before exposure and rolling-shutter uncertainty. See [the camera analyzer](Scripts/camera.py). This is the remaining test for the 50 ms input-to-photon hypothesis.
