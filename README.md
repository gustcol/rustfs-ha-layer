# rustfs-ha

Deployment, verification and documentation files for running [RustFS](https://github.com/rustfs/rustfs)
1.0.7 in highly available setups: HAProxy in front of a distributed cluster, TLS with post-quantum
key exchange, KMS-backed encryption, container hardening, backup and restore, two-site replication,
monitoring and a performance harness. It contains no RustFS source code and deploys the official
upstream image, `rustfs/rustfs:1.0.7` pinned by digest, without modifying it.

This is an unofficial, independent project. It is not affiliated with or endorsed by the RustFS
project or RustFS, Inc. Problems with the RustFS server belong upstream; see [SECURITY.md](SECURITY.md).

## Status

"Tested" means a check in this repository exercises it (see [CI](.github/workflows/ci.yml)).
"Experimental" means the files exist and pass static checks, but the behavior has not been verified
end to end. "Documented only" means there is a write-up and nothing to run yet.

| Component | Status | Where | Notes |
|-----------|--------|-------|-------|
| Distributed cluster behind HAProxy (4 nodes, erasure coded) | tested | [deploy/compose](deploy/compose/README.md) | CI starts the stack with the official image and runs an S3 smoke test through HAProxy |
| Read-only replicas (writer plus read-only readers, with or without caches) | documented only | [docs/REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md) | RustFS 1.0.7 does not start on a read-only data directory; the stacks are kept for when it does |
| Helm chart `rustfs-ha` (derived from upstream's chart) | experimental | [helm](helm/README.md) | lint and render checks only, not installed on a cluster in CI |
| TLS with hybrid post-quantum key exchange on every hop, SSE through OpenBao Transit | experimental | [docs/ENCRYPTION.md](docs/ENCRYPTION.md) | static checks in CI; the runtime tests in `scripts/pq` need a running stack and are run by hand (section 11 of the doc lists each claim and its test) |
| HSM-sealed OpenBao | experimental | [docs/ENCRYPTION.md](docs/ENCRYPTION.md) | tested with SoftHSM2 only; the YubiHSM 2 procedure is documented, not executed |
| Monitoring: alert rules, Grafana dashboard, PrometheusRule | tested | [docs/MONITORING.md](docs/MONITORING.md) | promtool unit tests in CI; alerts were also triggered live in the demo stack (see its README) |
| Container hardening | documented only | | TODO(import): `container-hardening` has no commits yet |
| Backup and restore drill | documented only | | TODO(import): `backup-drill` has no commits yet |
| Two-site replication | documented only | | TODO(import): `two-site-replication` has no commits yet |
| Performance harness | experimental | [bench/harness](bench/harness/README.md) | TODO(import): a baseline run is in progress and not imported; results will be published per host label under `bench/results/` |
| S3 compatibility report | documented only | | TODO(import): report not imported yet |
| Proxmox Backup Server as a client | documented only | [docs/PBS-INTEGRATION.md](docs/PBS-INTEGRATION.md) | verified on an earlier RustFS version, not on 1.0.7 |

No performance numbers are published here until the harness results are imported.

## Quick start: distributed cluster

Needs Docker with Compose v2, `openssl` and `curl` 7.75 or newer. Ports bind to 127.0.0.1.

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
pointless for availability; for real deployments give every node its own host and every drive its
own disk.

To run the same check CI runs: `make integration`.

## Documentation

Start at [docs/README.md](docs/README.md). The main pages:

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): topologies and how the components depend on each other
- [docs/SCALING.md](docs/SCALING.md): scaling and tuning
- [docs/REPLICA-CONSISTENCY.md](docs/REPLICA-CONSISTENCY.md): why read-only replicas do not work on 1.0.7
- [docs/MONITORING.md](docs/MONITORING.md): metrics, alerts and dashboard
- [docs/PORTING-1.0.7.md](docs/PORTING-1.0.7.md): what changed when the layer moved to 1.0.7
- [docs/HISTORY.md](docs/HISTORY.md): where this started

## History

The project began as a copy of an alpha-era RustFS snapshot with a benchmark study comparing
read-only replicas with a distributed cluster. That snapshot carries known upstream advisories and
is not suitable for real data. It is kept, clearly labeled, on a separate historical branch; see
[docs/HISTORY.md](docs/HISTORY.md).

## Working on this repository

Most files are imported from working branches by `tools/import-layer.sh`; see
[CONTRIBUTING.md](CONTRIBUTING.md) for how that works and how to run the checks (`make check`).

## License

Apache License 2.0, see [LICENSE](LICENSE). Files derived from upstream RustFS are listed in
[NOTICE](NOTICE).
