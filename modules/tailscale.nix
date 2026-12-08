{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {
  config = {
    networking = {
      firewall = {
        allowPing = true;
        allowedUDPPorts = [
          config.services.tailscale.port
        ];
        enable = true;
        trustedInterfaces = [
          "tailscale0"
        ];
      };
    };
    services = {
      resolved = {
        enable = true;
        settings.Resolve = {
          DNSOverTLS = "opportunistic";
          DNSSEC = "allow-downgrade";
        };
      };
      tailscale = {
        enable = true;
        useRoutingFeatures = "both";
        extraUpFlags = [
          "--accept-routes"
          "--ssh"
        ];
        # Auto-authenticate if a host defines a tailscale_auth_key Bitwarden
        # secret (none do: the fleet joins via bootstrap.nix, see there)
        authKeyFile =
          if (config.services ? bitwarden && config.services.bitwarden.enable && config.services.bitwarden.secrets ? tailscale_auth_key)
          then "/run/bitwarden-secrets/tailscale_auth_key"
          else null;
      };
    };
  };
}
