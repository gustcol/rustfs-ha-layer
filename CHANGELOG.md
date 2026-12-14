# Changelog

All notable changes to this project are written here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versions are the upstream RustFS version
the layer sits on, plus `-ha.N` for the layer's own releases.

## [1.0.7-ha.2] - 2026-12-14

Same upstream image and digest as 1.0.7-ha.1. Validated with the local CI gate (every lint job and all
integration suites, including the kind job) on a Linux host, since hosted CI was not available.

### Added
- Consumer profile: three more access checks in the acceptance script. A request signed more than 15 minutes
  off is refused, SSE-S3 and SSE-KMS requests are refused with no KMS configured (nothing is stored), and the
  service key can list and abort its own multipart uploads.
- Consumer profile: an optional patched image (`deploy/consumer/patched`, `scripts/consumer/build-patched.sh`)
  that upgrades the Alpine packages of the official image and keeps the RustFS binary byte for byte. Its scan
  went from 7 (Trivy) and 13 (Grype) HIGH findings with a fix to 0. The official digest stays the default.
- Consumer profile: the cluster compose runs the same one-shot `prep` service as the single-node one, so the
  four node volumes belong to `CONSUMER_UID` too. Acceptance on the cluster under uid 10002, with kill cycles:
  51 passed, 0 failed, 1 skipped.

### Changed
- Consumer profile: `INIT_EXTRA_MULTIPART_ACTIONS` now defaults to true. The service key could already start a
  multipart upload with `s3:PutObject`, but could not list or abort it, so an abandoned upload needed the root key
  to clean up. Set it to false for the old policy.

### Fixed
- CI tooling: with `CI_NET_PREFIX` set, the distributed compose file got a second `ipam` block and was rejected;
  the subnet and the HAProxy address are now set through `RUSTFS_NET_SUBNET` and `RUSTFS_PROXY_IP`.
- CI tooling: in the preflight gate stack, HAProxy now gets the `CI_APPARMOR_PROFILE` too. On hosts whose stock
  profile blocks unix sockets it could not create its master-worker socketpair and exited at start.
- `scripts/pq/net-check.sh` accepts the loopback-only Grafana UI of the monitoring-grafana override, and
  `docs/ENCRYPTION.md` says that HAProxy rejects the monitoring network right after accepting the connection.

### Removed
- The `layer-1.0.7` branch. Releases are tagged from `main`.

## [1.0.7-ha.1] - 2026-12-13

First release of the layer on top of upstream RustFS 1.0.7 (tag `1.0.7`, commit `03c8a1733`).
It runs the official image, pinned by digest and unmodified. This is a pre-release; the status table
in [README.md](README.md) says what was tested and what was not.

### Added

- Consumer profile: a power-loss durability test (`scripts/consumer/powerloss`). It hard-stops a virtual machine
  during writes and checks every acknowledged object by SHA-256, with a negative control. Strict mode: 25 cycles,
  12,583 acknowledged objects, none missing or corrupt. Durability mode `none`: 979 missing and 2,982 corrupt.
- Consumer profile: an upgrade and rollback test with data in place (`scripts/consumer/upgrade-test.sh`), run from
  1.0.6 to 1.0.7 and back with 2,385 objects intact.
- Consumer profile: a map of the 44 upstream advisories to 1.0.7 with a recheck script (`docs/ADVISORIES-1.0.7.md`,
  `scripts/consumer/advisories-check.sh`).
- Consumer profile: a leak audit (`scripts/consumer/leak-audit.sh`) that searches logs and metrics for object keys,
  credentials and signatures. Two alert rules count rejected requests without key labels.
- Consumer profile: `CONSUMER_UID` and `CONSUMER_GID`, a one-shot `prep` service that gives the data volume to that
  user (single node), and an acceptance check that no file in the data volume belongs to another user.

- A single-node performance comparison with MinIO, with its harness changes and raw summaries
  (`bench/results/BENCHMARK-MINIO.md`).

Topologies and HAProxy
- Compose stacks for a four-node distributed cluster behind HAProxy 3.2, and for one writer with
  read-only replicas, with an HAProxy response cache and with RustFS's object data cache as variants.
- HAProxy configs that route on `/health/ready`, retry only when no connection was opened, and
  refuse writes to replicas with a 405.
- A benchmark script that counts only 2xx responses and labels results as a single hot key per size.
- Helm chart `rustfs-ha`, derived from upstream's 1.0.7 chart, with a read-only standalone mode, an
  HPA, production values and the image pinned in the values.
- Scaling, replica consistency and Proxmox Backup Server guides, and notes on what changed when the
  layer moved to 1.0.7.
- A systemd unit with mount ordering and an example environment file.

Encryption
- Encrypted stacks with TLS on every hop and the hybrid key exchange group `X25519MLKEM768` where both
  ends offer it, with `hybrid` and `strict` edge modes and a client matrix for strict mode.
- Server-side encryption (SSE-S3 and SSE-C) with keys wrapped by OpenBao Transit, plus scripts for
  certificates, at-rest marker search, key rotation, node kill, replica read isolation and hop capture.
- A three-node OpenBao profile (raft, auto-unseal, TCP load balancer) with failover scenarios.
- OpenBao sealed by an HSM through PKCS#11, tested with SoftHSM2 in the built-in build and with the
  `kms-pkcs11` plugin on OpenBao 2.7.
- A YubiHSM 2 seal harness with the results of a run on a real device.
- External key service profiles: AWS KMS, Azure Key Vault and Google Cloud KMS sealing OpenBao, RustFS
  calling AWS KMS directly, and an existing OpenBao or Vault server, each with an emulator or local
  server battery, TLS group probes for the KMS hop and scripts for real accounts.
- Read-only IAM user for clients and a separate root credential for replicas.

Container hardening
- Compose overrides for the distributed and single-node layouts and for the encrypted stack: non-root,
  read-only root filesystem, no capabilities, `no-new-privileges`, resource limits, secrets as files,
  `init: true`.
- Scripts to run, audit and negative-test the hardened stacks, with documented exemptions that print
  their reason, and scripts for image scans, an SBOM, signature checks and lint.

Monitoring
- Alert rules for HAProxy-fronted RustFS with promtool unit tests, a Grafana dashboard, a
  PrometheusRule template and a demo stack through an OpenTelemetry Collector.
- Alert rules checked in live drills on a four-node cluster, with a measured Prometheus sizing section.
- A four-node monitoring stack with a blackbox probe, certificate expiry and KMS probe fixtures.

Backup and restore
- rclone-based backup and restore scripts with a delete guard, an archive area for replaced and
  deleted objects, a versioned repository by default, and restore of an object, a prefix, a bucket or
  a point in time.
- Hash manifests recorded at backup time, SHA-256 for multipart objects that rclone cannot hash, and
  a verification step that runs before anything is removed.
- A drill with an independent S3 client, and a guide with the measured results.

Two-site replication
- A profile for asynchronous bucket replication between two single-node sites, with a relay that lets
  a test cut the link, lag and recovery-point measurements, and failover and failback runbooks.
- Tests for standby stop, SSE, Object Lock and IAM sync, and an explanation of why a two-host
  stretched cluster loses writes and what to run instead.

Filesystem preflight
- A preflight that checks filesystem type, mount options, write cache, ownership, write and rename as
  the container user, fsync latency, free space and inodes, timestamp behavior, extended attributes and
  shared devices, with roles, output formats and a self-test.
- A gate that reads a compose file, runs the preflight on the data mounts of the server services and
  starts the stack only when nothing fails.
- Alert rules, a node_exporter textfile exporter configuration and rule tests for the same conditions.

Consumer profile
- Compose files for one application with one bucket, as one node or as four nodes behind HAProxy, with
  AppArmor, TLS (private CA, hot certificate reload), monitoring and subnet variants.
- An idempotent init through the admin API (bucket, policy, user, public-access check).
- An SDK battery, rclone checks, durability kill cycles, a disk-full test with recovery, an erasure
  bound measurement, node-loss, IAM propagation and MinIO migration drills, and an acceptance script
  that can be used as a release gate.

HA mitigations (see [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md) and [docs/KMS-FAILOVER-CLIENT-GUIDANCE.md](docs/KMS-FAILOVER-CLIENT-GUIDANCE.md))
- A write canary and write-aware HAProxy routing: a node that cannot write is taken out of the write
  backend, and writes get an immediate 503 with `Retry-After` when no node can take them.
- A seamless HAProxy reload that saves and loads server state.
- A reserve file per drive, alert rules for capacity and write failures, and a disk-full runbook.
- Client guidance and alerts for the KMS circuit breaker gap.
- A TLS overlay and a backend network for the mitigated stack.
- A measurement of what encryption costs (item 1, partial): see the README.

Tooling
- An import tool, publication checks, a lint gate that runs the same checks as CI (locally or on a
  server), git hooks and a commit message check, and CI integration jobs that each end in PASS or FAIL.
- A performance harness, without published results.

### Changed

- HAProxy moved from 3.0 to 3.2.28, pinned by digest. All base configs set `init-state fully-down`.
- Distributed nodes run as the image user (uid 10001) with `no-new-privileges` and a raised open-files
  limit. Container names come from the project name.
- Replica stacks default to the 1.0.4 image, and `RUSTFS_WRITER_IMAGE` sets the writer's image alone.
- Environment variables were renamed for 1.0.7: `RUSTFS_ENABLE_SCANNER` and `RUSTFS_ENABLE_HEAL` became
  `RUSTFS_SCANNER_ENABLED` and `RUSTFS_HEAL_ENABLED`, and the object cache variables became
  `RUSTFS_OBJECT_DATA_CACHE_*`.
- Heal alerts are split: `RustFSHealBacklog` now counts repair work only, and `RustFSHealResponsibilitiesHeld`
  is new. The 5xx ratio uses the S3 request counter and latency burn uses the GetObject histogram.
- Prometheus data moves to a named volume with a size limit. Only Grafana is published by default;
  Prometheus, the Collector exporter and the HAProxy exporter are published only through an
  explicit compose file.
- The encrypted stacks run OpenBao 2.7.3 with a hybrid-only listener and per-server curves on the node
  hop, and RustFS services wait for an unsealed KMS.
- Helm chart `rustfs-ha` deviation from upstream: backend certificate verification in the Traefik
  ServersTransport is on (upstream turns it off). `mtls.insecureSkipVerify` turns it off explicitly
  and NOTES.txt warns.
- Helm chart defaults that differ from upstream: no ingress, console off, no service account token,
  RuntimeDefault seccomp, resource requests, init image pinned by digest, optional NetworkPolicy.
  Ingress paths without `servicePort` go to the S3 API, and `ingress.tls.certManager.enabled`
  now renders a cert-manager Certificate.
- Helm `values-production.yaml` publishes the S3 API (not the console), needs a certificate issuer,
  and its spread constraint selects the chart's real pod labels.

### Fixed

- Consumer profile: the acceptance script always skipped its durability check (a pipe into `grep -q` under
  `pipefail`). The audit and migration scripts had the same pattern.

- Helm: `helm test` hung because the test pod carried the selector labels and could not be scheduled
  next to the required pod anti-affinity; it now also runs with the chart security context.
- Helm: `values-production.yaml` set a zero worker thread count, which RustFS 1.0.7 refuses at start.
- Helm: the NetworkPolicy now admits the `helm test` pod.

- One dead node stalled the whole cluster. With `timeout check 1s` every surviving node failed its
  health check while a peer was down (it answers in about 1 s), and clients saw a 20 to 40 s outage.
  `timeout check 3s` gives 0 to 2 errors and a gap of about 2 s.
- A restarted node was marked up as soon as DNS resolved, before its first successful check, so
  requests reached a node that still answered 503. Servers now start `fully-down`.
- The HAProxy cache stored presigned GETs and served them after the presign expired, after the object
  changed and after the key was rotated. Requests with an Authorization header, a cookie, a security
  token header or any query string now skip the cache, and only responses marked public are stored.
- HAProxy logged the full request line, which put `X-Amz-Signature` and `X-Amz-Credential` of
  presigned URLs in the logs. The path is logged without the query string, in every proxy config including the encrypted stacks.
- Replicas shared the writer's root credential. They now have their own, and clients get a read-only
  IAM user.
- Secret directories were opened to a group before every path was checked. Permissions now fail
  closed and stay 0700 and 0600 when ownership cannot be verified.
- Nodes crash-looped when the KMS was sealed. They now wait for an unsealed KMS, and the stack has
  commands to unseal and restart them; the bootstrap revalidates stored AppRole secret ids and clears
  a lockout.
- Network ranges and project names collided between stacks on one host. The encrypted stacks and the
  consumer profile can pin a subnet.
- Backup hash verification could report success without checking every key. It now fails closed and
  exits with a distinct code when verification could not run, and no deletion follows.
- A same-size corruption of a multipart object in the backup copy passed `rclone check`. The
  manifest now holds SHA-256 for those objects.
- The two-site lag calculation failed when no write was acknowledged or no object was seen on the
  destination. It now checks for that.
- The preflight probe could be redirected by another user when run as root. It now probes as the
  directory owner and verifies the probe directory before writing and cleaning up. It also fixed the
  AppArmor probe directory, peer MTU checks on names that do not resolve, and metric names.
- The OTLP receiver in the consumer profile had no authentication and sat on the application network.
  It now listens only on an internal network.
- The consumer init could treat an odd public bucket policy as private. Any policy it cannot show to be
  private is now treated as public, and an anonymous PutObject is probed as well.
- The consumer profile accepted default root credentials and kept credential files readable in a
  shared scratch directory. It now refuses default credentials and keeps files in a private directory
  that is removed on exit.
- The YubiHSM PKCS#11 module crashed OpenBao on musl because its initialization needs more thread
  stack than musl gives. A small preload shim raises the default.
- RustFS as PID 1 left zombie processes that used up `pids_limit`. The nodes run with `init: true`.
- Docker's default open-files limit of 1024 made RustFS run without its descriptor cache. The stacks
  set 65536.
- Compose secrets with the host's owner and mode were unreadable for uid 10001. The hardening profile
  keeps secret files in a private directory with readable modes.
- Grafana's admin password was read through the `__FILE` suffix. It now uses `$__file` with a secret file.
- Several alert rules fired wrongly or not at all in live drills (server down after a container
  stopped, quorum loss, flapping after an HAProxy start). They were corrected.
- IAM records were stored in plain form. They are now encrypted at rest with a master key file, with
  rotation, in all stacks and in the Helm chart.
- Forwarded-address headers from clients could be trusted. The trusted proxy is pinned and spoofed
  forwarding headers are dropped.
- TLS is limited to AEAD cipher suites.
- Monitoring networks are internal, and the exporters and Prometheus are bound to their monitoring
  addresses instead of all interfaces.
- The Grafana secret file is mode 0640.
- `stack.sh` remembers its switches between commands.
- The write canary was hardened (see [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md)).
- The external-KMS and HSM harnesses run on OpenBao 2.7.3 with the seal plugins.
- An IAM key file that held only whitespace passed the length check, so the server started without a
  key and stored new users in plain form. Every stack now uses one wrapper that trims the key and
  refuses fewer than 32 characters, and two-site mounts that wrapper read-only from the host.
- The preflight gate refused the base stacks because its secret check ignored `group_add`. A 0640
  file whose group the container gets is now accepted; world-readable files still fail.
- The rclone checks of the consumer profile never trusted the private CA (rclone has no per-remote CA
  option for S3), so they failed against TLS endpoints and appeared to hang. They pass the CA through
  `RCLONE_CA_CERT` together with the system roots.
- With the encrypted stack's monitoring on, HAProxy's S3 front and stats page answered on the
  monitoring network. They now refuse connections from it, and the HAProxy exporter can be bound to an
  extra address for a separate monitoring stack (`ENC_HAP_EXPORTER_ADDR`).

### Security

- Consumer profile: the service key policy denies `sts:*`. Without that Deny the key could call AssumeRole and get
  temporary credentials signed with the root secret (upstream GHSA-m77q-r63m-pj89, not fixed upstream). A new
  acceptance check proves AssumeRole is refused.
- Consumer profile: the default log level is `warn,rustfs::storage::access=error`, because RustFS logs the object key
  and the access key of denied requests at warn level. The HAProxy log format no longer records request paths.

- Images are pinned by digest, with scan, SBOM and signature-check scripts. The scans of 2026-12-12
  found HIGH findings in Alpine packages (see Known issues).
- Compose files refuse to start without credentials, and the Helm chart fails on an empty or default
  secret unless `allowInsecureDefaults=true`.
- Secrets are read from files, not from environment variables or `docker inspect`, in the hardened,
  encrypted and consumer stacks.
- The stats and metrics ports are not published by default and the stats login is hashed in the
  encrypted stack.
- Published ports bind to 127.0.0.1.
- Authentication in the encrypted stacks is classical (ECDSA P-256 certificates, SigV4, OpenBao
  bearer secrets). The hybrid key exchange protects the listed TLS hops only when both ends offer it.

### Compared with the alpha snapshot

The project began as a copy of an alpha-era RustFS source tree with an HA study on top. This release
replaces that with a layer over the official 1.0.7 image.

- No RustFS source tree, no fork and no server patches. The official image is pinned by digest.
- The snapshot's write path did not fsync, its server-side encryption was not a sound implementation,
  and by version range 30 of 44 published upstream advisories include it. None of that applies to a
  1.0.7 image.
- Carried over with small changes: the distributed topology and its HAProxy setup, health checking on
  `/health/ready`, and retrying only on connection failures.
- Replaced: the old benchmark numbers (one hot object per size on the snapshot) by a new harness, and
  read-only replicas as the way to scale reads (1.0.7 replicas do not start, and upstream does not
  support several processes on one data directory).
- Dropped because upstream has it or removed it: the replica file cache, the metrics label patch, the
  dependency pins and the build fixes.
- New: everything under Added above except the base stacks and the Helm chart.

See [docs/HISTORY.md](docs/HISTORY.md) and [docs/PORTING-1.0.7.md](docs/PORTING-1.0.7.md).

### Known issues

- The power-loss test stops a virtual machine whose disk is on a host pool with `sync=standard`. A power cut of the
  physical host was not tested, and on such a cut durability depends on the drives honoring flushes.
- The upstream RustFS 1.0.7 image has HIGH scan findings that already have fixes (Alpine OpenSSL and BusyBox). Only an
  image rebuild removes them.

- A series of server-side fixes for RustFS is prepared separately and is not included in this release.
  The layer works around some of the defects (see [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md)) and cannot fix the rest.
- `/health/ready` answers 200 while the cluster cannot take writes. The write canary softens this.
- A full drive refuses DELETE as well as PUT. The reserve file and runbook soften this.
- Encrypted requests fail for about 31 seconds after a KMS problem because of a fixed circuit breaker.
  Only client guidance and alerts are provided.
- Read-only replicas do not start on 1.0.7. The replica stacks use a 1.0.4 image.
- The HAProxy cache stores nothing on 1.0.7 (`Vary: Origin`, no `Cache-Control`).
- Images have HIGH findings from the 2026-12-12 scans, with fixes available for the RustFS image and
  none yet for nine BusyBox findings in the HAProxy 3.2.28 image.
- No cloud result for the external key services is from a real account, and the YubiHSM 2 and the
  consumer profile were each run on one host.
- Encrypted path performance is only partly measured (see the README). Performance results are single-node,
  from a shared host, and the MinIO comparison used a third-party MinIO rebuild.
- The Helm chart was installed and tested on a kind cluster only. The cert-manager Certificate and
  Ingress path and the PrometheusRule were not installed, and the chart default of four drives per pod
  fails when the drives share one disk (use `drivesPerNode: 1` there).
- Node heap grew by about 30% over 85 minutes of steady load and had not leveled off. Part of it is
  released when the load stops, and kernel slab for object files grows as well. Leave memory headroom
  and watch node RSS in production; a longer soak is planned.
- The YubiHSM 2 device results were measured on OpenBao 2.6.6. The harness now targets 2.7.3 and its
  plugin path was checked without the device.
- A wrong but well-formed IAM key behaves differently per stack. The encrypted, mitigated and consumer
  clusters stay unhealthy and refuse even the root credential until the right key is restored; the
  base distributed stack started in tests with the users missing. Check `/health/ready` and a user
  login after any key change.
- Authentication is classical everywhere, so the hybrid key exchange is not post-quantum
  authentication.
