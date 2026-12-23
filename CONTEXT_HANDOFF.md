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

## In progress — this branch (issue #112)

`bugfix/observability-nixos-exporter-stops-answering-socat`

- Finding 8: nixos-exporter (127.0.0.1:9101) accepted connections and never
  answered. Every scrape forked socat and ran nix-env twice, git twice and
  jq four times under CPUQuota=0.25% and MemoryMax=16M; scrapes piled up
  (105 tasks, swapping). It also fabricated values: ProtectHome hid the
  checkout (git metrics always 0) and the health marker lived in a private
  /tmp (health status always 0).
- Fix: `nixos-exporter-collect.timer` (30 s, root, read-only checkout, no
  network) runs `scripts/nixos-exporter-collect.sh` into
  `/var/lib/nixos-exporter/metrics.prom`; socat (`max-children=8`,
  DynamicUser, ≤32M, ≤5% CPU) serves it via `scripts/nixos-exporter-serve.sh`
  (reads the request first; 503 before the first collection). Unreadable
  sources are omitted, never 0. Generations come from the profile links (no
  nix-env). The cache fragment is filtered to well-formed lines (the
  deployed pre-#111 cache still has a valueless line). New
  `nixos_exporter_collected_timestamp_seconds`; `nixos_generation_total`
  renamed `nixos_generations` (promtool: gauges must not end in _total or
  _count; nothing consumed it).
- Tests: `tests/nixos-exporter-collect.sh` (check `nixos-exporter`, 24
  cases, promtool-validated; RED before the scripts existed, and the
  malformed-cache cases RED before the filter; GREEN, stable over 3 runs)
  plus eval assertions (main fails: no max-children). Live with the built
  scripts: collection 0.12 s / 6 MB; 20 concurrent scrapes all 200 in
  ~25 ms; socat logged 0 errors after the request-read fix (it logged a
  reset per request before).
- Not yet observed: the deployed units and a Prometheus scrape of them.

## Merged, awaiting verification

- #111 (!124) exporter cache asks the Nix daemon, no boot catch-up, valid
  exposition. Merged 2026-12-23; a boot with it not yet observed.
- #110 (!123, replacing !122 after a rebase) rainbow Starship prompt.
  Merged 2026-12-23; visible after a Home Manager switch.
- #109 (!121) network timer jobs wait for the network after resume
  (`fleet.network.waitOnline` ExecCondition, skip when offline). Merged
  2026-12-23; an actual resume with it is not yet observed.
- #108 (!120) notify.sh falls back to the system sendmail. Merged
  2026-12-23; verified with a live alert (250).
- #107 (!119) the rebuild skip in deployment-health.sh is observer-only;
  the strict GitOps gate always checks. Merged 2026-12-23.
- #106 (!118) token rotation runs (ExecStart) and retries a stranded push.
  Merged 2026-12-23. Fails daily until the expired token is replaced.
- #105 (!117) diffutils on the reconciler path. Merged 2026-12-23. The
  reconciler that picks it up is the old unit, so that deploy is staged for
  boot; switch deploys start after the next reboot or a manual switch.
- #104 (!116) runner health understands the SSH remote. Merged 2026-12-23;
  it will report the expired token (finding 1) until that is replaced.
- #102 (!114) activation exchange out of the checkout, and #103 (!115) alert
  recipient → itsivali@outlook.com. Deployed 2026-12-23 08:57 by the
  operator (`nixos-rebuild switch`). `/var/lib/gitops/activate` is gone and
  the checkout is clean. VERIFIED at runtime 12:02–12:03: the reconciler
  built main, `gitops-activate` returned ok, and Resend accepted the email
  to outlook (smtpstatus=250). It staged with `boot`, wrongly (finding 6).

## New findings 2026-12-23 (not yet fixed; next MRs)

1. **`gitlab_token` (secrets/gitlab.yaml) is expired** — GitLab answers
   "Token is expired". Operator: create a new PAT and `sops` it in. Rotation
   cannot recover an already-expired token.
2. Fixed in #106 (!118). **`gitlab-token-rotate.service` had no ExecStart** —
   `automation/gitlab-token-rotate.nix` defines `rotateScript` but never
   uses it ("Service has no ExecStart= … Refusing."), so rotation never
   ran. That is why the token expired. Needs a check that the unit runs the
   script.
3. Fixed in #109 (!121). **Suspend/resume race:** prague suspends when idle. `Persistent=true`
   timers fire on resume before Wi-Fi reconnects (~7–12 s), so the
   reconciler's msmtp fails with "cannot locate host" (07:37, 08:54).
4. Diagnosed and fixed in #111 (!124). **Slow boot:** userspace took 11 min 7 s on 2026-12-23
   (`nixos-exporter-cache` 4 min 17 s in `systemd-analyze blame`).
5. Fixed in #108 (!120): notify.sh callers without msmtp on their
   unit PATH (four units) skipped email.
6. **Every GitOps deploy is staged with `boot`:** `gitops_activation_mode`
   calls `diff`, but diffutils is not in the gitops-reconciler unit path, so
   `! diff` is always true ("display stack changed" on 4/4 deploys since
   #92, including 12:03 today, where new == running). The
   `gitops-activation-mode` check adds diffutils itself, which hides it.
   Fixed in #105 (!117).
7. Reframed and fixed in #107 (!119): the rebuild skip is now
   observer-only, so the gate does not depend on pgrep being absent.
8. Fixed in #112 (this branch). **nixos-exporter did not answer** (port 9101 accepts, never replies;
   6 connections queued): it sits at MemoryMax=16M, swapping, with 105
   tasks — every scrape forks socat and runs nix-env and git status. Not
   fixed before #112.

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

Merge #112 after CI passes. The operator replaces the expired token (finding
1, PAT with `api` scope, `sops secrets/gitlab.yaml`). Then finding 4 (slow boot), and the control-plane roadmap (operator
decisions 2026-12-23: GUI embedded in the `ivali` binary with `go:embed`, a
Nix-built frontend bundle, API v1 + SSE, durable job records).

## Relevant documents

AGENTS.md, IVALI_FLOW.md, docs/DESKTOP.md, ARCHITECTURE.md,
ARCHITECTURE_PROGRESS.md (§25 and §26), README.md (Desktop Architecture), this
file.
