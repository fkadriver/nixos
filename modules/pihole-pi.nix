{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {

  # Raspberry Pi pihole hosts only (pihole01). The Pi-hole service itself is
  # in pihole.nix, which also runs on x86 hosts (vm02, the backup DNS since
  # the Pi 3B pihole02 was retired in 2026-12). This module carries what the
  # Pi needs and an x86 host gets from common.nix or must not have: the
  # kernel lock, cross-compile overlays, slim package set, Pi initrd module
  # list, and its own syslog forwarding (it doesn't import common.nix).
  imports = [
    inputs.self.nixosModules.pihole
    inputs.self.nixosModules.bitwarden
    inputs.self.nixosModules.tailscale
  ];

  options.pihole.lockedKernelVersion = lib.mkOption {
    type = lib.types.str;
    description = ''
      Expected kernel version for this Pi. Set per-host in hosts/pihole*/default.nix.
      The build fails if the actual kernel drifts from this value (e.g. after
      nix flake update), forcing a deliberate acknowledgement before a 2-hour
      recompile is triggered. Update alongside LOCKED_KERNEL_VERSIONS in
      scripts/deploy-piholes.sh.
    '';
  };

  config = {

    assertions = [{
      assertion = config.boot.kernelPackages.kernel.version == config.pihole.lockedKernelVersion;
      message = "Pi kernel changed to ${config.boot.kernelPackages.kernel.version} "
              + "(locked: ${config.pihole.lockedKernelVersion}). Update "
              + "pihole.lockedKernelVersion in the host config and "
              + "LOCKED_KERNEL_VERSIONS in scripts/deploy-piholes.sh if intentional.";
    }];
    # bitwarden-cli 2026.4.x has a regression on aarch64 where BW_SESSION and
    # --session are silently ignored (vault always reports locked after unlock).
    # Pin to 2026.3.0 which is the last known-working version.
    # Also: 2025.12.x fails to build on aarch64 due to msgpackr-extract node-gyp
    # hitting a Python-3.12-incompatible comparison; the npm-rebuild workaround
    # below still applies to 2026.3.0.
    nixpkgs.overlays = [
      (final: prev: {
        # rsyslog's configure checks for libgcrypt via pkg-config, which is unavailable
        # in the x86_64→aarch64 cross environment. The piholes only do plain TCP
        # forwarding to the syslog bridge and don't need TLS/gcrypt features.
        rsyslog = prev.rsyslog.overrideAttrs (old: {
          configureFlags = (old.configureFlags or []) ++ [ "--disable-libgcrypt" ];
        });

        # zram-generator's test suite calls unshare(CLONE_NEWUSER), which fails with
        # EINVAL under QEMU's aarch64 user-mode emulation (nested user namespaces
        # aren't supported through binfmt emulation). nixpkgs only skips doCheck for
        # LoongArch64, not for the x86_64→aarch64 cross environment used to build
        # these Pi images, so disable it here.
        zram-generator = prev.zram-generator.overrideAttrs (old: {
          doCheck = false;
        });

        # systemd's BPF sandboxing helpers (restrict-fs, restrict-ifaces, socket-bind)
        # are compiled with a freestanding `clang -target bpf` invocation that, in the
        # current nixpkgs revision, can't find linux/types.h or errno.h when
        # x86_64→aarch64 cross-compiling — breaks every pihole rebuild. Disabling
        # withLibBPF only drops systemd's own BPF-based unit sandboxing
        # (RestrictNetworkInterfaces=, bpf-based IPAddressAllow/Deny accounting);
        # the piholes firewall via nftables directly, so nothing here depends on it.
        systemd = prev.systemd.override { withLibBPF = false; };

        # buildNpmPackage pre-fetches deps as a fixed-output derivation keyed on
        # npmDepsHash; overrideAttrs can't change it. Rebuild the derivation from
        # scratch using the 2026.3.0 source (last version where BW_SESSION works
        # on aarch64 — 2026.4.x silently ignores the session token).
        bitwarden-cli = prev.buildNpmPackage (finalAttrs: {
          pname = "bitwarden-cli";
          version = "2026.3.0";

          src = prev.fetchFromGitHub {
            owner = "bitwarden";
            repo = "clients";
            tag = "cli-v${finalAttrs.version}";
            hash = "sha256-ecaCHk04N9h0RP8gK0o+MLgYS6Linsqi7AaC86hwQ3U=";
          };

          postPatch = ''
            rm -r bitwarden_license
            substituteInPlace package-lock.json \
              --replace-fail \
              $'    "apps/desktop/node_modules/@napi-rs/cli": {\n      "version": "3.2.0",\n      "resolved": "https://registry.npmjs.org/@napi-rs/cli/-/cli-3.2.0.tgz",\n      "integrity": "sha512-heyXt/9OBPv/WrTFW2+PxIMzH6MCeqP9ZsvOg0LN6pLngBnszcxFsdhCAh5I6sddzQsvru53zj59GUzvmpWk8Q==",' \
              $'    "apps/desktop/node_modules/@napi-rs/cli": {\n      "version": "3.5.1",\n      "resolved": "https://registry.npmjs.org/@napi-rs/cli/-/cli-3.5.1.tgz",\n      "integrity": "sha512-XBfLQRDcB3qhu6bazdMJsecWW55kR85l5/k0af9BIBELXQSsCFU0fzug7PX8eQp6vVdm7W/U3z6uP5WmITB2Gw==",'
          '';

          nodejs = prev.nodejs_22;
          npmDepsFetcherVersion = 2;
          npmDepsHash = "sha256-JVRwU5MUQ8YzhCW7ODiyVqbgq7/PxgMV9dlw7i32MfI=";

          nativeBuildInputs = prev.lib.optionals prev.stdenv.hostPlatform.isDarwin [
            prev.perl
            prev.xcbuild.xcrun
          ];

          makeCacheWritable = true;

          env = {
            ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
            npm_config_build_from_source = "true";
          };

          npmBuildScript = "build:oss:prod";
          npmWorkspace = "apps/cli";
          npmFlags = [ "--legacy-peer-deps" ];
          npmRebuildFlags = [ "--ignore-scripts" ];

          postConfigure = ''
            shopt -s globstar
            rm -r node_modules/**/prebuilds
            shopt -u globstar

            # Strip msgpackr-extract native binding so node-gyp doesn't fail
            # under cross-compilation (Python 3.12 incompatibility in binding.gyp).
            local dir="node_modules/msgpackr-extract"
            if [[ -d "$dir" ]]; then
              rm -f "$dir/binding.gyp"
              node -e "
                var fs = require('fs'), f = '$dir/package.json';
                var p = JSON.parse(fs.readFileSync(f, 'utf8'));
                delete p.gypfile;
                if (p.scripts) delete p.scripts.install;
                fs.writeFileSync(f, JSON.stringify(p));
              " 2>/dev/null || true
            fi

            npm rebuild --verbose
          '';

          postBuild = ''
            shopt -s globstar
            rm -r node_modules/**/{*.target.mk,binding.Makefile,config.gypi,Makefile,Release/.deps} 2>/dev/null || true
            shopt -u globstar
          '';

          postInstall = ''
            rm -rf $out/lib/node_modules/@bitwarden/clients/node_modules/{@bitwarden,.bin}
          '' + prev.lib.optionalString (prev.stdenv.buildPlatform.canExecute prev.stdenv.hostPlatform) ''
            installShellCompletion --cmd bw --zsh <($out/bin/bw completion --shell zsh)
          '';

          meta = {
            description = "Secure and free password manager for all of your devices";
            homepage = "https://bitwarden.com";
            license = prev.lib.licenses.gpl3Only;
            mainProgram = "bw";
          };
        });
      })
    ];
    # Slim package set — only what's needed for Pi-hole operation and git
    # (pihole-ftl and bind come from pihole.nix)
    environment.systemPackages = with pkgs; [
      age        # encryption tool for SOPS
      sops       # secret operations
      vim
      git
      curl
      wget
      htop
    ];

    nixpkgs.config.allowUnfree = true;

    i18n = {
      defaultLocale = "en_US.UTF-8";
      extraLocaleSettings = {
        LC_ADDRESS        = "en_US.UTF-8";
        LC_IDENTIFICATION = "en_US.UTF-8";
        LC_MEASUREMENT    = "en_US.UTF-8";
        LC_MONETARY       = "en_US.UTF-8";
        LC_NUMERIC        = "en_US.UTF-8";
        LC_PAPER          = "en_US.UTF-8";
        LC_TELEPHONE      = "en_US.UTF-8";
        LC_TIME           = "en_US.UTF-8";
      };
    };

    nix = {
      settings.experimental-features = [ "nix-command" "flakes" ];
      gc = {
        automatic = true;
        dates     = "weekly";
        options   = "--delete-older-than 30d";
      };
    };

    environment.shellAliases = {
      # Pi-hole service management
      ph-status  = "systemctl status pihole-ftl";
      ph-restart = "sudo systemctl restart pihole-ftl";
      ph-logs    = "journalctl -u pihole-ftl -f";
      ph-gravity = "sudo pihole updateGravity";

      # Tailscale SSH shortcuts (connect to other piholes)
      ts-ssh-pihole01 = "tailscale ssh scott@pihole01";
      ts-ssh-vm02     = "tailscale ssh scott@vm02";

      # Basic utils
      ll = "ls -lah";
      ".." = "cd ..";
    };

    programs = {
      git = {
        enable = true;
        config = {
          user.name  = "Scott Jensen";
          user.email = "fkadriver@gmail.com";
        };
      };
      tmux = {
        enable    = true;
        clock24   = true;
        keyMode   = "vi";
        terminal  = "screen-256color";
        historyLimit = 10000;
        extraConfig = ''
          set -g mouse on
          set -g base-index 1
          setw -g pane-base-index 1
          set -g renumber-windows on
          set -g status-style 'bg=#333333 fg=#ffffff'
          set -g status-right '%H:%M %d-%b-%y'
          bind | split-window -h -c "#{pane_current_path}"
          bind - split-window -v -c "#{pane_current_path}"
          bind h select-pane -L
          bind j select-pane -D
          bind k select-pane -U
          bind l select-pane -R
        '';
      };
      bash = {};
      starship.enable = true;
    };

    time.timeZone = "America/Chicago";

    # Accept unsigned nix store paths from the build machine (latitude builds locally
    # and copies over SSH; paths aren't signed with a trusted key)
    nix.settings.require-sigs = false;

    # ── Headless server — strip everything a Pi-hole doesn't need ────────────
    # Disabling documentation is the biggest build-time win: it eliminates the
    # documentation-highlighter and nixos-manual-html derivations, which are
    # heavy and get offloaded to the build host over SSH (prone to hangs).
    documentation = {
      enable     = false;
      nixos.enable = false;
      man.enable   = false;
      info.enable  = false;
      doc.enable   = false;
    };

    # fontconfig generates cache/config even with no fonts installed.
    fonts.fontconfig.enable = false;

    # Was forced to the bash stage-1 here (nixpkgs' systemd stage-1 used to
    # fail mounting root on the Pi 4B) but nixpkgs has since removed scripted
    # initrd entirely — systemd stage-1 is now the only option, so there's
    # nothing left to opt out with. If Pi 4B root-mount issues resurface,
    # they'll need a different fix; see commit 949e21c for the original bug.

    # ── Minimal kernel footprint ──────────────────────────────────────────────
    # Restrict supported filesystems to what the Pi actually uses.
    # This is the biggest win: prevents ZFS kernel module from being built/included
    # (ZFS compilation on aarch64 via QEMU was the longest part of the initial build).
    boot.supportedFilesystems = lib.mkForce [ "ext4" "vfat" ];

    # The default NixOS module list includes x86-only modules (tpm-crb, tpm-tis,
    # SATA controllers, AHCI, NVMe, etc.) that don't exist in the RPi kernel.
    # The modules-shrunk initrd build runs modprobe against the RPi kernel and
    # fails on any listed module that isn't present (the retired Pi 3B
    # pihole02 hit this; pihole01's nixos-raspberrypi sets allowMissing).
    # lib.mkForce replaces all lower-priority definitions with this RPi-correct list.
    boot.initrd.availableKernelModules = lib.mkForce [
      "autofs"
      "ext2"
      "ext4"
      "hid_apple"
      "hid_cherry"
      "hid_corsair"
      "hid_generic"
      "hid_lenovo"
      "hid_logitech_dj"
      "hid_logitech_hidpp"
      "hid_microsoft"
      "hid_roccat"
      "mmc_block"
      "pcie_brcmstb"
      "reset-raspberrypi"
      "sd_mod"
      "usbhid"
      "usb_storage"
      "vc4"
      "xhci_hcd"
      "xhci_pci"
    ];

    # Headless server — no audio hardware or use case
    hardware.bluetooth.enable = false;

    # Blacklist kernel modules not needed on a headless wired-only Pi-hole server
    boot.blacklistedKernelModules = [
      # Sound subsystem
      "snd" "snd_pcm" "snd_timer" "snd_seq" "snd_seq_device"
      # Wi-Fi (using wired ethernet only; Pi 3B: brcmfmac, Pi 4B: brcmfmac)
      "brcmfmac" "brcmutil" "cfg80211"
      # Bluetooth (Pi onboard BT — unused)
      "bluetooth" "btbcm" "hci_uart"
    ];

    # Tailscale accepts OPNsense's subnet routes, which override direct VLAN routing
    # and break LAN connectivity. These rules ensure local traffic uses the direct
    # interface so DNS responses go back via eth0, not through Tailscale.
    # (pihole.nix doesn't import common.nix, so the fix must be repeated here)
    networking.localCommands = ''
      ${pkgs.iproute2}/bin/ip rule add to 192.168.0.0/20 priority 100 table main 2>/dev/null || true
      ${pkgs.iproute2}/bin/ip rule add to 192.168.16.0/20 priority 101 table main 2>/dev/null || true
    '';

    # Forward syslog and pihole DNS query logs to the LAN syslog bridge on
    # vm02 (modules/syslog-bridge.nix; was log01 until 2026-12), which files
    # them under /var/log/remote/<host>/ for Wazuh and relays them on to the
    # nas01 collector.
    # pihole-FTL logs DNS queries to /var/log/pihole/pihole.log (not syslog), so
    # imfile tails that file and injects entries into rsyslog's pipeline for forwarding.
    services.rsyslogd = {
      enable = true;
      extraConfig = ''
        # Tail pihole DNS query log and inject into rsyslog pipeline.
        # freshStartTail: on first run (no state file) start from the END of
        # the file so we don't replay potentially gigabytes of history.
        # After that, the state file tracks our position across rsyslog restarts.
        module(load="imfile" Mode="inotify")
        input(type="imfile"
          File="/var/log/pihole/pihole.log"
          Tag="pihole-dns:"
          Facility="local3"
          Severity="info"
          freshStartTail="on"
          reopenOnTruncate="on")

        # Forward all messages (syslog + pihole DNS queries) to the bridge.
        # Tag="pihole-dns:" (with colon) means syslogtag arrives at vm02 as
        # "pihole-dns:" — the colon causes Wazuh's syslog pre-decoder to extract
        # program_name, which gates the pihole-dns decoder.
        action(type="omfwd"
          target="vm02.warthog-royal.ts.net"
          port="514"
          protocol="tcp"
          queue.type="LinkedList"
          # Name kept from the log01 days so a queue spooled before the
          # rename still drains.
          queue.filename="log01fwd"
          queue.diskQueueType="disk"  # classic engine; see modules/common.nix
          queue.maxdiskspace="200m"
          queue.saveonshutdown="on"
          action.resumeRetryCount="-1"
          action.resumeInterval="30")
      '';
    };
  };
}