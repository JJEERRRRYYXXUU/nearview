#!/usr/bin/env python3
"""Build the local source ZIP from the reviewed index. Verify an isolated rebuild before replacing it."""

import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / ".build/handoff"
NAME = "Nearview-v0.5-dev-source.zip"
WRAPPER = "Apps/AndroidViewer/gradle/wrapper/gradle-wrapper.jar"
WRAPPER_SHA256 = "498495120a03b9a6ab5d155f5de3c8f0d986a449153702fb80fc80e134484f17"
ANDROID_FILES = {
    WRAPPER, "Apps/AndroidViewer/gradlew", "Apps/AndroidViewer/gradlew.bat",
    "Apps/AndroidViewer/gradle/wrapper/gradle-wrapper.properties", "Apps/AndroidViewer/gradle.properties",
}
RELAY_FILES = {"Deploy/iroh-relay/" + name for name in (
    ".dockerignore", "Dockerfile", "config.toml.example", "docker-compose.yml",
    "iroh-relay.service.example", "relay.sh", "README.md",
    ".env.example", "configure.py", "haproxy.cfg", "health.sh",
)}
FOLDERS = {"Apps", "Core", "Sources", "Tests", "Scripts", "Nearview.xcodeproj", "Benchmarks"}
ROOT_FILES = {".gitattributes", ".gitignore", ".swift-format", "altstore-source.json", "LICENSE", "NOTICE", "Package.swift"}
TYPES = {".swift", ".py", ".sh", ".pbxproj", ".xcscheme", ".plist", ".json", ".csv", ".md"}


def check(ok, error):
    if not ok:
        raise ValueError(error)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def source_index():
    check(
        not git("ls-files", "--others", "--exclude-standard", "-z"), "Review untracked files before packaging"
    )
    check(not git("diff", "--name-only", "-z"), "Resolve unstaged changes before packaging")
    entries = {}
    for record in git("ls-files", "--stage", "-z").split(b"\0"):
        if not record:
            continue
        header, path = record.decode().split("\t", 1)
        mode, oid, stage = header.split()
        p = Path(path)
        check(mode in ("100644", "100755") and stage == "0", "Unexpected mode or unresolved entry")
        check(not p.is_absolute() and ".." not in p.parts and "\\" not in path, "Unsafe filename")
        check(
            not {".git", ".build", "DerivedData", "xcuserdata", "Traces", "__pycache__"}.intersection(p.parts)
            and not p.name.startswith("nearview-session-"),
            "Local artifact in index",
        )
        check(not {"target", ".gradle", ".kotlin", "build", ".cxx"}.intersection(p.parts), "Build artifact")
        if len(p.parts) == 1:
            check(path in ROOT_FILES or p.suffix == ".md", "Unexpected root file")
        else:
            check(
                path in {".github/workflows/ci.yml", ".github/workflows/release.yml", ".github/workflows/windows-host.yml",
                         ".github/FUNDING.yml", "Core/Support.txt", "Apps/AndroidViewer/app/proguard-rules.pro"}
                or (p.parts[0] == "docs" and p.suffix == ".md")
                or (p.parts[:2] == ("Apps", "WindowsHost") and p.suffix in {".rs", ".toml", ".lock"})
                or path in ANDROID_FILES or path in RELAY_FILES or path == "THIRD_PARTY/iroh-BSD3"
                or (p.parts[:2] == ("Core", "nearview-core") and p.suffix in {".rs", ".toml", ".lock"})
                or (p.parts[:2] == ("Apps", "AndroidViewer") and p.suffix in {".kt", ".kts", ".xml"})
                or (p.parts[0] in FOLDERS and (p.suffix in TYPES or path == "Apps/PhoneViewer/Signing.xcconfig")),
                "Unexpected project file",
            )
        check(int(git("cat-file", "-s", oid)) <= 5_000_000, "Large staged file")
        body = git("cat-file", "blob", oid)
        check((ROOT / p).read_bytes() == body, "Index and local bytes differ")
        if path == WRAPPER:
            # Only Gradle's published, checksum-verified wrapper may be binary.
            check(hashlib.sha256(body).hexdigest() == WRAPPER_SHA256, "Gradle wrapper changed")
            entries[path] = (mode, body)
            continue
        text = body.decode("utf-8")
        check(
            "\0" not in text and "/Users" + "/" not in text and "BEGIN PRIVATE" + " KEY" not in text,
            "Unexpected binary, local absolute path or key material",
        )
        entries[path] = (mode, body)
    check(
        (ROOT_FILES | ANDROID_FILES | RELAY_FILES | {"Core/nearview-core/Cargo.lock"}) <= entries.keys()
        and FOLDERS <= {Path(k).parts[0] for k in entries}, "Incomplete project"
    )
    return entries


def pack(entries, path):
    with zipfile.ZipFile(path, mode="x", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name, (mode, data) in sorted(entries.items()):
            # Fixed ZIP timestamps make repeated archives of the same index comparable.
            info = zipfile.ZipInfo("Nearview/" + name)
            info.create_system = 3
            info.external_attr = int(mode, 8) << 16
            archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    with zipfile.ZipFile(path) as archive:
        check(
            archive.testzip() is None and archive.namelist() == ["Nearview/" + n for n in sorted(entries)],
            "Source ZIP inventory or CRC mismatch",
        )
        for name, (_, data) in entries.items():
            check(archive.read("Nearview/" + name) == data, "ZIP content differs from index")


def rebuild(archive, entries):
    with tempfile.TemporaryDirectory(dir=OUT, prefix="Nearview Clean Copy ") as tmp:
        subprocess.run(["ditto", "-x", "-k", str(archive), tmp], check=True)
        folder = Path(tmp) / "Nearview"
        check(not (folder / ".build").exists(), "Build cache shipped")
        extracted = {str(p.relative_to(folder)) for p in folder.rglob("*") if p.is_file()}
        check(extracted == entries.keys(), "Extraction inventory mismatch")
        for name, (_, data) in entries.items():
            check((folder / name).read_bytes() == data, "Extraction changed content")
        env = os.environ.copy()
        env.pop("NEARVIEW_OUT", None)
        for args in [
            ["Scripts/check-project.py"],
            ["Scripts/verify-report.py"],
            ["-m", "unittest", "discover", "-s", "Scripts", "-p", "test_*.py", "-q"],
            ["Scripts/build-local.py", "--rebuild"],
            ["Scripts/bundle.py"],
            ["Scripts/check-products.py", "--mac-only"],
        ]:
            subprocess.run([sys.executable, "-B", *args], cwd=folder, env=env, check=True)
        help_text = subprocess.check_output([".build/native/nearview-lab", "--help"], cwd=folder, text=True)
        check("--toggle-sync" in help_text and "--session-metrics" in help_text, "Incomplete lab rebuild")


def main():
    entries = source_index()
    OUT.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        archive = Path(tmp) / NAME
        pack(entries, archive)
        rebuild(archive, entries)
        check(entries == source_index(), "Index changed during rebuild")
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        checksum = Path(tmp) / (NAME + ".sha256")
        checksum.write_text(f"{digest}  {NAME}\n")
        os.replace(archive, OUT / NAME)
        os.replace(checksum, OUT / checksum.name)
    print(f"Verified {len(entries)} index files, extraction, clean Mac bundles, lab and SHA-256 {digest}")


if __name__ == "__main__":
    main()
