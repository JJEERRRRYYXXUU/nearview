#!/bin/bash
# Build only Android shared libraries, with the NDK's own clang and linker.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root/Core/nearview-core"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
ndk="${ANDROID_NDK_HOME:-$sdk/ndk/27.2.12479018}"
case "$(uname -s)" in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) echo "Use a macOS or Linux NDK host" >&2; exit 2 ;;
esac
bin="$ndk/toolchains/llvm/prebuilt/$host/bin"
if [ ! -x "$bin/llvm-ar" ] || ! grep -Eq 'Pkg.Revision[[:space:]]*=[[:space:]]*27[.]2[.]12479018([[:space:]]|$)' "$ndk/source.properties"; then
    echo 'Install NDK 27.2.12479018 and set ANDROID_HOME or ANDROID_NDK_HOME.' >&2
    exit 2
fi
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/.build/rust}"
out="$root/Apps/AndroidViewer/app/build/generated/nearview/jniLibs"
for target in aarch64-linux-android x86_64-linux-android; do
    case "$target" in
        aarch64-*) abi=arm64-v8a ;;
        x86_64-*) abi=x86_64 ;;
    esac
    if ! rustup target list --installed | grep -Fxq "$target"; then
        echo "Missing target. Run rustup target add $target" >&2
        exit 2
    fi
    lower="${target//-/_}"
    upper="$(printf '%s' "$lower" | tr '[:lower:]' '[:upper:]')"
    linker="$bin/${target}28-clang"
    # Encoded flags preserve spaces. The last matching remap wins.
    separator=$'\x1f'
    env "CC_$lower=$linker" "AR_$lower=$bin/llvm-ar" \
        "CARGO_TARGET_${upper}_LINKER=$linker" \
        "CARGO_ENCODED_RUSTFLAGS=--remap-path-prefix=$HOME=~${separator}--remap-path-prefix=$root=nearview${separator}--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo${separator}-Clink-arg=-Wl,-z,max-page-size=16384" \
        cargo build --release --locked --target "$target" -p nearview-bridge
    lib="libnearview_bridge.so"
    mkdir -p "$out/$abi"
    "$bin/llvm-strip" --strip-debug -o "$out/$abi/$lib" "$CARGO_TARGET_DIR/$target/release/$lib"
    "$bin/llvm-readelf" --file-header --program-headers --dyn-syms --wide "$out/$abi/$lib" | \
        python3 -B "$root/Scripts/bridge_audit.py" --abi "$abi"
    echo "Built $abi API 28"
done
