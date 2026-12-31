import struct
import tempfile
import unittest
import zipfile
from pathlib import Path

from privacy_audit import artifact, inspect, validate_path


class PrivacyTests(unittest.TestCase):
    def test_personal_markers_are_fatal_in_both_encodings(self):
        values = [
            "/Use" + "rs/example",
            "a" + "@example.org",
            ".".join(["8", "8", "8", "8"]),
            ":".join(["2606", "4700", "4700", "", "1111"]),
            "[" + ":".join(["2001", "4860", "4860", "", "8888"]) + "]:443",
            "12AB" + "CDE345",
            "A" * 8 + "-" + "1" * 16,
            "b" * 8 + "-" + "-".join(["2" * 4] * 3) + "-" + "4" * 12,
            "DEVICE_ID=" + "0" * 40,
            ".".join(["100", "64", "0", "7"]),
            ":".join(["fd7a", "115c", "a1e0", "", "4"]),
            "host" + ".ts.net",
            '"private-' + 'machine.' + 'local"',
            'hostname = "' + 'private.example.com"',
            "-----BEGIN " + "PRIVATE KEY-----",
        ]
        for value in values:
            for encoding in ("utf-8", "utf-16le", "utf-16be"):
                with self.assertRaises(ValueError):
                    inspect("fixture", value.encode(encoding))

    def test_ipv6_examples_and_language_syntax_are_not_personal(self):
        for example in [b"2001:db8::1", b"ffff:ffff:ffff:ffff::", b"x[::2]", b"::ffff:10.1.2.3"]:
            inspect("fixture", example)

    def test_source_and_permission_metadata(self):
        inspect("fixture", b'hostname = "relay.example.com"')
        validate_path("Deploy/iroh-relay/config.toml.example", "example")
        for item in ("config.toml", "cache/account", "private.env", "logs/session.log"):
            with self.assertRaisesRegex(ValueError, "private relay file"):
                validate_path("Deploy/iroh-relay/" + item, "private")
        inspect("fixture", b"method@0:8Q16" + b"Q24Q32")
        inspect("fixture", b"HashedAuthenticationCodeV AA6" + b"SHA256V")
        with self.assertRaises(ValueError):
            inspect("fixture", b"team=AA6" + b"SHA256V")
        inspect("fixture", b"SHA256SUMS.txt\nDEVELOPMENT_TEAM =\ncom.example.nearview.ios")
        for path in ("../foo", "Payload/Test.app/embedded.mobileprovision", ".build/test", "a.local.xcconfig"):
            with self.assertRaises(ValueError):
                validate_path(path, "test")

    def test_compose_offsets_are_exempt_only_in_complete_dex_source_strings(self):
        def dex(value, code=b"\0" * 6, section=0x2001, methods=16000):
            data = bytearray(160)
            data[:8] = b"dex\n039\0"
            struct.pack_into("<III", data, 52, 112, 1, 108)
            struct.pack_into("<I", data, 88, methods)
            struct.pack_into("<I", data, 108, 160)
            struct.pack_into("<I", data, 112, 2)
            struct.pack_into("<HxxII", data, 116, section, 1, 144)
            struct.pack_into("<HxxII", data, 128, 0x2002, 1, 160)
            data[144:144 + len(code)] = code
            return bytes(data) + bytes([len(value)]) + value + b"\0"

        span = b"12345" + b"L6789"
        location = b"*4@" + span
        instruction = b"p" + b"@H.Tv"
        inspect("fixture", dex(location, instruction))
        inspect("fixture", dex(b"CC(Screen)P(1,0)" + location + b",5@99L2:Panel.kt#sk8"))
        with self.assertRaises(ValueError):
            inspect("source", location)
        for section in (0x2002, 0x2003, 0x2004):
            with self.assertRaises(ValueError):
                inspect("fixture", dex(location, instruction, section=section))
        with self.assertRaises(ValueError):
            inspect("fixture", dex(location, instruction, methods=1))
        for value in (span, b"X" + location, location + b" extra", instruction,
                      b"C(" + span + b")1@123L4:Name.kt#xyz", b"a" + b"@example.org"):
            with self.assertRaises(ValueError):
                inspect("fixture", dex(value))
        with self.assertRaises(ValueError):
            inspect("fixture", dex(location, b"a" + b"@example.org"))

    def test_compressed_wrapper_and_android_members_scanned(self):
        with tempfile.TemporaryDirectory() as directory:
            for extension in ("jar", "apk", "aab"):
                path = Path(directory) / ("fixture." + extension)
                with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as package:
                    package.writestr("classes.dex", b"/Use" + b"rs/private")
                with self.assertRaisesRegex(ValueError, "home directory"):
                    artifact(path)

    def test_compressed_executable_scanned(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "test.ipa"
            with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as package:
                package.writestr("Payload/Test.app/Test", b"\0" * 256 + b"/Use" + b"rs/fixture")
            with self.assertRaisesRegex(ValueError, "home directory"):
                artifact(path)
