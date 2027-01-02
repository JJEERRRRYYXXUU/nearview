"""Negative tests for the Windows license boundary and portable archive."""

from io import BytesIO
from pathlib import Path
import runpy
import unittest
import zipfile


HERE = Path(__file__).parent
licenses = runpy.run_path(str(HERE / "audit-windows-licenses.py"))
portable = runpy.run_path(str(HERE / "check-windows-zip.py"))


class WindowsLicenseTests(unittest.TestCase):
    def setUp(self):
        self.packages = [
            {"name": name, "version": "1", "source": None, "manifest_path": str(path), "license": "Apache-2.0"}
            for name, path in licenses["LOCAL"].items()
        ]
        self.packages.append({"name": "example", "version": "1", "source": licenses["REGISTRY"], "license": "MIT"})

    def test_windows_cannot_inherit_the_binding_exception(self):
        audit = licenses["audit"]
        self.assertEqual(len(audit({"packages": self.packages})), 3)
        for change in [{"license": "MPL-2.0"}, {"name": "uniffi"}, {"license": None},
                       {"source": "registry+https://example.invalid/index"}, {"name": "nearview-core"}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                audit({"packages": self.packages[:2] + [{**self.packages[2], **change}]})

    def test_local_dependencies_are_exactly_the_host_and_shared_core(self):
        with self.assertRaisesRegex(ValueError, "Missing Windows"):
            licenses["audit"]({"packages": self.packages[1:]})
        self.packages[0]["manifest_path"] = str(HERE / "other.toml")
        with self.assertRaisesRegex(ValueError, "Unexpected path"):
            licenses["audit"]({"packages": self.packages})


class PortableArchiveTests(unittest.TestCase):
    def setUp(self):
        self.files = {name: (portable["ROOT"] / path).read_bytes() for name, path in portable["DOCUMENTS"].items()}
        self.files[portable["APP"]] = b"invalid"
        self.files["THIRD_PARTY.txt"] = b"opus-pure example, iroh example, ring example"

    def reject(self, message):
        archive = BytesIO()
        with zipfile.ZipFile(archive, "w") as destination:
            for name, data in self.files.items():
                destination.writestr(name, data)
        with self.assertRaisesRegex(ValueError, message):
            portable["check"](archive)

    def test_rejects_extra_files_or_missing_binary(self):
        self.files["unreviewed.dll"] = b""
        self.reject("Unexpected ZIP contents")
        del self.files["unreviewed.dll"], self.files[portable["APP"]]
        self.reject("Unexpected ZIP contents")

    def test_rejects_invalid_binary_and_stale_notices(self):
        self.reject("Missing executable")
        self.files["THIRD_PARTY.txt"] = b""
        self.reject("Incomplete notices")
        self.files["NOTICE"] = b"stale"
        self.reject("Missing or stale NOTICE")
