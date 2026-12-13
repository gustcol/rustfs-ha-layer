# Two-site profile: asynchronous bucket replication

This directory runs RustFS 1.0.7 (official `rustfs/rustfs:1.0.7` image) as two
independent single-node sites on two servers and replicates one versioned
bucket from site A to site B (or both ways, in the active-active variant). It
also holds the scripts that were used to measure lag, recovery point, catch-up
after failures, and failover and failback.

The write-up with the measured numbers and the runbooks is in
[`docs/TWO-SITE-REPLICATION.md`](../../docs/TWO-SITE-REPLICATION.md). Read it
first; this file only describes the files and how to run them.

## What is here

| Path | Purpose |
| --- | --- |
| `compose.site-a.yml`, `compose.site-b.yml` | One RustFS container per site: TLS on, console off, non-root, `no-new-privileges`, a confined AppArmor profile, all capabilities dropped, CPU and memory limits, S3 port published on one LAN address only. |
| `compose.kms-a.yml`, `compose.kms-b.yml` | Optional overlays that add one throwaway OpenBao (Transit) per site as that site's KMS, for the SSE tests. Test only. |
| `apparmor/rustfs-hardening-default` | Stock Docker profile plus a `unix,` rule, for hosts whose AppArmor 4 denies the unix sockets the runtime creates. Copied from the container-hardening work. |
| `monitoring/canary.py`, `monitoring/replication-alerts.yml` | Replication lag probe (canary object timed on the standby, plus the primary's own view of the target) and Prometheus alert rules for its output. |
| `policies/replication-target.json` | IAM policy for the replication user on the destination site. |
| `policies/app-readwrite.json` | Example application policy, used to show that IAM is not replicated. |
| `scripts/gen-tls.sh` | Private CA and one ECDSA P-256 leaf certificate per site. |
| `scripts/deploy.sh` | Copies files to both servers, creates credentials (including a per-site IAM master key) and volumes, starts both sites and both relays (`up`), or removes everything (`down`). |
| `scripts/server/*.sh` | Run on the servers: prepare a site, control the container, control the relay, sample CPU and network, clean up. |
| `scripts/relay.py` | Plain TCP relay that forms the inter-site link, so the link can be cut and restored in a test. |
| `scripts/s3tool.py` | Standard-library SigV4 client for S3 and the admin API, plus the measurement helpers (lag, verify, compare, split-brain). |
| `scripts/t*.sh` | One script per test (see below). |
| `scripts/leastpriv.py` | Removes one IAM action at a time to find what the replication user needs. |

## Network layout

```
 server A                                              server B
 +---------------------------+                         +---------------------------+
 | rustfs container A        |                         | rustfs container B        |
 |  S3 :9000 (TLS)           |                         |  S3 :9000 (TLS)           |
 +----+----------------+-----+                         +-----+---------------+-----+
      | published on   | replication client                  | published on  | replication client
      | LAN_IP_A:39400 | -> bridge gateway :39421            | LAN_IP_B:39400| -> bridge gateway :39422
      |                v                                     |               v
      |         relay (host process)                         |        relay (host process)
      |                +----------------- LAN --------------->|               |
      |<---------------------------------- LAN ---------------+---------------+
```

* Each S3 endpoint is bound to that server's LAN address on one high port.
  Nothing binds `0.0.0.0`. TLS uses a private CA that is generated for the
  test. Credentials are generated on the servers into mode 600 files.
* The replication client in a container reaches the other site through a small
  relay process listening on the Docker bridge gateway of the test network. The
  relay copies bytes and does not terminate TLS, so RustFS still verifies the
  other site's certificate. Stopping the relay is how the tests cut the link.
* No SSH tunnel is involved in the data path. If you can keep both endpoints on
  loopback and connect the sites with SSH forwards, do that and drop the TLS and
  LAN binding; the replication settings do not change. In the test setup the
  servers had no passwordless SSH between them and the workstation was far away
  (about 190 ms round trip), so a tunnel through the workstation would have
  dominated every lag measurement.

## Running it

Everything is driven from a workstation with `bash`, `ssh`, `tar`, `openssl`
and `python3`. The servers need Docker with Compose v2, `python3`, `openssl`
and the image `rustfs/rustfs:1.0.7` (pinned by digest) and `alpine:3.23` already present (the
scripts never pull).

```bash
export HOST_A=<ssh destination of server A>   # also the test driver
export HOST_B=<ssh destination of server B>
export LAN_IP_A=<LAN address of server A> LAN_IP_B=<LAN address of server B>
export REMOTE_DIR=rustfsha-twosite            # directory under $HOME on both servers
export RESULTS_LOCAL=./results TLS_LOCAL=./tls-out

# AppArmor: containers run under rustfs-hardening-default (apparmor/), which deploy.sh
# loads on each host. To use another confined profile, set APPARMOR_PROFILE_A/_B to
# its name (it must already be loaded). Never use unconfined.
# Image: pinned by digest; override with RUSTFS_IMAGE.

scripts/deploy.sh up
scripts/t1_setup.sh a2b          # versioned buckets, destination user, target, rule, target check
scripts/t2_correctness.sh
scripts/t3_lag.sh
...
scripts/deploy.sh down           # removes containers, volumes, network, credentials, directories
```

Ports in use: `39400` (S3 on each server's LAN address), `39421` and `39422`
(relays on the bridge gateway). Override with `S3_PORT`, `RELAY_PORT_A`,
`RELAY_PORT_B` and `RELAY_GW` if they collide with something on your hosts. The
test network uses `172.30.200.0/24`; change `RELAY_SUBNET` and `RELAY_GATEWAY`
if that range is taken.

## Tests

| Script | What it does |
| --- | --- |
| `iam-sync.py`, `t10_iam_sync.sh` | Copies IAM (users, groups, service accounts, policies, mappings) and bucket settings from A to B idempotently, compares them, and tests promotion after a sync. |
| `t11_sse.sh`, `t11b_object_lock.sh` | SSE-S3, SSE-KMS (one KMS per site) and SSE-C replication; Object Lock retention and legal hold. |
| `t12_contention.sh` | Lag versus CPU contention on the standby. |
| `t3r_lag_repeat.sh`, `t56r_outage_repeat.sh`, `t7r_kill_repeat.sh` | The lag, link-cut, standby-stop and kill tests repeated, with host load recorded per run. |
| `t0_tooling_probe.sh` | Records which `mc` commands work against the RustFS API. |
| `t1_setup.sh a2b\|both` | Buckets, destination user, remote target, rule, `replication-check`, smoke test. `both` wires B to A as well. |
| `t1b_least_privilege.sh` | Removes one IAM action at a time and replicates a small workload. |
| `t2_correctness.sh` | Sizes from 1 KB to 100 MB multipart, metadata, tags, overwrites, delete markers, version deletes, awkward key names. |
| `t3_lag.sh` | Lag from PUT acknowledgement on A to readable on B: paced small, 10 MB, 100 MB, and bursts. |
| `t4_backfill.sh` | Existing objects: scanner only versus `ExistingObjectReplication` plus resync. |
| `t5_link_failure.sh` | Cuts the relay for a few minutes while A takes writes. |
| `t6_site_b_failure.sh` | Stops B for a few minutes while A takes writes. |
| `t7_disaster.sh` | `docker kill` of A during a write loop, recovery point, promotion of B, A returns, failback. |
| `t7b_split_brain.sh` | Active-active: both directions cut, same keys written on both sides, link restored. |
| `t8_mass_delete.sh` | Mass delete on A, what B does, restore, permanent deletes, and a rule that does not replicate deletes. |
| `t9_resources.sh` | CPU, memory and network of both containers during bursts. |

Each script writes its evidence (JSON, CSV) under `$RESULTS_LOCAL`. The
manifests (key, version id, SHA-256, size, ack time) are kept under
`manifests/` on the driver server. Run `shellcheck -x scripts/*.sh scripts/server/*.sh`
before changing anything.

## Safety notes

* Every container, volume and network is prefixed `rustfsha-twosite` and the
  Compose project name is fixed, so `deploy.sh down` cannot touch anything else.
* The scripts never run `docker system prune`, `docker volume prune`, any storage-pool
  command, or anything that changes the firewall, routing or the Docker daemon.
* The test certificates are valid for seven days and the CA key stays on the
  workstation.
