#!/bin/bash
# Run with Cargo and JDK 17 on PATH. Gradle builds both bindings before tests.
set -euo pipefail
cd "$(dirname "$0")/.."
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/.build/rust}"
case "$#" in
    0) apk=false ;;
    1) if [ "$1" != "--apk" ]; then echo "Usage: bash Scripts/check-android.sh [--apk]" >&2; exit 2; fi
       apk=true ;;
    *) echo "Usage: bash Scripts/check-android.sh [--apk]" >&2; exit 2 ;;
esac

# Match Gradle, the Rust linker and the packaged ELF verifier.
if "$apk"; then
    sdk="$(python3 -B Scripts/android_ndk.py --sdk-path)"
    ndk="$(python3 -B Scripts/android_ndk.py --sdk "$sdk")"
    export ANDROID_HOME="$sdk" ANDROID_NDK_HOME="$ndk"
    grep '^Pkg.Revision' "$ndk/source.properties"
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
    ./gradlew --no-daemon --console=plain :app:assembleDebug :app:testDebugUnitTest :app:lintDebug :app:assembleRelease
    python3 -B ../../Scripts/check-android-apk.py
    release=app/build/outputs/apk/release
    test -s app/build/outputs/mapping/release/mapping.txt
    if [[ -z "${CI+x}" && -f signing.local.properties ]]; then
        python3 -B ../../Scripts/check-android-apk.py --release --signed "$release/app-release.apk"
    else
        python3 -B ../../Scripts/check-android-apk.py --release "$release/app-release-unsigned.apk"
    fi
fi
