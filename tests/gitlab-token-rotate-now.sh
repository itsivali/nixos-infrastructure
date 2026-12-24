#!/run/current-system/sw/bin/bash
# gitlab-token-rotate-now.sh — rotation path of scripts/gitlab-token-rotate.sh
#
# Issue #117: `--now` rotates a still-valid token regardless of how long it
# has left, and the token never goes on a command line (curl header on
# stdin, jq from a file, sops given its config explicitly — sops looks for
# .sops.yaml from the current directory, which is / under systemd). Real
# sops + age with a throwaway key; a bare origin; curl plays GitLab.
#
# Usage: bash gitlab-token-rotate-now.sh <scripts-dir>
set -euo pipefail

scripts="$(cd "${1:?usage: gitlab-token-rotate-now.sh <scripts-dir>}" && pwd)"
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

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.org
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.org
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home" GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig"
mkdir -p "$HOME"
git config --global init.defaultBranch main

export SOPS_AGE_KEY_FILE="$tmp/age.key"
age-keygen -o "$SOPS_AGE_KEY_FILE" 2>/dev/null
recipient="$(grep -o 'age1[0-9a-z]*' "$SOPS_AGE_KEY_FILE" | head -1)"

OLD="glpat-OLDOLDOLDOLDOLDOLDOLD"
ROTATED="glpat-ROTATEDrotatedROTATED99"

# origin: .sops.yaml + encrypted secrets/gitlab.yaml.
git init --quiet --bare "$tmp/origin.git"
git clone --quiet "$tmp/origin.git" "$tmp/seed" 2>/dev/null
mkdir -p "$tmp/seed/secrets"
printf 'creation_rules:\n  - path_regex: secrets/.*\\.yaml$\n    age: %s\n' "$recipient" > "$tmp/seed/.sops.yaml"
printf 'gitlab_token: %s\nrunner_note: keep-me\n' "$OLD" > "$tmp/plain.yaml"
(cd "$tmp/seed" && sops --encrypt --filename-override secrets/gitlab.yaml "$tmp/plain.yaml" > secrets/gitlab.yaml)
git -C "$tmp/seed" add . && git -C "$tmp/seed" commit --quiet -m init
git -C "$tmp/seed" push --quiet origin HEAD:main 2>/dev/null

printf '%s\n' "$OLD" > "$tmp/token"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/argv.log"
case "\$*" in *"--header @-"*|*"-H @-"*) cat >/dev/null ;; esac
case "\$*" in
  *self/rotate*) echo "rotate" >> "$tmp/rotations"; echo '{"id":2,"token":"$ROTATED","expires_at":"2027-01-23"}' ;;
  *personal_access_tokens/self*) echo '{"id":1,"expires_at":"2027-10-01","scopes":["api"]}' ;;
  *) echo "unexpected curl \$*" >&2; exit 2 ;;
esac
EOF
chmod +x "$tmp/bin/curl"

rotate() { # rotate [args...] -> rc; run from / like systemd
  rm -f "$tmp/argv.log"
  set +e
  (cd / && env PATH="$tmp/bin:$PATH" NOTIFY_DISABLE=1 GITLAB_REPO="$tmp/origin.git" GITLAB_BRANCH=main \
    GITLAB_TOKEN_FILE="$tmp/token" WORKTREE="$tmp/wt" GITLAB_API_BASE="https://gitlab.example/api/v4" \
    bash "$scripts/gitlab-token-rotate.sh" "$@") > "$tmp/out.log" 2>&1
  rc=$?
  set -e
}

origin_token() {
  rm -rf "$tmp/check" && git clone --quiet "$tmp/origin.git" "$tmp/check" 2>/dev/null
  (cd "$tmp/check" && sops --decrypt --extract '["gitlab_token"]' secrets/gitlab.yaml 2>/dev/null)
}

rotate
check "far from expiry: nothing to do" "0" "$rc"
check "far from expiry: no rotation requested" no "$([[ -e "$tmp/rotations" ]] && echo yes || echo no)"

rotate --now
check "--now: succeeds" "0" "$rc"
check "--now: one rotation requested" "1" "$(wc -l < "$tmp/rotations" 2>/dev/null || echo 0)"
check "--now: origin holds the rotated token" "$ROTATED" "$(origin_token)"
check "--now: other keys kept" "keep-me" "$(cd "$tmp/check" && sops --decrypt --extract '["runner_note"]' secrets/gitlab.yaml 2>/dev/null)"
check "--now: old token not on curl's command line" no "$(grep -q "$OLD" "$tmp/argv.log" && echo yes || echo no)"
check "--now: rotated token never printed" no "$(grep -q "$ROTATED" "$tmp/out.log" && echo yes || echo no)"

[[ "$fail" == 0 ]] || { echo "--- out"; cat "$tmp/out.log"; }
exit "$fail"
