##############################################################################
#
# Configuration
#
# Purpose
# -------
# Root NixOS module: the explicit list of domain modules prague composes.
#
##############################################################################

# configuration.nix
#
# ─────────────────────────────────────────────────────────────────────────────
# TOP-LEVEL MODULE REGISTRY
# ─────────────────────────────────────────────────────────────────────────────
# Every NixOS domain module is listed here explicitly. A new top-level folder
# does NOT become an active module just because it contains a default.nix:
# add it to this list (and to architecture/domains.yaml) deliberately. The
# prague-only flake check rejects directory-listing discovery in this file.
#
# Inside a domain, lib/auto-imports.nix still imports the domain's own
# sub-modules; that discovery is scoped to one directory.
#
# Not listed here:
#   home      — Home Manager configs; wired up in flake.nix directly
#   hosts     — prague's spec, hardware and profile; wired up in flake.nix
#   lib       — Nix helper functions, not modules
#   packages  — package sets, not modules (except packages/system, below)
#   theme     — imported by the desktop and home modules that use it
#   opencode, scripts, secrets, shared, tests — not NixOS modules
#
{ ... }:
{
  # Order matters for list-valued options (it is the merge order), so keep
  # it stable: desktop and packages/system first, then alphabetical.
  imports = [
    ./desktop
    ./packages/system
    ./automation
    ./boot
    ./cache
    ./caching
    ./ci
    ./cloud
    ./developer
    ./hardware
    ./i18n
    ./networking
    ./observability
    ./recovery
    ./security
    ./services
    ./ssh
    ./storage
    ./system
    ./virtualization
  ];
}
