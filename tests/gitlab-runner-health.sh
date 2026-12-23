#!/run/current-system/sw/bin/bash
# gitlab-runner-health.sh — unit tests for scripts/gitlab-runner-health.sh
#
# The GitOps remote is an SSH URL (git@gitlab.com:owner/repo.git). The health
# script only understood https:// remotes, so it curled the SSH string
# ("Cannot reach GitLab") and, without a token path, ran `git ls-remote` as
# root with no SSH key ("Cannot access repository"). Every run failed and
# triggered gitlab-runner-reconcile (issue #104). These tests pin:
#   - remote parsing for https, scp-style SSH and ssh:// URLs
#   - an SSH remote is checked at https://<host> and through the API
#   - a booting system ("starting") is a warning, not a runner failure
#
# Commands with side effects are stubbed; curl records the URLs it is given.
#
# Usage: bash gitlab-runner-health.sh <path-to-gitlab-runner-health.sh>
set -euo pipefail

health="${1:?usage: gitlab-runner-health.sh <gitlab-runner-health.sh>}"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}

################################################################################
## Remote parsing
################################################################################

# shellcheck source=/dev/null
source "$health"
set +e

check "scp-style SSH remote" "gitlab.com willisivali/nixos-infrastructure" \
  "$(gitlab_remote_parse git@gitlab.com:willisivali/nixos-infrastructure.git)"
check "https remote" "gitlab.com willisivali/nixos-infrastructure" \
  "$(gitlab_remote_parse https://gitlab.com/willisivali/nixos-infrastructure.git)"
check "https remote without .git" "gitlab.example.org group/sub/repo" \
  "$(gitlab_remote_parse https://gitlab.example.org/group/sub/repo)"
check "ssh:// remote with port" "gitlab.com willisivali/nixos-infrastructure" \
  "$(gitlab_remote_parse ssh://git@gitlab.com:2222/willisivali/nixos-infrastructure.git)"
gitlab_remote_parse "" >/dev/null
check "empty remote is rejected" "1" "$?"
gitlab_remote_parse "/srv/git/repo" >/dev/null
check "local path is rejected" "1" "$?"
set -e

################################################################################
## Whole-script runs with stubbed commands
################################################################################

bin="$tmp/bin"
mkdir -p "$bin"
cat > "$bin/systemctl" <<EOF
#!/bin/sh
case "\$1" in
  is-system-running) echo "\${STUB_STATE:-running}" ;;
esac
exit 0
EOF
cat > "$bin/gitlab-runner" <<'EOF'
#!/bin/sh
case "$*" in
  *verify*) echo 'Verifying runner... is valid' ;;
  *list*) echo '{"Executor":"shell","URL":"https://gitlab.com"}' ;;
esac
EOF
cat > "$bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/argv.log"
for a in "\$@"; do case "\$a" in https://*) echo "\$a" >> "$tmp/curl.log" ;; esac; done
case "\$*" in *"--header @-"*) cat >/dev/null ;; esac
case "\$*" in *http_code*) printf '%s' "\${STUB_HTTP_CODE:-200}" ;; esac
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$bin/nix"
chmod +x "$bin"/*
printf '[[runners]]\n' > "$tmp/config.toml"
printf 'glpat-test\n' > "$tmp/token"

run_health() { # run_health <state> -> sets rc, state file at $tmp/state.json
  rm -f "$tmp/curl.log" "$tmp/state.json" "$tmp/argv.log"
  mkdir -p "$tmp/home"
  set +e
  env PATH="$bin:$PATH" HOME="$tmp/home" STUB_STATE="$1" \
    GITOPS_REPO="git@gitlab.com:willisivali/nixos-infrastructure.git" \
    GITOPS_BRANCH=main HOST_NAME=prague \
    GITOPS_WORKTREE="$tmp/no-worktree" \
    GITLAB_RUNNER_CONFIG="$tmp/config.toml" \
    GITLAB_TOKEN_FILE="$tmp/token" \
    RUNNER_HEALTH_STATE_FILE="$tmp/state.json" \
    bash "$health" > "$tmp/out.log" 2>&1
  rc=$?
  set -e
}

run_health running
check "SSH remote: healthy run exits 0" "0" "$rc"
check "SSH remote: GitLab reachability checks https://gitlab.com" "yes" \
  "$(grep -qx 'https://gitlab.com' "$tmp/curl.log" 2>/dev/null && echo yes || echo no)"
check "SSH remote: repository checked through the API" "yes" \
  "$(grep -qx 'https://gitlab.com/api/v4/projects/willisivali%2Fnixos-infrastructure/repository/branches/main' "$tmp/curl.log" 2>/dev/null && echo yes || echo no)"
check "state file records healthy" "healthy" \
  "$(jq -r .result "$tmp/state.json" 2>/dev/null)"

# An expired API token is named as such, not as an inaccessible repository,
# and the token never appears on curl's command line (issue #115).
STUB_HTTP_CODE=401 run_health running
check "API 401: health fails" "1" "$rc"
check "API 401: the rejected token is named" yes \
  "$(grep -q 'rejected the API token' "$tmp/out.log" && echo yes || echo no)"
check "API 401: token not on curl's command line" no \
  "$(grep -q 'glpat-test' "$tmp/argv.log" && echo yes || echo no)"
STUB_HTTP_CODE=000 run_health running
check "API no answer: GitLab unreachable is named" yes \
  "$(grep -q 'GitLab unreachable' "$tmp/out.log" && echo yes || echo no)"

run_health starting
check "booting system (starting) does not fail the runner" "0" "$rc"
check "booting system is reported as a warning" "yes" \
  "$(grep -q '⚠ System state: starting' "$tmp/out.log" && echo yes || echo no)"

run_health maintenance
check "other non-running states still fail" "1" "$rc"

[[ "$fail" == 0 ]] || { echo "--- last run output"; cat "$tmp/out.log"; }
exit "$fail"
