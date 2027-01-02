# Nearview relay for iroh 1.7.0

Use one Linux VPS and one public DNS name per region. This kit builds the locked upstream server and puts an unprivileged HAProxy TCP frontend on port 443. The frontend leaves the TLS stream and ALPN intact. See the [short relay guide](../../docs/SELF_HOSTING_RELAY.md). It uses built-in Let’s Encrypt certificate issuance and renewal. No app credentials or screen contents belong on the server.

## Five-minute setup

Allow extra time for the initial build, DNS propagation and certificate issuance. Use a current Docker Engine and Compose v2 on a Linux VPS. Keep SSH access restricted. Point an A record at the VPS before starting. The template listens on IPv4. Publish AAAA only after adding and testing IPv6 listeners, including through your firewall and container network. Use direct DNS without a CDN or TLS-terminating proxy.

| Inbound | Purpose |
| --- | --- |
| `80/tcp` | Plain HTTP captive portal check at `/generate_204` |
| `443/tcp` | HTTPS relay connections, health, probes and ACME TLS-ALPN validation |
| `3478/udp` | QUIC address discovery (QAD) for NAT traversal |

Open these ports at the provider and on the host. Allow outbound DNS and HTTPS. The usual STUN port here carries iroh QAD. Both this configuration and Nearview’s custom map override the upstream UDP port 7842. A generic STUN service will not work. Keep metrics private.

1. Copy this **kit directory only** to a private directory on the VPS. Keep the source checkout and any operator files private.
2. Copy the environment example, edit both fields and run the setup helper with Python 3. Review the private admission options under [trust and capacity](#trust-and-capacity) before starting. The default upstream admission policy is open.

```sh
umask 077
cp .env.example .env
vi .env
python3 -B configure.py
sudo chown 10001:10001 config.toml
sudo chmod 0600 config.toml
sudo docker compose config --quiet
sudo docker compose up --build -d
sudo docker compose ps
```

3. Wait for healthy status. The health check verifies the certificate and the HTTPS `/healthz` response inside the container. Also verify the public path from a separate network. Substitute the deployed name in this example.

```sh
sh health.sh relay.example.com
```

4. On the host choose **Anywhere → Relay Settings → Custom Relays**, add the HTTPS origin and choose **Test Relays**. Save, generate a fresh code, scan it on the viewer and compare fingerprints before approving. Test both ends. A successful HTTP probe measures a round trip after TLS setup. It does not prove QAD reachability, relay admission or video delivery. Confirm **Custom Relay** in the session when a direct path is unavailable.

Both services run as UID/GID 10001. Only the relay sees the private configuration and state. The named volume contains private ACME account and certificate keys. Keep it across restarts and upgrades. Protect backups and never mount it into multiple running replicas. If your runtime remaps user IDs, adjust the private file ownership to the mapped service UID. Edit the private copy as an administrator and recreate the service after changes. Check DNS, clock, volume ownership, port conflicts and firewall rules before retrying issuance. Avoid repeated issuance attempts. Rebuild after upstream security updates and recheck version compatibility.

## Native systemd alternative

Use a dedicated Linux host with a recent systemd, Rust 1.91 or newer, a C toolchain, CA certificates and curl. Use the same private config preparation and DNS checks. Run one deployment method per host.

```sh
cargo install --locked --version '=1.7.0' --no-default-features --features server,tls-ring iroh-relay
sudo useradd --system --home-dir /var/lib/iroh-relay --no-create-home --user-group --shell /usr/sbin/nologin iroh-relay
sudo install -m 0755 "$HOME/.cargo/bin/iroh-relay" /usr/local/bin/iroh-relay
sudo install -D -m 0755 relay.sh /usr/local/libexec/nearview-relay
sudo install -D -m 0640 -o root -g iroh-relay config.toml /etc/iroh-relay/config.toml
sudo install -m 0644 iroh-relay.service.example /etc/systemd/system/iroh-relay.service
sudo systemd-analyze verify /etc/systemd/system/iroh-relay.service
sudo systemctl daemon-reload
sudo systemctl enable --now iroh-relay
sudo systemctl status iroh-relay
sudo -u iroh-relay /usr/local/libexec/nearview-relay health
```

The unit creates a private state directory and grants only the low-port binding capability. Keep any service logs local and time-limited.

## Multiple regions and failover

Give each server a distinct name and independent certificate cache. Replicate policy, including any access list. Relays need no shared application database. Connected clients and forwarding state live in memory. Avoid DNS round-robin or a load balancer that can split the two endpoints across unrelated backends under one name.

Configure the same ordered list on both sides. Nearview preserves the order for review, pairing and storage. iroh chooses a reachable home relay and can move between relays using path measurements. List position is not a strict priority. Both endpoints can still establish a direct path. With two or more origins, use v0.4 peers. A single origin retains the v0.3 invitation format.

For a planned failure drill, use test endpoints, an alternate healthy relay and a generated desktop. Stop one relay during an attended test. Check reachability, route recovery and fresh video, then restore it. Nearview temporarily removes a failed home for 30 seconds when there is another choice. A working direct path can continue. If a relay-only connection stalls, held inputs are released. The [same viewer on the same armed share](../../HUMAN_CHECKPOINTS.md#one-approval-and-five-returns) can receive a fresh Interactive grant after video resumes when **Keep Interactive across reconnects** is on. Otherwise the viewer returns in View Only. Keep the host’s Stop control visible throughout.

## Trust and capacity

Relay TLS terminates at the relay. For session data the relay forwards **end-to-end encrypted QUIC ciphertext**. The paired devices authenticate each other and retain the session keys. A relay can observe endpoint identifiers, IP addresses, packet sizes and timing, and can drop or delay traffic. It cannot authorize control or decrypt the desktop, audio or keystrokes. Treat QR codes, endpoints, server configuration and logs as sensitive. Nearview reports use route classes only.

**The default upstream admission policy is open.** Owning the server does not restrict who may consume its bandwidth. Before public use decide who may connect. For private admission, configure the commented `access.allowlist` with full iroh endpoint IDs from a trusted enrollment process, including both endpoints. The displayed short fingerprints cannot substitute for full IDs. Apply a firewall policy and usage alerts appropriate to the deployment. The optional per-client receive limits are bytes per second and burst bytes. Test them against peak traffic. Expose metrics only on a protected loopback interface.

## Local checks

Run `python3 -B -m unittest discover -s Scripts -p test_relay_kit.py` from the [project root](../../README.md). With the pinned server installed, `python3 -B Scripts/check-relay.py` validates the ACME schema and starts a separate loopback-only test with a temporary certificate. Pass paths to the server and HAProxy as the two positional arguments to include TCP passthrough in the loopback test. See the [protocol](../../PROTOCOL.md) and [attended checks](../../HUMAN_CHECKPOINTS.md) for session boundaries.
