#!/bin/bash
# Deployment verification script for xrootd proxy container on a DTN VM.
# Run as root on the target VM after init.sh + podman compose up -d.
# Exits 0 only if all checks pass.

set -euo pipefail

PASS=0
FAIL=0
WARN=0

# Note: these use $((x+1)) rather than ((x++)). The post-increment form
# evaluates to the *old* value, so ((PASS++)) exits non-zero when the counter is
# 0 -- which made the first pass() fall through to its `|| fail` branch and then
# tripped `set -e`.
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
warn() { echo "  WARN: $1"; WARN=$((WARN + 1)); }

echo "=== Host Configuration ==="

# Sysctl tuning applied
for param in net.core.rmem_max net.core.wmem_max net.core.default_qdisc net.ipv4.tcp_mtu_probing; do
    val=$(sysctl -n "$param" 2>/dev/null)
    if [ -z "$val" ]; then
        fail "$param not readable"
    else
        case "$param" in
            net.core.rmem_max)       [ "$val" -ge 67108864 ] && pass "$param = $val" || fail "$param = $val (expected >= 67108864)" ;;
            net.core.wmem_max)       [ "$val" -ge 67108864 ] && pass "$param = $val" || fail "$param = $val (expected >= 67108864)" ;;
            net.core.default_qdisc)  [ "$val" = "fq" ]       && pass "$param = $val" || fail "$param = $val (expected fq)" ;;
            net.ipv4.tcp_mtu_probing) [ "$val" = "1" ]       && pass "$param = $val" || fail "$param = $val (expected 1)" ;;
        esac
    fi
done

# Sysctl tuning file exists (survives reboot)
if [ -f /etc/sysctl.d/90-network-tuning.conf ]; then
    pass "/etc/sysctl.d/90-network-tuning.conf exists"
else
    fail "/etc/sysctl.d/90-network-tuning.conf missing (tuning won't survive reboot)"
fi

# Firewall port open
if firewall-cmd --query-port=1094/tcp >/dev/null 2>&1; then
    pass "firewall port 1094/tcp open"
else
    fail "firewall port 1094/tcp not open"
fi

# NFS mount
if mountpoint -q /service/shire 2>/dev/null; then
    pass "/service/shire is mounted"
else
    fail "/service/shire is not mounted"
fi

# MTU check
MTU_ENP6S0=$(ip link show enp6s0 2>/dev/null | grep -oP 'mtu \K[0-9]+' || echo "0")
if [ "$MTU_ENP6S0" -ge 9000 ]; then
    pass "enp6s0 MTU = $MTU_ENP6S0"
else
    warn "enp6s0 MTU = $MTU_ENP6S0 (expected 9000 for jumbo frames on storage network)"
fi

echo ""
echo "=== Podman / Container ==="

# Podman installed
if command -v podman >/dev/null 2>&1; then
    pass "podman installed"
else
    fail "podman not installed"
    echo ""
    echo "RESULT: $PASS passed, $FAIL failed, $WARN warnings (stopped early — podman missing)"
    exit 1
fi

# Container running
CONTAINER=$(podman ps --filter label=idac.service=xrootd-proxy --format '{{.Names}}' 2>/dev/null | head -1)
if [ -z "$CONTAINER" ]; then
    # Fall back to checking by image or name pattern
    CONTAINER=$(podman ps --format '{{.Names}}' 2>/dev/null | grep -i xrootd | head -1)
fi

if [ -n "$CONTAINER" ]; then
    pass "container '$CONTAINER' is running"
else
    fail "no xrootd container running"
    echo ""
    echo "RESULT: $PASS passed, $FAIL failed, $WARN warnings (stopped early — no container)"
    exit 1
fi

# Container restart policy
RESTART=$(podman inspect "$CONTAINER" --format '{{.HostConfig.RestartPolicy.Name}}' 2>/dev/null)
if [ "$RESTART" = "always" ] || [ "$RESTART" = "unless-stopped" ]; then
    pass "restart policy: $RESTART"
else
    warn "restart policy: ${RESTART:-unknown} (expected always or unless-stopped)"
fi

# Container using host networking
NET=$(podman inspect "$CONTAINER" --format '{{.HostConfig.NetworkMode}}' 2>/dev/null)
if [ "$NET" = "host" ]; then
    pass "network mode: host"
else
    fail "network mode: ${NET:-unknown} (expected host)"
fi

echo ""
echo "=== XRootD Service ==="

# Port 1094 listening
if ss -tlnp | grep -q ':1094 '; then
    pass "xrootd listening on port 1094"
else
    fail "nothing listening on port 1094"
fi

# No fatal errors in container logs (last 50 lines)
FATAL_COUNT=$(podman logs --tail 50 "$CONTAINER" 2>&1 | grep -ciE 'fatal|unable to load|cannot open|segfault|abort' || true)
if [ "$FATAL_COUNT" -eq 0 ]; then
    pass "no fatal errors in recent container logs"
else
    fail "$FATAL_COUNT fatal error(s) in recent container logs"
    podman logs --tail 50 "$CONTAINER" 2>&1 | grep -iE 'fatal|unable to load|cannot open|segfault|abort' | head -5
fi

# xrdfs query responds
# The proxy is GSI-only (sec.protbind * gsi), so an unauthenticated query can
# never succeed -- bare-metal rohan fails this the same way, with
# "Auth failed: No protocols left to try". So mint a short-lived GSI proxy from
# the host certificate and query with that, which exercises TLS, GSI auth and
# the xrootd protocol together rather than just "the port answers".
#
# XrdSecGSISRVNAMES is needed because we connect to localhost while the server
# certificate carries the host's real FQDN.
#
# The assignment goes inside the `if` so a failure is reported as a FAIL rather
# than aborting the whole script under `set -e`.
XRDFS_PROBE='
set -e
export X509_CERT_DIR=/etc/grid-security/certificates
export X509_USER_PROXY=/tmp/verify-gsi-proxy.pem
CN=$(openssl x509 -in /etc/xrootd/certs/hostcert.pem -noout -subject \
     | sed -n "s/.*CN *= *\([^,]*\).*/\1/p")
export XrdSecGSISRVNAMES="$CN"
xrdgsiproxy init -cert /etc/xrootd/certs/hostcert.pem \
    -key /etc/xrootd/certs/hostkey.pem \
    -certdir /etc/grid-security/certificates \
    -out "$X509_USER_PROXY" -valid 0:10 >/dev/null 2>&1
xrdfs localhost:1094 query config version
'
# xrdfs prints a trailing blank line, so drop empty lines before taking the last.
if XRDFS_OUT=$(podman exec "$CONTAINER" bash -c "$XRDFS_PROBE" 2>&1 | grep -v '^[[:space:]]*$' | tail -1) \
   && [ -n "$XRDFS_OUT" ] && ! echo "$XRDFS_OUT" | grep -qiE 'error|fatal|fail'; then
    pass "xrdfs query config version over TLS+GSI (from container): $XRDFS_OUT"
else
    fail "xrdfs query failed (from container): $XRDFS_OUT"
fi

echo ""
echo "=== Secrets / Bind Mounts ==="

# Check that expected secret files are mounted into the container
for path in /etc/xrootd/certs /etc/xrootd/auth/sss.keytab /etc/xrootd/macaroons/macaroon-secret; do
    EXISTS=$(podman exec "$CONTAINER" test -e "$path" 2>&1 && echo "yes" || echo "no")
    if [ "$EXISTS" = "yes" ]; then
        pass "$path exists in container"
    else
        fail "$path missing in container"
    fi
done

echo ""
echo "=== Auth Configuration ==="

# Verify GSI auth is enabled (not commented out or removed for testing)
GSI_LINE=$(podman exec "$CONTAINER" grep -E '^sec\.protocol gsi' /etc/xrootd/xrootd-rohan.cfg 2>/dev/null || true)
if [ -n "$GSI_LINE" ]; then
    pass "sec.protocol gsi is enabled in config"
else
    fail "sec.protocol gsi is missing or commented out (auth may be disabled for testing)"
fi

PROTBIND_LINE=$(podman exec "$CONTAINER" grep -E '^sec\.protbind .* gsi' /etc/xrootd/xrootd-rohan.cfg 2>/dev/null || true)
if [ -n "$PROTBIND_LINE" ]; then
    pass "sec.protbind includes gsi"
else
    fail "sec.protbind gsi is missing or commented out"
fi

# Verify the config points to a real cert (not a dev cert)
CERT_PATH=$(echo "$GSI_LINE" | grep -oP '\-cert:\K[^ ]+' || true)
if [ -n "$CERT_PATH" ]; then
    CERT_EXISTS=$(podman exec "$CONTAINER" test -f "$CERT_PATH" 2>&1 && echo "yes" || echo "no")
    if [ "$CERT_EXISTS" = "yes" ]; then
        CERT_SUBJECT=$(podman exec "$CONTAINER" openssl x509 -in "$CERT_PATH" -noout -subject 2>/dev/null || true)
        if echo "$CERT_SUBJECT" | grep -q "DevCA\|DevOrg\|DevCity"; then
            fail "cert at $CERT_PATH is a dev certificate: $CERT_SUBJECT"
        else
            pass "cert at $CERT_PATH is a real certificate: $CERT_SUBJECT"
        fi
    else
        fail "cert path in config does not exist: $CERT_PATH"
    fi
else
    fail "could not parse cert path from sec.protocol gsi line"
fi

echo ""
echo "=== Log Directory ==="

# Logs writing to host
LOG_DIR="/var/log/xrootd"
if [ -d "$LOG_DIR" ]; then
    LOG_COUNT=$(find "$LOG_DIR" -name '*.log' -newer "$LOG_DIR" 2>/dev/null | wc -l)
    if [ "$LOG_COUNT" -gt 0 ]; then
        pass "logs writing to $LOG_DIR ($LOG_COUNT log file(s))"
    else
        warn "$LOG_DIR exists but no .log files found yet"
    fi
else
    fail "$LOG_DIR does not exist on host"
fi

echo ""
echo "==============================="
echo "RESULT: $PASS passed, $FAIL failed, $WARN warnings"

if [ "$FAIL" -gt 0 ]; then
    exit 1
else
    exit 0
fi
