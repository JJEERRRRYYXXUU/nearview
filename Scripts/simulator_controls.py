#!/usr/bin/env python3
"""Native Dev Bar tap verification on a disposable Simulator, using mock input only."""

import argparse
from hashlib import sha256
from pathlib import Path
import subprocess
import tempfile
import time

from device_gestures import make_project
from simulator import OUT, check, sim


def build_cache(project, direct):
    """Do not reuse a compiled Clang module across different UniFFI builds."""
    name = "touch-build-v3" if direct else "touch-build"
    framework = project / ".build/apple/NearviewCoreFFI.xcframework/ios-arm64-simulator"
    if not framework.is_dir():
        return OUT / name
    digest = sha256()
    for artifact in (framework / "Headers/NearviewCoreFFI.h", framework / "libNearviewCoreFFI.a"):
        with artifact.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    return OUT / (name + "-" + digest.hexdigest()[:16])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="iPhone 17e")
    parser.add_argument("--runtime", default="27.3")
    parser.add_argument("--accessibility-type", action="store_true", help="Maximum Dynamic Type and contrast")
    parser.add_argument("--dark", action="store_true")
    parser.add_argument("--reduce-motion", action="store_true")
    parser.add_argument("--audit", action="store_true", help="Audit editor and controls, retain native captures")
    parser.add_argument("--p2p", action="store_true", help="Check the linked v3 pairing form")
    parser.add_argument("--tablet-home", action="store_true", help="Verify adaptive pairing and discovery on iPad")
    parser.add_argument("--tablet-session", action="store_true", help="Verify iPad Metal, hardware input and rotation")
    parser.add_argument("--precision", action="store_true", help="Exercise displays, pinch, tap and keyboard release")
    parser.add_argument("--metal-parity", action="store_true", help="Measure actual Retina drawables across control modes")
    parser.add_argument("--pan-probe", action="store_true", help="Check pan reversal and sample native display callbacks")
    parser.add_argument("--rapid", action="store_true", help="Stress the native keyboard across ten rapid reversals")
    parser.add_argument("--keyboard-cycles", action="store_true", help="Tap a system key and lock Command in each of ten presentations")
    parser.add_argument("--dock", action="store_true", help="Test real gesture, cursor pass-through and dock geometry")
    parser.add_argument("--trackpad", action="store_true", help="Test negotiated gestures, guide and Windows shortcuts")
    args = parser.parse_args()
    if sum([args.precision, args.p2p, args.metal_parity, args.pan_probe, args.rapid, args.keyboard_cycles,
            args.dock, args.tablet_home, args.tablet_session, args.trackpad]) > 1:
        parser.error("Choose one fixture at a time")
    OUT.mkdir(exist_ok=True, parents=True)
    model = "com.apple.CoreSimulator.SimDeviceType." + args.model.replace(" ", "-")
    check(model.rsplit(".", 1)[-1].startswith(("iPhone-", "iPad-")), "Choose an iPhone or iPad")
    if (args.tablet_home or args.tablet_session) and not args.model.startswith("iPad"):
        parser.error("Choose an iPad model for tablet checks")
    direct = args.p2p or args.tablet_home
    runtime = "com.apple.CoreSimulator.SimRuntime.iOS-" + args.runtime.replace(".", "-")
    with tempfile.TemporaryDirectory(dir=OUT, prefix="ui-") as tree:
        project = Path(tree)
        expectations = "mock" + ("-ax5" if args.accessibility_type else "") + ("-reduce" if args.reduce_motion else "")
        make_project(project, "", "local.nearview.touchchecks", expectations, simulator=True, direct=direct)
        device = sim("create", "Nearview Controls", model, runtime)
        try:
            sim("boot", device)
            sim("bootstatus", device, timeout=240)
            if args.accessibility_type:
                size = "accessibility-extra-extra-extra-large"
                sim("ui", device, "content_size", size)
                check(sim("ui", device, "content_size") == size, "AX5 unavailable")
                sim("ui", device, "increase_contrast", "enabled")
            sim("ui", device, "appearance", "dark" if args.dark else "light")
            folder = Path(tempfile.mkdtemp(dir=OUT, prefix="controls-"))
            print("Control results", folder, flush=True)
            log = folder / "touch-tests.log"
            test = "testEditorAccessibility" if args.audit or args.accessibility_type or args.reduce_motion else "testDevBar"
            if args.trackpad:
                test = "testNegotiatedTrackpad"
            elif args.tablet_home:
                test = "testTabletHome"
            elif args.tablet_session:
                test = "testTabletSession"
            elif args.p2p:
                test = "testDirectSetup"
            elif args.metal_parity:
                test = "testMetalParity"
            elif args.dock:
                test = "testDockProximity"
            elif args.keyboard_cycles:
                test = "testKeyboardCycles"
            elif args.rapid:
                test = "testRapidKeyboard"
            elif args.pan_probe:
                test = "testPanProbe"
            elif args.precision:
                test = "testPrecisionControls"
            command = [
                "xcodebuild", "-project", "Nearview.xcodeproj", "-scheme", "NearviewPhone",
                "-configuration", "Release", "-sdk", "iphonesimulator", "-destination",
                "platform=iOS Simulator,id=" + device, "-derivedDataPath", str(build_cache(project, direct)),
                "-disableAutomaticPackageResolution", "-parallel-testing-enabled", "NO",
                "-only-testing:NearviewGestures/CompanionControls/" + test,
                "-resultBundlePath", str(folder / "controls.xcresult"),
                "ONLY_ACTIVE_ARCH=YES", "ARCHS=arm64", "test",
            ]
            with log.open("w") as output, subprocess.Popen(
                command, cwd=project, stdout=output, stderr=subprocess.STDOUT
            ) as result:
                try:
                    if args.reduce_motion:
                        # XCTest can reset the simulator's preferences during runner
                        # startup. Set this one only once the test is ready to launch.
                        deadline = time.monotonic() + 300
                        while result.poll() is None and time.monotonic() < deadline:
                            if "Nearview motion check ready" in log.read_text():
                                sim("spawn", device, "defaults", "write", "com.apple.Accessibility",
                                    "ReduceMotionEnabled", "-bool", "true")
                                break
                            time.sleep(0.1)
                    result.wait(timeout=360)
                finally:
                    if result.poll() is None:
                        result.terminate()
            if (folder / "controls.xcresult").is_dir() and (test != "testDevBar" or result.returncode != 0):
                subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path",
                                str(folder / "controls.xcresult"), "--output-path", str(folder / "captures")],
                               check=True, timeout=60, stdout=subprocess.DEVNULL)
            check(result.returncode == 0 and test in log.read_text() and "Executed 1 test" in log.read_text(),
                  "Check touch-tests.log")
            print(test, "XCUITest passed on", args.model, "iOS", args.runtime)
        finally:
            subprocess.run(["xcrun", "simctl", "shutdown", device], check=False, capture_output=True, timeout=90)
            sim("delete", device, timeout=90)


if __name__ == "__main__":
    main()
