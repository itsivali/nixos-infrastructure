#!/usr/bin/env bash
# resend-key-rotate.sh — rotate the Resend API key used for alert email.
#
# Runs from resend-key-rotate.timer (services/msmtp) as the operator user,
# the same model as gitlab-token-rotate:
#
#   1. Verify the current key (GET /api-keys).
#   2. Delete the key the *previous* rotation replaced. That rotation's new
#      key has been deployed for a whole rotation period, so nothing uses it.
#   3. Create a new full-access key. Full access is required so the next
#      rotation can create and delete keys.
#   4. Verify the new key.
#   5. Re-encrypt secrets/smtp.yaml in a dedicated worktree
#      (resend_api_key, resend_api_key_id, resend_api_key_previous_id), then
#      commit and push to the GitOps branch. The reconciler deploys it on its
#      next run, and msmtp and Alertmanager pick it up from
#      /run/secrets/resend_api_key.
#   6. If persisting fails, delete the new key again, so no orphaned full-access
#      key is left behind. The current key keeps working.
#
# The key being replaced is not deleted in this run, because the running
# system still uses it until the reconciler deploys the new one. Deleting it
# is step 2 of the next run, so rotation never causes an email outage.
set -euo pipefail

API="${RESEND_API:-https://api.resend.com}"

log() { echo "[resend-key-rotate] $*" >&2; }

# resend_call <token> <method> <path> [json-body]  -> response body on stdout
resend_call() {
  local token="$1" method="$2" path="$3" body="${4:-}"
  local args=(-fsS -X "$method" -H "Authorization: Bearer ${token}" -H "Content-Type: application/json")
  [[ -n "$body" ]] && args+=(-d "$body")
  curl "${args[@]}" "${API}${path}"
}

# persist_secret <token> <id> <previous-id>: re-encrypt and push. Defined
# below for the service; tests replace it.
persist_secret() {
  local token="$1" id="$2" previous="$3"
  local repo="${GITOPS_REPO:?}" branch="${GITOPS_BRANCH:-main}"
  local worktree="${STATE_DIRECTORY:-/var/lib/resend-key-rotate}/repo"
  local file="secrets/smtp.yaml"

  if [[ ! -d "$worktree/.git" ]]; then
    git clone --quiet "$repo" "$worktree" || return 1
  fi
  git -C "$worktree" fetch --quiet origin "$branch" || return 1
  git -C "$worktree" checkout --quiet -B "$branch" "origin/${branch}" || return 1

  # Values reach sops on stdin only (never argv, never logged).
  local key value
  for key in resend_api_key resend_api_key_id resend_api_key_previous_id; do
    case "$key" in
      resend_api_key) value="$token" ;;
      resend_api_key_id) value="$id" ;;
      resend_api_key_previous_id) value="$previous" ;;
    esac
    jq -Rn --arg v "$value" '$v' | (cd "$worktree" && sops set --value-stdin "$file" "[\"${key}\"]") || return 1
  done

  git -C "$worktree" add "$file"
  GIT_AUTHOR_NAME="Willis Ivali" GIT_AUTHOR_EMAIL="itsivali@outlook.com" \
    GIT_COMMITTER_NAME="Willis Ivali" GIT_COMMITTER_EMAIL="itsivali@outlook.com" \
    git -C "$worktree" commit --quiet -m "chore(secrets): rotate Resend API key (${id})" || return 1
  git -C "$worktree" push --quiet origin "HEAD:${branch}"
}

# resend_rotate <current-token> <current-id> <previous-id>
resend_rotate() {
  local current="$1" current_id="$2" previous_id="$3"

  resend_call "$current" GET /api-keys >/dev/null || { log "current key rejected by Resend; not rotating"; return 1; }

  if [[ -n "$previous_id" ]]; then
    if resend_call "$current" DELETE "/api-keys/${previous_id}" >/dev/null; then
      log "deleted the key replaced by the previous rotation (${previous_id})"
    else
      log "could not delete previous key ${previous_id} (already gone?); continuing"
    fi
  fi

  local created new_token new_id
  created="$(resend_call "$current" POST /api-keys "$(jq -cn --arg n "prague-alerts-$(date +%Y%m%d)" '{name: $n, permission: "full_access"}')")" \
    || { log "creating a new key failed"; return 1; }
  new_token="$(jq -er '.token' <<<"$created")" || { log "no token in create response"; return 1; }
  new_id="$(jq -er '.id' <<<"$created")" || { log "no id in create response"; return 1; }

  if ! resend_call "$new_token" GET /api-keys >/dev/null; then
    log "new key ${new_id} does not authenticate; deleting it"
    resend_call "$current" DELETE "/api-keys/${new_id}" >/dev/null || true
    return 1
  fi

  if ! persist_secret "$new_token" "$new_id" "$current_id"; then
    log "persisting the new key failed; deleting it, the current key stays in use"
    resend_call "$current" DELETE "/api-keys/${new_id}" >/dev/null || true
    return 1
  fi

  log "rotated: new key ${new_id} pushed; ${current_id:-the bootstrap key} is deleted on the next rotation"
}

# Sourcing guard: tests source this file for resend_rotate.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0 2>/dev/null || exit 0
fi

secret_dir="${RESEND_SECRET_DIR:-/run/secrets}"
read_secret() { [[ -r "$secret_dir/$1" ]] && cat "$secret_dir/$1" || true; }

current="$(read_secret resend_api_key)"
[[ -n "$current" ]] || { log "no current key at ${secret_dir}/resend_api_key"; exit 1; }

if resend_rotate "$current" "$(read_secret resend_api_key_id)" "$(read_secret resend_api_key_previous_id)"; then
  "${NOTIFY_SCRIPT:-/var/lib/gitops/scripts/notify.sh}" "🔑 Resend API key rotated; the reconciler deploys it on its next run." || true
else
  "${NOTIFY_SCRIPT:-/var/lib/gitops/scripts/notify.sh}" "🚨 Resend API key rotation FAILED on $(hostname); the current key is unchanged. journalctl -u resend-key-rotate" || true
  exit 1
fi
