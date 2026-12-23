#!/run/current-system/sw/bin/bash
# notify-banner.sh — unit tests for the HTML alert email in scripts/notify.sh
#
# Alerts go out as multipart/alternative: the plain text as before, plus an
# HTML part with a "prague" banner (severity stripe and pill, Mokka
# colours) and a fastfetch panel (operator request 2026-12-23, issue #116).
# These tests parse the generated mail with Python's email package and pin:
#   - exactly a text/plain and a text/html part; To/Subject unchanged
#   - the message is HTML-escaped in the HTML part
#   - the fastfetch facts appear (fastfetch runs with --config none, so the
#     operator's own fastfetch config cannot change the format)
#   - severity: failure → critical (red), warning, recovered (green), info
#   - no fastfetch, or a hanging one, still sends the mail promptly
#
# Usage: bash notify-banner.sh <path-to-notify.sh>
set -euo pipefail

notify="${1:?usage: notify-banner.sh <notify.sh>}"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/nofetch"
printf '#!/bin/sh\ncat > "%s/mail"\n' "$tmp" > "$tmp/bin/sendmail"
printf '#!/bin/sh\necho prague\n' > "$tmp/bin/hostname"
cat > "$tmp/bin/fastfetch" <<'EOF'
#!/bin/sh
case "$*" in *"--config none"*) ;; *) echo "OS → wrong format (user config)"; exit 0 ;; esac
[ "${STUB_FETCH_HANG:-0}" = 1 ] && sleep 30
cat <<'OUT'
ivali@prague
OS: NixOS 26.11 (Zokor) x86_64
Host: 81N3 (Lenovo IdeaPad S145-15AST)
Kernel: Linux 7.2.10-zen1
Uptime: 1 hour, 23 mins
Packages: 2035 (nix-system), 1521 (nix-user)
CPU: AMD A6-9225 RADEON R4, 5 COMPUTE CORES 2C+3G (2) @ 2.60 GHz
Memory: 4.45 GiB / 14.23 GiB (31%)
Disk (/): 46.29 GiB / 222.83 GiB (21%) - btrfs
OUT
EOF
cp "$tmp/bin/sendmail" "$tmp/bin/hostname" "$tmp/nofetch/"
chmod +x "$tmp/bin"/* "$tmp/nofetch"/*
printf 'itsivali@outlook.com\n' > "$tmp/notify-to"

send() { # send <bindir> <message> [env...]
  local bin="$1" msg="$2"
  shift 2
  rm -f "$tmp/mail"
  env PATH="$bin:$PATH" XDG_RUNTIME_DIR="$(mktemp -d -p "$tmp")" NOTIFY_TO_FILE="$tmp/notify-to" \
    NOTIFY_SYSTEM_SENDMAIL="$tmp/none" NOTIFY_FASTFETCH="$bin/fastfetch" "$@" \
    bash "$notify" "$msg" > "$tmp/out.log" 2>&1 || true
}

# part <text|html|layout|to|subject>: a piece of the captured mail.
part() {
  python3 - "$tmp/mail" "$1" <<'PY'
import sys, email
from email import policy
m = email.message_from_bytes(open(sys.argv[1], 'rb').read(), policy=policy.default)
want = sys.argv[2]
if want == "layout":
    print(m.get_content_type(), *[p.get_content_type() for p in m.iter_parts()])
elif want in ("to", "subject"):
    print(m[want])
else:
    body = m.get_body(preferencelist=("plain",) if want == "text" else ("html",))
    print(body.get_content() if body else "")
PY
}

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}
has() { grep -qF -- "$2" <<<"$1" && echo yes || echo no; }

send "$tmp/bin" "❌ Activation failed on prague (abc1234) <script>alert(1)</script> & co"
html="$(part html)"
check "layout: multipart/alternative of text/plain and text/html" \
  "multipart/alternative text/plain text/html" "$(part layout)"
check "To unchanged" "itsivali@outlook.com" "$(part to)"
# notify.sh strips non-ASCII bytes from the subject (as before this change).
check "Subject unchanged" yes "$(has "$(part subject)" "[GitOps/prague]  Activation failed on prague")"
check "plain part keeps the message" yes "$(has "$(part text)" "Activation failed on prague (abc1234)")"
check "html: message escaped" yes "$(has "$html" "&lt;script&gt;alert(1)&lt;/script&gt; &amp; co")"
check "html: no raw script tag" no "$(has "$html" "<script>")"
check "html: prague wordmark" yes "$(has "$html" ">prague<")"
check "html: fastfetch title" yes "$(has "$html" "ivali@prague")"
check "html: OS" yes "$(has "$html" "NixOS 26.11 (Zokor) x86_64")"
check "html: kernel" yes "$(has "$html" "Linux 7.2.10-zen1")"
check "html: memory" yes "$(has "$html" "4.45 GiB / 14.23 GiB (31%)")"
check "html: disk" yes "$(has "$html" "46.29 GiB / 222.83 GiB (21%) - btrfs")"
check "html: fastfetch ran without the user's config" no "$(has "$html" "wrong format")"
check "severity: failure is critical (red stripe)" yes \
  "$([[ "$(has "$html" "#f38ba8")" == yes && "$(has "$html" "CRITICAL")" == yes ]] && echo yes || echo no)"

send "$tmp/bin" "GitLab Runner recovered on prague"
check "severity: recovered is green" yes \
  "$([[ "$(has "$(part html)" "#a6e3a1")" == yes && "$(has "$(part html)" "RECOVERED")" == yes ]] && echo yes || echo no)"
send "$tmp/bin" "⚠️ GitOps skipped: untracked files on prague"
check "severity: warning is peach" yes \
  "$([[ "$(has "$(part html)" "#fab387")" == yes && "$(has "$(part html)" "WARNING")" == yes ]] && echo yes || echo no)"
send "$tmp/bin" "Rotated GitLab host token, new expiry 2027-01-23"
check "severity: anything else is info" yes "$(has "$(part html)" "INFO")"

send "$tmp/nofetch" "❌ Something failed without fastfetch"
check "no fastfetch: mail still sent as HTML" yes "$(has "$(part layout)" "text/html")"
check "no fastfetch: kernel from uname" yes "$(has "$(part html)" "$(uname -r)")"

start=$(date +%s)
send "$tmp/bin" "❌ fastfetch hangs" STUB_FETCH_HANG=1 NOTIFY_FASTFETCH_TIMEOUT=1
check "hanging fastfetch: mail sent within 10 s" yes \
  "$([[ -s "$tmp/mail" && $(( $(date +%s) - start )) -lt 10 ]] && echo yes || echo no)"

# TZ set but TZDIR unset (an operator shell): glibc cannot load the zone and
# prints "Africa" with UTC times. notify.sh defaults TZDIR to the system
# zoneinfo (NOTIFY_ZONEINFO here, so the build sandbox can supply tzdata).
zoneinfo="${ZONEINFO:-/etc/zoneinfo}"
send "$tmp/bin" "INFO time zone" TZ=Africa/Nairobi TZDIR= NOTIFY_ZONEINFO="$zoneinfo"
check "time zone resolved without TZDIR (EAT)" yes "$(has "$(part html)" " EAT")"

[[ "$fail" == 0 ]] || { echo "--- out"; cat "$tmp/out.log"; }
exit "$fail"
