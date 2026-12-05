#!/usr/bin/env bash
# Store a Claude Code OAuth token in sops (claude/oauth_token) so every host
# that installs claude-code logs in with it (modules/claude-token.nix).
#
# 1. Run `claude setup-token` in a terminal (it opens a browser login and
#    prints a long-lived token). Don't run it through Claude Code's `!`, or
#    the token lands in the conversation.
# 2. Run this script and paste the token at the hidden prompt.
# 3. Rebuild the hosts (nix-sync --apply, or nixos-rebuild on each), then
#    open a new login shell.
#
# Runs on any enrolled host: uses ~/.config/sops/age/keys.txt if present,
# otherwise this host's /var/lib/sops-nix/key.txt via sudo.
#
# Usage: scripts/set-claude-token.sh [--no-push]

set -euo pipefail
PUSH=true
[[ "${1:-}" == "--no-push" ]] && PUSH=false
[[ "${1:-}" == -h || "${1:-}" == --help ]] && { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; exit 0; }

cd "$(dirname "$0")/.."
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
if [[ ! -r "$SOPS_AGE_KEY_FILE" ]]; then
    SOPS_AGE_KEY=$(sudo cat /var/lib/sops-nix/key.txt); export SOPS_AGE_KEY
    unset SOPS_AGE_KEY_FILE
fi
[[ -z "$(git status --porcelain)" ]] || { echo "working tree not clean" >&2; exit 1; }
git pull -q --ff-only

read -rsp "Paste the token from 'claude setup-token' (hidden): " TOKEN; echo
TOKEN="${TOKEN//[[:space:]]/}"
[[ "$TOKEN" == sk-ant-* ]] || { echo "doesn't look like a Claude token (expected sk-ant-...)" >&2; exit 1; }

# Via stdin (as a JSON string), so the token never shows in process listings
# or touches disk unencrypted.
printf '"%s"' "$TOKEN" | sops set --value-stdin secrets/secrets.yaml '["claude"]["oauth_token"]'
unset TOKEN

git add secrets/secrets.yaml
git commit -q -m "secrets: set claude/oauth_token (scripts/set-claude-token.sh)"
$PUSH && git push -q
echo "Stored. Rebuild the hosts to install it (nix-sync --apply)."
