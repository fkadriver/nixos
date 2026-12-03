# NUT client (upsmon secondary) for hosts powered by the closet UPS. The UPS's
# USB cable and the NUT server live on vm01 (nut-server.nix, the upsmon
# primary, stayUp; moved back from nas01 2026-12-03). When the UPS reaches low
# battery, vm01 raises FSD and each secondary (nas01, log01, sands-bak01)
# shuts itself down. OPNsense is deliberately not a client (2026-12-03): it
# rides the outage out on ZFS so the network is there when power returns. vm01 stays up on its own battery, waits for
# nas01 to go quiet, then has the UPS cut its outlets and restore them when
# mains returns, so everything boots again.
#
# Connects to vm01's Tailscale IP, not a hostname, so a MagicDNS hiccup
# during an outage can't stop the shutdown signal (same reasoning as
# sands-bak01's NFS mounts). Tailscale peers on the closet LAN talk directly,
# so this keeps working while the internet is down. upsd only listens on
# tailscale0 (see nut-server.nix).
#
# The shared secondary password is in sops (`nut/secondary_password`); the
# server's `secondary` user reads the same secret. sands-bak01 (Ubuntu) gets it
# from hosts/sands-bak01/setup.sh instead. OPNsense used its os-nut plugin
# (netclient mode) from 2026-11-30 until it was disabled 2026-12-03.
{ inputs, ... }@flakeContext:
{ config, lib, ... }:

let
  cfg = config.services.nutClient;
in
{
  options.services.nutClient = {
    enable = lib.mkEnableOption "NUT client (upsmon secondary) for the closet UPS";

    server = lib.mkOption {
      type = lib.types.str;
      default = "100.84.68.105"; # vm01 (Tailscale)
      description = "Address of the NUT server (upsd).";
    };

    upsName = lib.mkOption {
      type = lib.types.str;
      default = "closet";
      description = "NUT name of the UPS on the server.";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets."nut/secondary_password" = { mode = "0400"; };

    power.ups = {
      enable = true;
      mode = "netclient";

      upsmon.monitor.${cfg.upsName} = {
        system = "${cfg.upsName}@${cfg.server}";
        user = "secondary";
        passwordFile = config.sops.secrets."nut/secondary_password".path;
        type = "secondary";
      };

      upsmon.settings = {
        # Only the primary (vm01) may tell the UPS to cut power.
        POWERDOWNFLAG = lib.mkForce null;
        # Default 15 s. On battery, losing the server (or its driver going
        # stale) for DEADTIME counts as critical and shuts this host down. The
        # server's watchdog recovers a stale driver in ~30 s.
        DEADTIME = 90;
      };
    };
  };
}
