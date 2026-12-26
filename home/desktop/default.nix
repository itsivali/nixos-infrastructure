##############################################################################
#
# Home — Desktop applications
#
# Purpose
# -------
# The applications prague's Hyprland keybinds and Caelestia launch:
# terminal (foot, Mokka colours), file manager (Nautilus), and the GTK apps
# that used to arrive with the GNOME session (text editor, image viewer,
# document viewer). Also the Microsoft 365 web-app launchers.
#
# Ownership
# ---------
# home.packages (desktop apps), programs.foot, xdg.desktopEntries."ms365-*",
# systemd.user.services.localsend (LocalSend at login; the app and its
# firewall ports are the host's programs.localsend)
#
# Does NOT Own
# ------------
# - MIME defaults (home/environment/mime.nix)
# - Firefox (home/firefox)
#
##############################################################################

{ lib
, pkgs
, osConfig ? { }
, ...
}:

let
  mokka = import ../../theme/mokka/colors.nix;
  p = mokka.palette;

  # The web apps used to launch microsoft-edge, which is not installed.
  # Google Chrome is (packages/desktop), so they open as Chrome app windows.
  localsend = osConfig.programs.localsend or { };

  ms365Icon = pkgs.fetchurl {
    url = "https://teams.microsoft.com/favicon/prod/favicon-192x192.png";
    sha256 = "afcb5e1148c1af6438c5ad1a118a7d31e1ff119b70965a0576e766ad828c5f70";
  };
  webApp = name: url: {
    inherit name;
    exec = "google-chrome-stable --app=${url}";
    icon = ms365Icon;
    terminal = false;
    type = "Application";
    categories = [ "Network" "Office" ];
    startupNotify = true;
  };
in
{
  home.packages = with pkgs; [
    nautilus
    gnome-text-editor
    eog
    evince
    adwaita-icon-theme
  ];

  programs.foot = {
    enable = true;
    settings = {
      main = {
        font = "MesloLGS Nerd Font Mono:size=11";
        pad = "8x8";
      };
      # foot >= 1.26: [colors-dark] (1.28 removed [colors]; issue #129).
      colors-dark = {
        alpha = 0.97;
        background = p.base;
        foreground = p.text;
        selection-background = p.surface2;
        selection-foreground = p.text;
        cursor = "${p.base} ${p.rosewater}";
        regular0 = p.surface1;
        regular1 = p.red;
        regular2 = p.green;
        regular3 = p.yellow;
        regular4 = p.blue;
        regular5 = p.pink;
        regular6 = p.teal;
        regular7 = p.subtext1;
        bright0 = p.surface2;
        bright1 = p.red;
        bright2 = p.green;
        bright3 = p.yellow;
        bright4 = p.blue;
        bright5 = p.pink;
        bright6 = p.teal;
        bright7 = p.subtext0;
      };
    };
  };

  xdg.desktopEntries = {
    "ms365-outlook" = webApp "Outlook" "https://outlook.office.com";
    "ms365-word" = webApp "Word" "https://www.office.com/launch/word";
    "ms365-excel" = webApp "Excel" "https://www.office.com/launch/excel";
    "ms365-powerpoint" = webApp "PowerPoint" "https://www.office.com/launch/powerpoint";
    "ms365-teams" = webApp "Teams" "https://teams.microsoft.com";
    "ms365-onedrive" = webApp "OneDrive" "https://onedrive.live.com";
  };

  # LocalSend starts at login, hidden in the tray, so the phone can send to
  # prague without opening it first (issue #139). It stops with the session.
  systemd.user.services.localsend = lib.mkIf (localsend.enable or false) {
    Unit = {
      Description = "LocalSend (nearby file transfer)";
      After = [ "graphical-session.target" ];
      PartOf = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = "${localsend.package}/bin/localsend_app --hidden";
      Restart = "on-failure";
      RestartSec = 10;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
