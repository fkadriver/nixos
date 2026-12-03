# Nightly OPNsense config backup (2026-12-03). Pulls /conf/config.xml from the
# router over Tailscale SSH and keeps a dated copy whenever it changed.
#
# Why: OPNsense is deliberately not a NUT client (it rides UPS outages out on
# ZFS so the network is there when power returns; jen-acres-network-docs
# 12_UPS_POWER.md). Its own /conf/backup history lives on the same disk, so
# this is the off-box copy. Full, unredacted config (TLS key, password hashes
# included), so it's actually restorable: System > Configuration > Backups >
# Restore. That's why it lives here, root-only, rather than in git, where the
# network repo's pre-commit hook has to strip secrets (manual snapshots still
# go there). Off-site: IDrive360 on sands-bak01 backs up nas01's /pool.
#
# Auth: nas01's Tailscale identity (tag:device -> tag:device SSH is allowed in
# the tailnet policy) logs in as scott, who has NOPASSWD sudo on OPNsense.
# Failures go to syslog (log01/Wazuh) as opnsense-backup and leave the unit
# failed.
{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

let
  cfg = config.services.opnsenseBackup;
in
{
  options.services.opnsenseBackup = {
    enable = lib.mkEnableOption "nightly OPNsense config backup over Tailscale SSH";
    host = lib.mkOption {
      type = lib.types.str;
      default = "opnsense";
      description = "Tailscale name of the router.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "scott";
      description = "Login on the router; needs NOPASSWD sudo to read /conf/config.xml.";
    };
    dir = lib.mkOption {
      type = lib.types.str;
      default = "/pool/opnsense-backups";
      description = "Where the dated copies go (created root-only).";
    };
    keep = lib.mkOption {
      type = lib.types.int;
      default = 90;
      description = "Number of changed versions to keep (each is ~150 KB).";
    };
    onCalendar = lib.mkOption {
      type = lib.types.str;
      # Before IDrive's nightly 01:00 run on sands-bak01, so a change goes
      # off-site the same night.
      default = "*-*-* 00:30:00";
      description = "systemd OnCalendar for the backup.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.opnsense-backup = {
      description = "Back up the OPNsense config to ${cfg.dir}";
      after = [ "network-online.target" "tailscaled.service" ];
      wants = [ "network-online.target" ];
      # tailscale ssh execs the system ssh client.
      path = [ config.services.tailscale.package pkgs.openssh pkgs.coreutils pkgs.gnugrep pkgs.util-linux pkgs.diffutils pkgs.findutils ];
      serviceConfig = {
        Type = "oneshot";
        UMask = "0077";
        # tailscale ssh keeps its known_hosts under $HOME/.config/tailscale.
        StateDirectory = "opnsense-backup";
        Environment = [ "HOME=/var/lib/opnsense-backup" ];
        TimeoutStartSec = "5min";
      };
      script = ''
        set -euo pipefail
        log() { logger -t opnsense-backup -p "daemon.$1" "$2"; echo "$2"; }
        install -d -m 0700 ${cfg.dir}
        tmp=$(mktemp ${cfg.dir}/.incoming.XXXXXX)
        trap 'rm -f "$tmp"' EXIT

        if ! timeout 120 tailscale ssh ${cfg.user}@${cfg.host} \
             "sudo -n cat /conf/config.xml" > "$tmp"; then
          log err "FAILED: could not fetch /conf/config.xml from ${cfg.host}"
          exit 1
        fi
        # A truncated or empty read must never replace a good copy.
        if ! head -c 100 "$tmp" | grep -q '<?xml' || ! tail -c 100 "$tmp" | grep -q '</opnsense>'; then
          log err "FAILED: ${cfg.host} config looks incomplete ($(stat -c %s "$tmp") bytes)"
          exit 1
        fi

        latest=$(ls -1 ${cfg.dir}/config-*.xml 2>/dev/null | sort | tail -n 1 || true)
        if [ -n "$latest" ] && cmp -s "$tmp" "$latest"; then
          log info "unchanged since $(basename "$latest")"
          exit 0
        fi
        out=${cfg.dir}/config-$(date +%Y%m%d-%H%M%S).xml
        mv "$tmp" "$out"
        trap - EXIT
        log info "saved $(basename "$out") ($(stat -c %s "$out") bytes)"

        # Keep the newest ${toString cfg.keep} versions.
        ls -1 ${cfg.dir}/config-*.xml | sort | head -n -${toString cfg.keep} | xargs -r rm -f
      '';
    };

    systemd.timers.opnsense-backup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        RandomizedDelaySec = "5min";
      };
    };
  };
}
