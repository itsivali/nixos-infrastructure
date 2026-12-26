##############################################################################
#
# Bootloader
#
# Purpose
# -------
# GRUB bootloader for EFI or legacy BIOS hosts (ivali.boot.loader.mode).
#
# Ownership
# ---------
# boot.loader, boot.tmp
#
# Does NOT Own
# ------------
# - Kernel parameters (boot/kernel.nix)
# - Sysctl tuning (boot/sysctl.nix)
# - zRAM (boot/zram.nix)
# - TPM (boot/tpm.nix)
#
##############################################################################

{ config, lib, pkgs, ... }:

let
  # Mokka boot menu (issue #133): wallpaper, panel, fonts, 9-slice
  # selection; see boot/_grub-theme.nix. The previous theme was never
  # loaded: its theme.txt sat in share/grub/themes/nixos/ instead of the
  # directory's root, which is where NixOS points GRUB.
  grubTheme = import ./_grub-theme.nix {
    inherit pkgs;
    mokka = import ../theme/mokka/colors.nix;
    hostName = config.networking.hostName;
  };
  cfg = config.ivali.boot.loader;
  isEfi = cfg.mode == "efi";
in
{
  options.ivali.boot.loader = {
    mode = lib.mkOption {
      type = lib.types.enum [ "efi" "bios" ];
      default = "efi";
      description = ''
        Firmware boot mode of the host. "efi" installs GRUB to the EFI
        system partition mounted at /boot; "bios" installs GRUB to the MBR
        of `biosDevice` (legacy boot, no EFI system partition).
      '';
    };

    biosDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/dev/disk/by-id/nvme-INTEL_SSDPEKKW256G7_BTPY63560AEV256D";
      description = ''
        Whole disk GRUB is installed to in "bios" mode. Prefer a stable
        /dev/disk/by-id path over /dev/sdX or /dev/nvmeXnY.
      '';
    };
  };

  config = {
    assertions = [{
      assertion = isEfi || cfg.biosDevice != null;
      message = "ivali.boot.loader.biosDevice must be set when ivali.boot.loader.mode = \"bios\".";
    }];

    boot = {
      loader = {
        # ── GRUB bootloader ──────────────────────────────────────────────
        # Switched from systemd-boot to GRUB for branded NixOS boot screen.
        grub = {
          enable = true;
          device = if isEfi then "nodev" else cfg.biosDevice;
          efiSupport = isEfi;
          configurationLimit = 20;
          theme = grubTheme;
          # The panel's native resolution, else whatever the firmware offers;
          # keep it for the kernel console instead of flashing to text.
          gfxmodeBios = lib.mkDefault "1366x768,auto";
          gfxmodeEfi = lib.mkDefault "1366x768,auto";
          gfxpayloadBios = lib.mkDefault "keep";
          gfxpayloadEfi = lib.mkDefault "keep";
          # A legible console for the `c` command line and `e` editor.
          font = "${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSansMono.ttf";
          fontSize = 16;

          # Memory test, and power entries so the menu is useful on its own.
          memtest86.enable = !isEfi;
          extraEntries = ''
            menuentry "Reboot" --class restart {
              reboot
            }
            menuentry "Power off" --class shutdown {
              halt
            }
          '';
        };

        # Disable systemd-boot (replaced by GRUB)
        systemd-boot.enable = false;

        # Non-zero so the previous-generation recovery entry is reachable
        # without holding a key (critical for safe rollbacks).
        timeout = 5;

        efi.canTouchEfiVariables = isEfi;
      };

      tmp.cleanOnBoot = true;
    };
  };
}
