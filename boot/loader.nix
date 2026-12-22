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
  # NixOS snowflake logo (white variant for dark backgrounds)
  # from the official nixos-artwork repository.
  nixos-logo = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixos-artwork/master/logo/nixos-white.png";
    sha256 = "1ljs8ppl7qrnvfczvb0gwk29rlnjys448nj7prl0nkv6kbz3zdnr";
  };

  # GRUB theme with NixOS snowflake branding
  grubTheme = pkgs.runCommand "grub-theme-nixos" { } ''
    mkdir -p $out/share/grub/themes/nixos

    # Copy the NixOS logo as background
    cp ${nixos-logo} $out/share/grub/themes/nixos/background.png

    # Create theme configuration
    cat > $out/share/grub/themes/nixos/theme.txt << 'THEME_EOF'
    # GRUB theme for NixOS — Snowflake edition

    # Global settings
    title-text: ""
    title-color: "#ffffff"
    title-font: "DejaVu Sans Mono Bold 20"

    # Desktop wallpaper (NixOS snowflake on dark background)
    desktop-image: "background.png"
    desktop-color: "#1a1b26"

    # Terminal appearance
    terminal-font: "DejaVu Sans Mono 14"
    terminal-color: "#c0caf5"

    # Boot menu box
    + boot_menu {
      left = 30%
      top = 40%
      width = 40%
      height = 50%
      item_color = "#c0caf5"
      selected_item_color = "#7aa2f7"
      item_height = 36
      item_padding = 8
      item_spacing = 4
      selected_item_pixmap_style = "select_*.png"
    }

    # Progress bar
    + progress_bar {
      left = 35%
      top = 92%
      width = 30%
      height = 18
      bg_color = "#24283b"
      fg_color = "#7aa2f7"
      border_color = "#3b4261"
      border_width = 1
      bar_color = "#7aa2f7"
      bar_height = 12
      text_color = "#c0caf5"
      text = "@TIMEOUT@"
    }

    # NixOS title label
    + label {
      top = 2%
      left = 30%
      width = 40%
      align = "center"
      text = "NixOS"
      color = "#7aa2f7"
      font = "DejaVu Sans Mono Bold 28"
    }
    THEME_EOF

    # Create selection highlight images (blue tinted rectangles)
    for size in normal wide; do
      ${pkgs.coreutils}/bin/touch $out/share/grub/themes/nixos/select_''${size}.png
    done
  '';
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
          extraConfig = ''
            # Enable splash screen with NixOS logo
            set gfxmode=auto
            insmod all_video
            insmod gfxterm
            terminal_output gfxterm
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
