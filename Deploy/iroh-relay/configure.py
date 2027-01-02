#!/usr/bin/env python3
"""Create a private relay configuration once. Never source .env or overwrite keys."""
import os
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent


def render(env, template):
    settings = {}
    for line in env.splitlines():
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep or key not in {"RELAY_HOST", "ACME_CONTACT"} or key in settings:
            raise ValueError("Use exactly the two keys from .env.example")
        settings[key] = value
    host = settings.get("RELAY_HOST", "").lower()
    contact = settings.get("ACME_CONTACT", "")
    def domain(name):
        labels = name.split(".")
        return (len(name) <= 253 and len(labels) > 1 and labels[-1].isalpha()
                and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part) for part in labels))
    if not domain(host) or host == "relay.example.com":
        raise ValueError("Set RELAY_HOST to a bare DNS name")
    account, sep, suffix = contact.partition("@")
    if not sep or not re.fullmatch(r"[a-zA-Z0-9_.+-]{1,64}", account) or not domain(suffix.lower()):
        raise ValueError("Set ACME_CONTACT to a monitored email address")
    return template.replace('"relay.example.com"', '"' + host + '"').replace('"REPLACE_WITH_ACME_EMAIL"', '"' + contact + '"')


def main():
    os.umask(0o077)
    try:
        source = HERE / ".env"
        if source.is_symlink() or not source.is_file() or source.stat().st_size > 4096:
            raise ValueError("Copy .env.example to .env first")
        config = render(source.read_text(), (HERE / "config.toml.example").read_text())
        with (HERE / "config.toml").open("x") as target:
            target.write(config)
    except FileExistsError:
        raise SystemExit("config.toml already exists. Edit it directly to retain admission rules.") from None
    except (OSError, ValueError):
        raise SystemExit("Check .env against .env.example and supply a DNS name and ACME email.") from None
    print("Created config.toml. Review access rules before starting Compose.")


if __name__ == "__main__":
    main()
