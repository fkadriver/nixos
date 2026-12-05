{ config, lib, pkgs, ... }: {
  services.syncthing-declarative = {
    enable = true;
    # Reuses the "airbook-darwin" device name so latitude/nas01 folder lists
    # need no changes. The identity (cert/key) lives in sops, so reinstalls
    # keep the device ID pinned in modules/syncthing-declarative.nix.
    deviceName = "airbook-darwin";
    sopsIdentity = true;

    folders = {
      Documents = {
        path = "/home/scott/Documents";
        devices = [ "latitude" "nas01" "iphone" ];
        versioning = {
          type = "simple";
          params.keep = "5";
        };
      };
      Photos = {
        path = "/home/scott/Photos";
        devices = [ "latitude" "nas01" ];
        versioning = {
          type = "simple";
          params.keep = "5";
        };
      };
      Downloads = {
        path = "/home/scott/Downloads";
        devices = [ "latitude" "nas01" ];
        versioning = {
          type = "simple";
          params.keep = "5";
        };
      };
      # tmp: quick transfer between personal devices (no nas01)
      tmp = {
        path = "/home/scott/tmp";
        devices = [ "latitude" "iphone" ];
      };
    };
  };
}
