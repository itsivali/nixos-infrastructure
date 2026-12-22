##############################################################################
#
# Prague — Graphics
#
# Purpose
# -------
# Prague's GPU: an AMD Stoney APU (A6-9225, Radeon R4, PCI 1002:98e4).
# `lspci -nnk` on prague reports "Kernel driver in use: amdgpu", so amdgpu
# is the right driver (not radeon). Mesa provides OpenGL/GLES for Hyprland
# and RADV Vulkan; enable32Bit covers 32-bit GL/Vulkan for Steam/Wine-style
# clients. Formerly desktop/common/gpu.nix, which applied it to any host.
#
# Ownership
# ---------
# boot.initrd.kernelModules (amdgpu), services.xserver.videoDrivers,
# hardware.graphics
#
# Does NOT Own
# ------------
# - Kernel parameters (boot/kernel.nix)
# - Firmware (boot/kernel.nix: enableRedistributableFirmware)
# - Compositor and display manager (desktop/hyprland)
#
##############################################################################

{ config, lib, pkgs, ... }:

{
  boot.initrd.kernelModules = [ "amdgpu" ];
  services.xserver.videoDrivers = [ "amdgpu" ];
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };
}
