{ inputs, ... }@flakeContext:
let
  # Logs container state/restart-count for unifi-controller and unifi-db so
  # Wazuh can alert if the stack goes down or starts restart-looping.
  unifiDockerStatusScript = pkgs: pkgs.writeShellScript "unifi-docker-status" ''
    LOG=/var/log/unifi-docker-status.log
    for name in unifi-controller unifi-db; do
      state=$(${pkgs.docker}/bin/docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null)
      if [ -z "$state" ]; then
        echo "$(date '+%b %d %H:%M:%S') vm01 unifi-docker-status: container=$name status=MISSING" >> "$LOG"
        continue
      fi
      restarts=$(${pkgs.docker}/bin/docker inspect -f '{{.RestartCount}}' "$name" 2>/dev/null)
      if [ "$state" != "running" ]; then
        echo "$(date '+%b %d %H:%M:%S') vm01 unifi-docker-status: container=$name status=DOWN state=$state restarts=$restarts" >> "$LOG"
      else
        echo "$(date '+%b %d %H:%M:%S') vm01 unifi-docker-status: container=$name status=OK state=$state restarts=$restarts" >> "$LOG"
      fi
    done
  '';

  nixosModule = { config, lib, pkgs, options, tsDockerSidecarStart, ... }: {
    imports = [
      ./hardware-configuration.nix
      inputs.home-manager.nixosModules.home-manager
      (inputs.self.homeConfigurations.scott).nixosModule
      inputs.self.nixosModules.common
      inputs.self.nixosModules.bitwarden
      inputs.self.nixosModules.nut-server
      inputs.self.nixosModules.bitwarden-scott
      inputs.self.nixosModules.tsauth
      inputs.self.nixosModules.borg-backup
      inputs.self.nixosModules.vscode-server
      inputs.self.nixosModules.user-scott
      inputs.self.nixosModules.pi-builder
      inputs.self.nixosModules.distributed-builds
      inputs.self.nixosModules.deploy-pihole
      inputs.self.nixosModules.wazuh-agent
      inputs.self.nixosModules.smart-monitor
      inputs.self.nixosModules.disk-usage-monitor
      inputs.self.nixosModules.fwupd
      inputs.self.nixosModules.shutdown-listener
      inputs.self.nixosModules.closet-display
      inputs.self.nixosModules.wazuh-server
    ];

    config = {
      # Closet UPS USB cable is here (moved back from nas01 2026-12-03, see
      # modules/nut-server.nix). upsmon primary that stays up on the laptop
      # battery: on low battery the secondaries shut down, then ups-endgame
      # waits for nas01 (LAN IP) to go quiet and has the UPS cut its outlets
      # and restore them when mains returns.
      services.nutServer = {
        enable = true;
        killPower = true;
        stayUp = true;
        waitForOffline = [ "192.168.10.20" ]; # nas01
        # WoL fallback after an outage (needs WoL on in each BIOS, 2026-12-04).
        # nas01 isn't here: it boots on AC (iDRAC AcPwrRcvry On).
        wakeAfter = [
          "80:ee:73:e4:60:93" # vm02 (ex-log01) eno1
          "c4:65:16:a8:18:5b" # sands-bak01 eno1
        ];
      };

      # The battery holds ~9% of its design capacity (663/7236 mAh, 2026-12-03),
      # roughly 20-30 min. Enough to outlast the shutdown sequence. In a longer
      # outage vm01 deliberately does NOT power off: it runs until the battery
      # is flat. A clean poweroff leaves it off when AC returns (no power-on-AC
      # option in its BIOS), while a laptop whose battery died powers back on
      # when AC comes back, then runs NUT and ups-endgame's WoL for the rest.
      # upower with criticalPowerAction = "PowerOff" was removed 2026-12-04
      # for that reason (Scott). Cost: an unclean stop (journaled ext4,
      # docker), accepted.

      # The lid stays open (the panel is the closet display), but make sure a
      # closed lid never suspends it mid-outage (2026-12-04).
      services.logind.settings.Login = {
        HandleLidSwitch = "ignore";
        HandleLidSwitchExternalPower = "ignore";
        HandleLidSwitchDocked = "ignore";
      };

      # HA "Closet" dashboard full screen on the laptop panel (tty1).
      services.closetDisplay.enable = true;

      services.shutdownListener.enable = true;

      # Home-manager configuration
      home-manager.useGlobalPkgs = true;
      home-manager.useUserPackages = true;

      # Boot loader configuration
      boot.loader.systemd-boot.enable = true;
      # boot.loader.systemd-boot.configurationLimit = 2;
      boot.loader.efi.canTouchEfiVariables = true;

      # Allow nixos-rebuild --build-host localhost to build Pi configs locally over SSH loopback.
      services.openssh = {
        enable = true;
        listenAddresses = [{ addr = "127.0.0.1"; port = 22; }];
        settings.PasswordAuthentication = false;
        # no-root-login.nix sets PermitRootLogin no; root may still use its
        # build key from loopback (the only address sshd listens on here).
        extraConfig = ''
          Match Address 127.0.0.1,::1
            PermitRootLogin prohibit-password
        '';
      };

      # Root SSH key for --build-host localhost
      users.users.root.openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIKQAbdUJryCwtrqb9DvuMFZYvYrFj795KhiKTk0NEyC root@vm01"
      ];

      # Tell root's SSH to use the build key when connecting to localhost
      programs.ssh.extraConfig = ''
        Host localhost
          IdentityFile /root/.ssh/id_ed25519_build
          # Key pinned via programs.ssh.knownHosts.localhost (distributed-builds.nix)
          StrictHostKeyChecking yes
      '';

      services.wazuh-agent = {
        enable = true;
        manager = "wazuh.warthog-royal.ts.net";
        enrollmentPasswordFile = "/run/bitwarden-secrets/wazuh_agent_enrollment_password";
        extraLocalFiles = [
          { location = "/var/log/unifi-docker-status.log"; logFormat = "syslog"; }
          { location = "/home/scott/git/unifi_controller/unifi-config/logs/server.log"; logFormat = "syslog"; }
        ];
      };

      # Wazuh server stack (modules/wazuh-server.nix), moved here from log01
      # in 2026-12. Its tailnet node is still "wazuh", so agents need no change.
      services.wazuhServer.enable = true;

      # Add scott to wazuh group so ossec.log is readable for diagnostics
      users.users.scott.extraGroups = [ "wazuh" ];

      # Fallback DNS if both piholes are unreachable (build host must resolve to deploy piholes)
      services.resolved.settings.Resolve.FallbackDNS = [ "1.1.1.3" ];

      networking = {
        hostName = "vm01";
        networkmanager.enable = true;
        firewall = {
          allowedTCPPorts = [ 8080 8443 8880 8843 6789 ];
          allowedUDPPorts = [ 3478 10001 1900 ];
        };
      };

# Dell Latitude E7270 - Service Tag: 7NYTSF2

      # Immich library/uploads live on nas01 (/pool/photos, ZFS raidz1),
      # mounted here over NFS via Tailscale — replaces the old local
      # /mnt/immich USB drive (removed: it was failing and USB besides).
      # Postgres stays local (under the compose checkout, see immich-docker
      # below) since Postgres doesn't tolerate NFS-backed data directories.
      # No dedicated immich system user needed here — the compose checkout
      # lives under scott's home like unifi_controller below, and the actual
      # immich-server container process runs as PUID/PGID 991:989 (nas01's
      # immich uid/gid, which owns the exported files) regardless of which
      # host user invokes `docker compose`.
      # x-systemd.automount + noauto (not an eager boot-time mount): a plain
      # mount at boot raced Tailscale's MagicDNS — tailscaled.service being
      # "started" doesn't mean DNS is actually resolving yet, so the mount
      # failed with "Failed to resolve server ..." on a cold boot even with
      # x-systemd.after=tailscaled.service. Automount defers the real mount
      # attempt to first access (from immich-docker below), by which point
      # Tailscale has had time to settle — same pattern latitude already uses
      # for its own nas01 mounts. No idle-timeout: this is a server with a
      # continuously-running container, unlike latitude's on-demand laptop use.
      fileSystems."/mnt/nas01/immich-library" = {
        device = "nas01.warthog-royal.ts.net:/pool/photos";
        fsType = "nfs";
        options = [
          "x-systemd.automount"
          "noauto"
          "_netdev"
          "nofail"
          "hard"
          "timeo=30"
          "retrans=3"
          "x-systemd.requires=tailscaled.service"
          "x-systemd.after=tailscaled.service"
          "x-systemd.mount-timeout=30"
        ];
      };

      # Immich Docker Compose stack. Repo cloned manually as scott, same
      # convention as unifi_controller below:
      #   git clone git@github.com:fkadriver/immich-app.git ~/git/immich-app
      # .env (gitignored upstream, lives only on this host — never commit the
      # Tailscale AUTH_KEY or DB creds) needs UPLOAD_LOCATION=/mnt/nas01/immich-library,
      # DB_DATA_LOCATION=./postgres-vm01, PUID=991, PGID=989.
      systemd.services.immich-docker = {
        description = "Immich Docker Compose Stack";
        wantedBy = [ "multi-user.target" ];
        after = [ "bitwarden-secrets-sync.service" "docker.service" "network-online.target" ];
        wants = [ "network-online.target" ];
        requires = [ "bitwarden-secrets-sync.service" "docker.service" ];
        # RequiresMountsFor belongs in [Unit], not [Service] — it was
        # silently ignored under serviceConfig, which is why this service
        # started (and finished) before the NFS mount even attempted on the
        # last boot, instead of waiting for it.
        unitConfig.RequiresMountsFor = "/mnt/nas01/immich-library";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          WorkingDirectory = "/home/scott/git/immich-app";
          ExecStart = tsDockerSidecarStart;
          ExecStop = "${pkgs.docker}/bin/docker compose down";
        };
      };

      # Local UniFi Network API account (limited-role, local-only user created
      # in Settings > Admins) used by bin/unifi-api in the unifi_controller
      # repo. Standalone/self-hosted Network Application has no UniFi OS
      # layer, so the X-API-KEY Integration API isn't available here — this
      # is the legacy session-login local API instead.
      services.bitwarden.secrets.unifi_api_username = {
        name = "unifi_api_username";
        itemId = "27592c71-0a84-46d9-903f-b4ee01062999"; # BW_Name: ClaudeAPI
        field = "username";
        mode = "0400";
        owner = "scott";
      };
      services.bitwarden.secrets.unifi_api_password = {
        name = "unifi_api_password";
        itemId = "27592c71-0a84-46d9-903f-b4ee01062999"; # BW_Name: ClaudeAPI
        field = "password";
        mode = "0400";
        owner = "scott";
      };

      # Unifi Docker Compose stack
      systemd.services.unifi-docker = {
        description = "Unifi Docker Compose Stack";
        wantedBy = [ "multi-user.target" ];
        after = [ "bitwarden-secrets-sync.service" "docker.service" "network-online.target" ];
        wants = [ "network-online.target" ];
        requires = [ "bitwarden-secrets-sync.service" "docker.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          WorkingDirectory = "/home/scott/git/unifi_controller";
          ExecStart = tsDockerSidecarStart;
          ExecStop = "${pkgs.docker}/bin/docker compose down";
        };
      };

      # Container health check for Wazuh (see wazuh-agent extraLocalFiles above)
      systemd.services.unifi-docker-status = {
        description = "Log UniFi docker container health for Wazuh";
        after = [ "unifi-docker.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = unifiDockerStatusScript pkgs;
        };
      };
      systemd.timers.unifi-docker-status = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5min";
          OnUnitActiveSec = "10min";
          Persistent = true;
        };
      };

      # Renews the Tailscale HTTPS cert for the UniFi controller. Runs as
      # scott (not root): `sudo tailscale set --operator=scott` was run
      # once on vm01 so `tailscale cert` works without root, and scott is
      # in the docker group for the keystore re-import. The script itself
      # is a no-op unless the cert actually changed (see renew-cert.sh).
      systemd.services.unifi-cert-renew = {
        description = "Renew Tailscale HTTPS cert for UniFi controller";
        after = [ "unifi-docker.service" "tailscaled.service" ];
        requires = [ "unifi-docker.service" ];
        path = [ pkgs.docker pkgs.tailscale ];
        serviceConfig = {
          Type = "oneshot";
          User = "scott";
          WorkingDirectory = "/home/scott/git/unifi_controller";
          ExecStart = "${pkgs.bash}/bin/bash /home/scott/git/unifi_controller/renew-cert.sh";
        };
      };
      systemd.timers.unifi-cert-renew = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "10min";
          OnCalendar = "weekly";
          Persistent = true;
        };
      };

      # Borg backup to nas01
      # Passphrase comes from bitwarden-scott.nix -> /run/bitwarden-secrets/borg_passphrase
      services.borg-backup = {
        enable = true;
        repository = "ssh://scott@nas01.warthog-royal.ts.net/pool/borg/vm01";
        # /mnt/immich (old USB drive) removed. Immich's live Postgres data dir
        # (/home/scott/git/immich-app/postgres-vm01) is excluded: copying a
        # running cluster's files file-by-file isn't a restorable backup.
        # The database is covered instead by Immich's own nightly dump
        # (02:00, pg_dumpall → UPLOAD_LOCATION/backups, i.e. nas01's
        # /pool/photos/backups on ZFS, picked up offsite by IDrive360 via
        # sands-bak01) — restore with Immich's documented dump-restore flow.
        paths = [ "/home" ];
        # Append to (not replace) the module's default cache/node_modules
        # excludes — setting the option directly would drop them.
        exclude = options.services.borg-backup.exclude.default ++ [
          "/home/scott/git/immich-app/postgres-vm01"
        ];
        encryption.passphraseFile = "/run/bitwarden-secrets/borg_passphrase";
        sshKeyFile = "/home/scott/.ssh/id_ed25519_legacy";
      };

      system = {
        stateVersion = "25.11";
        nixos.label = "vm01";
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
