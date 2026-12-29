FROM rust:1.95.0-bookworm AS builder
RUN cargo install --locked --version '=1.7.0' --no-default-features \
    --features server,tls-ring --root /out iroh-relay \
    && /out/bin/iroh-relay --version | grep -Fx 'iroh-relay 1.7.0'

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 relay \
    && useradd --uid 10001 --gid relay --home-dir /var/lib/iroh-relay --no-create-home --shell /usr/sbin/nologin relay \
    && install -d -m 0700 -o relay -g relay /var/lib/iroh-relay \
    && install -d /etc/iroh-relay
COPY --from=builder /out/bin/iroh-relay /usr/local/bin/iroh-relay
COPY --chmod=0755 relay.sh /usr/local/bin/relay
USER 10001:10001
EXPOSE 80/tcp 443/tcp 3478/udp
VOLUME ["/var/lib/iroh-relay"]
HEALTHCHECK --interval=30s --timeout=8s --start-period=180s --retries=3 \
    CMD ["/usr/local/bin/relay", "health"]
ENTRYPOINT ["/usr/local/bin/relay"]
