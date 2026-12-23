#!/usr/bin/env bash
# wait-online.sh — ExecCondition for network jobs started by timers.
#
# network-online.target only orders boot. After resume from suspend, timers
# fire 2–5 s after wake-up while Wi-Fi needs ~7 s and DNS ~12 s, so network
# jobs failed on name resolution (issue #109). This waits until the probe
# name resolves and exits 0 (run the job). If the host stays offline it
# exits 1: systemd then skips this run instead of failing it, so OnFailure
# handlers do not fire and the next timer run retries.
#
# Contract: fleet.network.waitOnline (networking/wait-online.nix).
set -uo pipefail

probe="${WAIT_ONLINE_PROBE:-gitlab.com}"
timeout="${WAIT_ONLINE_TIMEOUT:-45}"
interval="${WAIT_ONLINE_INTERVAL:-2}"

deadline=$(( $(date +%s) + timeout ))
while :; do
  if getent ahosts "$probe" >/dev/null 2>&1; then
    exit 0
  fi
  if (( $(date +%s) >= deadline )); then
    echo "wait-online: ${probe} does not resolve after ${timeout}s; offline, skipping this run"
    exit 1
  fi
  sleep "$interval"
done
