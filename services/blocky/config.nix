##############################################################################
#
# Services Blocky — DNS Proxy & Ad-Blocker
#
# Purpose
# -------
# Privacy-focused DNS proxy with ad/tracker/malware blocking for the
# tailnet. Tailnet clients query port 53 on tailscale0, which nftables
# redirects to Blocky on 5335 (systemd-resolved owns 127.0.0.53:53).
# Prometheus metrics on port 4000.
#
# Ownership
# ---------
# services/blocky
#
# Does NOT Own
# ------------
# - Firewall policy (security/firewall.nix) — only the blocky ports on
#   tailscale0 are opened here (the same tailscale0-only pattern as the other tailnet services).
# - AppArmor profile (security/apparmor.nix) — the blocky profile is
#   defined there and attached here.
# - Prometheus scrape registration (observability/prometheus.nix) — the
#   blocky job is owned by the observability module.
#
# Security model
# --------------
# * Blocky binds all interfaces on 5335 but the firewall only opens
#   it on `tailscale0` — the same pattern used for SSH and RDP. The
#   service stays unreachable from the public internet.
# * Runs with the nixpkgs hardened service config (DynamicUser,
#   ProtectSystem=strict, NoNewPrivileges, SystemCallFilter) plus an
#   AppArmor profile.
#
# Usage
# -----
#   ivali.services.blocky = {
#     enable = true;
#     upstreams = [ "1.1.1.1" "9.9.9.9" ];
#   };
#
##############################################################################

{ config, lib, ... }:

let
  cfg = config.ivali.services.blocky;
in
{
  options.ivali.services.blocky = {
    enable = lib.mkEnableOption "Blocky DNS proxy and ad-blocker";

    port = lib.mkOption {
      type = lib.types.port;
      default = 53;
      description = ''
        DNS port tailnet clients query (on tailscale0). nftables redirects it
        to `listenPort`.
      '';
    };

    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 5335;
      description = ''
        Port Blocky actually binds. Not 53: systemd-resolved owns
        127.0.0.53:53 and 127.0.0.54:53, so binding :53 fails. Not 5353:
        that is mDNS (Avahi).
      '';
    };

    metricsPort = lib.mkOption {
      type = lib.types.port;
      default = 4000;
      description = "HTTP port for Blocky's Prometheus metrics endpoint.";
    };

    upstreams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "1.1.1.1" "9.9.9.9" ];
      example = [ "1.1.1.1" "9.9.9.9" ];
      description = ''
        Upstream DNS resolvers Blocky forwards queries to.
        Supports plain DNS, DoH (https://) and DoT (tcp-tls://).
      '';
    };

    blocklists = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
        "https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/fakenews-gambling-porn/hosts"
      ];
      description = ''
        Blocklist URLs. Each URL is downloaded at Blocky startup and
        cached in memory. See https://filterlists.com for candidates.
      '';
    };

    tailscaleOnly = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Restrict the DNS port to the Tailscale interface. When disabled,
        the port is opened on all interfaces — not recommended.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.blocky = {
      enable = true;
      settings = {
        ports = {
          dns = cfg.listenPort;
          http = cfg.metricsPort;
        };
        log.level = "warn";

        upstreams.groups = {
          default = cfg.upstreams;
        };

        blocking = {
          denylists.ads = cfg.blocklists;
          clientGroupsBlock.default = [ "ads" ];
        };

        prometheus.enable = true;
      };
    };

    # ── Tailnet DNS: tailscale0:port -> listenPort ────────────────────────
    # Redirect happens at prerouting (dstnat), before the input filter, so
    # the firewall below must open listenPort, not port.
    networking.nftables.tables.ivali-blocky = {
      family = "inet";
      content = ''
        chain prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          iifname "tailscale0" udp dport ${toString cfg.port} redirect to :${toString cfg.listenPort}
          iifname "tailscale0" tcp dport ${toString cfg.port} redirect to :${toString cfg.listenPort}
        }
      '';
    };

    # `redirect` needs nft_redir. Load it at boot: security.lockKernelModules
    # disables module loading afterwards, and the ruleset would fail to load.
    boot.kernelModules = [ "nft_redir" ];

    # ── Firewall: DNS on Tailscale only (mirrors ssh/daemon.nix and RDP) ──
    networking.firewall.interfaces.tailscale0.allowedTCPPorts =
      lib.mkIf cfg.tailscaleOnly [ cfg.listenPort ];
    networking.firewall.interfaces.tailscale0.allowedUDPPorts =
      lib.mkIf cfg.tailscaleOnly [ cfg.listenPort ];
    networking.firewall.allowedTCPPorts =
      lib.mkIf (!cfg.tailscaleOnly) [ cfg.listenPort ];
    networking.firewall.allowedUDPPorts =
      lib.mkIf (!cfg.tailscaleOnly) [ cfg.listenPort ];

    # ── AppArmor confinement ──────────────────────────────────────────────
    systemd.services.blocky.serviceConfig.AppArmorProfile =
      lib.mkIf (config.security.apparmor.enable or false) "blocky";
  };
}
