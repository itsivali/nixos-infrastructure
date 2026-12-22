#!/run/current-system/sw/bin/bash
# gitops-activate.sh — unit tests for the GitOps privilege boundary.
#
# The reconciler runs unprivileged (User=ivali, NoNewPrivileges=true), so it
# can never `sudo nixos-rebuild` (it failed with "sudo: command not found" on
# every run before 2026-12-22). It instead writes an activation request that
# the root-owned gitops-activate service validates and executes. These tests
# pin the validation (only a real prague system closure, a known mode, a full
# commit SHA) and the state the reconciler records (the full SHA, so the
# deploy decision can match it against origin).
#
# Usage: bash gitops-activate.sh <gitops-activate.sh> <gitops-reconcile.sh>
set -euo pipefail

activate="${1:?usage: gitops-activate.sh <gitops-activate.sh> <gitops-reconcile.sh>}"
reconcile="${2:?usage: gitops-activate.sh <gitops-activate.sh> <gitops-reconcile.sh>}"
export HOST_NAME="prague"
# shellcheck source=/dev/null
source "$activate"
# shellcheck source=/dev/null
source "$reconcile"

fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A fake system closure that looks like a NixOS toplevel.
store="$tmp/nix/store"
good="$store/0123456789abcdfghijklmnpqrsvwxyz-nixos-system-prague-26.11.20261014.55bfb4d"
other="$store/0123456789abcdfghijklmnpqrsvwxy0-nixos-system-tuscany-26.11"
nobin="$store/0123456789abcdfghijklmnpqrsvwx00-nixos-system-prague-26.11"
mkdir -p "$good/bin" "$other/bin" "$nobin"
for t in "$good" "$other"; do
  printf '#!/bin/sh\n' > "$t/bin/switch-to-configuration"
  chmod +x "$t/bin/switch-to-configuration"
done
export GITOPS_STORE_DIR="$store"

sha="306b71679e97dbe0d87a9ec6f92e7d9401bc5e75"

req() { # req <toplevel> <mode> <commit>
  jq -n --arg t "$1" --arg m "$2" --arg c "$3" '{toplevel: $t, mode: $m, commit: $c}'
}

expect() { # expect <desc> <0|1> <json>
  local desc="$1" want="$2" json="$3" rc=0
  gitops_activate_validate "$json" prague >/dev/null 2>&1 || rc=1
  if [[ "$rc" == "$want" ]]; then
    echo "ok   - ${desc}"
  else
    echo "FAIL - ${desc} (expected rc=${want}, got rc=${rc})"
    fail=1
  fi
}

expect "valid switch request is accepted" 0 "$(req "$good" switch "$sha")"
expect "valid boot request is accepted" 0 "$(req "$good" boot "$sha")"
expect "valid rollback request is accepted" 0 "$(req "$good" rollback "$sha")"
expect "another host's system is rejected" 1 "$(req "$other" switch "$sha")"
expect "a closure without switch-to-configuration is rejected" 1 "$(req "$nobin" switch "$sha")"
expect "a path outside the store is rejected" 1 "$(req "/tmp/evil-nixos-system-prague-1" switch "$sha")"
expect "path traversal is rejected" 1 "$(req "$store/../../etc/nixos-system-prague-1" switch "$sha")"
expect "a nested store path is rejected" 1 "$(req "$good/bin" switch "$sha")"
expect "an unknown mode is rejected" 1 "$(req "$good" test "$sha")"
expect "a mode with shell metacharacters is rejected" 1 "$(req "$good" 'switch; rm -rf /' "$sha")"
expect "a short commit SHA is rejected" 1 "$(req "$good" switch "306b716")"
expect "a malformed request is rejected" 1 '{"toplevel":'
expect "a request without toplevel is rejected" 1 '{"mode":"switch","commit":"'"$sha"'"}'

# The reconciler builds the request the activator accepts.
built="$(gitops_activation_request "$good" switch "$sha")"
expect "the reconciler's request passes validation" 0 "$built"

# Deploy state records the full SHA (the deploy decision compares it with
# `git rev-parse origin/main`; a short SHA never matched, so every cycle
# redeployed).
export DEPLOY_STATE_DIR="$tmp/deployment"
export GLOBAL_START=0
export BRANCH=main
write_deploy_state complete "$sha"
got="$(gitops_deployed_sha "$DEPLOY_STATE_DIR/last-deploy.json")"
if [[ "$got" == "$sha" ]]; then
  echo "ok   - deploy state round-trips the full SHA"
else
  echo "FAIL - deploy state round-trips the full SHA (got '${got}')"
  fail=1
fi
if gitops_deploy_needed "$sha" "$sha" "$got"; then
  echo "FAIL - a recorded deploy of origin's SHA still triggers a redeploy"
  fail=1
else
  echo "ok   - a recorded deploy of origin's SHA is not redeployed"
fi

exit "$fail"
