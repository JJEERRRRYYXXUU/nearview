#!/bin/bash
# Run from a reviewed checkout. No system settings or SDK licenses are changed.
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $# > 1 )) || [[ $# == 1 && $1 != --apk ]]; then
    echo "Usage: bash Scripts/check-shared.sh [--apk]" >&2
    exit 2
fi

tools="$PWD/.build/toolchains"
if [ -x "$tools/cargo/bin/rustup" ] && [ -d "$tools/rustup" ]; then
    export RUSTUP_HOME="$tools/rustup" CARGO_HOME="$tools/cargo"
    export PATH="$CARGO_HOME/bin:$PATH"
fi
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/.build/rust}"
if [ -x "$tools/jdk17/Contents/Home/bin/javac" ]; then
    export JAVA_HOME="$tools/jdk17/Contents/Home"
    export PATH="$JAVA_HOME/bin:$PATH"
    export GRADLE_USER_HOME="$tools/gradle-home"
    mkdir -p "$tools/home" "$tools/tmp"
    export TMPDIR="$tools/tmp"
    export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:-} -Duser.home=\"$tools/home\" -Djava.io.tmpdir=\"$TMPDIR\""
fi

rustc --version
javac -version
python3 -B Scripts/audit-core-licenses.py
(
    cd Core/nearview-core
    cargo fmt --all -- --check
    cargo clippy --locked --workspace --all-targets -- -D warnings
    cargo test --locked --workspace --no-fail-fast
)
if [ "$(uname -s)" = Darwin ]; then
    if [ "$#" = 1 ]; then
        mkdir -p .build
        NEARVIEW_TEST_QR=$(mktemp "$PWD/.build/qr-test.XXXXXXXX")
        export NEARVIEW_TEST_QR
        trap 'rm -f "$NEARVIEW_TEST_QR"' EXIT
    fi
    bash Scripts/swift-local.sh test -c debug --filter shared
    if [ "$#" = 1 ]; then test -s "$NEARVIEW_TEST_QR"; fi
    bash Scripts/check-swift-bindings.sh
else
    bash Scripts/generate-uniffi-bindings.sh
fi

bash Scripts/check-android.sh "$@"
