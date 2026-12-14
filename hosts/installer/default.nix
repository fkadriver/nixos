{ inputs, ... }@flakeContext:

inputs.nixpkgs.lib.nixosSystem {
  system = "x86_64-linux";
  specialArgs = { inherit inputs; };
  modules = [
    "${inputs.nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"
    ({ config, lib, pkgs, ... }: {
      # Include the disko configuration and wireless support
      imports = [
        inputs.self.nixosModules.wireless
      ];

      # ISO-specific configuration
      isoImage.makeEfiBootable = true;
      isoImage.makeUsbBootable = true;

      # Enable experimental features needed for disko and flakes
      nix.settings.experimental-features = [ "nix-command" "flakes" ];

      # Enable NetworkManager for WiFi connectivity
      networking.networkmanager = {
        enable = true;
        # NetworkManager will use its own wpa_supplicant
        wifi.backend = "wpa_supplicant";
      };

      # Use systemd.network to set the link as WiFi type
      systemd.network.links."10-broadcom-wifi" = {
        matchConfig = {
          Driver = "wl";
        };
        linkConfig = {
          Name = "wlan0";
        };
      };

      # Support for Broadcom WiFi (MacBook Air)
      boot.kernelModules = [ "wl" ];
      boot.extraModulePackages = [ config.boot.kernelPackages.broadcom_sta ];
      boot.blacklistedKernelModules = [ "b43" "b43legacy" "ssb" "bcm43xx" "brcm80211" "brcmfmac" "brcmsmac" "bcma" ];
      hardware.enableRedistributableFirmware = true;

      # Ensure WiFi is unblocked on boot
      systemd.services.unblock-wifi = {
        description = "Unblock WiFi devices";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-pre.target" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.util-linux}/bin/rfkill unblock wifi";
        };
      };

      # Allow unfree broadcom-sta driver
      nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
        "broadcom-sta"
      ];
      nixpkgs.config.permittedInsecurePackages = [
        config.boot.kernelPackages.broadcom_sta.name
      ];

      # Include necessary packages for installation
      environment.systemPackages = with inputs.nixpkgs.legacyPackages.x86_64-linux; [
        git
        vim
        tmux
        htop
        parted
        gptfdisk
        lvm2
        curl
        # WiFi utilities
        networkmanager
        util-linux  # includes rfkill
        # Pre-bundle disko so it doesn't need to be downloaded at runtime
        inputs.disko.packages.x86_64-linux.disko
        # Hardware burn-in (hw-burnin.sh below)
        stress-ng
        smartmontools
        lm_sensors
        ipmitool
        pciutils
        dmidecode
      ];

      # Add installation helper script
      environment.etc."nixos-install-helper.sh" = {
        text = ''
          #!/usr/bin/env bash
          set -euo pipefail

          # tty1 autologs in as `nixos` (installation-device.nix sets it, which
          # beats our mkDefault "root"), and as `nixos` the seed check can't
          # read the stick, so a seeded install fell back to the prompts
          # (airbook, 2026-12-07). Run everything as root.
          if [ "$(id -u)" -ne 0 ]; then
            exec sudo --preserve-env=INSTALL_LOG_HOST "$0" "$@"
          fi

          # Log the whole session: to /tmp/nixos-install.log (copied into the
          # installed system as /var/log/nixos-install.log) and, best effort,
          # live to the LAN syslog bridge on vm02 (TCP 514; it relays to the
          # fleet collector), so a failed install leaves a trail even if the
          # ISO's RAM disk is gone. tee -p keeps the console going if the
          # remote stream dies. Override with INSTALL_LOG_HOST=<host|ip>, or
          # set it empty to skip the remote copy.
          INSTALL_LOG=/tmp/nixos-install.log
          INSTALL_LOG_HOST="''${INSTALL_LOG_HOST-192.168.10.22}"
          for _ in $(seq 1 15); do
            [ -z "$INSTALL_LOG_HOST" ] && break
            getent hosts "$INSTALL_LOG_HOST" >/dev/null && break
            sleep 2
          done
          # Ship the log to vm02 from a background follower: one TCP
          # connection, one RFC 3164 line per log line, `tail --pid` drains
          # the rest after this script exits. Not `logger -T` reading stdin
          # (held every line after the first) nor a socket fed from tee's
          # process substitution (lost lines under set -e); both seen
          # 2026-12-07 during the airbook reinstall.
          ship_log() {
            local line h
            h=$(hostname)
            exec 3<>"/dev/tcp/$INSTALL_LOG_ADDR/514" || return 0
            tail -n +1 -F --pid="$1" "$INSTALL_LOG" 2>/dev/null | while IFS= read -r line; do
              printf '<13>%(%b %e %H:%M:%S)T %s nixos-install: %s\n' -1 "$h" "$line" >&3 || break
            done
          }
          : > "$INSTALL_LOG"
          # Use the first address that accepts the connection: a name can
          # carry stale records (log01.servers.internal also returned a dead
          # .23 on 2026-12-07), and /dev/tcp only tries the first one. The
          # default is vm02's static IP (log01's old address) for that reason.
          INSTALL_LOG_ADDR=""
          if [ -n "$INSTALL_LOG_HOST" ]; then
            for a in $(getent ahostsv4 "$INSTALL_LOG_HOST" | awk '{print $1}' | sort -u); do
              if timeout 3 bash -c "exec 3<>/dev/tcp/$a/514" 2>/dev/null; then
                INSTALL_LOG_ADDR=$a
                break
              fi
            done
          fi
          if [ -n "$INSTALL_LOG_ADDR" ]; then
            ship_log $$ </dev/null >/dev/null 2>&1 &
            exec > >(tee -p -a "$INSTALL_LOG") 2>&1
            echo "Logging to $INSTALL_LOG and $INSTALL_LOG_HOST ($INSTALL_LOG_ADDR, syslog tag nixos-install)"
          else
            exec > >(tee -p -a "$INSTALL_LOG") 2>&1
            echo "Logging to $INSTALL_LOG ($INSTALL_LOG_HOST unreachable, no remote copy)"
          fi
          save_install_log() {
            [ -d /mnt/var/log ] && install -m 600 "$INSTALL_LOG" /mnt/var/log/nixos-install.log || true
          }
          trap save_install_log EXIT

          echo "=== NixOS Automated Installer ==="
          echo ""

          # Unattended install: scripts/prepare-host.sh left a host seed (keys
          # + target disk) at the end of this stick.
          . /etc/nixos-install-seed.sh
          SEEDED=false
          if seed_load; then
            SEEDED=true
            GIT_REPO="$FLAKE"
            CONFIG="$HOST-bootstrap"
            DEVICE="/dev/$DISK"
            echo "Host seed found for $HOST (from scripts/prepare-host.sh)."
            if [ ! -b "$DEVICE" ] || [ "$DEVICE" = "$SEED_DISK" ]; then
              echo "ERROR: target disk $DEVICE is missing or is the installer stick."
              lsblk -d -o NAME,SIZE,MODEL,TRAN
              exit 1
            fi
            echo ""
            echo "  Configuration: $CONFIG from $GIT_REPO"
            echo "  Target disk:   $DEVICE ($(lsblk -dno SIZE,MODEL "$DEVICE" | xargs))"
            echo ""
            echo "ALL DATA on $DEVICE will be erased. Installing in 30 seconds;"
            if read -r -t 30 -n 1 -p "press any key to abort... " _; then
              echo ""; echo "Aborted. Run /etc/nixos-install-helper.sh to start over."
              exit 0
            fi
            echo ""
            echo "Waiting for network..."
            for _ in $(seq 1 60); do
              curl -fsS -o /dev/null --max-time 5 https://github.com && break
              sleep 2
            done
          fi

          if ! $SEEDED; then
          read -p "Run hardware burn-in first? Recommended for new/used hardware (yes/no): " burnin
          if [ "$burnin" = "yes" ]; then
            read -p "Burn-in duration in minutes (default 240 = 4h): " duration
            duration="''${duration:-240}"
            /etc/hw-burnin.sh "$duration"
            echo ""
            echo "Burn-in complete. Continuing to installation..."
            echo ""
          fi

          echo "Git repository URL (e.g., github:username/nixos):"
          read -p "> " GIT_REPO

          echo ""
          echo "Fetching available configurations from $GIT_REPO..."

          # Get list of nixosConfigurations from the flake
          CONFIGS=$(nix --experimental-features "nix-command flakes" flake show --json "$GIT_REPO" 2>/dev/null | \
            jq -r '.nixosConfigurations | keys[]' 2>/dev/null | \
            grep -v "^installer$" | \
            sort)
          # Staged install: offer the <host>-bootstrap configs first (small,
          # fully cached base system; scripts/enroll-host.sh builds the full
          # config afterwards from latitude). Full configs still work.
          CONFIGS=$( { grep -- '-bootstrap$' <<< "$CONFIGS" || true; grep -v -- '-bootstrap$' <<< "$CONFIGS" || true; } )

          if [ -z "$CONFIGS" ]; then
            echo "ERROR: Could not fetch configurations from $GIT_REPO"
            echo "Make sure the repository is accessible and contains nixosConfigurations"
            exit 1
          fi

          echo ""
          echo "Available configurations:"
          echo "  (<host>-bootstrap = staged install, recommended: small base system,"
          echo "   then bootstrap-join on the host and scripts/enroll-host.sh from a fleet host)"
          i=1
          declare -a config_array
          while IFS= read -r config; do
            config_array[$i]="$config"
            echo "  $i) $config"
            ((i++))
          done <<< "$CONFIGS"

          max_choice=$((i-1))
          echo ""
          read -p "Select configuration (1-$max_choice): " choice

          if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$max_choice" ]; then
            echo "Invalid choice"
            exit 1
          fi

          CONFIG="''${config_array[$choice]}"

          echo ""
          echo "Available disks:"
          lsblk -d -o NAME,SIZE,TYPE | grep disk
          echo ""
          read -p "Enter device to install to (e.g., sda, nvme0n1): " DEVICE

          DEVICE="/dev/$DEVICE"

          echo ""
          echo "WARNING: This will ERASE ALL DATA on $DEVICE"
          echo "Git Repository: $GIT_REPO"
          echo "Configuration: $CONFIG"
          read -p "Continue? (yes/no): " confirm

          if [ "$confirm" != "yes" ]; then
            echo "Installation cancelled"
            exit 0
          fi
          fi  # end of the interactive (unseeded) prompts

          echo ""
          echo "Partitioning disk with disko..."
          # Not `--flake "$GIT_REPO#$CONFIG" --arg device ...`: disko ignores
          # --arg with --flake, which silently left disko-config.nix's
          # /dev/sda default in place. The override file evaluates the
          # flake's layout itself and swaps in the chosen device.
          # destroy,format,mount is the current name for the deprecated
          # `--mode disko`; --yes-wipe-all-disks because the user already
          # confirmed above.
          sudo disko \
            --mode destroy,format,mount \
            --yes-wipe-all-disks \
            --argstr flakeRef "$GIT_REPO" \
            --argstr config "$CONFIG" \
            --argstr device "$DEVICE" \
            /etc/disko-device-override.nix

          if $SEEDED; then
            echo "Installing $HOST's pre-generated sops and SSH host keys..."
            seed_install_keys
          fi

          echo ""
          echo "Installing NixOS..."
          sudo nixos-install --flake "''${GIT_REPO}#''${CONFIG}" --no-root-passwd

          # Clone repo into scott's home on the installed system.
          # Skipped for pihole hosts (headless, no dev environment needed).
          if [[ "''${CONFIG}" != pihole* ]]; then
            echo ""
            echo "Cloning repository to ~/git/..."

            # Convert flake URL to https git URL
            if [[ "''${GIT_REPO}" == github:* ]]; then
              CLONE_URL="https://github.com/''${GIT_REPO#github:}"
            elif [[ "''${GIT_REPO}" == gitlab:* ]]; then
              CLONE_URL="https://gitlab.com/''${GIT_REPO#gitlab:}"
            else
              CLONE_URL="''${GIT_REPO}"
            fi

            REPO_NAME=$(basename "''${CLONE_URL%.git}")

            sudo nixos-enter --root /mnt -- mkdir -p /home/scott/git
            sudo nixos-enter --root /mnt -- git clone "''${CLONE_URL}" "/home/scott/git/''${REPO_NAME}"
            sudo nixos-enter --root /mnt -- chown -R scott:users /home/scott/git

            echo "Repository cloned to ~/git/''${REPO_NAME}"
          fi

          echo ""
          echo "Installation complete!"
          save_install_log
          if $SEEDED; then
            seed_wipe
            echo "Rebooting in 10 seconds; remove the stick. On first boot $HOST joins"
            echo "Tailscale and builds its full config by itself (bootstrap-autobuild)."
            sleep 10
            reboot
            exit 0  # reboot returns at once; don't fall into the unseeded messages
          fi
          if [[ "$CONFIG" == *-bootstrap ]]; then
            echo "Not a prepare-host.sh stick, so the keys aren't enrolled: after the reboot,"
            echo "log in as scott, run bootstrap-join, then scripts/enroll-host.sh ''${CONFIG%-bootstrap}"
            echo "from a fleet host (docs/installing.md)."
          fi
          echo "Install log: /var/log/nixos-install.log on the new system."
          if read -r -t 15 -n 1 -p "Rebooting in 15 seconds; press any key to stay in the installer... " _; then
            echo ""; echo "Not rebooting. Run 'reboot' when ready."
            exit 0
          fi
          echo ""
          reboot
        '';
        mode = "0755";
      };

      # Host-seed reader for unattended installs (scripts/prepare-host.sh)
      environment.etc."nixos-install-seed.sh".source = ./seed.sh;

      # Disk-layout wrapper used by the helper's disko step (see comment there)
      environment.etc."disko-device-override.nix".source = ./disko-device-override.nix;

      # Hardware burn-in test (CPU/RAM soak + SMART extended self-tests +
      # BMC hardware log check) — run before installing on new/used hardware.
      environment.etc."hw-burnin.sh" = {
        source = ./hw-burnin.sh;
        mode = "0755";
      };

      # Add welcome message with instructions
      services.getty.helpLine = ''

        ==========================================
        NixOS Automated Installer
        ==========================================

        To start installation, run:
          /etc/nixos-install-helper.sh
        It will offer to run the hardware burn-in first (CPU+RAM soak,
        SMART extended self-tests, BMC hardware log check — default 4h)
        before prompting for the git repo/host to install. To run burn-in
        standalone without installing anything, use it directly instead:
          /etc/hw-burnin.sh [duration_minutes]

        Manual installation (using git flake directly):
          1. Partition: disko --mode destroy,format,mount --argstr flakeRef <repo> --argstr config <config> --argstr device /dev/sdX /etc/disko-device-override.nix
          2. Install: nixos-install --flake <repo>#<config>

        The installer will dynamically discover available configurations from your flake.
        WiFi: Pre-configured for JEN_ACRES network

        Unattended: a stick seeded by scripts/prepare-host.sh installs its
        host after a 30 s countdown, with keys pre-enrolled; the host then
        builds its full config on first boot.

      '';

      # Auto-login on tty1 and launch the install script immediately. The
      # ISO profile's "nixos" user wins over this mkDefault; the helper
      # re-executes itself under sudo, so either works.
      services.getty.autologinUser = lib.mkDefault "root";
      programs.bash.loginShellInit = ''
        if [ "$(tty)" = "/dev/tty1" ]; then
          /etc/nixos-install-helper.sh
        fi
      '';

      # Enable SSH for remote installation
      services.openssh = {
        enable = true;
        settings.PermitRootLogin = "yes";
      };

      # Set root password for ISO (change after install)
      # Override the base installer config's initialHashedPassword to eliminate warning
      users.users.root = {
        initialPassword = "nixos";
        initialHashedPassword = lib.mkOverride 50 null;
      };

      networking.hostName = "nixos-installer";
    })
  ];
}
