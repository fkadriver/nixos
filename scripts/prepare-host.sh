#!/usr/bin/env bash
# Pre-enroll a host and seed an installer USB so the whole reinstall runs
# unattended: no login, no bootstrap-join, no enroll-host.sh afterwards.
# See docs/installing.md ("Unattended install").
#
# Run from any enrolled fleet host, with the installer ISO already written to
# the stick (scripts/prepare-installer-usb.sh). It:
#   1. generates the host's sops age key and SSH host key locally (tmpfs),
#   2. writes them, plus the target disk, into the last 4 MiB of the USB stick
#      (past the ISO; the hybrid ISO has no room for another partition),
#   3. records the public halves (.sops.yaml + sops updatekeys, and the
#      distributed-builds pin), then commits and pushes,
#   4. removes a same-named agent from the Wazuh manager, since the host is
#      about to be wiped (a reinstall otherwise loops on "Duplicate agent name").
#
# Booting the stick then installs <host>-bootstrap to the disk after a 30 s
# countdown, with the keys already in place, wipes the seed from the stick and
# reboots. On first boot sops decrypts, Bitwarden delivers the Tailscale auth
# key and SSH keys, and bootstrap-autobuild builds and switches to the full
# <host> config and reboots into it. Watch it on the console or with
# `journalctl -fu bootstrap-autobuild`.
#
# The new age key replaces the host's old one, so a still-running old install
# can't decrypt secrets after this. Other hosts trust the new SSH host key
# after their next rebuild (nix-sync --apply).
#
# Usage:
#   scripts/prepare-host.sh <host> --disk <dev> --usb <usb-dev> [--yes]
#     <host>        flake config name (airbook, latitude, vm01, ...)
#     --disk <dev>  disk to install to on the target, e.g. nvme0n1 or sda
#     --usb <dev>   the installer stick on this machine, e.g. /dev/sdb
#     --yes         don't prompt before writing the stick / committing

set -euo pipefail

command -v python3 >/dev/null && command -v jq >/dev/null && command -v age-keygen >/dev/null \
    || exec nix shell nixpkgs#python3 nixpkgs#jq nixpkgs#age -c "$0" "$@"

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }

HOST="" DISK="" USB="" ASSUME_YES=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --disk) DISK="${2#/dev/}"; shift 2 ;;
        --usb) USB="$2"; shift 2 ;;
        --yes) ASSUME_YES=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 2 ;;
        *) [[ -z "$HOST" ]] && HOST="$1" || { echo "Only one host" >&2; exit 2; }; shift ;;
    esac
done
[[ -n "$HOST" && -n "$DISK" && -n "$USB" ]] || { usage; exit 2; }

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"
FLAKE_URL="github:fkadriver/nixos"
SEED_SIZE=$((4 * 1024 * 1024))   # must match hosts/installer/default.nix
WAZUH_HOST=log01
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"

say()  { echo -e "\033[0;34m==> $*\033[0m"; }
warn() { echo -e "\033[1;33mWARN: $*\033[0m" >&2; }
die()  { echo -e "\033[0;31mERROR: $*\033[0m" >&2; exit 1; }
confirm() { $ASSUME_YES && return 0; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }

# --- preflight ----------------------------------------------------------------
[[ "$DISK" =~ ^(sd[a-z]+|nvme[0-9]+n[0-9]+|vd[a-z]+|mmcblk[0-9]+)$ ]] \
    || die "--disk '$DISK' doesn't look like a disk name (sda, nvme0n1, ...)"
[[ -z "$(git status --porcelain)" ]] || die "working tree not clean"
git pull -q --ff-only || die "could not fast-forward main"
nix eval --raw ".#nixosConfigurations.${HOST}-bootstrap.config.system.name" >/dev/null 2>&1 \
    || die "no nixosConfigurations.${HOST}-bootstrap (add it to bootstrapHardware in flake.nix)"
fs=$(nix eval --json ".#nixosConfigurations.${HOST}.config.fileSystems" \
    --apply 'f: { root = f."/".device; boot = f."/boot".device; }' 2>/dev/null) \
    || die "could not evaluate ${HOST}'s fileSystems"
[[ "$(jq -r .root <<<"$fs")" == "/dev/mapper/main_vg-root" && "$(jq -r .boot <<<"$fs")" == "/dev/disk/by-label/NIXBOOT" ]] \
    || die "${HOST}'s hardware config doesn't mount the disko layout; fix it first (see enroll-host.sh)"

if [[ ! -r "${SOPS_AGE_KEY_FILE:-}" ]]; then
    say "No $SOPS_AGE_KEY_FILE; using this host's sops key (sudo)"
    SOPS_AGE_KEY=$(sudo cat /var/lib/sops-nix/key.txt) || die "no sops key readable"
    export SOPS_AGE_KEY; unset SOPS_AGE_KEY_FILE
fi
[[ -b "$USB" ]] || die "--usb '$USB' is not a block device"
[[ "$(lsblk -dno TYPE "$USB")" == disk ]] || die "--usb must be a whole disk (e.g. /dev/sdb), not a partition"
[[ "$(lsblk -dno RM "$USB" | tr -d ' ')" == 1 || "$(lsblk -dno TRAN "$USB")" == usb ]] \
    || die "$USB isn't a removable/USB disk; refusing to write to it"
grep -q "$(readlink -f "$USB")" <(findmnt -rno SOURCE /) && die "$USB holds this machine's root"
sudo blkid -p -o value -s TYPE "$USB" 2>/dev/null | grep -q iso9660 \
    || die "$USB doesn't contain the installer ISO; write it first with scripts/prepare-installer-usb.sh"
USB_SIZE=$(sudo blockdev --getsize64 "$USB")
ISO_END=$(sudo isosize "$USB" 2>/dev/null || echo 0)
(( ISO_END > 0 && ISO_END + SEED_SIZE < USB_SIZE )) || die "no room after the ISO on $USB for the seed"
SEED_OFFSET=$((USB_SIZE - SEED_SIZE))

if [[ "$(nix eval ".#nixosConfigurations.${HOST}.config.services.tailscale.authKeyFile" 2>/dev/null)" == null ]]; then
    warn "${HOST}'s config has no Tailscale auth key; first boot will need bootstrap-join"
fi
if tailscale status --json 2>/dev/null \
    | jq -e --arg h "${HOST,,}" '[.Peer[]? | select((.DNSName | split(".")[0] | ascii_downcase) == $h)] | length > 0' >/dev/null; then
    warn "the tailnet already has a node named '${HOST,,}'. The new install deletes it on first
      boot, but only once it's offline: shut the old install down before booting the stick."
fi

echo
echo "  host:        $HOST  (installs ${HOST}-bootstrap, then builds ${HOST})"
echo "  target disk: /dev/$DISK  (ERASED on the target when the stick boots)"
echo "  USB stick:   $USB  $(lsblk -dno SIZE,MODEL "$USB" | xargs)"
confirm "Generate new keys for ${HOST}, seed $USB, and commit the public keys?" || die "aborted"

# --- 1. generate keys -----------------------------------------------------------
SEED_DIR=$(mktemp -d -p "${XDG_RUNTIME_DIR:-/dev/shm}")
cleanup() { find "$SEED_DIR" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$SEED_DIR"; }
trap cleanup EXIT
chmod 700 "$SEED_DIR"
say "Generating ${HOST}'s age key and SSH host key"
age-keygen -o "$SEED_DIR/age-key.txt" 2>/dev/null
ssh-keygen -q -t ed25519 -N "" -C "root@${HOST}" -f "$SEED_DIR/ssh_host_ed25519_key"
printf 'HOST=%s\nDISK=%s\nFLAKE=%s\n' "$HOST" "$DISK" "$FLAKE_URL" > "$SEED_DIR/seed.env"
AGE_PUB=$(age-keygen -y "$SEED_DIR/age-key.txt")
HOST_KEY=$(awk '{print $1" "$2}' "$SEED_DIR/ssh_host_ed25519_key.pub")
echo "  age key:  $AGE_PUB"
echo "  host key: $HOST_KEY"

# --- 2. write the seed to the stick ---------------------------------------------
# Layout (read by hosts/installer/default.nix): "NIXSEED1 <bytes>\n", then a
# gzipped tar of $SEED_DIR, zero-padded to SEED_SIZE at the end of the disk.
say "Writing the seed to the last 4 MiB of $USB"
tar -czf "$SEED_DIR/seed.tgz" -C "$SEED_DIR" seed.env age-key.txt ssh_host_ed25519_key ssh_host_ed25519_key.pub
LEN=$(stat -c %s "$SEED_DIR/seed.tgz")
{ printf 'NIXSEED1 %d\n' "$LEN"; cat "$SEED_DIR/seed.tgz"; } > "$SEED_DIR/seed.bin"
truncate -s "$SEED_SIZE" "$SEED_DIR/seed.bin"
sudo dd if="$SEED_DIR/seed.bin" of="$USB" bs=1M oflag=seek_bytes,direct seek="$SEED_OFFSET" conv=fsync status=none
sudo dd if="$USB" bs=1M iflag=skip_bytes,count_bytes skip="$SEED_OFFSET" count="$SEED_SIZE" status=none \
    | cmp -s - "$SEED_DIR/seed.bin" || die "seed read-back from $USB didn't match"
echo "  verified ($LEN bytes)"

# --- 3. record public keys, commit, push --------------------------------------
say "Updating .sops.yaml and distributed-builds.nix"
python3 scripts/lib/enroll-keys.py "$HOST" "$AGE_PUB" "$HOST_KEY"
sops updatekeys -y secrets/secrets.yaml >/dev/null
git --no-pager diff --stat
git add .sops.yaml secrets/secrets.yaml modules/distributed-builds.nix
git commit -q -m "prepare ${HOST}: new sops age key and ssh host key for reinstall

Generated by scripts/prepare-host.sh; private halves are on the installer
stick only."
git push -q || die "push failed; the stick is seeded but the repo isn't updated. Fix and run: git push"
say "Pushed $(git rev-parse --short HEAD)"

# --- 4. stale Wazuh agent -----------------------------------------------------
if [[ "$(nix eval ".#nixosConfigurations.${HOST}.config.services.wazuh-agent.enable" 2>/dev/null)" == true ]]; then
    wazuh() { tailscale ssh "scott@${WAZUH_HOST}" -o ConnectTimeout=10 \
        "docker exec \$(docker ps -q --filter name=wazuh.manager) /var/ossec/bin/$*"; }
    if agents=$(wazuh agent_control -l 2>/dev/null); then
        id=$(awk -v n="$HOST" -F', ' '$2 == "Name: " n' <<<"$agents" | sed -n 's/^ *ID: \([0-9]*\),.*/\1/p')
        if [[ -n "$id" ]]; then
            say "Removing Wazuh agent $id ('$HOST'); the reinstall enrolls a new one"
            wazuh manage_agents -r "$id" >/dev/null || warn "could not remove Wazuh agent $id"
        fi
    else
        warn "couldn't reach the Wazuh manager on ${WAZUH_HOST}; if the new install's
      wazuh-agent-enroll loops on 'Duplicate agent name', remove the old agent there"
    fi
fi

sync
echo
say "Ready. Boot ${HOST} from $USB: it installs to /dev/${DISK} after a 30 s countdown"
echo "    (press a key to abort), builds the full config on first boot and reboots into it."
echo "    Other hosts trust its new SSH host key after their next rebuild (nix-sync --apply)."
