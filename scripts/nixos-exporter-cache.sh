#!/usr/bin/env bash
# nixos-exporter-cache.sh — slow-changing NixOS metrics for nixos-exporter
#
# Writes a Prometheus exposition fragment that the nixos-exporter collector
# (scripts/nixos-exporter-collect.sh) includes. Run hourly by nixos-exporter-cache.timer (observability/
# nixos-exporter.nix), never as a boot catch-up.
#
# It used to run `du -sb /nix/store` (4–10 minutes per run under
# CPUQuota=10%, up to 2 GB of memory; at boot it held "Startup finished"
# until 11 min) and `nix flake metadata` from /, where there is no flake, so
# it wrote "nixos_flake_inputs " with no value: invalid exposition that fails
# the whole scrape (issue #111). Now:
#   - store size: the Nix daemon's total NAR size of valid paths (seconds)
#   - flake inputs: nodes in the flake.lock this system was built from
# Every value is numeric; an unavailable source reports 0.
set -uo pipefail

CACHE_FILE="${EXPORTER_CACHE_FILE:-/var/cache/nixos-exporter/metrics}"
# The flake.lock the running system was built from (a store path, set by
# observability/nixos-exporter.nix); unset or unreadable reports 0.
FLAKE_LOCK="${NIXOS_FLAKE_LOCK:-}"

# number <value>: the value if it is a non-negative integer, else 0.
number() { [[ "${1:-}" =~ ^[0-9]+$ ]] && echo "$1" || echo 0; }

store_size="$(number "$(nix path-info --all --json 2>/dev/null | jq '[.[] | .narSize] | add // 0' 2>/dev/null)")"
flake_inputs="$(number "$(jq '.nodes | length' "$FLAKE_LOCK" 2>/dev/null)")"

mkdir -p "$(dirname "$CACHE_FILE")"
tmp="$(mktemp "${CACHE_FILE}.XXXXXX")"
cat > "$tmp" <<EOF
# HELP nixos_store_size_bytes Total NAR size of valid /nix/store paths, from the Nix daemon (updated hourly)
# TYPE nixos_store_size_bytes gauge
nixos_store_size_bytes ${store_size}
# HELP nixos_flake_inputs Number of nodes in the flake.lock this system was built from
# TYPE nixos_flake_inputs gauge
nixos_flake_inputs ${flake_inputs}
EOF
chmod 0644 "$tmp"
mv -f "$tmp" "$CACHE_FILE"
