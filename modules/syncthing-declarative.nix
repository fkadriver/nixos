{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.syncthing-declarative;

  # Device IDs - these are public identifiers, not secrets
  deviceIds = {
    latitude      = "B4FAPKC-JTGMKTY-SE223WL-W2Y3VTT-JHU65E4-X3FUZ2C-4N62X4T-IRI75QZ";
    # Name kept from macOS days; now the NixOS airbook. Its cert/key are in
    # sops since the 2026-12-05 reinstall, so reinstalls keep this ID.
    airbook-darwin = "QGJE5EG-ZRY2EW3-IXWQ7TS-SGEMMXM-36B5ND5-RPOQB4A-6LW4BER-ZIRCBQR";
    nas01         = "A7GW6G2-42PAFDM-FULINO3-7DVGMM4-BQY726K-R5BSAV5-MMRGY4I-IYQO7AQ"; # updated 2026-08-22: T330 migration, fresh install regenerated syncthing certs
    iphone        = "SDE4XUA-P5E6GZF-EMPGWPV-POTQWCO-2VJKNC3-T2CQMJ4-4OJQTEU-SSUNDA4";
  };

  # All traffic over Tailscale - no local/global discovery or relays
  deviceAddresses = {
    latitude       = [ "tcp://latitude.warthog-royal.ts.net:22000" ];
    airbook-darwin = [ "tcp://airbook.warthog-royal.ts.net:22000" ];
    nas01          = [ "tcp://nas01.warthog-royal.ts.net:22000" ];
    iphone         = [ "tcp://scott-iphone.warthog-royal.ts.net:22000" ];
  };
in
{
  options.services.syncthing-declarative = {
    enable = mkEnableOption "Declarative Syncthing configuration";

    deviceName = mkOption {
      type = types.str;
      description = "Name of this device (e.g., 'latitude', 'airbook', 'server')";
    };

    sopsIdentity = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Install this device's Syncthing cert.pem/key.pem from sops
        (syncthing/identity/<deviceName>/{cert,key} in secrets/secrets.yaml)
        so a reinstall keeps the same device ID instead of generating a new
        one that every peer rejects. Store the identity before enabling it.
      '';
    };

    # Devices that this host acts as introducer for
    introducerFor = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "List of device names this host is an introducer for";
      example = [ "nas01" ];
    };

    # Note: autoAcceptFolders is NOT supported when using declarative folder config
    # (overrideFolders = true), as auto-accepted folders would be deleted on rebuild.
    # Non-NixOS devices (airbook-darwin via Homebrew, iphone) accept shares manually.

    folders = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          path = mkOption {
            type = types.str;
            description = "Path to the folder";
          };
          devices = mkOption {
            type = types.listOf types.str;
            description = "List of device names to share with";
          };
          ignorePerms = mkOption {
            type = types.bool;
            default = false;
            description = "Ignore permissions on this folder";
          };
          type = mkOption {
            type = types.enum [ "sendreceive" "sendonly" "receiveonly" ];
            default = "sendreceive";
            description = "Folder sync type: sendreceive (default), sendonly, or receiveonly";
          };
          versioning = mkOption {
            type = types.nullOr (types.submodule {
              options = {
                type = mkOption {
                  type = types.enum [ "simple" "trashcan" "staggered" "external" ];
                  default = "simple";
                };
                params = mkOption {
                  type = types.attrsOf types.str;
                  default = {};
                };
              };
            });
            default = null;
            description = "Versioning configuration";
          };
        };
      });
      default = {};
      description = "Folders to sync";
      example = literalExpression ''
        {
          documents = {
            path = "/home/scott/Documents";
            devices = [ "latitude" "airbook" "iphone" ];
            type = "sendonly";  # One-way sync to other devices
          };
          code = {
            path = "/home/scott/Code";
            devices = [ "latitude" "airbook" "server" ];
            type = "sendreceive";  # Full bidirectional sync (default)
            versioning = {
              type = "simple";
              params.keep = "5";
            };
          };
        }
      '';
    };

    guiUser = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Username for Syncthing GUI/API basic-auth login. Only gates direct browser access to the web GUI — API-key auth (used by syncthingtray) bypasses it.";
    };

    guiPasswordFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a runtime-deployed file (sops-nix or Bitwarden secrets — never
        a literal string) containing the plaintext GUI password. Applied to
        Syncthing's REST API at boot by a oneshot service, so the password
        itself never lands in the Nix store.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.guiPasswordFile != null) -> (cfg.guiUser != null);
        message = "services.syncthing-declarative.guiUser must be set when guiPasswordFile is set";
      }
    ];
    sops.secrets = mkIf cfg.sopsIdentity (genAttrs
      [ "syncthing/identity/${cfg.deviceName}/cert" "syncthing/identity/${cfg.deviceName}/key" ]
      (_: { owner = "scott"; mode = "0400"; }));

    # Basic Syncthing service
    services.syncthing = {
      enable = true;
      # syncthing-init copies these into configDir before Syncthing starts.
      cert = mkIf cfg.sopsIdentity config.sops.secrets."syncthing/identity/${cfg.deviceName}/cert".path;
      key  = mkIf cfg.sopsIdentity config.sops.secrets."syncthing/identity/${cfg.deviceName}/key".path;
      # Standalone daemon, no system coupling — fine on the better-cached
      # nixos-unstable input.
      package = inputs.nixpkgs-nixos.legacyPackages.${pkgs.stdenv.hostPlatform.system}.syncthing;
      user = "scott";
      dataDir = "/home/scott";
      configDir = "/home/scott/.config/syncthing";

      # Web UI settings
      guiAddress = "127.0.0.1:8384";

      # Declarative device configuration
      overrideDevices = true;
      settings.devices =
        let
          otherDevices = removeAttrs deviceIds [ cfg.deviceName ];
        in
        mapAttrs (name: id: {
          id = id;
          addresses = deviceAddresses.${name};
          # Mark this host as introducer for certain devices
          introducer = elem name cfg.introducerFor;
          # Note: autoAcceptFolders is incompatible with overrideFolders=true
        }) otherDevices;

      # Tailscale-only: disable all discovery and relay mechanisms
      settings.options = {
        globalAnnounceEnabled = false;
        localAnnounceEnabled  = false;
        relaysEnabled         = false;
        natTraversalEnabled   = false;
      };

      # Declarative folder configuration
      overrideFolders = true;
      settings.folders = mapAttrs (name: folderCfg: {
        path = folderCfg.path;
        devices = folderCfg.devices;
        ignorePerms = folderCfg.ignorePerms;
        type = folderCfg.type;
        versioning = folderCfg.versioning;
      }) cfg.folders;
    };

    # Open firewall for Syncthing
    networking.firewall = {
      allowedTCPPorts = [ 22000 ];  # Syncthing transfer
      allowedUDPPorts = [ 22000 21027 ];  # Syncthing transfer + discovery
    };

    # Ensure syncthing user can access home directory
    systemd.services.syncthing.serviceConfig = {
      UMask = "0077";
    };

    # Sets GUI basic-auth credentials via the REST API rather than
    # settings.gui.{user,password} — that path would bake the plaintext
    # password into the world-readable Nix store (the update script that
    # applies settings.* embeds the JSON verbatim in a generated unit file).
    systemd.services.syncthing-gui-auth = mkIf (cfg.guiPasswordFile != null) {
      description = "Set Syncthing GUI/API basic-auth credentials";
      after = [ "syncthing.service" "bitwarden-secrets-sync.service" ];
      wants = [ "syncthing.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "scott";
      };
      script = ''
        set -euo pipefail

        CURL="${pkgs.curl}/bin/curl -sSf"
        PASSWORD=$(cat ${cfg.guiPasswordFile})
        BODY=$(${pkgs.jq}/bin/jq -n --arg user "${cfg.guiUser}" --arg password "$PASSWORD" \
          '{user: $user, password: $password}')

        # Retry for ~60s while Syncthing is (re)starting, re-reading the API
        # key from config.xml on every attempt. A rebuild that changes the
        # Syncthing settings restarts it right as this unit runs. A single
        # attempt got curl 52 (empty reply), and curl --retry with a key read
        # once kept getting 403, because the key changed across the restart
        # (the old PUT below was wiping it).
        # Either way the unit failed and `nixos-rebuild switch` exited 4
        # (nas01, 2026-11-21).
        ok=false
        for i in $(seq 1 30); do
          API_KEY=$(${pkgs.libxml2}/bin/xmllint --xpath 'string(configuration/gui/apikey)' \
            "${config.services.syncthing.configDir}/config.xml" 2>/dev/null || true)
          # PATCH, not PUT: PUT replaces the whole gui object, which wiped the
          # API key (Syncthing then generated a new one) and could reset the
          # other gui fields.
          if [ -n "$API_KEY" ] && $CURL -X PATCH -H "X-API-Key: $API_KEY" \
              -H "Content-Type: application/json" -d "$BODY" \
              "http://127.0.0.1:8384/rest/config/gui" >/dev/null 2>&1; then
            ok=true
            break
          fi
          sleep 2
        done
        if ! $ok; then
          echo "syncthing-gui-auth: could not set GUI credentials via the REST API after 30 attempts" >&2
          exit 1
        fi

        # No restart check: a GUI change applies live (Syncthing restarts just
        # its API listener), so asking restart-required right after only
        # raced that listener restart.
      '';
    };
  };
}
