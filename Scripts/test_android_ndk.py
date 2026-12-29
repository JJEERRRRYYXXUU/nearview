from pathlib import Path
import tempfile
import unittest

from android_ndk import TOOLS, choose, tool_bin


class NdkSelectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.sdk = Path(tmp.name).resolve() / "SDK with spaces"

    def install(self, version, folder=None):
        ndk = self.sdk / "ndk" / (folder or version)
        tools = tool_bin(ndk)
        tools.mkdir(parents=True)
        (ndk / "source.properties").write_text("Pkg.Revision = " + version + "\n")
        for name in TOOLS:
            (tools / name).touch(mode=0o755)
        return ndk

    def test_explicit_and_fallback(self):
        manual = self.install("27.0.1", "external")
        self.install("27.2.12479018")
        newest = self.install("27.3.13750724")
        other = self.install("28.1.1234")
        self.assertEqual(choose(self.sdk, manual), manual)
        self.assertEqual(choose(self.sdk, other), newest)
        self.assertEqual(choose(self.sdk, None), newest)

    def test_sort_numeric_and_skip_incomplete(self):
        old = self.install("27.9.15")
        newer = self.install("27.10.1")
        self.assertEqual(choose(self.sdk, None), newer)
        (tool_bin(newer) / "llvm-readelf").unlink()
        self.assertEqual(choose(self.sdk, newer), old)

    def test_refuse_unsupported_or_mislabeled(self):
        self.install("28.0.1", "27.4.5")
        self.install("27.3.1-beta")
        with self.assertRaisesRegex(ValueError, "NDK 27"):
            choose(self.sdk, None)
