##############################################################################
#
# Automation GitOps Reconciler
#
# Purpose
# -------
# Defines the GitOps reconciliation service and timer that pulls configuration
# changes from GitLab and applies them via nixos-rebuild switch.
#
# Ownership
# ---------
# Willis Ivali <ivali>
#
# Responsibilities
# ----------------
# - Configure the gitops-reconciler systemd service with git, nix, and SSH paths
# - Set up a periodic timer for automated reconciliation (default: every 15 min)
# - Pass GitOps context (repo, branch, host) as environment variables to the reconciler
# - Provide hardened service settings (NoNewPrivileges, PrivateTmp, LockPersonality)
#
##############################################################################

{ config, lib, pkgs, ... }:

let
  cfg = config.fleet.gitopsReconciler;
  gitops = config.fleet.gitops;

  reconcileScript =
    if builtins.pathExists ../scripts/gitops-reconcile.sh then
      ../scripts/gitops-reconcile.sh
    else
      throw ''
        Missing script:

          scripts/gitops-reconcile.sh
      '';

  # The privileged half: validates an activation request and runs
  # switch-to-configuration as root (scripts/gitops-activate.sh).
  activateScript = ../scripts/gitops-activate.sh;
  # Outside the git checkout (/var/lib/gitops): a result.json inside it is
  # an untracked file, and the dirty-tree guard then skipped every run.
  activateDir = "/var/lib/gitops-activate";
in
{
  ##########################################################################
  ## OPTIONS
  ##########################################################################

  options.fleet.gitopsReconciler = {

    enable = lib.mkEnableOption "Fleet GitOps reconciler";

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "*:0/15";
      description = "systemd OnCalendar schedule";
    };

    randomizedDelay = lib.mkOption {
      type = lib.types.str;
      default = "45s";
    };

    accuracy = lib.mkOption {
      type = lib.types.str;
      default = "1min";
    };

  };

  ##########################################################################
  ## CONFIG
  ##########################################################################

  config = lib.mkIf cfg.enable {

    ########################################################################
    ## SERVICE
    ########################################################################

    # Pre-create the deploy lock owned by ivali: the reconciler runs as the
    # operator user (ivali) but /run is root-owned, so without this the lock
    # acquisition ("exec 9> /run/deploy.lock") fails on every run.
    systemd.tmpfiles.rules = [
      "f /run/deploy.lock 0660 ivali users -"
      # Request/result exchange between the reconciler (writes requests)
      # and gitops-activate (root; writes results).
      "d ${activateDir} 0755 ivali users -"
      # The exchange used to live inside the checkout; remove the stale copy
      # so the reconciler's dirty-tree guard stops skipping (issue #102).
      "R /var/lib/gitops/activate - - - -"
    ];

    systemd.services.gitops-reconciler = {
      description = "Fleet GitOps Reconciliation Loop";

      # Never restarted by an activation: the activation it requested
      # (gitops-activate → switch-to-configuration) would otherwise wait for
      # this run to finish while this run waits for the activation — a
      # deadlock until the 30-minute timeout (issue #119). It is a timer-
      # driven oneshot; the next tick uses the new unit.
      restartIfChanged = false;

      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      path = with pkgs; [
        bash
        coreutils
        curl
        git
        nix
        jq
        gnugrep
        gnused
        gawk
        systemd
        findutils
        diffutils # gitops_activation_mode compares wayland sessions (#105)
        util-linux # flock (deploy lock)
        inetutils # hostname (notify.sh)
        msmtp # sendmail (notify.sh email)
        openssh # ssh transport for git fetch/pull over git@gitlab.com
        python3 # update-go-hashes.sh discovers buildGoModule packages via python
        tailscale # health gate (deployment-health.sh) resolves tailscale IP
        dnsutils # health gate (deployment-health.sh) resolves gitlab.com via dig
      ];

      ######################################################################
      ## GitOps context (SINGLE SOURCE OF TRUTH)
      ######################################################################

      environment = {
        HOST_NAME = config.networking.hostName;

        GITOPS_REPO = gitops.repo;
        GITOPS_BRANCH = gitops.branch;

        GITOPS_MAX_RETRIES = builtins.toString cfg.maxRetries;
        GITOPS_RETRY_DELAY = builtins.toString cfg.retryDelay;
        GITOPS_USE_IVALI_DOCTOR = if cfg.useIvaliDoctor then "true" else "false";

        # #6 Canary gate: when "1", gitops-reconcile.sh boots a NixOS VM
        # and runs a smoke test before activating the new generation.
        GITOPS_CANARY = if cfg.canary then "1" else "0";
        # Optional: pick a lighter check (all checks are VM-based).
        # CANARY_CHECK = "automation-smoke";

        # Seconds to wait after activation for services to settle.
        GITOPS_GRACE_PERIOD = builtins.toString cfg.gracePeriod;

        # Where activation requests go (scripts/lib/gitops-activation.sh).
        GITOPS_ACTIVATE_DIR = activateDir;

        # The reconciler runs as the operator user (ivali), who owns the
        # passphrase-less deploy key, so OpenSSH accepts it for git
        # fetch/pull over git@gitlab.com. The nixos-rebuild switch step
        # escalates to root via `sudo` (NOPASSWD for ivali). For stricter
        # isolation you could instead provision a dedicated root-owned GitLab
        # deploy key.
        GIT_SSH_COMMAND = "ssh -i /home/ivali/.ssh/id_ed25519 -o UserKnownHostsFile=/home/ivali/.ssh/known_hosts -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes";
      };

      serviceConfig = {
        # Wait for the network after resume from suspend; skip the run
        # if the host stays offline (networking/wait-online.nix, #109).
        ExecCondition = "${config.fleet.network.waitOnline}/bin/wait-online";
        Type = "oneshot";
        User = "ivali";
        # Group omitted: systemd uses ivali's primary group (no dedicated
        # 'ivali' group is declared; referencing it breaks the spawn step).

        ExecStart = reconcileScript;

        # A full reconcile validates the flake (which builds all 7 VM
        # smoke-test derivations), builds the toplevel, runs nixos-rebuild
        # switch and a health gate. On this host (AMD A6 / 14 GB) a cold
        # desktop switch routinely exceeds 10 minutes, so 180s killed every
        # real deploy mid-validation (systemd "start operation timed out").
        # 1800s (30 min) was STILL too short: on 2026-10-17 a cold 203-
        # derivation build (large nixpkgs bump) was SIGTERM'd at exactly
        # 30 min, and because the pull had already advanced the checkout the
        # loop then no-op'd forever (see scripts/gitops-reconcile.sh
        # gitops_deploy_needed). 14400s (4 h) covers the slowest cold build;
        # the retry-safe decision makes a genuine timeout recoverable.
        TimeoutStartSec = "14400s";

        StandardOutput = "journal";
        StandardError = "journal";

        SyslogIdentifier = "gitops-reconciler";

        # Establish ownership of /var/lib/gitops — the single source of
        # truth for the local git worktree. CI and recovery are read-only
        # consumers through documented interfaces (EXC-003, EXC-004).
        # Also own /var/lib/deployment so the unprivileged reconciler can
        # write last-deploy.json (the deploy-state marker the retry-safe
        # decision in gitops-reconcile.sh relies on, and which the Go ivali
        # status/drift commands read). Without this, write_deploy_state()
        # silently no-ops (mkdir under root-owned /var/lib fails) and the
        # running system is never recorded as deployed.
        StateDirectory = [
          "gitops"
          "deployment"
        ];

        # Run unconfined: the reconciler is a root service that drives
        # nixos-rebuild/git and must load shared libs (bash -> libreadline).
        # AppArmor's exec-mmap mediation for shared libraries is unreliable in
        # this environment and broke the reconciler (bash exited 127 on every
        # run), so the GitOps deploy loop was dead. The bot stays confined
        # (it is built as a static pure-Go binary, so it needs no libs).
        AppArmorProfile = "unconfined";

        ####################################################################
        ## HARDENING
        ## A GitOps deploy loop drives `nixos-rebuild switch`, so it must
        ## write to /nix/store, /boot and /etc and spawn nix build sandboxes
        ## (bwrap/user namespaces). The strict filesystem/namespace sandboxing
        ## is therefore disabled; the service stays root but runs unconfined
        ## for AppArmor (shared-lib loading) and keeps a minimal safe subset.
        ####################################################################

        NoNewPrivileges = true;
        PrivateTmp = true;
        LockPersonality = true;
        UMask = "0077";

        # NOTE: hardening intentionally minimal — this unit builds full
        # systems (nix daemon access, the checkout under /var/lib/gitops).
        # Verified end-to-end: the loop reaches the local checkout and emits
        # Telegram + Outlook notifications on every successful deploy.

        # A failed deploy fails this unit, so it shows in `systemctl
        # --failed`. It used to be masked (SuccessExitStatus=1) on the
        # assumption that the state file and email made failures visible;
        # on prague neither did (no last-deploy.json, msmtp unconfigured),
        # so every failed run looked successful. Activation now runs in
        # gitops-activate, so this unit is never mid-switch when it fails.
      };
    };

    ########################################################################
    ## ACTIVATION (root, started by the request file)
    ########################################################################
    # The reconciler is unprivileged and cannot sudo (NoNewPrivileges); it
    # writes ${activateDir}/request.json and this root unit validates it
    # (only a prague system closure, switch|boot|rollback, full commit SHA)
    # and activates it, then writes result.json for the reconciler.

    systemd.paths.gitops-activate = {
      description = "GitOps activation request watcher";
      wantedBy = [ "paths.target" ];
      pathConfig = {
        PathExists = "${activateDir}/request.json";
        Unit = "gitops-activate.service";
      };
    };

    systemd.services.gitops-activate = {
      description = "GitOps activation (privileged switch-to-configuration)";
      path = with pkgs; [ bash coreutils jq nix util-linux inetutils ];
      environment = {
        HOST_NAME = config.networking.hostName;
        GITOPS_ACTIVATE_DIR = activateDir;
      };
      # Activating restarts units; this one must not restart itself mid-run.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        ExecStart = "${pkgs.bash}/bin/bash ${activateScript}";
        StandardOutput = "journal";
        StandardError = "journal";
        SyslogIdentifier = "gitops-activate";
        TimeoutStartSec = "1800s";
      };
    };

    ########################################################################
    ## TIMER (scheduled reconciliation loop)
    ########################################################################

    systemd.timers.gitops-reconciler = {
      description = "Fleet GitOps Reconciliation Timer";

      wantedBy = [ "timers.target" ];

      timerConfig = {
        Unit = "gitops-reconciler.service";

        OnCalendar = cfg.schedule;
        RandomizedDelaySec = cfg.randomizedDelay;
        AccuracySec = cfg.accuracy;

        Persistent = true;
      };
    };

  };
}
