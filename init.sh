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
GCS_SECRETS_DIR="${GCS_SECRETS_DIR:-/service/shire/globus}"
GCS_LOG_DIR=/var/log/globus-connect-server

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

# xrootd-fuse (RPM) provides the base libraries; we rebuild xrootdfs from
# source against fuse3 for clone_fd support (eliminates deadlocks under
# concurrent Globus writes).
if rpm -q xrootd-fuse >/dev/null 2>&1; then
    echo "xrootd-fuse already installed"
else
    dnf install -y xrootd-fuse
fi

echo
echo "== xrootdfs fuse3 build =="
# The fuse3 xrootdfs binary lives in the build tree (not /usr/local/bin) because
# its RPATH points at the build tree's .so.6 libs, which must coexist with the
# system's .so.3 xrootd RPM libs.
FUSE3_SRC=/opt/xrootd-fuse3-src
FUSE3_BRANCH=fuse3-upgrade-flush
FUSE3_REPO=https://github.com/mtauraso/xrootd.git
XROOTDFS_FUSE3="$FUSE3_SRC/build/bin/xrootdfs"

fuse3_needs_build=true
if [ -x "$XROOTDFS_FUSE3" ] && ldd "$XROOTDFS_FUSE3" 2>/dev/null | grep -q libfuse3 \
   && [ -d "$FUSE3_SRC/.git" ]; then
    local_commit=$(git -C "$FUSE3_SRC" rev-parse HEAD 2>/dev/null || echo "")
    remote_commit=$(git ls-remote "$FUSE3_REPO" "refs/heads/$FUSE3_BRANCH" 2>/dev/null | cut -f1)
    if [ -n "$local_commit" ] && [ "$local_commit" = "$remote_commit" ]; then
        fuse3_needs_build=false
        echo "fuse3 xrootdfs up to date at $XROOTDFS_FUSE3 (${local_commit:0:7})"
    else
        echo "fuse3 xrootdfs outdated (local=${local_commit:0:7} remote=${remote_commit:0:7}), rebuilding"
    fi
fi

if $fuse3_needs_build; then
    dnf install -y cmake gcc-c++ make git \
        fuse3-devel xrootd-devel xrootd-client-devel \
        zlib-devel openssl-devel libuuid-devel libxml2-devel \
        readline-devel krb5-devel libcurl-devel json-c-devel libzip-devel
    rm -rf "$FUSE3_SRC"
    git clone --depth 1 -b "$FUSE3_BRANCH" \
        "$FUSE3_REPO" "$FUSE3_SRC"
    cmake -B "$FUSE3_SRC/build" -S "$FUSE3_SRC" \
        -DENABLE_FUSE=ON -DFORCE_ENABLED=ON \
        -DENABLE_PYTHON=OFF -DENABLE_MACAROONS=OFF -DENABLE_VOMS=OFF \
        -DENABLE_XRDEC=OFF -DENABLE_SCITOKENS=OFF -DENABLE_TESTS=OFF \
        -DCMAKE_BUILD_TYPE=Release
    cmake --build "$FUSE3_SRC/build" \
        --target xrootdfs XrdSec-6 XrdSecProt-6 XrdSecsss-6 \
        -j"$(nproc)"
    echo "  ok   fuse3 xrootdfs built at $XROOTDFS_FUSE3"
    ldd "$XROOTDFS_FUSE3" | grep fuse
fi
ln -sf "$XROOTDFS_FUSE3" /usr/local/bin/xrootdfs

# A compose restart policy only survives reboot if this unit is enabled; it
# restarts containers marked always/unless-stopped at boot. Stock, it runs
# before the /service/shire NFS mount is up, so the containers fail to start;
# the drop-in orders it after the mount and the xrootdfs FUSE units.
RESTART_DROPIN_DIR=/etc/systemd/system/podman-restart.service.d
RESTART_DROPIN="$RESTART_DROPIN_DIR/idac-dtn.conf"
if cmp -s "$REPO_DIR/systemd/podman-restart-idac-dtn.conf" "$RESTART_DROPIN"; then
    echo "  ok   $RESTART_DROPIN up to date"
else
    install -d -m 0755 "$RESTART_DROPIN_DIR"
    install -m 0644 "$REPO_DIR/systemd/podman-restart-idac-dtn.conf" "$RESTART_DROPIN"
    systemctl daemon-reload
    echo "  set  $RESTART_DROPIN installed"
fi
systemctl enable --now podman-restart.service >/dev/null 2>&1 \
    && echo "podman-restart.service enabled" \
    || warn "could not enable podman-restart.service (container won't start at boot)"
if systemctl show -p RequiresMountsFor --value podman-restart.service | grep -qw /service/shire; then
    echo "  ok   podman-restart.service waits for /service/shire"
else
    warn "podman-restart.service does not wait for /service/shire (containers may fail at boot)"
fi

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
DMZ_IF="${DMZ_IF:-enp5s0}"

for iface in "$DMZ_IF" "$STORAGE_IF"; do
    if ! ip link show "$iface" >/dev/null 2>&1; then
        warn "interface $iface not present"
        continue
    fi

    # Persist MTU 9000 in the NetworkManager connection profile so it survives
    # reboots, then apply it live.
    nm_conn="$(nmcli -t -f NAME,DEVICE connection show 2>/dev/null \
               | awk -F: -v dev="$iface" '$2 == dev {print $1; exit}')"
    if [ -z "$nm_conn" ]; then
        warn "$iface has no NetworkManager connection profile; setting MTU ephemerally"
        ip link set "$iface" mtu 9000 2>/dev/null \
            && echo "  set  $iface MTU 9000 (ephemeral — no NM profile)" \
            || warn "$iface MTU unchanged (ip link set failed — check PF MTU on hypervisor)"
        continue
    fi

    nm_mtu="$(nmcli -t -f 802-3-ethernet.mtu connection show "$nm_conn" 2>/dev/null | cut -d: -f2)"
    live_mtu="$(ip -o link show "$iface" | grep -oP 'mtu \K[0-9]+')"

    if [ "$nm_mtu" = "9000" ] && [ "$live_mtu" -ge 9000 ]; then
        echo "  ok   $iface MTU = $live_mtu (persistent)"
    else
        if [ "$nm_mtu" != "9000" ]; then
            nmcli connection modify "$nm_conn" 802-3-ethernet.mtu 9000
            echo "  set  $iface NM profile MTU 9000 (was ${nm_mtu:-auto})"
        fi
        if [ "$live_mtu" -lt 9000 ]; then
            nmcli connection up "$nm_conn" >/dev/null 2>&1 \
                && echo "  set  $iface live MTU 9000 (was $live_mtu)" \
                || warn "$iface NM profile updated but activation failed — check PF MTU on hypervisor"
        fi
    fi
done

echo
echo "== NIC ring buffers =="
for nic in enp5s0 enp6s0; do
    if ethtool -g "$nic" >/dev/null 2>&1; then
        rx_max=$(ethtool -g "$nic" 2>/dev/null | awk '/Pre-set/{found=1} found && /^RX:/{print $2; exit}')
        rx_cur=$(ethtool -g "$nic" 2>/dev/null | awk '/Current/{found=1} found && /^RX:/{print $2; exit}')
        if [ "$rx_cur" != "$rx_max" ] && [ -n "$rx_max" ]; then
            ethtool -G "$nic" rx "$rx_max"
            echo "  set  $nic RX ring $rx_cur -> $rx_max"
        else
            echo "  ok   $nic RX ring = $rx_cur"
        fi
    fi
done

echo
echo "== Firewall =="
# 1094/tcp: xrootd proxy. 443/tcp: GCS HTTPS. 50000-51000/tcp: GCS data channels.
if systemctl is-active --quiet firewalld; then
    for port_spec in 1094/tcp 443/tcp 50000-51000/tcp; do
        if firewall-cmd --permanent --query-port="$port_spec" >/dev/null 2>&1; then
            echo "  ok   $port_spec already open"
        else
            firewall-cmd --permanent --add-port="$port_spec" >/dev/null
            echo "  added $port_spec"
        fi
    done
    firewall-cmd --reload >/dev/null
    for port_spec in 1094/tcp 443/tcp 50000-51000/tcp; do
        firewall-cmd --query-port="$port_spec" >/dev/null 2>&1 || warn "$port_spec is not open at runtime"
    done
else
    warn "firewalld is not running; ports not configured"
fi

echo
echo "== SSH hardening =="
SSHD_CONF=/etc/ssh/sshd_config.d/00-dtn-hardening.conf
cat > "$SSHD_CONF" <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
chmod 0600 "$SSHD_CONF"
# sshd validates its own config; don't reload broken syntax.
if sshd -t >/dev/null 2>&1; then
    systemctl reload sshd >/dev/null 2>&1 \
        && echo "  ok   password authentication disabled" \
        || warn "could not reload sshd"
else
    warn "sshd config validation failed; check $SSHD_CONF"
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
echo "== Globus FUSE =="
# xrootdfs mounts shire's two volumes for the GCS POSIX connector to read/write.
# The FUSE mounts run on the host (not in the container) so GCS sees plain POSIX.

# allow_other is required so the GCS container can access FUSE mounts owned by
# astro-dtn.
if grep -q '^user_allow_other' /etc/fuse.conf 2>/dev/null; then
    echo "  ok   /etc/fuse.conf already has user_allow_other"
else
    echo "user_allow_other" > /etc/fuse.conf
    chmod 644 /etc/fuse.conf
    echo "  set  user_allow_other in /etc/fuse.conf"
fi

# Mountpoints for the two FUSE volumes.
for mnt in /mnt/globus /mnt/globus/shire /mnt/globus/shiren; do
    mkdir -p "$mnt"
done
chown "$DTN_UID:$DTN_GID" /mnt/globus /mnt/globus/shire /mnt/globus/shiren
echo "  ok   /mnt/globus/{shire,shiren} owned by $DTN_UID:$DTN_GID"

# The FUSE mounts authenticate to shire using the globus SSS keytab.
GLOBUS_KEYTAB="$SECRETS_DIR/auth/sss-globus.keytab"
if [ ! -e "$GLOBUS_KEYTAB" ]; then
    echo "FATAL: $GLOBUS_KEYTAB not found" >&2
    echo "Run shire-globus-setup on shire first, then re-run init.sh." >&2
    exit 1
fi
echo "  ok   $GLOBUS_KEYTAB"

# Install, enable, and start the systemd units for xrootdfs.
# Restart if the unit files or the xrootdfs binary changed; otherwise just
# ensure they are running.
fuse_needs_restart=false
for svc in xrootdfs-shire xrootdfs-shiren; do
    src="$REPO_DIR/globus/${svc}.service"
    dst="/etc/systemd/system/${svc}.service"
    if ! cmp -s "$src" "$dst" 2>/dev/null; then
        fuse_needs_restart=true
    fi
    install -m 0644 "$src" "$dst"
done
$fuse3_needs_build && fuse_needs_restart=true
systemctl daemon-reload
systemctl enable xrootdfs-shire.service xrootdfs-shiren.service
if $fuse_needs_restart; then
    echo "  restarting xrootdfs (unit files or binary changed)"
    systemctl restart xrootdfs-shire.service xrootdfs-shiren.service
else
    systemctl start xrootdfs-shire.service xrootdfs-shiren.service 2>/dev/null || true
fi
echo "  ok   xrootdfs-shire and xrootdfs-shiren enabled and started"

for unit in xrootdfs-shire xrootdfs-shiren; do
    if ! systemctl is-active --quiet "$unit"; then
        echo "FATAL: $unit failed to start" >&2
        systemctl status --no-pager "$unit" >&2 || true
        exit 1
    fi
done
echo "  ok   both FUSE mounts active"

# FUSE max_background / congestion_threshold default to 12/9 and are capped
# there for unprivileged mounts.  Override via sysfs now that the mounts are up.
FUSE_MAX_BG=128
FUSE_CONGESTION=$((FUSE_MAX_BG * 3 / 4))
for conn in /sys/fs/fuse/connections/*/; do
    [ -d "$conn" ] || continue
    echo "$FUSE_MAX_BG" > "$conn/max_background"
    echo "$FUSE_CONGESTION" > "$conn/congestion_threshold"
done
echo "  ok   FUSE max_background=$FUSE_MAX_BG congestion_threshold=$FUSE_CONGESTION"

echo
echo "== SELinux =="
if command -v getenforce >/dev/null && [ "$(getenforce)" != "Disabled" ]; then
    command -v semanage >/dev/null || dnf install -y policycoreutils-python-utils
    # The container needs to write to /var/log/xrootd, which is labeled var_log_t.
    # Relabel it as container_file_t so container_t can access it.
    fcontexts=$(semanage fcontext -l 2>/dev/null || true)
    for ctx_path in '/var/log/xrootd' '/mnt/globus' '/var/log/globus-connect-server'; do
        if ! echo "$fcontexts" | grep -q "$ctx_path"; then
            semanage fcontext -a -t container_file_t "${ctx_path}(/.*)?"
        fi
    done
    restorecon -Rv "$LOG_DIR" 2>/dev/null | sed 's/^/  /'
    restorecon -Rv /mnt/globus 2>/dev/null | sed 's/^/  /'
    if [ "$(getenforce)" = "Permissive" ]; then
        setenforce 1
        sed -i 's/^SELINUX=permissive/SELINUX=enforcing/' /etc/selinux/config
        echo "  ok   SELinux set to enforcing"
    else
        echo "  ok   SELinux already enforcing"
    fi
else
    warn "SELinux is disabled; cannot enable at runtime (requires reboot)"
fi

echo
echo "== Log directory =="
mkdir -p "$LOG_DIR/rohan"
chown "$DTN_UID:$DTN_GID" "$LOG_DIR" "$LOG_DIR/rohan"
chmod 0755 "$LOG_DIR" "$LOG_DIR/rohan"
echo "  ok   $LOG_DIR owned by $DTN_UID:$DTN_GID"

mkdir -p "$GCS_LOG_DIR"
chown "$DTN_UID:$DTN_GID" "$GCS_LOG_DIR"
chmod 0755 "$GCS_LOG_DIR"
echo "  ok   $GCS_LOG_DIR owned by $DTN_UID:$DTN_GID"

restorecon -Rv "$GCS_LOG_DIR" 2>/dev/null | sed 's/^/  /'

echo
echo "== Log rotation =="
install -m 0644 "$REPO_DIR/logrotate-dtn.conf" /etc/logrotate.d/dtn
echo "  ok   /etc/logrotate.d/dtn installed"

echo
echo "== Fail2ban =="
if ! command -v fail2ban-server >/dev/null; then
    dnf install -y fail2ban fail2ban-firewalld
else
    echo "fail2ban already installed"
fi

install -m 0644 "$REPO_DIR/prod/fail2ban-filter-xrootd.conf" \
    /etc/fail2ban/filter.d/xrootd.conf
echo "  ok   xrootd filter installed"

cat > /etc/fail2ban/jail.d/sshd.conf <<'EOF'
[sshd]
enabled = true
maxretry = 5
findtime = 600
bantime = 3600
EOF
echo "  ok   sshd jail: 5 failures / 10 min = 1-hour ban"

cat > /etc/fail2ban/jail.d/xrootd.conf <<'EOF'
[xrootd]
enabled = true
filter = xrootd
logpath = /var/log/xrootd/rohan/xrootd.log
maxretry = 5
findtime = 600
bantime = 86400
# DTN fleet public subnet, storage subnet, and localhost.
# Recovery from a self-ban: ssh -A to shire, then ssh to the DTN's storage IP.
ignoreip = 127.0.0.0/8 ::1 198.48.92.112/28 10.64.44.0/24
EOF
echo "  ok   xrootd jail: 5 failures / 10 min = 24-hour ban"

# Ensure the log file exists so fail2ban can start monitoring immediately.
if [ ! -f "$LOG_DIR/rohan/xrootd.log" ]; then
    install -m 0644 -o "$DTN_UID" -g "$DTN_GID" /dev/null "$LOG_DIR/rohan/xrootd.log"
fi

systemctl enable fail2ban >/dev/null 2>&1
systemctl restart fail2ban >/dev/null 2>&1 \
    && echo "  ok   fail2ban running" \
    || warn "could not start fail2ban"
fail2ban-client status 2>/dev/null | sed 's/^/  /'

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
    # Globus keytab already checked (hard fail) in the FUSE section.
    echo "  ok   $SECRETS_DIR/auth/sss-globus.keytab"
    # Globus Connect Server secrets directory
    if [ -d "$GCS_SECRETS_DIR" ]; then
        echo "  ok   $GCS_SECRETS_DIR/"
        if [ -e "$GCS_SECRETS_DIR/deployment-key.json" ]; then
            echo "  ok   $GCS_SECRETS_DIR/deployment-key.json"
        else
            warn "missing: $GCS_SECRETS_DIR/deployment-key.json (created manually in Phase 4)"
        fi
    else
        warn "missing: $GCS_SECRETS_DIR/ (see shire-globus-setup)"
    fi
else
    warn "/service/shire is not mounted; containers cannot start without it"
fi

echo
if [ "$WARNINGS" -gt 0 ]; then
    echo "init complete with $WARNINGS warning(s)."
else
    echo "init complete."
fi
echo "Next: podman compose -f compose.prod.yaml up -d --build"
echo "      podman compose -f compose.globus.yaml up -d --build"
