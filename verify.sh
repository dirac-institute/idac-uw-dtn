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

# Directory on the backend used for write round-trips. Must be inside shire's
# all.export path -- shire exports only /data/shire/rubin-data, so anything else
# comes back as "Stating path is disallowed".
SHIRE_TEST_DIR="${SHIRE_TEST_DIR:-/data/shire/rubin-data}"

GSI_WRITE=0
usage() {
    cat <<'USAGE'
Usage: verify.sh [--gsi-write]

  --gsi-write   Additionally run a full client-to-backend write through the
                proxy using a throwaway GSI credential.

                This temporarily grafts a dev CA, a grid-mapfile and an extra
                authfile rule into the container, so it briefly widens who the
                proxy will accept. Everything is reverted afterwards and the
                revert is itself checked.

                It RESTARTS THE CONTAINER TWICE: xrootd reads the CA trust dir
                and the grid-mapfile only at startup, so the credential cannot
                be introduced -- or afterwards withdrawn -- without a restart.
                Treat this as a maintenance-window operation, not something to
                run against a node that is serving transfers.

                Without this flag the backend write path is still exercised, via
                SSS directly to shire, which mutates no configuration.
USAGE
}
for arg in "$@"; do
    case "$arg" in
        --gsi-write) GSI_WRITE=1 ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "unknown argument: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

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

# Firewall ports open
for port_spec in 1094/tcp 443/tcp 50000-51000/tcp; do
    if firewall-cmd --query-port="$port_spec" >/dev/null 2>&1; then
        pass "firewall port $port_spec open"
    else
        fail "firewall port $port_spec not open"
    fi
done

# NFS mount
if mountpoint -q /service/shire 2>/dev/null; then
    pass "/service/shire is mounted"
else
    fail "/service/shire is not mounted"
fi

# MTU check
for iface in enp5s0 enp6s0; do
    iface_mtu=$(ip link show "$iface" 2>/dev/null | grep -oP 'mtu \K[0-9]+' || echo "0")
    if [ "$iface_mtu" -ge 9000 ]; then
        pass "$iface MTU = $iface_mtu"
    else
        warn "$iface MTU = $iface_mtu (expected 9000 for jumbo frames)"
    fi
done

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
    CONTAINER=$(podman ps --format '{{.Names}}' 2>/dev/null | grep -i xrootd | head -1) || true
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

# The container's hostname is what shire records for connections from this
# proxy. If DTN_FQDN was never set (no .env, i.e. init.sh not run from this
# directory) the container claims a placeholder or, worse on a copied checkout,
# another node's name -- and shire's logs then misattribute this host's traffic.
CT_HOSTNAME=$(podman exec "$CONTAINER" hostname 2>/dev/null || true)
HOST_FQDN=$(hostname -f 2>/dev/null || hostname)
if [ "$CT_HOSTNAME" = "$HOST_FQDN" ]; then
    pass "container hostname matches host FQDN ($CT_HOSTNAME)"
else
    fail "container hostname '$CT_HOSTNAME' != host FQDN '$HOST_FQDN' (run init.sh to write DTN_FQDN into .env, then recreate)"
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
echo "=== Backend Write Path (SSS to shire) ==="

# This is the half that the container's uid change put at risk: the proxy runs
# as astro-dtn (1725455) rather than xrootd (194), while shire's authfile grants
# access to "u xrootd" only. It works because the SSS identity comes from the
# keytab, not the process uid -- but that is worth proving on every deploy
# rather than assuming.
#
# No configuration is mutated here. A dot-file is written under
# $SHIRE_TEST_DIR, read back, compared and deleted.

ORIGIN=$(podman exec "$CONTAINER" sed -n 's/^pss\.origin[[:space:]]\+//p' \
         /etc/xrootd/xrootd-rohan.cfg 2>/dev/null | head -1 || true)
if [ -z "$ORIGIN" ]; then
    fail "could not read pss.origin from container config"
else
    TOKEN="dtn-verify-$(hostname -s)-$$-$(date +%s)"
    TESTFILE="$SHIRE_TEST_DIR/.dtn-verify-$(hostname -s)-$$.txt"

    SSS_PROBE='
set -e
ORIGIN="$1"; TESTFILE="$2"; TOKEN="$3"
export XrdSecPROTOCOL=sss
export XrdSecSSSKT=/etc/xrootd/auth/sss.keytab
URL="xroot://xrootd@$ORIGIN/$TESTFILE"
echo "$TOKEN" > /tmp/dtn-verify-src
xrdcp -sf /tmp/dtn-verify-src "$URL"
xrdcp -sf "$URL" /tmp/dtn-verify-dst
xrdfs "xroot://xrootd@$ORIGIN" rm "$TESTFILE" >/dev/null
cat /tmp/dtn-verify-dst
rm -f /tmp/dtn-verify-src /tmp/dtn-verify-dst
'
    if SSS_OUT=$(podman exec "$CONTAINER" bash -c "$SSS_PROBE" _ \
                 "$ORIGIN" "$TESTFILE" "$TOKEN" 2>&1 \
                 | grep -v '^[[:space:]]*$' | tail -1) && [ "$SSS_OUT" = "$TOKEN" ]; then
        pass "SSS write/read/delete round-trip to $ORIGIN"
    else
        fail "SSS round-trip to $ORIGIN failed: $SSS_OUT"
    fi

    # The round-trip deletes its own file; make sure that actually happened so a
    # failed run cannot quietly litter the data store.
    if podman exec "$CONTAINER" env XrdSecPROTOCOL=sss \
         XrdSecSSSKT=/etc/xrootd/auth/sss.keytab \
         xrdfs "xroot://xrootd@$ORIGIN" stat "$TESTFILE" >/dev/null 2>&1; then
        fail "backend test file was left behind: $TESTFILE"
    else
        pass "backend test file cleaned up"
    fi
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

# LSST VOMS trust. libXrdVoms validates the VOMS attribute certificate in every
# client proxy against the vomsdir .lsc (the VOMS server's DN and issuer) and
# the IGTF trust dir. If either is stale, LSST users still authenticate -- by DN
# alone, since -vomsfun only *extracts* attributes -- but carry no VO, so the
# lsst/lsstddmopr authfile rules stop matching and they get "permission
# denied". SLAC rotated its VOMS server cert in Sep 2026; see
# maintenance/2026-09-29-SLAC-VOMS-DN.
SLAC_LSC=/etc/grid-security/vomsdir/lsst/voms.slac.stanford.edu.lsc
SLAC_VOMS_DN='/DC=org/DC=incommon/C=US/ST=California/L=Stanford/O=Stanford University/CN=voms.slac.stanford.edu'
SLAC_VOMS_CA='/C=US/O=Internet2/CN=InCommon RSA IGTF Server CA 4'
LSC=$(podman exec "$CONTAINER" cat "$SLAC_LSC" 2>/dev/null || true)
if grep -qxF "$SLAC_VOMS_DN" <<<"$LSC" && grep -qxF "$SLAC_VOMS_CA" <<<"$LSC"; then
    pass "$SLAC_LSC lists SLAC's current VOMS DN and issuer"
else
    fail "$SLAC_LSC does not list $SLAC_VOMS_DN issued by $SLAC_VOMS_CA -- LSST VOMS attributes will be rejected"
fi

# The .lsc only names the issuer; the issuing CA itself must be a trust anchor
# (osg-ca-certs >= 1.142), or validation fails with "unable to get local issuer".
# Captured first rather than piped: under pipefail, grep -q exiting early would
# SIGPIPE the loop and turn a match into a failure.
CA_SUBJECTS=$(podman exec "$CONTAINER" sh -c 'for f in /etc/grid-security/certificates/*.0; do
        openssl x509 -in "$f" -noout -subject -nameopt compat; done' 2>/dev/null || true)
if grep -qxF "subject=$SLAC_VOMS_CA" <<<"$CA_SUBJECTS"; then
    pass "IGTF trust dir contains $SLAC_VOMS_CA"
else
    fail "IGTF trust dir lacks $SLAC_VOMS_CA -- update osg-ca-certs (needs >= 1.142)"
fi

# Real AC-validation failures since xrootd last started. "Cannot verify AC
# signature" excludes plain proxies with no VOMS extension at all, such as the
# one this script uses above. Relies on the libXrdVoms "dbg" option in the
# config, which is what makes these failures get logged.
XRD_LOG=/var/log/xrootd/rohan/xrootd.log
if [ -f "$XRD_LOG" ]; then
    VOMS_FAILS=$(awk '/initialization started\./ && !/TLS initialization/ {n = 0; last = ""}
                      /retrieval FAILED: Cannot verify AC signature/ {n++; last = $0}
                      END {print n + 0; print last}' "$XRD_LOG")
    VOMS_FAIL_COUNT=$(head -n 1 <<<"$VOMS_FAILS")
    if [ "$VOMS_FAIL_COUNT" -eq 0 ]; then
        pass "no VOMS AC-validation failures in $XRD_LOG since xrootd started"
    else
        warn "$VOMS_FAIL_COUNT VOMS AC-validation failure(s) since xrootd started; latest: $(tail -n 1 <<<"$VOMS_FAILS")"
    fi
else
    warn "$XRD_LOG not found; skipped VOMS failure scan"
fi

if [ "$GSI_WRITE" -eq 1 ]; then
echo ""
echo "=== End-to-End GSI Write (--gsi-write) ==="

# Drives a real client-to-backend write: GSI/TLS to the proxy, authorization
# against the authfile, then SSS on to shire. We hold no LSST VOMS credentials,
# so this mints a throwaway CA and client cert and authorizes it with a
# temporary rule. That means it validates the *plumbing*, not the production
# lsstddmopr VOMS template, which still needs a real credential holder.
#
# Everything grafted in lives in the container's writable layer and is reverted
# below; the revert is installed as an EXIT trap so an interrupted run still
# restores the proxy, and is separately verified afterwards.

GSI_TESTFILE="$SHIRE_TEST_DIR/.dtn-verify-gsi-$(hostname -s)-$$.txt"
GSI_TOKEN="dtn-verify-gsi-$(hostname -s)-$$-$(date +%s)"

gsi_cleanup() {
    podman exec --user root "$CONTAINER" bash -c '
        for f in /etc/grid-security/certificates/*.signing_policy; do
            [ -e "$f" ] || continue
            grep -q "dtn-verify" "$f" 2>/dev/null || continue
            rm -f "$f" "${f%.signing_policy}.0"
        done
        if [ -f /etc/grid-security/grid-mapfile.dtnverify-bak ]; then
            mv -f /etc/grid-security/grid-mapfile.dtnverify-bak /etc/grid-security/grid-mapfile
        elif [ -f /etc/grid-security/.dtnverify-nogridmap ]; then
            rm -f /etc/grid-security/grid-mapfile /etc/grid-security/.dtnverify-nogridmap
        fi
        if [ -f /etc/xrootd/auth/authfile.dtnverify-bak ]; then
            mv -f /etc/xrootd/auth/authfile.dtnverify-bak /etc/xrootd/auth/authfile
        fi
        rm -rf /tmp/dtn-verify-gsi
    ' >/dev/null 2>&1 || true
    # Removing the files is not enough: the running process still holds the dev
    # CA and grid-mapfile it loaded at startup, so the trust is only actually
    # withdrawn by restarting. Done here, inside the cleanup, so the EXIT trap
    # withdraws it too if the run is interrupted.
    podman restart "$CONTAINER" >/dev/null 2>&1 || true
    sleep 8
    podman exec "$CONTAINER" env XrdSecPROTOCOL=sss \
        XrdSecSSSKT=/etc/xrootd/auth/sss.keytab \
        xrdfs "xroot://xrootd@$ORIGIN" rm "$GSI_TESTFILE" >/dev/null 2>&1 || true
}
trap gsi_cleanup EXIT

# Step 1, as the container's own user, so the working dir stays writable by the
# client tools without any chown dance.
GSI_MKCERTS=$(cat <<'EOS'
set -e
D=/tmp/dtn-verify-gsi
rm -rf $D; mkdir -p $D; cd $D
CA_SUBJ="/DC=org/DC=dtn-verify/CN=DTN Verify CA"
CL_SUBJ="/DC=org/DC=dtn-verify/CN=dtn-verify-client"
echo "$CA_SUBJ" > ca.subj
echo "$CL_SUBJ" > cl.subj
openssl genrsa -out ca.key 2048 2>/dev/null
openssl req -x509 -new -key ca.key -sha256 -days 1 -out ca.crt -subj "$CA_SUBJ" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:1" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
openssl genrsa -out client.key 2048 2>/dev/null
chmod 600 client.key
openssl req -new -key client.key -out client.csr -subj "$CL_SUBJ" 2>/dev/null
openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out client.crt -days 1 -sha256 \
    -extfile <(printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=clientAuth\n') 2>/dev/null
openssl x509 -in ca.crt -noout -subject_hash
EOS
)

# Step 2, as root, to install the CA into the trust dir and widen authz.
GSI_INSTALL=$(cat <<'EOS'
set -e
TESTDIR="$1"
D=/tmp/dtn-verify-gsi
CA_SUBJ=$(cat $D/ca.subj)
CL_SUBJ=$(cat $D/cl.subj)
HASH=$(openssl x509 -in $D/ca.crt -noout -subject_hash)
cp $D/ca.crt /etc/grid-security/certificates/$HASH.0
cat > /etc/grid-security/certificates/$HASH.signing_policy <<POLICY
access_id_CA      X509         '$CA_SUBJ'
pos_rights        globus        CA:sign
cond_subjects     globus       '"/DC=org/DC=dtn-verify/*"'
POLICY
if [ -f /etc/grid-security/grid-mapfile ]; then
    cp /etc/grid-security/grid-mapfile /etc/grid-security/grid-mapfile.dtnverify-bak
else
    touch /etc/grid-security/.dtnverify-nogridmap
fi
printf '"%s" dtnverify\n' "$CL_SUBJ" > /etc/grid-security/grid-mapfile
chmod 644 /etc/grid-security/grid-mapfile
cp /etc/xrootd/auth/authfile /etc/xrootd/auth/authfile.dtnverify-bak
grep -q '^u dtnverify ' /etc/xrootd/auth/authfile || \
    echo "u dtnverify $TESTDIR rwildn" >> /etc/xrootd/auth/authfile
EOS
)

# Step 3, back as the container user: mint a proxy and move a file through the
# proxy to the backend and back.
GSI_XFER=$(cat <<'EOS'
set -e
TESTFILE="$1"; TOKEN="$2"
D=/tmp/dtn-verify-gsi
export X509_CERT_DIR=/etc/grid-security/certificates
export X509_USER_PROXY=$D/proxy.pem
# We connect to localhost while the server certificate carries the real FQDN.
CN=$(openssl x509 -in /etc/xrootd/certs/hostcert.pem -noout -subject \
     | sed -n 's/.*CN *= *\([^,]*\).*/\1/p')
export XrdSecGSISRVNAMES="$CN"
[ -f "$X509_USER_PROXY" ] || xrdgsiproxy init -cert $D/client.crt -key $D/client.key \
    -certdir /etc/grid-security/certificates -out "$X509_USER_PROXY" -valid 0:20 >/dev/null 2>&1
echo "$TOKEN" > $D/src
xrdcp -sf $D/src "xroot://localhost:1094/$TESTFILE"
xrdcp -sf "xroot://localhost:1094/$TESTFILE" $D/dst
xrdfs localhost:1094 rm "$TESTFILE" >/dev/null
cat $D/dst
EOS
)

if ! podman exec "$CONTAINER" bash -c "$GSI_MKCERTS" >/dev/null 2>&1; then
    fail "could not generate throwaway GSI credentials in container"
elif ! podman exec --user root "$CONTAINER" bash -c "$GSI_INSTALL" _ "$SHIRE_TEST_DIR" >/dev/null 2>&1; then
    fail "could not install throwaway GSI credentials in container"
else
    pass "throwaway CA and client credential installed"

    # xrootd reads the CA trust dir and grid-mapfile once, at startup, so the
    # new credential is invisible until the process restarts. (acc.authrefresh
    # would eventually pick up the authfile rule on its own, but not the
    # identity mapping that rule keys on.)
    echo "  ...restarting container so the credential is loaded"
    podman restart "$CONTAINER" >/dev/null 2>&1 || true
    sleep 8

    GSI_OK=0
    GSI_OUT=""
    for _ in $(seq 1 5); do
        if GSI_OUT=$(podman exec "$CONTAINER" bash -c "$GSI_XFER" _ \
                     "$GSI_TESTFILE" "$GSI_TOKEN" 2>&1 \
                     | grep -v '^[[:space:]]*$' | tail -1) \
           && [ "$GSI_OUT" = "$GSI_TOKEN" ]; then
            GSI_OK=1
            break
        fi
        sleep 5
    done

    if [ "$GSI_OK" -eq 1 ]; then
        pass "GSI client -> proxy -> shire write/read/delete round-trip"
    else
        fail "GSI round-trip failed: $GSI_OUT"
    fi
fi

# Revert now rather than at exit, so the result of the revert can be checked.
gsi_cleanup
trap - EXIT

LEAK=$(podman exec --user root "$CONTAINER" bash -c '
    n=0
    for f in /etc/grid-security/certificates/*.signing_policy; do
        [ -e "$f" ] || continue
        grep -q "dtn-verify" "$f" 2>/dev/null && n=$((n+1))
    done
    [ -f /etc/grid-security/grid-mapfile ] && grep -q dtnverify /etc/grid-security/grid-mapfile 2>/dev/null && n=$((n+1))
    grep -q "^u dtnverify " /etc/xrootd/auth/authfile 2>/dev/null && n=$((n+1))
    [ -d /tmp/dtn-verify-gsi ] && n=$((n+1))
    echo $n' 2>/dev/null || echo 99)

if [ "$LEAK" = "0" ]; then
    pass "throwaway credentials and temporary authz rule removed"
else
    fail "$LEAK dev-credential artifact(s) STILL PRESENT in container -- inspect it"
fi

if podman exec "$CONTAINER" env XrdSecPROTOCOL=sss \
     XrdSecSSSKT=/etc/xrootd/auth/sss.keytab \
     xrdfs "xroot://xrootd@$ORIGIN" stat "$GSI_TESTFILE" >/dev/null 2>&1; then
    fail "GSI test file was left behind: $GSI_TESTFILE"
else
    pass "GSI test file cleaned up"
fi
echo "  note: the container was restarted to withdraw the temporary credential"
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
echo "=== Globus Host Preparation ==="

# FUSE configuration
if grep -q '^user_allow_other' /etc/fuse.conf 2>/dev/null; then
    pass "/etc/fuse.conf has user_allow_other"
else
    fail "/etc/fuse.conf missing user_allow_other"
fi

# FUSE mountpoints exist
for mnt in /mnt/globus/shire /mnt/globus/shiren; do
    if [ -d "$mnt" ]; then
        pass "$mnt exists"
    else
        fail "$mnt does not exist"
    fi
done

# Systemd unit files installed
for unit in xrootdfs-shire.service xrootdfs-shiren.service; do
    if [ -f "/etc/systemd/system/$unit" ]; then
        pass "$unit installed"
    else
        fail "$unit not installed"
    fi
done

# Globus FUSE keytab
if [ -e /service/shire/xrootd/auth/sss-globus.keytab ]; then
    pass "sss-globus.keytab present on NFS"
else
    warn "sss-globus.keytab missing (shire-globus-setup not yet run)"
fi

# GCS log directory on host (state dir is a named volume, not on the host)
if [ -d /var/log/globus-connect-server ]; then
    pass "/var/log/globus-connect-server exists"
else
    fail "/var/log/globus-connect-server does not exist"
fi

echo ""
echo "=== Globus FUSE Mounts ==="

FUSE_CHECKED=0
for unit in xrootdfs-shire xrootdfs-shiren; do
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
        FUSE_CHECKED=1
        mnt="/mnt/globus/${unit#xrootdfs-}"
        if mountpoint -q "$mnt" 2>/dev/null; then
            pass "$unit active, $mnt is a mountpoint"
            if ls "$mnt/" >/dev/null 2>&1; then
                pass "$mnt is readable"
            else
                fail "$mnt is a mountpoint but not readable"
            fi
        else
            fail "$unit is active but $mnt is not a mountpoint"
        fi
    fi
done
if [ "$FUSE_CHECKED" -eq 0 ]; then
    echo "  (skipped — xrootdfs units not active)"
fi

echo ""
echo "=== Globus Connect Server ==="

GCS_CONTAINER=$(podman ps --filter label=idac.service=globus-connect-server --format '{{.Names}}' 2>/dev/null | head -1)
if [ -z "$GCS_CONTAINER" ]; then
    GCS_CONTAINER=$(podman ps --format '{{.Names}}' 2>/dev/null | grep -i globus | head -1)
fi

if [ -n "$GCS_CONTAINER" ]; then
    pass "GCS container '$GCS_CONTAINER' is running"

    # Restart policy
    GCS_RESTART=$(podman inspect "$GCS_CONTAINER" --format '{{.HostConfig.RestartPolicy.Name}}' 2>/dev/null)
    if [ "$GCS_RESTART" = "always" ] || [ "$GCS_RESTART" = "unless-stopped" ]; then
        pass "GCS restart policy: $GCS_RESTART"
    else
        warn "GCS restart policy: ${GCS_RESTART:-unknown} (expected always or unless-stopped)"
    fi

    # Host networking
    GCS_NET=$(podman inspect "$GCS_CONTAINER" --format '{{.HostConfig.NetworkMode}}' 2>/dev/null)
    if [ "$GCS_NET" = "host" ]; then
        pass "GCS network mode: host"
    else
        fail "GCS network mode: ${GCS_NET:-unknown} (expected host)"
    fi

    # Container hostname
    GCS_HOSTNAME=$(podman exec "$GCS_CONTAINER" hostname 2>/dev/null || true)
    if [ "$GCS_HOSTNAME" = "$HOST_FQDN" ]; then
        pass "GCS container hostname matches host FQDN ($GCS_HOSTNAME)"
    else
        fail "GCS container hostname '$GCS_HOSTNAME' != host FQDN '$HOST_FQDN'"
    fi

    # Port 443 listening
    if ss -tlnp | grep -q ':443 '; then
        pass "port 443 listening"
    else
        warn "port 443 not listening (GCS node setup may not be complete)"
    fi

    # FUSE mounts visible inside container
    if podman exec "$GCS_CONTAINER" test -d /mnt/globus/shire 2>/dev/null; then
        pass "/mnt/globus/shire visible in GCS container"
    else
        warn "/mnt/globus/shire not visible in GCS container"
    fi
    if podman exec "$GCS_CONTAINER" test -d /mnt/globus/shiren 2>/dev/null; then
        pass "/mnt/globus/shiren visible in GCS container"
    else
        warn "/mnt/globus/shiren not visible in GCS container"
    fi
else
    echo "  (skipped — GCS container not running)"
fi

echo ""
echo "==============================="
echo "RESULT: $PASS passed, $FAIL failed, $WARN warnings"

if [ "$FAIL" -gt 0 ]; then
    exit 1
else
    exit 0
fi
