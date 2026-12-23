#!/usr/bin/env bash
# nixos-exporter-serve.sh — answer one nixos-exporter HTTP request
#
# socat forks this per connection (observability/nixos-exporter.nix). It
# only serves the file nixos-exporter-collect.sh writes; it never computes
# anything (issue #112). Before the first collection it answers 503, so the
# scrape reports the exporter as down instead of serving made-up values.
set -uo pipefail

METRICS_FILE="${EXPORTER_METRICS_FILE:-/var/lib/nixos-exporter/metrics.prom}"

# Read the request (up to the blank line) before answering: closing with
# unread input makes the kernel reset the connection.
while IFS= read -r -t 2 line; do
  [[ -z "${line%$'\r'}" ]] && break
done

if [[ -r "$METRICS_FILE" ]]; then
  printf 'HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nConnection: close\r\n\r\n'
  cat "$METRICS_FILE"
else
  printf 'HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n'
  echo "# nixos-exporter: metrics not collected yet"
fi
