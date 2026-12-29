"""Fail closed when a cross-job artifact or native peer dependency is missing."""

import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from zipfile import ZipFile

from altstore import SOURCE_FILE, require_v3
from release import checksums, verify, verify_apk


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
