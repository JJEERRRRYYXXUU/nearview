#!/bin/bash
# Only the hosted Linux job may install missing SDK packages.
set -euo pipefail
cd "$(dirname "$0")/.."
test "${GITHUB_ACTIONS:-}" = true
test "$(uname -s)" = Linux
sdk="${ANDROID_HOME:?The hosted image must provide the Android SDK}"
missing=()
test -x "$sdk/platform-tools/adb" || missing+=(platform-tools)
test -s "$sdk/platforms/android-35/android.jar" || missing+=("platforms;android-35")
for tool in aapt2 apksigner zipalign; do
    if [[ ! -x "$sdk/build-tools/35.0.0/$tool" ]]; then
        missing+=("build-tools;35.0.0")
        break
    fi
done
if ! python3 -B Scripts/android_ndk.py --sdk "$sdk" >/dev/null 2>&1; then
    missing+=("ndk;27.2.12479018")
fi
if (( ${#missing[@]} )); then
    manager="$(command -v sdkmanager || echo "$sdk/cmdline-tools/latest/bin/sdkmanager")"
    # Hosted images normally have accepted SDK licenses. Respect the install
    # status even when yes exits on the closed reader.
    yes | "$manager" --sdk_root="$sdk" --install "${missing[@]}" || test "${PIPESTATUS[1]}" = 0
fi
python3 -B Scripts/android_ndk.py --sdk "$sdk"
