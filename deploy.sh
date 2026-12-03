#!/bin/bash
# Deploy this host's IDAC-UW DTN containers. Run as root from the checkout,
# after init.sh. The same command works on every DTN:
#
#   ./deploy.sh              build images and (re)create this host's containers
#   ./deploy.sh <args...>    run `podman compose <args...>` with this host's
#                            compose files, e.g. `ps`, `logs -f`, `down`
#
# Use this instead of calling `podman compose -f ...` by hand: which compose
# files a host runs is decided here and nowhere else.
#
# Reboots: containers come back at boot via podman-restart.service, which
# restarts the containers that *exist*, not what the compose files describe.
# So whatever this script last deployed is what a reboot brings back, and
# `./deploy.sh down` means nothing starts at boot until the next deploy.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

# --- The fleet is not uniform. This is the one place that says how. --------
#
#   rohan1          xrootd proxy (compose.prod.yaml) + Globus (compose.globus.yaml)
#   rohan2, rohan3  Globus only; the xrootd proxy is not deployed there
#
# To change what a host runs, edit this table and re-run ./deploy.sh there.
# A service dropped from a host is NOT removed automatically -- see the stray
# check below.
host_compose_files() {
    case "$1" in
        rohan1)        echo "compose.prod.yaml compose.globus.yaml" ;;
        rohan2|rohan3) echo "compose.globus.yaml" ;;
        *)             return 1 ;;
    esac
}
# ----------------------------------------------------------------------------

die() { echo "deploy.sh: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

HOST_SHORT="$(hostname -s)"
FILES="$(host_compose_files "$HOST_SHORT")" \
    || die "no entry for host '$HOST_SHORT' in host_compose_files (edit deploy.sh)"
COMPOSE_ARGS=()
for f in $FILES; do COMPOSE_ARGS+=(-f "$f"); done

# Pass-through mode: same file selection, operator's command.
if [ $# -gt 0 ]; then
    exec podman compose "${COMPOSE_ARGS[@]}" "$@"
fi

# --- Preflight -----------------------------------------------------------------
# .env carries this host's FQDN, which becomes the container hostname and is
# how shire attributes traffic. init.sh writes it; a missing or copied .env
# must stop the deploy rather than impersonate another node.
FQDN="$(hostname -f 2>/dev/null || hostname)"
ENV_FQDN="$(sed -n 's/^DTN_FQDN=//p' .env 2>/dev/null | tail -1)"
[ -n "$ENV_FQDN" ] || die ".env has no DTN_FQDN; run ./init.sh first"
[ "$ENV_FQDN" = "$FQDN" ] \
    || die ".env says DTN_FQDN=$ENV_FQDN but this host is $FQDN; re-run ./init.sh"

mountpoint -q /service/shire \
    || die "/service/shire is not mounted; containers bind-mount their secrets from it"

# --- Deploy --------------------------------------------------------------------
echo "deploy.sh: $HOST_SHORT runs: $FILES"

# --force-recreate: podman-compose only recreates a container when the compose
# YAML changes. Config such as prod/xrootd-rohan.cfg is baked into the image,
# so without this a rebuilt image would be built and then never run.
podman compose "${COMPOSE_ARGS[@]}" up -d --build --force-recreate

# --- Stray containers -------------------------------------------------------
# A container from this project that this host no longer deploys would keep
# coming back at every boot. Don't remove it silently; say so.
PROJECT="$(basename "$REPO_DIR" | tr '[:upper:]' '[:lower:]')"
mapfile -t WANT < <(podman-compose "${COMPOSE_ARGS[@]}" config --services 2>/dev/null)
STRAYS=0
while read -r name service; do
    [ -n "$name" ] || continue
    if ! printf '%s\n' "${WANT[@]}" | grep -qx "$service"; then
        echo "deploy.sh: WARNING: container '$name' (service '$service') is not deployed on $HOST_SHORT" >&2
        echo "           but will restart at boot. Remove it with: podman rm -f $name" >&2
        STRAYS=$((STRAYS + 1))
    fi
done < <(podman ps -a --filter "label=io.podman.compose.project=$PROJECT" \
            --format '{{.Names}} {{index .Labels "com.docker.compose.service"}}')

echo
podman ps --filter "label=io.podman.compose.project=$PROJECT" \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
[ "$STRAYS" -eq 0 ] || exit 2
