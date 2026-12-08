{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:
# MAINTENANCE: When updating aliases here, also update:
#   - Standalone home-manager: homeConfigurations/scott.nix
#             (shares the tailscale/git/tmux/util aliases, not the nix-*/idrive/temps ones)
# Rebuild aliases by host:
#   nix-rebuild  → every NixOS host incl. airbook (nixos-rebuild)
{
  config = {
    environment = {
      # git-sync: pull every repo under ~/git and print a report
      # (source: scripts/git-sync.sh; also on
      # sands-bak01 via hosts/sands-bak01/setup.sh).
      systemPackages = [
        (pkgs.writeShellScriptBin "git-sync" (builtins.readFile ../scripts/git-sync.sh))
      ];

      shellAliases = {
        # Basic
        wtf = "alias";
        clr = "clear";
        ipa = "ip -o -4 a";

        # Docker one-liners
        cyberchef = "docker run -d -p 8080:8080 humangod/cyberchef";

        # Tailscale SSH shortcuts
        # (Tailscale SSH: airbook's sshd is loopback-only)
        nas01 = "tailscale ssh nas01";
        backup = "tailscale ssh sands-bak01";
        log01 = "tailscale ssh log01";
        pihole01 = "tailscale ssh pihole01";
        pihole02 = "tailscale ssh pihole02";
        slap = "tailscale ssh latitude";
        latitude = "tailscale ssh latitude";
        vm01 = "tailscale ssh vm01";
        otworkstation = "tailscale ssh OTworkstation";
        work-debian = "tailscale ssh sjensen@work-debian";
        # HA OS: its SSH add-on (Advanced SSH & Web Terminal) on the LAN IP.
        # Was `tailscale ssh root@ha01`, which the tailnet policy denies since
        # root logins were blocked (2026-12-08).
        ha = "ssh -p 2222 -i ~/.ssh/id_ed25519_legacy scott@192.168.21.21";

        # iDRAC8 (nas01's T330 remote management), 192.168.10.19. LAN-only —
        # OPNsense doesn't route this from the wifi VLAN, so this alias only
        # works run from a host that's actually on 192.168.10.0/24 (nas01
        # itself; vm01 may also work). Auth is key-only as user "scott" via a
        # dedicated RSA key (iDRAC8's SSH stack rejects ed25519) — see
        # ~/.ssh/idrac_nas01_rsa on nas01. -tt forces a pty; iDRAC's
        # SSH/racadm shell hangs indefinitely on piped/non-pty commands
        # (see docs/nas01.md).
        idrac-nas01 = "ssh -tt -i ~/.ssh/idrac_nas01_rsa scott@idrac-nas01";

        # Aruba 2530 switch (192.168.1.2), key-only SSH. The key and the
        # aruba2530 host entry (user, ssh-rsa quirk, pinned host key) come from
        # daily-driver.nix, so this works on latitude and airbook.
        aruba = "ssh aruba2530";

        # Tailscale troubleshooting
        ts-status = "tailscale status";
        ts-up = "sudo tailscale up";
        ts-down = "sudo tailscale down";
        ts-netcheck = "tailscale netcheck";
        ts-ip = "tailscale ip";
        ts-peers = "tailscale status --peers";
        ts-debug = "tailscale debug";
        # Enabled features for a node: no arg = self, or pass a hostname for a peer
        ts-info = ''f(){ if [ -z "$1" ]; then tailscale status --json | jq '.Self | {Host: .HostName, OS, Tags, ExitNodeOption, Routes: .PrimaryRoutes, Relay, Online, KeyExpiry, SSH: ((.Capabilities // []) | any(. == "https://tailscale.com/cap/ssh"))}'; else out=$(tailscale status --json | jq --arg h "$1" '.Peer[] | select((.HostName|ascii_downcase) == ($h|ascii_downcase)) | {Host: .HostName, OS, Tags, ExitNodeOption, Routes: .PrimaryRoutes, Relay, Online, KeyExpiry}'); if [ -z "$out" ]; then echo "ts-info: no peer matching '$1'" >&2; else echo "$out"; fi; fi; }; f'';

        # Grep with color
        # gp* is reserved for grep. grep -E, not egrep (obsolete; GNU grep warns).
        gpc   = "grep -E --color=always";
        gpci  = "grep -Ei --color=always";
        gpcr  = "grep -Ern --color=always";   # recursive, with line numbers
        zgpc  = "zgrep -E --color=always";   # gzipped files (rotated logs)
        zgpci = "zgrep -Ei --color=always";

        # Git shortcuts
        g = "git";
        gs = "git status";
        ga = "git add";
        gaa = "git add -A";
        gc = "git commit";
        gcm = "git commit -m";
        gp = "git push";
        gpl = "git pull";
        gd = "git diff";
        gdc = "git diff --cached";
        gl = "git log --oneline --graph --decorate";
        gla = "git log --oneline --graph --decorate --all";
        gco = "git checkout";
        gb = "git branch";
        gba = "git branch -a";
        gf = "git fetch";
        gr = "git restore";
        grs = "git restore --staged";

        # Nix shortcuts
	nixdir = "cd ~/git/nixos";
        nix-update = "nix flake update";

        # NixOS system shortcuts: rebuilds the running flake config, read
        # from /etc/nixos-flake-attr (set in flake.nix), else the hostname
        # Never updates flake.lock: an uncommitted bump leaves the tree dirty and
        # makes nix-sync skip the host. Bump fleet-wide with nix-sync --update-lock.
        nix-rebuild = "_d=$PWD; [ \"$_d\" != \"$HOME/git/nixos\" ] && cd ~/git/nixos; GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=accept-new' git pull && sudo nixos-rebuild switch --flake ~/git/nixos#$(cat /etc/nixos-flake-attr 2>/dev/null || hostname); [ \"$_d\" != \"$HOME/git/nixos\" ] && cd -; unset _d; source ~/.bashrc";
        # nix-sync, fw-check, host-status: daily-driver only (modules/daily-driver.nix)

        # Tmux shortcuts
        t = "tmux attach-session -t default 2>/dev/null || tmux new-session -s default";
        tls = "tmux list-sessions";
        tn = "tmux new-session -s";
        ta = "tmux attach-session -t";
        tk = "tmux kill-session -t";

        # Temperature monitoring
        temps = ''echo '=== CPU Temps (°F) ===' && sensors -f 2>/dev/null | grep -E ':.*°F' || echo '(run: sudo sensors-detect)'; echo ""; echo '=== Drive Temps (°F) ==='; for d in /dev/sd?; do C=$(sudo smartctl -A "$d" 2>/dev/null | awk '/^[[:space:]]*19[04] /{print $10}' | head -1); if [ -n "$C" ]; then printf "%s: %d°F\n" "$d" "$((C * 9 / 5 + 32))"; else printf "%s: N/A\n" "$d"; fi; done; echo ""; echo '=== Server Closet Temp ==='; command -v closet-status >/dev/null 2>&1 && closet-status || echo '(closet-status not installed on this host)' '';

        # Full SMART report: all drives by default, or one (e.g. `smart sda`)
        smart = ''f(){ if [ -n "$1" ]; then d="$1"; case "$d" in /dev/*) ;; *) d="/dev/$d";; esac; sudo smartctl -a "$d"; else for d in $(lsblk -dn -o NAME 2>/dev/null | grep -v '^loop'); do echo "=== /dev/$d ==="; sudo smartctl -a "/dev/$d"; echo; done; fi; }; f'';

        # Kubernetes
        k = "kubectl";

        # URL encoding/decoding
        urldecode = "python3 -c 'import sys, urllib.parse as ul; print(ul.unquote_plus(sys.stdin.read()))'";
        urlencode = "python3 -c 'import sys, urllib.parse as ul; print(ul.quote_plus(sys.stdin.read()))'";

        # Common utilities
        ll = "ls -lah";
        la = "ls -A";
        l = "ls -CF";
        ".." = "cd ..";
        "..." = "cd ../..";
        "...." = "cd ../../..";

        # Total disk usage across all filesystems/pools — df alone doesn't sum
        # multi-drive hosts (vm01's external drive, nas01's ZFS pool + wd18t
        # drives). ZFS pools are handled separately via zpool list, since
        # summing df's per-dataset lines would double-count the pool's shared
        # free space across every mounted dataset.
        dfsum = ''f(){ echo "=== Filesystems ==="; df -hP -l 2>/dev/null | awk 'NR==1 || $1 ~ /^\/dev\//'; if command -v zpool >/dev/null 2>&1 && [ -n "$(zpool list -H 2>/dev/null)" ]; then echo ""; echo "=== ZFS Pools ==="; zpool list; fi; echo ""; set -- $(df -kP -l 2>/dev/null | awk 'NR>1 && $1 ~ /^\/dev\//{u+=$3;s+=$2;a+=$4} END{print u+0, s+0, a+0}'); local u=$1 s=$2 a=$3; if command -v zpool >/dev/null 2>&1; then set -- $(zpool list -Hp -o alloc,size,free 2>/dev/null | awk '{u+=$1;s+=$2;a+=$3} END{printf "%d %d %d\n", u/1024, s/1024, a/1024}'); u=$((u+$1)); s=$((s+$2)); a=$((a+$3)); fi; awk -v u="$u" -v s="$s" -v a="$a" 'BEGIN{printf "=== Total: %.1fG used / %.1fG total (%.1fG free) ===\n", u/1048576, s/1048576, a/1048576}'; }; f'';
      };
    };
  };
}
