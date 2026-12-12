# Documentation

| Document | What it covers |
|----------|----------------|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Topologies and which component depends on which |
| [SCALING.md](SCALING.md) | Scaling RustFS on Kubernetes and Compose, tuning |
| [REPLICA-CONSISTENCY.md](REPLICA-CONSISTENCY.md) | Read-only replicas on 1.0.7: why they do not start, what the options are |
| [ENCRYPTION.md](ENCRYPTION.md) | TLS with hybrid post-quantum key exchange, SSE with OpenBao Transit, HSM seal |
| [MONITORING.md](MONITORING.md) | Metrics, alert rules and the dashboard for HAProxy-fronted RustFS |
| [PBS-INTEGRATION.md](PBS-INTEGRATION.md) | Proxmox Backup Server with a RustFS bucket as datastore |
| [PORTING-1.0.7.md](PORTING-1.0.7.md) | What changed when the layer moved from the alpha snapshot to 1.0.7 |
| [HISTORY.md](HISTORY.md) | Where the project started and what the historical branch holds |
| CONTAINER-HARDENING.md | TODO(import): from `container-hardening` |
| BACKUP-RESTORE.md | TODO(import): from `backup-drill` |
| TWO-SITE-REPLICATION.md | TODO(import): from `two-site-replication` |
| S3-COMPATIBILITY.md | TODO(import): S3 compatibility report |

Component READMEs: [deploy/compose](../deploy/compose/README.md),
[deploy/encryption](../deploy/encryption/README.md),
[deploy/observability](../deploy/observability/README.md), [deploy/systemd](../deploy/systemd/README.md),
[helm](../helm/README.md), [bench/harness](../bench/harness/README.md).
