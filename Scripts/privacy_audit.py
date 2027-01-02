#!/usr/bin/env python3
"""Reject personal records and signing material without printing matching bytes."""

import argparse
import hashlib
import ipaddress
import struct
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
    "relay hostname": rb'(?im)^\s*hostname\s*=\s*["\x27](?!relay\.example\.com["\x27])[^"\x27\r\n]+',
    "device hostname": rb'(?i)["\x27](?!(?:-?test|desk|host|lab|mac|other|study|viewer|example|workstation)\.local\b)'
                       rb'[a-z0-9-]+\.local\.?["\x27]',
    "signing material": rb"(?i)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|\.build/(?:local)/[^\s]+\.sh\b",
    "credential": rb"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[a-zA-Z0-9_]{30,})\b",
}
CHECKS = {rule: re.compile(pattern) for rule, pattern in PATTERNS.items()}


# Rust's linked copies of webpki-roots include DER subject names with
# public CA contact and registration fields. Pin the precise source bytes
# with 12 bytes before and 4 after the match. Never exempt a whole library.
CA_FIELDS = {
    "465680bb0bb78318bdf80d8a860f606d",
    "f4bd0601b0200719a06ab407906cafa8",
    "00eb662664cc3c1a417397c6a86a5b37",
    "1a7b6a5af66c37b2c0856f4ea1982e9a",
    "0c9fd65f2027f04261cae7a2e3af0cd9",
    "01347be4b4ca398ed59ba0c2c21885e7",
}
ASSEMBLY_CREDIT = "46434cca93b7ebb58778f471b7f6069230ab252ea6175d60cd2c5afaa51c295f"
IPV4 = re.compile(rb"(?<![a-zA-Z0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9.])")
# Restrict this scan to global unicast syntax. A bare :: in Rust code,
# multicast masks and Python slices must not become network identifiers.
IPV6 = re.compile(rb"(?i)(?<![a-z0-9_:.])[23][0-9a-f]{3}:[0-9a-f:.]{2,40}(?![a-z0-9_])")
UTF16 = re.compile(rb"(?:[\t\r\n -~]\0){5,}|(?:\0[\t\r\n -~]){5,}")


def page_hashes(data):
    """Mach-O CodeDirectory page digests are arbitrary binary bytes.
    Keep scanning bundle IDs, signer information and all other metadata.
    """
    if not data.startswith(b"\xcf\xfa\xed\xfe"):
        return
    commands, = struct.unpack_from("<I", data, 16)
    offset = 32
    for _ in range(commands):
        command, size = struct.unpack_from("<II", data, offset)
        if size < 8 or offset + size > len(data):
            raise ValueError("Invalid binary command")
        if command == 0x1D:  # LC_CODE_SIGNATURE
            start, length = struct.unpack_from("<II", data, offset + 8)
            magic, total, count = struct.unpack_from(">III", data, start)
            if magic != 0xFADE0CC0 or total > length or start + length > len(data):
                raise ValueError("Invalid signature")
            for i in range(count):
                relative, = struct.unpack_from(">I", data, start + 16 + 8 * i)
                directory = start + relative
                kind, n = struct.unpack_from(">II", data, directory)
                if kind != 0xFADE0C02:
                    continue
                first, pages = struct.unpack_from(">I8xI", data, directory + 16)
                end = first + pages * data[directory + 36]
                if 40 <= first <= end <= n <= total - relative:
                    yield range(directory + first, directory + end)
        offset += size


def machine_code(data, *, instructions_only=False):
    """Identify binary instruction, bytecode and encoded metadata ranges."""
    if data.startswith(b"\x7fELF\x02\x01"):
        start, = struct.unpack_from("<Q", data, 40)
        size, count = struct.unpack_from("<HH", data, 58)
        for index in range(count):
            _, kind, flags, _, offset, length = struct.unpack_from("<IIQQQQ", data, start + index * size)
            if kind == 1 and flags & 4 and offset + length <= len(data):
                yield range(offset, offset + length)
    if data.startswith(b"dex\n"):
        # DEX code, encoded debug info and annotation indices live in
        # distinct regions from string_data. Recheck all strings below.
        offset, = struct.unpack_from("<I", data, 52)
        count, = struct.unpack_from("<I", data, offset)
        entries = [struct.unpack_from("<HxxII", data, offset + 4 + i * 12) for i in range(count)]
        kinds = (0x2001,) if instructions_only else (0x2001, 0x2003, 0x2004)
        for (kind, _, start), (_, _, end) in zip(entries, entries[1:]):
            if kind in kinds and start < end <= len(data):
                yield range(start, end)


def dex_records(data):
    count, start = struct.unpack_from("<II", data, 56)
    for i in range(count):
        pos, = struct.unpack_from("<I", data, start + i * 4)
        for _ in range(5):
            pos += 1
            if data[pos - 1] < 128:
                break
        else:
            raise ValueError("Invalid DEX string length")
        yield pos, data[pos:data.index(b"\0", pos)]


def dex_strings(data):
    for _, value in dex_records(data):
        yield value


# Compose compiler source information has a list of line@offsetLlength
# entries. Only exempt the numeric offset and length in a matching complete
# DEX string. A team-like value elsewhere in that string is still checked.
COMPOSE_SOURCE = re.compile(
    rb"(?:CC?(?:\([^()]*\))?(?:P\([^()]*\))?)?"
    rb"\*?\d+@\d+L\d+(?:,\*?\d+@\d+L\d+)*(?::[A-Za-z0-9_.]+\.kt#[a-z0-9]+)?"
)


def compose_spans(data):
    raw, strings = set(), set()
    cursor = 0
    for pos, value in dex_records(data):
        if b"@" in value and COMPOSE_SOURCE.fullmatch(value):
            for part in re.finditer(rb"(?<=@)\d+L\d+(?=,|:|$)", value):
                raw.add(pos + part.start())
                strings.add(cursor + part.start())
        cursor += len(value) + 1
    return raw, strings


def inspect(label, data):
    native = data.startswith((b"\x7fELF", b"\xcf\xfa\xed\xfe", b"!<arch>\n"))
    executable = tuple(machine_code(data))
    dex = data.startswith(b"dex\n")
    source = compose_spans(data) if dex else (set(), set())
    digests = tuple(page_hashes(data))
    # Avoid forming new strings by removing unrelated binary padding.
    def candidates():
        yield data
        if data.startswith(b"dex\n"):
            yield b"\n".join(dex_strings(data))
        if b"\0" in data:
            yield b"\n".join(m.group().replace(b"\0", b"") for m in UTF16.finditer(data))

    for index, candidate in enumerate(candidates()):
        for m in IPV4.finditer(candidate):
            try:
                address = ipaddress.IPv4Address(m.group().decode("ascii"))
            except ValueError:
                continue
            if address.is_global and not address.is_multicast:
                raise ValueError(f"{label}: public IP")
        for m in IPV6.finditer(candidate):
            try:
                address6 = ipaddress.IPv6Address(m.group().rstrip(b".").decode("ascii"))
            except ValueError:
                continue
            if address6.is_global:
                raise ValueError(f"{label}: public IPv6")
        for rule, pattern in CHECKS.items():
            for match in pattern.finditer(candidate):
                start, end = match.span()
                prefix = candidate[max(0, start - 32):start]
                if candidate is data and any(start in r and end - 1 in r for r in digests):
                    continue
                if dex and rule == "team identifier" and index < 2 and start in source[index]:
                    continue
                # An invoke-direct instruction (35c) occupies six bytes and
                # can coincidentally spell an address. Never exempt DEX
                # string data, metadata candidates or source files.
                if (dex and candidate is data and rule == "email" and end - start == 6
                        and match.group().startswith(b"p@") and start % 2 == 0
                        and struct.unpack_from("<H", data, start + 2)[0] < struct.unpack_from("<I", data, 88)[0]
                        and any(start in r and end - 1 in r for r in machine_code(data, instructions_only=True))):
                    continue
                if native and candidate is data:
                    # LLVM can merge adjacent, length-delimited Rust literals.
                    if (rule == "team identifier" and prefix.endswith(b"PEM headers disallowed by ")
                            and match.group() == b"RFC7468" + b"PEM" and data[end:end + 19] == b" type label invalid"):
                        continue
                    if (rule == "overlay name" and match.group() == b"-" + b".ts.net"
                            and data[start - 3:start] == b"\x19\x32\x0a" and data[end:end + 2] == b"\x07\x08"):
                        continue
                if native and candidate is data and rule in ("team identifier", "email"):
                    if hashlib.sha256(data[max(0, start - 12):end + 4]).hexdigest()[:32] in CA_FIELDS:
                        continue
                    if (rule == "email" and prefix.endswith((b"CRYPTOGAMS by <", b"version by <"))
                            and data[end:end + 2] == b">\0"
                            and hashlib.sha256(match.group()).hexdigest() == ASSEMBLY_CREDIT):
                        continue
                if rule == "team identifier" and (
                    (prefix.endswith(b"@0:") and match.group() == b"8Q16" + b"Q24Q32")
                    or (prefix.endswith(b"HashedAuthenticationCodeV ") and match.group() == b"AA6" + b"SHA256V")
                    or (native and prefix.rstrip(b"\0").endswith(b"secp521r1")
                        and match.group() == b"X25519" + b"X448")
                    or (candidate is data and any(start in r and end - 1 in r for r in executable))
                ):
                    continue
                raise ValueError(f"{label}: {rule}")


def validate_path(name, label):
    path = PurePosixPath(name)
    inspect(label, name.encode())
    if path.parts[:2] == ("Deploy", "iroh-relay") and (
            len(path.parts) != 3 or path.name not in {
                ".dockerignore", "Dockerfile", "README.md", "config.toml.example",
                "docker-compose.yml", "iroh-relay.service.example", "relay.sh",
                ".env.example", "configure.py", "haproxy.cfg", "health.sh",
            }):
        raise ValueError(f"{label}: private relay file")
    if path.is_absolute() or ".." in path.parts or "\\" in name or any(
        part in {".git", ".build", "xcuserdata", ".DS_Store", ".env"} for part in path.parts
    ) or name.lower().endswith((".p12", ".pfx", ".mobileprovision", ".provisionprofile", ".key",
                                ".jks", ".keystore", "signing.local.properties",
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
