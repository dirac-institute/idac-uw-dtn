# InCommon IGTF host certificate: CSR generation

`make-csr.sh` generates a **new private key and CSR** for the fleet-wide xrootd
host certificate. It uses OSG's `osg-cert-request` from the
`opensciencegrid/pki-tools` container, following
<https://osg-htc.org/docs/security/host-certs/incommon/> with podman in place of
docker.

The script only creates two new dated files. It does not modify the live
`hostcert.pem`/`hostkey.pem` or the running containers.

## What gets requested

These values are hard-coded at the top of `make-csr.sh`. They were taken from the
currently deployed `/service/shire/xrootd/certs/hostcert.pem`:

| Field | Value |
|---|---|
| Subject | `C=US, ST=Washington, L=Seattle, O=University of Washington, CN=rohan.astro.washington.edu` |
| SANs | `rohan`, `rohan1` … `rohan5` `.astro.washington.edu` (CN included) |
| Key | RSA 4096 |

The issued cert will also carry `DC=org, DC=incommon` at the front of the
subject. The CA adds those, so they are not part of the CSR.

## Generate the CSR

On any initialized DTN VM, as root:

```bash
cd /root/idac-uw-dtn/incommon-csr
./make-csr.sh
```

This writes:

```
/service/shire/xrootd/certs/hostkey-YYYY-MM-DD.pem   0600 astro-dtn   private key
/service/shire/xrootd/certs/hostcsr-YYYY-MM-DD.pem   0644 astro-dtn   CSR
```

The script also prints the CSR subject, the SANs, the key size, and whether the
SAN list matches the deployed `hostcert.pem`.

Notes:

- **Image.** The script pulls the highest numbered `NN-release` tag of
  `hub.osg-htc.org/opensciencegrid/pki-tools`. The bare `release` tag is stale
  (built in 2022) and there is no `latest`. To pin a tag, run
  `PKI_TOOLS_TAG=25-release ./make-csr.sh`.
- **root_squash.** The container runs as the service uid (`astro-dtn`,
  1725455:2121725455). It writes into a private staging directory on the share,
  so the key never touches local disk, and every file is owned by `astro-dtn`.
- **No overwriting.** If today's files already exist, the script refuses to run.
  Move them aside first.
- **Testing.** `--dest DIR` writes to a different directory. That directory must
  be writable by uid 1725455, and every parent directory must be traversable by
  that uid.

## Submit the request

The CSR is world-readable, so root on your workstation can fetch it even though
root on the VM is squashed:

```bash
scp root@rohanN.astro.washington.edu:/service/shire/xrootd/certs/hostcsr-YYYY-MM-DD.pem .
```

Attach it to the UW-IT ticket. Request a **1-year "IGTF Server Certificate"**
with server software **"OTHER"**, as described on the OSG page.

## Install the issued certificate

Do this when the certificate comes back. Run every command as the service uid,
because root cannot write to the share. `DATE` is the date in the CSR filename.

```bash
cd /service/shire/xrootd/certs
DATE=YYYY-MM-DD

# Copy in the cert-only PEM (not the chain or fullchain bundle) as the dated cert.
sudo -u astro-dtn install -m 0644 /path/to/cert-only.pem hostcert-$DATE.pem

# Check it matches the key; both lines must be identical.
sudo -u astro-dtn openssl x509 -in hostcert-$DATE.pem -noout -pubkey | sha256sum
sudo -u astro-dtn openssl pkey -in hostkey-$DATE.pem -pubout       | sha256sum

# Check the issuer, dates, and SANs.
sudo -u astro-dtn openssl x509 -in hostcert-$DATE.pem -noout -issuer -dates -ext subjectAltName
```

Confirm the issuer chains to a CA that is in the IGTF bundle and is not revoked.
The Nov 2026 cert was issued by `InCommon RSA IGTF Server CA 4` through the emSign
chain, and that intermediate is on a CRL.

After that, swapping `hostcert.pem`/`hostkey.pem` and running
`podman restart xrootd-proxy` on each VM is a separate step. See `../SECRETS.md`.
