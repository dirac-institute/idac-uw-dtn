# Containerize XRootD Proxy for IDAC DTN VMs

Migrate the xrootd proxy service from bare-metal `rohan` (1 Gbps) into a Podman container that runs on `rohan1` (10 Gbps) and future VM hosts. The result is a repo-driven workflow: clone, run an init script, `podman compose up -d`.

> **CRITICAL SAFETY RULE:** `rohan.astro.washington.edu` is the live production proxy actively serving Rubin/LSST data. You may **inspect** it via `ssh root@rohan` but you must **NEVER modify anything** on it. All changes happen on `rohan1.astro.washington.edu` only.

## Background

The UW Astronomy IDAC runs an xrootd proxy that fronts a large Rubin/LSST data store ("shire"). The proxy handles X.509/VOMS authentication from science clients, TLS, HTTP/WebDAV, third-party copy (TPC), and macaroon-based authorization, then forwards requests to the shire backend over SSS authentication.

Today this runs bare-metal on `rohan`, a physical machine with a single 1 Gbps NIC — far too slow. The new VMs (`rohan1` first, then more) have 10 Gbps public interfaces. The goal is an identical containerized proxy on each VM, deployed from this git repo.

## Goals

1. **Repo-driven deployment.** On a stock Rocky 9 VM: clone this private repo, run one idempotent init script as root, then `podman compose up -d`. The xrootd process lives inside the container.
2. **Everything in the repo except secrets.** Configs, Dockerfiles, helper scripts, compose file — all committed. Secrets (HTTPS certs, SSS keytab, macaroon secret, IGTF CA bundle) live on a network-mounted share on the VM at `/service/shire` and are bind-mounted into the container.
3. **Maximum network throughput.** Use Podman host networking (or equivalent) to give the container direct access to the VM's NIC. No NAT, no bridge, no port mapping. Network-level access control is handled at the VM/hypervisor layer, not at the container layer. The init script applies ESnet-recommended sysctl tuning and opens the firewall port.
4. **Read-only access to rohan.** You have `ssh root@rohan` to inspect the running production config. You have `ssh root@rohan1` to test changes. Never modify rohan.
5. **Idempotent init script.** The script must be safe to re-run during iterative development on rohan1 and then produce the same result on a fresh VM. Keep it short. Anything that *can* be done in the container image *should* be — the init script handles only host-level concerns (sysctl, firewall, podman install, directory setup).
6. **Dev environment preservation (stretch goal).** The repo currently has a dev-mode docker-compose with shire+rohan+client on a bridge network using self-signed certs. Ideally this still works after your changes and manifestly corresponds to the prod setup. This can be deferred to a follow-up session.

## System Inventory

### rohan (PROD — READ-ONLY)

- **Host:** `rohan.astro.washington.edu`
- Physical machine, Rocky 9.8
- **NIC:** eno1 — **1 Gbps**, MTU 1500
- **XRootD:** 5.9.6 (OSG24 RPMs), bare-metal, systemd `xrootd@rohan`
- **Port:** 1094/tcp (firewall open)
- **Network tuning:** none (stock sysctl)
- **Shell:** tcsh default, bash available

### rohan1 (TEST TARGET)

- **Host:** `rohan1.astro.washington.edu`
- VM, Rocky 9.8 (stock)
- **NICs:**
  - enp1s0 — management (no IP)
  - enp5s0 — **10 Gbps**, 198.48.92.116/28 (public, internet-facing)
  - enp6s0 — **100 Gbps RDMA**, 10.64.44.5/24, MTU 9000 (storage only — connects to shire, NOT the internet)
- **NFS mount:** `shire.inf:/data/shire/@Service/rohan/data` at `/service/shire` (RDMA, in fstab)
- **Container runtime:** none installed
- **Firewall:** ssh only, no 1094/tcp yet
- **Network tuning:** none (stock sysctl)
- **Shell:** tcsh default, bash available

## Production XRootD Configuration Reference

This is the full production config running on rohan. The containerized version must replicate this functionality.

### xrootd-rohan.cfg

```
# XRootD Proxy Server Configuration (Rohan)
# X.509 authenticated endpoint proxying to Shire

# Basic proxy settings
all.export /
xrd.port 1094

xrootd.fslib default
xrootd.seclib default

# Use checksums rubin does
xrootd.chksum adler32 /etc/xrootd/xroot-adler32.sh

# Proxy to shire
pss.origin shire.astro.washington.edu:1095

# Load the proxy lib
ofs.osslib libXrdPss.so

# sec level
sec.level local none
sec.level remote standard

# Turn on VOMS
sec.protparm gsi -vomsfun:libXrdVoms.so -vomsfunparms:dbg

# Turn on TLS
xrd.tls /etc/xrootd/certs/rohan.astro.washington.edu-incommon-igtf-cert-only.crt /etc/xrootd/certs/rohan.astro.washington.edu-incommon-igtf.key
xrd.tlsca certdir /etc/grid-security/certificates
xrootd.tls capable all

# X.509 authentication for clients
sec.protocol gsi -dlgpxy:1 -exppxy:=creds -cert:/etc/xrootd/certs/rohan.astro.washington.edu-incommon-igtf-cert-only.crt -key:/etc/xrootd/certs/rohan.astro.washington.edu-incommon-igtf.key
sec.protbind * gsi

# Backend authentication to shire using shared secret
sec.protocol sss -c /etc/xrootd/auth/sss.keytab -s /etc/xrootd/auth/sss.keytab

# Enable TPC
all.role proxy server
ofs.tpc fcreds ?gsi =X509_USER_PROXY ttl 60 70 xfr 100 autorm pgm /etc/xrootd/xrdcp-tpc.sh

# VOMS auth details
acc.audit deny
acc.authdb /etc/xrootd/auth/authfile
acc.authrefresh 60
ofs.authorize 1

# HTTP Protocol
if exec xrootd
    xrd.protocol http libXrdHttp.so
fi
http.selfhttps2http no

# X509 VOMS in HTTP(s) protocol
http.staticpreload http://static/robots.txt /etc/xrootd/robots.txt
http.secxtractor libXrdVoms.so dbg
http.header2cgi Authorization authz

# Set all.sitename in order to use Macaroon
all.sitename IDAC-UW

# Http tpc settings
http.exthandler xrdtpc libXrdHttpTPC.so
http.exthandler xrdmacaroons libXrdMacaroons.so
macaroons.secretkey /etc/xrootd/macaroons/macaroon-secret

# Macaroon auth lib (order matters — must be after authdb)
ofs.authlib ++ libXrdMacaroons.so

# Logging
xrootd.trace all debug
pss.trace all debug
ofs.trace all debug
```

### Helper scripts

**xroot-adler32.sh:**
```sh
#!/bin/sh
file=$1
gfal-sum xroot://xrootd@shire.astro.washington.edu:1095/$1 adler32 | cut -d ' ' -f2
```

**xrdcp-tpc.sh (third-party copy):**
```sh
#!/bin/sh
set -- `getopt S: -S 1 $*`
while [ $# -gt 0 ]
do
  case $1 in
  -S)
      ((nstreams=$2-1))
      [ $nstreams -ge 1 ] && TCPstreamOpts="-S $nstreams"
      shift 2
      ;;
  --)
      shift
      break
      ;;
  esac
done

src=$1
dst=$2
export XrdSecDEBUG=1
echo "xrdcp $TCPstreamOpts -f $src xroot://xrootd@shire.astro.washington.edu:1095/${dst}" > /var/log/xrootd/xrdcp-tpc_$$.log
xrdcp $TCPstreamOpts -f $src xroot://xrootd@shire.astro.washington.edu:1095/${dst} >> /var/log/xrootd/xrdcp-tpc_$$.log 2>&1
```

**robots.txt:**
```
User-agent: *
Disallow: /
```

### Authorization file (authfile)

```
= lsstddmopr o: lsst g: /lsst r: ddmopr
x lsstddmopr /data/shire/rubin-data rwildn
o lsst /data/shire/rubin-data rl
```

### CA Trust Chain

The active cert's issuer is `InCommon RSA IGTF Server CA 3` (hash `1e49ade3`). This CA cert lives in `/etc/grid-security/certificates/`, provided by the `osg-ca-certs` RPM. The `/etc/xrootd/ca/` directory on rohan contains only stale development artifacts and is not used by the production config — the production config uses `/etc/grid-security/certificates/` (via `xrd.tlsca certdir`).

For the containerized setup: the `osg-ca-certs` package installed inside the container image provides everything needed for CA trust. No need to manage `/etc/xrootd/ca/` in production.

### Secrets file layout on rohan (structure only, not contents)

```
/etc/xrootd/certs/
  rohan.astro.washington.edu-incommon-igtf-cert-only.crt  # TLS + GSI cert (server cert only)
  rohan.astro.washington.edu-incommon-igtf.key            # TLS + GSI private key

/etc/xrootd/auth/
  sss.keytab    # shared secret for shire backend auth
  authfile      # VOMS authorization rules (not secret — commit to repo)

/etc/xrootd/macaroons/
  macaroon-secret   # macaroon signing key

/etc/grid-security/certificates/
  ~1097 CA cert files from osg-ca-certs RPM (installed in container image)
```

### RPM packages on rohan (with exact repo sources)

The Dockerfile must use the same repos as production. Packages come from two sources:

**From OSG24 repo** (`https://repo.osg-htc.org/osg/24-main/el9/release/`):
```
xrootd-5.9.6-1.1.osg24.el9
xrootd-server-5.9.6-1.1.osg24.el9
xrootd-server-libs-5.9.6-1.1.osg24.el9
xrootd-client-5.9.6-1.1.osg24.el9
xrootd-client-libs-5.9.6-1.1.osg24.el9
xrootd-libs-5.9.6-1.1.osg24.el9
xrootd-voms-5.9.6-1.1.osg24.el9
xrootd-selinux-5.9.6-1.1.osg24.el9
osg-ca-certs-1.144-1.osg24.el9       (provides /etc/grid-security/certificates/)
vo-client-142-2.osg24.el9            (VOMS info)
```

**From EPEL repo:**
```
voms-2.1.3-1.el9
gfal2-2.23.5-1.el9
gfal2-plugin-file-2.23.5-1.el9
gfal2-plugin-xrootd-2.23.5-1.el9
python3-gfal2-1.13.1-1.el9
python3-gfal2-util-1.9.1-1.el9
gfal2-util-scripts-1.9.1-1.el9
```

The Dockerfile must install `epel-release` and the `osg-release-24` RPM (from `https://repo.osg-htc.org/osg/24-main/el9/release/x86_64/`) to enable both repos before installing packages. The OSG repo is configured with `priority=98` and GPG key `RPM-GPG-KEY-OSG-24-developer`.

## Network Tuning Reference

Both hosts currently have stock (untuned) sysctl values:

```
net.core.rmem_max = 212992
net.core.wmem_max = 212992
net.ipv4.tcp_rmem = 4096  131072  6291456
net.ipv4.tcp_wmem = 4096  16384   4194304
net.core.netdev_max_backlog = 1000
net.ipv4.tcp_congestion_control = cubic
net.core.default_qdisc = fq_codel
```

ESnet recommended values for 10G NICs (up to ~100ms RTT), from https://fasterdata.es.net/host-tuning/linux/:

```
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.ipv4.tcp_mtu_probing = 1
net.core.default_qdisc = fq
# Leave tcp_congestion_control as cubic (default)
# Do NOT modify net.tcp_mem
```

The init script should write these to `/etc/sysctl.d/90-network-tuning.conf`, apply with `sysctl --system`, and then **verify each setting** by running `sysctl <name>` and confirming the value was taken up by the OS.

### Jumbo Frames / MTU

On rohan1:
- **enp5s0** (10G public): MTU 1500 — standard for internet-facing traffic, do not change.
- **enp6s0** (100G storage/RDMA to shire): MTU 9000 — already configured for jumbo frames.

The `net.ipv4.tcp_mtu_probing = 1` sysctl setting (included above) enables path MTU discovery, which lets TCP adapt to the jumbo frame path on enp6s0 without breaking on the 1500-byte internet path. No additional MTU configuration is needed in the init script, but the init script should verify that the MTUs are as expected and warn if enp6s0 is not at 9000.

## Repo Current State

The repo currently contains a **development-only** docker-compose setup that does not match production:

| Aspect | Repo (dev) | Production (rohan) |
|--------|-----------|-------------------|
| Architecture | 3 containers: shire + rohan + client, bridge network | Proxy only; shire is separate infrastructure |
| Auth | Basic GSI + SSS, self-signed certs | GSI/VOMS, InCommon IGTF certs, macaroons, TPC |
| TLS | None | Full TLS with IGTF CA bundle |
| HTTP | None | HTTP/WebDAV protocol, macaroons, TPC handlers |
| Checksums | None | adler32 via gfal2 proxy to backend |
| Networking | Docker bridge | Host networking (bare metal) |
| Certs | Self-signed CA, generated by setup.sh | InCommon IGTF certs + osg-ca-certs (~1097 CAs) |
| Container runtime | Docker | N/A (bare metal) |

## Constraints & Decisions

- **Container runtime:** Podman (not Docker). Install `podman` and `podman-compose` in the init script.
- **Networking:** Use `network_mode: host` in the compose file. The container gets the VM's full network stack — no bridge, no NAT, no port mapping. xrootd binds to 0.0.0.0:1094 directly.
- **Secrets path convention:** Secrets live under `/service/shire` on the host (NFS mount). Establish a clear subdirectory layout (e.g., `/service/shire/xrootd/certs/`, `/service/shire/xrootd/auth/`, `/service/shire/xrootd/macaroons/`) and document what files go where. The compose file bind-mounts these into the container.
- **IGTF CA bundle:** The ~1097 IGTF CA certs come from the `osg-ca-certs` RPM. Install **inside the container image** (via OSG24 repo in the Dockerfile). They go to `/etc/grid-security/certificates/` inside the container.
- **Config file paths inside container:** Keep the same `/etc/xrootd/` layout as production so the config works without path changes. Bind-mount secrets into those paths.
- **Per-host certs:** Each VM will likely need its own certificate with the correct CN/SAN matching its FQDN. The cert/key filenames in the xrootd config may need to be parameterized (e.g., via environment variable or per-host config overlay).
- **Logging:** xrootd logs should go to a bind-mounted host directory (e.g., `/var/log/xrootd/`) so they survive container restarts.
- **SELinux:** Rocky 9 has SELinux enforcing by default. May need appropriate contexts for bind-mounted paths, or use `:z`/`:Z` volume flags in podman.

## Suggested Approach

### Phase 1 — Init Script & Host Prep

Write `init.sh` (idempotent, runs as root):
- Install podman and podman-compose (if not present)
- Write ESnet sysctl tuning to `/etc/sysctl.d/90-network-tuning.conf` and apply
- Open firewall port 1094/tcp (idempotent: check before adding)
- Create host directories for logs (`/var/log/xrootd/`)
- Verify `/service/shire` is mounted and expected secret paths exist (warn if not)

### Phase 2 — Container Image

Write a new `Dockerfile.prod` (or rework `Dockerfile.rohan`):
- Base on `rockylinux:9`
- Add the OSG24 yum repo
- Install: xrootd, xrootd-server, xrootd-voms, xrootd-libs, voms, gfal2, gfal2-plugin-xrootd, python3-gfal2, gfal2-util-scripts, osg-ca-certs, vo-client
- Copy non-secret config files from the repo: xrootd config, helper scripts, robots.txt, authfile
- Set up proper permissions and the xrootd user/directories
- Do NOT copy any secrets — those come via bind mounts at runtime

### Phase 3 — Compose File

Write `compose.prod.yaml`:
- One service: the xrootd proxy
- `network_mode: host`
- Bind-mount secrets from `/service/shire/xrootd/` into `/etc/xrootd/` paths
- Bind-mount log directory
- Restart policy: `unless-stopped`
- Run as xrootd user inside the container

### Phase 4 — Test on rohan1

Deploy to rohan1 and verify:
- Container starts and xrootd binds to port 1094
- TLS handshake works from an external client
- GSI/VOMS authentication works
- Proxy reads from shire backend via SSS
- HTTP/WebDAV access works
- Macaroon generation and validation works
- Third-party copy works
- Checksum (adler32) works
- Network throughput is meaningfully better than rohan's 1 Gbps

### Phase 5 (stretch) — Dev Environment Alignment

Update the existing dev docker-compose so it still works (self-signed certs, local shire, bridge networking) but the configs and Dockerfile structure manifestly correspond to the production setup. Defer to a follow-up session.

## Files to Create or Modify

| File | Action | Purpose |
|------|--------|---------|
| `init.sh` | Create | Idempotent host initialization script |
| `Dockerfile.prod` | Create | Production container image with OSG packages |
| `compose.prod.yaml` | Create | Production compose file (host networking, bind mounts) |
| `rohan.cfg` | Rewrite | Match production xrootd config (TLS, VOMS, HTTP, TPC, macaroons) |
| `xrdcp-tpc.sh` | Create | Third-party copy helper script |
| `xroot-adler32.sh` | Create | Checksum helper (gfal2-based) |
| `robots.txt` | Create | Disallow all crawling |
| `auth/authfile` | Create | VOMS authorization rules (not a secret) |
| Existing dev files | Preserve | Keep docker-compose.yaml, Dockerfile.shire, Dockerfile.client, etc. |

## Secrets Documentation

Files that need to be placed under `/service/shire/xrootd/` before the container can start:

| Host Path | Container Path | Description |
|-----------|---------------|-------------|
| `/service/shire/xrootd/certs/*.crt` | `/etc/xrootd/certs/` | InCommon IGTF server certificate |
| `/service/shire/xrootd/certs/*.key` | `/etc/xrootd/certs/` | Server private key |
| `/service/shire/xrootd/auth/sss.keytab` | `/etc/xrootd/auth/sss.keytab` | SSS shared secret for shire backend |
| `/service/shire/xrootd/macaroons/macaroon-secret` | `/etc/xrootd/macaroons/macaroon-secret` | Macaroon signing key |

> **Per-host certs:** Each VM will need its own certificate with CN/SAN matching its FQDN. The cert/key filenames in the xrootd config may need to be parameterized.

## Automated Verification

`verify.sh` is a deployment verification script that runs on the target VM after `init.sh` + `podman compose up -d`. It checks:

- Sysctl tuning values are applied and persisted
- Firewall port 1094/tcp is open
- NFS mount at `/service/shire` is present
- Storage interface MTU (enp6s0 at 9000)
- Podman is installed and container is running
- Container uses host networking and has a restart policy
- xrootd is listening on port 1094
- No fatal errors in container logs
- `xrdfs query config version` returns a response
- Secret files (certs, keytab, macaroon-secret) are mounted in the container
- Logs are writing to the host log directory

Run it as root on the target VM: `bash verify.sh`. Exits 0 only if all checks pass.

## Additional Manual Testing

These checks go beyond what `verify.sh` covers and should be done once the automated checks pass:

- [ ] `init.sh` runs a second time with no errors (idempotent)
- [ ] GSI auth with a valid VOMS proxy works
- [ ] HTTPS (port 1094) responds to curl
- [ ] File read through the proxy returns data from shire
- [ ] Macaroon generation and validation works
- [ ] Third-party copy works
- [ ] Checksum (adler32) works
- [ ] Throughput test shows >> 1 Gbps

### Testing without production credentials

We do not have LSST VOMS/GSI client credentials available for testing, so end-to-end transfer validation is not possible during deployment. Two techniques can partially validate the config:

1. **Swap in dev certs/creds:** Use the self-signed CA and dev certificates from the repo's existing dev setup to test that the xrootd config loads, TLS negotiates, and the auth flow works mechanically — even though these won't be trusted by real clients.
2. **Temporarily disable auth:** Comment out the `sec.protocol gsi` / `sec.protbind` lines to verify that the proxy, HTTP, TPC, and checksum plumbing work against the shire backend without auth getting in the way.

With either approach you can use the xrootd client (`xrdfs`, `xrdcp`) to verify that data actually flows through the proxy to shire and back — listing directories, reading files, testing checksums, etc. This validates the proxy plumbing, SSS backend auth, TPC scripts, and HTTP handlers even without production credentials.

Full validation of the production cert chain and real VOMS authorization requires a credential-holder (someone with valid LSST VOMS credentials) to attempt a transfer after deployment.

## Running with /goal

To run this task autonomously in Claude Code:

```
/goal Read CONTAINERIZATION-BRIEF.md and implement all phases in order, testing each on rohan1 before moving on. NEVER modify anything on rohan — inspect only. When all phases are complete, copy verify.sh to rohan1 and run it as root. The goal is met when verify.sh exits 0 with all checks passing. Stop after 100 turns if not complete.
```

Pair with auto mode (Shift+Tab) so Claude doesn't pause for tool approval on every turn.
