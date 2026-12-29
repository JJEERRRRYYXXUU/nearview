import unittest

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
