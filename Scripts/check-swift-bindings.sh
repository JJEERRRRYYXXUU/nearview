#!/bin/bash
# This is an independent macOS executable. No Xcode project changes.
set -euo pipefail
cd "$(dirname "$0")/.."
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/.build/rust}"
bash Scripts/generate-uniffi-bindings.sh
generated="$PWD/.build/bindings/swift"
lib="$CARGO_TARGET_DIR/debug"
swiftc -swift-version 5 -parse-as-library -module-cache-path .build/MacCache \
    -Xcc "-fmodule-map-file=$generated/NearviewCoreFFI.modulemap" \
    "$generated/NearviewCore.swift" Tests/Fixtures/Bindings/Smoke.swift \
    -L "$lib" -lnearview_bridge -Xlinker -rpath -Xlinker "$lib" -o "$generated/binding-check"
"$generated/binding-check"
