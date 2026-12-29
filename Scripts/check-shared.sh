#!/bin/bash
# Run from a reviewed checkout. No system settings or SDK licenses are changed.
set -euo pipefail
cd "$(dirname "$0")/.."
case "$#" in
    0) apk=false ;;
    1) if [ "$1" != "--apk" ]; then echo "Usage: bash Scripts/check-shared.sh [--apk]" >&2; exit 2; fi
       apk=true ;;
    *) echo "Usage: bash Scripts/check-shared.sh [--apk]" >&2; exit 2 ;;
esac

# Resolve a locally installed SDK for this process only. Never move a
# configured build to a different SDK or write an absolute path into Git.
if "$apk" && [ -z "${ANDROID_HOME:-}" ] && [ -z "${ANDROID_SDK_ROOT:-}" ] &&
    [ ! -f Apps/AndroidViewer/local.properties ] && [ "$(uname -s)" = Darwin ]; then
    sdk="$HOME/Library/Android/sdk"
    if [ ! -d "$sdk" ] && command -v brew >/dev/null; then
        sdk="$(brew --prefix)/share/android-commandlinetools"
    fi
    if [ -f "$sdk/platforms/android-35/android.jar" ] && [ -d "$sdk/ndk/27.2.12479018" ]; then
        export ANDROID_HOME="$sdk"
    fi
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
    bash Scripts/swift-local.sh test -c debug --filter shared
    bash Scripts/check-swift-bindings.sh
else
    bash Scripts/generate-uniffi-bindings.sh
fi

# Authenticate the checked-in launcher before using the distribution checksum.
python3 -B - <<'PY'
from hashlib import sha256
from pathlib import Path
from sys import path

path.insert(0, "Scripts")
from handoff import WRAPPER, WRAPPER_SHA256

if sha256(Path(WRAPPER).read_bytes()).hexdigest() != WRAPPER_SHA256:
    raise SystemExit("Gradle wrapper checksum mismatch")
PY
cd Apps/AndroidViewer
./gradlew --no-daemon --console=plain -PjvmOnly :host-tests:test --rerun-tasks
if "$apk"; then
    ./gradlew --no-daemon --console=plain :app:assembleDebug :app:testDebugUnitTest
    python3 -B ../../Scripts/check-android-apk.py
fi
