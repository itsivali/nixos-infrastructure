#!/run/current-system/sw/bin/bash
# gitlab-api.sh — unit tests for scripts/lib/gitlab-api.sh
#
# The runner alerts said "Cannot access repository" / "Repo: inaccessible"
# for an expired API token (HTTP 401), which reads as an outage (issue
# #115). gitlab_api_reason names the real cause from the HTTP status, and
# gitlab_api_code never puts the token on curl's command line, where any
# local user can read it in /proc/*/cmdline.
#
# Usage: bash gitlab-api.sh <scripts/lib/gitlab-api.sh>
set -euo pipefail

lib="${1:?usage: gitlab-api.sh <gitlab-api.sh>}"
# shellcheck source=/dev/null
source "$lib"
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
has() { grep -qF -- "$2" <<<"$1" && echo yes || echo no; }

check "200 is no failure" "" "$(gitlab_api_reason 200)"
check "401 names a rejected token" yes "$(has "$(gitlab_api_reason 401)" "rejected the API token")"
check "401 says what to do" yes "$(has "$(gitlab_api_reason 401)" "gitlab_token")"
check "403 names a rejected token" yes "$(has "$(gitlab_api_reason 403)" "rejected the API token")"
check "000 is unreachable, not a token problem" yes "$(has "$(gitlab_api_reason 000)" "unreachable")"
check "empty code is unreachable" yes "$(has "$(gitlab_api_reason "")" "unreachable")"
check "404 is not found" yes "$(has "$(gitlab_api_reason 404)" "not found")"
check "503 is a server error" yes "$(has "$(gitlab_api_reason 503)" "server error")"
check "418 is reported as unexpected" yes "$(has "$(gitlab_api_reason 418)" "unexpected HTTP 418")"

# gitlab_api_code: the status from curl, the token via stdin, never argv.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$tmp/argv"
cat > "$tmp/stdin"
[ "\${STUB_FAIL:-0}" = 1 ] && { printf '000'; exit 7; }
printf '%s' "\${STUB_CODE:-200}"
EOF
chmod +x "$tmp/bin/curl"

secret="glpat-SECRET-do-not-leak"
code="$(PATH="$tmp/bin:$PATH" STUB_CODE=401 gitlab_api_code "https://gitlab.com/api/v4/x" "$secret")"
check "code: HTTP status returned" "401" "$code"
check "code: token not on curl's command line" no "$(has "$(cat "$tmp/argv")" "$secret")"
check "code: token sent as a header on stdin" yes "$(has "$(cat "$tmp/stdin")" "PRIVATE-TOKEN: $secret")"
code="$(PATH="$tmp/bin:$PATH" STUB_FAIL=1 gitlab_api_code "https://gitlab.com/api/v4/x" "$secret")"
check "code: no answer is 000" "000" "$code"

exit "$fail"
