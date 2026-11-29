{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

# Clone a host's initial set of git repos into ~/git, so a fresh install
# starts with the working copies it needs.
#
# Clone-only: a repo whose directory already exists is never pulled or
# reset (keeping it current is git-sync's job, see scripts/git-sync.sh). The
# one exception: an HTTPS github.com origin (how the installer clones
# ~/git/nixos, before any keys exist) is switched to SSH once the GitHub key
# is present. Removing a repo from the list doesn't delete it.
#
# Clones go over SSH with ~/.ssh/id_ed25519_github (installed from Bitwarden
# by bitwarden-scott.nix; the github.com Host entry and known_hosts pin come
# from user-scott.nix), so private repos work. Until that key exists (first
# boot before sops/Bitwarden are set up) or while offline, clones fail and
# the timer retries every hour. `systemctl start git-repos` runs it by hand.

let
  cfg = config.services.gitRepos;
  home = config.users.users.${cfg.user}.home;
  dir = "${home}/git";
  sshKey = "${home}/.ssh/id_ed25519_github";

  cloneScript = pkgs.writeShellScript "git-repos-clone" ''
    set -u
    export GIT_TERMINAL_PROMPT=0
    export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
    mkdir -p ${lib.escapeShellArg dir}
    failed=0
    for repo in ${lib.escapeShellArgs cfg.repos}; do
      dest=${lib.escapeShellArg dir}/"$repo"
      ssh_url="git@github.com:${cfg.githubUser}/$repo.git"
      if [ -e "$dest" ]; then
        # The installer clones ~/git/nixos over HTTPS (no keys exist yet at
        # that stage). Once Bitwarden has delivered the GitHub key, point
        # such an origin at SSH so the checkout can push. Any other origin
        # is left alone.
        url=$(git -C "$dest" remote get-url origin 2>/dev/null || true)
        case "$url" in
          https://github.com/${cfg.githubUser}/"$repo"|https://github.com/${cfg.githubUser}/"$repo".git)
            if [ -e ${lib.escapeShellArg sshKey} ]; then
              echo "Switching $repo origin to $ssh_url"
              git -C "$dest" remote set-url origin "$ssh_url"
            fi ;;
        esac
        continue
      fi
      echo "Cloning $repo"
      # Clone into a temp dir and rename, so an interrupted clone isn't
      # mistaken for a finished one on the next run.
      tmp="$dest.cloning"
      rm -rf "$tmp"
      if git clone --recurse-submodules "$ssh_url" "$tmp"; then
        mv "$tmp" "$dest"
      else
        rm -rf "$tmp"
        echo "Failed to clone $repo" >&2
        failed=1
      fi
    done
    exit $failed
  '';
in
{
  options.services.gitRepos = {
    enable = lib.mkEnableOption "cloning an initial set of git repos into ~/git";

    user = lib.mkOption {
      type = lib.types.str;
      default = "scott";
      description = "User that owns the clones (into ~<user>/git).";
    };

    githubUser = lib.mkOption {
      type = lib.types.str;
      default = "fkadriver";
      description = "GitHub account the repos belong to.";
    };

    repos = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "nixos" "orca-settings" ];
      description = "Repo names under githubUser to clone if missing.";
    };
  };

  config = lib.mkIf (cfg.enable && cfg.repos != [ ]) {
    systemd.services.git-repos = {
      description = "Clone missing git repos into ${dir}";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.git pkgs.openssh pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        Group = config.users.users.${cfg.user}.group;
        ExecStart = cloneScript;
      };
    };

    systemd.timers.git-repos = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "1h";
      };
    };
  };
}
