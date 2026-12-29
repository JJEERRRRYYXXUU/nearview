"""Compare generated entry points and validate the NDK's final ELF image."""

import argparse
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
KOTLIN = ROOT / "Apps/AndroidViewer/app/build/generated/nearview/kotlin/local/nearview/core/nearview_bridge.kt"
HEADER = ROOT / ".build/bindings/swift/NearviewCoreFFI.h"
MACHINES = {"arm64-v8a": "AArch64", "x86_64": "Advanced Micro Devices X86-64"}
NAME = r"((?:uniffi|ffi)_nearview_bridge_[a-zA-Z0-9_]+)\s*\("


def declarations(kotlin, header):
    methods = set(re.findall(r"\bexternal\s+fun\s+" + NAME, kotlin))
    exported = set(re.findall(r"\b" + NAME, header))
    if methods != exported or "ffi_nearview_bridge_uniffi_contract_version" not in methods:
        raise ValueError("Swift and Kotlin declarations do not describe the same bridge")
    return methods


def validate_elf(report, abi, methods):
    # LLVM readelf with --wide --file-header --program-headers --dyn-syms.
    fields = dict(re.findall(r"^\s*(Class|Type|Machine):[ \t]+(.+?)\s*$", report, re.MULTILINE))
    if (fields.get("Class") != "ELF64" or not fields.get("Type", "").startswith("DYN ")
            or fields.get("Machine") != MACHINES[abi]):
        raise ValueError("Unexpected library type or CPU")
    loads = [row.split() for row in report.splitlines() if row.lstrip().startswith("LOAD ")]
    if not loads or any(int(row[-1], 16) < 16384 or (int(row[1], 16) - int(row[2], 16)) % 16384
                        for row in loads):
        raise ValueError("Missing or misaligned load segments")
    public = set(re.findall(r"\bFUNC\s+GLOBAL\s+DEFAULT\s+\d+\s+(\w+)\s*$", report, re.MULTILINE))
    missing = methods - public
    if missing:
        raise ValueError(f"{len(missing)} missing bridge exports including {min(missing)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--abi", choices=MACHINES, help="Read the corresponding LLVM ELF report from stdin")
    args = parser.parse_args()
    methods = declarations(KOTLIN.read_text(), HEADER.read_text())
    if args.abi:
        validate_elf(sys.stdin.read(), args.abi, methods)
        print(f"Verified {args.abi} ELF, load alignment and {len(methods)} dynamic symbols")
    else:
        print(f"Verified {len(methods)} matching Swift and Kotlin declarations")


if __name__ == "__main__":
    main()
