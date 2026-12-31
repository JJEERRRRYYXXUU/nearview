#!/usr/bin/env python3
"""Reproducible Apple CLT build of the same modules. No installs or global toolchain changes."""

import hashlib
import os
import pathlib
import platform
import subprocess
import sys

P = pathlib.Path
root = P(__file__).resolve().parents[1]
os.chdir(root)
requested = [s for s in sys.argv[1:] if s not in ("--fixtures", "--rebuild")]
fixtures = "--fixtures" in sys.argv[1:]
rebuild = "--rebuild" in sys.argv[1:]
phone = "NearviewPhone" in requested
out = P(".build/catalyst" if phone else os.getenv("NEARVIEW_OUT", ".build/native"))
if fixtures:
    out = P(".build/catalyst-fixtures" if phone else ".build/fixtures")
out.mkdir(exist_ok=True, parents=True)


def capture(*args):
    return subprocess.check_output(args, text=True).strip()


sdk = os.getenv("SDKROOT") or capture("xcrun", "--sdk", "macosx", "--show-sdk-path")
version = capture("swiftc", "--version")
flags = [
    "swiftc",
    "-swift-version",
    "5",
    "-parse-as-library",
    "-O",
    "-whole-module-optimization",
    "-sdk",
    sdk,
    "-target",
    platform.machine() + "-apple-macosx14.0",
    "-module-cache-path",
    ".build/MacCache",
    "-I",
    str(out),
]
if phone:
    flags[flags.index("-target") + 1] = platform.machine() + "-apple-ios17.4-macabi"
    flags[flags.index("-module-cache-path") + 1] = ".build/CatalystCache"
    support = sdk + "/System/iOSSupport"
    flags += [
        "-Fsystem",
        support + "/System/Library/Frameworks",
        "-I",
        support + "/usr/lib/swift",
        "-I",
        support + "/usr/include",
        "-L",
        support + "/usr/lib",
    ]
modules = [
    "SharedProtocol",
    "MediaCore",
    "TransportCore",
    "InputCore",
    "HostCore",
    "ClientCore",
    "Verification",
]
deps = dict(
    SharedProtocol=[],
    MediaCore=modules[:1],
    TransportCore=modules[:1],
    InputCore=modules[:1],
    HostCore=modules[:4],
    ClientCore=modules[:4],
    Verification=modules[:6],
    NearviewLab=modules,
    NearviewHost=modules[:6] + ["NativePeer"],
    NativePeer=["SharedProtocol", "TransportCore"],
    NearviewMac=modules[:4] + ["ClientCore", "NativePeer"],
)
apps = dict(NearviewLab="Sources/NearviewLab", NearviewHost="Apps/Host", NearviewMac="Apps/MacViewer")
if phone:
    apps["NearviewPhone"] = "Apps/PhoneViewer"
    deps["NearviewPhone"] = modules[:4] + ["ClientCore", "NativePeer"]
if fixtures and not phone:
    deps["NearviewMac"] = modules[:6] + ["NativePeer"]
# Pipe-driven interoperability fixtures need test-only hooks.
if requested == ["CorePeer"] and not fixtures:
    out = P(".build/core-peer")
    out.mkdir(exist_ok=True, parents=True)
    flags[flags.index("-I") + 1] = str(out)
    flags.append("-enable-testing")
    apps["CorePeer"] = "Tests/Fixtures/CorePeer"
    deps["CorePeer"] = modules
apple = P(".build/apple")
native = apple / "NearviewCoreFFI.xcframework/macos-arm64"
library = native / "libNearviewCoreFFI.a"
if not phone and {"NearviewHost", "NearviewMac"}.intersection(requested or apps) and library.is_file():
    if platform.machine() != "arm64":
        raise ValueError("The native peer framework requires an Apple Silicon host")
    deps["NearviewCore"] = []
    deps["NativePeer"].append("NearviewCore")
    deps["InputCore"].append("NearviewCore")
    for target in ("NearviewHost", "NearviewMac", "NearviewLab"):
        deps[target].append("NearviewCore")
    flags += ["-Xcc", "-fmodule-map-file=" + str(native / "Headers/module.modulemap")]
built = {}


def build(name):
    if name in built:
        return
    for dep in deps[name]:
        build(dep)
    files = sorted(P(apps.get(name, "Sources/" + name)).glob("*.swift"))
    if name == "NearviewCore":
        files = [apple / "Swift/NearviewCore.swift"]
    if fixtures and name in apps:
        folder = P(apps[name]).name
        fixture = P("Tests/Fixtures")
        files = [p for p in files if p.name != "Application.swift"]
        files += [
            P("Sources/Verification/Synthetic.swift"),
            P("Sources/Verification/TransientEnrollment.swift"),
            fixture / "Shared/FixturePairing.swift",
        ]
        if name == "NearviewMac":
            files.append(P("Sources/Verification/ToneSource.swift"))
        if not phone:
            files.append(fixture / "Shared/DesktopPreview.swift")
        files += sorted((fixture / ("Phone" if phone else folder)).glob("*.swift"))
    if not files:
        raise ValueError("missing sources for " + name)
    args = flags + ["-module-name", name, *map(str, files)]
    if fixtures and not phone and name == "HostCore":
        args.append("-enable-testing")
    if "NearviewCore" in deps[name]:
        args += ["-D", "NEARVIEW_NATIVE_PEER"]
    if name in apps:
        product = out / ("nearview-lab" if name == "NearviewLab" else name)
        if name != "NearviewLab":
            args += ["-Xlinker", "-dead_strip", "-Xlinker", "-S"]
        args += [str(out / (dep + ".o")) for dep in deps[name] if dep in built]
        if "NearviewCore" in deps[name]:
            args += [str(library), "-framework", "Network", "-framework", "Security",
                     "-framework", "SystemConfiguration", "-lresolv"]
    else:
        product = out / (name + ".o")
        args += ["-emit-object", "-emit-module", "-emit-module-path", str(out / (name + ".swiftmodule"))]
    args += ["-o", str(product)]
    h = hashlib.sha256((version + str(args) + str([built.get(d) for d in deps[name]])).encode())
    for f in files:
        h.update(f.read_bytes())
    if name == "NearviewCore":
        h.update(library.read_bytes())
        h.update((native / "Headers/NearviewCoreFFI.h").read_bytes())
    key = h.hexdigest()
    stamp = out / (name + ".hash")
    if not (
        not rebuild
        and product.exists()
        and stamp.exists()
        and stamp.read_text() == key
        and (name in apps or (out / (name + ".swiftmodule")).exists())
    ):
        print("Building", name, flush=True)
        subprocess.run(args, check=True)
        stamp.write_text(key)
    built[name] = key


if __name__ == "__main__":
    try:
        if fixtures and not requested:
            requested = ["NearviewHost", "NearviewMac"]
        for name in requested or apps:
            if name not in apps or (fixtures and name == "NearviewLab"):
                raise ValueError("select a supported target")
            build(name)
    except subprocess.CalledProcessError as e:
        sys.exit(e.returncode)
