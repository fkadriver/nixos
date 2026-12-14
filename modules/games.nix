{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

let
  # Heroic runs games/winetricks through umu-launcher inside the Steam
  # Runtime (sniper) container, which inherits the host environment.
  #  - GDK_PIXBUF_MODULE_FILE points at a NixOS loaders.cache whose .so
  #    loaders the runtime's old gdk-pixbuf can't use, so its zenity 3.32
  #    (winetricks GUI) can't load PNGs and aborts on image-missing.png.
  #    nixpkgs' steam profile only unsets GIO_EXTRA_MODULES, and the heroic
  #    package doesn't expose extraProfile, so inject it via buildRuntimeEnv.
  #  - winetricks/umu want cabextract and 7z on PATH inside the FHS env.
  heroic = pkgs.heroic.override {
    steam = pkgs.steam // {
      buildRuntimeEnv = args: pkgs.steam.buildRuntimeEnv (args // {
        extraProfile = ''
          unset GDK_PIXBUF_MODULE_FILE
        '';
      });
    };
    extraPkgs = p: [ p.cabextract p.p7zip ];
  };
in
{
  config = {
    environment.systemPackages = with pkgs; [
      heroic
      wineWow64Packages.stable
      winetricks
    ];
  };
}
