#!/bin/sh
# Use from a separate network. Never disable certificate or DNS verification.
set -eu
[ "$#" = 1 ] || { echo "Usage: sh health.sh relay.example.com" >&2; exit 2; }
case "$1" in ""|-*|.*|*.|*..*|*[!a-zA-Z0-9.-]*) echo "Expected a bare DNS name" >&2; exit 2 ;; esac
for path in healthz ping; do
    status=$(curl -q --proto '=https' --noproxy '*' --silent --show-error --max-time 8 \
        --output /dev/null --write-out '%{http_code}' "https://$1/$path")
    [ "$status" = 200 ] || { echo "Unexpected HTTPS response at /$path" >&2; exit 1; }
done
echo "Both HTTPS checks passed. Verify UDP and relay access in a real session."
