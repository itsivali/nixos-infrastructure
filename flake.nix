##############################################################################
#
# Flake
#
# Purpose
# -------
# Autonomous NixOS and Home Manager infrastructure for ivali.
# Supports multiple hosts with dynamic configuration.
#
##############################################################################

{
  description = "Autonomous NixOS and Home Manager infrastructure for ivali";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

  };

  outputs =
    inputs@{ self, nixpkgs, home-manager, sops-nix, ... }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;

      # Import host registry (auto-aggregates per-host specs from hosts/*.nix)
      hostsConfig = import ./hosts/hosts.nix { inherit lib; };

      # Default username (can be overridden per-host)
      defaultUsername = "ivali";

      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };

      # Hermetic source for the Go tools: only Go source + go.mod/go.sum.
      # Keeps the buildGoModule src hash stable across unrelated repo edits so
      # ivali / bw-tui are not rebuilt from scratch every switch.
      goSrc = import ./lib/go-src.nix { src = self; lib = lib; };

      # Generate nixosConfigurations for each host
      nixosConfigurations = lib.mapAttrs
        (name: hostSpec:
          lib.nixosSystem {
            inherit system;

            specialArgs = {
              inherit self inputs;
              flake = self;
              hostSpec = hostSpec;
              defaultUsername = hostSpec.userName or defaultUsername;
              username = hostSpec.userName or defaultUsername;
              gitlabUrl = "https://gitlab.com/willisivali/nixos-infrastructure";
            };

            modules = [
              sops-nix.nixosModules.sops
              home-manager.nixosModules.home-manager

              ./configuration.nix

              # Host-specific hardware configuration (per-host or fallback)
              (
                let
                  hostHw = ./hosts + "/${name}/hardware-configuration.nix";
                  fallbackHw = ./hosts/hardware-configuration.nix;
                in
                if builtins.pathExists hostHw then hostHw else fallbackHw
              )

              # Host-specific configuration from template
              ./lib/host-templates/laptop.nix

              # Feed the Go-built tools into the local binary cache module.
              # (Done here rather than via specialArgs so the caching module
              # stays usable under nixosTest, which does not forward them.)
              {
                goBinaryCache.packages = [
                  self.packages.${system}.ivali
                  self.packages.${system}.bw-tui
                ];
              }

              # Home Manager user configuration
              {
                home-manager = {
                  useGlobalPkgs = true;
                  useUserPackages = true;

                  extraSpecialArgs = {
                    inherit inputs hostSpec defaultUsername;
                    hostName = hostSpec.hostName;
                    username = hostSpec.userName or defaultUsername;
                  };

                  users.${hostSpec.userName or defaultUsername} = import ./home/ivali.nix;
                  backupFileExtension = "hm-backup";
                };
              }
            ];
          }
        )
        hostsConfig;
    in
    {
      # ─────────────────────────────────────────────
      # Formatter
      # ─────────────────────────────────────────────
      formatter.${system} = pkgs.nixpkgs-fmt;

      # ─────────────────────────────────────────────
      # Package sets
      # ─────────────────────────────────────────────
      packages.${system} = {
        system = pkgs.buildEnv {
          name = "ivali-system-packages";
          paths =
            (import ./packages/cli { inherit pkgs; })
            ++ (import ./packages/desktop { inherit pkgs; })
            ++ [ self.packages.${system}.bw-tui ];
        };

        user = pkgs.buildEnv {
          name = "ivali-user-packages";
          paths = (import ./packages/user { inherit pkgs; })
            ++ [ self.packages.${system}.bw-tui self.packages.${system}.ivali ];
        };

        bw-tui = pkgs.buildGoModule {
          name = "bw-tui";
          src = goSrc;
          vendorHash = "sha256-cGilGwaEoLUnkzxiMjbT6SdEE7nFKMp2gup7HlXnB5s=";
          subPackages = [ "cmd/bw-tui" ];
          preBuild = "export CGO_ENABLED=0";
        };

        ivali = pkgs.buildGoModule {
          name = "ivali";
          src = goSrc;
          vendorHash = "sha256-cGilGwaEoLUnkzxiMjbT6SdEE7nFKMp2gup7HlXnB5s=";
          subPackages = [ "cmd/ivali" ];
          preBuild = "export CGO_ENABLED=0";
        };

        # FIX: required for `nix build` / CI default behavior
        default =
          self.nixosConfigurations.prague.config.system.build.toplevel;

        # Standalone home-manager activation for user config only
        hm-activate =
          self.nixosConfigurations.prague.config.home-manager.users.${defaultUsername}.home.activationPackage;
      };

      # ─────────────────────────────────────────────
      # NixOS configurations (generated above)
      # ─────────────────────────────────────────────
      inherit nixosConfigurations;

      # ─────────────────────────────────────────────
      # Checks (NixOS smoke tests for nix flake check)
      # ─────────────────────────────────────────────
      checks.${system} = {
        laptop-smoke = import ./tests/laptop-smoke.nix { inherit pkgs sops-nix home-manager; };
        security-smoke = import ./tests/security-smoke.nix { inherit pkgs sops-nix home-manager; };
        observability-smoke = import ./tests/observability-smoke.nix { inherit pkgs sops-nix home-manager; };
        services-smoke = import ./tests/services-smoke.nix { inherit pkgs sops-nix home-manager; };
        home-manager-smoke = import ./tests/home-manager-smoke.nix { inherit pkgs sops-nix home-manager; };
        automation-smoke = import ./tests/automation-smoke.nix { inherit pkgs sops-nix home-manager; };
        bitwarden-smoke = import ./tests/bitwarden-smoke.nix { inherit pkgs sops-nix home-manager; };
        gitlab-token-rotate-smoke = import ./tests/gitlab-token-rotate-smoke.nix { inherit pkgs sops-nix home-manager; };

        # Regression guard for the retry-safe GitOps deploy decision
        # (scripts/gitops-reconcile.sh). A build that is interrupted after the
        # pull must still be retried, so the reconciler decides "up to date"
        # from the last successfully deployed revision plus the checkout, not
        # from `git rev-parse HEAD` alone.
        gitops-deploy-decision =
          pkgs.runCommand "gitops-deploy-decision"
            { nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.jq ]; }
            ''
              bash ${./tests/gitops-deploy-decision.sh} ${./scripts/gitops-reconcile.sh}
              touch $out
            '';

        # Regression guard for device firmware (boot/kernel.nix). prague's
        # Realtek WiFi (rtw88/rtl8821c) and Bluetooth firmware come from
        # linux-firmware. hardware.enableAllFirmware adds unfree blobs for
        # hardware it does not have (Apple FaceTime HD, Broadcom b43/BT, Xbox
        # dongle) that are not cached and are fetched from vendor servers at
        # build time; a timed-out Apple download failed a fresh install.
        device-firmware =
          let
            # config.hardware.firmware is applied into one buildEnv; read the
            # individual packages from the option's definitions instead.
            names = map (p: p.pname or p.name)
              (lib.flatten nixosConfigurations.prague.options.hardware.firmware.definitions);
            unwanted = builtins.filter
              (n: builtins.elem n [ "facetimehd-calibration" "facetimehd-firmware" "broadcom-bt-firmware" "b43-firmware" "xone-dongle-firmware" ])
              names;
            failures =
              lib.optional (unwanted != [ ]) "prague: unneeded vendor firmware in closure: ${builtins.concatStringsSep ", " unwanted}"
              ++ lib.optional (!builtins.elem "linux-firmware" names) "prague: linux-firmware (rtw88/rtl8821c WiFi + Realtek BT) missing";
          in
          if failures == [ ] then
            pkgs.runCommand "device-firmware" { } "touch $out"
          else
            throw "device-firmware: ${builtins.concatStringsSep "; " failures}";

        # Regression guard for the bootloader firmware mode (boot/loader.nix).
        # prague boots in legacy BIOS mode (GRUB in the MBR, no EFI system
        # partition); an EFI-only loader config makes nixos-rebuild switch
        # fail to install GRUB. Hosts on the shared EFI hardware config must
        # keep the EFI loader. Evaluation-only: nothing is built.
        bootloader-mode =
          let
            loaderOf = host: nixosConfigurations.${host}.config.boot.loader;
            prague = loaderOf "prague";
            tuscany = loaderOf "tuscany";
            failures =
              lib.optional prague.grub.efiSupport "prague: grub.efiSupport must be false (BIOS host)"
              ++ lib.optional prague.efi.canTouchEfiVariables "prague: efi.canTouchEfiVariables must be false (BIOS host)"
              ++ lib.optional (prague.grub.devices != [ "/dev/disk/by-id/nvme-INTEL_SSDPEKKW256G7_BTPY63560AEV256D" ])
                "prague: grub must install to the NVMe disk MBR, got ${builtins.toJSON prague.grub.devices}"
              ++ lib.optional (!tuscany.grub.efiSupport) "tuscany: grub.efiSupport must stay true (EFI host)"
              ++ lib.optional (tuscany.grub.devices != [ "nodev" ]) "tuscany: grub must stay on nodev (EFI host)";
          in
          if failures == [ ] then
            pkgs.runCommand "bootloader-mode" { } "touch $out"
          else
            throw "bootloader-mode: ${builtins.concatStringsSep "; " failures}";

        # Regression guard for Blocky's DNS listener (services/blocky). Port 53
        # on 127.0.0.53/54 belongs to systemd-resolved, so binding :53 failed
        # with "address already in use". Blocky listens on an unprivileged
        # port and nftables redirects tailnet DNS (tailscale0:53) to it. The
        # redirect needs nft_redir loaded at boot: kernel module loading is
        # locked afterwards (security.lockKernelModules).
        blocky-dns =
          let
            cfg = nixosConfigurations.prague.config;
            s = cfg.services.blocky.settings;
            listen = toString cfg.ivali.services.blocky.listenPort;
            nat = cfg.networking.nftables.tables.ivali-blocky.content or "";
            ts = cfg.networking.firewall.interfaces.tailscale0 or { };
            failures =
              lib.optional (s ? port || s ? httpPort || s ? upstream || s ? logLevel) "blocky: deprecated settings (port/httpPort/upstream/logLevel -> ports/upstreams.groups/log.level)"
              ++ lib.optional ((s.ports.dns or null) == 53 || (s.ports.dns or null) == "53" || (s.ports.dns or null) == ":53") "blocky: listens on :53, which systemd-resolved owns"
              ++ lib.optional (toString (s.ports.dns or "") != listen) "blocky: ports.dns (${toString (s.ports.dns or "unset")}) != listenPort (${listen})"
              ++ lib.optional (builtins.match ".*iifname \"tailscale0\" udp dport 53 redirect to :${listen}.*" nat == null) "nftables: no tailscale0 udp 53 -> ${listen} redirect"
              ++ lib.optional (builtins.match ".*iifname \"tailscale0\" tcp dport 53 redirect to :${listen}.*" nat == null) "nftables: no tailscale0 tcp 53 -> ${listen} redirect"
              ++ lib.optional (!builtins.elem "nft_redir" cfg.boot.kernelModules) "nft_redir not loaded at boot (module loading is locked later)"
              ++ lib.optional (!builtins.elem cfg.ivali.services.blocky.listenPort (ts.allowedUDPPorts or [ ])) "firewall: tailscale0 UDP ${listen} not open"
              ++ lib.optional (builtins.elem 53 cfg.networking.firewall.allowedUDPPorts) "firewall: DNS open on all interfaces";
          in
          if failures == [ ] then
            pkgs.runCommand "blocky-dns" { } "touch $out"
          else
            throw "blocky-dns: ${builtins.concatStringsSep "; " failures}";

        # Regression guard for a cache-friendly, stock closure. Any nixpkgs
        # overlay changes package hashes and forces local source builds (the
        # anyio test overlay made every install compile Firefox, onnxruntime
        # and ~30 python packages for hours). Firefox is stock: Home Manager
        # installs it but manages no profile, so Firefox keeps using the
        # profile it created (where the Sync sign-in lives). Ansible is not
        # installed. Evaluation-only: nothing is built.
        stock-closure =
          let
            cfg = nixosConfigurations.prague.config;
            hm = cfg.home-manager.users.${defaultUsername};
            stock = import nixpkgs { inherit system; config.allowUnfree = true; };
            namesOf = ps: map (p: p.pname or p.name or "") ps;
            installed = namesOf (cfg.environment.systemPackages ++ hm.home.packages);
            ansible = builtins.filter (n: builtins.elem n [ "ansible" "ansible-lint" "python3.14-ansible" "python3.13-ansible" ]) installed;
            mozillaFiles = builtins.filter (lib.hasInfix "mozilla/firefox") (builtins.attrNames hm.home.file ++ builtins.attrNames hm.xdg.configFile);
            failures =
              lib.optional (cfg.nixpkgs.overlays != [ ]) "prague: nixpkgs overlays present (${toString (builtins.length cfg.nixpkgs.overlays)}); they defeat the binary cache"
              ++ lib.optional (cfg.nixpkgs.pkgs.firefox-unwrapped.outPath or nixosConfigurations.prague.pkgs.firefox-unwrapped.outPath != stock.firefox-unwrapped.outPath)
                "prague: firefox-unwrapped differs from stock nixpkgs (would build from source)"
              ++ lib.optional (hm.programs.firefox.profiles != { }) "firefox: Home Manager manages profiles (${toString (builtins.attrNames hm.programs.firefox.profiles)}); would replace the signed-in profile"
              ++ lib.optional (hm.programs.firefox.policies != { }) "firefox: enterprise policies set"
              ++ lib.optional (hm.programs.firefox.package.outPath != stock.firefox.outPath) "firefox: package is not stock pkgs.firefox"
              ++ lib.optional (mozillaFiles != [ ]) "firefox: Home Manager writes into the Firefox profile dir: ${toString mozillaFiles}"
              ++ lib.optional (ansible != [ ]) "ansible installed: ${toString ansible}";
          in
          if failures == [ ] then
            pkgs.runCommand "stock-closure" { } "touch $out"
          else
            throw "stock-closure: ${builtins.concatStringsSep "; " failures}";
      };
    };
}
