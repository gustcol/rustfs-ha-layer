# History

## Where it started

The project began on 2026-02-28 as a full copy of the RustFS source tree at upstream commit
`af6c32efa`, 136 commits after tag `1.0.0-alpha.83`. On top of it came an HA study: compose stacks,
HAProxy configs and a benchmark that compared a four-node distributed cluster (approach A) with one
writer and four read-only replicas (approach B), plus two cached variants of B. A few server
patches went with it: a configurable replica file cache and bounded metric labels.

## Why it moved

The snapshot is not something to run:

- RustFS has published 44 security advisories since then; by version range, 30 of them include the
  snapshot. That was a version comparison, not a per-advisory check.
- Its write path did not fsync, so an acknowledged write could be lost on a crash.
- Its server-side encryption was not a sound implementation.
- It was about 6,500 commits behind upstream, and the file cache it patched was later removed
  upstream.

Maintaining a fork to fix that would mean redoing upstream's work. The project became a layer over
upstream RustFS 1.0.7 instead: no source tree, the official image pinned by digest, and only the
files around it. [PORTING-1.0.7.md](PORTING-1.0.7.md) records what carried over and what was dropped.

## The historical branch

The snapshot, the study and its raw results are kept on the branch `study-alpha83`
(TODO(import): the branch is added separately; update this line if the name changes). It is
unsupported and must not be deployed. Its numbers describe that snapshot only.

## What still holds and what does not

Still holds:

- The distributed topology and its HAProxy setup carried over with small changes, and now runs in
  CI against 1.0.7.
- Health checking on `/health/ready` rather than `/health`, and retrying only on connection
  failures, are still the right choices.
- The HAProxy cache (approach C) never depended on RustFS code; its caveat, that a cached response
  outlives revocation, still applies.

Superseded:

- The benchmark numbers. They were measured on the snapshot with one hot object per size, and say
  nothing about 1.0.7. The new harness in `bench/harness` replaces the method.
- The study's recommendation of read-only replicas for read scaling. Replicas do not start on 1.0.7,
  and upstream does not support several processes on one data directory.
- The replica file cache and the metrics patch. Upstream removed the cache and already bounds the
  metric labels.
