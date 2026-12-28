# Nearview owner checks

## Live desktop feel

The [Wi-Fi benchmark](BENCHMARKS.md#physical-iphone-18-pro-max-over-real-wi-fi) used generated frames and mock input. Live Mac-to-iPhone interactive control was confirmed separately. Use this checklist to repeat the test on each OS and device combination.

1. On the attended Mac, open `.build/apps/NearviewHost.app`. Choose **Window → Load sources** and grant Screen Recording to **Nearview Host**. Reopen it if macOS asks. Select a harmless window with scrolling text and the Mac’s private Wi-Fi address.
2. Open the installed **Nearview** on the phone. The regular app has its own permission and pairing. Allow Local Network if prompted. Compare and exchange all eight code groups in person using [the pairing steps](README.md#run-locally). Start sharing, then connect in **View only**.
3. Look at small text, scrolling, zoom and responsiveness. Note any recurring pauses. On a Mac viewer, compare **VSync Off / On** with ⌥⌘V for tearing and delay. The phone uses platform synchronization. Stop sharing when finished.

## Interactive safety

Only if testing control, select a display cleared of sensitive material and connect the phone again in view-only mode. A window always stays view only. Enable **Nearview Host** under **System Settings → Privacy & Security → Accessibility**, then approve **Allow control** locally. Check pointer accuracy and keyboard input in a disposable document. With a harmless drag or Shift held, use **Stop**, then repeat with **Lock Screen** in a fresh session. Confirm the view clears, the Mac has no stuck keys or buttons, and control requires new approval. If anything sticks, release it locally and leave control off.

## Owner Test Feedback Template

```text
Live ScreenCaptureKit and permissions [Pass / Fail] ___
Small text, scrolling and pauses ___
Mac VSync Off vs On, tearing and delay ___
Pointer and keyboard accuracy ___
Stop / Lock Screen, any stuck inputs or stale view ___
Reviewed counters from a local session report, if relevant ___
```

Leave out addresses, device codes, window titles and typed content.

## Optional 240 fps camera test

Film a physical input indicator and the matching phone patch together at a verified 240 fps. Use an original, unretimed clip, count misses and compare at least 100 isolated events. Each frame spans about 4.17 ms before exposure and rolling-shutter uncertainty. See [the camera analyzer](Scripts/camera.py). This is the remaining test for the 50 ms input-to-photon hypothesis.
