#!/bin/sh
# With a missing --config-path, upstream would start with its defaults.
set -eu
config=/etc/iroh-relay/config.toml
test -f "$config" && test -s "$config" && test -r "$config" || {
    echo "A readable relay configuration is required." >&2
    exit 1
}
if grep -Eq 'REPLACE_WITH_ACME_EMAIL|relay\.example\.com' "$config"; then
    echo "Set the relay hostname and ACME contact before starting." >&2
    exit 1
fi
test -w /var/lib/iroh-relay
# A single DNS name, in the example's TOML syntax. Never source the file.
name=$(sed -n 's/^hostname *= *"\([a-zA-Z0-9.-]*\)" *$/\1/p' "$config")
test -n "$name"
case "$name" in *[!a-zA-Z0-9.-]*) exit 1 ;; esac
if [ "$#" -eq 1 ] && [ "$1" = health ]; then
    status=$(curl --silent --show-error --noproxy '*' --max-time 6 \
        --resolve "$name:443:127.0.0.1" --output /dev/null --write-out '%{http_code}' \
        "https://$name/healthz")
    test "$status" = 200
else
    test "$#" -eq 0
    exec /usr/local/bin/iroh-relay --config-path "$config"
fi
