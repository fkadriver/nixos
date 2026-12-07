# QEMU/KVM guest used to test the seeded install end to end (docs/installing.md).
{ config, lib, pkgs, modulesPath, ... }:
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.initrd.availableKernelModules = [ "virtio_pci" "virtio_blk" "virtio_scsi" "xhci_pci" "usb_storage" "sd_mod" "ahci" ];
  boot.initrd.kernelModules = [ "dm-snapshot" ];

  boot.loader.systemd-boot.enable = lib.mkDefault true;
  # OVMF's NVRAM is thrown away with the VM; boot via the fallback path.
  boot.loader.efi.canTouchEfiVariables = lib.mkForce false;

  fileSystems."/" = { device = "/dev/mapper/main_vg-root"; fsType = "ext4"; };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/NIXBOOT";
    fsType = "vfat";
    options = [ "fmask=0077" "dmask=0077" ];
  };
  swapDevices = [ { device = "/dev/mapper/main_vg-swap"; } ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
