##############################################################################
#
# Hyprland
#
# Purpose
# -------
# System layer of prague's desktop: Hyprland (compositor) started through
# UWSM (session manager), greetd + tuigreet (login), XWayland, portals,
# polkit, secret service and the hardware services the Caelestia shell
# reads (UPower, power profiles, Bluetooth, NetworkManager).
#
# Ownership
# ---------
# Willis Ivali <ivali>
#
# Responsibilities
# ----------------
# - programs.hyprland with UWSM: the only way the compositor is started
# - greetd/tuigreet: the only display manager; no autologin
# - Desktop-neutral services formerly owned by the GNOME session module
#   (keyring, dconf, gvfs, udisks2, Bluetooth, libinput, xkb, power)
#
# The user-level half (hyprland.lua, the Caelestia shell, the polkit agent)
# lives in home/hyprland and home/caelestia. See docs/DESKTOP.md.
#
##############################################################################

{ config, lib, pkgs, ... }:

let
  cfg = config.ivali.desktop.hyprland;

  # Only the UWSM entry: programs.hyprland also installs hyprland.desktop,
  # which starts the compositor without UWSM, so graphical-session.target
  # (and with it the shell and polkit agent) would never start.
  greeterSessions = pkgs.runCommand "greeter-wayland-sessions" { } ''
    mkdir -p $out
    cp ${config.services.displayManager.sessionData.desktops}/share/wayland-sessions/hyprland-uwsm.desktop $out/
  '';
in
{
  options.ivali.desktop.hyprland = {
    enable = lib.mkEnableOption "the Hyprland + UWSM + Caelestia desktop";

    greeterSessions = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = greeterSessions;
      description = "Wayland session entries tuigreet offers (UWSM Hyprland only).";
    };
  };

  config = lib.mkIf cfg.enable {
    ivali.desktop.enable = true;

    # ── Compositor and session ───────────────────────────────────────────
    # withUWSM registers the hyprland-uwsm wayland session: `uwsm start`
    # runs Hyprland as a systemd user unit and brings up
    # graphical-session.target, which starts the shell and polkit agent.
    # The NixOS module also installs xdg-desktop-portal-hyprland matched to
    # the compositor version.
    programs.hyprland = {
      enable = true;
      withUWSM = true;
      xwayland.enable = true;
    };

    # ── Login ────────────────────────────────────────────────────────────
    # tuigreet offers one session, Hyprland (UWSM); --remember-session keeps
    # it selected. No initial_session: every boot
    # asks for a password. A failed graphical session drops back to the
    # greeter, and Ctrl+Alt+F2 still reaches a TTY login.
    services.greetd = {
      enable = true;
      settings.default_session = {
        user = "greeter";
        command = lib.concatStringsSep " " [
          "${pkgs.tuigreet}/bin/tuigreet"
          "--time"
          "--remember"
          "--remember-session"
          "--asterisks"
          "--sessions ${cfg.greeterSessions}"
        ];
      };
    };

    # Unlock the login keyring with the greetd password (secret service).
    security.pam.services.greetd.enableGnomeKeyring = true;

    # ── Portals ──────────────────────────────────────────────────────────
    # The Hyprland portal implements screencast, screenshot and global
    # shortcuts but no file chooser, so GTK is the fallback backend.
    xdg.portal = {
      enable = true;
      extraPortals = [ pkgs.xdg-desktop-portal-gtk ];
      config.hyprland = {
        default = [ "hyprland" "gtk" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "gtk" ];
      };
    };

    # ── Desktop-neutral services ─────────────────────────────────────────
    security.polkit.enable = true;
    services.gnome.gnome-keyring.enable = true; # secret service only, no GNOME session
    programs.dconf.enable = true; # GTK and portal-gtk settings (color-scheme)
    services.gvfs.enable = true; # Nautilus trash, network mounts
    services.udisks2.enable = true;

    services.upower.enable = true; # battery state for the shell bar
    services.power-profiles-daemon.enable = true;
    powerManagement.enable = true;

    hardware.bluetooth = {
      enable = true;
      settings.General.AutoEnable = true;
    };

    # libinput defaults for X11/XWayland; Hyprland reads its own input
    # block (home/hyprland), which mirrors these.
    services.libinput = {
      enable = true;
      touchpad = {
        naturalScrolling = true;
        tapping = true;
        disableWhileTyping = true;
        scrollMethod = "twofinger";
      };
    };

    services.xserver.xkb = {
      layout = "us";
      options = "ctrl:nocaps";
    };
  };
}
