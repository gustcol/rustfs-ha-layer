# Roadmap and open work

This is the list of what is planned or still open after 1.0.7-ha.2. It is a working list, not a promise:
the order can change, and an item can be dropped if a test shows it is not worth it. Each item says why it
matters and what "done" would look like.

**Reviews, suggestions and corrections are welcome.** See [Feedback wanted](#feedback-wanted) at the end for
the questions where outside input would help most, and [CONTRIBUTING.md](CONTRIBUTING.md) for how to send it.

## Next version: 1.0.7-ha.3 or the first release on RustFS 1.0.8

### Upstream and images

- [ ] **Track the next RustFS release.** Rerun the whole gate (lint, every integration suite, the kind job,
  the consumer acceptance, power loss and the upgrade test) on it before moving the digest pin.
  Done when the pin moves with a passing gate, or the reasons not to move are written down.
- [ ] **Recheck the published advisories against the new release** with `scripts/consumer/advisories-check.sh`,
  including the STS AssumeRole advisory that is still open on 1.0.7 and mitigated here by a Deny of `sts:*`.
- [ ] **Report upstream what this layer works around**: `/health/ready` answering 200 without write quorum,
  DELETE refused on a full drive, read-only data directories refused, `Vary: Origin` with no
  `Cache-Control` on object GETs, the KMS circuit breaker delay, and keys in logs at debug level.
  Done when each has an upstream issue linked from [Known issues](README.md#known-issues).
- [ ] **Patched image as a CI job.** Today `scripts/consumer/build-patched.sh` runs by hand. A scheduled job
  should rebuild it, prove the RustFS binary is unchanged, scan it and run the consumer acceptance.
- [ ] **HAProxy image findings.** Nine HIGH BusyBox findings without a fix in the pinned HAProxy image.
  Follow the next HAProxy release, or try a distroless or Debian-based HAProxy image with the same tests.

### Tests that are still missing

- [ ] **Versioned buckets in the consumer profile**, including a hard delete of every version of an object
  on a replicated, versioned bucket on both sites (for data-protection requests such as LGPD or GDPR
  erasure). Done when the acceptance script proves nothing of the object is left on either site.
- [ ] **Objects not yet replicated at promotion time.** The two-site runbook should list them before the
  standby is promoted, so the recovery point is known instead of estimated. A drill saw 3 of 586 objects
  (about 4 seconds of writes) in flight.
- [ ] **Encryption of the backup copy**, with a restore drill that proves the copy is unreadable without
  the key and readable with it.
- [ ] **Backup and restore on a cluster with TLS and SSE.** The only drill so far used single-node
  instances without either.
- [ ] **Power loss of a physical host.** The power-loss test cut a virtual machine (25 hard stops, no
  acknowledged object lost, while the control run with durability off lost 979). A cut of real hardware,
  with the drive's own cache in play, has not been done.
- [ ] **A second real host and a WAN** for two-site replication, with latency and loss injected.
- [ ] **Kubernetes beyond kind**: cert-manager and the production Ingress, the PrometheusRule, TLS inside
  the cluster, the encrypted stack and two-site on Kubernetes, and one managed cluster.
- [ ] **Real cloud KMS accounts.** AWS KMS, Azure Key Vault and Google Cloud KMS only ran against
  emulators. The scripts for real accounts exist and have only had a dry run.
- [ ] **Read-only replicas on 1.0.7.** They still need a 1.0.4 image. Retest on each new release.
- [ ] **Proxmox Backup Server as a client** on 1.0.7. It was verified only on an earlier RustFS version.
- [ ] **Kill cycles on the patched image**, which so far ran only on the official image.
- [ ] **The durability start-up check.** The acceptance script skips it because the default log level
  hides the line it looks for. Find a signal that does not depend on the log level.

### Benchmarks

- [ ] **Rerun the MinIO comparison on a quiet host**, alternating the order of the two servers, so host
  load stops favoring one side. The PUT and mixed rows are too noisy today to give a size, only a direction.
- [ ] **Measure the cost of RustFS's extra sync calls on writes** with a durability setting that matches
  MinIO's, to separate the durability cost from everything else.
- [ ] **A distributed comparison** (four nodes, erasure coding, a real network) and the encrypted path at
  the same settings.

### Operations

- [ ] **Hosted CI.** CI currently runs on a Linux host with `tools/ci/run-local.sh` because hosted runners
  were not available. Bring hosted CI back, or add an equivalent pipeline for a self-hosted GitLab.
- [ ] **Explain or fix the log-level filter oddity**: `info,rustfs::storage::access=error` does not behave
  like `warn,rustfs::storage::access=error` for the access log target.
- [ ] **HSM seal without RSA.** The tested YubiHSM 2 has no AES-GCM, so the OpenBao seal uses RSA, which is
  not post-quantum. Track devices and OpenBao seal types that close this.
- [ ] **KMS failover.** Encrypted requests fail for about 31 seconds after a KMS problem, and the layer
  can only give client guidance. Revisit when upstream changes the breaker.

## Feedback wanted

These are the places where a review or a different point of view would help most:

1. **Threat model.** Is anything important missing from [docs/ENCRYPTION.md](docs/ENCRYPTION.md) and
   [docs/CONTAINER-HARDENING.md](docs/CONTAINER-HARDENING.md)? What would you attack first?
2. **The consumer profile.** If you moved an application from MinIO, what did your acceptance list have
   that [docs/CONSUMER-ACCEPTANCE.md](docs/CONSUMER-ACCEPTANCE.md) does not?
3. **Benchmark method.** Are the flags, the intervals and the limits in
   [bench/results/BENCHMARK-MINIO.md](bench/results/BENCHMARK-MINIO.md) fair to both servers? What setup
   would you trust more?
4. **Helm chart.** Is anything in [helm](helm/README.md) surprising or unsafe for your clusters?
5. **Two-site replication.** Is the promotion runbook in
   [docs/TWO-SITE-REPLICATION.md](docs/TWO-SITE-REPLICATION.md) something you would run at 3 a.m.?
6. **Priorities.** Which of the items above would you need first, and which would you drop?

Open an issue with the question number in the title, or comment on an existing one. Reports of wrong
numbers, unclear text and claims that go further than the evidence are as welcome as code.
