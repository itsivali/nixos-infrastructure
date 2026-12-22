##############################################################################
#
# Lib
#
# Purpose
# -------
# Barrel module for repository-level Nix helper functions (hardware
# detection, auto-imports). Not auto-imported; import directly.
#
# Ownership
# ---------
# Willis Ivali <ivali>
#
# Responsibilities
# ----------------
# - Re-export hardwareDetection and autoImports helpers
#
##############################################################################

{
  hardwareDetection = import ./hardware-detection.nix;
  autoImports = import ./auto-imports.nix;
}
