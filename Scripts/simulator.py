#!/usr/bin/env python3
"""Build the unsigned iPhone app and verify a generated stream in the iOS Simulator."""

import argparse
import json
from pathlib import Path
import os
import plistlib
import re
import selectors
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / ".build" / "ios-pass"
APP = "com.example.nearview.ios"
PROBE = "local.nearview.simulatorchecks"
STEPS = ("portrait", "panned", "zoomed", "left", "right", "restored")


def check(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def run(*args, cwd=ROOT, timeout=60):
    return subprocess.check_output(args, cwd=cwd, text=True, timeout=timeout).strip()


def sim(*args, timeout=60):
    return run("xcrun", "simctl", *args, timeout=timeout)


def build(cwd, fixture=False, configuration="Debug"):
    kind = "probe" if fixture else "production"
    bundle = PROBE if fixture else APP
    path = OUT / kind
    log = OUT / f"{kind}-{configuration}.log"
    args = [
        "xcodebuild",
        "-project",
        "Nearview.xcodeproj",
        "-scheme",
        "NearviewPhone",
        "-sdk",
        "iphonesimulator",
        "-configuration",
        configuration,
        "-destination",
        "generic/platform=iOS Simulator",
        "-derivedDataPath",
        str(path),
        "CODE_SIGNING_ALLOWED=NO",
        "CODE_SIGNING_REQUIRED=NO",
        "-disableAutomaticPackageResolution",
        "ONLY_ACTIVE_ARCH=YES",
        "ARCHS=arm64",
    ]
    if fixture:
        args += [f"PRODUCT_BUNDLE_IDENTIFIER={PROBE}", "INFOPLIST_KEY_CFBundleDisplayName=Nearview Checks"]
    print("Building", kind, configuration, flush=True)
    with log.open("w") as output:
        result = subprocess.run(
            [*args, "build"], cwd=cwd, stdout=output, stderr=subprocess.STDOUT, timeout=300
        )
    check(result.returncode == 0, f"Build failed. See {log}")
    app = path / "Build" / "Products" / f"{configuration}-iphonesimulator" / "NearviewPhone.app"
    info = plistlib.loads((app / "Info.plist").read_bytes())
    validate_bundle(info, bundle)
    code = app / "NearviewPhone"
    dylib = code.with_suffix(".debug.dylib")
    binary = dylib if dylib.is_file() else code
    check(
        "IOSSIMULATOR" in run("xcrun", "vtool", "-show-build", binary), "Expected native simulator executable"
    )
    symbols = run("nm", binary)
    check(
        ("SimulatorProbeApp" in symbols) == fixture, "Wrong entry point or test harness in the production app"
    )
    if not fixture:
        for marker in [
            "TransientRecords",
            "SyntheticFrameSource",
            "SimulatorProbe",
            "MockInputInjector",
            "PhoneSource",
        ]:
            check(marker not in symbols, "Fixture leaked into production")
    return app


def validate_bundle(info, bundle):
    check(
        info["CFBundleIdentifier"] == bundle
        and info["CFBundleSupportedPlatforms"] == ["iPhoneSimulator"]
        and info["UIDeviceFamily"] == [1]
        and info["MinimumOSVersion"] == "17.4",
        "Wrong iPhone Simulator build",
    )
    check(
        info["NSBonjourServices"] == ["_nearview._udp"]
        and info["NSLocalNetworkUsageDescription"].strip()
        and not info.get("UIBackgroundModes")
        and not info["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"]
        and info["CADisableMinimumFrameDurationOnPhone"] is True,
        "Bad local network or lifecycle metadata",
    )
    check(
        set(info["UISupportedInterfaceOrientations"])
        == {"UIInterfaceOrientation" + s for s in ("Portrait", "LandscapeLeft", "LandscapeRight")},
        "Missing phone orientation",
    )


def fixture_build():
    # The production project and app files never acquire test hooks. Build an
    # isolated project sharing the real phone views, SDK settings and packages.
    with tempfile.TemporaryDirectory(dir=OUT, prefix="probe-source-") as temp:
        root = Path(temp)
        for directory in ("Apps", "Sources", "Tests"):
            shutil.copytree(
                ROOT / directory,
                root / directory,
                ignore=shutil.ignore_patterns(".*", "__pycache__", "*.local.xcconfig"),
            )
        (root / "Scripts").mkdir()
        shutil.copyfile(ROOT / "Scripts/project.py", root / "Scripts/project.py")
        shutil.copyfile(ROOT / "Package.swift", root / "Package.swift")
        phone = root / "Apps/PhoneViewer"
        shutil.copyfile(ROOT / "Tests/Fixtures/Simulator/Application.swift", phone / "Application.swift")
        for name in ("Synthetic.swift", "Fidelity.swift", "TransientEnrollment.swift"):
            shutil.copyfile(ROOT / "Sources/Verification" / name, phone / name)
        run(sys.executable, "-B", "Scripts/project.py", cwd=root)
        return build(root, fixture=True)


def launch(device, bundle, restart=False):
    options = ["--terminate-running-process"] if restart else []
    answer = sim("launch", *options, device, bundle)
    prefix, pid = answer.rsplit(": ", 1)
    check(prefix == bundle and pid.isdigit(), f"Failed to launch {bundle}")
    return int(pid)


def wait_for(directory, name, timeout=27):
    until = time.monotonic() + timeout
    path = directory / ("nv-" + name)
    failed = directory / "nv-failed"
    while time.monotonic() < until:
        if failed.exists():
            raise RuntimeError("Simulator probe failure " + failed.read_text())
        if path.exists():
            return path
        time.sleep(0.06)
    raise RuntimeError(f"Timed out waiting for {name}")


def screenshot(device, folder, name):
    path = folder / (name + ".png")
    subprocess.run(
        ["xcrun", "simctl", "io", device, "screenshot", str(path)],
        capture_output=True,
        check=True,
        timeout=20,
    )
    return path


def exchange(directory, host):
    # Both ends hold keys only in memory. Never print the two short-lived
    # certificate fingerprints or pass them in command lines / the environment.
    token = wait_for(directory, "viewer")
    pin = token.read_bytes()
    token.unlink()
    check(re.fullmatch(b"[0-9A-F]{32}", pin), "Bad viewer certificate label")
    host.stdin.write(pin + b"\n")
    host.stdin.close()
    with selectors.DefaultSelector() as sel:
        sel.register(host.stdout, selectors.EVENT_READ)
        check(sel.select(timeout=14), "Synthetic host failed to start")
    offer = host.stdout.readline().strip()
    check(re.fullmatch(b"[0-9]{1,5} [0-9A-F]{32}", offer), "No synthetic host on loopback")
    ready = directory / "nv-offer"
    ready.write_bytes(offer)
    ready.replace(directory / "nv-host")


def stream(device, app, folder, hevc=False):
    folder.mkdir(parents=True, exist_ok=False)
    sim("install", device, str(app))
    container = Path(sim("get_app_container", device, PROBE, "data"))
    directory = container / "tmp"
    check(directory.is_dir() and directory.is_absolute(), "Missing Simulator temporary directory")
    for name in [
        "viewer",
        "host",
        "offer",
        "ready",
        "failed",
        "background",
        "passed",
        *STEPS,
        *["ack-" + k for k in STEPS],
    ]:
        (directory / ("nv-" + name)).unlink(missing_ok=True)
    pid = launch(device, PROBE, restart=True)
    args = [ROOT / ".build/native/nearview-lab", "phone-source"]
    if hevc:
        args += ["--hevc"]
    evidence = {}
    with subprocess.Popen(args, cwd=folder, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as host:
        try:
            exchange(directory, host)
            for name in STEPS:
                state = wait_for(directory, name)
                sample = json.loads(state.read_text())
                image = screenshot(device, folder, name)
                marker, patches = map(int, run(OUT / "read-screen", image, state).split())
                sample.update(marker=marker, patches=patches)
                evidence[name] = sample
                print(
                    f"{name} | {sample['submitted']} Metal submissions | {patches} color patches | visible ID {marker or 'cropped'}",
                    flush=True,
                )
                ack = directory / "nv-answer"
                ack.write_text(str(marker))
                ack.replace(directory / ("nv-ack-" + name))
            wait_for(directory, "ready")
            launch(device, "com.apple.Preferences")
            background = json.loads(wait_for(directory, "background").read_text())
            check(background == {"covered": True, "disconnected": True}, "App UI was not covered")
            check(host.wait(timeout=12) == 0, "Host did not shut down cleanly")
            host_result = host.stdout.read().decode().strip()
            print(host_result, flush=True)
            check(launch(device, PROBE) == pid, "Probe restarted while in the background")
            evidence["resume"] = json.loads(wait_for(directory, "passed").read_text())
            screenshot(device, folder, "resume")
            check(launch(device, PROBE) == pid, "Probe crashed after resume")
            evidence["background"] = background
            match = re.fullmatch(r"Encoded (\d+) frames without granting input", host_result)
            check(match is not None, "Missing source readback")
            evidence["encoded"] = int(match[1])
            evidence["codec"] = "HEVC" if hevc else "H.264"
            validate_stream(evidence)
            (folder / "results.json").write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
            print("Foreground, rotated stream and background checks passed", evidence["resume"], flush=True)
            return evidence
        finally:
            if host.poll() is None:
                host.terminate()
                host.wait(timeout=6)
            for name in ("viewer", "offer", "host"):
                (directory / ("nv-" + name)).unlink(missing_ok=True)
            subprocess.run(["xcrun", "simctl", "terminate", device, PROBE], check=False, timeout=20)


def validate_stream(data):
    last_id = 0
    last_submitted = 0
    original = data["portrait"]
    for name in STEPS:
        row = data[name]
        w, h = row["window"]
        x, y, width, height = row["frame"]
        landscape = name in ("left", "right")
        check(
            (w > h if landscape else w < h) and min(w, h, width, height) > 0,
            "Unexpected orientation",
        )
        check(
            row["appearance"] in ("light", "dark") and row["appearance"] == original["appearance"],
            "Unexpected appearance",
        )
        check(abs(width / height - 16 / 9) < 0.012, "Distorted stream aspect")
        zoom = {"panned": 2, "zoomed": 3}.get(name, 1)
        check(row["zoom"] == zoom, "Unexpected magnification")
        check(
            row["invalid"] == row["failures"] == row["presented"] == 0
            and last_submitted < row["gpu"] <= row["submitted"] <= row["decoded"]
            and 120 <= row["verified"] <= row["decoded"],
            "Stream stopped, has invalid frames or claims presentation timestamps",
        )
        last_submitted = row["submitted"]
        if zoom == 1:
            check(row["patches"] == 6 and row["marker"] > last_id, "Stale screen or missing patches")
            last_id = row["marker"]
            check(abs(x + width / 2 - w / 2) < 1 and row["pan"] == [0, 0], "Aspect fit did not recenter")
        else:
            check(
                row["marker"] == 0 and row["patches"] == (3 if zoom == 2 else 2),
                "Expected partially cropped color bar",
            )
            check(
                abs(width - zoom * original["frame"][2]) < 1
                and abs(height - zoom * original["frame"][3]) < 1,
                "Incorrect live zoom size",
            )
            check(
                row["pan"][0] > 0
                and row["pan"][1] == 0
                and abs((y + height / 2) - (original["frame"][1] + original["frame"][3] / 2)) < 1
                and abs((x + width / 2 - w / 2) - row["pan"][0]) < 1
                and abs((w / 2 - x) / width - 0.4375) < 0.002,
                "Zoom changed the focal point",
            )
    end = data["resume"]
    startup = end["startup"]
    check(
        0 < startup["firstSubmittedID"] <= original["marker"]
        and 0 <= startup["maxSetupGapUS"] <= startup["setupWaitUS"] < 15_000_000
        and 0 < startup["maxMainGapUS"] < 15_000_000
        and min(startup["firstDecodeToSubmitUS"], startup["visibleToSubmitUS"]) >= 0,
        "Invalid first-frame observations",
    )
    check(data["background"] == {"covered": True, "disconnected": True}, "No verified background veil")
    check(
        data["encoded"] >= end["decoded"] == end["verified"] >= end["submitted"] >= end["gpu"] >= 120
        and end["submitted"] >= last_submitted
        and end["invalid"] == end["failures"] == end["presented"] == 0
        and end["matchedScreens"] == 4
        and end["cleared"] is True
        and end["hwDecode"] in ("yes", "no", "unknown"),
        "Phone pipeline totals",
    )
    check(data["restored"]["frame"] == original["frame"], "Failed to return to portrait")


def validate_verification(results):
    check(results["launch"] == ["Debug", "Release"], "Missing production launch")
    check(
        results["device"].startswith("iPhone-")
        and results["runtime"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-"),
        "Expected an iPhone",
    )
    for name, codec in [("h264", "H.264"), ("hevc", "HEVC")]:
        check(results[name]["codec"] == codec, "Wrong codec")
        validate_stream(results[name])


def build_reader():
    run(
        "xcrun",
        "swiftc",
        "-parse-as-library",
        "Tests/Fixtures/Simulator/ReadScreen.swift",
        "-module-cache-path",
        OUT / "SwiftCache",
        "-o",
        OUT / "read-screen",
        timeout=120,
    )


def device_info(devices, udid):
    for runtime, items in devices.items():
        for item in items:
            if item["udid"] == udid:
                check(
                    item["isAvailable"]
                    and ".iOS-" in runtime
                    and item["deviceTypeIdentifier"].startswith(
                        "com.apple.CoreSimulator.SimDeviceType.iPhone-"
                    ),
                    "Choose an available iPhone Simulator",
                )
                return item, runtime
    raise RuntimeError("iPhone Simulator not found. Check xcrun simctl list devices available")


def verify_launch(device, app):
    sim("install", device, app)
    pid = launch(device, APP, restart=True)
    time.sleep(4)
    os.kill(pid, 0)
    check(launch(device, APP) == pid, "Production app did not stay alive")
    print("Production app launched and reactivated in one process", flush=True)
    return pid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--device", help="Use this iPhone Simulator UDID. Default creates and removes a private simulator."
    )
    parser.add_argument("--runtime", default="27.3", help="Installed iOS version for a fresh simulator")
    parser.add_argument("--model", default="iPhone 18 Pro", help="Device type for a fresh simulator")
    parser.add_argument(
        "--build-only", action="store_true", help="Compile both apps without touching a simulator"
    )
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    app = build(ROOT)
    release = build(ROOT, configuration="Release")
    probe = fixture_build()
    build_reader()
    subprocess.run(
        [sys.executable, "-B", "Scripts/build-local.py", "NearviewLab"], cwd=ROOT, check=True, timeout=240
    )
    if args.build_only:
        return
    fresh = not args.device
    if fresh:
        options = json.loads(sim("list", "runtimes", "--json"))["runtimes"]
        runtime = next(
            (
                r["identifier"]
                for r in options
                if r["isAvailable"]
                and r["version"] == args.runtime
                and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
            ),
            None,
        )
        check(runtime, "Install the requested Xcode iOS runtime first")
        model = "com.apple.CoreSimulator.SimDeviceType." + args.model.replace(" ", "-")
        check(model.startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-"), "Choose an iPhone")
        device = sim("create", "Nearview Verification", model, runtime)
    else:
        device = args.device
    booted_here = False
    installed = False
    try:
        devices = json.loads(sim("list", "devices", "available", "--json"))["devices"]
        item, runtime = device_info(devices, device)
        print("Simulator", item["name"], runtime, flush=True)
        if item["state"] == "Shutdown":
            sim("boot", device)
            booted_here = True
        sim("bootstatus", device, timeout=240)
        folder = Path(tempfile.mkdtemp(prefix="native-", dir=OUT))
        print("Local results", folder, flush=True)
        results = {
            "device": item["deviceTypeIdentifier"].split(".")[-1],
            "runtime": runtime,
            "Xcode": run("xcodebuild", "-version"),
            "launch": [],
        }
        # Exercise the cold shader path before a production launch can warm it.
        for hevc, codec in [(False, "h264"), (True, "hevc")]:
            print("Verifying", codec, flush=True)
            if fresh:
                appearance = "dark" if hevc else "light"
                sim("ui", device, "appearance", appearance)
            installed = True
            results[codec] = stream(device, probe, folder / codec, hevc)
            if fresh:
                check(
                    results[codec]["portrait"]["appearance"] == appearance, "Phone appearance did not change"
                )
        for name, product in [("debug", app), ("release", release)]:
            if fresh:
                sim("ui", device, "appearance", "light" if name == "debug" else "dark")
            verify_launch(device, product)
            # No screenshots of an owner’s existing production container.
            if fresh:
                screenshot(device, folder, name)
            sim("terminate", device, APP)
            results["launch"].append(name.capitalize())
        validate_verification(results)
        (folder / "verification.json").write_text(json.dumps(results, indent=2, sort_keys=True) + "\n")
        print("Native Simulator checks passed")
    finally:
        if installed and not fresh:
            subprocess.run(["xcrun", "simctl", "uninstall", device, PROBE], timeout=40, check=False)
        if booted_here:
            subprocess.run(["xcrun", "simctl", "shutdown", device], timeout=90, check=False)
        if fresh:
            sim("delete", device)


if __name__ == "__main__":
    main()
