#!/usr/bin/env python3
"""Inspect Mac, Catalyst and optionally unsigned device builds, without launching the apps."""

from pathlib import Path
import argparse
import hashlib
import re
import os
import plistlib
import subprocess

os.chdir(Path(__file__).resolve().parents[1])


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def output(*args):
    return subprocess.check_output(args, text=True)


def product(name, platform, *, mac_dir=Path('.build/apps'), native=False):
    if platform == "iPhoneOS":
        app = Path(".build/unsigned/Build/Products/Release-iphoneos") / (name + ".app")
        binary = app / name
        from altstore import verify_mobile_content
        for item in app.rglob("*"):
            check(item.name.casefold() != "support.txt", "Unexpected mobile resource")
            if item.is_file():
                verify_mobile_content(item.read_bytes())
        info = plistlib.loads((app / "Info.plist").read_bytes())
        check(
            info["CFBundleSupportedPlatforms"] == ["iPhoneOS"] and info["UIDeviceFamily"] == [1, 2]
            and info.get("UIRequiresFullScreen") is False
            and info.get("UIApplicationSupportsIndirectInputEvents") is True
            and set(info.get("UISupportedInterfaceOrientations~ipad", [])) == {
                "UIInterfaceOrientation" + side
                for side in ("Portrait", "PortraitUpsideDown", "LandscapeLeft", "LandscapeRight")
            }
            and info["MinimumOSVersion"] == "17.4" and info["CFBundleShortVersionString"] == "0.5.0"
            and info["NSLocalNetworkUsageDescription"].strip() and info["NSCameraUsageDescription"].strip()
            and info["NSBonjourServices"] == ["_nearview._udp"]
            and not info.get("UIBackgroundModes") and "NSMicrophoneUsageDescription" not in info
            and not (app / "embedded.mobileprovision").exists() and not (app / "_CodeSignature").exists(),
            "Unexpected iPhoneOS build, permission or signing metadata",
        )
    elif platform == "Catalyst":
        binary = Path(".build/catalyst") / name
    else:
        app = mac_dir / (name + ".app")
        binary = app / "Contents/MacOS" / name
        check((app / "Contents/Resources/Support.txt").read_bytes() == Path("Core/Support.txt").read_bytes(),
              "Desktop support page missing")
        subprocess.run(["codesign", "--verify", "--strict", str(app)], check=True)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        check(
            info["CFBundleExecutable"] == name and info["NSLocalNetworkUsageDescription"]
            and info["CFBundleShortVersionString"] == "0.5.0",
            name + " bundle metadata",
        )
        check(info["NSBonjourServices"] == ["_nearview._udp"], name + " missing matching discovery service")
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
    for framework in ["VideoToolbox", "Network", "Security", "AudioToolbox", "CoreImage"]:
        check(framework + ".framework" in deps, f"{name} missing {framework}")
    symbols = output("nm", "-u", binary)
    required = [
        "_AudioConverterNew",
        "_AudioConverterFillComplexBuffer",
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
                "_OBJC_CLASS_$_AVAudioEngine",
                "_OBJC_CLASS_$_AVAudioSourceNode",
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
    if platform == "iPhoneOS":
        required.extend(["_OBJC_CLASS_$_AVCaptureDevice", "_OBJC_CLASS_$_AVCaptureSession",
                         "_OBJC_CLASS_$_AVCaptureMetadataOutput", "_OBJC_CLASS_$_AVCaptureVideoPreviewLayer"])
    if platform == "macOS":
        required.extend(["_CGPreflightScreenCaptureAccess", "_AXIsProcessTrusted"])
    for marker in required:
        check(marker in symbols, name + " missing linked symbol " + marker)
    # Rust's TLS implementation contains SignatureVerificationAlgorithm.
    # Check the actual Swift module, including mangled and stripped forms.
    evidence = output("nm", binary) + output("strings", "-a", binary)
    check(not re.search(r"\$[sS]12Verification|\bVerification\.|^Verification$", evidence, re.MULTILINE),
          name + " contains the verification module")
    if native and platform != "Catalyst":
        data = binary.read_bytes()
        for token in (b"nearview/pair/3", b"nearview/3", b"nearview://pair/3/", b"Direct P2P"):
            check(token in data, name + " is missing the linked v3 transport")
        check("libresolv" in deps, name + " is missing DNS support")
        check(os.fsencode(Path.home()) + b"/" not in data, name + " contains local paths")
    for item in [
        "--fixture",
        "TransientRecords",
        "MockInputInjector",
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
        "ToneSource",
        "CompanionChecks",
        "TouchFixture",
        "nv-viewer",
        "nv-host",
        "BenchmarkWindow",
    ]:
        check(item not in evidence, name + " contains test marker " + item)
    print(name, platform, "linked production symbols and fixture exclusions passed")


def repository():
    from handoff import WRAPPER, WRAPPER_SHA256

    for example in [
        "Apps/PhoneViewer/example.local.xcconfig",
        ".build/toolchain/bin/swift",
        ".build/ios-pass/native-example/h264/portrait.png",
        ".build/apps/NearviewHost.app/Contents/MacOS/NearviewHost",
        ".build/handoff/Nearview-v0.2-source.zip",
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
        if name == WRAPPER:
            check(hashlib.sha256(f.read_bytes()).hexdigest() == WRAPPER_SHA256, "Unexpected Gradle wrapper")
        else:
            check(b"\0" not in f.read_bytes(), "Unexpected binary in Git " + name)
    print(f"{len(paths)} candidate project files, no build artifacts, traces, or large binaries")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--mac-only",
        action="store_true",
        help="Check just the two built Mac apps. This works on a source copy without Git metadata or Catalyst.",
    )
    parser.add_argument("--iphoneos", action="store_true", help="Also verify the unsigned iPhone Release build")
    parser.add_argument("--mac-dir", type=Path, default=Path(".build/apps"), help="Directory containing both signed Mac bundles")
    parser.add_argument("--require-peer", action="store_true", help="Require v3 in both Mac apps and any iPhoneOS build")
    args = parser.parse_args()
    product("NearviewHost", "macOS", mac_dir=args.mac_dir, native=args.require_peer)
    product("NearviewMac", "macOS", mac_dir=args.mac_dir, native=args.require_peer)
    if args.iphoneos:
        product("NearviewPhone", "iPhoneOS", native=args.require_peer)
    if not args.mac_only:
        product("NearviewPhone", "Catalyst")
        repository()
