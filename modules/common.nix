{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:
let
  # LAN Orangutan — network scanner with persistent device labeling,
  # multi-network support, and Tailscale integration (https://github.com/291-Group/LAN-Orangutan).
  # Not in nixpkgs. Since 3.4 upstream ships the prebuilt glibc-dynamic binary
  # only inside distro packages (no bare tarballs), so unpack the .deb and
  # autoPatchelf the binary. The .deb's systemd unit and /etc config are not
  # used; only the CLI.
  orangutanVersion = "3.4.2";
  orangutanSources = {
    x86_64-linux = {
      url = "https://github.com/291-Group/LAN-Orangutan/releases/download/v${orangutanVersion}/lan-orangutan_${orangutanVersion}_amd64.deb";
      hash = "sha256-QQMgRtZw5DTNrEhgbv4n0q8qMLBjp/3XBG2JttC2uZU=";
    };
    aarch64-linux = {
      url = "https://github.com/291-Group/LAN-Orangutan/releases/download/v${orangutanVersion}/lan-orangutan_${orangutanVersion}_arm64.deb";
      hash = "sha256-ifhzOUIPjkltwASuhRONq2W2M83tlda6uRIH37r9mko=";
    };
  };
  orangutan = pkgs.stdenv.mkDerivation {
    pname = "lan-orangutan";
    version = orangutanVersion;
    src = pkgs.fetchurl {
      inherit (orangutanSources.${pkgs.stdenv.hostPlatform.system}) url hash;
    };
    nativeBuildInputs = [ pkgs.dpkg pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.glibc ];
    # dpkg's setup hook unpacks the .deb data into ./root
    sourceRoot = ".";
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      install -Dm755 root/usr/local/bin/orangutan $out/bin/orangutan
    '';
    meta = {
      description = "Network scanner with persistent device labeling, multi-network support, and Tailscale integration";
      homepage = "https://github.com/291-Group/LAN-Orangutan";
      license = lib.licenses.mit;
      platforms = builtins.attrNames orangutanSources;
      mainProgram = "orangutan";
    };
  };
in {
  imports = [
    inputs.self.nixosModules.tailscale
    inputs.self.nixosModules.shell-aliases
  ];

  options = {
    logging.forwardSyslog = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Forward syslog to the fleet-wide collector via rsyslog TCP (syslog.warthog-royal.ts.net:5515 — see syslog-tailscale repo)";
    };
  };

  config = {
    # Kernel hwmon driver for SATA drive temperatures (shows up in `sensors`
    # and btop). Replaces the unmaintained hddtemp; `smartctl -A` also works.
    boot.kernelModules = [ "drivetemp" ];

    # Install terminfo for Ghostty (and other modern terminal emulators) so
    # tmux doesn't reject the TERM it gets forwarded over SSH from them.
    environment.enableAllTerminfo = true;

    # Core system packages (server-safe, no GUI dependencies)
    environment = {
      systemPackages = with pkgs; [
        # CLI Utilities
        age           # Encryption tool for SOPS
        sops          # Secret operations (encryption, decryption, updatekeys)
        direnv
        jq
        tree
        vim
        tmux
        ncdu
        jdupes        # Deduplicate files
        ripgrep       # fast ripgrep

        # Development Tools
        gh            # GitHub CLI
        git

        # Disk Tools
        parted        # partition management

        # Hardware Diagnostic Tools
        usbutils      # lsusb
        pciutils      # lspci

        # Network & Diagnostic Tools
        bind          # dig, nslookup
        curl
        netcat        # nc
        nettools      # netstat - Wazuh's default-group "listening ports" localfile
                      # expects it; not part of the base NixOS install otherwise
                      # (superseded by ip/ss for interactive use, kept here only
                      # for that check - confirmed missing fleet-wide 2026-09-29)
        nmap
        orangutan     # LAN Orangutan network scanner; needs nmap above at runtime
        rsync
        tcpdump       # packet analyzer
        wget
        minicom
        tio	      # minicom had issues with ttyUSB0 on latitude

        # System Monitoring
        htop
        btop
        lm_sensors    # CPU/board temp, plus SATA drive temps via drivetemp below
        smartmontools # Drive SMART data (smartctl)
        dmidecode     # DMI/SMBIOS data (service tags, BIOS info, etc.)

        # Logging
        rsyslog
      ];
    };

    # Allow unfree packages
    nixpkgs.config.allowUnfree = true;

    # Localization
    i18n = {
      defaultLocale = "en_US.UTF-8";
      extraLocaleSettings = {
        LC_ADDRESS = "en_US.UTF-8";
        LC_IDENTIFICATION = "en_US.UTF-8";
        LC_MEASUREMENT = "en_US.UTF-8";
        LC_MONETARY = "en_US.UTF-8";
        LC_NUMERIC = "en_US.UTF-8";
        LC_PAPER = "en_US.UTF-8";
        LC_TELEPHONE = "en_US.UTF-8";
        LC_TIME = "en_US.UTF-8";
      };
    };

    # Nix configuration
    nix = {
      settings = {
        experimental-features = [ "nix-command" "flakes" ];
        auto-optimise-store = true;
        # nas01's pull-through proxy (modules/nix-cache-proxy.nix) is tried first;
        # nix falls through to the real upstream on a miss or if nas01 is down —
        # no fallback logic needed here beyond listing both.
        substituters = [
          "http://nas01.warthog-royal.ts.net:8383/cache.nixos.org"
          "http://nas01.warthog-royal.ts.net:8383/nix-community.cachix.org"
          "https://cache.nixos.org"
          "https://nix-community.cachix.org"
        ];
        trusted-public-keys = [
          "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
          "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        ];
      };
      gc = {
        automatic = true;
        dates = "weekly";
        options = "--delete-older-than 7d";
      };
    };

    # Keep only the last 10 generations in the boot menu
    boot.loader.systemd-boot.configurationLimit = 10;
    boot.loader.grub.configurationLimit = 10;

    # Programs
    programs = {
      direnv = {
        enable = true;
        loadInNixShell = true;
        nix-direnv = {
          enable = true;
        };
      };
      git = {
        enable = true;
        config = {
          user.name = "Scott Jensen";
          user.email = "fkadriver@gmail.com";
        };
      };
      tmux = {
        enable = true;
        clock24 = true;
        keyMode = "vi";
        terminal = "screen-256color";
        historyLimit = 10000;
        extraConfig = ''
          # Enable mouse support
          set -g mouse on

          # Start windows and panes at 1, not 0
          set -g base-index 1
          setw -g pane-base-index 1

          # Renumber windows when one is closed
          set -g renumber-windows on

          # Better colors
          set -g default-terminal "screen-256color"
          set -ga terminal-overrides ",*256col*:Tc"

          # Status bar styling
          set -g status-style 'bg=#333333 fg=#ffffff'
          set -g status-left-length 40
          set -g status-right '%H:%M %d-%b-%y'

          # Easy splits with | and -
          bind | split-window -h -c "#{pane_current_path}"
          bind - split-window -v -c "#{pane_current_path}"

          # Vim-style pane navigation
          bind h select-pane -L
          bind j select-pane -D
          bind k select-pane -U
          bind l select-pane -R
        '';
      };
      bash = {};
      starship = {
        enable = true;
        settings = {
          add_newline = true;
          format = lib.concatStrings [
            "$username"
            "$hostname"
            "$directory"
            "$git_branch"
            "$git_status"
            "$python"
            "$nix_shell"
            "$direnv"
            "$custom"
            "$sudo"
            "$cmd_duration"
            "$line_break"
            "$character"
          ];
          directory = {
            truncation_length = 3;
            truncate_to_repo = true;
            style = "bold cyan";
          };
          git_branch = {
            symbol = " ";
            style = "bold purple";
          };
          git_status = {
            conflicted = "🏳";
            ahead = "⇡\${count}";
            behind = "⇣\${count}";
            diverged = "⇕⇡\${ahead_count}⇣\${behind_count}";
            untracked = "?\${count}";
            stashed = "\\$";  # \$ = literal $ (bare $ starts a starship variable)
            modified = "!\${count}";
            staged = "+\${count}";
            renamed = "»\${count}";
            deleted = "✘\${count}";
            style = "bold red";
          };
          python = {
            symbol = " ";
            style = "yellow bold";
            pyenv_version_name = true;
          };
          nix_shell = {
            symbol = " ";
            format = "via [$symbol$state]($style) ";
            impure_msg = "";
            pure_msg = "pure";
          };
          direnv = {
            disabled = false;
            format = "[$symbol$loaded/$allowed]($style) ";
            symbol = "direnv ";
            style = "bold orange";
            allowed_msg = "allowed";
            denied_msg = "denied";
            loaded_msg = "loaded";
            unloaded_msg = "unloaded";
          };
          "custom.tailscale" = {
            command = "tailscale status >/dev/null 2>&1 && echo '✓' || echo '✗'";
            when = "command -v tailscale >/dev/null 2>&1";
            format = "[TS:$output](bold green) ";
            description = "Tailscale VPN status";
          };
          sudo = {
            disabled = false;
            symbol = "🧙 ";
            style = "bold red";
          };
          cmd_duration = {
            min_time = 500;
            format = "took [$duration]($style) ";
            style = "bold yellow";
          };
          character = {
            success_symbol = "[➜](bold green)";
            error_symbol = "[➜](bold red)";
          };
          hostname = {
            ssh_only = false;
            format = "[@$hostname]($style) ";
            style = "bold green";
          };
          aws.disabled = true;
          azure.disabled = true;
          gcloud.disabled = true;
          line_break.disabled = false;
        };
      };
    };

    # Timezone
    time = {
      timeZone = "America/Chicago";
    };

    # Write /etc/timezone as a plain text file so Docker containers that
    # bind-mount it (e.g. ICSSIM) get a file rather than a missing path.
    environment.etc."timezone".text = config.time.timeZone + "\n";

    # Docker virtualization
    virtualisation.docker.enable = true;
    # Tag journald lines with the container NAME, not Docker's default 12-hex ID.
    # Every host forwards its journal to the fleet collector, which files by
    # program name, so the ID default made a new file per recreated container
    # (212 of 938 files under nas01's /var/log/remote on 2026-11-30), pushing
    # nas01's Wazuh agent past its file cap. Docker doesn't restart on rebuild
    # (restartIfChanged = false, live-restore), so this applies after the next
    # Docker restart/reboot, to containers created from then on.
    virtualisation.docker.daemon.settings.log-opts.tag = "{{.Name}}";

    # Tailscale accepts OPNsense's subnet routes, which override direct VLAN
    # routing and break local LAN connectivity. These rules ensure local VLAN
    # traffic uses the direct interface, not Tailscale. Safe for all hosts —
    # if the host isn't on a subnet, main table has no route and falls through.
    # Covers all local VLANs: MGMT (.1), SERVERS (.10), WIFI (.11),
    #                          GUEST (.20), HOME_ASSIST (.21)
    networking.localCommands = ''
      ${pkgs.iproute2}/bin/ip rule add to 192.168.0.0/20 priority 100 table main 2>/dev/null || true
      ${pkgs.iproute2}/bin/ip rule add to 192.168.16.0/20 priority 101 table main 2>/dev/null || true
    '';

    # Kernel audit — security event logging
    security.auditd.enable = true;
    security.auditd.plugins.syslog.active = true;  # pipe audit records → syslog → rsyslog → log01
    security.audit.rules = [
      # Identity and credential files
      "-w /etc/passwd -p wa -k identity"
      "-w /etc/shadow -p wa -k identity"
      "-w /etc/group -p wa -k identity"
      "-w /etc/gshadow -p wa -k identity"
      # Sudoers
      "-w /etc/sudoers -p wa -k sudoers"
      "-w /etc/sudoers.d/ -p wa -k sudoers"
      # Login tracking
      "-w /var/log/lastlog -p wa -k logins"
      "-w /var/run/faillock/ -p wa -k logins"
      # SSH configuration
      "-w /etc/ssh/sshd_config -p wa -k sshd"
      # Time changes
      "-a always,exit -F arch=b64 -S adjtimex,settimeofday,clock_settime -k time-change"
      "-a always,exit -F arch=b32 -S adjtimex,settimeofday,clock_settime -k time-change"
      # Kernel module loading/unloading
      "-a always,exit -F arch=b64 -S init_module,delete_module -k modules"
    ];

    # rsyslog — forward all messages to the fleet-wide collector via TCP
    # (disk-assisted queue for reliability). Was log01:514 directly; now
    # the Tailscale-sidecar-fronted collector (syslog-tailscale repo,
    # currently on nas01) at a fixed network identity independent of
    # whichever host actually runs it — see that repo's README.
    services.rsyslogd = lib.mkIf config.logging.forwardSyslog {
      enable = true;
      extraConfig = ''
        # Forward all messages to the collector with disk-assisted queue for reliability
        action(type="omfwd"
          target="syslog.warthog-royal.ts.net"
          port="5515"
          protocol="tcp"
          queue.type="LinkedList"
          queue.filename="collectorfwd"
          # Classic disk engine, pinned: rsyslog 8.2610 picks its experimental
          # segmentedDisk engine for any queue without old classic state (a
          # fresh install), and on pihole01 that engine couldn't read back its
          # own first segment after a log01 blip on 2026-11-27, which wedged
          # forwarding for 30h. ("disk" = classic; "classic" isn't a value.)
          # A host already on segmentedDisk then logs "cannot select
          # disk-assisted queue engine": stop syslog.service + syslog.socket,
          # move <queue.filename>.da-engine and <queue.filename>.segq out of
          # /var/spool/rsyslog, and start both again.
          queue.diskQueueType="disk"
          queue.maxdiskspace="500m"
          queue.saveonshutdown="on"
          action.resumeRetryCount="-1"
          action.resumeInterval="30")
      '';
    };

    # ClamAV antivirus — daemon for real-time scanning, updater for daily signature refresh
    services.clamav = {
      daemon.enable = true;
      updater.enable = true;
    };

    # Osquery endpoint telemetry — SQL queries against running processes, network, files
    services.osquery.enable = true;

    # Logrotate — daily rotation, 1 week retention, compressed with date suffix
    services.logrotate.settings.local-logs = {
      files = "/var/log/*.log";
      frequency = "daily";
      rotate = 7;
      compress = true;
      dateext = true;
      missingok = true;
      notifempty = true;
    };
  };
}
