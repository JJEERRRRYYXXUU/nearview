# nearview-core

This workspace is the v0.3 development client for the [Nearview wire protocol](../../PROTOCOL.md). The existing Swift host and Apple viewers build independently. No service, cloud account or new host is required.

## Build and verify

Use stable Rust 1.88 or newer with rustfmt and Clippy, Python 3, a linker and JDK 17. The macOS tests also need Xcode and a machine with hardware H.264 and HEVC encoding. From the repository root run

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
```

The generator builds [nearview-bridge](bridge/src/lib.rs) and the local [nearview-bindgen](bindgen/src/main.rs) CLI with the same lockfile. The [crate map](bindgen/config.toml) selects the [language configuration](bridge/uniffi.toml). The ignored Swift module and C interface go to `.build/bindings/swift`. The Kotlin source goes to `Apps/AndroidViewer/app/build/generated/nearview/kotlin/local/nearview/core`. The [declaration check](../../Scripts/bridge_audit.py) compares every external function in Kotlin and the Swift C header. Use the generated code from the same revision as the library.

## Code map

- [wire](src/wire.rs) defines NVW1 framing and the ALPN-specific offer and reply masks. Only versions 1 and 2 are enabled for live sessions.
- [pairing](src/pairing.rs) implements canonical private endpoints, finite invitations, constant-time pin and proof comparisons and one-time consumption. [network](src/network.rs) selects the eligible binding. [transport](src/transport.rs) owns the P-256 identity, pinned TLS 1.3 handshake, separate enrollment protocol and QUIC streams.
- [session](src/session.rs) owns admission and all writes on a dedicated runtime. A [reader per link](src/session/links.rs) prevents a heartbeat from interrupting a partially read frame. The control path has its own bounded queue. Lost authorization invalidates the UI epoch and the [ledger](src/input.rs). A failed or full command queue closes the session.
- [media](src/media.rs) validates configuration, reconstructs Annex B samples, detects dependency loss and bounds audio age. Coded references require continuity. Latest-frame replacement is safe for raw captures and decoded output. [stats](src/stats.rs) exchanges path and feature reports. [abr](src/abr.rs) ports the LAN ladder, delay controller, WAN budgets and pacer. Live encoding still runs on the Mac.
- [ice](src/ice.rs) is the inactive [direct path proposal](../../PROTOCOL.md#proposed-direct_p2p_ice_v1). Candidate validation, connectivity checks and authenticated signaling are future work.

## Evidence and limits

The [golden tests](tests/golden.rs) and [Swift suite](../../Tests/NearviewTests/CoreParityTests.swift) read [one JSON file](../../Tests/Fixtures/CoreParity.json). The seven shared groups test every framing split, malformed streams, v1/v2 selection, canonical invitations and HMAC, four release cutoffs, IDR recovery, RTT estimates, byte budgets and a 21-step LAN to WAN and back trace. All data is synthetic.

On macOS, [live peer tests](src/session/swift_peer.rs) compile a [pipe-driven Swift fixture](../../Tests/Fixtures/CorePeer/CorePeer.swift) into an isolated directory. They use ephemeral identities, real mutual TLS, loopback, generated video and a mock injector. Nine cases cover wrong pins in both directions, enrollment, v1 H.264, attended v2 H.264 and HEVC, rejoining in View Only, rejected stale sharing generations, revocation and reapproval, screen lock and disconnect. The overlay case forces the overlay policy on loopback. No production viewer accepts a loopback destination. These tests do not exercise a VPN, a physical decoder, actual speaker output or real OS input.

## Dependency policy

The core and its test dependency closure use permissive license alternatives. The [audit](../../Scripts/audit-core-licenses.py) checks the resolved Cargo metadata against the locked workspace. The requested UniFFI 0.33.0 family declares MPL-2.0. Nine packages in the bridge and generator dependency graphs therefore require an explicit exception to a permissive-only policy. They are excluded from the core dependency graph. The audit rejects any other unreviewed license or version of that exception.

```sh
python3 -B Scripts/audit-core-licenses.py
python3 -B Scripts/audit-core-licenses.py --strict
```

The second command deliberately fails on UniFFI. A strict distribution requires a decision on the binding layer first. No shared library is included in the Apple release.
