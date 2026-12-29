# Nearview owner checks

## v0.3 cellular with VPN off

**Physical iPhone pass reported by the owner.** At `v0.3-dev` revision `49f92e2a`, a real Mac and iPhone streamed over cellular with the VPN off using **Direct P2P (No VPN) → Auto**. The owner confirmed audio, acceptable latency and automatic reconnect after switching apps. This is a functional pass. No numeric timing, selected route, relay transition or full set of cutoff results was recorded. Android hardware qualification remains open.

### Repeat the test

Use v0.3.0 or matching development builds on both devices. Leave the Mac awake, online and attended. Use a disposable test display without private content. Turn off Tailscale and other VPNs on both sides for this test. A v0.2 build has no v3 option. Review the [network boundary](SECURITY.md#network-boundary) before using Auto.

1. On the Mac choose **Listen on → Direct P2P (No VPN)**, **Auto** and **Create pairing code**. On iPhone choose **Direct P2P (No VPN)** and scan or paste the code. On Android choose **Scan QR code** or **Enter pairing code**. Choose Auto. Compare every group of the Mac fingerprint before requesting pairing. Compare the viewer’s fingerprint at the Mac before **Approve viewer**. Check rejection, a two-minute expiry and single use with separate codes. Do not record or share a real code.
2. Choose a display and **Start sharing** on the Mac. Confirm the floating **Stop** panel stays visible. Tap **Connect to Mac** on iPhone or **Connect in View Only** on Android. Check the initial state is View Only, clipboard off and no held input. A paired viewer alone cannot start capture.
3. On Wi-Fi, record the observed route and RTT. Turn off Wi-Fi on the phone and confirm it has carrier data. Test a fresh connection with Wi-Fi still off, then switch Wi-Fi on and off during playback. **LAN**, **Direct P2P** and **Encrypted Relay** are observed routes. A relay may appear before a direct path. A migration may keep the same session. A new connection must start View Only. Record time to picture and sound, minimum RTT, queue delay and any interruption. Do not infer a relay from latency.
4. Repeat [five returns and audio](#return-and-audio-check) and [held-input cutoffs](#interactive-safety) on cellular. Verify a shield in the app switcher, no background playback, no stale frame and no resumed control. Try Stop while the phone is offline, start a different share and verify automatic return cannot join it. A deliberate Disconnect must stay disconnected.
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

Only if testing control, select a display cleared of sensitive material and connect the phone again in view-only mode. A window always stays view only. Enable **Nearview Host** under **System Settings → Privacy & Security → Accessibility**, then approve **Allow control** locally. Check pointer accuracy and keyboard input in a disposable document. With a harmless drag or Shift held, use **Stop**, then repeat with **Lock Screen** in a fresh session. Confirm the view clears, the Mac has no stuck keys or buttons, and control requires new approval. If anything sticks, release it locally and leave control off.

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
