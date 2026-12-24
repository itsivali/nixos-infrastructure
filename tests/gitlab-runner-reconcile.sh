#!/run/current-system/sw/bin/bash
# gitlab-runner-reconcile.sh — unit tests for scripts/gitlab-runner-reconcile.sh
#
# Reconcile mailed twice per failing run and a full report after every
# successful run: about 24 mails in two days for one unchanged condition (an
# expired API token), labelled "Repo: inaccessible" (issue #115). It also
# ran notify.sh from the operator's checkout under /home as root. These
# tests pin:
#   - the cause is named (rejected token, unreachable) in the report
#   - one mail for a new failure; none while it is unchanged; a reminder
#     after 24 h; a new mail when the failure changes
#   - one "recovered" mail when it clears, then silence on successful runs
#   - notify comes from the script's own (packaged) directory, never /home
#
# Usage: bash gitlab-runner-reconcile.sh <scripts-dir>
set -euo pipefail

scripts="${1:?usage: gitlab-runner-reconcile.sh <scripts-dir>}"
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

# A copy of the scripts with notify.sh replaced by a recorder, so the
# default (the script's own directory) is what gets exercised.
cp -r "$scripts" "$tmp/scripts"
chmod -R u+w "$tmp/scripts"
cat > "$tmp/scripts/notify.sh" <<EOF
#!/bin/sh
printf '%s\n---\n' "\$1" >> "$tmp/mail.log"
EOF
chmod +x "$tmp/scripts/notify.sh"

mkdir -p "$tmp/bin" "$tmp/worktree"
touch "$tmp/worktree/flake.nix" "$tmp/config.toml" "$tmp/runner-token"
printf 'glpat-test\n' > "$tmp/gitlab-token"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/systemctl"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/git.log"\nexit 128\n' "$tmp" > "$tmp/bin/git"
printf '#!/bin/sh\necho prague\n' > "$tmp/bin/hostname"
cat > "$tmp/bin/curl" <<EOF
#!/bin/sh
case "\$*" in *"--header @-"*) cat >/dev/null ;; esac
case "\$*" in
  *http_code*) printf '%s' "\${STUB_CODE:-200}"; [ "\${STUB_CODE:-200}" = 000 ] && exit 7; exit 0 ;;
  *) [ "\${STUB_CODE:-200}" = 000 ] && exit 7; exit 0 ;;
esac
EOF
chmod +x "$tmp/bin"/*

mails() { [[ -f "$tmp/mail.log" ]] && grep -c '^---$' "$tmp/mail.log" || echo 0; }

reconcile() { # reconcile <http-code> [env...] -> rc
  local code="$1"
  shift
  set +e
  env PATH="$tmp/bin:$PATH" STUB_CODE="$code" HOST_NAME=prague \
    LOCK_FILE="$tmp/lock" CONFIG="$tmp/config.toml" TOKEN_FILE="$tmp/runner-token" \
    GITLAB_TOKEN_FILE="$tmp/gitlab-token" GITOPS_WORKTREE="$tmp/worktree" \
    STATE_FILE="$tmp/state.json" NOTIFY_STATE="$tmp/notified" "$@" \
    bash "$tmp/scripts/gitlab-runner-reconcile.sh" > "$tmp/out.log" 2>&1
  rc=$?
  set -e
}

reconcile 401
check "expired token: run fails" "1" "$rc"
check "expired token: one mail" "1" "$(mails)"
check "expired token: the mail names the rejected token" yes \
  "$(grep -q 'rejected the API token' "$tmp/mail.log" && echo yes || echo no)"
check "expired token: not called an inaccessible repository" no \
  "$(grep -q 'Repo: inaccessible' "$tmp/mail.log" && echo yes || echo no)"

reconcile 401
reconcile 401
check "unchanged failure: no further mail" "1" "$(mails)"

touch -d '25 hours ago' "$tmp/notified"
reconcile 401
check "unchanged after 24 h: one reminder" "2" "$(mails)"

reconcile 000
check "failure changes (now unreachable): one mail" "3" "$(mails)"
check "unreachable is named" yes "$(tail -n 30 "$tmp/mail.log" | grep -q 'unreachable' && echo yes || echo no)"

reconcile 200
check "recovery: run succeeds" "0" "$rc"
check "recovery: one recovered mail" "4" "$(mails)"
check "recovery mail says recovered" yes "$(tail -n 20 "$tmp/mail.log" | grep -qi 'recovered' && echo yes || echo no)"

reconcile 200
reconcile 200
check "healthy runs: silent" "4" "$(mails)"

# The GitOps checkout belongs to the reconciler. Reconcile used to create it
# by cloning https://oauth2:<token>@gitlab.com/… — the token stored in plain
# text in .git/config, and quoted by git in an error line that went into
# the report mail (issue #120). Now a missing checkout is reported only.
rm -f "$tmp/git.log"
reconcile 200 GITOPS_WORKTREE="$tmp/no-worktree"
check "missing checkout: reported as a failure" "1" "$rc"
check "missing checkout: not created" no "$([[ -e "$tmp/no-worktree" ]] && echo yes || echo no)"
check "missing checkout: no clone attempted" no "$([[ -s "$tmp/git.log" ]] && echo yes || echo no)"
check "missing checkout: the mail says so" yes \
  "$(tail -n 30 "$tmp/mail.log" | grep -qi 'checkout missing' && echo yes || echo no)"
check "missing checkout: token in no mail" no "$(grep -q 'glpat-test' "$tmp/mail.log" && echo yes || echo no)"
check "missing checkout: token in no log" no "$(grep -q 'glpat-test' "$tmp/out.log" && echo yes || echo no)"

check "never runs scripts from /home" no \
  "$(grep -q '/home/' "$scripts/gitlab-runner-reconcile.sh" && echo yes || echo no)"

[[ "$fail" == 0 ]] || { echo "--- out"; cat "$tmp/out.log"; echo "--- mails"; cat "$tmp/mail.log" 2>/dev/null; }
exit "$fail"
