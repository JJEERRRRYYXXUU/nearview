#!/usr/bin/env python3
"""Validate the portable x64 release without running an untrusted executable."""
from pathlib import Path
import hashlib
import re
import struct
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
APP = "nearview-host-windows.exe"
DOCUMENTS = {
    "iroh-BSD3": "THIRD_PARTY/iroh-BSD3",
    "LICENSE": "LICENSE", "NOTICE": "NOTICE", "SECURITY.md": "SECURITY.md",
    "README.md": "Apps/WindowsHost/README.md", "WINDOWS_LICENSES.md": "docs/WINDOWS_LICENSES.md",
}


def require(value, message):
    if not value:
        raise ValueError(message)


def check_binary(data):
    require(len(data) > 4096 and data.startswith(b"MZ"), "Missing executable")
    pe = struct.unpack_from("<I", data, 60)[0]
    require(pe + 128 < len(data) and data[pe:pe+4] == b"PE\0\0", "Missing PE signature")
    require(struct.unpack_from("<H", data, pe + 4)[0] == 0x8664, "Not x86-64")
    require(struct.unpack_from("<H", data, pe + 24)[0] == 0x20B, "Not PE32+")
    require(struct.unpack_from("<H", data, pe + 24 + 68)[0] == 2, "Expected a native GUI subsystem")
    for api in [b"SendInput", b"CreateDXGIFactory1", b"MFStartup", b"CryptProtectData", b"Shell_NotifyIconW"]:
        require(api + b"\0" in data, "Missing native API " + api.decode())
    require((ROOT / "Core/Support.txt").read_bytes().strip() in data, "Missing support page")
    for label in (b"WebView2Loader.dll", b"node.dll", b"electron.exe", b"libwinpthread-1.dll",
                  b"vcruntime140.dll", b"vcruntime140_1.dll", b"msvcp140.dll"):
        require(label.lower() + b"\0" not in data.lower(), "Unexpected runtime dependency")
    for candidate in (data, data.replace(b"\0", b"")):
        require(not re.search(rb"(?i)(?:[/\\]Users[/\\]|github_pat_[a-z0-9_]{30,}|ghp_[a-z0-9]{32,})", candidate),
                "Unexpected build path or token")
    return hashlib.sha256(data).hexdigest()


def check(archive):
    with zipfile.ZipFile(archive) as source:
        expected = set(DOCUMENTS) | {APP, "THIRD_PARTY.txt"}
        require(len(source.infolist()) == len(expected) and set(source.namelist()) == expected, "Unexpected ZIP contents")
        require(all(f.file_size <= 128 << 20 and f.external_attr >> 28 != 10 for f in source.infolist()),
                "Oversized or symbolic archive member")
        require(source.testzip() is None, "Damaged archive")
        for name, path in DOCUMENTS.items():
            require(source.read(name).replace(b"\r\n", b"\n") == (ROOT / path).read_bytes().replace(b"\r\n", b"\n"),
                    "Missing or stale " + name)
        notes = source.read("THIRD_PARTY.txt")
        require(b"opus-pure " in notes and b"iroh " in notes and b"ring " in notes, "Incomplete notices")
        print("Windows x64 native GUI and notices verified. Executable SHA-256", check_binary(source.read(APP)))


if __name__ == "__main__":
    check(sys.argv[1])
