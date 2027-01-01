import copy
import json
import os
from pathlib import Path
import plistlib
import struct
import unittest

from altstore import (BUNDLE, PLIST, SOURCE_FILE, encode, generate, permissions, read_ipa,
                      release_permissions, unsigned_executable, validate)


class AltStoreTests(unittest.TestCase):
    def setUp(self):
        self.source = json.loads(SOURCE_FILE.read_text())
        self.app = self.source["apps"][0]
        self.latest = self.app["versions"][0]
        self.current = plistlib.loads(PLIST.read_bytes())
        self.plist = {**self.current, **self.app["appPermissions"]["privacy"]}
        self.info = {**self.plist, "CFBundleIdentifier": BUNDLE, "CFBundleVersion": self.latest["buildVersion"],
                     "CFBundleShortVersionString": self.latest["version"], "MinimumOSVersion": "17.4"}

    def test_canonical_and_idempotent(self):
        validate(self.source)
        self.assertEqual(encode(self.source), SOURCE_FILE.read_text())
        self.assertEqual(self.source, generate(self.source, self.info, self.latest["size"], self.latest["date"],
                                               self.latest["localizedDescription"]))
        self.assertEqual(self.app["appPermissions"], {
            "entitlements": [],
            "privacy": {key: self.plist[key] for key in ("NSCameraUsageDescription", "NSLocalNetworkUsageDescription")},
        })
        self.assertNotIn("com.apple.", json.dumps(self.app["appPermissions"]))

    def test_permission_changes_are_versioned_and_checked_in_both_directions(self):
        legacy = release_permissions("0.3.0")
        old = {**self.info, **legacy["privacy"], "CFBundleShortVersionString": "0.3.0"}
        fresh = {**self.info, **self.current, "CFBundleShortVersionString": "0.4.0"}
        feed = generate(None, fresh, 314, "2027-01-01T00:00:00Z", "Preview")
        self.assertEqual(feed["apps"][0]["appPermissions"], permissions(self.current))
        self.assertNotEqual(permissions(self.current), permissions(old))
        for wrong in ({**fresh, **legacy["privacy"]}, {**old, **self.current}):
            with self.assertRaisesRegex(ValueError, "Privacy usage description mismatch"):
                generate(self.source, wrong, 314, "2027-01-01T00:00:00Z", "Wrong copy")
        feed["apps"][0]["appPermissions"] = legacy
        with self.assertRaisesRegex(ValueError, "Incorrect permissions"):
            validate(feed)

    def test_newest_first_even_across_double_digit_versions(self):
        prior = None
        for version, stamp in [("0.2.0", "01"), ("0.10.0", "03"), ("0.3.0", "02")]:
            usage = release_permissions(version)["privacy"]
            info = {**self.info, **usage, "CFBundleShortVersionString": version}
            prior = generate(prior, info, 314, f"2026-12-{stamp}T00:00:00Z", "Release")
        versions = prior["apps"][0]["versions"]
        self.assertEqual([row["version"] for row in versions], ["0.10.0", "0.3.0", "0.2.0"])
        versions.reverse()
        with self.assertRaises(ValueError):
            validate(prior)
        versions.reverse()
        versions[1]["date"] = "2026-12-04T00:00:00Z"
        with self.assertRaises(ValueError):
            validate(prior)

    def test_reject_missing_or_misleading_metadata(self):
        for key in ["version", "buildVersion", "date", "localizedDescription", "downloadURL", "size", "minOSVersion"]:
            changed = copy.deepcopy(self.source)
            del changed["apps"][0]["versions"][0][key]
            with self.assertRaises((KeyError, ValueError), msg=key):
                validate(changed)
        for key, value in [("size", 0), ("size", True), ("downloadURL", "https://example.invalid/x"),
                           ("minOSVersion", "12.0"), ("date", "today"), ("buildVersion", "injected")]:
            changed = copy.deepcopy(self.source)
            changed["apps"][0]["versions"][0][key] = value
            with self.assertRaises(ValueError, msg=key):
                validate(changed)
        for part in ({"entitlements": ["unexpected"]}, {"privacy": {}},
                     {"privacy": {**permissions(self.info)["privacy"], "NSCameraUsageDescription": "different"}}):
            changed = copy.deepcopy(self.source)
            changed["apps"][0]["appPermissions"].update(part)
            with self.assertRaises(ValueError):
                validate(changed)

    def test_reject_signed_macho_or_hidden_entitlements(self):
        build = struct.pack("<6I", 0x32, 24, 2, 0, 0, 0)
        for cmd in [struct.pack("<4I", 0x1D, 16, 0, 0),
                    struct.pack("<II56xII", 0x19, 152, 1, 0) + b"__entitlements".ljust(80, b"\0"),
                    struct.pack("<II56xII", 0x19, 152, 1, 0) + b"__ents_der".ljust(80, b"\0")]:
            data = struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 2, len(cmd) + len(build), 0, 0) + build + cmd
            with self.assertRaisesRegex(ValueError, "entitlement"):
                unsigned_executable(data)

    @unittest.skipUnless(os.environ.get("NEARVIEW_IPA"), "real archive is checked during packaging")
    def test_release_ipa_permission_parity(self):
        ipa = Path(os.environ["NEARVIEW_IPA"])
        tag = "v" + self.latest["version"]
        self.assertEqual(self.app["appPermissions"], permissions(read_ipa(ipa, tag)))
        validate(self.source, ipa, tag)
        self.latest["size"] += 1
        with self.assertRaisesRegex(ValueError, "packaged IPA"):
            validate(self.source, ipa, tag)
