#!/usr/bin/env python3
"""Exercise a separately installed 1.7.0 relay on loopback, without calling an ACME server."""

from contextlib import ExitStack
from http.client import HTTPConnection, HTTPSConnection
import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import time


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(binary):
    root = Path(__file__).resolve().parents[1]
    template = root / "Deploy/iroh-relay/config.toml.example"
    version = subprocess.check_output([binary, "--version"], text=True, timeout=5).strip()
    check(version == "iroh-relay 1.7.0", "Unexpected relay version")
    # In this version --dev rejects ACME with QAD after parsing the TLS
    # section and before spawning listeners or starting certificate issuance.
    parsed = subprocess.run([binary, "--config-path", template, "--dev"],
                            capture_output=True, timeout=5, text=True)
    check(parsed.returncode and "incompatible with cert_mode LetsEncrypt" in parsed.stderr,
          "Pinned server did not recognize the ACME configuration")
    (root / ".build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root / ".build", prefix="relay-smoke-") as folder:
        directory = Path(folder)
        (directory / "extensions.cnf").write_text(
            "[req]\ndistinguished_name=dn\nx509_extensions=leaf\n[dn]\n[leaf]\n"
            "subjectAltName=IP:127.0.0.1\nbasicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n")
        subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "1",
                        "-config", "extensions.cnf", "-subj", "/CN=localhost", "-keyout", "default.key",
                        "-out", "default.crt"], cwd=directory, check=True, timeout=15, capture_output=True)
        with ExitStack() as stack:
            ports = []
            for kind in (socket.SOCK_STREAM, socket.SOCK_STREAM, socket.SOCK_DGRAM):
                s = stack.enter_context(socket.socket(socket.AF_INET, kind))
                s.bind(("127.0.0.1", 0))
                ports.append(s.getsockname()[1])
        http, https, udp = ports
        local = template.read_text().replace('"LetsEncrypt"', '"Manual"')
        for old, port in zip([80, 443, 3478], ports):
            local = local.replace(f'"0.0.0.0:{old}"', f'"127.0.0.1:{port}"')
        local = local.replace('"/var/lib/iroh-relay"', '"."')
        check("0.0.0.0" not in local and '"LetsEncrypt"' not in local, "Unsafe smoke configuration")
        (directory / "local.toml").write_text(local)
        context = ssl.create_default_context(cafile=str(directory / "default.crt"))
        proc = subprocess.Popen([binary, "--config-path", "local.toml"], cwd=directory)
        try:
            for _ in range(100):
                check(proc.poll() is None, "Relay exited before startup")
                try:
                    with socket.create_connection(("127.0.0.1", https), timeout=0.2):
                        break
                except OSError:
                    time.sleep(0.05)
            for path in ["/healthz", "/ping"]:
                client = HTTPSConnection("127.0.0.1", https, timeout=3, context=context)
                client.request("GET", path)
                response = client.getresponse()
                check(response.status == 200, "Relay HTTPS check failed")
                data = response.read()
                if path == "/healthz":
                    info = json.loads(data)
                    check(info["status"] == "ok" and info["version"] == "1.7.0", "Unexpected relay status")
                client.close()
            client = HTTPConnection("127.0.0.1", http, timeout=3)
            client.request("GET", "/generate_204")
            check(client.getresponse().status == 204, "Captive portal check failed")
            client.close()
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as check_udp:
                try:
                    check_udp.bind(("127.0.0.1", udp))
                except OSError as exc:
                    import errno
                    check(exc.errno == errno.EADDRINUSE, "Cannot verify QAD socket")
                else:
                    raise RuntimeError("QAD is not listening")
            print(version, "parsed ACME, verified loopback TLS, health, ping, HTTP and QAD binding")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


if __name__ == "__main__":
    run(str(Path(sys.argv[1]).resolve()) if len(sys.argv) > 1 else "iroh-relay")
