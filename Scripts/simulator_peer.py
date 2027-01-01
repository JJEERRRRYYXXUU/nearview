#!/usr/bin/env python3
"""Run an isolated iPhone or iPad Simulator against an attended synthetic v3 host."""

from contextlib import contextmanager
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
from device_gestures import make_project
from simulator import OUT, ROOT, check, launch, sim

BUNDLE = "local.nearview.iosdirect"


def build(work, root=ROOT, *, view_only=False, tablet=False):
    apple = root / ".build/apple"
    native = apple / "NearviewCoreFFI.xcframework/macos-arm64"
    check((native / "libNearviewCoreFFI.a").is_file(), "Run bash Scripts/build-apple-core.sh first")
    source = work / "source"
    source.mkdir()
    fixture = root / "Tests/Fixtures/PeerSession"
    if tablet:
        make_project(source, "", BUNDLE, "peer-tablet", simulator=True, direct=True)
        shutil.copyfile(fixture / "Phone.swift", source / "Apps/PhoneViewer/Application.swift")
        app = source
    else:
        stage(source, generate=False, root=root)
        shutil.copytree(apple, source / ".build/apple")
        shutil.copyfile(fixture / "Phone.swift", source / "Apps/PhoneViewer/Application.swift")
        subprocess.run([sys.executable, "-B", "Scripts/project.py"], cwd=source, check=True)
        log = OUT / "peer-build.log"
        with log.open("w") as output:
            result = subprocess.run([
                "xcodebuild", "-project", "Nearview.xcodeproj", "-scheme", "NearviewPhone",
                "-sdk", "iphonesimulator", "-configuration", "Release", "-destination",
                "generic/platform=iOS Simulator", "-derivedDataPath", str(work / "derived"),
                "-disableAutomaticPackageResolution", "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES",
                *(["SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NEARVIEW_VIEW_ONLY_TEST"] if view_only else []),
                "ENABLE_TESTABILITY=YES", "CODE_SIGNING_ALLOWED=NO", "PRODUCT_BUNDLE_IDENTIFIER=" + BUNDLE,
                "INFOPLIST_KEY_CFBundleDisplayName=Nearview Checks", "build",
            ], cwd=source, stdout=output, stderr=subprocess.STDOUT, timeout=420)
        check(result.returncode == 0, "See .build/ios-pass/peer-build.log")
        app = work / "derived/Build/Products/Release-iphonesimulator/NearviewPhone.app"
        check(plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"] == BUNDLE,
              "Expected an isolated simulator fixture")
    subprocess.run([sys.executable, "-B", "Scripts/build-local.py", "NearviewHost", "--fixtures"],
                   cwd=root, check=True, timeout=300)
    host = work / "host"
    modules = root / ".build/fixtures"
    names = ("SharedProtocol", "MediaCore", "TransportCore", "InputCore", "HostCore", "NativePeer", "NearviewCore")
    subprocess.run([
        "swiftc", "-swift-version", "5", "-target", "arm64-apple-macosx14.0", "-parse-as-library", "-O",
        "-whole-module-optimization", "-module-cache-path", ".build/MacCache", "-I", modules,
        "-Xcc", "-fmodule-map-file=" + str(native / "Headers/module.modulemap"), fixture / "Host.swift",
        "Sources/Verification/Synthetic.swift", "Sources/Verification/ToneSource.swift",
        *(["Tests/Fixtures/CorePeer/GeneratedDisplays.swift"] if root == ROOT else []),
        *(modules / (name + ".o") for name in names), native / "libNearviewCoreFFI.a",
        "-framework", "Network", "-framework", "Security", "-framework", "SystemConfiguration", "-lresolv",
        "-o", host,
    ], cwd=root, check=True, timeout=180)
    return app, host


def fingerprint(value):
    normalized = "".join(value.split()).lower()
    check(re.fullmatch("[0-9a-f]{32}", normalized), "Invalid test fingerprint")
    return normalized


@contextmanager
def tablet_driver(device, project, enabled):
    """A windowed iPad follows device rotation. Drive it from XCTest, with
    the real viewer, transport and decoder running throughout the resize."""
    if not enabled:
        yield
        return
    log = OUT / "peer-tablet.log"
    command = [
        "xcodebuild", "-project", "Nearview.xcodeproj", "-scheme", "NearviewPhone",
        "-configuration", "Release", "-sdk", "iphonesimulator", "-destination",
        "platform=iOS Simulator,id=" + device, "-derivedDataPath", str(project.parent / "ui"),
        "-disableAutomaticPackageResolution", "-parallel-testing-enabled", "NO",
        "-only-testing:NearviewGestures/CompanionControls/testTabletPeer",
        "ONLY_ACTIVE_ARCH=YES", "ARCHS=arm64", "ENABLE_TESTABILITY=YES", "test",
    ]
    with log.open("w") as output, subprocess.Popen(
        command, cwd=project, stdout=output, stderr=subprocess.STDOUT
    ) as runner:
        try:
            deadline = time.monotonic() + 420
            while "Tablet peer launched" not in log.read_text():
                check(runner.poll() is None and time.monotonic() < deadline, "See peer-tablet.log")
                time.sleep(0.25)
            yield
            check(runner.wait(timeout=90) == 0 and "Executed 1 test" in log.read_text(), "See peer-tablet.log")
        finally:
            if runner.poll() is None:
                runner.terminate()


def exercise(device, app, binary, *, switches=True, tablet=False):
    if not tablet:
        sim("install", device, app)
    folder = Path(sim("get_app_container", device, BUNDLE, "data")) / "tmp"

    def check_stage():
        error = folder / "nvcheck-error"
        if not error.exists():
            return
        # The simulator container also holds ephemeral enrollment records.
        # Report only known fixture phases. Never echo arbitrary file contents.
        stage = error.read_text()[:64].split("-", 1)[0]
        allowed = {"start", "renderer", "code", "review", "pair", "armed", "connect", "media", "grant",
                   "portrait", "landscape", "resize", "post", "displays", "display", "picture", "quality", "trackpad", "native",
                   "background", "final"}
        raise RuntimeError("Viewer check failed at " + (stage if stage in allowed else "unknown stage"))

    def read(name):
        deadline = time.monotonic() + 42
        path = folder / ("nvcheck-" + name)
        while time.monotonic() < deadline:
            check_stage()
            if path.exists():
                return path.read_text()
            time.sleep(0.075)
        raise RuntimeError("Timeout waiting for viewer " + name)

    def write(name, value):
        temp = folder / "nvcheck-input"
        temp.write_text(value)
        temp.replace(folder / ("nvcheck-" + name))

    pid = None if tablet else launch(device, BUNDLE)
    check(read("ready") == "ok", "Renderer not ready")
    # Keep one-time codes and ephemeral public keys in private pipes and
    # the disposable app container. Never print raw records on failure.
    with subprocess.Popen([binary] + (["--test-grant"] if switches else []), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, bufsize=0) as host:
        def receive(label):
            deadline = time.monotonic() + (58 if tablet else 42)
            while not select.select([host.stdout], [], [], 0.2)[0]:
                check_stage()
                check(time.monotonic() < deadline, "Timeout waiting for host " + label)
            line = host.stdout.readline(3000).decode().strip()
            event, _, payload = line.partition(" ")
            if event != label:
                check_stage()
                # Only expose known status words, never pipe contents.
                status = event if event in {"WAIT", "VIEW", "END", "STOPPED", "FAIL", "HELD", "FAILED-LEDGER", "OFF"} else "unknown"
                raise RuntimeError(f"Unexpected host event {status} before {label}")
            return payload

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
                if switches:
                    if index == 0:
                        check(read("view-only") == "ok", "New share must start in View Only")
                        host.stdin.write(b"APPROVE\n")
                    receive("HELD")
                video, audio, route = read("view-" + str(index)).split()
                check(int(video) > 20 and int(audio) > 15 and route in ("LAN", "direct"), "Media or path failure")
                role = "Interactive" if switches else "View Only"
                print(f"{role} {index + 1} · {route} · {int(video)} Metal completions · {int(audio)} Opus blocks",
                      flush=True)
                if index < 5:
                    if not tablet:
                        launch(device, "com.apple.Preferences")
                    check(read("covered-" + str(index + 1)) == "ok", "Privacy shield or disconnect failed")
                    receive("END")
                    receive("WAIT")
                    if not tablet:
                        check(launch(device, BUNDLE) == pid, "Phone process restarted")
            host.stdin.write(b"STOP\n")
            receive("END")
            receive("OFF")
            check(read("stopped") == "ok", "Stop was not terminal")
            host.stdin.close()
            check(host.wait(timeout=8) == 0 and (tablet or launch(device, BUNDLE) == pid), "Unclean shutdown")
            if tablet:
                check(read("resized") == "ok", "Window resize interrupted the active session")
                print("iPad window resize retained receiver, Metal, audio and input grant")
            actions = ("four live rotations, four display switches, six quality changes, one approval "
                       "and six clean gesture, keyboard and pointer ledgers") if switches else "single-source compatibility"
            print(f"Authenticated peer session, {actions}, five foreground returns and Stop passed")
        finally:
            if host.poll() is None:
                host.terminate()
                try:
                    host.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    host.kill()


def previous_release(folder):
    # Only read the pinned tag from local Git. Build that revision's own
    # bridge and Swift modules without reusing or replacing candidate outputs.
    tag = subprocess.check_output(["git", "rev-parse", "--verify", "v0.3.0^{commit}"], cwd=ROOT).strip()
    check(tag == b"92010df144bfb4cc23f91e3ea5fb2cc507b36e40", "Unexpected v0.3.0 tag")
    old = folder / "v03"
    old.mkdir()
    source = subprocess.check_output([
        "git", "archive", tag, "Apps/Host", "Apps/MacViewer", "Apps/PhoneViewer", "Package.swift",
        "Sources", "Tests", "Scripts", "Core",
    ], cwd=ROOT)
    subprocess.run(["tar", "-xf", "-", "-C", old], input=source, check=True)
    env = os.environ.copy()
    tools = ROOT / ".build/toolchains"
    if (tools / "cargo/bin/rustup").is_file():
        env.update(CARGO_HOME=str(tools / "cargo"), RUSTUP_HOME=str(tools / "rustup"),
                   PATH=str(tools / "cargo/bin") + os.pathsep + env["PATH"])
    env.update(CARGO_TARGET_DIR=str(old / ".build/rust"), CARGO_NET_OFFLINE="true")
    subprocess.run(["bash", "Scripts/build-apple-core.sh"], cwd=old, env=env, check=True)
    return old


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="iPhone 17e")
    parser.add_argument("--runtime", default="27.3")
    parser.add_argument("--v03", action="store_true",
                        help="Cross-test the pinned v0.3.0 release and working tree in both directions")
    args = parser.parse_args()
    check(args.model.startswith(("iPhone ", "iPhone-", "iPad ", "iPad-")), "Choose an iPhone or iPad")
    check(not args.v03 or args.model.startswith("iPhone"), "Use an iPhone for the historical viewer")
    tablet = args.model.startswith("iPad")
    model = "com.apple.CoreSimulator.SimDeviceType." + args.model.replace(" ", "-")
    runtime = "com.apple.CoreSimulator.SimRuntime.iOS-" + args.runtime.replace(".", "-")
    os.umask(0o077)
    OUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT, prefix="peer-") as folder:
        work = Path(folder)
        if args.v03:
            previous = previous_release(work)
            old_app, old_host = build(previous, root=previous)
            # Each viewer asserts its own terminal message and cleanup state.
            # The old host offers a single display with no interactive grant.
            app, host = build(work, view_only=True)
            runs = [("v0.3.0 host to current viewer", app, old_host), ("Current host to v0.3.0 viewer", old_app, host)]
        else:
            app, host = build(work, tablet=tablet)
            runs = [("Current host and viewer", app, host)]
        for label, viewer, server in runs:
            print(label, flush=True)
            device = sim("create", "Nearview Peer", model, runtime)
            try:
                sim("boot", device)
                sim("bootstatus", device, timeout=260)
                with tablet_driver(device, viewer, tablet):
                    exercise(device, viewer, server, switches=not args.v03, tablet=tablet)
            finally:
                subprocess.run(["xcrun", "simctl", "shutdown", device], capture_output=True, timeout=90)
                sim("delete", device, timeout=90)


if __name__ == "__main__":
    main()
