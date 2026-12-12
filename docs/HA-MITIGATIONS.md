# HA mitigations for RustFS 1.0.7

Acceptance testing of the official `rustfs/rustfs:1.0.7` image found four defects that the HA layer can soften
without touching RustFS. This page says what the layer ships for each one, what was measured before and after,
and what only a RustFS change can fix. The files live in `deploy/mitigations/`.

All numbers come from one test stack: four nodes with one drive each (erasure set 2+2) behind HAProxy 3.2.28,
64 MiB tmpfs drives where a full disk was needed, one run per arm. They show the shape of the problem, not
production capacity. Treat them as measurements of behavior, not as sizing advice.

## Running the stack

```
scripts/prepare-secrets.sh /path/to/secrets            # once, random credentials, mode 600
MITIG_SECRETS_DIR=/path/to/secrets docker compose -f docker-compose.mitigated.yaml up -d
```

No port is published. Applications join the Docker network and use the service name `rustfs`. Credentials are
read from files by RustFS and by the canary and are never in the configuration or in logs. Add
`compose.apparmor.yaml` on hosts that need the hardening profile, `compose.subnet.yaml` to pin the network range.
`lint.sh` runs shellcheck, `ty`, `haproxy -c` on the pinned image, `promtool` on the rules and their unit tests,
and `docker compose config`.

## 1. Writes fail while `/health/ready` says 200

The defect. With write quorum lost (two of four nodes down) or a full drive, every PUT returns 503 while
`/health/ready` keeps answering 200. A health check built on it keeps sending writes to a cluster that cannot
take them, and each write waits for RustFS to give up (up to 12 s in the runs below).

What ships:

- `canary/canary.py`, a sidecar that shares the HAProxy network namespace. Every second it does a signed PUT and
  DELETE of a 4 KiB object against each node and keeps a debounced state per node (2 failures to go down, 2
  successes to come back). It answers HAProxy's `agent-check` on a local port and exports Prometheus metrics.
  Standard library only; credentials from files.
- `haproxy/haproxy-mitigated.cfg`, two backends. `rustfs_write` requires the readiness check and the canary
  agent. `rustfs_read` (reads, HEAD, LIST, DELETE) needs readiness only. When no write server is usable, PUT, POST
  and PATCH get an immediate 503 from HAProxy with a clear message, `Retry-After: 5` and `X-Ha-Reason`.
  DELETE stays on the read path on purpose: on a drive that is nearly full it can still work.
- Alerts `RustFSReadyButNotWritable`, `RustFSNodeCannotWrite`, `RustFSCanaryStale`, `RustFSCanaryAbsent`,
  `RustFSCanaryFlapping`. A stopped canary leaves HAProxy on the last agent answer, so `RustFSCanaryAbsent`
  matters.

Measured, `tests/test-write-quorum.sh`, a load of one PUT, GET and DELETE per poll, nodes stopped for 30 s:

| Nodes stopped | Baseline PUT failures | Mitigated PUT failures | Longest PUT wait, baseline | Longest PUT wait, mitigated |
|---|---|---|---|---|
| 1 | 2 and 0 (two runs) | 0 and 0 | 5.0 s | none |
| 2 | 12, 5, 7 (three runs) | 6, 11, 13 | 12.0 s, 10.0 s, 5.1 s | 2.0 s, 7.0 s, 7.4 s |
| 3 | 146 | 149 | 3.5 s | 4.4 s |

Reading it honestly:

- One node down: the mitigated stack lost no writes. The baseline lost two in one of two runs.
- Two or three nodes down: writes cannot succeed, so the number of failed PUTs does not fall. What changes is how
  they fail. Once the canary has noticed (about 3 to 5 s after the first failure), PUTs get an answer in about 1 ms
  from HAProxy, marked `(proxy)` in the logs, with `Retry-After`, instead of a slow answer from RustFS. The long
  waits that remain, 2 to 7 s, are the first requests before the canary has seen the failure.
- DELETE failures did not improve with two nodes down (5 to 19, against 5 to 12 in the baseline). DELETE needs
  quorum too, and it stays on the read path.
- Reads kept working with one and two nodes down in every run. With three nodes down reads fail in both arms
  (133 and 146 failures): no quorum, no reads.
- Recovery: writes worked again 4 to 15 s after the stopped nodes were started.

The same behavior applies on a full drive (see below): the canary fails, HAProxy refuses writes at once.

Not possible in the layer: making RustFS itself return 503 on `/health/ready` when it cannot write. The canary
costs one extra PUT and DELETE per node per second and detects the problem late by design. A readiness check that
reflects write quorum and free space would be better and needs a RustFS change.

## 2. Full disk

The defect. When a drive is full, PUT and DELETE both return 503. Space cannot be freed through the API.

Measured on 64 MiB drives, filled with 64 KiB objects until PUT stopped (all four drives at 0 KiB free):

| Free space left on every drive | Direct 1 KiB PUT | DELETE of a stored object |
|---|---|---|
| 0 KiB | 503 | 503 |
| 4 KiB | 200 | 503 |
| 8 KiB | 200 | 503 |
| 16 KiB and more (tested to 64 KiB) | 200 | 204 |

So DELETE needs about 16 KiB of free space per drive, and a small PUT needs about 4 KiB. These are small
numbers for a test object size; real deletes of large or versioned objects write more metadata. Do not read 16
KiB as a safe reserve. It says only that DELETE needs a little room, and that a reserve file brings it back.

Reserve file, `tests/test-full-disk.sh`, filled to the point where PUT stops:

| Reserve per drive | Drive free when PUT stopped | Deleting 50 stored objects, reserve kept | After releasing the reserve |
|---|---|---|---|
| none | 0 KiB | 50 of 50 failed (503) | nothing to release, no way out through the API |
| 64 KiB | 28 KiB | 50 of 50 deleted (204) | 204, PUT 200 |
| 256 KiB, 1 MiB, 4 MiB | 0 KiB | 50 of 50 failed (503) | 50 of 50 deleted (204), PUT 200 |

With a reserve of 64 KiB, RustFS stopped writing before the drive was truly full, and DELETE worked without
releasing anything. With larger reserves the fill went to the end and the reserve had to be released first, then
deletes worked. In every case with a reserve, space came back through the API and writes resumed, which is the
point. Without a reserve the only way out is to delete files on the drive by hand.

What ships:

- `scripts/reserve-space.sh create SIZE_MIB | release | status`: keeps a random-data file (random on purpose,
  zeros cost nothing on a compressing file system such as ZFS) outside the object namespace on every drive.
- Alerts at 75% (`RustFSCapacityWarning`, 10 min), 90% (`RustFSCapacityCritical`, 5 min), a 24 hour projection
  (`RustFSFullWithin24h`), and `RustFSWritesFailingWhileCapacityHigh` when the canary cannot write above 85%.
  The capacity rules read the `rustfs_cluster_capacity_*` metrics of the observability branch.

How big a reserve? The test says a few KiB are enough for the mechanism. In production size it for the work a
bulk delete does, and keep it simple: the larger of 1 GiB and 0.5% of the drive. That number is an engineering
choice, not a measurement. Measure on your own drives with `tests/test-headroom.sh` before relying on it.

### Disk full runbook

1. Confirm. `RustFSWritesFailingWhileCapacityHigh` or `RustFSReadyButNotWritable` fires, writes get a 503 from
   HAProxy, reads work. On a node, `df` shows the drive at or near 100%.
2. Stop the sources of writes if you can (ingest jobs, backups). Retrying only keeps the drives full.
3. If DELETE through the API already works, delete data now and skip to step 6.
4. Release the reserve: `scripts/reserve-space.sh release`. Space returns at once on every drive.
5. Delete objects through the API, through HAProxy, until each drive has headroom. Do not delete files from the
   drive directories by hand: that breaks RustFS metadata. Check with `reserve-space.sh status`.
6. Verify: a test PUT and DELETE through HAProxy, and `rustfs_canary_write_ok` at 1 on all nodes.
7. Recreate the reserve: `scripts/reserve-space.sh create SIZE_MIB`. If you freed less than the reserve needs,
   add capacity or delete more before you recreate it, or the next full disk comes sooner.
8. Find the cause: growth rate (`RustFSFullWithin24h`), a job that did not clean up, lifecycle rules missing.

If the drives are full and no reserve exists, the layer cannot help: free space outside RustFS (logs, other
files on the same file system), then delete through the API.

Not possible in the layer: RustFS reserving space for deletes itself, or answering DELETE on a full drive.

## 3. HAProxy reload gives a burst of 503

The defect. A plain reload starts a new process whose servers begin in `fully-down` (`init-state fully-down`
keeps a server down until its check passes). For about a second every request gets a 503.

What ships:

- `master-worker` mode with an admin socket, `server-state-file`, and `load-server-state-from-file global`, so the
  new worker starts with the server states of the old one.
- `scripts/haproxy-reload.sh`: checks the new configuration with `haproxy -c` first (a bad file never reaches the
  master), saves `show servers state` through the admin socket (atomic rename), then reloads through the master
  socket and waits for the answer. A plain `SIGUSR2` still works but skips the state save, which brings the burst
  back.
- `hard-stop-after 150s` bounds how long an old worker may finish a slow transfer.

Measured, `tests/test-reload.sh`, 20 reloads under 16 threads of mixed reads and writes (30% writes), counting
every response:

| Arm | Connection style | Requests | Failed | Share failed | Longest gap between successes |
|---|---|---|---|---|---|
| Baseline, `SIGUSR2` | new connection per request | 35,804 | 14,127 | 39% | 1.95 s |
| Baseline, `SIGUSR2` | keep-alive | 45,507 | 16,102 | 35% | 1.37 s |
| Mitigated | new connection per request | 28,965 | 0 | 0% | 1.73 s |
| Mitigated | keep-alive | 43,127 | 4 | 0.009% | 1.61 s |

The baseline failures were 503 from HAProxy. The mitigated run had no 503. The four keep-alive failures were
connections that the old worker closed (`RemoteDisconnected`, one `BrokenPipeError`), which a client retry on a
fresh connection covers. The longest gap between successes is a latency number from the load generator on a
busy host, not a 503: it appears in both arms, and the mitigated requests in that gap were slow but answered.
A full run of 20 reloads took 54 to 60 s in the mitigated arm, against 22 s in the baseline, because each
reload checks the configuration, saves state and waits for the master.

`tests/test-reload-degraded.sh` reloads five times with two nodes down. All 7 polls made during the reloads got the
immediate 503 from HAProxy (1 ms), so the canary's "down" survived the reloads and no write reached RustFS. The
poll count is low because each DELETE waits 5 s for RustFS while quorum is lost.

Not possible in the layer: nothing important. A keep-alive connection that the old worker closes at the end of
its life can still show up as one reset; clients should retry idempotent requests once.

## 4. KMS failover gap of about 31 s

The defect. RustFS has a compiled-in KMS circuit breaker: 5 failures, then 30 s of rejection. Encrypted requests
fail for about 31 s after a KMS backend problem, even when a healthy KMS node exists.

The layer cannot shorten it. It ships client retry guidance and alerts. See
`docs/KMS-FAILOVER-CLIENT-GUIDANCE.md`: backoff schedule (about 64 s in total), SDK examples, what to do when the
alert fires, and what needs a RustFS change (make the threshold and open duration configurable, or fail over to
another KMS endpoint before the circuit opens). The alerts are `RustFSKmsCircuitOpen` (after 15 s) and
`RustFSFrontend5xxBurst` (client view). The test stack has no KMS backend, so the 31 s figure comes from the
acceptance run, not from this layer. The optional SSE canary (`CANARY_SSE`) exports `rustfs_canary_sse_ok` for an
encrypted PUT and GET per node.

## Summary of what needs a RustFS change

| Defect | Layer result | Needs RustFS |
|---|---|---|
| Ready but not writable | Writes refused fast and clearly once the canary notices; reads keep working | Readiness that reflects write quorum and free space; fewer slow failures while quorum is lost |
| Full disk | Alerts, reserve file, runbook; space returns through the API | Space held back for DELETE inside RustFS |
| Reload 503 | 0 503 in 20 reloads, against about 35 to 39% failed | None |
| KMS gap | Guidance and alerts only | Configurable circuit breaker or earlier failover |

## Files

| Path (under `deploy/mitigations/`) | Purpose |
|---|---|
| `docker-compose.mitigated.yaml`, `compose.*.yaml` | Stack, AppArmor option, subnet pin, small-disk test volumes |
| `haproxy/haproxy-mitigated.cfg` | Write-aware routing, seamless reload settings |
| `canary/canary.py` | Write canary and agent |
| `scripts/` | Secrets, reserve file, reload |
| `alerts/` | Prometheus rules and their unit tests |
| `tests/` | Quorum, full disk, headroom and reload tests, plus the baseline arm |
| `lint.sh` | Lint gate |
