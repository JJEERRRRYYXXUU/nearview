#!/bin/bash
# Local, locked ARM64 library for the Mac host and both iPhone SDKs.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
test "$(uname -s)" = Darwin || { echo "Apple SDKs required" >&2; exit 2; }
tools="$root/.build/toolchains"
if [ -x "$tools/cargo/bin/rustup" ] && [ -d "$tools/rustup" ]; then
    export RUSTUP_HOME="$tools/rustup" CARGO_HOME="$tools/cargo" PATH="$tools/cargo/bin:$PATH"
fi
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/.build/rust}"
export MACOSX_DEPLOYMENT_TARGET=14.0 IPHONEOS_DEPLOYMENT_TARGET=17.4 ZERO_AR_DATE=1
unset SDKROOT
bash Scripts/generate-uniffi-bindings.sh
stage="$(mktemp -d "$root/.build/peer.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Headers" "$stage/Swift"
cp .build/bindings/swift/NearviewCore.swift "$stage/Swift/"
cp .build/bindings/swift/NearviewCoreFFI.h "$stage/Headers/"
cp .build/bindings/swift/NearviewCoreFFI.modulemap "$stage/Headers/module.modulemap"

separator=$'\x1f'
# rustc uses the last matching prefix, so keep the package cache last.
export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=~${separator}--remap-path-prefix=$root=nearview${separator}--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo"
host="$(rustc -vV | sed -n 's/^host: //p')"
llvm="$(rustc --print sysroot)/lib/rustlib/$host/bin"
test -x "$llvm/llvm-nm" && test -x "$llvm/llvm-strip" || {
    echo "Install rustup component llvm-tools-preview" >&2; exit 2;
}
args=()
for target in aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim; do
    rustup target list --installed | grep -Fxq "$target" || { echo "Missing rustup target $target" >&2; exit 2; }
    cargo rustc --manifest-path Core/nearview-core/Cargo.toml --release --locked --target "$target" \
        -p nearview-bridge --lib --crate-type staticlib
    mkdir "$stage/$target"
    lib="$stage/$target/libNearviewCoreFFI.a"
    # Strip native C/assembly debug paths with the same LLVM as rustc.
    "$llvm/llvm-strip" --strip-debug -o "$lib" "$CARGO_TARGET_DIR/$target/release/libnearview_bridge.a"
    xcrun lipo -verify_arch arm64 "$lib"
    "$llvm/llvm-nm" --extern-only --defined-only "$lib" 2>/dev/null | grep 'uniffi_nearview_bridge_fn_method_peernode_dial$' >/dev/null
    if LC_ALL=C grep -aFq "$HOME/" "$lib"; then
        echo "Unmapped home directory in $target" >&2
        exit 1
    fi
    args+=(-library "$lib" -headers "$stage/Headers")
    echo "Verified $target"
done
bundle=NearviewCoreFFI.xcframework
xcodebuild -create-xcframework "${args[@]}" -output "$stage/$bundle"
mkdir -p .build/apple
# Only replace a previous generated bundle after every slice passes.
for item in Swift "$bundle"; do
    if [ -e ".build/apple/$item" ]; then mv ".build/apple/$item" "$stage/old-$item"; fi
    mv "$stage/$item" .build/apple/
done
echo "Nearview Apple bridge ready in .build/apple"
