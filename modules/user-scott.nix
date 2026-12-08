{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }: {
  # Every host with scott as its user also gets no root logins.
  imports = [ inputs.self.nixosModules.no-root-login ];

  config = {
    users = {
      users = {
        scott = {
          openssh.authorizedKeys.keys = [
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL4f/6/X75c3fXiXWdLLsJtWyEPxEnwCV7QqjFDLlRk7 scott@scott-ThinkPadT450S"
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMCEZ2VtynYrL0O4tT2pbEduSXIpmc75E9VC2NH/YrMZ scott.jensen@kudelskisecurity.com"
          ];
          extraGroups = [
            "docker"
            "networkmanager"
            "wheel"
            "video"    # For backlight control
            "plugdev"  # For iPhone/iOS device access
            "adm"      # Read system logs (/var/log/remote on log01)
          ];
          hashedPassword = "$y$j9T$PwV0AT33FffSLHl9QH6Uf.$bVwBG9Vy5wH9k0QW7V4fawCa68eCtpCpAOKals3vOF0";
          isNormalUser = true;
        };
      };
    };

    # Trust scott for unrestricted nix settings (e.g. --no-sandbox, --option)
    nix.settings.trusted-users = [ "root" "scott" ];

    # Passwordless sudo for nix and system management commands
    security.sudo.extraRules = [
      {
        users = [ "scott" ];
        commands = [
          {
            command = "/nix/store/*/bin/tailscale *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/tailscale *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/nixos-rebuild *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/nix *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/nix-env *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/nix/store/*/bin/nix-env *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/nix/store/*/bin/switch-to-configuration *";
            options = [ "NOPASSWD" ];
          }
          # Reboot only — single-user hosts, so a reboot isn't disruptive to
          # anyone else. Deliberately NOT extended to shutdown/poweroff/halt,
          # which stay password-gated.
          {
            command = "/run/current-system/sw/bin/reboot";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/nix/store/*/bin/reboot";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/borg *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/nix/store/*/bin/borg *";
            options = [ "NOPASSWD" ];
          }
          # Covers `sudo env BORG_PASSCOMMAND=... borg ...`, used to feed borg
          # its repo passphrase without it appearing in shell history/argv.
          # sudo matches on the literal command (env), not the borg it execs,
          # so this needs its own rule distinct from the plain "borg *" ones above.
          {
            command = "/run/current-system/sw/bin/env BORG_PASSCOMMAND=* /run/current-system/sw/bin/borg *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/env BORG_PASSCOMMAND=* /nix/store/*/bin/borg *";
            options = [ "NOPASSWD" ];
          }
          # systemctl: start/stop/restart/status units without a password
          # (e.g. `sudo systemctl start borg-status` on nas01).
          {
            command = "/run/current-system/sw/bin/systemctl *";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/nix/store/*/bin/systemctl *";
            options = [ "NOPASSWD" ];
          }
          # ...but keep the shutdown-type verbs password-gated, matching the
          # reboot-only policy above. These must stay AFTER the systemctl
          # rules: sudoers uses the last matching entry. Guards against
          # accidents, not a security boundary — reordered flags such as
          # `systemctl -i poweroff` don't match.
          {
            command = "/run/current-system/sw/bin/systemctl poweroff*";
            options = [ "PASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/systemctl halt*";
            options = [ "PASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/systemctl kexec*";
            options = [ "PASSWD" ];
          }
        ];
      }
    ];

    # Pin GitHub's SSH host key declaratively so `git push`/`git fetch` over SSH
    # works on hosts (e.g. nas01) that have never manually accepted it into
    # ~/.ssh/known_hosts. Key verified against GitHub's published ed25519
    # fingerprint (SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU).
    programs.ssh.knownHosts.github-com = {
      hostNames = [ "github.com" ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
    };

    # SSH configuration (agent started by desktop environment)
    programs.ssh = {
      extraConfig = ''
        # Automatically add keys to agent when first used
        AddKeysToAgent yes

        # Default identity files (loaded in order)
        IdentityFile ~/.ssh/id_ed25519
        IdentityFile ~/.ssh/id_ed25519_legacy

        # GitHub
        Host github.com
          IdentityFile ~/.ssh/id_ed25519_github
          IdentitiesOnly yes

        # Legacy systems
        Host *.local 192.168.*.*
          IdentityFile ~/.ssh/id_ed25519_legacy
          IdentitiesOnly yes
      '';
    };

    # Git configuration for user scott
    programs.git = {
      enable = true;
      config = {
        user = {
          name = "Scott Jensen";
          email = "fkadriver@gmail.com";
        };
        init = {
          defaultBranch = "main";
        };
        pull = {
          rebase = false;  # Use merge strategy (can change to true for rebase)
        };
        push = {
          autoSetupRemote = true;  # Automatically set up tracking for new branches
        };
        core = {
          editor = "vim";
        };
        # Helpful aliases built into git config
        alias = {
          st = "status";
          co = "checkout";
          br = "branch";
          ci = "commit";
          unstage = "reset HEAD --";
          last = "log -1 HEAD";
          lg = "log --graph --oneline --decorate --all";
        };
      };
    };

    # Starship prompt configuration is now managed by home-manager
    # See: homeConfigurations/scott.nix
  };
}
