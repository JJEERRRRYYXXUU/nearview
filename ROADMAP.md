# Nearview roadmap

Nearview prioritizes readable text, responsive input and predictable control of an attended desktop. [v0.5.0](README.md#install-v050) adds a Windows host, signed Android downloads and multi-touch Trackpad gestures. The default branch is `main`. Future platform targets remain plans. Each new client needs to preserve the [pairing and input safeguards](SECURITY.md) and report comparable [measurements](BENCHMARKS.md).

## v0.1 · Released baseline

An Apple Silicon Mac hosts a window or display for a native Mac or iPhone viewer. The apps use Swift, ScreenCaptureKit, VideoToolbox, Network.framework QUIC with mutual TLS, and Metal. Live Mac-to-iPhone control has been confirmed. A separate [real Wi-Fi benchmark](BENCHMARKS.md#physical-iphone-18-pro-max-over-real-wi-fi) measured 37.30 ms median H.264 software response on an M4 Pro and iPhone 18 Pro Max.

## v0.2 · Daily use and mobile development

The release implements [negotiated extensions](PROTOCOL.md#negotiation-and-geometry). Both v0.1 interoperability directions have streamed H.264 and HEVC in loopback with the original framed messages.

| Implemented | Still needs physical evidence |
| --- | --- |
| Private LAN and overlay routing, short-lived QR enrollment, same-share foreground return | Camera scan, MagicDNS, tunnel reachability and Wi-Fi ↔ cellular handoff |
| Native Opus on an independent QUIC connection | System mix permissions, speaker and headphone delay, drop recovery on real radio links |
| Session-only, dual-consent plain text | Paste permission behavior, private clipboard types and revocation with two devices |
| iPhone Dev bar, editable local macros and held-key cleanup | One-handed use in both orientations and release on actual lock, Stop and link failure |
| Text Priority and suppression of unchanged video | Real terminal readability, energy use, cursor wake and the recurring Wi-Fi hitch |

The [loopback trials](BENCHMARKS.md#v02-audio-text-and-idle-video) and [Simulator checks](TESTING.md#simulator) use generated content. Complete the [owner checks](HUMAN_CHECKPOINTS.md#v02-device-pass) before treating these changes as physically qualified. Compare Metal submission timing with refresh cadence on the same device as the v0.1 run.

## v0.3 · No-VPN mobile connections

The v0.3.0 prerelease connects the Mac host, iPhone and Android viewer through [iroh 1.7.0](Core/nearview-core/README.md). Each platform keeps its own identity. [Pairing v3](PROTOCOL.md#endpoint-pairing-and-transport-v3) is separate from the existing LAN and overlay modes. The [Android viewer](Apps/AndroidViewer/README.md) targets API 35 and supports API 28 and newer. The owner confirmed cellular audio, responsiveness and app-switch reconnect on [a physical iPhone](HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off).

| Implemented and exercised locally | Evidence still needed |
|---|---|
| One-time pairing, pinned sessions, four QUIC streams, automatic View Only return and immediate host cutoff | Pair real phones, refuse a mismatched code, switch Wi-Fi and cellular with VPN off, Stop while disconnected and try an old return |
| Real direct endpoints, loopback HTTPS relay with UDP unavailable, path telemetry, delay and freshness budgets | Record the actual selected path and recovery on carrier NAT, restrictive networks and a trusted self-hosted relay. Check service availability and metadata exposure |
| [Swift host to both viewer implementations](TESTING.md#shared-core-and-android), real coded frames, Opus and mock input releases | Confirm live ScreenCaptureKit, physical audio routing, zero held OS keys, clip consent and VoiceOver or TalkBack on device |
| Local Apple XCFramework, [iPhone simulator sessions](Scripts/simulator_peer.py), [Android emulator playback](Apps/AndroidViewer/README.md#android-35-emulator-check), verified arm64 and x86-64 bridges, shared vectors and dependency audit | Qualify hardware MediaCodec latency, SurfaceView, thermal behavior and battery. Review [notices](NOTICE) and redistribution before shipping |

Complete the [owner checks](HUMAN_CHECKPOINTS.md#v03-cellular-with-vpn-off) before describing field reliability. The local relay test cannot establish a carrier success rate or public relay availability.

## v0.4-dev · Live displays, private relays and mobile control

| Implemented in development | Verification still needed |
| --- | --- |
| [Live display selection](PROTOCOL.md#live-displays) on Mac, iPhone and Android, in-place ScreenCaptureKit updates, primary fallback and control revocation | Physically unplug a selected screen during Opus playback, check mixed-DPI corner targets and verify OS releases |
| [Self-hosted relay kit](Deploy/iroh-relay/README.md), scanned lists, HTTPS probes, automatic home failover and separate public/custom route labels | Validate live ACME issuance and renewal, regional failover and capacity on an owner-managed service |
| [Multi-device pairing](ARCHITECTURE.md#pairing-and-viewer-lifetime), single-use codes and one live viewer at a time | [Check camera focus, device handoff and removal](HUMAN_CHECKPOINTS.md#one-scan-and-three-viewers) on a real network |
| [Host dashboard and menu](Apps/Host/HostStatusItem.swift), permission checks, saved devices and relay diagnostics | Check first-run permission recovery, owner visibility and emergency Stop with the dashboard behind other windows |
| [Mac viewer](Apps/MacViewer/NearviewMac.swift) with Saved Computers, Direct P2P, floating controls and keyboard and trackpad support | Check OS-reserved shortcuts, multiple keyboard layouts and local control focus on two Macs |
| [Shared phone viewport](Core/nearview-core/src/viewport.rs), Fit, Readable, Actual, rotation, edge following and keyboard restoration | Check orientation lock, cutouts, one-to-one detail and thermal stability with real Metal and SurfaceView output |
| [Live typing and Compose](Core/nearview-core/src/typing.rs), sticky shortcuts, function keys and release on cutoff | Check real dictation, international IMEs, Bluetooth keyboards, VoiceOver, TalkBack and OS-level release during lock |

The [owner checklist](HUMAN_CHECKPOINTS.md#v04-live-displays-relays-and-mobile-input) separates generated integration checks from device evidence. Continue supporting v0.1–v0.3 with one source and their existing pairing formats.

## v0.5 · Windows host and mobile Trackpad

The [Windows PC host](Apps/WindowsHost/README.md) uses DXGI Desktop Duplication, Media Foundation, WASAPI and locally approved SendInput. Validate mixed-DPI displays, graphics drivers, security prompts and held-input release on physical Windows 10 and 11 systems. A Windows viewer and virtual display integration remain future work.

The target is eight host and viewer combinations. Each cell shows the planned first milestone.

| Host ↓ / Viewer → | iOS | Android | Mac | Windows PC |
| --- | --- | --- | --- | --- |
| Mac | v0.1 | v0.3 | v0.1 | Planned |
| Windows PC | v0.5 | v0.5 | v0.5 | Planned |

## v1.0 · Native polish and physical benchmarks

Refine floating Apple controls with Liquid Glass, Android controls with Material 3 and Windows controls with Fluent. Keep Stop, current access and keyboard navigation clear across appearances.

Run matched 240 fps input-to-photon tests across platforms with identical workloads, a physical input indicator and a visible response patch. Publish the sample count, misses, percentiles and camera uncertainty alongside the software traces’ aggregate results.
