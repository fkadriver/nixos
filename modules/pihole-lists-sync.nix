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
# Pushes use Scott's own GitHub key (~scott/.ssh/id_ed25519_github, from
# Bitwarden; user-scott.nix points github.com at it). Scott wants his key to
# be the only thing that can write to the repo, so there is deliberately no
# deploy key (one was added and deleted on 2026-12-18). The job runs as root
# to read gravity.db, does the git work as scott and `pihole -g` as pihole.
# Imported by pihole.nix, so every Pi-hole host gets it.

let
  repoUrl = "git@github.com:fkadriver/pihole-lists.git";
  rawBase = "https://raw.githubusercontent.com/fkadriver/pihole-lists/main";
  # Every host running this module. Add a new Pi-hole here and seed its
  # <host>/*.txt files in the repo, or the others' gravity runs get a 404.
  hosts = [ "pihole01" "vm02" ];
  self = config.networking.hostName;
  others = lib.filter (h: h != self) hosts;
  user = "scott";
  home = config.users.users.${user}.home;

  # domainlist.type: 0 exact allow, 1 exact deny, 2 regex allow, 3 regex deny
  files = { allow = 0; block = 1; allow-regex = 2; block-regex = 3; };

  path = lib.makeBinPath [ pkgs.git pkgs.openssh pkgs.coreutils ];

  # Runs as scott: $1 = checkout, $2 = directory holding the fresh export.
  push = pkgs.writeShellScript "pihole-lists-push" ''
    set -euo pipefail
    export PATH=${path} GIT_TERMINAL_PROMPT=0
    git() { command git -c user.name="Scott Jensen" -c user.email="fkadriver@gmail.com" "$@"; }
    repo="$1" export="$2"
    [ -d "$repo/.git" ] || git clone -q ${repoUrl} "$repo"
    cd "$repo"
    # Reset to origin each attempt, so a push race with another host just
    # re-applies this host's export on top of theirs (they never touch the
    # same directory).
    for attempt in 1 2 3; do
      git fetch -q origin main
      git reset -q --hard origin/main
      mkdir -p ${self}
      cp "$export"/*.txt ${self}/
      git add ${self}
      if git diff --cached --quiet; then
        break
      fi
      git commit -q -m "${self}: domain list change (pihole-lists-sync)"
      if git push -q origin HEAD:main; then
        echo "Pushed ${self} export"
        break
      fi
      [ "$attempt" = 3 ] && { echo "Push failed 3 times" >&2; exit 1; }
      sleep 5
    done
    git log -1 --format="%H %ct" origin/main -- ${lib.concatStringsSep " " others}
  '';

  # Runs as root.
  script = pkgs.writeShellScript "pihole-lists-sync" ''
    set -euo pipefail
    export PATH=${path}:${lib.makeBinPath [ pkgs.util-linux pkgs.pihole-ftl ]}

    export=$(mktemp -d)
    trap 'rm -rf "$export"' EXIT
    chmod 755 "$export"
    ${lib.concatStrings (lib.mapAttrsToList (name: type: ''
      { echo "# Exported from ${self} by pihole-lists-sync. Do not edit: overwritten on the next change."
        pihole-FTL sqlite3 -readonly /var/lib/pihole/gravity.db \
          "SELECT domain FROM domainlist WHERE type = ${toString type} AND enabled = 1 ORDER BY domain;"
      } > "$export/${name}.txt"
    '') files)}
    chmod 644 "$export"/*.txt

    out=$(runuser -u ${user} -- env HOME=${home} \
      ${push} ${home}/.local/state/pihole-lists-sync "$export")
    printf '%s\n' "$out" | head -n -1
    read -r others_rev others_time <<< "$(printf '%s\n' "$out" | tail -1)"

    # Reload gravity if another host's export changed since the last run.
    # The marker is written first: pihole -g rewrites gravity.db, which
    # re-triggers this unit, and that run must find nothing to do.
    # (-v2: renamed when the cache wait below was added, so each host redid
    # the gravity update that had fetched a stale copy.)
    marker="$STATE_DIRECTORY/others-rev-v2"
    if [ -n "$others_rev" ] && [ "$others_rev" != "$(cat "$marker" 2>/dev/null || true)" ]; then
      echo "$others_rev" > "$marker"
      # raw.githubusercontent.com caches files for up to 300 s
      # (Cache-Control: max-age=300). A gravity update right after the other
      # host's push fetched the old copy (seen 2026-12-18), so wait until the
      # commit is 330 s old.
      wait=$(( others_time + 330 - $(date +%s) ))
      if [ "$wait" -gt 0 ]; then
        echo "Waiting ''${wait}s for GitHub's raw cache to expire"
        sleep "$wait"
      fi
      echo "Other hosts' exports changed; updating gravity"
      runuser -u pihole -- ${pkgs.pihole}/bin/pihole -g
    fi
  '';
in
{
  config = {
    # Only the GitHub key (bitwarden-scott.nix would also bring the legacy
    # and OPNsense keys). Same values as there, so the two definitions merge
    # on hosts that import both (vm02).
    services.bitwarden.sshKeys.github = {
      inherit user;
      keyName = "id_ed25519_github";
      itemId = "4eb21873-7ca7-4114-9b0e-b3c90164bc7e";  # BW_Name: github ssh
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
