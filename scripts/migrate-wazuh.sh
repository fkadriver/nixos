#!/usr/bin/env bash
# Move the Wazuh server stack (wazuh-tailscale repo + its docker volumes) from
# one host to another, keeping agent keys, indexer history and the "wazuh"
# Tailscale node identity. Written for log01 -> vm01 (2026-12); see
# modules/wazuh-server.nix.
#
#   1. On the OLD host:  sudo bash scripts/migrate-wazuh.sh export <new-host>
#      Stops wazuh-docker (and masks it until reboot so nothing restarts
#      it), then streams the repo checkout and every wazuh-tailscale_*
#      volume to <new-host>:~scott/wazuh-migrate.tar.zst over Tailscale SSH.
#   2. On the NEW host:  sudo bash scripts/migrate-wazuh.sh import
#      Recreates the volumes (with compose labels, so `docker compose up`
#      adopts them) and unpacks everything, then starts wazuh-docker if the
#      host's config already has services.wazuhServer.enable.
#
# Never run the stack on both hosts at once: both would come up as the same
# Tailscale node "wazuh" with the same state.
#
# Skipped: the manager's vulnerability feed (queue/vd, ~12 GB on log01). The
# manager downloads it again on first start, so vulnerability results lag
# for a while after the move.

set -euo pipefail

PROJECT=wazuh-tailscale
REPO=/home/scott/git/$PROJECT
VOLROOT=/var/lib/docker/volumes
ARCHIVE=wazuh-migrate.tar.zst

die() { echo "error: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "run with sudo"
PATH=/run/current-system/sw/bin:$PATH

case "${1:-}" in
export)
    NEW=${2:?usage: $0 export <new-host>}
    [[ -d $REPO ]] || die "$REPO not found"
    mapfile -t vols < <(docker volume ls -q --filter "name=^${PROJECT}_")
    (( ${#vols[@]} )) || die "no ${PROJECT}_* volumes"
    echo "Volumes: ${vols[*]}"

    echo "Stopping wazuh-docker..."
    systemctl stop wazuh-docker
    systemctl mask --runtime wazuh-docker
    # The compose project must be fully down for a consistent indexer copy.
    (cd "$REPO" && docker compose down)

    paths=("${REPO#/}")
    for v in "${vols[@]}"; do paths+=("${VOLROOT#/}/$v/_data"); done

    echo "Streaming to $NEW:~scott/$ARCHIVE ..."
    tar -C / --numeric-owner --xattrs --acls -cpf - \
        --exclude="${VOLROOT#/}/${PROJECT}_wazuh_queue/_data/vd/*" \
        --exclude="${REPO#/}/result" \
        "${paths[@]}" \
      | zstd -T0 -3 \
      | sudo -u scott tailscale ssh "scott@$NEW" "cat > ~/$ARCHIVE"
    echo "Done. wazuh-docker is stopped and masked here until reboot."
    echo "Next, on $NEW: sudo bash scripts/migrate-wazuh.sh import"
    ;;
import)
    SRC=/home/scott/$ARCHIVE
    [[ -f $SRC ]] || die "$SRC not found"
    [[ -e $REPO ]] && die "$REPO already exists; move it aside first"
    if systemctl is-active --quiet wazuh-docker; then die "wazuh-docker is already running here"; fi

    # Volume names from the archive, then create each one with the labels
    # compose itself would set.
    mapfile -t vols < <(zstd -dc "$SRC" | tar -tf - \
        | sed -n "s|^${VOLROOT#/}/\(${PROJECT}_[^/]*\)/_data/\?$|\1|p" | sort -u)
    (( ${#vols[@]} )) || die "no volumes in the archive"
    for v in "${vols[@]}"; do
        docker volume inspect "$v" >/dev/null 2>&1 && die "volume $v already exists here"
        docker volume create \
            --label com.docker.compose.project=$PROJECT \
            --label com.docker.compose.volume="${v#${PROJECT}_}" \
            "$v" >/dev/null
        echo "created volume $v"
    done

    echo "Unpacking..."
    zstd -dc "$SRC" | tar -C / --numeric-owner --xattrs --acls -xpf -

    if systemctl cat wazuh-docker >/dev/null 2>&1; then
        echo "Starting wazuh-docker..."
        systemctl start wazuh-docker
        echo "Started. Check: docker ps; tailscale status | grep wazuh"
    else
        echo "Unpacked. Rebuild this host with services.wazuhServer.enable = true to start it."
    fi
    echo "Remove $SRC once the stack is verified."
    ;;
*)
    sed -n '2,20p' "$0" | sed 's/^# \?//'
    exit 1
    ;;
esac
