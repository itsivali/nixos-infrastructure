##############################################################################
#
# Home — Caelestia
#
# Purpose
# -------
# The customised Caelestia shell (Quickshell) as prague's desktop shell:
# package, user services, Mokka scheme and the split between Nix-owned and
# runtime-writable files.
#
# Ownership
# ---------
# - The caelestia-shell package: nixpkgs' build (compiled Caelestia QML
#   plugin, m3shapes, extras library, qs wrapper) with its QML tree replaced
#   by inputs.caelestia-shell, the pinned customised fork
# - systemd user services: caelestia-shell, hyprpolkitagent, cliphist
# - xdg.configFile."caelestia/cli.json" (read-only: the CLI only reads it)
#
# Runtime-writable (seeded once if absent, never overwritten):
# - ~/.config/caelestia/shell.json          shell settings (weather location…)
# - ~/.config/caelestia/hypr-user.lua       Settings -> Display monitor block
# - ~/.local/state/caelestia/scheme.json    colour scheme (Mokka by default)
# - ~/.local/state/caelestia/plugins.json   plugin enable state (shell writes)
# - ~/.local/share/caelestia/plugins/       user plugins
#
##############################################################################

{ config, lib, pkgs, inputs, ... }:

let
  mokka = import ../../theme/mokka/colors.nix;
  p = mokka.palette;

  # nixpkgs' caelestia-shell 2.5.0 installs the release's QML tree; the fork
  # is that tree (its baseline commit is byte-identical apart from the two
  # PAM files nixpkgs patches) plus the custom commits. Replace the tree and
  # re-apply nixpkgs' PAM substitutions; the plugin, extras and wrapper are
  # reused from the binary cache unchanged.
  caelestiaShell = pkgs.caelestia-shell.overrideAttrs (old: {
    postInstall = ''
      rm -rf $out/share/caelestia-shell
      cp -r ${inputs.caelestia-shell} $out/share/caelestia-shell
      chmod -R u+w $out/share/caelestia-shell
      substituteInPlace $out/share/caelestia-shell/assets/pam.d/fprint \
        --replace-fail pam_fprintd.so /run/current-system/sw/lib/security/pam_fprintd.so
      substituteInPlace $out/share/caelestia-shell/assets/pam.d/howdy \
        --replace-fail pam_howdy.so /run/current-system/sw/lib/security/pam_howdy.so
    '' + old.postInstall;
    passthru = old.passthru // { qmlSource = inputs.caelestia-shell; };
  });

  # Mokka as a Caelestia scheme: every key of the CLI's catppuccin/mocha
  # scheme (so no role the shell reads is missing), with the Material roles
  # replaced by the real Catppuccin Mocha palette and the Mauve accent.
  schemeOverrides = {
    background = p.base;
    onBackground = p.text;
    surface = p.base;
    surfaceDim = p.crust;
    surfaceBright = p.surface1;
    surfaceContainerLowest = p.crust;
    surfaceContainerLow = p.mantle;
    surfaceContainer = p.mantle;
    surfaceContainerHigh = p.surface0;
    surfaceContainerHighest = p.surface1;
    onSurface = p.text;
    surfaceVariant = p.surface0;
    onSurfaceVariant = p.subtext0;
    inverseSurface = p.text;
    inverseOnSurface = p.base;
    outline = p.overlay0;
    outlineVariant = p.surface1;
    surfaceTint = p.mauve;
    primary = p.mauve;
    onPrimary = p.base;
    primaryContainer = p.surface1;
    onPrimaryContainer = p.mauve;
    inversePrimary = p.mauve;
    secondary = p.lavender;
    onSecondary = p.base;
    secondaryContainer = p.surface0;
    onSecondaryContainer = p.lavender;
    tertiary = p.pink;
    onTertiary = p.base;
    tertiaryContainer = p.surface0;
    onTertiaryContainer = p.pink;
    error = p.red;
    onError = p.base;
    errorContainer = p.surface0;
    onErrorContainer = p.red;
    success = p.green;
    onSuccess = p.base;
    successContainer = p.surface0;
    onSuccessContainer = p.green;
  };

  mokkaScheme = pkgs.runCommand "caelestia-scheme-mokka.json"
    {
      nativeBuildInputs = [ pkgs.jq ];
      overrides = builtins.toJSON schemeOverrides;
      passAsFile = [ "overrides" ];
    } ''
    src=${pkgs.caelestia-cli}/${pkgs.python3.sitePackages}/caelestia/data/schemes/catppuccin/mocha/dark.txt
    jq -Rn --slurpfile o "$overridesPath" '
      [inputs | select(length > 0) | split(" ") | {(.[0]): .[1]}] | add
      | . + $o[0]
      | { name: "catppuccin", flavour: "mocha", mode: "dark", variant: "tonalspot", colours: . }
    ' "$src" > $out
  '';

  # Seed values use only keys the fork reads (README "Configuration outside
  # this repo", GlobalConfig.general.apps.*).
  shellJson = pkgs.writeText "caelestia-shell.json" (builtins.toJSON {
    general.apps = {
      terminal = [ "foot" ];
      explorer = [ "nautilus" ];
    };
    services = {
      weatherUnits = "Celsius";
      sensorUnits = "Celsius";
      weatherLocation = "";
    };
  });

  hyprUserLua = pkgs.writeText "hypr-user.lua" ''
    -- Runtime overrides loaded last by ~/.config/hypr/hyprland.lua.
    -- Caelestia's Settings -> Display writes its confirmed monitor modes
    -- between the caelestia:display markers. Owned by you, not by Nix.
  '';

  graphicalService = description: exec: {
    Unit = {
      Description = description;
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = exec;
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
in
{
  home.packages = [
    caelestiaShell
    pkgs.caelestia-cli
  ];

  # Started by graphical-session.target, which UWSM brings up once Hyprland
  # is running and the session environment is exported. Quickshell stays in
  # the foreground (no -d), so systemd tracks the real process; the unit is
  # the only thing that starts the shell. Logs: journalctl --user -u
  # caelestia-shell, or `caelestia-shell log`.
  systemd.user.services.caelestia-shell = lib.recursiveUpdate
    (graphicalService "Caelestia desktop shell (Quickshell)" "${caelestiaShell}/bin/caelestia-shell")
    {
      Service = {
        Slice = "session.slice";
        # Explicit so the Updates page finds `ivali` (system profile) and
        # sudo (setuid wrapper) regardless of what UWSM exports. The qs
        # wrapper prepends its own runtime dependencies to this.
        Environment = [
          "PATH=/run/wrappers/bin:${config.home.profileDirectory}/bin:/run/current-system/sw/bin"
        ];
      };
    };

  # The only polkit authentication agent.
  systemd.user.services.hyprpolkitagent = graphicalService
    "Hyprland polkit authentication agent"
    "${pkgs.hyprpolkitagent}/libexec/hyprpolkitagent";

  # Clipboard history store for `caelestia clipboard` (Super+V), which
  # bundles cliphist, fuzzel and wl-clipboard.
  services.cliphist = {
    enable = true;
    systemdTargets = [ "graphical-session.target" ];
  };

  # The CLI reads cli.json only. Mokka is owned by Nix (theming.nix, foot,
  # hyprland.lua), so the CLI must not regenerate GTK/Qt/terminal/app
  # themes from the shell scheme.
  xdg.configFile."caelestia/cli.json".text = builtins.toJSON {
    theme = lib.genAttrs [
      "enableTerm"
      "enableHypr"
      "enableDiscord"
      "enableSpicetify"
      "enablePandora"
      "enableFuzzel"
      "enableBtop"
      "enableNvtop"
      "enableHtop"
      "enableGtk"
      "enableQt"
      "enableWarp"
      "enableChromium"
      "enableZed"
      "enableCava"
    ]
      (_: false);
  };

  # Seed runtime-writable files once. `install -m 644` gives a regular,
  # user-owned file; an existing file (your settings, weather location,
  # monitor block, scheme choice) is never touched.
  home.activation.caelestiaState = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    seed() {
      if [ ! -e "$2" ]; then
        run mkdir -p "$(dirname "$2")"
        run install -m 644 "$1" "$2"
      fi
    }
    seed ${shellJson} "${config.xdg.configHome}/caelestia/shell.json"
    seed ${hyprUserLua} "${config.xdg.configHome}/caelestia/hypr-user.lua"
    seed ${mokkaScheme} "${config.xdg.stateHome}/caelestia/scheme.json"
    run mkdir -p "${config.xdg.dataHome}/caelestia/plugins"
  '';
}
