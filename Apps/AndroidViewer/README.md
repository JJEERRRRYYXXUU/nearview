# Nearview for Android

This experimental viewer connects to an attended Nearview Mac host on a private LAN or overlay. The app uses Kotlin and Android views with minimum API 28 and target API 35. The [Rust core](../../Core/nearview-core/README.md) owns transport, enrollment, grants and input. Android owns the display, sound, camera and local key protection. This branch includes no distributable APK.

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

The pinned wrapper uses Gradle 8.9. The [host harness](host-tests/build.gradle.kts) compiles the app and generated bindings against API 35 framework classes and tests the actual desktop Rust library through JNA. Robolectric exercises secure startup on API 28 and 35 and renders API 35 layouts with synthetic data. A [test-only key provider](host-tests/src/test/kotlin/local/nearview/viewer/TestKeyStore.kt) exercises pairing review, encrypted restore and recovery from damage. These checks use no real device keys and do not establish hardware key protection. Inspect the ignored PNGs under `host-tests/build/previews`. Android framework test classes, desktop JNA and test fixtures stay outside the app.

## Build a debug APK

Install JDK 17, rustup with stable Rust and Android SDK Command-line Tools. Set `ANDROID_HOME` to the SDK directory. With `sdkmanager` on PATH the exact SDK setup command is

```sh
sdkmanager --sdk_root="$ANDROID_HOME" --install "platform-tools" "platforms;android-35" "build-tools;35.0.0" "ndk;27.2.12479018"
```

Review the Android license prompts locally. The app uses AGP 8.7.3, Kotlin 2.0.21 and NDK r27c. From this directory on macOS or Linux run

```sh
rustup target add aarch64-linux-android x86_64-linux-android
./gradlew :app:assembleDebug :app:testDebugUnitTest
```

Alternatively run `bash Scripts/check-shared.sh --apk` from the repository root once the SDK and Rust targets are installed. Gradle invokes [binding generation](../../Scripts/generate-uniffi-bindings.sh) and the [NDK build](../../Scripts/build-android-core.sh) before compiling the application. The [bridge check](../../Scripts/bridge_audit.py) verifies the generated language declarations, CPU, 16 KB load alignment and every required dynamic symbol before packaging. Gradle packages `libnearview_bridge.so` and JNA for arm64-v8a and x86_64. The expected local output is `app/build/outputs/apk/debug/app-debug.apk`. Keep private signing and device configuration out of the project. An emulator may lack a qualifying hardware video decoder.

## First connection

1. On the Mac, keep sharing stopped, select the private interface and create a pairing code.
2. Choose **Scan QR code** or **Enter pairing code**. If the Mac offers several addresses, select the reachable LAN or overlay address. Compare every group of the Mac fingerprint before requesting pairing. Compare the viewer fingerprint on the Mac before approving. With **Enter host details**, also enter the viewer fingerprint on the Mac manually. A changed pin requires explicit removal and a fresh comparison.
3. Choose **Start Sharing** on the Mac. On Android select audio and codec preferences, then **Connect in View Only**. Audio starts off. A display requires a separate local Mac approval for control. A window always stays View Only.
4. After approval, tap the desktop for a primary click or hold for a secondary click. Expand **Dev** for sticky modifiers, Escape, Tab, Enter and arrows. Scroll the row horizontally. **Clear** releases held keys. **Edit** changes local shortcuts or single-line snippets. Snippets never append Return. Closing Dev or opening a sheet releases held input.
5. **Disconnect** ends viewer intent. **Stop** on the Mac ends the share. An app switch clears the screen, closes the connection and releases held input. A foreground return is limited to the same paired endpoint and sharing generation and requires a fresh handshake. Lock, process death and manual disconnect discard that intent.

## Platform boundaries

- [MainActivity](app/src/main/kotlin/local/nearview/viewer/MainActivity.kt) sets FLAG_SECURE, suppresses recents screenshots on supported systems and installs a synchronous opaque cover. It ignores incoming pairing links. Camera access is optional. [PairCamera](app/src/main/kotlin/local/nearview/viewer/PairCamera.kt) decodes bounded QR frames locally with ZXing and passes only a candidate code to Rust.
- [Vault](app/src/main/kotlin/local/nearview/viewer/Vault.kt) uses a non-exportable Android Keystore AES key. Versioned authenticated encryption protects the P-256 identity, one peer and macros in the application’s no-backup directory. The identity is a wrapped software key. Missing protected storage fails closed. Confirmed reset removes this viewer’s identity, pairing and macros. No network authority, invitation or return intent is saved.
- [HardwareVideo](app/src/main/kotlin/local/nearview/viewer/HardwareVideo.kt) uses MediaCodec directly on the secure SurfaceView. Compressed input crosses the language boundary. Decoded pixels stay out of CPU image buffers. API 29+ requires the platform hardware classification. API 28 uses a restrictive vendor-name heuristic. Request low latency through supported standard and recognized integer vendor keys. Return older decoded buffers without rendering and request an IDR if a coded reference is lost.
- [OpusOutput](app/src/main/kotlin/local/nearview/viewer/OpusOutput.kt) decodes 10 ms stereo Opus blocks to 48 kHz PCM and requests low-latency AudioTrack playback. Prime at 20 ms. Keep at most 40 ms on WAN or 60 ms on LAN in the software playout window. Mute clears the queue. A route change discards stale audio and recreates playback. Audio failure leaves video available.
- [Controls](app/src/main/kotlin/local/nearview/viewer/Policy.kt) submit typed actions for the current grant epoch. The Rust ledger validates every edge. The viewer has no clipboard synchronization or independent input grant. Direct ICE is disabled.

## Physical verification still required

Use a benign test window and compare both devices in person. Check secure recents and lock behavior, QR permission denial, manual pairing, failed pins, enrollment cancellation, foreground return and Stop followed by a new Start. Check hardware-backed playback with each codec, rotation, keyboard and TalkBack, sound on speaker and headphones, an interrupted VPN, and zero held inputs on both ends after every cutoff. Separate successful media submission from presentation and audible playback. See the [verification record](../../TESTING.md#shared-core-and-android).
