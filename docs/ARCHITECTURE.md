# Architecture

Every topology here runs the official `rustfs/rustfs:1.0.7` image unchanged. What this repository
adds is around it: the proxy, TLS, key management, monitoring, packaging and tests.

## Topologies

**A. Distributed cluster** (`deploy/compose/distributed.yaml`). Four RustFS nodes form one erasure
set (`RUSTFS_VOLUMES=http://node{0...3}:9000/data/rustfs{0...3}`, four drives per node). HAProxy
balances round robin over all four and takes a node out when `/health/ready` stops answering 200.
Any node serves reads and writes; the cluster keeps serving while it has quorum. HAProxy retries
only when a connection was never established, because a PUT that reached a node may have been
applied.

**B. Read-only replicas** (`readonly.yaml`, plus the cache variants C and D). One writer owns a
volume; several standalone processes mount the same volume read-only, and HAProxy answers 405 to
anything but GET, HEAD and OPTIONS. This does not start on 1.0.7 (see
[REPLICA-CONSISTENCY.md](REPLICA-CONSISTENCY.md)) and is kept for when it does.

**Encrypted variants** (`deploy/encryption`). The same two shapes with TLS everywhere: clients to
HAProxy with a classical, hybrid (X25519MLKEM768) or ML-KEM-only key exchange, HAProxy to RustFS
with certificate and host name verification, and SSE-S3 keys wrapped by OpenBao Transit. Writers
and readers get separate OpenBao roles.

**Kubernetes** (`helm/rustfs-ha`). Distributed mode is a StatefulSet; standalone mode is a
Deployment, optionally read-only against another release's claim and scaled by an HPA.

```mermaid
flowchart LR
  client[S3 client] -->|HTTP or TLS| hap[HAProxy]
  subgraph A[Distributed]
    hap --> n0[node0] & n1[node1] & n2[node2] & n3[node3]
  end
  subgraph B[Read-only replicas]
    hapro[HAProxy, GET/HEAD only] --> r0[replica0] & r1[replica1]
    r0 & r1 -.->|read-only mount| vol[(writer volume)]
    w[writer] --> vol
  end
  n0 & n1 & n2 & n3 -.->|SSE keys| bao[OpenBao Transit]
  n0 & n1 & n2 & n3 -->|OTLP| otel[OTel Collector] --> prom[Prometheus]
  hap -->|/metrics| prom
  prom --> rules[alert rules] & graf[Grafana]
```

## What depends on what

| Component | Needs | Used by |
|-----------|-------|---------|
| `deploy/compose` stacks | official image, `deploy/haproxy` configs | benchmark driver, CI integration test, hardening overrides |
| `deploy/haproxy` | the stack's service names and `/health/ready` | compose stacks, observability rules (backend names) |
| `deploy/encryption` | `gen-certs.sh` output, OpenBao for SSE-S3 | `scripts/pq` tests |
| `scripts/pq` | a running encrypted stack (reads its `.env`, certs and secrets) | none |
| `deploy/observability` | HAProxy Prometheus endpoint, RustFS OTLP export through the Collector | `helm/rustfs-ha/templates/prometheusrule-ha.yaml` (generated from its rules) |
| `helm/rustfs-ha` | upstream chart at 1.0.7, observability rules | Kubernetes users |
| `scripts/bench/benchmark.sh` | `deploy/compose` stacks, `hey`, `curl`, `openssl` | old-style comparison runs |
| `bench/harness` | one RustFS container per run, warp and oha in the tools image | results in `bench/results/<host-label>` |
| `deploy/systemd` | upstream's unit file | bare-metal installs |
| Hardening, backup drill, two-site | TODO(import): described when their branches are imported | |

RustFS 1.0.7 has no Prometheus scrape endpoint of its own. It pushes OTLP, and the Collector
exposes the Prometheus side, which is why the alert rules depend on the Collector being there.
