#!/usr/bin/env bash
# gitops-activate.sh — the privileged half of GitOps deployment.
#
# Runs as root (gitops-activate.service), started by gitops-activate.path
# when the unprivileged reconciler writes an activation request. The
# reconciler (User=ivali, NoNewPrivileges=true) fetches, checks and builds;
# it cannot escalate, so this script is the only thing that changes the
# running system.
#
# Request  ${GITOPS_ACTIVATE_DIR}/request.json   (written by the reconciler)
#   { "toplevel": "/nix/store/<hash>-nixos-system-<host>-<version>",
#     "mode": "switch" | "boot" | "rollback",
#     "commit": "<40-hex sha>" }
# Result   ${GITOPS_ACTIVATE_DIR}/result.json    (written here)
#   { "commit", "toplevel", "mode", "status": "ok" | "failed" | "rejected",
#     "error", "finished" }
#
# Only an existing system closure for this host, with switch-to-configuration,
# is accepted. "rollback" activates the given toplevel exactly (the previous
# system), never "one generation back". Activations are serialised by a lock.
set -euo pipefail

ACTIVATE_DIR="${GITOPS_ACTIVATE_DIR:-/var/lib/gitops-activate}"
ACTIVATE_LOCK="${GITOPS_ACTIVATE_LOCK:-/run/gitops-activate.lock}"
SYSTEM_PROFILE="/nix/var/nix/profiles/system"
HOST="${HOST_NAME:-$(hostname)}"

log() { echo "[$(date -Iseconds)] $*"; }

# gitops_activate_validate <request-json> <host>
# Prints "<toplevel> <mode> <commit>" and returns 0 for a valid request.
gitops_activate_validate() {
  local json="$1" host="$2"
  local store="${GITOPS_STORE_DIR:-/nix/store}"
  local toplevel mode commit

  toplevel="$(jq -er '.toplevel | strings' <<<"$json" 2>/dev/null)" || return 1
  mode="$(jq -er '.mode | strings' <<<"$json" 2>/dev/null)" || return 1
  commit="$(jq -er '.commit | strings' <<<"$json" 2>/dev/null)" || return 1

  case "$mode" in
    switch | boot | rollback) ;;
    *) return 1 ;;
  esac
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1

  # Exactly one store path component: <store>/<32-char nix hash>-nixos-system-<host>-<version>
  local name="${toplevel#"$store"/}"
  [[ "$toplevel" == "$store/$name" ]] || return 1
  [[ "$name" =~ ^[0-9a-df-np-sv-z]{32}-nixos-system-${host}-[A-Za-z0-9._+-]+$ ]] || return 1
  [[ -x "$toplevel/bin/switch-to-configuration" ]] || return 1

  echo "$toplevel $mode $commit"
}

write_result() { # write_result <status> <toplevel> <mode> <commit> [error]
  local tmp
  tmp="$(mktemp "${ACTIVATE_DIR}/.result.XXXXXX")"
  jq -n --arg status "$1" --arg toplevel "$2" --arg mode "$3" --arg commit "$4" \
    --arg error "${5:-}" --arg finished "$(date -Iseconds)" \
    '{status: $status, toplevel: $toplevel, mode: $mode, commit: $commit, error: $error, finished: $finished}' > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "${ACTIVATE_DIR}/result.json"
}

# Sourcing guard: tests source this file for gitops_activate_validate.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0 2>/dev/null || exit 0
fi

request="${ACTIVATE_DIR}/request.json"
[[ -f "$request" ]] || { log "No activation request."; exit 0; }

exec 8>"$ACTIVATE_LOCK"
flock 8

json="$(cat "$request")"
rm -f "$request"

if ! parsed="$(gitops_activate_validate "$json" "$HOST")"; then
  log "Rejected activation request: ${json}"
  write_result rejected "" "" "" "request failed validation"
  exit 1
fi
read -r toplevel mode commit <<<"$parsed"

# rollback re-activates a known previous system; boot only installs it.
action="switch"
[[ "$mode" == "boot" ]] && action="boot"

log "Activating ${toplevel} (${mode}) for ${commit}"
if nix-env -p "$SYSTEM_PROFILE" --set "$toplevel" \
  && "$toplevel/bin/switch-to-configuration" "$action"; then
  write_result ok "$toplevel" "$mode" "$commit"
  log "Activation complete (${mode})."
else
  rc=$?
  write_result failed "$toplevel" "$mode" "$commit" "switch-to-configuration ${action} exited ${rc}"
  log "Activation failed (${mode}, exit ${rc})."
  exit 1
fi
