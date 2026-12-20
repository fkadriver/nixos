{ inputs, ... }@flakeContext:
# vm02 — Shuttle Zingbox GL014G128W10 (Celeron N4000, 2 cores, 4 GB, 128 GB
# SSD). Was log01 (syslog + Wazuh) until 2026-12; Wazuh moved to vm01 and
# this box became a general-purpose service host:
#   - backup Pi-hole DNS on 192.168.10.11 (replaced the Pi 3B pihole02;
#     pihole01 on .10 stays primary)
#   - LAN syslog bridge + goflow2 NetFlow (modules/syslog-bridge.nix), kept on
#     log01's IP 192.168.10.22 so OPNsense needed no change
#   - 3D printer cameras: two Poly Studio P5 USB webcams via go2rtc
#     (modules/camera-streams.nix)
# Future options (not set up): Mainsail/Moonraker for the Ender-3 V3 KE (see
# the ender3-v3-ke-klipper-upgrade repo), Obico failure detection (heavy for
# this CPU), PoE camera streams/NVR through the same go2rtc (Frigate would
# want more RAM; the N4000's UHD 600 does VAAPI decode).
let
  nixosModule = { config, lib, pkgs, ... }: {
    imports = [
      ./hardware.nix
      inputs.self.nixosModules.common
      inputs.self.nixosModules.bitwarden
      inputs.self.nixosModules.nut-client
      inputs.self.nixosModules.bitwarden-scott
      inputs.self.nixosModules.tsauth
      inputs.self.nixosModules.borg-backup
      inputs.self.nixosModules.vscode-server
      inputs.self.nixosModules.wazuh-agent
      inputs.self.nixosModules.smart-monitor
      inputs.self.nixosModules.disk-usage-monitor
      inputs.self.nixosModules.user-scott
      inputs.self.nixosModules.fwupd
      inputs.self.nixosModules.distributed-builds
      inputs.self.nixosModules.shutdown-listener
      inputs.self.nixosModules.syslog-bridge
      inputs.self.nixosModules.pihole
      inputs.self.nixosModules.camera-streams
      inputs.self.nixosModules.git-repos
      inputs.home-manager.nixosModules.home-manager
      (inputs.self.homeConfigurations.scott).nixosModule
    ];

    config = {
      # On the closet UPS; vm01 is the NUT server (stays up, cuts power last).
      services.nutClient.enable = true;
      # Wake-on-LAN (magic packet only) so vm01's ups-endgame can wake this
      # box if it shut down but the UPS outlets never cycled (2026-12-04).
      # Also needs WoL on in the BIOS, and ErP off.
      networking.interfaces.eno1.wakeOnLan.enable = true;

      # Force enp2s0 (the spare Realtek NIC, no cable) down at every network
      # start, so a cable plugged into the wrong switch port can't silently
      # join the network. Same approach as nas01's eno2.
      networking.localCommands = ''
        ${pkgs.iproute2}/bin/ip link set enp2s0 down 2>/dev/null || true
      '';

      services.shutdownListener.enable = true;

      services.wazuh-agent = {
        enable = true;
        manager = "wazuh.warthog-royal.ts.net";
        enrollmentPasswordFile = "/run/bitwarden-secrets/wazuh_agent_enrollment_password";
      };

      home-manager.useGlobalPkgs = true;
      home-manager.useUserPackages = true;

      # Static addressing (was DHCP as log01): a DNS server shouldn't depend
      # on DHCP. .22 is log01's old reservation (syslog/NetFlow target in
      # OPNsense), .11 is the backup DNS address OPNsense hands out (pihole02's
      # old IP), so neither needed an OPNsense change.
      networking = {
        hostName = "vm02";
        useDHCP = false;
        interfaces.eno1.ipv4.addresses = [
          { address = "192.168.10.22"; prefixLength = 24; }
          { address = "192.168.10.11"; prefixLength = 24; }
        ];
        defaultGateway = { address = "192.168.10.1"; interface = "eno1"; };
      };

      # ── Backup Pi-hole (modules/pihole.nix) ───────────────────────────────
      # Answers on every address, but blocked/host replies use .11, the
      # address clients know it by.
      # DNSSEC validation back ON here only (2026-12-20 test). modules/pihole.nix turned it
      # off on both Pi-holes while the T-Mobile gateway intercepted port-53 DNS; since the
      # DoT forwarder carries DNSSEC data again, vm02 is the canary and pihole01 stays off.
      # Revert by deleting this line (the module default is false).
      services.pihole-ftl.settings.dns.dnssec = true;

      services.pihole-ftl.settings.dns.reply = {
        host     = { force4 = true; IPv4 = "192.168.10.11"; };
        blocking = { force4 = true; IPv4 = "192.168.10.11"; };
      };
      # Pi-hole's own DNS query log goes into the bridge's "remote" ruleset
      # like pihole01's (filed as /var/log/remote/vm02/pihole-dns.log for
      # Wazuh, relayed to nas01). Tag/freshStartTail as in pihole-pi.nix.
      services.rsyslogd.extraConfig = lib.mkAfter ''
        module(load="imfile" Mode="inotify")
        input(type="imfile"
          File="/var/log/pihole/pihole.log"
          Tag="pihole-dns:"
          Facility="local3"
          Severity="info"
          freshStartTail="on"
          reopenOnTruncate="on"
          ruleset="remote")
      '';

      # ── Syslog bridge + NetFlow (modules/syslog-bridge.nix) ───────────────
      services.syslogBridge.enable = true;
      # goflow2-netflow is the compose checkout goflow2-docker runs from.
      services.gitRepos = {
        enable = true;
        repos = [ "goflow2-netflow" "nixos" ];
      };

      # ── Printer cameras (modules/camera-streams.nix) ──────────────────────
      # Two Poly Studio P5 USB webcams (095d:9296), by serial so they keep
      # their names whichever USB port they're in. Not yet mounted or aimed
      # (2026-12-14); rename the streams (e.g. printer-front/printer-side)
      # once it's clear which is which. 1080p MJPEG; they also do 1440p.
      services.cameraStreams = {
        enable = true;
        usbCameras = {
          # 224203405: intact.
          cam-224203405.device = "/dev/v4l/by-id/usb-Polycom_Inc._Poly_Studio_P5_webcam_224203405-video-index0";
          # 214418849: broken base (stand), works fine; irrelevant once it sits
          # in a printed mount (Scott, 2026-12-14).
          cam-214418849.device = "/dev/v4l/by-id/usb-Polycom_Inc._Poly_Studio_P5_webcam_214418849-video-index0";
        };
      };

      # SSH access (headless server)
      services.openssh = {
        enable = true;
        settings.PasswordAuthentication = false;
      };

      systemd.tmpfiles.rules = [
        "d /root/.ssh 0700 root root -"
      ];

      # Borg backup to nas01. The repo was renamed from log01 on 2026-12-16
      # (history carried over; borg-backup.nix sets
      # BORG_RELOCATED_REPO_ACCESS_IS_OK=yes for the move).
      # Passphrase comes from bitwarden-scott.nix -> /run/bitwarden-secrets/borg_passphrase
      services.borg-backup = {
        enable = true;
        repository = "ssh://scott@nas01.warthog-royal.ts.net/pool/borg/vm02";
        paths = [ "/home" "/var/log" ];
        encryption.passphraseFile = "/run/bitwarden-secrets/borg_passphrase";
        sshKeyFile = "/home/scott/.ssh/id_ed25519_legacy";
      };

      system = {
        stateVersion = "25.11";
        nixos.label = "vm02";
      };
    };
  };
in
inputs.nixpkgs.lib.nixosSystem {
  modules = [
    nixosModule
  ];
  system = "x86_64-linux";
}
