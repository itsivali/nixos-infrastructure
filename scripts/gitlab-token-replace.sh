#!/usr/bin/env bash
# gitlab-token-replace.sh — replace the host GitLab token in SOPS
#
# For a token that is expired, revoked or compromised. Self-rotation
# (gitlab-token-rotate.sh) only works while the token is still valid, and
# GitLab lets a non-admin create an api-scoped personal access token only in
# the web UI, so this takes one created there (issue #117):
#
#   1. opens the token page with the name and scopes filled in
#   2. reads the token without echoing it (or from stdin when piped)
#   3. checks it with GitLab: active, `api` scope, your account, the
#      repository readable — refuses otherwise
#   4. writes it into secrets/gitlab.yaml with sops (every other key kept)
#
# The token never appears in output or on any command line. Afterwards,
# commit secrets/gitlab.yaml through ivali flow and rebuild; the rotation
# timer then renews it 7 days before each expiry.
#
# Usage: scripts/gitlab-token-replace.sh [--sops-file FILE] [--no-browser]
# Run it in your own terminal (it prompts for the token).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/gitlab-token.sh
source "${SCRIPT_DIR}/lib/gitlab-token.sh"

API_BASE="${GITLAB_API_BASE:-https://gitlab.com/api/v4}"
PROJECT="${GITLAB_PROJECT:-willisivali/nixos-infrastructure}"
EXPECT_USER="${GITLAB_EXPECT_USER:-willisivali}"
SOPS_FILE="${SCRIPT_DIR}/../secrets/gitlab.yaml"
OPEN_BROWSER=1

while (( $# )); do
  case "$1" in
    --sops-file) SOPS_FILE="${2:?--sops-file needs a path}"; shift 2 ;;
    --no-browser) OPEN_BROWSER=0; shift ;;
    -h | --help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

die() { echo "gitlab-token-replace: $*" >&2; exit 1; }

[[ -f "$SOPS_FILE" ]] || die "no such file: $SOPS_FILE"

name="prague-host-$(date +%Y%m%d)"
page="https://gitlab.com/-/user_settings/personal_access_tokens?name=${name}&scopes=api,write_repository&description=prague%20host%20automation"

cat <<EOF
Create a personal access token on GitLab:

  ${page}

  name:    ${name}
  scopes:  api, write_repository   (full API and Git access for prague's automation)
  expiry:  up to 1 year; the rotation timer renews it 7 days before expiry

EOF

if (( OPEN_BROWSER )) && [[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] && command -v xdg-open >/dev/null; then
  xdg-open "$page" >/dev/null 2>&1 &
fi

token=""
if [[ -t 0 ]]; then
  read -rsp "Paste the new token (input hidden): " token
  echo
else
  IFS= read -r token || true
fi
token="${token//[[:space:]]/}"

[[ "$token" =~ ^glpat-[A-Za-z0-9_.-]{20,}$ ]] || die "that is not a GitLab personal access token (expected glpat-…)"

info="$(gitlab_token_api "$token" GET "${API_BASE}/personal_access_tokens/self" 2>/dev/null)" ||
  die "GitLab rejected the token (expired, revoked or mistyped)"
[[ "$(jq -r '.active' <<<"$info")" == "true" && "$(jq -r '.revoked' <<<"$info")" == "false" ]] ||
  die "the token is not active"
jq -e '.scopes | index("api")' <<<"$info" >/dev/null ||
  die "the token lacks the api scope (has: $(jq -r '.scopes | join(", ")' <<<"$info"))"

user="$(gitlab_token_api "$token" GET "${API_BASE}/user" 2>/dev/null | jq -r '.username // empty')"
[[ "$user" == "$EXPECT_USER" ]] || die "the token belongs to '${user:-unknown}', not ${EXPECT_USER}"

gitlab_token_api "$token" GET "${API_BASE}/projects/${PROJECT//\//%2F}" >/dev/null 2>&1 ||
  die "the token cannot read ${PROJECT}"

sops_set_gitlab_token "$SOPS_FILE" "$token" || die "could not write $SOPS_FILE (sops/age key?)"

stored_hash="$(sops --decrypt --extract '["gitlab_token"]' "$SOPS_FILE" | sha256sum | cut -d' ' -f1)"
wanted_hash="$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)"
unset token
[[ "$stored_hash" == "$wanted_hash" ]] || die "verification failed: the stored token differs"

cat <<EOF
Token accepted and stored in ${SOPS_FILE}
  name:    $(jq -r '.name' <<<"$info")
  scopes:  $(jq -r '.scopes | join(", ")' <<<"$info")
  expires: $(jq -r '.expires_at // "never"' <<<"$info")

Next: commit it through ivali flow, merge, and rebuild:
  ivali flow start security "rotate the gitlab host token"
  ivali flow commit "rotate the gitlab host token" && ivali flow push && ivali flow mr
EOF
