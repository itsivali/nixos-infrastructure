# shellcheck shell=bash
# gitlab-api.sh — GitLab API status checks shared by gitlab-runner-health.sh
# and gitlab-runner-reconcile.sh. Sourced, not executed.
#
# The runner alerts called an expired API token (HTTP 401) "Cannot access
# repository" / "Repo: inaccessible", which reads as an outage (issue #115).
# These helpers name the real cause from the HTTP status.

# gitlab_api_code <url> <token>
# Prints the HTTP status of a GET, or 000 when there is no answer. The token
# goes to curl as a header on stdin (-H @-), never on the command line,
# where any local user can read it in /proc/*/cmdline.
gitlab_api_code() {
  local code
  code="$(printf 'PRIVATE-TOKEN: %s\n' "$2" | curl --silent --output /dev/null \
    --write-out '%{http_code}' --location --connect-timeout 5 \
    --max-time "${GITLAB_API_TIMEOUT:-15}" --header @- "$1" 2>/dev/null)" || true
  [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
  printf '%s' "$code"
}

# gitlab_api_reason <http-status>
# Prints nothing for success (2xx), otherwise the cause in plain words.
gitlab_api_reason() {
  case "${1:-}" in
    2??) ;;
    401 | 403) echo "GitLab rejected the API token (HTTP $1): it is expired or revoked; replace gitlab_token in secrets/gitlab.yaml" ;;
    404) echo "GitLab project or branch not found (HTTP 404)" ;;
    000 | "") echo "GitLab unreachable (no HTTP answer)" ;;
    5??) echo "GitLab server error (HTTP $1)" ;;
    *) echo "unexpected HTTP $1 from the GitLab API" ;;
  esac
}
