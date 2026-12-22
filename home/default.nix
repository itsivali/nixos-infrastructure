##############################################################################
#
# Home Manager Composition Root
#
# Purpose
# -------
# Compose all Home Manager modules.
#
# This file contains imports only.
#
##############################################################################

{ lib, hostSpec, ... }:

let
  hostConfig = hostSpec.config or { };
  desktopEnabled = hostConfig.ivali.desktop.hyprland.enable or false;
in
{
  imports = [
    ./identity

    ./fonts.nix
    ./theming.nix
    ./firefox
  ]
  ++ [ ./audio ./cloud ]
  ++ lib.optionals desktopEnabled [ ./hyprland ./caelestia ./desktop ]
  ++ [
    ./shell
    ./git
    ./environment
    ./editors
    ./services
  ];
}
