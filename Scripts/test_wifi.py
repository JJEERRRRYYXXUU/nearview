"""Offline invariants for the isolated two-clock physical capture."""

import ipaddress
import json
from pathlib import Path
import tempfile
from unittest import TestCase
from unittest.mock import patch

from analyze import parse_record
from device import private_ip, stage
from wifi import audit_report, longest, sessions, timing, verify

ROOT = Path(__file__).resolve().parents[1]
SAMPLE_REPORT = """# Nearview Session Report
- iOS 27 · H.264 · 1920 × 1080 · 60 fps
- Hardware decode confirmed · Metal · platform synchronization
- Elapsed ms 1500 · RTT median µs 3000
- Decoded 60 · GPU completed 57 · presented 56
- Mailbox replacements 1 · thermal state 0
- Invalid IDs 0 · order errors 0 · maximum patch error 1
- Cleared and disconnected · closed
"""


class WiFiTests(TestCase):
    def setUp(self):
        self.record = json.loads((ROOT / "Benchmarks/wifi.json").read_text())
        self.pool = self.record["h264"]["measured"]

    def test_offline_replay(self):
        verify(self.record)
        self.assertEqual(len(list(sessions(self.record))), 18)
        for codec in ("h264", "hevc"):
            cohort = self.record[codec]["measured"]
            self.assertEqual(cohort["total"]["n"] + cohort["misses"], 2048)
            self.assertEqual(cohort["phase"]["n"], cohort["total"]["n"])

    def test_independent_clock_origins_and_best_probe(self):
        # Host time is 1 s ahead. At its trace origin, the viewer is 30 ms into its own trace.
        host = {"origin": 2_030_000_000}
        phone = {
            "origin": 1_000_000_000,
            "clocks": [[99_999_999, 999_000_000, 30_000_000], [101_000_000, 1_000_000_000, 4_000_000]],
        }
        tx = [{"stage": "F5", "frame": 1, "ns": 66_000_000}, {"stage": "I3", "event": 1, "ns": 61_000_000}]
        rx = [{"stage": "I2", "event": 1, "ns": 88_000_000}, {"stage": "F7", "frame": 1, "ns": 100_000_000}]
        result = timing(host, phone, tx, rx)
        self.assertEqual(result["network"]["median"], 4)
        self.assertEqual(result["uplink"]["median"], 3)
        self.assertEqual(result["halfRTT"]["max"], 2)
        self.assertEqual(result["rtt"]["n"], 2)
        phone["clocks"].reverse()
        with self.assertRaises(ValueError):
            timing(host, phone, tx, rx)

    def test_source_gaps_and_incomplete_gpu_break_streaks(self):
        self.assertEqual(longest([1, 2, 3, 4, 6, 7, 8], {1, 2, 4, 6, 7, 8}), 3)
        self.assertEqual(longest([2, 3, 4, 5], {2, 4}), 1)
        for bad in ([1, 1], [3, 2], [0, 1]):
            with self.assertRaises(ValueError):
                longest(bad, {1, 2, 3})

    def test_personal_fields_rejected(self):
        for key in ("title", "pixels", "text", "keyCode", "host", "device", "pin"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                parse_record(json.dumps({"ns": 10, "stage": "displayInterval", "count": 8333, key: "sample"}))
            with self.subTest(key=key), self.assertRaises(ValueError):
                audit_report(SAMPLE_REPORT + "- " + key + " sample\n", "h264")
        audit_report(SAMPLE_REPORT, "h264")
        for bad in ("closed sample", "closed\n\n", "closed\u200b"):
            with self.assertRaises(ValueError):
                audit_report(SAMPLE_REPORT.replace("closed", bad), "h264")
        with self.assertRaises(ValueError):
            audit_report(SAMPLE_REPORT, "hevc")

    def test_reconcile_operational_report(self):
        phone = dict(
            clocks=[[1, 0, 3_000_800]],
            decoded=60,
            gpu=57,
            presented=56,
            mailboxDrops=1,
            thermal=0,
            patchMax=1,
            stop="closed",
        )
        audit_report(SAMPLE_REPORT, "h264", phone)
        with self.assertRaises(ValueError):
            audit_report(SAMPLE_REPORT.replace("presented 56", "presented 57"), "h264", phone)

    def test_strict_measured_cadence_and_acceleration(self):
        trial = self.pool["trials"][0]
        for key, value in (
            ("decoder", False),
            ("encoder", None),
            ("displayLink", None),
            ("orderErrors", 1),
            ("windowBytes", None),
            ("negativeEstimates", 1),
            ("patchMax", 17),
            ("other", 1),
        ):
            with self.subTest(key=key), patch.dict(trial, {key: value}), self.assertRaises(ValueError):
                verify(self.record)

    def test_missing_or_doubled_population(self):
        for field in ("network", "cadence", "total", "encode", "phase"):
            metric = self.pool[field]
            with (
                self.subTest(field=field),
                patch.dict(metric, n=metric["n"] + 1),
                self.assertRaises(ValueError),
            ):
                verify(self.record)
        with patch.dict(self.pool["budget"], p95=50), self.assertRaises(ValueError):
            verify(self.record)

    def test_short_endurance_bad_recovery_or_missing_touch(self):
        for name, key, bad in (
            ("endurance", "duration", 179.999),
            ("endurance", "maxQueue", 4),
            ("background", "covered", False),
            ("stop", "held", 1),
            ("stop", "failedReleases", 1),
            ("stop", "reconnected", False),
            ("gestures", "gestures", False),
        ):
            with (
                self.subTest(field=key),
                patch.dict(self.record[name], {key: bad}),
                self.assertRaises(ValueError),
            ):
                verify(self.record)

    def test_invalid_nested_telemetry_is_not_publishable(self):
        soak = self.record["endurance"]
        for target, field, bad in (
            (soak["transfer"], "address", "hidden"),
            (soak, "thermal", [4]),
            (soak["phoneMiB"], "note", "private"),
            (soak, "sentWithin25", soak["arrivalGaps"] + 1),
            (self.pool["cadence"], "p99", float("inf")),
            (self.pool["network"], "n", -1),
        ):
            with self.subTest(key=field), patch.dict(target, {field: bad}), self.assertRaises(ValueError):
                verify(self.record)

    def test_device_address_policy(self):
        for address in ("127.0.0.1", "169.254.1.1", "224.0.0.1", "192.0.2.1", "0.0.0.0", ".".join(map(str, (172, 32, 0, 1)))):
            self.assertFalse(private_ip(address))
        # Exercise the first and last usable host in each private network.
        for block in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"):
            network = ipaddress.ip_network(block)
            for host in (network[1], network[-2]):
                self.assertTrue(private_ip(str(host)))

    def test_device_probe_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            stage(directory, generate=False)
            app = Path("Apps/PhoneViewer/Application.swift")
            self.assertNotIn("DeviceProbe", (ROOT / app).read_text())
            self.assertIn("DeviceProbe", (directory / app).read_text())
            self.assertFalse(list(directory.rglob("*.local.xcconfig")))
            self.assertEqual(
                (directory / "Sources/ClientCore/Receiver.swift").read_bytes(),
                (ROOT / "Sources/ClientCore/Receiver.swift").read_bytes(),
            )
