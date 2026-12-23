##############################################################################
#
# Observability NixOS Exporter
#
# Purpose
# -------
# Provides a Prometheus exporter that exposes NixOS-specific metrics
# (generation count, store size, uptime, git status, deployment health)
# via a socat-based HTTP endpoint on port 9101.
#
# Ownership
# ---------
# Willis Ivali <ivali>
#
# Responsibilities
# ----------------
# - Generate and serve NixOS metrics (generations, uptime, git status, etc.)
# - Maintain a cache updated every 15 minutes for heavy metrics (store size)
# - Register as a Prometheus scrape target
# - Expose the exporter port in the firewall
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
  nixosExporterScript = pkgs.writeShellScript "nixos-exporter" ''
        #!/bin/sh
        set -euo pipefail

        CACHE_FILE="/var/cache/nixos-exporter/metrics"
        METRICS_FILE=$(mktemp /tmp/nixos-exporter-XXXXXX)
        trap 'rm -f "$METRICS_FILE"' EXIT

        cat > "$METRICS_FILE" << EOF
    # HELP nixos_generation_current Current NixOS generation number
    # TYPE nixos_generation_current gauge
    nixos_generation_current $(nix-env --list-generations --profile /nix/var/nix/profiles/system 2>/dev/null | tail -1 | awk '{print $1}' || echo 0)

    # HELP nixos_generation_total Total number of NixOS generations
    # TYPE nixos_generation_total gauge
    nixos_generation_total $(nix-env --list-generations --profile /nix/var/nix/profiles/system 2>/dev/null | wc -l || echo 0)

    $(cat "$CACHE_FILE" 2>/dev/null || echo "# cache not ready")

    # HELP nixos_system_uptime_seconds System uptime in seconds
    # TYPE nixos_system_uptime_seconds gauge
    nixos_system_uptime_seconds $(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)

    # HELP nixos_git_dirty Whether the git repo has uncommitted changes (1=yes, 0=no)
    # TYPE nixos_git_dirty gauge
    nixos_git_dirty $(cd /home/ivali/nixos-infrastructure 2>/dev/null && git status --porcelain 2>/dev/null | wc -l | tr -d ' ' || echo 0)

    # HELP nixos_git_behind Number of commits behind remote
    # TYPE nixos_git_behind gauge
    nixos_git_behind $(cd /home/ivali/nixos-infrastructure 2>/dev/null && git rev-list --count HEAD..@{u} 2>/dev/null || echo 0)

    # HELP nixos_deployment_health_last_check_timestamp Timestamp of last successful health check
    # TYPE nixos_deployment_health_last_check_timestamp gauge
    nixos_deployment_health_last_check_timestamp $(stat -c %Y /tmp/deployment-health-last-ok 2>/dev/null || echo 0)

    # HELP nixos_deployment_health_status Last health check status (1=ok, 0=fail)
    # TYPE nixos_deployment_health_status gauge
    nixos_deployment_health_status $([ -f /tmp/deployment-health-last-ok ] && echo 1 || echo 0)

    # HELP nixos_deployment_health_passed Number of passed checks
    # TYPE nixos_deployment_health_passed gauge
    nixos_deployment_health_passed $(${pkgs.jq}/bin/jq '.passed // 0' /var/lib/deployment-health/last-results.json 2>/dev/null || echo 0)

    # HELP nixos_deployment_health_warned Number of warned checks
    # TYPE nixos_deployment_health_warned gauge
    nixos_deployment_health_warned $(${pkgs.jq}/bin/jq '.warned // 0' /var/lib/deployment-health/last-results.json 2>/dev/null || echo 0)

    # HELP nixos_deployment_health_failed Number of failed checks
    # TYPE nixos_deployment_health_failed gauge
    nixos_deployment_health_failed $(${pkgs.jq}/bin/jq '.failed // 0' /var/lib/deployment-health/last-results.json 2>/dev/null || echo 0)

    # HELP nixos_deployment_health_duration_seconds Health check duration
    # TYPE nixos_deployment_health_duration_seconds gauge
    nixos_deployment_health_duration_seconds $(${pkgs.jq}/bin/jq '.duration_seconds // 0' /var/lib/deployment-health/last-results.json 2>/dev/null || echo 0)
    EOF

          echo "HTTP/1.1 200 OK"
          echo "Content-Type: text/plain; version=0.0.4"
          echo ""
          cat "$METRICS_FILE"
  '';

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

      path = with pkgs; [
        bash
        coreutils
        findutils
        gawk
        git
        jq
        nix
        util-linux
      ];

      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:${toString cfg.port},fork,reuseaddr,bind=127.0.0.1 SYSTEM:'${nixosExporterScript}'";
        Restart = "always";
        RestartSec = 5;
        MemoryMax = "16M";
        CPUQuota = "0.25%";
        CPUWeight = 15;

        # Hardening
        CacheDirectory = "nixos-exporter";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadOnlyPaths = [ "/nix/store" "/proc" "/sys" ];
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
