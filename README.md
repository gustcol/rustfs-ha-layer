# rustfs-ha

A deployment layer for [RustFS](https://github.com/rustfs/rustfs) 1.0.7, the S3-compatible object
store. It puts HAProxy in front of a four-node distributed cluster and adds what you need around it:
TLS with hybrid post-quantum key exchange, server-side encryption with a key server, container
hardening, backup and restore, two-site replication and monitoring. It runs the official
`rustfs/rustfs:1.0.7` image, pinned by digest and unmodified. There is no RustFS source code here.

> This is an independent study project. It is not affiliated with, endorsed by or supported by the
> RustFS project or RustFS, Inc. RustFS 1.0.7 is the upstream project's software, and problems with
> it belong upstream (see [SECURITY.md](SECURITY.md)).

**What it is not.** It is not a fork and not a replacement for anything upstream ships. It is not a
benchmark study: there are no throughput numbers yet. And it is not a tested recipe for a real
deployment. Everything was run on single hosts or two servers on one LAN.

**What was measured, in one line.** With one of four nodes killed under load, 0 to 2 requests failed
and traffic paused for about 2 seconds. The hybrid key exchange group `X25519MLKEM768` showed up in a
packet capture on every hop of the encrypted stack. A second site was readable a median 25 ms after
the primary acknowledged a 1 KB write. These are samples from 2026-12-12, not guarantees. The table
under [What was tested](#what-was-tested) has the conditions.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.svg">
  <img src="docs/images/overview-light.svg" alt="An S3 client talks to HAProxy, which balances over four RustFS nodes in one erasure set. Four optional parts hang off the cluster: OpenBao Transit for data keys, monitoring through a Collector, Prometheus and Grafana, a backup target filled by rclone, and a second site fed by asynchronous replication.">
</picture>

## What was tested

All rows are samples: single runs or a handful of runs, taken on 2026-12-12 on busy 128-thread
servers on one LAN (the node-kill runs used one Linux host, the two-site runs two servers). Other
hardware, a WAN link or a quieter or busier machine will give other numbers.

| Area | What was seen | Conditions |
|------|---------------|------------|
| One node killed | 0 to 2 failed requests (in-flight PUTs), longest gap about 2 s (1.6 to 2.3 s). Objects written during the outage were on all four nodes about 60 s after the restart, with no manual step. | 4-node compose stack, mixed loop of 8 workers, 70 percent GET, 64 KiB objects, `docker kill` |
| Two nodes killed | No quorum: writes and reads fail with 503 until the nodes return, then service resumes about 5 s after they start. About 40 s without service in the run. No divergence. | Same stack |
| HAProxy health check | `timeout check 3s` and `init-state fully-down` (HAProxy 3.2) keep one dead node from stalling the cluster. With `timeout check 1s`, one dead node looked like a 20 to 40 s outage of everything. | Same stack |
| TLS | `X25519MLKEM768` confirmed by packet capture on HAProxy to node, node to node and node to key server. Client to HAProxy gets it when the client offers it. | OpenSSL 3.5 test clients, pinned images, connections observed during the test |
| Encryption at rest | A 6-byte marker was absent from the disk for SSE-S3 and SSE-C objects, including small ones stored inside `xl.meta`, and present for the unencrypted control. Key rotation worked: old and new objects read back. | Marker search, not cryptanalysis |
| Key server down | Encrypted reads and writes fail (503) and resume about 30 to 35 s after it returns and is unsealed. | OpenBao stopped and restarted |
| Encrypted path performance | Being measured. | |
| Two-site lag | From acknowledged write to readable on the second site: 1 KB p50 25 ms, p99 1.5 s (100 writes, one per second). 100 MB multipart about 1.1 s (8 writes). | Single-node sites, two servers on one LAN, sub-millisecond latency |
| Two-site link cut | A 180 s cut recovered by itself in 35 s, with all 404 objects intact. | Same |
| Two-site primary killed | 3 of 586 acknowledged writes (those from the last 1.5 s) had not reached the second site. Promotion took about 4 s. | One run, `docker kill` during a write loop |
| Backup with rclone | 20,004 objects, 5.35 GB at about 100 MB/s. A full restore into an empty server took 86 s and was verified by an independent client. | One drill. Multipart objects have no hash rclone can use, so hash checks fall back to size for them. |
| Container hardening | Non-root, read-only root filesystem, all capabilities dropped. No measurable performance cost. | Two kernels, six alternating runs of a short curl workload |
| Read-only replicas | Not safe on 1.0.7: the server refuses a read-only data directory, and an overlay workaround served stale and deleted objects. They work with a 1.0.4 replica image. | Bucket configuration on replicas can be stale |

Where each number comes from: [PORTING-1.0.7.md](docs/PORTING-1.0.7.md) (cluster failure runs),
[ENCRYPTION.md](docs/ENCRYPTION.md), [TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md),
[CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md) and
[REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md).

## Topologies

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/topologies-dark.svg">
  <img src="docs/images/topologies-light.svg" alt="Three topologies side by side. A, the distributed cluster: HAProxy in front of four erasure-coded nodes, tested. B, read-only replicas: HAProxy answering GET and HEAD only in front of replicas that read one writer's volume, tested with caveats and only with a 1.0.4 replica image. C, the HAProxy cache: B plus a 256 MB cache that skips any request with credentials or a query string and stores only responses marked public, experimental, and on 1.0.7 it stores nothing.">
</picture>

The distributed cluster is the default and the best tested. The replica
topology needs a 1.0.4 replica image. The cache is for benchmarks. It skips every request that carries credentials or a query string and
stores only responses marked public, and on 1.0.7 that means it stores nothing (see Known limits).
More in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#topologies).

## What happens when a node dies

```mermaid
sequenceDiagram
    accTitle: One node killed in the default topology
    accDescr: A node is killed under load. HAProxy loses its connections, a few in-flight requests fail, the health check takes the node out, traffic continues on three nodes. When the node returns it becomes ready, gets traffic back a few seconds later, and heals the objects written during the outage.

    participant C as Client
    participant H as HAProxy
    participant N as node2
    participant R as Other nodes

    C->>H: mixed reads and writes
    H->>N: its share of the traffic
    Note over N: docker kill
    N--xH: connections lost
    H-->>C: error for in-flight PUTs, 0 to 2 requests
    C->>H: next requests
    H->>R: retry where no connection opened
    Note over C,H: longest gap 1.6 to 2.3 s
    Note over H,N: marked down about 6 s after the kill
    H->>R: all traffic, writes still reach quorum
    Note over N: restart
    N-->>H: /health/ready 503 for 1 to 6 s, then 200
    Note over H,N: rise 2, back in rotation 3 to 4 s later
    R->>N: heal missing shards in the background
    Note over R,N: outage writes on all nodes in about 60 s
```

## Encryption

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/encryption-dark.svg">
  <img src="docs/images/encryption-light.svg" alt="Four network hops, each TLS 1.3 with the hybrid key exchange group X25519MLKEM768 when both ends offer it: client to HAProxy, HAProxy to a RustFS node, node to node, and node to OpenBao Transit. RustFS generates a data key per object and sends it to OpenBao Transit, which wraps it. Objects are ciphertext on disk. An HSM can optionally seal OpenBao. Authentication stays classical.">
</picture>

Hybrid key exchange applies to the TLS handshakes on the hops in the picture, and only when both
ends offer it. Certificates, request signing and key server logins are classical, so this is not
post-quantum authentication and it is not end-to-end encryption: RustFS handles every object in
plaintext. Details and the test behind each claim: [docs/ENCRYPTION.md](docs/ENCRYPTION.md).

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
| TLS with hybrid key exchange, SSE-S3 and SSE-C | tested with caveats | [docs/ENCRYPTION.md](docs/ENCRYPTION.md) | The runtime scripts in `scripts/pq` run by hand, CI runs static checks. Authentication is classical. Performance not measured. |
| HSM-sealed OpenBao | tested with caveats | [docs/HSM-YUBIHSM.md](docs/HSM-YUBIHSM.md), [docs/ENCRYPTION.md](docs/ENCRYPTION.md) | One run on a real YubiHSM 2 (firmware 2.4.1, 27 of 27 checks) with the OpenBao 2.6.6 HSM build, and runs on SoftHSM2 (the 2.7.3 plugin path only on SoftHSM2). The device has no AES-GCM, so the seal uses RSA, which is not post-quantum. |
| External key service: AWS KMS, Azure Key Vault, Google Cloud KMS, an existing OpenBao or Vault | tested with caveats | [docs/EXTERNAL-KMS.md](docs/EXTERNAL-KMS.md) | Every cloud result is from a local emulator (moto, Lowkey Vault, a community Cloud KMS emulator), none from a real cloud account. The OpenBao or Vault case ran against a local OpenBao server. Scripts for real accounts exist and have only had a dry run. |
| Container hardening | tested with caveats | [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md) | Two hosts. One needs a custom AppArmor profile. Helm values not installed on a cluster. |
| Backup and restore | tested with caveats | [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md), [scripts/backup](scripts/backup/backup.sh) | One drill on single-node instances without TLS or SSE. Not tested on a cluster. Multipart objects are verified against a SHA-256 manifest because rclone cannot hash them. |
| Two-site replication | tested with caveats | [docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md) | Single-node sites on one LAN. No WAN, SSE objects or Object Lock. |
| Monitoring: alert rules, dashboard, PrometheusRule | tested with caveats | [docs/MONITORING.md](docs/MONITORING.md) | promtool unit tests in CI. Drive, quorum and heal alerts were not triggered on a live multi-node cluster. |
| Filesystem preflight and gate | tested with caveats | [docs/PREFLIGHT.md](docs/PREFLIGHT.md), [scripts/preflight](scripts/preflight/gate.sh) | Run on two Linux hosts, with a gate run that stopped a stack and one that let it start. No power loss, no multi-host layout, no NFS data paths. |
| Single-application consumer profile | tested with caveats | [docs/CONSUMER-PROFILE.md](docs/CONSUMER-PROFILE.md), [docs/CONSUMER-ACCEPTANCE.md](docs/CONSUMER-ACCEPTANCE.md) | One usage pattern on one shared Linux server. Not tested: versioned buckets, power loss, a second real host, the upgrade procedure. |
| Helm chart `rustfs-ha` | experimental | [helm](helm/README.md) | Lint and render checks only. Not installed on a cluster. |
| Performance harness | experimental | [bench/harness](bench/harness/README.md) | No results yet. |
| Proxmox Backup Server as a client | not tested | [docs/PBS-INTEGRATION.md](docs/PBS-INTEGRATION.md) | Verified on an earlier RustFS version, not on 1.0.7. |

## Quick start

Needs Docker with Compose v2, `openssl` and `curl` 7.75 or newer. Ports bind to 127.0.0.1. The
distributed stack starts four nodes with 2 GiB reserved each, so give Docker enough memory.

```bash
cd deploy/compose
cp .env.example .env
# fill in .env, for example:
#   RUSTFS_ACCESS_KEY=$(openssl rand -hex 12)
#   RUSTFS_SECRET_KEY=$(openssl rand -hex 24)
#   HAPROXY_STATS_PASSWORD=$(openssl rand -hex 16)
docker compose -f distributed.yaml up -d --wait
curl -fsS http://127.0.0.1:8090/health/ready
```

S3 clients use `http://127.0.0.1:8090`. The HAProxy stats page is at
`http://127.0.0.1:8405/stats` (user `admin`). `docker compose -f distributed.yaml down -v` removes
the stack and its volumes. The stack runs four nodes on one host, which is fine for testing and
pointless for availability. For real deployments give every node its own host and every drive its
own disk.

To run the same check CI runs: `make integration`.

Two optional layers have their own READMEs. The encrypted stack, with TLS on every hop and SSE-S3
through OpenBao Transit:

```bash
cd deploy/encryption
./stack.sh init
./stack.sh up distributed
../../scripts/pq/edge-groups.sh
```

The hardened distributed stack (non-root, read-only root filesystem, no capabilities), from the
repository root:

```bash
scripts/hardening/gen-secrets.sh "$HOME/rustfs-secrets"
export RUSTFS_SECRETS_DIR="$HOME/rustfs-secrets"
scripts/hardening/compose.sh distributed up -d
```

Switches, requirements and what to do when a container exits at start are in
[deploy/encryption](deploy/encryption/README.md) and [deploy/hardening](deploy/hardening/README.md).

## Known limits

- The numbers above are samples from busy servers on one LAN. None is a bound or a promise, and
  none covers a WAN.
- The single-host compose stack shares one disk between its nodes and sets
  `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true`. Remove that on real hardware.
- Hybrid key exchange covers the listed hops when both ends offer it. In the default mode, clients
  that do not offer it and TLS 1.2 fall back to classical exchange; strict mode refuses them.
  Certificates (ECDSA P-256), SigV4 and OpenBao logins are classical.
- With the key server down, encrypted reads and writes fail, and `/health/ready` on the nodes still
  says 200, so the load balancer will not notice.
- RustFS 1.0.7 has no Prometheus endpoint. Metrics reach Prometheus through an OpenTelemetry
  Collector, and `up` describes the Collector, not a node.
- The HAProxy cache (`deploy/haproxy/cached.cfg`) never looks up or stores a request that has an
  `Authorization` header, a cookie, a security token header or any query string, so presigned URLs
  are not cached. It stores only a 200 response that RustFS marks `public`, `max-age` or `s-maxage`,
  and it has no invalidation: what it stores is served for up to 5 minutes even after the object
  changes. RustFS 1.0.7 sends `Vary: Origin` and no `Cache-Control` on object GETs, so on 1.0.7 the
  cache stores nothing and topology C measures an uncached proxy. Do not use it for buckets whose
  policy depends on the caller.
- Replication is asynchronous. Plan for a recovery point of a few seconds. It copies mistakes and
  permanent version deletes too, so it is not a backup.
- rclone cannot hash multipart objects, so backup verification falls back to size for them.
- The scans of 2026-12-12 found HIGH findings in Alpine packages in the RustFS image and in the
  HAProxy 3.0.30 image that the hardening doc uses, all with fixes available. The HAProxy 3.2 image
  of the base stacks was not scanned. Scan results age; run them again before you rely on an image.
- Image digests are pinned. A newer RustFS or HAProxy tag needs its own run of these checks.

## Documentation

Start at [docs/README.md](docs/README.md). The main pages:

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): the diagrams for every part, and what depends on what
- [docs/ENCRYPTION.md](docs/ENCRYPTION.md): TLS, key custody, HSM, and the test behind each claim
- [docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md): replication, failover and failback runbooks
- [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md): the hardening profile and its tests
- [docs/MONITORING.md](docs/MONITORING.md): metrics, alerts and dashboard
- [docs/REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md): read-only replicas on 1.0.7
- [docs/EXTERNAL-KMS.md](docs/EXTERNAL-KMS.md): AWS KMS, Azure, Google and an existing OpenBao or Vault as the key root
- [docs/HSM-YUBIHSM.md](docs/HSM-YUBIHSM.md): OpenBao sealed by a YubiHSM 2
- [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md): backup and restore with rclone, and the drill
- [docs/PREFLIGHT.md](docs/PREFLIGHT.md): storage and host checks before the first start, and the gate
- [docs/CONSUMER-PROFILE.md](docs/CONSUMER-PROFILE.md) and [docs/CONSUMER-ACCEPTANCE.md](docs/CONSUMER-ACCEPTANCE.md):
  one application on RustFS 1.0.7, and the evidence behind it
- [docs/SCALING.md](docs/SCALING.md): scaling and tuning
- [docs/PORTING-1.0.7.md](docs/PORTING-1.0.7.md): what changed when the layer moved to 1.0.7
- [docs/HISTORY.md](docs/HISTORY.md): where this started

## History

The project began on 2026-02-28 as a copy of an alpha-era RustFS snapshot with a benchmark study
comparing read-only replicas with a distributed cluster. That snapshot carries known upstream
advisories and is not suitable for real data. It is kept in a private archive, unsupported and not
to be deployed; see [docs/HISTORY.md](docs/HISTORY.md). The layer was then rebuilt on top of the official
1.0.7 image.

## Working on this repository

Most files are imported from working branches by `tools/import-layer.sh`; see
[CONTRIBUTING.md](CONTRIBUTING.md) for how that works and how to run the checks (`make check`), and
[docs/CONTRIBUTING.md](docs/CONTRIBUTING.md) for the lint gate.

## License

Apache License 2.0, see [LICENSE](LICENSE). Files derived from upstream RustFS are listed in
[NOTICE](NOTICE).
