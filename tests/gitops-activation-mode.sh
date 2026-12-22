#!/run/current-system/sw/bin/bash
# gitops-activation-mode.sh — unit test for the activation decision in
# scripts/gitops-reconcile.sh
#
# A GitOps deploy that changes the display manager or the installed wayland
# sessions must not run `nixos-rebuild switch`: that swaps the login stack
# under a live graphical session (GNOME -> Hyprland, 2026-12-22). Such a
# deploy is staged with `nixos-rebuild boot` and activates on the next
# reboot; everything else still switches. A staged revision counts as
# deployed, so the loop does not re-stage it every cycle.
#
# Usage: bash gitops-activation-mode.sh <path-to-gitops-reconcile.sh>
set -euo pipefail

lib="${1:?usage: gitops-activation-mode.sh <gitops-reconcile.sh>}"
export HOST_NAME="gitops-activation-mode"
# shellcheck source=/dev/null
source "$lib"

fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# toplevel <name> <display-manager unit text|-> <session...>
toplevel() {
  local name="$1" dm="$2"
  shift 2
  local top="$tmp/$name"
  mkdir -p "$top/etc/systemd/system" "$top/sw/share/wayland-sessions" "$tmp/units"
  if [[ "$dm" != "-" ]]; then
    local unit id
    id="$(printf '%s' "$dm" | sha1sum | cut -c1-12)"
    unit="$tmp/units/${id}-display-manager.service"
    printf '%s\n' "$dm" > "$unit"
    ln -s "$unit" "$top/etc/systemd/system/display-manager.service"
  fi
  local s
  for s in "$@"; do
    printf '[Desktop Entry]\nName=%s\n' "$s" > "$top/sw/share/wayland-sessions/$s.desktop"
  done
  echo "$top"
}

check() {
  local desc="$1" expected="$2" current="$3" new="$4"
  local got
  got="$(gitops_activation_mode "$current" "$new")"
  if [[ "$got" == "$expected" ]]; then
    echo "ok   - ${desc}"
  else
    echo "FAIL - ${desc} (expected ${expected}, got ${got})"
    fail=1
  fi
}

gdm="$(toplevel gdm 'ExecStart=gdm' gnome)"
gdm2="$(toplevel gdm2 'ExecStart=gdm' gnome)"
greetd="$(toplevel greetd 'ExecStart=greetd' hyprland-uwsm)"
greetdNewCfg="$(toplevel greetd2 'ExecStart=greetd --config other.toml' hyprland-uwsm)"
greetdMoreSessions="$(toplevel greetd3 'ExecStart=greetd' hyprland-uwsm hyprland)"
greetdSame="$(toplevel greetd4 'ExecStart=greetd' hyprland-uwsm)"
headless="$(toplevel headless -)"

check "unchanged display stack switches" switch "$gdm" "$gdm2"
check "unchanged greetd stack switches" switch "$greetd" "$greetdSame"
check "GDM -> greetd is staged for boot" boot "$gdm" "$greetd"
check "greetd configuration change is staged for boot" boot "$greetd" "$greetdNewCfg"
check "wayland session set change is staged for boot" boot "$greetd" "$greetdMoreSessions"
check "display manager added is staged for boot" boot "$headless" "$greetd"
check "missing current system is staged for boot" boot "$tmp/does-not-exist" "$greetd"

# A staged (boot) deploy is a deployed revision for the retry decision.
state="$tmp/last-deploy.json"
printf '{"state":"staged","commit_sha":"abc123"}\n' > "$state"
if [[ "$(gitops_deployed_sha "$state")" == "abc123" ]]; then
  echo "ok   - staged revision counts as deployed"
else
  echo "FAIL - staged revision counts as deployed (got '$(gitops_deployed_sha "$state")')"
  fail=1
fi
printf '{"state":"failed","commit_sha":"abc123"}\n' > "$state"
if [[ -z "$(gitops_deployed_sha "$state")" ]]; then
  echo "ok   - failed revision does not count as deployed"
else
  echo "FAIL - failed revision does not count as deployed"
  fail=1
fi

exit "$fail"
