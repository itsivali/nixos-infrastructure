##############################################################################
#
# Firefox
#
# Purpose
# -------
# Stock Firefox, installed by Home Manager with no customization.
#
# Settings, extensions and bookmarks come from Firefox Sync. Home Manager
# deliberately manages no profile: Firefox keeps using the profile it created
# itself (under ~/.config/mozilla/firefox), which is where the Sync sign-in
# lives. Declaring programs.firefox.profiles would make Home Manager write
# profiles.ini and switch Firefox to a new, signed-out profile. Guarded by
# the stock-closure flake check.
#
# Ownership
# ---------
# programs.firefox (Home Manager)
#
##############################################################################

_:

{
  programs.firefox.enable = true;
}
