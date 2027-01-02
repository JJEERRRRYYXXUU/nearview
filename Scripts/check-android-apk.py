#!/usr/bin/env python3
"""Audit the debug or minified release viewer, including both packaged native bridges."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

from android_ndk import choose, sdk_path, tool_bin
from bridge_audit import HEADER, KOTLIN, MACHINES, ROOT, declarations, validate_elf
from privacy_audit import artifact, dex_strings

APK = ROOT / "Apps/AndroidViewer/app/build/outputs/apk/debug/app-debug.apk"
CONNECT = "uniffi_nearview_bridge_fn_method_peernode_connect"
NATIVE = ("nearview_bridge", "jnidispatch", "androidx.graphics.path")
# AndroidX graphics-path 1.0.1, a transitive Compose UI dependency. Check
# the exact binaries in addition to the architecture and 16 KB load segments.
PATH_SHA256 = {
    "arm64-v8a": "41e9a793c43a0f4fddb19e33f346bace464f30f888ba7b9eaf96294ea115bfb6",
    "x86_64": "4e56c996f13670e70082658de7880c4020eabf4f25e43387f88ed78a713fc9f0",
}


def output(*args):
    return subprocess.check_output(args, text=True)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_libraries(names):
    expected = {f"lib/{abi}/lib{lib}.so" for abi in MACHINES for lib in NATIVE}
    require({s for s in names if s.endswith(".so")} == expected, "Unexpected native library set")


def verify_manifest(report, callback=False, release=False):
    require(not (callback and release), "Network callback is debug-only")
    version = re.search(r'^\s*versionName\s*=\s*"([^"]+)"', (ROOT / "Apps/AndroidViewer/app/build.gradle.kts").read_text(), re.MULTILINE)
    require(version and re.fullmatch(r"\d+\.\d+\.\d+", version[1]), "Expected a stable Android preview version")
    permissions = {"android.permission.CAMERA", "android.permission.INTERNET"}
    if callback:
        permissions.add("android.permission.ACCESS_NETWORK_STATE")
    found = re.findall(r"^uses-permission[^:]*: name='([^']+)'", report, re.MULTILINE)
    require(sorted(found) == sorted(permissions), "Unexpected permissions")
    require("package: name='local.nearview.viewer'" in report and f"versionName='{version[1]}'" in report
            and "launchable-activity: name='local.nearview.viewer.MainActivity'" in report
            and re.search(r"^(?:minSdkVersion|sdkVersion):'28'$", report, re.MULTILINE)
            and "targetSdkVersion:'35'" in report and ("application-debuggable" in report) == (not release), "Unexpected app or SDK")
    return sorted(permissions)


def verify_tablet_manifest(tree):
    """Inspect aapt2's merged manifest so libraries cannot reinstate hardware requirements."""
    features, activities = {}, []
    for element in re.split(r"(?m)^\s*E: ", tree):
        attributes = dict(re.findall(r'android:(\w+)\(0x[\da-fA-F]+\)=("[^"]+"|\S+)', element))
        name = attributes.get("name", "").strip('"')
        if element.startswith("uses-feature ") and name.startswith("android.hardware.camera"):
            require(name not in features, "Duplicate camera requirement")
            features[name] = attributes.get("required")
        if element.startswith("activity ") and name == "local.nearview.viewer.MainActivity":
            activities.append(attributes)
    require(features == {"android.hardware.camera" + suffix: "false" for suffix in ("", ".any", ".autofocus")},
            "Camera, any camera and autofocus must all be optional")
    require(len(activities) == 1, "Missing or duplicate viewer activity")
    viewer = activities[0]
    require(viewer.get("resizeableActivity") == "true" and viewer.get("supportsPictureInPicture") == "false"
            and "screenOrientation" not in viewer, "Viewer must be resizable without orientation or PiP overrides")
    # ActivityInfo.CONFIG_{KEYBOARD,KEYBOARD_HIDDEN,NAVIGATION,ORIENTATION,SCREEN_LAYOUT,
    # SCREEN_SIZE,SMALLEST_SCREEN_SIZE,DENSITY} in the packaged binary XML.
    require(int(viewer.get("configChanges", "0"), 0) & 0x1DF0 == 0x1DF0, "Missing live configuration handlers")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", nargs="?", type=Path, default=APK)
    parser.add_argument("--network-callback", action="store_true", help="Expect the optional callback manifest")
    parser.add_argument("--release", action="store_true", help="Require the minified non-debuggable build")
    parser.add_argument("--signed", action="store_true", help="Require one non-debug release signer")
    args = parser.parse_args()
    require(not args.signed or args.release, "Only use --signed with --release")
    apk = args.apk.resolve()
    sdk = sdk_path()
    tools = sdk / "build-tools/35.0.0"
    readelf = tool_bin(choose(sdk, os.environ.get("ANDROID_NDK_HOME"))) / "llvm-readelf"
    permissions = verify_manifest(output(tools / "aapt2", "dump", "badging", apk), args.network_callback, args.release)
    verify_tablet_manifest(output(tools / "aapt2", "dump", "xmltree", apk, "--file", "AndroidManifest.xml"))
    print("Verified resizable tablet activity, live configuration flags and optional camera features")
    signing = subprocess.run([tools / "apksigner", "verify", "--verbose", "--print-certs", apk],
                             capture_output=True, text=True)
    subjects = re.findall(r"^Signer #\d+ certificate DN: (.*)$", signing.stdout, re.MULTILINE)
    if not args.release:
        require(signing.returncode == 0 and len(subjects) == 1 and set(subjects[0].split(", ")) ==
                {"CN=Android Debug", "O=Android", "C=US"}, "Expected one generic Android debug identity")
        identity = "debug signature"
    elif args.signed:
        require(signing.returncode == 0 and len(subjects) == 1 and "Android Debug" not in subjects[0],
                "Expected one non-debug release signer")
        identity = "local release signature"
    else:
        require(signing.returncode == 1 and not subjects and
                "Missing META-INF/MANIFEST.MF" in signing.stderr and b"APK Sig Block 42" not in apk.read_bytes(),
                "Expected an unsigned release APK")
        identity = "unsigned release"
    subprocess.run([tools / "zipalign", "-c", "-P", "16", "4", apk], check=True)
    methods = declarations(KOTLIN.read_text(), HEADER.read_text())
    require(CONNECT in methods, "Missing P2P binding")
    with zipfile.ZipFile(apk) as package, tempfile.TemporaryDirectory(dir=ROOT / ".build") as tmp:
        names = set(package.namelist())
        require({"classes.dex", "AndroidManifest.xml"} <= names and not package.testzip(), "Incomplete APK")
        verify_libraries(names)
        dex = [s for s in names if re.fullmatch(r"classes\d*\.dex", s)]
        strings = set()
        for member in dex:
            data = package.read(member)
            require(data.startswith(b"dex\n"), "Invalid DEX")
            strings.update(dex_strings(data))
        require(all(method.encode() in strings for method in methods), "Missing packaged Kotlin declarations")
        bridge_types = {b"Llocal/nearview/core/UniffiLib;", b"Llocal/nearview/core/PeerNode;",
                        b"Lcom/sun/jna/Native;", b"Lcom/sun/jna/Structure;", b"Lcom/sun/jna/Callback;"}
        require(bridge_types <= strings, "Missing or renamed JNA or UniFFI types")
        require((ROOT / "Core/Support.txt").read_bytes().strip() in strings, "Missing Settings support page")
        for abi in MACHINES:
            for lib in NATIVE:
                path = Path(tmp) / f"lib{lib}.so"
                data = package.read(f"lib/{abi}/{path.name}")
                if lib == "androidx.graphics.path":
                    require(hashlib.sha256(data).hexdigest() == PATH_SHA256[abi], "Unexpected graphics-path binary")
                path.write_bytes(data)
                report = output(readelf, "--wide", "--file-header", "--program-headers", "--dyn-syms", path)
                bridge = lib == "nearview_bridge"
                validate_elf(report, abi, methods if bridge else set())
                if bridge:
                    require(b"nearview/pair/3" in data and b"nearview/3" in data, "Missing iroh ALPN")
            print(f"Verified packaged {abi} ELF, 16 KB alignment and {len(methods)} bridge exports")
    artifact(apk)
    print(f"Verified {apk.name} · {apk.stat().st_size} bytes · {len(dex)} DEX · API 28–35 · "
          f"{', '.join(permissions)} · {identity} and privacy passed")


if __name__ == "__main__":
    main()
