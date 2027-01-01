#!/usr/bin/env python3
"""Build the iPhone app locally and verify a generated stream in the iOS Simulator."""

import argparse
import json
import math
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
EXTRA_STEPS = ("overlay", "dev-portrait", "macros", "dev-landscape")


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
        "-disableAutomaticPackageResolution",
        "ONLY_ACTIVE_ARCH=YES",
        "ARCHS=arm64",
    ]
    if fixture:
        args += ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO"]
        args += [f"PRODUCT_BUNDLE_IDENTIFIER={PROBE}", "INFOPLIST_KEY_CFBundleDisplayName=Nearview Checks"]
    else:
        # Let Xcode embed the simulated application identifier. Disabling
        # signing also denies the ordinary saved-peer lookup on a fresh phone.
        args += ["CODE_SIGNING_ALLOWED=YES", "CODE_SIGNING_REQUIRED=YES",
                 "CODE_SIGN_IDENTITY=-", "DEVELOPMENT_TEAM="]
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
        run("codesign", "--verify", "--strict", app)
        check(not (app / "embedded.mobileprovision").exists(), "Unexpected Simulator profile")
        validate_simulator_identity(run("xcrun", "otool", "-l", code), code.read_bytes(), bundle)
        for marker in [
            "TransientRecords",
            "SyntheticFrameSource",
            "SimulatorProbe",
            "MockInputInjector",
            "PhoneSource",
        ]:
            check(marker not in symbols, "Fixture leaked into production")
    return app


def validate_simulator_identity(header, executable, bundle):
    # The arm64 Simulator uses the executable's __TEXT section, separate from
    # the device signature. Debug keeps this on the main executable too.
    section = re.search(
        r"sectname __entitlements\s+segname __TEXT\s+addr \w+\s+size (\w+)\s+offset (\d+)", header
    )
    check(section is not None, "Missing Simulator Keychain identity")
    size, start = int(section[1], 0), int(section[2])
    check(0 < size <= len(executable) - start, "Invalid Simulator entitlement extent")
    fields = plistlib.loads(executable[start:start + size].rstrip(b"\0"))
    identifier = fields.get("application-identifier", "")
    check(identifier == bundle or identifier.endswith("." + bundle), "Wrong Simulator application identifier")


def validate_bundle(info, bundle):
    check(
        info["CFBundleIdentifier"] == bundle
        and info["CFBundleSupportedPlatforms"] == ["iPhoneSimulator"]
        and info["UIDeviceFamily"] == [1, 2]
        and info["MinimumOSVersion"] == "17.4",
        "Wrong universal Simulator build",
    )
    check(
        info["NSBonjourServices"] == ["_nearview._udp"]
        and info["NSLocalNetworkUsageDescription"].strip()
        and info.get("NSCameraUsageDescription", "").strip()
        and "NSMicrophoneUsageDescription" not in info
        and not info.get("UIBackgroundModes")
        and not info["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"]
        and info["CADisableMinimumFrameDurationOnPhone"] is True
        and info.get("UIRequiresFullScreen") is False
        and info.get("UIApplicationSupportsIndirectInputEvents") is True
        and set(info.get("UISupportedInterfaceOrientations~ipad", [])) == {
            "UIInterfaceOrientation" + side
            for side in ("Portrait", "PortraitUpsideDown", "LandscapeLeft", "LandscapeRight")
        },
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
                ignore=shutil.ignore_patterns(".*", "__pycache__", "*.local.xcconfig", "AndroidViewer"),
            )
        (root / "Scripts").mkdir()
        shutil.copyfile(ROOT / "Scripts/project.py", root / "Scripts/project.py")
        shutil.copyfile(ROOT / "Package.swift", root / "Package.swift")
        if (ROOT / ".build/apple/NearviewCoreFFI.xcframework").is_dir():
            shutil.copytree(ROOT / ".build/apple", root / ".build/apple")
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
    host.stdin.flush()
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
        *EXTRA_STEPS,
        *["ack-" + k for k in STEPS + EXTRA_STEPS],
    ]:
        (directory / ("nv-" + name)).unlink(missing_ok=True)
    pid = launch(device, PROBE, restart=True)
    args = [ROOT / ".build/native/nearview-lab", "phone-source", "--companion"]
    if hevc:
        args += ["--hevc"]
    evidence = {}
    with subprocess.Popen(args, cwd=folder, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as host:
        try:
            exchange(directory, host)
            def inspect(name):
                sample = json.loads(wait_for(directory, name).read_text())
                screenshot(device, folder, name)
                evidence[name] = sample
                (directory / ("nv-ack-" + name)).touch()

            inspect("overlay")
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
            host.stdin.write(b"exercise-mock\n")
            host.stdin.close()
            for name in EXTRA_STEPS[1:]:
                inspect(name)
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
            match = re.fullmatch(
                r"Encoded (\d+) frames with 1 refinement, (\d+) Opus packets and 0 held keys", host_result
            )
            check(match is not None, "Missing source readback")
            evidence["encoded"] = int(match[1])
            evidence["opus"] = int(match[2])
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


def safe_stream_values(value):
    """Saved streams contain only bounded numeric measurements and fixed status labels."""
    if isinstance(value, dict):
        return all(safe_stream_values(item) for item in value.values())
    if isinstance(value, list):
        return all(safe_stream_values(item) for item in value)
    if type(value) is bool:
        return True
    if type(value) in (float, int):
        return -(2**63) < value < 2**64 and math.isfinite(value)
    return value in ("H.264", "HEVC", "yes", "no", "unknown", "dark", "light")


def validate_companion(data):
    check(safe_stream_values(data), "Unexpected content in simulator evidence")
    check(set(data) == set(STEPS + EXTRA_STEPS) | {"background", "codec", "encoded", "opus", "resume"},
          "Unexpected companion fields")
    check(data["overlay"] == {"candidates": 3, "qr": True, "invalidRejected": True}, "Pairing review")
    portrait = data["dev-portrait"]
    check(set(portrait) == {
        "portrait", "ctrlHeld", "muted", "decodedOpus", "markers", "activeKbps", "idleKbps",
        "refinements", "repeatedVideo",
    }, "Unexpected portrait fields")
    end = data["resume"]
    check(
        all(type(v) is int and v >= 0 for v in
            (data["opus"], end["decodedOpus"], end["toneMarkers"], end["audioDrops"]))
        and data["opus"] >= end["decodedOpus"] >= end["toneMarkers"] >= portrait["markers"]
        and end["decodedOpus"] >= portrait["decodedOpus"],
        "Invalid final Opus counts",
    )
    check(
        all(portrait[k] is True for k in ("portrait", "ctrlHeld", "muted"))
        and 100 <= portrait["decodedOpus"] <= data["opus"] and portrait["markers"] >= 100,
        "Portrait dev keys and muted Opus",
    )
    check(
        portrait["refinements"] == 1 and portrait["repeatedVideo"] == portrait["idleKbps"] == 0
        and portrait["activeKbps"] > 0,
        "Static refinement and idle video",
    )
    check(data["macros"] == {"saved": True, "count": 5}, "Macro persistence")
    check(
        data["dev-landscape"] == dict(landscape=True, cmdHeld=True, macroRestored=True, viewOnlyBlocked=True),
        "Landscape dev keys",
    )


def validate_stream(data):
    if "opus" in data or any(k in data for k in EXTRA_STEPS):
        validate_companion(data)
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
        all(type(v) is int for v in startup.values())
        and 0 < startup["firstSubmittedID"] <= original["marker"]
        and 0 <= startup["maxSetupGapUS"] <= startup["setupWaitUS"] < 15_000_000
        and 0 < startup["maxMainGapUS"] < 15_000_000
        and 0 <= startup["firstDecodeToSubmitUS"] < 15_000_000
        and 0 <= startup["visibleToSubmitUS"] < 15_000_000,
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


def simulator_report(runs):
    """Render only allowlisted numeric observations from the v0.2 Simulator checks."""
    check(len(runs) == 2 and {r["device"] for r in runs} == {"iPhone-17e", "iPhone-18-Pro"}, "Missing phone")
    lines = [
        "| Simulator | Codec | Verified frames | GPU completions | Opus sent / decoded | Tone markers | Drops | Idle kb/s |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    first_draw = []
    for run in runs:
        check(
            set(run) == {"Xcode", "device", "runtime", "launch", "h264", "hevc"}
            and run["runtime"] == "com.apple.CoreSimulator.SimRuntime.iOS-27-3"
            and re.fullmatch(r"Xcode 27\.3\nBuild version [A-Z0-9a-z]{4,9}", run["Xcode"]),
            "Unexpected runtime or toolchain",
        )
        validate_verification(run)
        for name in ("h264", "hevc"):
            stream = run[name]
            check("opus" in stream, "Missing companion evidence")
            for step in STEPS:
                row = stream[step]
                check(
                    set(row) == {
                        "appearance", "decoded", "failures", "frame", "gpu", "hwDecode", "invalid", "marker",
                        "pan", "patches", "presented", "submitted", "verified", "window", "zoom",
                    }
                    and row["hwDecode"] in ("yes", "no", "unknown")
                    and row["appearance"] == ("light" if name == "h264" else "dark"),
                    "Unexpected viewport evidence",
                )
            end = stream["resume"]
            check(
                set(end) == {
                    "audioDrops", "cleared", "decoded", "decodedOpus", "failures", "gpu", "hwDecode", "invalid",
                    "matchedScreens", "presented", "startup", "submitted", "toneMarkers", "verified",
                }
                and set(end["startup"]) == {
                    "firstDecodeToSubmitUS", "firstSubmittedID", "maxMainGapUS", "maxSetupGapUS",
                    "setupWaitUS", "visibleToSubmitUS",
                },
                "Unexpected summary fields",
            )
            dev = stream["dev-portrait"]
            first_draw.append((end["startup"], run["device"].replace("-", " "), stream["codec"]))
            lines.append(
                f"| {run['device'].replace('-', ' ')} | {stream['codec']} | {end['verified']:,} | "
                f"{end['gpu']:,} | {stream['opus']:,} / {end['decodedOpus']:,} | {end['toneMarkers']:,} | "
                f"{end['audioDrops']} | {dev['idleKbps']} |"
            )
    first_ms = [stats["firstDecodeToSubmitUS"] / 1000 for stats, _, _ in first_draw]
    slowest, phone, codec = max(first_draw, key=lambda row: row[0]["maxMainGapUS"])
    return "\n\n".join([
        "### iOS 27.3 Simulator checks",
        "Both [native runs](Benchmarks/ios-simulator-v02.json) launched Debug and Release. A separate "
        "fixture used the phone interface with generated video and muted stereo tones over loopback. "
        "H.264 ran in light appearance and HEVC in dark.",
        "\n".join(lines),
        f"Time from first decode to first Metal submission was {min(first_ms):.2f}–{max(first_ms):.2f} ms. "
        f"During startup the longest gap between 8 ms main-actor checks was "
        f"{slowest['maxMainGapUS'] / 1000:.2f} ms ({phone}, {codec}). This check spans connection setup "
        "through first GPU completion and includes OS scheduling. It cannot measure steady-state frame pacing.",
        "Every stream verified one refinement, zero repeated idle frames, QR decoding and private address "
        "review, portrait and landscape developer controls, macro persistence, View Only, background cover "
        "and disconnect with zero held keys. GPU counts measure completed command buffers. Simulator "
        "cannot establish physical presentation times, hardware decode, network roaming or speaker latency. "
        "See [additional runs under load](DESIGN.md#additional-iphone-17e-checks-under-load) and "
        "[device checks](HUMAN_CHECKPOINTS.md#v02-device-pass).",
    ])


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
    sizes = parser.add_mutually_exclusive_group()
    sizes.add_argument(
        "--large-type", action="store_true", help="Use larger text and Increase Contrast on a fresh iPhone"
    )
    sizes.add_argument(
        "--accessibility-type", action="store_true", help="Use maximum text size and contrast on a fresh iPhone"
    )
    args = parser.parse_args()
    if args.device and (args.large_type or args.accessibility_type):
        parser.error("Large text testing always uses a disposable simulator")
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
        if args.large_type or args.accessibility_type:
            size = ("accessibility-" if args.accessibility_type else "") + "extra-extra-extra-large"
            sim("ui", device, "content_size", size)
            sim("ui", device, "increase_contrast", "enabled")
            check(sim("ui", device, "content_size") == size, "Text size did not change")
            check(sim("ui", device, "increase_contrast") == "enabled", "Contrast did not change")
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
