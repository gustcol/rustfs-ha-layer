# Documentation

| Document | What it covers |
|----------|----------------|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Diagrams of the topologies, encryption hops, node failure, two sites, backup, hardening and monitoring, and which component depends on which |
| [SCALING.md](SCALING.md) | Scaling RustFS on Kubernetes and Compose, tuning |
| [REPLICA-CONSISTENCY.md](REPLICA-CONSISTENCY.md) | Read-only replicas: 1.0.7 does not start on a read-only data directory, 1.0.4 replicas work with limits |
| [ENCRYPTION.md](ENCRYPTION.md) | TLS with hybrid post-quantum key exchange, SSE with OpenBao Transit, HSM seal |
| [MONITORING.md](MONITORING.md) | Metrics, alert rules and the dashboard for HAProxy-fronted RustFS |
| [PBS-INTEGRATION.md](PBS-INTEGRATION.md) | Proxmox Backup Server with a RustFS bucket as datastore |
| [PORTING-1.0.7.md](PORTING-1.0.7.md) | What changed when the layer moved from the alpha snapshot to 1.0.7 |
| [HISTORY.md](HISTORY.md) | Where the project started and what the historical branch holds |
| [CONTAINER-HARDENING.md](CONTAINER-HARDENING.md) | Container hardening profile: controls, threat model, test results, performance cost, image scans |
| [TWO-SITE-REPLICATION.md](TWO-SITE-REPLICATION.md) | Asynchronous bucket replication between two sites: lag, failures, failover and failback runbooks |

Not imported yet: the backup and restore write-up (the scripts are in
[scripts/backup](../scripts/backup/backup.sh)) and the S3 compatibility report.

Component READMEs: [deploy/hardening](../deploy/hardening/README.md),
[deploy/two-site](../deploy/two-site/README.md), [deploy/compose](../deploy/compose/README.md),
[deploy/encryption](../deploy/encryption/README.md),
[deploy/observability](../deploy/observability/README.md), [deploy/systemd](../deploy/systemd/README.md),
[helm](../helm/README.md), [bench/harness](../bench/harness/README.md).
