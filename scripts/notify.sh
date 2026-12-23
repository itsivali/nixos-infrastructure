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
# Operator shells can carry TZ without TZDIR; glibc then cannot load the zone
# and dates come out in UTC labelled with the zone's region name.
if [[ -z "${TZDIR:-}" ]]; then
  zoneinfo="${NOTIFY_ZONEINFO:-/etc/zoneinfo}"
  [[ -d "$zoneinfo" ]] && export TZDIR="$zoneinfo"
fi
TIMESTAMP="$(date -Iseconds)"
FULL_MSG="[${HOST}] ${TIMESTAMP}"$'\n'"${MESSAGE}"

###########################################################################
# HTML banner (issue #116)
###########################################################################
# Alerts are multipart/alternative: the plain text above, plus an HTML part
# with a banner (host wordmark, severity stripe and pill) and a fastfetch
# panel. Table layout and inline styles only, for mail clients. Colours are
# the Mokka palette (theme/mokka/colors.nix). Self-contained on purpose:
# shared/notify.nix inlines this file, so it cannot source a library.

html_escape() {
  # \& in the replacement: since bash 5.2 (patsub_replacement) a bare &
  # there means the matched text, so "&lt;" would become "<lt;".
  local s="$1"
  s="${s//&/\&amp;}"
  s="${s//</\&lt;}"
  s="${s//>/\&gt;}"
  s="${s//\"/\&quot;}"
  printf '%s' "$s"
}

# severity <message>: critical | warning | recovered | info, from line one.
severity() {
  local first
  first="$(head -n1 <<<"$1" | tr '[:upper:]' '[:lower:]')"
  case "$first" in
    *recovered* | *restored* | *✅*) echo recovered ;;
    *❌* | *🚨* | *fail* | *problem* | *error* | *unhealthy* | *" down"*) echo critical ;;
    *⚠* | *warn* | *skipped* | *degraded* | *reboot*) echo warning ;;
    *) echo info ;;
  esac
}

# fetch_facts: "Key: value" lines from fastfetch (--config none, so the
# operator's own fastfetch config cannot change the format), bounded by a
# timeout. Falls back to uname/uptime when fastfetch is missing or hangs.
fetch_facts() {
  local ff="${NOTIFY_FASTFETCH:-}"
  [[ -n "$ff" ]] || ff="$(command -v fastfetch 2>/dev/null || echo /run/current-system/sw/bin/fastfetch)"
  local out=""
  if [[ -x "$ff" ]] && command -v timeout >/dev/null 2>&1; then
    out="$(timeout "${NOTIFY_FASTFETCH_TIMEOUT:-8}" "$ff" --config none --pipe true --logo none \
      -s Title:OS:Host:Kernel:Uptime:Packages:CPU:Memory:Disk 2>/dev/null || true)"
  fi
  if ! grep -q '^Kernel: ' <<<"$out"; then
    out="$(whoami 2>/dev/null || echo root)@${HOST}
Kernel: $(uname -sr 2>/dev/null)
Uptime: $(uptime -p 2>/dev/null | sed 's/^up //')"
  fi
  printf '%s\n' "$out"
}

render_html() { # render_html <message> <timestamp>
  local msg="$1" ts="$2" sev color label
  sev="$(severity "$msg")"
  case "$sev" in
    critical) color="#f38ba8" label="CRITICAL" ;;
    warning) color="#fab387" label="WARNING" ;;
    recovered) color="#a6e3a1" label="RECOVERED" ;;
    *) color="#cba6f7" label="INFO" ;;
  esac

  local facts title rows="" line key value
  facts="$(fetch_facts)"
  title="$(head -n1 <<<"$facts")"
  while IFS= read -r line; do
    [[ "$line" == *": "* ]] || continue
    key="${line%%: *}"
    value="${line#*: }"
    rows+="<tr><td style=\"padding:1px 12px 1px 0;color:#89b4fa;font-weight:bold;white-space:nowrap;vertical-align:top\">$(html_escape "$key")</td><td style=\"padding:1px 0;color:#cdd6f4\">$(html_escape "$value")</td></tr>"
  done < <(tail -n +2 <<<"$facts")

  # fastfetch's nixos_small logo, in its two colours (blue, sky).
  local logo='<span style="color:#89b4fa">  \  \ //</span>
<span style="color:#89dceb"> ==\__\/ //</span>
<span style="color:#89b4fa">   //   \//</span>
<span style="color:#89dceb">==//     //==</span>
<span style="color:#89b4fa"> //\___//</span>
<span style="color:#89dceb">// /\  \==</span>
<span style="color:#89b4fa">  // \  \</span>'
  local mono="font-family:'JetBrains Mono','Fira Code',Menlo,Consolas,monospace"

  cat <<HTML
<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta name="color-scheme" content="dark"></head>
<body style="margin:0;padding:0;background:#11111b">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" bgcolor="#11111b" style="background:#11111b;padding:24px 12px">
<tr><td align="center">
<table role="presentation" width="640" cellpadding="0" cellspacing="0" bgcolor="#1e1e2e" style="max-width:640px;width:100%;background:#1e1e2e;border:1px solid #313244;border-radius:12px;overflow:hidden">
<tr><td height="4" bgcolor="${color}" style="background:${color};font-size:0;line-height:0">&nbsp;</td></tr>
<tr><td bgcolor="#181825" style="background:#181825;padding:20px 24px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>
<td style="${mono}">
<div style="font-size:30px;font-weight:bold;color:#cdd6f4;letter-spacing:1px"><span style="color:${color}">&#9679;</span> <span>$(html_escape "$HOST")</span></div>
<div style="font-size:12px;color:#a6adc8;margin-top:4px">NixOS infrastructure &middot; alert</div>
</td>
<td align="right" style="${mono};vertical-align:top">
<span style="display:inline-block;background:${color};color:#11111b;font-size:11px;font-weight:bold;letter-spacing:1px;padding:4px 10px;border-radius:999px">${label}</span>
<div style="font-size:11px;color:#a6adc8;margin-top:8px">$(html_escape "$ts")</div>
</td></tr></table>
</td></tr>
<tr><td style="padding:20px 24px 8px">
<div style="${mono};font-size:13px;line-height:1.55;color:#cdd6f4;white-space:pre-wrap;border-left:3px solid ${color};background:#313244;padding:12px 14px;border-radius:6px">$(html_escape "$msg")</div>
</td></tr>
<tr><td style="padding:12px 24px 20px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" bgcolor="#181825" style="background:#181825;border:1px solid #313244;border-radius:8px">
<tr><td style="padding:14px 16px;vertical-align:top;width:1%">
<pre style="margin:0;${mono};font-size:12px;line-height:1.25">${logo}</pre>
</td><td style="padding:14px 16px 14px 4px;vertical-align:top;${mono};font-size:12px">
<div style="color:#cba6f7;font-weight:bold">$(html_escape "$title")</div>
<div style="color:#45475a">&#9472;&#9472;&#9472;&#9472;&#9472;&#9472;&#9472;&#9472;&#9472;&#9472;&#9472;&#9472;</div>
<table role="presentation" cellpadding="0" cellspacing="0" style="${mono};font-size:12px">${rows}</table>
</td></tr></table>
</td></tr>
<tr><td style="padding:0 24px 18px;${mono};font-size:11px;color:#6c7086">notify.sh on $(html_escape "$HOST") &middot; fleet.notifications</td></tr>
</table>
</td></tr></table>
</body></html>
HTML
}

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

  # multipart/alternative: plain text first, the HTML banner preferred.
  local boundary html
  boundary="notify-$(date +%s%N)-$$"
  html="$(render_html "$MESSAGE" "$(date '+%a %d %b %Y · %H:%M %Z')")"
  {
    echo "To: ${to}"
    echo "From: gitops@${HOST}"
    echo "Subject: [GitOps/${HOST}] ${subject}"
    echo "MIME-Version: 1.0"
    echo "Content-Type: multipart/alternative; boundary=\"${boundary}\""
    echo ""
    echo "--${boundary}"
    echo "Content-Type: text/plain; charset=utf-8"
    echo "Content-Transfer-Encoding: 8bit"
    echo ""
    echo "${FULL_MSG}"
    echo "--${boundary}"
    echo "Content-Type: text/html; charset=utf-8"
    echo "Content-Transfer-Encoding: 8bit"
    echo ""
    echo "${html}"
    echo "--${boundary}--"
  } | "$sendmail" -t || echo "notify.sh: email send failed" >&2
}

###########################################################################
# Send — failures are non-fatal to the caller
###########################################################################

send_email || true
