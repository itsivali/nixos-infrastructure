#!/run/current-system/sw/bin/bash
# shell-prompt.sh — renders the deployed Starship prompt and checks it
#
# The prompt is the rainbow, rounded-capsule Starship theme in
# home/shell/core/prompt.nix (issue #110). This renders the exact
# starship.toml Home Manager installs, with the real starship binary, inside
# scratch git repositories, and pins:
#   - detailed git status: branch, ahead count, modified / untracked counts
#   - the git status capsule appears only when the tree is dirty
#   - rebase/merge state is shown (git_state was configured but not in format)
#   - colours come from the Mokka palette (truecolor escapes of its tokens)
#   - exit status: ✔ on success; on failure ✘ with the meaning (USAGE,
#     NOTFOUND, …), the signal (INT, KILL) or else the code
#   - the config loads without starship warnings
#
# Usage: bash shell-prompt.sh <starship-binary> <starship.toml>
set -euo pipefail

starship="${1:?usage: shell-prompt.sh <starship> <starship.toml>}"
config="${2:?usage: shell-prompt.sh <starship> <starship.toml>}"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" STARSHIP_CONFIG="$config" STARSHIP_CACHE="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.org
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.org
mkdir -p "$HOME"
git config --global init.defaultBranch main

check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1 (expected '$2', got '$3')"
    fail=1
  fi
}
has() { grep -qF -- "$2" <<<"$1" && echo yes || echo no; }

# Nerd Font glyphs, as escapes (private-use characters do not survive editors).
# UTF-8 bytes, so it works under any locale (the build sandbox runs in C).
cap_l=$'\xee\x82\xb6' cap_r=$'\xee\x82\xb4' branch_icon=$'\xee\x82\xa0'

# Mokka truecolor background escape for a palette entry, e.g. "a6e3a1".
bg() { printf '48;2;%d;%d;%d' "0x${1:0:2}" "0x${1:2:2}" "0x${1:4:2}"; }

render() { # render <dir> [extra args] -> left prompt (stderr in $tmp/err)
  (cd "$1" && "$starship" prompt --terminal-width=160 "${@:2}" 2>"$tmp/err")
}

# A clean repository on branch "feature" tracking a bare origin.
git init --quiet --bare "$tmp/origin.git"
git clone --quiet "$tmp/origin.git" "$tmp/clean" 2>/dev/null
git -C "$tmp/clean" checkout --quiet -b feature
echo one > "$tmp/clean/a.txt"
git -C "$tmp/clean" add a.txt && git -C "$tmp/clean" commit --quiet -m one
git -C "$tmp/clean" push --quiet -u origin feature 2>/dev/null

# The same, one commit ahead, with one modified and one untracked file.
git clone --quiet -b feature "$tmp/origin.git" "$tmp/dirty" 2>/dev/null
echo two > "$tmp/dirty/b.txt"
git -C "$tmp/dirty" add b.txt && git -C "$tmp/dirty" commit --quiet -m two
echo changed > "$tmp/dirty/a.txt"
echo new > "$tmp/dirty/c.txt"

clean="$(render "$tmp/clean" --status=0)"
dirty="$(render "$tmp/dirty" --status=0)"
failed="$(render "$tmp/clean" --status=2)"
failed3="$(render "$tmp/clean" --status=3)"
killed="$(render "$tmp/clean" --status=137)"

check "config loads without warnings" "" "$(grep -E 'WARN|ERROR' "$tmp/err" || true)"
check "git: branch name" yes "$(has "$dirty" feature)"
check "git: branch icon" yes "$(has "$dirty" "$branch_icon")"
check "git: ahead count" yes "$(has "$dirty" "⇡1")"
check "git: modified count" yes "$(has "$dirty" "!1")"
check "git: untracked count" yes "$(has "$dirty" "?1")"
check "git: dirty tree gets the yellow status capsule" yes "$(has "$dirty" "$(bg f9e2af)")"
check "git: clean tree has no status capsule" no "$(has "$clean" "$(bg f9e2af)")"
check "git: clean branch capsule is green" yes "$(has "$clean" "$(bg a6e3a1)")"
check "capsules: rounded caps on both ends" yes \
  "$([[ "$(has "$clean" "$cap_l")" == yes && "$(has "$clean" "$cap_r")" == yes ]] && echo yes || echo no)"
check "directory capsule uses Mokka mauve" yes "$(has "$clean" "$(bg cba6f7)")"
check "status: success shows ✔" yes "$(has "$clean" "✔")"
check "status: success shows no code" no "$(has "$clean" "✔ 0")"
check "status: a known code shows its meaning" yes "$(has "$failed" "✘ USAGE")"
check "status: an unknown code shows the number" yes "$(has "$failed3" "✘ 3")"
check "status: a signal shows its name" yes "$(has "$killed" "✘ KILL")"

# ivali flow branch names run to ~60 characters; the capsule truncates them.
long="bugfix/gitops-keep-activation-state-out-of-the-reconciler"
git -C "$tmp/clean" checkout --quiet -b "$long"
longp="$(render "$tmp/clean" --status=0)"
check "git: long branch names are truncated with …" yes "$(has "$longp" "${long:0:32}…")"
check "git: the full long name is not printed" no "$(has "$longp" "$long")"

# A rebase in progress is shown (git_state).
git -C "$tmp/dirty" stash --quiet -u
git -C "$tmp/dirty" checkout --quiet -b side HEAD~1
echo side > "$tmp/dirty/b.txt" && git -C "$tmp/dirty" add b.txt && git -C "$tmp/dirty" commit --quiet -m side
git -C "$tmp/dirty" rebase --quiet feature >/dev/null 2>&1 || true
rebasing="$(render "$tmp/dirty" --status=0)"
check "git: rebase in progress is shown" yes "$(has "$rebasing" "REBASING")"

[[ "$fail" == 0 ]] || { echo "--- dirty prompt"; cat -v <<<"$dirty"; echo "--- stderr"; cat "$tmp/err"; }
exit "$fail"
