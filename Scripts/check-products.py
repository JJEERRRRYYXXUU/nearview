#!/usr/bin/env python3
"""Read-only checks for the locally built Mac apps and the Catalyst cross-check executable."""

from pathlib import Path
import argparse
import os
import plistlib
import subprocess

os.chdir(Path(__file__).resolve().parents[1])


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def output(*args):
    return subprocess.check_output(args, text=True)


def product(name, platform):
    if platform == "Catalyst":
        binary = Path(".build/catalyst") / name
    else:
        app = Path(".build/apps") / (name + ".app")
        binary = app / "Contents/MacOS" / name
        subprocess.run(["codesign", "--verify", "--strict", str(app)], check=True)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        check(
            info["CFBundleExecutable"] == name and info["NSLocalNetworkUsageDescription"],
            name + " bundle metadata",
        )
        if name == "NearviewHost":
            check(info["NSBonjourServices"] == ["_nearview._udp"], "Missing matching host service")
        check(
            "com.apple.security.app-sandbox"
            not in output("codesign", "-d", "--entitlements", "-", "--xml", str(app)),
            "Unexpected Mac sandbox entitlement",
        )
    check("arm64" in output("file", binary), name + " is not built for Apple Silicon")
    deps = output("otool", "-L", binary)
    check(
        "/PrivateFrameworks/" not in deps and "/.build/" not in "\n".join(deps.splitlines()[1:]),
        name + " nonportable linkage",
    )
    for framework in ["VideoToolbox", "Network", "Security"]:
        check(framework + ".framework" in deps, f"{name} missing {framework}")
    symbols = output("nm", "-u", binary)
    required = [
        "_SecItemAdd",
        "_SecItemCopyMatching",
        "_SecItemDelete",
        "_sec_protocol_options_set_local_identity",
        "_sec_protocol_options_set_peer_authentication_required",
        "_sec_protocol_options_set_verify_block",
    ]
    if name == "NearviewHost":
        required.extend(
            [
                "_CGEventPost",
                "_CGPreflightPostEventAccess",
                "_AXIsProcessTrusted",
                "_VTCompressionSessionCreate",
                "_kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder",
                "_OBJC_CLASS_$_SCStream",
            ]
        )
    else:
        required.extend(
            [
                "_MTLCreateSystemDefaultDevice",
                "_VTDecompressionSessionCreate",
                "_kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder",
                "_CVMetalTextureCacheCreateTextureFromImage",
                "_OBJC_CLASS_$_AVSampleBufferDisplayLayer",
                "_OBJC_CLASS_$_CAMetalLayer",
            ]
        )
        check(
            "_CGEventPost" not in symbols and "ScreenCaptureKit.framework" not in deps,
            name + " viewer unexpectedly owns capture or input posting",
        )
    if platform != "Catalyst":
        required.extend(["_CGPreflightScreenCaptureAccess", "_AXIsProcessTrusted"])
    for marker in required:
        check(marker in symbols, name + " missing linked symbol " + marker)
    evidence = output("nm", binary) + output("strings", "-a", binary)
    for item in [
        "--fixture",
        "TransientRecords",
        "MockInputInjector",
        "Verification",
        "MissingIdentityCheck",
        "FixtureViewer",
        "FixtureHost",
        "PreviewApp",
        "SyntheticFrameSource",
        "ImpairedLink",
        "FaultInjector",
        "DeviceIdentityV9ephemeral",
        "FixtureInjector",
        "PhonePreview",
        "SimulatorProbe",
        "DeviceProbe",
        "nearview-check",
        "WiFiSource",
        "wifi-source",
        "PhoneSource",
        "nv-viewer",
        "nv-host",
        "BenchmarkWindow",
    ]:
        check(item not in evidence, name + " contains test marker " + item)
    print(name, platform, "linked production symbols and fixture exclusions passed")


def repository():
    for example in [
        "Apps/PhoneViewer/Signing.local.xcconfig",
        ".build/toolchain/bin/swift",
        ".build/ios-pass/native-example/h264/portrait.png",
        ".build/apps/NearviewHost.app/Contents/MacOS/NearviewHost",
        ".build/handoff/Nearview-v0.1-source.zip",
        ".build/reports/nearview-session-test.md",
        ".build/reports/wifi-check/trial/phone.json",
        ".build/wifi/DerivedData/Build/Products/Release-iphoneos/NearviewPhone.app",
        "nearview-session-test.md",
        "trace.trace.zip",
        "temp.dump",
        "trace.profraw",
        ".DS_Store",
        "local.xcuserstate",
        "xcuserdata/local/state",
        "Nearview.xcodeproj/xcuserdata/local.xcuserdatad/state",
        "DerivedData/cache",
        "trace.jsonl",
        "trace.jsonl.gz",
        "video.trace/trace",
        "Traces/viewer.dump",
        "sample.xcresult/data",
        "identity.p12",
        "test.key",
        "sample.mobileprovision",
        "__pycache__/test.pyc",
    ]:
        result = subprocess.run(["git", "check-ignore", "--quiet", "--no-index", example], check=False)
        check(result.returncode == 0, "Missing exclusion for " + example)
    paths = set(output("git", "ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0")) - {
        ""
    }
    for name in paths:
        f = Path(name)
        if not f.is_file():
            continue
        check(
            not f.is_symlink() and f.stat().st_size < 1024 * 1024,
            "Unexpected binary-size file or link " + name,
        )
        check(
            ".build" not in f.parts
            and "xcuserdata" not in f.parts
            and not f.name.endswith(".local.xcconfig")
            and f.suffix.lower()
            not in {".jsonl", ".o", ".a", ".dylib", ".key", ".p12", ".pem", ".mobileprovision", ".trace"},
            "Generated data in Git " + name,
        )
        check(b"\0" not in f.read_bytes(), "Unexpected binary in Git " + name)
    print(f"{len(paths)} candidate project files, no build artifacts, traces, or large binaries")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--mac-only",
        action="store_true",
        help="Check just the two built Mac apps. This works on a source copy without Git metadata or Catalyst.",
    )
    args = parser.parse_args()
    product("NearviewHost", "macOS")
    product("NearviewMac", "macOS")
    if not args.mac_only:
        product("NearviewPhone", "Catalyst")
        repository()
