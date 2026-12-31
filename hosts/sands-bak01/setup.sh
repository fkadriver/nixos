#!/usr/bin/env bash
# Provisioning script for sands-bak01 (HP ProDesk 600 G4 DM, 8GB RAM) - the
# IDrive360 backup agent's dedicated hardware host. See MIGRATION.md in the
# idrive360 repo for the full story of how this host came to be.
#
# sands-bak01 is deliberately NOT a NixOS host (IDrive360's Electron client
# needs a "normal" Ubuntu desktop stack - see MIGRATION.md's Phase 1 for why
# that was the call). So unlike every other machine in this repo, there's no
# flake target for it - this script is the only "declarative" record of its
# config, run by hand after a base OS install rather than during a
# nixos-rebuild.
#
# PREREQUISITE (do this first, outside this script): install plain
# Ubuntu Server 26.04 LTS (the "minimal"/"ubuntu-server-minimal" option in
# the installer) - partitioning (LVM, EFI boot), hostname (sands-bak01), and
# the `scott` user (with sudo) are all handled by the installer itself, not
# by this script. Boot it, SSH in, then run this script:
#   sudo bash setup.sh
#
# This script is meant to be idempotent - re-running it after a partial run
# should be safe, though it wasn't written to survive every possible failure
# mode (nas01-backup-setup.sh's cloud-init version is the more
# battle-tested sibling of a lot of this content).
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,23p' "$0" | sed 's/^# \?//'
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root (sudo bash setup.sh)." >&2
  exit 1
fi

SCOTT_HOME=/home/scott
# nas01's Tailscale IP, not hostname - avoids a DNS-not-ready-at-boot race
# for the NFS mounts below (see the fstab comment). Update if nas01's
# tailscale IP ever changes.
NAS01_TS_IP=100.73.114.76
# nas01's LAN IP - used only for the borg backup (see step 13 below), so
# that backup doesn't depend on Tailscale being up at all.
NAS01_LAN_IP=192.168.10.20
WAZUH_MANAGER_HOST=wazuh.warthog-royal.ts.net
WAZUH_AGENT_VERSION=4.14.5-1

echo "=== [1/19] Base packages ==="
apt-get update
apt-get install -y \
  software-properties-common apt-transport-https ca-certificates \
  nfs-common \
  lxde-core lightdm \
  wmctrl xdotool x11-utils scrot \
  borgbackup jq \
  smartmontools \
  net-tools \
  tmux wget less vim git rsync \
  btop strace iperf3

echo "=== [2/19] Passwordless sudo for scott ==="
# This host isn't behind the nixos repo's narrowly-scoped
# security.sudo.extraRules (nixos-rebuild/nix/tailscale/borg only) - it gets
# full passwordless sudo instead, since it's single-user hardware with no
# other accounts and everything on it is remote-administered.
install -m 0440 /dev/stdin /etc/sudoers.d/scott-nopasswd <<'EOF'
scott ALL=(ALL) NOPASSWD: ALL
EOF
visudo -c -f /etc/sudoers.d/scott-nopasswd

echo "=== [3/19] Tailscale ==="
if ! command -v tailscale >/dev/null 2>&1; then
  curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/resolute.noarmor.gpg \
    -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/resolute.tailscale-keyring.list \
    -o /etc/apt/sources.list.d/tailscale.list
  apt-get update
  apt-get install -y tailscale
fi
systemctl enable --now tailscaled

echo "=== [4/19] Fix tailscaled boot ordering ==="
# The stock unit only orders After=network-pre.target (fires very early,
# before eno1 has DHCP/a default route). Confirmed live (2026-09-25):
# tailscaled starting on a still-dead network hits "network is unreachable"
# on every DERP bootstrap-DNS lookup, and is left in a degraded state that
# only a manual `systemctl restart tailscaled` clears - NFS mounts to
# nas01 (and even SSH itself) failed for a full 10 minutes on a real
# reboot until this was noticed and fixed. network-online.target (backed
# by NetworkManager-wait-online.service, already enabled by default) is
# reached at the exact moment the link actually comes up - ordering
# tailscaled after it avoids the race instead of tailscaled having to
# recover from it.
mkdir -p /etc/systemd/system/tailscaled.service.d
cat > /etc/systemd/system/tailscaled.service.d/override.conf <<'EOF'
[Unit]
After=network-online.target
Wants=network-online.target
EOF
systemctl daemon-reload
if ! tailscale status >/dev/null 2>&1; then
  echo "  Not logged in to Tailscale yet."
  if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
    tailscale up --ssh --authkey="$TAILSCALE_AUTHKEY"
  else
    echo "  Run this manually (an interactive login, or pass"
    echo "  TAILSCALE_AUTHKEY=... to this script - the shared key is the"
    echo "  Bitwarden 'NixOS Machines Auth Key' item used fleet-wide):"
    echo "    sudo tailscale up --ssh"
  fi
else
  echo "  Already logged in - skipping. (--ssh must still be set: run"
  echo "  'sudo tailscale up --ssh' by hand if this host predates it.)"
fi

echo "=== [5/19] xpra (remote GUI view, no VNC) ==="
if ! command -v xpra >/dev/null 2>&1; then
  curl -fsSL https://xpra.org/xpra.asc -o /usr/share/keyrings/xpra.asc
  cat > /etc/apt/sources.list.d/xpra.sources <<'EOF'
Types: deb
URIs: https://xpra.org
Suites: resolute
Components: main
Signed-By: /usr/share/keyrings/xpra.asc
EOF
  apt-get update
  apt-get install -y xpra
fi
# The Debian xpra package's default 'start' command (/etc/X11/Xsession true)
# errors under this minimal env and throws a stray xmessage popup alongside
# the real IDrive360 window (confirmed live on the nas01-backup VM,
# 2026-08-29) - same fix applies here. Passing --start= on the command line
# does NOT override it (list-type config value), so it has to be disabled
# in the config file itself.
sed -i 's|^start = /etc/X11/Xsession true|#start = /etc/X11/Xsession true|' \
  /etc/xpra/conf.d/60_server.conf
# The unit is installed now but NOT enabled yet - it starts
# idrive360-client, which isn't installed until the manual step at the end
# of this script. Enable it once that's done:
#   sudo systemctl enable --now idrive360-xpra.service
cat > /etc/systemd/system/idrive360-xpra.service <<'EOF'
[Unit]
Description=Xpra seamless session for IDrive360 GUI (remote view without VNC)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=scott
Environment=HOME=/home/scott
# '+' prefix: runs as root regardless of the unit's User=, needed since
# this file is root-owned 0644.
ExecStartPre=+/usr/bin/sed -i 's|^start = /etc/X11/Xsession true|#start = /etc/X11/Xsession true|' /etc/xpra/conf.d/60_server.conf
ExecStart=/usr/bin/xpra start :100 --daemon=no --systemd-run=no --exit-with-children=yes --start-child="/opt/IDrive360/idrive360-client --user-data-dir=/home/scott/.config/idrive360-client-xpra" --socket-dir=/home/scott/.xpra --html=off --pulseaudio=no --notifications=no --mdns=no
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
# The dashboard/heartbeat subprocess (web console online status + logs -
# see MIGRATION.md's "ROOT CAUSE FOUND" and later sections) self-daemonizes:
# the process ExecStart launches double-forks and exits immediately, while
# the real long-lived process reparents to init and writes its own PID to
# idrive360.pid. Type=forking + PIDFile= (not Type=simple) is required -
# confirmed live (2026-09-25) that Type=simple sees the initial process
# exit (its normal, correct behavior) and restart-loops forever, since
# systemd is tracking the wrong process. The GUI never launches this on
# its own (still true as of 1.5.1 - confirmed live) hence a dedicated unit.
# Installed now but NOT enabled yet - same reason as idrive360-xpra.service
# above (needs idrive360-client installed first, manual step at the end):
#   sudo systemctl enable --now idrive360-dashboard.service
cat > /etc/systemd/system/idrive360-dashboard.service <<'EOF'
[Unit]
Description=IDrive360 dashboard/heartbeat (web console online status + logs)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=scott
WorkingDirectory=/opt/IDrive360
ExecStart=/opt/IDrive360/Idrivelib/dependencies/python/idrive360 start
PIDFile=/opt/IDrive360/idriveIt/user_profile/scott/idrive360.pid
Restart=always
RestartSec=30
TimeoutStartSec=15

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

echo "=== [6/19] LightDM autologin (scott -> LXDE) ==="
install -d /etc/lightdm/lightdm.conf.d
cat > /etc/lightdm/lightdm.conf.d/50-autologin.conf <<'EOF'
[Seat:*]
autologin-user=scott
autologin-user-timeout=0
autologin-session=LXDE
EOF

echo "=== [7/19] Chromium sandbox fix (AppArmor unprivileged userns) ==="
# Ubuntu 24.04+ hardening (kernel.apparmor_restrict_unprivileged_userns=1, still the default on 26.04)
# blocks Electron/Chromium's sandbox from acquiring CAP_SYS_ADMIN, which
# breaks the IDrive360 client GUI. Confirmed this session.
cat > /etc/sysctl.d/99-idrive360-sandbox.conf <<'EOF'
kernel.apparmor_restrict_unprivileged_userns=0
EOF
sysctl --system >/dev/null

echo "=== [8/19] Disable all automatic updates ==="
# Deliberate: an automatic update broke the nas01-backup VM in the past
# (see MIGRATION.md in the idrive360 repo). This host is administered by
# hand (apt run manually) instead - masked, not just disabled, so nothing
# can silently re-enable these.
systemctl stop apt-daily.timer apt-daily-upgrade.timer apt-daily.service \
  apt-daily-upgrade.service unattended-upgrades.service 2>/dev/null || true
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer \
  unattended-upgrades.service 2>/dev/null || true
systemctl mask apt-daily.timer apt-daily-upgrade.timer apt-daily.service \
  apt-daily-upgrade.service unattended-upgrades.service
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
EOF
if command -v snap >/dev/null 2>&1; then
  snap refresh --hold >/dev/null 2>&1 || true
fi
# Ubuntu Pro's livepatch applies kernel patches automatically (no reboot
# needed) - same "administered by hand" philosophy applies, and its snap's
# network-namespace mount (/run/snapd/ns/canonical-livepatch.mnt) was
# confirmed live (2026-09-25) to be the slowest thing in this host's
# shutdown sequence once the NFS mount timeouts (step 10) were fixed.
# Disabling the service alone isn't enough - the mount persists as long as
# the snap itself is installed, so remove it outright.
pro disable livepatch 2>/dev/null || true
snap remove canonical-livepatch 2>/dev/null || true

echo "=== [9/19] Timezone ==="
timedatectl set-timezone America/Chicago

echo "=== [10/19] NFS mounts to nas01 ==="
# /pool and /mnt: read-only, this host only ever reads source data for
# backup. ~/git/idrive360 used to be a third NFS mount of nas01's checkout;
# since 2026-12-31 it's a local git clone instead (read-only GitHub deploy
# key, see the manual steps at the end), so a stale line for it is removed.
#
# x-systemd.automount (+ idle-timeout=0 so it stays mounted once triggered,
# not lazily unmounted): defense-in-depth, not the primary fix. The actual
# root cause of these mounts failing on boot was tailscaled itself
# starting before the network was ready (see step 4 above) - once that's
# fixed, an eager mount should just work. automount is kept anyway so a
# mount attempt never blocks boot waiting on Tailscale at all, whatever
# the reason.
#
# /pool and /mnt are `soft` (2026-11-30): when nas01 is down a read fails
# after timeo*retrans instead of hanging forever. Hard mounts wedged here on
# 2026-11-29 while nas01 was off for the UPS install and likely kept the
# restarted tailscaled from coming up (see step 15). Both are read-only, so
# soft can't lose writes; IDrive360 just sees read errors for that run.
#
# /pool and /mnt additionally get timeo=30,retrans=1 (NFS-level, ~3-6s
# worst case per RPC instead of the 60s/2-retry default) and a shorter
# x-systemd.mount-timeout=10s - confirmed live (2026-09-25) that shutdown
# hung for several minutes waiting on these to unmount cleanly. Safe to
# cut aggressively since both are read-only: nothing to flush, a timed-out
# unmount just means the next boot re-mounts cleanly.
mkdir -p /pool /mnt
sed -i "\#[[:space:]]$SCOTT_HOME/git/idrive360[[:space:]]#d" /etc/fstab
for line in \
  "$NAS01_TS_IP:/pool    /pool    nfs    ro,soft,_netdev,nofail,noatime,nconnect=8,timeo=30,retrans=1,x-systemd.automount,x-systemd.idle-timeout=0,x-systemd.mount-timeout=10s    0  0" \
  "$NAS01_TS_IP:/mnt     /mnt     nfs    ro,soft,_netdev,nofail,noatime,nconnect=8,timeo=30,retrans=1,x-systemd.automount,x-systemd.idle-timeout=0,x-systemd.mount-timeout=10s    0  0"
do
  # Replace any existing line for this mountpoint (options change over time;
  # appending would leave the old line in place too).
  mp=$(echo "$line" | awk '{print $2}')
  if ! grep -qF "$line" /etc/fstab; then
    awk -v mp="$mp" '!($1 ~ /^[^#]/ && $2 == mp)' /etc/fstab > /etc/fstab.new
    echo "$line" >> /etc/fstab.new
    mv /etc/fstab.new /etc/fstab
  fi
done
systemctl daemon-reload
mount -a || echo "  (some mounts may need tailscale/nas01 reachable first - rerun 'mount -a' later)"

echo "=== [11/19] Starship prompt ==="
if ! command -v starship >/dev/null 2>&1; then
  curl -sS https://starship.rs/install.sh | sh -s -- -y
fi
su - scott -c 'grep -q "starship init bash" ~/.bashrc' || \
  su - scott -c 'printf "\n# Starship prompt\neval \"\$(starship init bash)\"\n" >> ~/.bashrc'

echo "=== [12/19] Fleet SSH aliases + idrive-status ==="
# Matches modules/shell-aliases.nix in this repo (kept in sync by hand,
# since this host can't import it directly).
su - scott -c 'grep -q "Fleet SSH shortcuts" ~/.bashrc' || su - scott -c "cat >> ~/.bashrc" <<'EOF'

# Fleet SSH shortcuts (matches modules/shell-aliases.nix in the nixos repo)
alias nas01='tailscale ssh nas01'
alias vm02='tailscale ssh vm02'
alias latitude='tailscale ssh latitude'
alias vm01='tailscale ssh vm01'
EOF
su - scott -c 'grep -q "Grep shortcuts" ~/.bashrc' || su - scott -c "cat >> ~/.bashrc" <<'EOF'

# Grep shortcuts (gp* reserved for grep; matches modules/shell-aliases.nix)
alias gpc='grep -E --color=always'
alias gpci='grep -Ei --color=always'
alias gpcr='grep -Ern --color=always'
alias zgpc='zgrep -E --color=always'
alias zgpci='zgrep -Ei --color=always'
EOF
# git-sync: pull every repo under ~/git + report. Source is
# scripts/git-sync.sh in the nixos repo - use the checkout this script
# sits in if there is one, else fetch it from GitHub.
GIT_SYNC_SRC="$(dirname "$(readlink -f "$0")")/../../scripts/git-sync.sh"
if [ -f "$GIT_SYNC_SRC" ]; then
  install -m 0755 "$GIT_SYNC_SRC" /usr/local/bin/git-sync
else
  curl -fsSL https://raw.githubusercontent.com/fkadriver/nixos/main/scripts/git-sync.sh \
    -o /usr/local/bin/git-sync && chmod 0755 /usr/local/bin/git-sync
fi
# idrive360-agent-status.sh is tracked in the idrive360 repo, cloned
# locally at ~/git/idrive360 - copy it in rather than re-embedding it here.
if [ -f "$SCOTT_HOME/git/idrive360/idrive360-agent-status.sh" ]; then
  install -m 0755 "$SCOTT_HOME/git/idrive360/idrive360-agent-status.sh" \
    /usr/local/bin/idrive360-agent-status.sh
  su - scott -c 'grep -q "alias idrive-status=" ~/.bashrc' || \
    su - scott -c "echo \"alias idrive-status='/usr/local/bin/idrive360-agent-status.sh'\" >> ~/.bashrc"
else
  echo "  ~/git/idrive360 not cloned yet (manual step) - rerun this once it is:"
  echo "    sudo install -m 0755 ~/git/idrive360/idrive360-agent-status.sh /usr/local/bin/"
fi
# idrive360-clear-stall.sh (same repo): clears dead-PID locks once after every boot
# (a pre-reboot lock blocked all jobs for ~24h on 2026-11-29), then hourly acts only
# if no job log has been written for 3h; also fixes a stale cache/version and starts
# the CDP watcher (transient unit idrive360-cdp-watcher) if 1.6.0 left it down. Copied to
# /usr/local/bin rather than run from the checkout, so a pull can't change it mid-run.
# See the idrive360 repo's README.md, "Silent stall: no jobs at all" (2026-12-01).
if [ -f "$SCOTT_HOME/git/idrive360/idrive360-clear-stall.sh" ]; then
  install -m 0755 "$SCOTT_HOME/git/idrive360/idrive360-clear-stall.sh" \
    /usr/local/bin/idrive360-clear-stall.sh
else
  echo "    sudo install -m 0755 ~/git/idrive360/idrive360-clear-stall.sh /usr/local/bin/"
fi
cat > /etc/systemd/system/idrive360-clear-stall.service <<'EOF'
[Unit]
Description=Detect and clear a silently stalled IDrive360 scheduler
After=idrive360cron.service idrive360-dashboard.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/idrive360-clear-stall.sh
TimeoutStartSec=15min
EOF
cat > /etc/systemd/system/idrive360-clear-stall.timer <<'EOF'
[Unit]
Description=Check IDrive360 for a silent stall 15 min after boot, then hourly

[Timer]
OnBootSec=15min
OnUnitActiveSec=1h
RandomizedDelaySec=2min

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now idrive360-clear-stall.timer

echo "=== [13/19] Borg backup of /opt/IDrive360 ==="
# IDrive360 doesn't back up its own install/identity directory - despite
# /opt/ being in its backup set, no backup log ever showed a [SUCCESS]
# entry under /opt/IDrive360/ itself. That directory holds the exact
# identity/cache files ("ROOT CAUSE FOUND" in MIGRATION.md) that took a
# full session to diagnose and restore, so it gets its own daily backup.
# Unencrypted (--encryption none) by deliberate choice - app files/cache,
# not personal data, and this host is outside the fleet's Bitwarden
# secrets management that the encrypted repos elsewhere rely on.
#
# Connects over the direct LAN, not Tailscale: confirmed live (2026-09-25)
# that a Tailscale outage took this backup down with it too. A dedicated
# key, restricted server-side to exactly `borg serve` on this repo path
# (no shell access - see the "manual steps" printed at the end), makes it
# independent of Tailscale entirely.
if [ ! -f "$SCOTT_HOME/.ssh/id_ed25519_borg_lan" ]; then
  su - scott -c "ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519_borg_lan -C sands-bak01-borg-lan"
fi
install -m 0755 /dev/stdin /usr/local/bin/borg-backup-idrive360.sh <<EOF
#!/bin/sh
# Daily borg backup of /opt/IDrive360 to nas01:/pool/borg/sands-bak01, over
# the direct LAN (see step 13's comment in setup.sh for why).
# borg exit codes: 0=success, 1=warning (e.g. a file vanishing mid-scan -
# expected, IDrive360 is actively writing under this path), 2+=real error.
# Run both steps regardless of a rc=1 warning; only abort/fail on rc>=2.
set -u

export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
export BORG_RSH="ssh -i $SCOTT_HOME/.ssh/id_ed25519_borg_lan -o StrictHostKeyChecking=accept-new"
REPO="ssh://scott@${NAS01_LAN_IP}/pool/borg/sands-bak01"

borg create --stats --show-rc --compression auto,zstd \\
  --exclude "*-wal" --exclude "*-shm" \\
  "\$REPO::{hostname}-{now:%Y-%m-%d_%H:%M:%S}" \\
  /opt/IDrive360
create_rc=\$?
[ "\$create_rc" -ge 2 ] && exit "\$create_rc"

borg prune --stats --show-rc \\
  --keep-daily 7 --keep-weekly 4 --keep-monthly 6 \\
  "\$REPO"
prune_rc=\$?
[ "\$prune_rc" -ge 2 ] && exit "\$prune_rc"

exit 0
EOF
cat > /etc/systemd/system/borg-backup-idrive360.service <<'EOF'
[Unit]
Description=Borg backup of /opt/IDrive360 to nas01:/pool/borg/sands-bak01
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=scott
ExecStart=/usr/local/bin/borg-backup-idrive360.sh
EOF
cat > /etc/systemd/system/borg-backup-idrive360.timer <<'EOF'
[Unit]
Description=Daily borg backup of /opt/IDrive360

[Timer]
OnCalendar=daily
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
# Repo must exist before the first run, and nas01 must already trust this
# host's borg-LAN key (manual step, printed at the end) - safe to re-run
# either way (borg init on an already-initialized repo just errors
# harmlessly, ignored here; the timer will just fail until the key's added).
su - scott -c "BORG_RELOCATED_REPO_ACCESS_IS_OK=yes BORG_RSH='ssh -i $SCOTT_HOME/.ssh/id_ed25519_borg_lan -o StrictHostKeyChecking=accept-new' borg init --encryption none ssh://scott@${NAS01_LAN_IP}/pool/borg/sands-bak01" 2>/dev/null || true
systemctl enable --now borg-backup-idrive360.timer

echo "=== [14/19] Wazuh agent ==="
if ! dpkg -l wazuh-agent >/dev/null 2>&1; then
  curl -sS -o /tmp/wazuh-agent.deb \
    "https://packages.wazuh.com/4.x/apt/pool/main/w/wazuh-agent/wazuh-agent_${WAZUH_AGENT_VERSION}_amd64.deb"
  WAZUH_MANAGER="$WAZUH_MANAGER_HOST" dpkg -i /tmp/wazuh-agent.deb
fi
# Wazuh visibility for IDrive360's backup status (read-only, never touches
# the IDrive360 install itself). A command wrapper that reads the status
# file fresh every run, not a <localfile> tail - Wazuh's logcollector does
# NOT reliably detect these files being rewritten in place (confirmed live
# 2026-07-28 on the nas01-backup VM). See docs/idrive360.md in this repo.
# Keep identical to wazuh-tailscale's config/wazuh_cluster/scripts/idrive360-status.sh
# (Partial status and Scheduled-log selection added 2026-11-21).
install -m 0755 /dev/stdin /usr/local/bin/wazuh-idrive360-status <<'STATUSEOF'
#!/usr/bin/env bash
# IDrive360 backup status reporter for Wazuh (log_format=command).
# Deploy to /usr/local/bin/wazuh-idrive360-status on the nas01-backup VM.
#
# Wazuh's file-tailing localfile monitor cannot reliably detect IDrive360
# rewriting lastOnlineBackupStatus.json in place — confirmed via live testing:
# rewriting the file (including size increases) went undetected across a
# fresh wazuh-agent restart and repeated waits. Wrapping the read in a
# command means Wazuh always sees the CURRENT content fresh on every run,
# regardless of how IDrive360 wrote it. Same pattern as wazuh-borg-status.
#
# The status= field alone is unreliable: IDrive360 1.3.0 has a vendor bug
# where the backup engine's finalization step checks for a bare pid.txt
# that the client never actually writes (only rotated pid.txt_N copies
# exist), so it misreports status=Failure even when the transfer itself
# completed successfully. To make Failure alerts triageable without SSHing
# in, this script also parses the most recent run's log (Scheduled/Manual
# or CDP, whichever is newer) for what was actually transferred. See
# README.md in the fkadriver/idrive360 repo for the full writeup.
#
# size_backed_up is human-readable (e.g. "227.91MB", "3.66KB") straight from
# the log, kept for alert descriptions. size_backed_up_mb is the same value
# normalized to a plain MB float so it's aggregatable (Sum/time-series) in
# the dashboard -- Wazuh's indexer template maps every data.* string field
# as "keyword" (see config/wazuh_indexer/README.md), so a numeric-looking
# string never becomes a numeric field on its own; it needs its own explicit
# mapping, which is why this is a distinct field rather than a reformat of
# size_backed_up -- see config/wazuh_indexer/apply-idrive360-size-mapping.sh.
#
# Which log: the status file describes the last Scheduled/Manual job (its "time" is
# that job's end), so the numbers come from the newest *finished* log in
# Backup/DefaultBackupSet/LOGS. Until 2026-11-21 this took the newest log by mtime
# across Backup/ and CDP/. The hourly CDP log is appended all day, so it always won,
# and a Failure was reported with the CDP sync's numbers (4 files, 0 failed) instead
# of the failed job's.
#
# status=Partial: IDrive marks the whole job Failure if any file fails. Borg runs at
# 00:00 on every host and rewrites its repos under /pool/borg (renamed hints.N/
# index.N/integrity.N, lock files, compacted segments), so a long nightly job races
# it and some files vanish mid-job ("No such file or directory", "Path not Found").
# If files were backed up and *every* [FAILED] line is a vanished /pool/borg file, the
# script reports Partial (rule 100414, level 5, dashboard only) instead of Failure.
# Files under IDrive's own working dir (/opt/IDrive360/idriveIt/: CDPDBDUMP dumps,
# CDP locks/logs, BackupsetFile.enc.bkp) count the same way: the CDP daemon deletes
# them mid-job, e.g. the backlog it builds after a reboot (2026-12-31: 46 of 49).
# Anything else stays Failure (rule 100411, level 12). See the homeassist repo,
# docs/HOME_ASSISTANT.md, "IDrive360 vs Borg overlap" (2026-11-21).
#
# PER-HOST SETTINGS (2026-12-31): /etc/default/wazuh-idrive360-status is sourced if it
# exists. sands-bak01 has none and keeps the defaults. A host can set:
#   STALE_MINUTES / BUSY_STALE_MINUTES   activity limits (dad-zorinos runs one CDP job
#                                        and one backup a day, so it uses 26h / 48h)
#   EXPECTED_FAILURE_REGEX               ERE matched against [FAILED] lines; a matching
#                                        failure counts as expected, like a vanished
#                                        Borg file. dad-zorinos: jobs run as a normal
#                                        user, so some /var files always fail with
#                                        Permission denied.
# A Failure where every [FAILED] line is either a vanished Borg/working-dir file or
# expected is reported as Partial, with an extra expected=<n> field at the end. That
# also holds with 0 files backed up when expected>0: a day with no changes is normal.
# See dad-zorinos.md in the fkadriver/idrive360 repo.
#
# Output (one line, consumed by Wazuh agent localfile command):
#   idrive360_backup: status=Success time=<epoch> files_backed_up=<n> size_backed_up=<size> size_backed_up_mb=<mb> files_failed=<n> log=<logfile>
#   idrive360_backup: status=Failure time=<epoch> files_backed_up=<n> size_backed_up=<size> size_backed_up_mb=<mb> files_failed=<n> log=<logfile>
#   idrive360_backup: status=Partial time=<epoch> files_backed_up=<n> size_backed_up=<size> size_backed_up_mb=<mb> files_failed=<n> log=<logfile> vanished=<n> [expected=<n>]
#   idrive360_backup: status=Canceled time=<epoch> files_backed_up=<n> size_backed_up=<size> size_backed_up_mb=<mb> files_failed=<n> log=<logfile>
#   idrive360_backup: status=UNKNOWN error=status_file_not_found
#   idrive360_backup: status=UNKNOWN error=status_field_missing

set -euo pipefail

# Converts a "<number><unit>" string (B, KB, MB, GB, TB; case-insensitive,
# no space) to a plain MB float. Echoes "unknown" if it doesn't parse.
to_mb() {
    local raw="$1" num unit
    num=$(grep -oP '^[0-9.]+' <<<"$raw") || true
    unit=$(grep -oP '[A-Za-z]+$' <<<"$raw" | tr '[:lower:]' '[:upper:]') || true
    if [ -z "$num" ] || [ -z "$unit" ]; then
        echo "unknown"
        return
    fi
    case "$unit" in
        B)  awk -v n="$num" 'BEGIN{printf "%.4f", n/1048576}' ;;
        KB) awk -v n="$num" 'BEGIN{printf "%.4f", n/1024}' ;;
        MB) awk -v n="$num" 'BEGIN{printf "%.4f", n}' ;;
        GB) awk -v n="$num" 'BEGIN{printf "%.4f", n*1024}' ;;
        TB) awk -v n="$num" 'BEGIN{printf "%.4f", n*1024*1024}' ;;
        *)  echo "unknown" ;;
    esac
}

# Activity / silent-stall check (2026-12-01). Every status above describes the LAST
# job, so when IDrive stops running jobs entirely the last (successful) status keeps
# being reported and nothing alerts. That happened twice: 1.5.2's self-update
# (2026-11-02, ~3 days, no backups) and a reboot on 2026-11-29 after which the CDP
# server never started and the scheduler logged "cdp job is already in progress"
# every hour (~24h, no backups). In normal operation the hourly CDP sync appends to
# CDP/DefaultBackupSet/LOGS every hour and the nightly writes Backup/.../LOGS, so the
# newest write to either directory is never more than ~1h old. Older than
# STALE_MINUTES = Stale (rule 100415, level 10). Printed as its own line from an EXIT
# trap, so it is emitted even when the status file is missing (early exits below).
#   idrive360_activity: status=Active|Stale last_activity=<epoch> age_min=<n> log=<newest log>
STALE_MINUTES=180
BUSY_STALE_MINUTES=720
EXPECTED_FAILURE_REGEX=""
# shellcheck source=/dev/null
[ -r /etc/default/wazuh-idrive360-status ] && . /etc/default/wazuh-idrive360-status
emit_activity() {
    local newest epoch=0 name=none age status limit
    newest=$(find /opt/IDrive360/idriveIt/user_profile/scott/*/Backup/DefaultBackupSet/LOGS \
                  /opt/IDrive360/idriveIt/user_profile/scott/*/CDP/DefaultBackupSet/LOGS \
                  -maxdepth 1 -type f -printf '%T@ %f\n' 2>/dev/null | sort -rn | head -1) || true
    if [ -n "$newest" ]; then
        epoch=${newest%%.*}
        name=${newest#* }
    fi
    age=$(( ($(date +%s) - epoch) / 60 ))
    # After CDP (re)starts, a full backup-set scan runs as `idrive360 --backup
    # dashboard` and hourly CDP syncs are skipped until it ends (2h47m after the
    # 2026-11-30 boot), so allow BUSY_STALE_MINUTES while a job is alive.
    limit=$STALE_MINUTES
    pgrep -f -- "idrive360 --backup " >/dev/null && limit=$BUSY_STALE_MINUTES
    # A backup-set scan or rescan runs as --db-writer-service (no --backup process)
    # and blocks hourly syncs for ~2-3h; count it as busy too (2026-12-01).
    local lk pid
    for lk in /opt/IDrive360/idriveIt/user_profile/scott/*/CDP/bkpscan.lock \
              /opt/IDrive360/idriveIt/user_profile/scott/*/CDP/rescan.lock; do
        pid=$(grep -o -m1 '[0-9]\+' "$lk" 2>/dev/null | head -1) || true
        if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then limit=$BUSY_STALE_MINUTES; fi
    done
    status=Active
    [ "$age" -ge "$limit" ] && status=Stale
    echo "idrive360_activity: status=${status} last_activity=${epoch} age_min=${age} log=${name}"
}
trap emit_activity EXIT

STATUS_FILE=$(ls /opt/IDrive360/idriveIt/user_profile/scott/*/.userInfo/lastOnlineBackupStatus.json 2>/dev/null | head -1) || true

if [ -z "$STATUS_FILE" ] || [ ! -f "$STATUS_FILE" ]; then
    echo "idrive360_backup: status=UNKNOWN error=status_file_not_found"
    exit 0
fi

STATUS=$(grep -oP '"status"\s*:\s*"\K[^"]+' "$STATUS_FILE" 2>/dev/null || echo "")
TIME=$(grep -oP '"time"\s*:\s*\K[0-9]+' "$STATUS_FILE" 2>/dev/null || echo "0")

if [ -z "$STATUS" ]; then
    echo "idrive360_backup: status=UNKNOWN error=status_field_missing"
    exit 0
fi

LOG_DIR=$(ls -d /opt/IDrive360/idriveIt/user_profile/scott/*/Backup/DefaultBackupSet/LOGS 2>/dev/null | head -1) || true
LATEST_LOG=""
if [ -n "$LOG_DIR" ]; then
    # Newest finished Scheduled/Manual run (skip one still running).
    LATEST_LOG=$(ls -t "$LOG_DIR"/* 2>/dev/null | grep -v '_Running_' | head -1) || true
fi

FILES_BACKED_UP="unknown"
SIZE_BACKED_UP="unknown"
SIZE_BACKED_UP_MB="unknown"
FILES_FAILED="unknown"
LOG_NAME="none"
VANISHED=0
EXPECTED=0

if [ -n "$LATEST_LOG" ] && [ -f "$LATEST_LOG" ]; then
    LOG_NAME=$(basename "$LATEST_LOG")
    PARSED=$(grep -oP '[Bb]acked up now\s*:?\s*\K[0-9]+' "$LATEST_LOG" | head -1) || true
    if [ -n "$PARSED" ]; then FILES_BACKED_UP="$PARSED"; fi
    PARSED=$(grep -oP 'Size of backed up files:\s*\K[0-9.]+\s*[A-Za-z]+' "$LATEST_LOG" | head -1) || true
    if [ -n "$PARSED" ]; then
        SIZE_BACKED_UP="${PARSED// /}"
        SIZE_BACKED_UP_MB=$(to_mb "$SIZE_BACKED_UP")
    fi
    PARSED=$(grep -oP '[Ff]ailed to backup\s*:?\s*\K[0-9]+' "$LATEST_LOG" | head -1) || true
    if [ -n "$PARSED" ]; then FILES_FAILED="$PARSED"; fi

    # Failure where every failed file is a /pool/borg or IDrive working-dir file that
    # vanished mid-job.
    # Plus, per host, failures matching EXPECTED_FAILURE_REGEX (see PER-HOST SETTINGS).
    if [ "$STATUS" = "Failure" ] && [[ "$FILES_BACKED_UP" =~ ^[0-9]+$ ]]; then
        VANISH_PATH='\[FAILED\] \[(/pool/borg/|/opt/IDrive360/idriveIt/)'
        VANISH_REASON='No such file or directory|Path not Found'
        TOTAL_FAILED_LINES=$(grep -c '\[FAILED\]' "$LATEST_LOG" || true)
        VANISHED=$(grep -E "$VANISH_PATH" "$LATEST_LOG" | grep -c -E "$VANISH_REASON" || true)
        if [ -n "$EXPECTED_FAILURE_REGEX" ]; then
            # Matching lines minus those already counted as vanished.
            MATCHED=$(grep '\[FAILED\]' "$LATEST_LOG" | grep -c -E "$EXPECTED_FAILURE_REGEX" || true)
            OVERLAP=$(grep '\[FAILED\]' "$LATEST_LOG" | grep -E "$EXPECTED_FAILURE_REGEX" \
                | grep -E "$VANISH_PATH" | grep -c -E "$VANISH_REASON" || true)
            EXPECTED=$((MATCHED - OVERLAP))
        fi
        if [ "$TOTAL_FAILED_LINES" -gt 0 ] \
            && [ $((VANISHED + EXPECTED)) -eq "$TOTAL_FAILED_LINES" ] \
            && { [ "$FILES_BACKED_UP" -gt 0 ] || [ "$EXPECTED" -gt 0 ]; }; then
            STATUS="Partial"
        fi
    fi
fi

if [ "$STATUS" = "Partial" ]; then
    EXPECTED_FIELD=""
    [ "$EXPECTED" -gt 0 ] && EXPECTED_FIELD=" expected=${EXPECTED}"
    echo "idrive360_backup: status=Partial time=${TIME} files_backed_up=${FILES_BACKED_UP} size_backed_up=${SIZE_BACKED_UP} size_backed_up_mb=${SIZE_BACKED_UP_MB} files_failed=${FILES_FAILED} log=${LOG_NAME} vanished=${VANISHED}${EXPECTED_FIELD}"
else
    echo "idrive360_backup: status=${STATUS} time=${TIME} files_backed_up=${FILES_BACKED_UP} size_backed_up=${SIZE_BACKED_UP} size_backed_up_mb=${SIZE_BACKED_UP_MB} files_failed=${FILES_FAILED} log=${LOG_NAME}"
fi
STATUSEOF

install -m 0755 /dev/stdin /usr/local/bin/idrive360-wazuh-command.py <<'PYEOF'
#!/usr/bin/env python3
conf_path = "/var/ossec/etc/ossec.conf"
with open(conf_path) as f:
    content = f.read()

marker = "idrive360-command-localfile"
if marker in content:
    print("already present, skipping")
    raise SystemExit(0)

block = """  <!-- %s: reads IDrive360's status file fresh on every run
       (see /usr/local/bin/wazuh-idrive360-status). -->
    <localfile>
      <log_format>command</log_format>
      <command>/usr/local/bin/wazuh-idrive360-status</command>
      <alias>idrive360 backup status</alias>
      <frequency>900</frequency>
    </localfile>

</ossec_config>
""" % marker

idx = content.rfind("</ossec_config>")
with open(conf_path, "w") as f:
    f.write(content[:idx] + block)
print("patched")
PYEOF
python3 /usr/local/bin/idrive360-wazuh-command.py

# Infra health check (mounts, Tailscale/nas01 reachability, key services) -
# same command-wrapper pattern as the status check above, for the same
# reason (a stale NFS mount or a degraded tailscaled won't show up in a
# simple file tail). See MIGRATION.md's reboot-reliability section for the
# incident this exists to catch.
install -m 0755 /dev/stdin /usr/local/bin/wazuh-sands-bak01-health <<'HEALTHEOF'
#!/usr/bin/env bash
set -uo pipefail

NAS01_TS_IP=100.73.114.76

if systemctl is-active --quiet tailscaled; then TS_SVC=up; else TS_SVC=down; fi

if timeout 5 bash -c "echo > /dev/tcp/${NAS01_TS_IP}/22" 2>/dev/null; then
  NAS01_TCP=reachable
else
  NAS01_TCP=unreachable
fi

check_mount() {
  timeout 5 stat "$1" >/dev/null 2>&1 && echo ok || echo unresponsive
}
POOL_MOUNT=$(check_mount /pool)
MNT_MOUNT=$(check_mount /mnt)

if systemctl is-active --quiet idrive360cron; then IDRIVE_SVC=up; else IDRIVE_SVC=down; fi
if systemctl is-active --quiet borg-backup-idrive360.timer; then BORG_TIMER=up; else BORG_TIMER=down; fi

FAILED_UNITS=$(systemctl --failed --no-legend 2>/dev/null | wc -l)

echo "sands_bak01_health: tailscaled=${TS_SVC} nas01_tcp22=${NAS01_TCP} pool_mount=${POOL_MOUNT} mnt_mount=${MNT_MOUNT} idrive360cron=${IDRIVE_SVC} borg_timer=${BORG_TIMER} failed_units=${FAILED_UNITS}"
HEALTHEOF

install -m 0755 /dev/stdin /usr/local/bin/wazuh-health-command.py <<'PYEOF2'
#!/usr/bin/env python3
conf_path = "/var/ossec/etc/ossec.conf"
with open(conf_path) as f:
    content = f.read()

marker = "sands-bak01-health-localfile"
if marker in content:
    print("already present, skipping")
    raise SystemExit(0)

block = """  <!-- %s: infra health check (mounts, Tailscale, key services) -
       see /usr/local/bin/wazuh-sands-bak01-health. -->
    <localfile>
      <log_format>command</log_format>
      <command>/usr/local/bin/wazuh-sands-bak01-health</command>
      <alias>sands-bak01 infra health</alias>
      <frequency>300</frequency>
    </localfile>

</ossec_config>
""" % marker

idx = content.rfind("</ossec_config>")
with open(conf_path, "w") as f:
    f.write(content[:idx] + block)
print("patched")
PYEOF2
python3 /usr/local/bin/wazuh-health-command.py

# Borg backup staleness for /opt/IDrive360 - same command-wrapper pattern,
# mirroring modules/borg-backup.nix's wazuh-borg-status used by the rest of
# the fleet. nas01's own fleet-wide borg-status.service also logs this
# repo's staleness, but that's attributed to nas01's agent, not
# sands-bak01's - this is the sands-bak01-native equivalent (confirmed live
# 2026-09-29 this was the actual gap: nothing borg-related showed up under
# sands-bak01's own agent in Wazuh without it). Needs jq (step 1) and the
# borg-LAN key (step 13, already run by this point).
install -m 0755 /dev/stdin /usr/local/bin/wazuh-borg-status <<'BORGEOF'
#!/usr/bin/env bash
# BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK is needed because wazuh runs
# this as root, which has never accessed this repo before (only scott has)
# - borg treats that as an unknown repo and refuses without it. Confirmed
# live 2026-09-29. That confirmation prompt prints to stderr regardless,
# so stdout/stderr must stay separated (a `2>&1` merge on the happy path
# corrupts the parsed borg list output with the warning text - also
# confirmed live) - stderr only gets read back in on an actual failure.
set -euo pipefail

REPO="ssh://scott@192.168.10.20/pool/borg/sands-bak01"
STALE_HOURS=25
export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes
export BORG_RSH="ssh -i /home/scott/.ssh/id_ed25519_borg_lan -o StrictHostKeyChecking=accept-new"

if ! command -v borg &>/dev/null; then
    echo "borg_backup: status=ERROR repo=${REPO} error=borg_not_found"
    exit 0
fi

ERRFILE=$(mktemp)
trap "rm -f \"\$ERRFILE\"" EXIT

LAST=$(borg list --last 1 --format '{archive}|{start:%Y-%m-%dT%H:%M:%S}' "$REPO" 2>"$ERRFILE") || {
    ERR=$(head -1 "$ERRFILE" 2>/dev/null | tr -cs '[:alnum:]_.-' '_' | cut -c1-60)
    echo "borg_backup: status=ERROR repo=${REPO} error=${ERR}"
    exit 0
}

if [ -z "$LAST" ]; then
    echo "borg_backup: status=EMPTY repo=${REPO} error=no_archives"
    exit 0
fi

ARCHIVE=$(printf '%s' "$LAST" | cut -d'|' -f1)
START=$(printf '%s' "$LAST" | cut -d'|' -f2)

START_EPOCH=$(date -d "${START/T/ }" +%s 2>/dev/null) || START_EPOCH=0
AGE_H=$(( ($(date +%s) - START_EPOCH) / 3600 ))

INFO_JSON=$(borg info --json "${REPO}::${ARCHIVE}" 2>/dev/null) || INFO_JSON=""

DURATION="0"
ORIGINAL_SIZE="unknown"
COMPRESSED_SIZE="unknown"
DEDUPLICATED_SIZE="unknown"
if [ -n "$INFO_JSON" ]; then
    DURATION=$(jq -r '.archives[0].duration // 0 | floor' <<<"$INFO_JSON" 2>/dev/null || echo "0")
    ORIGINAL_SIZE=$(jq -r '.archives[0].stats.original_size // "unknown"' <<<"$INFO_JSON" 2>/dev/null || echo "unknown")
    COMPRESSED_SIZE=$(jq -r '.archives[0].stats.compressed_size // "unknown"' <<<"$INFO_JSON" 2>/dev/null || echo "unknown")
    DEDUPLICATED_SIZE=$(jq -r '.archives[0].stats.deduplicated_size // "unknown"' <<<"$INFO_JSON" 2>/dev/null || echo "unknown")
fi

if [[ "$ARCHIVE" == *.failed ]]; then
    echo "borg_backup: status=ERROR repo=${REPO} archive=${ARCHIVE} start=${START} duration=${DURATION}s age=${AGE_H}h original_size=${ORIGINAL_SIZE} compressed_size=${COMPRESSED_SIZE} deduplicated_size=${DEDUPLICATED_SIZE} error=archive_marked_failed"
    exit 0
fi

if [ "$AGE_H" -gt "$STALE_HOURS" ]; then
    STATUS=STALE
else
    STATUS=OK
fi

echo "borg_backup: status=${STATUS} repo=${REPO} archive=${ARCHIVE} start=${START} duration=${DURATION}s age=${AGE_H}h original_size=${ORIGINAL_SIZE} compressed_size=${COMPRESSED_SIZE} deduplicated_size=${DEDUPLICATED_SIZE}"
BORGEOF

install -m 0755 /dev/stdin /usr/local/bin/wazuh-borg-status-command.py <<'PYEOF3'
#!/usr/bin/env python3
conf_path = "/var/ossec/etc/ossec.conf"
with open(conf_path) as f:
    content = f.read()

marker = "sands-bak01-borg-status-localfile"
if marker in content:
    print("already present, skipping")
    raise SystemExit(0)

block = """  <!-- %s: borg backup staleness for /opt/IDrive360 -
       see /usr/local/bin/wazuh-borg-status. -->
    <localfile>
      <log_format>command</log_format>
      <command>/usr/local/bin/wazuh-borg-status</command>
      <alias>sands-bak01 borg backup status</alias>
      <frequency>3600</frequency>
    </localfile>

</ossec_config>
""" % marker

idx = content.rfind("</ossec_config>")
with open(conf_path, "w") as f:
    f.write(content[:idx] + block)
print("patched")
PYEOF3
python3 /usr/local/bin/wazuh-borg-status-command.py

# Allow command/full_command entries the manager pushes via shared
# agent.conf - default is disabled for security. Without this,
# logcollector logs "Remote commands are not accepted from the manager"
# and silently drops them.
grep -q "remote_commands" /var/ossec/etc/local_internal_options.conf || \
  printf '%s\n' "logcollector.remote_commands=1" "wazuh_command.remote_commands=1" \
    >> /var/ossec/etc/local_internal_options.conf

# SMART drive health for Wazuh (gap found and closed 2026-09-29 - see
# MIGRATION.md). Two mechanisms, mirroring the fleet-wide pattern in the
# nixos repo's modules/smart-monitor.nix, adapted for a non-NixOS host:
#
# 1. Real-time alert: Debian/Ubuntu's smartd ships with -M exec pointed at
#    /usr/share/smartmontools/smartd-runner, which fans out to any
#    executable dropped in /etc/smartmontools/run.d/ (same mechanism the
#    stock 10mail script uses) - no smartd.conf edit needed beyond adding
#    -a so smartd actually monitors full attribute tables, not just health
#    status. Confirmed live via `smartd -q onecheck` with a temporary
#    `-M test` directive.
# 2. Periodic poll: wazuh-smart-status (synced copy of
#    modules/smart-monitor-smart-status.sh / wazuh-tailscale's
#    config/wazuh_cluster/scripts/smart-status.sh) deployed to
#    /var/ossec/scripts/ and invoked hourly by the manager once this host's
#    agent is assigned to the "smart-monitor" group (manual step below -
#    can't be scripted from this host, same as the borg-LAN key trust).
sed -i 's|^DEVICESCAN -d removable|DEVICESCAN -a -d removable|' /etc/smartd.conf

install -m 0755 /dev/stdin /etc/smartmontools/run.d/20wazuh-smart-alert <<'SMARTDALERTEOF'
#!/usr/bin/env bash
LOG=/var/log/smartd-alerts.log
echo "$(date '+%b %d %H:%M:%S') $(hostname) smartd: ALERT device=${SMARTD_DEVICE:-unknown} type=${SMARTD_FAILTYPE:-unknown} msg=${SMARTD_MESSAGE:-}" >> "$LOG"
SMARTDALERTEOF
touch /var/log/smartd-alerts.log
chmod 644 /var/log/smartd-alerts.log
systemctl restart smartmontools

mkdir -p /var/ossec/scripts
chown root:wazuh /var/ossec/scripts
chmod 750 /var/ossec/scripts
install -o root -g wazuh -m 0750 /dev/stdin /var/ossec/scripts/wazuh-smart-status <<'SMARTSTATUSEOF'
#!/usr/bin/env bash
# Fleet-wide SMART health poller - synced copy from wazuh-tailscale's
# config/wazuh_cluster/scripts/smart-status.sh / nixos's
# modules/smart-monitor-smart-status.sh, deployed here manually since
# sands-bak01 is plain Ubuntu, not NixOS (see MIGRATION.md). Invoked by the
# Wazuh manager as a command localfile via the "smart-monitor" agent group.
#
# Emits one 'smart_device: ...' line per physical drive from `smartctl
# --json`. Unifies ATA and NVMe into one schema:
#   - health:        smart_status.passed
#   - reallocated:   ATA attribute 5 (Reallocated_Sector_Ct) raw value, else 0
#   - pending:       ATA attribute 197 (Current_Pending_Sector) raw value, else 0
#   - media_errors:  NVMe nvme_smart_health_information_log.media_errors, else 0
#   - temp_c:        temperature.current, else 0
#
# Per-drive smartctl calls run in parallel - a fleet host with more drives
# hit Wazuh command-localfile's ~5s execution timeout running sequentially.
#
# Requires: smartctl (smartmontools), jq. Must run as root.
set -uo pipefail

poll_device() {
  local path="$1"
  local json passed health reallocated pending media_errors temp_c

  json=$(smartctl -H -A --json=c "$path" 2>/dev/null)
  passed=$(echo "$json" | jq -r '.smart_status.passed // empty' 2>/dev/null)
  if [ -z "$passed" ]; then
    return
  fi

  health="FAILED"
  [ "$passed" = "true" ] && health="PASSED"

  reallocated=$(echo "$json" | jq -r '[.ata_smart_attributes.table[]? | select(.id == 5) | .raw.value] | first // 0')
  pending=$(echo "$json" | jq -r '[.ata_smart_attributes.table[]? | select(.id == 197) | .raw.value] | first // 0')
  media_errors=$(echo "$json" | jq -r '.nvme_smart_health_information_log.media_errors // 0')
  temp_c=$(echo "$json" | jq -r '.temperature.current // 0')

  echo "smart_device: device=${path} health=${health} reallocated=${reallocated} pending=${pending} media_errors=${media_errors} temp_c=${temp_c}"
}

for dev in $(lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2 == "disk" {print $1}'); do
  poll_device "/dev/${dev}" &
done
wait
SMARTSTATUSEOF

install -m 0755 /dev/stdin /usr/local/bin/wazuh-smart-alerts-command.py <<'PYEOF4'
#!/usr/bin/env python3
conf_path = "/var/ossec/etc/ossec.conf"
with open(conf_path) as f:
    content = f.read()

marker = "sands-bak01-smartd-alerts-localfile"
if marker in content:
    print("already present, skipping")
    raise SystemExit(0)

block = """  <!-- %s: real-time SMART failure/attribute-change alerts from smartd
       (fed via /etc/smartmontools/run.d/20wazuh-smart-alert). Periodic
       SMART poll is separate - via the smart-monitor Wazuh agent group,
       see /var/ossec/scripts/wazuh-smart-status. -->
    <localfile>
      <log_format>syslog</log_format>
      <location>/var/log/smartd-alerts.log</location>
    </localfile>

</ossec_config>
""" % marker

idx = content.rfind("</ossec_config>")
with open(conf_path, "w") as f:
    f.write(content[:idx] + block)
print("patched")
PYEOF4
python3 /usr/local/bin/wazuh-smart-alerts-command.py

# Fleet-wide disk usage poller (gap found and closed 2026-09-29 - see
# MIGRATION.md). Unlike SMART/ZFS, this needs no agent group assignment -
# it's already wired into the manager's shared/default/agent.conf, which
# every agent gets automatically. The command localfile was registered on
# this host from first enrollment (part of the "default" group everyone
# joins), but silently failed every 30 minutes ("command not found") until
# the script itself was deployed here - Wazuh's command-localfile execution
# doesn't surface that failure anywhere visible on the dashboard, so it went
# unnoticed until a manual check. Synced copy of
# modules/disk-usage-monitor-disk-usage-status.sh / wazuh-tailscale's
# config/wazuh_cluster/scripts/disk-usage-status.sh - same convention as
# wazuh-smart-status above, no ossec.conf edit needed here.
mkdir -p /var/ossec/scripts
chown root:wazuh /var/ossec/scripts
chmod 750 /var/ossec/scripts
install -o root -g wazuh -m 0750 /dev/stdin /var/ossec/scripts/wazuh-disk-usage-status <<'DISKUSAGEEOF'
#!/usr/bin/env bash
# Fleet-wide disk usage poller - synced copy from wazuh-tailscale's
# config/wazuh_cluster/scripts/disk-usage-status.sh / nixos's
# modules/disk-usage-monitor-disk-usage-status.sh, deployed here manually
# since sands-bak01 is plain Ubuntu, not NixOS (see MIGRATION.md). Invoked
# fleet-wide via the "default" Wazuh agent group (shared/default/agent.conf)
# - no group assignment needed, unlike SMART/ZFS.
#
# Emits two kinds of structured line:
#   disk_usage:        one per real filesystem (per-mount detail)
#   disk_usage_total:  one per host (single "how full is this machine" figure)
#
# status (ok/warning/critical) is computed here, not in Wazuh rules.
# Pseudo/virtual filesystems are excluded - not meaningful "disk usage".
#
# Requires GNU coreutils df (-T, -B1).
set -uo pipefail

WARN_PCT=85
CRIT_PCT=95

status_for_pcent() {
  local pcent="$1"
  if [ "$pcent" -ge "$CRIT_PCT" ]; then
    echo critical
  elif [ "$pcent" -ge "$WARN_PCT" ]; then
    echo warning
  else
    echo ok
  fi
}

EXCLUDE_TYPES='^(tmpfs|devtmpfs|overlay|squashfs|proc|sysfs|cgroup|cgroup2|nsfs|devpts|mqueue|hugetlbfs|efivarfs|debugfs|tracefs|configfs|binfmt_misc|autofs|rpc_pipefs|ramfs)$'

df -PT -B1 2>/dev/null | tail -n +2 | while read -r device fstype size used avail pcent mount; do
  [[ "$fstype" =~ $EXCLUDE_TYPES ]] && continue

  pcent_num="${pcent%\%}"
  status=$(status_for_pcent "$pcent_num")

  mount_safe=$(echo "$mount" | tr ' ' '_')
  echo "disk_usage: mount=${mount_safe} device=${device} fstype=${fstype} size_bytes=${size} used_bytes=${used} avail_bytes=${avail} pcent_used=${pcent_num} status=${status}"
done

read -r local_used_kb local_size_kb local_avail_kb <<<"$(df -kP -l 2>/dev/null | awk 'NR>1 && $1 ~ /^\/dev\//{u+=$3;s+=$2;a+=$4} END{print u+0, s+0, a+0}')"

zfs_used_kb=0
zfs_size_kb=0
zfs_avail_kb=0
if command -v zpool >/dev/null 2>&1 && [ -n "$(zpool list -H 2>/dev/null)" ]; then
  read -r zfs_used_kb zfs_size_kb zfs_avail_kb <<<"$(zpool list -Hp -o alloc,size,free 2>/dev/null | awk '{u+=$1;s+=$2;a+=$3} END{printf "%d %d %d\n", u/1024, s/1024, a/1024}')"
fi

total_used_kb=$(( ${local_used_kb:-0} + ${zfs_used_kb:-0} ))
total_size_kb=$(( ${local_size_kb:-0} + ${zfs_size_kb:-0} ))
total_avail_kb=$(( ${local_avail_kb:-0} + ${zfs_avail_kb:-0} ))

if [ "$total_size_kb" -gt 0 ]; then
  total_pcent=$(( total_used_kb * 100 / total_size_kb ))
  total_status=$(status_for_pcent "$total_pcent")
  echo "disk_usage_total: size_bytes=$((total_size_kb * 1024)) used_bytes=$((total_used_kb * 1024)) avail_bytes=$((total_avail_kb * 1024)) pcent_used=${total_pcent} status=${total_status}"
fi
DISKUSAGEEOF

echo "=== [15/19] Tailscale self-heal timer ==="
# 2026-11-30 rework, after a 23h outage: the old check only tried nas01, so
# nas01 shutting down (UPS install, 2026-11-29 16:23) looked like a Tailscale
# failure; the restarted tailscaled hung creating tailscale0 while the hard
# NFS mounts were wedged, and the 5-min restart killed every new instance
# before it connected (266 starts) until a manual reboot. Now: broken only if
# no peer (nas01, vm02, vm01) answers; a tailscaled younger than 15 min is
# left alone; 30 min with no peer reboots the box (at most every 6 h), since
# it has no console and no LAN SSH. /pool and /mnt are also soft mounts now
# (step 10).
#
# This host is headless/unattended by design (set-it-and-forget-it) - the
# tailscaled boot-ordering fix (step 4) addresses the one root cause found
# so far, but this catches any *other* reason tailscale ever goes stale,
# automatically, instead of waiting for someone to notice. Checks real TCP
# reachability to nas01, not `tailscale ping` - confirmed live (2026-09-25)
# that a WireGuard-level ping can succeed while TCP is still broken.
#
# Also clears stale "failed" mount-unit states: confirmed live that an
# automount attempt can hit "access denied by server" on its very first
# try at boot, then succeed cleanly on the next access - the mount itself
# recovers on its own, but systemd leaves the unit marked failed, which
# then shows up as a false alarm in the Wazuh health check. Only clears
# it if the path is actually responsive right now; a genuinely broken
# mount stays reported as failed.
install -m 0755 /dev/stdin /usr/local/bin/tailscale-selfheal.sh <<'SELFHEALEOF'
#!/usr/bin/env bash
set -u

# Tailscale peers whose tailscaled answers TCP/22 (Tailscale SSH): nas01,
# vm02 (was log01, same IP), vm01. Tailscale counts as broken only when NONE answer: nas01 alone
# being down (2026-11-29: shut down for the UPS install) is not a Tailscale
# problem, and restarting tailscaled for it is what started the 23h outage.
NAS01_TS_IP=100.73.114.76
PEERS=("$NAS01_TS_IP" 100.79.207.54 100.84.68.105)
STATE=/var/lib/tailscale-selfheal
STARTUP_GRACE=900          # never kill a tailscaled started <15 min ago
REBOOT_AFTER=1800          # no peer for 30 min despite restarts -> reboot
REBOOT_MIN_INTERVAL=21600  # at most one self-heal reboot per 6 h

mkdir -p "$STATE"
now=$(date +%s)
reach() { timeout 5 bash -c "echo > /dev/tcp/$1/22" 2>/dev/null; }
any_peer() { local p; for p in "${PEERS[@]}"; do reach "$p" && return 0; done; return 1; }

if any_peer; then
  if [ -f "$STATE/down-since" ]; then
    logger -t tailscale-selfheal "tailscale recovered (a peer answers again)"
    rm -f "$STATE/down-since"
  fi
  reach "$NAS01_TS_IP" || logger -t tailscale-selfheal \
    "nas01 unreachable but other peers answer - nas01 is down, not tailscale; not restarting"
else
  [ -f "$STATE/down-since" ] || echo "$now" > "$STATE/down-since"
  down_for=$(( now - $(cat "$STATE/down-since") ))
  started=$(date -d "$(systemctl show -p ActiveEnterTimestamp --value tailscaled)" +%s 2>/dev/null || echo 0)
  since_start=$(( now - started ))

  if [ "$down_for" -ge "$REBOOT_AFTER" ]; then
    last_reboot=$(cat "$STATE/last-reboot" 2>/dev/null || echo 0)
    if [ $(( now - last_reboot )) -ge "$REBOOT_MIN_INTERVAL" ]; then
      logger -t tailscale-selfheal -p daemon.crit \
        "no tailscale peer reachable for ${down_for}s despite restarts - rebooting"
      echo "$now" > "$STATE/last-reboot"
      rm -f "$STATE/down-since"
      systemctl reboot
      exit 0
    fi
    logger -t tailscale-selfheal \
      "no tailscale peer reachable for ${down_for}s; reboot suppressed (last self-heal reboot $(( now - last_reboot ))s ago)"
  fi

  if [ "$since_start" -lt "$STARTUP_GRACE" ]; then
    # 2026-11-29: each restarted tailscaled hung creating tailscale0 while the
    # hard NFS mounts to nas01 were wedged, and the old 5-min restart killed
    # every one before it finished (266 starts, none connected).
    logger -t tailscale-selfheal \
      "no tailscale peer reachable, but tailscaled started ${since_start}s ago - waiting"
  else
    logger -t tailscale-selfheal "no tailscale peer reachable (${down_for}s) - restarting tailscaled"
    systemctl restart tailscaled
  fi
fi

declare -A MOUNT_PATHS=(
  [pool.mount]=/pool
  [mnt.mount]=/mnt
)
# nas01 answers but a mount doesn't (e.g. a mount left stale across a nas01
# reboot): lazily unmount just the NFS layer and let the automount remount it
# on the next access. Only when findmnt shows an nfs mount there, never the
# autofs point under it (unmounting that disables the automount). Still bad
# 30 min later -> same reboot path as tailscale. Added 2026-11-30 instead of
# a check run from nas01, which only reaches this box over Tailscale for
# routine jobs (LAN SSH, step 19, is a manual fallback).
mounts_ok=1
if reach "$NAS01_TS_IP"; then
  for unit in "${!MOUNT_PATHS[@]}"; do
    path="${MOUNT_PATHS[$unit]}"
    timeout -s KILL 5 stat "$path/." >/dev/null 2>&1 && continue
    if findmnt -n -t nfs,nfs4 --mountpoint "$path" >/dev/null; then
      logger -t tailscale-selfheal "$path unresponsive while nas01 answers - lazy-unmounting the stale NFS mount"
      umount -l "$path"
    fi
    systemctl reset-failed "$unit" 2>/dev/null
    if timeout -s KILL 15 stat "$path/." >/dev/null 2>&1; then
      logger -t tailscale-selfheal "$path remounted and responsive"
    else
      logger -t tailscale-selfheal "$path still unresponsive after remount - needs attention"
      mounts_ok=0
    fi
  done
else
  # nas01 down: nothing to fix here; soft mounts fail fast until it's back.
  for unit in "${!MOUNT_PATHS[@]}"; do
    systemctl is-failed --quiet "$unit" && \
      logger -t tailscale-selfheal "$unit failed while nas01 is unreachable - will retry when it's back"
  done
fi

if [ "$mounts_ok" = 1 ]; then
  rm -f "$STATE/mounts-bad-since"
else
  [ -f "$STATE/mounts-bad-since" ] || echo "$now" > "$STATE/mounts-bad-since"
  bad_for=$(( now - $(cat "$STATE/mounts-bad-since") ))
  last_reboot=$(cat "$STATE/last-reboot" 2>/dev/null || echo 0)
  if [ "$bad_for" -ge "$REBOOT_AFTER" ] && [ $(( now - last_reboot )) -ge "$REBOOT_MIN_INTERVAL" ]; then
    logger -t tailscale-selfheal -p daemon.crit \
      "NFS mounts from nas01 unusable for ${bad_for}s while nas01 answers - rebooting"
    echo "$now" > "$STATE/last-reboot"
    rm -f "$STATE/mounts-bad-since"
    systemctl reboot
  fi
fi
SELFHEALEOF
cat > /etc/systemd/system/tailscale-selfheal.service <<'EOF'
[Unit]
Description=Check Tailscale reachability to nas01, restart tailscaled if broken
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/tailscale-selfheal.sh
EOF
cat > /etc/systemd/system/tailscale-selfheal.timer <<'EOF'
[Unit]
Description=Periodic Tailscale reachability check

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now tailscale-selfheal.timer

echo "=== [16/19] tmux + ghostty terminfo ==="
# Ghostty was added fleet-wide as the daily-driver terminal (see
# modules/daily-driver.nix in this repo) - NixOS hosts get its terminfo
# entry for free via environment.enableAllTerminfo (modules/common.nix),
# so tmux there doesn't reject the TERM=xterm-ghostty forwarded over SSH.
# sands-bak01 is plain Ubuntu, so it never got that: SSHing in from a
# ghostty window and starting tmux hit tmux's "open terminal failed:
# missing or unsuitable term" (confirmed live 2026-10-28, since Ubuntu's
# ncurses-term package doesn't ship ghostty's entry). Installed system-wide
# (not just ~scott/.terminfo) so it also covers the root shell. Reconstructed
# via `infocmp -x xterm-ghostty` on nas01 (a NixOS host that already has it)
# rather than built from ghostty source - avoids needing a C toolchain here.
tic -x -o /usr/share/terminfo /dev/stdin <<'TERMINFOEOF'
xterm-ghostty|ghostty|Ghostty,
	am, bce, ccc, hs, km, mc5i, mir, msgr, npc, xenl, AX, Su, Tc, XT, fullkbd,
	colors#0x100, cols#80, it#8, lines#24, pairs#0x7fff,
	acsc=++\,\,--..00``aaffgghhiijjkkllmmnnooppqqrrssttuuvvwwxxyyzz{{||}}~~,
	bel=^G, blink=\E[5m, bold=\E[1m, cbt=\E[Z, civis=\E[?25l,
	clear=\E[H\E[2J, cnorm=\E[?12l\E[?25h, cr=\r,
	csr=\E[%i%p1%d;%p2%dr, cub=\E[%p1%dD, cub1=^H,
	cud=\E[%p1%dB, cud1=\n, cuf=\E[%p1%dC, cuf1=\E[C,
	cup=\E[%i%p1%d;%p2%dH, cuu=\E[%p1%dA, cuu1=\E[A,
	cvvis=\E[?12;25h, dch=\E[%p1%dP, dch1=\E[P, dim=\E[2m,
	dl=\E[%p1%dM, dl1=\E[M, dsl=\E]2;\007, ech=\E[%p1%dX,
	ed=\E[J, el=\E[K, el1=\E[1K, flash=\E[?5h$<100/>\E[?5l,
	fsl=^G, home=\E[H, hpa=\E[%i%p1%dG, ht=^I, hts=\EH,
	ich=\E[%p1%d@, ich1=\E[@, il=\E[%p1%dL, il1=\E[L, ind=\n,
	indn=\E[%p1%dS,
	initc=\E]4;%p1%d;rgb:%p2%{255}%*%{1000}%/%2.2X/%p3%{255}%*%{1000}%/%2.2X/%p4%{255}%*%{1000}%/%2.2X\E\\,
	invis=\E[8m, kDC=\E[3;2~, kEND=\E[1;2F, kHOM=\E[1;2H,
	kIC=\E[2;2~, kLFT=\E[1;2D, kNXT=\E[6;2~, kPRV=\E[5;2~,
	kRIT=\E[1;2C, kbs=^?, kcbt=\E[Z, kcub1=\EOD, kcud1=\EOB,
	kcuf1=\EOC, kcuu1=\EOA, kdch1=\E[3~, kend=\EOF, kent=\EOM,
	kf1=\EOP, kf10=\E[21~, kf11=\E[23~, kf12=\E[24~,
	kf13=\E[1;2P, kf14=\E[1;2Q, kf15=\E[1;2R, kf16=\E[1;2S,
	kf17=\E[15;2~, kf18=\E[17;2~, kf19=\E[18;2~, kf2=\EOQ,
	kf20=\E[19;2~, kf21=\E[20;2~, kf22=\E[21;2~,
	kf23=\E[23;2~, kf24=\E[24;2~, kf25=\E[1;5P, kf26=\E[1;5Q,
	kf27=\E[1;5R, kf28=\E[1;5S, kf29=\E[15;5~, kf3=\EOR,
	kf30=\E[17;5~, kf31=\E[18;5~, kf32=\E[19;5~,
	kf33=\E[20;5~, kf34=\E[21;5~, kf35=\E[23;5~,
	kf36=\E[24;5~, kf37=\E[1;6P, kf38=\E[1;6Q, kf39=\E[1;6R,
	kf4=\EOS, kf40=\E[1;6S, kf41=\E[15;6~, kf42=\E[17;6~,
	kf43=\E[18;6~, kf44=\E[19;6~, kf45=\E[20;6~,
	kf46=\E[21;6~, kf47=\E[23;6~, kf48=\E[24;6~,
	kf49=\E[1;3P, kf5=\E[15~, kf50=\E[1;3Q, kf51=\E[1;3R,
	kf52=\E[1;3S, kf53=\E[15;3~, kf54=\E[17;3~,
	kf55=\E[18;3~, kf56=\E[19;3~, kf57=\E[20;3~,
	kf58=\E[21;3~, kf59=\E[23;3~, kf6=\E[17~, kf60=\E[24;3~,
	kf61=\E[1;4P, kf62=\E[1;4Q, kf63=\E[1;4R, kf7=\E[18~,
	kf8=\E[19~, kf9=\E[20~, khome=\EOH, kich1=\E[2~,
	kind=\E[1;2B, kmous=\E[<, knp=\E[6~, kpp=\E[5~,
	kri=\E[1;2A, oc=\E]104\007, op=\E[39;49m, rc=\E8,
	rep=%p1%c\E[%p2%{1}%-%db, rev=\E[7m, ri=\EM,
	rin=\E[%p1%dT, ritm=\E[23m, rmacs=\E(B, rmam=\E[?7l,
	rmcup=\E[?1049l, rmir=\E[4l, rmkx=\E[?1l\E>, rmso=\E[27m,
	rmul=\E[24m, rs1=\E]\E\\\Ec, sc=\E7,
	setab=\E[%?%p1%{8}%<%t4%p1%d%e%p1%{16}%<%t10%p1%{8}%-%d%e48;5;%p1%d%;m,
	setaf=\E[%?%p1%{8}%<%t3%p1%d%e%p1%{16}%<%t9%p1%{8}%-%d%e38;5;%p1%d%;m,
	sgr=%?%p9%t\E(0%e\E(B%;\E[0%?%p6%t;1%;%?%p5%t;2%;%?%p2%t;4%;%?%p1%p3%|%t;7%;%?%p4%t;5%;%?%p7%t;8%;m,
	sgr0=\E(B\E[m, sitm=\E[3m, smacs=\E(0, smam=\E[?7h,
	smcup=\E[?1049h, smir=\E[4h, smkx=\E[?1h\E=, smso=\E[7m,
	smul=\E[4m, tbc=\E[3g, tsl=\E]2;, u6=\E[%i%d;%dR, u7=\E[6n,
	u8=\E[?%[;0123456789]c, u9=\E[c, vpa=\E[%i%p1%dd,
	BD=\E[?2004l, BE=\E[?2004h, Clmg=\E[s,
	Cmg=\E[%i%p1%d;%p2%ds, Dsmg=\E[?69l, E3=\E[3J,
	Enmg=\E[?69h, Ms=\E]52;%p1%s;%p2%s\007, PE=\E[201~,
	PS=\E[200~, RV=\E[>c, Se=\E[2 q,
	Setulc=\E[58:2::%p1%{65536}%/%d:%p1%{256}%/%{255}%&%d:%p1%{255}%&%d%;m,
	Smulx=\E[4:%p1%dm, Ss=\E[%p1%d q,
	Sync=\E[?2026%?%p1%{1}%-%tl%eh%;,
	XM=\E[?1006;1000%?%p1%{1}%=%th%el%;, XR=\E[>0q,
	fd=\E[?1004l, fe=\E[?1004h, kDC3=\E[3;3~, kDC4=\E[3;4~,
	kDC5=\E[3;5~, kDC6=\E[3;6~, kDC7=\E[3;7~, kDN=\E[1;2B,
	kDN3=\E[1;3B, kDN4=\E[1;4B, kDN5=\E[1;5B, kDN6=\E[1;6B,
	kDN7=\E[1;7B, kEND3=\E[1;3F, kEND4=\E[1;4F,
	kEND5=\E[1;5F, kEND6=\E[1;6F, kEND7=\E[1;7F,
	kHOM3=\E[1;3H, kHOM4=\E[1;4H, kHOM5=\E[1;5H,
	kHOM6=\E[1;6H, kHOM7=\E[1;7H, kIC3=\E[2;3~, kIC4=\E[2;4~,
	kIC5=\E[2;5~, kIC6=\E[2;6~, kIC7=\E[2;7~, kLFT3=\E[1;3D,
	kLFT4=\E[1;4D, kLFT5=\E[1;5D, kLFT6=\E[1;6D,
	kLFT7=\E[1;7D, kNXT3=\E[6;3~, kNXT4=\E[6;4~,
	kNXT5=\E[6;5~, kNXT6=\E[6;6~, kNXT7=\E[6;7~,
	kPRV3=\E[5;3~, kPRV4=\E[5;4~, kPRV5=\E[5;5~,
	kPRV6=\E[5;6~, kPRV7=\E[5;7~, kRIT3=\E[1;3C,
	kRIT4=\E[1;4C, kRIT5=\E[1;5C, kRIT6=\E[1;6C,
	kRIT7=\E[1;7C, kUP=\E[1;2A, kUP3=\E[1;3A, kUP4=\E[1;4A,
	kUP5=\E[1;5A, kUP6=\E[1;6A, kUP7=\E[1;7A, kxIN=\E[I,
	kxOUT=\E[O, rmxx=\E[29m, rv=\E\\[[0-9]+;[0-9]+;[0-9]+c,
	setrgbb=\E[48:2:%p1%d:%p2%d:%p3%dm,
	setrgbf=\E[38:2:%p1%d:%p2%d:%p3%dm, smxx=\E[9m,
	xm=\E[<%i%p3%d;%p1%d;%p2%d;%?%p4%tM%em%;,
	xr=\EP>\\|[ -~]+a\E\\,
TERMINFOEOF

# ~/.tmux.conf - manual equivalent of modules/common.nix's home-manager
# programs.tmux block (vi keys, 24h clock, mouse on, 1-indexed panes/windows,
# status bar styling, vi-style pane nav), since this host can't import that
# module directly. default-terminal is deliberately still screen-256color
# (not xterm-ghostty) - that's the TERM tmux hands to programs *inside* its
# panes, unrelated to the outer-client terminfo problem above, and
# screen-256color is what every other fleet host's tmux.conf also uses.
install -o scott -g scott -m 0644 /dev/stdin "$SCOTT_HOME/.tmux.conf" <<'TMUXCONFEOF'
set -g mode-keys vi
set -g clock-mode-style 24
set -g history-limit 10000

# Enable mouse support
set -g mouse on

# Start windows and panes at 1, not 0
set -g base-index 1
setw -g pane-base-index 1

# Renumber windows when one is closed
set -g renumber-windows on

# Better colors
set -g default-terminal "screen-256color"
set -ga terminal-overrides ",*256col*:Tc"

# Status bar styling
set -g status-style 'bg=#333333 fg=#ffffff'
set -g status-left-length 40
set -g status-right '%H:%M %d-%b-%y'

# Easy splits with | and -
bind | split-window -h -c "#{pane_current_path}"
bind - split-window -v -c "#{pane_current_path}"

# Vim-style pane navigation
bind h select-pane -L
bind j select-pane -D
bind k select-pane -U
bind l select-pane -R
TMUXCONFEOF

echo "=== [17/19] Shutdown listener (HA closet high-temp automation) ==="
# Hand-reimplemented equivalent of modules/shutdown-listener.nix (nas01/vm01/
# vm02) since this host has no flake target. HA Green's Core container has
# no SSH client and sits on a different VLAN, so HA reaches this listener
# over Tailscale instead - a plain HTTP POST with a bearer token triggers a
# graceful poweroff. Unlike the NixOS hosts (firewalled per-interface via
# networking.firewall), this host has no firewall active at all and this
# script isn't introducing one (risk of a botched default-deny locking out
# SSH on a remote backup box) - so the listener binds directly to this
# host's Tailscale IP instead of 0.0.0.0, which is unreachable from the LAN
# side by construction.
#
# Also doubles as a status mirror: HA pushes the closet temp to /status on
# every sensor update, written to a local file - check it directly on this
# host via `closet-status`, no HA round-trip needed.
SHUTDOWN_LISTENER_PORT=9090
install -d -m 0755 /opt/shutdown-listener
install -o root -g root -m 0644 /dev/stdin /opt/shutdown-listener/listener.py <<'LISTENEREOF'
import sys, hmac, json, os, time, subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

bind_ip = sys.argv[1]
port = int(sys.argv[2])
token = open(sys.argv[3]).read().strip()
status_path = sys.argv[4]

class Handler(BaseHTTPRequestHandler):
    def _authed(self):
        supplied = self.headers.get("Authorization", "").removeprefix("Bearer ")
        return hmac.compare_digest(supplied, token)

    def do_POST(self):
        if not self._authed():
            self.send_response(403)
            self.end_headers()
            return

        if self.path == "/shutdown":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"shutting down\n")
            # Delay so this HTTP response actually reaches the caller
            # before the host goes down, instead of the connection just
            # dying.
            subprocess.Popen(["systemd-run", "--on-active=2s", "systemctl", "poweroff"])
        elif self.path == "/status":
            length = int(self.headers.get("Content-Length", 0))
            try:
                payload = json.loads(self.rfile.read(length))
            except ValueError:
                self.send_response(400)
                self.end_headers()
                return
            payload["received_at"] = int(time.time())
            tmp = status_path + ".tmp"
            with open(tmp, "w") as f:
                json.dump(payload, f)
            os.replace(tmp, status_path)
            self.send_response(200)
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

ThreadingHTTPServer((bind_ip, port), Handler).serve_forever()
LISTENEREOF

touch /opt/shutdown-listener/status.json
chmod 644 /opt/shutdown-listener/status.json

install -o root -g root -m 0755 /dev/stdin /opt/shutdown-listener/run.sh <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Resolved at start, not baked in - Tailscale brings the interface up after
# boot, and this avoids hardcoding an IP that could change.
BIND_IP=\$(tailscale ip -4)
exec /usr/bin/python3 /opt/shutdown-listener/listener.py "\$BIND_IP" $SHUTDOWN_LISTENER_PORT /opt/shutdown-listener/token /opt/shutdown-listener/status.json
EOF

install -o root -g root -m 0755 /dev/stdin /usr/local/bin/closet-status <<'CLOSETSTATUSEOF'
#!/usr/bin/env python3
import json, sys, time

try:
    with open("/opt/shutdown-listener/status.json") as f:
        data = json.load(f)
except (FileNotFoundError, ValueError):
    print("No closet status received from HA yet.")
    sys.exit(0)

age = int(time.time()) - data.get("received_at", 0)
temp = data.get("temp")
flag = " - ABOVE SHUTDOWN THRESHOLD" if data.get("above_threshold") else ""
print(f"Closet temp: {temp}F (updated {age}s ago){flag}")
CLOSETSTATUSEOF

# Token file installed empty - needs the real secret written by hand, same
# reasoning as the Wazuh password/borg key manual steps below.
touch /opt/shutdown-listener/token
chmod 600 /opt/shutdown-listener/token

cat > /etc/systemd/system/shutdown-listener.service <<EOF
[Unit]
Description=Authenticated remote-shutdown listener (Tailscale-only)
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
ExecStart=/opt/shutdown-listener/run.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable shutdown-listener.service
# Not started yet - the token file is still empty (manual step 6 below), so
# starting it now would just mean every request fails to authenticate until
# the real token is written anyway. Enabled so it comes up on next reboot
# once the token's in place.

echo "=== [18/19] NUT client (closet UPS, vm01 is the server) ==="
# upsmon secondary, same as modules/nut-client.nix on the NixOS hosts: on low
# battery vm01 raises FSD, this box shuts down and logs out, vm01 (a laptop)
# stays up and has the UPS cut its outlets once nas01 is down. Server moved
# back from nas01 to vm01 2026-12-03. Tailscale IP for the same
# DNS-at-a-bad-moment reason as the NFS mounts. The password is the sops
# secret nut/secondary_password in the nixos repo; pass it in as
#   sudo NUT_SECONDARY_PASSWORD=... bash setup.sh
# (on latitude: sops -d --extract '["nut"]["secondary_password"]' secrets/secrets.yaml).
# A re-run without it keeps the password already in upsmon.conf.
apt-get install -y nut-client
VM01_TS_IP=100.84.68.105
NUT_PW="${NUT_SECONDARY_PASSWORD:-}"
if [ -z "$NUT_PW" ] && [ -f /etc/nut/upsmon.conf ]; then
  NUT_PW=$(awk '/^MONITOR closet@/ {print $5}' /etc/nut/upsmon.conf)
fi
if [ -z "$NUT_PW" ]; then
  echo "WARNING: NUT_SECONDARY_PASSWORD not set and no existing upsmon.conf;" >&2
  echo "         NUT client NOT configured. Re-run with it set." >&2
else
  echo "MODE=netclient" > /etc/nut/nut.conf
  install -m 0640 -o root -g nut /dev/null /etc/nut/upsmon.conf
  # No POWERDOWNFLAG: only the primary (vm01) may tell the UPS to cut power.
  # DEADTIME 90: see modules/nut-client.nix.
  printf '%s\n' \
    "MONITOR closet@${VM01_TS_IP} 1 secondary ${NUT_PW} secondary" \
    "MINSUPPLIES 1" \
    "DEADTIME 90" \
    'SHUTDOWNCMD "/sbin/shutdown -h now"' \
    > /etc/nut/upsmon.conf
  systemctl enable nut-monitor.service
  systemctl restart nut-monitor.service
fi

echo "=== [19/19] LAN SSH fallback (from nas01 only) ==="
# Emergency way in when this box's Tailscale is broken (2026-11-29: tailscaled
# wedged for 23h and nothing could reach the box until a physical reboot).
# Path: `tailscale ssh nas01`, then `ssh bak01-lan` (nas01's alias, see
# hosts/nas01/default.nix; the private key is sops ssh/bak01_lan on nas01).
# Both hosts are on VLAN 10; this box has a dnsmasq reservation on OPNsense
# at 192.168.10.24 (MAC c4:65:16:a8:18:5b, set 2026-11-30).
#
# sshd listens on all addresses: tailscaled answers port 22 on the tailnet IP
# itself (Tailscale SSH), and binding only 192.168.10.24 would race DHCP at
# boot. Access is limited twice instead: AllowUsers only accepts scott coming
# from nas01's LAN IP, and the one authorized key carries from="${NAS01_LAN_IP}".
# Keys only, no root, no forwarding. Nothing is opened on the WAN side.
apt-get install -y openssh-server
cat > /etc/ssh/sshd_config.d/10-lan-fallback.conf <<SSHD
# Managed by nixos repo hosts/sands-bak01/setup.sh (step 19). The first value
# wins in sshd, and this file sorts before Ubuntu's 50-cloud-init.conf.
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthenticationMethods publickey
AllowUsers scott@${NAS01_LAN_IP}
AllowTcpForwarding no
AllowAgentForwarding no
X11Forwarding no
SSHD
LAN_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPZy9tCAtvr53Mk8sEyikNvNnUtaisiOXHz7sa/+CayL scott@nas01->sands-bak01 LAN fallback'
install -d -m 0700 -o scott -g scott "$SCOTT_HOME/.ssh"
touch "$SCOTT_HOME/.ssh/authorized_keys"
grep -qF "${LAN_KEY#ssh-ed25519 }" "$SCOTT_HOME/.ssh/authorized_keys" || \
  echo "from=\"${NAS01_LAN_IP}\",restrict,pty $LAN_KEY" >> "$SCOTT_HOME/.ssh/authorized_keys"
chown scott:scott "$SCOTT_HOME/.ssh/authorized_keys"
chmod 0600 "$SCOTT_HOME/.ssh/authorized_keys"
install -d -m 0755 /run/sshd   # sshd -t needs it; the service makes it at start
sshd -t
# Plain ssh.service instead of Ubuntu 24.04+'s socket activation: one fewer
# layer to go wrong on the day this is needed.
systemctl disable --now ssh.socket 2>/dev/null || true
systemctl enable ssh.service
systemctl restart ssh.service

echo ""
echo "=== Automated steps done. Manual steps remaining: ==="
echo ""
echo "1. IDrive360 client (no stable download URL - signed link expires,"
echo "   can't be scripted):"
echo "     a. Get the DEB download link from the IDrive360 web console"
echo "     b. wget -P ~ '<DEB-URL>'"
echo "     c. sudo apt install -y ~/IDrive360_*.deb"
echo "     d. The installer drops ~/.config/autostart/idrive360client.desktop"
echo "        which launches its own GUI --hidden on login. Set it to NOT"
echo "        launch there - idrive360-xpra.service (already installed above,"
echo "        just not yet enabled) must be the ONLY thing that ever starts"
echo "        idrive360-client, since Electron's single-instance lock means a"
echo "        second launch just signals the first and exits (confirmed live"
echo "        2026-08-29):"
echo "          sed -i 's/^Hidden=false/Hidden=true/' ~/.config/autostart/idrive360client.desktop"
echo "          sudo systemctl enable --now idrive360-xpra.service"
echo "          sudo systemctl enable --now idrive360-dashboard.service"
echo "        Then view it from a daily driver: idrive-app"
echo ""
echo "2. Wazuh enrollment (needs a real secret, can't be scripted - password:"
echo "   bw get item 'Wazuh Agent Enrollment', same secret every other host"
echo "   uses):"
echo "     sudo /var/ossec/bin/agent-auth -m $WAZUH_MANAGER_HOST -P '<password>' -A sands-bak01"
echo "     sudo systemctl enable --now wazuh-agent"
echo ""
echo "3. If Tailscale wasn't already logged in above: sudo tailscale up --ssh"
echo ""
echo "4. Trust this host's borg-LAN key on nas01 (needs a nixos repo commit +"
echo "   nixos-rebuild on nas01, can't be scripted from here - add the key"
echo "   below to users.users.scott.openssh.authorizedKeys.keys in"
echo "   hosts/nas01/default.nix, restricted per the existing example there):"
cat /home/scott/.ssh/id_ed25519_borg_lan.pub 2>/dev/null | sed 's/^/     /' || echo "     (run after this script: cat ~/.ssh/id_ed25519_borg_lan.pub)"
echo "   Until that's done, borg-backup-idrive360.timer will fail every run -"
echo "   check with: sudo systemctl status borg-backup-idrive360.service"
echo ""
echo "5. Assign this host's agent to the \"smart-monitor\" Wazuh group (needs"
echo "   the manager, can't be scripted from here - on vm01, wazuh-tailscale"
echo "   repo, after step 2's enrollment above has registered the agent):"
echo "     docker compose exec wazuh.manager /var/ossec/bin/manage_agents -l"
echo "     docker compose exec wazuh.manager /var/ossec/bin/agent_groups -a -i <ID> -g smart-monitor -q"
echo "   Until that's done, the hourly wazuh-smart-status poll won't run -"
echo "   real-time smartd alerts (rule 100818) work regardless, no group"
echo "   assignment needed for those."
echo ""
echo "6. Shutdown listener token (same shared secret as nas01/vm01/vm02's"
echo "   sops entry \"shutdown_listener_token\" - can't be scripted, it's a"
echo "   secret):"
echo "     echo -n '<token>' | sudo tee /opt/shutdown-listener/token"
echo "     sudo chmod 600 /opt/shutdown-listener/token"
echo "     sudo systemctl start shutdown-listener.service"
echo "   Until that's done, the service is enabled but not running."
echo ""
echo "7. Local clone of the idrive360 repo (private; read-only deploy key, so"
echo "   this host can pull but never push - GitHub needs the key added):"
echo "     ssh-keygen -t ed25519 -N '' -C 'sands-bak01 idrive360 deploy (read-only)' -f ~/.ssh/id_ed25519_github_idrive360"
echo "     printf 'Host github.com\\n  IdentityFile ~/.ssh/id_ed25519_github_idrive360\\n  IdentitiesOnly yes\\n' >> ~/.ssh/config"
echo "     gh repo deploy-key add ~/.ssh/id_ed25519_github_idrive360.pub -R fkadriver/idrive360 -t 'sands-bak01 (read-only)'"
echo "       (from any machine with gh, or repo Settings > Deploy keys, write access OFF)"
echo "     mkdir -p ~/git && git clone git@github.com:fkadriver/idrive360.git ~/git/idrive360"
echo "   Then rerun the idrive360-agent-status / clear-stall install lines above."
echo "   The gitignored idrive/ dir (installers, identity backups) isn't in"
echo "   git, and not in the Borg job (that's /opt/IDrive360 only) - restore it"
echo "   into ~/git/idrive360/idrive from nas01's ~/git/idrive360/idrive or the"
echo "   IDrive360 backup itself (/home is in its backup set)."
