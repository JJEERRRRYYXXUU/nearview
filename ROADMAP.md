# Nearview roadmap

Nearview prioritizes readable text, responsive input and predictable control of an attended desktop. v0.2 is in local development. Later milestones are plans. Each new client needs to preserve the [pairing and input safeguards](SECURITY.md) and report comparable [measurements](BENCHMARKS.md).

## v0.1 · Released baseline

An Apple Silicon Mac hosts a window or display for a native Mac or iPhone viewer. The apps use Swift, ScreenCaptureKit, VideoToolbox, Network.framework QUIC with mutual TLS, and Metal. Live Mac-to-iPhone control has been confirmed. A separate [real Wi-Fi benchmark](BENCHMARKS.md#physical-iphone-18-pro-max-over-real-wi-fi) measured 37.30 ms median H.264 software response on an M4 Pro and iPhone 18 Pro Max.

## v0.2 · Daily use and mobile development

The development branch implements [five negotiated extensions](PROTOCOL.md#negotiation-and-geometry). Both v0.1 interoperability directions have streamed H.264 and HEVC in loopback with the original framed messages.

| Implemented | Still needs physical evidence |
| --- | --- |
| Private LAN and overlay routing, short-lived QR enrollment, explicit Reconnect | Camera scan, MagicDNS, tunnel reachability and Wi-Fi ↔ cellular handoff |
| Native Opus on an independent QUIC connection | System mix permissions, speaker and headphone delay, drop recovery on real radio links |
| Session-only, dual-consent plain text | Paste permission behavior, private clipboard types and revocation with two devices |
| iPhone Dev bar, editable local macros and held-key cleanup | One-handed use in both orientations and release on actual lock, Stop and link failure |
| Text Priority and suppression of unchanged video | Real terminal readability, energy use, cursor wake and the recurring Wi-Fi hitch |

The [loopback trials](BENCHMARKS.md#v02-audio-text-and-idle-video) and [Simulator checks](TESTING.md#simulator) use generated content. Complete the [owner checks](HUMAN_CHECKPOINTS.md#v02-device-pass) before treating these changes as physically qualified. Compare Metal submission timing with refresh cadence on the same device as the v0.1 run.

## v0.3 · Shared core and Android viewer

Move QUIC, mutual TLS, protocol state and the held-input safety ledger into a shared Rust `nearview-core`. Expose it to Swift and Kotlin with UniFFI. Keep capture, rendering, permission prompts and controls native. Verify wire compatibility, expiry and release behavior across both implementations.

Build a native Kotlin viewer with MediaCodec and SurfaceView. Request `KEY_LOW_LATENCY` where supported. Compare decode time, text quality, lifecycle behavior and battery use on multiple chipsets.

## v0.4 · Windows host and viewer

Use DXGI Desktop Duplication or Windows Graphics Capture (WGC) for capture, Media Foundation hardware codecs, D3D11 presentation and locally authorized `SendInput`. Add an optional hook for an external virtual display. Map Cmd and Ctrl intelligently between Mac and PC, with explicit handling of physical keys and shortcuts.

The target is eight host and viewer combinations. Each cell shows the planned first milestone.

| Host ↓ / Viewer → | iOS | Android | Mac | Windows PC |
| --- | --- | --- | --- | --- |
| Mac | v0.1 | v0.3 | v0.1 | v0.4 |
| Windows PC | v0.4 | v0.4 | v0.4 | v0.4 |

## v1.0 · Native polish and physical benchmarks

Refine floating Apple controls with Liquid Glass, Android controls with Material 3 and Windows controls with Fluent. Keep Stop, current access and keyboard navigation clear across appearances.

Run matched 240 fps input-to-photon tests across platforms with identical workloads, a physical input indicator and a visible response patch. Publish the sample count, misses, percentiles and camera uncertainty alongside the software traces’ aggregate results.
