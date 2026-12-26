#!/usr/bin/env bash
# GRUB theme validation (issue #133). Usage: grub-theme.sh <theme-dir> <WxH>
# NixOS copies <theme-dir> to /boot/theme and points GRUB at
# /boot/theme/theme.txt, loading every *.pf2 in it. GRUB reads only 8-bit
# RGB/RGBA PNGs and resolves fonts by their exact "<family> <style> <size>"
# name, so a theme that breaks any of these silently falls back to the
# plain menu (the previous theme was never loaded at all).
set -euo pipefail
dir="$1" size="$2"
fail=0
bad() { echo "FAIL - $*"; fail=1; }
ok() { echo "ok   - $*"; }

theme="$dir/theme.txt"
if [[ -f "$theme" ]]; then ok "theme.txt at the theme root"; else bad "no theme.txt at the theme root ($dir)"; exit 1; fi

png_ok() { file -b "$1" | grep -qE '^PNG image data, .* 8-bit/color RGBA?,'; }

bg=$(sed -n 's/^desktop-image: *"\(.*\)"/\1/p' "$theme")
if [[ -n "$bg" && -f "$dir/$bg" ]]; then
  if png_ok "$dir/$bg"; then ok "background $bg is 8-bit RGB/RGBA"; else bad "background $bg: $(file -b "$dir/$bg")"; fi
  dims=$(file -b "$dir/$bg" | sed -n 's/^PNG image data, \([0-9]*\) x \([0-9]*\),.*/\1x\2/p')
  if [[ "$dims" == "$size" ]]; then ok "background is $size"; else bad "background is $dims, want $size"; fi
else
  bad "desktop-image '$bg' missing"
fi

style=$(sed -n 's/^ *selected_item_pixmap_style *= *"\(.*\)"/\1/p' "$theme")
if [[ -n "$style" ]]; then
  for part in nw n ne w c e sw s se; do
    f="$dir/${style/\*/$part}"
    if [[ -f "$f" ]] && png_ok "$f"; then :; else bad "selection slice ${style/\*/$part} missing or not RGB/RGBA"; fi
  done
  [[ $fail -eq 0 ]] && ok "selection pixmap: all 9 slices, RGBA"
fi

names=""
for f in "$dir"/*.pf2; do
  [[ -f "$f" ]] || continue
  n=$(grep -a -o 'NAME....[A-Za-z][A-Za-z ]*[0-9][0-9]*' "$f" | head -1 | cut -c9-)
  names+="$n"$'\n'
done
while IFS= read -r font; do
  [[ -z "$font" ]] && continue
  if grep -qxF "$font" <<<"$names"; then ok "font \"$font\" provided"; else bad "font \"$font\" is not in any .pf2 (have: $(tr '\n' ',' <<<"$names"))"; fi
done < <(grep -oE '(font|item_font|selected_item_font|terminal-font)[ :=]+"[^"]+"' "$theme" | sed 's/.*"\(.*\)"/\1/' | sort -u)

exit $fail
