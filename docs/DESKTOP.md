# Prague Desktop — Hyprland, UWSM and Caelestia

Prague's desktop stack:

```text
NixOS ─ greetd + tuigreet ─ UWSM ─ Hyprland 0.56 (Lua config) ─ Quickshell 0.3 ─ Caelestia (custom fork)
```

GNOME, GDM, GNOME Shell extensions and GNOME Remote Desktop are retired.
Older boot generations still contain GNOME for recovery (see *Recovery*).

Validation status: everything below is **evaluated and built**:
`desktop-session` and `hyprland-config` flake checks, a full system build,
and Caelestia's QML tree diffed against the fork. It has **not yet been
verified at runtime on Prague**. Use the first-login checklist at the end.

---

## 1. Ownership

One owner per responsibility. The `desktop-session` flake check enforces the
duplicates rows.

| Responsibility | Owner | Where |
|---|---|---|
| Compositor | Hyprland (`programs.hyprland`) | `desktop/hyprland` |
| Session manager | UWSM (`programs.hyprland.withUWSM`) | `desktop/hyprland` |
| Login | greetd + tuigreet, no autologin, UWSM session only | `desktop/hyprland` |
| Compositor config | `~/.config/hypr/hyprland.lua` (Nix, read-only) | `home/hyprland` |
| Shell, bar, launcher, notifications, OSD | Caelestia (Quickshell) | `home/caelestia` |
| Lock screen | Caelestia (`ext-session-lock`, PAM `passwd`) | fork `modules/lock` |
| Idle (lock / DPMS timers; its suspend is refused: prague never sleeps, `hardware/keep-awake.nix`, #130) | Caelestia `IdleMonitors` (no hypridle) | fork `modules/IdleMonitors.qml` |
| Lock before suspend | Caelestia, via logind `PrepareForSleep` | fork |
| Polkit agent | `hyprpolkitagent` user service | `home/caelestia` |
| Clipboard | `caelestia clipboard` (cliphist + fuzzel); `cliphist` store service | `home/caelestia` |
| Screenshots | `caelestia screenshot` / shell area picker (grim, slurp, swappy) | `home/hyprland` binds |
| Portals | `xdg-desktop-portal-hyprland` (screencast, screenshot) + `-gtk` (file chooser) | `desktop/hyprland` |
| Secret service | gnome-keyring, unlocked at login via `pam.services.greetd` | `desktop/hyprland` |
| GPU | amdgpu + Mesa (AMD Stoney APU) | `hosts/prague/graphics.nix` |
| Audio | PipeWire + WirePlumber (unchanged) | `desktop/common/audio.nix` |
| Network | NetworkManager (unchanged) | `networking/` |
| Bluetooth, UPower, power-profiles, libinput, xkb | NixOS services | `desktop/hyprland` |
| Theme tokens | Mokka (Catppuccin Mocha, Mauve) | `theme/mokka/colors.nix` |
| GTK / Qt / cursor / icons | Adwaita dark + Mauve accent | `home/theming.nix` |
| Terminal / files / editor / images / PDF | foot / Nautilus / Text Editor / Eog / Evince | `home/desktop` |
| Nearby file transfer | LocalSend, started at login hidden in the tray (`localsend` user service, #139); app and ports 53317 on Wi-Fi and tailscale0 | `home/desktop`, `hosts/prague.nix` |

Home Manager's `wayland.windowManager.hyprland` module is not used, because
its systemd integration would compete with UWSM.

## 2. Session and login flow

1. `greetd` runs `tuigreet` on tty1. It offers exactly one session,
   *Hyprland (UWSM)* (`ivali.desktop.hyprland.greeterSessions`). The plain
   `hyprland.desktop` entry would start Hyprland without UWSM, so no shell or
   polkit agent would start, and it is not offered. The `greeter-sessions`
   check enforces this.
2. After login, PAM unlocks the gnome-keyring login keyring.
3. The session runs `uwsm start hyprland-uwsm.desktop`. UWSM starts Hyprland
   as a systemd user unit, exports `WAYLAND_DISPLAY`, `XDG_CURRENT_DESKTOP`,
   `XDG_SESSION_TYPE` and the D-Bus/systemd environment, then reaches
   `graphical-session.target`.
4. `graphical-session.target` starts `caelestia-shell.service`,
   `hyprpolkitagent.service` and `cliphist.service`. Each unit is
   `PartOf` and `Requisite` of the target, so it starts only inside a
   graphical session and stops with it.
5. Apps launched from keybinds run through `uwsm app --` as their own systemd
   scopes.

Logout is through the Caelestia session menu (Super+Escape) or
`uwsm stop`. Both stop the target and every unit bound to it.

## 3. Caelestia source pinning and packaging

- `flake.nix` input `caelestia-shell` = `github:itsivali/caelestia-shell`
  (`flake = false`), pinned in `flake.lock`. Bump it with
  `nix flake update caelestia-shell` through `ivali flow`.
- nixpkgs' `caelestia-shell` 2.5.0 supplies the compiled `Caelestia.*` QML
  plugin, `m3shapes`, the extras library, the `qs -p` wrapper (runtime PATH:
  ddcutil, brightnessctl, NetworkManager, lm_sensors, swappy, wl-clipboard,
  libqalculate, Hyprland, caelestia-cli; fonts: Material Symbols, Rubik,
  CaskaydiaCove Nerd Font) and `caelestia-cli`.
- `home/caelestia` overrides only `$out/share/caelestia-shell` with the fork's
  tree and re-applies nixpkgs' two PAM path substitutions. The fork's baseline
  commit (`b13227a`) is byte-identical to nixpkgs' installed tree apart from
  those two files, so the plugin ABI matches. Everything heavy comes from the
  binary cache, and the override only copies files.
- The CLI reaches the shell through `caelestia-shell ipc …` (the wrapper), so
  the overridden package must be the one on `PATH` (it is in `home.packages`).

## 4. Nix-owned versus runtime-writable files

| File | Owner | Notes |
|---|---|---|
| `~/.config/hypr/hyprland.lua` | Nix | regenerated each rebuild |
| `~/.config/caelestia/cli.json` | Nix | turns off the CLI's GTK/Qt/terminal/app theme writers, so Mokka is not overwritten |
| `~/.config/caelestia/shell.json` | **shell** | seeded once (foot, Nautilus, Celsius, empty weather location = IP lookup) |
| `~/.config/caelestia/hypr-user.lua` | **shell** | Settings → Display writes its marker block; loaded last by `hyprland.lua` |
| `~/.local/state/caelestia/scheme.json` | **shell / CLI** | seeded once with the Mokka scheme |
| `~/.local/state/caelestia/plugins.json` | **shell** | plugin enable state |
| `~/.local/share/caelestia/plugins/` | **you** | plugin directory (created at activation) |

Seeding (`home.activation.caelestiaState`) creates a file only if it is
missing, with `install -m 644`, so the file is a regular one you own. It never
overwrites your settings, weather location, monitor block, plugin state or
scheme choice. To reset one of them, delete the file and run the Home
Manager activation again, or rebuild.

The `desktop-session` check fails if Home Manager ever manages one of the
shell-owned files, because that would make it a read-only store symlink.

## 5. Display changes

Settings → Display applies a mode with `hyprctl eval 'hl.monitor({...})'`,
then shows a 15-second keep/revert countdown. Only a confirmed change is
written, between the `caelestia:display` markers in `hypr-user.lua`.
`hyprland.lua` loads that file last, with `pcall(dofile, …)`, so a broken
file raises a Hyprland notification instead of stopping the compositor.
Without the file, every output uses `preferred` mode, `auto` position and
`auto` scale. No output names or resolutions are hard-coded.

## 5a. Updates page (Settings → Updates)

The page uses the `ivali` control plane and never Arch tools. The
`caelestia-no-arch` check rejects pacman, paru and checkupdates in the pinned
QML.

| Action | Command | Privilege |
|---|---|---|
| Open the page | `ivali updates --json` | read-only, no network |
| Check for updates | `ivali updates --check --json` | read-only; `git ls-remote` of the GitOps branch |
| Deploy update | `ivali updates apply` | `sudo -n systemctl start gitops-reconciler.service`, the one NOPASSWD rule; build and activation happen in the reconciler and the root `gitops-activate` service |
| Show deploy log | `journalctl -fu gitops-reconciler` in foot | none |

The JSON schema is versioned: `schema: 1`, with the fields `running`,
`boot`, `rebootPending`, `deploy`, `remoteCommit`, `updateAvailable` and
`reconciler`. It is defined in `internal/updates`. The shell unit sets
`PATH=/run/wrappers/bin:…:/run/current-system/sw/bin`, so `ivali` and `sudo`
resolve.

## 6. Keybindings

| Keys | Action |
|---|---|
| Super (tap) | Caelestia launcher |
| Super+B / E / T | Firefox / Nautilus / foot |
| Super+Q | Close window |
| Super+M | Toggle maximised (`fullscreen mode = maximized`) |
| Super+F | Toggle fullscreen |
| Super+C / Super+Space | Centre / toggle floating |
| Super+1–4, Super+Shift+1–4 | Go to / move window to workspace |
| Super+Page Up/Down (+Shift) | Previous/next workspace (move window) |
| Super+L | Lock (Caelestia) |
| Super+V | Clipboard history |
| Super+A / N / , / Escape | Dashboard / sidebar / settings (nexus) / session menu |
| Print / Ctrl+Print / Alt+Print | Focused monitor to clipboard / area picker / frozen picker (click a window) |
| Super+= / Super+- / Super+0 | Volume up / down / mute (also media keys, lock-screen safe) |
| Brightness and media keys | Caelestia OSD globals |

These bindings deliberately differ from GNOME:

- **Super+H/J/K/L:** GNOME used these to move a window to a corner. Super+L now locks.
- **Alt+Print:** this uses the frozen area picker, which snaps to windows, because Caelestia has no separate window-screenshot mode.
- **Super+Tab:** there is no overview.

## 7. Mokka

`theme/mokka/colors.nix` defines `palette` (Catppuccin Mocha hex) and
`tokens` (semantic roles), and everything takes its colours from there:

- Hyprland borders: accent active, `surface1` inactive. Blur and shadows are off and animations are short, for the Stoney APU.
- foot: the terminal colours.
- Caelestia's scheme: built at build time from every key of the CLI's
  `catppuccin/mocha` scheme, with the Material roles replaced by the real
  Mocha palette.
- GTK and Qt: Adwaita dark with the Mauve accent.

Fonts: Inter for the UI, MesloLGS Nerd Font Mono for the terminal, and the
Caelestia wrapper's own Material Symbols, Rubik and CaskaydiaCove.

## 8. Troubleshooting

```bash
ivali desktop health                           # compositor (UWSM), greetd, shell, polkit agent, lock, audio, BT, GPU…
journalctl --user -u caelestia-shell -b        # shell log (QML errors)
caelestia-shell log                            # Quickshell's own log viewer
systemctl --user status graphical-session.target caelestia-shell hyprpolkitagent cliphist
systemctl --user --failed
hyprctl configerrors                           # Hyprland config errors in the running session
Hyprland --verify-config -c ~/.config/hypr/hyprland.lua
uwsm check is-active && echo "session active"
journalctl -b -u greetd                        # login manager
```

Restart only the shell with `systemctl --user restart caelestia-shell`.

## 9. Recovery

- **The graphical session fails to start:** greetd returns to tuigreet. Press
  Ctrl+Alt+F2 for a TTY login.
- **The monitor configuration is broken:** from a TTY or SSH, delete the
  `caelestia:display` block, or the whole file, in
  `~/.config/caelestia/hypr-user.lua`, then log in again.
- **Go back to the previous desktop:** reboot, and choose the previous NixOS
  generation in the GRUB menu (*NixOS – All configurations*). Generations up
  to and including the last GNOME one keep GNOME and GDM. To make that
  generation the default again:
  `sudo nixos-rebuild switch --rollback`, or
  `sudo /nix/var/nix/profiles/system-<N>-link/bin/switch-to-configuration boot`.
- **List generations:** `ivali generations`, or
  `sudo nix-env --list-generations -p /nix/var/nix/profiles/system`.
- Never garbage-collect old generations during the migration.

## 10. GitOps and the desktop

`scripts/gitops-reconcile.sh` builds a merged revision as the unprivileged
`ivali` user. It then asks the root `gitops-activate` service to activate it,
by writing `/var/lib/gitops-activate/request.json`; the reconciler never runs
`sudo`. The default mode is `switch`. The exception is a revision that changes the
resolved `display-manager.service` unit or the installed wayland sessions:
that one is staged with `boot` instead (deploy state `staged`), and the
reconciler sends a "Reboot to finish update" notification. This prevents a
merge from swapping the login stack under a live session. The
`gitops-activation-mode` check tests the rule.

## 11. First-login checklist (on Prague)

Nothing on this list has been verified yet.

- [ ] tuigreet appears, and *Hyprland (UWSM)* is listed and logs in
- [ ] `ivali desktop health` reports compositor, display-manager, caelestia-shell, polkit-agent and locker healthy
- [ ] `systemctl --user is-active caelestia-shell hyprpolkitagent cliphist` reports all active; one `qs` process
- [ ] Bar, launcher (tap Super), Settings (Super+,) and About open; `journalctl --user -u caelestia-shell` has no QML import errors
- [ ] Weather shows °C and the location picker saves to `shell.json`
- [ ] Touchpad: natural scrolling, slow scrolls not sticky
- [ ] Notifications appear, and can be dismissed individually, cleared all, and cleared from the lock screen
- [ ] Super+L locks, the password unlocks; suspend locks first, and resume works
- [ ] Settings → Display: change the mode, revert, keep; the block appears once in `hypr-user.lua`
- [ ] Plugins page lists `~/.local/share/caelestia/plugins/`, and state survives a restart
- [ ] Audio out and in, Bluetooth headset, Wi-Fi, brightness keys, battery
- [ ] Clipboard (Super+V), the three screenshot binds
- [ ] Firefox: file chooser (GTK portal), screen sharing (Hyprland portal)
- [ ] An XWayland app opens (`xeyes` or Chrome with `--ozone-platform=x11`)
- [ ] `pkexec true` shows the polkit agent dialog
- [ ] Logout returns to tuigreet


## Boot menu (GRUB, issue #133)

`boot/_grub-theme.nix`: the Catppuccin Mocha NixOS wallpaper with a Mokka
panel holding the host name, the entries (NixOS, all configurations,
Memtest86+, Reboot, Power off), the countdown and the key hints, at the
panel's native 1366x768. Rendered by GRUB itself under QEMU (1360x768, the
closest VBE mode there):

![GRUB boot menu](images/grub-menu.png)

The `grub-theme` check validates what GRUB needs to load it: theme.txt at
the theme root, 8-bit RGB/RGBA PNGs, fonts whose pf2 names match.
