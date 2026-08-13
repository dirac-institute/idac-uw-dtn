# Deploying the xrootd proxy to a DTN VM

Target: stock Rocky 9 VM with the `/service/shire` NFS mount already in fstab.

```bash
git clone <this repo> /root/idac-uw-dtn
cd /root/idac-uw-dtn
sudo ./init.sh
sudo podman compose -f compose.prod.yaml up -d --build
sudo bash verify.sh
```

`verify.sh` exits 0 when the deployment is good.

## What each piece does

| File | Role |
|---|---|
| `init.sh` | Host-level only: podman + podman-compose, ESnet sysctl tuning, firewall 1094/tcp, `/var/log/xrootd`, secret preflight. Idempotent. |
| `Dockerfile.prod` | Rocky 9 + OSG 24 repo, xrootd 5.9.6 and the same RPM set as bare-metal rohan. No secrets baked in. |
| `compose.prod.yaml` | One service, `network_mode: host`, secrets bind-mounted read-only from `/service/shire`, logs bind-mounted to the host. |
| `prod/xrootd-rohan.cfg` | The production proxy config (TLS, GSI/VOMS, HTTP, TPC, macaroons, adler32). |
| `verify.sh` | 22 post-deploy checks. |
| `SECRETS.md` | What must exist on `/service/shire` and how to put it there. |

## Deliberate choices

**Host networking.** The container shares the VM's network stack, so the 10G NIC
is in the data path with no bridge or NAT. Access control is a VM/hypervisor
concern, not a container one.

**The container runs as `astro-dtn` (uid 1725455), not `xrootd` (uid 194).**
`/service/shire` is exported with `root_squash` and owned by `astro-dtn`, so that
is the only uid that can read mode-0600 secrets off the share. See `SECRETS.md`.

**Generic cert filenames.** `prod/xrootd-rohan.cfg` refers to
`hostcert.pem`/`hostkey.pem` rather than production's
`rohan.astro.washington.edu-incommon-igtf-*` names, so one image runs unmodified
on every VM. The current InCommon cert's SANs already cover rohan1–rohan5.

**Config filename.** Inside the container the config stays at
`/etc/xrootd/xrootd-rohan.cfg`, and the instance name stays `-n rohan`, matching
the bare-metal `xrootd@rohan` unit.

## Boot persistence

`restart: unless-stopped` only survives reboot if `podman-restart.service` is
enabled, which `init.sh` does.

## Rollout to another VM (rohan2..rohan5)

Nothing is host-specific except the FQDN. The secrets already live on the shared
NFS path and the certificate SANs already cover the fleet, so the same three
commands above are the whole procedure.

## What has and has not been validated

Verified on rohan1:

- Config loads with every production plugin: GSI, VOMS, macaroons, HTTP, TPC,
  SSS, authfile (3 entries).
- TLS 1.3 handshake, chain validating against the IGTF bundle from `osg-ca-certs`.
- GSI authentication end to end — `xrdfs query config version` returns `v5.9.6`
  when presenting a GSI proxy minted from the host certificate.
- HTTPS on 1094 answers `curl` with the certificate validating against
  `/etc/grid-security/certificates`.
- Authorization is enforced: an unauthorized DN gets `permission denied` rather
  than data, which is the correct response given `prod/authfile`.
- **A full write through the proxy to shire.** Using a throwaway dev CA and
  client certificate (since we hold no LSST credentials), a file was written
  through `localhost:1094` to `/data/shire/rubin-data/`, read back byte-identical,
  and then removed. The dev CA, grid-mapfile and temporary authfile entry lived
  only in the container's writable layer and were reverted by recreating the
  container; the test files were deleted from shire. See "backend identity" below
  for the significant finding.

### Backend identity: why running as `astro-dtn` is safe

The container runs as uid 1725455 while bare-metal rohan runs xrootd as uid 194
(`xrootd`), and shire's authfile grants access to exactly one identity:

```
u xrootd /data/shire/rubin-data a
```

That looked like it might break the backend. It does not. shire's log shows the
containerized proxy authenticating as `login as xrootd` — the SSS identity comes
from the keytab, not from the uid the process runs under. The write test above
confirms this empirically.

### shire's namespace

shire exports only `/data/shire/rubin-data` (`all.export` in
`xrootd-shire.cfg`); anything else, including the `@Service/rohan/data` path that
NFS-mounts at `/service/shire`, returns "Stating path is disallowed". Paths used
through the proxy must live under `/data/shire/rubin-data`.

### Still unvalidated

- **Real VOMS authorization.** GSI *authentication* succeeds without VOMS
  attributes, but `prod/authfile` grants write only via the `lsstddmopr`
  template, which requires VOMS org `lsst`, group `/lsst`, role `ddmopr`. The dev
  certificate was authorized by a temporary `u devtest` rule instead, so the
  template itself is untested. A real credential holder is still needed to
  confirm the VOMS path.
- **Third-party copy and adler32 checksums.** The helper scripts are installed
  and the handlers load, but neither was exercised.

Until the VOMS path is confirmed by a credential holder, do not treat rohan1 as a
drop-in replacement for rohan.
