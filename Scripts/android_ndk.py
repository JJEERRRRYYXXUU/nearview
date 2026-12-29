"""Choose one complete Android NDK r27 for Gradle, Cargo and APK inspection."""

import argparse
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
HOST = {"Darwin": "darwin-x86_64", "Linux": "linux-x86_64"}.get(platform.system())
TOOLS = ("llvm-ar", "llvm-strip", "llvm-readelf", "aarch64-linux-android28-clang", "x86_64-linux-android28-clang")


def sdk_path():
    configured = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    if configured:
        return Path(configured).expanduser().resolve()
    properties = ROOT / "Apps/AndroidViewer/local.properties"
    if properties.is_file():
        match = re.search(r"^\s*sdk\.dir\s*=\s*(.+?)\s*$", properties.read_text(), re.MULTILINE)
        if match:
            return Path(match[1].replace(r"\ ", " ")).expanduser().resolve()
    if platform.system() == "Darwin":
        studio = Path.home() / "Library/Android/sdk"
        if (studio / "platforms/android-35/android.jar").is_file() or not shutil.which("brew"):
            return studio
        return Path(subprocess.check_output(["brew", "--prefix"], text=True).strip()) / "share/android-commandlinetools"
    return Path.home() / "Android/Sdk"


def tool_bin(ndk):
    if not HOST:
        raise ValueError("An NDK for macOS or Linux is required")
    return ndk / "toolchains/llvm/prebuilt" / HOST / "bin"


def revision(ndk):
    properties = ndk / "source.properties"
    if not properties.is_file():
        return None
    match = re.search(r"^Pkg\.Revision\s*=\s*(27\.\d+\.\d+)\s*$", properties.read_text(), re.MULTILINE)
    if not match or not all(os.access(tool_bin(ndk) / name, os.X_OK) for name in TOOLS):
        return None
    return tuple(map(int, match[1].split(".")))


def choose(sdk, explicit):
    if explicit:
        path = Path(explicit).expanduser().resolve()
        if revision(path):
            return path
    # Hosted images also export an NDK from a different major release.
    choices = [(revision(p), p) for p in (sdk / "ndk").glob("27.*")]
    complete = [(version, p) for version, p in choices if version]
    if not complete:
        raise ValueError("Install a complete NDK 27.x under the SDK or set ANDROID_NDK_HOME to one")
    return max(complete)[1].resolve()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", type=Path, help="Use Gradle's selected SDK")
    parser.add_argument("--sdk-path", action="store_true", help="Print the SDK root instead")
    args = parser.parse_args()
    sdk = args.sdk or sdk_path()
    try:
        print(sdk if args.sdk_path else choose(sdk, os.environ.get("ANDROID_NDK_HOME")))
    except ValueError as error:
        raise SystemExit(str(error)) from error


if __name__ == "__main__":
    main()
