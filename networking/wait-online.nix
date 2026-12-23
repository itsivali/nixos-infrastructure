##############################################################################
#
# Networking — wait for the network (timer jobs)
#
# Purpose
# -------
# Publishes fleet.network.waitOnline: a script that network jobs started by
# timers use as their ExecCondition. network-online.target only orders boot;
# after resume from suspend the timers fired before Wi-Fi reconnected and
# the jobs failed on DNS (issue #109). The script waits for the network and
# exits 1 when the host stays offline, so systemd skips the run instead of
# failing it.
#
# Ownership
# ---------
# platform.networking. Consumers reference the option; this module never
# edits their units. The flake check timer-network-wait enforces use.
#
##############################################################################

{ lib, pkgs, ... }:

{
  options.fleet.network.waitOnline = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    default = pkgs.writeShellApplication {
      name = "wait-online";
      runtimeInputs = [ pkgs.coreutils pkgs.getent ];
      text = builtins.readFile ../scripts/wait-online.sh;
    };
    description = ''
      Waits until the network resolves names (up to 45 s), then exits 0;
      exits 1 when the host stays offline. Use as
      `serviceConfig.ExecCondition = "''${config.fleet.network.waitOnline}/bin/wait-online"`
      on network services started by timers.
    '';
  };
}
