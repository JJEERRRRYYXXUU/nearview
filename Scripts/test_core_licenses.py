"""Verify the separation between core dependencies and the pinned binding generator."""

from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import unittest

SPEC = spec_from_file_location("licenses", Path(__file__).with_name("audit-core-licenses.py"))
licenses = module_from_spec(SPEC)
SPEC.loader.exec_module(licenses)


def graph():
    crates = [
        ("nearview-core", "Apache-2.0", ["wire"]),
        ("nearview-bridge", "Apache-2.0", ["nearview-core", "uniffi"]),
        ("wire", "MIT OR Apache-2.0", []),
        ("uniffi", "MPL-2.0", []),
    ]
    local = ["nearview-core", "nearview-bridge"]
    return {
        "workspace_members": local,
        "packages": [
            {"id": name, "name": name, "license": license_id, "version": "0.33.0",
             "source": None if name in local else "registry+https://github.com/rust-lang/crates.io-index"}
            for name, license_id, _ in crates
        ],
        "resolve": {"nodes": [{"id": name, "dependencies": dependencies} for name, _, dependencies in crates]},
    }


class LicenseTests(unittest.TestCase):
    def test_binding_exception_is_named_and_optional(self):
        metadata = graph()
        self.assertEqual(licenses.audit(metadata), (2, {"uniffi"}))
        with self.assertRaisesRegex(ValueError, "uniffi MPL-2.0"):
            licenses.audit(metadata, strict=True)

    def test_transitive_core_dependency_cannot_use_binding_exception(self):
        metadata = graph()
        metadata["resolve"]["nodes"][2]["dependencies"].append("uniffi")
        with self.assertRaisesRegex(ValueError, "uniffi MPL-2.0"):
            licenses.audit(metadata)

    def test_unreviewed_packages_do_not_inherit_binding_exception(self):
        for field, value in [
            ("name", "other"), ("version", "0.34.0"), ("license", "GPL-3.0-only"),
            ("source", None), ("source", "registry+https://example.invalid/index"),
        ]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                metadata = graph()
                metadata["packages"][-1][field] = value
                licenses.audit(metadata)


if __name__ == "__main__":
    unittest.main()
