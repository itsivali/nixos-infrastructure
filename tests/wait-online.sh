#!/run/current-system/sw/bin/bash
# wait-online.sh — unit test for scripts/wait-online.sh
#
# After resume from suspend, timers fire 2–5 s after wake-up, while Wi-Fi
# reconnects at ~7 s and DNS servers arrive at ~12 s, so network jobs failed
# on DNS ("cannot locate host"). network-online.target only covers boot.
# wait-online.sh is their ExecCondition: it waits until the probe name
# resolves, and exits 1 (systemd: skip this run, not a failure) when the
# host stays offline (issue #109). getent is stubbed.
#
# Usage: bash wait-online.sh <path-to-wait-online.sh>
set -euo pipefail

wait_online="${1:?usage: wait-online.sh <wait-online.sh>}"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# getent resolves once it has been asked more than $STUB_FAILS times.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/getent" <<EOF
#!/bin/sh
n=\$(cat "$tmp/count" 2>/dev/null || echo 0)
n=\$((n + 1))
echo "\$n" > "$tmp/count"
[ "\$n" -gt "\${STUB_FAILS:-0}" ] && echo "172.65.251.78 STREAM \$2"
[ "\$n" -gt "\${STUB_FAILS:-0}" ]
EOF
chmod +x "$tmp/bin/getent"

run() { # run <fails> <timeout> -> rc, calls
  rm -f "$tmp/count"
  set +e
  env PATH="$tmp/bin:$PATH" STUB_FAILS="$1" WAIT_ONLINE_TIMEOUT="$2" WAIT_ONLINE_INTERVAL=0.1 \
    WAIT_ONLINE_PROBE=gitlab.com bash "$wait_online" > "$tmp/out.log" 2>&1
  rc=$?
  set -e
  calls="$(cat "$tmp/count" 2>/dev/null || echo 0)"
}

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}

run 0 5
check "online: runs at once" "0" "$rc"
check "online: a single probe" "1" "$calls"

run 3 5
check "network comes back: waits, then runs" "0" "$rc"
check "network comes back: probed until it resolved" "4" "$calls"

run 1000 1
check "stays offline: exit 1, so systemd skips the run" "1" "$rc"
check "stays offline: says why" "yes" \
  "$(grep -q 'gitlab.com' "$tmp/out.log" && echo yes || echo no)"

exit "$fail"
