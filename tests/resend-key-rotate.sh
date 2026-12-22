#!/run/current-system/sw/bin/bash
# resend-key-rotate.sh — unit test for scripts/resend-key-rotate.sh
#
# The Resend API key is rotated without an email outage: the key replaced
# by the *previous* rotation (long since deployed) is deleted first, then a
# new key is created, verified, persisted (SOPS + GitOps push), and the key
# it replaces is remembered for the next run. If persisting fails, the new
# key is deleted again so no orphan key with full access is left behind.
# curl is stubbed; no network.
#
# Usage: bash resend-key-rotate.sh <path-to-resend-key-rotate.sh>
set -euo pipefail

script="${1:?usage: resend-key-rotate.sh <resend-key-rotate.sh>}"
# shellcheck source=/dev/null
source "$script"

fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Fake Resend API: records every call, answers from canned responses.
calls="$tmp/calls"
: > "$calls"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<EOF
#!${BASH}
method=GET url="" auth=""
while (( \$# )); do
  case "\$1" in
    -X) method="\$2"; shift ;;
    -H) [[ "\$2" == Authorization:* ]] && auth="\${2#Authorization: Bearer }"; shift ;;
    -d|--data|-o|-w) shift ;;
    http*) url="\$1" ;;
  esac
  shift
done
echo "\$method \$url \$auth" >> "$calls"
case "\$method \$url" in
  "POST https://api.resend.com/api-keys") echo '{"id":"key-new","token":"re_newtoken"}' ;;
  "GET https://api.resend.com/api-keys")
    if [[ "\$auth" == "re_newtoken" || "\$auth" == "re_oldtoken" ]]; then echo '{"data":[]}'; else exit 22; fi ;;
  DELETE*) echo '' ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"

persisted=""
persist_secret() { # stub: record what would be re-encrypted and pushed
  persisted="$*"
  [[ "${PERSIST_FAILS:-0}" == 0 ]]
}

check() { # check <desc> <condition-command...>
  local desc="$1"
  shift
  if "$@"; then echo "ok   - ${desc}"; else echo "FAIL - ${desc}"; fail=1; fi
}

# ── Normal rotation ───────────────────────────────────────────────────────
: > "$calls"
persisted=""
resend_rotate re_oldtoken key-old key-older >/dev/null 2>&1 && rc=0 || rc=$?
check "rotation succeeds" test "$rc" -eq 0
check "the previous rotation's key is deleted before a new one is created" \
  bash -c "grep -nE '^(DELETE .*/key-older|POST )' '$calls' | head -n1 | grep -q 'DELETE https://api.resend.com/api-keys/key-older re_oldtoken'"
check "a new key is created with the current key" grep -q '^POST https://api.resend.com/api-keys re_oldtoken$' "$calls"
check "the new key is verified before it is persisted" grep -q '^GET https://api.resend.com/api-keys re_newtoken$' "$calls"
check "the new token, its id and the replaced key id are persisted" test "$persisted" = "re_newtoken key-new key-old"
check "the key being replaced is not deleted yet (still deployed)" bash -c "! grep -q 'DELETE .*/key-old ' '$calls'"

# ── First rotation: no previous key id known ──────────────────────────────
: > "$calls"
resend_rotate re_oldtoken "" "" >/dev/null 2>&1 && rc=0 || rc=$?
check "first rotation succeeds without known key ids" test "$rc" -eq 0
check "first rotation deletes nothing" bash -c "! grep -q '^DELETE' '$calls'"

# ── Persisting fails: the new key must not be left behind ────────────────
: > "$calls"
PERSIST_FAILS=1 resend_rotate re_oldtoken key-old "" >/dev/null 2>&1 && rc=0 || rc=$?
check "a failed persist fails the rotation" test "$rc" -ne 0
check "a failed persist deletes the new key again" grep -q '^DELETE https://api.resend.com/api-keys/key-new ' "$calls"
check "a failed persist keeps the current key" bash -c "! grep -q 'DELETE .*/key-old ' '$calls'"

# ── A current key that the API rejects aborts before creating anything ──
: > "$calls"
resend_rotate re_revoked key-old "" >/dev/null 2>&1 && rc=0 || rc=$?
check "an invalid current key aborts" test "$rc" -ne 0
check "an invalid current key creates no new key" bash -c "! grep -q '^POST' '$calls'"

exit "$fail"
