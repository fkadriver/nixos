{ inputs, ... }@flakeContext:
# Stage-1 "bootstrap" system for a staged install (see docs/installing.md).
#
# The installer ISO installs `<host>-bootstrap` (generated per host in
# flake.nix): the host's own hardware.nix plus this module. Everything here
# is small and in the public binary cache, so the install never builds
# anything big inside the ISO's RAM disk (the airbook's first install died
# compiling orca-slicer there). It deliberately includes the pieces the full
# build needs as a *build environment*:
#   - Tailscale, joined interactively by `bootstrap-join`, so the nas01
#     cache proxy (:8383) and peers are reachable
#   - sops-nix + Bitwarden, so once scripts/enroll-host.sh has added this
#     host's age key, a rebuild delivers id_ed25519_legacy, which peer
#     substitution needs
#   - distributed-builds, so the final build fetches fleet-built paths from
#     peers and offloads big builds to latitude/vm01
# The host's full config replaces all of this in enroll-host.sh's last step,
# or, for a stick seeded by scripts/prepare-host.sh, in bootstrap-autobuild
# below, which needs no login or second machine at all.
{ config, lib, pkgs, ... }:
let
  host = config.networking.hostName;
  pubKeyFile = "/var/lib/sops-nix/key.pub";
  # Created by the installer when it installed pre-enrolled keys from a
  # prepare-host.sh seed; removed once the full config is switched to.
  autobuildMarker = "/var/lib/bootstrap/autobuild";

  bootstrapJoin = pkgs.writeShellScriptBin "bootstrap-join" ''
    set -euo pipefail
    echo "=== Joining the tailnet as ${host} (tag:device) ==="
    echo "Open the login URL below on another device and approve it."
    # sudo tailscale is NOPASSWD for scott (user-scott.nix).
    sudo tailscale up --ssh --accept-routes --advertise-tags=tag:device --hostname=${host}
    echo
    echo "Joined. This host's sops age public key:"
    cat ${pubKeyFile}
    echo
    if [ -e ${autobuildMarker} ]; then
      # Seeded install: keys are already enrolled, so just (re)start the
      # build that was waiting for Tailscale.
      echo "Keys were pre-enrolled; starting bootstrap-autobuild."
      sudo systemctl start --no-block bootstrap-autobuild
      echo "Follow it with: journalctl -fu bootstrap-autobuild"
    else
      echo "Next, on any enrolled fleet host (e.g. latitude, vm01):"
      echo "  ~/git/nixos/scripts/enroll-host.sh ${config.networking.hostName}"
    fi
  '';
in
{
  imports = [
    inputs.self.nixosModules.common
    inputs.self.nixosModules.user-scott
    inputs.self.nixosModules.wireless
    inputs.self.nixosModules.bitwarden
    inputs.self.nixosModules.bitwarden-scott
    inputs.self.nixosModules.distributed-builds
  ];

  config = {
    system.nixos.label = "bootstrap";

    # Standard disko layout (modules/disko-config.nix), forced here so the
    # bootstrap boots even on hosts whose hardware.nix still mounts the old
    # install by UUID. enroll-host.sh refuses to switch such a host to its
    # full config until that hardware.nix is fixed too.
    fileSystems."/" = lib.mkForce {
      device = "/dev/mapper/main_vg-root";
      fsType = "ext4";
      options = [ "noatime" ];
    };
    fileSystems."/boot" = lib.mkForce {
      device = "/dev/disk/by-label/NIXBOOT";
      fsType = "vfat";
      options = [ "fmask=0077" "dmask=0077" ];
    };
    swapDevices = lib.mkForce [ { device = "/dev/mapper/main_vg-swap"; } ];
    boot.initrd.kernelModules = [ "dm-snapshot" ];
    # The disko layout is always EFI; some hosts (vm01) set the loader in
    # default.nix rather than hardware.nix.
    boot.loader.systemd-boot.enable = lib.mkDefault true;
    boot.loader.efi.canTouchEfiVariables = lib.mkDefault true;

    # sops-nix generates the age key at activation (its generate-age-key
    # step runs even while decryption still fails, before enrollment).
    # Publish the public half world-readable so enroll-host.sh can read it
    # without sudo.
    sops.age.generateKey = true;
    system.activationScripts.bootstrapAgePubkey = lib.stringAfter [ "generate-age-key" ] ''
      if [ -f ${config.sops.age.keyFile} ]; then
        ${pkgs.age}/bin/age-keygen -y ${config.sops.age.keyFile} > ${pubKeyFile}.tmp
        chmod 644 ${pubKeyFile}.tmp
        mv ${pubKeyFile}.tmp ${pubKeyFile}
      fi
    '';

    # Same as the fleet: sshd on loopback, key auth. It also creates the
    # /etc/ssh host key that Tailscale SSH presents and the full config
    # keeps, so enroll-host.sh can pin it in distributed-builds.nix.
    services.openssh = {
      enable = true;
      listenAddresses = [ { addr = "127.0.0.1"; port = 22; } ];
      settings.PasswordAuthentication = false;
    };

    environment.systemPackages = [ bootstrapJoin pkgs.age pkgs.git ];

    # Seeded (unattended) install: on first boot, wait for Tailscale (joined
    # by tailscaled-autoconnect with the Bitwarden auth key, which decrypts
    # because the installer pre-placed the age key) and for Bitwarden's SSH
    # keys, then build and switch to the full config and reboot into it.
    # Output also goes to the console so the screen shows progress.
    systemd.services.bootstrap-autobuild = {
      description = "Build and switch to the full ${host} config (seeded install)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "tailscaled.service" "bitwarden-secrets-sync.service" ];
      unitConfig = {
        ConditionPathExists = autobuildMarker;
        # The full config doesn't define this unit; keep it running through
        # the switch so it can reboot afterwards.
        X-StopOnRemoval = false;
      };
      restartIfChanged = false;
      path = [
        config.system.build.nixos-rebuild config.nix.package
        config.services.tailscale.package pkgs.git pkgs.util-linux pkgs.coreutils pkgs.systemd
      ];
      environment.HOME = "/root";
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
      script = ''
        log() { echo "[bootstrap-autobuild] $*"; }
        log "Seeded install of ${host}: waiting for Tailscale"
        n=0
        key=/run/bitwarden-secrets/tailscale_auth_key
        until tailscale status --peers=false >/dev/null 2>&1; do
          # tailscaled-autoconnect isn't ordered after bitwarden-secrets-sync,
          # so on first boot it usually runs before the key file exists and
          # gives up. Join with the key ourselves once it's there.
          if [ -s "$key" ]; then
            tailscale up --auth-key="file:$key" --ssh --accept-routes --hostname=${host} \
              || log "tailscale up with the Bitwarden auth key failed; retrying"
          fi
          n=$((n + 1))
          if [ "$n" -eq 30 ]; then
            log "Tailscale still isn't up after 5 min (auth key expired or missing?)."
            log "Log in as scott and run bootstrap-join; this build continues once it's up."
          fi
          sleep 10
        done
        log "On the tailnet as $(tailscale status --json | ${pkgs.jq}/bin/jq -r .Self.DNSName)"

        # Peer substitution needs id_ed25519_legacy from Bitwarden; without it
        # the build still works, just with fewer caches.
        for _ in $(seq 1 60); do
          [ -s /home/scott/.ssh/id_ed25519_legacy ] && break
          sleep 10
        done
        [ -s /home/scott/.ssh/id_ed25519_legacy ] \
          || log "Bitwarden SSH keys haven't arrived; building without fleet peers"

        repo=/home/scott/git/nixos
        if [ -d "$repo/.git" ]; then
          runuser -u scott -- git -C "$repo" pull -q --ff-only
        else
          runuser -u scott -- git clone -q https://github.com/fkadriver/nixos "$repo"
        fi
        log "Building ${host} at $(runuser -u scott -- git -C "$repo" log --oneline -1)"
        nixos-rebuild switch --flake "$repo#${host}"
        rm -f ${autobuildMarker}
        log "Switched to the full ${host} config; rebooting in 10 s"
        sleep 10
        systemctl reboot
      '';
    };

    services.getty.helpLine = ''

      ==========================================
      ${host}: bootstrap stage (not the full config yet)
      ==========================================
      Installed from a prepare-host.sh stick? Then nothing to do: it builds
      the full config by itself (journalctl -fu bootstrap-autobuild).
      Otherwise:
      1. Log in as scott and run:   bootstrap-join
         (joins Tailscale; open the URL it prints)
      2. Then on any enrolled fleet host (latitude, vm01, ...) run:
            ~/git/nixos/scripts/enroll-host.sh ${host}
         (adds this host's age key, then builds the full config)
    '';
  };
}
