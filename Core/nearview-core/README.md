# nearview-core

This workspace implements the [Nearview protocol](../../PROTOCOL.md) for the Android viewer and the optional v3 transport for the Swift host and iPhone. The legacy Apple transport remains available without Rust. Auto uses N0 lookup and relays. See [network boundaries](../../SECURITY.md#network-boundary) before choosing a policy.

## Build and verify

Use stable Rust 1.91 or newer with rustfmt and Clippy, Python 3, a linker and JDK 17. The macOS tests also need Xcode and a machine with hardware H.264 and HEVC encoding. From the repository root run

```sh
bash Scripts/check-shared.sh
```

The script recognizes a checkout-local Rust toolchain and JDK when present. Otherwise it uses the system environment. It runs the dependency check, format check, Clippy, workspace tests, both generators and the Android JVM tests. On macOS it also exercises the Swift test host, Swift parity tests and standalone Swift bindings. It never installs SDK packages. [Android instructions](../../Apps/AndroidViewer/README.md) cover the optional APK.

For individual checks with the tools on PATH, run

```sh
cd Core/nearview-core
cargo test --workspace --locked
cargo clippy --workspace --locked --all-targets -- -D warnings
cargo fmt --all -- --check
cd ../..
bash Scripts/generate-uniffi-bindings.sh
bash Scripts/check-swift-bindings.sh  # macOS
rustup component add llvm-tools-preview
rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
bash Scripts/build-apple-core.sh  # Apple Silicon and Xcode
```

The generator builds [nearview-bridge](bridge/src/lib.rs) and the local [nearview-bindgen](bindgen/src/main.rs) CLI with the same lockfile. The [crate map](bindgen/config.toml) selects the [language configuration](bridge/uniffi.toml). The ignored Swift module and C interface go to `.build/bindings/swift`. The Kotlin source goes to `Apps/AndroidViewer/app/build/generated/nearview/kotlin/local/nearview/core`. The [declaration check](../../Scripts/bridge_audit.py) compares every external function in Kotlin and the Swift C header. Use the generated code from the same revision as the library.

## Code map

- [wire](src/wire.rs) defines NVW1 framing and the ALPN-specific offer and reply masks. The legacy transport uses versions 1 and 2. The dedicated v3 ALPN uses the v2 application grammar.
- [pairing](src/pairing.rs) implements canonical private endpoints, finite invitations, constant-time pin and proof comparisons and one-time consumption. [network](src/network.rs) selects the eligible binding. [transport](src/transport.rs) owns the P-256 identity, pinned TLS 1.3 handshake, separate enrollment protocol and QUIC streams.
- [Display inventory](src/display.rs) validates `multi_display_v1` and checked selection. [Viewport](src/viewport.rs) owns fitted rectangles, zoom, projection and relative motion gain. [Mobile bindings](bridge/src/mobile.rs) expose these values and the input ledger to Swift and Kotlin.
- [session](src/session.rs) owns admission and all writes on a dedicated runtime. A [reader per link](src/session/links.rs) prevents a heartbeat from interrupting a partially read frame. The control path has its own bounded queue. Lost authorization invalidates the UI epoch and the [ledger](src/input.rs). A failed or full command queue closes the session.
- [media](src/media.rs) validates configuration, reconstructs Annex B samples, detects dependency loss and bounds audio age. Coded references require continuity. Latest-frame replacement is safe for raw captures and decoded output. [stats](src/stats.rs) exchanges path and feature reports. [abr](src/abr.rs) ports the LAN ladder, delay controller, WAN budgets and pacer. Live encoding still runs on the Mac.
- [p2p](src/p2p/mod.rs) owns iroh 1.7.0 endpoints, pairing and session admission. [Address](src/p2p/address.rs) validates hints, pins, ordered relay lists and time. [Probes](src/p2p/probe.rs) return HTTPS reachability and RTT by index. [Failover](src/p2p/failover.rs) responds to home connection errors without changing trust. [Streams](src/p2p/streams.rs) maps messages to four QUIC lanes and samples the selected path. [Bridge](bridge/src/direct.rs) exports the same native objects to Apple and Kotlin. [Android DNS](src/p2p/android_dns.rs) uses the operating system resolver for A and AAAA lookups.

## Evidence and limits

The [golden tests](tests/golden.rs) and [Swift suite](../../Tests/NearviewTests/CoreParityTests.swift) read [one JSON file](../../Tests/Fixtures/CoreParity.json). The shared groups test every framing split, malformed streams, v1/v2 selection, display messages, viewport math, canonical invitations including v3 and v4 relay hints, HMAC, four release cutoffs, IDR recovery, RTT estimates, byte budgets and a 21-step LAN to WAN and back trace. All data is synthetic.

On macOS, [live peer tests](src/session/swift_peer.rs) compile a [pipe-driven Swift fixture](../../Tests/Fixtures/CorePeer/CorePeer.swift) into an isolated directory. They use ephemeral identities, real mutual TLS, loopback, generated video and a mock injector. Cases cover live display selection and IDR replacement, wrong pins in both directions, enrollment, v1 H.264, attended v2 H.264 and HEVC, rejoining in View Only, rejected stale sharing generations, revocation and reapproval, screen lock and disconnect. The overlay case forces the overlay policy on loopback. No production viewer accepts a loopback destination. These tests do not exercise a VPN, a physical decoder, actual speaker output or real OS input.

[P2P integration tests](tests/p2p.rs) use two endpoints, check unknown keys and one-time enrollment, exercise repeated rejoin and keep control and audio moving during a paced picture. A [test-only HTTPS relay](src/p2p/relay_test.rs) binds loopback with isolated trust roots and no IP transport on the two endpoints. No public service or host trust setting is needed. The [Apple-to-native viewer test](../../Tests/NearviewTests/NativeViewerTests.swift) checks real coded picture and stereo sound from a synthetic Swift host. These checks cannot measure cellular reliability or physical presentation.

## Dependency policy

The core and its test dependency closure use permissive license alternatives. The [audit](../../Scripts/audit-core-licenses.py) checks the resolved Cargo metadata against the locked workspace. The requested UniFFI 0.33.0 family declares MPL-2.0. Nine packages in the bridge and generator dependency graphs therefore require an explicit exception to a permissive-only policy. They are excluded from the core dependency graph. The audit rejects any other unreviewed license or version of that exception.

```sh
python3 -B Scripts/audit-core-licenses.py
python3 -B Scripts/audit-core-licenses.py --strict
```

The second command deliberately fails on UniFFI. A strict distribution requires a decision on the binding layer first. The frozen v0.2 Apple release has no Rust dependency. Apple v3 builds link a static library. The relay server and its isolated test roots are test-only. See [NOTICE](../../NOTICE).
