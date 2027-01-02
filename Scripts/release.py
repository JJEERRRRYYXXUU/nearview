#!/usr/bin/env python3
"""Build and inspect Nearview packages without credentials or publication."""

import argparse
import hashlib
import json
from pathlib import Path
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile

from altstore import ROOT, SOURCE_FILE, TAG, require, read_ipa, require_v3, validate, version_key
from privacy_audit import artifact, tracked

BUILD = ROOT / ".build"
MACS = ("NearviewHost", "NearviewMac")
APK = ROOT / "Apps/AndroidViewer/app/build/outputs/apk/debug/app-debug.apk"


def command(*args, **kwargs):
    subprocess.run(args, cwd=ROOT, check=True, **kwargs)


def build(folder, product, tag):
    phone = product == "NearviewPhone"
    platform, sdk = ("iOS", "iphoneos") if phone else ("macOS", "macosx")
    data = folder / sdk
    # Ignore injected machine overrides. Do not ask Xcode to access an account.
    env = {k: v for k, v in os.environ.items() if k not in {
        "XCODE_XCCONFIG_FILE", "DEVELOPMENT_TEAM", "CODE_SIGN_IDENTITY", "PROVISIONING_PROFILE_SPECIFIER",
        "GH_TOKEN", "GITHUB_TOKEN",
    }}
    args = [
        "xcodebuild", "-quiet", "-project", "Nearview.xcodeproj", "-scheme", product, "-configuration", "Release",
        "-sdk", sdk, "-destination", f"generic/platform={platform}", "-derivedDataPath", data,
        "-disableAutomaticPackageResolution", "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO",
        "CODE_SIGN_IDENTITY=", "DEVELOPMENT_TEAM=", "PROVISIONING_PROFILE_SPECIFIER=", "ARCHS=arm64",
        "ONLY_ACTIVE_ARCH=NO", "COMPILER_INDEX_STORE_ENABLE=NO",
        "build",
    ]
    print(f"Building {product} for {platform}", flush=True)
    command(*args, env=env)
    result = data / "Build/Products" / ("Release-iphoneos" if phone else "Release") / (product + ".app")
    require(result.is_dir() and not result.is_symlink(), "No Release app")
    contents = result if phone else result / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    require(info["CFBundleShortVersionString"] == tag[1:] and info["CFBundleExecutable"] == product,
            "Tag must match Xcode marketing version")
    binary = (contents if phone else contents / "MacOS") / product
    require(not any(path.is_symlink() or path.name in {"embedded.mobileprovision", "_CodeSignature"}
                    for path in result.rglob("*")), "Unexpected signing or symlink in build")
    libs = subprocess.check_output(["xcrun", "otool", "-L", binary], text=True).splitlines()[1:]
    require(libs and all(line.strip().startswith(("/System/Library/Frameworks/", "/usr/lib/", "@rpath/libswift"))
                         for line in libs), "Unexpected non-system dependency")
    require("arm64" == subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).strip(),
            "Expected Apple Silicon")
    # Release products can still contain local object paths in their debug maps.
    command("xcrun", "strip", "-S", binary)
    if not phone:
        command("codesign", "--force", "--sign", "-", "--timestamp=none", result)
        check_mac(result, product, tag)
    return result


def check_mac(app, product, tag):
    command("codesign", "--verify", "--strict", "--deep", app)
    signature = subprocess.check_output(["codesign", "-dv", "--verbose=4", app], stderr=subprocess.STDOUT)
    if tuple(map(int, TAG.fullmatch(tag).groups())) >= (0, 5, 0):
        require((app / "Contents/Resources/Support.txt").read_bytes() == (ROOT / "Core/Support.txt").read_bytes(),
                "Desktop support page missing or stale")
    require(b"Signature=adhoc" in signature and b"TeamIdentifier=not set" in signature, "Not ad-hoc signed")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    executable = app / "Contents/MacOS" / product
    require(subprocess.check_output(["xcrun", "lipo", "-archs", executable]).strip() == b"arm64",
            "Expected an Apple Silicon Mac app")
    if product == "NearviewHost":
        require_v3(executable.read_bytes(), subprocess.check_output(["xcrun", "otool", "-L", executable]))
    expected = "local.nearview.host" if product == "NearviewHost" else "local.nearview.viewer"
    require(info["CFBundleIdentifier"] == expected and info["CFBundleShortVersionString"] == tag[1:]
            and info["CFBundleExecutable"] == product and info["LSMinimumSystemVersion"] == "14.0",
            "Unexpected Mac bundle metadata")


def archive_app(app, output, *, phone=False):
    # No host timestamps, owner IDs, resource forks or AppleDouble metadata.
    # Store the IPA uncompressed for stable AltStore sizes across zlib versions.
    prefix = ("Payload/" if phone else "") + app.name + "/"
    executable = app / app.stem if phone else app / "Contents/MacOS" / app.stem
    require(executable.is_file(), "Missing primary executable")
    with zipfile.ZipFile(output, "x") as archive:
        for file in sorted(app.rglob("*")):
            require(not file.is_symlink(), "Unexpected app symlink")
            if file.is_dir():
                continue
            require(file.is_file(), "Unexpected non-file in application")
            entry = zipfile.ZipInfo(prefix + file.relative_to(app).as_posix())
            entry.create_system = 3
            entry.compress_type = zipfile.ZIP_STORED if phone else zipfile.ZIP_DEFLATED
            entry.external_attr = (0o100755 if file == executable else 0o100644) << 16
            archive.writestr(entry, file.read_bytes())


def checksums(files):
    return "".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n" for path in sorted(files))


def verify_apk(apk, verified_digest):
    # On macOS a hosted job consumes the exact bytes checked by the upstream
    # Android job, pinned via job outputs independent of the transferred files.
    # A local rehearsal or download runs the full SDK and NDK inspection.
    if verified_digest is None:
        command(sys.executable, "-B", "Scripts/check-android-apk.py", apk)
    else:
        require(hashlib.sha256(apk.read_bytes()).hexdigest() == verified_digest, "Unverified Android archive")
        artifact(apk)
    with zipfile.ZipFile(apk) as archive:
        libraries = {f"lib/{abi}/lib{name}.so" for abi in ("arm64-v8a", "x86_64")
                     for name in ("nearview_bridge", "jnidispatch", "androidx.graphics.path")}
        require({n for n in archive.namelist() if n.endswith(".so")} == libraries
                and {"classes.dex", "AndroidManifest.xml"} <= set(archive.namelist()), "Missing Android payload")
        for path in libraries:
            if path.endswith("libnearview_bridge.so"):
                data = archive.read(path)
                require(data.startswith(b"\x7fELF") and b"nearview/3" in data and b"nearview/pair/3" in data,
                        "Missing native Android peer transport")


def newer_than_feed(tag):
    current = json.loads(SOURCE_FILE.read_text())
    validate(current)
    return version_key({"version": tag[1:]}) > version_key(current["apps"][0]["versions"][0])


def verify_feed(manifest, ipa, tag, preflight):
    source = json.loads(manifest.read_text())
    if preflight and newer_than_feed(tag):
        # Source-only Apple releases don't publish an IPA or a new feed entry.
        require(manifest.read_bytes() == SOURCE_FILE.read_bytes(), "Archived feed changed")
        read_ipa(ipa, tag)
        return
    require(source["apps"][0]["versions"][0]["version"] == tag[1:], "Release must be newest in feed")
    validate(source, ipa, tag)
    if preflight:
        tracked_source = json.loads(SOURCE_FILE.read_text())
        entry = tracked_source["apps"][0]["versions"][0]
        if entry["size"] != ipa.stat().st_size:
            print(f"::warning::Update the feed before tagging. Hosted IPA size = {ipa.stat().st_size}")
            entry["size"] = ipa.stat().st_size
        require(source == tracked_source, "Feed metadata drift")
    else:
        require(manifest.read_bytes() == SOURCE_FILE.read_bytes(), "Release source differs from tracked source")


def verify(folder, tag, preflight=False, verified_digest=None):
    manifest = folder / SOURCE_FILE.name
    ipa = folder / f"NearviewPhone-{tag}-unsigned.ipa"
    archives = {folder / f"{product}-{tag}-macos.zip": product for product in MACS}
    icon, sums = folder / "Nearview.png", folder / "SHA256SUMS.txt"
    apk = folder / f"NearviewAndroid-{tag}-debug.apk"
    payload = {ipa, apk, manifest, icon, *archives}
    require(set(folder.iterdir()) == payload | {sums}, "Unexpected or missing release file")
    require(all(p.is_file() and not p.is_symlink() for p in payload | {sums}), "Unexpected file type")
    require(sums.read_text() == checksums(payload), "SHA256SUMS mismatch")
    for file in (manifest, icon, sums, *archives):
        artifact(file)
    gradle = (ROOT / "Apps/AndroidViewer/app/build.gradle.kts").read_text()
    require(f'versionName = "{tag[1:]}"' in gradle, "Tag differs from Android version")
    verify_apk(apk, verified_digest)
    require(icon.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n", "Missing source icon")
    verify_feed(manifest, ipa, tag, preflight)
    for path, product in archives.items():
        with zipfile.ZipFile(path) as archive:
            require(not archive.comment and all(item.filename.startswith(f"{product}.app/Contents/")
                    and not item.extra and not item.comment for item in archive.infolist()),
                    "Unexpected Mac archive metadata or root")
        with tempfile.TemporaryDirectory(dir=BUILD) as scratch:
            command("ditto", "-x", "-k", path, scratch)
            app = Path(scratch) / (product + ".app")
            require(set(Path(scratch).iterdir()) == {app}, "Unexpected ZIP root")
            check_mac(app, product, tag)
    print("Verified four apps, permissions, source, icon, checksums and privacy for", tag, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("--out", type=Path, default=BUILD / "distribution")
    parser.add_argument("--apk", type=Path, default=APK, help="Linked standard preview APK")
    parser.add_argument("--verified-apk-sha256", help="Digest from the upstream CI SDK and NDK verification job")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--preflight", action="store_true", help="Rehearse a build and report CI size changes")
    mode.add_argument("--verify", action="store_true", help="Check a complete downloaded release")
    mode.add_argument("--phone-only", action="store_true", help="Build the IPA before updating a source")
    args = parser.parse_args()
    require(TAG.fullmatch(args.tag), "Expected vMAJOR.MINOR.PATCH")
    tracked()
    BUILD.mkdir(exist_ok=True)
    output = args.out.resolve()
    if args.verify:
        verify(output, args.tag, verified_digest=args.verified_apk_sha256)
        return
    require(BUILD.resolve() in output.parents, "Build under the ignored output directory")
    output.mkdir(parents=True, exist_ok=True)
    require(not any(output.iterdir()), "Choose an empty release directory")
    with tempfile.TemporaryDirectory(dir=BUILD) as temporary:
        work = Path(temporary)
        phone = build(work, "NearviewPhone", args.tag)
        ipa = output / f"NearviewPhone-{args.tag}-unsigned.ipa"
        archive_app(phone, ipa, phone=True)
        read_ipa(ipa, args.tag)
        print(f"Unsigned IPA size = {ipa.stat().st_size}", flush=True)
        if args.phone_only:
            return
        feed = output / SOURCE_FILE.name
        if args.preflight and newer_than_feed(args.tag):
            shutil.copyfile(SOURCE_FILE, feed)
        else:
            command(sys.executable, "-B", "Scripts/update-altstore-source.py",
                    "--ipa", ipa, "--tag", args.tag, "--output", feed)
        if not args.preflight:
            require(feed.read_bytes() == SOURCE_FILE.read_bytes(), "Update the tracked feed before tagging")
        command("xcrun", "swift", "Scripts/SourceIcon.swift", output / "Nearview.png")
        for product in MACS:
            app = build(work, product, args.tag)
            archive_app(app, output / f"{product}-{args.tag}-macos.zip")
        require(args.apk.is_file() and not args.apk.is_symlink(), "Build the Android preview before packaging")
        shutil.copyfile(args.apk, output / f"NearviewAndroid-{args.tag}-debug.apk")
        listing = checksums(output.iterdir())
        (output / "SHA256SUMS.txt").write_text(listing)
        verify(output, args.tag, args.preflight, args.verified_apk_sha256)


if __name__ == "__main__":
    main()
