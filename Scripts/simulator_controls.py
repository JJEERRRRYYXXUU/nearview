#!/usr/bin/env python3
"""Native Dev Bar tap verification on a disposable Simulator, using mock input only."""

import argparse
from pathlib import Path
import subprocess
import tempfile

from device_gestures import make_project
from simulator import OUT, check, sim


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="iPhone 17e")
    parser.add_argument("--runtime", default="27.3")
    args = parser.parse_args()
    OUT.mkdir(exist_ok=True, parents=True)
    model = "com.apple.CoreSimulator.SimDeviceType." + args.model.replace(" ", "-")
    check(model.startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-"), "Choose an iPhone")
    runtime = "com.apple.CoreSimulator.SimRuntime.iOS-" + args.runtime.replace(".", "-")
    with tempfile.TemporaryDirectory(dir=OUT, prefix="ui-") as tree:
        project = Path(tree)
        make_project(project, "", "local.nearview.touchchecks", "mock", simulator=True)
        device = sim("create", "Nearview Controls", model, runtime)
        try:
            sim("boot", device)
            sim("bootstatus", device, timeout=240)
            log = OUT / "touch-tests.log"
            command = [
                "xcodebuild", "-project", "Nearview.xcodeproj", "-scheme", "NearviewPhone",
                "-configuration", "Release", "-sdk", "iphonesimulator", "-destination",
                "platform=iOS Simulator,id=" + device, "-derivedDataPath", str(OUT / "touch-build"),
                "-disableAutomaticPackageResolution", "-parallel-testing-enabled", "NO",
                "ONLY_ACTIVE_ARCH=YES", "ARCHS=arm64", "test",
            ]
            with log.open("w") as output:
                result = subprocess.run(
                    command, cwd=project, stdout=output, stderr=subprocess.STDOUT, timeout=360
                )
            check(result.returncode == 0 and "testDevBar" in log.read_text(), "Check touch-tests.log")
            print("Dev Bar XCUITest passed on", args.model, "iOS", args.runtime)
        finally:
            subprocess.run(["xcrun", "simctl", "shutdown", device], check=False, capture_output=True, timeout=90)
            sim("delete", device, timeout=90)


if __name__ == "__main__":
    main()
