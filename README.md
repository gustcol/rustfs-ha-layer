# rustfs-ha

[![CI](https://github.com/gustcol/rustfs-ha-layer/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gustcol/rustfs-ha-layer/actions/workflows/ci.yml)
[![Release](https://img.shields.io/badge/release-v1.0.7--ha.2%20pre--release-orange)](CHANGELOG.md)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

An HA, encryption and operations layer around the unmodified official
[RustFS](https://github.com/rustfs/rustfs) 1.0.7 image, which is pulled and pinned by digest. It is
not a fork and there is no RustFS source code here. The layer is compose stacks, HAProxy configs,
OpenBao and KMS profiles for server-side encryption, a container hardening profile, monitoring rules,
backup and restore scripts, a two-site replication profile, a filesystem preflight, a single-application
profile, and the tests and write-ups behind each of them.

> This is an independent project. It is not affiliated with, endorsed by or supported by the RustFS
> project or RustFS, Inc. RustFS 1.0.7 is the upstream project's software, and problems with it belong
> upstream (see [SECURITY.md](SECURITY.md)).

Release: `1.0.7-ha.2`, a pre-release. See [CHANGELOG.md](CHANGELOG.md) for what is in it.
What comes next, and where reviews and suggestions help most: [ROADMAP.md](ROADMAP.md).
Questions, corrections and ideas: [issue #4](https://github.com/gustcol/rustfs-ha-layer/issues/4).

Project site: <https://www.rustfs-ha.com>. A sister project, [sealcmd](https://www.sealcmd.com), is an S3
command line client that is still in development and not released. No claim is made here about how it works
with this layer.

## Who it is for

- Operators who want to run RustFS 1.0.7 behind HAProxy with failure behavior that has been measured.
- Teams that need server-side encryption with a key server, and want to know exactly what that does
  and does not protect.
- A team moving one application from MinIO to RustFS that needs a small, checked setup
  ([consumer profile](docs/CONSUMER-PROFILE.md)).
- Anyone who wants to read what was tested, on what, and what was not.

It is not a tested recipe for a production deployment. Everything was run on single hosts or on two
servers on one LAN, usually busy ones. Read [What was tested](#what-was-tested) and
[Known issues](#known-issues) before you rely on any part.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.svg">
  <img src="docs/images/overview-light.svg" alt="An S3 client talks to HAProxy, which balances over four RustFS nodes in one erasure set. Four optional parts hang off the cluster: OpenBao Transit for data keys, monitoring through a Collector, Prometheus and Grafana, a backup target filled by rclone, and a second site fed by asynchronous replication.">
</picture>

## RustFS 1.0.7 compared with MinIO

One server, one drive, plain HTTP over loopback, default settings on both sides, 123 cells per server,
each the median of three repetitions. MinIO is a community rebuild of `RELEASE.2025-10-15T17-29-55Z`,
because official community images are no longer published.

In short: RustFS is clearly faster at small reads and at listing, and uses much less memory. MinIO is
faster at large reads and at writes. RustFS also makes more sync calls per object, a likely but unmeasured
part of the write gap; that durable default is the one the [power-loss test](docs/CONSUMER-ACCEPTANCE.md)
exercised, with no acknowledged object lost.

| Workload | RustFS | MinIO | Who is ahead |
|---|---|---|---|
| GET 4 KiB, 1 client | 3,423 ops/s | 2,200 ops/s | RustFS, 1.6x |
| GET 4 KiB, 16 clients (single URL) | 70,681 ops/s | 39,138 ops/s | RustFS, 1.8x |
| GET 64 KiB, 16 clients | 40,920 ops/s | 27,953 ops/s | RustFS, 1.5x |
| GET 4 KiB, 64 clients, p99 latency | 1.9 ms | 4.2 ms | RustFS |
| LIST over 5,000 objects, 16 clients | 652 ops/s | 191 ops/s | RustFS, 3.4x |
| LIST over 5,000 objects, 64 clients | 4,043 ops/s | 792 ops/s | RustFS, 5.1x |
| GET 1 MiB, 16 clients | 3,221 ops/s | 5,080 ops/s | MinIO, 1.6x |
| GET 16 MiB, 16 clients | 195 ops/s | 443 ops/s | MinIO, 2.3x (noisy) |
| Range GET 64 KiB from 1 GiB, 16 clients | 4,290 ops/s | 5,478 ops/s | MinIO, 1.3x |
| PUT, small and mid-size objects | | | MinIO, 1.2x to 4x (noisy, see below) |
| Server CPU per GiB, small GETs | about 50 core-s | about 100 core-s | RustFS uses half |
| Server peak memory, typical cell | 0.4 to 0.6 GiB | 2.5 to 3 GiB | RustFS uses about a fifth |

What fits which workload:

- Many small objects that are read often (thumbnails, documents, API payloads), or heavy listing: RustFS.
- Large media files and bulk downloads: MinIO is faster on one node. Over a real network the link is likely
  to be the limit before either server.
- Write-heavy workloads: measure on your own hardware first. Every PUT cell was noisy on both servers.

Before quoting a number:

- The MinIO run happened while the shared host was busier (11 of its 123 cells crossed the heavy-load
  threshold, none of the RustFS cells did). This favors RustFS, most of all in the write rows.
- Reads came from a warm cache, on one drive, with no erasure coding, TLS or encryption. Distributed mode
  was not measured.
- RustFS issued about 2.4 to 4 `fsync` plus 1.2 to 2.5 `fdatasync` calls per PUT, MinIO one `fdatasync`.
  Both are durable by default; the cost of RustFS's extra syncs was not measured on its own.

Full tables, latency percentiles, flags and the commands to reproduce:
[bench/results/BENCHMARK-MINIO.md](bench/results/BENCHMARK-MINIO.md).

## Highlights

Each item says what the layer does and what was measured. The numbers are single samples from busy
servers on one LAN (see [What was tested](#what-was-tested) for the conditions), not guarantees.

- **A dead node leaves rotation in about 6 seconds.** With one of four nodes killed, 0 to 2 requests
  failed (in-flight PUTs) and the longest gap was about 2 seconds.
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- **TLS on every hop with a post-quantum hybrid.** The group `X25519MLKEM768` was seen by packet capture
  between HAProxy and the nodes, between nodes, and between a node and the key server. Authentication
  stays classical. [docs/ENCRYPTION.md](docs/ENCRYPTION.md)
- **Server-side encryption with the key root of your choice.** SSE-S3 and SSE-C with keys wrapped by
  OpenBao Transit, sealed by an HSM (SoftHSM2, YubiHSM 2) or by AWS KMS, Azure Key Vault or Google Cloud KMS.
  IAM records are encrypted at rest too. [docs/EXTERNAL-KMS.md](docs/EXTERNAL-KMS.md),
  [docs/HSM-YUBIHSM.md](docs/HSM-YUBIHSM.md)
- **Writes fail fast instead of hanging.** RustFS answers 200 on `/health/ready` even when it cannot
  write. A canary checks each node with a real PUT and DELETE, and when no node can write HAProxy
  answers in about 1 ms with 503 and `Retry-After`. [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md)
- **Reloads and full drives that do not take the cluster down.** 20 HAProxy reloads under load gave 0
  requests answered 503, against 35 to 39 percent failed with a plain reload. A reserve file per
  drive keeps DELETE working when a drive fills. [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md)
- **Containers that run non-root, read-only and without capabilities.** Audit and negative-test
  scripts check it, and the cost was not measurable. [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md)
- **Alert rules that were fired on purpose.** Rules are unit tested with promtool and most were
  triggered in live drills on a four-node cluster, with a Grafana dashboard behind them.
  [docs/MONITORING.md](docs/MONITORING.md)
- **Backup you can restore.** rclone with a delete guard and hash manifests: 20,004 objects, 5.35 GB,
  and a full restore into an empty server in 86 seconds, verified by an independent client.
  [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md)
- **Two-site replication with runbooks.** Asynchronous bucket replication with a median lag of 25 ms for
  small objects. In the primary-kill run 3 of 586 acknowledged writes were not yet on the second site,
  and promotion took about 4 seconds. [docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md)
- **A preflight that refuses a bad disk layout.** Filesystem type, mount options, fsync latency,
  ownership, free space and more are checked before the first start, and the gate starts a stack only
  when nothing fails. [docs/PREFLIGHT.md](docs/PREFLIGHT.md)
- **One application, one small setup.** The consumer profile has single-node and four-node compose files
  and a release-gate acceptance script (45 PASS, 0 FAIL, 2 SKIP on the four-node variant).
  [docs/CONSUMER-PROFILE.md](docs/CONSUMER-PROFILE.md)
- **Kubernetes through a Helm chart.** `rustfs-ha` is derived from upstream's 1.0.7 chart: a
  four-pod StatefulSet, the IAM master key from a Secret, a PodDisruptionBudget, an optional
  NetworkPolicy, an HPA for standalone mode, a PrometheusRule with the same alerts, hardened pod
  defaults and a refusal to render with default credentials. Installed and tested on a four-node kind
  cluster (failover, upgrade under load, NetworkPolicy, pod security), and a CI job repeats the install on
  every push. [helm/README.md](helm/README.md)
- **CI that starts real stacks.** Ten integration jobs each bring up a real stack (distributed, hardened,
  encrypted, backup, preflight, consumer, two-site, external KMS, HSM, KMS failover) and end in PASS or
  FAIL. [CHANGELOG.md](CHANGELOG.md)

## What is in it

**Topologies and HAProxy.** A four-node distributed cluster behind HAProxy 3.2 is the default and the
best tested. Health checks use `/health/ready`, HAProxy retries only when no connection was opened, and
a dead node is out of rotation in about 6 seconds. Read-only replicas, an HAProxy response cache and an
object data cache exist as experimental variants. A Helm chart derived from upstream's is included.
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [docs/PORTING-1.0.7.md](docs/PORTING-1.0.7.md),
[docs/REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md), [docs/SCALING.md](docs/SCALING.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/topologies-dark.svg">
  <img src="docs/images/topologies-light.svg" alt="Three topologies side by side. A, the distributed cluster: HAProxy in front of four erasure-coded nodes, tested. B, read-only replicas: HAProxy answering GET and HEAD only in front of replicas that read one writer's volume, tested with caveats and only with a 1.0.4 replica image. C, the HAProxy cache: B plus a 256 MB cache that skips any request with credentials or a query string and stores only responses marked public, experimental, and on 1.0.7 it stores nothing.">
</picture>

**Encryption.** TLS with the hybrid key exchange group `X25519MLKEM768` on the hops where both ends
offer it, and server-side encryption (SSE-S3 and SSE-C) with keys wrapped by OpenBao Transit. Key
service options: a single OpenBao, a three-node OpenBao, AWS KMS, Azure Key Vault, Google Cloud KMS
(each either sealing OpenBao or, for AWS, called by RustFS directly), or an OpenBao or Vault server you
already run. OpenBao can be sealed by an HSM through PKCS#11, tested with SoftHSM2 and a YubiHSM 2.
Authentication stays classical. [docs/ENCRYPTION.md](docs/ENCRYPTION.md),
[docs/EXTERNAL-KMS.md](docs/EXTERNAL-KMS.md), [docs/HSM-YUBIHSM.md](docs/HSM-YUBIHSM.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/encryption-dark.svg">
  <img src="docs/images/encryption-light.svg" alt="A client connects to HAProxy, HAProxy to a RustFS node, nodes to each other, and a node to OpenBao Transit. Each hop is TLS 1.3 with the hybrid group X25519MLKEM768 when both ends offer it. RustFS generates a data key per object and OpenBao Transit wraps it; objects are AES-256-GCM ciphertext on disk. An HSM can optionally seal OpenBao.">
</picture>

**Container hardening.** An override that runs the stacks as non-root with a read-only root
filesystem, all capabilities dropped, `no-new-privileges`, resource limits, secrets as files and
images pinned by digest, plus audit, negative-test, image scan, SBOM and signature scripts.
[docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/hardening-dark.svg">
  <img src="docs/images/hardening-light.svg" alt="A preflight gate runs before docker compose up and stops the start if the data directory fails its checks. The hardened stack then wraps each container in layers: seccomp and AppArmor, an internal network with only HAProxy published on loopback, and per container a non-root user, read-only root filesystem, dropped capabilities, resource limits and secrets as files.">
</picture>

**Monitoring and alerts.** RustFS 1.0.7 has no Prometheus endpoint, so metrics go through an
OpenTelemetry Collector. Alert rules (unit tested with promtool and checked against live drills on a
four-node cluster), a Grafana dashboard and a PrometheusRule template.
[docs/MONITORING.md](docs/MONITORING.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/monitoring-dark.svg">
  <img src="docs/images/monitoring-light.svg" alt="RustFS nodes push OTLP to an OpenTelemetry Collector. Prometheus scrapes the Collector and the HAProxy exporter, evaluates recording and alert rules, and Grafana reads the same recording rules.">
</picture>

**Backup and restore.** rclone-based scripts with a delete guard, an archive area for replaced and
deleted objects, a hash manifest checked before anything is removed, and restore of one object, a
prefix, a bucket or a point in time. [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/backup-dark.svg">
  <img src="docs/images/backup-light.svg" alt="One backup run has five phases: guard against mass deletes, copy with rclone, verify against hash manifests, delete only after verification, record manifests. The copy goes to a second RustFS or a directory. Restore copies from the backup, never deletes at the destination and verifies against the manifest.">
</picture>

**Two-site replication.** Asynchronous bucket replication between two single-node sites, with lag and
recovery measurements and failover and failback runbooks.
[docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/twosite-dark.svg">
  <img src="docs/images/twosite-light.svg" alt="Three bands. Normal operation: clients use site A, which replicates asynchronously through a relay to site B. Failover when site A is lost: create the application user on site B and point clients there. Failback: start site A, let its backlog drain, add a reverse rule from site B and resync, then move clients back.">
</picture>

**Filesystem preflight.** Checks of the storage and host before the first start (filesystem type,
mount options, fsync latency, ownership, free space, shared devices and more), a gate that starts a
compose stack only when nothing fails, and alert rules that keep watching the same conditions.
[docs/PREFLIGHT.md](docs/PREFLIGHT.md).

**Consumer profile.** Drop-in single-node and four-node compose files for one application with one
bucket, an idempotent init, TLS variants, monitoring, and an acceptance script.
[docs/CONSUMER-PROFILE.md](docs/CONSUMER-PROFILE.md),
[docs/CONSUMER-ACCEPTANCE.md](docs/CONSUMER-ACCEPTANCE.md).

**HA mitigations.** For defects of RustFS 1.0.7 that the layer can soften without touching RustFS: a
write canary with write-aware HAProxy routing (writes get a fast 503 when the cluster cannot take
them), a seamless HAProxy reload that keeps server states, a reserve file and alerts for full disks,
and client guidance for the KMS failover gap. Described in [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md) and
[docs/KMS-FAILOVER-CLIENT-GUIDANCE.md](docs/KMS-FAILOVER-CLIENT-GUIDANCE.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/mitigations-dark.svg">
  <img src="docs/images/mitigations-light.svg" alt="HAProxy sends reads, HEAD, LIST and DELETE to a read backend that needs only readiness, and PUT, POST and PATCH to a write backend where a node is up only while its canary check passes. A canary sidecar does a PUT and DELETE on every node each second. When no node can write, HAProxy answers writes itself with 503 and Retry-After. Each drive holds a reserve file so DELETE still works when the drive fills.">
</picture>

**Kubernetes.** A Helm chart, `rustfs-ha`, derived from upstream's 1.0.7 chart. Its status is in the table
below: installed and tested on a kind cluster, with a CI job that repeats the install on every push.
[helm/README.md](helm/README.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/kubernetes-dark.svg">
  <img src="docs/images/kubernetes-light.svg" alt="Clients reach a Service, which spreads requests over the pods of a StatefulSet in distributed mode, four pods with four PVCs each by default. Credentials come from a Secret and an optional second Secret holds the IAM master key, mounted as a file. Optional parts: a NetworkPolicy, a PodDisruptionBudget, a PrometheusRule and cert-manager certificates for mTLS.">
</picture>

## Quick start

Needs Docker with Compose v2, `openssl` and `curl` 7.75 or newer. Ports bind to 127.0.0.1. The
distributed stack starts four nodes with 2 GiB reserved each, so give Docker enough memory. This
takes a few minutes, most of it pulling images.

```bash
cd deploy/compose
umask 077
# .env is written anew each time; .env.example lists every other variable
{ echo RUSTFS_ACCESS_KEY="$(openssl rand -hex 12)"
  echo RUSTFS_SECRET_KEY="$(openssl rand -hex 24)"
  echo HAPROXY_STATS_PASSWORD="$(openssl rand -hex 16)"
  echo RUSTFS_IAM_KEY_GID="$(id -g)"; } > .env
# the IAM master key is created once: a new key cannot read IAM data written with the old one
[ -e .iam-master-key ] || (umask 027; openssl rand -hex 32 > .iam-master-key)
docker compose -f distributed.yaml up -d --wait
curl -fsS --retry 30 --retry-delay 2 --retry-all-errors http://127.0.0.1:8090/health/ready
```

`/health/ready` can answer 503 for a few seconds after `up --wait` returns, which is why the last line
retries.

S3 clients use `http://127.0.0.1:8090`. The HAProxy stats page is at
`http://127.0.0.1:8405/stats` (user `admin`). `docker compose -f distributed.yaml down -v` removes
the stack and its volumes. The stack runs four nodes on one host, which is fine for testing and
pointless for availability. For real deployments give every node its own host and every drive its
own disk.

To run the same check CI runs: `make integration`. To run every static check: `make check`.

Three other starting points, each with its own README:

```bash
# Encrypted stack: TLS on every hop, SSE-S3 through OpenBao Transit
cd deploy/encryption
./stack.sh init
./stack.sh up distributed
../../scripts/pq/edge-groups.sh
```

```bash
# Hardened distributed stack: non-root, read-only root filesystem, no capabilities (from the repository root)
scripts/hardening/gen-secrets.sh "$HOME/rustfs-secrets"
export RUSTFS_SECRETS_DIR="$HOME/rustfs-secrets"
scripts/hardening/compose.sh distributed up -d
```

```bash
# Single-application profile (from the repository root)
scripts/consumer/gen-secrets.sh /path/to/secrets
export CONSUMER_SECRETS_DIR=/path/to/secrets CONSUMER_BUCKET=app-data
cd deploy/consumer
docker compose -f compose.single.yaml up -d        # or compose.cluster.yaml
```

Switches, requirements and what to do when a container exits at start are in
[deploy/encryption](deploy/encryption/README.md), [deploy/hardening](deploy/hardening/README.md) and
[deploy/consumer](deploy/consumer/README.md). To check a host before the first start, see
[docs/PREFLIGHT.md](docs/PREFLIGHT.md).

## What was tested

All rows are samples: single runs or a handful of runs, taken on 2026-12-12 on busy 128-thread
servers on one LAN (the node-kill runs used one Linux host, the two-site runs two servers). Other
hardware, a WAN link or a quieter or busier machine will give other numbers. They are not guarantees.

| Area | What was seen | Conditions |
|------|---------------|------------|
| One node killed | 0 to 2 failed requests (in-flight PUTs), longest gap about 2 s (1.6 to 2.3 s). Objects written during the outage were on all four nodes about 60 s after the restart, with no manual step. | 4-node compose stack, mixed loop of 8 workers, 70 percent GET, 64 KiB objects, `docker kill` |
| Two nodes killed | No quorum: writes and reads fail with 503 until the nodes return, then service resumes about 5 s after they start. About 40 s without service in the run. No divergence. | Same stack |
| HAProxy health check | `timeout check 3s` and `init-state fully-down` (HAProxy 3.2) keep one dead node from stalling the cluster. With `timeout check 1s`, one dead node looked like a 20 to 40 s outage of everything. | Same stack |
| TLS | `X25519MLKEM768` confirmed by packet capture on HAProxy to node, node to node and node to key server. Client to HAProxy gets it when the client offers it. | OpenSSL 3.5 test clients, pinned images, connections observed during the test |
| Encryption at rest | A 6-byte marker was absent from the disk for SSE-S3 and SSE-C objects, including small ones stored inside `xl.meta`, and present for the unencrypted control. Key rotation worked: old and new objects read back. | Marker search, not cryptanalysis |
| Key server down | Encrypted reads and writes fail (503) and resume about 30 to 35 s after it returns and is unsealed. | OpenBao stopped and restarted |
| External key services | Each of AWS, Azure and Google sealing OpenBao passed its battery (29 of 29, 27 of 27, 28 of 28), RustFS calling AWS KMS directly 17 of 17, an existing OpenBao server 37 of 37. | Local emulators and a local OpenBao server, no real cloud account ([EXTERNAL-KMS.md](docs/EXTERNAL-KMS.md)) |
| HSM seal | 27 of 27 checks on a YubiHSM 2; OpenBao unsealed itself in about 400 ms and Transit calls cost the same as with SoftHSM2 (about 5.3 ms against 5.0 ms). | One run, OpenBao 2.6.6 HSM build, RSA seal ([HSM-YUBIHSM.md](docs/HSM-YUBIHSM.md)) |
| Two-site lag | From acknowledged write to readable on the second site: 1 KB p50 25 ms, p99 1.5 s (100 writes, one per second). 100 MB multipart about 1.1 s (8 writes). | Single-node sites, two servers on one LAN, sub-millisecond latency |
| Two-site link cut | A 180 s cut recovered by itself in 35 s, with all 404 objects intact. | Same |
| Two-site primary killed | 3 of 586 acknowledged writes (those from the last 1.5 s) had not reached the second site. Promotion took about 4 s. | One run, `docker kill` during a write loop |
| Backup with rclone | 20,004 objects, 5.35 GB at about 100 MB/s. A full restore into an empty server took 86 s and was verified by an independent client. | One drill. Multipart objects have no hash rclone can use, so the scripts record SHA-256 for them ([BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md)). |
| Filesystem preflight | The gate refused a stack whose data directory the container user could not write, and let the corrected stack start; 75 checks passed on the good run. | Two Linux hosts ([PREFLIGHT.md](docs/PREFLIGHT.md)) |
| Consumer profile | Acceptance script on the four-node variant: 45 PASS, 0 FAIL, 2 SKIP in 202 s. | One shared Linux server ([CONSUMER-ACCEPTANCE.md](docs/CONSUMER-ACCEPTANCE.md)) |
| Container hardening | Non-root, read-only root filesystem, all capabilities dropped. No measurable performance cost. | Two kernels, six alternating runs of a short curl workload |
| Read-only replicas | Not safe on 1.0.7: the server refuses a read-only data directory, and an overlay workaround served stale and deleted objects. They work with a 1.0.4 replica image. | Bucket configuration on replicas can be stale |
| HA mitigations | One node down: no failed PUTs with the canary routing, against 2 in one of two baseline runs. Two nodes down: PUTs fail either way, but after 3 to 5 s HAProxy answers them in about 1 ms with `Retry-After`. 20 HAProxy reloads under load: 0 requests answered 503, against 35 to 39 percent failed with a plain reload. | One four-node test stack, one run per arm ([docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md)) |

### Encrypted path performance

Partial results, from the first item of a larger measurement that is still running: encryption at rest on one
node over plain HTTP, paired runs against the unencrypted variant, on two shared machines (a workstation-class
host with ext4 on NVMe and a server-class host with ZFS on NVMe), cores pinned, key server on 4 cores. Ratios are
medians of paired blocks, so they are fair between variants but say nothing about disk reads (all GETs came from
memory) or about other hardware.

- **SSE-S3, small objects:** 4 KiB GET ran at about 0.1 of the unencrypted rate (4,862 against 40,100 ops/s at
  concurrency 16 on the server-class host), because every GET makes one OpenBao Transit decrypt call and the key
  server was at its ceiling (about 5,000 ops/s on 4 cores).
- **SSE-C, small objects:** about 0.75 of unencrypted for 4 KiB GET. There is no key server call, so this is the
  cipher.
- **Large objects:** 16 MiB GET ran at 0.48 to 0.70 of unencrypted for both SSE-S3 and SSE-C.
- **PUT:** no cost measurable above the noise. Storage and fsync set the PUT rate; that means encryption is
  smaller than the noise, not free.

TLS, combined, durability and key server delay results are pending and are not in this release's numbers.
Full method and tables: [bench/results/ENCRYPTION-PERFORMANCE.md](bench/results/ENCRYPTION-PERFORMANCE.md).

### Compared with MinIO

See [RustFS 1.0.7 compared with MinIO](#rustfs-107-compared-with-minio) near the top of this page, and the
full report in [bench/results/BENCHMARK-MINIO.md](bench/results/BENCHMARK-MINIO.md).

## Status by component

"Tested" means a script or a check in this repository exercised it. "Tested with caveats" means it
was exercised, and the caveat column says what that does not cover. "Experimental" means the files
exist and pass static checks without a real run behind them. "Not tested" means nothing was run, or
the piece is not in this repository yet.

| Component | Status | Where | Caveat |
|-----------|--------|-------|--------|
| Distributed cluster behind HAProxy, 4 nodes, erasure coded | tested | [deploy/compose](deploy/compose/README.md) | CI runs an S3 smoke test through HAProxy. The compose stack bypasses the shared-disk check, so it tests behavior, not availability. |
| Read-only replicas | tested with caveats | [docs/REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md) | 1.0.4 replica image only. Bucket configuration on replicas can be stale. |
| HAProxy response cache | experimental | [deploy/haproxy/cached.cfg](deploy/haproxy/cached.cfg) | Never used for a request with credentials or a query string, so presigned URLs are not cached. Stores only responses marked `public`. RustFS 1.0.7 sends `Vary: Origin`, and with `process-vary off` HAProxy refuses to store such a response, so on 1.0.7 it stores nothing. No invalidation for what it does store, up to 5 minutes. Ran in a benchmark with 1.0.4 replicas. |
| TLS with hybrid key exchange, SSE-S3 and SSE-C | tested with caveats | [docs/ENCRYPTION.md](docs/ENCRYPTION.md) | The runtime scripts in `scripts/pq` run by hand, and CI runs an encrypted round trip. Authentication is classical. Performance only partly measured: encryption at rest on one node, in a [draft report](bench/results/ENCRYPTION-PERFORMANCE.md); TLS not measured. |
| HSM-sealed OpenBao | tested with caveats | [docs/HSM-YUBIHSM.md](docs/HSM-YUBIHSM.md), [docs/ENCRYPTION.md](docs/ENCRYPTION.md) | One run on a real YubiHSM 2 (firmware 2.4.1, 27 of 27 checks) with the OpenBao 2.6.6 HSM build, and runs on SoftHSM2 (the 2.7.3 plugin path only on SoftHSM2). The device has no AES-GCM, so the seal uses RSA, which is not post-quantum. |
| External key service: AWS KMS, Azure Key Vault, Google Cloud KMS, an existing OpenBao or Vault | tested with caveats | [docs/EXTERNAL-KMS.md](docs/EXTERNAL-KMS.md) | Every cloud result is from a local emulator (moto, Lowkey Vault, a community Cloud KMS emulator), none from a real cloud account. The OpenBao or Vault case ran against a local OpenBao server. Scripts for real accounts exist and have only had a dry run. |
| Container hardening | tested with caveats | [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md) | Two hosts. One needs a custom AppArmor profile. Helm values installed on a kind cluster only. Image scans find HIGH issues (see Known issues). |
| Backup and restore | tested with caveats | [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md), [scripts/backup](scripts/backup/backup.sh) | One drill on single-node instances without TLS or SSE. Not tested on a cluster. Multipart objects are verified against a SHA-256 manifest because rclone cannot hash them. |
| Two-site replication | tested with caveats | [docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md) | Single-node sites on one LAN, each with its own key server. No WAN. SSE-S3, SSE-KMS, SSE-C and Object Lock objects replicated and were readable on the standby; IAM is copied by a script, not by replication. |
| Monitoring: alert rules, dashboard, PrometheusRule | tested with caveats | [docs/MONITORING.md](docs/MONITORING.md) | promtool unit tests in CI, and most alerts were fired in live drills on a four-node cluster. The heal backlog alert only has a unit test; the doc lists what the live run could not show. |
| Filesystem preflight and gate | tested with caveats | [docs/PREFLIGHT.md](docs/PREFLIGHT.md), [scripts/preflight](scripts/preflight/gate.sh) | Run on two Linux hosts, with a gate run that stopped a stack and one that let it start. No power loss, no multi-host layout, no NFS data paths. |
| Single-application consumer profile | tested with caveats | [docs/CONSUMER-PROFILE.md](docs/CONSUMER-PROFILE.md), [docs/CONSUMER-ACCEPTANCE.md](docs/CONSUMER-ACCEPTANCE.md) | One usage pattern on one shared Linux server. Power loss tested on a virtual machine (hard stops, nothing acknowledged was lost), upgrade from 1.0.6 and rollback tested. Not tested: versioned buckets, a power cut of the physical host, a second real host. |
| HA mitigations: write canary, seamless reload, full-disk reserve | tested with caveats | [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md) | One four-node test stack, one run per arm. The KMS failover gap has guidance and alerts only. |
| Helm chart `rustfs-ha` | tested with caveats | [helm](helm/README.md) | Installed and tested on a kind cluster (four nodes), and CI repeats the install and an S3 round trip on every push. Not tested: a managed cluster, real disks, TLS inside the cluster, the encrypted stack, two-site. |
| Performance harness | tested with caveats | [bench/harness](bench/harness/README.md) | Single-node results on a shared host: the baseline, the encrypted path and the MinIO comparison, in [bench/results](bench/results). |
| Proxmox Backup Server as a client | not tested | [docs/PBS-INTEGRATION.md](docs/PBS-INTEGRATION.md) | Verified on an earlier RustFS version, not on 1.0.7. |

## Known issues

- **The pinned RustFS 1.0.7 is affected by nine security advisories published on 2026-12-21**, three of them
  high. The advisories say RustFS 1.1.0 fixes all nine. This layer has not been tested in full on 1.1.0 yet and
  still pins 1.0.7. The most relevant one: a bucket policy can override an explicit IAM deny of an S3 action
  (reproduced on the pinned image, fixed in 1.1.0; the `Deny sts:*` the consumer profile relies on held in the
  same test). What each advisory means here: [SECURITY.md](SECURITY.md#advisories-that-affect-the-pinned-rustfs)
  and [docs/ADVISORIES-1.0.7.md](docs/ADVISORIES-1.0.7.md).
- **RustFS answers 200 on `/health/ready` while it cannot write** (lost write quorum, full drive).
  Workaround: the write canary and write-aware routing in [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md). A real fix needs a
  RustFS change.
- **A full drive refuses DELETE as well as PUT.** Workaround: keep a reserve file on each drive and
  follow the runbook in [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md).
- **A plain HAProxy reload gives a short burst of 503**, because servers start `fully-down`.
  Workaround: the reload script that saves and loads server state, in [docs/HA-MITIGATIONS.md](docs/HA-MITIGATIONS.md).
- **KMS circuit breaker.** After a KMS problem encrypted requests fail for about 31 seconds even if
  another KMS node is healthy. The layer cannot shorten it; use client retries
  ([docs/KMS-FAILOVER-CLIENT-GUIDANCE.md](docs/KMS-FAILOVER-CLIENT-GUIDANCE.md)). With the key server down, `/health/ready` still says 200,
  so the load balancer will not notice. [docs/ENCRYPTION.md](docs/ENCRYPTION.md).
- **Read-only replicas do not start on 1.0.7** (the server refuses a read-only data directory).
  Workaround: a 1.0.4 replica image, which is the default in the replica stacks, with the limits in
  [docs/REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md).
- **The HAProxy cache stores nothing on 1.0.7**, because RustFS sends `Vary: Origin` and no
  `Cache-Control` on object GETs. Do not count topology C as supported.
  [docs/PORTING-1.0.7.md](docs/PORTING-1.0.7.md).
- **Docker's stock AppArmor profile stops RustFS on some hosts** (`failed to create UnixStream`).
  Workaround: the `rustfs-hardening-default` profile and the `*.apparmor` overlays.
  [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md).
- **Bind mounts and some named volumes are root-owned**, and the container user (10001) cannot write
  them. The hardened stacks fix ownership with an init container; for your own layout run the
  preflight ([docs/PREFLIGHT.md](docs/PREFLIGHT.md)).
- **Image scans have HIGH findings.** The scans of 2026-12-12 found HIGH issues in Alpine packages of
  the RustFS image (fixes available) and nine HIGH BusyBox findings without a fix in the HAProxy 3.2.28
  image. Scan results age; run them again before you rely on an image.
  [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md).
- **Hybrid key exchange covers the listed hops when both ends offer it.** In the default mode, clients
  that do not offer it and TLS 1.2 fall back to classical exchange; strict mode refuses them.
  Certificates (ECDSA P-256), SigV4 and OpenBao logins are classical. This is not end-to-end
  encryption.
- **No Prometheus endpoint in RustFS 1.0.7.** Metrics reach Prometheus through an OpenTelemetry
  Collector, and `up` describes the Collector, not a node. [docs/MONITORING.md](docs/MONITORING.md).
- **Replication is asynchronous.** Plan for a recovery point of a few seconds. It copies mistakes and
  permanent version deletes too, so it is not a backup.
  [docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md).
- **The single-host compose stack shares one disk** between its nodes and sets
  `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true`. Remove that on real hardware.
- **No numbers cover a WAN, and none is a bound or a promise.** The numbers above are samples from
  busy servers on one LAN.
- **Image digests are pinned.** A newer RustFS or HAProxy tag needs its own run of these checks.

## Documentation

Start at [docs/README.md](docs/README.md). The main pages:

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): the diagrams for every part, and what depends on what
- [docs/ENCRYPTION.md](docs/ENCRYPTION.md): TLS, key custody, HSM, and the test behind each claim
- [docs/EXTERNAL-KMS.md](docs/EXTERNAL-KMS.md): AWS KMS, Azure, Google and an existing OpenBao or Vault as the key root
- [docs/HSM-YUBIHSM.md](docs/HSM-YUBIHSM.md): OpenBao sealed by a YubiHSM 2
- [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md): the hardening profile and its tests
- [docs/MONITORING.md](docs/MONITORING.md): metrics, alerts and dashboard
- [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md): backup and restore with rclone, and the drill
- [docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md): replication, failover and failback runbooks
- [docs/PREFLIGHT.md](docs/PREFLIGHT.md): storage and host checks before the first start, and the gate
- [docs/CONSUMER-PROFILE.md](docs/CONSUMER-PROFILE.md) and [docs/CONSUMER-ACCEPTANCE.md](docs/CONSUMER-ACCEPTANCE.md):
  one application on RustFS 1.0.7, and the evidence behind it
- [docs/REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md): read-only replicas on 1.0.7
- [docs/SCALING.md](docs/SCALING.md): scaling and tuning
- [docs/PORTING-1.0.7.md](docs/PORTING-1.0.7.md): what changed when the layer moved to 1.0.7
- [docs/HISTORY.md](docs/HISTORY.md): where this started
- [CHANGELOG.md](CHANGELOG.md): what is in this release

## Security and support

Report problems in this repository through GitHub private vulnerability reporting, and problems in
RustFS itself to the RustFS project. [SECURITY.md](SECURITY.md) says what is covered and which
versions are supported. This is a small volunteer project and has no support commitment.

## Working on this repository

Most files are imported from working branches by `tools/import-layer.sh`; see
[CONTRIBUTING.md](CONTRIBUTING.md) for how that works and how to run the checks (`make check`), and
[docs/CONTRIBUTING.md](docs/CONTRIBUTING.md) for the lint gate.

## License and attribution

Apache License 2.0, see [LICENSE](LICENSE). The layer is built on RustFS 1.0.7, the upstream project's
software, which this repository does not redistribute: the official image is pulled. Files derived from
upstream RustFS, such as the Helm chart, are listed in [NOTICE](NOTICE).
