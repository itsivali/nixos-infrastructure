#!/run/current-system/sw/bin/bash
# gitlab-token-replace.sh — unit tests for scripts/gitlab-token-replace.sh
#
# The host GitLab token expired; self-rotation cannot revive an expired
# token and GitLab does not let a non-admin mint an api-scoped PAT through
# the API. gitlab-token-replace.sh takes a token the operator creates in the
# web UI, checks it against GitLab and writes it into secrets/gitlab.yaml
# with sops (issue #117). These tests use real sops + age (a throwaway key)
# and a curl stub playing GitLab, and pin:
#   - a valid token (active, api scope, the right account, the repository
#     readable) replaces gitlab_token; other keys are kept
#   - expired, under-scoped, wrong-account or malformed tokens are refused
#     and the file is left byte-for-byte unchanged
#   - the token never appears in output or on curl's command line
#
# Usage: bash gitlab-token-replace.sh <scripts-dir>
set -euo pipefail

scripts="${1:?usage: gitlab-token-replace.sh <scripts-dir>}"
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

# A throwaway age key and a sops-encrypted secrets/gitlab.yaml.
export SOPS_AGE_KEY_FILE="$tmp/age.key"
age-keygen -o "$SOPS_AGE_KEY_FILE" 2>/dev/null
recipient="$(grep -o 'age1[0-9a-z]*' "$SOPS_AGE_KEY_FILE" | head -1)"
mkdir -p "$tmp/repo/secrets"
printf 'creation_rules:\n  - path_regex: secrets/.*\\.yaml$\n    age: %s\n' "$recipient" > "$tmp/repo/.sops.yaml"
printf 'gitlab_token: glpat-OLDOLDOLDOLDOLDOLDOLD\nrunner_note: keep-me\n' > "$tmp/plain.yaml"
(cd "$tmp/repo" && sops --encrypt --filename-override secrets/gitlab.yaml "$tmp/plain.yaml" > secrets/gitlab.yaml)
cp "$tmp/repo/secrets/gitlab.yaml" "$tmp/original.yaml"

# curl stub: GitLab as seen by the token in the PRIVATE-TOKEN header (stdin).
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/argv.log"
case "\$*" in *"--header @-"*|*"-H @-"*) cat >/dev/null ;; esac
case "\${STUB_STATE:-valid}:\$*" in
  expired:*) echo '{"error":"invalid_token"}'; exit 22 ;;
  *personal_access_tokens/self*)
    case "\${STUB_STATE:-valid}" in
      noapi) echo '{"name":"prague-host","active":true,"revoked":false,"scopes":["read_repository"],"expires_at":"2027-12-23"}' ;;
      *) echo '{"name":"prague-host","active":true,"revoked":false,"scopes":["api","write_repository"],"expires_at":"2027-12-23"}' ;;
    esac ;;
  wronguser:*"/user "*|wronguser:*"/user") echo '{"username":"someone-else"}' ;;
  *"/user "*|*"/user") echo '{"username":"willisivali"}' ;;
  *projects/*) echo '{"path_with_namespace":"willisivali/nixos-infrastructure"}' ;;
  *) echo "unexpected curl \$*" >&2; exit 2 ;;
esac
EOF
chmod +x "$tmp/bin/curl"

NEW="glpat-NEWnewNEWnewNEWnew1234"

replace() { # replace <token> [env...] -> rc; output in $tmp/out.log
  local token="$1"
  shift
  rm -f "$tmp/argv.log"
  set +e
  printf '%s\n' "$token" | env PATH="$tmp/bin:$PATH" GITLAB_API_BASE="https://gitlab.example/api/v4" \
    "$@" bash "$scripts/gitlab-token-replace.sh" --sops-file "$tmp/repo/secrets/gitlab.yaml" --no-browser \
    > "$tmp/out.log" 2>&1
  rc=$?
  set -e
}

stored() { (cd "$tmp/repo" && sops --decrypt --extract "[\"$1\"]" secrets/gitlab.yaml 2>/dev/null); }
unchanged() { cmp -s "$tmp/original.yaml" "$tmp/repo/secrets/gitlab.yaml" && echo yes || echo no; }

for state in expired noapi wronguser; do
  replace "$NEW" STUB_STATE="$state"
  check "$state token: refused" "1" "$rc"
  check "$state token: file unchanged" yes "$(unchanged)"
done

replace "not-a-gitlab-token"
check "malformed token: refused" "1" "$rc"
check "malformed token: GitLab not even asked" no "$([[ -s "$tmp/argv.log" ]] && echo yes || echo no)"
check "malformed token: file unchanged" yes "$(unchanged)"

replace "$NEW"
check "valid token: accepted" "0" "$rc"
check "valid token: gitlab_token replaced" "$NEW" "$(stored gitlab_token)"
check "valid token: other keys kept" "keep-me" "$(stored runner_note)"
check "valid token: still encrypted at rest" no "$(grep -q "$NEW" "$tmp/repo/secrets/gitlab.yaml" && echo yes || echo no)"
check "valid token: never printed" no "$(grep -q "$NEW" "$tmp/out.log" && echo yes || echo no)"
check "valid token: never on curl's command line" no "$(grep -q "$NEW" "$tmp/argv.log" && echo yes || echo no)"
check "valid token: expiry reported" yes "$(grep -q '2027-12-23' "$tmp/out.log" && echo yes || echo no)"

[[ "$fail" == 0 ]] || { echo "--- out"; cat "$tmp/out.log"; }
exit "$fail"
