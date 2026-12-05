# Closet status display (2026-12-04): vm01's built-in laptop panel shows the
# Home Assistant "Closet" dashboard full screen, auto-logged-in on tty1.
#
# A dedicated, password-less `kiosk` user runs cage (a Wayland kiosk
# compositor) with Chromium in --kiosk mode. HA lets it in without a login
# screen through a trusted_networks auth provider limited to vm01's LAN IP
# (192.168.10.21) and one non-admin HA user, "Closet display"
# (homeassist repo: config/configuration.yaml, docs/HOME_ASSISTANT.md). The
# browser reaches HA directly on the LAN (homeassistant.internal ->
# 192.168.21.21, routed by OPNsense), not over Tailscale, so HA sees vm01's
# own LAN address.
#
# The launcher waits for HA to answer before starting Chromium (a page that
# fails at boot never retries), and restarts Chromium if it exits.
{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

let
  cfg = config.services.closetDisplay;

  launcher = pkgs.writeShellScript "closet-display" ''
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.coreutils pkgs.chromium ]}
    # Exit when cage stops: on SIGTERM it closes the Wayland display, Chromium
    # exits, and a plain loop would relaunch it forever, so cage never exits
    # and every restart (e.g. a switch) hangs until systemd's stop timeout.
    trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM HUP INT
    alive() { [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; }
    while alive; do
      until curl -fsS -m 5 -o /dev/null ${lib.escapeShellArg cfg.url}; do
        alive || exit 0
        sleep 5 & wait $!
      done
      chromium \
        --kiosk \
        --ozone-platform=wayland \
        --user-data-dir="$HOME/chromium" \
        --no-first-run \
        --noerrdialogs \
        --disable-infobars \
        --disable-session-crashed-bubble \
        --disable-features=Translate,MediaRouter \
        --password-store=basic \
        --check-for-update-interval=31536000 \
        ${lib.escapeShellArg cfg.url} &
      wait $! || true
      sleep 5 & wait $!
    done
  '';
in
{
  options.services.closetDisplay = {
    enable = lib.mkEnableOption "Home Assistant dashboard kiosk on tty1";
    url = lib.mkOption {
      type = lib.types.str;
      default = "http://homeassistant.internal/dashboard-closet/0";
      description = "Page the kiosk shows.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "kiosk";
      description = "Dedicated, password-less user that runs the kiosk.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${cfg.user} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      home = "/var/lib/${cfg.user}";
      createHome = true;
      extraGroups = [ "video" "render" "input" ];
      # No password, no shell login: cage-tty1 starts its session via PAM.
      shell = pkgs.shadow + "/bin/nologin";
    };

    services.cage = {
      enable = true;
      user = cfg.user;
      program = launcher;
      extraArguments = [ "-d" ]; # no client-side decorations
    };
    # cage only starts on graphical.target; vm01 is headless otherwise.
    systemd.defaultUnit = "graphical.target";
    systemd.services."cage-tty1".serviceConfig.Restart = lib.mkForce "always";
    systemd.services."cage-tty1".serviceConfig.RestartSec = lib.mkForce "10";
    # Safety net: never hold up a switch for the default 90 s.
    systemd.services."cage-tty1".serviceConfig.TimeoutStopSec = 15;

    fonts.packages = [ pkgs.noto-fonts pkgs.noto-fonts-color-emoji ];
  };
}
