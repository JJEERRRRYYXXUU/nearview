# Nearview for Android

This experimental viewer connects to an attended Nearview Mac host on a private LAN, an overlay or an authenticated iroh path without a VPN. The app uses Kotlin, Jetpack Compose Material 3 and Android views with minimum API 28 and target API 35. The [Rust core](../../Core/nearview-core/README.md) owns transport, enrollment, grants and input. Android owns the display, sound, camera and local key protection. A debug-signed preview is available with the [private v0.3.0 release](../../README.md#android-preview). Build it locally with the steps below. Signing keys and APKs stay out of source control.

## Check the sources without a device SDK

From the repository root with Rust, Python 3 and JDK 17, run

```sh
bash Scripts/check-shared.sh
```

For the Android part alone with Cargo and JDK 17 on PATH, run

```sh
cd Apps/AndroidViewer
./gradlew --no-daemon -PjvmOnly :host-tests:test
```

The pinned wrapper uses Gradle 8.9. The [host harness](host-tests/build.gradle.kts) compiles the media, policy, viewport, input and generated binding sources against API 35 framework classes and tests the desktop Rust library through JNA. These tests include the shared viewport vectors, pointer gestures, Unicode input and sticky modifier cutoffs.

The Android plugin runs resource-dependent checks with `:app:testDebugUnitTest`. Robolectric exercises secure startup on API 28, 29 and 35. A [test-only key provider](host-tests/src/test/kotlin/local/nearview/viewer/TestKeyStore.kt) exercises pairing review, encrypted restore and recovery from damage. [Compose UI tests](host-tests/src/test/kotlin/local/nearview/viewer/PreviewTest.kt) use native Android graphics on the JVM with synthetic display, grant and keyboard data. Inspect the ignored PNGs under `app/build/previews`. The preview checks actions, the SurfaceHolder's fixed pixel request, surface identity and view geometry using a blank secure SurfaceView and synthetic IME insets. The [rotation test](app/src/uiTest/kotlin/local/nearview/viewer/OrientationTest.kt) runs the real Activity with a dormant worker and a simulated grant through a configuration change and backgrounding. Hardware decode, panel timing, lock behavior and particular keyboard apps require a device. Android framework test classes, desktop JNA and test fixtures stay outside the app.

## Build a debug APK

Install JDK 17, rustup with stable Rust and Android SDK Command-line Tools. Set `ANDROID_HOME` to the SDK directory. If those packages are missing, one compatible setup with `sdkmanager` on PATH is

```sh
sdkmanager --sdk_root="$ANDROID_HOME" --install "platform-tools" "platforms;android-35" "build-tools;35.0.0" "ndk;27.2.12479018"
```

Review the Android license prompts locally. The app uses AGP 8.7.3, Kotlin 2.0.21 and NDK r27. A complete `ANDROID_NDK_HOME` at version 27.x takes priority, followed by the highest complete 27.x revision under the SDK. Gradle, the Rust linker and the APK check share [one selector](../../Scripts/android_ndk.py). From this directory on macOS or Linux run

```sh
rustup target add aarch64-linux-android x86_64-linux-android
./gradlew :app:assembleDebug :app:testDebugUnitTest :app:lintDebug
```

Alternatively run `bash Scripts/check-shared.sh --apk` from the repository root once the SDK and Rust targets are installed. On macOS the script can locate the standard Android SDK or Homebrew’s command-line tools when no SDK path is configured. This lookup applies only to that command. Gradle invokes [binding generation](../../Scripts/generate-uniffi-bindings.sh) and the [NDK build](../../Scripts/build-android-core.sh) before compiling the application. The [bridge check](../../Scripts/bridge_audit.py) verifies the generated language declarations, CPU, 16 KB load alignment and every required dynamic symbol before packaging. Gradle packages `libnearview_bridge.so`, JNA and AndroidX graphics-path for arm64-v8a and x86_64. The expected local output is `app/build/outputs/apk/debug/app-debug.apk`. Keep private signing and device configuration out of the project. An emulator may lack a qualifying hardware video decoder.

The [APK verifier](../../Scripts/check-android-apk.py) reopens the final archive. It checks the manifest, DEX, generic debug identity, 16 KB alignment, the exact native library set and expected graphics-path hashes, v3 protocol strings, all bridge exports and privacy. The standard build requests only CAMERA and INTERNET. [PathWatch](app/src/main/kotlin/local/nearview/viewer/PathWatch.kt) compares a transient hash of active interfaces once a second during a P2P session. It never logs the addresses.

Android requires ACCESS_NETWORK_STATE to register a default-network callback. To test immediate ConnectivityManager notifications, build this opt-in variant from the repository root. It writes the same output filename. Rebuild the standard APK to return to the two-permission configuration.

```sh
(cd Apps/AndroidViewer && ./gradlew -PnetworkCallback=true :app:assembleDebug :app:lintDebug)
python3 -B Scripts/check-android-apk.py --network-callback
```

## First connection

1. On the Mac keep sharing stopped. For cellular without a VPN choose **Direct P2P (No VPN)** and **Auto**. For the private transport select a LAN or overlay address. Create a pairing code.
2. Choose **Scan QR to Pair** or **Paste pairing URI**. For Direct P2P review the [relay policy](../../SECURITY.md#network-boundary) and use the same choice on both devices. Scanned custom lists are prefilled. Review one origin per line and use **Test Relays** to check HTTPS reachability and RTT. Two or more origins require v0.4 on both ends. If a legacy Mac offers several addresses, select the reachable LAN or overlay address. Compare every group of the Mac fingerprint before requesting pairing. Compare the viewer fingerprint on the Mac before approving. With **Enter host details**, also enter the viewer fingerprint on the Mac manually. A changed pin requires explicit removal and a fresh comparison.
3. Choose **Start Sharing** on the Mac. On Android tap **Connect** in **Saved Macs**. The viewer remembers one verified Mac. Its card shows the connection type until an actual path is known, then the last measured path. Use the gear to rename the Mac locally, review relays for a Direct pairing or change playback preferences. Audio starts off. Forgetting the Mac removes its saved pin, label and route together.
4. A display requires local approval for control on the Mac. A window stays View Only. After approval, tap **Interactive** to pause control and **View Only** to resume while the same approval remains valid. The Mac can revoke it immediately.
5. **Disconnect** ends viewer intent. **Stop** on the Mac ends the share. An app switch clears the screen, closes the connection and releases held input. A foreground return is limited to the same paired endpoint and sharing generation and requires a fresh handshake. Lock, process death and manual disconnect discard that intent. A deliberate reconnect to the same running share can still receive a new Interactive grant when **Keep Interactive across reconnects** remains enabled on the Mac. New shares start in View Only.

## Viewing and control

The secure video surface fills the window. The status pill, controls, keyboard and dialogs sit over it. Tap the status dot for route, latency, media details and **Session Report**. Use **More controls** for display switching, **Quality**, sound and **Developer keys**. Wide screens expose these controls directly. Use the down arrow or double-tap with two fingers to fold the controls into a small edge tab. Disconnect is the top-right close button with controls shown.

- Portrait opens in **Readable** at twice Fit. Landscape opens in **Fit**. Tap the zoom pill to cycle to **1×** for coded pixels at physical screen size, then **Fit** and **Readable**. Pinch to zoom and pan with two fingers while zoomed. Double-tap in View Only or Touch to change zoom. The rotate button requests the other orientation even with device auto-rotation off. **Auto** restores the system preference. Large-screen or multi-window Android configurations can override a requested orientation.
- **Trackpad** starts with relative movement. The viewport follows the pointer near a cropped edge. Tap to click, use two fingers to secondary-click, scroll with two fingers at Fit or double-tap and drag. Switch to **Touch** to tap a specific location. A long press or two-finger tap secondary-clicks. The first tap is held briefly so a double-tap can change the view without sending clicks.
- Choose an active display label to switch monitors when allowed. The host releases held input and waits for fresh output and a new mapping before restoring an existing approval. **Quality** offers Sharp Text, Balanced or Data Saver. The hardware decoder, [protocol limits](../../PROTOCOL.md#live-video-quality) and Mac ceiling govern available choices.
- **Dev** contains persistent modifier buttons, special keys and local macros. **Clear** releases held keys. **Edit** changes shortcuts or single-line snippets. Closing Dev or opening a sheet releases held input. Bluetooth and USB keys use the same grant and held-state rules.

## Typing

Tap the keyboard icon while Interactive. The native IME sends committed characters, Backspace and Return. Unfinished international composition stays local. Scroll the accessory row for Esc, Tab, arrows and forward delete. **Fn** reveals F1–F12 and navigation keys. Hold a special key to repeat.

Tap Command, Option, Control or Shift once to apply it to the next key. Double-tap to lock it and tap again to release. Command and Control reveal shortcut buttons. The viewer releases held keys when you dismiss the keyboard, switch to Compose, pause control or leave the session.

Tap the pencil for **Compose or dictate**. This local text field uses the selected keyboard’s autocorrection, paste and dictation features. Their availability and privacy depend on the keyboard and OS. Nearview requests no microphone permission. **Send** queues Unicode text without adding a Return. Existing line breaks and tabs press Return and Tab on the Mac, which can execute commands. Review multiline text before sending. A draft is limited to 8,192 UTF-8 bytes and 64 wire events. Keyboard dismissal, revocation and backgrounding discard the draft. The viewport pans above the IME and accessory row, then returns to its previous offset on dismissal.

## Platform boundaries

- [MainActivity](app/src/main/kotlin/local/nearview/viewer/MainActivity.kt) sets FLAG_SECURE, suppresses recents screenshots on supported systems and installs a synchronous opaque cover. It ignores incoming pairing links. Camera access is optional. [PairCamera](app/src/main/kotlin/local/nearview/viewer/PairCamera.kt) decodes bounded QR frames locally with ZXing and passes only a candidate code to Rust.
- [Vault](app/src/main/kotlin/local/nearview/viewer/Vault.kt) uses a non-exportable Android Keystore AES key. Versioned authenticated encryption protects the legacy P-256 identity, v3 Ed25519 seed, one paired Mac with policy and local macros in the application’s no-backup directory. The identity is a wrapped software key. Missing protected storage fails closed. Confirmed reset removes this viewer’s identity, pairing and macros. No network authority, invitation or return intent is saved.
- [HardwareVideo](app/src/main/kotlin/local/nearview/viewer/HardwareVideo.kt) uses MediaCodec directly on the secure SurfaceView. Compressed input crosses the language boundary. Decoded pixels stay out of CPU image buffers. API 29+ requires the platform hardware classification. API 28 uses a restrictive vendor-name heuristic. Request low latency through supported standard and recognized integer vendor keys. Return older decoded buffers without rendering and request an IDR if a coded reference is lost. A compressed input acknowledgement alone cannot reopen Interactive for negotiated quality. The worker signals the current geometry once MediaCodec releases its first decoded output to the secure surface.
- [OpusOutput](app/src/main/kotlin/local/nearview/viewer/OpusOutput.kt) decodes 10 ms stereo Opus blocks to 48 kHz PCM and requests low-latency AudioTrack playback. Prime at 20 ms. Keep at most 40 ms on WAN or 60 ms on LAN in the software playout window. Mute clears the queue. A route change discards stale audio and recreates playback. Audio failure leaves video available.
- [MobilePointer](app/src/main/kotlin/local/nearview/viewer/MobilePointer.kt) interprets contacts in dp and maps physical key codes to USB usages. Rust supplies the pan bounds, acceleration and inverse transform. The secure surface stays full size. Android applies only a compositor transform. A display callback retargets from the current offset and snaps to the destination when system animations are disabled.
- [Controls](app/src/main/kotlin/local/nearview/viewer/Policy.kt) submit typed actions for the current grant epoch. The Rust ledger validates every edge. The viewer has no clipboard synchronization or independent input grant. [Peer lanes](../../PROTOCOL.md#session-streams) keep input and Opus ordered independently of video.

## v0.4 Android playback and input check

The standard APK ran on a disposable ARM64 AOSP 35 phone with a software keyboard, system rotation locked in portrait and no accounts, camera or audio output. The Mac sent generated H.264 pictures on a Direct only connection and recorded input in memory. The driver compared both test fingerprints before approving. Each new share opened in View Only.

- **Full window.** The same secure video layer and activity process survived 11 checks across the HUD, folded controls, pause, Live, shortcut chips, Compose, keyboard dismissal, landscape, landscape keyboard and return. The view hierarchy measured 1080 × 2400 or 2400 × 1080. SurfaceFlinger reported advancing presentation timestamps and the video layer frame number advanced from 32 to 599. Its source crop and output size stayed constant under the portrait overlays. Opening Live moved the projected picture up 515 pixels. Dismissal restored the original rectangle.
- **Navigation.** For a 960 × 540 source, 1× drew 960 × 540 pixels and Fit drew 1080 × 608 in portrait. Pointer movement retained the same coded dimensions and the datagram lane. Both display changes and the three quality selections completed on one connection. The second display decoded at 1024 × 768, or 960 × 720 for Data Saver.
- **Typing and authority.** The keyboard accessory cleared the real IME in both orientations. The recorder saw the Command and C down and up sequence, followed by a separate eight-byte draft only on Send. A locked modifier released on dismissal, local pause, host revocation, app switching and Stop. The same viewer process returned without an open keyboard. Stop returned to Saved Macs.

These are local virtual-device results. They do not measure physical decoder latency, audible sound or radio handoff. For a repeat, inspect layer identity separately from layer order, compare the app view bounds with the full window and check actual timestamps. A source crop can change with zoom or keyboard pan without changing the decoder surface.

## Android 35 emulator check

In v0.3, both debug variants ran in a disposable ARM64 AOSP environment with no accounts, camera or audible output. The viewer entered a v3 code, checked both fingerprints over Direct only, restored the protected pairing after process restart and retained it across an APK update. The Mac host generated H.264 and stereo tones. SurfaceFlinger reported presentations for the viewer’s SurfaceView and the viewer reported decoded Opus blocks. The standard APK rejoined five times after going to the launcher, each time in View Only. Host Stop returned the viewer to the paired screen.

The callback variant also recovered from disabling virtual Wi-Fi and rejoining the virtual access point. The host observed a fresh authenticated connection. Wi-Fi being enabled alone did not guarantee a usable route. For a repeat, verify association first, then check the measured path, playback, another app switch and terminal Stop. A virtual network does not establish carrier behavior, and emulator codec classification does not qualify a physical hardware decoder.

## Physical verification still required

Use a benign test window and compare both devices in person. Check secure recents and lock behavior, QR permission denial, manual pairing, failed pins, enrollment cancellation, foreground return and Stop followed by a new Start. Check hardware-backed playback with each codec, rotation, keyboard and TalkBack, sound on speaker and headphones, an interrupted VPN, the [no-VPN cellular steps](../../HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off) and zero held inputs on both ends after every cutoff. Separate successful media submission from presentation and audible playback. See the [verification record](../../TESTING.md#shared-core-and-android).
