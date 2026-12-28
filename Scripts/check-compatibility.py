#!/usr/bin/env python3
"""Cross the working tree with the actual v0.1.0 libraries locally. No fetching or checkout."""

import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODULES = ("SharedProtocol", "MediaCore", "InputCore", "TransportCore", "HostCore", "ClientCore", "Verification")


def build(folder, product, current):
    environment = os.environ.copy()
    environment.pop("NEARVIEW_OUT", None)
    subprocess.run(
        [sys.executable, "-B", "Scripts/build-local.py", "NearviewLab"],
        cwd=folder, env=environment, check=True,
    )
    objects = folder / ".build/native"
    subprocess.run([
        "swiftc", "-swift-version", "5", "-O", "-parse-as-library",
        "-module-cache-path", folder / ".build/MacCache",
        "-target", platform.machine() + "-apple-macosx14.0", "-I", objects,
        *(["-D", "CURRENT_PEER"] if current else []),
        ROOT / "Tests/Fixtures/Compatibility/Peer.swift",
        *(objects / (name + ".o") for name in MODULES),
        "-o", product,
    ], cwd=folder, check=True)


def run_pair(host, viewer, codec):
    peers = []

    def start(binary, role):
        process = subprocess.Popen([binary, role, codec], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        peers.append(process)
        return process

    def send(process, line):
        if not line.endswith(b"\n"):
            raise RuntimeError("Incomplete compatibility exchange")
        process.stdin.write(line)
        process.stdin.flush()

    def timeout(*_):
        raise TimeoutError("Timed out waiting for the local peers")

    original = signal.signal(signal.SIGALRM, timeout)
    signal.alarm(25)
    try:
        h, v = start(host, "host"), start(viewer, "viewer")
        # Forward ephemeral certificate labels and the random local port only in memory.
        send(h, v.stdout.readline(128))
        send(v, h.stdout.readline(128))
        send(v, h.stdout.readline(16))
        if v.stdout.readline(16) != b"done\n":
            raise RuntimeError("Viewer rejected the stream")
        send(h, b"finish\n")
        if h.stdout.readline(16) != b"confirmed\n":
            raise RuntimeError("Host did not confirm the stream")
        send(v, b"finish\n")
        if any(p.wait(timeout=5) for p in peers):
            raise RuntimeError("Peer failed to finish")
        print(f"{host.name} host → {viewer.name} viewer · {codec} · 60 hardware frames · view only · v1 counters")
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, original)
        for p in peers:
            if p.poll() is None:
                p.kill()
            p.wait()
            p.stdin.close()
            p.stdout.close()


def main():
    def commit(ref):
        return subprocess.check_output(["git", "rev-parse", "--verify", ref + "^{commit}"], cwd=ROOT).strip()

    baseline = commit("v0.1.0")
    if baseline != commit("0dbb6f8d"):
        raise RuntimeError("Unexpected baseline tag")
    (ROOT / ".build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / ".build", prefix="versions-") as temp:
        folder = Path(temp)
        archive = subprocess.check_output(
            ["git", "archive", baseline, "Sources", "Scripts/build-local.py"], cwd=ROOT
        )
        subprocess.run(["tar", "-xf", "-", "-C", folder], input=archive, check=True)
        old, current = folder / "v0.1.0", folder / "working"
        build(folder, old, current=False)
        build(ROOT, current, current=True)
        for host, viewer in ((old, current), (current, old)):
            for codec in ("h264", "hevc"):
                run_pair(host, viewer, codec)


if __name__ == "__main__":
    main()
