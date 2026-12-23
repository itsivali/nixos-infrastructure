##############################################################################
#
# Observability NixOS Exporter
#
# Purpose
# -------
# Exposes NixOS-specific metrics (generations, store size, uptime, git
# status of the infrastructure checkout, deployment health) on
# 127.0.0.1:9101 for Prometheus.
#
# Ownership
# ---------
# Willis Ivali <ivali>
#
# Responsibilities
# ----------------
# - nixos-exporter-collect.timer (30 s): scripts/nixos-exporter-collect.sh
#   writes /var/lib/nixos-exporter/metrics.prom; unreadable sources are
#   omitted, never reported as 0
# - nixos-exporter: socat serves that file (scripts/nixos-exporter-serve.sh,
#   503 before the first collection); a scrape costs a cat
# - nixos-exporter-cache.timer (hourly): slow metrics (store size)
#
# History: every scrape used to run nix-env, git and jq under
# CPUQuota=0.25% and MemoryMax=16M; scrapes piled up and the exporter
# stopped answering, and hidden sources were reported as 0 (issue #112).
#
##############################################################################

{ config, lib, pkgs, ... }:

let
  cfg = config.ivali.observability.exporters;

  # Slow-changing metrics, refreshed hourly (scripts/nixos-exporter-cache.sh).
  # It used to `du` the whole store under CPUQuota=10% (4–10 min per run) and
  # its Persistent timer held boot until 11 min (issue #111).
  cacheUpdateScript = pkgs.writeShellApplication {
    name = "nixos-exporter-cache";
    runtimeInputs = [ config.nix.package pkgs.jq pkgs.coreutils ];
    text = builtins.readFile ../scripts/nixos-exporter-cache.sh;
  };

  # Main exporter runs every 5 minutes (lightweight operations only)
  collectScript = pkgs.writeShellApplication {
    name = "nixos-exporter-collect";
    runtimeInputs = with pkgs; [ coreutils findutils gnused gawk git jq ];
    text = builtins.readFile ../scripts/nixos-exporter-collect.sh;
  };

  serveScript = pkgs.writeShellApplication {
    name = "nixos-exporter-serve";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ../scripts/nixos-exporter-serve.sh;
  };

  metricsFile = "/var/lib/nixos-exporter/metrics.prom";

in
{
  options.ivali.observability.exporters = {
    enable = lib.mkEnableOption "NixOS Prometheus exporter";

    port = lib.mkOption {
      type = lib.types.port;
      default = 9101;
      description = "Port for the NixOS exporter";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.nixos-exporter = {
      description = "NixOS Prometheus Exporter";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];
      environment.EXPORTER_METRICS_FILE = metricsFile;

      serviceConfig = {
        Type = "simple";
        # Serves the collected file only; max-children bounds the forks.
        ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:${toString cfg.port},fork,reuseaddr,bind=127.0.0.1,max-children=8 EXEC:${serveScript}/bin/nixos-exporter-serve";
        Restart = "always";
        RestartSec = 5;
        MemoryMax = "32M";
        CPUQuota = "5%";
        CPUWeight = 15;

        # Hardening
        DynamicUser = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
      };
    };

    # Collector: root, so it can read the health results (0600) and the
    # profile links; the checkout is mounted read-only.
    systemd.services.nixos-exporter-collect = {
      description = "Collect NixOS exporter metrics";
      environment.EXPORTER_METRICS_FILE = metricsFile;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${collectScript}/bin/nixos-exporter-collect";
        StateDirectory = "nixos-exporter";
        StateDirectoryMode = "0755";
        CPUQuota = "10%";
        MemoryMax = "64M";
        Nice = 10;
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateNetwork = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
      };
    };

    systemd.timers.nixos-exporter-collect = {
      description = "Collect NixOS exporter metrics every 30 seconds";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "30s";
        OnUnitActiveSec = "30s";
        AccuracySec = "5s";
      };
    };

    systemd.services.nixos-exporter-cache = {
      description = "NixOS Prometheus Exporter Cache Update";
      after = [ "network.target" ];
      # The lock this system was built from (a store copy, not the GitOps
      # checkout, which belongs to the reconciler).
      environment.NIXOS_FLAKE_LOCK = "${../flake.lock}";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${cacheUpdateScript}/bin/nixos-exporter-cache";
        CacheDirectory = "nixos-exporter";
        CPUQuota = "10%";
        CPUWeight = 30;
      };
    };

    systemd.timers.nixos-exporter-cache = {
      description = "Update the NixOS exporter cache hourly";
      wantedBy = [ "timers.target" ];
      # No boot catch-up (Persistent): a cache refresh need not run in the
      # boot transaction. First run 10 min after boot, then hourly.
      timerConfig = {
        OnBootSec = "10min";
        OnCalendar = "hourly";
        Persistent = false;
        RandomizedDelaySec = "5min";
      };
    };

    # Metrics endpoint (127.0.0.1:${toString cfg.port}) is loopback-only.
    # Prometheus scrapes locally, so no external firewall rule is needed.

    # Scrape target registration is centralized in observability/prometheus.nix
    # (single authoritative owner). Do not register a scrape config here.
  };
}
