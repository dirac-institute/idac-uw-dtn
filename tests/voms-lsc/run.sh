#!/bin/bash
# Offline test of the LSST .lsc for voms.slac.stanford.edu against the same VOMS
# library code path libXrdVoms uses. No network and no real credentials: it
# builds throwaway CAs carrying the exact DNs from SLAC's Sep 2026 notice, mints
# VOMS proxies signed by stand-ins for SLAC's old and new server certs, and
# checks which ones the .lsc under test accepts.
#
#   tests/voms-lsc/run.sh [lscfile]    (default: prod/vomsdir/lsst/...)
#
# Needs voms-proxy-fake, the VOMS C++ headers, g++ and openssl:
#   EL9 (EPEL):     dnf install voms-clients-cpp voms-devel gcc-c++ openssl
#   Debian/Ubuntu:  apt install voms-clients voms-dev g++ libssl-dev
#
# To test the file actually baked into the production image, with its exact
# VOMS library version:
#   podman run --rm --user 0 -v "$PWD/tests/voms-lsc:/t:ro,Z" \
#       idac-uw-dtn/xrootd-proxy:latest bash -c \
#       'dnf -y -q install voms-clients-cpp voms-devel gcc-c++ &&
#        /t/run.sh /etc/grid-security/vomsdir/lsst/voms.slac.stanford.edu.lsc'
#
# Exits 0 when the new chain is accepted and a bogus .lsc is rejected (the
# control that proves verification is really happening). Whether the old chain
# is still accepted is reported but not required.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LSC=$(readlink -f "${1:-$HERE/../../prod/vomsdir/lsst/voms.slac.stanford.edu.lsc}")
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
cd "$W"
mkdir ca vomsdir vomsdir/lsst
export RANDFILE="$W/.rnd"   # older voms-proxy-fake builds want a writable one
touch "$RANDFILE"

g++ -O1 -o xrdvoms-check "$HERE/xrdvoms-check.cc" -lvomsapi -lssl -lcrypto

OLD_DN='/DC=org/DC=incommon/C=US/ST=California/O=Stanford University/CN=voms.slac.stanford.edu'
NEW_DN='/DC=org/DC=incommon/C=US/ST=California/L=Stanford/O=Stanford University/CN=voms.slac.stanford.edu'
CA3_DN='/C=US/O=Internet2/CN=InCommon RSA IGTF Server CA 3'
CA4_DN='/C=US/O=Internet2/CN=InCommon RSA IGTF Server CA 4'

mkca() { # name dn
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.crt" -days 1 \
        -subj "$2" -addext basicConstraints=critical,CA:true \
        -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
    local h; h=$(openssl x509 -in "$1.crt" -noout -subject_hash)
    cp "$1.crt" "ca/$h.0"
    printf "access_id_CA X509 '%s'\npos_rights globus CA:sign\ncond_subjects globus '\"*\"'\n" \
        "$2" > "ca/$h.signing_policy"
}
mkleaf() { # name dn ca
    openssl req -new -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "$2" 2>/dev/null
    openssl x509 -req -in "$1.csr" -CA "$3.crt" -CAkey "$3.key" -CAcreateserial -days 1 \
        -out "$1.crt" -extfile <(printf 'keyUsage=critical,digitalSignature,keyEncipherment\nbasicConstraints=CA:false\n') 2>/dev/null
    chmod 600 "$1.key"
}
mkca ca3 "$CA3_DN"
mkca ca4 "$CA4_DN"
mkca uca '/C=US/O=Test/CN=Test User CA'
mkleaf voms-old "$OLD_DN" ca3
mkleaf voms-new "$NEW_DN" ca4
mkleaf user '/C=US/O=Test/CN=Test User' uca

for v in old new; do
    voms-proxy-fake -q -cert user.crt -key user.key -certdir ca \
        -hostcert "voms-$v.crt" -hostkey "voms-$v.key" \
        -voms lsst -uri voms.slac.stanford.edu:15003 \
        -fqan /lsst/Role=ddmopr/Capability=NULL -rfc -out "proxy-$v.pem" 2>/dev/null
done

accepts() { # lscfile proxyfile
    cp "$1" vomsdir/lsst/voms.slac.stanford.edu.lsc
    X509_CERT_DIR="$W/ca" X509_VOMS_DIR="$W/vomsdir" ./xrdvoms-check "$2"
}

RC=0
echo "Testing $LSC"
if out=$(accepts "$LSC" proxy-new.pem); then
    echo "  PASS: AC from SLAC's new cert accepted ($out)"
else
    echo "  FAIL: AC from SLAC's new cert rejected: $out"; RC=1
fi
if out=$(accepts "$LSC" proxy-old.pem); then
    echo "  INFO: AC from SLAC's old cert accepted ($out)"
else
    echo "  INFO: AC from SLAC's old cert rejected"
fi
printf '/CN=bogus\n/CN=bogus\n' > bogus.lsc
if out=$(accepts bogus.lsc proxy-new.pem); then
    echo "  FAIL: control: a bogus .lsc was accepted, so nothing is being verified ($out)"; RC=1
else
    echo "  PASS: control: a bogus .lsc is rejected"
fi
exit $RC
