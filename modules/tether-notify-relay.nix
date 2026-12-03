{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

# Repeats Tether's iPhone notification popups from the daily driver whose
# Bluetooth can mirror them (latitude: BR/EDR + LE bond) on daily drivers
# whose adapter can't (airbook: built-in BT 4.0 bonds BR/EDR only, so ANCS
# never comes up there). Imported by daily-driver.nix, which installs the
# receiving `tether-notify-relay show` command everywhere; the watching
# service runs only where `targets` is set.
#
# The relay watches the session bus for Notify calls made by tetherd and
# forwards each phone popup over Tailscale SSH, so Tether's per-app mutes,
# Messages handling and backlog suppression apply unchanged. Copies on the
# targets are display only. Logic and details: tether-notify-relay.py.

let
  cfg = config.services.tetherNotifyRelay;
  relayCmd = pkgs.writeShellApplication {
    name = "tether-notify-relay";
    runtimeInputs = [ pkgs.python3 pkgs.systemd pkgs.tailscale ];
    text = ''exec python3 ${./tether-notify-relay.py} "$@"'';
  };
in
{
  options.services.tetherNotifyRelay = {
    targets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "airbook" ];
      description = ''
        Tailscale hostnames to repeat this host's Tether iPhone popups on.
        Empty (the default) means this host only receives relayed popups.
      '';
    };
    relayMessages = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Also relay Messages popups. Off because each daily driver gets
        texts over its own Bluetooth MAP link, which works on BR/EDR.
      '';
    };
  };

  config = {
    environment.systemPackages = [ relayCmd ];

    systemd.user.services.tether-notify-relay = lib.mkIf (cfg.targets != [ ]) {
      description = "Relay Tether iPhone popups to ${lib.concatStringsSep ", " cfg.targets}";
      wantedBy = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      environment.RELAY_MESSAGES = if cfg.relayMessages then "1" else "0";
      serviceConfig = {
        ExecStart = "${relayCmd}/bin/tether-notify-relay relay ${lib.escapeShellArgs cfg.targets}";
        Restart = "always";
        RestartSec = 10;
      };
    };
  };
}
