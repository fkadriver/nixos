{ inputs, ... }@flakeContext:
# Shared Claude Code login for scott on every host that installs claude-code
# (imported by daily-driver, vscode-server and laptop-minimal).
#
# The token is a long-lived OAuth token from `claude setup-token`, stored in
# sops as claude/oauth_token by scripts/set-claude-token.sh. Claude Code reads
# it from CLAUDE_CODE_OAUTH_TOKEN, so no host needs its own `claude` login.
# This deliberately doesn't share ~/.claude/.credentials.json: that holds a
# refresh token that rotates, and hosts sharing one would sign each other out.
#
# Enabled automatically once the secret exists. sops-nix fails activation on
# a missing key, so the module checks the (plaintext) key names in
# secrets.yaml at eval time instead of declaring the secret unconditionally.
{ config, lib, ... }:
let
  secretsFile = ../secrets/secrets.yaml;
  hasToken = builtins.match "(.*\n)?claude:\n +oauth_token:.*"
    (builtins.readFile secretsFile) != null;
  path = config.sops.secrets."claude/oauth_token".path;
in
lib.mkIf hasToken {
  sops.secrets."claude/oauth_token" = {
    sopsFile = secretsFile;
    owner = "scott";
    mode = "0400";
  };

  # Login shells (tmux panes, SSH, the desktop session). Only scott can read
  # the file, so other users simply don't get the variable.
  environment.extraInit = ''
    if [ -r ${path} ]; then
      CLAUDE_CODE_OAUTH_TOKEN="$(cat ${path})"
      export CLAUDE_CODE_OAUTH_TOKEN
    fi
  '';
}
