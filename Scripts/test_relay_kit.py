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

    def test_proxy_passes_through_certificates_and_leaves_udp_direct(self):
        compose = (KIT / "docker-compose.yml").read_text()
        relay, proxy = compose.split("  proxy:", 1)
        self.assertIn('"3478:3478/udp"', relay)
        self.assertNotIn('"443:443/tcp"', relay)
        self.assertIn('"443:443/tcp"', proxy)
        self.assertIn("service_started", proxy)  # The proxy must start before ACME validation.
        self.assertRegex(proxy, r"haproxy:3[.]2[.]\d+-alpine@sha256:[0-9a-f]{64}")
        self.assertIn("mode tcp", (KIT / "haproxy.cfg").read_text())
        self.assertIn("server upstream relay:443", (KIT / "haproxy.cfg").read_text())
        subprocess.run(["sh", "-n", KIT / "health.sh"], check=True)
        for bad in ("", "-k", "bad/path", "https://relay.example.com", "bad..name"):
            self.assertEqual(subprocess.run(["sh", KIT / "health.sh", bad], capture_output=True).returncode, 2)

    def test_public_health_script_checks_both_routes_without_contacting_a_server(self):
        import os
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            curl = root / "curl"
            curl.write_text("#!/bin/sh\nfor arg do echo \"$arg\" >> calls; done\nprintf %s \"$STATUS\"\n")
            curl.chmod(0o700)
            check = ["sh", KIT / "health.sh", "relay.example.com"]
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], STATUS="200")
            subprocess.run(check, env=env, check=True, capture_output=True, cwd=tmp)
            calls = (root / "calls").read_text().splitlines()
            self.assertEqual([arg for arg in calls if arg.startswith("https://")],
                             ["https://relay.example.com/healthz", "https://relay.example.com/ping"])
            self.assertNotIn("--insecure", calls)
            self.assertNotIn("-k", calls)
            env["STATUS"] = "503"
            self.assertEqual(subprocess.run(check, env=env, capture_output=True, cwd=tmp).returncode, 1)

    def test_single_use_private_configuration(self):
        import runpy
        render = runpy.run_path(str(KIT / "configure.py"))["render"]
        template = (KIT / "config.toml.example").read_text()
        name = "example" + ".org"
        mail = "operator" + "@" + name
        env = "RELAY_HOST=" + name + "\nACME_CONTACT=" + mail
        cfg = example(render(env, template))
        self.assertEqual(cfg["tls"]["hostname"], name)
        self.assertEqual(cfg["tls"]["contact"], mail)
        for invalid in ((KIT / ".env.example").read_text(), env + "\n" + env, env + '"',
                        env.replace(name, "$(date)"), env + "\naccess.allowlist=[]"):
            with self.assertRaises(ValueError):
                render(invalid, template)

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
