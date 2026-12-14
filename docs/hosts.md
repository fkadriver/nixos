# Host Configurations

This document provides a brief overview of all host configurations in this repository.

## NixOS Hosts

### latitude
**Dell Latitude 7480** - Primary laptop (KDE default)

| | |
|---|---|
| Service Tag | 3BLBPQ2 |
| Desktop | KDE Plasma (default), XFCE and minimal variants available |
| Purpose | Daily driver development laptop |
| Key Features | Borg backup, 3D printing, Logitech support, multi-monitor, Immich machine learning worker |
| Kali Linux | headless Docker container via the `kali` command, no VM layer needed (`docs/kali-docker.md`) |
| Variants | `latitude-xfce`, `latitude-kde`, `latitude-minimal` |
| Tether relay | Repeats its iPhone notification popups on airbook (`services.tetherNotifyRelay.targets`, see `tether-notify-relay.nix` in docs/modules.md) |
| Tailscale tags | `tag:mgmt-admin` (SSH to all infra as scott), `tag:backup-client` (borg to nas01), `tag:container` (Immich ML) |

**Immich ML worker:** `systemd.services.immich-ml-docker` runs the
`immich_machine_learning` compose stack (OpenVINO-accelerated) from
`~/git/immich_machine_learning`, reachable at the `immich-machine-learning`
Tailscale hostname. Move it to a different host later by pointing that
compose checkout + service there and updating `ML_HOST` in the
`immich-app` repo's `immich-fleet-*.sh` scripts.

### vm01
**Dell Latitude E7270** - Immich app + Postgres

| | |
|---|---|
| Service Tag | 7NYTSF2 |
| Purpose | Headless Immich app server (frontend + database) |
| Library data | NFS-mounted from nas01 (`/pool/photos` → `/mnt/nas01/immich-library`), lazy-automount |
| Database | Local Postgres under the compose checkout (`~/git/immich-app/postgres-vm01`) |
| Key Features | Borg backup to nas01, wireless, docker, VS Code Server |
| Tailscale tags | `tag:backup-client` (borg to nas01), `tag:container` (Immich) |

**Note:** No desktop environment - access via SSH or Tailscale. No dedicated
`immich` system user here (removed along with the old failing USB drive
migration) — the compose checkout lives under scott's home like
`unifi_controller`, and the `immich-server` container itself runs as
PUID/PGID 991:989 (nas01's `immich` uid/gid, which owns the NFS-exported
files) regardless of which host user runs `docker compose`.

### log01
**Shuttle Zingbox GL014G128W10** - Centralized syslog collector

| | |
|---|---|
| Purpose | Centralized syslog server for all NixOS hosts and network devices |
| Storage | 128GB SSD |
| Key Features | rsyslog (UDP/TCP 514), auditd, Borg backup to nas01, Tailscale |
| Log Path | `/var/log/remote/<hostname>/<program>.log` |
| Retention | 30 days (daily logrotate with date suffix) |
| Borg Paths | `/home`, `/var/log` (includes all remote logs) |

**Receiving syslog:** All NixOS hosts with `common.nix` forward to log01 via rsyslog TCP 514 with a disk-assisted queue (survives log01 downtime). Pi-hole hosts also forward FTL DNS query logs via `misc.syslog = true`. `logging.forwardToLog01` is set to `false` on log01 itself to prevent loops.

**Note:** Headless server. No desktop environment. After first boot, get the age key with:
```bash
ssh scott@log01 'sudo age-keygen -y /var/lib/sops-nix/key.txt'
```
Then add to `.sops.yaml` and run `sops updatekeys secrets/secrets.yaml`.

### nas01
**Dell PowerEdge T330** - File serving and backup hub (migrated from an HP ProDesk 600 G4 Desktop Mini, August 2026; that box was itself converted from Ubuntu, July 2026)

| | |
|---|---|
| Service Tag | 86B3JH2 |
| CPU / Memory | Xeon E3-1270 v5 (4C/8T, 3.6/4.0GHz turbo, 80W), 16GB 2133MHz ECC UDIMM |
| Purpose | NAS: NFS file serving (incl. Immich library data for vm01), Borg backup server, Syncthing hub, IDrive360 cloud backup |
| Storage | 500GB SATA HDD (OS), 3x 4TB HGST ZFS RAIDZ1 (`/pool`, incl. borg repos + `pool/photos` Immich library), WD 18TB (confirmed healthy 2026-08-22, kept `nofail`; automount-at-boot fixed 2026-09-04) |
| Storage controller | Dell HBA330 (true HBA passthrough, `mpt3sas`) — replaced the stock PERC H730 RAID-on-chip card |
| Key Features | ZFS (autoScrub/TRIM), NFS, syncthing-declarative, hd-idle spindown, Wazuh agent, IDrive360 in Docker, NUT server for the closet UPS (USB, `closet@nas01:3493` over Tailscale) |
| Borg Repos | `/pool/borg/{nas01,latitude,vm01,log01,airbook,OTworkstation,sands-bak01}`, plus retired `airbook-darwin` (delete if space runs low) |
| sands-bak01 fallback | `ssh bak01-lan` (192.168.10.24, LAN only) gets into sands-bak01 when its Tailscale is down; its sshd accepts only scott from nas01's LAN IP with the sops key `ssh/bak01_lan` (sands-bak01 setup.sh step 19) |

**Note:** Headless server. ZFS pool and WD drive are not disko-managed — they survive OS reinstalls (`zpool import -f pool` once after install). IDrive360 runs in an `ubuntu:24.04` container because its installer self-updates at runtime. Borg's `BORG_RSH` uses `tailscale ssh` rather than pinned OpenSSH, so a future host-key rotation (e.g. another hardware swap) won't need manual re-pinning. See [nas01.md](nas01.md) for full reference, including the T330 migration history.

### pihole01
**Raspberry Pi 4B** - Primary Pi-hole DNS server

| | |
|---|---|
| IP | 192.168.10.10 (static) |
| Purpose | Network-wide ad blocking / DNS |
| SoC | BCM2711 (ARM Cortex-A72, aarch64) |
| Key Features | Pi-hole FTL, Hagezi blocklists, Tailscale, sops secrets, rsyslog → log01 |
| Build | `nix build .#nixosConfigurations.pihole01.config.system.build.sdImage` |

**Note:** Cross-compiled from x86_64. Uses `nvmd/nixos-raspberrypi` (vendor kernel from its cachix, generational `kernel` bootloader on a 1 GiB FIRMWARE partition; see docs/pihole-deployment.md). No borg backup. DNS query logs forwarded to log01 via rsyslog (FTL syslog enabled).

### pihole02
**Raspberry Pi 3B** - Secondary Pi-hole DNS server

| | |
|---|---|
| IP | 192.168.10.11 (static) |
| Purpose | Redundant DNS / failover for pihole01 |
| SoC | BCM2837 (ARM Cortex-A53, aarch64) |
| Key Features | Pi-hole FTL, Hagezi blocklists, Tailscale, sops secrets, rsyslog → log01 |
| Build | `nix build .#nixosConfigurations.pihole02.config.system.build.sdImage` |

**Note:** Cross-compiled from x86_64. Uses `nixos-hardware` raspberry-pi-3 module. No borg backup. DNS query logs forwarded to log01 via rsyslog (FTL syslog enabled).

### OTworkstation
**Dell Latitude 5480** - OT lab workstation

| | |
|---|---|
| Purpose | Operational Technology (OT) lab VM workstation |
| Desktop | XFCE (LightDM, minimal) |
| Key Features | VMware, VirtualBox, Syncthing, Tailscale |

**Note:** Lightweight desktop optimized for running VMs. Hardware UUIDs in `hardware.nix` are placeholders — replace with output from `nixos-generate-config` after first boot.

### installer
**Bootable ISO** - Automated installation media

| | |
|---|---|
| Purpose | Automated disk partitioning and NixOS installation |
| Features | Disko integration, menu-driven installation, WiFi pre-configured |
| Build | `nix build .#nixosConfigurations.installer.config.system.build.isoImage` |

### airbook
**Apple MacBook Air 7,2** - NixOS with KDE Plasma 6 (restored 2026-11-20 after a
forced macOS Tahoe upgrade; the nix-darwin `airbook-darwin` config was deleted
on 2026-11-26, last present in commit `2ef6a2e`)

| | |
|---|---|
| Keyboard | Apple internal keyboard remapped to a standard layout via `hid_apple.swap_fn_leftctrl=1` (Ctrl in the bottom-left corner, fn next to it) and `swap_opt_cmd=1` (Super/Alt like a PC), set as kernel params in `hosts/airbook/base.nix` |
| Desktop | Plasma 6 on Wayland (`laptop-kde`, as on latitude, which pulls in `daily-driver`); the default since 2026-11-26, previously the `airbook-kde` variant. `airbook-xfce` is the XFCE + Plank variant (`laptop-xfce`). Shared config is in `hosts/airbook/base.nix`, and both keep hostname `airbook` |
| Dock / default apps | `airbook-xfce` only: Plank at the bottom, autohide, 48px (Firefox, Thunderbird, Ghostty, Thunar); a login script removes XFCE's stock bottom panel (matched by its plugin list), which would overlap it. Defaults: Firefox, Thunderbird, Ghostty, Thunar, Mousepad (text), Evince (PDF), Ristretto (images), mpv (audio/video). System-level defaults in `hosts/airbook/desktop.nix`; GUI changes saved per user take precedence |
| WiFi | Broadcom BCM4360 via unfree/insecure `broadcom-sta` (`wl`); open drivers blacklisted |
| Disk | disko (`diskoConfigurations.airbook`): 1G EFI + LVM (8G swap + root). The SSD is `/dev/nvme0n1` (`/dev/sda` is the empty SD card reader) |
| Bluetooth | SEENDA keyboard/mouse pairings deployed at activation (`hosts/airbook/bluetooth.nix`) |
| iPhone notifications | Built-in BT 4.0 bonds BR/EDR only, so Tether can't mirror notifications here (texts, contacts and calls work). latitude relays its popups instead (`tether-notify-relay`); a USB BT 5.x adapter would make the relay unnecessary |
| Syncthing | Uses the `airbook-darwin` device name (kept from macOS so latitude/nas01 folder lists didn't change) with its own ID (`ADVWXJD-…`); a reinstall means updating `deviceIds.airbook-darwin` in `modules/syncthing-declarative.nix` |
| Backup | Borg to `nas01:/pool/borg/airbook` (new repo since 2026-11-23). The old `airbook-darwin` repo (359G, last written 2026-11-18) is kept as a cold copy, skipped by nas01's `borg-status`; **delete it if `/pool` runs low on space** |
| Builds | `distributed-builds` peer: fetches fleet-built paths from other hosts (e.g. orca-slicer from latitude) and offloads builds to latitude/vm01. sshd runs on loopback only, like latitude |

**Install:** boot the installer ISO, pick `airbook`, device `nvme0n1`. After first
boot, add `sudo age-keygen -y /var/lib/sops-nix/key.txt` to `.sops.yaml` and run
`sops updatekeys secrets/secrets.yaml`, then rebuild so Bitwarden secrets
(SSH keys, borg passphrase) can decrypt.

## Quick Reference

| Host | Type | Desktop | Primary Use |
|------|------|---------|-------------|
| `latitude` | Laptop | KDE | Daily driver |
| `latitude-xfce` | Laptop | XFCE | Full desktop variant |
| `latitude-kde` | Laptop | KDE | Full desktop variant |
| `latitude-minimal` | Laptop | XFCE | Testing |
| `OTworkstation` | Laptop | XFCE | OT lab VM workstation |
| `vm01` | Server | None | Immich app + Postgres |
| `nas01` | Server | None | NAS / backup hub / Immich data |
| `log01` | Server | None | Syslog collector |
| `pihole01` | RPi 4B | None | Primary Pi-hole DNS |
| `pihole02` | RPi 3B | None | Secondary Pi-hole DNS |
| `installer` | ISO | N/A | Installation media |
| `airbook` | Laptop | KDE | MacBook Air 7,2 |
| `airbook-xfce` | Laptop | XFCE | MacBook Air 7,2 variant |

## Building Configurations

```bash
# NixOS
sudo nixos-rebuild switch --flake .#<hostname>

# Build VM for testing
nix build .#nixosConfigurations.<hostname>.config.system.build.vm
./result/bin/run-<hostname>-nixos-vm
```

## Adding New Hosts

See [adding-hosts.md](adding-hosts.md) for a comprehensive guide on adding new machines to this repository.
