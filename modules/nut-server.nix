# NUT (Network UPS Tools) server for the closet UPS (CyberPower CP1500PFCLCD,
# USB 0764:0601, usbhid-ups driver). The host with the UPS's USB cable runs
# the driver + upsd and is the upsmon primary. Other hosts (nut-client.nix,
# upsmon secondary) and Home Assistant read it over Tailscale on port 3493.
#
# Lives on nas01 (cable moved from vm01 on 2026-11-30, per
# jen-acres-network-docs 12_UPS_POWER.md), so nas01's own shutdown never
# depends on the network.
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
        last host to go down (nas01), once every other host is a NUT client.
      '';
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

      upsmon.settings.POWERDOWNFLAG = lib.mkIf (!cfg.killPower) (lib.mkForce null);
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
    # nothing gets a low-battery shutdown. Check every minute; if the data is
    # still stale 30 s later (so a normal driver start isn't caught), restart
    # the driver. The log line goes to syslog (log01/Wazuh) as nut-watchdog.
    systemd.services.nut-driver-watchdog = {
      description = "Restart the UPS driver when its data goes stale";
      after = [ "upsd.service" "upsdrv.service" ];
      path = [ config.power.ups.package pkgs.util-linux pkgs.coreutils pkgs.systemd ];
      serviceConfig.Type = "oneshot";
      script = ''
        stale() { upsc ${cfg.upsName}@localhost ups.status 2>&1 | grep -qE "Data stale|Driver not connected"; }
        stale || exit 0
        sleep 30
        stale || exit 0
        logger -t nut-watchdog -p daemon.warning "UPS ${cfg.upsName} data stale for 30s+, restarting upsdrv"
        systemctl restart upsdrv.service
        sleep 10
        logger -t nut-watchdog "after restart: $(upsc ${cfg.upsName}@localhost ups.status 2>&1)"
      '';
    };
    systemd.timers.nut-driver-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitActiveSec = "1min";
      };
    };

    networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ 3493 ];
  };
}
