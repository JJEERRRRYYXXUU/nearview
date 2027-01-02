"""Fail closed when a cross-job artifact or native peer dependency is missing."""

import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

from altstore import SOURCE_FILE, require_v3, verify_mobile_content
from release import archive_app, checksums, verify, verify_apk, verify_feed


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)

    def test_feed_keeps_previous_ipa_and_exact_build(self):
        app = json.loads(SOURCE_FILE.read_text())["apps"][0]
        number = app["versions"][0]["version"]
        self.assertEqual(number, "0.3.0")
        self.assertEqual(app["versions"][0]["buildVersion"], "1")
        self.assertEqual([v["version"] for v in app["versions"]], [number, "0.2.0"])
        self.assertEqual(app["versions"][1]["size"], 3836508)
        self.assertIn("/v0.2.0/NearviewPhone-v0.2.0-unsigned.ipa", app["versions"][1]["downloadURL"])

    def test_source_only_preflight_checks_new_ipa_and_requires_unchanged_feed(self):
        feed = self.folder / SOURCE_FILE.name
        feed.write_bytes(SOURCE_FILE.read_bytes())
        ipa = self.folder / "NearviewPhone-v0.5.0-unsigned.ipa"
        with patch("release.read_ipa") as read:
            verify_feed(feed, ipa, "v0.5.0", preflight=True)
            read.assert_called_once_with(ipa, "v0.5.0")
        feed.write_bytes(SOURCE_FILE.read_bytes() + b"\n")
        with self.assertRaisesRegex(ValueError, "Archived feed changed"):
            verify_feed(feed, ipa, "v0.5.0", preflight=True)

    def test_source_only_build_cannot_publish_or_rehearse_an_older_version(self):
        ipa = self.folder / "NearviewPhone-v0.5.0-unsigned.ipa"
        for tag, preflight in [("v0.5.0", False), ("v0.2.0", True)]:
            with self.assertRaisesRegex(ValueError, "Release must be newest"):
                verify_feed(SOURCE_FILE, ipa, tag, preflight)

    def test_phone_has_no_desktop_funding_entry(self):
        verify_mobile_content(b"Contact support or connect to a computer")
        page = (SOURCE_FILE.parent / "Core/Support.txt").read_text().strip()
        self.assertTrue(page.startswith("https://"))
        self.assertEqual(len(page.split()), 1)
        for term in ("Support Nearview", "FUNDING_SETUP", "https://github.com/sponsors/test",
                     "https://ko-fi.com/test", "https://buymeacoffee.com/test", page):
            for encoding in ("utf-8", "utf-16-le", "utf-16-be"):
                with self.subTest(term=term, encoding=encoding), self.assertRaisesRegex(ValueError, "funding"):
                    verify_mobile_content(b"prefix" + term.swapcase().encode(encoding) + b"suffix")

    def test_mac_zip_omits_file_owner_dates_and_extended_attributes(self):
        app = self.folder / "NearviewMac.app"
        binary = app / "Contents/MacOS/NearviewMac"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"executable")
        (app / "Contents/Info.plist").write_bytes(b"metadata")
        first, second = self.folder / "first.zip", self.folder / "second.zip"
        archive_app(app, first)
        os.utime(binary, (1, 1))
        archive_app(app, second)
        self.assertEqual(first.read_bytes(), second.read_bytes())
        with ZipFile(first) as archive:
            paths = [f.filename for f in archive.infolist()]
            self.assertEqual(paths, ["NearviewMac.app/Contents/Info.plist", "NearviewMac.app/Contents/MacOS/NearviewMac"])
            for item in archive.infolist():
                self.assertFalse(item.extra or item.comment)
                self.assertEqual(item.date_time, (1980, 1, 1, 0, 0, 0))
                self.assertEqual(item.external_attr >> 16, 0o100755 if item.filename == paths[1] else 0o100644)

    def test_missing_preview_or_extra_file(self):
        for name in ["NearviewPhone-v0.3.0-unsigned.ipa", "NearviewHost-v0.3.0-macos.zip",
                     "NearviewMac-v0.3.0-macos.zip", "Nearview.png", "altstore-source.json", "SHA256SUMS.txt"]:
            (self.folder / name).touch()
        with self.assertRaisesRegex(ValueError, "Unexpected or missing release file"):
            verify(self.folder, "v0.3.0")
        (self.folder / "NearviewAndroid-v0.3.0-debug.apk").touch()
        with self.assertRaisesRegex(ValueError, "SHA256SUMS mismatch"):
            verify(self.folder, "v0.3.0")
        (self.folder / "unrelated").touch()
        with self.assertRaisesRegex(ValueError, "Unexpected or missing release file"):
            verify(self.folder, "v0.3.0")

    def test_no_swift_only_fallback(self):
        samples = [b"nearview/pair/3", b"nearview/3", b"nearview://pair/3/", b"Direct P2P",
                   b"notify_network_change", b"iroh"]
        binary = b" ".join(samples)
        require_v3(binary, b"libresolv")
        for sample in samples:
            with self.assertRaisesRegex(ValueError, "native v3"):
                require_v3(binary.replace(sample, b"missing"), b"libresolv")
        with self.assertRaisesRegex(ValueError, "native v3"):
            require_v3(binary, b"VideoToolbox")

    def test_digest_and_both_abis_required(self):
        apk = self.folder / "preview.apk"
        with ZipFile(apk, "w") as package:
            for path in ("classes.dex", "AndroidManifest.xml", "lib/arm64-v8a/libnearview_bridge.so"):
                package.writestr(path, b"fixture")
        digest = hashlib.sha256(apk.read_bytes()).hexdigest()
        self.assertEqual(checksums([apk]), digest + "  preview.apk\n")
        with self.assertRaisesRegex(ValueError, "Unverified Android"):
            verify_apk(apk, "0" * 64)
        with self.assertRaisesRegex(ValueError, "Missing Android payload"):
            verify_apk(apk, digest)
