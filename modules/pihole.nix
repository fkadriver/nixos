{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {

  imports = [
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
        # forwarding to log01 and don't need TLS/gcrypt features.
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
    environment.systemPackages = with pkgs; [
      age        # encryption tool for SOPS
      sops       # secret operations
      bind       # dig, nslookup
      pihole-ftl # pihole-FTL CLI (service module doesn't add binary to PATH)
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
      ts-ssh-pihole02 = "tailscale ssh scott@pihole02";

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
    # fails on any listed module that isn't present (pihole02; pihole01's
    # nixos-raspberrypi sets allowMissing).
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

    # Pi-hole owns port 53 — disable resolved's stub listener so it doesn't conflict.
    # resolved is enabled by tailscale.nix, so we force it off here.
    services.resolved = lib.mkForce { enable = false; };

    # Forward syslog and pihole DNS query logs to log01.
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

        # Forward all messages (syslog + pihole DNS queries) to log01.
        # Tag="pihole-dns:" (with colon) means syslogtag arrives at log01 as
        # "pihole-dns:" — the colon causes Wazuh's syslog pre-decoder to extract
        # program_name, which gates the pihole-dns decoder.
        action(type="omfwd"
          target="log01.warthog-royal.ts.net"
          port="514"
          protocol="tcp"
          queue.type="LinkedList"
          queue.filename="log01fwd"
          queue.diskQueueType="disk"  # classic engine; see modules/common.nix
          queue.maxdiskspace="200m"
          queue.saveonshutdown="on"
          action.resumeRetryCount="-1"
          action.resumeInterval="30")
      '';
    };

    # Use Pi-hole for local DNS with Cloudflare malware-blocking as out-of-band fallback during boot
    networking.nameservers = lib.mkDefault [ "127.0.0.1" "1.1.1.2" ];

    # Local DNS entries — shared across all Pi-hole instances
    # Each bare name also gets a .internal name (2026-12-03). systemd-resolved
    # clients (the NixOS hosts) never send a single-label name to DNS, only
    # name.<search domain>, so a bare name like aruba2530 doesn't resolve there;
    # a dotted name does. Bare names stay for clients and configs that already
    # use them. Use the .internal name in new configs. .internal is the
    # reserved private TLD (macOS sends .local to mDNS instead).
    networking.extraHosts = ''
      192.168.10.21 unifi unifi.internal
      # OPNsense web UI FQDN: LAN-side answer so non-Tailscale clients get the
      # LAN address and the Tailscale LE certificate still matches. Tailscale
      # clients resolve this via MagicDNS (100.x) instead and never ask Pi-hole.
      192.168.1.1   opnsense.warthog-royal.ts.net
      # UniFi controller's Tailscale Serve FQDN, for Home Assistant (homeassist
      # repo): HA's containers don't use MagicDNS, and the controller's LE cert is
      # only served on its Tailscale address. /etc/hosts (not dns.hosts) so AAAA
      # gets NODATA instead of NXDOMAIN, which musl treats as "no such name".
      100.123.7.26  unifi.warthog-royal.ts.net
      192.168.1.2   aruba2530 aruba2530.internal  # HPE Aruba 2530-24G PoE+ (SW01)
      192.168.1.3   sw02 sw02.internal  # TL-SG108E
      192.168.11.50 LBP162 lbp162.internal  # Canon LBP
      192.168.11.51 Ender3V3KE ender3v3ke.internal  # Creality Ender-3 KEv3
      192.168.10.19 idrac-nas01 idrac-nas01.internal  # iDRAC8 - nas01's T330 remote management (see docs/nas01.md)
      # Home Assistant Green (homeassist repo): DHCP reservation in OPNsense
      # Dnsmasq Hosts. LAN name for clients without Tailscale (e.g. the work Mac).
      # .internal, not .local: macOS sends .local to mDNS and never asks Pi-hole.
      # Host renamed ha01 on 2026-12-04; homeassistant.internal dropped 2026-12-06
      # once the closet display moved to ha01.internal (the work Mac uses the IP).
      192.168.21.21 ha01 ha01.internal
      # Cync LAN names, duplicated from misc.dnsmasq_lines below: pihole02 is
      # HOSTS_ONLY in deploy-piholes.sh, so only /etc/hosts reaches it.
      192.168.21.21 cm.gelighting.com cm-sec.gelighting.com cm-ge.xlink.cn
    '';

    # Pi-hole FTL daemon
    services.pihole-ftl = {
      enable = true;
      openFirewallDNS = true;
      openFirewallWebserver = true;

      # Block and allow lists — managed here; user-added lists via Pi-Remote persist in gravity.db
      #
      # The native.* lists below target vendor telemetry/ACR/ad-SDK traffic for
      # specific device classes on this network (Samsung TVs, Roku, Apple
      # phones/laptops) — added 2026-10-25 after a query-log review showed
      # Samsung TVs phoning home to samsungacr.com (Automatic Content
      # Recognition) and samsungpositioning.com (location) in addition to ad
      # traffic, and Roku hitting osm-ads.delivery.roku.com /
      # pubads.g.doubleclick.net. whitelist-referral-native.txt (below) is
      # Hagezi's companion allowlist specifically meant to pair with these
      # native.* lists so core device/app functionality doesn't break.
      # Deliberately NOT added: native.amazon.txt — the Blink camera and
      # TP-Link/Tapo doorbells on this network only talk to their core cloud
      # API domains (immedia-semi.com, *.i.tplinknbu.com); no ad/tracking
      # subdomains were observed, and no Alexa/Fire TV/Kindle device is on
      # this network to justify it.
      lists = [
        {
          url = "https://gitlab.com/hagezi/mirror/-/raw/main/dns-blocklists/adblock/multi.txt";
          type = "block";
          enabled = true;
          description = "Hagezi Multi blocklist";
        }
        {
          url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/native.samsung.txt";
          type = "block";
          enabled = true;
          description = "Hagezi Samsung native tracking/ACR/ads blocklist";
        }
        {
          url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/native.roku.txt";
          type = "block";
          enabled = true;
          description = "Hagezi Roku native tracking/ads blocklist";
        }
        {
          url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/native.apple.txt";
          type = "block";
          enabled = true;
          description = "Hagezi Apple native tracking/ads blocklist";
        }
        {
          url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/whitelist-referral-native.txt";
          type = "allow";
          enabled = true;
          description = "Hagezi Referral Native allowlist";
        }
      ];

      settings = {
        # misc.syslog sends FTL's own process logs to syslog (startup, errors, etc.)
        # DNS query logs go to files.log.dnsmasq (/var/log/pihole/pihole.log) — not syslog.
        # rsyslogd tails that file via imfile and forwards queries to log01.
        misc.syslog = true;
        # Allow pihole-set-password to write pwhash via pihole-FTL --config.
        # The NixOS pihole-ftl module defaults misc.readOnly = true (preventing all
        # config writes), which silently blocks pwhash from being set.
        misc.readOnly = false;

        dns = {
          # Cloudflare malware-blocking DNS (primary/secondary) + Google fallback.
          # Note: DoH (https://security.cloudflare-dns.com/dns-query) is NOT used
          # here — dnsmasq's DoH bootstrap syntax is incompatible with the pihole
          # upstream format and causes dnsmasq to fail on startup.
          upstreams = [ "1.1.1.2" "1.0.0.2" "8.8.8.8" ];
          dnssec = true;
          # Serve all interfaces so LAN clients can use Pi-hole for DNS
          listeningMode = "ALL";
          # Reply with Pi-hole's IP address for blocked queries (vs null/NXDOMAIN)
          blocking.mode = "IP";
          # Conditional forwarding — forward reverse lookups for each VLAN
          # to the corresponding gateway so Pi-hole resolves local hostnames.
          # Dnsmasq listens on port 5353 (port 53 is taken by Unbound on OPNsense).
          # Append #5353 so Pi-hole sends PTR queries to the right port.
          # A 4th field also forwards that domain's forward lookups (DHCP client
          # names), e.g. roomba.iot.internal. VLAN 21's DHCP domain was renamed
          # iot.lan -> iot.internal in OPNsense on 2026-12-06.
          revServers = [
            "true,192.168.1.0/24,192.168.1.1#5353"
            "true,192.168.10.0/24,192.168.10.1#5353"
            "true,192.168.11.0/24,192.168.11.1#5353"
            "true,192.168.20.0/24,192.168.20.1#5353"
            "true,192.168.21.0/24,192.168.21.1#5353,iot.internal"
            "true,192.168.30.0/24,192.168.30.1#5353"
          ];
          specialDomains = {
            # Block iCloud Private Relay to prevent Apple devices bypassing Pi-hole
            iCloudPrivateRelay = false;
          };
        };
        # RFC1918 reverse zones (168.192.in-addr.arpa etc.) are delegated to the
        # AS112 project, which returns an authenticated, DNSSEC-signed NXDOMAIN
        # for them. With dns.dnssec enabled, dnsmasq's validator treats that
        # signed "zone doesn't exist" proof as bogus and SERVFAILs the PTR/A
        # answers we get back from the revServers above — bogus-priv (on by
        # default) doesn't cover this case, only the older unsigned/empty one.
        # Negative trust anchors tell dnsmasq to treat these specific zones as
        # deliberately unsigned instead of walking the (poisoned) AS112 chain.
        # One per revServers CIDR above.
        misc.dnsmasq_lines = [
          "trust-anchor=1.168.192.in-addr.arpa"
          "trust-anchor=10.168.192.in-addr.arpa"
          "trust-anchor=11.168.192.in-addr.arpa"
          "trust-anchor=20.168.192.in-addr.arpa"
          "trust-anchor=21.168.192.in-addr.arpa"
          "trust-anchor=30.168.192.in-addr.arpa"

          # Cync LAN (Home Assistant, homeassist repo): Cync/GE Wi-Fi lights phone
          # home to these hosts; answering with the HA Green makes them connect to
          # the cync_lan listener (TCP 23779) instead of Cync's cloud. Network-wide,
          # so the Cync phone app's cloud control channel also can't reach the real
          # cloud while on the home network. Power-cycle the lights after rebuilding.
          "address=/cm.gelighting.com/192.168.21.21"
          "address=/cm-sec.gelighting.com/192.168.21.21"
          "address=/cm-ge.xlink.cn/192.168.21.21"
        ];
        webserver = {
          interface.theme = "default-dark";
          api = {
            # Exclude local infrastructure from Top Domain/Client lists and query log
            excludeDomains = [ "^unifi$" "^unifi\\.lan$" ];
            excludeClients = [ "^unifi$" "^unifi\\.lan$" ];
          };
        };
      };
    };

    # Pi-hole web admin interface (ports: plain number = HTTP, "Ns" suffix = HTTPS)
    services.pihole-web = {
      enable = true;
      ports = [ "80" ];
    };

    # Open HTTP/HTTPS for the web UI (pihole-web handles ports, but firewall must allow them)
    networking.firewall.allowedTCPPorts = [ 22 80 443 ];

    services.openssh = {
      enable = true;
      settings.PasswordAuthentication = false;
    };

    # Fetch the Pi-hole web password (plaintext) from Bitwarden at boot.
    # The "Pi-Hole" item's password field holds the plaintext web UI password.
    services.bitwarden = {
      enable = true;
      secrets.pihole_pwhash = {
        name = "pihole_pwhash";
        itemId = "Pi-Hole";
        field = "password";
        owner = "root";
        mode = "0400";
      };
    };

    # Set the Pi-hole web password before pihole-ftl starts.
    # pihole-FTL --config hashes the plaintext using BALLOON-SHA256 before writing to pihole.toml.
    # RemainAfterExit must be absent (false) so this service re-runs on every pihole-ftl
    # restart. With RemainAfterExit = true, systemd sees the service as "active" and skips
    # re-running it even after pihole-ftl is restarted (e.g. after nixos-rebuild switch),
    # causing the pwhash to be lost because pihole.toml is regenerated from Nix on rebuild.
    systemd.services.pihole-set-password = {
      description = "Set Pi-hole web password from Bitwarden secret";
      after    = [ "bitwarden-secrets-sync.service" ];
      wants    = [ "bitwarden-secrets-sync.service" ];
      before   = [ "pihole-ftl.service" ];
      wantedBy = [ "pihole-ftl.service" ];
      serviceConfig = {
        Type = "oneshot";
        # Skip gracefully if bitwarden-secrets-sync didn't produce the secret file.
        # pihole-ftl will still start; password can be set once bw sync recovers.
        ExecStart = pkgs.writeShellScript "pihole-set-password" ''
          if [ ! -f /run/bitwarden-secrets/pihole_pwhash ]; then
            echo "pihole_pwhash not available yet — skipping password set" >&2
            exit 0
          fi
          ${pkgs.pihole-ftl}/bin/pihole-FTL \
            --config webserver.api.password \
            "$(< /run/bitwarden-secrets/pihole_pwhash)"
        '';
      };
    };

    systemd.services.pihole-ftl = {
      after = [ "pihole-set-password.service" ];
      wants = [ "pihole-set-password.service" ];
    };

    # pihole-FTL v6.4 moved the list `type` field from the JSON body to a URL
    # query parameter (POST /api/lists?type=block). The nixpkgs pihole-ftl module
    # still sends type in the body, causing pihole-ftl-setup to fail and leaving
    # the gravity database empty after every deploy/reboot.
    #
    # Patch: override ExecStart with a corrected script that extracts type from
    # the list definition and passes it as ?type=<type> in the URL instead.
    systemd.services.pihole-ftl-setup.serviceConfig.ExecStart = let
      pihole = pkgs.pihole;
      curl   = pkgs.curl;
      jq     = pkgs.jq;
      lists  = config.services.pihole-ftl.lists;
    in lib.mkForce (pkgs.writeShellScript "pihole-ftl-setup-start" ''
      set -eo pipefail

      # Download MAC vendor database (non-fatal)
      ${curl}/bin/curl --retry 3 --retry-delay 5 \
        "https://ftl.pi-hole.net/macvendor.db" \
        -o "/var/lib/pihole/macvendor.db" \
        || echo "Failed to download MAC database (non-fatal)"

      # Initialize gravity.db if missing
      if [ ! -f /var/lib/pihole/gravity.db ]; then
        ${pihole}/bin/pihole -g
        # bash's builtin `kill` doesn't understand real-time signal names like
        # SIGRTMIN (only external kill binaries do, and even those want "RTMIN"
        # without the SIG prefix) — it errors "invalid signal specification" and,
        # combined with `set -e`, aborts this script before lists ever get added.
        # Signal FTL's main PID directly with util-linux kill. It needs the
        # "RTMIN+0" spelling: plain "RTMIN" and "SIGRTMIN" are rejected
        # (tested, util-linux 2.42.4). Not `systemctl kill`: this unit runs as User=pihole, and
        # without polkit that's "Access denied", which under `set -e` aborted
        # the script before any list was added. That only happens on a fresh
        # card (no gravity.db yet) — pihole01's new card, 2026-11-18. FTL also
        # runs as pihole, so a plain kill is allowed. Non-fatal: the
        # `pihole -g` at the end reloads FTL anyway.
        ftl_pid=$(systemctl show --property=MainPID --value pihole-ftl.service)
        if [ -n "$ftl_pid" ] && [ "$ftl_pid" != 0 ]; then
          ${pkgs.util-linux}/bin/kill --signal RTMIN+0 "$ftl_pid" \
            || echo "Could not signal pihole-FTL (pid $ftl_pid); continuing"
        fi
      fi

      source ${pihole}/share/pihole/advanced/Scripts/api.sh
      source ${pihole}/share/pihole/advanced/Scripts/utils.sh

      for i in 1 2 3; do (TestAPIAvailability) && break; echo "Retrying API..."; sleep 0.5; done
      LoginAPI

      any_failed=0

      addList() {
        local type="$1" address="$2" comment="$3"
        local payload
        payload=$(printf '{"address":"%s","comment":"%s","enabled":true}' "$address" "$comment")
        echo "Adding $type list: $address"
        local result
        result=$(PostFTLData "lists?type=$type" "$payload")
        # .lists[0].id (indexed access) rather than .lists.[].id (iterate-all)
        # because a "database_error" response has no .lists key at all — jq
        # treats a missing key as null, and null[0] is a safe no-op, but
        # null[] ("iterate over null") is a hard jq error. That error, hit via
        # a failing command substitution assigned to `local`, is exactly the
        # kind of failure `set -e` treats as fatal — it silently killed this
        # whole script (and every list after the first) on every rebuild once
        # gravity.db already had multi.txt from a prior run. Discovered
        # 2026-10-25 when a rebuild's "new" lists never actually loaded.
        local id
        id=$(${jq}/bin/jq -r '.lists[0].id? // empty' <<< "$result" 2>/dev/null || true)
        if [ -n "$id" ]; then
          echo "Added list ID $id"
          return
        fi
        local hint
        hint=$(${jq}/bin/jq -r '.error.hint // empty' <<< "$result" 2>/dev/null || true)
        if [ "$hint" = "The item is already present" ]; then
          echo "Already present, skipping: $address"
          return
        fi
        echo "Error: $(${jq}/bin/jq -r '.error.message // .processed.errors.[].error // "unknown"' <<< "$result")"
        any_failed=1
      }

      ${lib.concatMapStrings (l: ''
        addList ${lib.escapeShellArg l.type} ${lib.escapeShellArg l.url} ${lib.escapeShellArg (l.description or "")}
      '') lists}

      ${pihole}/bin/pihole -g
      exit $any_failed
    '');


    # pihole-ftl's NixOS module now rotates /var/log/pihole/pihole.log itself
    # (services.logrotate.settings.pihole-dnsmasq, upstream, via SIGUSR2 to
    # make FTL reopen the file — the actual documented pi-hole mechanism,
    # https://docs.pi-hole.net/ftldns/signals/#sigusr2). Our own duplicate
    # rule for the same file (removed here) started colliding with it after
    # a nixpkgs update added that upstream rule — logrotate's checkConfig
    # rejects two rules for the same path. rsyslog's imfile watches in
    # Mode="inotify" below, which detects the rename+recreate this rotation
    # does, not just in-place truncation, so forwarding to log01 should keep
    # working without our old copytruncate-specific workaround.

    # Expose Pi-hole web UI over Tailscale with HTTPS (tailnet-only, not public)
    # Accessible at https://pihole0x.<tailnet>.ts.net after Tailscale authenticates.
    systemd.services.tailscale-serve-pihole = {
      description = "Configure Tailscale Serve for Pi-hole web UI";
      after = [ "tailscaled.service" "tailscaled-autoconnect.service" ];
      wants = [ "tailscaled.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.tailscale ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Wait for Tailscale to authenticate before configuring serve
        ExecStartPre = pkgs.writeShellScript "wait-for-tailscale" ''
          until tailscale status >/dev/null 2>&1; do
            sleep 2
          done
        '';
        ExecStart = "${pkgs.tailscale}/bin/tailscale serve --bg http://localhost:80";
      };
    };
  };
}
