# TODO

Open items from the 2026-11-16 full-repo review. Fixes already made in that
review are in commits `476dab5` and `ff3d200`.

## 0. Deploy the 2026-11-16 fixes

- [ ] latitude: `sudo nixos-rebuild switch --flake .#latitude` (mostly cache
      downloads now that the openldap overlay is gone), then restart Claude
      Code so it picks up mcp-nixos from `~/.claude.json`. Check with
      `claude mcp list`.
- [ ] Other NixOS hosts: `nix-sync`.

## 1. NetFlow on vm02 (OPNsense → goflow2 → Wazuh): broken

OPNsense (`192.168.10.1`) exports NetFlow v9 to vm02 (ex-log01, 192.168.10.22) UDP 2055, and goflow2
(`~/git/goflow2-netflow` on vm02, run by `goflow2-docker.service`) decodes
it. Two separate faults mean Wazuh gets almost nothing useful.

### 1a. logrotate cuts goflow2 off every night: fix known, not applied

- **Cause:** the `remote-logs` logrotate rule in `modules/syslog-bridge.nix` (was `hosts/log01/default.nix`)
  covers `/var/log/remote/*/*.log`, including
  `OPNsense.internal/netflow.log`. It renames and compresses the file and
  sends a reload signal to rsyslog only. goflow2 keeps its file descriptor
  open on the deleted file, so `netflow.log` is gone and Wazuh has nothing to
  tail until goflow2 restarts. That's why a `netflow.log-*.gz` exists only for
  days after a restart (Nov 1, 2, 3, 5, 9, 15, 16).
- **Evidence (2026-11-16):** `docker exec goflow2 ls -l /proc/1/fd` showed
  `3 -> /out/netflow.log-20261116 (deleted)`, 710 MB and growing about
  1.1 GB/day. That space stays used until the container restarts.
- [x] Add `copytruncate = true;` to `services.logrotate.settings.remote-logs`.
      This is safe: goflow2 opens the file with `O_APPEND` (`fdinfo` flags
      `02102001`), and so does rsyslog.
- [x] Then run `docker restart goflow2` once on vm02 (then log01), to get a live
      `netflow.log` back and free the deleted file's space.
- [x] Afterwards, confirm netflow events show up in Wazuh (rule 100500 in
      `wazuh-tailscale`'s `netflow-rules.xml`). Verified 2026-11-16 in the manager archives and with wazuh-logtest. The indexer wasn't checked.

### 1b. Every record has `bytes: 0, packets: 0`: root cause found, fix applied

- **Root cause (2026-11-16, template capture decoded with tshark):** OPNsense's
  v9 templates (256 IPv4, 259 IPv6) are standard: `IN_PKTS`(2)/`IN_BYTES`(1)
  at record offsets 16–23 hold the real counters, then
  `OUT_PKTS`(24)/`OUT_BYTES`(23) at 24–31, which are always 0. goflow2
  (`producer/proto/producer_nf.go`) decodes **both** pairs into the same
  `Bytes`/`Packets` fields, so the trailing zeros overwrite the real values.
- A mapping can't suppress that overwrite (the default switch still runs
  after `MapCustomNetFlow`). So the fix copies fields 1/2 into custom protobuf
  fields `in_bytes`/`in_packets` (index 1001/1002) and renames them to
  `bytes`/`packets` on output, leaving the native ones out of
  `formatter.fields`. Wazuh rule 100500 needs no change.
- [x] `mapping.yaml` added to `~/git/goflow2-netflow` on vm02 (then log01), mounted
      read-only and passed as `-mapping=/mapping.yaml` in `docker-compose.yml`.
      Note: `formatter.fields` is a whitelist, so the always-empty keys (MACs,
      VLANs, MPLS, AS path, …) are now dropped from the JSON.
- [x] Confirm in Wazuh Discover that netflow events show non-zero bytes.
- [x] Optional: report upstream. goflow2 shouldn't let `OUT_*` clobber `IN_*`
      when a template carries both. Already reported as netsampler/goflow2#524, with a fix in PR #593. Both got a 👍 on 2026-11-16. The goflow2-netflow README has the steps to drop `mapping.yaml` once a fixed release ships.

### 1c. Related

- [x] `goflow2-netflow` on vm02 (then log01) is `git init`'d with files staged, but has no
      commits and no remote. Commit it, create a private GitHub repo, and push. Done 2026-11-16: github.com/fkadriver/goflow2-netflow (private).
- [x] vm02's (then log01) root disk at 86–89%. Found on 2026-11-16: not the indexer
      (9.8 GB). The causes:
  - Wazuh `logs/archives` + `alerts` (24 GB) are never deleted, and 5 days
    were never gzipped. Those days were gzipped by hand, and the new
    `wazuh-log-retention` timer keeps 60 days.
  - `/var/log/messages` (5.4 GB) never rotated. `files` was one
    space-separated string, which became a single bogus quoted path. Now a
    list.
  - `messages` was full of remote OPNsense/pihole traffic. It was also
    forwarded twice, through two omfwd actions that shared queue file
    `collectorfwd`, which corrupted it (798615 messages lost on Nov 15).
    Remote inputs now use their own `remote` ruleset and `relayfwd` queue.
- [x] After deploying: check that `/var/log/messages` rotates within the hour,
      that `/var/log/remote/*` and the collector still get OPNsense/pihole,
      and that no new `collectorfwd.bad.*` dirs appear. Then
      `sudo rm -rf /var/spool/rsyslog/collectorfwd.bad.*`. All done 2026-11-16.
- [x] Still large but left alone: Wazuh `queue/vd/feed` (12 GB, the
      vulnerability-detector feed) and `/nix/store` (18 GB, weekly GC).

## 2. Infrastructure

- [ ] **pihole01:** migrate from the archived `nix-community/raspberry-pi-nix`
      to `nvmd/nixos-raspberrypi`. Config done 2026-11-17: vendor kernel
      6.18.59 from its cachix (no more emulated builds, libbpf patch gone),
      generational `kernel` bootloader on a 1 GiB FIRMWARE (fixes the
      firmware-copy deadlock), new card seeded with the old identity via
      `scripts/seed-pihole-card.sh`. Remaining:
  - [x] Flash + seed the new card, swap it in, verify DNS/FTL/Tailscale.
        Done 2026-11-18: booted 6.18.59 on the new generation, same age key
        and Tailscale node, 188k gravity domains. First boot needed a manual
        Bitwarden re-sync (no RTC, see docs) and exposed a fresh-card
        `pihole-ftl-setup` abort (fixed in pihole.nix, not yet deployed).
        Old card is the fallback.
  - [x] One `deploy-piholes.sh` run to prove `nixos-rebuild boot` + reboot.
        Done 2026-11-18 08:58: pihole01 booted the new generation (deploy
        check passed), FIRMWARE holds nixos/{default,1-default,2-default},
        and the pihole-ftl-setup fix is deployed. pihole02 got hosts only.
  - [x] After merging to main: rebuild vm01 so its nix daemon trusts
        `nixos-raspberrypi.cachix.org` (`pi-builder.nix`). Until then the
        Pi kernel on vm01 is only there because it was copied from latitude,
        and it is NOT GC-rooted there (the deploy's GC root is on latitude):
        vm01's next nix-gc (Mon 2026-11-23) deletes it. Do it before then.
        Done 2026-11-18: vm01 at e8123df trusts the cache.
  - [ ] Optional: add the cache to nas01's pull-through proxy.
  - [x] **Replace pihole02 (Pi 3B).** Done in code 2026-12-14: backup DNS
        moved onto vm02 (ex-log01, x86) at 192.168.10.11; `modules/pihole.nix`
        split into a host-agnostic core + `pihole-pi.nix`. Cutover steps are in
        the fleet rebalance item below.
- [ ] <!-- now: Fleet rebalance --> **Fleet rebalance (2026-12-14): Wazuh → vm01, log01 → vm02,
      pihole02 → vm02.** Code is on main; the live cutover, in order:
  1. [x] Wazuh to vm01. Done 2026-12-14: all agents reconnected, tailnet
         node unchanged. Old May-2026 wazuh-tailscale_* volumes on vm01 had to
         be removed first; the rebuild's bitwarden-secrets-sync ran the old
         script, so it needed a `systemctl restart bitwarden-secrets-sync`.
         ~/wazuh-migrate.tar.zst on vm01 deleted 2026-12-15. vm01: `git pull` (git-sync), `sudo nixos-rebuild
         switch --flake .#vm01` (wazuh-docker is skipped until the repo exists).
         log01: `git pull`, then `sudo bash scripts/migrate-wazuh.sh export vm01`.
         vm01: `sudo bash scripts/migrate-wazuh.sh import`. Check `docker ps`,
         `tailscale status | grep wazuh`, the dashboard, `agent_control -l`
         (agents reconnect on their own; the node name is unchanged).
  2. [x] (done 2026-12-14) On the manager, move groups `github-monitor` and `tailscale-monitor`
         from the log01 agent to vm01's (`agent_groups -a -i <id> -g <group>`);
         the commands they run now live on vm01.
  3. [x] (done 2026-12-14) Power off pihole02 for good, then remove it from the Tailscale admin
         console (vm02 is about to claim .11).
  4. [x] (done 2026-12-14; Tailscale name followed on its own, old volumes
         removed) log01 → vm02: `sudo nixos-rebuild boot --flake .#vm02` on log01
         and reboot (boot, not switch: NetworkManager → static addressing
         mid-switch can drop the session), then `sudo tailscale set --hostname=vm02`, and rename the machine
         in the Tailscale admin console if it doesn't follow. Clean up the old
         stack there: `docker compose down` in ~/git/wazuh-tailscale, `docker
         volume rm` the wazuh-tailscale_* volumes, remove the checkout.
  5. [x] (done 2026-12-14: vm02 = agent 013, log01/002 removed) Wazuh agent rename: remove agent `log01` on the manager, `sudo rm
         /var/ossec/etc/client.keys` on vm02, `systemctl restart
         wazuh-agent-enroll`; add vm02 to groups `docker-hosts`, `smart-monitor` and `netflow`
         (log01's agent 002 had default, docker-hosts, smart-monitor, netflow).
  6. [x] (done 2026-12-14/15, incl. Tailscale node and Aruba port names) OPNsense: the full list is in jen_acres-network
         docs/08_SECURITY_HARDENING.md ("OPNsense changes for the 2026-12-14 fleet
         rebalance"). **Done 2026-12-14:** changed the Logging target hostname
         log01.warthog-royal.ts.net → vm02.warthog-royal.ts.net. The old name no
         longer resolves, and syslogd only works on its cached address until it
         next restarts. Also rename the .22 host entry, and delete the pihole02
         and log01-2nd-NIC entries. NetFlow is by IP and needs no change.
  7. [x] (done 2026-12-14 16:31: booted new generation, DNS/serve OK, syslog
         verified arriving on vm02) `deploy-piholes.sh pihole01` so it forwards syslog to vm02 instead of
         log01.
  8. [x] (wired up 2026-12-14, 2f71167: streams cam-224203405 / cam-214418849,
         1080p MJPEG, both clean at ~21-23 fps at once on the shared USB 2.0 bus.
         Still to do: print mounts, mount/aim them, then rename the streams.
         214418849 has a broken base; fine once it's in a printed mount. Note: a cold
         /api/frame.jpeg snapshot returns the camera's garbled first frame (UVC
         start-up); take snapshots while a stream is running.) Plug in both Poly Studio P5 cams on vm02, `ls -l /dev/v4l/by-id/
         /dev/v4l/by-path/`, fill in `services.cameraStreams.usbCameras` in
         hosts/vm02/default.nix, rebuild, check https://vm02.warthog-royal.ts.net:8443/.
  9. [x] (done 2026-12-14, wazuh-tailscale 9867e65; apply-ha-silence-monitors.sh
         and deploy-manager.sh run on vm01 2026-12-15, rule 101100 live with vm02) Update the wazuh-tailscale repo's README/scripts that say log01
         (deploy-manager.sh, apply-ha-silence-monitors.sh, README diagrams).
  10. [x] (done 2026-12-15; migration tarball on vm01 deleted too) Optional: drop the now-unused `nixos-hardware` flake input
          (`nix flake lock` after removing it from flake.nix).
- [ ] **Tether:** upstream `nix/module.nix:109` still sets
      `services.avahi.publish.{enable,userServices}`. That's the one eval
      warning left on latitude. Open an issue or PR on zackb/tether.

## 3. Dead and unused code

- [x] `modules/desktop-minimal.nix`: no host imports it. Archived to
      `archive/modules/` and removed from CLAUDE.md (2026-11-17).
- [x] `modules/dnclient.nix` / `modules/nebula.nix`: unused while the Nebula
      migration is paused. Consider moving them to `archive/` (resume path is
      in `docs/nebula.md`). Moved 2026-11-17.
- [x] **nas01**, leftovers from the decommissioned nas01-backup VM:
  - `virtualisation.libvirtd`;
  - `cloud-utils`;
  - the borg job's `after`/`wants` on `libvirtd.service`;
  - `LIBVIRT_DEFAULT_URI` in bash `initExtra`;
  - `hosts/nas01/nas01-backup-{domain.xml,setup.sh,vm-restore.sh}`
    (`setup.sh` doesn't even parse under shellcheck);
  - the commented `environment.etc` lines.

  Everything stays in git history. All removed 2026-11-17; the VM disk image
  stays on disk and in the borg job.
- [x] **nas01:** the `immich` user still has a login shell and the `docker`
      group, which is root-equivalent. The containers moved to vm01, so it only
      needs to own `/pool/photos` (uid 991, gid 989). Shell and `docker`
      removed, uid/gid now pinned (2026-11-17).
- [x] **vm01:** remove the one-time `wazuhFreshInstall` / `wazuhReEnroll`
      activation scripts from the 4.14.5 migration (marker
      `/var/ossec/etc/.fresh-install-4145`).
- [x] `MIGRATION-STEPS.md`: that Bitwarden migration is finished. Delete it.
- [x] `scripts/sync-nixos-hosts.sh`: the `airbook` branches are dead, since
      airbook isn't in `HOSTS`.
- [x] Sweet Home 3D is installed twice: `3d-printing.nix` (`pkgs`) and
      `home-design.nix` (`pkgsNixos`). Keep only the `home-design.nix` one.
- [x] `font.nix` / `3d-printing.nix`: the `if pkgs ? "x" then ...` guards are
      all true on current nixpkgs. Simplify them to plain lists.
- [x] `printing.nix`: `extraConf` holds only a comment. `cups-pdf-to-pdf` is
      installed but never configured. `gutenprint`/`gutenprintBin` do nothing
      for the Canon LBP162 laser.

## 4. Replacements and version bumps

- [x] `modules/herdr.nix`: `pkgs.herdr` is now in nixpkgs (same 0.9.5, cached).
      Drop the hand-rolled fetch. Done 2026-11-17: `modules/herdr.nix` removed,
      `pkgs.herdr` in daily-driver (airbook keeps its fetch: no x86_64-darwin).
- [x] `hddtemp` in `common.nix`: unmaintained since 2008. Use the `drivetemp`
      kernel module with `sensors`, or `smartctl -A`. Done: `drivetemp` loaded
      in common.nix.
- [x] LAN-Orangutan 3.3.8 → 3.4.2 (`common.nix`). Update both hashes.
      3.4 dropped the bare binary tarballs; now unpacked from the `.deb`.
- [x] wtfi2 0.6.0 → 0.10.0 (`hosts/latitude/default.nix`).
- [x] `font.nix`: Great Vibes, Allura and Parisienne are fetched from a moving
      `github.com/google/fonts/raw/main` URL with a fixed hash, so they'll
      break when those files change. Use
      `google-fonts.override { fonts = [ ... ]; }`. The dafont downloads have
      the same moving-URL risk. Done differently: the override pulls the whole
      ~1 GB repo, so the URLs are pinned to a google/fonts commit instead
      (hashes unchanged). dafont has no versioned URLs; left as is.
- [x] `font.nix`: re-check `font-manager`. Still not in the binary cache on
      2026-11-16, so presumably still failing to build. Builds again
      (2026-11-17, built locally, not cached); re-added to the viewer list.
- [x] `printing.nix`: try `model = "everywhere"` (IPP Everywhere) for the
      LBP162 instead of the generic PostScript driver
      (`drv:///sample.drv/generic.ppd`), if it supports AirPrint. It does
      (AirPrint 1.7, pwg-raster/URF, no PostScript); switched 2026-11-17.
      Uses a committed driverless PPD (`model = "everywhere"` restart-looped
      CUPS: the printer was unreachable at `ipp://LBP162`, now `LBP162.local`),
      and cups-browsed is off (it made a duplicate queue). Test print OK.
- [x] `borg-backup.nix`: replace the `lib.recursiveUpdate { ... } (optionalAttrs ...)`
      merge with `mkMerge [ ... ]`, the standard way to combine module config.
      Done; borg config evaluates identically on vm01 and OTworkstation.

## 5. Small bugs and hardening

- [x] `esphome-flash.nix`: the error message says it expects a CH340
      (`1a86:7523`), but the udev rules match FTDI (`0403:6001`, M5Stack) and
      Espressif (`303a:1001`).
- [x] `forscan.nix`: the FTDI `0403:6001` rule also matches the M5Stack Atom,
      so it gets `/dev/obdlink-ex` too. Exclude `ATTRS{product}=="M5stack"`.
- [x] **nas01 exports:** `/home/scott/git/idrive360` is exported
      `rw,no_root_squash` to sands-bak01, so root there can write anything as
      root. sands-bak01 only reads it, so use `ro` (and `root_squash` if
      possible).
- [x] `distributed-builds.nix` and the latitude/vm01 `Host localhost` blocks
      set `StrictHostKeyChecking no`. Pin host keys with
      `programs.ssh.knownHosts`, as `borg-backup.nix` already does for nas01.
- [x] `laptop-kde.nix` `kdeShortcuts`: the `command -v` check on a store path
      is always true, and `mkdir -p /home/scott/.config` as root can leave it
      root-owned on a fresh install.
- [x] `docs/adding-hosts.md`: `nixos.wiki` → `wiki.nixos.org`.
