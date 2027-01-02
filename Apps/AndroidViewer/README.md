# Nearview for Android

This experimental viewer connects to an attended Mac or [Windows PC](../WindowsHost/README.md) over authenticated iroh. The Mac also supports the older private LAN and overlay protocols. The app uses Kotlin, Jetpack Compose Material 3 and Android views with minimum API 28 and target API 35. The [Rust core](../../Core/nearview-core/README.md) owns transport, enrollment, grants and input. Android owns the display, sound, camera and local key protection. Install the [signed v0.5.0 APK](https://github.com/JJEERRRRYYXXUU/nearview/releases/tag/v0.5.0) or build it locally with the steps below. The [older v0.3.0 preview](../../README.md#android-preview) used a different signing key. Signing keys and APKs stay out of source control.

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

The Android plugin runs resource-dependent checks with `:app:testDebugUnitTest`. Robolectric exercises secure startup on API 28, 29 and 35. A [test-only key provider](host-tests/src/test/kotlin/local/nearview/viewer/TestKeyStore.kt) exercises pairing review, encrypted restore and recovery from damage. [Compose UI tests](host-tests/src/test/kotlin/local/nearview/viewer/PreviewTest.kt) use native Android graphics on the JVM with synthetic display, grant and keyboard data. Inspect the ignored PNGs under `app/build/previews`. The preview checks actions, the SurfaceHolder's fixed pixel request, surface identity and view geometry with a blank secure SurfaceView and synthetic IME insets. The ten-cycle test uses the app’s focused InputConnection and Robolectric’s InputMethodManager, checks accepted text at every opening and rejects stale connections after each dismissal. The Rust ledger must have no held keys left. Proximity tests exercise the real stage touch path, pass-through, edge restoration and reduced motion. The [rotation test](app/src/uiTest/kotlin/local/nearview/viewer/OrientationTest.kt) runs the real Activity with a dormant worker and a simulated grant through a configuration change and backgrounding. Hardware decode, panel timing, lock behavior and particular keyboard apps require a device. Android framework test classes, desktop JNA and test fixtures stay outside the app.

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

## Release builds

From the repository root run `bash Scripts/check-shared.sh --apk`. This builds the signed debug APK and the non-debuggable, R8-minified release with resource shrinking. [Keep rules](app/proguard-rules.pro) preserve UniFFI classes, native bindings, JNA callbacks and structure field names. The verifier inspects the final DEX types, native library symbols, ABI sets, manifest, permissions, alignment and signing state. Test a minified build on each supported architecture before distribution.

| Build | Output under `app/build/outputs/apk/` | Intended use |
| --- | --- | --- |
| Debug | `debug/app-debug.apk` | Testing with `adb install -r`. CI offers a copy named `NearviewAndroid-debug.apk`. |
| Release without local keys | `release/app-release-unsigned.apk` | Inspect or sign separately. Android requires a signature to install. |
| Locally signed Release | `release/app-release.apk` | Verify the certificate and test the update path before distribution. |

For a locally signed build, create `signing.local.properties` in this directory with `storeFile`, `storePassword`, `keyAlias` and `keyPassword` set locally. Point `storeFile` at a protected `.jks` or `.keystore`. Keep both files private and out of Git. Securely back up the key separately. CI ignores local signing settings. An incomplete local configuration stops the build.

Use `adb devices`, confirm the expected device is authorized and select it explicitly if more than one is present. Install a signed APK with `adb install -r app/build/outputs/apk/debug/app-debug.apk` from this directory. Open Nearview. Check the app process for fatal exceptions. Test pairing, connection, rotation and release of held input on disconnect. A signature mismatch blocks an update. Do not uninstall without deciding whether to discard pairings and local data. The test key from a hosted runner may differ after a rebuild.

Both standard APKs request only Camera and Internet. Camera hardware is optional. Paste a code on devices without a suitable camera. The signed application ID stays the same across phone and tablet layouts. Settings shows the app version and an optional support link. Opening Settings alone never starts a browser.

## First connection

1. Choose **Anywhere** for cellular or **Local Wi-Fi** for a private network. Open **Pair Device** on the host, even if another viewer is connected. For a Windows PC use its QR or copied code. A discovery result is only a hint. The viewer recognizes Mac, Windows PC, Linux PC and generic Computer labels.
2. Choose **Scan QR** or **Paste Code**. With camera access denied, use **Open Settings** or paste the one-time code. Compare each group of the host ID before requesting pairing. Compare the viewer ID on the host before approving. Manual setup requires entering the viewer fingerprint on the host.
3. For a direct connection, review the [relay settings](../../SECURITY.md#network-boundary) on both devices. Scanned custom lists are prefilled. Review one origin per line and use **Test Relays** to check reachability. Two or more origins require v0.4 on both ends. If a legacy host offers several addresses, select a reachable private address.
4. Choose **Start Sharing** on the host. Tap **Connect** in **Saved Computers**. The card shows the preferred connection type until a route has been measured, then the last route. Use **Verify ID** to recheck both fingerprints. For an Anywhere pairing, tap the route badge to open **Relay Settings**. **Settings** lets you rename the computer locally or change playback preferences. Audio starts off.
5. Android remembers one verified computer. You can review a new code while keeping that pairing. A different computer requires explicit replacement. A failed or cancelled scan preserves the old record. **Nearby Computers** searches for private addresses on request. A suggestion cannot pair or connect by itself.

## Viewing and control

The secure video fills the window behind the status pill, controls and keyboard. The green dot means the stream is live. Tap the status pill for connection and playback details.

- **View** is the default for each new share. A lock means the Mac has to approve control. Window shares stay view-only. After approval, the amber **Control** button pauses input. Tap **View** to resume under the same approval. The Mac owner can revoke control immediately.
- **Trackpad** moves the pointer relatively. Tap to click, tap with two fingers for a secondary click or double-tap and drag. At Fit, scroll with two fingers. **Touch** sends a tap to the location you touch. Long press or tap with two fingers for a secondary click. A brief delay distinguishes local gestures from clicks.
- A compact portrait phone starts in **Readable** at twice Fit. Tablets, landscape windows and widths of 600 dp or more start in **Fit**. Tap the zoom control to cycle through **Readable**, **Fit** and **1:1**. The last mode shows one coded pixel per physical screen pixel. Pinch to zoom and pan with two fingers while magnified. Double-tap to change zoom. The viewport follows the trackpad pointer when a cropped edge approaches.
- **Rotate** requests the other orientation even with device auto-rotation off. Choose **More** then **Auto Rotate** to restore the system preference. Some large-screen and multi-window configurations can override a requested orientation.
- The trackpad pointer dims the dock when it crosses into it. Taps and drags through the dimmed area reach the desktop. Move the pointer away or tap the small handle to restore the buttons. Tap the bright dock’s handle or double-tap with two fingers to fold the controls into an edge tab.
- **More** opens **Display**, **Quality**, **Audio**, **Clipboard**, **Stats**, **Report** and **Disconnect**. Only host-provided displays and quality options can be selected. When switching displays, the host releases held input until the new video and mapping arrive. The hardware decoder, [protocol limits](../../PROTOCOL.md#live-video-quality) and Mac ceiling govern quality.
- **Developer keys** adds persistent modifier buttons, special keys and local macros. **Clear** releases held keys. **Edit** changes shortcuts or single-line snippets. Closing this row or opening a sheet releases held input. Bluetooth and USB keys use the same grant and held-state rules.

**Disconnect** ends viewer intent. **Stop** on the Mac ends the share. An app switch clears the screen, closes the connection and releases held input. A foreground return requires a fresh handshake with the same Mac and share. Lock, process death and manual disconnect discard that return. A deliberate reconnect to the same active share can still receive a new grant when the owner has enabled **Keep Control on Reconnect**.

## Tablets and foldables

At 600 dp of available width, Home places Saved Computers and Nearby Computers side by side. A compact window or large font can stack them. Settings and QR scanning stay bounded in an expanded window. Camera and autofocus are optional. A fixed-focus camera can scan without an autofocus request. If neither camera is usable, choose **Paste Code**.

With Control active, move a mouse or trackpad over the desktop, drag, right-click or scroll without switching the touch mode. Middle click requires a current host. A pen points directly at the desktop. Use a physical keyboard for modifiers, function keys, arrows, Escape and Tab. Device shortcuts can be reserved by Android. The Keyboard button remains available for touch typing.

The [activity](app/src/main/AndroidManifest.xml) handles orientation, layout, density, size, keyboard and navigation changes in place. During a visible resize the video surface follows the window and the dock stays centered. Focus loss releases held input. Lock ends playback. See the [device checklist](../../HUMAN_CHECKPOINTS.md#tablets-and-foldables).

## Typing

While in Control, tap **Keyboard** or tap the desktop with three fingers to open or close live typing. The Android keyboard sends committed characters, Backspace and Return. Unfinished international composition stays local. Hold Esc, Tab, an arrow or Del to repeat. **Fn** reveals F1–F12 and navigation keys. On short screens the typing strip takes priority over the main dock. Its dismiss control stays pinned beside the keys.

Tap Command, Option, Control or Shift once for the next key. Double-tap to lock and tap again to release. Command reveals **Copy**, **Paste**, **Undo**, **Search**, **Apps** and **Save**. Control reveals **^C**, **^D**, **^Z**, **^L** and **^R**. Dismissing the keyboard, switching to the draft, pausing control or leaving the session releases held keys.

Choose **Type / Dictate** for a local draft with the selected keyboard’s autocorrection, paste and dictation features. Their availability and privacy depend on the keyboard and OS. Nearview requests no microphone permission. **More** → **Clipboard** opens guidance for pasting into this draft. Touch and hold in the field to paste. Nothing is synchronized automatically.

**Send** queues Unicode text without appending Return. Existing line breaks and tabs press Return and Tab on the Mac, which can execute commands. Review multiline text before sending. A draft is limited to 8,192 UTF-8 bytes and 64 wire events. Keyboard dismissal, revocation and backgrounding discard the draft. The viewport pans above the IME and accessory row, then returns to its previous offset on dismissal.

## Platform boundaries

- [MainActivity](app/src/main/kotlin/local/nearview/viewer/MainActivity.kt) sets FLAG_SECURE, suppresses recents screenshots on supported systems and installs a synchronous opaque cover. It ignores incoming pairing links. Camera access is optional. [PairCamera](app/src/main/kotlin/local/nearview/viewer/PairCamera.kt) decodes bounded QR frames locally with ZXing and passes only a candidate code to Rust.
- [Vault](app/src/main/kotlin/local/nearview/viewer/Vault.kt) uses a non-exportable Android Keystore AES key. Versioned authenticated encryption protects the legacy P-256 identity, v3 Ed25519 seed, one paired computer with its platform, local name and connection policy and local macros in the application’s no-backup directory. The identity is a wrapped software key. Missing protected storage fails closed. Confirmed reset removes this viewer’s identity, pairing and macros. No network authority, invitation or return intent is saved.
- [HardwareVideo](app/src/main/kotlin/local/nearview/viewer/HardwareVideo.kt) uses MediaCodec directly on the secure SurfaceView. Compressed input crosses the language boundary. Decoded pixels stay out of CPU image buffers. API 29+ requires the platform hardware classification. API 28 uses a restrictive vendor-name heuristic. Request low latency through supported standard and recognized integer vendor keys. Return older decoded buffers without rendering and request an IDR if a coded reference is lost. A compressed input acknowledgement alone cannot reopen Interactive for negotiated quality. The worker signals the current geometry once MediaCodec releases its first decoded output to the secure surface.
- [OpusOutput](app/src/main/kotlin/local/nearview/viewer/OpusOutput.kt) decodes 10 ms stereo Opus blocks to 48 kHz PCM and requests low-latency AudioTrack playback. Prime at 20 ms. Keep at most 40 ms on WAN or 60 ms on LAN in the software playout window. Mute clears the queue. A route change discards stale audio and recreates playback. Audio failure leaves video available.
- [MobilePointer](app/src/main/kotlin/local/nearview/viewer/MobilePointer.kt) interprets contacts in dp and maps physical key codes to USB usages. Rust supplies the pan bounds, acceleration and inverse transform. The secure surface stays full size. Android applies only a compositor transform. A display callback retargets from the current offset and snaps to the destination when system animations are disabled.
- [Controls](app/src/main/kotlin/local/nearview/viewer/Policy.kt) submit typed actions for the current grant epoch. The Rust ledger validates every edge. The viewer has no clipboard synchronization or independent input grant. [Peer lanes](../../PROTOCOL.md#session-streams) keep input and Opus ordered independently of video.

## Tablet verification

A disposable ARM64 AOSP 35 tablet ran the ordinary debug APK. The virtual rear camera received an image of the dark Mac pairing card. The scanner reached code review in 3.3 seconds in one run, including automation delays. This measurement excludes the human ID check and approval. Apple’s QR detector and the Android scanner read the same invitation. Compare both IDs before approval, then quit, reopen **Verify ID** and check them again. The Direct P2P row must show the viewer’s endpoint ID. The certificate ID belongs to Local Wi-Fi.

The tablet received generated 960 × 540 H.264 over a local peer session. The same SurfaceView layer kept presenting through portrait and landscape, the software keyboard and six freeform window sizes from 500 to 1,098 dp. The dock remained centered. The Activity, process and video layer stayed the same. Starting the full-screen Activity again while freeform mode was disabled triggered a full pause and required reconnection. A virtual USB keyboard and mouse exercised modifiers, function keys, hover, drag, three buttons and scrolling. The host recorder saw Shift released before the virtual keyboard sent key-up on focus loss and host revocation. Dismissing the software keyboard released a locked Command key. Screen lock removed the video layer. Unlock returned to Saved Computers.

A separate foldable emulator kept the same Activity across folded and unfolded Home layouts and recovered after sleep. Live hinge transitions, optical focus, stylus feel and hardware decode remain [device checks](../../HUMAN_CHECKPOINTS.md#tablets-and-foldables).

## Studio keyboard and surface verification

A disposable ARM64 AOSP 35 phone ran the ordinary dual-ABI debug APK. The system keyboard, window manager, input dispatcher, decoder and surface were real emulator components. A local Mac fixture generated 960 × 540 H.264 video, verified the temporary pairing in both directions and recorded input in memory. The first connection required Mac approval. No screen, microphone, personal account or remote desktop input was involved.

- **Keyboard.** Ten consecutive opens accepted ten real soft-key taps. Each cycle also double-tapped Command to lock it. The driver alternated the accessory and dock dismissal actions. All 30 expected events arrived in order, including ten releases. The driver checked the input dispatcher's actual touch region on each transition. Android can report a hidden keyboard while its window still intercepts touch. Keep the navigation inset reserved for the controls even when the system bar is transient. Only the controls use that inset.
- **Video.** From reconnection through Mac revocation, the same process and secure video layer advanced from frame 130 to 8,379. The view filled 1080 × 2400 in portrait and 2400 × 1080 in landscape with system rotation locked. Readable projected the desktop from y = 592 to 1,808. Dismissing the keyboard restored this rectangle and its source crop. Fit showed the full source in landscape. More, folding, restoration, pause and revocation left the portrait rectangle unchanged.
- **Safety.** A six-byte landscape draft arrived only after Send. A locked Command released at pause, host revocation, backgrounding and Stop. Tapping the locked role or Keyboard after revocation sent nothing. Stop removed the surface and returned to the saved computer list. The last route remained Direct P2P. The home and Settings round trip also passed in dark appearance at 200% system text.

[Compose and input tests](host-tests/src/test/kotlin/local/nearview/viewer/PreviewTest.kt) separately exercise ten immediate editor replacements, callbacks from retired connections, dock pass-through and transient navigation. The emulator checks above include time waiting for OS touch ownership. They do not establish physical key latency, panel cadence, voice input, audible output or decoder silicon.

## Earlier v0.4 Android playback and input check

The standard APK ran on a disposable ARM64 AOSP 35 phone with a software keyboard, system rotation locked in portrait and no accounts, camera or audio output. The Mac sent generated H.264 pictures on a Direct only connection and recorded input in memory. The driver compared both test fingerprints before approving. Each new share opened in View Only.

- **Full window.** The same secure video layer and activity process survived 11 checks across the HUD, folded controls, pause, Live, shortcut chips, Compose, keyboard dismissal, landscape, landscape keyboard and return. The view hierarchy measured 1080 × 2400 or 2400 × 1080. SurfaceFlinger reported advancing presentation timestamps and the video layer frame number advanced from 32 to 599. Its source crop and output size stayed constant under the portrait overlays. Opening Live moved the projected picture up 515 pixels. Dismissal restored the original rectangle.
- **Navigation.** For a 960 × 540 source, 1× drew 960 × 540 pixels and Fit drew 1080 × 608 in portrait. Pointer movement retained the same coded dimensions and the datagram lane. Both display changes and the three quality selections completed on one connection. The second display decoded at 1024 × 768, or 960 × 720 for Data Saver.
- **Typing and authority.** The keyboard accessory cleared the real IME in both orientations. The recorder saw the Command and C down and up sequence, followed by a separate eight-byte draft only on Send. A locked modifier released on dismissal, local pause, host revocation, app switching and Stop. The same viewer process returned without an open keyboard. Stop returned to the saved computer list.

These are local virtual-device results. They do not measure physical decoder latency, audible sound or radio handoff. For a repeat, inspect layer identity separately from layer order, compare the app view bounds with the full window and check actual timestamps. A source crop can change with zoom or keyboard pan without changing the decoder surface.

## Android 35 emulator check

In v0.3, both debug variants ran in a disposable ARM64 AOSP environment with no accounts, camera or audible output. The viewer entered a v3 code, checked both fingerprints over Direct only, restored the protected pairing after process restart and retained it across an APK update. The Mac host generated H.264 and stereo tones. SurfaceFlinger reported presentations for the viewer’s SurfaceView and the viewer reported decoded Opus blocks. The standard APK rejoined five times after going to the launcher, each time in View Only. Host Stop returned the viewer to the paired screen.

The callback variant also recovered from disabling virtual Wi-Fi and rejoining the virtual access point. The host observed a fresh authenticated connection. Wi-Fi being enabled alone did not guarantee a usable route. For a repeat, verify association first, then check the measured path, playback, another app switch and terminal Stop. A virtual network does not establish carrier behavior, and emulator codec classification does not qualify a physical hardware decoder.

## Physical verification still required

Use a benign test window and compare both devices in person. Check secure recents and lock behavior, QR permission denial, manual pairing, failed pins, enrollment cancellation, foreground return and Stop followed by a new Start. Check hardware-backed playback with each codec, rotation, keyboard and TalkBack, sound on speaker and headphones, an interrupted VPN, the [no-VPN cellular steps](../../HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off) and zero held inputs on both ends after every cutoff. Separate successful media submission from presentation and audible playback. See the [verification record](../../TESTING.md#shared-core-and-android).
