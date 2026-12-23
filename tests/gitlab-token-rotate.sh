#!/run/current-system/sw/bin/bash
# gitlab-token-rotate.sh — unit tests for the publish path of
# scripts/gitlab-token-rotate.sh
#
# GitLab's rotate call revokes the old token at once, so after a rotation the
# only copy of the new token is the commit in the service's worktree until it
# is pushed. A failed push used to be followed, on the next run, by
# `checkout -B main origin/main`, which discarded that commit (issue #106).
# These tests pin:
#   - a pending (unpushed) rotation commit is pushed first, before the API
#     is queried with the now-revoked host token
#   - it is rebased when origin moved on
#   - a push that fails again keeps the commit for the next run
#
# origin is a local bare repository; curl is stubbed to fail like a revoked
# token, so reaching the API query is visible as "failed to query token info".
#
# Usage: bash gitlab-token-rotate.sh <path-to-gitlab-token-rotate.sh>
set -euo pipefail

rotate="${1:?usage: gitlab-token-rotate.sh <gitlab-token-rotate.sh>}"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.org
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.org
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home" GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig"
mkdir -p "$HOME"
git config --global init.defaultBranch main

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}

mkdir -p "$tmp/bin"
printf '#!/bin/sh\nexit 22\n' > "$tmp/bin/curl"
chmod +x "$tmp/bin/curl"
printf 'glpat-revoked\n' > "$tmp/token"

# setup <name>: origin bare repo + a worktree one rotation commit ahead of it
setup() {
  local d="$tmp/$1"
  git init --quiet --bare "$d/origin.git"
  git clone --quiet "$d/origin.git" "$d/seed" 2>/dev/null
  mkdir -p "$d/seed/secrets"
  echo 'gitlab_token: ENC[old]' > "$d/seed/secrets/gitlab.yaml"
  git -C "$d/seed" add . && git -C "$d/seed" commit --quiet -m init
  git -C "$d/seed" push --quiet origin HEAD:main
  git clone --quiet "$d/origin.git" "$d/wt"
  echo 'gitlab_token: ENC[new]' > "$d/wt/secrets/gitlab.yaml"
  git -C "$d/wt" commit --quiet -am "chore(secrets): rotate gitlab host token"
  echo "$d"
}

run_rotate() { # run_rotate <dir> -> rc, output in <dir>/out.log
  set +e
  env PATH="$tmp/bin:$PATH" NOTIFY_DISABLE=1 \
    GITLAB_REPO="$1/origin.git" GITLAB_BRANCH=main \
    GITLAB_TOKEN_FILE="$tmp/token" WORKTREE="$1/wt" \
    bash "$rotate" > "$1/out.log" 2>&1
  rc=$?
  set -e
}

origin_token() { git -C "$1/origin.git" show main:secrets/gitlab.yaml; }
ahead() { git -C "$1/wt" fetch --quiet origin main && git -C "$1/wt" rev-list --count origin/main..main; }

# 1. A pending rotation commit is pushed before the API is touched.
d="$(setup pending)"
run_rotate "$d"
check "pending rotation: exits 0" "0" "$rc"
check "pending rotation: the new token reaches origin" "gitlab_token: ENC[new]" "$(origin_token "$d")"
check "pending rotation: the revoked token is not used for the API" "no" \
  "$(grep -q 'failed to query token info' "$d/out.log" && echo yes || echo no)"

# 2. origin moved on: the rotation commit is rebased, nothing is lost.
d="$(setup moved)"
echo docs > "$d/seed/NOTES" && git -C "$d/seed" add NOTES \
  && git -C "$d/seed" commit --quiet -m docs && git -C "$d/seed" push --quiet origin HEAD:main
run_rotate "$d"
check "origin moved: exits 0" "0" "$rc"
check "origin moved: the new token reaches origin" "gitlab_token: ENC[new]" "$(origin_token "$d")"
check "origin moved: the other commit is kept" "docs" "$(git -C "$d/origin.git" show main:NOTES)"

# 3. The push fails again: the commit stays for the next run.
d="$(setup rejected)"
printf '#!/bin/sh\nexit 1\n' > "$d/origin.git/hooks/pre-receive"
chmod +x "$d/origin.git/hooks/pre-receive"
run_rotate "$d"
check "push rejected: exits non-zero" "1" "$rc"
check "push rejected: the rotation commit is kept" "1" "$(ahead "$d")"
check "push rejected: origin still has the old token" "gitlab_token: ENC[old]" "$(origin_token "$d")"

# 4. Nothing pending: the normal path queries the API (here: revoked -> error).
d="$(setup clean)"
git -C "$d/wt" reset --quiet --hard origin/main
run_rotate "$d"
check "nothing pending: the API is queried" "yes" \
  "$(grep -q 'failed to query token info' "$d/out.log" && echo yes || echo no)"

[[ "$fail" == 0 ]] || { echo "--- last run output"; cat "$d/out.log"; }
exit "$fail"
