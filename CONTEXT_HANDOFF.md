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

## In progress — this branch (issue #117): GitLab token rotation

`security/gitlab-token-rotate-now-or-replace-an-expired-pat-` (stacked on
#116 !129, #115 !128, #114 !127). Operator request 2026-12-24: a script
that rotates the GitLab PAT, with full repo access through the token.

- Constraint: GitLab lets a non-admin create an api-scoped PAT only in the
  web UI (the API allows k8s_proxy only); self-rotation needs a valid
  token. Project access tokens (repo-scoped) need Premium; the namespace is
  on the free plan, so the host token is an account-wide PAT.
- `scripts/gitlab-token-replace.sh` (expired/revoked/compromised): opens
  the pre-filled token page (name prague-host-<date>, scopes api +
  write_repository), reads the token hidden, checks it with GitLab (active,
  api scope, account willisivali, repository readable), writes it into
  secrets/gitlab.yaml with sops (other keys kept), verifies by hash.
- `scripts/gitlab-token-rotate.sh --now`: rotate a valid token immediately.
  It now uses `scripts/lib/gitlab-token.sh`: the token never goes on a
  command line (curl header on stdin; jq --rawfile; sops sees paths only),
  and sops gets the worktree's .sops.yaml explicitly (sops looks for it from
  the current directory, / under systemd — the inline code would have failed
  on its first real run). notify.sh comes from the packaged scripts dir.
  Packaged as the whole scripts/ directory (service, check, smoke test).
- Tests: `tests/gitlab-token-replace.sh` (16) and
  `tests/gitlab-token-rotate-now.sh` (8), real sops + age with a throwaway
  key; RED first, GREEN; the publish-path test still 10/10. Live: the
  current expired token was refused by real GitLab and the (scratch) file
  left unchanged.
- Operator next: create the token in the UI, run
  `scripts/gitlab-token-replace.sh` in a terminal, commit through ivali
  flow, rebuild.

## Alert email banner (issue #116, !129, CI green, not merged)

- `scripts/notify.sh` sends multipart/alternative: the unchanged plain text
  plus an HTML banner (severity stripe/pill from the first line, host
  wordmark, readable local time, the message, a fastfetch panel with the
  NixOS logo). fastfetch: `--config none` (the operator's config uses "→"
  separators), 8 s timeout, uname/uptime fallback. Self-contained (inlined
  by shared/notify.nix).
- Fixed on the way: `html_escape` with bash 5.2 patsub_replacement (a bare
  & in the replacement is the match, so "&lt;" became "<lt;"); TZ without
  TZDIR gave UTC labelled "Africa" — notify.sh now defaults TZDIR to
  /etc/zoneinfo.
- Tests: `tests/notify-banner.sh` (21 cases; Python's email parser checks
  the MIME layout; RED 15/20 before, GREEN), check `notify-banner`;
  `notify-recipient` still 6/6. Rendered with headless Chrome (critical,
  recovered, warning variants) and one real test mail sent to
  itsivali@outlook.com ("Test from #116", Resend 250). Outlook desktop
  rendering not verified by me.

## Runner alerts (issue #115, !128, CI green, not merged)

- The "repository offline" alerts: GitLab was reachable; the API answered
  401 because the host token in secrets/gitlab.yaml is expired. Health said
  "Cannot access repository", reconcile mailed "Repo: inaccessible" — twice
  per failing run, plus a full report after every successful run (12 runs /
  ~24 mails in two days).
- `scripts/lib/gitlab-api.sh`: `gitlab_api_code` (token as a header on
  stdin, never on curl's argv) and `gitlab_api_reason` (401/403 rejected
  token, 000 unreachable, 404 not found, 5xx server error).
- Reconcile mails once per new or changed failure, a reminder every 24 h,
  one "recovered" mail; successful runs are silent. It runs the packaged
  notify.sh from its own directory (it ran /home/ivali/…/scripts/notify.sh
  as root). Both scripts are packaged as the whole scripts/ directory.
- Tests: `tests/gitlab-api.sh` (13), `tests/gitlab-runner-reconcile.sh`
  (13), 4 new cases in `tests/gitlab-runner-health.sh`; all RED first,
  GREEN; checks `gitlab-api`, `gitlab-runner-reconcile`,
  `gitlab-runner-health`. Live: health on prague now reports "GitLab
  reachable" and "GitLab rejected the API token (HTTP 401)…".
- The alerts stop for good only when the operator replaces the token.

## Finding 10 (2026-12-23, not fixed): token written into a clone URL

`scripts/gitlab-runner-reconcile.sh` step 5: when /var/lib/gitops is
missing, root clones it with `https://oauth2:<token>@gitlab.com/…`, which
stores the token in plain text in that checkout's .git/config, and writes
into the reconciler's checkout (another domain's state). Fix: never
create /var/lib/gitops from reconcile; report it missing instead.

## API MR 1b (issue #114, !127, CI green, not merged): health false negatives

- `internal/operations/health.go`: command execution and name resolution
  are injectable (`run`, `lookupHost`; tests stub them).
- network: any HTTP answer (2xx/3xx) is connectivity (https://1.1.1.1
  answers 301; the old check required 200).
- tailscale: `tailscale status --json` BackendState (Running → connected,
  NeedsLogin → needs login, else the state); the old check grepped text for
  words it never contains.
- dns: Go resolver instead of the `host` binary (absent from service PATHs).
- units with LoadState not-found are omitted (not configured here).
- Tests: `internal/operations/health_test.go` (7 tests; the 4 bug cases RED
  after a behaviour-preserving seam refactor, all GREEN). Live via the
  branch's `ivali api`: network/tailscale/dns ok, operations-web-ui and
  grafana-server omitted; the only failure, systemd "degraded", is true
  (gitlab-runner-health/reconcile failed on the expired token).

Next after this: alert accuracy and fatigue (runner reconcile mails twice
per run and after every successful run; an expired token reads "Repo:
inaccessible"), then the HTML alert-email banner (operator request
2026-12-23: prague, fastfetch-style).

## Control-plane API v1 — plan and status

MR 1 merged 2026-12-23 as !126 (#113).

Plan (operator-approved 2026-12-23; decisions: keep legacy /api/* until
MR 2, then remove; GUI embedded with go:embed later):

| MR | Scope |
|---|---|
| 1 (done, !126) | v1 contract: read routes under /api/v1, envelope, X-Request-ID, no error leaks, JSON 404/405, docs/api/openapi.yaml checked against the route table |
| 1b (this branch, #114) | Fix finding 9 (health false negatives) |
| 2 | Durable jobs: POST /api/v1/deployments and /rollbacks → 202 + job ID; survive restarts (interrupted ≠ succeeded); remove legacy /api/* |
| 3 | GET /api/v1/events (SSE): job progress/logs, heartbeats, Last-Event-ID |
| 4 | Operator identity + roles, enforced server-side |
| 5+ | Enable the service on prague behind Tailscale; embedded GUI |

MR 1 contents (merged):
- `internal/api/v1.go`: `v1Routes` (single table for mux, 404/405 and the
  OpenAPI test), Go 1.22 method patterns, envelope
  `{"data","meta":{"request_id"}}` / `{"error":{"code","message","request_id"}}`,
  request-ID middleware (client ID echoed if `^[A-Za-z0-9._-]{8,64}$`, else
  generated; in logs and auth-failure audit), internal errors logged and
  answered as "internal error", audit `limit` 1–500 / `action` validated.
- `Server.Handler()` extracted from `Start()` (testable routing).
- Middleware errors use the v1 envelope on /api/v1 (`fail`); legacy format
  unchanged elsewhere. CORS now allows X-Request-Nonce (signature v2 from a
  browser was blocked) and X-Request-ID.
- `docs/api/openapi.yaml`; web-ui Tailscale health check → /api/v1/health.
- Tests: `internal/api/v1_test.go` (11 tests; RED behaviourally after the
  Handler() refactor, GREEN; the 55 legacy tests unchanged and passing).
  Live: the branch's `ivali api` on 127.0.0.1:18080 served all 7 routes
  with real prague data; 401/405(+Allow)/404 envelopes verified.

## Merged, awaiting verification

- #112 (!125) nixos-exporter collects on a timer and serves the file;
  unreadable sources omitted. Merged 2026-12-23.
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
8. Fixed in #112 (!125). **nixos-exporter did not answer** (port 9101 accepts, never replies;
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

Merge !127, !128, !129 and #117 in that order after CI; then finding 10. The operator replaces the expired token (finding
1, PAT with `api` scope, `sops secrets/gitlab.yaml`). Then finding 4 (slow boot), and the control-plane roadmap (operator
decisions 2026-12-23: GUI embedded in the `ivali` binary with `go:embed`, a
Nix-built frontend bundle, API v1 + SSE, durable job records).

## Relevant documents

AGENTS.md, IVALI_FLOW.md, docs/DESKTOP.md, ARCHITECTURE.md,
ARCHITECTURE_PROGRESS.md (§25 and §26), README.md (Desktop Architecture), this
file.
