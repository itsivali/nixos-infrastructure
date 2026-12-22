#!/run/current-system/sw/bin/bash
# rollback.sh — THE single rollback authority for this node.
#
# Every rollback path delegates here:
#   - gitops-reconcile.sh (post-deploy health gate)
#   - rollback-on-failure.service (gitops reconciler OnFailure)
#   - manual operator invocation: sudo ./scripts/rollback.sh
#
# This script owns:
#   - Concurrency control (flock) so two paths cannot race nixos-rebuild
#   - Hysteresis (cooldown): refuses to re-rollback within 15 minutes of a
#     previous rollback, breaking a tight rollback → fail → rollback loop.
#   - Choosing the rollback target: the exact system that ran before the
#     failed activation (ROLLBACK_TARGET, given by the caller), else the
#     newest generation older than the *running* one. Never "one profile
#     generation back": after staged boots the profile is ahead of the
#     running system, so that would activate a system that never ran.
#   - Activating it: directly as root, otherwise through the root
#     gitops-activate service (the reconciler is unprivileged).
#   - Post-rollback health gate + operator notification.
#
# All other rollback paths MUST call this script; they must not activate a
# previous generation themselves.
#
# Environment:
#   GITOPS_WORKTREE  — path to the GitOps checkout (default: /var/lib/gitops)
#   HOST_NAME        — override hostname detection
#   COOLDOWN_SECONDS — minimum seconds between rollbacks (default: 900)
#   ROLLBACK_TARGET  — exact system toplevel to return to (optional)
#   ROLLBACK_COMMIT  — commit of the failed deploy (unprivileged callers;
#                      default: the last deploy record)

set -Eeuo pipefail

REPO_DIR="${GITOPS_WORKTREE:-/var/lib/gitops}"
SCRIPTS_DIR="${REPO_DIR}/scripts"
NOTIFY="${SCRIPTS_DIR}/notify.sh"
HEALTH="${SCRIPTS_DIR}/deployment-health.sh"
IVALI="$(command -v ivali 2>/dev/null || echo "${REPO_DIR}/result/bin/ivali")"

HOST="${HOST_NAME:-$(hostname)}"

# Hysteresis: minimum seconds between two rollbacks.
COOLDOWN_SECONDS="${COOLDOWN_SECONDS:-900}"
# Lock file prevents concurrent rollbacks from racing the system profile.
ROLLBACK_LOCK="/run/rollback.lock"
# Remediation timestamp dir (matches deployment-health.sh results dir).
COOLDOWN_STATE_DIR="${COOLDOWN_STATE_DIR:-/var/lib/deployment-health}"

log() { echo "[$(date -Iseconds)] $*"; }

notify() {
  if [[ -x "$NOTIFY" ]]; then "$NOTIFY" "$1" || true; fi
}

# rollback_target <running-system> <profiles-dir> <explicit-target>
# Print the system to roll back to; return 1 when there is none.
rollback_target() {
  local running="$1" profiles="$2" explicit="$3"
  if [[ -n "$explicit" ]]; then
    echo "$explicit"
    return 0
  fi

  local link n running_gen="" best="" best_gen=-1
  for link in "$profiles"/system-*-link; do
    [[ -e "$link" ]] || continue
    n="${link##*/system-}"
    n="${n%-link}"
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    [[ "$(readlink -f "$link")" == "$running" ]] && running_gen="$n"
  done
  [[ -n "$running_gen" ]] || return 1

  for link in "$profiles"/system-*-link; do
    n="${link##*/system-}"
    n="${n%-link}"
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    if (( n < running_gen && n > best_gen )); then
      best_gen="$n"
      best="$(readlink -f "$link")"
    fi
  done
  [[ -n "$best" ]] || return 1
  echo "$best"
}

# Activate <target> as the running and boot-default system (root only).
rollback_activate_direct() {
  local target="$1"
  nix-env -p /nix/var/nix/profiles/system --set "$target" \
    && "$target/bin/switch-to-configuration" switch
}

# rollback_activate <target>: root activates directly; an unprivileged
# caller (the GitOps reconciler) asks the root gitops-activate service.
rollback_activate() {
  local target="$1"
  if [[ "${ROLLBACK_UID:-$(id -u)}" -eq 0 ]]; then
    rollback_activate_direct "$target"
  else
    gitops_request_activation "$target" rollback "${ROLLBACK_COMMIT:?unprivileged rollback needs ROLLBACK_COMMIT}"
  fi
}

# Activation requests to the root gitops-activate service.
# shellcheck source=lib/gitops-activation.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/gitops-activation.sh"

# Sourcing guard: tests source this file for its functions; the rollback
# itself must never run on source.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0 2>/dev/null || exit 0
fi

###########################################################################
# Concurrency control — single flyweight for all rollback callers
###########################################################################

exec 9>"$ROLLBACK_LOCK"
if ! flock -n 9; then
  log "Another rollback is already running — exiting."
  exit 0
fi

###########################################################################
# Hysteresis — suppress re-rollback within the cooldown window
###########################################################################

mkdir -p "$COOLDOWN_STATE_DIR" 2>/dev/null || true
LAST="${COOLDOWN_STATE_DIR}/last-remediation"
if [[ -f "$LAST" ]]; then
  LAST_EPOCH="$(cat "$LAST" 2>/dev/null || echo 0)"
  NOW_EPOCH="$(date +%s)"
  if [[ "$LAST_EPOCH" =~ ^[0-9]+$ ]] && (( NOW_EPOCH - LAST_EPOCH < COOLDOWN_SECONDS )); then
    remaining=$(( COOLDOWN_SECONDS - (NOW_EPOCH - LAST_EPOCH) ))
    log "Rollback cooldown active — last remediation $(date -d @"$LAST_EPOCH" -Iseconds 2>/dev/null || echo "$LAST_EPOCH"); skipping for ${remaining}s."
    exit 0
  fi
fi

###########################################################################
# Choose the target and roll back
###########################################################################
# readlink only: the profile symlinks are world-readable, while
# `nix-env --list-generations` needs the root-owned profile lock.
CURRENT_GEN="$(
  readlink /nix/var/nix/profiles/system \
    | sed -E 's/.*system-([0-9]+)-link.*/\1/'
)"
RUNNING="$(readlink -f /run/current-system)"

if ! TARGET="$(rollback_target "$RUNNING" /nix/var/nix/profiles "${ROLLBACK_TARGET:-}")"; then
  notify "❌ Rollback impossible on ${HOST}: no generation older than the running one ($(basename "$RUNNING"))"
  log "No rollback target below ${RUNNING}."
  exit 1
fi

if [[ "$(id -u)" -ne 0 && -z "${ROLLBACK_COMMIT:-}" ]]; then
  ROLLBACK_COMMIT="$(jq -r '.commit_sha // empty' /var/lib/deployment/last-deploy.json 2>/dev/null || true)"
  export ROLLBACK_COMMIT
fi

log "Rolling back from $(basename "$RUNNING") to $(basename "$TARGET")..."
if ! ROLLBACK_OUTPUT="$(rollback_activate "$TARGET" 2>&1)"; then
  notify "❌ Rollback command FAILED on ${HOST} — manual intervention required

Target: ${TARGET}
Error output:
$(echo "$ROLLBACK_OUTPUT" | tail -10)"
  log "Rollback activation failed."
  log "$ROLLBACK_OUTPUT"
  exit 1
fi

ROLLED_TO="$(
  readlink /nix/var/nix/profiles/system \
    | sed -E 's/.*system-([0-9]+)-link.*/\1/'
)"

###########################################################################
# Record remediation timestamp (hysteresis). Written here so that even if
# the post-rollback health gate fails, a subsequent rollback-on-failure
# cycle will be suppressed within the cooldown window.
###########################################################################

if date +%s > "$COOLDOWN_STATE_DIR/last-remediation" 2>/dev/null; then
  log "Recorded remediation timestamp at ${COOLDOWN_STATE_DIR}/last-remediation."
else
  log "WARNING: could not write remediation timestamp (${COOLDOWN_STATE_DIR} not writable)."
fi

###########################################################################
# Verify health after rollback
###########################################################################

sleep 10  # let services settle

health_passed=false
health_output=""

if [[ -x "$HEALTH" ]]; then
  log "Using runtime service health check (deployment-health.sh)..."
  if health_output="$("$HEALTH" 2>&1)"; then
    health_passed=true
  fi
elif [[ -x "$IVALI" ]]; then
  log "Using ivali doctor for health check..."
  if health_output="$("$IVALI" doctor 2>&1)"; then
    health_passed=true
  fi
else
  log "No health check tool available — skipping health gate."
  health_passed=true
fi

if ! "$health_passed"; then
  log "Post-rollback health check output:"
  log "${health_output}"
fi

if "$health_passed"; then
  notify "✅ Rollback successful on ${HOST}

Rolled back : generation ${CURRENT_GEN} → ${ROLLED_TO}
Health      : OK after rollback
Time        : $(date -Iseconds)"
  log "Rollback to generation ${ROLLED_TO} complete. Health OK."
else
  notify "🚨 Rollback done but health STILL FAILING on ${HOST}

Generation  : ${CURRENT_GEN} → ${ROLLED_TO}
Status      : Manual intervention required
Time        : $(date -Iseconds)"
  log "Post-rollback health check also failed — escalation needed."
  exit 1
fi
