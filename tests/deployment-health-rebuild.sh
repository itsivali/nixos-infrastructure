#!/run/current-system/sw/bin/bash
# deployment-health-rebuild.sh — unit test for the rebuild skip in
# scripts/deployment-health.sh
#
# While a rebuild or activation is in progress the health script exits 0
# ("skipping health check"), so the observers (deployment-health.service,
# rollback-on-failure, STRICT_HEALTH=false) do not alarm or roll back on
# transient states. The GitOps reconciler's post-deploy gate runs strict and
# must never take that exit: a concurrent `nixos-rebuild` would mark an
# unchecked deploy healthy. It held only because procps (pgrep) happened to
# be missing from the reconciler's PATH (issue #107).
#
# Usage: bash deployment-health-rebuild.sh <path-to-deployment-health.sh>
set -euo pipefail

health="${1:?usage: deployment-health-rebuild.sh <deployment-health.sh>}"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# pgrep reports a running nixos-rebuild; systemctl reports $STUB_STATE.
mkdir -p "$tmp/bin"
printf '#!/bin/sh\n[ "$STUB_REBUILD" = 1 ]\n' > "$tmp/bin/pgrep"
printf '#!/bin/sh\necho "${STUB_STATE:-running}"\n' > "$tmp/bin/systemctl"
chmod +x "$tmp/bin"/*

# skipped <strict> <rebuild 0|1> <systemd state> -> "skip" or "check"
skipped() {
  env PATH="$tmp/bin:$PATH" STRICT_HEALTH="$1" STUB_REBUILD="$2" STUB_STATE="$3" \
    bash -c 'source "$1"; skip_if_rebuilding; echo check' _ "$health" 2>/dev/null \
    | grep -q '^check$' && echo check || echo skip
}

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected $2, got $3)"
    fail=1
  fi
}

check "observer skips while nixos-rebuild runs" skip "$(skipped false 1 running)"
check "observer skips while systemd is activating" skip "$(skipped false 0 activating)"
check "observer checks a settled system" check "$(skipped false 0 running)"
check "gate checks even while nixos-rebuild runs" check "$(skipped true 1 running)"
check "gate checks even while systemd is activating" check "$(skipped true 0 activating)"
check "gate checks a settled system" check "$(skipped true 0 running)"

exit "$fail"
