#!/usr/bin/env bash
# Generate a new private key + CSR for the fleet-wide InCommon IGTF host cert,
# using OSG's osg-cert-request inside the opensciencegrid/pki-tools container.
#
#   sudo ./make-csr.sh                 # writes into /service/shire/xrootd/certs
#   sudo ./make-csr.sh --dest DIR      # writes somewhere else (testing)
#
# Output (DATE = today, YYYY-MM-DD):
#   DIR/hostkey-DATE.pem   0600  private key   (never leaves DIR)
#   DIR/hostcsr-DATE.pem   0644  CSR           (world-readable so root can scp it)
#
# Everything is written as the service uid, because /service/shire is exported
# with root_squash. The container runs as that uid and writes straight into a
# private staging dir on the destination, so the key never touches local disk.
# The script does not touch the running containers or the live
# hostcert.pem/hostkey.pem.
#
# See README.md in this directory for the full procedure.

set -euo pipefail

# ---- Pre-programmed request metadata (taken from the current hostcert.pem) ----
CN="rohan.astro.washington.edu"
SANS=(
    rohan.astro.washington.edu      # CN repeated: osg-cert-request does not add it
    rohan1.astro.washington.edu
    rohan2.astro.washington.edu
    rohan3.astro.washington.edu
    rohan4.astro.washington.edu
    rohan5.astro.washington.edu
)
COUNTRY="US"
STATE="Washington"
LOCALITY="Seattle"
ORG="University of Washington"
KEY_LENGTH=4096

# ---- Environment ----
SVC_UID="${DTN_UID:-1725455}"
SVC_GID="${DTN_GID:-2121725455}"
DEST="/service/shire/xrootd/certs"
REGISTRY="hub.osg-htc.org/opensciencegrid/pki-tools"
TAG="${PKI_TOOLS_TAG:-}"   # override, e.g. PKI_TOOLS_TAG=25-release

usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest) DEST="$2"; shift 2 ;;
        -h|--help) usage 0 ;;
        *) echo "unknown argument: $1" >&2; usage 1 ;;
    esac
done

die() { echo "ERROR: $*" >&2; exit 1; }
as_svc() { setpriv --reuid="$SVC_UID" --regid="$SVC_GID" --clear-groups "$@"; }

[[ $EUID -eq 0 ]] || die "run as root (needs podman and setpriv)"
as_svc test -d "$DEST" -a -w "$DEST" || die "$DEST is not a directory writable by uid $SVC_UID"

DATE="$(date +%F)"
KEY="$DEST/hostkey-$DATE.pem"
CSR="$DEST/hostcsr-$DATE.pem"
for f in "$KEY" "$CSR"; do
    as_svc test -e "$f" && die "$f already exists; refusing to overwrite (move it aside first)"
done

# ---- Resolve the newest pki-tools release image ----
# The bare "release"/"latest" tags are stale (last built 2022), so pick the
# highest numbered "NN-release" tag. hub.osg-htc.org needs auth to list tags,
# so the list comes from the Docker Hub mirror of the same repo.
if [[ -z "$TAG" ]]; then
    TAG="$(curl -fsS 'https://hub.docker.com/v2/repositories/opensciencegrid/pki-tools/tags?page_size=100&name=-release' \
        | jq -r '.results[].name' | grep -E '^[0-9]+-release$' | sort -V | tail -1)" \
        || die "could not list pki-tools tags; set PKI_TOOLS_TAG=NN-release to skip the lookup"
    [[ -n "$TAG" ]] || die "no NN-release tags found; set PKI_TOOLS_TAG"
fi
IMAGE="$REGISTRY:$TAG"
echo ">> Using $IMAGE"
podman pull -q "$IMAGE" >/dev/null
echo ">> $(podman run --rm --network none "$IMAGE" -V)"

# ---- Generate into a private staging dir on the destination ----
STAGE="$(as_svc mktemp -d "$DEST/.csr-staging.XXXXXX")"
cleanup() { as_svc rm -rf -- "$STAGE"; }
trap cleanup EXIT

ALT_ARGS=()
for san in "${SANS[@]}"; do ALT_ARGS+=(--altname "$san"); done

# label=disable: don't relabel the (NFS) bind mount for SELinux.
podman run --rm --network none \
    --user "$SVC_UID:$SVC_GID" \
    --security-opt label=disable \
    -v "$STAGE:/output" \
    "$IMAGE" \
    --hostname "$CN" "${ALT_ARGS[@]}" \
    --country "$COUNTRY" --state "$STATE" --locality "$LOCALITY" \
    --organization "$ORG" --key-length "$KEY_LENGTH"

as_svc test -s "$STAGE/$CN-key.pem" -a -s "$STAGE/$CN.req" || die "osg-cert-request did not produce the expected files"

# ---- Sanity checks before publishing ----
as_svc openssl req -in "$STAGE/$CN.req" -noout -verify >/dev/null 2>&1 || die "CSR self-signature does not verify"
csr_pub="$(as_svc openssl req -in "$STAGE/$CN.req" -noout -pubkey)"
key_pub="$(as_svc openssl pkey -in "$STAGE/$CN-key.pem" -pubout)"
[[ "$csr_pub" == "$key_pub" ]] || die "CSR public key does not match generated key"
# We once shipped an EC key. Require RSA in both the key and the CSR.
if ! as_svc openssl rsa -in "$STAGE/$CN-key.pem" -check -noout 2>/dev/null | grep -qx 'RSA key ok' \
   || ! as_svc openssl req -in "$STAGE/$CN.req" -noout -text | grep -q 'Public Key Algorithm: rsaEncryption'; then
    die "key/CSR is not RSA"
fi

# ---- Move into place with final names and modes (still as the service uid) ----
as_svc chmod 0600 "$STAGE/$CN-key.pem"
as_svc chmod 0644 "$STAGE/$CN.req"
as_svc mv -n "$STAGE/$CN-key.pem" "$KEY"
as_svc mv -n "$STAGE/$CN.req" "$CSR"

# ---- Report ----
echo
echo ">> Wrote:"
as_svc ls -l "$KEY" "$CSR"
echo
echo ">> CSR contents:"
as_svc openssl req -in "$CSR" -noout -subject
as_svc openssl req -in "$CSR" -noout -text | grep -A1 'Subject Alternative Name' | tail -1 | sed 's/^ */   /'
echo "   key: $(as_svc openssl pkey -in "$KEY" -noout -text_pub | head -1 | sed 's/^ *//')"

# Compare against the currently deployed cert, if any (read-only).
LIVE="$DEST/hostcert.pem"
if as_svc test -r "$LIVE"; then
    norm_sans() { tr ',' '\n' | sed 's/^ *//; /^$/d' | sort; }
    live_sans="$(as_svc openssl x509 -in "$LIVE" -noout -ext subjectAltName | tail -n +2 | norm_sans)"
    csr_sans="$(as_svc openssl req -in "$CSR" -noout -text | grep -A1 'Subject Alternative Name' | tail -1 | norm_sans)"
    echo
    if [[ "$live_sans" == "$csr_sans" ]]; then
        echo ">> SAN list matches deployed $LIVE"
    else
        echo ">> WARNING: SAN list differs from deployed $LIVE:"
        diff <(echo "$live_sans") <(echo "$csr_sans") | sed 's/^/   /' || true
    fi
fi

echo
echo ">> Next: attach $CSR to the UW-IT ticket (see README.md)."
