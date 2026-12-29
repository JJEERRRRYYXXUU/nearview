"""Validate the production example without using any operator configuration."""

from configparser import ConfigParser
from pathlib import Path
import re
import subprocess
import unittest

try:
    import tomllib
except ImportError:  # macOS system Python
    tomllib = None

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "Deploy/iroh-relay"


def example(text):
    if tomllib is not None:
        return tomllib.loads(text)
    # Support older system Pythons for this deliberately small TOML subset.
    import json
    cfg = section = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line == "[tls]" and "tls" not in cfg:
            section = cfg["tls"] = {}
        else:
            key, value = line.split(" = ", 1)
            if not re.fullmatch("[a-z_]+", key) or key in section:
                raise ValueError("Unexpected example field")
            section[key] = json.loads(value)
    return cfg


class RelayKit(unittest.TestCase):
    def test_pinned_relay_config(self):
        cfg = example((KIT / "config.toml.example").read_text())
        self.assertEqual(cfg, {
            "enable_relay": True, "http_bind_addr": "0.0.0.0:80",
            "enable_quic_addr_discovery": True, "min_protocol_version": "iroh-relay-v3",
            "enable_metrics": False,
            "tls": {
                "https_bind_addr": "0.0.0.0:443", "quic_bind_addr": "0.0.0.0:3478",
                "hostname": "relay.example.com", "cert_mode": "LetsEncrypt",
                "cert_dir": "/var/lib/iroh-relay", "prod_tls": True,
                "contact": "REPLACE_WITH_ACME_EMAIL",
            },
        })
        self.assertIn("3478", (ROOT / "Core/nearview-core/src/p2p/address.rs").read_text())

    def test_private_runtime_files_stay_out_of_build_context(self):
        self.assertEqual((KIT / ".dockerignore").read_text().splitlines(), ["*", "!Dockerfile", "!relay.sh"])
        self.assertIn("Deploy/iroh-relay/config.toml", (ROOT / ".gitignore").read_text().splitlines())
        script = KIT / "relay.sh"
        subprocess.run(["sh", "-n", script], check=True)
        body = script.read_text()
        for token in ["test -s", "test -r", "REPLACE_WITH_ACME_EMAIL", "--config-path", "--resolve", "/healthz"]:
            self.assertIn(token, body)
        self.assertNotIn("--insecure", body)

    def test_nonroot_compose_and_state(self):
        docker = (KIT / "Dockerfile").read_text()
        compose = (KIT / "docker-compose.yml").read_text()
        for value in ["--locked", "--version '=1.7.0'", "--features server", "USER 10001:10001",
                      "HEALTHCHECK", 'VOLUME ["/var/lib/iroh-relay"]']:
            self.assertIn(value, docker)
        self.assertEqual(set(re.findall(r'- "(\d+:\d+/\w+)"', compose)),
                         {"80:80/tcp", "443:443/tcp", "3478:3478/udp"})
        for value in ['user: "10001:10001"', "cap_drop: [ALL]", "no-new-privileges:true",
                      "read_only: true", "create_host_path: false", "relay-state:/var/lib/iroh-relay",
                      "healthcheck:", '"/usr/local/bin/relay", "health"']:
            self.assertIn(value, compose)

    def test_systemd_capability_boundary(self):
        unit = ConfigParser()
        unit.read(KIT / "iroh-relay.service.example")
        service = unit["Service"]
        self.assertEqual(service["User"], "iroh-relay")
        self.assertEqual(service["StateDirectory"], "iroh-relay")
        self.assertEqual(service["ProtectSystem"], "strict")
        self.assertTrue(service.getboolean("NoNewPrivileges"))
        self.assertTrue(service.getboolean("PrivateDevices"))
        for option in ("AmbientCapabilities", "CapabilityBoundingSet"):
            self.assertEqual(service[option], "CAP_NET_BIND_SERVICE")
