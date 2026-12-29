#!/bin/bash
# Produce Swift and Kotlin from one locked native library.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root/Core/nearview-core"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/.build/rust}"
case "$CARGO_TARGET_DIR" in /*) ;; *) echo "Use an absolute CARGO_TARGET_DIR" >&2; exit 2;; esac
case "$(uname -s)" in
    Darwin) extension=dylib ;;
    Linux) extension=so ;;
    *) echo "Generate bindings on macOS or Linux" >&2; exit 2 ;;
esac
cargo build --locked -p nearview-bridge -p nearview-bindgen
bin="$CARGO_TARGET_DIR/debug"
lib="$bin/libnearview_bridge.$extension"
kotlin="$root/Apps/AndroidViewer/app/build/generated/nearview/kotlin"
swift="$root/.build/bindings/swift"
mkdir -p "$swift" "$kotlin"
for lang in kotlin swift; do
    dest=$swift
    if [ "$lang" = kotlin ]; then dest=$kotlin; fi
    "$bin/nearview-bindgen" generate "$lib" --language "$lang" --crate nearview_bridge \
        --config "$PWD/bindgen/config.toml" --no-format --out-dir "$dest"
done
test -s "$kotlin/local/nearview/core/nearview_bridge.kt"
test -s "$swift/NearviewCore.swift"
test -s "$swift/NearviewCoreFFI.h"
test -s "$swift/NearviewCoreFFI.modulemap"
grep -q "class PeerNode" "$swift/NearviewCore.swift"
grep -q "class PeerNode" "$kotlin/local/nearview/core/nearview_bridge.kt"
python3 -B "$root/Scripts/bridge_audit.py"
echo "Generated Kotlin and Swift from the same UniFFI interface"
