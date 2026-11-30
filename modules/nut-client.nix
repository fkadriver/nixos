# NUT client (upsmon secondary) for hosts powered by the closet UPS. The UPS's
# USB cable and the NUT server live on nas01 (nut-server.nix, the upsmon
# primary). When the UPS reaches low battery, nas01 raises FSD; each secondary
# shuts itself down and logs out, nas01 waits for them (HOSTSYNC), then shuts
# down last and, with killPower on, tells the UPS to cut its outlets so
# everything boots again when mains returns.
#
# Connects to nas01's Tailscale IP, not a hostname, so a MagicDNS hiccup
# during an outage can't stop the shutdown signal (same reasoning as
# sands-bak01's NFS mounts). Tailscale peers on the closet LAN talk directly,
# so this keeps working while the internet is down. upsd only listens on
# tailscale0 (see nut-server.nix).
#
# The shared secondary password is in sops (`nut/secondary_password`); the
# server's `secondary` user reads the same secret. sands-bak01 (Ubuntu) gets it
# from hosts/sands-bak01/setup.sh instead, and OPNsense from its os-nut plugin
# (netclient mode, set 2026-11-30).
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
      default = "100.73.114.76"; # nas01 (Tailscale)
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

      # Only the primary (nas01) may tell the UPS to cut power.
      upsmon.settings.POWERDOWNFLAG = lib.mkForce null;
    };
  };
}
