##############################################################################
#
# Keep Awake
#
# Purpose
# -------
# The host never sleeps (issue #130): prague is the GitOps host and the CI
# runner, and every suspend broke timers and network jobs on resume.
#
# Ownership
# ---------
# Hardware domain: sleep states (systemd sleep.conf) and the logind
# power-key / lid / idle handlers.
#
# Behaviour
# ---------
# - Every sleep state is disallowed, so no idle timer or application can
#   suspend or hibernate the host (the Caelestia shell's idle suspend is
#   refused; its lock and screen-off timers still run).
# - logind ignores the lid switch (on battery, external power and docked),
#   the suspend and hibernate keys, and its own idle action.
#
##############################################################################

{ config, lib, ... }:

let
  cfg = config.ivali.hardware.keepAwake;
in
{
  options.ivali.hardware.keepAwake.enable =
    lib.mkEnableOption "keeping the host awake permanently (no suspend, hibernate or lid sleep)";

  config = lib.mkIf cfg.enable {
    systemd.sleep.settings.Sleep = {
      AllowSuspend = "no";
      AllowHibernation = "no";
      AllowSuspendThenHibernate = "no";
      AllowHybridSleep = "no";
    };

    services.logind.settings.Login = {
      HandleLidSwitch = "ignore";
      HandleLidSwitchExternalPower = "ignore";
      HandleLidSwitchDocked = "ignore";
      HandleSuspendKey = "ignore";
      HandleHibernateKey = "ignore";
      IdleAction = "ignore";
    };
  };
}
