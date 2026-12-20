{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {

  # Needs bitwarden.nix (web password) and tailscale.nix (Serve, MagicDNS
  # forwarding). Not imported here: these module functions aren't deduplicated,
  # so a host that also imports them (or common.nix, for tailscale) would
  # declare their options twice. pihole-pi.nix imports them for the Pi.

  # Exports web UI / phone app domain edits to fkadriver/pihole-lists and syncs
  # them between the Pi-holes.
  imports = [ inputs.self.nixosModules.pihole-lists-sync ];

  config = {
    environment.systemPackages = [
      pkgs.bind       # dig, nslookup
      pkgs.pihole-ftl # pihole-FTL CLI (service module doesn't add binary to PATH)
    ];

    # Pi-hole owns port 53 — disable resolved's stub listener so it doesn't conflict.
    # resolved is enabled by tailscale.nix, so we force it off here.
    services.resolved = lib.mkForce { enable = false; };

    # Use Pi-hole for local DNS with Cloudflare Family (malware + adult content blocking) as out-of-band fallback during boot
    networking.nameservers = lib.mkDefault [ "127.0.0.1" "1.1.1.3" ];

    # Local DNS entries — shared across all Pi-hole instances.
    # Only names OPNsense can't hold live here (Scott, 2026-12-06): overrides of
    # public domains (the Cync names). *.warthog-royal.ts.net is never static:
    # Pi-hole forwards it to MagicDNS (misc.dnsmasq_lines), so Tailscale is its
    # only source (Scott, 2026-12-06; the opnsense/unifi LAN overrides were
    # removed). Every LAN device name comes from OPNsense Dnsmasq, forwarded
    # per network by dns.revServers below as <name>.<net>.internal (servers, mgmt,
    # wifi, guest, iot, cailin). Bare names (unifi, aruba2530, ...) are forwarded
    # too (FTL adds server=// for each revServer) and answered from OPNsense's
    # hosts file; the UniFi APs look up "unifi" to find the controller.
    # Flat <name>.internal can't be forwarded: FTL always adds local=/internal/,
    # so those names (ha01.internal, unifi.internal, ...) were retired on
    # 2026-12-06 in favour of the per-network names.
    networking.extraHosts = ''
      # Cync LAN names, duplicated from misc.dnsmasq_lines below so the
      # hosts-only push in deploy-piholes.sh carries them too.
      192.168.21.21 cm.gelighting.com cm-sec.gelighting.com cm-ge.xlink.cn
    '';

    # Local DNS-over-TLS forwarder (2026-12-20). The inline T-Mobile gateway intercepts
    # all plain DNS on port 53 (UDP and TCP, to any address): it answers itself, breaks
    # DNSSEC's TCP fallback and silently bypasses the Cloudflare Family upstream.
    # Port 853 is not touched, so FTL asks this loopback-only Unbound (127.0.0.1:5335),
    # which talks TLS to Cloudflare Family. Unbound doesn't validate DNSSEC itself
    # (iterator only, no root trust anchor): Cloudflare validates upstream, the TLS
    # connection is authenticated, and it avoids depending on the root KSK rollover.
    # OPNsense rule 860 lets the Pi-holes (Pi_hole_Sources) out on 853; everyone else
    # stays blocked.
    services.unbound = {
      enable = true;
      resolveLocalQueries = false;
      enableRootTrustAnchor = false;
      settings = {
        server = {
          interface = [ "127.0.0.1" ];
          port = 5335;
          access-control = [ "127.0.0.0/8 allow" ];
          do-ip6 = false;
          hide-identity = true;
          hide-version = true;
          prefetch = true;
          module-config = "\"iterator\"";
          tls-cert-bundle = "/etc/ssl/certs/ca-certificates.crt";
        };
        forward-zone = [
          {
            name = ".";
            forward-tls-upstream = true;
            forward-addr = [
              "1.1.1.3@853#family.cloudflare-dns.com"
              "1.0.0.3@853#family.cloudflare-dns.com"
            ];
          }
        ];
      };
    };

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
      # pubads.g.doubleclick.net. Hagezi's companion allowlist
      # whitelist-referral-native.txt was dropped 2026-12-18: it un-blocked
      # ad.doubleclick.net and other sponsored-link redirectors, and Scott
      # prefers those clicks fail. Its URL is in removedLists in
      # pihole-ftl-setup below, since that script only ever adds lists.
      # Deliberately NOT added: native.amazon.txt — the Blink camera and
      # TP-Link/Tapo doorbells on this network only talk to their core cloud
      # API domains (immedia-semi.com, *.i.tplinknbu.com); no ad/tracking
      # subdomains were observed, and no Alexa/Fire TV/Kindle device is on
      # this network to justify it.
      lists = [
        {
          # Multi PRO (pro.txt), stepped up from Multi Normal (multi.txt) 2026-12-20.
          # Trial: if something breaks, allowlist the domain or revert to multi.txt.
          url = "https://gitlab.com/hagezi/mirror/-/raw/main/dns-blocklists/adblock/pro.txt";
          type = "block";
          enabled = true;
          description = "Hagezi Multi PRO blocklist";
        }
        {
          url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/tif.medium.txt";
          type = "block";
          enabled = true;
          description = "Hagezi Threat Intelligence Feeds (medium): malware/phishing/C2";
        }
        {
          # Stops the TVs/Rokus/iPhones from using DoH/VPN/proxies to bypass Pi-hole.
          url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/doh-vpn-proxy-bypass.txt";
          type = "block";
          enabled = true;
          description = "Hagezi DoH/VPN/Proxy bypass blocklist";
        }
        {
          # Dynamic-DNS domains, a common IoT malware C2 channel; nothing here uses one.
          url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/dyndns.txt";
          type = "block";
          enabled = true;
          description = "Hagezi DynDNS blocklist";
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
        # Personal additions on top of Hagezi, edited in their own repo
        # (github.com/fkadriver/pihole-lists) so a domain change needs only a
        # push + gravity update, not a rebuild of both Pi-holes.
        {
          url = "https://raw.githubusercontent.com/fkadriver/pihole-lists/main/block.txt";
          type = "block";
          enabled = true;
          description = "Personal blocklist (fkadriver/pihole-lists)";
        }
        {
          url = "https://raw.githubusercontent.com/fkadriver/pihole-lists/main/allow.txt";
          type = "allow";
          enabled = true;
          description = "Personal allowlist (fkadriver/pihole-lists)";
        }
      ];

      settings = {
        # misc.syslog sends FTL's own process logs to syslog (startup, errors, etc.)
        # DNS query logs go to files.log.dnsmasq (/var/log/pihole/pihole.log) — not syslog.
        # rsyslogd tails that file via imfile (pihole-pi.nix on the Pi, the
        # host config on vm02) and sends the queries to Wazuh.
        misc.syslog = true;
        # Allow pihole-set-password to write pwhash via pihole-FTL --config.
        # The NixOS pihole-ftl module defaults misc.readOnly = true (preventing all
        # config writes), which silently blocks pwhash from being set.
        misc.readOnly = false;

        # FTL's built-in NTP client polled pool.ntp.org hourly and raised an NTP
        # warning in the web UI every time a Starlink blip timed out a reply.
        # systemd-timesyncd already keeps the clock synced, so the second client
        # adds nothing. The NTP *server* (ntp.ipv4/ipv6) stays on.
        ntp.sync.active = false;

        dns = {
          # Cloudflare Family DNS (malware + adult content blocking), primary/secondary.
          # Switched from 1.1.1.2/1.0.0.2 + Google 8.8.8.8 on 2026-12-20: no unfiltered
          # fallback, so every upstream answer is filtered.
          # Note: DoH (https://security.cloudflare-dns.com/dns-query) is NOT used
          # here — dnsmasq's DoH bootstrap syntax is incompatible with the pihole
          # upstream format and causes dnsmasq to fail on startup.
          # Cloudflare Family over DoT via the local Unbound above (127.0.0.1:5335); plain
          # 1.1.1.3/1.0.0.3 on port 53 would be intercepted by the T-Mobile gateway.
          upstreams = [ "127.0.0.1#5335" ];
          # DNSSEC validation OFF (2026-12-20). The T-Mobile gateway sits inline in front
          # of OPNsense and transparently intercepts all port-53 traffic, UDP and TCP, to
          # any address: it answers UDP itself and closes TCP/53 right after the query.
          # The root DNSKEY answer is too big for UDP, so FTL's TCP retry dies, no keys
          # arrive, and every lookup SERVFAILs once the cached keys expire (vm02 first).
          # Side effect: the Cloudflare Family upstream is not actually being asked, so its
          # malware/adult filtering is also lost while the gateway intercepts. Real fix:
          # the local DoT forwarder (above) now fixes the filtering; DNSSEC stays off until
          # it has been checked end to end.
          dnssec = lib.mkDefault false;
          # Serve all interfaces so LAN clients can use Pi-hole for DNS
          listeningMode = "ALL";
          # Reply with Pi-hole's IP address for blocked queries (vs null/NXDOMAIN)
          blocking.mode = "IP";
          # Conditional forwarding — forward reverse lookups for each VLAN
          # to the corresponding gateway so Pi-hole resolves local hostnames.
          # Dnsmasq listens on port 5353 (port 53 is taken by Unbound on OPNsense).
          # Append #5353 so Pi-hole sends PTR queries to the right port.
          # The 4th field also forwards that network's domain (forward lookups of
          # DHCP clients and OPNsense host entries), e.g. vm01.servers.internal.
          # OPNsense's domains were renamed to <net>.internal on 2026-12-06 (were
          # local, wifi.local, guest.local, cailin.lan; IoT iot.lan -> iot.internal).
          revServers = [
            "true,192.168.1.0/24,192.168.1.1#5353,mgmt.internal"
            "true,192.168.10.0/24,192.168.10.1#5353,servers.internal"
            "true,192.168.11.0/24,192.168.11.1#5353,wifi.internal"
            "true,192.168.20.0/24,192.168.20.1#5353,guest.internal"
            "true,192.168.21.0/24,192.168.21.1#5353,iot.internal"
            "true,192.168.30.0/24,192.168.30.1#5353,cailin.internal"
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
          # Same idea for the revServers' forward domains: .internal is
          # ICANN-reserved and never delegated, so dnsmasq's DS lookup for it
          # got a "negative DS reply without NS record" warning in the web UI.
          "trust-anchor=internal"

          # dnsmasq's default limit is 150 in-flight upstream queries. When a
          # Starlink drop stalls the upstreams for a couple of seconds, queries
          # pile up past it ("Maximum number of concurrent DNS queries reached",
          # ~10/day on pihole01 in Dec 2026). Both hosts have RAM to spare.
          "dns-forward-max=500"

          # Cync LAN (Home Assistant, homeassist repo): Cync/GE Wi-Fi lights phone
          # home to these hosts; answering with the HA Green makes them connect to
          # the cync_lan listener (TCP 23779) instead of Cync's cloud. Network-wide,
          # so the Cync phone app's cloud control channel also can't reach the real
          # cloud while on the home network. Power-cycle the lights after rebuilding.
          "address=/cm.gelighting.com/192.168.21.21"
          "address=/cm-sec.gelighting.com/192.168.21.21"
          "address=/cm-ge.xlink.cn/192.168.21.21"

          # Tailnet names come only from Tailscale (Scott, 2026-12-06): forward
          # warthog-royal.ts.net to MagicDNS on this Pi's tailscaled. Clients that
          # don't run Tailscale themselves (Home Assistant's containers, for its
          # UniFi integration at unifi.warthog-royal.ts.net) get the 100.x answer.
          # ts.net isn't DNSSEC-signed, so validation doesn't reject it.
          "server=/warthog-royal.ts.net/100.100.100.100"
        ];
        webserver = {
          interface.theme = "default-dark";
          api = {
            # Exclude local infrastructure from Top Domain/Client lists and query log
            excludeDomains = [ "^unifi$" "^unifi\\.lan$" "^unifi\\.servers\\.internal$" ];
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
    # The upstream unit is a plain oneshot, inactive once it exits, and
    # switch-to-configuration only restarts *active* units. So a rebuild that
    # changed only this script (adding or removing lists) never re-ran it until
    # FTL next restarted. Seen 2026-12-18 twice: the Referral Native removal and
    # the pihole-lists-sync subscriptions both needed a manual restart.
    # RemainAfterExit keeps it active so a changed script restarts on switch;
    # PartOf keeps the old behaviour of re-running it whenever FTL restarts.
    systemd.services.pihole-ftl-setup.partOf = [ "pihole-ftl.service" ];
    systemd.services.pihole-ftl-setup.serviceConfig.RemainAfterExit = true;

    systemd.services.pihole-ftl-setup.serviceConfig.ExecStart = let
      pihole = pkgs.pihole;
      curl   = pkgs.curl;
      jq     = pkgs.jq;
      lists  = config.services.pihole-ftl.lists;
      # Lists once managed above and since dropped. addList never deletes
      # anything (lists added from the phone app must survive), so retired
      # ones are deleted explicitly. Safe to leave here: a missing list is a 404.
      removedLists = [
        { type = "allow"; url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/refs/heads/main/adblock/whitelist-referral-native.txt"; }
      ];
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

      # DELETE /api/lists/{address}?type=... — 204 removed, 404 already gone.
      removeList() {
        local type="$1" address="$2" enc code
        enc=$(${jq}/bin/jq -rn --arg a "$address" '$a|@uri')
        code=$(${curl}/bin/curl -skS -o /dev/null -w "%{http_code}" -X DELETE \
          "''${API_URL}lists/$enc?type=$type" -H "sid: ''${SID}")
        case "$code" in
          204) echo "Removed $type list: $address" ;;
          404) ;;
          *) echo "Error removing $type list $address: HTTP $code"; any_failed=1 ;;
        esac
      }

      ${lib.concatMapStrings (l: ''
        removeList ${lib.escapeShellArg l.type} ${lib.escapeShellArg l.url}
      '') removedLists}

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
    # does, not just in-place truncation, so forwarding to the syslog bridge should keep
    # working without our old copytruncate-specific workaround.

    # Expose Pi-hole web UI over Tailscale with HTTPS (tailnet-only, not public)
    # Accessible at https://<host>.<tailnet>.ts.net after Tailscale authenticates.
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
        # Two serve units on one host (vm02: Pi-hole + go2rtc) can race at
        # boot: tailscaled rejects the second concurrent change with "etag
        # mismatch" (2026-12-14). Retry instead of staying failed.
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };
  };
}
