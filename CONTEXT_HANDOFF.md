# Context Handoff — Prague platform: Hyprland + Caelestia migration and control plane

_Last updated 2026-12-23. Previous handoffs (GNOME remediation, fresh install)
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

## In progress — this branch (issue #103)

`bugfix/notifications-send-alerts-to-the-resend-account-ow`: alert email goes
to `itsivali@outlook.com` (`fleet.notifications.email`, the option default and
the notify.sh fallback). Tests: `notifications-email` check and
`tests/notify-recipient.sh`, RED on main, GREEN here.

## Merged, awaiting rollout (issue #102, !114)

- Finding (first Hyprland boot, 2026-12-23): GitOps never deployed. The
  activation exchange (#92) lived in `/var/lib/gitops/activate`, inside the
  reconciler's git checkout. `gitops-activate` wrote `result.json` there,
  the dirty-tree guard saw an untracked file, and every run logged
  "Working tree dirty (untracked files) — skipping" and exited 1.
- Fix: the exchange moves to `/var/lib/gitops-activate`. Nix
  (`automation/gitops-reconciler.nix`, `activateDir`) passes it to both units
  as `GITOPS_ACTIVATE_DIR`, and the script defaults match. A tmpfiles `R`
  rule removes the stale `/var/lib/gitops/activate` on activation.
- Regression test: the `gitops-privilege` check fails if the activation dir,
  the path unit or a script default is inside the checkout. It was RED on
  main with all four failures, and is GREEN on this branch.
- Rollout: the broken reconciler cannot pull this fix, so the operator
  runs one `sudo nixos-rebuild switch --flake .#prague` after merge (the
  change touches no display-stack unit, so `switch` is safe).

## Deployment state on prague (runtime, not repository)

- Running and booted: the Hyprland generation built from `0386770` (#101),
  booted 2026-12-23 06:51. Caelestia shell is active.
- Failed units at that boot: `gitops-reconciler` (this issue),
  `tailscaled-autoconnect` (the auth key in SOPS is invalid: "API key does
  not exist"; the operator supplies a new key), `gitlab-runner-health` /
  `gitlab-runner-reconcile` (ran before the network was up: "Cannot reach
  GitLab", "System state: starting").
- Alert email was rejected by Resend: the test sender only delivers to the
  account owner, `itsivali@outlook.com`, not the configured gmail address.
  Operator decision (2026-12-23): send to outlook. Fixed in #103; active once
  that generation runs.
- NOT yet verified at runtime: docs/DESKTOP.md §11 checklist.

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
2. **Caelestia Updates page** (issue #94): `ivali updates [--check] --json`
   and `ivali updates apply` (internal/updates) are implemented, and the fork
   page is in itsivali/caelestia-shell PR #1. The flake input pin is bumped
   once that PR merges; the `caelestia-no-arch` check stays RED until then.
3. Fixed (issue #95): `ivali flow start` and `ivali flow run` no longer
   spawn opencode, kilo or agy without a TTY unless `--implement` is given
   explicitly (`implementWanted` in internal/commands/flow.go). The PATH
   stubs are no longer needed once this is deployed.
4. Fixed (issue #96): `ivali desktop health` checks the compositor
   (Hyprland inside a UWSM graphical-session.target), greetd,
   caelestia-shell, hyprpolkitagent and the Caelestia lock screen instead of
   gnome-shell, GDM and the GNOME lock. `ivali remote` was removed (GNOME
   Remote Desktop is retired).
5. Fixed (issue #98): `scripts/rollback.sh` returns to the exact previous
   system: `ROLLBACK_TARGET` from the caller, otherwise the newest generation
   older than the *running* one. It no longer uses `nixos-rebuild
   --rollback`, which went one profile generation back, onto a system that
   never ran after staged boots. Root callers activate directly, and the
   unprivileged reconciler goes through gitops-activate. It is again the
   single rollback authority (the reconciler calls it). The shared request
   code is in `scripts/lib/gitops-activation.sh`. `rollback-on-failure` ran a
   single-file copy, which would have lacked lib/; the `rollback-packaging`
   check now enforces a whole-directory copy.
6. Spec §11.2 review (2026-12-22): findings are in ARCHITECTURE_PROGRESS.md §29.
   #1 gitlab-runner trusted-users: fixed (#99). #2 and #3: fixed (#100); the
   Go engine delegates to the GitOps reconciler and rollback.sh, and
   rebuild.sh takes the deploy lock. #5: fixed (#101); signature v2 with a
   body hash and nonce, peer-keyed rate limiting, REPO_DIR honoured. #4 (NOPASSWD nixos-rebuild):
   kept by operator decision.
7. Alert email: Resend relay implemented (issue #93; docs/observability.md
   "Alert email"), sending from onboarding@resend.dev to itsivali@outlook.com (the Resend
   account owner; the gmail address was rejected with 550, fixed in #103).
   The key is in SOPS (#97) and rotates monthly (resend-key-rotate.timer).
   The first key was pasted into a chat, so run one rotation right after
   the first boot of this generation: `sudo systemctl start
   resend-key-rotate`.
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

Merge #103 after CI passes; the operator runs `sudo nixos-rebuild switch
--flake .#prague` once (it carries #102 and #103; the broken reconciler cannot
pull #102 by itself). Then: runner-health boot ordering, and the control-plane roadmap (operator
decisions 2026-12-23: GUI embedded in the `ivali` binary with `go:embed`, a
Nix-built frontend bundle, API v1 + SSE, durable job records).

## Relevant documents

AGENTS.md, IVALI_FLOW.md, docs/DESKTOP.md, ARCHITECTURE.md,
ARCHITECTURE_PROGRESS.md (§25 and §26), README.md (Desktop Architecture), this
file.
