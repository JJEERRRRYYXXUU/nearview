import runpy
import unittest
from pathlib import Path

from bridge_audit import declarations, validate_elf

CONTRACT = "ffi_nearview_bridge_uniffi_contract_version"
API = "uniffi_nearview_bridge_fn_method_session_poll"
ELF = f"""
  Class:                             ELF64
  Type:                              DYN (Shared object file)
  Machine:                           AArch64
  LOAD 0x000000 0x0000000000000000 0x0000000000000000 0x1000 0x1000 R E 0x4000
  LOAD 0x001000 0x0000000000005000 0x0000000000005000 0x1000 0x1000 RW  0x4000
    1: 00000000000008ce  22 FUNC    GLOBAL DEFAULT    10 {CONTRACT}
    2: 0000000000000b04  30 FUNC    GLOBAL DEFAULT    10 {API}
"""


class ManifestTests(unittest.TestCase):
    sample = """package: name='local.nearview.viewer' versionCode='2' versionName='0.5.0'
sdkVersion:'28'
targetSdkVersion:'35'
uses-permission: name='android.permission.INTERNET'
uses-permission: name='android.permission.CAMERA'
application-debuggable
launchable-activity: name='local.nearview.viewer.MainActivity'
"""

    def test_only_the_two_reviewed_native_sets_are_packaged(self):
        verify = runpy.run_path(str(Path(__file__).with_name("check-android-apk.py")))["verify_libraries"]
        files = {f"lib/{abi}/lib{lib}.so" for abi in ("arm64-v8a", "x86_64")
                 for lib in ("nearview_bridge", "jnidispatch", "androidx.graphics.path")}
        verify(files | {"classes.dex"})
        for name in files:
            with self.assertRaises(ValueError):
                verify(files - {name})
        for extra in ("lib/arm64-v8a/libunknown.so", "lib/x86/libandroidx.graphics.path.so"):
            with self.assertRaises(ValueError):
                verify(files | {extra})

    def test_tablet_requirements_survive_manifest_merge(self):
        verify = runpy.run_path(str(Path(__file__).with_name("check-android-apk.py")))["verify_tablet_manifest"]
        manifest = "".join(f'E: uses-feature (line=1)\n A: android:name(0x1)="android.hardware.camera{suffix}"\n'
                           ' A: android:required(0x2)=false\n' for suffix in ("", ".any", ".autofocus"))
        manifest += """E: activity (line=3)
 A: android:name(0x1)="local.nearview.viewer.MainActivity"
 A: android:resizeableActivity(0x2)=true
 A: android:supportsPictureInPicture(0x3)=false
 A: android:configChanges(0x4)=0x00001df0
"""
        verify(manifest)
        for malformed in [manifest.replace("=false", "=true", 1), manifest.replace(".any", ".extra"),
                          manifest.replace("=true", "=false"), manifest.replace("1df0", "0df0"),
                          manifest + " A: android:screenOrientation(0x7)=portrait\n",
                          manifest.replace("Picture(0x3)=false", "Picture(0x3)=true")]:
            with self.assertRaises(ValueError):
                verify(malformed)

    def test_release_rejects_debug_and_extra_permissions(self):
        verify = runpy.run_path(str(Path(__file__).with_name("check-android-apk.py")))["verify_manifest"]
        release = self.sample.replace("application-debuggable\n", "")
        self.assertEqual(len(verify(release, release=True)), 2)
        with self.assertRaises(ValueError):
            verify(release)
        with self.assertRaises(ValueError):
            verify(self.sample, release=True)
        with self.assertRaises(ValueError):
            verify(release + "uses-permission: name='android.permission.ACCESS_NETWORK_STATE'\n", True, True)

    def test_only_the_callback_variant_may_request_network_state(self):
        verify = runpy.run_path(str(Path(__file__).with_name("check-android-apk.py")))["verify_manifest"]
        callback = self.sample + "uses-permission: name='android.permission.ACCESS_NETWORK_STATE'\n"
        self.assertEqual(len(verify(self.sample)), 2)
        self.assertEqual(len(verify(callback, True)), 3)
        with self.assertRaises(ValueError):
            verify(callback)
        with self.assertRaises(ValueError):
            verify(self.sample, True)
        for bad in [self.sample.replace("0.5.0", "0.2.0"), self.sample.replace("28", "29"), self.sample.replace("35", "34"),
                    self.sample.replace("CAMERA", "RECORD_AUDIO"), self.sample.replace("MainActivity", "Other"),
                    self.sample + "uses-permission-sdk-23: name='android.permission.ACCESS_FINE_LOCATION'\n",
                    self.sample + "uses-permission: name='android.permission.CAMERA'\n"]:
            with self.assertRaises(ValueError):
                verify(bad)


class BindingTests(unittest.TestCase):
    def test_both_generated_languages_must_match(self):
        kotlin = f"external fun {CONTRACT}(): Int\nexternal fun {API}()"
        swift = f"uint32_t {CONTRACT}(void);\nvoid {API}(void);"
        self.assertEqual(declarations(kotlin, swift), {CONTRACT, API})
        for left, right in [(kotlin, swift.replace(API, "absent")), ("", "")]:
            with self.assertRaises(ValueError):
                declarations(left, right)

    def test_abi_and_alignment_of_every_load_segment(self):
        validate_elf(ELF, "arm64-v8a", {CONTRACT, API})
        with self.assertRaises(ValueError):
            validate_elf(ELF, "x86_64", {CONTRACT, API})
        for bad in [("RW  0x4000", "RW  0x1000"), ("0x001000", "0x002000"), ("ELF64", "ELF32")]:
            with self.assertRaises(ValueError):
                validate_elf(ELF.replace(*bad), "arm64-v8a", {CONTRACT, API})

    def test_unresolved_or_hidden_names_cannot_count_as_exports(self):
        for state in ["UND", "HIDDEN", "LOCAL"]:
            original = {"UND": "10 " + API, "HIDDEN": "DEFAULT", "LOCAL": "GLOBAL"}[state]
            replacement = "UND " + API if state == "UND" else state
            with self.assertRaises(ValueError):
                validate_elf(ELF.replace(original, replacement), "arm64-v8a", {CONTRACT, API})


if __name__ == "__main__":
    unittest.main()
