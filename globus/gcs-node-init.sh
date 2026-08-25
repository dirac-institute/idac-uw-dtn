#!/bin/bash
# GCS node initialization — runs at container boot as a systemd oneshot.
#
# If a node export file exists on NFS for this host, imports it to restore
# the node identity and start GCS services.  If no export file exists
# (first boot of a new DTN VM), exits cleanly — the operator must run the
# first-time setup procedure (see GCS-NEW-NODE.md).

set -euo pipefail

SECRETS_DIR=/service/shire/globus
DEPLOYMENT_KEY="$SECRETS_DIR/deployment-key.json"
DTN_USER=astro-dtn

# Derive node file name from the container hostname (set by DTN_FQDN).
# rohan2.astro.washington.edu → node-rohan2.json
HOST_SHORT="$(hostname -s)"
NODE_FILE="$SECRETS_DIR/node-${HOST_SHORT}.json"

if [ ! -e "$DEPLOYMENT_KEY" ]; then
    echo "gcs-node-init: deployment-key.json not found at $DEPLOYMENT_KEY"
    echo "gcs-node-init: cannot initialize GCS — check NFS mount"
    exit 1
fi

if [ ! -e "$NODE_FILE" ]; then
    echo "gcs-node-init: no node file at $NODE_FILE"
    echo "gcs-node-init: this is a new node — run the first-time setup procedure"
    echo "gcs-node-init: (see plans/GCS-NEW-NODE.md in the idac-uw-dtn repo)"
    exit 0
fi

echo "gcs-node-init: importing node from $NODE_FILE"

# NFS root_squash prevents root from reading 0600 files owned by astro-dtn.
runuser -u "$DTN_USER" -- cat "$DEPLOYMENT_KEY" > /tmp/deployment-key.json
runuser -u "$DTN_USER" -- cat "$NODE_FILE" > /tmp/node-import.json

globus-connect-server node setup \
    --deployment-key /tmp/deployment-key.json \
    --import-node /tmp/node-import.json

rm -f /tmp/deployment-key.json /tmp/node-import.json

echo "gcs-node-init: done"
