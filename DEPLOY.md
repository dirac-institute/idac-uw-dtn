# Deploying the xrootd proxy to a DTN VM

Target: stock Rocky 9 VM with the `/service/shire` NFS mount already in fstab.

```bash
git clone <this repo> /root/idac-uw-dtn
cd /root/idac-uw-dtn
sudo ./init.sh
sudo ./deploy.sh
sudo bash verify.sh
```

`deploy.sh` is the same command on every host; it decides which compose files
this host runs (see "Which hosts run what" below), builds the images, and
recreates the containers. Flags are passed on to `podman compose up`
(`./deploy.sh --no-cache`, `./deploy.sh --pull`); any other subcommand is passed
through with the right files (`./deploy.sh ps`, `./deploy.sh logs -f`,
`./deploy.sh down`).

`verify.sh` exits 0 when the deployment is good.

## What each piece does

| File | Role |
|---|---|
| `init.sh` | Host-level only: podman + podman-compose, ESnet sysctl tuning, firewall, the `astro-dtn` service account, log dirs, logrotate, secret preflight. Idempotent. |
| `deploy.sh` | The deploy command for every host. Holds the host → compose-file table, checks `.env`, then `up -d --build --force-recreate`. |
| `systemd/podman-restart-idac-dtn.conf` | Drop-in that makes `podman-restart.service` wait for `/service/shire` and the xrootdfs mounts, so containers actually come back after a reboot. Installed by `init.sh`. |
| `Dockerfile.prod` | Rocky 9 + OSG 24 repo, xrootd 5.9.6 and the same RPM set as bare-metal rohan. No secrets baked in. |
| `compose.prod.yaml` | One service, `network_mode: host`, secrets bind-mounted read-only from `/service/shire`, logs bind-mounted to the host and copied to `podman logs` (journald). |
| `prod/run-xrootd.sh` | Container entrypoint: starts xrootd and copies its main log to stdout for `podman logs`. |
| `prod/xrootd-rohan.cfg` | The production proxy config (TLS, GSI/VOMS, HTTP, TPC, macaroons, adler32). |
| `verify.sh` | 25 post-deploy checks, including a write round-trip to shire. `--gsi-write` adds 4 more that drive a full client-to-backend write. |
| `SECRETS.md` | What must exist on `/service/shire` and how to put it there. |
| `logrotate-dtn.conf` | Caps xrootd and GCS logs at ~500MB each (100MB x 4 rotated + active). |

Directories:

| Directory | Contents |
|---|---|
| `prod/` | xrootd proxy config and helpers deployed into the container. |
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

**Logs: a file on the host, and a copy in `podman logs`.** xrootd writes its
main log to `/var/log/xrootd/rohan/xrootd.log` on the host (`-n rohan` adds the
`rohan/`). That file is the full record: it survives container replacement,
fail2ban's xrootd jail reads it, and `logrotate-dtn.conf` rotates it.
`prod/run-xrootd.sh`, the container's entrypoint, also copies it to the
container's stdout from the moment the container starts, so

```bash
podman logs -f xrootd-proxy        # or: ./deploy.sh logs -f
```

shows the main xrootd log, startup included. `compose.prod.yaml` sends that copy
to journald, which caps its size; `journalctl CONTAINER_NAME=xrootd-proxy` also
shows earlier containers' output. For anything older, or for rotated logs, read
the files under `/var/log/xrootd/rohan/`.

## Which hosts run what

The fleet is not uniform, and `deploy.sh` is the one place that says so:

| Host | Compose files |
|---|---|
| rohan1 | `compose.prod.yaml` (xrootd proxy) + `compose.globus.yaml` (GCS) |
| rohan2, rohan3 | `compose.globus.yaml` only |

To change what a host runs, edit `host_compose_files` in `deploy.sh` and re-run
it on that host. A service dropped from a host is not removed for you;
`podman rm -f` it, or it keeps coming back at boot. Avoid `podman compose -f ...` by hand: that is how a host
ends up running something the table doesn't say (e.g. the proxy on rohan2),
and because boot restarts whatever containers exist, the mistake then
survives every reboot.

Why `--force-recreate`: podman-compose recreates a container only when the
compose YAML changes. The xrootd config is baked into the image, so a plain
`up -d --build` after a config change builds the new image and keeps running
the old one.

## Boot persistence

At boot, `podman-restart.service` starts every container that exists with
`restart: unless-stopped` (or `always`), unless an operator stopped it. It
works from the containers that exist, not from the compose files, so a reboot
brings back whatever `deploy.sh` last created. After `./deploy.sh down`,
nothing starts at boot until the next deploy.

The stock unit waits only for `network-online.target`, which arrives before
the `/service/shire` NFS mount, so at boot it used to fail with
`cannot stat /service/shire/...` and nothing retried. `init.sh` installs
`systemd/podman-restart-idac-dtn.conf` as a drop-in adding
`RequiresMountsFor=/service/shire` and ordering it after the xrootdfs units.
`verify.sh` checks that both are in effect.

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
handles the one per-host value for you. A host not yet in `deploy.sh`'s table
needs an entry first; `deploy.sh` refuses to run on an unknown host.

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
