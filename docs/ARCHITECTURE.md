# Architecture

Every topology here runs the official `rustfs/rustfs:1.0.7` image unchanged. What this repository
adds is around it: the proxy, TLS, key management, monitoring, backup, packaging and tests.

This page has one picture for each part. The pictures are drawn from the files in `deploy/` and
`scripts/` and from the measurements in the other docs. Where a number appears, it is a sample from
2026-12-12 on busy servers on one LAN, and the doc that holds the run says how it was taken.

Contents: [Overview](#overview), [Topologies](#topologies), [Encryption](#encryption),
[One node dies](#one-node-dies), [Two sites](#two-sites), [Backup and restore](#backup-and-restore),
[Hardening and the preflight gate](#hardening-and-the-preflight-gate), [Monitoring](#monitoring),
[Kubernetes](#kubernetes), [What depends on what](#what-depends-on-what),
[Regenerating the pictures](#regenerating-the-pictures).

## Overview

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/overview-dark.svg">
  <img src="images/overview-light.svg" alt="An S3 client talks to HAProxy, which balances over four RustFS nodes in one erasure set. Four optional parts hang off the cluster: OpenBao Transit for data keys, monitoring through a Collector, Prometheus and Grafana, a backup target filled by rclone, and a second site fed by asynchronous replication.">
</picture>

Solid arrows are the request path. Dashed arrows are optional parts that you add when you need them.
Each one has its own section below.

## Topologies

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/topologies-dark.svg">
  <img src="images/topologies-light.svg" alt="Three topologies side by side. A, the distributed cluster: HAProxy in front of four erasure-coded nodes, tested. B, read-only replicas: HAProxy answering GET and HEAD only in front of replicas that read one writer's volume, tested with caveats and only with a 1.0.4 replica image. C, the HAProxy cache: B plus a 256 MB cache that skips any request with credentials or a query string and stores only responses marked public, experimental, and on 1.0.7 it stores nothing.">
</picture>

**A. Distributed cluster** (`deploy/compose/distributed.yaml`, the default). Four RustFS nodes form one
erasure set (`RUSTFS_VOLUMES=http://node{0...3}:9000/data/rustfs{0...3}`, four drives per node).
HAProxy balances round robin over all four and takes a node out when `/health/ready` stops answering
200. Any node serves reads and writes, and the cluster keeps serving while it has quorum. HAProxy
retries only when a connection was never established, because a PUT that reached a node may have been
applied. Status: tested. CI starts it and runs an S3 smoke test through HAProxy.

**B. Read-only replicas** (`deploy/compose/readonly.yaml`). One writer owns a volume. Several
standalone processes read the same volume, and HAProxy answers 405 to anything but GET, HEAD and
OPTIONS. RustFS 1.0.7 exits at start when the data directory is read-only
(upstream issue 10260), so this works only with a 1.0.4 replica image, which is the default in the
file. A 1.0.7 writer with 1.0.4 replicas was tested. An overlay on the volume made 1.0.7 start, but it
served old versions of overwritten and deleted objects and acknowledged writes into the overlay, so it
is not an option. Bucket configuration on replicas can be stale, so restart them after changing it.
Status: tested with caveats. See [REPLICA-CONSISTENCY.md](REPLICA-CONSISTENCY.md) for every case.

**C. HAProxy cache** (`deploy/compose/cached.yaml`). B plus HAProxy's response cache: 256 MB, objects
up to 10 MB, five minutes. What `deploy/haproxy/cached.cfg` does today: only GET requests are looked up, and
the `cache-use` rule is skipped for any request with an `Authorization` header, a cookie, an
`X-Amz-Security-Token` header or a query string (which covers presigned URLs), and for `/rustfs/`,
`/health` and `/minio/` paths. The `cache-store` rule stores only a 200 response whose `Cache-Control`
says `public`, `max-age` or `s-maxage` and does not say `private`, `no-store` or `no-cache`. With
`process-vary off`, HAProxy also refuses a response that has a `Vary` header. RustFS 1.0.7 sends
`Vary: Origin` and no `Cache-Control` on object GETs, so on 1.0.7 this cache stores nothing.
What it would store is only what an anonymous caller could already read. There is no invalidation: a
stored response is served for up to five minutes after the object changes or is deleted. It ran end
to end in the benchmark with 1.0.4 replicas and nothing more. Status: experimental, for benchmarks. Keep it off when
encryption is on, because the cache would hold decrypted bodies.

**D. Object data cache** (`deploy/compose/moka-cache.yaml`). B plus RustFS's own in-process cache. On a
read-write 1.0.7 node it gets hits and showed no stale object after an overwrite or delete; on a
read-only replica it cannot start. Not drawn above.

**Kubernetes** (`helm/rustfs-ha`). Distributed mode is a StatefulSet; standalone mode is a
Deployment, optionally read-only against another release's claim and scaled by an HPA.

## Encryption

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/encryption-dark.svg">
  <img src="images/encryption-light.svg" alt="Four network hops, each TLS 1.3 with the hybrid key exchange group X25519MLKEM768 when both ends offer it: client to HAProxy, HAProxy to a RustFS node, node to node, and node to OpenBao Transit. RustFS generates a data key per object and sends it to OpenBao Transit, which wraps it. Objects are ciphertext on disk. An HSM can optionally seal OpenBao. Authentication stays classical.">
</picture>

The stacks in `deploy/encryption` put TLS on every hop and use SSE-S3 with OpenBao Transit as the
key server. A packet capture showed the hybrid group `X25519MLKEM768` on HAProxy to node, node to
node and node to OpenBao. At the edge it depends on the client: the default mode accepts classical
clients, the strict mode refuses them.

What the picture does not say, and the doc does:

- RustFS, not OpenBao, generates the data key. The plaintext key travels to OpenBao over the TLS hop on
  every write, so that hop is in scope for the hybrid exchange.
- The hybrid group protects the handshake only. Certificates (ECDSA P-256), request signing (SigV4)
  and OpenBao logins (AppRole) are classical.
- RustFS sees every object in plaintext while it handles it. This is not end-to-end encryption.
- With OpenBao down, encrypted reads and writes fail, and they resume about 30 s after it is back.
  `/health/ready` still says 200 during that time, so HAProxy keeps sending traffic to the nodes.
- Writers and readers get separate OpenBao roles. The read-only replica variant in this directory
  runs 1.0.7 replicas on a read-write mount, which is why it is marked experimental.

The HSM seal was tested with SoftHSM2; the HSM section of the doc covers the hardware run. RustFS 1.0.7
also has a native AWS KMS backend (`RUSTFS_KMS_BACKEND=aws`), which passed its battery against a local AWS KMS emulator (17 of 17). The full
threat model, the hop table and every claim with its test script are in
[ENCRYPTION.md](ENCRYPTION.md).

## One node dies

The default topology under a mixed read and write loop (8 workers, 70 percent GET, 64 KiB objects),
with `docker kill` on one node and then a restart.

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

With two nodes down there is no quorum. Writes fail with `ServiceUnavailable`, reads with
`SlowDownRead` (HTTP 503), and the survivors answer 503 on `/health/ready`, so HAProxy takes them
out. Nothing succeeds until the nodes return, and service resumed about 5 s after they started. No
divergence was seen.

One HAProxy setting decides whether a single failure looks like this or like a whole-cluster outage.
`/health/ready` takes about 1 s to answer while any peer is unreachable, and it still returns 200 when
quorum holds. With `timeout check 1s` every surviving node failed its check, and clients saw 20 to 40
seconds of errors. `deploy/haproxy/distributed.cfg` uses `timeout check 3s`, and
`init-state fully-down` (HAProxy 3.2) keeps a restarted node out until its checks pass. These are
single runs on one Linux host; see [PORTING-1.0.7.md](PORTING-1.0.7.md) for the runtime validation.

## Two sites

```mermaid
flowchart TB
    accTitle: Two-site asynchronous replication with promotion and failback
    accDescr: In normal operation clients write to the primary site, which replicates asynchronously over TLS to the standby site. If the primary is lost, an operator creates the application user on the standby and points clients at it. When the old primary returns it drains its unreplicated tail, a reverse rule with a resync brings it level, and clients move back.

    subgraph normal["Normal operation"]
        direction LR
        clients(["Clients"]) -->|"reads and writes"| primary["Primary site<br/>one RustFS<br/>versioned bucket"]
        primary ==>|"asynchronous, TLS<br/>1 KB: p50 25 ms, p99 1.5 s<br/>100 MB: about 1.1 s"| standby["Standby site<br/>one RustFS<br/>versioned bucket"]
    end
    normal -->|"primary lost"| promote["Promotion, about 4 s<br/>1 confirm the primary is down<br/>2 create the app user on the standby<br/>3 point clients at the standby"]
    promote --> serving["Standby serves clients<br/>its new writes go nowhere yet"]
    serving -->|"old primary returns"| failback["Failback<br/>1 old primary drains its tail, 34 s<br/>2 reverse rule and resync, 18 s for 1,529 versions<br/>3 compare versions, move clients back,<br/>remove the reverse rule"]
    failback -->|"levelled"| normal

    classDef site fill:#ddf4ff,stroke:#0969da,color:#1f2328
    classDef step fill:#fff8c5,stroke:#9a6700,color:#1f2328
    class primary,standby site
    class promote,serving,failback step
```

Each site is an independent single-node RustFS. They share no identity store, no KMS and no
configuration, and IAM users and policies are not replicated, which is why promotion has a step that
creates the application user. Replication is asynchronous: after a hard kill of the primary during a
write loop, 3 of 586 acknowledged writes (the last 0.3 to 1.5 s) were missing on the standby. They
were still on the primary's disk and reached the standby 34 s after it restarted. A link cut of 180 s
recovered by itself in 35 s with all 404 objects intact. Replication copies mistakes too, so it is not
a backup. Setup, the replication user's policy, the runbooks, the tests with SSE and Object Lock objects, and what was not
tested (a WAN) are in [TWO-SITE-REPLICATION.md](TWO-SITE-REPLICATION.md); the scripts are in
[deploy/two-site](../deploy/two-site/README.md).

## Backup and restore

```mermaid
flowchart TB
    accTitle: Backup and restore flow with the delete guard and verification
    accDescr: A backup run first counts what the sync would delete and stops if the count is above the limits. Otherwise rclone syncs the source to the backup repository, moving replaced and deleted objects into a per-run archive area and writing an inventory, then verifies with rclone check. A restore uses rclone copy, never sync, into an empty or new server and is verified afterwards.

    src[("Source RustFS")] --> guard["1 Delete guard<br/>count what the sync would delete"]
    guard -->|"over 1,000 objects or 10 percent<br/>exit 3, nothing changed"| stop(["Stop, check the source"])
    guard -->|"within limits"| sync["2 rclone sync --checksum<br/>replaced and deleted objects go to<br/>a per-run archive area"]
    sync --> repo[("Backup repository<br/>current copy<br/>archive area, one folder per run<br/>inventory, one per run")]
    repo --> verify["3 Verify<br/>rclone check, hash or download"]
    verify -->|"mismatch: exit 4"| alarm(["Alarm"])
    repo -->|"restore.sh: rclone copy, never sync<br/>whole bucket, prefix, object<br/>or a point in time"| target[("Empty or new RustFS")]
    target --> check["Verify the restore"]

    classDef store fill:#ddf4ff,stroke:#0969da,color:#1f2328
    classDef warn fill:#ffebe9,stroke:#cf222e,color:#1f2328
    class src,repo,target store
    class stop,alarm warn
```

The source is read with a read-only user, and the backup repository is a second RustFS or a plain
directory (a directory keeps content type and user metadata as extended attributes, so the filesystem
must support them). The archive area is what
makes an overwrite or a delete on the source recoverable from the backup. The scripts are in
[`scripts/backup`](../scripts/backup/backup.sh) and configured through `backup.env.example`. The
procedure and the drill results are in [BACKUP-RESTORE.md](BACKUP-RESTORE.md).

What the numbers so far say, from one drill with rclone (20,004 objects, 5.35 GB): about 100 MB/s for
the backup, and a full restore into an empty server in 86 s, checked by an independent client against
a manifest. One known gap: rclone cannot compare a hash for multipart objects, so `--verify hash` falls
back to size for them. The scripts therefore also record a SHA-256 for those objects and verify the copy
against it.

## Hardening and the preflight gate

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/hardening-dark.svg">
  <img src="images/hardening-light.svg" alt="A filesystem preflight gate runs before docker compose up and stops the start on failure. The hardened stack wraps each container in layers: kernel seccomp and AppArmor, an internal network where only HAProxy is published on loopback, and per container a non-root user, read-only root filesystem, no capabilities, no new privileges, resource limits and secrets as files. Images are pinned by digest.">
</picture>

The hardening profile is a Compose override (`deploy/hardening`), so the base stacks stay as they
are. Containers run as non-root, with a read-only root filesystem, all capabilities dropped and
`no-new-privileges`. On two hosts with different kernels, six alternating runs of a short workload
found no cost outside the noise. The override files, the threat model and the test evidence are in
[CONTAINER-HARDENING.md](CONTAINER-HARDENING.md).

The preflight is `scripts/preflight/preflight.sh`, which measures a data directory and judges it
(filesystem type and mount options, drive write cache, write, rename and delete as the container user,
fsync latency, free space and inodes, timestamp granularity, xattr limits, whether drive directories
share a device). `scripts/preflight/gate.sh` reads a compose file, runs the preflight on the data mounts
of the server services and starts the stack only when nothing fails. Both ran on two Linux hosts. What
they check, the thresholds and what was not tested (power loss, multi-host layouts, NFS data paths) are
in [PREFLIGHT.md](PREFLIGHT.md).

## Monitoring

```mermaid
flowchart TB
    accTitle: Monitoring data path
    accDescr: RustFS 1.0.7 has no Prometheus endpoint. Each node pushes OTLP to an OpenTelemetry Collector, which exposes a Prometheus exporter. HAProxy exposes its own exporter. Prometheus scrapes both, evaluates 13 recording rules and 29 alert rules, and Grafana reads from Prometheus.

    nodes["RustFS nodes<br/>no Prometheus endpoint in 1.0.7"] -->|"OTLP push"| collector["OpenTelemetry Collector<br/>prometheus exporter on :8889<br/>send_timestamps on"]
    haproxy["HAProxy<br/>built-in exporter, path /metrics"] -->|"scrape"| prom
    collector -->|"scrape"| prom["Prometheus"]
    prom --> rules["13 recording rules<br/>29 alert rules"]
    prom --> grafana["Grafana dashboard"]
    rules -.->|"routing is yours"| am["Alertmanager<br/>not included"]

    classDef src fill:#ddf4ff,stroke:#0969da,color:#1f2328
    classDef out fill:#dafbe1,stroke:#1a7f37,color:#1f2328
    classDef gap fill:#f6f8fa,stroke:#59636e,color:#1f2328,stroke-dasharray:5 4
    class nodes,haproxy src
    class rules,grafana out
    class am gap
```

Because RustFS pushes OTLP, `up` for the RustFS job describes the Collector, not a node. A dead node
shows up through HAProxy (`haproxy_server_status`) and through stale samples
(`RustFSNodeMetricsStale`). With a `resolvers` section in HAProxy, a stopped container reads as
`MAINT`, so the alerts treat "not UP" as down. The rules, their unit tests and a demo stack are in
[deploy/observability](../deploy/observability/README.md); [MONITORING.md](MONITORING.md) lists what is
not covered, including replica lag and certificate expiry. The thresholds are starting points. Most alerts
were fired in live drills on a four-node cluster; the heal backlog alert only has a unit test.

## Kubernetes

`helm/rustfs-ha` is a copy of the upstream chart at 1.0.7 with this project's changes. Distributed
mode is a StatefulSet. Standalone mode is a Deployment, optionally read-only against another
release's claim and scaled by an HPA. CI runs lint and render checks and installs the chart on a
kind cluster. It has not been installed on any other kind of cluster. See [helm/README.md](../helm/README.md).

## What depends on what

| Component | Needs | Used by |
|-----------|-------|---------|
| `deploy/compose` stacks | official image, `deploy/haproxy` configs | benchmark driver, CI integration test, hardening overrides |
| `deploy/haproxy` | the stack's service names and `/health/ready` | compose stacks, observability rules (backend names) |
| `deploy/encryption` | `gen-certs.sh` output, OpenBao for SSE-S3 | `scripts/pq` tests |
| `scripts/pq` | a running encrypted stack (reads its `.env`, certs and secrets) | none |
| `deploy/observability` | HAProxy Prometheus endpoint, RustFS OTLP export through the Collector | `helm/rustfs-ha/templates/prometheusrule-ha.yaml` (generated from its rules) |
| `helm/rustfs-ha` | upstream chart at 1.0.7, observability rules | Kubernetes users |
| `deploy/hardening`, `scripts/hardening` | `deploy/compose/distributed.yaml`, Docker Compose 2.24 or later | operators who want the profile |
| `deploy/two-site`, `docs/TWO-SITE-REPLICATION.md` | two servers, versioned buckets, a replication user on the standby | failover and failback runbooks |
| `scripts/backup` | a source RustFS, a backup repository, rclone in a container | restore drills |
| `scripts/bench/benchmark.sh` | `deploy/compose` stacks, `hey`, `curl`, `openssl` | old-style comparison runs |
| `bench/harness` | one RustFS container per run, warp and oha in the tools image | results in `bench/results/<host-label>` once imported |
| `deploy/systemd` | upstream's unit file | bare-metal installs |
| `scripts/preflight`, `docs/PREFLIGHT.md` | Docker Compose, `jq`, the pinned image for the write test | checks before the first start, and a gate that starts a stack only on a pass |

## Regenerating the pictures

Eight of the pictures are SVG files in `docs/images/`, one light and one dark version of each, picked
by the browser through `<picture>`. Four of them (mitigations, two-site, monitoring, backup) are shown in README.md rather than on this page. They are generated by `docs/images/src/build.mjs` (run
`node docs/images/src/build.mjs`; it needs Node and nothing else). The other four are Mermaid blocks
in this file, so GitHub draws them in the viewer's theme and they diff as text. To check a Mermaid
block before committing, paste it into the Mermaid live editor or run it through
`npx @mermaid-js/mermaid-cli`.
