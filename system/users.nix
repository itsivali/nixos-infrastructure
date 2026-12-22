##############################################################################
#
# System Users
#
# Purpose
# -------
# Declarative system user definitions.
#
# Ownership
# ---------
# users.users
#
# Does NOT Own
# ------------
# - User shell configuration (home/)
# - SSH authorized keys per-user (security/ssh/)
#
##############################################################################

{ username, ... }:

{
  # Authorized SSH keys come from each host spec's sshAuthorizedKeys, not
  # from here.
  users.users.${username} = {
    isNormalUser = true;
    description = "Willis Ivali";
    extraGroups = [ "wheel" "networkmanager" "video" "audio" "docker" ];
  };
}
