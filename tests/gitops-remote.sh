#!/run/current-system/sw/bin/bash
# gitops-remote.sh — unit test for gitops_ensure_remote in
# scripts/gitops-reconcile.sh
#
# The reconciler's checkout (/var/lib/gitops) had origin set to
# https://oauth2:<token>@gitlab.com/… by an old gitlab-runner-reconcile
# clone: a GitLab token in plain text in .git/config (issue #120). The
# reconciler owns the checkout, so each run points origin at GITOPS_REPO
# (SSH, deploy key), which also scrubs a credential-bearing URL.
#
# Usage: bash gitops-remote.sh <gitops-reconcile.sh>
set -euo pipefail

lib="${1:?usage: gitops-remote.sh <gitops-reconcile.sh>}"
export HOST_NAME="gitops-remote"
# shellcheck source=/dev/null
source "$lib"

fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home" GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig"
mkdir -p "$HOME"

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}

want="git@gitlab.com:willisivali/nixos-infrastructure.git"
git init --quiet "$tmp/repo"
# A real-shaped fake token, built at runtime: a literal one in the source
# makes GitHub push protection reject the mirror push (#140).
fake_token="glpat-$(printf 'DEAD%.0s' 1 2 3 4 5)"
git -C "$tmp/repo" remote add origin "https://oauth2:${fake_token}@gitlab.com/willisivali/nixos-infrastructure.git"

gitops_ensure_remote "$tmp/repo" "$want" > "$tmp/out.log" 2>&1
check "origin points at GITOPS_REPO" "$want" "$(git -C "$tmp/repo" remote get-url origin)"
check "no token left in .git/config" no "$(grep -q 'glpat-' "$tmp/repo/.git/config" && echo yes || echo no)"
check "the token is not logged" no "$(grep -q 'glpat-' "$tmp/out.log" && echo yes || echo no)"
check "the change is logged" yes "$(grep -qi 'origin' "$tmp/out.log" && echo yes || echo no)"

: > "$tmp/out.log"
gitops_ensure_remote "$tmp/repo" "$want" > "$tmp/out.log" 2>&1
check "already correct: unchanged and quiet" "" "$(cat "$tmp/out.log")"

exit "$fail"
