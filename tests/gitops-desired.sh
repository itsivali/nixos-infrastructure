#!/run/current-system/sw/bin/bash
# gitops-desired.sh — unit test for gitops_write_desired in
# scripts/gitops-reconcile.sh
#
# The API derived the desired commit from the operator's working copy and
# ran `git fetch` there (finding 13, issue #135). The reconciler, which
# fetches the GitOps branch on every run, publishes its head instead:
# /var/lib/deployment/desired.json, written atomically, read by the API.
#
# Usage: bash gitops-desired.sh <gitops-reconcile.sh>
set -euo pipefail

lib="${1:?usage: gitops-desired.sh <gitops-reconcile.sh>}"
export HOST_NAME="gitops-desired"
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

sha=0123456789abcdef0123456789abcdef01234567
gitops_write_desired "$tmp/state" main "$sha"
f="$tmp/state/desired.json"
check "desired.json written" yes "$([[ -f "$f" ]] && echo yes || echo no)"
check "commit_sha is the branch head" "$sha" "$(jq -r .commit_sha "$f")"
check "branch recorded" main "$(jq -r .branch "$f")"
check "fetched_at is a timestamp" yes "$(jq -r .fetched_at "$f" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' && echo yes || echo no)"
check "no temp files left" 1 "$(find "$tmp/state" -type f | wc -l | tr -d ' ')"
check "readable by the API (0644)" 644 "$(stat -c %a "$f")"

# A second run replaces it.
gitops_write_desired "$tmp/state" main fedcba9876543210fedcba9876543210fedcba98
check "replaced on the next run" fedcba9876543210fedcba9876543210fedcba98 "$(jq -r .commit_sha "$f")"

# The main body publishes it right after resolving the branch head.
check "called after REMOTE is resolved" yes "$(awk '/^REMOTE="\$\(git rev-parse/{r=1} r && /gitops_write_desired /{print "yes"; exit}' "$lib")"

exit $fail
