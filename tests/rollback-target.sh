#!/run/current-system/sw/bin/bash
# rollback-target.sh — unit test for the rollback target in scripts/rollback.sh
#
# `nixos-rebuild switch --rollback` activates "one profile generation back".
# After staged (`boot`) deploys the profile runs ahead of the running system
# (prague 2026-12-22: running 4, profile at 9), so "one back" is generation 8:
# a system that never ran. A rollback must return to a system that did run:
# an explicit target from the caller (the toplevel that was live before the
# failed activation), otherwise the newest generation older than the one
# currently running.
#
# Usage: bash rollback-target.sh <path-to-rollback.sh>
set -euo pipefail

script="${1:?usage: rollback-target.sh <rollback.sh>}"
export HOST_NAME="prague"
# shellcheck source=/dev/null
source "$script"

fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

profiles="$tmp/profiles"
mkdir -p "$profiles"
for n in 3 4 5 8 9; do
  mkdir -p "$tmp/store/sys-$n/bin"
  ln -s "$tmp/store/sys-$n" "$profiles/system-$n-link"
done
ln -s system-9-link "$profiles/system"

expect() { # expect <desc> <want> <got>
  if [[ "$3" == "$2" ]]; then echo "ok   - $1"; else echo "FAIL - $1 (want '$2', got '$3')"; fail=1; fi
}

expect "staged boots ahead: roll back below the running generation, not profile-1" \
  "$tmp/store/sys-3" "$(rollback_target "$tmp/store/sys-4" "$profiles" "")"
expect "running the newest generation: the one before it" \
  "$tmp/store/sys-8" "$(rollback_target "$tmp/store/sys-9" "$profiles" "")"
expect "gaps in generation numbers are skipped" \
  "$tmp/store/sys-5" "$(rollback_target "$tmp/store/sys-8" "$profiles" "")"
expect "an explicit target from the caller wins" \
  "$tmp/store/sys-5" "$(rollback_target "$tmp/store/sys-9" "$profiles" "$tmp/store/sys-5")"
expect "nothing older than the oldest generation" \
  "" "$(rollback_target "$tmp/store/sys-3" "$profiles" "" || true)"
expect "a running system that is no profile generation has no implicit target" \
  "" "$(rollback_target "$tmp/store/elsewhere" "$profiles" "" || true)"

# Activation route: root activates directly, anyone else asks gitops-activate.
direct="" requested=""
rollback_activate_direct() { direct="$1"; }
gitops_request_activation() { requested="$1 $2 $3"; }
export ROLLBACK_COMMIT="306b71679e97dbe0d87a9ec6f92e7d9401bc5e75"

ROLLBACK_UID=0 rollback_activate "$tmp/store/sys-8"
expect "root activates the target directly" "$tmp/store/sys-8" "$direct"
expect "root does not go through gitops-activate" "" "$requested"

direct=""
ROLLBACK_UID=1000 rollback_activate "$tmp/store/sys-8"
expect "an unprivileged caller requests a rollback activation" \
  "$tmp/store/sys-8 rollback 306b71679e97dbe0d87a9ec6f92e7d9401bc5e75" "$requested"
expect "an unprivileged caller never activates directly" "" "$direct"

grep -q -- '--rollback' "$script" && { echo "FAIL - rollback.sh still uses nixos-rebuild --rollback"; fail=1; } \
  || echo "ok   - rollback.sh no longer uses nixos-rebuild --rollback"

exit "$fail"
