#!/run/current-system/sw/bin/bash
# notify-recipient.sh — unit test for the alert recipient in scripts/notify.sh
#
# Alerts go out through Resend (services/msmtp) to the address declared in
# Nix (fleet.notifications.email -> /etc/ivali/notify-to). Precedence:
# NOTIFY_TO > the declared file > the notify_email SOPS secret > the
# itsivali@outlook.com default. A fake sendmail captures the message.
#
# Usage: bash notify-recipient.sh <path-to-notify.sh>
set -euo pipefail

notify="${1:?usage: notify-recipient.sh <notify.sh>}"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
printf '#!/bin/sh\ncat > "%s/mail"\n' "$tmp" > "$tmp/bin/sendmail"
printf '#!/bin/sh\necho prague\n' > "$tmp/bin/hostname"
chmod +x "$tmp/bin/sendmail" "$tmp/bin/hostname"

run() { # run <desc> <expected-to> [env...]
  local desc="$1" want="$2"
  shift 2
  rm -f "$tmp/mail"
  env PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$(mktemp -d -p "$tmp")" "$@" \
    bash "$notify" "test message $RANDOM" >/dev/null 2>&1 || true
  local got
  got="$(sed -n 's/^To: //p' "$tmp/mail" 2>/dev/null)"
  if [[ "$got" == "$want" ]]; then
    echo "ok   - ${desc}"
  else
    echo "FAIL - ${desc} (expected To: ${want}, got '${got}')"
    fail=1
  fi
}

printf 'itsivali@outlook.com\n' > "$tmp/notify-to"
printf 'old@outlook.example\n' > "$tmp/secret"

run "declared recipient wins over the SOPS secret" itsivali@outlook.com \
  NOTIFY_TO_FILE="$tmp/notify-to" NOTIFY_EMAIL_SECRET="$tmp/secret"
run "NOTIFY_TO overrides everything" ops@example.org \
  NOTIFY_TO=ops@example.org NOTIFY_TO_FILE="$tmp/notify-to" NOTIFY_EMAIL_SECRET="$tmp/secret"
run "the secret is used when nothing is declared" old@outlook.example \
  NOTIFY_TO_FILE="$tmp/missing" NOTIFY_EMAIL_SECRET="$tmp/secret"
run "the default is itsivali@outlook.com" itsivali@outlook.com \
  NOTIFY_TO_FILE="$tmp/missing" NOTIFY_EMAIL_SECRET="$tmp/missing"

# Callers run under narrow unit PATHs without msmtp (gitlab-runner-reconcile,
# ci-deploy, deployment-health, resend-key-rotate), so their alerts were
# skipped with "sendmail not available" (issue #108). notify.sh falls back to
# the system's sendmail; NOTIFY_SYSTEM_SENDMAIL points it at a fake here.
mkdir -p "$tmp/nobin" "$tmp/sys"
printf '#!/bin/sh\necho prague\n' > "$tmp/nobin/hostname"
cp "$tmp/bin/sendmail" "$tmp/sys/sendmail"
chmod +x "$tmp/nobin/hostname" "$tmp/sys/sendmail"
narrow="$tmp/nobin:$(dirname "$(readlink -f "$(command -v date)")"):$(dirname "$(readlink -f "$(command -v sed)")")"

rm -f "$tmp/mail"
env PATH="$narrow" XDG_RUNTIME_DIR="$(mktemp -d -p "$tmp")" NOTIFY_TO_FILE="$tmp/notify-to" \
  NOTIFY_SYSTEM_SENDMAIL="$tmp/sys/sendmail" \
  "$BASH" "$notify" "narrow path $RANDOM" > "$tmp/narrow.log" 2>&1 || true
if [[ "$(sed -n 's/^To: //p' "$tmp/mail" 2>/dev/null)" == "itsivali@outlook.com" ]]; then
  echo "ok   - sendmail off PATH: the system sendmail sends"
else
  echo "FAIL - sendmail off PATH: the system sendmail sends ($(cat "$tmp/narrow.log"))"
  fail=1
fi

rm -f "$tmp/mail"
env PATH="$narrow" XDG_RUNTIME_DIR="$(mktemp -d -p "$tmp")" NOTIFY_TO_FILE="$tmp/notify-to" \
  NOTIFY_SYSTEM_SENDMAIL="$tmp/sys/missing" \
  "$BASH" "$notify" "no sendmail $RANDOM" > "$tmp/none.log" 2>&1 || true
if [[ ! -e "$tmp/mail" ]] && grep -q 'sendmail not available' "$tmp/none.log"; then
  echo "ok   - no sendmail anywhere: email is skipped"
else
  echo "FAIL - no sendmail anywhere: email is skipped"
  fail=1
fi

exit "$fail"
