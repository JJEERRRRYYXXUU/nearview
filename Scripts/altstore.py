#!/usr/bin/env python3
"""Derive AltStore Classic v2 entries only from a verified unsigned Nearview IPA."""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import plistlib
import re
import stat
import struct
import subprocess
import tempfile
from zipfile import ZipFile

from privacy_audit import artifact

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = "JJEERRRRYYXXUU/nearview"
SOURCE = f"https://raw.githubusercontent.com/{REPOSITORY}/main/altstore-source.json"
RELEASES = f"https://github.com/{REPOSITORY}/releases/download"
BUNDLE = "com.example.nearview.ios"
APP = "Payload/NearviewPhone.app/"
PLIST = ROOT / "Apps/PhoneViewer/Info.plist"
SOURCE_FILE = ROOT / "altstore-source.json"
TAG = re.compile(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def require(value, message):
    if not value:
        raise ValueError(message)


def permissions(info):
    privacy = {k: v for k, v in info.items() if "UsageDescription" in k}
    require(privacy and all(type(v) is str and v.strip() for v in privacy.values()), "Missing usage strings")
    # This target does not declare capabilities that need entitlements.
    # The independent executable check refuses any signature or entitlement section.
    return {"entitlements": [], "privacy": privacy}


def release_permissions(version):
    # The app-level feed describes its newest IPA. Freeze both shipped
    # permission sets independently of the feed and of the development plist.
    if version in ("0.2.0", "0.3.0"):
        return permissions({
            "NSCameraUsageDescription": "Scan the one-time Nearview pairing code displayed on your Mac.",
            "NSLocalNetworkUsageDescription": "Discover Macs on Wi-Fi or connect to your paired Mac over a private network.",
        })
    return permissions(plistlib.loads(PLIST.read_bytes()))


def unsigned_executable(data):
    # Thin arm64 Mach-O only. Reject malformed commands, LC_CODE_SIGNATURE,
    # __entitlements and __ents_der, even if the signature fails validation.
    require(len(data) >= 32, "Missing executable")
    magic, cpu, _, kind, count, size = struct.unpack_from("<6I", data)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2), "Expected an arm64 executable")
    offset, limit = 32, 32 + size
    require(limit <= len(data) and 0 < count <= size // 8, "Invalid load commands")
    ios = False
    for _ in range(count):
        require(offset + 8 <= limit, "Short load command")
        cmd, length = struct.unpack_from("<II", data, offset)
        require(8 <= length <= limit - offset and length % 8 == 0, "Bad load command")
        require(cmd != 0x1D, "Signature or entitlements present")
        if cmd == 0x32:
            require(length >= 24 and struct.unpack_from("<I", data, offset + 8)[0] == 2, "Expected iPhoneOS")
            ios = True
        if cmd == 0x19:
            require(length >= 72, "Bad segment")
            nsects = struct.unpack_from("<I", data, offset + 64)[0]
            require(72 + nsects * 80 == length, "Bad section count")
            for section in range(offset + 72, offset + length, 80):
                name = data[section:section+16].rstrip(b"\0")
                require(name not in {b"__entitlements", b"__ents_der"}, "Embedded entitlement section")
        offset += length
    require(ios and offset == limit, "Missing iOS build command")


def verify_mobile_content(data):
    """Keep the desktop funding resource and compiled links out of iOS."""
    terms = ("Support Nearview", "FUNDING_SETUP", "github.com/sponsors/", "ko-fi.com/",
             "buymeacoffee.com/", (ROOT / "Core/Support.txt").read_text().strip())
    lower = data.lower()
    for term in terms:
        for encoding in ("utf-8", "utf-16-le", "utf-16-be"):
            require(term.lower().encode(encoding) not in lower, "External funding reference in mobile product")


def read_ipa(ipa, tag):
    require(TAG.fullmatch(tag), "Use a stable vMAJOR.MINOR.PATCH tag")
    require(ipa.name == f"NearviewPhone-{tag}-unsigned.ipa", "Incorrect IPA filename")
    artifact(ipa)
    with ZipFile(ipa) as archive:
        files = [entry for entry in archive.infolist() if not entry.is_dir()]
        require({f.filename for f in files} in ({APP + "Info.plist", APP + "NearviewPhone"},
                    {APP + "Info.plist", APP + "NearviewPhone", APP + "PkgInfo"}),
                "Unexpected bundle, extension, local file, profile or signature")
        require(all(item.filename in {"Payload/", APP} or not item.is_dir()
                    for item in archive.infolist()), "Unexpected directory")
        executable = archive.getinfo(APP + "NearviewPhone")
        require(executable.external_attr >> 16 & stat.S_IXUSR, "Missing executable bit")
        info = plistlib.loads(archive.read(APP + "Info.plist"))
        binary = archive.read(executable)
        for member in files:
            verify_mobile_content(binary if member == executable else archive.read(member))
        unsigned_executable(binary)
        require(info["CFBundleIdentifier"] == BUNDLE and info["CFBundleExecutable"] == "NearviewPhone"
                and info["CFBundlePackageType"] == "APPL" and info["CFBundleSupportedPlatforms"] == ["iPhoneOS"]
                and info["UIDeviceFamily"] == ([1] if tag in ("v0.1.0", "v0.2.0", "v0.3.0") else [1, 2])
                and info["MinimumOSVersion"] == "17.4"
                and info["CFBundleShortVersionString"] == tag[1:]
                and re.fullmatch(r"[1-9]\d*(?:\.\d+){0,2}", info["CFBundleVersion"])
                and not info.get("UIBackgroundModes") and not info.get("DTTeamIdentifier"),
                "Incorrect platform, version, team or lifecycle")
        expected = plistlib.loads(PLIST.read_bytes())
        require(permissions(info) == release_permissions(tag[1:]), "Privacy usage description mismatch")
        require(info.get("NSBonjourServices") == expected["NSBonjourServices"], "Unexpected discovery service")
        (ROOT / ".build").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=ROOT / ".build") as directory:
            path = Path(directory) / "NearviewPhone"
            path.write_bytes(binary)
            result = subprocess.run(["codesign", "-d", "--entitlements", "-", path],
                                    capture_output=True, check=False)
            require(result.returncode and b"not signed at all" in result.stderr and not result.stdout,
                    "Expected an unsigned executable with no entitlements")
            imports = subprocess.check_output(["xcrun", "nm", "-u", path])
            for symbol in (b"_VTDecompressionSessionCreate",
                           b"_kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder",
                           b"_sec_protocol_options_set_verify_block"):
                require(symbol in imports, "Missing required media or trust symbol")
            libraries = subprocess.check_output(["xcrun", "otool", "-L", path])
            require(b"PrivateFrameworks" not in libraries and b"VideoToolbox.framework" in libraries,
                    "Unexpected linkage")
            if tuple(map(int, TAG.fullmatch(tag).groups())) >= (0, 3, 0):
                require_v3(binary, libraries)
    return info


def require_v3(binary, libraries):
    # The Swift package can also build without its optional native dependency.
    # Never accept such a fallback in a v3 Host or Phone release.
    require(all(value in binary for value in (b"nearview/pair/3", b"nearview/3", b"nearview://pair/3/",
                                              b"Direct P2P", b"notify_network_change", b"iroh"))
            and b"libresolv" in libraries, "Missing native v3 peer transport")


def parse_date(value):
    stamp = datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    require(value == stamp.strftime("%Y-%m-%dT%H:%M:%SZ"), "Noncanonical release date")
    return stamp


def version_key(version):
    tag = "v" + version["version"]
    parts = TAG.fullmatch(tag)
    require(parts, "Bad version")
    return tuple(map(int, parts.groups()))


def validate(source, ipa=None, tag=None):
    require(source["sourceURL"] == SOURCE and source["name"] == "Nearview"
            and source["identifier"] == "local.nearview.source" and source["news"] == []
            and len(source["apps"]) == 1, "Invalid source")
    app = source["apps"][0]
    require(app["name"] == "Nearview" and app["bundleIdentifier"] == BUNDLE and app["versions"]
            and type(app["versions"]) is list and all(type(app[k]) is str and app[k].strip()
                for k in ("developerName", "localizedDescription", "iconURL")), "Invalid app")
    expected = release_permissions(app["versions"][0]["version"])
    require(app["appPermissions"] == expected, "Incorrect permissions")
    latest = "v" + app["versions"][0]["version"]
    require(app["iconURL"] == f"{RELEASES}/{latest}/Nearview.png", "Incorrect icon URL")
    previous = None
    for row in app["versions"]:
        key = version_key(row)
        date = parse_date(row["date"])
        number = row["version"]
        require(row["downloadURL"] == f"{RELEASES}/v{number}/NearviewPhone-v{number}-unsigned.ipa"
                and type(row["size"]) is int and row["size"] > 0 and row["minOSVersion"] == "17.4"
                and re.fullmatch(r"[1-9]\d*(?:\.\d+){0,2}", row["buildVersion"])
                and type(row["localizedDescription"]) is str and row["localizedDescription"].strip(),
                "Invalid version metadata")
        require(not previous or (key < previous[0] and date <= previous[1]), "Versions must be newest first")
        previous = key, date
    if ipa is not None:
        info = read_ipa(ipa, tag)
        entry = next((v for v in app["versions"] if "v" + v["version"] == tag), None)
        require(entry and entry["size"] == ipa.stat().st_size and entry["buildVersion"] == info["CFBundleVersion"]
                and entry["minOSVersion"] == info["MinimumOSVersion"]
                and release_permissions(entry["version"]) == permissions(info), "Feed differs from the packaged IPA")


def generate(prior, info, size, date, description):
    number = info["CFBundleShortVersionString"]
    require(permissions(info) == release_permissions(number), "Privacy usage description mismatch")
    release = f"{RELEASES}/v{number}"
    entry = dict(version=number, buildVersion=info["CFBundleVersion"], date=date, localizedDescription=description,
                 downloadURL=f"{release}/NearviewPhone-v{number}-unsigned.ipa",
                 size=size, minOSVersion=info["MinimumOSVersion"])
    versions = [entry]
    if prior:
        versions.extend(v for v in prior["apps"][0]["versions"] if v["version"] != number)
    versions.sort(key=version_key, reverse=True)
    icon = f"{RELEASES}/v{versions[0]['version']}/Nearview.png"
    app = dict(name="Nearview", bundleIdentifier=info["CFBundleIdentifier"], developerName="Nearview Contributors",
               localizedDescription="View one Mac window or display over Wi-Fi or cellular with encrypted QUIC and stereo audio. Control requires local approval.",
               iconURL=icon, versions=versions, appPermissions=release_permissions(versions[0]["version"]))
    source = dict(name="Nearview", identifier="local.nearview.source", sourceURL=SOURCE, apps=[app], news=[])
    validate(source)
    return source


def encode(source):
    return json.dumps(source, indent=2, ensure_ascii=False) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ipa", type=Path, required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--date", help="UTC timestamp, e.g. 2026-12-29T00:00:00Z")
    parser.add_argument("--description")
    parser.add_argument("--output", type=Path, default=SOURCE_FILE)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    prior = json.loads(SOURCE_FILE.read_text()) if SOURCE_FILE.exists() else None
    if args.check:
        validate(prior, args.ipa, args.tag)
        require(SOURCE_FILE.read_text() == encode(prior), "Noncanonical manifest")
        return
    info = read_ipa(args.ipa, args.tag)
    previous = next((v for v in prior["apps"][0]["versions"] if v["version"] == args.tag[1:]), {}) if prior else {}
    date = args.date or previous.get("date")
    description = args.description or previous.get("localizedDescription")
    require(date and description, "Provide a release date and description for a new version")
    source = generate(prior, info, args.ipa.stat().st_size, date, description)
    args.output.write_text(encode(source))
    print("Verified unsigned IPA and generated source for", args.tag, args.ipa.stat().st_size, "bytes")


if __name__ == "__main__":
    main()
