#!/usr/bin/env bash
# Query status from every NixOS host over SSH and print a summary table.
#
# For each host: uptime, Linux version (NixOS/Ubuntu/etc + version number),
# current generation number + build date (NixOS only), kernel version, root
# filesystem usage, and total data volume (used/total across all local
# filesystems plus ZFS pools, same used-plus-zpool-list logic as the dfsum
# shell alias — see shell-aliases.nix). The current machine is checked
# locally; the rest are checked over SSH in parallel.
#
# airbook is included again since it went back to NixOS (2026-11-21) and
# was tagged tag:device so Tailscale SSH from latitude is allowed.
#
# sands-bak01 is included but isn't NixOS (it's the dedicated hardware that
# runs IDrive360, plain Ubuntu Server — see docs/idrive360.md) — it only
# reports uptime/kernel/disk, not a NixOS version/generation. Was
# nas01-backup (a VM on nas01) until the 2026-09-23/24 migration off it;
# that VM is decommissioned as of 2026-09-26 and no longer reachable.
#
# Usage:
#   ./scripts/host-status.sh [-r SECONDS | --refresh SECONDS]
#
#   -r, --refresh SECONDS   re-probe and redraw every SECONDS (Ctrl-C to quit)

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

HOSTS=(latitude airbook log01 nas01 sands-bak01 otworkstation pihole01 pihole02 vm01)

# Non-NixOS hosts: skip nixos-version/generation fields (nixos-rebuild
# doesn't exist there), just report reachability/uptime/kernel/disk.
NON_NIXOS_HOSTS=(sands-bak01)
is_non_nixos() {
    local host="$1"
    for h in "${NON_NIXOS_HOSTS[@]}"; do [[ "$h" == "$host" ]] && return 0; done
    return 1
}
SSH_OPTS=(-o ConnectTimeout=5 -o BatchMode=yes)

REFRESH=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) sed -n '2,25p' "$0" | sed 's/^# \?//'; exit 0 ;;
        -r|--refresh)
            if [[ -z "${2:-}" || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
                echo "$1 needs a positive number of seconds" >&2; exit 2
            fi
            REFRESH="$2"; shift 2 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

CURRENT_HOST="$(hostname -s | tr '[:upper:]' '[:lower:]')"

# Runs a shell snippet on $host, either locally or via Tailscale SSH.
#
# `tailscale ssh` is used instead of plain `ssh` so host-key verification goes
# through the Tailscale coordination server rather than local known_hosts —
# no manual key acceptance needed for new/reinstalled hosts. It's a wrapper
# around the system ssh: any ssh options must come *after* the host, where
# tailscale forwards them to the underlying ssh command.
run_on() {
    local host="$1"; shift
    if [[ "$host" == "$CURRENT_HOST" ]]; then
        bash -c "$*"
    else
        tailscale ssh "scott@${host}" "${SSH_OPTS[@]}" "$*"
    fi
}

# Emits: <reachable|unreachable>|<uptime>|<linux version>|<gen>|<built>|<kernel>|<disk>|<volume>
# on stdout so the caller can parse it. All errors → unreachable.
# <linux version> is /etc/os-release's PRETTY_NAME (works for NixOS, Ubuntu,
# or anything else — no OS-specific command needed).
# <gen>/<built> come from the current `nixos-rebuild list-generations` entry
# (generation number and its build date/time) on NixOS hosts. On non-NixOS
# hosts <gen> is "-" and <built> is instead the last successful `apt update`
# time (from /var/lib/apt/periodic/update-success-stamp, falling back to
# /var/lib/apt/lists' mtime if that stamp file doesn't exist).
# <volume> is total used/total across local filesystems plus ZFS pools
# (mirrors dfsum's totals line in shell-aliases.nix), rendered as e.g.
# "410G/932G" via numfmt.
probe_host() {
    local host="$1"
    local out
    local common_cmd="\
        uptime=\$(awk '{d=int(\$1/86400); h=int((\$1%86400)/3600); m=int((\$1%3600)/60); \
            if (d>0) printf \"%dd%dh\", d, h; else if (h>0) printf \"%dh%dm\", h, m; else printf \"%dm\", m}' /proc/uptime); \
        osver=\$(grep '^PRETTY_NAME=' /etc/os-release | cut -d'\"' -f2); \
        [[ -z \$osver ]] && osver='-'; \
        kernel=\$(uname -r); \
        disk=\$(df -h / --output=pcent 2>/dev/null | tail -n1 | tr -d ' '); \
        [[ -z \$disk ]] && disk='-'; \
        vs=\$(df -kP -l 2>/dev/null | awk 'NR>1 && \$1 ~ /^\/dev\//{u+=\$3;s+=\$2} END{printf \"%d %d\", u+0, s+0}'); \
        vu=\$(echo \$vs | cut -d' ' -f1); vt=\$(echo \$vs | cut -d' ' -f2); \
        if command -v zpool >/dev/null 2>&1; then \
            zvs=\$(zpool list -Hp -o alloc,size 2>/dev/null | awk '{u+=\$1;s+=\$2} END{printf \"%d %d\", u/1024, s/1024}'); \
            if [[ -n \$zvs ]]; then \
                vu=\$((vu + \$(echo \$zvs | cut -d' ' -f1))); \
                vt=\$((vt + \$(echo \$zvs | cut -d' ' -f2))); \
            fi; \
        fi; \
        if [[ -z \$vu || \$vu -eq 0 ]]; then \
            volume='-'; \
        else \
            volume=\$(numfmt --from-unit=1024 --to=iec \$vu 2>/dev/null)/\$(numfmt --from-unit=1024 --to=iec \$vt 2>/dev/null); \
        fi;"
    if is_non_nixos "$host"; then
        if ! out="$(run_on "$host" "\
            $common_cmd \
            stamp=/var/lib/apt/periodic/update-success-stamp; \
            [[ -f \$stamp ]] || stamp=/var/lib/apt/lists; \
            aptupd=\$(date -d @\$(stat -c %Y \"\$stamp\" 2>/dev/null) '+%Y-%m-%d %H:%M:%S' 2>/dev/null); \
            [[ -z \$aptupd ]] && aptupd='-'; \
            echo \"reachable|\$uptime|\$osver|-|\$aptupd|\$kernel|\$disk|\$volume\"" 2>/dev/null)"; then
            echo "unreachable|-|-|-|-|-|-|-"
            return
        fi
    elif ! out="$(run_on "$host" "\
        $common_cmd \
        genline=\$(nixos-rebuild list-generations 2>/dev/null | awk '\$NF==\"True\"'); \
        gen=\$(echo \"\$genline\" | awk '{print \$1}'); \
        built=\$(echo \"\$genline\" | awk '{print \$2, \$3}'); \
        [[ -z \$gen ]] && gen='-'; \
        [[ -z \$built || \$built == ' ' ]] && built='-'; \
        echo \"reachable|\$uptime|\$osver|\$gen|\$built|\$kernel|\$disk|\$volume\"" 2>/dev/null)"; then
        echo "unreachable|-|-|-|-|-|-|-"
        return
    fi
    # Take the last non-empty line in case SSH banners leak through.
    echo "$out" | awk 'NF' | tail -n1
}

# Runs probes for every host in parallel; results land in $STATUS[host].
declare -A STATUS
gather_status() {
    local tmpdir
    tmpdir="$(mktemp -d)"
    trap "rm -rf '$tmpdir'" RETURN
    for host in "${HOSTS[@]}"; do
        (probe_host "$host" > "$tmpdir/$host") &
    done
    wait
    for host in "${HOSTS[@]}"; do
        STATUS[$host]="$(cat "$tmpdir/$host")"
    done
}

print_status_table() {
    printf "%-16s %-10s %-24s %-6s %-20s %-16s %-6s %-12s\n" "HOST" "UPTIME" "LINUX VERSION" "GEN" "BUILT" "KERNEL" "DISK" "VOLUME"
    printf "%-16s %-10s %-24s %-6s %-20s %-16s %-6s %-12s\n" "----" "------" "-------------" "---" "-----" "------" "----" "------"
    for host in "${HOSTS[@]}"; do
        IFS='|' read -r reach uptime osver gen built kernel disk volume <<<"${STATUS[$host]}"
        local color="$NC" label="$host"
        [[ "$host" == "$CURRENT_HOST" ]] && label="$host (local)"
        if [[ "$reach" == "unreachable" ]]; then
            color="$RED"
            printf "${color}%-16s %-10s${NC}\n" "$label" "unreachable"
            continue
        fi
        printf "${color}%-16s %-10s %-24s %-6s %-20s %-16s %-6s %-12s${NC}\n" \
            "$label" "$uptime" "$osver" "$gen" "$built" "$kernel" "$disk" "$volume"
    done
}

if (( REFRESH > 0 )); then
    trap 'echo; exit 0' INT
    while true; do
        gather_status
        clear
        print_status_table
        echo
        echo "Updated $(date '+%H:%M:%S'); refreshing every ${REFRESH}s (Ctrl-C to quit)"
        sleep "$REFRESH"
    done
else
    echo "Probing hosts..."
    gather_status
    echo
    print_status_table
fi
