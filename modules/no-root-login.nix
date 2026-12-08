{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {
  # No root logins on any installed host: work as scott and use sudo.
  # (Tailscale SSH denies root tailnet-wide too: jen_acres-network/tailnet.)
  config = {
    # Locked password: no console login, no `su`. Set on every activation
    # even with mutableUsers, so a root password set by hand doesn't stick.
    # sudo is unaffected. Emergency mode's sulogin refuses a locked root,
    # so recovery is an older generation, the boot-menu editor or the
    # installer stick.
    users.users.root.hashedPassword = "!";

    # sshd (loopback-only on most hosts, LAN on the Pi-holes). latitude and
    # vm01 re-allow key-only root from loopback for nixos-rebuild
    # --build-host localhost (see their default.nix).
    services.openssh.settings.PermitRootLogin = "no";
  };
}
