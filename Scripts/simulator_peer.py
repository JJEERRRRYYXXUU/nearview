#!/usr/bin/env python3
"""Run an isolated iPhone Simulator against an attended synthetic v3 host."""

import argparse
import os
from pathlib import Path
import plistlib
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time

from device import stage
from simulator import OUT, ROOT, check, launch, sim

BUNDLE = "local.nearview.iosdirect"


def build(work):
    apple = ROOT / ".build/apple"
    native = apple / "NearviewCoreFFI.xcframework/macos-arm64"
    check((native / "libNearviewCoreFFI.a").is_file(), "Run bash Scripts/build-apple-core.sh first")
    source = work / "source"
    source.mkdir()
    stage(source, generate=False)
    shutil.copytree(apple, source / ".build/apple")
    fixture = ROOT / "Tests/Fixtures/PeerSession"
    shutil.copyfile(fixture / "Phone.swift", source / "Apps/PhoneViewer/Application.swift")
    subprocess.run([sys.executable, "-B", "Scripts/project.py"], cwd=source, check=True)
    log = OUT / "peer-build.log"
    with log.open("w") as output:
        result = subprocess.run([
            "xcodebuild", "-project", "Nearview.xcodeproj", "-scheme", "NearviewPhone",
            "-sdk", "iphonesimulator", "-configuration", "Release", "-destination",
            "generic/platform=iOS Simulator", "-derivedDataPath", str(work / "derived"),
            "-disableAutomaticPackageResolution", "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES",
            "ENABLE_TESTABILITY=YES", "CODE_SIGNING_ALLOWED=NO", "PRODUCT_BUNDLE_IDENTIFIER=" + BUNDLE,
            "INFOPLIST_KEY_CFBundleDisplayName=Nearview Checks", "build",
        ], cwd=source, stdout=output, stderr=subprocess.STDOUT, timeout=420)
    check(result.returncode == 0, "See .build/ios-pass/peer-build.log")
    app = work / "derived/Build/Products/Release-iphonesimulator/NearviewPhone.app"
    check(plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"] == BUNDLE,
          "Expected an isolated simulator fixture")
    subprocess.run([sys.executable, "-B", "Scripts/build-local.py", "NearviewHost", "--fixtures"],
                   cwd=ROOT, check=True, timeout=300)
    host = work / "host"
    modules = ROOT / ".build/fixtures"
    names = ("SharedProtocol", "MediaCore", "TransportCore", "InputCore", "HostCore", "NativePeer", "NearviewCore")
    subprocess.run([
        "swiftc", "-swift-version", "5", "-target", "arm64-apple-macosx14.0", "-parse-as-library", "-O",
        "-whole-module-optimization", "-module-cache-path", ".build/MacCache", "-I", modules,
        "-Xcc", "-fmodule-map-file=" + str(native / "Headers/module.modulemap"), fixture / "Host.swift",
        "Sources/Verification/Synthetic.swift", "Sources/Verification/ToneSource.swift",
        *(modules / (name + ".o") for name in names), native / "libNearviewCoreFFI.a",
        "-framework", "Network", "-framework", "Security", "-framework", "SystemConfiguration", "-lresolv",
        "-o", host,
    ], cwd=ROOT, check=True, timeout=180)
    return app, host


def fingerprint(value):
    normalized = "".join(value.split()).lower()
    check(re.fullmatch("[0-9a-f]{32}", normalized), "Invalid test fingerprint")
    return normalized


def exercise(device, app, binary):
    sim("install", device, app)
    folder = Path(sim("get_app_container", device, BUNDLE, "data")) / "tmp"

    def read(name):
        deadline = time.monotonic() + 42
        path = folder / ("nvcheck-" + name)
        while time.monotonic() < deadline:
            if (folder / "nvcheck-error").exists():
                raise RuntimeError("iPhone check failed before " + name)
            if path.exists():
                return path.read_text()
            time.sleep(0.075)
        raise RuntimeError("Timeout waiting for iPhone " + name)

    def write(name, value):
        temp = folder / "nvcheck-input"
        temp.write_text(value)
        temp.replace(folder / ("nvcheck-" + name))

    pid = launch(device, BUNDLE)
    check(read("ready") == "ok", "Renderer not ready")
    # Keep one-time codes and ephemeral public keys in private pipes and
    # the disposable app container. Never print raw records on failure.
    with subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, bufsize=0) as host:
        def receive(label):
            check(select.select([host.stdout], [], [], 38)[0], "Timeout waiting for host " + label)
            line = host.stdout.readline(3000).decode().strip()
            check(line.partition(" ")[0] == label, "Unexpected host event before " + label)
            return line.partition(" ")[2]

        try:
            write("code", receive("CODE"))
            check(fingerprint(read("host")) == fingerprint(receive("HOST")), "Mac key mismatch")
            write("review", "match")
            check(fingerprint(read("viewer")) == fingerprint(receive("DEVICE")), "Phone key mismatch")
            host.stdin.write(b"MATCH\n")
            receive("ARMED")
            receive("WAIT")
            check(read("paired") == "ok", "Incomplete enrollment")
            write("armed", "ok")
            for index in range(6):
                receive("VIEW")
                video, audio, route = read("view-" + str(index)).split()
                check(int(video) > 20 and int(audio) > 15 and route in ("LAN", "direct"), "Media or path failure")
                print(f"View Only {index + 1} · {route} · {int(video)} Metal completions · {int(audio)} Opus blocks",
                      flush=True)
                if index < 5:
                    launch(device, "com.apple.Preferences")
                    check(read("covered-" + str(index + 1)) == "ok", "Privacy shield or disconnect failed")
                    receive("END")
                    receive("WAIT")
                    check(launch(device, BUNDLE) == pid, "Phone process restarted")
            host.stdin.write(b"STOP\n")
            receive("END")
            receive("OFF")
            check(read("stopped") == "ok", "Stop was not terminal")
            host.stdin.close()
            check(host.wait(timeout=8) == 0 and launch(device, BUNDLE) == pid, "Unclean shutdown")
            print("Authenticated v3 session, five foreground returns and Stop passed")
        finally:
            if host.poll() is None:
                host.terminate()
                try:
                    host.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    host.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="iPhone 17e")
    parser.add_argument("--runtime", default="27.3")
    args = parser.parse_args()
    check(args.model.startswith("iPhone "), "Choose an iPhone")
    model = "com.apple.CoreSimulator.SimDeviceType." + args.model.replace(" ", "-")
    runtime = "com.apple.CoreSimulator.SimRuntime.iOS-" + args.runtime.replace(".", "-")
    os.umask(0o077)
    OUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT, prefix="peer-") as folder:
        app, host = build(Path(folder))
        device = sim("create", "Nearview Peer", model, runtime)
        try:
            sim("boot", device)
            sim("bootstatus", device, timeout=260)
            exercise(device, app, host)
        finally:
            subprocess.run(["xcrun", "simctl", "shutdown", device], capture_output=True, timeout=90)
            sim("delete", device, timeout=90)


if __name__ == "__main__":
    main()
