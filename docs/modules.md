# NixOS Modules Reference

This document provides a high-level overview of all available modules in this repository.

## Core Modules

| Module | Description |
|--------|-------------|
| `common.nix` | Server-safe base configuration with CLI tools, tmux, git, docker, direnv, auditd, rsyslog forwarding to the nas01 collector, logrotate (7-day). Imports `tailscale.nix` and `shell-aliases.nix` |
| `user-scott.nix` | User account configuration (wheel, networkmanager, docker groups). Passwordless sudo for `nixos-rebuild`, `nix`, `tailscale`, `borg`, `reboot` and `systemctl` — except `systemctl poweroff/halt/kexec`, which stay password-gated like shutdown/poweroff |
| `no-root-login.nix` | Imported by `user-scott.nix`, so on every installed host: root's password is locked (no console login or `su`) and sshd has `PermitRootLogin no`. latitude and vm01 re-allow key-only root from loopback for `nixos-rebuild --build-host localhost`. Tailscale SSH denies root by tailnet policy. Recovery when emergency mode can't open a shell: older generation, boot-menu editor, or the installer stick |
| `shell-aliases.nix` | System-wide shell aliases (`nas01`, `slap`, `vm02`, `gpc`, rebuild commands), plus the `git-sync` command (`scripts/git-sync.sh`: pull every repo under `~/git` and print a report, then three-way merge each Claude Code project memory (`~/.claude/projects/*/memory`) with the private `claude-memory` repo (`~/.claude/shared-memory/projects/`); also installed on airbook-darwin and, via `setup.sh`, sands-bak01). Fleet-management aliases (`nix-sync`, `fw-check`, `host-status`, `deploy-piholes`) live in `daily-driver.nix` / `deploy-pihole.nix` instead — see those entries |

## Desktop Environment Modules

| Module | Description |
|--------|-------------|
| `laptop-xfce.nix` | Full XFCE desktop with development tools, gaming support, media tools |
| `laptop-kde.nix` | Full KDE Plasma 6 with Windows 11-like taskbar, gaming, KDE Connect. Taskbar pins are declared in `desktop.kde.pinnedApps` (Konsole, Thunderbird, Dolphin, KRDC, Firefox, Ghostty by default; latitude and airbook). A `plasma-pinned-apps` user service writes them as `applications:<id>.desktop` at each Plasma login, which resets any pins changed in the GUI. Pinning from the GUI saves `/nix/store` paths, which stop working after GC. `[ ]` turns it off |
| `laptop-minimal.nix` | Minimal XFCE for testing (no WiFi auto-config, no Bitwarden) |
| `daily-driver.nix` | Shared configuration for Scott's daily-driver machines (applications, fonts, 3D printing). Also carries the `nix-sync`/`fw-check`/`host-status` fleet-management aliases and the IDrive360 client shortcuts (`idrive-app`, `idrive-start`/`stop`/`restart`, plus an `idrive-status` script and the `xpra` client they need — all point at `sands-bak01`, dedicated hardware, not a VM). Installs `herdr` (nixpkgs) for the `<host>-h` aliases (`herdr --remote <host>`), and Meta's `muse-code` terminal coding agent (`muse`; unfree). Also, for every daily driver (moved from latitude 2026-11-26): Tether (wireless iPhone bridge, replacing `iphone-usb`), the Wazuh agent plus `smart-monitor`/`disk-usage-monitor`, `mcp-nixos`, anki/geany/gimp/git-lfs/`wtfi2`, Google Chrome (`google-chrome`; unfree), KClock (`kdePackages.kclock`: countdown timers, stopwatch, alarms), and Syncthing Tray preconfigured for the local host and nas01 (sops `syncthing_nas01_apikey`). geany is the default text editor via `mkDefault` (airbook-xfce keeps Mousepad). Firefox, Thunderbird and MTGA (Heroic) are installed but their setup is not declared in Nix: `profile-push <thunderbird|firefox|mtga>` (`scripts/profile-push.sh`; `tb-push` = `profile-push thunderbird`) copies the app's state between daily drivers over Tailscale SSH (`~/.thunderbird`; `~/.mozilla/firefox` or `~/.config/mozilla/firefox`; `~/.config/heroic` + `~/Games/Heroic` for MTGA, adding `PROTON_USE_WINED3D=1` on airbook), prompting for source/destinations and refusing while the app is running (or the host is unreachable) on any of them; each destination's old directories are moved to `<dir>.pre-push-<time>`. Also the Home Assistant client side: `go-hass-agent` (community Linux companion agent — no official Linux client), its desktop entries, and a `systemd.user.services.go-hass-agent` unit that registers the agent at login with the sops token `home-assistant/agent_token` (skipped once `preferences.toml` has `registered = true`; inactive if the secret is missing). Ghostty's config (`~/.config/ghostty/config.ghostty`, home-manager) turns on `shell-integration-features = ssh-terminfo,ssh-env`, so plain `ssh` to a non-NixOS device copies the `xterm-ghostty` terminfo entry there (or falls back to `xterm-256color`); a bash `tailscale` wrapper does the same for `tailscale ssh <host>`, once per host, cached in `~/.cache/ghostty-tailscale-terminfo` (delete a line to retry a host). Imported via `laptop-kde.nix`/`laptop-xfce.nix` → latitude and airbook |

## Pi-hole Modules

| Module | Description |
|--------|-------------|
| `pihole.nix` | Pi-hole FTL + web UI on any host: Hagezi lists plus personal allow/block lists from `fkadriver/pihole-lists`, Bitwarden web password, revServers to OPNsense, Tailscale Serve for the UI, resolved stub off. Needs `bitwarden.nix` and `tailscale.nix` from the host (vm02 gets them via its own imports / `common.nix`) |
| `pihole-lists-sync.nix` | Imported by `pihole.nix`. Exports each Pi-hole's own domain entries (web UI / Pi-hole Remote edits) to `<host>/` in github.com/fkadriver/pihole-lists on change (path unit on gravity.db + 15 min timer), and subscribes to the other hosts' exact allow/block exports, running `pihole -g` when they change. Pushes with scott's own `id_ed25519_github` (no deploy key: his key is the only writer). A new Pi-hole host must be added to `hosts` in the module and seeded in the repo |
| `pihole-pi.nix` | Raspberry Pi pihole base (pihole01): imports `pihole.nix`, plus the kernel lock (`pihole.lockedKernelVersion`), cross-compile overlays, slim package set in place of `common.nix`, Pi initrd module list, rsyslog forwarding of syslog + DNS queries to the vm02 syslog bridge |
| `wazuh-server.nix` | `services.wazuhServer.enable`: the wazuh-tailscale Docker Compose stack (tailnet node `wazuh`), its Bitwarden secrets, DNS-enrich and 60-day log-retention timers, `wazuh-github-ci-status`/`wazuh-tailscale-health` in `/usr/local/bin`. On vm01. Move it with `scripts/migrate-wazuh.sh` |
| `syslog-bridge.nix` | `services.syslogBridge.enable`: LAN rsyslog receiver (UDP/TCP 514) filing to `/var/log/remote/<host>/<program>.log` and relaying to the nas01 collector, goflow2 NetFlow (UDP 2055), logrotate. On vm02 |
| `camera-streams.nix` | `services.cameraStreams`: go2rtc with USB (UVC) webcams as MJPEG v4l2 streams, Tailscale Serve on :8443. On vm02 (printer cams) |
| `deploy-pihole.nix` | Adds the `deploy-piholes` alias (`scripts/deploy-piholes.sh`) and pins the piholes' SSH host keys in `/etc/ssh/ssh_known_hosts` for the script's plain ssh/`--target-host` calls (update after a pihole reinstall). Imported only by `hosts/latitude` and `hosts/vm01` — the two machines actually used to build/deploy Pi-hole updates (vm01 is the aarch64 cross-build host, see `pi-builder.nix`/`distributed-builds.nix`) |

## Networking Modules

| Module | Description |
|--------|-------------|
| `tether-notify-relay.nix` | Repeats Tether's iPhone notification popups from latitude on airbook, whose built-in BT 4.0 bonds BR/EDR only, so Tether's notification mirroring (ANCS) never comes up there. A `tether-notify-relay` user service on the sending host watches the session bus for `Notify` calls from `tetherd` and forwards each phone popup over Tailscale SSH to `tether-notify-relay show` on each target (logic in `tether-notify-relay.py`). Tether's per-app mutes and backlog suppression still apply. Tether's own prompts (`resident` hint) and Messages are skipped, since each host gets texts over its own MAP link (`relayMessages = true` to include them). Copies are display only. If a target is unreachable, popups for it are dropped for 60s and anything older than 2 minutes is never shown. Imported by `daily-driver.nix` (installs the receiver everywhere); senders set `services.tetherNotifyRelay.targets` (latitude: `[ "airbook" ]`). Drop that line once airbook has a BT 5.x adapter |
| `tailscale.nix` | Tailscale VPN with firewall rules, DNS over TLS, DNSSEC. The paused Nebula replacement (`dnclient.nix`, `nebula.nix`) is in `archive/modules/`; see `docs/nebula.md` |
| `wireless.nix` | WiFi auto-connect for JEN_ACRES network (WPA-PSK) |

## Development Modules

| Module | Description |
|--------|-------------|
| `vscode.nix` | VSCode with extensions (Nix, Python, Docker, Claude Code) and gnome-keyring |
| `vscode-server.nix` | VS Code Server for Remote SSH with Claude Code CLI and nix-ld |

## Secrets & Security

| Module | Description |
|--------|-------------|
| `bitwarden.nix` | Generic Bitwarden/sops-nix secrets management module |
| `bitwarden-scott.nix` | Scott-specific Bitwarden SSH key deployment |
| `kali-docker.nix` | Headless Kali Linux (`kali-linux-headless`) in a Docker container via the `kali` wrapper command — NixOS counterpart to the archived airbook-darwin colima setup, minus the VM layer since the Docker daemon already runs natively. Imported by `daily-driver.nix`. See `docs/kali-docker.md` |

## Backup & Sync

| Module | Description |
|--------|-------------|
| `bootstrap.nix` | Stage-1 base system for staged installs (`<host>-bootstrap` in `flake.nix`): common, Tailscale, sops-nix + Bitwarden, distributed-builds, sshd on loopback, `bootstrap-join`, and `bootstrap-autobuild` (on a host installed from a `scripts/prepare-host.sh` stick: joins Tailscale, builds and switches to the full config, reboots). See `docs/installing.md` |
| `claude-token.nix` | Exports `CLAUDE_CODE_OAUTH_TOKEN` for scott from sops `claude/oauth_token` (a `claude setup-token` token, stored with `scripts/set-claude-token.sh`), so no host needs its own Claude Code login. Enables itself once that key exists in `secrets.yaml`. Imported by `daily-driver.nix`, `vscode-server.nix`, `laptop-minimal.nix` |
| `borg-backup.nix` | Encrypted Borg backups to remote servers via SSH |
| `git-repos.nix` | `services.gitRepos.repos`: clones a host's initial fkadriver repos (with submodules) into `~/git` over SSH. Clone-only: it never pulls or resets an existing checkout, but it switches an HTTPS github.com origin (the installer's `~/git/nixos`) to SSH once the key is present. Runs at boot and on switch; `systemctl start git-repos` reruns it. `git-sync` keeps the clones current. Used by latitude and airbook |
| `syncthing.nix` | Basic Syncthing file sync service |
| `syncthing-declarative.nix` | Declarative Syncthing with predefined folders/devices; `sopsIdentity = true` installs the device cert/key from sops (`syncthing/identity/<deviceName>`) so reinstalls keep the device ID |

## Hardware & Peripherals

| Module | Description |
|--------|-------------|
| `logitech.nix` | Logitech device support via Solaar, mouse button tools, NumLock on login |
| `multi-monitor.nix` | Autorandr profiles, custom lid switch handler for docking |
| `autorandr-profiles.nix` | Predefined autorandr display profiles |
| `iphone.nix` | iPhone integration (photo sync, file transfer, device management) |
| `printing.nix` | CUPS printing with Canon LBP162 and Avahi autodiscovery |
| `nut-server.nix` | NUT server for the closet UPS (CyberPower, USB) — upsd on Tailscale port 3493, upsmon primary (DEADTIME 90 s), driver watchdog every 15 s. Enabled on vm01 (moved back from nas01 2026-12-03 after repeated USB stale-driver errors there) with `stayUp`: on low battery vm01 doesn't shut down; `ups-endgame` waits for nas01 to go quiet, has the UPS cut and restore its outlets (`shutdown.return`), then restarts NUT once mains is back  `wakeAfter`: Wake-on-LAN magic packets (vm01 → vm02, sands-bak01) once the UPS has been on mains for 2 min, as a fallback when the outlets didn't cycle (2026-12-04). |
| `nut-client.nix` | NUT upsmon secondary (DEADTIME 90 s) for hosts on the closet UPS (nas01, vm02); connects to vm01's Tailscale IP with the sops `nut/secondary_password`. sands-bak01 (Ubuntu) gets the same via `hosts/sands-bak01/setup.sh` step 18. OPNsense is deliberately not a client (since 2026-12-03; it rides out outages) |
| `opnsense-backup.nix` | Nightly (00:30) pull of OPNsense's `/conf/config.xml` over Tailscale SSH into `/pool/opnsense-backups` (root-only, unredacted so it restores; keeps 90 changed versions; IDrive takes it off-site). Logs as `opnsense-backup`. nas01 |
| `closet-display.nix` | Kiosk on tty1: a password-less `kiosk` system user runs cage + Chromium `--kiosk` showing HA's `dashboard-closet` (`http://ha01.iot.internal/...`, direct LAN, not Tailscale). HA logs it in via a trusted_networks provider limited to the host's LAN IP and a non-admin user (homeassist repo). Sets the default target to graphical. vm01 (its laptop panel, 2026-12-04) |

## 3D Printing & Design

| Module | Description |
|--------|-------------|
| `3d-printing.nix` | OrcaSlicer, FreeCAD, OpenSCAD, Blender, MeshLab, SolveSpace, f3d with optional font test generators |
| `home-design.nix` | Sweet Home 3D for interior design and floor plans, with plugin installer helper |
| `font.nix` | Modular font management (documents, craft, printing3d, nerd, viewer) |

## Disk & System

| Module | Description |
|--------|-------------|
| `disko-config.nix` | Automated disk partitioning (1GB boot + LVM with 8GB swap + root) |
| `virtualbox.nix` | VirtualBox host with extension pack |

## Vehicle Diagnostics

| Module | Description |
|--------|-------------|
| `forscan.nix` | FORScan (Ford/Lincoln/Mazda OBD-II tool) via Wine. Provides `forscan` command, udev rule for OBDLink EX (FTDI + STM32 variants), maps adapter to COM1 |
| `esphome-flash.nix` | USB access for flashing ESP32 boards: udev rules (M5Stack FTDI, native USB serial) that make `/dev/esp32-flash`, plus the `dialout` group. Enabled only on `OTworkstation`, the one ESP32 flashing point (option `services.esphomeFlash`; not on the daily drivers, to keep serial access and the board secrets off laptops that travel). The ESPHome CLI and the `esphome-flash <config.yaml>` wrapper are in the homeassist repo's `nix develop` shell, not installed system-wide |

## Module Architecture

All modules use the **flakeContext** pattern:

```nix
{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {
  # Module configuration
}
```

Modules are **auto-discovered** from the `modules/` directory - no need to register them in `flake.nix`. Import them in hosts via:

```nix
inputs.self.nixosModules.<module-name>
```

## Module Options

Some modules provide custom options:

### 3d-printing.nix
- `my.printing.enable` - Core 3D printing tools
- `my.printing.fonts.enable` - 3D-safe emboss fonts
- `my.printing.repairTools` - SVG/STL repair tools
- `my.printing.generateTestArtifacts` - Font test plate/keychain generators

### font.nix
- `my.fonts.documents` - Office/document fonts
- `my.fonts.craft` - Decorative/Cricut fonts
- `my.fonts.printing3d` - 3D printing optimized fonts
- `my.fonts.nerd` - Terminal fonts with Nerd Font glyphs
- `my.fonts.viewer` - Font management tools

### common.nix
- `logging.forwardSyslog` (bool, default `true`) — enable rsyslog TCP forwarding to the fleet collector `syslog.warthog-royal.ts.net:5515`.

### borg-backup.nix
- Repository path, backup paths, exclusions
- Pruning schedule (daily, weekly, monthly retention)
- **sops-nix age key**: on hosts using sops-nix, the key's dir (`/var/lib/sops-nix`)
  is auto-added to `paths`, so a restored host can decrypt secrets without a new
  key + `sops updatekeys`
- Schedule configuration
- **Weekly restore verification** (`restoreTest`, on by default): a canary file is
  refreshed before every backup (its dir is auto-added to `paths`), and a weekly
  timer (`Sun 04:00`) deletes the live canary, restores it from the newest archive,
  verifies it, and puts it back. Results are logged to `/var/log/borg-restore.log`
  in a `borg_restore: status=OK|ERROR …` line and shipped to Wazuh via
  `services.wazuh-agent.extraLocalFiles`. Fully self-contained — enabling
  `services.borg-backup` on any host activates it automatically. The manager-side `borg_restore` decoder/rule
  lives in the `wazuh-tailscale` repo.
