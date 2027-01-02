#!/usr/bin/env python3
"""Audit the complete portable-host lock and collect Windows redistribution notices."""

import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import runpy
import subprocess

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "Apps/WindowsHost"
REPORT = ROOT / "docs/WINDOWS_LICENSES.md"
MANIFEST = APP / "Cargo.toml"
REGISTRY = "registry+https://github.com/rust-lang/crates.io-index"
ALLOWED = runpy.run_path(str(ROOT / "Scripts/audit-core-licenses.py"))["ALLOWED"] | {
    "0BSD OR MIT OR Apache-2.0", "MIT / Apache-2.0", "BSL-1.0", "Apache-2.0 AND MIT",
    "CC0-1.0", "MIT OR Zlib OR Apache-2.0", "BSD-3-Clause OR Apache-2.0",
}
LOCAL = {"nearview-host-windows": MANIFEST, "nearview-core": ROOT / "Core/nearview-core/Cargo.toml"}
MSVC = "x86_64-pc-windows-msvc"


def metadata(target=None):
    args = ["cargo", "metadata", "--manifest-path", str(MANIFEST), "--locked", "--format-version=1"]
    if target:
        args += ["--filter-platform", target]
    return json.loads(subprocess.check_output(args, cwd=ROOT))


def audit(graph):
    rows = {}
    local = set()
    for package in graph["packages"]:
        key = package["name"], package["version"]
        name = key[0]
        if package["source"] is None:
            if name not in LOCAL or Path(package["manifest_path"]).resolve() != LOCAL[name].resolve():
                raise ValueError("Unexpected path dependency " + name)
            local.add(name)
        elif package["source"] != REGISTRY or name in LOCAL:
            raise ValueError("Unexpected registry " + name)
        if key in rows or package["license"] not in ALLOWED or name.startswith("uniffi"):
            raise ValueError("Unapproved dependency or license " + name + " " + str(package["license"]))
        rows[key] = package["license"]
    if local != set(LOCAL):
        raise ValueError("Missing Windows application or shared core")
    return rows


def report(rows):
    lines = [
        "# Windows host dependency licenses", "",
        "The standalone [host](../Apps/WindowsHost/README.md) uses the [shared core](../Core/nearview-core) directly.",
        "This inventory covers every target in the [locked graph](../Apps/WindowsHost/Cargo.lock), including",
        "build tools and platform alternatives. A portable build only links a subset. For alternative licenses",
        "we choose a permissive grant. Combined licenses require both. The Windows application does not link UniFFI.",
        "The package includes the [project license](../LICENSE), [notices](../NOTICE) and third-party license texts.",
        "", "Regenerate with `python3 -B Scripts/audit-windows-licenses.py --write` after reviewing a dependency change.",
        "", "| Package | Version | Declared license |", "| --- | --- | --- |",
    ]
    lines.extend(f"| {name} | {version} | {license_id} |" for (name, version), license_id in sorted(rows.items()))
    return "\n".join(lines) + "\n"


def collect(graph, path):
    # Only read checksum-locked registry sources. Do not copy developer,
    # package-manager or credential files into the archive.
    groups = defaultdict(list)
    bodies = {}
    missing = []
    for pkg in sorted(graph["packages"], key=lambda p: (p["name"], p["version"])):
        if pkg["source"] is None:
            continue
        root = Path(pkg["manifest_path"]).parent
        name = pkg["name"] + " " + pkg["version"]
        seen = False
        for file in sorted(root.iterdir()):
            if file.is_symlink() or not file.is_file() or not file.name.lower().startswith((
                    "license", "licence", "copying", "unlicense", "notice", "copyright", "third-party", "third_party")):
                continue
            raw = file.read_bytes()
            if not raw or len(raw) > 2_000_000 or b"\0" in raw:
                raise ValueError("Unexpected license file for " + name)
            body = raw.decode("utf-8").replace("\r\n", "\n").strip()
            group = hashlib.sha256(body.encode()).hexdigest()
            bodies[group] = body
            groups[group].append(name + " / " + file.name)
            seen = True
        if not seen:
            # Some dual-licensed crates omit license text from the published
            # archive. The complete Apache license accompanies this file.
            if "Apache-2.0" not in pkg["license"] and pkg["license"] not in {"BSL-1.0", "CC0-1.0"}:
                raise ValueError("Manual notice review required for " + name)
            missing.append(name + " / " + pkg["license"])
    with path.open("w", encoding="utf-8", newline="\n") as out:
        out.write("Third-party notices for the Windows target and build tools\n")
        out.write("See WINDOWS_LICENSES.md for versions and declared licensing alternatives.\n")
        out.write("When a crate omits its own license file, see LICENSE for Apache-2.0,\n")
        out.write("https://www.boost.org/LICENSE_1_0.txt for BSL-1.0, or\n")
        out.write("https://creativecommons.org/publicdomain/zero/1.0/legalcode for CC0-1.0.\n\n")
        out.write("\n".join(missing) + "\n")
        for key, authors in groups.items():
            out.write("\n" + "=" * 72 + "\n" + "\n".join(authors) + "\n\n" + bodies[key] + "\n")
    print("Collected", len(groups), "distinct upstream license and notice texts")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write", action="store_true", help="Regenerate the reviewed inventory")
    parser.add_argument("--notices", type=Path, help="Write redistribution texts to the package")
    args = parser.parse_args()
    rows = audit(metadata())
    expected = report(rows)
    if args.write:
        REPORT.parent.mkdir(exist_ok=True)
        REPORT.write_text(expected, encoding="utf-8")
    elif REPORT.read_text(encoding="utf-8") != expected:
        raise ValueError("Review and regenerate the Windows license inventory")
    print("Windows graph including local crates and platform alternatives:", len(rows), "permissive packages")
    if args.notices:
        platform = metadata(MSVC)
        subset = audit(platform)
        if any(rows.get(key) != value for key, value in subset.items()):
            raise ValueError("Target-specific dependency mismatch")
        collect(platform, args.notices)


if __name__ == "__main__":
    main()
