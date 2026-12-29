#!/usr/bin/env python3
"""Audit the installed form of the debug viewer, including both packaged native bridges."""

import argparse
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


def output(*args):
    return subprocess.check_output(args, text=True)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_manifest(report, callback=False):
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
            and "targetSdkVersion:'35'" in report and "application-debuggable" in report, "Unexpected app or SDK")
    return sorted(permissions)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", nargs="?", type=Path, default=APK)
    parser.add_argument("--network-callback", action="store_true", help="Expect the optional callback manifest")
    args = parser.parse_args()
    apk = args.apk.resolve()
    sdk = sdk_path()
    tools = sdk / "build-tools/35.0.0"
    readelf = tool_bin(choose(sdk, os.environ.get("ANDROID_NDK_HOME"))) / "llvm-readelf"
    permissions = verify_manifest(output(tools / "aapt2", "dump", "badging", apk), args.network_callback)
    signer = output(tools / "apksigner", "verify", "--verbose", "--print-certs", apk)
    subjects = re.findall(r"^Signer #\d+ certificate DN: (.*)$", signer, re.MULTILINE)
    require(len(subjects) == 1 and set(subjects[0].split(", ")) == {"CN=Android Debug", "O=Android", "C=US"},
            "Expected one generic Android debug identity")
    subprocess.run([tools / "zipalign", "-c", "-P", "16", "4", apk], check=True)
    methods = declarations(KOTLIN.read_text(), HEADER.read_text())
    require(CONNECT in methods, "Missing P2P binding")
    with zipfile.ZipFile(apk) as package, tempfile.TemporaryDirectory(dir=ROOT / ".build") as tmp:
        names = set(package.namelist())
        require({"classes.dex", "AndroidManifest.xml"} <= names and not package.testzip(), "Incomplete APK")
        require({s for s in names if s.endswith(".so")} == {
            f"lib/{abi}/lib{lib}.so" for abi in MACHINES for lib in ("nearview_bridge", "jnidispatch")
        }, "Unexpected native library set")
        dex = [s for s in names if re.fullmatch(r"classes\d*\.dex", s)]
        strings = set()
        for member in dex:
            data = package.read(member)
            require(data.startswith(b"dex\n"), "Invalid DEX")
            strings.update(dex_strings(data))
        require(all(method.encode() in strings for method in methods), "Missing packaged Kotlin declarations")
        for abi in MACHINES:
            for lib in ("nearview_bridge", "jnidispatch"):
                path = Path(tmp) / f"lib{lib}.so"
                data = package.read(f"lib/{abi}/{path.name}")
                path.write_bytes(data)
                report = output(readelf, "--wide", "--file-header", "--program-headers", "--dyn-syms", path)
                bridge = lib == "nearview_bridge"
                validate_elf(report, abi, methods if bridge else set())
                if bridge:
                    require(b"nearview/pair/3" in data and b"nearview/3" in data, "Missing iroh ALPN")
            print(f"Verified packaged {abi} ELF, 16 KB alignment and {len(methods)} bridge exports")
    artifact(apk)
    print(f"Verified {apk.name} · {apk.stat().st_size} bytes · {len(dex)} DEX · API 28–35 · "
          f"{', '.join(permissions)} · debug signature and privacy passed")


if __name__ == "__main__":
    main()
