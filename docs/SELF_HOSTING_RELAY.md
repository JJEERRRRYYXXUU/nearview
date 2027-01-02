# Run a Nearview relay

Allow about five minutes to configure a Linux server with Docker Engine, Compose, Python 3 and a DNS name. The first Rust build, DNS propagation and certificate issuance can take longer. Use a dedicated server with current security updates. Plan for bandwidth charges.

## Prepare the server

Point one DNS A record directly at the server. Use DNS-only mode. Keep AAAA records off until IPv6 has been tested. Apply the following inbound rules to both the cloud firewall and the host. Allow outbound DNS and HTTPS. Restrict administrator access and leave metrics closed.

| Port | What reaches it |
| --- | --- |
| 443/tcp | HAProxy passes TLS straight through to iroh for HTTPS, WebSockets and ACME validation. |
| 3478/udp | iroh 1.7.0 QUIC address discovery (QAD). This uses the familiar STUN port with a different protocol. A conventional STUN server cannot answer these packets. |
| 80/tcp | The relay’s plain HTTP captive-portal check at `/generate_204`. |

Copy only the [deployment directory](../Deploy/iroh-relay) from a reviewed revision. Run these commands there.

```sh
umask 077
cp .env.example .env
vi .env
python3 -B configure.py
```

Set `RELAY_HOST` to the bare name and `ACME_CONTACT` to the monitored address for certificate notices. The helper creates a private `config.toml` once. Edit that file directly for subsequent changes. Keep it, the environment file and the certificate volume private.

**Choose admission before starting.** Upstream admits any endpoint by default. For private use, enable `access.allowlist` near the top of the generated file with full endpoint IDs for both ends from a trusted enrollment process. The short IDs in Nearview’s verification sheets are unsuitable. If you cannot obtain the full IDs, keep the listener restricted by your firewall. For a community relay, review the example limits and set bandwidth alerts before exposing it.

```sh
sudo chown 10001:10001 config.toml
sudo chmod 0600 config.toml
sudo docker compose config --quiet
sudo docker compose up --build -d
sudo docker compose ps
```

The [Compose stack](../Deploy/iroh-relay/docker-compose.yml) runs two unprivileged containers. The [proxy](../Deploy/iroh-relay/haproxy.cfg) accepts TCP while the official server obtains and renews the Let’s Encrypt certificate. Only the relay can read the certificate volume. Keep that volume across updates. A second TLS terminator would interfere with validation. See [HAProxy TCP mode](https://docs.haproxy.org/3.2/configuration.html#4-mode) and the [pinned server](https://docs.rs/crate/iroh-relay/1.7.0/source/).

## Check and connect

1. Wait for a healthy relay. From another network run `sh health.sh relay.example.com` with your own name. The [script](../Deploy/iroh-relay/health.sh) checks certificate trust, HTTPS health and ping. If it fails, check DNS, the clock, firewall rules, port conflicts and private configuration ownership. Keep logs local.
2. Choose **Anywhere → Relay Settings → Custom Relays**. Enter the bare HTTPS origin, for example `https://relay.example.com`. Use **Test Relays** and save when prompted. Keep both ends on the same reviewed list. A successful HTTPS probe alone cannot establish UDP reachability or permission to relay.
3. Generate a fresh pairing code, scan or paste it on the viewer, and compare both fingerprints before approving. Start an attended share with a harmless display. Test from another network. When a direct path works, Nearview can prefer it. Check for **Custom Relay** during a relay-only trial, then stop the share.

The relay sees endpoint and traffic metadata. End-to-end QUIC encryption protects the session contents. For key rotation, additional regions and systemd, see the [operator notes](../Deploy/iroh-relay/README.md) and [security boundary](../SECURITY.md#network-boundary).
