##############################################################################
#
# GRUB theme — Mokka (issue #133)
#
# A plain function (not a module; `_` keeps it out of auto-imports) that
# builds the theme directory boot.loader.grub.theme points at. NixOS copies
# that directory to /boot/theme, sets theme=/boot/theme/theme.txt and loads
# every *.pf2 in it, so theme.txt, the images and the fonts sit at its root.
#
# Layout (positions in %, so another resolution still lines up): the
# Catppuccin Mocha NixOS wallpaper, shifted so its snowflake sits on the
# left; on the right a dark rounded panel (baked into the background for
# contrast) holding the host name, the menu, the countdown and key hints.
# Fonts are DejaVu Sans rendered at fixed sizes for a 1366x768 panel.
#
##############################################################################

{ pkgs, mokka, hostName }:

let
  p = mokka.palette;
  wallpaper = "${pkgs.nixos-artwork.wallpapers.catppuccin-mocha}/share/backgrounds/nixos/nixos-wallpaper-catppuccin-mocha.png";
  fonts = "${pkgs.dejavu_fonts}/share/fonts/truetype";

  # Panel geometry, shared by the baked panel and theme.txt (percent of
  # the screen).
  panel = { left = 52; top = 12; width = 42; height = 76; };
in
pkgs.runCommand "grub-theme-mokka"
{
  nativeBuildInputs = [ pkgs.imagemagick pkgs.grub2 ];
}
  ''
    mkdir -p $out
    W=1366 H=768

    # Background: scale the wallpaper up 1.5x and crop so the snowflake sits
    # at ~28% from the left, then bake in the panel (mantle, 95% opaque,
    # 14px corners, a 1px surface1 border).
    px() { echo $(( $1 * $2 / 100 )); }
    pl=$(px $W ${toString panel.left}) pt=$(px $H ${toString panel.top})
    pr=$(( pl + $(px $W ${toString panel.width}) )) pb=$(( pt + $(px $H ${toString panel.height}) ))
    magick ${wallpaper} -resize 2049x1153 -crop ''${W}x''${H}+642+192 +repage \
      \( -size ''${W}x''${H} xc:none -fill '#${p.mantle}f2' -stroke '#${p.surface1}' -strokewidth 1 \
         -draw "roundrectangle $pl,$pt,$pr,$pb 14,14" \) -composite \
      -define png:color-type=2 $out/background.png

    # Selected item: a Mauve rounded bar as GRUB's 9-slice pixmap
    # (select_{nw,n,ne,w,c,e,sw,s,se}.png), from one 13x13 rounded square.
    # GRUB reads only 8-bit RGB/RGBA PNGs: force RGBA (ImageMagick would
    # write a one-colour slice as a palette image, which GRUB skips).
    magick -size 13x13 xc:none -fill '#${p.mauve}' -draw 'roundrectangle 0,0,12,12 6,6' sel.png
    for part in nw:6x6+0+0 n:1x6+6+0 ne:6x6+7+0 w:6x1+0+6 c:1x1+6+6 e:6x1+7+6 sw:6x6+0+7 s:1x6+6+7 se:6x6+7+7; do
      magick sel.png -crop "''${part#*:}" +repage -define png:color-type=6 \
        $out/select_''${part%%:*}.png
    done

    # Fonts at fixed sizes. GRUB names them "<family> <style> <size>",
    # which theme.txt refers to.
    grub-mkfont -s 15 -o $out/dejavu-sans-15.pf2 ${fonts}/DejaVuSans.ttf
    grub-mkfont -s 19 -o $out/dejavu-sans-19.pf2 ${fonts}/DejaVuSans.ttf
    grub-mkfont -s 30 -o $out/dejavu-sans-bold-30.pf2 ${fonts}/DejaVuSans-Bold.ttf
    grub-mkfont -s 16 -o $out/dejavu-sans-mono-16.pf2 ${fonts}/DejaVuSansMono.ttf

    cat > $out/theme.txt <<'EOF'
    # Mokka GRUB theme (boot/_grub-theme.nix, issue #133)
    title-text: ""
    desktop-image: "background.png"
    desktop-color: "#${p.base}"
    terminal-font: "DejaVu Sans Mono Regular 16"
    terminal-left: "6%"
    terminal-top: "8%"
    terminal-width: "88%"
    terminal-height: "84%"

    + label {
      left = 55%
      top = 16%
      width = 36%
      height = 40
      text = "${hostName}"
      font = "DejaVu Sans Bold 30"
      color = "#${p.mauve}"
    }

    + label {
      left = 55%
      top = 23%
      width = 36%
      height = 24
      text = "Choose a system to start"
      font = "DejaVu Sans Regular 15"
      color = "#${p.subtext0}"
    }

    + boot_menu {
      left = 54%
      top = 30%
      width = 38%
      height = 44%
      item_font = "DejaVu Sans Regular 19"
      item_color = "#${p.text}"
      selected_item_font = "DejaVu Sans Regular 19"
      selected_item_color = "#${p.crust}"
      selected_item_pixmap_style = "select_*.png"
      item_height = 38
      item_padding = 14
      item_spacing = 8
      icon_width = 0
      icon_height = 0
      item_icon_space = 0
      scrollbar = false
    }

    + label {
      id = "__timeout__"
      left = 55%
      top = 76%
      width = 36%
      height = 22
      text = "Starting the highlighted entry in %d s"
      font = "DejaVu Sans Regular 15"
      color = "#${p.subtext0}"
    }

    + label {
      left = 55%
      top = 81%
      width = 36%
      height = 22
      text = "↑ ↓ choose    Enter start    e edit    c console"
      font = "DejaVu Sans Regular 15"
      color = "#${p.overlay1}"
    }
    EOF
  ''
