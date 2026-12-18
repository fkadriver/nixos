{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

# Mirrors each Pi-hole's own domain entries (the ones added, removed or toggled
# in the web UI or the Pi-hole Remote phone app) to github.com/fkadriver/pihole-lists
# under <hostname>/, and keeps the Pi-holes in sync with each other.
#
# Pi-hole v6 has no change hook, so a path unit watches gravity.db (every
# domainlist change writes it) and a timer catches anything missed. The job
# waits 30 s so a burst of edits makes one commit, exports, and pushes only
# if something changed. It also watches the *other* hosts' exports: if one
# changed since the last run, it runs `pihole -g` so the new entries load
# within ~15 min instead of at the weekly gravity update.
#
# Each host subscribes only to the other hosts' allow/block exports, never
# its own: if it subscribed to its own, deleting a domain on the phone would
# leave it blocked through the list copy until the next gravity update.
# Regex entries are exported for the record only; Pi-hole lists can't hold
# regexes.
#
# Deploy key: sops pihole/lists_deploy_key, a read-write deploy key on the
# pihole-lists repo only (GitHub deploy key "pihole01+vm02 lists sync").
# Imported by pihole.nix, so every Pi-hole host gets it.

let
  repoUrl = "git@github.com:fkadriver/pihole-lists.git";
  rawBase = "https://raw.githubusercontent.com/fkadriver/pihole-lists/main";
  # Every host running this module. Add a new Pi-hole here and seed its
  # <host>/*.txt files in the repo, or the others' gravity runs get a 404.
  hosts = [ "pihole01" "vm02" ];
  self = config.networking.hostName;
  others = lib.filter (h: h != self) hosts;

  # domainlist.type: 0 exact allow, 1 exact deny, 2 regex allow, 3 regex deny
  files = { allow = 0; block = 1; allow-regex = 2; block-regex = 3; };

  script = pkgs.writeShellScript "pihole-lists-sync" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.git pkgs.openssh pkgs.coreutils pkgs.pihole-ftl ]}
    export HOME="$STATE_DIRECTORY"
    export GIT_SSH_COMMAND="ssh -i ${config.sops.secrets."pihole/lists_deploy_key".path} -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts"
    git() { command git -c user.name="${self} pihole-lists-sync" -c user.email="pihole-lists-sync@${self}" "$@"; }

    repo="$STATE_DIRECTORY/repo"
    [ -d "$repo/.git" ] || git clone -q ${repoUrl} "$repo"
    cd "$repo"

    export_lists() {
      mkdir -p ${self}
      ${lib.concatStrings (lib.mapAttrsToList (name: type: ''
        { echo "# Exported from ${self} by pihole-lists-sync. Do not edit: overwritten on the next change."
          pihole-FTL sqlite3 -readonly /var/lib/pihole/gravity.db \
            "SELECT domain FROM domainlist WHERE type = ${toString type} AND enabled = 1 ORDER BY domain;"
        } > ${self}/${name}.txt
      '') files)}
    }

    # Reset to origin each attempt, so a push race with another host just
    # re-applies this host's export on top of theirs (they never touch the
    # same directory).
    for attempt in 1 2 3; do
      git fetch -q origin main
      git reset -q --hard origin/main
      export_lists
      git add ${self}
      if git diff --cached --quiet; then
        break
      fi
      git commit -q -m "${self}: domain list change"
      if git push -q origin HEAD:main; then
        echo "Pushed ${self} export"
        break
      fi
      [ "$attempt" = 3 ] && { echo "Push failed 3 times" >&2; exit 1; }
      sleep 5
    done

    # Reload gravity if another host's export changed since the last run.
    # The marker is written first: pihole -g rewrites gravity.db, which
    # re-triggers this unit, and that run must find nothing to do.
    others_rev=$(git log -1 --format=%H origin/main -- ${lib.concatStringsSep " " others})
    if [ "$others_rev" != "$(cat "$STATE_DIRECTORY/others-rev" 2>/dev/null || true)" ]; then
      echo "$others_rev" > "$STATE_DIRECTORY/others-rev"
      echo "Other hosts' exports changed; updating gravity"
      ${pkgs.pihole}/bin/pihole -g
    fi
  '';
in
{
  config = {
    sops.secrets."pihole/lists_deploy_key" = {
      owner = "pihole";
      mode = "0400";
    };

    services.pihole-ftl.lists = lib.concatMap (h: [
      {
        url = "${rawBase}/${h}/block.txt";
        type = "block";
        enabled = true;
        description = "${h} exact deny entries (pihole-lists-sync)";
      }
      {
        url = "${rawBase}/${h}/allow.txt";
        type = "allow";
        enabled = true;
        description = "${h} exact allow entries (pihole-lists-sync)";
      }
    ]) others;

    systemd.services.pihole-lists-sync = {
      description = "Export Pi-hole domain entries to github.com/fkadriver/pihole-lists";
      after = [ "network-online.target" "pihole-ftl.service" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = "pihole";
        Group = "pihole";
        StateDirectory = "pihole-lists-sync";
        ExecStartPre = "${pkgs.coreutils}/bin/sleep 30";
        ExecStart = script;
      };
    };

    systemd.paths.pihole-lists-sync = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathModified = "/var/lib/pihole/gravity.db";
    };

    systemd.timers.pihole-lists-sync = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "15min";
      };
    };
  };
}
