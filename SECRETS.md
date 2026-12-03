# Secrets layout for the containerized xrootd proxy

No secret is ever committed to this repo or baked into the container image.
Everything sensitive lives on the `/service/shire` NFS share and is bind-mounted
read-only into the container at runtime by `compose.prod.yaml`.

## Layout

| Host path | Container path | What it is |
|---|---|---|
| `/service/shire/xrootd/certs/hostcert.pem` | `/etc/xrootd/certs/hostcert.pem` | InCommon IGTF server certificate, **cert only, no chain** |
| `/service/shire/xrootd/certs/hostkey.pem` | `/etc/xrootd/certs/hostkey.pem` | Matching private key |
| `/service/shire/xrootd/auth/sss.keytab` | `/etc/xrootd/auth/sss.keytab` | Shared secret for SSS auth to the shire backend |
| `/service/shire/xrootd/macaroons/macaroon-secret` | `/etc/xrootd/macaroons/macaroon-secret` | Macaroon signing key |

The IGTF CA bundle (~1097 certs in `/etc/grid-security/certificates/`) is *not* a
secret and is not mounted — it comes from the `osg-ca-certs` RPM installed in the
image.

`authfile` is not secret either; it is committed at `prod/authfile` and baked
into the image.

## Ownership and the root_squash problem

`/service/shire` is exported with `root_squash`, so **root on the VM cannot write
to it** — root is mapped to `nobody`. The tree is owned by the `astro-dtn`
service account, uid `1725455`, gid `2121725455`.

Two consequences:

1. To place or update secrets, become that user:

   ```bash
   sudo -u astro-dtn install -m 0600 /path/to/newkey \
       /service/shire/xrootd/certs/hostkey.pem
   ```

   `init.sh` creates the `astro-dtn` account with these exact ids, so this works
   on any VM that has been initialized. Before `init.sh` has run, use the numeric
   ids instead:

   ```bash
   setpriv --reuid=1725455 --regid=2121725455 --clear-groups \
       install -m 0600 /path/to/newkey /service/shire/xrootd/certs/hostkey.pem
   ```

2. The xrootd process must *run* as that uid, or it cannot read mode-0600 files
   on the share. The image creates an `astro-dtn` user with that uid/gid and
   `compose.prod.yaml` sets `user:` accordingly. This is why the container does
   not run as the usual `xrootd` (uid 194) account.

Permissions on the share:

```
/service/shire/xrootd/                    0755  astro-dtn
/service/shire/xrootd/certs/hostcert.pem  0644  astro-dtn   (public)
/service/shire/xrootd/certs/hostkey.pem   0600  astro-dtn
/service/shire/xrootd/auth/sss.keytab     0600  astro-dtn
/service/shire/xrootd/macaroons/macaroon-secret  0600  astro-dtn
```

## Certificates

The current InCommon IGTF certificate is issued to
`CN=rohan.astro.washington.edu` with subject alternative names covering the whole
fleet:

```
DNS:rohan.astro.washington.edu, DNS:rohan1.astro.washington.edu,
DNS:rohan2.astro.washington.edu, DNS:rohan3.astro.washington.edu,
DNS:rohan4.astro.washington.edu, DNS:rohan5.astro.washington.edu
```

So one cert/key pair on the shared path serves every DTN VM, and the generic
`hostcert.pem` / `hostkey.pem` filenames in `prod/xrootd-rohan.cfg` need no
per-host edits.

If a VM ever needs its own certificate, drop it in a per-host directory and point
the compose file at it by adding a line to that host's `.env` (init.sh only
rewrites the `DTN_FQDN` line, so it persists), then redeploy — no config change
required:

```bash
echo XROOTD_CERT_DIR=/service/shire/xrootd/certs/rohan2.astro.washington.edu >> .env
./deploy.sh
```

Note that `hostcert.pem` must be the **server certificate only**. Production uses
the `-cert-only` file rather than the cert-and-chain bundle; xrootd's GSI module
wants the leaf on its own.

## Renewal

The certificate expires **2026-10-02**. To renew: request a new IGTF server cert
from UW-IT with the same SAN list, then replace both files as the `astro-dtn` uid
(step 1 above) and restart the container on each VM:

```bash
podman restart xrootd-proxy
```
