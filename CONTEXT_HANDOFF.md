# Context Handoff — Prague platform: Hyprland + Caelestia migration and control plane

_Last updated 2026-12-22. Previous handoffs (GNOME remediation, fresh install)
are in git history._

## Current objective

Turn prague into one coherent platform: NixOS → greetd/UWSM → Hyprland →
Quickshell → the customised Caelestia shell, with `ivali` as the control plane
(the full specification was given by the operator on 2026-12-22). The work
goes in sequential MRs through `ivali flow`.

## Completed (merged to main through ivali flow, CI green)

| MR | Issue | What |
|---|---|---|
| !101 | #89 | Fresh-install work (BIOS GRUB, stock closure, Blocky on 5335). It matched the running system byte for byte. |
| !102 | #90 | Prague-only flake: explicit `nixosConfigurations.prague`; Tuscany, TestVM, `hosts/hosts.nix`, the hardware fallback and root auto-discovery removed; new `prague-only` check; new `declared_paths` architecture check (it removed 16 stale manifest entries). |
| !103 | #91 | Desktop: Hyprland + UWSM, greetd/tuigreet (UWSM session only), pinned Caelestia fork over nixpkgs' plugin, Mokka tokens, GNOME/GDM/GNOME RDP retired; checks `desktop-session`, `hyprland-config`, `greeter-sessions`, `gitops-activation-mode`. See docs/DESKTOP.md. |

## In progress — this branch (issue #92)

`security/gitops-root-activation-boundary-instead-of-sudo-un`

- Finding: the GitOps reconciler **never activated anything**. It runs
  `User=ivali` with `NoNewPrivileges=true`, and `sudo` was not on its PATH,
  so every run logged "sudo: command not found". `SuccessExitStatus=1` then
  marked the run as successful, the state file was never written, and msmtp
  is unconfigured, so no failure was visible anywhere.
- Fix: the root `gitops-activate.service`, started by `gitops-activate.path`
  on `/var/lib/gitops/activate/request.json`, validates the request (only a
  prague system closure with switch-to-configuration; mode switch, boot or
  rollback; a 40-hex SHA) and activates it. The reconciler never calls sudo.
  Rollback activates the exact previous toplevel. Failure masking is removed.
  Deploy state records the full SHA, which fixes a bug where the short SHA
  never matched origin and every cycle redeployed.
- Tests: `tests/gitops-activate.sh` (16 cases) and the `gitops-privilege`
  eval check.

## Deployment state on prague (runtime, not repository)

- Running: generation 4 (GNOME), booted 2026-12-22.
- Boot default: generation 5 (`76d662h4…`, Hyprland), staged manually with
  `nixos-rebuild boot` after the gates passed on the merged tree.
- `gitops-reconciler.timer` was stopped by the operator until the next
  reboot, because generation 4's reconciler would have used `switch`. It
  starts again by itself at boot.
- After this MR merges, run `sudo nixos-rebuild boot --flake .#prague` again
  (not `switch`, because the running system is still GNOME), so the first
  Hyprland boot also has the activation boundary.
- NOT yet verified at runtime: the whole desktop. Use docs/DESKTOP.md §11.

## Tests run / not run

- Run on every MR: `ivali flow validate` (fmt, shellcheck, go build, vet,
  `go test -race`, `nix flake check`, gosec), every non-VM flake check
  built, `go run ./cmd/check-architecture`, golangci-lint, a full
  `nix build` of the prague toplevel, and CI.
- Not run: the `*-smoke` NixOS VM tests (they only evaluate; booting QEMU
  is too heavy on prague's 2 cores). There is no runtime verification of
  the desktop yet.

## Known blockers and open work (next MRs, in priority order)

1. **Operator:** reboot into the Hyprland generation and run docs/DESKTOP.md §11.
2. **Caelestia Updates page** (fork `itsivali/caelestia-shell`): it still
   runs `checkupdates` and `paru -Syu`. Replace it with `ivali generations
   --json`, `ivali status --json` and `ivali reconcile`, which starts the
   reconciler through the existing scoped sudo rule. Then bump the pin and
   add a flake check that rejects pacman, paru and checkupdates in the
   pinned QML.
3. `ivali flow start` and `ivali flow run` force `--implement` when stdin is
   not a TTY (`internal/commands/flow.go`, `if f.aiMode { implement = true
   }`) and spawn opencode, then fall back to `kilo` and `agy`. Until that is
   fixed, prepend stub `opencode`, `kilo` and `agy` scripts that exit 1 to
   PATH.
4. `ivali desktop` and `internal/platform/health/desktop.go` check for
   gnome-shell and GNOME's lock screen. Rewrite them for Hyprland, Caelestia
   and the polkit agent, and remove `ivali remote` (its helper
   `ivali-remote-desktop` no longer exists). Do both test-first.
5. `scripts/rollback.sh` uses `nixos-rebuild switch --rollback` (one
   generation back from the profile), which is wrong after a staged `boot`.
   Route deployment-health rollbacks through gitops-activate with the
   exact previous toplevel.
6. Spec §11.2, not started: the web API ignores `REPO_DIR` (root is `"."`);
   check that every Go deploy path takes the lock; consolidate the Go
   deployment engine with the shell reconciler into one authority; HMAC
   over the body plus a nonce for replay protection; review
   `nix.settings.trusted-users` (the gitlab-runner) and the operator's sudo
   policy (`ivali ALL` plus NOPASSWD nixos-rebuild).
7. Alert email: Resend relay implemented (issue #93; docs/observability.md
   "Alert email"), sending from onboarding@resend.dev to itsivali@gmail.com.
   **Operator:** add `resend_api_key` with `sops secrets/smtp.yaml`; email
   switches on by itself in the next deploy.
8. Observed once: PID 1 D-Bus queries timed out for several minutes.
   `nixos-exporter` restarts and leaves stray `socat` processes in its
   cgroup.

## Architectural decisions (operator-confirmed)

- Remote desktop is retired, not replaced.
- Terminal: foot. File manager: Nautilus.
- The reconciler stages display-stack changes with `boot` (permanent rule).
- The earlier GNOME → KDE plan (docs/MIGRATION-READINESS.md,
  STABILIZATION-MATRIX.md) is superseded by the Hyprland + Caelestia
  decision. Banners were added and the history kept.
- Caelestia packaging: nixpkgs builds the plugin, extras, m3shapes and
  wrapper, and the fork's QML tree replaces only `share/caelestia-shell`. No
  vendored copy.
- Remotes: `origin` fetches from the GitHub mirror and pushes to GitLab
  (canonical). A `gitlab` remote exists for glab.

## Next exact action

Merge this MR (#92) after CI passes, run `sudo nixos-rebuild boot --flake
.#prague`, then have the operator reboot and run the first-login checklist.

## Relevant documents

AGENTS.md, IVALI_FLOW.md, docs/DESKTOP.md, ARCHITECTURE.md,
ARCHITECTURE_PROGRESS.md (§25 and §26), README.md (Desktop Architecture), this
file.
