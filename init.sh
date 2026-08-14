#!/bin/bash
# Host initialization for an IDAC-UW DTN VM. Run as root; safe to re-run.
#
#   git clone <this repo> && cd idac-uw-dtn
#   sudo ./init.sh
#   podman compose -f compose.prod.yaml up -d --build
#
# Only host-level concerns live here (packages, sysctl, firewall, log dir).
# Everything else belongs in the container image.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$REPO_DIR/.env"
DTN_UID="${DTN_UID:-1725455}"
DTN_GID="${DTN_GID:-2121725455}"
SECRETS_DIR="${XROOTD_SECRETS_DIR:-/service/shire/xrootd}"
LOG_DIR=/var/log/xrootd
SYSCTL_FILE=/etc/sysctl.d/90-network-tuning.conf
STORAGE_IF="${STORAGE_IF:-enp6s0}"

WARNINGS=0
warn() { echo "WARNING: $*" >&2; WARNINGS=$((WARNINGS + 1)); }

[ "$(id -u)" -eq 0 ] || { echo "must run as root" >&2; exit 1; }

echo "== Packages =="
# podman-compose lives in EPEL; podman itself is in the Rocky appstream.
need=()
command -v podman >/dev/null || need+=(podman)
command -v podman-compose >/dev/null || need+=(podman-compose)
if [ ${#need[@]} -gt 0 ]; then
    rpm -q epel-release >/dev/null 2>&1 || dnf install -y epel-release
    dnf install -y "${need[@]}"
else
    echo "podman and podman-compose already installed"
fi
podman --version

# A compose restart policy only survives reboot if this unit is enabled; it
# restarts containers marked always/unless-stopped at boot.
systemctl enable --now podman-restart.service >/dev/null 2>&1 \
    && echo "podman-restart.service enabled" \
    || warn "could not enable podman-restart.service (container won't start at boot)"

echo
echo "== Network tuning =="
# ESnet recommendations for 10G NICs up to ~100ms RTT.
# https://fasterdata.es.net/host-tuning/linux/
# tcp_congestion_control stays at the cubic default and net.tcp_mem is left
# alone on purpose.
cat > "$SYSCTL_FILE" <<'EOF'
# ESnet host tuning for 10G data transfer nodes.
# https://fasterdata.es.net/host-tuning/linux/
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
# Path MTU discovery, so TCP adapts to the 9000-byte storage path without
# breaking the 1500-byte internet path.
net.ipv4.tcp_mtu_probing = 1
net.core.default_qdisc = fq
EOF
sysctl --system >/dev/null

# Confirm the kernel actually took each value, rather than trusting the write.
check_sysctl() {
    local name="$1" want="$2" got
    got="$(sysctl -n "$name" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ $//')"
    if [ "$got" = "$want" ]; then
        echo "  ok   $name = $got"
    else
        warn "$name = '$got' (expected '$want')"
    fi
}
check_sysctl net.core.rmem_max 67108864
check_sysctl net.core.wmem_max 67108864
check_sysctl net.ipv4.tcp_rmem "4096 87380 33554432"
check_sysctl net.ipv4.tcp_wmem "4096 65536 33554432"
check_sysctl net.ipv4.tcp_mtu_probing 1
check_sysctl net.core.default_qdisc fq

echo
echo "== MTU =="
if ip link show "$STORAGE_IF" >/dev/null 2>&1; then
    mtu="$(ip -o link show "$STORAGE_IF" | grep -oP 'mtu \K[0-9]+')"
    if [ "$mtu" -ge 9000 ]; then
        echo "  ok   $STORAGE_IF MTU = $mtu"
    else
        warn "$STORAGE_IF MTU = $mtu (expected 9000 for jumbo frames to shire)"
    fi
else
    warn "storage interface $STORAGE_IF not present"
fi

echo
echo "== Firewall =="
if systemctl is-active --quiet firewalld; then
    if firewall-cmd --permanent --query-port=1094/tcp >/dev/null 2>&1; then
        echo "  ok   1094/tcp already open"
    else
        firewall-cmd --permanent --add-port=1094/tcp >/dev/null
        echo "  added 1094/tcp"
    fi
    firewall-cmd --reload >/dev/null
    firewall-cmd --query-port=1094/tcp >/dev/null 2>&1 || warn "1094/tcp is not open at runtime"
else
    warn "firewalld is not running; port 1094/tcp not configured"
fi

echo
echo "== Service account =="
# The container runs as this uid and /service/shire is owned by it. Not present
# on a stock Rocky 9 image, and it must not be created with an arbitrary uid --
# the numbers have to match what shire exports, or the bind-mounted secrets
# become unreadable.
DTN_USER="${DTN_USER:-astro-dtn}"

if getent group "$DTN_GID" >/dev/null; then
    have_group="$(getent group "$DTN_GID" | cut -d: -f1)"
    if [ "$have_group" = "$DTN_USER" ]; then
        echo "  ok   group $DTN_USER ($DTN_GID) exists"
    else
        warn "gid $DTN_GID belongs to group '$have_group', expected '$DTN_USER'"
    fi
else
    groupadd -g "$DTN_GID" "$DTN_USER"
    echo "  added group $DTN_USER ($DTN_GID)"
fi

if getent passwd "$DTN_UID" >/dev/null; then
    have_user="$(getent passwd "$DTN_UID" | cut -d: -f1)"
    if [ "$have_user" = "$DTN_USER" ]; then
        echo "  ok   user $DTN_USER ($DTN_UID) exists"
    else
        warn "uid $DTN_UID belongs to user '$have_user', expected '$DTN_USER'"
    fi
else
    # -M so no home directory is created: the home is the NFS share, which
    # already exists and which root cannot write to anyway (root_squash).
    useradd -u "$DTN_UID" -g "$DTN_GID" -M -d /service/shire -s /bin/bash \
            -c "Astronomy DTN user" "$DTN_USER" 2>/dev/null
    echo "  added user $DTN_USER ($DTN_UID)"
fi

echo
echo "== Log directory =="
mkdir -p "$LOG_DIR"
chown "$DTN_UID:$DTN_GID" "$LOG_DIR"
chmod 0755 "$LOG_DIR"
echo "  ok   $LOG_DIR owned by $DTN_UID:$DTN_GID"

echo
echo "== Compose environment =="
# compose.prod.yaml takes the container's hostname from DTN_FQDN, which podman
# compose reads out of .env in the repo directory. It has to be *this* host's
# FQDN: shire logs incoming proxy connections under it, so a shared or stale
# value silently attributes this node's traffic to a different host. Writing it
# here is what makes the repo host-agnostic -- nothing else in it is
# per-machine.
FQDN="$(hostname -f 2>/dev/null || hostname)"
case "$FQDN" in
    *.*) ;;
    *)   warn "hostname '$FQDN' is not fully qualified; check DNS and /etc/hosts" ;;
esac
if [ -f "$ENV_FILE" ] && grep -q '^DTN_FQDN=' "$ENV_FILE"; then
    sed -i "s|^DTN_FQDN=.*|DTN_FQDN=$FQDN|" "$ENV_FILE"
else
    echo "DTN_FQDN=$FQDN" >> "$ENV_FILE"
fi
echo "  ok   DTN_FQDN=$FQDN written to $ENV_FILE"

echo
echo "== Secrets =="
if mountpoint -q /service/shire; then
    echo "  ok   /service/shire is mounted"
    for f in certs/hostcert.pem certs/hostkey.pem auth/sss.keytab macaroons/macaroon-secret; do
        if [ -e "$SECRETS_DIR/$f" ]; then
            echo "  ok   $SECRETS_DIR/$f"
        else
            warn "missing secret: $SECRETS_DIR/$f (see SECRETS.md)"
        fi
    done
else
    warn "/service/shire is not mounted; the container cannot start without it"
fi

echo
if [ "$WARNINGS" -gt 0 ]; then
    echo "init complete with $WARNINGS warning(s)."
else
    echo "init complete."
fi
echo "Next: podman compose -f compose.prod.yaml up -d --build"
