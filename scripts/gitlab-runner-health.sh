#!/usr/bin/env bash
#
# ==============================================================================
# Fleet GitLab Runner Health Monitor
# ==============================================================================
#
# File:
#   scripts/gitlab-runner-health.sh
#
# Purpose
# -------
# Performs a complete health assessment of the GitLab Runner and the GitOps
# repository it is expected to build.
#
# This script NEVER changes system state.
#
# It is purely observational.
#
# Recovery is handled by:
#
#   gitlab-runner-reconcile.service
#
# when this script exits non-zero.
#
# ==============================================================================
#
# Health Checks
#
#   ✓ gitlab-runner installed
#   ✓ gitlab-runner.service active
#   ✓ runner configuration exists
#   ✓ runner registered
#   ✓ GitLab reachable
#   ✓ GitOps repository reachable
#   ✓ GitOps branch exists
#   ✓ Local GitOps checkout (optional)
#   ✓ flake.nix exists
#   ✓ nix flake metadata
#   ✓ systemd healthy
#
# ==============================================================================

set -Eeuo pipefail

# shellcheck source=lib/gitlab-api.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/gitlab-api.sh"

################################################################################
## GitLab remote parsing
################################################################################
#
# gitlab_remote_parse <remote>
# Prints "<host> <project path>" for an https://, scp-style SSH
# (git@host:owner/repo.git) or ssh:// remote; returns 1 for anything else.
# The GitOps remote is SSH, so both GitLab checks below need the host and
# project from it (issue #104).
################################################################################

gitlab_remote_parse() {
    local remote="$1" host path

    if [[ "$remote" =~ ^https://([^/]+)/(.+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        path="${BASH_REMATCH[2]}"
    elif [[ "$remote" =~ ^ssh://([^@/]+@)?([^:/]+)(:[0-9]+)?/(.+)$ ]]; then
        host="${BASH_REMATCH[2]}"
        path="${BASH_REMATCH[4]}"
    elif [[ "$remote" =~ ^[^@/]+@([^:/]+):(.+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        path="${BASH_REMATCH[2]}"
    else
        return 1
    fi

    path="${path%.git}"
    path="${path%/}"
    [[ -n "$host" && -n "$path" ]] || return 1
    printf '%s %s\n' "$host" "$path"
}

# Sourced by tests/gitlab-runner-health.sh: define the helpers, run nothing.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi

################################################################################
## Configuration
################################################################################

# shellcheck disable=SC2034
readonly VERSION="3.0.0"

readonly GITOPS_REPO="${GITOPS_REPO:-}"
readonly GITOPS_BRANCH="${GITOPS_BRANCH:-main}"
readonly HOST_NAME="${HOST_NAME:-unknown}"
readonly WORKTREE="${GITOPS_WORKTREE:-/var/lib/gitops}"

# GitLab Runner writes its config under the runner's $HOME. When this health
# service runs as root its own $HOME differs, so an explicit path is required.
readonly RUNNER_CONFIG="${GITLAB_RUNNER_CONFIG:-/var/lib/gitlab-runner/.gitlab-runner/config.toml}"

# GitLab API token for checking private repositories. Like the bot, accept the
# path to the sops-decrypted secret so the value is never baked into the unit.
readonly GITLAB_TOKEN="${GITLAB_TOKEN:-$(cat "${GITLAB_TOKEN_FILE:-/run/secrets/gitlab_token}" 2>/dev/null || true)}"

readonly CURL_TIMEOUT=10

################################################################################
## safe.directory for the GitOps worktree
################################################################################
#
# git 2.35+ (and nix via libgit2) refuse to operate on any repository that is
# not owned by the current user unless the path is explicitly listed in
# safe.directory. $WORKTREE is checked out by the GitOps user while this
# service runs as root, so without this entry both `git rev-parse` and
# `nix flake metadata` fail with an ownership error.
#
# The entry lives in this service's $HOME (/var/lib/gitlab-runner-health, the
# dedicated writable state dir) so neither the system gitconfig nor the
# shared-services config is mutated. libgit2 reads $HOME/.gitconfig directly;
# GIT_CONFIG_GLOBAL pins the same file for git.
################################################################################

mkdir -p "$HOME"
if ! git config --file "$HOME/.gitconfig" --get-all safe.directory 2>/dev/null | grep -Fxq "$WORKTREE"; then
    git config --file "$HOME/.gitconfig" --add safe.directory "$WORKTREE"
fi
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"

################################################################################
## Statistics
################################################################################

TOTAL=0
PASS=0
WARN=0
FAIL=0

################################################################################
## Logging
################################################################################

timestamp() {

    date --iso-8601=seconds

}

log() {

    printf '[%s] %s\n' "$(timestamp)" "$*"

}

section() {

    log ""
    log "================================================================"
    log "$1"
    log "================================================================"

}

ok() {

    TOTAL=$((TOTAL+1))
    PASS=$((PASS+1))

    log "✓ $1"

}

warn() {

    TOTAL=$((TOTAL+1))
    WARN=$((WARN+1))

    log "⚠ $1"

}

fail() {

    TOTAL=$((TOTAL+1))
    FAIL=$((FAIL+1))

    log "✗ $1"

}

################################################################################
## Helpers
################################################################################

check_command() {

    command -v "$1" >/dev/null 2>&1

}

################################################################################
## GitLab URL
################################################################################

GITLAB_HOST=""
GITLAB_PROJECT_PATH=""
if read -r GITLAB_HOST GITLAB_PROJECT_PATH < <(gitlab_remote_parse "$GITOPS_REPO"); then
    SERVER="https://${GITLAB_HOST}"
else
    SERVER=""
fi

################################################################################
## Header
################################################################################

section "Fleet GitLab Runner Health"

log "Host          : ${HOST_NAME}"
log "Repository    : ${GITOPS_REPO}"
log "Branch        : ${GITOPS_BRANCH}"
log "Worktree      : ${WORKTREE}"

################################################################################
## Required Commands
################################################################################

section "Required Commands"

for cmd in \
    git \
    gitlab-runner \
    curl \
    nix \
    systemctl
do

    if check_command "$cmd"
    then
        ok "$cmd installed"
    else
        fail "$cmd missing"
    fi

done

################################################################################
## Runner Service
################################################################################

section "GitLab Runner"

if systemctl is-enabled --quiet gitlab-runner.service
then
    ok "Runner enabled"
else
    warn "Runner not enabled"
fi

if systemctl is-active --quiet gitlab-runner.service
then
    ok "Runner active"
else
    fail "Runner inactive"
fi

################################################################################
## Runner Configuration
################################################################################

CONFIG="$RUNNER_CONFIG"

if [[ -f "$CONFIG" ]]
then
    ok "config.toml present"
else
    fail "config.toml missing"
fi

################################################################################
## Runner Registration
################################################################################

VERIFY_OUTPUT="$(
    gitlab-runner verify --config "$CONFIG" 2>&1 || true
)"

if echo "$VERIFY_OUTPUT" | grep -qiE "is (alive|valid)"
then
    ok "Runner verified"
else
    warn "Runner verification returned warnings"
fi

################################################################################
## GitLab Connectivity
################################################################################

section "GitLab Connectivity"

if curl \
    --silent \
    --fail \
    --location \
    --connect-timeout 5 \
    --max-time "$CURL_TIMEOUT" \
    "$SERVER" >/dev/null
then
    ok "GitLab reachable"
else
    fail "Cannot reach GitLab"
fi

################################################################################
## GitOps Repository
################################################################################

section "GitOps Repository"

if [[ -n "${GITLAB_TOKEN:-}" ]] && [[ -n "$GITLAB_HOST" ]]
then

    # Private repository: verify reachability through the GitLab API, which
    # accepts the same PRIVATE-TOKEN the CI pipeline uses. This also covers
    # the SSH remote: this service runs as root without the deploy key, so
    # `git ls-remote` over SSH cannot succeed here.
    GITLAB_PROJECT="${GITLAB_PROJECT_PATH//\//%2F}"

    # Name the cause from the HTTP status: an expired token (401) used to
    # read "Cannot access repository" (issue #115).
    api_code="$(GITLAB_API_TIMEOUT="$CURL_TIMEOUT" gitlab_api_code \
        "https://${GITLAB_HOST}/api/v4/projects/${GITLAB_PROJECT}/repository/branches/${GITOPS_BRANCH}" \
        "$GITLAB_TOKEN")"
    api_reason="$(gitlab_api_reason "$api_code")"

    if [[ -z "$api_reason" ]]
    then

        ok "Repository reachable (via API)"

    else

        fail "$api_reason"

    fi

elif git ls-remote \
    --heads \
    "$GITOPS_REPO" \
    "$GITOPS_BRANCH" \
    >/dev/null 2>&1
then

    ok "Repository reachable"

else

    fail "Cannot access repository"

fi

################################################################################
## Local Worktree
################################################################################

if [[ -d "$WORKTREE" ]]
then

    ok "Worktree exists"

    if [[ -f "$WORKTREE/flake.nix" ]]
    then
        ok "flake.nix found"
    else
        fail "flake.nix missing"
    fi

    if [[ -f "$WORKTREE/flake.lock" ]]
    then
        ok "flake.lock found"
    else
        warn "flake.lock missing"
    fi

    if (
        cd "$WORKTREE"

        nix flake metadata >/dev/null
    )
    then

        ok "flake metadata OK"

    else

        fail "flake evaluation failed"

    fi

else

    warn "Local GitOps checkout missing"

fi

################################################################################
## Git Repository Integrity
################################################################################

if [[ -d "$WORKTREE/.git" ]]
then

    if (
        cd "$WORKTREE"

        git rev-parse HEAD >/dev/null
    )
    then
        ok "Git repository valid"
    else
        fail "Git repository corrupted"
    fi

fi

################################################################################
## Runner List
################################################################################

RUNNERS="$(
    gitlab-runner --log-format json list --config "$CONFIG" 2>&1 || true
)"

COUNT="$(
    printf '%s\n' "$RUNNERS" |
        grep -c '.*"Executor".*"URL".*' || true
)"

if (( COUNT > 0 ))
then

    ok "${COUNT} configured runner(s)"

else

    warn "No configured runners"

fi

################################################################################
## System State
################################################################################

STATE="$(
    systemctl is-system-running || true
)"

case "$STATE" in

    running)

        ok "System running"

        ;;

    degraded)

        warn "System degraded"

        ;;

    initializing | starting)

        # Still booting (or catching up after resume). Not a runner fault,
        # and restarting the runner (reconcile) would not help.
        warn "System state: $STATE"

        ;;

    *)

        fail "System state: $STATE"

        ;;

esac

################################################################################
## Summary
################################################################################

section "Summary"

log "Host               : ${HOST_NAME}"
log "Repository         : ${GITOPS_REPO}"
log "Branch             : ${GITOPS_BRANCH}"

log ""

log "Checks             : ${TOTAL}"
log "Passed             : ${PASS}"
log "Warnings           : ${WARN}"
log "Failures           : ${FAIL}"

################################################################################
## Write JSON state
################################################################################

STATE_FILE="${RUNNER_HEALTH_STATE_FILE:-/var/lib/gitlab-runner-health/health-state.json}"
mkdir -p "$(dirname "$STATE_FILE")"

cat > "$STATE_FILE" <<EOF
{
  "timestamp": "$(date -Iseconds)",
  "host": "${HOST_NAME}",
  "result": "$([ "$FAIL" -eq 0 ] && echo "healthy" || echo "unhealthy")",
  "checks": {
    "total": ${TOTAL},
    "pass": ${PASS},
    "warn": ${WARN},
    "fail": ${FAIL}
  },
  "details": []
}
EOF

################################################################################
## Exit
################################################################################

if (( FAIL == 0 ))
then

    log ""
    log "Fleet GitLab Runner HEALTHY"

    exit 0

fi

log ""
log "Fleet GitLab Runner UNHEALTHY"

exit 1
