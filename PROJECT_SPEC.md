# Nearview v0.1 engineering specification

This document preserves the original design targets and verification plan. For shipped behavior see [Architecture](ARCHITECTURE.md), [Protocol](PROTOCOL.md) and [Security](SECURITY.md). [Progress](PROGRESS.md) and [Benchmarks](BENCHMARKS.md) record results and remaining gaps.

## 1. Scope

The initial version supports an attended Mac host, an iPhone viewer and a Mac viewer on a trusted local network. It excludes background services, unattended access, lock-screen bypasses, public internet signaling, relays, NAT traversal and automatic updates. Use public APIs and normal OS permission prompts. Keep fault injection inside the test process.

Audio, clipboard and file transfer, virtual displays, multi-display streaming, HDR, game controllers and other platforms are outside v0.1. See the [roadmap](ROADMAP.md) for future work.

## 2. Design targets

| Area | v0.1 target |
| --- | --- |
| Primary host | Apple Silicon Mac, unsandboxed local Xcode / Developer ID build (avoids App Sandbox input-injection conflicts) |
| Primary client | Native iOS (iPhone) app (SwiftUI controls + dedicated VideoToolbox/Metal rendering pipeline) |
| Secondary client | Native macOS receiver app (shares protocol, transport, decode, and Metal presentation packages) |
| Language & structure | Swift-native multi-target Swift Package (SharedProtocol, MediaCore, TransportCore, InputCore, HostCore, ClientCore) + thin macOS/iOS app targets |
| Capture | ScreenCaptureKit (SCStream, single explicitly selected display or window, SDR 1080p60 target, 420v default with BGRA comparison path) |
| Encoding / Decoding | VideoToolbox hardware H.264 baseline (Profile/Level validated for 1080p60, e.g., Level 4.2+), with HEVC comparison path |
| Rendering | Custom Metal renderer via CVMetalTextureCache (R8 luma + RG8 chroma shader), plus an AVSampleBufferDisplayLayer control path |
| Transport | Network.framework QUIC over explicitly authorized LAN, starting with reliable ordered streams (control + reliable input) and evaluating deadline-aware/datagram video paths |
| Network impairment testing | In-process deterministic fault injector wrapping the transport layer (configurable RTT, jitter, random loss, burst loss, bandwidth cap, outages)—never OS firewall rules |
| Security & auth | Mutual certificate TLS authentication (Keychain-backed identities), local enrollment ceremony, mandatory transport encryption, separate view-only vs. interactive session grants |
| Performance target | Sustained 1080p60; latency hypothesis of ~50 ms median physical input-to-visible response on LAN (treated as an empirical measurement target, not a build blocker) |
| License | Apache-2.0 for original project code |

### Module boundaries

Keep protocol definitions language-neutral (explicit binary/versioned framing, units, field bounds, session generation IDs—no Swift-only serialization like NSCoding) so future non-Apple clients remain feasible.

## 3. Technical requirements

### 3.1 Host Capture, Buffering & Encoding (HostCore / MediaCore)

- Capture admission: Keep callbacks minimal; use bounded queue depth (default 3, configurable up to 5 for experiments). Retain only the newest eligible complete frame (SCFrameStatus.complete) before encoding and release superseded CVPixelBuffers promptly.
- Frame dropping policy: Safe to supersede waiting uncompressed frames before encode and decoded frames at presentation; never arbitrarily drop encoded reference frames without signaling/requesting a recovery IDR frame.
- Encoder matrix: Support runtime-selectable presets:
  - h264_realtime (RealTime = true, AllowFrameReordering = false)
  - h264_low_latency (EnableLowLatencyRateControl = true where supported)
  - hevc_realtime and hevc_low_latency (runtime-checked capability)
  - Configurable bitrate ladder (6, 10, 15, 20, 30 Mb/s) and on-demand ForceKeyFrame.
- Color accuracy: Explicitly negotiate SDR color space, video vs. full range (420v vs. 420f), and YCbCr matrix (colorSpaceName, colorMatrix).
- Headless/CI testability: Define a FrameSource protocol with two implementations: ScreenCaptureKitSource (live Mac) and SyntheticFrameSource (deterministic animated + color-patch + frame-ID CVPixelBuffer generator). This allows automated end-to-end tests without desktop capture permissions.

### 3.2 Native Client Decoding, Rendering & Interaction (ClientCore)

- Decode & render: Validate incoming codec format descriptions, decode via VTDecompressionSession (logging UsingHardwareAcceleratedVideoDecoder), map planes with CVMetalTextureCacheCreateTextureFromImage, retain texture wrappers until GPU command-buffer completion, and record MTLDrawable.presentedTime.
- Frame pacing: Bounded pending decoded buffer (prefer newest valid frame at display opportunity; avoid unnecessary redraws when desktop is static).
- iPhone UX: Trackpad mode (default: relative motion, tap click, two-finger scroll, secondary click, drag toggle, modifier toolbar) + Direct-touch mode + physical keyboard (UIKey.keyCode, modifier tracking, distinct host-IME vs. client-text mode) + zoom/pan for readable desktop text.
- Coordinate mapping: Reverse aspect-fit, letterboxing, orientation, zoom, and pan into normalized [0, 1] content coordinates tagged with the active geometryGeneration. Host rejects out-of-bounds coordinates or stale geometry generations.
- Mobile lifecycle: On app backgrounding, immediately stop input, send held-input release, mask the remote viewport before the iOS app-switcher snapshot, and revoke the active interactive grant. On Wi-Fi-to-cellular transition, fail closed and disconnect.

### 3.3 Transport & Logical Channels (TransportCore)

- Control channel (reliable, ordered): Handshake, capability negotiation, session generation, view/control authorization grants, revocation, geometry changes, clock sync probes.
- Reliable input channel (reliable, ordered, deduplicated): Key-down/up, mouse button-down/up, modifier transitions, text operations.
- Pointer/scroll channel: Latest-wins for absolute pointer; accumulated/reconciled deltas for relative movement and scroll so dropped packets never drift cursor state.
- Media channel: Versioned codec config (reliable) + video access units with deadline-aware recovery (bounded NACK/retransmit window or recovery-IDR request with burst throttling).
- Adaptive bitrate: Monitor RTT inflation, queue age, packet loss, and thermal state; back off rapidly on congestion and ramp up conservatively.

### 3.4 Authorized Interactive Control & Safety Boundaries (InputCore)

To keep remote input strictly safe, transparent, and compliant with platform security models:

- Attended sessions only: Sessions start only when the local user explicitly launches and enables the host. An always-visible host status bar / floating indicator with a one-click Stop button remains active during every session.
- Separated permissions: Default new sessions to View-Only. Interactive input (CGEvent.post via standard macOS Accessibility permission) requires an explicit local toggle and a short-lived renewable interaction grant (e.g., 250 ms heartbeat / 1 s expiry). Remote input can never grant or renew its own authorization.
- Stuck-key prevention ledger: Host tracks every remotely held key, modifier, and mouse button. On disconnect, heartbeat expiry, permission revocation, or host stop, immediately reject new input, post release events for all held state, and clear the ledger.
- Lock/session-change handling (accepted v0.1 approach): Observe standard public macOS signals (NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification, DistributedNotificationCenter com.apple.screenIsLocked, and CGSessionCopyCurrentDictionary checks). On any lock/sleep/user-switch event, immediately revoke interaction, release held input, and suspend media. Document OS-version limitations in [Security](SECURITY.md).
- Privacy-safe telemetry: Log only monotonic session-relative timestamps, frame IDs, byte/packet counts, queue depth, bitrate, thermal state, and error codes. Never log captured pixels, keystrokes, typed text, or window titles.

### 3.5 Instrumentation & Synthetic Benchmark Harness

- Tag every frame with a monotonic frameID and every input with an eventID within the active sessionGeneration.
- Record timestamps across stages: client input (I1, I2), host receipt/injection (I3, I4), capture (F1 DisplayTime, F2), encode (F3, F4), transport (F5–F7), decode (F8, F9), and presentation (F10, F11 MTLDrawable.presentedTime).
- Implement 4-timestamp NTP-style clock-offset/RTT estimation (T1–T4) plus same-clock client round-trip correlation using a synthetic test app that embeds visual frameID / eventID patches and flips a high-contrast central patch on input receipt.
- Separately count source frames, captured frames, duplicate/idle frames, encoded frames, decoded frames, and unique presented frames.
- Export structured JSONL traces and include a Swift/Python analyzer script reporting median, p95, p99, unmatched event counts, freeze durations, and PSNR/SSIM/text-edge metrics on synthetic test frames.

## 4. Milestones

Track A covers automated checks with generated frames and mock input. Track B covers attended checks on real devices. See [manual checks](HUMAN_CHECKPOINTS.md) for the current procedure.

### Milestone 1 — Local Capture, Codec & Instrumentation Laboratory

- Build: Workspace Swift Package + synthetic benchmark window/generator (SyntheticFrameSource), ScreenCaptureKitSource, VideoToolbox H.264/HEVC encoder & decoder, bounded buffer accounting, color/geometry verifier, and JSONL stage-latency trace + analyzer.
- Track A: Run automated 1080p60 synthetic round-trip tests (encode -> in-memory bitstream -> decode -> pixel/color verification) for both H.264 and HEVC presets. Assert bounded retained buffer count, zero frame-order violations, valid color-patch reconstruction, and trace completeness.
- Track B: 10-minute live ScreenCaptureKit run on the physical Mac verifying hardware encoder flags and steady memory in Instruments.
- Fallback rule: If EnableLowLatencyRateControl or HEVC hardware encode is unavailable in the test runner environment, log the capability flag, verify the fallback RealTime H.264 path, and continue.

### Milestone 2 — Authenticated Local QUIC Media Receiver (macOS)

- Build: Mutual-TLS QUIC transport (Network.framework), Keychain/ephemeral test-identity enrollment, versioned control & media framing, clock-sync probes, native macOS receiver app, Metal YCbCr renderer, and AVSampleBufferDisplayLayer control renderer.
- Track A: Automated loopback QUIC integration tests verifying: (1) unauthenticated peer rejection, (2) end-to-end synthetic video streaming + frame-ID reconciliation, (3) malformed packet fuzz/bounds resilience, (4) clean resource teardown on disconnect, and (5) clock-sync offset/RTT calculation.
- Track B: Real LAN Mac-to-Mac or local Metal presentation check with MTLDrawable.presentedTime verification.

### Milestone 3 — Native iPhone Viewer

- Build: Native iOS viewer app reusing SharedProtocol, TransportCore, MediaCore, and ClientCore. Includes pairing/connection UI, hardware decode verification, aspect-fit/rotation handling, smooth zoom & pan for text readability, thermal/battery telemetry hooks, background privacy veil, and Wi-Fi-to-cellular fail-closed disconnect.
- Track A: Build iOS target cleanly via xcodebuild (iOS Simulator / generic iOS destination), unit-test viewport/zoom/pan/rotation geometry math, background-veil state transitions, and network-path disconnect policies.
- Track B: Deploy to physical iPhone via Xcode Personal Team; verify 30-minute streaming stability, portrait/landscape rotation, app-switcher privacy mask, and thermal behavior.

### Milestone 4 — Authorized Interactive Control

- Build: View-only vs. interactive session state machine, renewable interaction grant + heartbeat, InputCore held-state release ledger, host CGEvent.post adapter (behind an InputInjector protocol with a mock recorder for tests), iOS Trackpad + Direct-touch + physical keyboard controllers, coordinate transformation with geometryGeneration validation, and public macOS lock/sleep/revocation listeners.
- Track A: Comprehensive unit & integration suite against MockInputInjector verifying: (1) zero input accepted in view-only or expired-grant states, (2) 100% held-key/button/modifier release across 100+ simulated abrupt disconnects, permission revocations, and lock events, (3) stale geometryGeneration rejection, (4) remote input cannot invoke authorization endpoints, and (5) accurate coordinate round-trips across zoom/pan/rotation.
- Track B: Grant Accessibility permission on physical Mac, test real Trackpad/keyboard/Chinese+English input from physical iPhone, and confirm live lock-screen and Stop-button cutoff.

### Milestone 5 — Performance Optimization & Comparative Benchmark Suite

- Build: Automated benchmark runner comparing encoder presets (E1–E5), bitrate sweeps (6–30 Mb/s), Metal vs. AVSampleBufferDisplayLayer, and reliable stream vs. deadline-aware recovery paths. Add visual-quality scripts (PSNR, SSIM, colored-text-edge error on terminal/IDE synthetic patterns) and high-speed-camera video-analysis script (detecting LED trigger + screen patch transition).
- Track A: Run the automated software benchmark matrix over loopback + synthetic workloads; generate a structured Markdown report (BENCHMARKS.md) with per-stage latency breakdowns, unique frame rates, and text-fidelity metrics.
- Track B: Optional real-device runs (including Sunshine/Moonlight baseline and 240 fps camera clips) feeding raw recordings into the analyzer script.

### Milestone 6 — Resilience, Impairment Testing & v0.1 Qualification

- Build: In-process deterministic transport fault injector (independent loss 0.1%–3%, burst loss, 10–60 ms added RTT, 2–10 ms jitter, 30 -> 10 -> 5 Mb/s bandwidth drops, and 1–15 s outages), adaptive bitrate controller, IDR recovery throttling, device revocation flow, and full architecture/protocol documentation (ARCHITECTURE.md, PROTOCOL.md, SECURITY.md).
- Track A: Automated endurance & impairment test suite confirming bounded queues under sustained loss, predictable recovery to fresh frames after reference-frame loss, immediate session cutoff on device revocation, zero stuck inputs across outage scenarios, and privacy audit confirming zero PII/pixels/keystrokes in telemetry logs.
- Track B: Final end-to-end real-device checklist across Mac host + iPhone client on home Wi-Fi.
