#!/run/current-system/sw/bin/bash
# nixos-exporter-cache.sh — unit test for scripts/nixos-exporter-cache.sh
#
# The cache job ran `du -sb /nix/store` under CPUQuota=10%: 4–10 minutes per
# run, up to 2 GB of memory and 1.6 GB read; its Persistent timer caught up
# at boot and held "Startup finished" until 11 min (2026-12-23). It also ran
# `nix flake metadata` from /, where there is no flake, and wrote
# "nixos_flake_inputs " with no value: invalid exposition, which fails the
# whole scrape (issue #111). These tests pin:
#   - the output is valid Prometheus exposition (promtool check metrics)
#   - store size comes from the Nix daemon (sum of narSize), never du
#   - flake inputs are counted from the system's flake.lock (NIXOS_FLAKE_LOCK)
#   - a failing source yields 0, still valid
#
# Usage: bash nixos-exporter-cache.sh <nixos-exporter-cache.sh>
set -euo pipefail

cache_script="${1:?usage: nixos-exporter-cache.sh <nixos-exporter-cache.sh>}"
# The validity check needs Prometheus's own parser (pkgs.prometheus.cli).
command -v promtool >/dev/null || { echo "FAIL - promtool not on PATH"; exit 1; }
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
cat > "$tmp/bin/nix" <<EOF
#!/bin/sh
[ "\${STUB_NIX_FAIL:-0}" = 1 ] && exit 1
case "\$*" in
  "path-info --all --json") echo '{"/nix/store/a":{"narSize":100},"/nix/store/b":{"narSize":50}}' ;;
  *) echo "unexpected nix \$*" >&2; exit 1 ;;
esac
EOF
printf '#!/bin/sh\necho du >> "%s/du.log"\nprintf "999\\t/nix/store\\n"\n' "$tmp" > "$tmp/bin/du"
chmod +x "$tmp/bin"/*

printf '{"nodes":{"root":{},"nixpkgs":{},"home-manager":{},"sops-nix":{},"caelestia":{}},"root":"root","version":7}\n' \
  > "$tmp/flake.lock"

run() { # run [env...] -> rc; output in $tmp/metrics
  rm -f "$tmp/metrics" "$tmp/du.log"
  set +e
  env PATH="$tmp/bin:$PATH" EXPORTER_CACHE_FILE="$tmp/metrics" \
    NIXOS_FLAKE_LOCK="$tmp/flake.lock" "$@" bash "$cache_script" > "$tmp/out.log" 2>&1
  rc=$?
  set -e
}

metric() { sed -n "s/^$1 //p" "$tmp/metrics"; }

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}

valid() { promtool check metrics < "$tmp/metrics" >/dev/null 2>&1 && echo yes || echo no; }

run
check "exits 0" "0" "$rc"
check "valid Prometheus exposition" yes "$(valid)"
check "store size is the daemon's narSize total" "150" "$(metric nixos_store_size_bytes)"
check "never walks the store with du" "no" "$([[ -e "$tmp/du.log" ]] && echo yes || echo no)"
check "flake inputs counted from flake.lock" "5" "$(metric nixos_flake_inputs)"

run STUB_NIX_FAIL=1 NIXOS_FLAKE_LOCK="$tmp/missing.lock"
check "sources unavailable: exits 0" "0" "$rc"
check "sources unavailable: still valid exposition" yes "$(valid)"
check "sources unavailable: store size 0" "0" "$(metric nixos_store_size_bytes)"
check "sources unavailable: flake inputs 0" "0" "$(metric nixos_flake_inputs)"

[[ "$fail" == 0 ]] || { echo "--- metrics"; cat "$tmp/metrics" 2>/dev/null; cat "$tmp/out.log"; }
exit "$fail"
