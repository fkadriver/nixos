# Throwaway QEMU guest for testing the seeded install end to end
# (ISO -> vmtest-bootstrap -> OAuth Tailscale join -> full config). Small on
# purpose: the full config is just the base modules plus Bitwarden.
{ inputs, ... }@flakeContext:
inputs.nixpkgs.lib.nixosSystem {
  system = "x86_64-linux";
  specialArgs = { inherit inputs; };
  modules = [
    ./hardware.nix
    inputs.self.nixosModules.common
    inputs.self.nixosModules.user-scott
    inputs.self.nixosModules.bitwarden
    inputs.self.nixosModules.bitwarden-scott
    {
      networking.hostName = "vmtest";
      networking.networkmanager.enable = true;
      services.openssh = {
        enable = true;
        listenAddresses = [ { addr = "127.0.0.1"; port = 22; } ];
        settings.PasswordAuthentication = false;
      };
      system.stateVersion = "25.11";
    }
  ];
}
