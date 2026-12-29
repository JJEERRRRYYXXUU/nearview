#!/usr/bin/env python3
"""Check the locked dependency closure and isolate the requested UniFFI licensing exception."""

import argparse
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "Core" / "nearview-core" / "Cargo.toml"
# Exact expressions from the reviewed lockfile. For an OR, use the
# permissive alternative. New licenses require explicit review.
ALLOWED = {
    "MIT", "Apache-2.0", "MIT OR Apache-2.0", "Apache-2.0 OR MIT", "MIT/Apache-2.0",
    "Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT", "Unlicense OR MIT", "ISC",
    "MIT OR Apache-2.0 OR Zlib", "MIT OR Apache-2.0 OR LGPL-2.1-or-later",
    "MIT OR BSD-3-Clause", "Apache-2.0 AND ISC", "Apache-2.0 OR ISC OR MIT", "BSD-3-Clause",
    "Apache-2.0 / MIT", "Apache-2.0/MIT", "Apache-2.0 OR BSL-1.0", "BSD-2-Clause",
    "BSD-2-Clause OR Apache-2.0 OR MIT", "BSD-3-Clause OR MIT OR Apache-2.0", "CDLA-Permissive-2.0",
    "CC0-1.0 OR Apache-2.0 OR Apache-2.0 WITH LLVM-exception", "CC0-1.0 OR MIT-0 OR Apache-2.0",
    "MIT OR Apache-2.0 OR BSD-1-Clause", "Unicode-3.0", "Unlicense", "Unlicense/MIT", "Zlib",
    "Apache-2.0 WITH LLVM-exception", "Zlib OR Apache-2.0 OR MIT", "(MIT OR Apache-2.0) AND Unicode-3.0",
}
UNIFFI = {
    "uniffi", "uniffi_bindgen", "uniffi_core", "uniffi_internal_macros", "uniffi_macros",
    "uniffi_meta", "uniffi_parse_rs", "uniffi_pipeline", "uniffi_udl",
}


def audit(metadata, strict=False):
    packages = {p["id"]: p for p in metadata["packages"]}
    edges = {n["id"]: n["dependencies"] for n in metadata["resolve"]["nodes"]}
    core = next(p["id"] for p in packages.values() if p["name"] == "nearview-core" and p["source"] is None)
    pending, seen, exceptions = [core], set(), set()
    while pending:
        package = pending.pop()
        if package not in seen:
            seen.add(package)
            pending.extend(edges[package])
    for key, package in packages.items():
        name = package["name"]
        if package["source"] is None and key not in metadata["workspace_members"]:
            raise ValueError(f"Unreviewed path dependency {name}")
        if package["license"] in ALLOWED:
            continue
        if (not strict and key not in seen and name in UNIFFI and package["version"] == "0.33.0"
                and package["source"] == "registry+https://github.com/rust-lang/crates.io-index"
                and package["license"] == "MPL-2.0"):
            exceptions.add(name)
            continue
        raise ValueError(f"Unapproved crate or license: {name} {package['license']}")
    return len(seen), exceptions


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--strict", action="store_true", help="Reject even UniFFI's MPL dependency")
    args = parser.parse_args()
    output = subprocess.check_output([
        "cargo", "metadata", "--locked", "--format-version=1", "--manifest-path", MANIFEST
    ], cwd=ROOT)
    try:
        total, exceptions = audit(json.loads(output), args.strict)
    except ValueError as error:
        raise SystemExit(str(error)) from error
    print(f"Core closure including dev dependencies: {total} permissive packages")
    if exceptions:
        print(f"Bridge and generator exception: {len(exceptions)} UniFFI 0.33.0 packages under MPL-2.0")


if __name__ == "__main__":
    main()
