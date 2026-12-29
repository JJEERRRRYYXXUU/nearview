#!/usr/bin/env python3
"""Attended physical Nearview test. USB exchanges only public pins and test artifacts."""

import argparse
import ipaddress
import json
import os
import plistlib
import re
import secrets
import selectors
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build" / "wifi"
LAB = ROOT / ".build" / "native" / "nearview-lab"
REPORTS = ROOT / ".build" / "reports"


def check(value, why):
    if not value:
        raise RuntimeError(why)


def signing():
    override = os.environ.get("XCODE_XCCONFIG_FILE")
    if override:
        private = Path(override)
    else:
        choices = list((ROOT / "Apps/PhoneViewer").glob("*.local.xcconfig"))
        check(len(choices) == 1, "Choose the device configuration with XCODE_XCCONFIG_FILE")
        private = choices[0]
    settings = private.read_text()

    def setting(key):
        match = re.search(rf"^{key}\[sdk=iphoneos\*\]\s*=\s*([a-zA-Z0-9.-]+)\s*$", settings, re.M)
        check(match, "Missing local device signing override " + key)
        return match[1]

    base = setting("PRODUCT_BUNDLE_IDENTIFIER")
    check("." in base and not base.endswith(".checks"), "Use the regular phone ID for the local override")
    return setting("DEVELOPMENT_TEAM"), base


def stage(destination, generate=True, root=ROOT):
    for directory in ("Apps", "Sources", "Tests"):
        shutil.copytree(
            root / directory,
            destination / directory,
            ignore=shutil.ignore_patterns(".*", "__pycache__", "*.local.xcconfig", "AndroidViewer"),
        )
    (destination / "Scripts").mkdir()
    shutil.copyfile(root / "Scripts/project.py", destination / "Scripts/project.py")
    shutil.copyfile(root / "Package.swift", destination / "Package.swift")
    phone = destination / "Apps/PhoneViewer"
    shutil.copyfile(root / "Tests/Fixtures/Device/Application.swift", phone / "Application.swift")
    for name in ("Synthetic.swift", "Fidelity.swift", "TransientEnrollment.swift"):
        shutil.copyfile(root / "Sources/Verification" / name, phone / name)
    if generate:
        subprocess.run([sys.executable, "-B", "Scripts/project.py"], cwd=destination, check=True, timeout=30)


def build(device):
    team, base = signing()
    identifier = base + ".checks"
    data = BUILD / "DerivedData"
    log = BUILD / "build.log"
    print("Building the isolated physical viewer", flush=True)
    with tempfile.TemporaryDirectory(dir=BUILD) as temp, log.open("w") as output:
        stage(Path(temp))
        args = [
            "xcodebuild",
            "-project",
            "Nearview.xcodeproj",
            "-scheme",
            "NearviewPhone",
            "-sdk",
            "iphoneos",
            "-destination",
            f"id={device}",
            "-configuration",
            "Release",
            "-derivedDataPath",
            data,
            "-disableAutomaticPackageResolution",
            "-allowProvisioningUpdates",
            f"DEVELOPMENT_TEAM={team}",
            f"PRODUCT_BUNDLE_IDENTIFIER={identifier}",
            "INFOPLIST_KEY_CFBundleDisplayName=Nearview Checks",
            "CODE_SIGN_STYLE=Automatic",
            "CODE_SIGN_IDENTITY=Apple Development",
            "build",
        ]
        proc = subprocess.run(args, cwd=temp, timeout=360, stdout=output, stderr=subprocess.STDOUT)
        check(proc.returncode == 0, f"Device fixture build failed. Inspect {log}")
    app = data / "Build/Products/Release-iphoneos/NearviewPhone.app"
    info = plistlib.loads((app / "Info.plist").read_bytes())
    check(
        info["CFBundleIdentifier"] == identifier
        and info["DTPlatformName"] == "iphoneos"
        and info["CADisableMinimumFrameDurationOnPhone"]
        and info["NSLocalNetworkUsageDescription"]
        and info["CFBundleDisplayName"] == "Nearview Checks",
        "Wrong phone fixture",
    )
    subprocess.run(["codesign", "--verify", "--strict", app], check=True)
    ent = plistlib.loads(subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", app]))
    check(
        ent["application-identifier"] == team + "." + identifier and ent["get-task-allow"] is True,
        "Wrong team, bundle or development signature",
    )
    symbols = subprocess.check_output(["xcrun", "nm", "-u", app / info["CFBundleExecutable"]], text=True)
    for symbol in (
        "RequireHardwareAcceleratedVideoDecoder",
        "UsingHardwareAcceleratedVideoDecoder",
        "VTDecompressionSessionCreate",
        "sec_protocol_options_set_peer_authentication_required",
    ):
        check(symbol in symbols, "Missing " + symbol)
    return app


class Device:
    def __init__(self, device, interface):
        self.device = device
        self.runner = None
        self.interface = interface
        self.production = signing()[1]
        self.bundle = self.production + ".checks"

    def call(self, *args, optional=False, seconds=25):
        result = subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                *args,
                "--device",
                self.device,
                "--timeout",
                str(seconds),
                "--quiet",
            ],
            capture_output=True,
            timeout=seconds + 5,
        )
        if result.returncode:
            if optional:
                return False
            raise RuntimeError(result.stderr.decode(errors="replace")[:500] or "CoreDevice operation failed")
        return True

    def launch(self, *args, fresh=False, regular=False):
        options = ["--terminate-existing"] if fresh else []
        # Positional application arguments must follow all CoreDevice flags.
        cmd = [
            "xcrun",
            "devicectl",
            "device",
            "process",
            "launch",
            "--device",
            self.device,
            "--timeout",
            "20",
            "--quiet",
            *options,
            self.production if regular else self.bundle,
            *args,
        ]
        subprocess.run(cmd, check=True, timeout=25)

    def copy(self, send, local, remote, optional=False):
        src, dst = (local, remote) if send else (remote, local)
        ok = self.call(
            "copy",
            "to" if send else "from",
            "--domain-type",
            "appDataContainer",
            "--domain-identifier",
            self.bundle,
            "--source",
            src,
            "--destination",
            dst,
            optional=optional,
        )
        if ok and not send:
            local.chmod(0o600)
        return ok

    def read(self, remote, name, seconds=10):
        with tempfile.TemporaryDirectory(dir=BUILD) as temp:
            dst = Path(temp) / "item"
            end = time.monotonic() + seconds
            while True:
                if self.copy(False, dst, f"{remote}/{name}", optional=True):
                    return dst.read_text()
                if name != "failed" and self.copy(False, dst, f"{remote}/failed", optional=True):
                    failure = json.loads(dst.read_text())
                    print("Fixture stopped", failure, flush=True)
                    raise RuntimeError("Device check failed at " + failure["at"])
                if self.runner is not None and self.runner.poll() is not None:
                    raise RuntimeError("XCTest ended before the device checkpoint")
                if time.monotonic() >= end:
                    raise RuntimeError("Device timed out at " + name)
                time.sleep(0.4)

    def stream(self, kind, codec, remote, out, ip):
        out.mkdir(mode=0o700, parents=True)
        pin = self.read(remote, "viewer", seconds=75 if self.runner is not None else 20)
        check(re.fullmatch(r"[0-9A-F]{32}", pin), "Unexpected fixture identity")
        with subprocess.Popen(
            [LAB, "wifi-source"], cwd=out, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        ) as host:
            try:
                host.stdin.write(f"{ip} {pin} {codec} {kind}\n")
                host.stdin.flush()
                with selectors.DefaultSelector() as sel:
                    sel.register(host.stdout, selectors.EVENT_READ)
                    check(sel.select(15), "Host did not listen")
                    reply = host.stdout.readline()
                check(
                    re.fullmatch(r"[1-9][0-9]{0,4} [0-9A-F]{32}\n", reply),
                    "Host did not provide a port and pin",
                )
                with tempfile.TemporaryDirectory(dir=BUILD) as temp:
                    f = Path(temp) / "peer"
                    f.write_text(f"{ip} {reply}")
                    self.copy(True, f, remote + "/peer")
                print("Connecting. Allow Local Network on the phone if iOS prompts.", flush=True)
                connected = json.loads(self.read(remote, "connected", seconds=25))
                check(
                    connected["hardware"] == 1 and connected["gpu"] > 0,
                    "No hardware decode or GPU completion",
                )
                print(
                    "Authenticated over Wi-Fi. Hardware decode and Metal presentation verified.", flush=True
                )
                if kind == "background":
                    self.read(remote, "ready")
                    self.launch(regular=True)
                    try:
                        self.read(remote, "covered")
                    finally:
                        self.launch()
                limit = {"endurance": 210, "check": 212, "measure": 180}.get(kind, 20)
                host.wait(timeout=limit)
                data = json.loads(self.read(remote, "phone.json", seconds=15))
                for name in ("phone.json", "phone.jsonl", "report.md"):
                    self.copy(False, out / name, f"{remote}/{name}")
                check(host.returncode == 0, "Host integrity or hardware check failed")
                check(data["cleared"] and not data["invalid"] and not data["orderErrors"], "Bad phone check")
                print(
                    "Completed",
                    kind,
                    data["decoded"],
                    "decoded,",
                    data["presented"],
                    "shown,",
                    data["markers"],
                    "sent, max patch error",
                    data["patchMax"],
                    flush=True,
                )
            except (RuntimeError, subprocess.SubprocessError):
                for name in ("phone.jsonl", "failed"):
                    self.copy(False, out / name, f"{remote}/{name}", optional=True)
                raise
            finally:
                host.stdin.close()
                try:
                    host.wait(timeout=6)
                except subprocess.TimeoutExpired:
                    host.terminate()

    def address(self):
        ip = subprocess.check_output(["ipconfig", "getifaddr", self.interface], text=True).strip()
        check(private_ip(ip), "Expected an active private Wi-Fi IPv4 address")
        check(re.fullmatch(r"en[0-9]+", self.interface), "Invalid interface")
        ports = subprocess.check_output(["networksetup", "-listallhardwareports"], text=True)
        check("Hardware Port: Wi-Fi\nDevice: " + self.interface + "\n" in ports, "Expected Wi-Fi")
        return ip

    def run(self, kind, codec, output):
        ip = self.address()
        request = str(uuid.uuid4()).upper()
        print(kind, codec, output.name, flush=True)
        self.launch("nearview-check", request, kind, codec, fresh=True)
        if kind == "stop":
            self.stream("check", codec, f"Documents/{request}/first", output / "first", ip)
        self.stream(kind, codec, f"Documents/{request}/trial", output / "trial", ip)


def private_ip(ip):
    address = ipaddress.IPv4Address(ip)
    return any(
        address in ipaddress.ip_network(net) for net in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
    )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--device", required=True, help="Xcode hardware UDID")
    p.add_argument("--interface", default="en0")
    p.add_argument("--install", action="store_true")
    p.add_argument("--uninstall", action="store_true", help="Remove only the .checks fixture")
    p.add_argument("--run", choices=("check", "measure", "background", "endurance", "stop"))
    p.add_argument("--codec", choices=("h264", "hevc"), default="h264")
    a = p.parse_args()
    check(
        (a.install or a.run or a.uninstall) and not (a.uninstall and (a.install or a.run)), "Choose an action"
    )
    os.umask(0o077)
    BUILD.mkdir(parents=True, exist_ok=True)
    device = Device(a.device, a.interface)
    if a.uninstall:
        device.call("uninstall", "app", device.bundle)
        device.launch(regular=True)
        return
    if a.install:
        app = build(a.device)
        device.call("install", "app", app, seconds=80)
        print("Installed the isolated, development-signed checks.", flush=True)
    if a.run:
        out = REPORTS / ("wifi-" + a.codec + "-" + a.run + "-" + secrets.token_hex(4))
        device.run(a.run, a.codec + "_realtime", out)


if __name__ == "__main__":
    main()
