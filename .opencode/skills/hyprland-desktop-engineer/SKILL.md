---
name: hyprland-desktop-engineer
description: Use when working on prague's desktop: Hyprland (Lua config), UWSM session, greetd/tuigreet login, the Caelestia shell (Quickshell/QML fork), portals, polkit agent, keyring, notifications, lock/idle, screenshots, clipboard, keybindings, Mokka theming (GTK/Qt/foot/shell scheme), MIME defaults, or desktop apps (Nautilus, foot, Firefox).
---

# Hyprland + Caelestia Desktop Engineer

Prague's desktop is NixOS → greetd/tuigreet → UWSM → Hyprland 0.56 →
Quickshell → the customised Caelestia shell (github:itsivali/caelestia-shell,
pinned non-flake input). GNOME was retired on 2026-12-22.

Read first: `AGENTS.md`, `docs/DESKTOP.md` (ownership table, writable files,
recovery), `ARCHITECTURE.md`, and the modules below.

## Where things live

- `desktop/hyprland/` — system layer (programs.hyprland + withUWSM, greetd,
  portals, polkit, keyring, Bluetooth, UPower, libinput, xkb)
- `home/hyprland/` — `~/.config/hypr/hyprland.lua` (Nix-owned, Lua API)
- `home/caelestia/` — shell package (nixpkgs plugin + fork QML), user
  services (caelestia-shell, hyprpolkitagent, cliphist), cli.json, seeded
  runtime state
- `home/desktop/` — foot, Nautilus, GTK apps, web apps
- `home/theming.nix` — GTK/Qt/cursor/icons; `theme/mokka/colors.nix` — tokens
- `hosts/prague/graphics.nix` — amdgpu/Mesa (AMD Stoney APU)

## Rules

- One owner per responsibility; the `desktop-session` flake check enforces
  it (no GNOME/GDM, one DM, one polkit agent, no HM Hyprland systemd
  integration, no competing notification daemon).
- Never let Home Manager manage `caelestia/shell.json`, `hypr-user.lua`,
  `scheme.json` or `plugins.json` — the shell writes them.
- Validate Hyprland config with `nix build .#checks.x86_64-linux.hyprland-config`
  (runs `Hyprland --verify-config`); unknown keys fail it, but dispatcher table
  fields are not validated, so check argument names in the binary's error
  strings or the stubs at `share/hypr/stubs/hl.meta.lua`.
- Shell behaviour changes belong in the caelestia-shell fork, then a
  `nix flake update caelestia-shell` bump here.
- Desktop-stack deploys are staged with `nixos-rebuild boot` by the GitOps
  reconciler; never `switch` a display-manager change under a live session.
