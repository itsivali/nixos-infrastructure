##############################################################################
#
# AppArmor
#
# Purpose
# -------
# AppArmor mandatory access control with custom profiles for
# infrastructure components.
#
# Ownership
# ---------
# security.apparmor
#
# Does NOT Own
# ------------
# - Sudo (security/sudo.nix)
# - System hardening (security/hardening.nix)
# - Fail2Ban (security/fail2ban.nix)
# - Packages (security/packages.nix)
#
# Profiles
# --------
# - ivali-cli: Go CLI binary (defined but NOT auto-attached; see note below)
#
# NOTE: DevOps tools (kubectl, helm, terraform, ansible, etc.) are NOT
# confined because they run interactively and need broad filesystem/network
# access. AppConfining them would break legitimate workflows. If you need
# to confine a CI/CD pipeline, create a dedicated service with its own profile.
#
# NOTE: the gitops-reconciler service runs UNCONFINED (see
# automation/gitops-reconciler.nix) — confining bash broke the deploy loop
# (shared-lib exec-mmap denied), so AppArmor confinement is not applied there.
#
# Enforcement
# -----------
# All profiles are enforced. Privileged subprocesses (nix/git/systemctl) run
# unconfined (ux) because they must write to /nix/store and use SSH keys.
#
# NOTE: ivali-cli is intentionally NOT attached to a path glob. Attaching it to
# /nix/store/**/bin/ivali would confine EVERY `ivali` invocation system-wide
# (shell, cron, doctor) and break legitimate use. It is enforced only when
# a service explicitly sets AppArmorProfile = "ivali-cli".
##############################################################################

{ pkgs
, lib
, config
, ...
}:

let
  cfg = config.ivali.security.apparmor;
  repoPath = config.ivali.ssh.repoPath or "/home/ivali/nixos-infrastructure";
  userName = config.users.users.ivali.name or "ivali";

  # Create profile derivations to avoid builtins.readFile Git tracking issues
  blocky-profile = pkgs.writeText "blocky" ''
    #include <tunables/global>

    # Attached by services/blocky/config.nix when AppArmor is enabled.
    # Blocky runs as a DynamicUser with the nixpkgs hardened unit config;
    # this profile additionally limits filesystem reach. Blocklists and
    # upstream queries go over TLS, which requires the system cert store.
    profile blocky flags=(enforce, attach_disconnected) {
      #include <abstractions/base>
      #include <abstractions/nameservice>
      #include <abstractions/ssl_certs>

      # Nix store: read + mmap. Store binaries exec unconfined.
      # "m" is required so the dynamic loader can mmap shared libraries
      # (libresolv.so.2 etc.) — AppArmor otherwise denies file_mmap with
      # "failed to map segment from shared object" at startup.
      /nix/store/** rm,
      /nix/store/*/bin/** ux,

      # Blocky state/run dirs
      /var/lib/blocky/** rw,
      /run/blocky/** rw,
      /run/systemd/** r,

      # Network: bind DNS port + reach upstreams/blocklists
      network inet stream,
      network inet dgram,
      network inet6 stream,
      network inet6 dgram,

      # Devices and proc (read-only)
      /dev/null rw,
      /dev/urandom r,
      /dev/random r,
      /proc/ r,
      /proc/** r,

      # Deny
      deny /root/** rw,
      deny /home/** rw,
      deny /etc/shadow r,
    }
  '';

  ivali-api-profile = pkgs.writeText "ivali-api" ''
    #include <tunables/global>

    # Attached by services/web-ui/default.nix (operations-web-ui.service) via
    # AppArmorProfile = "ivali-api". Confines the operator API server but
    # allows exec of git/nix/nixos-rebuild/systemctl for repo operations.
    profile ivali-api flags=(enforce) {
      #include <abstractions/base>
      #include <abstractions/nameservice>

      # Nix store: read + mmap-exec. Store binaries exec unconfined.
      /nix/store/** rm,
      /nix/store/*/bin/** ux,
      /run/current-system/sw/bin/** ux,

      # Repository + deployment/observability state (read-write)
      ${repoPath}/** rwk,
      /var/lib/deployment/** rwk,
      /var/lib/observability/** rwk,
      /var/lib/tailscale-metrics/** r,
      /run/deploy.lock rwk,

      # Operator tokens and the HMAC secret (issue #125): sops-nix links
      # /run/secrets/<name> into /run/secrets.d/<generation>/. Only api_*
      # (services/web-ui requires operator token secrets to be named so).
      /run/secrets.d/*/api_* r,

      # Durable job records (StateDirectory ivali-api).
      /var/lib/ivali-api/{,**} rwk,

      # POST /api/v1/rollbacks: the packaged rollback.sh, run unconfined
      # like the other tools it calls (it requests activation from the
      # root gitops-activate service; it activates nothing itself).
      /nix/store/*-scripts/rollback.sh ux,

      # Device access
      /dev/null rw,
      /dev/zero r,
      /dev/urandom r,

      # Proc and sys (read-only)
      /proc/ r,
      /proc/[0-9]*/ r,
      /proc/[0-9]*/** r,
      /proc/cpuinfo r,
      /proc/meminfo r,
      /proc/loadavg r,
      /proc/uptime r,
      /sys/ r,
      /sys/** r,

      # Temp files
      /tmp/ r,
      /tmp/** rw,

      # Deny
      deny /etc/shadow r,
      deny /etc/passwd w,
      deny /root/** rw,
      deny /home/ivali/.ssh/** rw,
      deny /home/ivali/.gnupg/** rw,
    }
  '';

  ivali-cli-profile = pkgs.writeText "ivali-cli" ''
    #include <tunables/global>

    # No attachment glob: ivali-cli is enforced only when a service explicitly
    # sets AppArmorProfile = "ivali-cli". Attaching to /nix/store/**/bin/ivali
    # would confine every `ivali` invocation system-wide and break usage.
    profile ivali-cli flags=(enforce) {
      #include <abstractions/base>
      #include <abstractions/nameservice>

      # Nix store: read + mmap-exec. Store binaries exec unconfined.
      /nix/store/** rm,
      /nix/store/*/bin/** ux,
      /run/current-system/sw/bin/** ux,

      # Repository (read-only)
      ${repoPath}/** r,

      # Device access
      /dev/null rw,
      /dev/zero r,
      /dev/urandom r,

      # Proc and sys (read-only)
      /proc/ r,
      /proc/[0-9]*/ r,
      /proc/[0-9]*/** r,
      /proc/cpuinfo r,
      /proc/meminfo r,
      /proc/loadavg r,
      /proc/uptime r,
      /sys/ r,
      /sys/** r,

      # Temp files
      /tmp/ r,
      /tmp/** rw,

      # Deny
      deny /etc/shadow r,
      deny /etc/passwd w,
      deny /root/** rw,
      deny /home/*/.ssh/** rw,
      deny /home/*/.gnupg/** rw,
    }
  '';

in
{
  security.apparmor = {
    enable = true;

    # Don't kill processes that are confined but not yet profiled
    killUnconfinedConfinables = false;

    packages = [
      pkgs.apparmor-profiles
      pkgs.apparmor-utils
      pkgs.apparmor-parser
    ];
  };

  # Install custom AppArmor profiles via policies
  security.apparmor.policies = {
    "ivali-cli" = {
      path = ivali-cli-profile;
      state = "enforce";
    };
    "blocky" = {
      path = blocky-profile;
      state = "enforce";
    };
    "ivali-api" = {
      path = ivali-api-profile;
      state = "enforce";
    };
  };

  # The stock NixOS AppArmor ExecReload also runs `aa-remove-unknown`, which
  # fails on this system: apparmor-utils 5.0.0 expects rc.apparmor.functions
  # under apparmor-parser 5.0.0, but that file is only shipped by 4.1.7 (a
  # Nixpkgs packaging mismatch). The failing step marked every reload as
  # failed, so `nixos-rebuild switch` reported "Failed to reload apparmor".
  # Our profiles are static, so stale-profile removal is unnecessary; reload
  # only the enabled profile files.
  systemd.services.apparmor.serviceConfig.ExecReload = lib.mkForce [
    "${pkgs.apparmor-parser}/bin/apparmor_parser --replace --verbose --show-cache ${ivali-cli-profile} ${blocky-profile} ${ivali-api-profile}"
  ];
}
