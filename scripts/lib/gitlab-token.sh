# shellcheck shell=bash
# gitlab-token.sh — handle the host GitLab token without exposing it.
# Sourced by gitlab-token-rotate.sh and gitlab-token-replace.sh (issue #117).
#
# The token never goes on a command line: process arguments are readable by
# every local user (/proc/*/cmdline). curl gets it as a header on stdin,
# jq reads it from a process-substitution file, sops only sees file paths.

# gitlab_token_api <token> <method> <url> [curl args...]
# The response body on stdout; non-zero on any HTTP error.
gitlab_token_api() {
  local token="$1" method="$2" url="$3"
  shift 3
  printf 'PRIVATE-TOKEN: %s\n' "$token" |
    curl -fsS -X "$method" --header @- "$@" "$url"
}

# sops_config_for <file>: the nearest .sops.yaml above <file>. sops looks for
# its config from the current directory, not the file's, so callers pass it.
sops_config_for() {
  local dir
  dir="$(cd "$(dirname "$1")" && pwd)"
  while [[ "$dir" != "/" ]]; do
    [[ -f "$dir/.sops.yaml" ]] && { echo "$dir/.sops.yaml"; return 0; }
    dir="$(dirname "$dir")"
  done
  return 1
}

# sops_set_gitlab_token <sops-file> <token>
# Rewrites gitlab_token in the encrypted file, keeping every other key. The
# file is replaced only when decrypt, edit and re-encrypt all succeed.
sops_set_gitlab_token() {
  local file="$1" token="$2" config dir rc=0
  config="$(sops_config_for "$file")" || return 1
  dir="$(mktemp -d)"
  (
    umask 077
    sops --decrypt --output-type json "$file" > "$dir/plain.json" &&
      jq --rawfile t <(printf '%s' "$token") '.gitlab_token = $t' "$dir/plain.json" > "$dir/new.json" &&
      sops --config "$config" --encrypt --input-type json --output-type yaml \
        --filename-override "$file" "$dir/new.json" > "$dir/new.yaml"
  ) || rc=1
  if (( rc == 0 )); then
    chmod --reference="$file" "$dir/new.yaml" 2>/dev/null || true
    mv -f "$dir/new.yaml" "$file" || rc=1
  fi
  rm -rf "$dir"
  return "$rc"
}
