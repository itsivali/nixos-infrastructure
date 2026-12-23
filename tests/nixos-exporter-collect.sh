#!/run/current-system/sw/bin/bash
# nixos-exporter-collect.sh — unit tests for the nixos-exporter collector and
# server (scripts/nixos-exporter-collect.sh, scripts/nixos-exporter-serve.sh)
#
# nixos-exporter stopped answering (2026-12-23): every scrape forked socat
# and ran nix-env twice, git twice and jq four times under CPUQuota=0.25%
# and MemoryMax=16M, so scrapes piled up and swapped. It also fabricated
# values: ProtectHome hid the repo, so git metrics were always 0 ("clean"),
# and the health "last ok" marker lived in a PrivateTmp nobody else sees, so
# health status was always 0 (issue #112). Now a timer collects into a file
# and socat only serves it. These tests pin:
#   - valid exposition (promtool) in every case
#   - generations from the profile links (no nix-env)
#   - git dirty / behind from the repository; absent when it is unreadable
#   - health from last-results.json; absent when it is unreadable
#   - the cache fragment is included; a collection timestamp is exported
#   - the server answers 200 with the file, 503 before the first collection
#
# Usage: bash nixos-exporter-collect.sh <collect.sh> <serve.sh>
set -euo pipefail

collect="${1:?usage: nixos-exporter-collect.sh <collect.sh> <serve.sh>}"
serve="${2:?usage: nixos-exporter-collect.sh <collect.sh> <serve.sh>}"
command -v promtool >/dev/null || { echo "FAIL - promtool not on PATH"; exit 1; }
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.org
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.org
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home" GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig"
mkdir -p "$HOME"
git config --global init.defaultBranch main

# The nix-env trap: the collector must not call it.
mkdir -p "$tmp/bin"
printf '#!/bin/sh\necho called >> "%s/nix-env.log"\nexit 1\n' "$tmp" > "$tmp/bin/nix-env"
chmod +x "$tmp/bin/nix-env"

# Profiles: generations 3 and 4, current 4.
mkdir -p "$tmp/profiles" "$tmp/gen3" "$tmp/gen4"
ln -s "$tmp/gen3" "$tmp/profiles/system-3-link"
ln -s "$tmp/gen4" "$tmp/profiles/system-4-link"
ln -s system-4-link "$tmp/profiles/system"

# Repository: one commit behind its upstream, two modified/untracked paths.
git init --quiet --bare "$tmp/origin.git"
git clone --quiet "$tmp/origin.git" "$tmp/seed" 2>/dev/null
echo a > "$tmp/seed/a" && git -C "$tmp/seed" add a && git -C "$tmp/seed" commit --quiet -m a
git -C "$tmp/seed" push --quiet origin HEAD:main 2>/dev/null
git clone --quiet "$tmp/origin.git" "$tmp/repo" 2>/dev/null
echo b > "$tmp/seed/b" && git -C "$tmp/seed" add b && git -C "$tmp/seed" commit --quiet -m b
git -C "$tmp/seed" push --quiet origin HEAD:main 2>/dev/null
git -C "$tmp/repo" fetch --quiet
echo changed > "$tmp/repo/a"
echo new > "$tmp/repo/c"

printf '{"passed":12,"warned":1,"failed":0,"duration_seconds":4,"timestamp":"2026-12-23T12:20:00+03:00"}\n' > "$tmp/health.json"
printf '# HELP nixos_store_size_bytes x\n# TYPE nixos_store_size_bytes gauge\nnixos_store_size_bytes 150\n' > "$tmp/cache"
echo "12345.67 999.0" > "$tmp/uptime"

run() { # run [env...] -> rc; metrics in $tmp/metrics.prom
  rm -f "$tmp/metrics.prom" "$tmp/nix-env.log"
  set +e
  env PATH="$tmp/bin:$PATH" EXPORTER_METRICS_FILE="$tmp/metrics.prom" \
    EXPORTER_CACHE_FILE="$tmp/cache" EXPORTER_PROFILE_DIR="$tmp/profiles" \
    EXPORTER_REPO_DIR="$tmp/repo" EXPORTER_HEALTH_RESULTS="$tmp/health.json" \
    EXPORTER_PROC_UPTIME="$tmp/uptime" "$@" bash "$collect" > "$tmp/out.log" 2>&1
  rc=$?
  set -e
}

metric() { sed -n "s/^$1 //p" "$tmp/metrics.prom"; }
valid() { promtool check metrics < "$tmp/metrics.prom" >/dev/null 2>&1 && echo yes || echo no; }

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}

run
check "collect: exits 0" "0" "$rc"
check "collect: valid exposition" yes "$(valid)"
check "collect: never calls nix-env" no "$([[ -e "$tmp/nix-env.log" ]] && echo yes || echo no)"
check "generation: current from the profile link" "4" "$(metric nixos_generation_current)"
check "generation: total links" "2" "$(metric nixos_generations)"
check "uptime from /proc/uptime" "12345" "$(metric nixos_system_uptime_seconds)"
check "git: dirty tree is 1" "1" "$(metric nixos_git_dirty)"
check "git: commits behind upstream" "1" "$(metric nixos_git_behind)"
check "health: status 1 when no check failed" "1" "$(metric nixos_deployment_health_status)"
check "health: passed checks" "12" "$(metric nixos_deployment_health_passed)"
check "health: failed checks" "0" "$(metric nixos_deployment_health_failed)"
check "cache fragment included" "150" "$(metric nixos_store_size_bytes)"
check "collection timestamp exported" yes \
  "$([[ "$(metric nixos_exporter_collected_timestamp_seconds)" =~ ^[0-9]+$ ]] && echo yes || echo no)"

printf '{"passed":9,"warned":0,"failed":2,"duration_seconds":4}\n' > "$tmp/health.json"
run
check "health: status 0 when a check failed" "0" "$(metric nixos_deployment_health_status)"

git -C "$tmp/repo" checkout --quiet -- a && rm "$tmp/repo/c" && git -C "$tmp/repo" merge --quiet --ff-only '@{u}'
run
check "git: clean, up-to-date tree is 0 / 0" "0 0" "$(metric nixos_git_dirty) $(metric nixos_git_behind)"

run EXPORTER_REPO_DIR="$tmp/no-repo" EXPORTER_HEALTH_RESULTS="$tmp/no-health.json" EXPORTER_CACHE_FILE="$tmp/no-cache"
check "unreadable sources: exits 0" "0" "$rc"
check "unreadable sources: still valid exposition" yes "$(valid)"
check "unreadable repo: git metrics absent, not 0" "" "$(metric nixos_git_dirty)$(metric nixos_git_behind)"
check "unreadable health: health metrics absent, not 0" "" "$(metric nixos_deployment_health_status)"

# The cache fragment is another job's output: a malformed sample line in it
# (the pre-#111 cache wrote "nixos_flake_inputs " with no value) must not
# make the whole exposition invalid.
printf '# HELP nixos_flake_inputs x\n# TYPE nixos_flake_inputs gauge\nnixos_flake_inputs \n# HELP nixos_store_size_bytes x\n# TYPE nixos_store_size_bytes gauge\nnixos_store_size_bytes 150\n' > "$tmp/bad-cache"
run EXPORTER_CACHE_FILE="$tmp/bad-cache"
check "malformed cache line: exposition stays valid" yes "$(valid)"
check "malformed cache line: dropped" "no" "$(grep -q '^nixos_flake_inputs *$' "$tmp/metrics.prom" && echo yes || echo no)"
check "malformed cache line: good lines kept" "150" "$(metric nixos_store_size_bytes)"

# The server.
run
response="$(EXPORTER_METRICS_FILE="$tmp/metrics.prom" bash "$serve" </dev/null)"
check "serve: 200 with the collected metrics" "yes yes" \
  "$(head -1 <<<"$response" | grep -q '^HTTP/1.1 200' && echo yes || echo no) $(grep -q '^nixos_generation_current 4' <<<"$response" && echo yes || echo no)"
response="$(EXPORTER_METRICS_FILE="$tmp/never-collected.prom" bash "$serve" </dev/null)"
check "serve: 503 before the first collection" yes \
  "$(head -1 <<<"$response" | grep -q '^HTTP/1.1 503' && echo yes || echo no)"

[[ "$fail" == 0 ]] || { echo "--- metrics"; cat "$tmp/metrics.prom" 2>/dev/null; cat "$tmp/out.log"; }
exit "$fail"
