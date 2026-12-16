{ inputs, ... }@flakeContext:
let
  # smartd + wazuh-smart-status are now provided fleet-wide by
  # modules/smart-monitor.nix (imported above) — was nas01-only inline here.

  # Checks each borg repo's index mtime; logs OK or STALE for Wazuh.
  # Retired repos that no host writes to anymore are skipped (they'd log
  # STALE forever). airbook-darwin: the macOS-era airbook repo, last written
  # 2026-11-18, kept only as a cold copy — delete it if pool space runs low
  # (see docs/nas01.md).
  retiredBorgRepos = [ "airbook-darwin" ];
  borgStatusScript = pkgs: pkgs.writeShellScript "borg-status" ''
    LOG=/var/log/borg-status.log
    REPOS_DIR=/pool/borg
    STALE_HOURS=48
    RETIRED=" ${builtins.concatStringsSep " " retiredBorgRepos} "
    if [ ! -d "$REPOS_DIR" ]; then
      echo "$(date '+%b %d %H:%M:%S') nas01 borg-status: ERROR repos_dir not found" >> "$LOG"
      exit 0
    fi
    for repo in "$REPOS_DIR"/*/; do
      [ -d "$repo" ] || continue
      host=$(basename "$repo")
      case "$RETIRED" in *" $host "*) continue ;; esac
      mod=$(${pkgs.coreutils}/bin/stat -c "%Y" "$repo"index.* 2>/dev/null | sort -n | tail -1)
      if [ -z "$mod" ]; then
        echo "$(date '+%b %d %H:%M:%S') nas01 borg-status: host=$host status=NOINDEX" >> "$LOG"
        continue
      fi
      now=$(${pkgs.coreutils}/bin/date +%s)
      age_h=$(( (now - mod) / 3600 ))
      if [ "$age_h" -ge "$STALE_HOURS" ]; then
        status=STALE
      else
        status=OK
      fi
      echo "$(date '+%b %d %H:%M:%S') nas01 borg-status: host=$host status=$status age_hours=$age_h" >> "$LOG"
    done
  '';

  nixosModule = { config, lib, pkgs, tsDockerSidecarStart, ... }: {
    imports = [
      ./hardware.nix
      ./syncthing.nix
      inputs.self.nixosModules.common
      inputs.self.nixosModules.bitwarden
      inputs.self.nixosModules.bitwarden-scott
      inputs.self.nixosModules.borg-backup
      inputs.self.nixosModules.vscode-server
      inputs.self.nixosModules.tsauth
      inputs.self.nixosModules.wazuh-agent
      inputs.self.nixosModules.smart-monitor
      inputs.self.nixosModules.disk-usage-monitor
      inputs.self.nixosModules.user-scott
      inputs.self.nixosModules.syncthing-declarative
      inputs.self.nixosModules.fwupd
      inputs.self.nixosModules.nix-cache-proxy
      inputs.self.nixosModules.distributed-builds
      inputs.self.nixosModules.shutdown-listener
      inputs.self.nixosModules.nut-client
      inputs.self.nixosModules.opnsense-backup
      inputs.home-manager.nixosModules.home-manager
      (inputs.self.homeConfigurations.scott).nixosModule
    ];

    config = {
      services.shutdownListener.enable = true;

      # Closet UPS: upsmon secondary of vm01 (the USB cable was here
      # 2026-11-30 to 12-03 and went back to vm01 after the driver kept going
      # stale; see modules/nut-server.nix). On low battery nas01 shuts down
      # with the others; vm01 waits for it to go quiet before the UPS cuts
      # power. BIOS AC power recovery set to On 2026-12-03 (iDRAC job
      # JID_963418889138, applied at the 2026-12-03 16:38 boot), so it boots when the
      # outlets come back.
      services.nutClient.enable = true;
      # Nightly off-box copy of the OPNsense config (modules/opnsense-backup.nix).
      services.opnsenseBackup.enable = true;

      # iDRAC by name for the idrac-nas01 alias. The Pi-holes have it too, but
      # systemd-resolved doesn't send single-label names to DNS (and MagicDNS is
      # the global resolver here), so it never resolved on nas01 (2026-12-03).
      # /etc/hosts also works while the Pi-holes are down in an outage.
      networking.hosts."192.168.10.19" = [ "idrac-nas01" ];

      # nas01 is headless (SSH/VNC-only, no console login or SDDM session), so
      # vscode-server.nix's PAM auto-unlock (wired to "login"/"sddm") never
      # fires here. Every SSH session then tries to prompt gnome-keyring to
      # unlock, which fails immediately (no display) and spams the journal.
      services.gnome.gnome-keyring.enable = lib.mkForce false;

      home-manager.useGlobalPkgs = true;
      home-manager.useUserPackages = true;

      # NAS server aliases (moved from the Ubuntu-era standalone home-manager config)
      home-manager.users.scott = {
        programs.bash.shellAliases = {
          # Borg server overview (no passphrase needed — uses filesystem timestamps)
          borg-repos = ''echo "=== Borg Repos ===" && for repo in /pool/borg/*/; do host=$(basename "$repo"); last=$(stat -c "%y" "''${repo}"index.* 2>/dev/null | sort | tail -1 | cut -d'.' -f1); size=$(du -sh "''${repo}" 2>/dev/null | cut -f1); printf "%-20s %-8s %s\n" "$host" "''${size:--}" "''${last:-no backups}"; done'';

          # ZFS
          zs    = "zpool status";
          zsv   = "zpool status -v";
          zpl   = "zpool list";
          zl    = "zfs list";
          zla   = "zfs list -t all";
          zls   = "zfs list -t snapshot";
          zll   = "zfs list -o name,used,avail,refer,mountpoint";
          zc    = "zfs create -o compression=lz4";
          zd    = "zfs destroy";
          zdr   = "zfs destroy -r";

          # Temperature monitoring
          temps = ''echo '=== CPU Temps (°F) ===' && sensors -f 2>/dev/null | grep -E ':.*°F' || echo '(run: sudo sensors-detect)'; echo ""; echo '=== Drive Temps (°F) ==='; for d in /dev/sd?; do C=$(sudo smartctl -A "$d" 2>/dev/null | awk '/^[[:space:]]*19[04] /{print $10}' | head -1); if [ -n "$C" ]; then printf "%s: %d°F\n" "$d" "$((C * 9 / 5 + 32))"; else printf "%s: N/A\n" "$d"; fi; done; echo ""; echo '=== Server Closet Temp ==='; command -v closet-status >/dev/null 2>&1 && closet-status || echo '(closet-status not installed on this host)' '';

          # IDrive360 — agent runs on sands-bak01 (dedicated hardware), which
          # replaced the decommissioned nas01-backup VM (see docs/idrive360.md).
          idrive-start    = "ssh scott@sands-bak01.warthog-royal.ts.net sudo systemctl start idrive360cron";
          idrive-stop     = "ssh scott@sands-bak01.warthog-royal.ts.net sudo systemctl stop idrive360cron";
          idrive-restart  = "ssh scott@sands-bak01.warthog-royal.ts.net sudo systemctl restart idrive360cron";
        };
        programs.bash.initExtra = ''
          # Borg server functions — take hostname as argument
          # Usage: borg-ls latitude | borg-check vm01 | borg-unlock airbook.local
          # unalias first: shell-aliases.nix defines client-side borg-check/borg-unlock
          # aliases (ssh to nas01), which break these function definitions at parse time
          unalias borg-check borg-unlock 2>/dev/null
          BORG_REPOS=/pool/borg
          borg-ls()     { sudo borg list       "$BORG_REPOS/$1"; }
          borg-check()  { sudo borg check      "$BORG_REPOS/$1"; }
          borg-unlock() { sudo borg break-lock "$BORG_REPOS/$1"; }

          # IDrive360 agent status: sands-bak01 is dedicated hardware, not a
          # VM, so this just SSHes in and runs idrive360-agent-status.sh
          # (tracked in ~/git/idrive360, deployed to /usr/local/bin there).
          # unalias first: idrive-status used to be a home-manager shellAlias, and
          # nix-rebuild's `source ~/.bashrc` re-sources in the *same* shell (see
          # borg-check/borg-unlock above for the same issue) — a shell that's had
          # the old alias loaded since before this change would otherwise expand
          # it on this line and break the function definition at parse time.
          unalias idrive-status 2>/dev/null
          idrive-status() {
            ssh scott@sands-bak01.warthog-royal.ts.net /usr/local/bin/idrive360-agent-status.sh
          }
        '';
      };

      networking = {
        hostName = "nas01";
        # Required for ZFS pool import; arbitrary but must never change
        hostId = "9ede3d5d";
        networkmanager.enable = true;
        # eno2 is the second port of the onboard Broadcom BCM5720 LOM,
        # unused (no cable). Explicitly unmanaged + forced down so it can't
        # silently join the network if a cable is ever plugged in later —
        # NetworkManager would otherwise auto-DHCP any interface it sees.
        networkmanager.unmanaged = [ "eno2" ];
        firewall = {
          # NFS for LAN clients (exports restrict per-share access);
          # tailscale0 is trusted via modules/tailscale.nix
          allowedTCPPorts = [ 111 2049 4000 4001 20048 ];
          allowedUDPPorts = [ 111 2049 4000 4001 20048 ];
          interfaces."tailscale0".allowedTCPPorts = [ 8384 ];
        };
      };

      # Syncthing GUI reachable over Tailscale (firewall restricts 8384 to tailscale0)
      services.syncthing.guiAddress = lib.mkForce "0.0.0.0:8384";

      # Syncthing GUI basic-auth (browser login only — syncthingtray's API-key
      # access on latitude/airbook is unaffected). Password lives in Bitwarden
      # ("syncthing" item), not the Nix store — see syncthing-declarative.nix.
      services.bitwarden.secrets.syncthing_gui_password = {
        name = "syncthing_gui_password";
        itemId = "0a30616d-a1dc-458b-bfd9-b4b001113d39";  # BW_Name: syncthing
        field = "password";
        mode = "0400";
        owner = "scott";
      };

      # Private key for the iDRAC's "scott" local user (SSH-key-only login,
      # RSA because iDRAC8's old SSH stack rejects ed25519 — see the
      # idrac-nas01 alias in shell-aliases.nix). Declared here (not in the
      # fleet-wide bitwarden-scott.nix) since this key is only ever used from
      # nas01 itself. A copy also lives in secrets.yaml (sops) as an inert
      # backup, not actively deployed from there.
      services.bitwarden.sshKeys.idrac_nas01 = {
        user    = "scott";
        keyName = "idrac_nas01_rsa";
        itemId  = "684bb68a-20cf-4664-8f23-b4dd00e79c5e";  # BW_Name: iDRAC nas01 ssh
      };

      # LAN SSH fallback into sands-bak01 for when its Tailscale is broken
      # (2026-11-29: tailscaled wedged 23h, box unreachable until a physical
      # reboot). `tailscale ssh nas01`, then `ssh bak01-lan`. sands-bak01's
      # sshd only lets scott in from 192.168.10.20 with this one key (its
      # setup.sh step 19); its LAN address is a dnsmasq reservation on
      # OPNsense. Key in sops since nothing else uses it.
      sops.secrets."ssh/bak01_lan" = {
        owner = "scott";
        mode = "0400";
        path = "/home/scott/.ssh/id_ed25519_bak01_lan";
      };
      programs.ssh.extraConfig = ''
        Host bak01-lan
          HostName 192.168.10.24
          User scott
          IdentityFile /home/scott/.ssh/id_ed25519_bak01_lan
          IdentitiesOnly yes
      '';
      programs.ssh.knownHosts.sands-bak01-lan = {
        hostNames = [ "bak01-lan" "192.168.10.24" ];
        publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAj790WPJQKsPSMktgjaGNOhoSEWfH+KmU2ngTHJ8/SJ";
      };

      # In-band IPMI to the iDRAC8's management controller. Dell's iDRAC
      # Service Module (iSM) has no NixOS package (RPM/DEB-only, bundles a
      # kernel module built against specific distro kernels), so this
      # doesn't clear iDRAC's RAC0690 "Service Module not installed"
      # message or give in-band update/OS-name reporting — just local
      # sensor/SEL/power access via ipmitool.
      boot.kernelModules = [ "ipmi_si" "ipmi_devintf" "ipmi_msghandler" ];

      # iDRAC8's virtual console went "No Signal" partway through boot.
      # journalctl -k showed the kernel starting on the EFI GOP framebuffer
      # (simpledrm) then, ~1min later, mgag200 (the Matrox G200 chip iDRAC
      # itself uses for KVM/video capture) taking over and doing its own
      # modeset — a mode iDRAC's video-capture engine doesn't sync to
      # reliably. Blacklisting mgag200 keeps simpledrm driving the console
      # for the whole boot instead, which iDRAC displays fine (SSH/racadm
      # were unaffected either way — this is a physical/remote-KVM-only
      # symptom).
      boot.blacklistedKernelModules = [ "mgag200" ];

      # ZFS: pool "pool" (raidz1, 3x HGST 4TB) created on Ubuntu, re-imported here.
      # First boot after reinstall needs a manual `zpool import -f pool`.
      boot.supportedFilesystems = [ "zfs" ];
      boot.zfs.forceImportRoot = false;
      boot.zfs.extraPools = [ "pool" ];

      # Declarative layer for ZFS *datasets* (quota/compression) that
      # boot.zfs.extraPools doesn't cover — see the script's own header
      # comment. Run after any rebuild that adds/changes an entry in its
      # DATASETS table: sudo bash /etc/nas01-zfs/zfs-datasets.sh
      environment.etc."nas01-zfs/zfs-datasets.sh".source = ./zfs-datasets.sh;

      # Local bind mount (not NFS — this is the same host) so the native
      # wazuh-agent here can read pool/rsyslog's content at the path its
      # fleet-wide "default" group localfile already expects
      # (/var/log/remote/*/*.log — same path vm02's agent has always
      # used). The syslog-tailscale compose stack (below) bind-mounts the
      # same /pool/rsyslog directly too; both just point at the one
      # dataset, no conflict.
      #
      # x-systemd.requires=zfs-mount.service: systemd only orders this bind
      # after pool-rsyslog.mount, but ZFS datasets are mounted by
      # zfs-mount.service, not by mount units. So on boot the bind won the
      # race and captured the empty /pool/rsyslog directory on the root fs
      # (2026-11-17 reboot: bind 11:10:49, zfs-mount 11:11:02); wazuh-agent
      # then read an empty dir, and the collector would have written to /.
      fileSystems."/var/log/remote" = {
        device = "/pool/rsyslog";
        fsType = "none";
        options = [ "bind" "x-systemd.requires=zfs-mount.service" ];
      };

      # Universal fleet syslog collector — rsyslog + Tailscale sidecar,
      # reachable at syslog.warthog-royal.ts.net:5515 regardless of which
      # host actually runs it (currently here; see syslog-tailscale repo's
      # README for why and how to move it). Replaces log01 as the fixed
      # network target; vm02 (ex-log01) keeps a transitional receiver+relay for
      # devices not yet repointed (OPNsense, pihole) — see its default.nix.
      systemd.services.syslog-docker = {
        description = "Syslog Collector Docker Compose Stack";
        wantedBy = [ "multi-user.target" ];
        after = [ "bitwarden-secrets-sync.service" "docker.service" "network-online.target" ];
        # Docker is wanted, not required: at boot nas01's first dockerd start
        # times out waiting for containerd and systemd restarts it, and with
        # Requires that first failure failed this job for good. It happened on
        # both 2026-12-04 boots, so HA's and the fleet's syslog went uncollected
        # from 08:42 to 13:37. Instead wait for the daemon, and retry on failure.
        wants = [ "network-online.target" "docker.service" ];
        requires = [ "bitwarden-secrets-sync.service" ];
        unitConfig.RequiresMountsFor = "/var/log/remote";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStartPre = "${pkgs.bash}/bin/bash -c 'until ${pkgs.docker}/bin/docker info >/dev/null 2>&1; do sleep 3; done'";
          TimeoutStartSec = "10min";
          Restart = "on-failure";
          RestartSec = "30s";
          WorkingDirectory = "/home/scott/git/syslog-tailscale";
          ExecStart = tsDockerSidecarStart;
          ExecStop = "${pkgs.docker}/bin/docker compose down";
        };
      };

      # Move collector files idle for 14+ days out of the Wazuh-watched tree.
      # nas01's agent watches /var/log/remote/*/*.log and stops adding files at
      # its max_files cap; idle files (old container IDs, retired hosts) still
      # counted against it (301 of 938 untouched for 7 days on 2026-11-30). Wazuh
      # has already indexed them. _archive/<host>/<file> is one level deeper than
      # the wildcard, so it isn't watched; same dataset, so nothing is lost.
      # Appends rather than overwrites in case a file is archived more than once.
      systemd.services.rsyslog-archive-idle = {
        description = "Archive idle syslog collector files out of Wazuh's watch";
        unitConfig.RequiresMountsFor = "/var/log/remote";
        serviceConfig = {
          Type = "oneshot";
          UMask = "0027";
        };
        path = [ pkgs.findutils pkgs.coreutils ];
        script = ''
          cd /var/log/remote
          find . -mindepth 2 -maxdepth 2 -type f -name '*.log' -mtime +14 \
            -not -path './_archive/*' -print0 |
          while IFS= read -r -d "" f; do
            dest="_archive/''${f#./}"
            mkdir -p "$(dirname "$dest")"
            cat -- "$f" >> "$dest" && rm -- "$f"
          done
        '';
      };
      systemd.timers.rsyslog-archive-idle = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "daily";
          Persistent = true;
          RandomizedDelaySec = "1h";
        };
      };

      services.zfs.autoScrub.enable = true;
      services.zfs.trim.enable = true;
      services.zfs.zed = {
        enableMail = false;
        settings = {
          ZED_NOTIFY_VERBOSE = 1;
          ZED_SYSLOG_PRI = "daemon.notice";
        };
      };

      # WD 18TB drive — dropped off the SATA bus 2026-07, written off as
      # failing at the time; stress-tested clean under SpinRite and confirmed
      # healthy 2026-08-22 (see docs/nas01.md). The 5s device-timeout added
      # during the failing period was too tight for this drive's partition
      # table to settle at boot, so it silently failed to automount even
      # though the disk was fine — dropped back to systemd's default timeout.
      # Kept "nofail" as a no-cost safety net so boot never blocks on it.
      fileSystems."/mnt/wd18t_1" = {
        device = "/dev/disk/by-uuid/02d115cd-4e24-4dc9-adb9-7ea7ae4fdf20";
        fsType = "ext4";
        options = [ "nofail" ];
      };
      fileSystems."/mnt/wd18t_3" = {
        device = "/dev/disk/by-uuid/886e681a-20b4-40bb-a408-060e63c4efe5";
        fsType = "ext4";
        options = [ "nofail" ];
      };

      # SSH access (headless server; borg clients connect as scott)
      services.openssh = {
        enable = true;
        settings.PasswordAuthentication = false;
      };

      # sands-bak01's borg backup (see MIGRATION.md in the idrive360 repo)
      # connects directly over the LAN instead of through Tailscale, so it
      # doesn't depend on Tailscale being up - confirmed live (2026-09-25)
      # that a Tailscale outage would otherwise take the backup down with
      # it. Restricted to exactly `borg serve` on its own repo path
      # (borg's own recommended pattern for unattended backup keys) rather
      # than a normal login key - it doesn't need or get a shell.
      users.users.scott.openssh.authorizedKeys.keys = [
        ''command="borg serve --restrict-to-path /pool/borg/sands-bak01",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC+CNqMIqBbF/LsbhUIuoQS5M0AMZG+7UNfIe+X/tep1 sands-bak01-borg-lan''
      ];

      # nfs-server's unit PATH (set by the upstream NixOS module) lacks kmod,
      # so nfsdctl's internal `modprobe` call fails with "command not found"
      # on every start — which in turn fails its lockd/grace configuration
      # step and appears to wedge the kernel nfsd state on any restart-in-place
      # (as opposed to a fresh boot, where it's harmless — the modules are
      # already loaded by then). Surfaced 2026-09-17 while adding the
      # /pool/photos export below required restarting nfs-server, which then
      # needed a full reboot to un-wedge every NFS client. Fixing the PATH so
      # modprobe actually runs should let it configure cleanly without that.
      systemd.services.nfs-server.path = [ pkgs.kmod ];

      # NFS exports (LAN + Tailscale, same as Ubuntu-era /etc/exports)
      services.nfs.server = {
        enable = true;
        # Fixed ports so the firewall rules above cover NFSv3
        statdPort = 4000;
        lockdPort = 4001;
        mountdPort = 20048;
        # Default is 8. General headroom bump for the LAN/tailnet NFS
        # clients (SANS, photos shares, immich on vm01) — more server
        # threads for concurrent access, not tied to any one client.
        nproc = 16;
        exports = ''
          /pool/data    192.168.1.0/24(rw,sync,no_subtree_check,no_root_squash)

          # SANS course materials: LAN read-only, Tailscale read/write
          /pool/shares/SANS    192.168.0.0/16(sync,wdelay,hide,no_subtree_check,sec=sys,ro,secure,no_root_squash,no_all_squash)
          /pool/shares/SANS    100.64.0.0/10(sync,wdelay,hide,no_subtree_check,sec=sys,rw,secure,no_root_squash,no_all_squash)

          # Photos: Tailscale only
          /pool/shares/photos    100.64.0.0/10(sync,wdelay,hide,no_subtree_check,sec=sys,rw,secure,no_root_squash,no_all_squash)

          # Immich uploads (library/thumbs/encoded-video/profile/backups) for
          # the immich-docker stack running on vm01. NOT /pool/shares/photos —
          # that's the unrelated family-photos share above. Tailscale only,
          # matching the photos share; rw so vm01's compose stack (running as
          # PUID/PGID 991:989, this host's immich uid/gid) can write through it.
          # crossmnt (not hide): pool/photos/library is its own child ZFS
          # dataset mounted under pool/photos, and that's where the actual
          # library data lives — without crossmnt, NFS clients see an empty
          # stub at the pool/photos/library mountpoint instead of its content.
          /pool/photos    100.64.0.0/10(rw,sync,wdelay,crossmnt,no_subtree_check,sec=sys,secure,no_root_squash,no_all_squash)

          # nas01-backup migration (see MIGRATION.md in the idrive360 repo):
          # sands-bak01 replaces the nas01-backup VM's virtiofs shares of the
          # *full* /pool and /mnt (not just the narrower shares above) with
          # NFS. crossmnt so child ZFS datasets/mounts under each (including
          # /pool/borg) actually show up instead of empty stub dirs — this
          # is why the export is scoped to sands-bak01's single Tailscale IP
          # rather than the whole 100.64.0.0/10 tailnet range like the
          # shares above; it exposes far more than those do. ro, not rw —
          # unlike the old virtiofs share, IDrive360 only ever reads backup
          # source files; all its own state (locks/config/logs/device
          # profile) lives under /opt/IDrive360 on the client itself, never
          # under /pool or /mnt (confirmed against idrive360 repo's README).
          /pool    100.64.189.120/32(ro,sync,wdelay,crossmnt,no_subtree_check,sec=sys,secure,no_root_squash,no_all_squash)
          /mnt     100.64.189.120/32(ro,sync,wdelay,crossmnt,no_subtree_check,sec=sys,secure,no_root_squash,no_all_squash)

          # The idrive360 repo checkout, NFS-shared to sands-bak01 so it can
          # deploy idrive360-agent-status.sh from a live copy instead of its
          # own clone (see hosts/sands-bak01/setup.sh). ro + root_squash
          # (2026-11-17): sands-bak01 only reads it (edits and commits happen
          # on nas01), and root there only copies a world-readable script out.
          # This was previously only added at runtime via a manual `exportfs`
          # call, which a reboot/nfs-server restart silently wiped - now
          # declared here so it survives both.
          /home/scott/git/idrive360    100.64.189.120/32(ro,sync,wdelay,no_subtree_check,sec=sys,secure,root_squash,no_all_squash)

          # HA Green's native Backups feature (Settings > System > Storage, a
          # Backup-usage NFS share). Tailscale only, scoped to HA Green's single
          # Tailscale IP, same pattern as sands-bak01 above — deliberately NOT
          # routed over the LAN, since the HomeAssist VLAN is firewall-isolated
          # from Secure_Net (where this host lives) by design; going via
          # Tailscale sidesteps that isolation instead of punching a hole in it.
          # rw + no_root_squash: HA Core's backup process writes as root inside
          # its container.
          /pool/shares/ha-backups    100.114.4.66/32(rw,sync,wdelay,no_subtree_check,sec=sys,secure,no_root_squash,no_all_squash)
        '';
      };

      # immich user: owns /pool/photos (uid 991/gid 989), exported above for
      # vm01's immich-docker stack to mount over NFS. The docker compose stack
      # itself now runs on vm01, not here — see hosts/vm01/default.nix.
      users.groups.immich.gid = 989;
      users.users.immich = {
        isSystemUser = true;
        uid = 991;   # pinned: vm01's container runs as PUID/PGID 991:989
        group = "immich";
        home = "/home/users/immich";
      };

      # Borg server side: clients invoke borg over SSH as scott
      environment.systemPackages = with pkgs; [
        borgbackup
        hd-idle
        zfs
        ethtool
        ipmitool
      ];
      # Force eno2 down at every network start (belt-and-suspenders with
      # networkmanager.unmanaged above — doesn't survive a driver reload,
      # hence re-applied here rather than set once).
      networking.localCommands = ''
        ${pkgs.iproute2}/bin/ip link set eno2 down 2>/dev/null || true
      '';
      systemd.tmpfiles.rules = [
        "d /pool/borg 0750 scott users -"
        "d /pool/shares/ha-backups 0777 nobody nogroup -"
        "d /usr/local/bin 0755 root root -"
        "L+ /usr/local/bin/wazuh-zfs-pool-status - - - - ${pkgs.writeShellScript "wazuh-zfs-pool-status" (builtins.readFile ./wazuh-zfs-pool-status.sh)}"
      ];

      # Drive spindown. by-id paths instead of sdX (assignments shift on reboot).
      # ZFS pool drives: 30 min; borg drive: 10 min; OS SSD excluded (-i 0 default).
      systemd.services.hd-idle = {
        description = "Spin down idle hard drives";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = lib.concatStringsSep " " [
            "${pkgs.hd-idle}/bin/hd-idle"
            "-i 0"
            "-a /dev/disk/by-id/ata-HGST_HDS724040ALE640_PK1301PAJ2480X -i 1800"
            "-a /dev/disk/by-id/ata-HGST_HDS724040ALE640_PK2331PAJEL1NT -i 1800"
            "-a /dev/disk/by-id/ata-HGST_HDS724040ALE640_PK1301PAJ44X6S -i 1800"
            "-a /dev/disk/by-id/ata-WDC_WD180EDGZ-11BLDS0_8LHT7HVR -i 600"
          ];
          Restart = "on-failure";
        };
      };

      # Drive temperature tools without password (temps alias)
      security.sudo.extraRules = [
        {
          users = [ "scott" ];
          commands = [
            { command = "/run/current-system/sw/bin/smartctl"; options = [ "NOPASSWD" ]; }
          ];
        }
      ];

      services.wazuh-agent = {
        enable = true;
        manager = "wazuh.warthog-royal.ts.net";
        enrollmentPasswordFile = "/run/bitwarden-secrets/wazuh_agent_enrollment_password";
        extraLocalFiles = [
          { location = "/var/log/borg-status.log"; logFormat = "syslog"; }
        ];
      };

      systemd.services.borg-status = {
        description = "Log Borg backup staleness for Wazuh";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = borgStatusScript pkgs;
        };
      };
      systemd.timers.borg-status = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "10min";
          OnUnitActiveSec = "6h";
          Persistent = true;
        };
      };

      # nas01's own OS-disk data that can't be rebuilt from this flake: /home
      # and the decommissioned nas01-backup VM's disk image (kept as a
      # last-resort recovery artifact — its IDrive360 registration/config as
      # of the last time the VM ran; libvirt itself is no longer installed,
      # the VM definition is in git history before the 2026-11-17 cleanup). Backed up locally to /pool
      # (redundant ZFS raidz1), so it survives a failure of nas01's OS SSD —
      # see docs/nas01.md.
      #
      # No more preHook/postHook snapshot-overlay dance: that existed to
      # back up a *live, mutating* VM disk consistently without downtime.
      # The VM is decommissioned and the disk is now static, so a plain
      # file backup is all that's needed.
      services.borg-backup = {
        enable = true;
        repository = "/pool/borg/nas01";
        encryption.passphraseFile = "/run/bitwarden-secrets/borg_passphrase";
        paths = [
          "/home"
          "/var/lib/libvirt/images/nas01-backup.qcow2"
          "/var/lib/libvirt/images/nas01-backup-cidata.iso"
        ];
      };
      system = {
        stateVersion = "25.11";
        nixos.label = "nas01";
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
