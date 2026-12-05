{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:
let
  # Standalone apps — safe on the better-cached nixos-unstable input.
  # The nix-ld libraries below stay on base pkgs — they bridge non-Nix
  # binaries to the system's own glibc/openssl/systemd, so they need to
  # track the same revision as the rest of the base system, not an app.
  # import (not legacyPackages): claude-code is unfree, and legacyPackages'
  # default instantiation doesn't inherit nixpkgs.config.allowUnfree.
  pkgsNixos = import inputs.nixpkgs-nixos {
    system = pkgs.stdenv.hostPlatform.system;
    config.allowUnfree = true;
  };
in {
  imports = [
    inputs.self.nixosModules.claude-token
  ];

  config = {
  # Set boot label
  system.nixos.label = "XFCE-minimal";

  # Enable the X11 windowing system.
  services.xserver.enable = true;

  # Enable the XFCE Desktop Environment.
  services.xserver.displayManager.lightdm.enable = true;
  services.xserver.desktopManager.xfce.enable = true;

  # Configure keymap in X11
  services.xserver.xkb = {
    layout = "us";
    variant = "";
  };

  # Bluetooth support
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };
  services.blueman.enable = true;  # Blueman GUI for XFCE

    # Minimal laptop applications (no Hyprland, no Bitwarden, no 3D printing, no home design)
    environment.systemPackages = with pkgsNixos; [
      # Development
      vscodium          # Install Syncing extension manually: codium --install-extension nonoroazoro.syncing
      python3Minimal
      claude-code

      # Browser
      firefox

      # Utilities
      unzip

      # Prevent screen blanking/sleep
      caffeine-ng
    ];

    # Auto-start caffeine to prevent screen blanking
    environment.etc."xdg/autostart/caffeine.desktop".text = ''
      [Desktop Entry]
      Name=Caffeine
      Comment=Prevent screen blanking
      Exec=caffeine
      Icon=caffeine
      Terminal=false
      Type=Application
      Categories=Utility;
      X-GNOME-Autostart-enabled=true
    '';

    # Dynamic linking support for non-NixOS binaries
    # Required for VSCode extensions with native binaries (like Claude Code)
    # The nix-ld module automatically sets NIX_LD and NIX_LD_LIBRARY_PATH
    programs.nix-ld = {
      enable = true;
      libraries = with pkgs; [
        # Core C/C++ libraries
        stdenv.cc.cc.lib  # libstdc++, libgcc_s

        # Compression libraries
        zlib
        zstd
        bzip2
        xz

        # Crypto and security
        openssl
        libxcrypt
        libxcrypt-legacy

        # Network libraries
        curl
        libssh

        # System libraries
        util-linux
        systemd
        attr
        acl
        libsodium

        # XML/parsing
        libxml2

        # Other common dependencies
        glib
        dbus
      ];
    };
  };
}
