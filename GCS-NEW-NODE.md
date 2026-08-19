# Adding a new GCS node (DTN VM)

First-time setup for a new DTN VM joining the existing Globus endpoint.
The endpoint, storage gateway, and collection already exist on Globus —
this procedure registers a new node and exports its identity to NFS so
the container can restore it on future rebuilds.

## Prerequisites

- init.sh has been run on the new VM (FUSE mounts, firewall, etc.)
- The GCS container image is built and running
- `/service/shire/globus/deployment-key.json` exists on NFS
- You have the endpoint owner's UW credentials for the Globus login step

## Procedure

### 1. Start the container

```bash
podman compose -f compose.globus.yaml up -d --build
```

The container will stay running (systemd inside keeps it alive), but the
gcs-node-init boot service will log "no node file" and skip GCS setup.
Port 443 will NOT be listening — that is expected until you complete the
steps below.

### 2. Shell into the container

```bash
podman exec -it globus-connect-server bash
```

### 3. Register the node and export its identity

```bash
# Read the deployment key (root_squash workaround)
runuser -u astro-dtn -- cat /service/shire/globus/deployment-key.json \
    > /tmp/deployment-key.json

# Register this node with Globus and export the node identity.
# Replace HOSTNAME with the short hostname (e.g., rohan3).
globus-connect-server node setup \
    --deployment-key /tmp/deployment-key.json \
    --export-node /tmp/node-HOSTNAME.json

rm -f /tmp/deployment-key.json
```

This registers the node, configures httpd, and starts GCS services.
Port 443 should now be listening.

### 4. Save the node export to NFS

From the host (not inside the container):

```bash
# Copy the export file out of the container
podman cp globus-connect-server:/tmp/node-HOSTNAME.json /tmp/node-HOSTNAME.json

# podman cp creates root-owned files; astro-dtn must be able to read it
chmod a+r /tmp/node-HOSTNAME.json

# Install on NFS as astro-dtn (root_squash prevents root from writing)
runuser -u astro-dtn -- \
    install -m 0600 /tmp/node-HOSTNAME.json \
    /service/shire/globus/node-HOSTNAME.json

rm -f /tmp/node-HOSTNAME.json
```

### 5. Verify

```bash
# Port 443 should be listening
ss -tlnp | grep :443

# GCS services should be running
podman exec globus-connect-server systemctl status httpd gcs_manager

# The node file should be on NFS
ls -la /service/shire/globus/node-HOSTNAME.json
```

### 6. Test automatic recovery

Rebuild the container to confirm the boot service restores the node:

```bash
podman compose -f compose.globus.yaml up -d --build

# Wait a few seconds for the boot service, then verify
sleep 5
ss -tlnp | grep :443
podman exec globus-connect-server systemctl status httpd gcs_manager
```

## What this creates

| Artifact | Location | Sensitive | Notes |
|----------|----------|-----------|-------|
| Node registration | Globus cloud | n/a | Links this VM to the endpoint |
| Node identity file | `/service/shire/globus/node-HOSTNAME.json` | Yes (RSA private key) | Must be mode 0600, owned by astro-dtn |

The node identity file contains the node's RSA private key (JWK format)
and node UUID. It is the same sensitivity class as `deployment-key.json`.
All DTN VMs see it via NFS, but only the matching VM uses it (selected by
hostname).

## Removing a node

If a DTN VM is being decommissioned:

```bash
# Inside the container, before shutdown:
globus-connect-server node cleanup

# Then remove the node file from NFS:
runuser -u astro-dtn -- rm /service/shire/globus/node-HOSTNAME.json
```
