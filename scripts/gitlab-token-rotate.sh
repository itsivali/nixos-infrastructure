#!/usr/bin/env bash
#
# GitLab host token self-rotation
# ---------------------------------------------------------------------------
# Rotates the dedicated *host* GitLab personal access token
# (secrets/gitlab.yaml -> gitlab_token) before it expires, so the GitLab
# runner / GitOps automation never depend on an expired token.
#
# Behaviour
#   - Reads the current host token from $GITLAB_TOKEN_FILE.
#   - Queries GitLab for the token's expiry.
#   - If more than $DROP_DAYS_BEFORE days remain: exits without changes.
#   - Otherwise rotates via POST /personal_access_tokens/self/rotate
#     (requires the api or self_rotate scope), requesting a new expiry of
#     $NEW_TTL_DAYS days.
#   - Re-encrypts secrets/gitlab.yaml in a dedicated worktree, commits the
#     new token to the GitOps branch, then triggers the GitOps reconciler so
#     the host re-materialises the secret.
#
# This token is the *host* token, kept separate from the operator's glab CLI
# token, so rotating it never breaks interactive tooling.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/gitlab-token.sh
source "${SCRIPT_DIR}/lib/gitlab-token.sh"

# --now: rotate even when more than DROP_DAYS_BEFORE days remain (issue #117).
ROTATE_NOW="${ROTATE_NOW:-0}"
for arg in "$@"; do
  case "$arg" in
    --now) ROTATE_NOW=1 ;;
    *) echo "gitlab-token-rotate: unknown argument: $arg" >&2; exit 2 ;;
  esac
done

###############################################################################
# Configuration (overridable via environment for testing)
###############################################################################

API_BASE="${GITLAB_API_BASE:-https://gitlab.com/api/v4}"
TOKEN_FILE="${GITLAB_TOKEN_FILE:-/run/secrets/gitlab_token}"
REPO="${GITLAB_REPO:?GITLAB_REPO must be set}"
BRANCH="${GITLAB_BRANCH:-main}"
SOPS_FILE_REL="${SOPS_FILE_REL:-secrets/gitlab.yaml}"
AGE_KEY="${SOPS_AGE_KEY_FILE:-/home/ivali/.config/sops/age/keys.txt}"
DROP_DAYS_BEFORE="${DROP_DAYS_BEFORE:-7}"
NEW_TTL_DAYS="${NEW_TTL_DAYS:-30}"
DRY_RUN="${ROTATE_DRY_RUN:-0}"

# systemd StateDirectory may be colon-separated; take the first entry.
WORKTREE="${WORKTREE:-${STATE_DIRECTORY:-}}"
WORKTREE="${WORKTREE%%:*}"
WORKTREE="${WORKTREE:-/var/lib/gitlab-token-rotate}"

# The packaged notify.sh beside this script, not the reconciler's checkout.
NOTIFY_SCRIPT="${NOTIFY_SCRIPT:-${SCRIPT_DIR}/notify.sh}"

notify() {
  local msg="$1"
  echo "gitlab-token-rotate: $msg"
  if [[ "${NOTIFY_DISABLE:-0}" != "1" && -x "$NOTIFY_SCRIPT" ]]; then
    "$NOTIFY_SCRIPT" "$msg" || true
  fi
}

die() {
  notify "ERROR: $*"
  exit 1
}

# publish: rebase the worktree's commits onto origin/$BRANCH and push them.
# Returns non-zero (and keeps the commits) when either step fails.
publish() {
  export GIT_COMMITTER_NAME="Willis Ivali" GIT_COMMITTER_EMAIL="itsivali@outlook.com"
  git -C "$WORKTREE" fetch --quiet origin "$BRANCH" || return 1
  if ! git -C "$WORKTREE" rebase --quiet "origin/${BRANCH}" "$BRANCH"; then
    git -C "$WORKTREE" rebase --abort 2>/dev/null || true
    return 1
  fi
  git -C "$WORKTREE" push --quiet origin "${BRANCH}:${BRANCH}"
}

###############################################################################
# Finish an earlier rotation whose push failed
###############################################################################
# GitLab revokes the old token at rotation, so until the new one is pushed
# (and the reconciler re-materialises it) the host token file holds a revoked
# token and the API query below can only fail. Push the pending commit first,
# or it is never retried (issue #106).

if [[ -d "${WORKTREE}/.git" ]] \
  && git -C "$WORKTREE" fetch --quiet origin "$BRANCH" 2>/dev/null \
  && [[ "$(git -C "$WORKTREE" rev-list --count "origin/${BRANCH}..${BRANCH}" 2>/dev/null || echo 0)" -gt 0 ]]; then
  publish || die "pending rotation commit could not be pushed; kept in ${WORKTREE} for the next run"
  notify "Pushed a pending GitLab host token rotation to ${BRANCH}; the GitOps reconciler applies it on its next run."
  exit 0
fi

###############################################################################
# Read the current host token
###############################################################################

[[ -r "$TOKEN_FILE" ]] || die "host token file not readable: $TOKEN_FILE"
TOKEN="$(cat "$TOKEN_FILE")"
[[ -n "$TOKEN" ]] || die "host token file is empty: $TOKEN_FILE"

# The token goes to curl on stdin, never on its command line.
api() {
  local method="$1" path="$2"
  shift 2
  gitlab_token_api "$TOKEN" "$method" "${API_BASE}${path}" "$@"
}

###############################################################################
# Inspect current token
###############################################################################

INFO="$(api GET /personal_access_tokens/self)" || die "failed to query token info (invalid/expired token?)"
EXPIRES_AT="$(printf '%s' "$INFO" | jq -r '.expires_at // empty')"
TOKEN_ID="$(printf '%s' "$INFO" | jq -r '.id // empty')"
[[ -n "$EXPIRES_AT" ]] || die "token has no expiry; refusing to rotate blindly"

NOW_EPOCH="$(date +%s)"
EXP_EPOCH="$(date -d "$EXPIRES_AT" +%s)"
DAYS_LEFT=$(( (EXP_EPOCH - NOW_EPOCH) / 86400 ))

echo "gitlab-token-rotate: token id=${TOKEN_ID} expires=${EXPIRES_AT} (${DAYS_LEFT}d left)"

if (( DAYS_LEFT > DROP_DAYS_BEFORE )) && [[ "$ROTATE_NOW" != "1" ]]; then
  echo "gitlab-token-rotate: more than ${DROP_DAYS_BEFORE}d remain; nothing to do"
  exit 0
fi

###############################################################################
# Rotate
###############################################################################

NEW_EXPIRY="$(date -d "+${NEW_TTL_DAYS} days" +%Y-%m-%d)"
echo "gitlab-token-rotate: rotating (new expiry ${NEW_EXPIRY})"

RESP="$(api POST /personal_access_tokens/self/rotate -d "expires_at=${NEW_EXPIRY}")" \
  || die "rotation request failed"
NEW_TOKEN="$(printf '%s' "$RESP" | jq -r '.token // empty')"
NEW_ID="$(printf '%s' "$RESP" | jq -r '.id // empty')"
[[ -n "$NEW_TOKEN" ]] || die "rotation response contained no token"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "gitlab-token-rotate: dry-run; rotated id=${NEW_ID} but not persisting"
  exit 0
fi

###############################################################################
# Persist in the dedicated worktree (re-encrypt sops, commit, push)
###############################################################################

if [[ ! -d "${WORKTREE}/.git" ]]; then
  echo "gitlab-token-rotate: cloning ${REPO} -> ${WORKTREE}"
  git clone --quiet "$REPO" "$WORKTREE" || die "clone failed"
fi

git -C "$WORKTREE" fetch --quiet origin "$BRANCH" || die "git fetch failed"
git -C "$WORKTREE" checkout --quiet -B "$BRANCH" "origin/${BRANCH}" || die "git checkout failed"

SOPS_FILE="${WORKTREE}/${SOPS_FILE_REL}"
[[ -f "$SOPS_FILE" ]] || die "sops file not found: $SOPS_FILE"

# Decrypt, set gitlab_token, re-encrypt with the worktree's .sops.yaml; the
# new token never goes on a command line (lib/gitlab-token.sh).
SOPS_AGE_KEY_FILE="$AGE_KEY" sops_set_gitlab_token "$SOPS_FILE" "$NEW_TOKEN" ||
  die "sops re-encrypt failed (new token NOT persisted; runtime token already rotated)"

git -C "$WORKTREE" add "$SOPS_FILE_REL"
if git -C "$WORKTREE" diff --cached --quiet; then
  echo "gitlab-token-rotate: no change to commit"
else
  GIT_AUTHOR_NAME="Willis Ivali" GIT_AUTHOR_EMAIL="itsivali@outlook.com" \
  GIT_COMMITTER_NAME="Willis Ivali" GIT_COMMITTER_EMAIL="itsivali@outlook.com" \
    git -C "$WORKTREE" commit --quiet -m "chore(secrets): rotate gitlab host token" \
    || die "git commit failed"
fi

if ! publish; then
  die "git push failed; the rotated token is committed in ${WORKTREE} and the next run retries the push (the old token is already revoked)"
fi

# The GitOps reconciler re-materialises the secret on its next timer run.
# This unit runs with NoNewPrivileges, so it cannot sudo to start it sooner.
notify "Rotated GitLab host token (id ${TOKEN_ID} -> ${NEW_ID}), new expiry ${NEW_EXPIRY}; pushed to ${BRANCH}; applies on the next GitOps run."
