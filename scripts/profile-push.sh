#!/usr/bin/env bash
# Copy an app's user state from one daily-driver host to one or more others,
# so a new or rebuilt host is set up once by copying instead of by hand.
#
#   thunderbird  ~/.thunderbird (accounts, filters, address books, saved
#                passwords and OAuth tokens)
#   firefox      ~/.mozilla/firefox, or ~/.config/mozilla/firefox where a
#                newer Firefox started fresh (bookmarks, passwords,
#                extensions, settings)
#   mtga         Heroic's ~/.config/heroic (Epic login, Proton builds, game
#                settings) and ~/Games/Heroic (the MTGA install and its Wine
#                prefix, ~16 GB), plus any before/after launch scripts the
#                game settings point to. Hosts in WINED3D_HOSTS get
#                PROTON_USE_WINED3D=1 added to MTGA's settings afterwards.
#
# Nix only installs these apps (daily-driver.nix); their setup lives in the
# home directory. borg (which backs up /home) is the other way to restore it.
#
# Prompts for the source host and the destination host(s), then checks that
# the app is NOT running on any of them. Copying live profiles corrupts their
# SQLite databases, so an unreachable host (e.g. a sleeping laptop) also
# blocks the push, because nothing can be checked there. Each destination's
# existing directories are moved aside to <dir>.pre-push-<time> rather than
# deleted, so they stay available as a fallback.
#
# Login tokens are copied too. Epic (Heroic) and some sites rotate refresh
# tokens, so if one host later says it's signed out, sign in there once.
#
# All transfers use Tailscale SSH, same as the other fleet scripts.
#
# Usage:
#   profile-push <thunderbird|firefox|mtga>     (tb-push = profile-push thunderbird)

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# Daily-driver NixOS hosts (those importing modules/daily-driver.nix).
HOSTS=(latitude airbook)
# Hosts whose GPU can't run DXVK (Broadwell: no Vulkan 1.3), so MTGA needs
# Wine's OpenGL D3D instead (see hosts/airbook/base.nix).
WINED3D_HOSTS=(airbook)

SSH_OPTS=(-o ConnectTimeout=5 -o BatchMode=yes)
CURRENT_HOST="$(hostname -s | tr '[:upper:]' '[:lower:]')"

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }

APP="${1:-}"
case "$APP" in
    -h|--help) usage; exit 0 ;;
    "") read -rp "App to push (thunderbird, firefox, mtga): " APP ;;
esac
[[ $# -le 1 ]] || { usage >&2; exit 2; }

# Per app: LABEL, PROC (pgrep -f regex; a [x] bracket keeps it from matching
# the shell running it), DIRS (relative to ~), ALT_DIRS (other locations the
# app might use on a destination; moved aside too so the copy is the one it
# picks up), CHECK (file the source must have), EXCLUDES (rsync).
EXCLUDES=()
ALT_DIRS=()
case "$APP" in
    thunderbird|tb)
        APP=thunderbird LABEL=Thunderbird
        PROC='[b]in/\.?thunderbird'
        DIRS=(.thunderbird)
        CHECK=.thunderbird/profiles.ini
        # Lock files (would make the copy look "in use"), rebuilt caches,
        # crash/telemetry leftovers.
        EXCLUDES=(
            --exclude 'lock' --exclude '.parentlock'
            --exclude 'cache2' --exclude 'startupCache'
            --exclude 'Crash Reports' --exclude 'minidumps'
            --exclude 'Pending Pings' --exclude 'saved-telemetry-pings'
        ) ;;
    firefox|ff)
        APP=firefox LABEL=Firefox
        PROC='[l]ib/firefox/firefox|[b]in/\.?firefox( |$)'
        DIRS=(.mozilla/firefox)           # resolved against the source below
        ALT_DIRS=(.config/mozilla/firefox)
        CHECK=profiles.ini                # inside DIRS[0]
        EXCLUDES=(
            --exclude 'lock' --exclude '.parentlock'
            --exclude 'cache2' --exclude 'startupCache'
            --exclude 'Crash Reports' --exclude 'minidumps'
            --exclude 'Pending Pings' --exclude 'saved-telemetry-pings'
        ) ;;
    mtga|heroic)
        APP=mtga LABEL="Heroic/MTGA"
        PROC='[h]eroic|MTGA\.exe'
        DIRS=(.config/heroic Games/Heroic)
        CHECK=.config/heroic/GamesConfig/stargazer.json
        # Anchored (leading /): only Heroic's own Electron caches and
        # single-instance locks at the top of ~/.config/heroic, never
        # same-named directories inside the game or the Wine prefix.
        EXCLUDES=(
            --exclude '/Cache' --exclude '/GPUCache' --exclude '/Code Cache'
            --exclude '/DawnCache' --exclude '/Singleton*'
            --exclude '/legendaryConfig/legendary/*.lock'
        ) ;;
    *) echo -e "${RED}Unknown app '$APP' (thunderbird, firefox, mtga)${NC}" >&2; exit 2 ;;
esac

# Runs a shell snippet on $host, either locally or via Tailscale SSH (ssh
# options go *after* the host, where tailscale forwards them to ssh).
run_on() {
    local host="$1"; shift
    # </dev/null: otherwise ssh swallows stdin meant for the later prompts.
    if [[ "$host" == "$CURRENT_HOST" ]]; then
        bash -c "$*" </dev/null
    else
        tailscale ssh "scott@${host}" "${SSH_OPTS[@]}" "$*" </dev/null
    fi
}

# Prints "running", "stopped", or "unreachable" for $host.
app_state() {
    local out
    if out=$(run_on "$1" "pgrep -u \"\$(id -u)\" -f $(printf '%q' "$PROC") >/dev/null && echo running || echo stopped" 2>/dev/null); then
        echo "$out"
    else
        echo "unreachable"
    fi
}

# --- Pick source -----------------------------------------------------------
echo "Daily-driver hosts:"
for i in "${!HOSTS[@]}"; do
    mark=""; [[ "${HOSTS[$i]}" == "$CURRENT_HOST" ]] && mark="  (this host)"
    echo "  $((i + 1))) ${HOSTS[$i]}${mark}"
done

default_src=""
for h in "${HOSTS[@]}"; do [[ "$h" == "$CURRENT_HOST" ]] && default_src="$h"; done

pick_host() {  # $1 = number or name → echoes host name, or returns 1
    local sel="$1"
    if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#HOSTS[@]} )); then
        echo "${HOSTS[$((sel - 1))]}"; return 0
    fi
    for h in "${HOSTS[@]}"; do [[ "$h" == "$sel" ]] && { echo "$h"; return 0; }; done
    return 1
}

while :; do
    read -rp "Source host for $LABEL${default_src:+ [$default_src]}: " sel
    sel="${sel:-$default_src}"
    SRC=$(pick_host "$sel") && break
    echo -e "${RED}Unknown host: '$sel'${NC}"
done

# --- Pick destination(s) ----------------------------------------------------
OTHERS=()
for h in "${HOSTS[@]}"; do [[ "$h" != "$SRC" ]] && OTHERS+=("$h"); done
if (( ${#OTHERS[@]} == 0 )); then
    echo -e "${RED}No other hosts to push to.${NC}" >&2; exit 1
fi

while :; do
    read -rp "Destination host(s), space-separated [${OTHERS[*]}]: " -a sels
    (( ${#sels[@]} )) || sels=("${OTHERS[@]}")
    DESTS=(); ok=1
    for s in "${sels[@]}"; do
        if ! d=$(pick_host "$s"); then
            echo -e "${RED}Unknown host: '$s'${NC}"; ok=0; break
        fi
        if [[ "$d" == "$SRC" ]]; then
            echo -e "${RED}$d is the source; it can't also be a destination.${NC}"; ok=0; break
        fi
        [[ " ${DESTS[*]} " == *" $d "* ]] || DESTS+=("$d")
    done
    (( ok )) && break
done

# --- Confirm the app is down everywhere ---------------------------------------
ALL=("$SRC" "${DESTS[@]}")
while :; do
    echo
    echo "Checking $LABEL on: ${ALL[*]}"
    blocked=0
    for h in "${ALL[@]}"; do
        state=$(app_state "$h")
        case "$state" in
            stopped) echo -e "  ${GREEN}✓${NC} $h: not running" ;;
            running) echo -e "  ${RED}✗${NC} $h: $LABEL is RUNNING. Quit it there"; blocked=1 ;;
            *)       echo -e "  ${RED}✗${NC} $h: unreachable, can't confirm (asleep? off the tailnet?)"; blocked=1 ;;
        esac
    done
    (( blocked )) || break
    read -rp "Fix the above, then press Enter to re-check (q to abort): " ans
    [[ "$ans" == q* ]] && { echo "Aborted."; exit 1; }
done

# Firefox: use whichever profile root the source actually has, and move the
# other location aside on destinations too.
if [[ "$APP" == firefox ]] && ! run_on "$SRC" "test -f ~/${DIRS[0]}/profiles.ini"; then
    DIRS=(.config/mozilla/firefox) ALT_DIRS=(.mozilla/firefox)
fi
[[ "$APP" == firefox ]] && CHECK="${DIRS[0]}/profiles.ini"

if ! run_on "$SRC" "test -f ~/$(printf '%q' "$CHECK")"; then
    echo -e "${RED}$SRC has no ~/$CHECK; nothing to push.${NC}" >&2
    exit 1
fi

# --- Options + final confirmation --------------------------------------------
qdirs=$(for d in "${DIRS[@]}"; do printf '~/%q ' "$d"; done)
total_size=$(run_on "$SRC" "du -shc $qdirs 2>/dev/null | tail -1 | cut -f1")
echo
echo "$LABEL on $SRC: ${total_size:-?} in ${DIRS[*]/#/\~/}"

if [[ "$APP" == thunderbird ]]; then
    imap_size=$(run_on "$SRC" 'du -shc ~/.thunderbird/*/ImapMail 2>/dev/null | tail -1 | cut -f1')
    echo "  of which ${imap_size:-0} is cached IMAP mail."
    read -rp "Include cached IMAP mail? (No = destinations re-download it from the server) [Y/n]: " ans
    [[ "$ans" == [nN]* ]] && EXCLUDES+=(--exclude 'ImapMail')
fi

TS=$(date +%Y%m%d-%H%M%S)
echo
echo -e "${YELLOW}About to copy $LABEL: $SRC → ${DESTS[*]}${NC}"
echo "  Each destination's current ${DIRS[*]} ${ALT_DIRS[*]} (where present) is moved to <dir>.pre-push-$TS"
read -rp "Proceed? [y/N]: " ans
[[ "$ans" == [yY]* ]] || { echo "Aborted."; exit 1; }

# Adds PROTON_USE_WINED3D=1 to MTGA's Heroic settings on $1.
add_wined3d() {
    run_on "$1" 'f=~/.config/heroic/GamesConfig/stargazer.json
        py=python3; command -v python3 >/dev/null || py="nix run nixpkgs#python3 --"
        $py - "$f" <<'"'"'PY'"'"'
import json, sys
f = sys.argv[1]
d = json.load(open(f))
env = d["stargazer"].setdefault("enviromentOptions", [])
if not any(e.get("key") == "PROTON_USE_WINED3D" for e in env):
    env.append({"key": "PROTON_USE_WINED3D", "value": "1"})
json.dump(d, open(f, "w"), indent=2)
PY'
}

# --- Push --------------------------------------------------------------------
# rsync runs on this host when it's an endpoint (push or pull), otherwise on
# the source. The remote side is reached with `-e "tailscale ssh"` and no
# user@ (rsync would turn that into `-l user`, which tailscale ssh rejects
# before the host). Same username everywhere, so it defaults correctly.
rc=0
for dest in "${DESTS[@]}"; do
    echo
    echo "=== $SRC → $dest ==="

    # Re-check right before touching anything, in case the app was started
    # since the check above.
    for h in "$SRC" "$dest"; do
        if [[ "$(app_state "$h")" != "stopped" ]]; then
            echo -e "${RED}$LABEL is running (or $h is unreachable) again; skipping $dest.${NC}"
            rc=1; continue 2
        fi
    done

    for d in "${DIRS[@]}" "${ALT_DIRS[@]}"; do
        q=$(printf '%q' "$d")
        run_on "$dest" "if [ -e ~/$q ]; then mv ~/$q ~/$q.pre-push-$TS && echo 'Moved old ~/$d to ~/$d.pre-push-$TS'; fi"
    done

    rsync_args=(-a --mkpath --info=progress2 "${EXCLUDES[@]}" -e "tailscale ssh")
    ok=1
    for d in "${DIRS[@]}"; do
        echo "  ~/$d"
        if [[ "$SRC" == "$CURRENT_HOST" ]]; then
            rsync "${rsync_args[@]}" ~/"$d"/ "${dest}:$d/" || ok=0
        elif [[ "$dest" == "$CURRENT_HOST" ]]; then
            rsync "${rsync_args[@]}" "${SRC}:$d/" ~/"$d"/ || ok=0
        else
            run_on "$SRC" "rsync $(printf '%q ' "${rsync_args[@]}") ~/$(printf '%q' "$d")/ $(printf '%q' "${dest}:$d/")" || ok=0
        fi
    done

    # Heroic's per-game before/after launch scripts can live anywhere (latitude's
    # MTGA ones take Tailscale down/up from ~/Games/magic-the-gathering-arena);
    # Heroic stops at launch if one is missing, so copy them too.
    if (( ok )) && [[ "$APP" == mtga ]]; then
        scripts=$(run_on "$SRC" 'cat ~/.config/heroic/GamesConfig/*.json 2>/dev/null \
            | grep -oE "\"(before|after)LaunchScriptPath\": *\"[^\"]+\"" | cut -d\" -f4 | sort -u')
        while IFS= read -r f; do
            [[ -n "$f" && "$f" == "$HOME"/* ]] || continue
            rel="${f#"$HOME"/}"
            echo "  ~/$rel (launch script)"
            if [[ "$SRC" == "$CURRENT_HOST" ]]; then
                rsync -a --mkpath -e "tailscale ssh" "$f" "${dest}:$rel" || ok=0
            elif [[ "$dest" == "$CURRENT_HOST" ]]; then
                rsync -a --mkpath -e "tailscale ssh" "${SRC}:$rel" "$f" || ok=0
            else
                run_on "$SRC" "rsync -a --mkpath -e 'tailscale ssh' $(printf '%q %q' "$f" "${dest}:$rel")" || ok=0
            fi
        done <<<"$scripts"
    fi

    if (( ok )) && [[ "$APP" == mtga && " ${WINED3D_HOSTS[*]} " == *" $dest "* ]]; then
        if add_wined3d "$dest"; then
            echo "  Set PROTON_USE_WINED3D=1 for MTGA on $dest (no Vulkan 1.3 there)"
        else
            echo -e "${YELLOW}  Couldn't set PROTON_USE_WINED3D=1 on $dest; add it in Heroic's MTGA settings${NC}"
        fi
    fi

    if (( ok )); then
        echo -e "${GREEN}✓ $dest done${NC}"
    else
        rc=1
        echo -e "${RED}✗ copy to $dest failed. The old directories are still at ~/<dir>.pre-push-$TS on $dest${NC}"
    fi
done

echo
if (( rc == 0 )); then
    echo -e "${GREEN}All done.${NC} Start $LABEL on the destination(s); if anything asks you to sign in, do it once."
    echo "Once it looks right, the ~/<dir>.pre-push-$TS backups can be deleted."
fi
exit $rc
