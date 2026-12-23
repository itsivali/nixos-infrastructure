#!/run/current-system/sw/bin/bash
# notify.sh — send alert via email
# Usage: notify.sh "message text"
#
# Recipient: NOTIFY_TO > /etc/ivali/notify-to (fleet.notifications.email,
# declared in Nix) > /run/secrets/notify_email (SOPS) > itsivali@outlook.com.
#
# Email is sent via msmtp through Resend SMTP (services/msmtp); msmtp
# rewrites the From header to the Resend-verified sender.
# Failures are non-fatal — a broken email config won't abort the caller.

set -euo pipefail

MESSAGE="${1:-}"

if [[ -z "$MESSAGE" ]]; then
  echo "notify.sh: no message supplied" >&2
  exit 1
fi

# Dedup: hash message body, skip if sent within last 10 minutes.
# Best-effort only — the dedup cache must never block notification delivery,
# so a broken cache dir downgrades to always-send rather than aborting.
DEDUP_DIR=""
if [[ -d "${XDG_RUNTIME_DIR:-}" || -d /tmp ]]; then
  DEDUP_DIR="${XDG_RUNTIME_DIR:-/tmp}/notify-seen-$(id -u)"
  mkdir -p "$DEDUP_DIR" 2>/dev/null || DEDUP_DIR=""
fi

if [[ -n "$DEDUP_DIR" ]]; then
  MSG_HASH=$(echo "$MESSAGE" | md5sum | cut -d' ' -f1)
  DEDUP_FILE="${DEDUP_DIR}/${MSG_HASH}"

  if [[ -f "$DEDUP_FILE" ]]; then
    AGE=$(( $(date +%s) - $(stat -c %Y "$DEDUP_FILE") ))
    if [[ "$AGE" -lt 600 ]]; then
      echo "notify.sh: duplicate message suppressed (${AGE}s < 600s)" >&2
      exit 0
    fi
  fi
  date -Iseconds > "$DEDUP_FILE" 2>/dev/null || true
fi

HOST="$(hostname)"
TIMESTAMP="$(date -Iseconds)"
FULL_MSG="[${HOST}] ${TIMESTAMP}"$'\n'"${MESSAGE}"

###########################################################################
# Email via msmtp / sendmail
###########################################################################

send_email() {
  # Recipient: env override (NOTIFY_TO) > declared address (Nix) > SOPS
  # secret > owner default.
  local declared_file="${NOTIFY_TO_FILE:-/etc/ivali/notify-to}"
  local secret_file="${NOTIFY_EMAIL_SECRET:-/run/secrets/notify_email}"
  local to="${NOTIFY_TO:-}"

  if [[ -z "$to" && -r "$declared_file" ]]; then
    to="$(head -n1 "$declared_file")"
  fi
  if [[ -z "$to" && -r "$secret_file" ]]; then
    to="$(head -n1 "$secret_file")"
  fi
  to="${to:-itsivali@outlook.com}"

  local subject
  subject="$(echo "${MESSAGE}" | head -1 | tr -d '\200-\377' | cut -c1-80)"

  # Callers run under narrow systemd unit PATHs, most without msmtp, so fall
  # back to the system's sendmail (installed only when Resend is configured)
  # instead of skipping their alerts (issue #108).
  local sendmail
  sendmail="$(command -v sendmail 2>/dev/null || true)"
  if [[ -z "$sendmail" ]]; then
    local system_sendmail="${NOTIFY_SYSTEM_SENDMAIL:-/run/current-system/sw/bin/sendmail}"
    [[ -x "$system_sendmail" ]] && sendmail="$system_sendmail"
  fi
  if [[ -z "$sendmail" ]]; then
    echo "notify.sh: sendmail not available, skipping email" >&2
    return 0
  fi

  {
    echo "To: ${to}"
    echo "From: gitops@${HOST}"
    echo "Subject: [GitOps/${HOST}] ${subject}"
    echo "Content-Type: text/plain; charset=utf-8"
    echo ""
    echo "${FULL_MSG}"
  } | "$sendmail" -t || echo "notify.sh: email send failed" >&2
}

###########################################################################
# Send — failures are non-fatal to the caller
###########################################################################

send_email || true
