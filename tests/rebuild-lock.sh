#!/run/current-system/sw/bin/bash
# rebuild-lock.sh — scripts/rebuild.sh (ivali deploy, the operator's manual
# break-glass path) must not run while the GitOps reconciler holds the
# deploy lock, or two `nixos-rebuild switch` runs race on the system
# profile. It refuses immediately, before git or nixos-rebuild runs.
#
# Usage: bash rebuild-lock.sh <path-to-rebuild.sh>
set -euo pipefail

script="${1:?usage: rebuild-lock.sh <rebuild.sh>}"
tmp="$(mktemp -d)"
trap 'kill "${holder:-}" 2>/dev/null || true; rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
for tool in git nixos-rebuild sudo nix; do
  printf '#!%s\necho "%s $*" >> "%s/ran"\n' "$BASH" "$tool" "$tmp" > "$tmp/bin/$tool"
  chmod +x "$tmp/bin/$tool"
done

lock="$tmp/deploy.lock"
flock "$lock" sleep 30 &
holder=$!
sleep 0.5

out="$(PATH="$tmp/bin:$PATH" DEPLOY_LOCK="$lock" HOST_NAME=prague REPO_DIR="$tmp" timeout 20 bash "$script" 2>&1)" && rc=0 || rc=$?

fail=0
if [[ "$rc" -eq 0 ]]; then echo "FAIL - rebuild.sh ran while the deploy lock was held"; fail=1; else echo "ok   - rebuild.sh refuses while the deploy lock is held"; fi
if [[ -s "$tmp/ran" ]]; then echo "FAIL - commands ran before the lock check: $(cat "$tmp/ran")"; fail=1; else echo "ok   - nothing ran before the lock check"; fi
if grep -qi 'deploy lock' <<<"$out"; then echo "ok   - the refusal names the deploy lock"; else echo "FAIL - unclear refusal: $out"; fail=1; fi
exit "$fail"
