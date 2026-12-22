##############################################################################
#
# Home — Shared Desktop Theming
#
# Purpose
# -------
# GTK, Qt, cursor, icon and font appearance for the Mokka desktop.
# Single source of truth for application theming; Caelestia's CLI theme
# writers are disabled (home/caelestia) so nothing else rewrites these.
#
# Ownership
# ---------
# gtk.*, qt.*, home.pointerCursor,
# dconf.settings."org/gnome/desktop/interface"
#
# Does NOT Own
# ------------
# - Mokka colour tokens (theme/mokka/colors.nix)
# - Shell and compositor colours (home/caelestia, home/hyprland)
#
##############################################################################

{ pkgs, ... }:

{
  gtk = {
    enable = true;

    font = {
      name = "Inter";
      size = 10;
    };

    # Adwaita (dark via color-scheme below) with the Mauve accent: libadwaita
    # apps take the accent from accent-color, GTK3 apps follow
    # prefer-dark-theme.
    iconTheme = {
      name = "Adwaita";
      package = pkgs.adwaita-icon-theme;
    };

    gtk3.extraConfig = {
      "gtk-application-prefer-dark-theme" = 1;
    };
  };

  # Qt apps follow the same Adwaita dark look.
  qt = {
    enable = true;
    platformTheme.name = "adwaita";
    style.name = "adwaita-dark";
  };

  home.pointerCursor = {
    enable = true;
    name = "Adwaita";
    package = pkgs.adwaita-icon-theme;
    size = 24;
    gtk.enable = true;
  };

  # Not GNOME-specific: libadwaita and xdg-desktop-portal-gtk (the portal
  # Settings interface every toolkit queries for dark mode) read these keys
  # on any desktop.
  dconf.settings."org/gnome/desktop/interface" = {
    color-scheme = "prefer-dark";
    accent-color = "mauve";
    font-antialiasing = "rgba";
    font-hinting = "full";
  };
}
