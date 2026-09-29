# Deploying the xrootd proxy to a DTN VM

Target: stock Rocky 9 VM with the `/service/shire` NFS mount already in fstab.

```bash
git clone <this repo> /root/idac-uw-dtn
cd /root/idac-uw-dtn
sudo ./init.sh
sudo podman compose -f compose.prod.yaml build
sudo podman compose -f compose.prod.yaml up -d
sudo bash verify.sh
```

`verify.sh` exits 0 when the deployment is good.

## What each piece does

| File | Role |
|---|---|
| `init.sh` | Host-level only: podman + podman-compose, ESnet sysctl tuning, firewall, the `astro-dtn` service account, log dirs, logrotate, secret preflight. Idempotent. |
| `Dockerfile.prod` | Rocky 9 + OSG 24 repo, xrootd 5.9.6 and the same RPM set as bare-metal rohan. No secrets baked in. |
| `compose.prod.yaml` | One service, `network_mode: host`, secrets bind-mounted read-only from `/service/shire`, logs bind-mounted to the host. |
| `prod/xrootd-rohan.cfg` | The production proxy config (TLS, GSI/VOMS, HTTP, TPC, macaroons, adler32). |
| `verify.sh` | Post-deploy checks, including a write round-trip to shire and LSST VOMS trust (SLAC `.lsc`, issuing CA, logged AC failures). `--gsi-write` adds 4 more that drive a full client-to-backend write. |
| `SECRETS.md` | What must exist on `/service/shire` and how to put it there. |
| `logrotate-dtn.conf` | Caps xrootd and GCS logs at ~500MB each (100MB x 4 rotated + active). |

Directories:

| Directory | Contents |
|---|---|
| `prod/` | xrootd proxy config and helpers deployed into the container. `prod/vomsdir/` overrides VOMS trust files from the `vo-client` RPM (see `maintenance/2026-09-29-SLAC-VOMS-DN`). |
| `tests/` | Offline tests; `tests/voms-lsc/run.sh` checks the SLAC `.lsc` against the VOMS library without real credentials. |
| `globus/` | Per-node GCS deployment files: systemd units, node-init scripts. `gateway-reference/` holds checked-in copies of gateway config that lives on Globus's servers. |
| `setup/` | First-time shire-side setup instructions. |
| `maintenance/` | Date-stamped records of completed system changes (e.g. shire config changes). |
| `plans/` | Design docs, deployment plans, and procedures (CONTAINERIZATION-BRIEF, GLOBUS-PLAN, GCS-NEW-NODE). |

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

## Per-host configuration: `.env`

Exactly one thing in this repo is per-machine: the host's own FQDN, which
`compose.prod.yaml` uses as the container's hostname. `init.sh` writes it to
`.env` in the repo directory, which podman compose reads automatically:

```
DTN_FQDN=rohan2.astro.washington.edu
```

`.env` is gitignored and must never be copied between hosts. shire logs incoming
proxy connections under this name, so a stale value attributes one node's traffic
to another. If `DTN_FQDN` is unset the compose fallback is the deliberately bogus
`unconfigured.invalid`, so the mistake is visible rather than silent, and
`verify.sh` fails the "container hostname matches host FQDN" check.

This is also why `init.sh` must be run **from the checkout you deploy from** —
it writes `.env` next to itself.

## Rollout to another VM (rohan2..rohan5)

The secrets already live on the shared NFS path and the certificate SANs already
cover the fleet, so the commands above are the whole procedure — `init.sh`
handles the one per-host value for you.

Two things to confirm on a new VM, because `init.sh` warns rather than fails:

- `/service/shire` is mounted and `xrootd/certs/` is populated. `init.sh` does
  not create the mount.
- The storage interface is named `enp6s0`. If not, pass `STORAGE_IF=...` to
  `init.sh` (the MTU check in `verify.sh` assumes the same name).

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
- **A full write through the proxy to shire.** Both write tests are automated in
  `verify.sh` — see below. See "backend identity" for the significant finding.

### Write tests in verify.sh

`verify.sh` runs a **backend write round-trip by default**: over SSS, straight to
shire, it writes a dot-file under `/data/shire/rubin-data`, reads it back,
compares the content, deletes it, and then confirms the deletion. It mutates no
configuration and needs no restart, so it is safe on a production node. This is
the check that proves the uid decision below did not break the backend.

`verify.sh --gsi-write` additionally drives a **full client-to-backend write**:
GSI/TLS to the proxy, authorization against the authfile, then SSS on to shire.
Because we hold no LSST credentials it mints a throwaway CA and client
certificate and authorizes them with a temporary `u dtnverify` rule.

Two things to understand before using that flag:

- **It restarts the container twice.** xrootd reads the CA trust directory and
  the grid-mapfile only at startup, so the credential cannot be introduced — or
  afterwards genuinely withdrawn — without a restart. Removing the files is not
  sufficient; the running process keeps what it loaded. Treat it as a
  maintenance-window operation.
- **It briefly widens who the proxy accepts.** The rollback is installed as an
  EXIT trap, so an interrupted run still reverts, and the script then verifies
  the rollback and fails loudly if anything survived.

Because that path authorizes via a temporary rule rather than the real
`lsstddmopr` template, it validates the plumbing, not production authorization.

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
