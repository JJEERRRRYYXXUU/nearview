"""Offline replay of the native Simulator run. Does not boot Xcode or read local captures."""

import json
from pathlib import Path
from unittest import TestCase
from unittest.mock import patch

from simulator import APP, PROBE, device_info, validate_bundle, validate_stream, validate_verification


class SimulatorTests(TestCase):
    def setUp(self):
        path = Path(__file__).resolve().parents[1] / "Benchmarks/ios-simulator.json"
        self.runs = json.loads(path.read_text())["runs"]
        self.run_record = self.runs[0]
        self.stream = self.run_record["h264"]

    def test_native_replay(self):
        self.assertEqual({r["device"] for r in self.runs}, {"iPhone-17e", "iPhone-18-Pro"})
        for result in self.runs:
            with self.subTest(device=result["device"]):
                validate_verification(result)
                self.assertEqual(result["runtime"], "com.apple.CoreSimulator.SimRuntime.iOS-27-3")
                self.assertEqual(result["h264"]["portrait"]["appearance"], "light")
                self.assertEqual(result["hevc"]["portrait"]["appearance"], "dark")

    def test_iphone_only(self):
        runtime = self.run_record["runtime"]
        item = {
            "udid": "device",
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17e",
            "isAvailable": True,
        }
        self.assertEqual(device_info({runtime: [item]}, "device"), (item, runtime))
        for replacement in ({"isAvailable": False}, {"udid": "elsewhere"}, {"deviceTypeIdentifier": "iPad"}):
            with patch.dict(item, replacement), self.assertRaises(RuntimeError):
                device_info({runtime: [item]}, "device")
        with self.assertRaises(RuntimeError):
            device_info({"com.apple.CoreSimulator.SimRuntime.tvOS-27-3": [item]}, "device")

    def test_production_metadata(self):
        plist = {
            "CFBundleIdentifier": APP,
            "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
            "UIDeviceFamily": [1],
            "MinimumOSVersion": "17.4",
            "NSBonjourServices": ["_nearview._udp"],
            "NSLocalNetworkUsageDescription": "Connect on Wi-Fi",
            "CADisableMinimumFrameDurationOnPhone": True,
            "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
            "UISupportedInterfaceOrientations": [
                "UIInterfaceOrientation" + name for name in ("Portrait", "LandscapeLeft", "LandscapeRight")
            ],
        }
        validate_bundle(plist, APP)
        for field, value in (
            ("CFBundleIdentifier", PROBE),
            ("CFBundleSupportedPlatforms", ["iPhoneOS"]),
            ("NSBonjourServices", []),
            ("NSLocalNetworkUsageDescription", " "),
            ("UIBackgroundModes", ["audio"]),
            ("UIApplicationSceneManifest", {"UIApplicationSupportsMultipleScenes": True}),
            ("UISupportedInterfaceOrientations", ["UIInterfaceOrientationPortrait"]),
        ):
            with (
                self.subTest(field=field),
                patch.dict(plist, {field: value}),
                self.assertRaises(RuntimeError),
            ):
                validate_bundle(plist, APP)

    def test_missing_build_or_repeated_codec(self):
        for change in ({"launch": ["Debug"]}, {"hevc": self.stream}):
            with patch.dict(self.run_record, change), self.assertRaises(RuntimeError):
                validate_verification(self.run_record)

    def test_rejects_stale_frames_and_unverified_gpu_work(self):
        for change in (
            {"marker": self.stream["portrait"]["marker"]},
            {"patches": 5},
            {"gpu": 0},
            {"gpu": self.stream["left"]["submitted"] + 1},
            {"submitted": self.stream["left"]["decoded"] + 1},
            {"invalid": 1},
            {"presented": 1},
        ):
            with (
                self.subTest(change=change),
                patch.dict(self.stream["left"], change),
                self.assertRaises(RuntimeError),
            ):
                validate_stream(self.stream)

    def test_rotation_and_focal_point(self):
        x, y, w, h = self.stream["zoomed"]["frame"]
        for step, change in (
            ("right", {"window": self.stream["portrait"]["window"]}),
            ("restored", {"frame": [0, 0, w, h]}),
            ("panned", {"patches": 2}),
            ("zoomed", {"zoom": 2}),
            ("zoomed", {"pan": self.stream["panned"]["pan"]}),
            ("zoomed", {"frame": [x + 8, y, w, h]}),
            ("zoomed", {"frame": [x, y + 12, w, h]}),
            ("zoomed", {"frame": [x, y, w, h * 2]}),
        ):
            with (
                self.subTest(step=step, change=change),
                patch.dict(self.stream[step], change),
                self.assertRaises(RuntimeError),
            ):
                validate_stream(self.stream)

    def test_invalid_startup_measurements(self):
        startup = self.stream["resume"]["startup"]
        for bad in (
            {"firstSubmittedID": 0},
            {"firstSubmittedID": self.stream["portrait"]["marker"] + 1},
            {"maxSetupGapUS": startup["setupWaitUS"] + 1},
            {"setupWaitUS": 1_000_000_000},
            {"firstDecodeToSubmitUS": -1},
            {"maxMainGapUS": 0},
        ):
            with self.subTest(bad=bad), patch.dict(startup, bad), self.assertRaises(RuntimeError):
                validate_stream(self.stream)

    def test_background_and_foreground(self):
        for key in ("covered", "disconnected"):
            with patch.dict(self.stream["background"], {key: False}), self.assertRaises(RuntimeError):
                validate_stream(self.stream)
        for change in (
            {"cleared": False},
            {"verified": 0},
            {"gpu": 0},
            {"matchedScreens": 3},
            {"presented": 1},
            {"failures": 1},
        ):
            with (
                self.subTest(change=change),
                patch.dict(self.stream["resume"], change),
                self.assertRaises(RuntimeError),
            ):
                validate_stream(self.stream)
