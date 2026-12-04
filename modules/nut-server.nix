# NUT (Network UPS Tools) server for the closet UPS (CyberPower CP1500PFCLCD,
# USB 0764:0601, usbhid-ups driver). The host with the UPS's USB cable runs
# the driver + upsd and is the upsmon primary. Other hosts (nut-client.nix,
# upsmon secondary) and Home Assistant read it over Tailscale on port 3493.
#
# Lives on vm01 (2026-11-27 to 11-30 and again since 2026-12-03). It ran on
# nas01 from 2026-11-30 to 12-03, where the CyberPower driver hit USB I/O
# errors and went stale four times (none in three days on vm01). One of those,
# during the 2026-12-03 power-down test, made upsmon force a shutdown at 39%
# charge. vm01 is a laptop: its own battery keeps it up after the UPS cuts its
# outlets, so it can stay the primary through the whole outage (stayUp below)
# instead of shutting down with everything else. Per
# jen-acres-network-docs 12_UPS_POWER.md.
#
# Same access pattern as shutdown-listener.nix: upsd binds all addresses but
# the firewall only opens 3493 on tailscale0, so HA (IoT VLAN) reaches it
# without a VLAN firewall hole, and binding 0.0.0.0 avoids racing tailscale0
# coming up at boot.
#
# Passwords are generated on the host on first start (/var/lib/nut-passwords),
# not kept in sops: nothing but upsd and its clients need them. upsmon's is
# root-only; the read-only homeassistant one is wheel-readable
# (`cat /var/lib/nut-passwords/homeassistant`).
{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

let
  cfg = config.services.nutServer;
  pwDir = "/var/lib/nut-passwords";
in
{
  options.services.nutServer = {
    enable = lib.mkEnableOption "NUT server for the closet UPS over USB";

    upsName = lib.mkOption {
      type = lib.types.str;
      default = "closet";
      description = "NUT name of the UPS (clients use <name>@<host>).";
    };

    killPower = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Tell the UPS to cut its outlets at the end of this host's low-battery
        shutdown (so everything reboots when mains returns). Only safe on the
        last host to go down, once every other host is a NUT client. Ignored
        when stayUp is set (the endgame service cuts power instead).
      '';
    };

    stayUp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        For a primary with its own battery (vm01, a laptop). On low battery,
        upsmon raises FSD as usual and every secondary shuts down, but this
        host doesn't. upsmon's SHUTDOWNCMD starts ups-endgame.service instead,
        which waits for waitForOffline to go quiet, has the UPS cut its
        outlets and restore them when mains returns (shutdown.return), then
        restarts NUT once the UPS is back online. This host never powers
        itself off: in a long outage it runs until its battery is flat, so it
        boots when AC returns (a clean poweroff would leave it off).
      '';
    };

    waitForOffline = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "192.168.10.20" ];
      description = ''
        With stayUp: addresses that must stop answering ping (20 s in a row)
        before the UPS cuts power, plus a 60 s margin for their final
        power-off. Capped at endgameMaxWait so a hung host can't hold power on
        until the battery dies.
      '';
    };

    endgameMaxWait = lib.mkOption {
      type = lib.types.int;
      default = 300;
      description = "With stayUp: longest wait (seconds) for waitForOffline before cutting power anyway.";
    };

    wakeAfter = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "80:ee:73:e4:60:93" ];
      description = ''
        With stayUp: MAC addresses to send Wake-on-LAN magic packets to once
        the UPS has been back on mains for 2 minutes (the end of
        ups-endgame). A fallback for when the outlet cycle didn't happen, so
        the hosts that shut down cleanly never saw AC drop and stay off.
        Hosts already running ignore the packet.
      '';
    };

    wakeBroadcast = lib.mkOption {
      type = lib.types.str;
      default = "192.168.10.255";
      description = "Broadcast address the magic packets go to (the closet LAN).";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets."nut/secondary_password" = { mode = "0400"; };

    power.ups = {
      enable = true;
      mode = "netserver";

      ups.${cfg.upsName} = {
        driver = "usbhid-ups";
        port = "auto";
        description = "CyberPower CP1500PFCLCD (server closet)";
        directives = [
          "vendorid = 0764"
          "productid = 0601"
          # 2026-11-30 on nas01: a USB I/O error during nixos-rebuild left the
          # driver "Reconnecting" with stale data until restarted by hand; the
          # driver's own hint for that is pollonly (common on CyberPower).
          "pollonly"
        ];
      };

      upsd.listen = [
        { address = "0.0.0.0"; port = 3493; }
      ];

      users = {
        upsmon = {
          passwordFile = "${pwDir}/upsmon";
          upsmon = "primary";
        };
        # Shared by every upsmon secondary (nut-client.nix hosts and
        # sands-bak01); password in sops so clients can have it too.
        secondary = {
          passwordFile = config.sops.secrets."nut/secondary_password".path;
          upsmon = "secondary";
        };
        # Read-only account for HA's NUT integration (no actions/instcmds).
        homeassistant = {
          passwordFile = "${pwDir}/homeassistant";
        };
      };

      upsmon.monitor.${cfg.upsName} = {
        system = "${cfg.upsName}@localhost";
        user = "upsmon";
        passwordFile = "${pwDir}/upsmon";
        type = "primary";
      };

      upsmon.settings = {
        # Default 15 s. When the driver goes stale on battery, upsmon counts the
        # UPS as dead after DEADTIME and forces a shutdown (2026-12-03: at 39%).
        # The watchdog below restarts the driver within ~30 s, so give it time.
        DEADTIME = 90;
        POWERDOWNFLAG = lib.mkIf (cfg.stayUp || !cfg.killPower) (lib.mkForce null);
        SHUTDOWNCMD = lib.mkIf cfg.stayUp
          (lib.mkForce "${pkgs.systemd}/bin/systemctl start --no-block ups-endgame.service");
      };
    };

    # stayUp: the primary's "shutdown". Runs as its own unit (not a child of
    # upsmon) so it can restart upsmon at the end.
    systemd.services.ups-endgame = lib.mkIf cfg.stayUp {
      description = "UPS low battery: wait for the other hosts, cut UPS power, recover NUT after";
      path = [ config.power.ups.package pkgs.iputils pkgs.util-linux pkgs.coreutils pkgs.systemd pkgs.gnugrep pkgs.wakeonlan ];
      # upsdrvctl looks for ups.conf in the package's etc/ without these (the
      # power.ups units set them). Missing on 2026-12-03 test 2: "Can't open
      # .../nut-2.8.4/etc/ups.conf", so the outlets were never cut and the UPS
      # ran flat.
      environment = {
        NUT_CONFPATH = "/etc/nut";
        NUT_STATEPATH = "/var/lib/nut";
      };
      # Runs for the whole outage (waits for mains), so no start timeout.
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
      };
      script = ''
        log() { logger -t ups-endgame -p daemon.warning "$*"; echo "$*"; }
        ups=${cfg.upsName}@localhost
        start=$(date +%s)
        log "FSD on ${cfg.upsName}: waiting for ${lib.concatStringsSep " " cfg.waitForOffline} to power off"
        for h in ${lib.escapeShellArgs cfg.waitForOffline}; do
          quiet=0
          while [ "$quiet" -lt 20 ]; do
            if [ $(( $(date +%s) - start )) -ge ${toString cfg.endgameMaxWait} ]; then
              log "$h still answering after ${toString cfg.endgameMaxWait} s, cutting power anyway"
              break 2
            fi
            if ping -c1 -W1 "$h" >/dev/null 2>&1; then quiet=0; sleep 1; else quiet=$((quiet + 2)); sleep 1; fi
          done
          log "$h stopped answering"
        done
        [ ${toString (builtins.length cfg.waitForOffline)} -gt 0 ] && sleep 60
        log "telling the UPS to cut its outlets (off after ups.delay.shutdown, back on after mains returns)"
        # Test 3 (2026-12-04) showed the outlet cycle can't be read over USB:
        # while the outlets were off the UPS reported OB even with mains back,
        # then its USB device vanished ("No matching HID UPS found") until the
        # outlets returned. The old tail restarted upsmon in that window; its
        # first reading was OB, the link then went stale, and 90 s later
        # (DEADTIME) it set FSD again and re-ran this script.
        #
        # So: stop upsmon here, before anything else, so nothing can set FSD
        # again during the cycle. Once the outlets are off (all the
        # secondaries are down by then), restart upsd and the driver to clear
        # FSD before any of them boot. Start upsmon again only when the UPS
        # has read OL, with fresh data, for 2 minutes in a row.
        systemctl stop upsmon.service
        # upsdrvctl shutdown replaces the running driver; start it again after.
        upsdrvctl -u root shutdown ${cfg.upsName} || log "upsdrvctl shutdown failed"
        # Outlets go off ups.delay.shutdown (60 s) after the command.
        sleep 75
        systemctl restart upsdrv.service upsd.service || true
        log "outlets should be off; FSD cleared (upsd restarted), upsmon stopped until the UPS is steady on mains"
        steady=0
        while [ "$steady" -lt 120 ]; do
          sleep 10
          if upsc "$ups" ups.status 2>/dev/null | grep -qw OL; then
            steady=$((steady + 10))
          else
            steady=0
          fi
        done
        systemctl start upsmon.service
        log "UPS on mains for 2 min; upsmon started, status: $(upsc "$ups" ups.status 2>&1)"
        # Wake-on-LAN fallback (needs WoL enabled in each host's BIOS). Three
        # rounds, a minute apart, in case a host is mid-POST or its NIC was
        # still coming up.
        ${lib.optionalString (cfg.wakeAfter != [ ]) ''
          for round in 1 2 3; do
            for mac in ${lib.escapeShellArgs cfg.wakeAfter}; do
              # Every variant, every round: in the 2026-12-04 sands-bak01 test a
              # single subnet-broadcast packet to port 9 didn't wake it, and a
              # batch of subnet + 255.255.255.255 on ports 9 and 7 did.
              for dst in ${cfg.wakeBroadcast} 255.255.255.255; do
                for port in 9 7; do
                  if ! wakeonlan -i "$dst" -p "$port" "$mac" >/dev/null 2>&1; then
                    log "wakeonlan $mac to $dst:$port failed"
                  fi
                done
              done
            done
            if [ "$round" -lt 3 ]; then sleep 60; fi
          done
          log "sent Wake-on-LAN to ${lib.concatStringsSep " " cfg.wakeAfter}"
        ''}
      '';
    };

    systemd.services.nut-passwords = {
      description = "Generate NUT user passwords on first boot";
      wantedBy = [ "multi-user.target" ];
      before = [ "upsd.service" "upsmon.service" ];
      requiredBy = [ "upsd.service" "upsmon.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 0750 -g wheel ${pwDir}
        for u in upsmon homeassistant; do
          f=${pwDir}/$u
          if [ ! -s "$f" ]; then
            ${pkgs.openssl}/bin/openssl rand -hex 16 > "$f"
          fi
        done
        chmod 0600 ${pwDir}/upsmon
        # Read-only account: wheel can read it to paste into HA without sudo.
        chgrp wheel ${pwDir}/homeassistant
        chmod 0640 ${pwDir}/homeassistant
      '';
    };

    # The CyberPower driver doesn't recover from a USB I/O error on its own:
    # twice on 2026-11-30 (14:55 during a rebuild, 15:19 around a closet power
    # event) it logged nut_libusb_get_report: Input/Output Error and stayed
    # stale until upsdrv was restarted by hand, pollonly or not. While stale,
    # nothing gets a low-battery shutdown. Check every 15 s; if the data is
    # still stale 15 s later (so a normal driver start isn't caught), restart
    # the driver, well inside upsmon's DEADTIME (90 s). Was every minute and
    # 30 s until 2026-12-03, which lost to the default 15 s DEADTIME. The log
    # line goes to syslog (log01/Wazuh) as nut-watchdog.
    # A driver stuck after the I/O error ignores SIGTERM, so a restart waited out
    # the default 90 s stop timeout before SIGKILL (2026-12-03 test 2: stale
    # 12:31:36, restart 12:32:15, killed 12:33:45, back 12:33:46, but upsmon's
    # DEADTIME had run out at 12:33:25). The fresh driver then worked, so the
    # restart is the right fix; it just has to be quick.
    systemd.services.upsdrv.serviceConfig.TimeoutStopSec = lib.mkForce "5s";

    systemd.services.nut-driver-watchdog = {
      description = "Restart the UPS driver when its data goes stale";
      after = [ "upsd.service" "upsdrv.service" ];
      path = [ config.power.ups.package pkgs.util-linux pkgs.coreutils pkgs.systemd ];
      serviceConfig.Type = "oneshot";
      script = ''
        stale() { upsc ${cfg.upsName}@localhost ups.status 2>&1 | grep -qE "Data stale|Driver not connected"; }
        stale || exit 0
        sleep 15
        stale || exit 0
        logger -t nut-watchdog -p daemon.warning "UPS ${cfg.upsName} data stale for 15s+, restarting upsdrv"
        systemctl restart upsdrv.service
        sleep 10
        logger -t nut-watchdog "after restart: $(upsc ${cfg.upsName}@localhost ups.status 2>&1)"
      '';
    };
    systemd.timers.nut-driver-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitActiveSec = "15s";
        AccuracySec = "1s";
      };
    };

    networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ 3493 ];
  };
}
