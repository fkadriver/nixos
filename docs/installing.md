# Installing a host (staged install)

A fresh install happens in three stages. The installer ISO puts down only a
small base system, and the host's full config is built afterwards, once it
can reach the fleet's caches.

**Why staged:** the full desktop configs are 30+ GB, and anything that isn't
in the public binary cache (e.g. orca-slicer) gets compiled from source. On
the ISO that build runs in a ~4 GB RAM disk, with no Tailscale, no secrets and
no SSH keys, so it can't reach the nas01 cache proxy or fetch fleet-built
packages from peers. The airbook's first install (2026-11-21) died exactly
there. The bootstrap stage is ~4 GB, all from cache.nixos.org.

## Unattended install (recommended)

`scripts/prepare-host.sh` does the enrollment *before* the install, so nothing
afterwards needs a login, `bootstrap-join` or a second machine:

```bash
# on any enrolled fleet host, with the ISO already on the stick
scripts/prepare-installer-usb.sh result/iso/nixos-*.iso /dev/sdX   # if not done yet
scripts/prepare-host.sh airbook --disk nvme0n1 --usb /dev/sdX
```

It generates the host's sops age key and SSH host key in tmpfs, writes them
and the target disk into the last 4 MiB of the stick (the hybrid ISO leaves
no room for a partition), records the public halves (`.sops.yaml` +
`sops updatekeys`, the `distributed-builds.nix` pin), commits and pushes,
and removes a same-named agent from the Wazuh manager. Writing the stick
needs `sudo`.

Then boot the host from the stick:
1. The installer finds the seed, shows the host and disk and installs
   `<host>-bootstrap` after a 30 s countdown (any key aborts). The keys go into
   place before `nixos-install`, so secrets decrypt from the first activation.
   It then zeroes the seed on the stick and reboots. Unseeded installs now
   reboot by themselves too, after a 15 s countdown (any key cancels).
2. On first boot `bootstrap-autobuild` joins Tailscale. sops decrypts the
   Bitwarden login, and Bitwarden delivers the Tailscale OAuth client (item
   "Nixos Tailscale Auth": username = client ID, password = secret; scopes
   `devices:core` + `auth_keys`, tag `tag:device`) to `/run` only. With it,
   the host deletes stale offline `tag:device` nodes with its hostname
   (an online one makes it refuse and wait instead), creates a single-use
   pre-authorized key, joins, and deletes the OAuth files. Only the bootstrap
   config fetches the client; the full config never does. There is no
   reusable auth key to fall back on: if the OAuth join fails it keeps
   retrying (every 10 s). It then waits for the SSH keys, pulls `~/git/nixos`, builds
   the full `<host>` config as the boot default and reboots into it. It prints to the
   console; `journalctl -fu bootstrap-autobuild` shows the same. If
   Tailscale isn't up after 10 minutes, it says so. Run `bootstrap-join` as
   scott and the build carries on.

A stale node with the same name is removed by the host itself on first
boot (see above), so there's no `<host>-1`. Only an *online* node with the
name blocks it: shut the old install down first. Other hosts trust the new SSH host key after their next
rebuild (`nix-sync --apply`). Hosts with `sopsIdentity` keep their Syncthing
device ID across the reinstall.

The private keys exist only on the stick until the installer wipes them. If
an install is abandoned, re-run `prepare-host.sh` (fresh keys) or zero the
stick.

The manual stages below still work, e.g. without a fleet host to run
`prepare-host.sh` from.

## Stage 1: install `<host>-bootstrap` from the ISO

1. Build and write the ISO (see CLAUDE.md), boot the host from it.
2. `/etc/nixos-install-helper.sh` lists the `<host>-bootstrap` configs first.
   Pick the host's one and its install disk (e.g. `nvme0n1` on the airbook).
3. Reboot into it. The install logs a sops decryption error: expected, the
   host's age key isn't enrolled yet.

`<host>-bootstrap` (generated in `flake.nix` from `bootstrapHardware`) is the
host's own `hardware.nix` plus `modules/bootstrap.nix`: `common`, `user-scott`,
Wi-Fi, Tailscale, sops-nix + Bitwarden, `distributed-builds`, and sshd on
loopback. It mounts the standard disko layout (`main_vg-root`, `NIXBOOT`)
regardless of what the host's `hardware.nix` says.

## Stage 2: join the tailnet (on the host)

Log in as `scott` (the console banner repeats these steps) and run:

```bash
bootstrap-join
```

It runs `tailscale up --ssh --advertise-tags=tag:device` and prints a login
URL to approve on another device. The tag gives the host the same tailnet
policy as the rest of the fleet, so other fleet hosts can SSH to it. It then prints the
host's sops age public key.

## Stage 3: enroll and build (from any enrolled fleet host)

```bash
~/git/nixos/scripts/enroll-host.sh <host>
```

Run it from any host that's already enrolled: latitude, vm01, nas01,
airbook, and so on. It uses `~/.config/sops/age/keys.txt` if that exists
(latitude has one). Otherwise it reads that host's own sops key
`/var/lib/sops-nix/key.txt` once with `sudo` (password prompt) and passes it
to sops through `SOPS_AGE_KEY`, never writing it to disk. Every enrolled host
is a `secrets.yaml` recipient, so any of them can add a new one. Hosts without
`python3` (vm01, nas01, log01) re-run the script under `nix shell`. It refuses
to run on the target host itself.

It:
1. reads the host's age key (`/var/lib/sops-nix/key.pub`) and `/etc/ssh` host key
2. adds the age key to `.sops.yaml`, runs `sops updatekeys`, and pins the host
   key in `modules/distributed-builds.nix` (if the host is a peer)
3. commits and pushes (asks first unless `--yes`)
4. if the host runs the Wazuh agent and has no `/var/ossec` yet (a fresh
   install), removes any agent with the same name from the Wazuh manager
   (a container on log01). Otherwise the new install's `wazuh-agent-enroll`
   loops on "Duplicate agent name". If the host already has a Wazuh install,
   the script never removes anything. It only warns and prints the remove
   command when the manager shows that agent as not Active.
5. on the host: pulls `~/git/nixos`, rebuilds `<host>-bootstrap` so secrets
   decrypt and Bitwarden delivers `id_ed25519_legacy` (needed for peer
   substitution), then rebuilds the full `<host>` config, which now fetches
   from the nas01 cache proxy and fleet peers

If the host sets `services.gitRepos` (latitude, airbook), the full config
clones its `~/git` repos once Bitwarden has delivered `id_ed25519_github`.
That happens on that switch; if it fails, it retries at the next boot. Check it
with `journalctl -u git-repos`, or run `sudo systemctl start git-repos` to
clone right away. The same run switches the installer's HTTPS clone of
`~/git/nixos` to an SSH origin, so it can push. That waits for the key, since
the bootstrap stage still has to pull over HTTPS.

Then reboot the host. Other hosts trust its new host key after their next
rebuild (`nix-sync --apply`).

`enroll-host.sh` refuses the full build if `<host>`'s config doesn't mount
`/dev/mapper/main_vg-root` and `/dev/disk/by-label/NIXBOOT`, since that
system wouldn't boot on the disko layout. Every host mounts it as of
2026-11-21 (vm01 and OTworkstation switched `/boot` to `by-label/NIXBOOT`)
except **latitude**: its current install predates disko (plain ext4 on
`sda2`), so `hosts/latitude/hardware.nix` has a `diskoLayout` switch. Flip it
to `true` in its own commit right before reinstalling latitude; until then the
script refuses latitude's full build (use `--no-build` to enroll keys only).

## Logs

- **Installer (ISO):** the helper logs its whole session to
  `/tmp/nixos-install.log`, copies it into the new system as
  `/var/log/nixos-install.log`, and streams it live to log01's LAN syslog
  listener (`log01.servers.internal:514`, tag `nixos-install`, filed under
  `/var/log/remote/nixos-installer/` on log01). The remote copy is best effort:
  if the name doesn't resolve within ~30 s it's skipped. Override with
  `INSTALL_LOG_HOST=<host|ip> /etc/nixos-install-helper.sh`.
- **Bootstrap and full build:** `bootstrap-autobuild` writes to the journal
  (persistent). `common.nix`'s rsyslog forwards it to the fleet collector,
  queueing on disk until Tailscale is up.

## Other notes

- **Full configs still work from the ISO** (they're listed after the
  bootstrap ones), but they build everything on the ISO.
- **New host:** add it to `nixosConfigurations`, `bootstrapHardware` and
  `diskoConfigurations` in `flake.nix`, and to `peers`/`hostKeys` in
  `distributed-builds.nix` (any placeholder ed25519 key; `enroll-host.sh`
  replaces it with the real one).
- **Reinstalling an existing host:** same flow. `enroll-host.sh` replaces its
  old age key and host key.
- **Syncthing:** a reinstall generates a new device ID; update `deviceIds` in
  `modules/syncthing-declarative.nix`.
