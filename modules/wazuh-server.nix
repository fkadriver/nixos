{ inputs, ... }@flakeContext:
{ config, lib, pkgs, tsDockerSidecarStart, ... }:

# Wazuh manager + indexer + dashboard (single-node Docker Compose stack from
# the wazuh-tailscale repo, cloned at ~/git/wazuh-tailscale). Its Tailscale
# sidecar is the tailnet node "wazuh", so agents enrol with
# wazuh.warthog-royal.ts.net wherever the stack runs. Ran on log01 until
# 2026-12, then moved to vm01 (log01 became vm02). To move it again, use
# scripts/migrate-wazuh.sh, which carries the repo's untracked state (indexer
# certs, sidecar state) and the docker volumes (agent keys, indexer data).
#
# Needs tsauth.nix (tsDockerSidecarStart) and bitwarden-scott.nix (the agent
# enrollment password the stack also uses as its authd.pass).

let
  cfg = config.services.wazuhServer;
  repo = "/home/scott/git/wazuh-tailscale";
in
{
  options.services.wazuhServer.enable =
    lib.mkEnableOption "the Wazuh server Docker Compose stack (wazuh-tailscale repo)";

  config = lib.mkIf cfg.enable {
    # Secrets fetched from Bitwarden at boot
    services.bitwarden.secrets.wazuh_username = {
      name = "wazuh_username";
      itemId = "c6077703-deef-4684-bb9d-b48601451e64";
      field = "username";
      mode = "0400";
    };
    services.bitwarden.secrets.wazuh_password = {
      name = "wazuh_password";
      itemId = "c6077703-deef-4684-bb9d-b48601451e64";
      field = "password";
      mode = "0400";
    };
    # Fine-grained PAT, Actions:read only, scoped to exactly the repos
    # wazuh-github-ci-status polls (tailnet, Fortydeux-NixOS-System-Flake,
    # photoAlbumOrganizer, SANS) — see wazuh-tailscale README.
    services.bitwarden.secrets.github_actions_token = {
      name = "github_actions_token";
      itemId = "fb798cd1-0355-438a-bb07-b496015dddae";
      field = "password";
      mode = "0400";
    };

    systemd.services.wazuh-docker = {
      description = "Wazuh Docker Compose Stack";
      wantedBy = [ "multi-user.target" ];
      after = [ "bitwarden-secrets-sync.service" "docker.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      requires = [ "bitwarden-secrets-sync.service" "docker.service" ];
      # Skip (not fail) until the repo is in place. On a host that is about
      # to receive the stack, starting it before scripts/migrate-wazuh.sh has
      # copied the sidecar state would join a second "wazuh" node and create
      # empty volumes.
      unitConfig.ConditionPathExists = "${repo}/tailscale-wazuh/state";

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        WorkingDirectory = repo;
        ExecStartPre =
          let python = pkgs.python3.withPackages (ps: [ ps.bcrypt ]);
          in pkgs.writeShellScript "wazuh-write-secrets" ''
            set -euo pipefail
            REPO=${repo}

            # authd.pass — agent enrollment password
            rm -rf "$REPO/config/wazuh_cluster/authd.pass"
            cp /run/bitwarden-secrets/wazuh_agent_enrollment_password \
              "$REPO/config/wazuh_cluster/authd.pass"
            chmod 600 "$REPO/config/wazuh_cluster/authd.pass"

            # internal_users.yml — base users + Bitwarden admin user
            WAZUH_USERNAME=$(cat /run/bitwarden-secrets/wazuh_username)
            WAZUH_HASH=$(cat /run/bitwarden-secrets/wazuh_password \
              | ${python}/bin/python3 -c "
            import bcrypt, sys
            pw = sys.stdin.buffer.read().rstrip(b'\n')
            print(bcrypt.hashpw(pw, bcrypt.gensalt(12)).decode())
            ")
            cp "$REPO/config/wazuh_indexer/internal_users.yml.base" \
               "$REPO/config/wazuh_indexer/internal_users.yml"
            printf '\n%s:\n  hash: "%s"\n  reserved: false\n  backend_roles:\n  - "admin"\n  description: "Bitwarden managed admin"\n' \
              "$WAZUH_USERNAME" "$WAZUH_HASH" \
              >> "$REPO/config/wazuh_indexer/internal_users.yml"
            chmod 600 "$REPO/config/wazuh_indexer/internal_users.yml"
          '';
        ExecStart = tsDockerSidecarStart;
        ExecStop = "${pkgs.docker}/bin/docker compose down";
      };
    };

    # Stamps data.client_hostname onto recent Pi-hole DNS query events from
    # OPNsense DHCP lease data already indexed in wazuh-alerts-* — there's
    # no ingest-pipeline enrich processor on this wazuh-indexer build, so
    # this does the join after the fact via _update_by_query instead of at
    # index time. See wazuh-tailscale README's "DNS hostname enrichment"
    # section. Runs straight from the repo checkout (only needs docker on
    # PATH), unlike the two scripts deployed via tmpfiles below.
    systemd.timers.wazuh-dns-enrich = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitActiveSec = "5m";
      };
    };
    systemd.services.wazuh-dns-enrich = {
      description = "Enrich Pi-hole DNS events with DHCP client hostnames";
      after = [ "wazuh-docker.service" ];
      unitConfig.ConditionPathExists = "${repo}/config/wazuh_dashboard/enrich-dns-hostnames.sh";
      path = [ pkgs.docker pkgs.jq pkgs.bash ];
      serviceConfig = {
        Type = "oneshot";
        WorkingDirectory = repo;
        ExecStart = "${pkgs.bash}/bin/bash ${repo}/config/wazuh_dashboard/enrich-dns-hostnames.sh";
      };
    };

    # Wazuh on-disk log retention. The manager writes one archives/alerts
    # file per day under /var/ossec/logs/{archives,alerts}/YYYY/Mon/ and
    # gzips it at midnight, but never deletes anything. By 2026-11-16 it
    # held 24 GB back to July on log01's 108 GB root disk. The searchable
    # copy lives in the indexer and the long-term raw copy on nas01, so
    # 60 days on disk is plenty. Only rotated *.gz (and their *.sum)
    # files are touched, never the live day's .json/.log. Runs inside the
    # manager container so ownership and paths match Wazuh's own view. If
    # the stack is down the unit just fails, and the next day catches up.
    systemd.timers.wazuh-log-retention = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 03:30:00";
        Persistent = true;
        RandomizedDelaySec = "10m";
      };
    };
    systemd.services.wazuh-log-retention = {
      description = "Delete Wazuh archives/alerts older than 60 days";
      after = [ "wazuh-docker.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.docker}/bin/docker exec wazuh-tailscale-wazuh.manager-1 "
          + "find /var/ossec/logs/archives /var/ossec/logs/alerts -mindepth 3 -type f "
          + "( -name '*.gz' -o -name '*.sum' ) -mtime +60 -print -delete";
      };
    };

    # wazuh-github-ci-status / wazuh-tailscale-health: deployed via "L+"
    # symlink (same mechanism borg-backup.nix uses for wazuh-borg-status).
    # Flakes evaluate purely, so these read the copies next to this module
    # rather than the wazuh-tailscale repo directly — that repo keeps the
    # documented canonical copy; these are synced duplicates.
    systemd.tmpfiles.rules = [
      "d /usr/local/bin  0755 root root -"
      "L+ /usr/local/bin/wazuh-github-ci-status - - - - ${pkgs.writeShellScript "wazuh-github-ci-status" (builtins.readFile ./wazuh-server-github-ci-status.sh)}"
      "L+ /usr/local/bin/wazuh-tailscale-health - - - - ${pkgs.writeShellScript "wazuh-tailscale-health" (builtins.readFile ./wazuh-server-tailscale-health.sh)}"
    ];
  };
}
