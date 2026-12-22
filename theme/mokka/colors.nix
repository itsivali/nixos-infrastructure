##############################################################################
#
# Theme — Mokka (design tokens)
#
# Purpose
# -------
# The one source of truth for prague's Mokka design system: Catppuccin Mocha
# with the Mauve accent. `palette` is the Catppuccin Mocha hex palette,
# `tokens` maps it to semantic roles (consumed by home/hyprland borders,
# home/caelestia's shell scheme, foot and GTK); the RGB attrsets below are
# the same colours in the comma form the Plymouth and terminal generators use.
# Derived from the upstream Garuda Mokka repository:
#   https://gitlab.com/garuda-linux/themes-and-settings/settings/garuda-mokka
#   File: usr/share/color-schemes/Mokka.colors
#
# Ownership
# ---------
# theme.mokka.colors
#
##############################################################################

{
  # KDE color scheme name (matches the installed .colors file name)
  name = "Mokka";

  # Catppuccin Mocha (hex, no leading #)
  palette = {
    crust = "11111b";
    mantle = "181825";
    base = "1e1e2e";
    surface0 = "313244";
    surface1 = "45475a";
    surface2 = "585b70";
    overlay0 = "6c7086";
    overlay1 = "7f849c";
    overlay2 = "9399b2";
    subtext0 = "a6adc8";
    subtext1 = "bac2de";
    text = "cdd6f4";
    lavender = "b4befe";
    blue = "89b4fa";
    sapphire = "74c7ec";
    sky = "89dceb";
    teal = "94e2d5";
    green = "a6e3a1";
    yellow = "f9e2af";
    peach = "fab387";
    maroon = "eba0ac";
    red = "f38ba8";
    mauve = "cba6f7";
    pink = "f5c2e7";
    flamingo = "f2cdcd";
    rosewater = "f5e0dc";
  };

  # Semantic roles (hex). Accent is Mauve.
  tokens = {
    background = "1e1e2e"; # base
    surface = "181825"; # mantle
    surfaceElevated = "313244"; # surface0
    foreground = "cdd6f4"; # text
    foregroundSecondary = "bac2de"; # subtext1
    foregroundMuted = "a6adc8"; # subtext0
    accent = "cba6f7"; # mauve
    accentForeground = "1e1e2e"; # base
    border = "45475a"; # surface1
    focus = "cba6f7"; # mauve
    success = "a6e3a1"; # green
    warning = "f9e2af"; # yellow
    error = "f38ba8"; # red
    selection = "585b70"; # surface2
    opacity = 0.95; # inactive-window / panel transparency
  };

  # Catppuccin Mocha base palette (RGB values)
  base = {
    background = "30,30,46";
    foreground = "205,214,244";
    accent = "203,166,247"; # Mauve
  };

  # Window manager colors
  wm = {
    activeBackground = "30, 30, 46";
    activeBlend = "205, 214, 244";
    activeForeground = "205, 214, 244";
    inactiveBackground = "17, 17, 27";
    inactiveBlend = "166, 173, 200";
    inactiveForeground = "166, 173, 200";
  };

  # KDE contrast level (4 = high contrast, Mokka upstream default)
  contrast = 4;

  # Catppuccin Mocha Mauve ANSI terminal palette
  terminal = {
    background = "30,30,46";
    foreground = "205,214,244";
    cursor = "205,214,244";
    selection_bg = "203,166,247";
    selection_fg = "30,30,46";

    # ANSI colors 0-7 (normal)
    black = "30,30,46";
    red = "243,139,168";
    green = "166,227,161";
    yellow = "249,226,175";
    blue = "137,180,250";
    magenta = "203,166,247";
    cyan = "137,220,235";
    white = "205,214,244";

    # ANSI colors 8-15 (bright)
    brBlack = "108,112,134";
    brRed = "243,139,168";
    brGreen = "166,227,161";
    brYellow = "249,226,175";
    brBlue = "137,180,250";
    brMagenta = "203,166,247";
    brCyan = "137,220,235";
    brWhite = "205,214,244";
  };
}
