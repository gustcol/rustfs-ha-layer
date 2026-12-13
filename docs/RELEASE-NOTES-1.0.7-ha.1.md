# rustfs-ha 1.0.7-ha.1 (pre-release)

First release of the layer on top of upstream RustFS 1.0.7. It runs the official image, pulled and
pinned by digest, without changes. There is no RustFS source code in this repository and no server
patch in this release.

This is a pre-release. Everything was tested on single hosts or on two servers on one LAN. Read the
status table in [README.md](../README.md) and the known issues below before you rely on any part.
The full list of changes is in [CHANGELOG.md](../CHANGELOG.md).

## What you get

- A four-node distributed cluster behind HAProxy 3.2 whose failure behavior was measured: a dead
  node leaves rotation in about 6 seconds, and restarted nodes come back only after a good check.
- Encrypted stacks: TLS on every hop with the hybrid group `X25519MLKEM768` where both ends offer
  it, and SSE-S3 and SSE-C with keys wrapped by OpenBao Transit. Key service profiles for a single or
  three-node OpenBao, AWS KMS, Azure Key Vault, Google Cloud KMS, an existing OpenBao or Vault, and
  HSM sealing through PKCS#11.
- IAM records encrypted at rest with a master key file, in every stack and in the Helm chart, with
  rotation through extra lines in the key file.
- A container hardening profile (non-root, read-only root filesystem, no capabilities, secrets as
  files) with audit and negative tests.
- Monitoring through an OpenTelemetry Collector, alert rules checked in live drills, and a Grafana
  dashboard.
- Backup and restore with rclone, hash manifests and a verified drill.
- Asynchronous two-site replication with failover and failback runbooks.
- A filesystem preflight and a gate that starts a stack only when the data mounts pass.
- A consumer profile for one application with one bucket, with an acceptance script. It includes a
  power-loss test (25 hard stops of a VM: 12,583 acknowledged objects, none lost; the negative control
  with durability off lost 979), an upgrade and rollback test from 1.0.6, a leak audit of logs and
  metrics, and a map of the 44 upstream advisories with a recheck script.
- HA mitigations for 1.0.7 defects: a write canary with write-aware routing, a seamless HAProxy
  reload, a reserve file per drive, and client guidance for the KMS circuit breaker.
- A Helm chart derived from upstream's 1.0.7 chart, installed and tested on a four-node kind cluster,
  with a CI job that repeats the install on every push.
- A single-node performance comparison with MinIO (`bench/results/BENCHMARK-MINIO.md`).

## Security changes in this release

- Spoofed forwarding headers can no longer change the client address the nodes see: the trusted
  proxy is pinned and HAProxy drops client-sent `X-Forwarded-For` and `Forwarded`.
- Presigned URL signatures no longer reach the proxy logs.
- TLS offers only AEAD cipher suites.
- The consumer service key cannot call STS AssumeRole (explicit Deny of `sts:*`), which closes the path
  to temporary credentials signed with the root secret (upstream GHSA-m77q, not fixed upstream).
- The consumer profile logs no object keys or access keys at its default level, and HAProxy logs no
  request paths.
- Monitoring networks are internal, and the exporters, the OTLP receiver and Prometheus listen only on
  their monitoring addresses.
- Root credentials, the IAM master key and KMS tokens are passed as files and do not appear in
  `docker inspect`.

## Encryption cost (partial)

Measured on two hosts, one node, GET served from cache, against the same stack without encryption:
small (4 KiB) GETs with SSE-S3 run at about a tenth of the plain rate because OpenBao Transit tops out
near 5,000 operations per second; with SSE-C they run at about three quarters. Large (16 MiB) GETs run
at 0.48 to 0.70 of the plain rate. PUT cost stays within storage noise. TLS, combined and durability
results are still being measured.

## Known issues

- `/health/ready` answers 200 while the cluster cannot take writes; the write canary softens this.
- A full drive refuses DELETE as well as PUT; the reserve file and runbook soften this.
- Encrypted requests fail for about 31 seconds after a KMS problem because of a fixed circuit breaker.
- Read-only replicas do not start on 1.0.7, so the replica stacks use a 1.0.4 image.
- The HAProxy cache stores nothing on 1.0.7.
- Images have HIGH findings from the 2026-12-12 scans.
- Node heap grew by about 30% over 85 minutes of steady load without leveling off; part of it is
  released when load stops. Leave memory headroom and watch node RSS.
- A wrong but well-formed IAM key leaves the encrypted, mitigated and consumer clusters unhealthy until
  the right key is back. Check `/health/ready` and a user login after any key change.
- No cloud key service result is from a real account, Helm values were not installed on a cluster,
  and the YubiHSM 2 device results are from OpenBao 2.6.6.

A separate series of fixes to the RustFS server addresses several of these defects. It is not part
of this release.

## Upgrading from the alpha snapshot

There is no in-place upgrade. The alpha snapshot carried a modified RustFS source tree; this release
runs the official image. Set up a new stack from the compose files or the Helm chart, generate the
secrets (including the IAM master key) with the provided scripts, and copy the data with the backup
and restore scripts or the migration drill of the consumer profile.
