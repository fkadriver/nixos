{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

let
  # wtfi2 — live, visual network path diagnostic that pinpoints which hop
  # (host/Wi-Fi/gateway/uplink/WAN/DNS/captive-portal) is breaking the
  # connection (https://github.com/kanywst/wtfi2). Not in nixpkgs; shipped
  # upstream only as a prebuilt glibc-dynamic binary, so fetch the release
  # tarball and autoPatchelf it.
  wtfi2Version = "0.10.0";
  wtfi2 = pkgs.stdenv.mkDerivation {
    pname = "wtfi2";
    version = wtfi2Version;
    src = pkgs.fetchurl {
      url = "https://github.com/kanywst/wtfi2/releases/download/v${wtfi2Version}/wtfi2-x86_64-unknown-linux-gnu.tar.xz";
      hash = "sha256-eDySR+Y+330AnxIaAYD9lUqTEpje2gxrMlb1YbNTozI=";
    };
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib ];
    sourceRoot = "wtfi2-x86_64-unknown-linux-gnu";
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      install -Dm755 wtfi $out/bin/wtfi
    '';
    meta = {
      description = "Live, visual network path diagnostic that pinpoints exactly where your connection dies";
      homepage = "https://github.com/kanywst/wtfi2";
      license = lib.licenses.mit;
      platforms = [ "x86_64-linux" ];
      mainProgram = "wtfi";
    };
  };
in
{
  imports = [
    inputs.self.nixosModules.games
    inputs.self.nixosModules.claude-token
    inputs.self.nixosModules."3d-printing"
    inputs.self.nixosModules.font
    inputs.self.nixosModules.printing
    inputs.self.nixosModules.bitwarden
    inputs.self.nixosModules.bitwarden-scott
    inputs.self.nixosModules.borg-backup
    inputs.self.nixosModules.home-design
    inputs.self.nixosModules.iphone
    inputs.self.nixosModules.tether-notify-relay
    inputs.self.nixosModules.syncthing-declarative
    inputs.self.nixosModules.vscode
    inputs.self.nixosModules.pdf
    inputs.self.nixosModules."kali-docker"
    inputs.tether.nixosModules.tether
    # Wazuh agent + the SMART / disk-usage feeds it ships (moved from latitude
    # 2026-11-26 so every daily driver is monitored).
    inputs.self.nixosModules.wazuh-agent
    inputs.self.nixosModules.smart-monitor
    inputs.self.nixosModules.disk-usage-monitor
    inputs.self.nixosModules.mcp-nixos
    inputs.home-manager.nixosModules.home-manager
    (inputs.self.homeConfigurations.scott).nixosModule
  ];

  config = {

    # Tether: wireless iPhone clipboard/file/SMS/notification bridge. Replaces
    # iphone.nix's USB-only libimobiledevice/ifuse setup (which never actually
    # worked), so that is switched off. Moved here from hosts/latitude on
    # 2026-11-26 so airbook gets it too; both laptops' adapter is hci0.
    services.iphone-usb.enable = false;
    programs.tether = {
      enable = true;
      wifi = {
        enable = true;
        openFirewall = true;
      };
      bluetooth = {
        enable = true;
        adapters = [ "hci0" ];
      };
      extensions = [ "firefox" "thunderbird" ];
    };

    # Upstream's tether-btclass@ oneshot only runs when bluetooth.service
    # starts. A controller reset without a bluetoothd restart (latitude's
    # Intel adapter reloaded its firmware 2026-11-24) lets bluetoothd's
    # hostname plugin put the chassis class back (0x7c010c, Computer/Laptop),
    # and MAP/PBAP break until the next bluetoothd restart. A Class line in
    # main.conf doesn't help, since that same plugin overrides it (Tether
    # docs/BLUETOOTH.md, 2026-09-10). So recheck every 2 minutes and reapply
    # A/V Hands-Free (major 4, minor 8) only when it has drifted.
    systemd.services.tether-btclass-recheck = {
      description = "Reapply Tether's Bluetooth Class of Device if it drifted";
      after = [ "bluetooth.service" ];
      serviceConfig.Type = "oneshot";
      # btmgmt epolls stdin and rejects /dev/null, hence the `echo |`.
      script = ''
        for path in /sys/class/bluetooth/hci*; do
          hci=''${path##*/}
          case "$hci" in *:*) continue ;; esac  # hci0:256 etc. are links, not adapters
          if ! echo | ${pkgs.bluez}/bin/btmgmt --index "$hci" info 2>/dev/null \
              | ${pkgs.gnugrep}/bin/grep -q "class 0x..0408"; then
            echo "$hci: class drifted, reapplying 4/8"
            echo | ${pkgs.bluez}/bin/btmgmt --index "$hci" class 4 8 >/dev/null
          fi
        done
      '';
    };
    systemd.timers.tether-btclass-recheck = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "2min";
      };
    };

    # Fonts: managed by modules/font.nix
    my.fonts = {
      enable = true;
      documents = true;
      craft = true;
      printing3d = true;
      nerd = true;
      viewer = true;
    };


    # Fleet-management aliases: only meaningful on a machine used to administer
    # the other hosts, so kept out of shell-aliases.nix (imported by every host).
    environment.shellAliases = {
      nix-sync = "~/git/nixos/scripts/sync-nixos-hosts.sh";
      fw-check = "~/git/nixos/scripts/check-fw-updates.sh";
      host-status = "~/git/nixos/scripts/host-status.sh";

      # IDrive360 client shortcuts — same reasoning as the fleet aliases above:
      # useful from any daily driver, not tied to one host. Agent runs on
      # sands-bak01 (dedicated hardware, migrated off the nas01-backup VM,
      # which was decommissioned 2026-09-26 — see MIGRATION.md in the
      # idrive360 repo).
      #
      # Single-window remote view of just the IDrive360 GUI, no VNC — attaches
      # over SSH to the idrive360-xpra seamless session on sands-bak01.
      idrive-app = "xpra attach ssh://scott@sands-bak01.warthog-royal.ts.net/100";
      # Start/stop/restart the idrive360cron agent service on sands-bak01.
      idrive-start = "ssh scott@sands-bak01.warthog-royal.ts.net sudo systemctl start idrive360cron";
      idrive-stop = "ssh scott@sands-bak01.warthog-royal.ts.net sudo systemctl stop idrive360cron";
      idrive-restart = "ssh scott@sands-bak01.warthog-royal.ts.net sudo systemctl restart idrive360cron";

      # Herdr -h shortcuts — same targets as the "Tailscale SSH shortcuts" in
      # shell-aliases.nix, but through `herdr --remote` (pkgs.herdr below)
      # instead of a plain `tailscale ssh`. Herdr attaches to a persistent
      # remote session the way `tmux attach` attaches to a local one. Kept
      # here rather than shell-aliases.nix because the herdr binary is only
      # installed on daily-driver hosts.
      nas01-h = "herdr --remote nas01";
      backup-h = "herdr --remote sands-bak01";
      vm02-h = "herdr --remote vm02";
      pihole01-h = "herdr --remote pihole01";
      latitude-h = "herdr --remote latitude";
      vm01-h = "herdr --remote vm01";
      otworkstation-h = "herdr --remote OTworkstation";
      work-debian-h = "herdr --remote sjensen@work-debian";
    };

    networking.networkmanager.enable = true;

    services.libinput = {
      enable = true;
      touchpad = {
        tapping = true;
        naturalScrolling = true;
        disableWhileTyping = true;
      };
    };

    hardware.bluetooth = {
      enable = true;
      powerOnBoot = true;
    };

    services.logind.settings.Login = {
      HandleLidSwitch = "suspend";
      HandleLidSwitchDocked = "ignore";
      HandleLidSwitchExternalPower = "ignore";
    };

    # Mac-parity shortcuts: when the Logitech keyboard is paired to the
    # MacBook, macOS auto-maps its Windows/Super key to Cmd with zero config
    # there. This mirrors that on latitude so Super+C/V/etc behaves like
    # Cmd+C/V does on the Mac, without touching the Mac side at all. Only
    # leftmeta is remapped, evdev-level via keyd so it works under both X11
    # and Wayland sessions; Ctrl itself is never touched, so a real Ctrl-C/
    # Ctrl-Z still SIGINTs/suspends in a terminal as normal. Copy/paste/cut
    # go to the X11-standard Ctrl-Insert/Shift-Insert/Shift-Delete bindings
    # (already honored by Konsole and xfce4-terminal with no extra config)
    # instead of literal Ctrl-C/V/X, so Super+C copies even with a terminal
    # focused instead of landing on SIGINT. Undo/select-all/find/save have no
    # such safe alternate binding, so those fall back to literal Ctrl-Z/A/F/S
    # — harmless almost everywhere, but Ctrl-Z suspends and Ctrl-S freezes
    # output (Ctrl-Q to resume) if one of those lands in a focused terminal.
    # Known trade-off: tapping Super alone to open the app launcher may stop
    # working, since keyd's layer() no longer passes through a bare tap.
    services.keyd = {
      enable = true;
      keyboards.default = {
        ids = [ "*" ];
        settings = {
          main = {
            leftmeta = "layer(cmd)";
          };
          "cmd:M" = {
            c = "C-insert"; # copy
            v = "S-insert"; # paste
            x = "S-delete"; # cut
            z = "C-z";      # undo
            a = "C-a";      # select all
            f = "C-f";      # find
            s = "C-s";      # save
          };
        };
      };
    };

    # keyd grabs the built-in keyboard and re-emits it as "keyd virtual
    # keyboard", which libinput treats as external, so disable-while-typing
    # never pairs it with the touchpad (palms brush the trackpad mid-typing,
    # very noticeable on airbook's big Apple trackpad). Marking the virtual
    # keyboard internal restores DWT under both X11 and Wayland (KWin reads
    # libinput quirks directly; services.libinput.* above is X11-only).
    environment.etc."libinput/local-overrides.quirks".text = ''
      [keyd virtual keyboard]
      MatchUdevType=keyboard
      MatchName=keyd virtual keyboard
      AttrKeyboardIntegration=internal
    '';

    # Enable keyboard backlight control for laptops (Dell, Lenovo, etc.)
    services.udev.extraRules = ''
      # Allow members of video group to control keyboard backlight
      ACTION=="add", SUBSYSTEM=="leds", KERNEL=="*::kbd_backlight", RUN+="${pkgs.coreutils}/bin/chgrp video /sys/class/leds/%k/brightness", RUN+="${pkgs.coreutils}/bin/chmod g+w /sys/class/leds/%k/brightness"
    '';

    programs.firefox.enable = true;
    # Firefox and Thunderbird settings are not declared in Nix: each profile
    # is set up once and copied between daily drivers with `profile-push`
    # (below), or restored from borg on a rebuilt host.
    programs.thunderbird.enable = true;

    # Ghostty sends TERM=xterm-ghostty over SSH. NixOS hosts have that entry
    # (enableAllTerminfo in common.nix), but non-NixOS devices don't, so
    # tmux/vim/less there fail with "Error opening terminal: xterm-ghostty".
    # ssh-terminfo copies the entry to each new host on first `ssh`;
    # ssh-env falls back to TERM=xterm-256color if that can't be done.
    # force: replaces the empty config.ghostty Ghostty created on first run.
    home-manager.users.scott = { ... }: {
      xdg.configFile."ghostty/config.ghostty" = {
        force = true;
        text = ''
          shell-integration-features = ssh-terminfo,ssh-env
        '';
      };
    };

    # Ghostty's ssh integration only wraps the plain `ssh` command, not
    # `tailscale ssh` (which every host alias in shell-aliases.nix uses). This
    # wrapper does the same for `tailscale ssh <host>`: once per host it
    # installs the xterm-ghostty entry in the remote ~/.terminfo (skipped if
    # the host already has it), and caches the host in
    # ~/.cache/ghostty-tailscale-terminfo. If that fails (no `tic` on the
    # remote, say), the session uses TERM=xterm-256color instead.
    programs.bash.interactiveShellInit = ''
      tailscale() {
        if [ "$1" = ssh ] && [ "$TERM" = xterm-ghostty ] && [ -n "$2" ] \
           && [ "''${2#-}" = "$2" ]; then
          local target=$2
          local cache=''${XDG_CACHE_HOME:-$HOME/.cache}/ghostty-tailscale-terminfo
          if ! grep -qxF "$target" "$cache" 2>/dev/null; then
            if infocmp -x xterm-ghostty 2>/dev/null \
               | command tailscale ssh "$target" \
                   'infocmp xterm-ghostty >/dev/null 2>&1 || tic -x - 2>/dev/null'; then
              mkdir -p "''${cache%/*}" && echo "$target" >> "$cache"
            else
              echo "tailscale ssh: couldn't install xterm-ghostty terminfo on $target; using xterm-256color" >&2
              TERM=xterm-256color command tailscale "$@"
              return
            fi
          fi
        fi
        command tailscale "$@"
      }
    '';

    services.wazuh-agent = {
      enable = true;
      manager = "wazuh.warthog-royal.ts.net";
      enrollmentPasswordFile = "/run/bitwarden-secrets/wazuh_agent_enrollment_password";
    };

    # mcp-nixos MCP server for Claude Code (NixOS/home-manager option lookups)
    programs.mcp-nixos.enable = true;

    # Default text editor for .txt and .conf files. mkDefault so a host can
    # pick its own (airbook-xfce uses Mousepad, hosts/airbook/desktop.nix).
    xdg.mime.defaultApplications = {
      "text/plain" = lib.mkDefault "geany.desktop";
      "text/x-config" = lib.mkDefault "geany.desktop";
    };

    # Aruba 2530 switch: SSH is key-only (2026-12-04). This RSA key is the
    # switch's only authorized key; a copy is kept in Bitwarden ("aruba2530
    # ssh"). The switch's Mocana SSH server only verifies SHA-1 ssh-rsa
    # signatures for user keys, hence PubkeyAcceptedAlgorithms. It's reachable
    # only from VLAN 1. Setup, quirks and recovery: jen_acres-network
    # STRUCTURE.md, "Switch Management Access".
    sops.secrets."ssh/aruba2530" = {
      owner = "scott";
      mode = "0400";
      path = "/home/scott/.ssh/aruba2530_rsa";
    };
    programs.ssh.extraConfig = ''
      Host aruba2530 aruba2530.mgmt.internal
        HostName 192.168.1.2
        User scott
        IdentityFile /home/scott/.ssh/aruba2530_rsa
        IdentitiesOnly yes
        PubkeyAcceptedAlgorithms ssh-rsa
    '';
    programs.ssh.knownHosts.aruba2530 = {
      hostNames = [ "aruba2530" "aruba2530.mgmt.internal" "192.168.1.2" ];
      publicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDCgX/aMjYwLb8TWyghdGVJ8Q8FXzafcHWhoGuPBGARjuYOhOcROSVpQg5/8YUsC/iaMKUP19obLQTBr6Jkq1WLy6bRB03xi6fhZ2FeRuSkdnOr2+DvWJVQWxPofBNSm50wDx5ZxpTWJuinNbhGJhc8oIJlMGWL0rusKUFtyLEHXpGVEtGRnoG4KvnMqG9FJVXu/lU8fr+cR1Yad/jp2cujpjLF3DRe7R98UueU5jvyvqTGThBPXia/Slpak9qVNzdZ+D2DLo/AGwnSi+PlvNkdIKaaLlCvue2Ifuq9IvDWF2TuQZiMca5melV8QzLaDnNUBuDub4XdKxXajh641WCH";
    };

    # OPNsense, ssh as scott with opnsense_admin_ed25519 (bitwarden-scott.nix).
    # Its ED25519 host key matched ssh-keyscan and latitude's known_hosts on
    # 2026-12-20. The tailnet doesn't advertise it (regular sshd, not Tailscale
    # SSH). After reinstalling the firewall, update the key here.
    programs.ssh.knownHosts.opnsense = {
      hostNames = [ "opnsense" "opnsense.warthog-royal.ts.net" ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBm/Nt7WO95gOfQ/C3fYhXbVrd7OsnhfzcgigUKFyYzq";
    };

    # Syncthing Tray, preconfigured with this host's and nas01's Syncthing.
    sops.secrets."syncthing_nas01_apikey" = {
      owner = "scott";
    };

    systemd.user.services.syncthingtray = {
      description = "Syncthing Tray";
      wantedBy = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      serviceConfig = {
        ExecStartPre = pkgs.writeShellScript "syncthingtray-configure" ''
          LOCAL_KEY=$(${pkgs.gnugrep}/bin/grep -oP '(?<=<apikey>)[^<]+' \
            "$HOME/.config/syncthing/config.xml")
          NAS01_KEY=$(cat /run/secrets/syncthing_nas01_apikey)

          ${pkgs.python3}/bin/python3 - "$LOCAL_KEY" "$NAS01_KEY" <<'PYEOF'
import configparser, sys, os
local_key, nas01_key = sys.argv[1], sys.argv[2]
path = os.path.join(os.environ['HOME'], '.config', 'syncthingtray.ini')
config = configparser.RawConfigParser()
config.optionxform = str
if os.path.exists(path):
    config.read(path)
if not config.has_section('tray'):
    config.add_section('tray')
for key, val in [
    (r'connections\1\apiKey',       f'@ByteArray({local_key})'),
    (r'connections\1\syncthingUrl', 'http://localhost:8384'),
    (r'connections\1\autoConnect',  'true'),
    (r'connections\1\label',        '${config.networking.hostName}'),
    (r'connections\2\apiKey',       f'@ByteArray({nas01_key})'),
    (r'connections\2\syncthingUrl', 'http://nas01.warthog-royal.ts.net:8384'),
    (r'connections\2\autoConnect',  'true'),
    (r'connections\2\label',        'nas01'),
    (r'connections\size',           '2'),
]:
    config.set('tray', key, val)
with open(path, 'w') as f:
    config.write(f, space_around_delimiters=False)
PYEOF
        '';
        ExecStart = "${pkgs.syncthingtray-minimal}/bin/syncthingtray --wait";
        Restart = "on-failure";
        RestartSec = 3;
      };
    };

    # Signal Desktop: keep running in the system tray when the window closes.
    # Only this one key of ~/.config/Signal/ephemeral.json is managed; Signal
    # rewrites the file on exit (window geometry), so it can't be a symlink.
    # Skipped until Signal has created the file on first launch.
    systemd.user.services.signal-tray-setting = {
      description = "Signal Desktop tray setting";
      wantedBy = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = pkgs.writeShellScript "signal-tray-setting" ''
          f="$HOME/.config/Signal/ephemeral.json"
          [ -f "$f" ] || exit 0
          # Signal running now would overwrite the edit on exit.
          ${pkgs.procps}/bin/pgrep -u "$USER" -x signal-desktop >/dev/null && exit 0
          ${pkgs.jq}/bin/jq -e '."system-tray-setting" == "MinimizeToSystemTray"' "$f" >/dev/null && exit 0
          tmp=$(mktemp)
          ${pkgs.jq}/bin/jq '."system-tray-setting" = "MinimizeToSystemTray"' "$f" > "$tmp" \
            && mv "$tmp" "$f"
        '';
      };
    };

    environment.systemPackages = with pkgs; [
      anki
      google-chrome  # unfree, allowed in common.nix
      geany
      gimp
      kdePackages.kclock  # countdown timers, stopwatch, alarms (works under XFCE too)
      git-lfs  # GRFICSv3 OT lab (large Docker image assets)
      syncthingtray-minimal
      wtfi2    # network path diagnostic TUI (binary: wtfi)
      python3Minimal
      uv            # Python project/venv manager (mtga-mcp: `uv sync`)
      wl-clipboard  # wl-copy/wl-paste (gh auth login, etc.; KDE is Wayland)
      xclip         # X11 sessions (airbook-xfce, latitude-xfce)
      claude-code
      muse-code  # Meta's terminal coding agent (`muse`; unfree, allowed in common.nix)
      herdr  # terminal workspace manager for AI coding agents; see the -h aliases

      # profile-push <thunderbird|firefox|mtga>: copy that app's profile (for
      # mtga: Heroic's config plus the game and its Wine prefix) from one
      # daily driver to the others over Tailscale SSH, refusing while the app
      # runs on any of them (source: scripts/profile-push.sh). tb-push is the
      # old name for the Thunderbird case.
      (writeShellScriptBin "profile-push" (builtins.readFile ../scripts/profile-push.sh))
      (writeShellScriptBin "tb-push" ''exec profile-push thunderbird "$@"'')
      # Claude desktop app is macOS/Windows only — no official Linux build or
      # nixpkgs package.

      # GPU-accelerated terminal emulator. Its terminfo entry already ships
      # system-wide via enableAllTerminfo in common.nix, so NixOS hosts handle
      # TERM=xterm-ghostty; other devices get it via the ssh-terminfo setting
      # and tailscale wrapper above.
      ghostty

      shotwell
      mpv

      # Pocket Casts: nixpkgs' Electron wrapper around play.pocketcasts.com
      # (no official Linux client).
      pocket-casts
      handbrake  # Video transcoding
      discord
      signal-desktop  # Signal messenger; links to the phone as a secondary device

      # Home Assistant: there is no official HA desktop/companion client for
      # Linux, so this is the community one (joshuar/go-hass-agent) — same role
      # as the official "home-assistant" companion app on macOS: it registers
      # the machine with HA as a device and reports sensors (battery, network,
      # power, app state) and receives notifications.
      #
      # Registration is automatic at login (the go-hass-agent unit below uses
      # the sops token home-assistant/agent_token). Manual equivalent, with a
      # long-lived access token from HA →
      # profile → security (HA listens on port 80, not 8123; this is HA's
      # advertised external URL, so it also works off-LAN over Tailscale):
      #   go-hass-agent register \
      #     --server https://ha01.warthog-royal.ts.net --token <token>
      # The go-hass-agent user service below then starts it at login.
      go-hass-agent

      # nixpkgs' go-hass-agent ships only the binary — upstream's own packages
      # include a .desktop file, so add the launcher entries by hand: one to
      # start the agent, one for HA's web dashboard. The agent entry starts
      # the systemd unit below rather than running the binary: a second copy
      # can't bind the agent's port (8223) and crashes the unit (airbook had
      # a menu-launched copy blocking it, 2026-11-26). Starting an
      # already-running unit does nothing.
      (makeDesktopItem {
        name = "go-hass-agent";
        desktopName = "Home Assistant Agent";
        comment = "Report this machine's sensors to Home Assistant";
        exec = "systemctl --user start go-hass-agent.service";
        categories = [ "Utility" ];
      })
      (makeDesktopItem {
        name = "home-assistant";
        desktopName = "Home Assistant";
        comment = "Jen Acres home automation dashboard";
        exec = "firefox --new-window https://ha01.warthog-royal.ts.net";
        categories = [ "Network" ];
      })

      libreoffice

      borgbackup
      unzip
      usbimager  # Write .img/.iso files to USB drives
      gparted    # Disk partitioning and formatting
      binutils   # strings, objdump, etc. — extract printable strings from binaries

      # 2D CAD
      librecad
      qcad

      # Backlight control (for screen and keyboard backlighting)
      brightnessctl

      xpra  # client for the idrive-app alias above

      # idrive-status — sands-bak01 is dedicated hardware, not a VM, so this
      # just SSHes straight in and runs idrive360-agent-status.sh (tracked in
      # ~/git/idrive360, deployed to /usr/local/bin there). A script rather
      # than a shell function so it works from any shell and can't be broken
      # by alias parse-order (see the unalias notes in hosts/nas01/default.nix).
      (writeShellScriptBin "idrive-status" ''
        ssh scott@sands-bak01.warthog-royal.ts.net /usr/local/bin/idrive360-agent-status.sh
      '')
    ];

    # HA long-lived access token for go-hass-agent registration (HA → profile
    # → security). One token shared by every daily driver; the agent also
    # keeps its own copy in preferences.toml once registered.
    sops.secrets."home-assistant/agent_token".owner = "scott";

    # Start go-hass-agent at login, registering it with HA first if needed.
    # "Registered" means `registered = true` in preferences.toml: an
    # unregistered first run also writes that file (just a [device] section),
    # so its mere existence proves nothing (latitude sat unregistered behind
    # that check 2026-11-19..26). If HA is unreachable, register fails and the
    # unit retries via Restart. Without the token (sops not set up yet) the
    # ExecCondition keeps the unit inactive instead of serving the web form.
    systemd.user.services.go-hass-agent = let
      prefs = "$HOME/.config/go-hass-agent/preferences.toml";
      token = config.sops.secrets."home-assistant/agent_token".path;
      isRegistered = ''${pkgs.gnugrep}/bin/grep -qx 'registered = true' "${prefs}" 2>/dev/null'';
    in {
      description = "Go Hass Agent — report sensors to Home Assistant";
      # pw-dump feeds the mic/webcam-in-use sensors.
      path = [ pkgs.pipewire ];
      wantedBy = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      serviceConfig = {
        ExecCondition = pkgs.writeShellScript "go-hass-agent-can-run" ''
          ${isRegistered} || [ -r ${token} ]
        '';
        ExecStartPre = pkgs.writeShellScript "go-hass-agent-register" ''
          # HA was renamed homeassistant -> ha01 on 2026-12-04 and the old
          # Tailscale name no longer resolves. Repoint an existing registration
          # in place (same webhook, same HA device) instead of re-registering,
          # which would create a new device and *_2 entity IDs.
          prefs="$HOME/.config/go-hass-agent/preferences.toml"
          if [ -f "$prefs" ] && ${pkgs.gnugrep}/bin/grep -q '://homeassistant\.warthog-royal\.ts\.net' "$prefs"; then
            ${pkgs.gnused}/bin/sed -i 's#://homeassistant\.warthog-royal\.ts\.net#://ha01.warthog-royal.ts.net#g' "$prefs"
          fi
          ${isRegistered} && exit 0
          # --force: an unregistered first run leaves a partial config behind.
          exec ${pkgs.go-hass-agent}/bin/go-hass-agent register --force \
            --server https://ha01.warthog-royal.ts.net \
            --token "$(< ${token})"
        '';
        ExecStart = "${pkgs.go-hass-agent}/bin/go-hass-agent run";
        Restart = "on-failure";
        RestartSec = 30;
      };
    };

    programs.nix-ld = {
      enable = true;
      libraries = with pkgs; [
        stdenv.cc.cc.lib
        zlib zstd bzip2 xz
        openssl libxcrypt libxcrypt-legacy
        curl libssh
        util-linux systemd attr acl libsodium
        libxml2 glib dbus
        libGL          # OpenCV / mediapipe / GPU ML backends
        libxcb         # OpenCV display support
      ];
    };
    my.printing = {
      enable = true;
      fonts.enable = true;
      repairTools = true;
      generateTestArtifacts = true;
    };
  };
}
