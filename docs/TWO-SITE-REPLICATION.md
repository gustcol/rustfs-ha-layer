# Two-site asynchronous bucket replication (RustFS 1.0.7)

This page describes a two-site profile for RustFS 1.0.7 (the official
`rustfs/rustfs:1.0.7` image): one primary site, one standby site on another
server, and asynchronous bucket replication from the primary to the standby. It
includes the failover and failback runbooks and the numbers measured while
testing them.

Every claim below comes from a test that was run for this profile, with the
scripts in [`deploy/two-site/`](../deploy/two-site/README.md).
Where something was read from the source or from an upstream issue and not
tested, the text says so.

## Summary

* Replication is asynchronous. A write is acknowledged by the primary before the
  standby has it. After a hard kill of the primary during a sequential write
  loop, 3 of 586 acknowledged writes (the last 0.3 to 1.5 seconds) were missing
  on the standby. Plan for a recovery point of a few seconds, not zero.
* Lag from the primary's acknowledgement to the object being readable on the
  standby, on two servers on one LAN: median 25 ms for 1 KB objects written once
  a second, 160 ms for 10 MB, about 1.1 s for 100 MB. A burst of 2,000 small
  objects drained in about 1.7 seconds after the last acknowledgement in one run
  and 0.1 seconds in another. In one run on a busy standby the same burst took
  38 seconds to drain (see [Lag](#lag)).
* After a link outage of three minutes the standby caught up by itself in 35
  seconds. After the standby was stopped for three minutes it needed about two
  minutes to start catching up and 140 seconds to finish. Nothing was lost or
  stuck in either case. Repeats were slower with defaults on a busy standby: up
to about 6 minutes after a one-minute standby stop, and 10 seconds or less with
`RUSTFS_SCANNER_CYCLE=10`.
* Do not stretch one cluster over two hosts: a host loss then stops writes (see
  [Why not one cluster across two hosts](#why-not-one-cluster-across-two-hosts)).
  This document tests two independent sites instead.
* Failover is a client change plus the application user on the standby. IAM
  users and policies are not part of bucket replication; `iam-sync.py` copies
  them (see [IAM and bucket settings](#iam-and-bucket-settings)), and after a
  sync the application credentials work on the standby at once. The scripted
  promotion took about 4 seconds, most of it creating the user.
* Failback works with the same mechanism in the other direction: the old
  primary drained its unreplicated tail by itself 34 seconds after it was
  restarted, and a reverse rule with a resync brought it level with the standby
  in 18 seconds for 1,529 versions.
* Active-active works but resolves conflicts by last writer wins on the
  modification time. No version was lost in the split-brain test.
* Versioning makes a mass delete recoverable, but a permanent delete of a
  version replicates and is not.
* In 1.0.7 the replication user on the destination needs `s3:DeleteObjectVersion`
  even to replicate delete markers (upstream issue 10297).

## Why not one cluster across two hosts

A single erasure-coded cluster stretched over two hosts (for example two nodes
on each host) does not keep accepting writes when one host is lost. The fix is
the topology, not a setting.

The math, for one erasure set of N drives split evenly over two hosts, with D
data shards and P parity shards (D + P = N). Reads need D shards. Writes need D
shards, and D + 1 when D equals P. This is the rule in the 1.0.7 source:
`write_quorum` is `data_drives + 1` when `data_drives == parity_drives`, else
`data_drives` (`crates/ecstore/src/set_disk/mod.rs:4336`,
`crates/ecstore/src/set_disk/metadata.rs:561`, and `default_write_quorum` in
`crates/ecstore/src/set_disk/core/metadata_quorum.rs:359`), and the read quorum
is `n - parity` (`metadata.rs:325`). Bucket-level operations such as listing
buckets use a majority, `disks.len() / 2 + 1`
(`crates/ecstore/src/set_disk/ops/bucket.rs:157`), which half of the drives
does not reach either. Losing a host leaves N / 2 drives:

| Layout | Drives left after a host loss | Needed to read | Needed to write |
| --- | ---: | ---: | ---: |
| 16 drives, 8 + 8 | 8 | 8 | 9 |
| 4 drives, 2 + 2 | 2 | 2 | 3 |

Reads can survive; writes cannot, because with an even split the drives left
are exactly D, one short of the write quorum. The 2 + 2 case was measured in the
acceptance runs of this project: with two of four nodes down, writes failed. You
cannot raise parity to get around it: the write layout check rejects a parity
count above the data count (`parity_drives <= data_drives`,
`crates/ecstore/src/set_disk/mod.rs:4334`), so 8 + 8 is the most parity an
even-split set can have.

Recommended two-host design: the one this document tests. Each host runs an
independent cluster (or single node), and bucket replication copies objects
from the primary to the standby. A host loss then costs no write availability on
the surviving site, at the price of an asynchronous copy:

* Recovery point: the replication lag at the moment of failure. Measured: about
  2 seconds of writes on a moderately loaded standby, and up to 15 seconds when
  the standby's server was overloaded (see [Recovery point](#recovery-point)).
* Recovery time: the scripted switch of the application user and the client
  endpoint took about 4 seconds (see [Promotion](#promotion)); detection and DNS
  or load balancer changes come on top and were not measured.

Alternative, not tested: a third small host holding an extra drive set, so the
cluster spans three failure domains. With the drives spread evenly over three
hosts and parity at least one third of them, losing any one host leaves two
thirds of the drives, which is enough for both read and write quorum. This keeps
writes available with no data loss at the point of failure (the writes are
synchronous), but it needs a low-latency link between all three hosts, and a
second host loss is not survived. It has not been built or measured here.

## Architecture

```
 primary site                                 standby site
 +--------------------------+                 +--------------------------+
 | RustFS, one node         |  async bucket   | RustFS, one node         |
 | versioned bucket         | --------------> | versioned bucket         |
 | rule + remote target     |  replication    | replication user (least  |
 +--------------------------+  over TLS       | privilege)               |
                                              +--------------------------+
```

Each site is an independent single-node, single-drive RustFS. The sites share
nothing: no common identity store, no common KMS, no common configuration. The
primary holds a remote target (the standby's endpoint and the replication user's
credentials) and a replication rule that names that target. The replication
workers on the primary push each new version, delete marker and version delete
to the standby with the S3 API.

For active-active the same is done in both directions with two rules and two
targets.

Test setup: two servers on one LAN with sub-millisecond latency, both shared and
heavily loaded by other work during the tests. Each container was limited to 2
CPUs and 2 GiB of memory, ran as a non-root user with all capabilities dropped
and `no-new-privileges`, with TLS on (private CA, ECDSA P-256) and the S3 port
published on one LAN address only. The replication client reached the other site
through a small TCP relay process on the bridge gateway of the local container
network, which passed the TLS bytes through. Stopping the relay was the
"link failure" in the tests. No workstation, SSH tunnel or other proxy was in
the replication or measurement path, and all timings come from one client on one
server, so no clock synchronization is involved. A different connection method
(for example an SSH forward between loopback endpoints) does not change any
replication setting; it only replaces the relay and the TLS settings.

On a host whose AppArmor 4 and kernel mediate unix sockets, the stock Docker
profile denied the sockets the RustFS runtime creates at startup (the container
exited with `failed to create UnixStream ... Permission denied`). The compose
files therefore run every container under `rustfs-hardening-default`, which is
the stock Docker profile plus a `unix,` rule (in `apparmor/`, loaded by
`deploy.sh`). Override the name with `APPARMOR_PROFILE_A` and `_B` if you use
another confined profile. Do not run it unconfined. The image is pinned by
digest (`RUSTFS_IMAGE` overrides it). Check `docker logs` if a container exits
right after start.

### IAM master key

Without `RUSTFS_IAM_MASTER_KEY`, RustFS stores the IAM records (user secret keys,
policies, mappings) on the data drives in clear text; the key is the only thing
that makes it encrypt them (`crates/iam/src/keyring.rs`, `crates/iam/src/store/object.rs`
in the 1.0.7 source). `prepare-site.sh` therefore generates one random key per
site (`creds/<site>-iam.key`, mode 600) and copies it into the site's TLS volume
(mode 400, owned by the container user). The compose files start RustFS through
a small `sh` wrapper that reads the key from that volume and exports it for the
RustFS process only, then runs the image's own entrypoint. The key is not in the
container environment, so it does not show in `docker inspect`; the wrapper
refuses to start if the key file is missing. The image is not modified.

Each site has its own key, and the IAM sync does not depend on it: the export
the sync reads is decrypted by the primary, and the import is encrypted again
with the standby's key. Back up both key files with the other credentials. A
site that loses its key cannot read its IAM records. Records written before the
key was set are encrypted when they are next read (upstream rewrites them
lazily).

Checked on a fresh pair of sites, by searching the data volumes of each site
for the known secret key of the application user (and of the replication user on
the standby) with `grep -rlF`:

| Secret searched | Without the key | With the key |
| --- | ---: | ---: |
| Application user, on the primary | 1 file | 0 files |
| Application user, on the standby after the sync | 1 file | 0 files |
| Replication user, on the standby | 1 file | 0 files |

With the key in place the IAM sync ran as before (differences found, applied,
none left; the application user got 403 on the standby before the sync and wrote
to it right after; two further `apply` runs changed nothing), and after a
restart of the primary the application user still worked.

### Secrets in the container configuration

Nothing secret is part of the container configuration. The same helper that
copies the IAM master key into the site's TLS volume also writes the root access
key and secret key there (`root-access-key`, `root-secret-key`, mode 400), and
the compose files point `RUSTFS_ACCESS_KEY_FILE` and `RUSTFS_SECRET_KEY_FILE`
at them; the image's entrypoint reads those files. The Vault token for the
test KMS goes the same way (`RUSTFS_KMS_VAULT_TOKEN_FILE`). `docker inspect` on
both sites showed no match for the root secret, the IAM key or the token. The
throwaway OpenBao containers still carry their dev root token in their own
environment; they exist only for the SSE tests.

The IAM key wrapper is the one the base compose stacks use
(`scripts/server/iam-key-entrypoint.sh`, bind-mounted read-only from the host so the server process cannot rewrite it): it trims
the key, refuses to start on an empty or whitespace-only file or on a key shorter
than 32 characters, and treats extra lines as previous keys for rotation. It was
tested with 40 spaces, an empty file, a short key, a padded key and a rotation
file; the whitespace and short cases fail closed, and a site restarted with a
blanked key file exited instead of writing users in clear.

Forwarding headers: the nodes run with `RUSTFS_TRUSTED_PROXY_IMPLEMENTATION=legacy`
and `RUSTFS_TRUSTED_PROXY_NETWORKS=127.0.0.1,::1`, so `X-Forwarded-For` from a
private address is not trusted. The inter-site relay is a plain TCP relay that
adds no headers and logs no requests, and the stack has no HTTP proxy, so no
proxy address is trusted and no query strings (presigned signatures) are logged
by the stack. Add the address of your own proxy if you put one in front, and
keep its access log free of query strings.

TLS: probing both listeners with TLS 1.2 and the CBC suites
`ECDHE-RSA-AES128-SHA`, `ECDHE-ECDSA-AES128-SHA`, `AES128-SHA` and
`ECDHE-ECDSA-AES256-SHA384` ended in a handshake failure each time. A default
TLS 1.2 handshake chose `ECDHE-ECDSA-AES256-GCM-SHA384`.

## Prerequisites

* Versioning enabled on the source and the destination bucket. Per the source, rule creation
  is refused otherwise, and the target check reports it.
* A destination user with a policy (see below). Bucket replication does not use
  the root credentials and does not copy users.
* The destination endpoint reachable from the source container. Private
  addresses are accepted; loopback is refused unless
  `RUSTFS_REPLICATION_ALLOW_LOOPBACK_TARGET=true`.
* TLS: the remote target can carry a PEM CA (`caCertPem`) so the source verifies
  the destination with a private CA. `skipTlsVerify` exists; do not use it.
* The same time on both hosts if you use active-active: conflicts are decided by
  modification time.
* The image: 1.0.7 as published. No change was made to it.

## Setup steps

All requests below were run against `/rustfs/admin/v3` (plain JSON) and the S3
API, signed with SigV4. The scripts wrap them (`deploy/two-site/scripts/t1_setup.sh`).

1. Create the bucket on both sites and enable versioning
   (`PUT /bucket`, `PUT /bucket?versioning`).
2. On the destination, create the replication policy and user:
   `PUT /rustfs/admin/v3/add-canned-policy?name=...` with the policy JSON,
   `PUT /rustfs/admin/v3/add-user?accessKey=...` with
   `{"secretKey":"...","status":"enabled"}`, and
   `PUT /rustfs/admin/v3/set-user-or-group-policy?policyName=...&userOrGroup=...&isGroup=false`.
3. On the source, register the target:
   `PUT /rustfs/admin/v3/set-remote-target?bucket=B` with
   `{"sourcebucket","endpoint":"host:port","credentials":{"accessKey","secretKey"},"targetbucket","secure":true,"type":"replication","region","caCertPem"}`.
   The endpoint has no scheme. The reply is a JSON string with the ARN.
4. On the source, set the rule with `PUT /bucket?replication`, using the ARN as
   both `Role` and `Destination.Bucket`, `Priority`, `DeleteMarkerReplication`
   and `DeleteReplication` enabled, and `ExistingObjectReplication` if you want
   backfill (see [Backfill](#backfill)).
5. Check the target with `GET /bucket?replication-check`. This is not read-only:
   it writes and removes probe objects on the destination. In the test every
   phase (bucket, versioning, object lock, put, version fidelity, SSE-C
   passthrough, delete marker, version delete, cleanup) reported OK.

### Replication user policy

The scripts ship `policies/replication-target.json`. To find what is actually
needed, each action was removed in turn and a workload (single PUT, multipart
PUT of 20 MB, tag update, delete marker, version delete) was replicated.

| Removed action | Result |
| --- | --- |
| `s3:GetBucketVersioning` | target registration check fails (`target bucket versioning check failed: access denied`); objects still replicated once the target existed |
| `s3:ListBucket` | check fails (`target bucket check failed`); objects still replicated |
| `s3:PutObject` | replication fails |
| `s3:ReplicateObject` | replication fails (`s3:ReplicateObject permissions missing for replication user`) |
| `s3:ReplicateDelete` | delete markers and version deletes fail |
| `s3:DeleteObjectVersion` | delete markers and version deletes fail (see issue 10297) |
| `s3:GetObjectVersion` | workload failed |
| `s3:ListBucketVersions` | the target check fails; the workload passed |
| `s3:GetBucketLocation`, `s3:GetBucketObjectLockConfiguration`, `s3:ListBucketMultipartUploads`, `s3:GetObject`, tagging, retention and legal-hold actions, multipart abort and list, `s3:ReplicateTags`, `s3:DeleteObject` | no effect on this workload |

Practical minimum for this workload: `s3:GetBucketVersioning`, `s3:ListBucket`,
`s3:ListBucketVersions`, `s3:GetObjectVersion`, `s3:PutObject`,
`s3:ReplicateObject`, `s3:ReplicateDelete`, `s3:DeleteObjectVersion`,
scoped to the bucket and its objects. The test workload did not use Object Lock
or SSE-KMS; if you use them, keep the retention and legal-hold actions and read
the encryption notes in the upstream site replication documentation. The error
text reported by the check names the wrong action in some cases (removing
`s3:ListBucketVersions` produced a `ReplicateObject` message), so test any
reduced policy with the check and a real workload.

## What is and is not replicated (as tested)

Tested with the source on the primary and a comparison of every version on both
sites, including SHA-256 of the content:

| Item | Result |
| --- | --- |
| Objects 1 KB, 100 KB, 1 MB, 10 MB, 100 MB (multipart, 7 parts) | replicated, same version id, same content |
| Content type and user metadata | replicated |
| Tags at upload and a later tag update on an existing version | replicated |
| Overwrites (three versions of one key) | all versions replicated, same version ids |
| Delete marker (DELETE without version id) | replicated with the same version id |
| Permanent delete of one version | replicated (the version disappears on the standby too) |
| Removal of a delete marker | replicated |
| Keys with spaces, non-ASCII characters, `+`, `&`, `=` and a literal `%20` | replicated |
| Replication status | source: `x-amz-replication-status: COMPLETED`; standby: `REPLICA`; delete markers return 405 on HEAD, so their status is not visible there |
| IAM users and policies | not replicated; see [IAM and bucket settings](#iam-and-bucket-settings) |
| SSE-S3, SSE-KMS (named key, no key id, bucket default) | replicated, readable on the standby with identical content. Each site had its own KMS (one OpenBao Transit per site); the standby re-encrypted SSE-KMS objects with its own key (`site-key-b`), so the two sites share no key material |
| SSE-C | replicated; the standby needs the customer key to read it (HTTP 400 without it). The source shows no replication status header for SSE-C objects |
| Object Lock retention (governance, compliance), legal hold, bucket default retention | replicated, including later changes (retention extended, hold set and cleared) within 45 s. Compliance and governance deletes without bypass were refused on the primary; a governance delete with bypass replicated |
| Object Lock source, destination bucket without Object Lock | refused by the target check (`target bucket is not object lock enabled`); locked objects then stay `FAILED`. Create both buckets with Object Lock |
| Existing objects | only with a resync or the scanner, see [Backfill](#backfill) |

With the standby's KMS paused (`docker pause`), new objects of every SSE type
except SSE-C stayed `PENDING` or `FAILED` on the primary; writes to the primary
were not affected. After the KMS returned, all 18 objects reached the standby
(14 `COMPLETED`, 4 SSE-C without a status header). That took 150 s in the first
run; in the repeat, 11 of 18 were there after 150 s and all 18 about 7 minutes
after the KMS returned, so budget minutes.

Not tested: objects larger than 100 MB, lifecycle rules acting on replicated
objects. Bucket configuration other than the replication rule (lifecycle, CORS,
tags, policies, notifications) is not replicated by bucket replication.

## IAM and bucket settings

Bucket replication copies objects only. Users, groups, service accounts, policies
and policy mappings stay on the site where they were created, and so do the
bucket settings other than the replication rule (lifecycle, CORS, tags, policy,
default encryption, Object Lock configuration). Without a sync, the application
credentials got HTTP 403 on the standby right after promotion.

`iam-sync.py` closes the gap from the primary to the standby (`iam plan`,
`iam apply`, `buckets plan`, `buckets apply`, or `all`). Run it on a schedule, and
as a step before a planned switchover. What it relies on, as tested on 1.0.7:

* The IAM export (`export-iam`) is the only way to read user secret keys back,
  because the admin API cannot create a user without one. Everything else
  (`list-users`, `user-info`, `list-service-accounts`, `info-service-account`)
  never returns a secret. The export is as sensitive as the root credential. The
  tool keeps it in memory, never prints it and never writes it to disk; it
  compares secrets as SHA-256 digests.
* The standby gets the import (`import-iam-v2`). Items that exist only on the
  standby, such as the replication user, are reported and left alone. Service
  accounts with caller-chosen keys were carried over and worked on the standby;
  OIDC and LDAP identities were not tested.
* Bucket settings are compared per bucket and applied with the normal S3 calls.
  Object Lock cannot be switched on for an existing bucket, so a difference there
  is a warning that asks for the bucket to be recreated. A missing bucket is
  created with versioning and Object Lock as on the primary.

Measured (`t10_iam_sync.sh`): `plan` listed the differences and changed nothing;
`apply` finished in 0.5 s for a small setup and the second `plan` showed none.
After the sync the unchanged application user and a service account both wrote
to the standby at once. A policy changed on the primary showed up as one
difference, one `apply` fixed it, and a second `apply` changed nothing.

## Lag

Method: a client on the primary's server PUTs, records the time of the
acknowledgement, and polls the standby (HEAD for the exact key and version id,
or a list sweep during bursts) until the object is there. The standby was polled
over the LAN from the same host, so both timestamps use one clock. List sweeps
took about 30 to 70 ms each, which is the resolution of the burst numbers.

| Workload | n | p50 | p90 | p99 | max |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 KB, one per second | 100 | 25 ms | 216 ms | 1.53 s | 1.86 s |
| 10 MB, one every 2 s | 20 | 159 ms | 292 ms | 491 ms | 522 ms |
| 100 MB multipart, one every 5 s | 8 | 1.07 s | 1.19 s | 1.24 s | 1.24 s |
| burst 2,000 x 1 KB, 16 writers (636 puts/s) | 2,000 | 721 ms | 1.45 s | 1.95 s | 2.40 s |
| burst 300 x 1 MB, 8 writers (26 puts/s) | 300 | 178 ms | 375 ms | 715 ms | 843 ms |

The status header on the primary reached `COMPLETED` within about 10 to 30 ms
after the object was readable on the standby (median 38 ms versus 25 ms for the
small paced run).

The same 2,000 x 1 KB burst was run twice more, with the container CPU and
network sampled (see [Resource cost](#resource-cost)). The first of those runs,
while the standby's server had a one-minute load average of 65 to 78, had
a median lag of 13.8 s, a p95 of 32.6 s and took 37.9 s to drain after the last
acknowledgement. The standby logged 128 `HTTP request remains in flight` and
`SetDisk commit tail is slow` warnings in that minute. The second run, with
the load around 45 to 60, had a median of 0.10 s and a maximum of 0.35 s. Lag
depends on the standby's disk and CPU contention; the distribution above is the
one for the quieter conditions and is not a guarantee.

### Repeated lag runs

The five workloads were repeated five times (`t3r_lag_repeat.sh`, smaller runs:
50 x 1 KB, 10 x 10 MB, and the same bursts), with the standby server's load
average between 38 and 92. Seconds; median over the runs of each run's p50, p95
and max, the range of the per-run p50, and the worst single lag seen:

| Workload | p50 (range) | p95 | max | worst |
| --- | ---: | ---: | ---: | ---: |
| 1 KB, paced | 0.024 (0.015 to 0.041) | 0.47 | 1.42 | 1.53 |
| 10 MB, paced | 0.108 (0.107 to 0.150) | 0.86 | 1.23 | 1.87 |
| 100 MB multipart, paced | 1.32 (1.27 to 2.79) | 1.66 | 1.67 | 4.20 |
| burst 2,000 x 1 KB | 0.129 (0.084 to 1.72) | 0.96 | 1.69 | 3.71 |
| burst 300 x 1 MB | 0.176 (0.167 to 0.182) | 0.66 | 1.11 | 2.61 |

The medians match the single run above. The tails do not: one run in five of
the small-object burst had a median lag of 1.7 s, and single objects took up to
4 s. None of these runs reached the 38 s drain seen once in the first round.

### Lag under CPU contention on the standby

`t12_contention.sh` wrote the 2,000 x 1 KB burst twice per setting while the
standby container's CPU was limited with `docker update --cpus`, or while busy
loops ran inside it next to RustFS (its normal limit is 2 CPUs). Seconds:

| Standby setting | p50 | p95 | drain after last ack |
| --- | ---: | ---: | ---: |
| 2 CPUs (baseline) | 2.3 to 3.7 | 4.7 to 6.6 | 5.2 to 7.0 |
| 1 CPU | 2.1 to 7.0 | 5.9 to 16.3 | 6.1 to 17.3 |
| 0.5 CPU | 2.2 to 4.6 | 6.4 to 14.9 | 9.6 to 15.8 |
| 0.25 CPU | 11.4 to 14.1 | 21.4 to 21.5 | 22.8 to 23.3 |
| 0.1 CPU | 31.5 to 32.2 | 50.8 to 57.1 | 53.5 to 58.4 |
| 2 CPUs, 2 busy loops | 1.1 to 3.1 | 4.6 to 5.6 | 4.9 to 5.8 |
| 2 CPUs, 4 busy loops | 0.8 to 1.8 | 3.8 to 6.1 | 5.2 to 7.0 |
| 2 CPUs, 8 busy loops | 2.5 to 4.1 | 6.2 to 10.6 | 7.3 to 13.2 |

Lag stays within seconds until the standby has less than half a CPU, then
grows roughly in inverse proportion. The baseline here is slower than in the
lag runs because the server was busier (load 40 to 75). The standby logged one
slow-path warning in all these runs. In short: a starved standby delays
replication, and every object still arrived; size its CPU for the burst
rate you need to drain.

How to observe lag:

* `x-amz-replication-status` on `HEAD` of the object on the primary: `PENDING`,
  `COMPLETED`, `FAILED`. `FAILED` is what an unreachable destination looks like.
* `GET /rustfs/admin/v3/replicationmetrics?bucket=B` (queue, failures, bytes per
  target). `retries` stays 0 in 1.0.7; read `errors`.
* `POST /rustfs/admin/v3/replication/diff?bucket=B` lists versions still
  `PENDING` or `FAILED`.
* `GET /rustfs/admin/v3/list-remote-targets?bucket=B` shows `isOnline`,
  `lastOnline` and `totalDowntime` per target.
* There is no Prometheus scrape endpoint for these in 1.0.7; metrics are
  exported by OTLP push if you configure it. This was not tested.

## Backfill

Objects written before the rule existed (400 small objects, 5 x 10 MB, one
100 MB, about 170 MB in total):

| Mechanism | Time to everything on the standby |
| --- | --- |
| Rule without `ExistingObjectReplication` and no other action | 45 s (scanner pass; 20 objects at 25 s, all at 45 s) |
| Rule with `ExistingObjectReplication` enabled plus `PUT /bucket?replication-reset&arn=ARN` | 5 s; status endpoint reported `Completed`, 406 replicated, 0 failed |
| Same, for 30 delete markers that existed before the rule | 30 of 30 markers arrived in 5 s |

The resync start returns `{"target":[{"arn":"...","resetid":"..."}]}`. Status is
`GET /bucket?replication-reset-status&arn=ARN`. A resync started on a rule
without `ExistingObjectReplication` is refused with HTTP 400
`replication reset requires existing object replication to be enabled for the
target`. The scanner path took 45 s here because the data set was small; the
upstream documentation bounds it by the scanner cycle times
`RUSTFS_DATA_USAGE_UPDATE_DIR_CYCLES` (default 16), so a large bucket can take
much longer. Use the resync for a planned backfill. In 1.0.7 a resync whose
bucket walk exceeds 60 seconds fails (upstream, fixed after 1.0.7).

Client tools: the MinIO `mc` of 2024-10 worked for `ls`, `version info` and
`replicate ls`. `mc replicate status` and `mc replicate resync status` failed
with `invalid character '<' looking for beginning of value`. `mc admin replicate
info` reports `SiteReplication is not enabled` (that is site replication, a
different feature). `rc` was not available. The S3 and admin calls in this
document work with any SigV4 client.

## Failure of the link

The link was cut for 180 seconds while the primary took 404 acknowledged writes
(1 KB objects at about 2/s, three 10 MB objects, one delete marker, one
overwrite).

* During the outage the target showed `isOnline: false` within seconds and
  objects had status `FAILED` on the primary. Writes to the primary were not
  slowed or refused.
* After the link was restored the standby had all 379 objects written in the
  window 35 seconds later (96 after 5 s, 222 after 10 s, 375 after 25 s). The
  target returned to `isOnline: true` about 34 seconds after restore.
* Comparison of the manifest with the standby: 404 of 404 present with the
  right SHA-256. Versions on both sites: 405 and 405. Nothing lost or stuck.

Repeated with a 60 second cut (about 130 writes in the window each run,
`t56r_outage_repeat.sh`), with the standby server at load 95 to 110:

| Setting | Runs | First object on the standby after restore | Complete after |
| --- | ---: | --- | --- |
| defaults | 2 | 30 s, 35 s | 40 s, 70 s |
| `RUSTFS_SCANNER_CYCLE=10` | 2 | 5 s, 20 s | 25 s, 50 s |

Every run ended with all manifest entries on the standby and identical.

## Failure of the standby

The standby container was stopped (`docker stop`) for 180 seconds with the same
write mix.

* The standby was healthy again 12.6 s after `docker start`.
* Objects started to appear on the standby about 120 seconds after the start and
  were complete at 140 seconds (58 at 125 s, 404 at 140 s). This is slower than
  the link case because the objects had been marked `FAILED` and wait for the
  periodic retry and scanner passes instead of being re-sent as soon as the
  target is reachable. Budget minutes, not seconds, and see the tuning note
  below.
* 429 of 429 manifest entries present and identical; 430 versions on each site.

Repeated with a 60 second stop (about 130 writes in the window each run,
`t56r_outage_repeat.sh`), with the standby server at load 95 to 110:

| Setting | Runs | First object on the standby after restart | Complete after |
| --- | --- | --- | --- |
| defaults | 2 | 340 s, 155 s | 345 s, 160 s |
| `RUSTFS_SCANNER_CYCLE=10` | 3 | 0 s, 5 s, 5 s | 0 s, 10 s, 10 s |

Every run ended with all manifest entries on the standby, identical. With the
defaults, catch-up after a standby outage took between 2.5 and almost 6
minutes; with a 10 second scanner cycle it took 10 seconds or less. In one
`RUSTFS_SCANNER_CYCLE=10` run, 4 baseline objects written a minute or two before
the stop were still missing on the standby when the final comparison ran; they
were there when checked about 90 minutes later, so they were late, not lost, but
the arrival time was not recorded.

Tuning: the documented knobs are `RUSTFS_SCANNER_SPEED`, `RUSTFS_SCANNER_CYCLE`,
`RUSTFS_DATA_USAGE_UPDATE_DIR_CYCLES`, `RUSTFS_REPL_HEALTH_CHECK_INTERVAL_MS` and
`RUSTFS_REPL_MRF_FLUSH_INTERVAL_MS`. Only `RUSTFS_SCANNER_CYCLE` was changed, in the repeated runs above and the
link-failure repeats; all other numbers are for defaults. A resync (with
`ExistingObjectReplication`) is the immediate way to force catch-up.

## Failure of the primary (disaster case)

A sequential write loop (1 KB objects, application credentials, no pause, about
30 puts per second) ran on the primary and the container was stopped with
`docker kill` 20 seconds in.

### Recovery point

* 586 writes were acknowledged. 583 were on the standby 20 seconds after the
  kill. 3 were missing: the writes acknowledged 0.31 to 1.52 seconds before the
  kill. None of the 583 differed in content.
* This is one run on a quiet pair of servers. The window is the replication lag
  at the moment of failure; under the busy-standby conditions described under
  Lag it can be tens of seconds of writes. Measure it for your own load.
* The 3 missing writes are not lost data: they were on the primary's disk. See
  failback.

Repeated eight times (`t7r_kill_repeat.sh`: an unpaced 1 KB write loop, kill
after a fixed time, count what the standby has 15 s later, then restart the
primary and wait for the rest):

| Runs | Acknowledged writes per run | Missing on the standby 15 s after the kill | Standby load |
| ---: | --- | --- | --- |
| 5 | 478 to 2,081 | 0, 56, 9, 0, 0 (missing writes were acknowledged 0 to 1.9 s before the kill, median 1.0 s) | 15 to 90 |
| 3 | 875 to 1,587 | 0, 0, 1,009 of 1,010 (acknowledged up to 14.8 s before the kill) | 131 to 182 |

In every run all missing writes reached the standby after the primary was
restarted, within 17 s of it being healthy. Nothing was lost. The recovery
point follows the replication lag at the moment of failure: about 2 s of
writes on a moderately loaded standby, and the whole last 15 s when the
standby's server was overloaded (load 182 on 128 cores). If the primary is not
coming back, that window is what you lose.

After one of those restarts the primary showed its target as offline for about
2.5 minutes (the standby was slow to answer the health check). An object
written in that window was marked `FAILED` at once, was still missing on the
standby 2 minutes later, and was `COMPLETED` within 5 minutes, through the
periodic retry described under [Failure of the standby](#failure-of-the-standby).
Do not count on writes made right after a primary restart being on the standby
within seconds.

### Promotion

Steps and measured times (scripted, from a workstation, so ssh overhead is
included):

1. Decide. Detection is not measured here; it depends on your monitoring.
2. Check the standby is up and its bucket is writable. A standby bucket needs
   no change: it is an ordinary versioned bucket.
3. Create the application user and policy on the standby. The application's
   credentials failed on the standby before this step with HTTP 403
   `InvalidAccessKeyId` because users are not replicated. This took about 3
   seconds.
4. Point clients at the standby's endpoint. The first write with the unchanged
   credentials succeeded 4.0 seconds after the start of the procedure.
5. Nothing else on the standby has to change: no read-only flag, no rule
   removal. The standby has no replication rule to the old primary, so its new
   writes are not sent anywhere until you add one.

If clients use their own CA bundle or endpoint name, a DNS or load balancer
change is the part that takes time, and it was not tested.

### Failback

1. Start the old primary. In the test it was healthy 6.5 s after `docker start`,
   with its data intact. Keep clients on the standby.
2. The old primary's rule and target were still configured. Its 3 unreplicated
   writes reached the standby 34 seconds after the start without any action.
3. Create a replication user on the old primary, then on the standby add a
   target and a rule toward the old primary with `ExistingObjectReplication`
   enabled, and start the resync with `PUT /bucket?replication-reset&arn=ARN`.
   In the test the standby held 1,529 versions and the old primary 669; they
   were identical (same version ids, sizes, ETags, SHA-256, tags) 18 seconds
   later; the resync status was `Completed`, 1,530 replicated, 0 failed.
4. Check that both sites are identical with a version-level comparison.
5. Move clients back. Remove the standby's rule toward the old primary
   (`DELETE /bucket?replication`; in 1.0.7 this also removed the target). The
   primary's original rule was never removed and replicated a new write to the
   standby (status `REPLICA` on the standby) right after the switch.

Conflicts during failback: a key written on the primary just before the failure
(`A original`) and again on the standby after promotion (`B after promotion`)
ended with both versions on both sites and the standby's newer write as the
latest. A key deleted on the standby after promotion ended with a delete marker
as the latest version on both sites, and the older version kept below it. The
newest modification time wins; older versions are kept.

What can go wrong:

* The users and policies created on the standby are not on the old primary. If
  the old primary was rebuilt, recreate them before moving clients.
* If the old primary's data volume is gone, create a new empty bucket, add the
  rule from the standby with `ExistingObjectReplication` and resync. This was
  not tested; it is the same mechanism as the backfill test.
* Moving clients before step 3 finishes shows them an old state.
* Two rules at the same time (old primary to standby and standby to old
  primary) is the active-active configuration and uses the conflict rule below.

## Active-active and split brain

Setup: both sites with a rule and a target toward each other (the same steps,
twice). Baseline: an object written on either side appeared on the other with
the same version id, and no extra versions appeared on either side after 10
seconds (no replication loop).

Test: the link was cut in both directions for the partition, 42 keys were
written on both sides (in four groups of 10 keys: A then B after 2 s, B then A
after 2 s, A then B after 50 ms, B then A after 50 ms), plus a key deleted on A
and overwritten on B 0.5 s later, and a key overwritten on B and deleted on A
0.5 s later. Then the link was restored.

* After 58 seconds both sites had 88 versions and identical version lists.
* For all 40 keys written on both sides, both sites agreed on the latest
  version, and it was the later write in every case, including the 50 ms gaps.
  Both versions were kept on both sites. No version was lost.
* The overwrite-after-delete key ended with the overwrite as latest; the
  delete-after-overwrite key ended with the delete marker as latest. Earlier
  versions were kept on both sites in both cases.
* Which version wins is decided by the modification time recorded by the site
  that took the write. Clock skew between the two hosts larger than the gap
  between conflicting writes can invert the order. Conflicting writes 50 ms apart were still ordered
  correctly here, so the two hosts' clocks were within about 50 ms.

Clients that read the "latest" version can see it change once after the
partition heals. If that is not acceptable, keep one site writable at a time.

## Mass delete, backups and restore

A bucket with 200 objects on the primary, `DeleteObjects` for all keys (no
version ids):

* 200 delete markers arrived on the standby within 4 seconds. Reading the keys
  without a version id fails on the standby (404), as on the primary.
* The old versions stayed on both sites: 200 of 200 readable by version id with
  the original SHA-256.
* Restore by removing the delete markers (`DELETE` with the marker's version id)
  on the primary: 200 markers removed in 3.7 s, all 200 objects readable
  without a version id on the standby 6.2 s after the first removal, with
  identical content on both sites. The removal of a marker is itself replicated.
* A permanent delete of specific versions on the primary (20 versions) was
  replicated: they were gone on the standby 25 s later. Replication does not
  protect against `DeleteObjectVersion`. Restrict that permission for
  application users, and use Object Lock if you need protection against it (not
  tested here).
* With a rule that has delete marker replication and version delete replication
  turned off, a mass delete of 200 objects on the primary left all 200 objects
  readable on the standby 90 seconds later and no markers there. That protects
  the standby from deletes, at the cost of the standby accumulating objects
  that were deleted on the primary. It is a policy decision per bucket.

Replication is not a backup. It copies mistakes (overwrites, version deletes)
within seconds.

## Resource cost

Sampled with `docker stats` and the container's own network counters, about
once every 2 seconds, on both servers (one container each, limited to 2 CPUs).
CPU is percent of one core.

| Phase | Primary | Standby |
| --- | --- | --- |
| idle | CPU avg 1%, memory 84 MiB | CPU avg 2%, memory 54 MiB |
| burst 2,000 x 1 KB, plus 15 s | CPU avg 32%, peak 200%; memory peak 98 MiB; network in 4.1 MB, out 5.8 MB | CPU avg 32%, peak 172%; memory peak 77 MiB; network in 3.7 MB, out 7.5 MB |
| burst 300 x 1 MB, plus 20 s | CPU avg 19%, peak 56%; memory peak 99 MiB; network in 293 MB, out 306 MB | CPU avg 13%, peak 34%; memory peak 73 MiB; network in 280 MB, out 3.4 MB |

For 300 MB written by clients, the primary sent about the same amount to the
standby, so replication roughly doubles the primary's network traffic for large
objects. The primary's CPU peaks briefly at the limit for many small objects.
The servers were loaded by other work during all runs (load average 25 to 78 on
128 cores), so the CPU numbers are for the container only.

## Failover and failback runbook (short form)

Failover (primary lost):

1. Confirm the primary is down and not just unreachable from you. If it may
   come back and take writes, stop it (power off) before promoting.
2. On the standby, create the application users and policies (or restore them
   from your own export).
3. Point clients at the standby. Expect to lose the last few seconds of writes.
4. Record the time. Everything written on the standby from now on is not
   replicated anywhere until failback.

Failback:

1. Start the old primary (or a rebuilt one with the bucket created, versioned).
2. Let its backlog drain to the standby (automatic, about 35 seconds here).
3. Add a replication user on the old primary, a target and a rule from the
   standby with `ExistingObjectReplication`, and start a resync.
4. Wait for `Completed` and compare version lists on both sites.
5. Move clients back, remove the standby's rule, check that new writes on the
   primary reach the standby.

## Monitoring

`monitoring/canary.py` does the first three checks below in one run: it writes a
canary object on the primary, times how long it takes to be readable on the
standby, and reads the primary's target state (`isOnline`, replication metrics,
`PENDING` and `FAILED` versions). With `--prom` it prints Prometheus text for
the node_exporter textfile collector; `monitoring/replication-alerts.yml` has
alert rules for that output (lag above 10 s for 3 minutes, canary missing,
target offline, more than 100 pending versions for 10 minutes, stale probe).
Run it every minute or so; each run writes one small object.

* Alert on `x-amz-replication-status` `FAILED` or `PENDING` for objects older
  than a few minutes, using `POST .../replication/diff`.
* Alert on `isOnline: false` from `list-remote-targets`, and on a growing
  `queued` or `errors` count from `replicationmetrics`.
* Compare versions between sites on a schedule (list versions on both, compare
  version id, size, ETag). The test scripts include such a comparison.
* Run `GET /bucket?replication-check` after any change to credentials, policy
  or endpoint. It writes probe objects, so do not run it in a tight loop.
* Watch the container logs. During the tests, the source logged
  `Replication target operation failed ... remove_object failed: AccessDenied`
  for every delete marker while the policy lacked `s3:DeleteObjectVersion`, and
  `Skipped replication because target is offline` while the target was down.

## Known upstream issues

State as of the test date, from the upstream tracker. None of the fixes
mentioned is in 1.0.7.

* [#10297](https://github.com/rustfs/rustfs/issues/10297): a replicated delete
  marker is authorized as `s3:DeleteObjectVersion`. Confirmed here: with that
  action removed from the destination policy, delete markers and version
  deletes did not replicate and the primary logged
  `remove_object failed: AccessDenied`. The fix is merged upstream after 1.0.7
  (#10302). Until you upgrade, the replication user needs
  `s3:DeleteObjectVersion`, which also lets a compromised source credential
  permanently delete versions on the standby.
* [#10298](https://github.com/rustfs/rustfs/issues/10298): a resync counts a
  delete marker the target does not have as delivered. Not reproduced: in the
  backfill test all 30 pre-existing delete markers did arrive. The upstream
  condition is a target that answers 404 for a marker it never received; verify
  marker counts on the standby after any resync instead of trusting the
  `Completed` status. Fixes: #10303 (merged), #10305 (open).
* [#9670](https://github.com/rustfs/rustfs/issues/9670): replicated deletes
  hanging, from a 1.0.3 source. Maintainers traced the reported leftovers to
  replicas seeded with a copy tool that creates new version ids, plus two real
  defects: the resync walk time limit (fixed in #9785) and delete markers lost
  when a bulk delete retried (fixed in #9787). Not reproduced here with a 1.0.7
  source; the log line `HTTP request remains in flight` from that issue did
  appear on a busy standby during the slow burst (see Lag).
* [#9822](https://github.com/rustfs/rustfs/issues/9822): versioned dual-site
  divergence after a partition. In our two-site partition test the sites
  converged in 58 seconds with identical version lists. The maintainers' point
  in that issue, that convergence is designed to take minutes and goes through
  periodic retry passes, matches what we saw after the standby outage (140 s).
* [#9664](https://github.com/rustfs/rustfs/issues/9664): a bucket stuck at
  `Partial` initial statistics in site replication. This concerns site
  replication, which this profile does not use. Not tested.
* [#9560](https://github.com/rustfs/rustfs/issues/9560): delete recovery that
  never settles a fixed set of keys. Not seen in our runs (short, fresh buckets).

## Re-test with the pinned image and the confined profile

Before publishing, a short round was run again on a fresh two-site setup built
from the files as shipped: the image pinned by digest, every container under
`rustfs-hardening-default` (the profile was loaded by `deploy.sh`), one KMS per
site, and the second server busy with other work (load about 64). Results:

| Check | Result |
| --- | --- |
| Both sites up, setup and target check | passed |
| Correctness suite (`t2_correctness.sh`) | passed, 18 of 18 manifest entries identical on the standby |
| Plain and SSE objects (`t11_sse.sh`) | 9 of 9 cases replicated and readable on the standby in 0.5 to 1.6 s; SSE-C needs the customer key (HTTP 400 without it) |
| Standby KMS paused, then resumed | new SSE-S3 and SSE-KMS objects stayed `PENDING` or `FAILED`; all 18 objects were on the standby 150 s after the KMS returned |
| Standby stopped for 60 s, then started | first object 0 s and all 130 outage-window objects 35 s after the restart, none lost |
| IAM before sync, application user on the standby | HTTP 403 |
| IAM sync (`t10_iam_sync.sh`) | 3.4 s; afterwards no differences, and the unchanged application user and a service account wrote to the standby at once |

Setup note: on one server the default relay network overlapped with an existing
Docker network. Set `RELAY_GW` to a free address (for example `198.51.100.1`);
`prepare-site.sh` now derives the network's subnet from it.

Repeat with the root credential, IAM key and KMS token passed as files:
all 9 SSE cases replicated and read back identically in 0.5 to 1.0 s, and with
the standby's KMS paused the SSE-S3 and SSE-KMS objects stayed `PENDING` or
`FAILED` and all 18 objects were on the standby after it returned; the IAM sync
(403 on the standby before, 200 after, no differences left) worked; a 60 second
standby stop was followed by the first object at 0 s and all 132 outage-window
objects at 60 s, with 157 of 157 manifest entries verified and none lost.

## What was not tested

* WAN latency. Both servers were on one LAN. Expect lag to grow with round trip
  time and to be limited by bandwidth for large objects.
* More than two sites, or chained replication.
* Site replication (`replicate add`), which also copies IAM and bucket
  configuration. This profile uses bucket replication only.
* Lifecycle rules acting on replicated objects, objects above 100 MB, buckets
  with millions of versions, and long-running soak.
* Clients other than the one in the scripts, DNS or load balancer switching, and
  failure detection.
* Replication tuning variables other than `RUSTFS_SCANNER_CYCLE`; all other
  numbers use defaults.
* Metrics export (OTLP) and any dashboards.
* Repeating each timing many times. Most failure timings are single runs on
  shared, loaded servers; the 140 second catch-up and the 3-write recovery
  point in particular are samples, not bounds.
