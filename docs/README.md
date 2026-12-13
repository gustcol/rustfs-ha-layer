# Documentation

| Document | What it covers |
|----------|----------------|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Diagrams of the topologies, encryption hops, node failure, two sites, backup, hardening and monitoring, and which component depends on which |
| [SCALING.md](SCALING.md) | Scaling RustFS on Kubernetes and Compose, tuning |
| [REPLICA-CONSISTENCY.md](REPLICA-CONSISTENCY.md) | Read-only replicas: 1.0.7 does not start on a read-only data directory, 1.0.4 replicas work with limits |
| [ENCRYPTION.md](ENCRYPTION.md) | TLS with hybrid post-quantum key exchange, SSE with OpenBao Transit, HSM seal |
| [MONITORING.md](MONITORING.md) | Metrics, alert rules and the dashboard for HAProxy-fronted RustFS |
| [PBS-INTEGRATION.md](PBS-INTEGRATION.md) | Proxmox Backup Server with a RustFS bucket as datastore |
| [HA-MITIGATIONS.md](HA-MITIGATIONS.md) | Write canary, seamless HAProxy reload, full-disk reserve, IAM records at rest, forwarded addresses, and the encrypted stack variant, with before and after numbers |
| [KMS-FAILOVER-CLIENT-GUIDANCE.md](KMS-FAILOVER-CLIENT-GUIDANCE.md) | What clients should do about the KMS circuit breaker gap |
| [PORTING-1.0.7.md](PORTING-1.0.7.md) | What changed when the layer moved from the alpha snapshot to 1.0.7 |
| [HISTORY.md](HISTORY.md) | Where the project started and what happened to the alpha-era snapshot |
| [CONTAINER-HARDENING.md](CONTAINER-HARDENING.md) | Container hardening profile: controls, threat model, test results, performance cost, image scans |
| [TWO-SITE-REPLICATION.md](TWO-SITE-REPLICATION.md) | Asynchronous bucket replication between two sites: lag, failures, failover and failback runbooks |
| [EXTERNAL-KMS.md](EXTERNAL-KMS.md) | AWS KMS, Azure Key Vault, Google Cloud KMS or an existing OpenBao or Vault as the root of the key hierarchy, with emulator test results |
| [HSM-YUBIHSM.md](HSM-YUBIHSM.md) | OpenBao sealed by a YubiHSM 2: harness, device run and differences from SoftHSM2 |
| [BACKUP-RESTORE.md](BACKUP-RESTORE.md) | Backup and restore with rclone: procedure, verification, drill results |
| [PREFLIGHT.md](PREFLIGHT.md) | Filesystem and host checks before the first start, the gate for compose stacks, and the alert rules |
| [CONSUMER-PROFILE.md](CONSUMER-PROFILE.md) | Short guide for moving one application from MinIO to RustFS 1.0.7 |
| [CONSUMER-ACCEPTANCE.md](CONSUMER-ACCEPTANCE.md) | The acceptance record behind the consumer guide |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Running the lint checks locally or on a server. The general rules are in [../CONTRIBUTING.md](../CONTRIBUTING.md) |

Not imported yet: the S3 compatibility report.

Component READMEs: [deploy/hardening](../deploy/hardening/README.md),
[deploy/two-site](../deploy/two-site/README.md), [deploy/compose](../deploy/compose/README.md),
[deploy/encryption](../deploy/encryption/README.md),
[deploy/observability](../deploy/observability/README.md), [deploy/systemd](../deploy/systemd/README.md),
[helm](../helm/README.md), [bench/harness](../bench/harness/README.md).
