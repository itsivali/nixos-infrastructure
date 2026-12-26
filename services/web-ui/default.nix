##############################################################################
#
# Operations Web UI
#
# Purpose
# -------
# Internal operations API server for NixOS infrastructure management.
# Provides REST API endpoints for health, deployments, services, drift
# detection, and audit logging. Designed to be accessed via Tailscale Serve.
#
# Ownership
# ---------
# services/web-ui
#
# Responsibilities
# ----------------
# - Run the operations API server (ivali api)
# - Expose via Tailscale Serve (optional)
# - Provide health check endpoint for monitoring
# - Manage systemd service lifecycle
#
# Usage
# -----
# ivali.services.webUI = {
#   enable = true;
#   port = 8080;
#   tailscaleServe = true;
# };
#
##############################################################################

{ config, lib, pkgs, ... }:

{
  options.ivali.services.webUI = {
    enable = lib.mkEnableOption "Operations Web UI API server";

    port = lib.mkOption {
      type = lib.types.int;
      default = 8080;
      description = ''
        Port for the operations API server.
        This is the local port the server listens on.
      '';
    };

    address = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Address to bind the operations API server.
        Use 127.0.0.1 for local-only access (recommended with Tailscale Serve).
        Use 0.0.0.0 to listen on all interfaces (only if firewall is configured).
      '';
    };

    repoPath = lib.mkOption {
      type = lib.types.str;
      default = "/home/ivali/nixos-infrastructure";
      description = ''
        Path to the NixOS infrastructure repository.
        Used by the API server for Git operations and deployment.
      '';
    };

    tailscaleServe = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to expose via Tailscale Serve.
        When enabled, the API is accessible at:
        https://{hostname}.{tailnet}/
      '';
    };

    restartableUnits = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[a-zA-Z0-9_.@-]+\\.(service|timer)");
      default = [
        "nginx.service"
        "prometheus.service"
        "grafana-server.service"
        "loki.service"
        "alertmanager.service"
        "deployment-health.timer"
        "gitops-reconciler.timer"
        "restic-backup.timer"
      ];
      description = ''
        Units POST /api/v1/services/{unit}/restart may restart: the single
        source for both the API (IVALI_API_RESTARTABLE_UNITS) and the polkit
        rule. sshd, tailscaled and NetworkManager are left out on purpose:
        restarting them through an API reached over Tailscale can cut off
        the operator's own access.
      '';
    };

    operators = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          role = lib.mkOption {
            type = lib.types.enum [ "viewer" "operator" "admin" ];
            description = ''
              viewer reads state, jobs and events; operator also restarts
              restartableUnits and reads the audit log; admin also deploys
              and rolls back.
            '';
          };
          tokenSecret = lib.mkOption {
            type = lib.types.strMatching "api_[a-z0-9_]+";
            description = ''
              Key in secrets/web-ui.yaml holding this operator's bearer token
              (at least 32 characters, not shared with another operator).
              Named api_*: the ivali-api AppArmor profile reads only those.
            '';
          };
          signingKeySecret = lib.mkOption {
            type = lib.types.nullOr (lib.types.strMatching "api_[a-z0-9_]+");
            default = null;
            description = ''
              Key in secrets/web-ui.yaml holding this operator's signing key
              (issue #134): its mutations are signed with it and verified
              against it; it is never sent. Required for the operator and
              admin roles; at least 32 characters, equal to no token and not
              shared with another operator.
            '';
          };
        };
      });
      default = { };
      description = ''
        The API's callers (issue #123), by name (^[a-z][a-z0-9_-]{0,31}$).
        `ivali` (admin, token secret api_token) is always present; its role
        and secret can be overridden, and operators added beside it.
        The operator's name is the actor of the jobs, audit entries and
        deployment records it causes. The API refuses to start with an
        invalid set (short or shared tokens).
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to open the API port in the firewall.
        Only enable this if you need direct access without Tailscale.
      '';
    };
  };

  config =
    let
      cfg = config.ivali.services.webUI;
      tokenSecrets = lib.unique (lib.mapAttrsToList (_: o: o.tokenSecret) cfg.operators);
      signingSecrets = lib.unique (lib.filter (x: x != null) (lib.mapAttrsToList (_: o: o.signingKeySecret) cfg.operators));
      # Names, roles and token paths only; the tokens stay in SOPS.
      operatorManifest = pkgs.writeText "ivali-api-operators.json" (builtins.toJSON
        (lib.mapAttrsToList
          (name: o: {
            inherit name;
            inherit (o) role;
            token_file = config.sops.secrets.${o.tokenSecret}.path;
          } // lib.optionalAttrs (o.signingKeySecret != null) {
            signing_key_file = config.sops.secrets.${o.signingKeySecret}.path;
          })
          cfg.operators));
    in
    lib.mkIf cfg.enable {
      # The API (User=ivali, NoNewPrivileges) cannot use sudo (issue #121).
      # Polkit lets it start exactly the GitOps reconciler and restart only
      # cfg.restartableUnits, over D-Bus. Rollback goes through the
      # gitops-activate request boundary instead (ReadWritePaths below).
      # The markers let the `api-polkit` check test this rule on its own.
      security.polkit.extraConfig = ''
        // ivali-api:begin
        polkit.addRule(function(action, subject) {
          if (action.id != "org.freedesktop.systemd1.manage-units" || subject.user != "ivali") {
            return polkit.Result.NOT_HANDLED;
          }
          var unit = action.lookup("unit"), verb = action.lookup("verb");
          if (unit == "gitops-reconciler.service" && verb == "start") {
            return polkit.Result.YES;
          }
          var restartable = ${builtins.toJSON cfg.restartableUnits};
          if (verb == "restart" && restartable.indexOf(unit) >= 0) {
            return polkit.Result.YES;
          }
          return polkit.Result.NOT_HANDLED;
        });
        // ivali-api:end
      '';

      # Validate configuration
      assertions = [
        {
          assertion = cfg.operators != { };
          message = "ivali.services.webUI.operators: at least one operator is required";
        }
        {
          assertion = lib.all (n: builtins.match "[a-z][a-z0-9_-]{0,31}" n != null) (lib.attrNames cfg.operators);
          message = "ivali.services.webUI.operators: names must match ^[a-z][a-z0-9_-]{0,31}$";
        }
        {
          assertion = lib.all (o: o.role == "viewer" || o.signingKeySecret != null) (lib.attrValues cfg.operators);
          message = "ivali.services.webUI.operators: operators and admins need a signingKeySecret (issue #134)";
        }
        {
          assertion = lib.all (k: !(builtins.elem k tokenSecrets)) signingSecrets;
          message = "ivali.services.webUI.operators: a signing key secret cannot also be a token secret";
        }
        {
          assertion = builtins.length signingSecrets
            == builtins.length (lib.filter (o: o.signingKeySecret != null) (lib.attrValues cfg.operators));
          message = "ivali.services.webUI.operators: each operator needs its own signingKeySecret";
        }
        {
          assertion = cfg.port > 0 && cfg.port < 65536;
          message = "Port must be between 1 and 65535";
        }
        {
          assertion = cfg.tailscaleServe -> (config.services.tailscale.enable or false);
          message = "Tailscale Serve requires Tailscale to be enabled";
        }
      ];

      # The primary user is always an operator (merged with any others).
      # Its signing key is the former shared HMAC secret (issue #134).
      ivali.services.webUI.operators.ivali = lib.mapAttrs (_: lib.mkDefault) {
        role = "admin";
        tokenSecret = "api_token";
        signingKeySecret = "api_hmac_secret";
      };

      # Each operator's bearer token and signing key.
      sops.secrets = lib.genAttrs (tokenSecrets ++ signingSecrets) (_: {
        sopsFile = ../../secrets/web-ui.yaml;
        owner = "ivali";
        mode = "0400";
      });

      systemd.services.operations-web-ui = {
        description = "Operations Web UI API Server";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];

        path = with pkgs; [
          bash
          coreutils
          git
          nix
          nixos-rebuild
          systemd
          curl
          procps
        ];

        environment = {
          HOST_NAME = config.networking.hostName;
          REPO_DIR = cfg.repoPath;
          API_ADDR = "${cfg.address}:${toString cfg.port}";
          IVALI_API_OPERATORS_FILE = "${operatorManifest}";
        };

        preStart = ''
          # Validate required tools exist
          for cmd in git nix nixos-rebuild systemctl; do
            if ! command -v "$cmd" >/dev/null 2>&1; then
              echo "[operations-web-ui] WARNING: Required command '$cmd' not found in PATH"
            fi
          done

          # Validate repository path exists
          if [ ! -d "${cfg.repoPath}" ]; then
            echo "[operations-web-ui] ERROR: Repository path does not exist: ${cfg.repoPath}"
            exit 1
          fi

          echo "[operations-web-ui] Starting operations API on ${cfg.address}:${toString cfg.port}"
          echo "[operations-web-ui] Repository: ${cfg.repoPath}"
          echo "[operations-web-ui] Tailscale Serve: ${if cfg.tailscaleServe then "enabled" else "disabled"}"
        '';

        environment = {
          IVALI_API_JOBS_DIR = "/var/lib/ivali-api/jobs";
          IVALI_API_RESTARTABLE_UNITS = lib.concatStringsSep "," cfg.restartableUnits;
          # The packaged rollback.sh (with its lib/), never the working
          # copy's (issue #125).
          IVALI_API_ROLLBACK_SCRIPT = "${../../scripts}/rollback.sh";
        };

        serviceConfig = {
          Type = "simple";
          User = "ivali";
          ExecStart = "${pkgs.bash}/bin/sh -c '${pkgs.coreutils}/bin/env PATH=/run/current-system/sw/bin ivali api --addr ${cfg.address}:${toString cfg.port}'";
          Restart = "on-failure";
          RestartSec = "5s";

          # Graceful shutdown
          TimeoutStopSec = "30s";
          KillMode = "control-group";
          KillSignal = "SIGTERM";

          # Logging
          SyslogIdentifier = "operations-web-ui";
          StandardOutput = "journal";
          StandardError = "journal";

          # Hardening
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = "read-only";
          # Entries without "-" must exist at start, or systemd fails the
          # unit at NAMESPACE before it runs (issue #126; the api-on-prague
          # check enforces it). /var/lib/deployment (and its audit/) is a
          # StateDirectory below; the others belong to units that may not
          # run on this host.
          ReadWritePaths = [
            "/var/lib/deployment"
            "-/var/lib/observability"
            "/run/deploy.lock"
            "/tmp"
            # Rollback writes its activation request here (gitops-activate).
            "-/var/lib/gitops-activate"
          ] ++ lib.optionals cfg.tailscaleServe [
            "-/var/lib/tailscale-metrics"
          ];

          # ivali-api: durable job records (issue #121).
          StateDirectory = [ "deployment" "ivali-api" ];

          # Restrict system calls
          SystemCallFilter = [ "@system-service" "~@privileged" "~@resources" ];
          SystemCallArchitectures = "native";

          # Restrict socket address families to inet (TCP/UDP) and unix (systemd/D-Bus)
          RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];

          # No AppArmor profile (issue #127, operator decision 2026-12-24): under

          # NoNewPrivileges AppArmor refuses every exec transition, and the

          # ivali-api profile ran each tool it needs (systemctl, journalctl, git,

          # nix, rollback.sh) through `ux`, so the unit could not exec anything

          # ("Operation not permitted"). NoNewPrivileges and the sandbox above

          # stay; the profile's one protection beyond them is kept here. A working

          # (ix-based) profile is follow-up work, tested under NoNewPrivileges.

          InaccessiblePaths = [ "-/home/ivali/.ssh" "-/home/ivali/.gnupg" ];
        };

        # Health check for systemd
        unitConfig = {
          StartLimitIntervalSec = "5min";
          StartLimitBurst = 5;
        };
      };

      # Configure Tailscale Serve for the Web UI
      ivali.tailscale.serve = lib.mkIf cfg.tailscaleServe {
        enable = true;
        services = {
          "web-ui" = {
            path = "/";
            target = "http://127.0.0.1:${toString cfg.port}";
            port = 443;
            healthCheck = "/api/v1/health";
            after = [ "operations-web-ui.service" ];
          };
        };
      };

      # Open firewall port if requested
      networking.firewall = lib.mkIf (cfg.openFirewall && !cfg.tailscaleServe) {
        allowedTCPPorts = [ cfg.port ];
      };
    };
}
