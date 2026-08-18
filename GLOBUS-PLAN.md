# Globus Connect Server for IDAC-UW DTN VMs

Add Globus Connect Server (GCS v5.4) as a second containerized service on the
DTN VMs, giving UW users a Globus endpoint that reads and writes data on both
shire (`/data/shire`, 1.4PB HDD) and shiren (`/nvme/shiren`, 14TB NVMe) through
the existing xrootd infrastructure.

## Architecture

```
                          ┌──────────────────────────────────────────────────┐
                          │                rohan1 / rohan2                   │
  Globus                  │                                                  │
  Transfer ──443/HTTPS──▶ │  ┌──────────────────────────────────────┐        │
  Service   50000-51000   │  │  globus-connect-server container      │        │
                          │  │  (Rocky 9, systemd, GCS v5.4)        │        │
                          │  │  POSIX connector ──▶ /mnt/globus/    │        │
                          │  └──────────────────────────┬───────────┘        │
                          │                             │ bind mount         │
                          │        ┌────────────────────┼──────────────┐     │
                          │        │  xrootdfs FUSE (host systemd)    │     │
                          │        │  mounts as astro-dtn             │     │
                          │        │  SSS identity: globus            │     │
                          │        │                                  │     │
                          │        │  /mnt/globus/shire  ──▶ /data/shire    │
                          │        │  /mnt/globus/shiren ──▶ /nvme/shiren   │
                          │        └────────────────────┬─────────────┘     │
                          │                             │ xroot://           │
  Rubin/LSST              │  ┌──────────────────────────┴─────────────┐     │
  clients ──1094/xroot──▶ │  │  xrootd-proxy container                │     │
                          │  │  (existing, unchanged)                 │     │
                          │  └────────────────────────────────────────┘     │
                          └─────────────────────────┬───────────────────────┘
                                                    │ SSS (both identities)
                                                    ▼
                                      shire.astro.washington.edu:1095
                                      xrootd server, single instance
                                      exports: /data/shire, /nvme/shiren
                                      authfile: xrootd=full, globus=restricted
```

**Data flow — reads (Globus transfer out):**
1. Globus user authenticates with UW identity via GCS
2. GCS maps identity to local user `astro-dtn`
3. GCS reads from `/mnt/globus/shire/` or `/mnt/globus/shiren/` (FUSE mounts) as `astro-dtn`
4. xrootdfs translates to xroot protocol, authenticates to shire as `globus` SSS identity
5. Shire's authfile grants `globus` read access to `/data/shire` (minus `rubin-data`) and `/nvme/shiren`
6. Shire's xrootd process (uid 194) reads the file — POSIX permissions enforce world-readable-only

**Data flow — writes (Globus transfer in):**
1. Same auth chain, GCS writes to `/mnt/globus/shire/globus-incoming/` or `/mnt/globus/shiren/globus-incoming/`
2. xrootdfs writes through to shire as `globus` identity
3. Shire's authfile grants `globus` write access to `/data/shire/globus-incoming` and `/nvme/shiren/globus-incoming`
4. File lands owned by uid 194 (xrootd) on shire's filesystem

**Access control layers (reads):**
- Layer 1: GCS identity — only UW-authenticated users (domain restriction)
- Layer 2: xrootd authfile on shire — `globus` identity denied `rubin-data`; read-only on everything else
- Layer 3: POSIX on shire — xrootd process (uid 194) can only read world-readable content

## Prerequisites

- **Shire changes.** Widen the xrootd export to cover `/data/shire` and `/nvme/shiren`,
  add the `globus` SSS identity, update the authfile, create `globus-incoming` on
  both volumes. See `shire-globus-setup` in this repo.
- **UW in Globus.** UW's CILogon identity provider must be available in Globus for
  domain-restricted authentication. UW is already in InCommon/CILogon.

## Port summary

| Port | Service | Direction | Notes |
|------|---------|-----------|-------|
| 1094 | xrootd proxy | inbound | Existing, unchanged |
| 443 | GCS HTTPS | inbound+outbound | Collections, GridFTP control, ACME |
| 50000–51000 | GCS data | inbound+outbound | GridFTP data channels |

No port conflict between xrootd (1094) and GCS (443, 50000–51000).

## Phase 1: Host preparation

Changes to `init.sh` (or a separate `init-globus.sh`):

### 1a. Install xrootd-fuse

```bash
dnf install -y xrootd-fuse
```

Already tested on rohan2 — installs `xrootd-fuse`, `xrootd-client-libs`, `xrootd-libs`,
`fuse` (2.x compat), and `fuse3` is already present.

### 1b. Configure FUSE

```bash
echo "user_allow_other" > /etc/fuse.conf
chmod 644 /etc/fuse.conf
```

Required so that the GCS container (running as a different user) can access the
FUSE mount created by `astro-dtn`.

### 1c. Create FUSE mountpoints

```bash
mkdir -p /mnt/globus/shire /mnt/globus/shiren
chown astro-dtn:astro-dtn /mnt/globus /mnt/globus/shire /mnt/globus/shiren
```

### 1d. Systemd units for xrootdfs

Two FUSE mounts, one per storage volume. Both use the same SSS keytab and
authenticate to shire as the `globus` identity.

Create `/etc/systemd/system/xrootdfs-shire.service`:

```ini
[Unit]
Description=XRootD FUSE mount for Globus — /data/shire via SSS
After=network-online.target remote-fs.target
Requires=network-online.target

[Service]
Type=forking
User=astro-dtn
Group=astro-dtn
Environment=XrdSecPROTOCOL=sss
Environment=XrdSecSSSKT=/service/shire/xrootd/auth/sss-globus.keytab
ExecStart=/bin/xrootdfs -o rdr=xroot://shire.astro.washington.edu:1095//data/shire/,allow_other /mnt/globus/shire
ExecStop=/bin/fusermount -u /mnt/globus/shire
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
```

Create `/etc/systemd/system/xrootdfs-shiren.service`:

```ini
[Unit]
Description=XRootD FUSE mount for Globus — /nvme/shiren via SSS
After=network-online.target remote-fs.target
Requires=network-online.target

[Service]
Type=forking
User=astro-dtn
Group=astro-dtn
Environment=XrdSecPROTOCOL=sss
Environment=XrdSecSSSKT=/service/shire/xrootd/auth/sss-globus.keytab
ExecStart=/bin/xrootdfs -o rdr=xroot://shire.astro.washington.edu:1095//nvme/shiren/,allow_other /mnt/globus/shiren
ExecStop=/bin/fusermount -u /mnt/globus/shiren
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
```

**Key detail:** Each mount points to its respective export on shire. The GCS
collection root at `/mnt/globus/` encompasses both via subdirectories `shire/`
and `shiren/`.

**Keytab:** Both units share the same keytab (`sss-globus.keytab`) containing
only the `globus` SSS key. See the shire changes doc for keytab creation.

### 1e. Firewall

```bash
firewall-cmd --permanent --add-port=443/tcp
firewall-cmd --permanent --add-port=50000-51000/tcp
firewall-cmd --reload
```

### 1f. SELinux

The FUSE mountpoint and GCS state directory need appropriate SELinux labels:

```bash
semanage fcontext -a -t container_file_t '/mnt/globus(/.*)?'
restorecon -Rv /mnt/globus
```

GCS persistent state at `/var/lib/globus-connect-server` lives in a named podman
volume, so it does not need host-side SELinux labeling.

## Phase 2: GCS container image

Create `Dockerfile.globus`:

```dockerfile
FROM docker.io/library/rockylinux:9

ARG DTN_UID=1725455
ARG DTN_GID=2121725455
ARG DTN_USER=astro-dtn

# Globus repo
RUN dnf install -y \
        https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm \
        https://downloads.globus.org/globus-connect-server/stable/installers/repo/rpm/globus-repo-latest.noarch.rpm \
    && dnf install -y 'dnf-command(config-manager)' \
    && dnf install -y globus-connect-server54 \
    && dnf clean all

# Service account — must match the FUSE mount owner so GCS can read/write it.
RUN groupadd -g ${DTN_GID} ${DTN_USER} 2>/dev/null || true && \
    useradd -u ${DTN_UID} -g ${DTN_GID} -M -s /sbin/nologin ${DTN_USER} 2>/dev/null || true

# GCS log directory (state dir is managed entirely by the GCS RPM as gcsweb)
RUN mkdir -p /var/log/globus-connect-server

# GCS configuration files baked into the image (not secrets)
COPY globus/identity-mapping.json /etc/globus/identity-mapping.json
COPY globus/restrict-paths.json   /etc/globus/restrict-paths.json

# GCS needs systemd as PID 1 (it manages Apache, GridFTP, GCS Manager as services)
CMD ["/sbin/init"]
```

GCS expects to manage its own systemd services (Apache httpd, GridFTP, GCS
Manager API). Podman supports this with `--systemd=true` (automatic when CMD is
`/sbin/init`), which is the standard way to run GCS in a container on RHEL/Rocky.

## Phase 3: Compose / deployment

Create `compose.globus.yaml` (separate from the xrootd proxy compose file):

```yaml
services:
  globus-connect-server:
    build:
      context: .
      dockerfile: Dockerfile.globus
      args:
        DTN_UID: "${DTN_UID:-1725455}"
        DTN_GID: "${DTN_GID:-2121725455}"
    image: idac-uw-dtn/globus-connect-server:latest
    container_name: globus-connect-server
    hostname: "${DTN_FQDN:-unconfigured.invalid}"
    network_mode: host
    restart: unless-stopped
    # GCS needs systemd as PID 1.
    # With podman: --systemd=true is set automatically when CMD is /sbin/init.
    tmpfs:
      - /run
      - /tmp
    volumes:
      # FUSE mounts — shire and shiren data exposed via xrootdfs
      - "/mnt/globus:/mnt/globus:rw,rslave"
      # GCS secrets from the shared NFS mount, same infrastructure as xrootd.
      # deployment-key.json is generated manually (Phase 4) and placed here
      # by the operator; it is shared across all DTN VMs via NFS.
      - "${GCS_SECRETS_DIR:-/service/shire/globus}:/service/shire/globus:ro"
      # GCS persistent state (node config, managed certs). Named volume so the
      # RPM's directory tree (gcs-manager/, etc/) is seeded from the image.
      - "gcs-state:/var/lib/globus-connect-server:rw"
      # GCS logs on the host
      - "/var/log/globus-connect-server:/var/log/globus-connect-server:rw"
    labels:
      idac.service: globus-connect-server

volumes:
  gcs-state:
```

**`rslave` propagation:** The FUSE mounts are created on the host; `rslave` ensures
the container sees them even if they mount after the container starts. Both
`/mnt/globus/shire` and `/mnt/globus/shiren` are visible inside the container
through the single `/mnt/globus` bind mount.

**Secrets from NFS:** The same `/service/shire` NFS mount that provides xrootd
secrets also provides GCS secrets. The `deployment-key.json` is generated once
by a human (Phase 4) and placed in `/service/shire/globus/`. All DTN VMs see it
automatically — no need to copy secrets between hosts.

A separate compose file keeps the GCS lifecycle independent — bring GCS up/down
without touching the xrootd proxy: `podman compose -f compose.globus.yaml up -d --build`.

## Phase 4: One-time GCS setup (MANUAL — human operator only)

**This entire phase is performed by a human at a terminal.** It involves
interactive browser authentication, secret generation, and decisions that
should not be automated. Do not script or automate these steps.

### 4a. Create the secrets directory on the NFS share

GCS secrets live on `/service/shire` alongside the existing xrootd secrets,
using the same ownership model. On shire (or from a DTN VM as `astro-dtn`):

```bash
sudo -u astro-dtn mkdir -p /service/shire/globus
```

This maps to `/data/shire/@Service/rohan/data/globus/` on shire's local
filesystem. All DTN VMs see it at `/service/shire/globus/`.

### 4b. Create the Globus endpoint

Shell into the GCS container and run the endpoint setup interactively:

```bash
podman exec -it globus-connect-server bash

globus-connect-server endpoint setup "UW Astronomy" \
    --organization "University of Washington Astronomy" \
    --owner OWNER@washington.edu \
    --contact-email CONTACT@washington.edu
```

This generates `deployment-key.json` inside the container. **Immediately**
copy it to the NFS share so it is backed up and available to all DTN VMs.

The NFS share is mounted read-only inside the container, so the copy must
happen from the host. The NFS share is exported with `root_squash`, so root
cannot write to it directly — the file must be installed as `astro-dtn`.

```bash
# From the host (as root), copy the key out of the container:
podman cp globus-connect-server:/deployment-key.json /tmp/deployment-key.json
chmod a+r /tmp/deployment-key.json

# Switch to astro-dtn to write to the NFS share:
su - astro-dtn -c \
    'install -m 0600 /tmp/deployment-key.json /service/shire/globus/deployment-key.json'

# Clean up the temporary copy:
rm /tmp/deployment-key.json
```

Verify it landed:

```bash
ls -l /service/shire/globus/deployment-key.json
# -rw-------. 1 astro-dtn astro-dtn ... deployment-key.json
```

The deployment key is the master credential for this Globus endpoint. It is
the only way to add nodes later and cannot be regenerated. The globus secrets
directory is 0755 so root can traverse it; individual secret files are 0600
owned by `astro-dtn`.

### 4c. Set up the node

Run inside the container as root. The deployment key is on NFS (owned by
`astro-dtn`, mode 0600), so `root_squash` prevents root from reading it
directly. Use `runuser` to read it as `astro-dtn`:

```bash
podman exec -it globus-connect-server bash

# Inside the container:
runuser -u astro-dtn -- cat /service/shire/globus/deployment-key.json > /tmp/deployment-key.json
globus-connect-server node setup --deployment-key /tmp/deployment-key.json
rm /tmp/deployment-key.json
```

This configures and enables GCS systemd services (Apache httpd, GCS Manager).
GCS state lives in a named podman volume (`gcs-state`), not on the host
filesystem — the volume is seeded from the image's directory tree on first use.

### 4d. Authenticate and associate subscription

```bash
globus-connect-server login localhost
```

Opens a browser flow. Authenticate as the endpoint owner.

Then associate the Globus subscription (required before creating managed
mapped collections):

```bash
globus-connect-server endpoint set-subscription-id SUBSCRIPTION_ID
```

Replace `SUBSCRIPTION_ID` with the actual subscription UUID from your Globus
account.

### 4e. Create the storage gateway

```bash
globus-connect-server storage-gateway create posix \
    "UW Astronomy Shire" \
    --domain washington.edu \
    --restrict-paths file:/etc/globus/restrict-paths.json \
    --identity-mapping file:/etc/globus/identity-mapping.json
```

**Identity mapping** (`/etc/globus/identity-mapping.json` — baked into image):

```json
{
  "DATA_TYPE": "expression_identity_mapping#1.0.0",
  "mappings": [
    {
      "source": "{identity_provider}",
      "match": ".*washington.edu.*",
      "output": "astro-dtn"
    }
  ]
}
```

All UW-authenticated Globus users map to the single `astro-dtn` local account.

**Path restrictions** (`/etc/globus/restrict-paths.json` — baked into image):

```json
{
  "DATA_TYPE": "path_restrictions#1.0.0",
  "read": ["/shire", "/shiren"],
  "read_write": ["/shire/globus-incoming", "/shiren/globus-incoming"]
}
```

Paths are relative to the collection root (`/mnt/globus/`). `/shire` maps to
`/mnt/globus/shire` which is `/data/shire/` on shire via FUSE; `/shiren` maps
to `/mnt/globus/shiren` which is `/nvme/shiren/` on shire via FUSE.

### 4f. Create the collection

```bash
globus-connect-server collection create \
    STORAGE_GATEWAY_ID \
    /mnt/globus/ \
    "UW Astronomy Data"
```

The collection root is `/mnt/globus/`, which contains both FUSE mounts as
subdirectories. Users see `shire/` (1.4PB HDD) and `shiren/` (14TB NVMe) at
the top level, and can write to `shire/globus-incoming/` and
`shiren/globus-incoming/`.

### 4g. (Optional) Restrict to a Globus group

If you want to require arnor system access in addition to UW identity, create a
Globus Group containing authorized users and apply it as an access rule on the
collection. This is configured through the Globus web app, not the CLI.

## Phase 5: Testing

### FUSE mount verification

```bash
# Start both FUSE mounts
systemctl start xrootdfs-shire xrootdfs-shiren

# Verify shire mount shows data
ls /mnt/globus/shire/
# Should list user directories, @Service, etc. — but NOT rubin-data contents

# Verify shiren mount shows data
ls /mnt/globus/shiren/
# Should list user directories on the NVMe volume

# Confirm rubin-data is blocked (xrootd authfile deny)
ls /mnt/globus/shire/rubin-data/
# Should fail or show empty — the globus identity is denied access

# Confirm world-readable enforcement (shire)
ls /mnt/globus/shire/someuser/
# Private dirs (mode 0700) should fail; world-readable dirs should list

# Confirm shire globus-incoming is writable
sudo -u astro-dtn touch /mnt/globus/shire/globus-incoming/test-write
sudo -u astro-dtn rm /mnt/globus/shire/globus-incoming/test-write

# Confirm shiren globus-incoming is writable
sudo -u astro-dtn touch /mnt/globus/shiren/globus-incoming/test-write
sudo -u astro-dtn rm /mnt/globus/shiren/globus-incoming/test-write
```

### GCS verification

```bash
# Container is running with GCS services
podman exec globus-connect-server systemctl status apache2 gcs-manager

# Port 443 is listening
ss -tlnp | grep :443

# Endpoint shows in Globus web app
globus-connect-server endpoint show
```

### End-to-end Globus transfer

1. Log into app.globus.org with a UW identity
2. Navigate to the "UW Astronomy Data" collection
3. Browse — should see `shire/` and `shiren/` at top level
4. Browse into `shire/` — should see world-readable directories
5. Attempt to browse a private directory — should fail
6. Transfer a file from another endpoint into `shire/globus-incoming/`
7. Verify the file landed on shire at `/data/shire/globus-incoming/`
8. Transfer a file into `shiren/globus-incoming/`
9. Verify the file landed on shire at `/nvme/shiren/globus-incoming/`

## Files to create

| File | Purpose |
|------|---------|
| `Dockerfile.globus` | GCS container image |
| `compose.globus.yaml` | GCS compose deployment |
| `globus/identity-mapping.json` | Map all UW users to astro-dtn |
| `globus/restrict-paths.json` | Read everywhere, write to globus-incoming |
| `globus/xrootdfs-shire.service` | Systemd unit for shire FUSE mount |
| `globus/xrootdfs-shiren.service` | Systemd unit for shiren FUSE mount |

Changes to existing files:

| File | Change |
|------|--------|
| `init.sh` (or new `init-globus.sh`) | FUSE setup, firewall ports, SELinux labels |

## Secrets and persistent state

Secrets live on the `/service/shire` NFS mount, the same infrastructure used by
the xrootd proxy. All DTN VMs see the same files. The operator creates these
manually — they are never generated by automation.

| Item | NFS path (`/service/shire/...`) | Container path | Notes |
|------|-------------------------------|----------------|-------|
| Deployment key | `globus/deployment-key.json` | `/service/shire/globus/deployment-key.json` | Master credential. Generated once by a human (Phase 4b). Cannot be regenerated. Shared across all DTN VMs. |
| Globus SSS keytab | `xrootd/auth/sss-globus.keytab` | (used by host xrootdfs, not the container) | Authenticates the FUSE mount to shire as the `globus` identity. |

Per-host state (NOT shared via NFS):

| Item | Location | Notes |
|------|----------|-------|
| GCS node config | Named volume `gcs-state` → `/var/lib/globus-connect-server/` | Generated by `node setup` (Phase 4c). Per-host — each DTN VM has its own node identity. Owned by `gcsweb` (uid 997). |
| Let's Encrypt certs | Inside `gcs-state` volume | Auto-renewed by GCS via ACME on port 443. |
| GCS logs | `/var/log/globus-connect-server/` (bind mount) | On the host for persistence and log rotation. |

## Open questions

1. **FUSE performance.** xrootdfs adds overhead (userspace ↔ kernel transitions).
   For large transfers, this may be a bottleneck. If performance is insufficient,
   the fallback is a direct NFS mount of `/data/shire` on the DTN VMs, which
   trades the xrootd access control layer for raw POSIX speed.

2. **xrootdfs stability under load.** xrootdfs is not heavily used in production
   at most sites (FUSE xrootd mounts are more common in HTC job environments).
   Long-running FUSE mounts with sustained Globus transfer traffic should be
   load-tested.

3. **`rubin-data` children owned by xrootd.** Even with the authfile denying
   `globus` access to `rubin-data`, some subdirectories within `rubin-data` are
   owned by uid 194 (xrootd). If the authfile deny is the only barrier, verify
   that it truly blocks all access — the POSIX layer alone would not block the
   owner. The authfile deny should be sufficient since it is evaluated before
   the filesystem operation, but this should be tested explicitly.

4. **File ownership on writes.** Files written through Globus → FUSE → xrootd
   land as uid 194 (xrootd) on shire, not uid 1725455 (astro-dtn). Through the
   FUSE mount they appear as astro-dtn (FUSE owner masking). Decide whether
   uid 194 ownership on shire is acceptable or if a post-write chown is needed.
