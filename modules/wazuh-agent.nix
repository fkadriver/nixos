{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

# Wazuh agent is not in nixpkgs. We extract the official .deb directly
# (ar + tar, no dpkg) to avoid NixOS PATH/FHS issues with dpkg post-install
# scripts. The FHS env is only needed at runtime so Wazuh's glibc-linked
# binaries resolve /lib/x86_64-linux-gnu etc.

with lib;

let
  cfg = config.services.wazuh-agent;

  # Bumping this upgrades existing hosts on the next switch: wazuh-agent
  # restarts (its unit text changes) and upgradeScript runs in ExecStartPre.
  # Keep it at or below the manager's version; agents can't be newer.
  wazuhVersion = "4.14.11";

  wazuhDeb = pkgs.fetchurl {
    url = "https://packages.wazuh.com/4.x/apt/pool/main/w/wazuh-agent/wazuh-agent_${wazuhVersion}-1_amd64.deb";
    hash = "sha256-rx3W6DNQ7Ns+nCamRn48xwF2a/VRn2Oz8hMUjdXo6J0=";
  };

  # docker-listener wodle (wodles/docker/DockerListener) is a python3 script
  # requiring the third-party "docker" PyPI package (not stdlib) — bare
  # python3 alone still fails with "'docker' module needs to be installed".
  wazuhPython = pkgs.python3.withPackages (ps: [ ps.docker ]);

  # FHS env for runtime — Wazuh binaries are glibc-linked and expect
  # /lib/x86_64-linux-gnu, /usr/lib, etc.
  wazuhFHS = pkgs.buildFHSEnv {
    name = "wazuh-fhs";
    targetPkgs = p: with p; [
      bash
      coreutils
      glibc
      gcc.cc.lib   # libstdc++, libgcc_s
      zlib
      openssl
      curl
      wazuhPython  # python3 + docker module, for the docker-listener wodle
      jq           # used by wazuh-github-ci-status to parse the GitHub API response
      tailscale    # CLI only, for wazuh-tailscale-health — talks to the host's
                   # already-running tailscaled over its socket (bound below)
      zfs          # zpool/zfs CLI, for wazuh-zfs-pool-status (nas01) — talks to
                   # the kernel ZFS module via /dev/zfs (bound below)
      smartmontools # smartctl, for wazuh-smart-status (fleet-wide SMART poll)
      util-linux   # lsblk, for wazuh-smart-status drive discovery
      libcap
      procps  # provides ps, used by wazuh-control's pstatus() to verify daemons started
    ];
    extraBwrapArgs = [
      "--bind" "/var/ossec" "/var/ossec"
      # Expose NixOS /etc/wazuh/ (e.g. borg.conf written by borg-backup module)
      # --ro-bind-try silently skips if the path doesn't exist on this host.
      "--ro-bind-try" "/etc/wazuh" "/etc/wazuh"
      # Expose the global SSH known_hosts so borg's StrictHostKeyChecking=yes
      # can verify nas01's host key (programs.ssh.knownHosts writes it here).
      "--ro-bind-try" "/etc/ssh/ssh_known_hosts" "/etc/ssh/ssh_known_hosts"
      # Expose Bitwarden-fetched secrets (e.g. github_actions_token, read by
      # wazuh-github-ci-status) — RuntimeDirectoryMode 0700 root-owned, but
      # the wazuh-agent process itself runs as root here so it can read in.
      "--ro-bind-try" "/run/bitwarden-secrets" "/run/bitwarden-secrets"
      # tailscaled's control socket — world-writable (srw-rw-rw-), needed for
      # `tailscale status` (wazuh-tailscale-health) to talk to the daemon.
      # ro-bind is enough: connecting to an existing socket doesn't need
      # write access to its directory entry, just the socket's own perms.
      "--ro-bind-try" "/run/tailscale" "/run/tailscale"
      # /dev/zfs (world read-write) — zpool/zfs CLI talks to the kernel ZFS
      # module through this device node (wazuh-zfs-pool-status, nas01 only).
      "--dev-bind-try" "/dev/zfs" "/dev/zfs"
    ];
  };

  installScript = pkgs.writeShellScript "wazuh-install" ''
    set -euo pipefail

    # tar needs compression helpers in PATH (gzip/xz/zstd depending on .deb version)
    export PATH="${pkgs.gzip}/bin:${pkgs.xz}/bin:${pkgs.zstd}/bin:${pkgs.coreutils}/bin:$PATH"

    # Extract the .deb manually — avoids dpkg post-install script PATH issues on NixOS.
    # A .deb is an ar archive containing control.tar.* and data.tar.*.
    WORK=$(mktemp -d)
    trap "rm -rf $WORK" EXIT

    ${pkgs.binutils}/bin/ar x --output="$WORK" ${wazuhDeb}

    # data.tar may be .xz, .gz, or .zst depending on deb version
    DATA=$(ls "$WORK"/data.tar.* 2>/dev/null | head -1)
    if [ -z "$DATA" ]; then
      echo "ERROR: no data.tar.* found in .deb" >&2
      exit 1
    fi

    # Extract only ./var/ossec into a staging dir, then move into place.
    # Never extract to / — the deb contains /usr, /etc, and other paths that
    # would overwrite NixOS system files including the bootloader.
    STAGE=$(mktemp -d)
    trap "rm -rf $WORK $STAGE" EXIT

    ${pkgs.gnutar}/bin/tar -xf "$DATA" -C "$STAGE" \
      --no-same-owner \
      --no-overwrite-dir \
      --wildcards './var/ossec'

    if [ ! -d "$STAGE/var/ossec" ]; then
      echo "ERROR: /var/ossec not found in .deb data archive" >&2
      exit 1
    fi

    # Atomic-ish move: copy into place so a partial failure leaves ossec.conf
    # absent (ConditionPathExists guard re-triggers) rather than half-written.
    cp -a "$STAGE/var/ossec/." /var/ossec/

    # Patch manager address into the shipped ossec.conf template
    if [ ! -f /var/ossec/etc/ossec.conf ]; then
      echo "ERROR: ossec.conf not found after extraction" >&2
      exit 1
    fi
    ${pkgs.gnused}/bin/sed -i \
      's|<address>.*</address>|<address>${cfg.manager}</address>|' \
      /var/ossec/etc/ossec.conf

    # Apply the same chown/chmod the deb post-install would have run.
    if [ -f /var/ossec/packages_files/agent_installation_scripts/restore-permissions.sh ]; then
      sh /var/ossec/packages_files/agent_installation_scripts/restore-permissions.sh || true
    fi

    # Ensure critical directories are writable by the wazuh user.
    # restore-permissions.sh may not handle all cases correctly on NixOS
    # (e.g. when NSS resolves the wazuh uid differently during activation).
    # queue/sockets is omitted by restore-permissions.sh but wazuh-agentd
    # must create queue/sockets/queue there as the wazuh user.
    chown wazuh:wazuh \
      /var/ossec/etc /var/ossec/etc/shared \
      /var/ossec/queue/rids \
      /var/ossec/queue/sockets \
      /var/ossec/logs \
      /var/ossec/var/run
    chmod 770 \
      /var/ossec/etc /var/ossec/etc/shared \
      /var/ossec/queue/rids \
      /var/ossec/queue/sockets \
      /var/ossec/logs \
      /var/ossec/var/run

    echo "Wazuh agent installed successfully."
  '';

  # In-place upgrade of an existing install. wazuh-agent-install only runs when
  # ossec.conf is missing, so without this a version bump changed nothing.
  # Runs as wazuh-agent's first ExecStartPre, so the daemons are already stopped.
  #
  # The .deb ships its own etc/ossec.conf, an EMPTY etc/client.keys, a default
  # local_internal_options.conf and etc/shared/. Copying those over would
  # un-enroll the agent, drop extraLocalFiles and the manager address, and turn
  # off remote_commands. They're removed from the staging dir before the copy.
  # dpkg keeps the same files on a normal Debian upgrade.
  upgradeScript = pkgs.writeShellScript "wazuh-upgrade" ''
    set -euo pipefail
    export PATH="${pkgs.gzip}/bin:${pkgs.xz}/bin:${pkgs.zstd}/bin:${pkgs.coreutils}/bin:$PATH"

    # Fresh install is wazuh-agent-install's job.
    [ -f /var/ossec/etc/ossec.conf ] || exit 0

    have=$(${pkgs.jq}/bin/jq -r '.version // "unknown"' /var/ossec/VERSION.json 2>/dev/null || echo unknown)
    [ "$have" = "${wazuhVersion}" ] && exit 0
    echo "Upgrading Wazuh agent $have -> ${wazuhVersion}"

    WORK=$(mktemp -d)
    STAGE=$(mktemp -d)
    trap "rm -rf $WORK $STAGE" EXIT
    ${pkgs.binutils}/bin/ar x --output="$WORK" ${wazuhDeb}
    DATA=$(ls "$WORK"/data.tar.* 2>/dev/null | head -1)
    [ -n "$DATA" ] || { echo "ERROR: no data.tar.* found in .deb" >&2; exit 1; }
    ${pkgs.gnutar}/bin/tar -xf "$DATA" -C "$STAGE" \
      --no-same-owner --no-overwrite-dir --wildcards './var/ossec'
    [ -x "$STAGE/var/ossec/bin/wazuh-agentd" ] \
      || { echo "ERROR: wazuh-agentd missing from .deb" >&2; exit 1; }

    rm -rf \
      "$STAGE/var/ossec/etc/ossec.conf" \
      "$STAGE/var/ossec/etc/client.keys" \
      "$STAGE/var/ossec/etc/local_internal_options.conf" \
      "$STAGE/var/ossec/etc/shared"

    # Keep the old etc/ in case something needs restoring by hand.
    mkdir -p /var/ossec/backup
    ${pkgs.gnutar}/bin/tar -czf "/var/ossec/backup/etc-$have-$(date +%Y%m%d%H%M%S).tar.gz" \
      -C /var/ossec etc

    # --remove-destination unlinks each target first, so a binary that's still
    # mapped by a straggling process can't fail the copy with ETXTBSY.
    cp -a --remove-destination "$STAGE/var/ossec/." /var/ossec/

    if [ -f /var/ossec/packages_files/agent_installation_scripts/restore-permissions.sh ]; then
      sh /var/ossec/packages_files/agent_installation_scripts/restore-permissions.sh || true
    fi
    chown wazuh:wazuh /var/ossec/etc /var/ossec/etc/shared /var/ossec/queue/rids \
      /var/ossec/queue/sockets /var/ossec/logs /var/ossec/var/run
    chmod 770 /var/ossec/etc /var/ossec/etc/shared /var/ossec/queue/rids \
      /var/ossec/queue/sockets /var/ossec/logs /var/ossec/var/run

    echo "Wazuh agent upgraded to $(${pkgs.jq}/bin/jq -r .version /var/ossec/VERSION.json)."
  '';

  enrollScript = pkgs.writeShellScript "wazuh-enroll" ''
    set -euo pipefail
    PASSWORD=$(cat ${cfg.enrollmentPasswordFile})
    HOSTNAME=$(${pkgs.hostname}/bin/hostname -s)
    # Run agent-auth directly — it is a Debian ELF binary that resolves fine via
    # nix-ld on the host but fails inside buildFHSEnv bwrap (ld.so cache shadowing).
    /var/ossec/bin/agent-auth \
      -m "${cfg.manager}" \
      -P "$PASSWORD" \
      -A "$HOSTNAME"
    # agent-auth creates client.keys as root:root — fix so wazuh user can read it.
    chown root:wazuh /var/ossec/etc/client.keys
    chmod 640 /var/ossec/etc/client.keys
  '';

  fixPermsScript = pkgs.writeShellScript "wazuh-fix-perms" ''
    set -euo pipefail
    # Ensure /var/ossec permissions are correct before starting wazuh daemons.
    # Ensure ossec.conf and client.keys are root:wazuh readable before each start.
    # agent-auth writes client.keys as root:root on fresh enrollment; this corrects it.
    chown root:wazuh /var/ossec/etc/ossec.conf 2>/dev/null || true
    chmod 660 /var/ossec/etc/ossec.conf 2>/dev/null || true
    if [ -f /var/ossec/etc/client.keys ]; then
      chown root:wazuh /var/ossec/etc/client.keys
      chmod 640 /var/ossec/etc/client.keys
    fi
    # wazuh-agentd (running as wazuh) must create queue/sockets/queue;
    # the install's restore-permissions.sh leaves queue/sockets as root:root 755.
    chown wazuh:wazuh /var/ossec/queue/sockets 2>/dev/null || true
    chmod 770 /var/ossec/queue/sockets 2>/dev/null || true
    # Daily rotation creates logs/wazuh/<year>/ as the wazuh user; root:root 755
    # there kills wazuh-agentd at midnight (CRITICAL 1107) and the agent drops
    # off the manager until restarted.
    mkdir -p /var/ossec/logs/wazuh
    chown wazuh:wazuh /var/ossec/logs /var/ossec/logs/wazuh 2>/dev/null || true
    chmod 770 /var/ossec/logs /var/ossec/logs/wazuh 2>/dev/null || true
    # wazuh-agentd writes its PID file to var/run (CRITICAL 1212 and a start
    # loop if the wazuh user cannot write there).
    mkdir -p /var/ossec/var/run
    chown root:wazuh /var/ossec/var/run 2>/dev/null || true
    chmod 770 /var/ossec/var/run 2>/dev/null || true
    # Allow command/full_command entries from the manager's shared agent.conf.
    # logcollector.remote_commands defaults to 0; must be set per-agent here
    # (the manager cannot push this override for security reasons).
    cat > /var/ossec/etc/local_internal_options.conf << 'EOF'
logcollector.remote_commands=1
wazuh_command.remote_commands=1
logcollector.max_files=4000
logcollector.rlimit_nofile=8192
EOF
    chmod 640 /var/ossec/etc/local_internal_options.conf 2>/dev/null || true
    chown root:wazuh /var/ossec/etc/local_internal_options.conf 2>/dev/null || true
    # Expose NixOS-deployed scripts to wazuh-logcollector running inside the bwrap FHS env.
    # /usr/local/bin is inside the FHS-overlaid /usr (read-only), so it's invisible in the
    # bwrap. /var/ossec IS bind-mounted, and /nix IS bound, so symlinks resolving to Nix
    # store paths are followable. Use readlink -f to get the real store path (not the
    # /usr/local/bin symlink, which points back into the invisible /usr/local).
    mkdir -p /var/ossec/scripts
    for name in wazuh-borg-status wazuh-github-ci-status wazuh-tailscale-health wazuh-zfs-pool-status wazuh-smart-status wazuh-disk-usage-status; do
      src="/usr/local/bin/$name"
      if [ -e "$src" ]; then
        ln -sf "$(readlink -f "$src")" "/var/ossec/scripts/$name"
      fi
    done
  '';

  # Sed-safe XML fragment for extra localfiles: \n is literal (GNU sed newline escape)
  extraLocalFilesSed = lib.concatMapStrings (lf:
    "  <localfile>\\n    <log_format>${lf.logFormat}</log_format>\\n    <location>${lf.location}</location>\\n  </localfile>\\n"
  ) cfg.extraLocalFiles;

  configureScript = pkgs.writeShellScript "wazuh-configure" ''
    set -euo pipefail
    CONF=/var/ossec/etc/ossec.conf
    [ -f "$CONF" ] || exit 0
    # Add remote syslog monitoring stanza if not already present (idempotent)
    if ! ${pkgs.gnugrep}/bin/grep -q '/var/log/remote' "$CONF"; then
      ${pkgs.gnused}/bin/sed -i \
        's|</ossec_config>|  <localfile>\n    <log_format>syslog</log_format>\n    <location>/var/log/remote/*/*.log</location>\n  </localfile>\n</ossec_config>|' \
        "$CONF"
    fi
    # Extra localfiles declared via services.wazuh-agent.extraLocalFiles.
    # Re-synced on every run (delete any existing begin/end-marked block,
    # then insert the current one) rather than skip-if-marker-present —
    # the old guard only checked whether the marker existed at all, not
    # whether its content matched the current declaration, so changing
    # extraLocalFiles (e.g. dropping idrive360-status.log for
    # smartd-alerts.log + borg-status.log on nas01) silently left the
    # OLD list in place forever: the marker was already there from an
    # earlier deploy, so the guard skipped re-inserting the new one, and
    # the newly-declared files were never actually monitored despite
    # looking correctly configured in this file.
    ${pkgs.gnused}/bin/sed -i \
      '/<!-- nixos-extra-localfiles:begin -->/,/<!-- nixos-extra-localfiles:end -->/d' \
      "$CONF"
    ${lib.optionalString (cfg.extraLocalFiles != []) ''
      ${pkgs.gnused}/bin/sed -i \
        's|</ossec_config>|<!-- nixos-extra-localfiles:begin -->\n${extraLocalFilesSed}<!-- nixos-extra-localfiles:end -->\n</ossec_config>|' \
        "$CONF"
    ''}
    # Allow command/full_command entries pushed from the manager's shared agent.conf.
    # Default is 0 (disabled for security); must be set per-agent in local_internal_options.
    # max_files: the /var/log/remote/*/*.log wildcard on nas01 passed Wazuh's default
    # cap of 1000 files on 2026-11-30, and logcollector silently skipped every newer
    # file (all of Home Assistant's, ~30% of each host's) with only a WARNING (1960)
    # in ossec.log. rlimit_nofile must stay above max_files (default 1100).
    cat > /var/ossec/etc/local_internal_options.conf << 'EOF'
logcollector.remote_commands=1
wazuh_command.remote_commands=1
logcollector.max_files=4000
logcollector.rlimit_nofile=8192
EOF
    chmod 640 /var/ossec/etc/local_internal_options.conf
    chown root:wazuh /var/ossec/etc/local_internal_options.conf 2>/dev/null || true
  '';

in
{
  options.services.wazuh-agent = {
    enable = mkEnableOption "Wazuh security agent";

    manager = mkOption {
      type = types.str;
      default = "wazuh.warthog-royal.ts.net";
      description = "Wazuh manager hostname or IP";
    };

    enrollmentPasswordFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Path to file containing the agent enrollment password";
    };

    extraLocalFiles = mkOption {
      type = types.listOf (types.submodule {
        options = {
          location = mkOption { type = types.str; };
          logFormat = mkOption { type = types.str; default = "syslog"; };
        };
      });
      default = [];
      description = "Additional localfile stanzas appended to ossec.conf by the configure script.";
    };
  };

  config = mkIf cfg.enable {
    # nix-ld makes Debian-compiled Wazuh ELF binaries (agent-auth, wazuh-*) work
    # directly on NixOS without a chroot/bwrap FHS env.
    programs.nix-ld = {
      enable = true;
      libraries = with pkgs; [ stdenv.cc.cc.lib zlib openssl curl libcap ];
    };

    # wazuh user/group expected by the agent binaries
    users.users.wazuh = {
      isSystemUser = true;
      group = "wazuh";
      home = "/var/ossec";
      description = "Wazuh agent service user";
    };
    users.groups.wazuh = {};

    # Install the .deb contents once — guard on ossec.conf presence
    systemd.services.wazuh-agent-install = {
      description = "Install Wazuh agent from official .deb";
      wantedBy = [ "multi-user.target" ];
      before = [ "wazuh-agent-enroll.service" "wazuh-agent.service" ];
      unitConfig.ConditionPathExists = "!/var/ossec/etc/ossec.conf";

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = installScript;
      };
    };

    # Patch ossec.conf after install: add localfile stanzas not shipped in the deb
    systemd.services.wazuh-agent-configure = {
      description = "Configure Wazuh agent settings";
      wantedBy = [ "wazuh-agent.service" ];
      before = [ "wazuh-agent.service" "wazuh-agent-enroll.service" ];
      after = [ "wazuh-agent-install.service" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = configureScript;
      };
    };

    # Enroll once — skipped if client.keys already exists and is non-empty.
    # ConditionFileNotEmpty (not ConditionPathExists) so a 0-byte placeholder
    # from the .deb does not suppress enrollment.
    systemd.services.wazuh-agent-enroll = mkIf (cfg.enrollmentPasswordFile != null) {
      description = "Enroll Wazuh agent with manager";
      wantedBy = [ "wazuh-agent.service" ];
      before = [ "wazuh-agent.service" ];
      # bitwarden-secrets-sync writes the enrollment password to /run/bitwarden-secrets;
      # without the ordering, first boot races and enrollment fails permanently
      after = [ "network-online.target" "wazuh-agent-install.service" "wazuh-agent-configure.service" "bitwarden-secrets-sync.service" ];
      wants = [ "network-online.target" "bitwarden-secrets-sync.service" ];
      unitConfig = {
        ConditionFileNotEmpty = "!/var/ossec/etc/client.keys";
        # After= only orders the start, it doesn't wait for
        # bitwarden-secrets-sync to *succeed* — on a brand-new host, sops
        # secrets (including this enrollment password) may not be
        # decryptable yet if the machine's age key hasn't been added to
        # .sops.yaml, so bitwarden-secrets-sync can fail for several
        # minutes after boot before it starts succeeding. Restart=on-failure
        # below retries until it eventually lands instead of failing once
        # and requiring a manual `systemctl start` (seen on nas01's T330
        # install, 2026-08-20 — enroll failed at boot, secrets sync didn't
        # succeed until 14 minutes later, enroll never re-ran on its own).
        StartLimitIntervalSec = 600;
        StartLimitBurst = 20;
      };

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = enrollScript;
        Restart = "on-failure";
        RestartSec = 30;
      };
    };

    # fixPermsScript (above) refreshes the /var/ossec/scripts links, but only on
    # an agent start, and a rebuild that only changes a script doesn't restart the
    # agent. So the old script kept running: found 2026-11-30 when log01's
    # updated wazuh-tailscale-health stayed on the previous store path after
    # `nixos-rebuild switch`. This reruns the refresh whenever the tmpfiles rules
    # (which hold the /usr/local/bin/wazuh-* store paths) change. logcollector
    # runs the link each time, so no agent restart is needed.
    systemd.services.wazuh-script-links = {
      description = "Refresh Wazuh command-script links after a rebuild";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-resetup.service" "systemd-tmpfiles-setup.service" ];
      restartTriggers = [ (builtins.toJSON config.systemd.tmpfiles.rules) ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        mkdir -p /var/ossec/scripts
        for src in /usr/local/bin/wazuh-*; do
          [ -e "$src" ] || continue
          ln -sf "$(readlink -f "$src")" "/var/ossec/scripts/$(basename "$src")"
        done
      '';
    };

    systemd.services.wazuh-agent = {
      description = "Wazuh security agent (${wazuhVersion})";
      wantedBy = [ "multi-user.target" ];
      # Restart when configureScript changes (it rewrites ossec.conf localfiles and
      # local_internal_options.conf), so those changes reach the running agent on
      # rebuild instead of waiting for a reboot.
      restartTriggers = [ configureScript ];
      after = [ "network-online.target" "wazuh-agent-install.service" ]
        ++ optional (cfg.enrollmentPasswordFile != null) "wazuh-agent-enroll.service";
      wants = [ "network-online.target" ];

      serviceConfig = {
        Type = "forking";
        # upgradeScript first: fixPermsScript then fixes up whatever it copied.
        ExecStartPre = [ upgradeScript fixPermsScript ];
        ExecStart  = "${wazuhFHS}/bin/wazuh-fhs -- /var/ossec/bin/wazuh-control start";
        ExecStop   = "${wazuhFHS}/bin/wazuh-fhs -- /var/ossec/bin/wazuh-control stop";
        ExecReload = "${wazuhFHS}/bin/wazuh-fhs -- /var/ossec/bin/wazuh-control restart";
        Restart    = "on-failure";
        RestartSec = "30s";
        # Only kill the tracked main PID on stop — wazuh-control stop handles
        # the daemon PIDs via their own PID files in /var/ossec/var/run/.
        KillMode   = "process";
      };
    };
  };
}
