##############################################################################
#
# System Hardening
#
# Purpose
# -------
# Kernel protection, PAM, audit, coredump, and Polkit hardening.
#
# Ownership
# ---------
# security.protectKernelImage, security.lockKernelModules,
# security.rtkit, security.polkit, security.audit, security.auditd,
# security.pam, systemd.coredump
#
# Does NOT Own
# ------------
# - Sudo (security/sudo.nix)
# - AppArmor (security/apparmor.nix)
# - Fail2Ban (security/fail2ban.nix)
# - Packages (security/packages.nix)
# - Firewall (security/firewall.nix)
# - Tailscale (security/tailscale.nix)
#
##############################################################################

{ lib, ... }:

{
  security = {
    protectKernelImage = true;
    lockKernelModules = true;

    rtkit.enable = true;

    polkit = {
      enable = true;

      # Issue #124 (finding 12): wheel used to get YES for every action,
      # without a password, and this rule ran first, so no later rule was
      # ever reached. Now wheel is not special-cased: each action's own
      # defaults decide (allowed for the active local session where the
      # action permits it, otherwise an admin password through the polkit
      # agent), and the narrow rules (NetworkManager group, the API's) are
      # reached. Everyone outside wheel still needs an administrator; that
      # catch-all runs last (mkAfter) so it shadows no narrower rule.
      # The `polkit-rules` check runs the assembled file.
      extraConfig = lib.mkAfter ''
        polkit.addRule(function(action, subject) {
          if (!subject.isInGroup("wheel")) {
            return polkit.Result.AUTH_ADMIN;
          }
          return polkit.Result.NOT_HANDLED;
        });
      '';
    };

    # auditd is managed by security/audit.nix via ivali.security.audit.enable.
    # Do NOT disable auditd here — see security/audit.nix for the authoritative
    # enable/disable gate and audit rules.

    pam = {
      services = {
        login.fprintAuth = false;
        sudo.fprintAuth = false;
      };

      loginLimits = [
        {
          domain = "*";
          type = "hard";
          item = "maxlogins";
          value = "10";
        }
        {
          domain = "*";
          type = "hard";
          item = "core";
          value = "0";
        }
      ];
    };
  };

  systemd.coredump.enable = false;
}
