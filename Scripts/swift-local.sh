#!/bin/bash
# Optional Swift.org toolchain already expanded under .build. Does not select or install system tools.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
tools="$PWD/.build/toolchain/swift-6.3.3-RELEASE-osx-package.pkg/Payload/usr/bin"
if test -x "$tools/swift-package"; then
    export PATH="$tools:$PATH"
    export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
fi
export CLANG_MODULE_CACHE_PATH="$PWD/.build/SwiftPMModules"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/SwiftPMModules"
case "$1" in
    test|build|package|run) command="$1"; shift ;;
    *) printf '%s\n' "Usage: bash Scripts/swift-local.sh build|test|package|run [arguments]" >&2; exit 2 ;;
esac
exec swift "$command" --scratch-path "${NEARVIEW_SCRATCH:-.build/package}" --cache-path .build/pmcache "$@"
