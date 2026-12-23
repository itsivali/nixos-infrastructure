##############################################################################
#
# Networking Module
#
# Purpose
# -------
# Compose networking-related configuration modules.
#
# Ownership
# ---------
# Imports only — no configuration.
#
# Responsibilities
# ----------------
# - time.nix          — Time zone
# - networkmanager.nix — NetworkManager, systemd-resolved, DNS
# - wait-online.nix   — fleet.network.waitOnline, the ExecCondition network
#                       timer jobs use to wait for the network after resume
#
##############################################################################

{ ... }:

{
  imports = import ../lib/auto-imports.nix ./.;
}
