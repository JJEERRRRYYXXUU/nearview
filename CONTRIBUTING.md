# Contributing to Nearview

Start with the [local setup](README.md#run-locally) and [architecture](ARCHITECTURE.md). Keep changes focused. Include a regression test and describe which devices, OS versions and build configurations you exercised. Call out any manual checks still open.

## Before opening a pull request

From the repository root on an Apple Silicon Mac with Xcode and Python 3, run

```sh
swift test -c debug
swift test -c release
python3 -B -m unittest discover -s Scripts -p 'test_*.py'
python3 -B Scripts/check-project.py
python3 -B Scripts/verify-report.py
```

Swift integration tests use real hardware codecs, Metal and loopback QUIC. Report any missing hardware capability. The Python suite runs offline with the standard library. For iOS changes, also run `python3 -B Scripts/simulator.py --build-only`. See [Testing](TESTING.md) for further checks.

For Rust, binding or Android changes also run `bash Scripts/check-shared.sh` and review the [Android build and device checks](Apps/AndroidViewer/README.md).

For changes affecting input or session state, test View Only, revocation, abrupt disconnect and held-input release with the mock injector. Repeat [live checks](HUMAN_CHECKPOINTS.md) only on an attended system with harmless content.

## Privacy-safe reports

Use a minimal reproduction with synthetic content. Include the release or commit, platform and model family, expected and actual results, and sanitized counters. Distinguish software timing from optical latency. Keep raw reports, traces, screenshots of private content, addresses, device codes, personal names, identifiers and signing files out of issues and commits. Review [diagnostic fields](SECURITY.md#data-and-diagnostics) before sharing. Report sensitive security problems privately to the maintainers.

## Where help matters

- **Android testers** can compare MediaCodec latency modes, text clarity, rotation and background behavior across devices as the viewer takes shape.
- **Windows testers** can help compare capture and codec paths across GPUs, mixed-DPI displays, keyboard layouts and Cmd/Ctrl shortcuts.
- **Apple contributors** can investigate recurring Wi-Fi gaps, Metal presentation delay, text fidelity and idle energy use. Share the workload and distributions with each comparison.

Check the [roadmap](ROADMAP.md) for platform status and the [protocol](PROTOCOL.md) for interoperability requirements.
