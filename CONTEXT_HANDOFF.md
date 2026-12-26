# Context Handoff — Prague platform: Hyprland + Caelestia migration and control plane

_Last updated 2026-12-24. Previous handoffs (GNOME remediation, fresh install)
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

## In progress — this branch (issue #140): the GitHub mirror stalled on a fake token

`security/test-fixtures-never-contain-a-token-shaped-literal`

- GitLab is canonical; GitHub (public, github.com/itsivali/
  nixos-infrastructure) is only a push mirror (GitLab remote mirror
  4081380). It last succeeded 2026-12-24 11:59; every update since failed
  ("RST_STREAM"). Cause, confirmed by one direct push of gitlab/main
  (fast-forward, operator-approved): GH013 push protection, "GitLab Access
  Token" at tests/gitops-remote.sh:36 in 801e002 (#120), a fake
  `glpat-` + 20-character fixture. No other commit matched.
- Operator decision 2026-12-26: allow that one secret on GitHub ("used in
  tests") through the unblock URL; push protection stays on. Then retry the
  mirror (GitLab: Settings → Repository → Mirroring, or the API).
- This branch: the fixture is built at runtime; check `no-token-literals`
  fails on any GitLab/GitHub token-shaped literal in the tree, printing
  file names only (RED: tests/gitops-remote.sh; GREEN). Other glpat
  fixtures are not 20 characters long and were never blocked.

## Issue #139 (!158, merged 2026-12-26): LocalSend starts at login

- Operator request 2026-12-26. Home Manager user service `localsend`
  (home/desktop): `localsend_app --hidden` (the tray, no window), wanted by
  and PartOf graphical-session.target, Restart=on-failure; only when the
  host enables programs.localsend (read through osConfig).
- Check `localsend`: the unit exists, starts with and stops with the
  session, runs the installed package, `--hidden` (RED: no unit; the
  `--hidden` assertion mutation-tested; GREEN).
- Trial in the live session (transient user unit, stopped after 8 s):
  active, 53317 tcp+udp listening, tray icon, no window; a startup
  warning from its TrayHelper (LateInitializationError) did not stop it.
- After deploy: `systemctl --user status localsend` active after the
  next login (Home Manager starts it on activation too).

## Issue #138 (!157, merged and deployed 2026-12-26): the phone's Syncthing ID was stale

- The operator read the phone's own ID in Möbius (2026-12-26):
  Q6RUTZA-36MLPVI-72K5U23-EVG74E6-4HO6W6U-VDZZTF6-ETZ7UXQ-F57ZYA2. Prague
  declared GPR4LQE… (ef975c0), so it could never accept the phone, on any
  network. The `phone` device's id is now Q6RUTZA…; the folders refer to
  it by name, so sharing is unchanged.
- Check `syncthing`: asserts the phone's ID (RED, GREEN).
- After deploy: with Möbius open on home Wi-Fi, prague shows the phone
  connected (GET /rest/system/connections).

## Issue #137 (!156, merged and deployed 2026-12-26): Syncthing over home Wi-Fi

- Operator decision 2026-12-26: the phone syncs on home Wi-Fi with
  Tailscale off. wlp2s0 opens 22000/tcp (sync), 22000/udp (QUIC) and
  21027/udp (local discovery), beside LocalSend's 53317. The GUI (8384)
  stays tailnet-only; relays and NAT stay off.
- Why it never connected on the LAN: the phone (192.168.100.24) found
  prague at 192.168.100.26:22000, which the firewall dropped (22000 was
  tailscale0-only). The phone dialling prague over the tailnet also never
  reached Syncthing (no connection, no pending device); not yet explained:
  the tailnet ACL is unreadable without root, refused connections are not
  logged. The phone's real ID turned out to be Q6RUTZA… (#138).
- Check `syncthing`: the three ports on wlp2s0, never 8384 there, local
  discovery not disabled (RED: three failures; GREEN).

## Issue #136 (!155): Syncthing dials the phone by name

- The operator re-paired the phone (2026-12-26); it still did not connect.
  Its Tailscale had been offline 67 days and came back as a new node
  address (100.123.158.47 → 100.120.252.65); prague dialled the pinned old
  IP. Relays are off and 22000 is tailnet-only, so nothing else reached it.
- Fix: the phone's addresses are `tcp://` and `quic://`
  iphone183.codlet-trench.ts.net:22000 (+ dynamic). Verified the stub
  resolver Syncthing uses (127.0.0.53) answers it with the current IP.
- Check `syncthing`: dialled at the MagicDNS name and never at a raw
  100.x IP (RED: both failures; GREEN).

## Issue #135 (!154, merged and deployed 2026-12-26, generation 40): finding 13, the API's repo-derived state

- Was: drift's desired commit = `git fetch` + `rev-parse origin/main` in
  REPO_DIR (the operator's working copy), deployed = last-deploy.json's
  commit even when that deploy failed (else working-copy HEAD); health
  `git_commit` and Status() without a record = working-copy HEAD.
- Now: the reconciler publishes the branch head it fetched each run
  (`gitops_write_desired` → /var/lib/deployment/desired.json, atomic,
  0644). operations/deployed_state.go reads desired.json and the deployed
  commit = the newest complete or staged deploy (last-deploy.json, else
  history/). No git runs in drift, health or status; NewDriftService() and
  NewHealthService() no longer take a repository. StateStaged added.
  `ivali drift` uses the same service.
- Tests: deployed_state_test.go (6; behavioural RED on 3: desired empty,
  failed deploy counted as deployed, health commit from git); check
  `gitops-desired` (8; RED: no function). Existing reconciler checks
  unchanged and passing. The old drift tests only test a mock.
- After deploy: desired.json appears on the reconciler's next run;
  `ivali drift` and GET /api/v1/drift report it.

## Issue #134 (!147, merged 2026-12-26): API MR 6, each operator signs its own mutations

- Operator decision 2026-12-26: per-operator signing for deploy and
  rollback (and restarts). Each operator/admin has a signing key
  (`ivali.services.webUI.operators.<name>.signingKeySecret`, api_*) that
  is never sent; POSTs are verified with the caller's own key
  (requireSignature, after requireAuth and requireRole: `guard`). Another
  operator's key, the old shared secret or the bearer token → 401, audited
  with the operator's name. A leaked token alone can no longer mutate.
- The shared HMAC secret is gone (Config.HMACSecret, IVALI_API_HMAC_FILE,
  IVALI_API_HMAC_TOKEN). `ivali` keeps signing with the same secret
  (`api_hmac_secret` is now its signingKeySecret), so no new secret is
  needed to deploy this.
- Validation (Start and Nix assertions): operator/admin need a key; key ≥
  32 characters, equal to no token, not shared across operators (rotation
  entries of one operator share it). Viewers have none.
- Tests: v1_signing_test.go (own key 202; another's key 401 + audit, no
  job; token or unsigned 401; role first 403; key validation); roles/jobs/
  server tests moved to per-operator keys with every assertion kept
  (TestValidateOperators: admins now carry keys so each bad case still
  fails for its own reason); TestLoadOperators (signing_key_file);
  `api-operators` (ivali's signing_key_file = api_hmac_secret, viewer none,
  no shared secret; RED first); assertions exercised with bad inputs.

## Issue #128 (!141, merged and deployed 2026-12-24): Tailscale Serve unit syntax


- !140 (#127) deployed 2026-12-24 23:02 (+03:00): operations-web-ui is
  active and answers http://127.0.0.1:8080/api/v1/health 200. Remaining
  failure: tailscale-serve-web-ui ran `tailscale serve --bg --https=443 /
  http://127.0.0.1:8080` → "Error: invalid argument format" (tailscale
  1.104 takes the path as `--set-path`), so switch-to-configuration
  exited 4 and the reconciler still records the deploy failed.
  networking/tailscale-serve.nix also removed mappings with `--remove`,
  which does not exist (errors hidden by `|| true`).
- Fix: `tailscale serve --bg --https=<port> --set-path=<path> <target>`;
  removal `tailscale serve --https=<port> --set-path=<path> off`.
- Check `api-on-prague`: the generated start/stop scripts use that syntax
  and no --remove (RED: 3 failures; GREEN).
- Verified against the installed CLI as ivali (not the tailscale operator,
  so nothing applied): old form → "invalid argument format"; new form →
  parsed, "Access denied" (the unit runs as root); `off` → "handler does
  not exist" (tolerated). `tailscale serve status` unchanged.

## Issue #127 (!140, merged and deployed 2026-12-24): the API could not exec under its AppArmor profile

- !139 (#126) deployed 2026-12-24 22:17 (+03:00): the namespace error is
  gone; the unit then died at once: `coreutils/bin/env: Operation not
  permitted` (126). Under NoNewPrivileges AppArmor refuses every exec
  transition, and the ivali-api profile runs every tool it needs
  (systemctl, journalctl, git, nix, rollback.sh, here env) through `ux`.
  The profile can never have worked in this unit. Reproduced exactly:
  `setpriv --no-new-privs aa-exec -p ivali-api -- sh -c env…` fails; either
  alone works. (My #126 test ran aa-exec without NNP, so it missed this.)
- Operator decision 2026-12-24: detach the profile. The unit keeps
  NoNewPrivileges and the systemd sandbox; `InaccessiblePaths=-~/.ssh
  -~/.gnupg` keeps the profile's one protection beyond them. Nothing
  enforced before is lost (the unit never ran). Rejected: dropping
  NoNewPrivileges (ivali has NOPASSWD sudo for nixos-rebuild). Follow-up:
  an ix-based profile, tested under NNP.
- Check `api-on-prague`: the API cannot read ~/.ssh or ~/.gnupg (RED), and
  at build a unit with NNP must not be attached to a profile with
  ux/px/cx rules (the current profile matches 3 such lines, so it would
  fail). The "confined by ivali-api" assertion is replaced by these, per
  the decision.
- Verified on prague: the deployed binary in a transient user unit with
  NoNewPrivileges=yes, the unit's SystemCallFilter and
  RestrictAddressFamilies: starts, /api/v1/health 200 (its checks exec
  systemctl and tailscale), unauthenticated /status 401.

## Issue #126 (!139, merged and deployed 2026-12-24): ReadWritePaths

- !138 deployed by GitOps 2026-12-24 21:48 (+03:00), `switch`, generation
  32, now running. switch-to-configuration exited 4: operations-web-ui
  failed at NAMESPACE (226) — "Failed to set up mount namespacing:
  /var/lib/observability: No such file or directory". ReadWritePaths
  listed /var/lib/observability and /var/lib/tailscale-metrics (state
  directories of units that do not run on prague) without "-". A
  long-standing module bug, never hit while the API was disabled.
  tailscale-serve-web-ui failed with it; gitops-reconciler recorded the
  deploy failed (last-deploy.json state failed, commit null), so every
  timer run retries the same commit and fails the same way (and mails)
  until this merges. deployment-health passed; no rollback.
- Fix: those two are optional ("-"); /var/lib/deployment/audit removed
  (inside /var/lib/deployment, the unit's StateDirectory). Regression
  assertion in `api-on-prague`: every ReadWritePaths entry without "-"
  must be /tmp, the unit's StateDirectory or a tmpfiles path (RED: it named
  exactly these three; GREEN).
- Verified on the running generation 32 (read-only; the API answered only
  GET /api/v1/health and an unauthenticated 401): the deployed `ivali`
  under `aa-exec -p ivali-api` runs as `ivali-api (enforce)`, reads
  /run/secrets/api_token and api_hmac_secret (0400 ivali), passes operator
  validation (so api_token is ≥ 32 characters), creates its job directory
  and serves /health 200. Not covered by that run: writing
  /var/lib/ivali-api (created by systemd at start).
- Tailnet HTTPS certificates enabled by the operator 2026-12-24
  (CertDomains = prague.codlet-trench.ts.net).

## API MR 5 (issue #125, !138, merged 2026-12-24): the API on prague behind Tailscale

- hosts/prague/profile.nix enables `ivali.services.webUI` (127.0.0.1:8080,
  tailscaleServe): `tailscale-serve-web-ui` serves it at
  https://prague.codlet-trench.ts.net/ (443, no Funnel, no open port).
  GitOps deploys it once merged.
- Found while preparing, fixed here (each would have broken the first
  deploy or was unsafe):
  - AppArmor (enforcing on prague): the `ivali-api` profile could not read
    /run/secrets (operator tokens, HMAC secret) or write
    /var/lib/ivali-api (job store), so the API could not start, the
    health gate (operations-web-ui inactive = fail) would roll the deploy
    back. Profile now: `/run/secrets.d/*/api_* r`,
    `/var/lib/ivali-api/{,**} rwk`, `/nix/store/*-scripts/rollback.sh ux`.
    Operator token secrets must be named `api_*` (option type).
  - Rollback ran `${REPO_DIR}/scripts/rollback.sh`, i.e. the operator's
    working copy in /home (uncommitted edits would run on an API call;
    and the profile gives the repo no exec, so it failed anyway). Now
    `IVALI_API_ROLLBACK_SCRIPT` = the packaged `${../../scripts}/rollback.sh`
    (SetRollbackScript; empty keeps the repo's, for local dev).
  - Prometheus scraped job `ivali-api` at :8080/metrics, which does not
    exist (404 → a permanently down target). Removed; no alert used it.
- Check `api-on-prague` (prague as deployed, no extendModules): enabled,
  loopback, no firewall port, Serve without Funnel targeting loopback,
  packaged rollback script, no ivali-api scrape, unit confined by
  ivali-api, api_* secrets; at build: the profile rules present and
  `apparmor_parser --skip-kernel-load` accepts it (a broken copy is
  rejected, exit 1). RED on main (4 failures), GREEN here. Go:
  TestRollbackRunsTheConfiguredScript (RED: no SetRollbackScript).
- Not verifiable before deploy: the new profile in the kernel (loading
  needs root). If the API still cannot start, the health gate rolls the
  deploy back (safe, noisy). After deploy: `systemctl status
  operations-web-ui tailscale-serve-web-ui`, `journalctl -k | grep
  'apparmor="DENIED".*ivali-api'`, `curl -s
  https://prague.codlet-trench.ts.net/api/v1/health` from a tailnet device.
- Operator prerequisites (1 verified 2026-12-24 under #126):
  1. `api_token` in secrets/web-ui.yaml must be ≥ 32 characters (the API
     refuses shorter); I cannot read it. Length only:
     `sops -d --extract '["api_token"]' secrets/web-ui.yaml | tr -d '\n' | wc -c`.
  2. HTTPS certificates enabled for the tailnet (admin console → DNS):
     `tailscale status --json` shows no CertDomains, and `tailscale serve
     --https=443` needs them. Without it the Serve unit fails (system
     degraded = warn, not a rollback) and the API stays loopback-only.
- Finding 13 (fixed in #135): the API's repo-derived data (health
  `git_commit`, drift) comes from REPO_DIR = the operator's working copy,
  not the deployed GitOps checkout; drift's `git fetch` there fails under
  ProtectHome=read-only. Pointing it at /var/lib/gitops instead would let
  the API write the reconciler's private checkout (fetch). Needs a
  read-only design (e.g. the deployed commit from last-deploy.json).

## API MR 4 (issue #123, !136, merged 2026-12-24): operator identity + roles

- Every caller is a named operator with its own bearer token and a role
  (internal/api/auth.go): `viewer` reads state, jobs and events;
  `operator` also restarts allowlisted units and reads the audit log;
  `admin` also deploys and rolls back. The minimum role is the `Role`
  column of `v1Routes` (the single policy source); `requireAuth`
  authenticates and attaches the caller, `requireRole` authorizes: below
  the minimum → 403 `forbidden`, audited ("forbidden: <name> (<role>)
  needs <role>"), nothing started. Tokens compared in constant time
  against every entry.
- The operator's name is the actor of jobs, audit submissions,
  DeployOpts/RollbackOpts and `job.updated` events (metadata `actor`), no
  longer the constant "api". `GET /api/v1/me` → `{name, role}`.
- Start refuses an invalid set (validateOperators): none configured
  (unless --insecure), names not `^[a-z][a-z0-9_-]{0,31}$`, tokens under
  32 characters, a token shared by two entries, one name with two roles.
  Rotation = two entries, same name and role. Errors never quote a token.
- `ivali api` reads `IVALI_API_OPERATORS_FILE` (JSON `[{name, role,
  token_file}]`, strict); the single shared IVALI_API_TOKEN /
  IVALI_API_TOKEN_FILE / /run/secrets/api_token path and the server's
  secondary token are gone (the API was never enabled on prague and has no
  clients yet, so no compatibility path).
- Nix: `ivali.services.webUI.operators.<name> = { role; tokenSecret; }`;
  `ivali` (admin, `api_token`, the existing secret) is always present via
  mkDefault, so enabling needs no new secret. Each tokenSecret becomes a
  0400 ivali-owned SOPS secret from secrets/web-ui.yaml; the manifest
  (store, no secrets) lists paths only. Assertions: ≥1 operator, names,
  no token named api_hmac_secret.
- Unchanged by decision: the HMAC signing secret stays shared. Identity
  comes from the token; the signature binds the request. Whether to key
  signatures per operator (a browser GUI would otherwise need the shared
  secret) is a design question for the GUI MR.
- openapi.yaml: `x-ivali-role` on every operation, 403 on operator/admin
  routes, /me, Identity schema; `TestRoles_OpenAPIDocumentsThePolicy`
  checks both against the route table. Validated with
  openapi-spec-validator.
- Tests: v1_roles_test.go (policy table, every route × every role,
  forbidden audited with no job, actor propagation incl. events, /me,
  validateOperators, Start refusal, ParseRole, OpenAPI); commands
  TestLoadOperators; 12 existing auth tests moved from `apiToken` to
  operators with assertions kept (secondary token → rotation entry; deploy
  actor now the operator, not "api"); flake check `api-operators`.
- Live (branch binary, 127.0.0.1:18080, throwaway tokens and manifest):
  /me for admin/viewer/operator; viewer GET /audit → 403 `forbidden`;
  operator /audit 200; unknown token 401; a short token →
  startup refused without quoting it. Signed forbidden POSTs were not sent
  live (blocked by the permission system: that process could really
  deploy); covered by unit tests.
- Lesson from !135: run CI's exact gosec command locally (golangci-lint
  does not enable G115/G703). Done here: clean.

## API MR 3 (issue #122, !135, merged 2026-12-24)

- `events.Bus` (existing, extended rather than duplicated): Emit assigns
  the id and appends to history in one critical section — history used to
  be appendable out of id order under concurrent emits (reproduced 3/3);
  `Since(seq)` returns the missed events and whether the gap is complete;
  `LastSeq()`; `Event.Seq`.
- `jobs`: `OnChange` hook after each persisted transition (outside locks);
  `IDFromContext`; `ValidID`.
- `GET /api/v1/events` (v1_events.go): text/event-stream; `job.updated`,
  `job.log` (deploy: the reconciler's journal, `journalctl --follow`),
  `reset` when the gap fell out of history; Last-Event-ID resume (header or
  ?last_event_id); ?job= filter; `: ping` heartbeat (15 s); the server's
  WriteTimeout lifted for the stream only; subscriber removed on
  disconnect. Subscribers only signal; order and completeness come from
  history, so a slow client never blocks emitters (no re-entrancy deadlock
  for existing subscribers that emit from Handle).
- Tests: events (4 new, incl. a concurrent signal+Since gap-free test),
  jobs (2), API SSE (9) over a real HTTP server; 3 runs with -race.
  OpenAPI validated. Live: stream headers, retry, a real heartbeat after
  15 s, 400/401 cases; the journal follower's exact command reads the
  reconciler journal as ivali.
- Finding 10 verified at runtime: at 15:45 the reconciler reset origin to
  SSH; no token left in /var/lib/gitops/.git/config.

## API MR 2 (issue #121, !134, merged 2026-12-24)

- `internal/jobs`: durable job records (JSON per job, atomic, 0600 in a
  0700 dir); queued → running → succeeded/failed; on start, queued/running
  jobs become `interrupted` (outcome unknown), never succeeded; one job at
  a time (ErrBusy); timeout and panic → failed; IDs validated (no path
  traversal).
- API v1: POST /api/v1/deployments, /rollbacks ({"generation"}),
  /services/{unit}/restart → 202 + Location; GET /api/v1/jobs[/{id}]. Strict
  bodies (unknown fields → 400), signature v2, 409 `conflict`, 503
  `unavailable`, audit entry per submission. Wildcard-aware 404/405. Legacy
  /api/* and its handlers/tests removed; JSON 404 for every unknown path;
  one error format.
- No sudo anywhere in the API path. Deploy = blocking `systemctl start
  gitops-reconciler` (the job follows the reconcile run; fails if it
  fails); Restart = `systemctl restart`; both authorized by a narrow polkit
  rule (services/web-ui, between `ivali-api` markers). Rollback keeps the
  gitops-activate boundary (`-/var/lib/gitops-activate` in ReadWritePaths).
  `ivali.services.webUI.restartableUnits` is the single source for the API
  (IVALI_API_RESTARTABLE_UNITS) and the rule; sshd/tailscaled/NetworkManager
  left out (restarting them over Tailscale can cut off the operator).
- Tests: internal/jobs (9), internal/api v1 jobs (11), operations Deploy/
  Restart (4 new/changed), commands parseUnitList; check `api-polkit` runs
  the generated rule in node (10 cases incl. near misses). OpenAPI validated
  with openapi-spec-validator. Live (read-only/rejected requests only):
  jobs list, 404/405, legacy 404, unsigned POST 401 with no job created.
  A live signed deploy was blocked by the permission system — correctly:
  my script's busy-check POST could have started a real rollback.
- 21 legacy handler tests removed with the handlers (v1 tests cover them);
  32 security/middleware tests kept with every assertion, paths moved to v1.

## Finding 12 — fixed (issue #124, !137, merged 2026-12-24)

Was: `security/hardening.nix` returned `YES` for every polkit action to
wheel (no password; e.g. any process running as ivali could start
transient units as root over D-Bus) and `AUTH_ADMIN` for everyone else,
first in the file, so no later rule ever ran (the NetworkManager group
rules and the API's narrow rule were shadowed). Operator decision
2026-12-24: tighten.

Now: wheel is not special-cased; each action's own defaults decide
(allowed for the active local session where the action permits it, e.g.
reboot, mounting removable media; otherwise an admin password through
hyprpolkitagent, e.g. managing system units, mounting system disks). The
NetworkManager group rule and the API rule are reached. Non-wheel subjects
still get AUTH_ADMIN, from a catch-all that now runs last (mkAfter).
Unchanged: sudo (NOPASSWD nixos-rebuild kept by operator decision); root
callers (systemd authorizes uid 0 itself). Expected visible effect:
`ivali backup` (systemctl start restic-backup) and other interactive
systemctl/udisks actions as ivali ask for the password once.

Check `polkit-rules`: runs the assembled 10-nixos.rules in node (11 cases;
RED on main: 4 wheel cases `yes`, the NetworkManager rule shadowed for its
group; GREEN here). Not yet observed at runtime (needs a deploy): verify
with `pkcheck --action-id org.freedesktop.systemd1.manage-units --process $$`
(should ask, not pass) and that Wi-Fi and power actions in the Caelestia
shell still work without a prompt.

## Token in clone URLs (issue #120, !133, merged 2026-12-24)

- gitlab-runner-reconcile no longer creates /var/lib/gitops by cloning
  `https://oauth2:<token>@gitlab.com/…` (token in plain text in
  .git/config, and quoted by git in error lines that went into the report
  mail). A missing checkout is reported as a failure; the reconciler, which
  owns it, re-clones over SSH.
- It had already happened: /var/lib/gitops `origin` was that HTTPS URL with
  an old token (dead: GitLab answers invalid_token; not the current host
  token). Note: I printed it once with `git remote -v` while diagnosing
  (2026-12-24); dead, so no exposure of a usable credential.
- The reconciler now runs `gitops_ensure_remote` before each fetch: origin
  = GITOPS_REPO (SSH, deploy key), old URL never logged. That scrubs the
  token from .git/config on its next run.
- Tests: 6 cases in `tests/gitlab-runner-reconcile.sh` (RED: dir created,
  clone attempted), `tests/gitops-remote.sh` (5; RED: no function), checks
  `gitlab-runner-reconcile`, `gitops-remote`; existing reconciler tests
  unchanged and passing.

## Activation deadlock (issue #119, !132, merged 2026-12-24)

- 2026-12-24 00:25 UTC, the first `switch` deploy after #105: the
  reconciler requested `gitops-activate switch` and waited for its result;
  `switch-to-configuration` restarted gitops-reconciler (its unit changed in
  that deploy) and waited for the oneshot's run to finish. Deadlock until
  the reconciler's 30-minute activation timeout (00:55 UTC). The operator's
  manual `nixos-rebuild switch` of the same system then failed with "Could
  not acquire lock". Everything except that final wait had already run
  (secrets incl. the new gitlab_token installed).
- Expected resolution without intervention: the reconciler times out
  (one false "Activation failed" mail, no rollback), switch-to-configuration
  completes, the next timer run redeploys the identical system and records
  it.
- Fix: `restartIfChanged = false` on gitops-reconciler (gitops-activate
  already has it). Check `gitops-privilege` asserts it (RED on main, GREEN
  here); the built unit carries X-RestartIfChanged=false.

## Merged 2026-12-24 (deployed by GitOps at 00:25 UTC, see above)

- !127 #114 health false negatives; !128 #115 runner alerts (named cause,
  mail on state change, packaged notify, token off argv); !129 #116 HTML
  alert banner; !131 #118 new gitlab host token (valid until 2027-01-23,
  all scopes; verified with GitLab); !130 #117 gitlab-token-replace.sh and
  gitlab-token-rotate.sh --now (token never on a command line).

## Control-plane API v1 — plan and status

MR 1 merged 2026-12-23 as !126 (#113).

Plan (operator-approved 2026-12-23; decisions: keep legacy /api/* until
MR 2, then remove; GUI embedded with go:embed later):

| MR | Scope |
|---|---|
| 1 (done, !126) | v1 contract: read routes under /api/v1, envelope, X-Request-ID, no error leaks, JSON 404/405, docs/api/openapi.yaml checked against the route table |
| 1b (done, !127) | Fix finding 9 (health false negatives) |
| 2 (done, !134) | Durable jobs: POST /api/v1/deployments and /rollbacks → 202 + job ID; survive restarts (interrupted ≠ succeeded); remove legacy /api/* |
| 3 (done, !135) | GET /api/v1/events (SSE): job progress/logs, heartbeats, Last-Event-ID |
| 4 (done, !136) | Operator identity + roles, enforced server-side |
| 5 (done, !138; start fix #126) | Enable the service on prague behind Tailscale Serve |
| 6 (this branch, #134) | Per-operator request signing (operator decision 2026-12-26) |
| 7 | Embedded GUI (go:embed) |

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

!142–!154 are merged and deployed (generation 40, a581051, health passed).
Verified on prague: foot --check-config passes; sleep.conf and logind
settings (logind applies the lid setting at the next reboot; CanSuspend=no
already); Syncthing identity KET74HL…; LocalSend 53317 only on wlp2s0 and
tailscale0; API up with ivali's own signing key, unsigned POST 401;
desired.json written and `ivali drift` reports desired = deployed. GRUB
theme shows at the next reboot (untested on hardware).

Syncthing: the phone (Q6RUTZA…) connects on home Wi-Fi since #138; it had
not yet sent its folder list (remoteState notSharing) on 2026-12-26 21:00. Then, each its own MR: drift's hardcoded critical-service list
names grafana-server (not on prague), so overall_drift is always true;
deployment-health.sh cannot write /var/lib/deployment-health/
last-results.json (root-owned, the reconciler runs as ivali); an ix-based
AppArmor profile tested under NoNewPrivileges; API MR 7 (embedded GUI).
Local `main` carries a stray old copy of #121 (be3908f, merged as 7282aae):
base new branches on gitlab/main.

## Relevant documents

AGENTS.md, IVALI_FLOW.md, docs/DESKTOP.md, ARCHITECTURE.md,
ARCHITECTURE_PROGRESS.md (§25 and §26), README.md (Desktop Architecture), this
file.
