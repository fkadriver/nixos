{ inputs, ... }@flakeContext:
# Stage-1 "bootstrap" system for a staged install (see docs/installing.md).
#
# The installer ISO installs `<host>-bootstrap` (generated per host in
# flake.nix): the host's own hardware.nix plus this module. Everything here
# is small and in the public binary cache, so the install never builds
# anything big inside the ISO's RAM disk (the airbook's first install died
# compiling orca-slicer there). It deliberately includes the pieces the full
# build needs as a *build environment*:
#   - Tailscale, joined interactively by `bootstrap-join`, so the nas01
#     cache proxy (:8383) and peers are reachable
#   - sops-nix + Bitwarden, so once scripts/enroll-host.sh has added this
#     host's age key, a rebuild delivers id_ed25519_legacy, which peer
#     substitution needs
#   - distributed-builds, so the final build fetches fleet-built paths from
#     peers and offloads big builds to latitude/vm01
# The host's full config replaces all of this in enroll-host.sh's last step,
# or, for a stick seeded by scripts/prepare-host.sh, in bootstrap-autobuild
# below, which needs no login or second machine at all.
{ config, lib, pkgs, ... }:
let
  host = config.networking.hostName;
  pubKeyFile = "/var/lib/sops-nix/key.pub";
  # Created by the installer when it installed pre-enrolled keys from a
  # prepare-host.sh seed; removed once the full config is switched to.
  autobuildMarker = "/var/lib/bootstrap/autobuild";

  # Tailscale OAuth client (scopes devices:core + auth_keys, tag:device).
  # Bitwarden login item "Nixos Tailscale Auth": username = client ID,
  # password = client secret. Fetched only by this bootstrap config, used
  # once by tailscaleJoin below and then deleted from /run; the full config
  # never references it.
  oauthItemId = "f50b546e-d55b-4dee-a36b-b519013279d6";
  oauthIdFile = "/run/bitwarden-secrets/tailscale_oauth_id";
  oauthSecretFile = "/run/bitwarden-secrets/tailscale_oauth_secret";

  # Replace any stale node with this host's name, then join with a
  # single-use key minted for this boot. Exit codes: 0 joined, 1 failed
  # (retry), 2 refused (an online node already uses the name).
  tailscaleJoin = pkgs.writeShellScript "bootstrap-tailscale-join" ''
    set -euo pipefail
    PATH=${lib.makeBinPath [ pkgs.curl pkgs.jq pkgs.coreutils config.services.tailscale.package ]}
    api=https://api.tailscale.com/api/v2
    log() { echo "[tailscale-join] $*"; }

    # $(cat) drops the trailing newline the Bitwarden sync writes (sent
    # as-is via @file it made every token request a 401). Process
    # substitution keeps the values out of curl's argv.
    oauth_id=$(cat ${oauthIdFile})
    oauth_secret=$(cat ${oauthSecretFile})
    token=$(curl -fsS --max-time 30 \
      --data-urlencode "client_id@"<(printf %s "$oauth_id") \
      --data-urlencode "client_secret@"<(printf %s "$oauth_secret") \
      "$api/oauth/token" | jq -r '.access_token // empty') || token=""
    unset oauth_secret
    [ -n "$token" ] || { log "OAuth token request failed"; exit 1; }
    auth=(-H "Authorization: Bearer $token")

    # Same OS hostname (covers renamed copies like ${host}-1 too).
    devices=$(curl -fsS --max-time 30 "''${auth[@]}" "$api/tailnet/-/devices?fields=all") \
      || { log "Listing devices failed (OAuth client needs devices:core)"; exit 1; }
    matches=$(jq -c --arg h "${lib.toLower host}" \
      '[.devices[] | select(((.hostname // "") | ascii_downcase) == $h)]' <<<"$devices")
    if jq -e 'any(.[]; .connectedToControl == true)' <<<"$matches" >/dev/null; then
      log "An ONLINE node already uses the name ${host}:"
      jq -r '.[] | select(.connectedToControl) | "  \(.name) (\(.addresses[0]))"' <<<"$matches"
      log "Refusing to delete a live machine. Remove it in the admin console (or shut it down)."
      exit 2
    fi
    for row in $(jq -r '.[] | "\(.nodeId // .id)|\(.name)|\((.tags // []) | index("tag:device") != null)"' <<<"$matches"); do
      IFS='|' read -r id name tagged <<<"$row"
      if [ "$tagged" != true ]; then
        log "Skipping $name: not tag:device, so not one of ours to delete"
        continue
      fi
      log "Deleting stale offline node $name ($id)"
      curl -fsS --max-time 30 -X DELETE "''${auth[@]}" "$api/device/$id" >/dev/null \
        || { log "Deleting $name failed (OAuth client needs devices:core write)"; exit 1; }
    done

    keyfile=$(mktemp -p /run)
    trap 'rm -f "$keyfile"' EXIT
    curl -fsS --max-time 30 "''${auth[@]}" -H 'Content-Type: application/json' \
      -d '{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":false,"preauthorized":true,"tags":["tag:device"]}}},"expirySeconds":3600,"description":"bootstrap ${host}"}' \
      "$api/tailnet/-/keys" | jq -r '.key // empty' > "$keyfile" || true
    [ -s "$keyfile" ] || { log "Could not create an auth key (check the OAuth client's scopes/tags)"; exit 1; }
    tailscale up --auth-key="file:$keyfile" --ssh --accept-routes \
      --advertise-tags=tag:device --hostname=${host}
    log "Joined with a single-use key"
  '';

  bootstrapJoin = pkgs.writeShellScriptBin "bootstrap-join" ''
    set -euo pipefail
    echo "=== Joining the tailnet as ${host} (tag:device) ==="
    echo "Open the login URL below on another device and approve it."
    # sudo tailscale is NOPASSWD for scott (user-scott.nix).
    sudo tailscale up --ssh --accept-routes --advertise-tags=tag:device --hostname=${host}
    echo
    echo "Joined. This host's sops age public key:"
    cat ${pubKeyFile}
    echo
    if [ -e ${autobuildMarker} ]; then
      # Seeded install: keys are already enrolled, so just (re)start the
      # build that was waiting for Tailscale.
      echo "Keys were pre-enrolled; starting bootstrap-autobuild."
      sudo systemctl start --no-block bootstrap-autobuild
      echo "Follow it with: journalctl -fu bootstrap-autobuild"
    else
      echo "Next, on any enrolled fleet host (e.g. latitude, vm01):"
      echo "  ~/git/nixos/scripts/enroll-host.sh ${config.networking.hostName}"
    fi
  '';
in
{
  imports = [
    inputs.self.nixosModules.common
    inputs.self.nixosModules.user-scott
    inputs.self.nixosModules.wireless
    inputs.self.nixosModules.bitwarden
    inputs.self.nixosModules.bitwarden-scott
    inputs.self.nixosModules.distributed-builds
  ];

  config = {
    system.nixos.label = "bootstrap";

    # Standard disko layout (modules/disko-config.nix), forced here so the
    # bootstrap boots even on hosts whose hardware.nix still mounts the old
    # install by UUID. enroll-host.sh refuses to switch such a host to its
    # full config until that hardware.nix is fixed too.
    fileSystems."/" = lib.mkForce {
      device = "/dev/mapper/main_vg-root";
      fsType = "ext4";
      options = [ "noatime" ];
    };
    fileSystems."/boot" = lib.mkForce {
      device = "/dev/disk/by-label/NIXBOOT";
      fsType = "vfat";
      options = [ "fmask=0077" "dmask=0077" ];
    };
    swapDevices = lib.mkForce [ { device = "/dev/mapper/main_vg-swap"; } ];
    boot.initrd.kernelModules = [ "dm-snapshot" ];
    # The disko layout is always EFI; some hosts (vm01) set the loader in
    # default.nix rather than hardware.nix.
    boot.loader.systemd-boot.enable = lib.mkDefault true;
    boot.loader.efi.canTouchEfiVariables = lib.mkDefault true;

    # sops-nix generates the age key at activation (its generate-age-key
    # step runs even while decryption still fails, before enrollment).
    # Publish the public half world-readable so enroll-host.sh can read it
    # without sudo.
    sops.age.generateKey = true;
    system.activationScripts.bootstrapAgePubkey = lib.stringAfter [ "generate-age-key" ] ''
      if [ -f ${config.sops.age.keyFile} ]; then
        ${pkgs.age}/bin/age-keygen -y ${config.sops.age.keyFile} > ${pubKeyFile}.tmp
        chmod 644 ${pubKeyFile}.tmp
        mv ${pubKeyFile}.tmp ${pubKeyFile}
      fi
    '';

    # Same as the fleet: sshd on loopback, key auth. It also creates the
    # /etc/ssh host key that Tailscale SSH presents and the full config
    # keeps, so enroll-host.sh can pin it in distributed-builds.nix.
    services.openssh = {
      enable = true;
      listenAddresses = [ { addr = "127.0.0.1"; port = 22; } ];
      settings.PasswordAuthentication = false;
    };

    environment.systemPackages = [ bootstrapJoin pkgs.age pkgs.git ];

    services.bitwarden.secrets = {
      tailscale_oauth_id = { name = "tailscale_oauth_id"; itemId = oauthItemId; field = "username"; };
      tailscale_oauth_secret = { name = "tailscale_oauth_secret"; itemId = oauthItemId; field = "password"; };
    };
    # Only a seeded first boot (bootstrap-autobuild) may use the OAuth
    # client. Anywhere else (e.g. enroll-host.sh's bootstrap rebuild) drop
    # it as soon as the sync writes it.
    systemd.services.bitwarden-secrets-sync.serviceConfig.ExecStartPost = [
      "${pkgs.bash}/bin/bash -c '[ -e ${autobuildMarker} ] || rm -f ${oauthIdFile} ${oauthSecretFile}'"
    ];
    # Don't let tailscaled-autoconnect join with the fleet's reusable key
    # before bootstrap-autobuild has removed a stale node of the same name
    # (that join comes up as <host>-1).
    services.tailscale.authKeyFile = lib.mkForce null;

    # Seeded (unattended) install: on first boot, join Tailscale with the
    # OAuth client from Bitwarden (it decrypts because the installer
    # pre-placed the age key), replacing any stale node with this name, wait
    # for Bitwarden's SSH keys, then build and switch to the full config and
    # reboot into it. Output also goes to the console so the screen shows
    # progress; rsyslog ships the journal to the fleet collector once the
    # host is on the tailnet.
    systemd.services.bootstrap-autobuild = {
      description = "Build and switch to the full ${host} config (seeded install)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "tailscaled.service" "bitwarden-secrets-sync.service" ];
      unitConfig = {
        ConditionPathExists = autobuildMarker;
        # Belt and braces: don't stop this unit if a rebuild removes it
        # (the build itself uses `nixos-rebuild boot`, see below).
        X-StopOnRemoval = false;
      };
      restartIfChanged = false;
      path = [
        config.system.build.nixos-rebuild config.nix.package
        config.services.tailscale.package pkgs.git pkgs.util-linux pkgs.coreutils pkgs.systemd
        # ssh-ng:// substituters (fleet peers) and remote builders need it;
        # without it the build falls back to cache.nixos.org and compiles
        # whatever only the fleet has (vmtest, 2026-12-07).
        config.programs.ssh.package
      ];
      environment.HOME = "/root";
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
      script = ''
        log() { echo "[bootstrap-autobuild] $*"; }
        log "Seeded install of ${host}: joining Tailscale"
        n=0
        legacy_key=/run/bitwarden-secrets/tailscale_auth_key
        until tailscale status --peers=false >/dev/null 2>&1; do
          rc=1
          if [ -s ${oauthIdFile} ] && [ -s ${oauthSecretFile} ]; then
            rc=0; ${tailscaleJoin} || rc=$?
            # Any failure other than a refusal counts as 1 (set -e in the
            # join script can exit with curl's own status).
            [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ] && rc=1
            # Refused (a live node has this name): don't fall back to the
            # reusable key, which would join as ${host}-1 next to it.
            [ "$rc" -eq 2 ] && log "Waiting; fix the name clash and this retries."
          fi
          if [ "$rc" -eq 1 ] && [ "$n" -ge 30 ] && [ -s "$legacy_key" ]; then
            # No working OAuth client after 5 min: old behaviour, reusable key.
            log "Tailscale OAuth join unavailable; joining with the reusable auth key"
            tailscale up --auth-key="file:$legacy_key" --ssh --accept-routes \
              --advertise-tags=tag:device --hostname=${host} \
              || log "tailscale up with the reusable key failed; retrying"
          fi
          n=$((n + 1))
          if [ "$n" -eq 60 ]; then
            log "Tailscale still isn't up after 10 min."
            log "Log in as scott and run bootstrap-join; this build continues once it's up."
          fi
          sleep 10
        done
        # The OAuth client is only for this join.
        rm -f ${oauthIdFile} ${oauthSecretFile}
        log "On the tailnet as $(tailscale status --json | ${pkgs.jq}/bin/jq -r .Self.DNSName)"

        # Peer substitution needs id_ed25519_legacy from Bitwarden; without it
        # the build still works, just with fewer caches.
        for _ in $(seq 1 60); do
          [ -s /home/scott/.ssh/id_ed25519_legacy ] && break
          sleep 10
        done
        [ -s /home/scott/.ssh/id_ed25519_legacy ] \
          || log "Bitwarden SSH keys haven't arrived; building without fleet peers"

        repo=/home/scott/git/nixos
        if [ -d "$repo/.git" ]; then
          runuser -u scott -- git -C "$repo" pull -q --ff-only
        else
          runuser -u scott -- git clone -q https://github.com/fkadriver/nixos "$repo"
        fi
        log "Building ${host} at $(runuser -u scott -- git -C "$repo" log --oneline -1)"
        # This runs as root on scott's checkout; without this Nix's libgit2
        # refuses it ("repository path ... is not owned by current user").
        git config --global --get-all safe.directory | grep -qxF "$repo" \
          || git config --global --add safe.directory "$repo"
        # `boot`, not `switch`: the full config doesn't define this unit, so
        # a switch reloads systemd under it, it falls back to the default
        # 90 s start timeout and gets killed before the cleanup and reboot
        # (airbook reinstall, 2026-12-07). The reboot activates it instead.
        nixos-rebuild boot --flake "$repo#${host}"
        rm -f ${autobuildMarker} ${oauthIdFile} ${oauthSecretFile}
        log "Full ${host} config is the boot default; rebooting into it in 10 s"
        sleep 10
        systemctl reboot
      '';
    };

    services.getty.helpLine = ''

      ==========================================
      ${host}: bootstrap stage (not the full config yet)
      ==========================================
      Installed from a prepare-host.sh stick? Then nothing to do: it builds
      the full config by itself (journalctl -fu bootstrap-autobuild).
      Otherwise:
      1. Log in as scott and run:   bootstrap-join
         (joins Tailscale; open the URL it prints)
      2. Then on any enrolled fleet host (latitude, vm01, ...) run:
            ~/git/nixos/scripts/enroll-host.sh ${host}
         (adds this host's age key, then builds the full config)
    '';
  };
}
