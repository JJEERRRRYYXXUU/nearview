#!/usr/bin/env python3
"""Reject personal records and signing material without printing matching bytes."""

import argparse
from pathlib import Path, PurePosixPath
import re
import stat
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[1]
PATTERNS = {
    "home directory": rb"(?i)(?:/|\\)users(?:/|\\)",
    "email": rb"(?i)(?<![a-z0-9_.+%-])[a-z0-9_.+%-]{1,64}@[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}",
    "UUID or device ID": rb"(?i)(?<![a-f0-9])[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}(?![a-f0-9])"
                         rb"|(?<![a-f0-9])[a-f0-9]{8}-[a-f0-9]{16}(?![a-f0-9])",
    "legacy device ID": rb"(?i)\b(?:udid|device[_ -]?id)\b[^\n]{0,12}\b[a-f0-9]{40}\b",
    "team setting": rb"(?i)(?:development_team|teamidentifier|team[_ -]?id|team-identifier)"
                    rb"(?:\[sdk=[^\]]+\])?[\s\"':=<>-]{1,24}[a-z0-9]{10}\b",
    "team identifier": rb"(?<![a-zA-Z0-9_])(?!SHA256SUMS\b)(?=[A-Z0-9]{0,9}[0-9])(?=[A-Z0-9]{0,9}[A-Z])[A-Z0-9]{10}(?![a-zA-Z0-9_])",
    "shared IP": rb"(?<![0-9])100\.(?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])(?:\.[0-9]{1,3}){2}(?![0-9])",
    "overlay IPv6": rb"(?i)fd7a:115c:" rb"a1e0:",
    "overlay name": rb"(?i)[a-z0-9-]+\.ts\.net\b",
    "signing material": rb"(?i)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|\.build/(?:local)/[^\s]+\.sh\b",
    "credential": rb"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[a-zA-Z0-9_]{30,})\b",
}
CHECKS = {rule: re.compile(pattern) for rule, pattern in PATTERNS.items()}


def inspect(label, data):
    # Include UTF-16 strings embedded in property lists and executables.
    for candidate in (data, data.replace(b"\0", b"")) if b"\0" in data else (data,):
        for rule, pattern in CHECKS.items():
            for match in pattern.finditer(candidate):
                # Objective-C method encoding and Swift CryptoKit type reference,
                # not bare IDs. Require the surrounding runtime metadata too.
                prefix = candidate[max(0, match.start() - 32):match.start()]
                if rule == "team identifier" and (
                    (prefix.endswith(b"@0:") and match.group() == b"8Q16" + b"Q24Q32")
                    or (prefix.endswith(b"HashedAuthenticationCodeV ") and match.group() == b"AA6" + b"SHA256V")
                ):
                    continue
                raise ValueError(f"{label}: {rule}")


def validate_path(name, label):
    path = PurePosixPath(name)
    inspect(label, name.encode())
    if path.is_absolute() or ".." in path.parts or "\\" in name or any(
        part in {".git", ".build", "xcuserdata", ".DS_Store", ".env"} for part in path.parts
    ) or name.lower().endswith((".p12", ".pfx", ".mobileprovision", ".provisionprofile", ".key",
                                ".cer", ".pem", ".der", ".local.xcconfig", ".xcuserstate", ".dsym")):
        raise ValueError(f"{label}: unsafe file")


def tracked():
    names = subprocess.check_output(["git", "ls-files", "-z"], cwd=ROOT).decode().split("\0")[:-1]
    if not names:
        raise ValueError("No tracked files")
    for number, name in enumerate(names):
        validate_path(name, f"tracked path {number}")
        path = ROOT / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Not a regular tracked file at {number}")
        inspect(name, path.read_bytes())
        if name.endswith(".jar"):
            artifact(path)
    print(f"Privacy audit passed for {len(names)} tracked files")


def artifact(path):
    validate_path(path.name, "release filename")
    if path.is_symlink() or not path.is_file():
        raise ValueError("Unexpected release entry")
    if path.suffix not in {".ipa", ".zip", ".jar", ".apk", ".aab"}:
        inspect(path.name, path.read_bytes())
        return
    with zipfile.ZipFile(path) as archive:
        seen = set()
        inspect(path.name, archive.comment)
        for item in archive.infolist():
            validate_path(item.filename, "archive member")
            if item.filename in seen or stat.S_ISLNK(item.external_attr >> 16):
                raise ValueError("Duplicate or symbolic archive member")
            seen.add(item.filename)
            inspect(item.filename, item.extra + item.comment)
            inspect(item.filename, archive.read(item))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifacts", nargs="*", type=Path)
    args = parser.parse_args()
    tracked()
    for path in args.artifacts:
        artifact(path)
        print("Privacy audit passed for", path.name)
