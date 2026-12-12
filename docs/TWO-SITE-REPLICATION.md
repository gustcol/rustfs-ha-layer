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
  stuck in either case.
* Failover is a client change plus creating the application user on the standby.
  IAM users and policies are not part of bucket replication. The scripted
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

On one of the two hosts the default AppArmor profile denied the unix sockets
the RustFS runtime creates at startup (the container exited with
`failed to create UnixStream ... Permission denied`). That container was run
with `apparmor=unconfined`; the compose file has a variable for this. Check
`docker logs` if a container exits right after start.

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
API, signed with SigV4. The scripts wrap them (`scripts/t1_setup.sh`).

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
| IAM users and policies | not replicated |
| Existing objects | only with a resync or the scanner, see [Backfill](#backfill) |

Not tested: Object Lock settings, SSE-S3 and SSE-KMS objects, objects larger
than 100 MB, lifecycle rules. Bucket configuration other than the replication
rule (lifecycle, notifications, policies) is not replicated by bucket
replication.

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

Tuning: the documented knobs are `RUSTFS_SCANNER_SPEED`, `RUSTFS_SCANNER_CYCLE`,
`RUSTFS_DATA_USAGE_UPDATE_DIR_CYCLES`, `RUSTFS_REPL_HEALTH_CHECK_INTERVAL_MS` and
`RUSTFS_REPL_MRF_FLUSH_INTERVAL_MS`. They were not changed in any test here;
all numbers are for defaults. A resync (with `ExistingObjectReplication`) is the
immediate way to force catch-up.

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

## What was not tested

* WAN latency. Both servers were on one LAN. Expect lag to grow with round trip
  time and to be limited by bandwidth for large objects.
* More than two sites, or chained replication.
* Site replication (`replicate add`), which also copies IAM and bucket
  configuration. This profile uses bucket replication only.
* Object Lock, SSE-KMS and SSE-S3 objects, lifecycle rules, objects above 100 MB,
  buckets with millions of versions, and long-running soak.
* Clients other than the one in the scripts, DNS or load balancer switching, and
  failure detection.
* Replication tuning variables; all numbers use defaults.
* Metrics export (OTLP) and any dashboards.
* Repeating each timing many times. Most failure timings are single runs on
  shared, loaded servers; the 140 second catch-up and the 3-write recovery
  point in particular are samples, not bounds.
