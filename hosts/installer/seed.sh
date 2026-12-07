# Sourced by /etc/nixos-install-helper.sh. Reads the host seed that
# scripts/prepare-host.sh writes into the last 4 MiB of the installer stick:
# "NIXSEED1 <bytes>\n" followed by a gzipped tar (seed.env, age-key.txt,
# ssh_host_ed25519_key[.pub]).

SEED_SIZE=$((4 * 1024 * 1024))   # must match scripts/prepare-host.sh
SEED_DIR=/run/nixos-seed
SEED_DISK=""

# The whole disk the ISO booted from (the hybrid ISO may show up as the disk
# itself or as a partition of it).
seed_boot_disk() {
  local src parent
  src=$(findmnt -no SOURCE /iso 2>/dev/null || true)
  [ -n "$src" ] || src=$(blkid -t TYPE=iso9660 -o device 2>/dev/null | head -1)
  [ -n "$src" ] || return 1
  parent=$(lsblk -no PKNAME "$src" 2>/dev/null | head -1)
  if [ -n "$parent" ]; then echo "/dev/$parent"; else echo "$src"; fi
}

# Extract a seed into $SEED_DIR and source seed.env (HOST, DISK, FLAKE).
# Returns non-zero when the stick carries no seed.
seed_load() {
  local disk size off header len
  disk=$(seed_boot_disk) || { echo "Seed check: couldn't find the boot disk; no seed."; return 1; }
  size=$(blockdev --getsize64 "$disk") \
    || { echo "Seed check: can't read $disk (not root?); ignoring any seed."; return 1; }
  off=$((size - SEED_SIZE))
  header=$(dd if="$disk" bs=64 iflag=skip_bytes skip="$off" count=1 status=none | head -c 32 | head -n1 | tr -d '\0')
  case "$header" in
    NIXSEED1\ [0-9]*) ;;
    *) echo "Seed check: no host seed on $disk; interactive install."; return 1 ;;
  esac
  len=${header#NIXSEED1 }
  mkdir -p "$SEED_DIR"; chmod 700 "$SEED_DIR"
  dd if="$disk" bs=1M iflag=skip_bytes,count_bytes skip=$((off + ${#header} + 1)) count="$len" status=none \
    | tar -xzf - -C "$SEED_DIR" || { echo "Seed on $disk is corrupt; ignoring it."; return 1; }
  # shellcheck disable=SC1091
  . "$SEED_DIR/seed.env"
  [ -n "${HOST:-}" ] && [ -n "${DISK:-}" ] && [ -s "$SEED_DIR/age-key.txt" ] || return 1
  SEED_DISK="$disk"
}

# Put the pre-generated keys into the freshly mounted target (/mnt) before
# nixos-install, and mark it for bootstrap-autobuild on first boot.
seed_install_keys() {
  install -d -m 755 /mnt/var/lib/sops-nix /mnt/etc/ssh /mnt/var/lib/bootstrap
  install -m 600 "$SEED_DIR/age-key.txt" /mnt/var/lib/sops-nix/key.txt
  install -m 600 "$SEED_DIR/ssh_host_ed25519_key" /mnt/etc/ssh/ssh_host_ed25519_key
  install -m 644 "$SEED_DIR/ssh_host_ed25519_key.pub" /mnt/etc/ssh/ssh_host_ed25519_key.pub
  touch /mnt/var/lib/bootstrap/autobuild
}

# Zero the seed region on the stick and drop the extracted copy, so the
# private keys exist only on the installed host.
seed_wipe() {
  [ -n "$SEED_DISK" ] || return 0
  local size
  size=$(blockdev --getsize64 "$SEED_DISK")
  dd if=/dev/zero of="$SEED_DISK" bs=1M oflag=seek_bytes seek=$((size - SEED_SIZE)) \
    count=4 conv=fsync status=none && echo "Wiped the host seed from $SEED_DISK."
  find "$SEED_DIR" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$SEED_DIR"
}
