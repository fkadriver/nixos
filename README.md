# NixOS Flake Configuration

A modular NixOS configuration for laptops and servers with automated installation support via disko.

**Current Release:** NixOS 25.11 "Xantusia" (tracking nixpkgs-unstable)

## Quick Start

```bash
# Apply configuration to current system
sudo nixos-rebuild switch --flake .#<hostname>

# Test in VM before applying
nix build .#nixosConfigurations.<hostname>.config.system.build.vm
./result/bin/run-<hostname>-nixos-vm
```

## Available Configurations

| Host | Hardware | Desktop | Purpose |
|------|----------|---------|---------|
| `latitude` | Dell Latitude 7480 | KDE | Daily driver (Borg backup, 3D printing) |
| `latitude-xfce` | Dell Latitude 7480 | XFCE | Full desktop variant |
| `latitude-minimal` | Dell Latitude 7480 | XFCE | Testing |
| `OTworkstation` | Dell Latitude 5480 | XFCE | OT lab VM workstation |
| `vm01` | Dell Latitude E7270 | Headless | Immich app + Postgres |
| `vm02` | Shuttle Zingbox GL014G128W10 | Headless | Backup DNS, LAN syslog bridge, printer cameras (was log01) |
| `nas01` | Dell PowerEdge T330 | Headless | NAS / Borg backup hub / Immich data (NFS) |
| `pihole01` | Raspberry Pi 4B | Headless | Primary Pi-hole DNS |
| `installer` | N/A | N/A | Bootable installation ISO |
| `airbook` | MacBook Air 7,2 | KDE Plasma | Daily driver (NixOS again, 2026-11) |
| `airbook-xfce` | MacBook Air 7,2 | XFCE | Lighter variant (Plank dock) |

See [docs/hosts.md](docs/hosts.md) for detailed host documentation.

## Directory Structure

```
.
├── flake.nix              # Main flake configuration
├── hosts/                 # Host-specific configurations
│   ├── latitude/         # Dell Latitude 7480 (+ variants)
│   ├── OTworkstation/    # Dell Latitude 5480 (OT lab VM workstation)
│   ├── vm01/             # Immich app + Postgres
│   ├── nas01/            # NAS / Borg backup hub / Immich data (NFS)
│   ├── vm02/             # Backup DNS, syslog bridge, printer cams (ex-log01)
│   ├── pihole01/         # Primary Pi-hole DNS (RPi 4B)
│   ├── airbook/          # MacBook Air 7,2 NixOS (KDE; xfce.nix variant)
│   └── installer/        # Installation ISO
├── modules/               # Auto-discovered NixOS modules
├── homeConfigurations/    # Standalone Home Manager config (scott.nix)
├── secrets/               # Encrypted secrets (sops-nix)
├── scripts/               # Deployment/maintenance scripts
├── examples/              # Example module usage
├── archive/               # Retired hosts & modules (kept for reference)
└── docs/                  # Documentation
```

## Module Architecture

Modules are auto-discovered from `modules/` and use the **flakeContext** pattern:

```nix
{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {
  imports = [ inputs.self.nixosModules.other-module ];
  # configuration...
}
```

See [docs/modules.md](docs/modules.md) for a complete module reference.

## Installation

### Automated Installation (Recommended)

1. Build the installer ISO:
   ```bash
   nix build .#nixosConfigurations.installer.config.system.build.isoImage
   sudo dd if=result/iso/nixos-*.iso of=/dev/sdX bs=4M status=progress conv=fsync
   ```

2. Boot from USB and run:
   ```bash
   /etc/nixos-install-helper.sh
   ```

3. Follow prompts to select configuration and target disk.

### Manual Installation with Disko

```bash
# Partition disk
# Not `--flake ... --arg device`: disko ignores --arg with --flake, so the
# layout's /dev/sda default would be wiped instead. The override file is on
# the installer ISO; elsewhere use hosts/installer/disko-device-override.nix
# from a clone.
sudo nix run github:nix-community/disko -- \
  --mode destroy,format,mount \
  --argstr flakeRef github:fkadriver/nixos \
  --argstr config <hostname> \
  --argstr device /dev/sdX \
  /etc/disko-device-override.nix

# Install NixOS
sudo nixos-install --flake github:fkadriver/nixos#<hostname>
```

## Secrets Management

Secrets are encrypted with sops-nix using age keys. After first build:

```bash
# Get machine's age public key
sudo age-keygen -y /var/lib/sops-nix/key.txt

# Add key to .sops.yaml, then re-encrypt
sops updatekeys secrets/secrets.yaml
```

See [docs/bitwarden-secrets-setup.md](docs/bitwarden-secrets-setup.md) for comprehensive setup.

## Documentation

| Guide | Description |
|-------|-------------|
| [docs/modules.md](docs/modules.md) | Module reference and options |
| [docs/hosts.md](docs/hosts.md) | Host configuration details |
| [docs/adding-hosts.md](docs/adding-hosts.md) | Adding new machines |
| [docs/borg-backup.md](docs/borg-backup.md) | Backup configuration |
| [docs/idrive360.md](docs/idrive360.md) | IDrive360 VM provisioning (ops/troubleshooting moved to [fkadriver/idrive360](https://github.com/fkadriver/idrive360)) |
| [docs/bitwarden-secrets-setup.md](docs/bitwarden-secrets-setup.md) | Secrets management |
| [docs/multi-monitor-setup.md](docs/multi-monitor-setup.md) | Display profiles |
| [docs/nixos-binary-compatibility.md](docs/nixos-binary-compatibility.md) | Running non-NixOS binaries |

## Scripts

### deploy-piholes.sh

Deploys NixOS updates to the Raspberry Pi pihole (pihole01), verifying DNS health after the reboot. The backup DNS server, vm02, is rebuilt like any other host.

```bash
./scripts/deploy-piholes.sh                        # deploy both; log → /tmp/pihole-update_<ts>.log
./scripts/deploy-piholes.sh pihole01               # deploy one; log → /tmp/pihole01-update_<ts>.log
./scripts/deploy-piholes.sh --build-host vm01      # force build host
./scripts/deploy-piholes.sh --verbose              # full nix build logs on screen + in log file
./scripts/deploy-piholes.sh --quiet                # no log file, minimal screen output
./scripts/deploy-piholes.sh --check-version        # check for newer version on GitHub
```

All output is tee'd to a timestamped log in `/tmp/` by default. Use `--quiet` to suppress logging (errors and final status only). Use `--verbose` to add `--print-build-logs` output.

### check-fw-updates.sh

Checks firmware updates (via fwupd) on every host with the fwupd module enabled — latitude, OTworkstation, vm01, nas01, vm02 — and prompts to apply them. Remote hosts are checked over an interactive SSH session so sudo password prompts and fwupdmgr's per-device confirmations work.

```bash
./scripts/check-fw-updates.sh          # check each host, prompt before applying
./scripts/check-fw-updates.sh --yes    # skip the per-host apply prompt
```

### host-status.sh

Queries every NixOS host over SSH (in parallel) and prints a table of uptime, NixOS version, current generation + build date, kernel version, and root filesystem usage. Covers latitude, airbook, otworkstation, vm01, nas01, vm02, pihole01 and sands-bak01.

```bash
./scripts/host-status.sh
./scripts/host-status.sh -r 30    # re-probe and redraw every 30s (Ctrl-C to quit)
```

## Common Tasks

### Check Configuration
```bash
nix flake check
```

### Update Dependencies
```bash
nix flake update                           # Update all inputs
nix flake lock --update-input nixpkgs      # Update specific input
```

### Tailscale Setup
```bash
sudo tailscale up
```

### Borg Backup
```bash
sudo systemctl start borgbackup-job-system  # Manual backup
sudo systemctl status borgbackup-job-system # Check status
```

### Centralized Logging

Every NixOS host forwards syslog to the fleet collector on nas01 (`syslog.warthog-royal.ts.net:5515`). Devices that can't reach it (OPNsense, pihole01, the installer) send to the LAN syslog bridge on vm02 (UDP/TCP 514), which files them at `/var/log/remote/<hostname>/<program>.log` for Wazuh and relays them to nas01. The Wazuh server runs on vm01.

```bash
# View logs from a specific host on vm02
tail -f /var/log/remote/<hostname>/pihole-FTL.log

# Check rsyslog forwarding status on any host
sudo systemctl status rsyslog
```

## Hardware Notes

- **MacBook Air 7,2 (airbook)**: Back on NixOS (`airbook`, KDE Plasma; `airbook-xfce` variant) after a forced macOS Tahoe upgrade; the old nix-darwin config was deleted (last present in commit `2ef6a2e`). Broadcom BCM4360 WiFi needs the unfree/insecure `broadcom-sta` (`wl`) driver, included in both the installer ISO and `hosts/airbook/hardware.nix`.
- **vm01**: Immich library data lives on nas01 (NFS-mounted at `/mnt/nas01/immich-library`) — the old 1TB USB drive at `/mnt/immich` was removed (failing hardware)

## Logitech Device Management

Logitech devices on `latitude` are managed by [Solaar](https://github.com/pwr-Solaar/Solaar) via `modules/logitech.nix`. [OpenLogi](https://openlogi.org) is a promising telemetry-free alternative but is currently macOS-only (Linux support is on their roadmap — check back before the next major Solaar update).

## Shell Aliases

Defined in `modules/shell-aliases.nix` (every host):
- `nix-rebuild` - Pull latest and rebuild the current host
- `smart [drive]` - Full SMART report for all drives, or just one (e.g. `smart sda`)
- `ts-info [host]` - Show enabled Tailscale features (SSH, exit-node option, routes, tags) for self, or a peer by hostname

Fleet-management aliases are scoped to the hosts that actually administer the fleet, not every host:
- `nix-sync`, `fw-check`, `host-status` - daily-driver machines only (`modules/daily-driver.nix`; latitude and airbook)
- `profile-push <thunderbird|firefox|mtga>` - daily-driver machines only; one-time copy of that app's profile (for MTGA: Heroic's config plus the game and Wine prefix) from one daily driver to the other(s), after confirming the app is closed on all of them (`scripts/profile-push.sh`). `tb-push` = `profile-push thunderbird`
- `deploy-piholes` - `modules/deploy-pihole.nix`; latitude and vm01 only (vm01 is the aarch64 cross-build host)
- `<host>-h` (e.g. `latitude-h`, `nas01-h`, `vm01-h`) - daily-driver machines only; same targets as the Tailscale SSH shortcuts above but through [Herdr](https://herdr.dev) (`pkgs.herdr`, installed by `daily-driver.nix`) instead of plain `tailscale ssh`. Herdr attaches to a persistent remote session the way `tmux attach` attaches to a local one.

## Acknowledgments

- Inspired by [Fortydeux-NixOS-System-Flake](https://github.com/WhatstheUse/Fortydeux-NixOS-System-Flake)
- Inspired by [hyprvibe](https://github.com/ChrisLAS/hyprvibe)
- Inspired by [mkellyxp/nixbook](https://github.com/mkellyxp/nixbook)
