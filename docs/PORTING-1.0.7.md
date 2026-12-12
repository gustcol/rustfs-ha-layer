# Porting the HA layer to RustFS 1.0.7

Base: upstream tag `1.0.7` (commit `03c8a1733`, 2026-11-26), https://github.com/rustfs/rustfs. The layer sits on top
of that tag. It was first built on a snapshot taken after 1.0.0-alpha.83 and ported to 1.0.7.

The layer is a set of compose stacks, HAProxy configs, a benchmark script, Helm changes, systemd unit
changes and three documents. It does not change server code. It runs the official upstream images
(`rustfs/rustfs:1.0.7` and `1.0.4`), pinned by digest, and does not build from source.

## Result in one paragraph

The distributed topology (approach A) works on 1.0.7 and was run end to end (see "Runtime validation"); it needed
three fixes in the stack and the HAProxy config. The read-only replica topologies (B, C, D) do not work with a
1.0.7 replica: 1.0.7 refuses a read-only data directory and upstream has an open issue about it. Replicas on
1.0.4 work, with a 1.0.4 or a 1.0.7 writer, with the limits written down in `docs/REPLICA-CONSISTENCY.md`. The old
file cache is gone with no direct replacement; the HAProxy cache (C) does not depend on it, and the in-process
cache (D) has a new mechanism with different settings. The metrics patch, the dependency pins, most Helm changes
and most Docker changes were already in upstream or obsolete and were dropped.

## File table

| Layer file | Result | Notes |
|------------|--------|-------|
| `deploy/compose/distributed.yaml` | adapted, runs on 1.0.7 | Official 1.0.7 image by digest. Project name and ports from the environment, no `container_name`, nodes run as the image user, `no-new-privileges`, open files limit raised, shared-disk check bypass (single-host test only). |
| `deploy/compose/readonly.yaml`, `-cached.yaml` | adapted, run with 1.0.4 replicas | Default image is 1.0.4 by digest. `RUSTFS_WRITER_IMAGE` sets the writer alone (tested with 1.0.7). `RUSTFS_ENABLE_SCANNER/HEAL` became `RUSTFS_SCANNER_ENABLED/HEAL_ENABLED`. `RUSTFS_FILE_CACHE_TTL_SECS` is gone. |
| `deploy/compose/moka-cache.yaml` | adapted, does not start | Needs 1.0.7 for the cache and 1.0.7 cannot be a read-only replica. `RUSTFS_OBJECT_CACHE_*` became `RUSTFS_OBJECT_DATA_CACHE_*`, mode set to `fill_materialize_enabled`. |
| `.docker/compose/haproxy/haproxy-*.cfg` | adapted | HAProxy 3.2.28. `init-state fully-down` in all three. Distributed: `timeout check 3s`. Cached: only anonymous GETs without a query string, cookie or Authorization header are cached, and only responses the server marks `Cache-Control: public` or `max-age`; presigned URLs are never cached. Still benchmark only. |
| `.docker/compose/benchmark.sh` | adapted | Explicit project names and ports, finds containers through compose, requests/s counts 2xx only, labels results as a single hot key per size. Needs `hey`. |
| `.docker/compose/.env.example`, `README.md` | adapted | Variables and measured behavior. |
| `.docker/compose/Dockerfile.local` | removed | It built from the source tree, which the layer does not carry. |
| `.docker/compose/benchmark-results/alpha83/` | carried | Old numbers from the earlier snapshot, with a README saying so. |
| `docker-compose.cluster.yaml`, `docker-compose.yml`, `docker-compose-simple.yml` | adapted, minimal | Credentials required or taken from the environment, ports on loopback, console CORS from the environment. The cluster file mounts a locally built binary, as upstream's does. Not run. |
| `entrypoint.sh` | adapted, cosmetic | Quoting fix on one `[ ... ]` line and a shellcheck directive. See "Findings about upstream". |
| `deploy/build/rustfs.service`, `rustfs.run.md` | adapted, minimal | `RequiresMountsFor=` and the ZFS/LVM `mkdir` warning. `systemd-analyze verify` on a copy reports no syntax problem. |
| `.env.example` (root) | adapted | Trimmed to the variables the root compose files read. |
| `helm/rustfs-ha/templates/deployment.yaml`, `pvc.yaml`, `statefulset.yaml`, `_helpers.tpl`, `hpa.yaml`, `values.yaml`, `values-production.yaml` | adapted | Standalone `readOnly` mode, access mode check, per-pod log volume, scanner and heal off in that mode, HPA for standalone, `terminationGracePeriodSeconds`, optional startup probe. The 1.0.7 image is pinned in the values (tag and digest). Not installed on a cluster. |
| `docs/SCALING.md`, `docs/PBS-INTEGRATION.md` | carried, edited | SCALING: metric names, ServiceMonitor, HPA text, compose section. |
| `docs/REPLICA-CONSISTENCY.md` | rewritten | Measured behavior of the replica options. |

Dropped because upstream has it, or it is obsolete: the Helm `drivesPerNode` generalization, `extraEnv`,
fail-closed credentials, topology spread defaults, the ServiceMonitor template (1.0.7 has no Prometheus scrape
endpoint; metrics go out over OTLP), the old file cache and its documents, the metrics label patch, the
dependency pins and the build fixes.

## Env vars and flags checked against 1.0.7

Present and unchanged: `RUSTFS_VOLUMES`, `RUSTFS_ADDRESS`, `RUSTFS_CONSOLE_ENABLE`, `RUSTFS_CONSOLE_ADDRESS`,
`RUSTFS_ACCESS_KEY`, `RUSTFS_SECRET_KEY`, `RUSTFS_OBS_LOGGER_LEVEL`, `RUSTFS_OBS_LOG_DIRECTORY`,
`RUSTFS_OBS_ENVIRONMENT`, `RUSTFS_OBS_ENDPOINT`, `RUSTFS_CORS_ALLOWED_ORIGINS`,
`RUSTFS_CONSOLE_CORS_ALLOWED_ORIGINS`, `RUSTFS_TLS_PATH`, `RUSTFS_RUNTIME_WORKER_THREADS`,
`RUSTFS_RUNTIME_MAX_BLOCKING_THREADS`, `RUSTFS_RUNTIME_THREAD_STACK_SIZE`, `RUSTFS_SERVER_DOMAINS`,
`RUSTFS_DRIVE_MAX_TIMEOUT_DURATION`, `RUSTFS_REGION`, `RUSTFS_LOCK_ACQUIRE_TIMEOUT`, `RUSTFS_OBS_LOG_KEEP_FILES`,
`RUSTFS_OBS_LOG_ROTATION_TIME`.

Renamed:

| Old | New | Notes |
|-----|-----|-------|
| `RUSTFS_ENABLE_SCANNER` | `RUSTFS_SCANNER_ENABLED` | Old name still read as a deprecated alias (`rustfs/src/startup_shutdown.rs:36-39,656-657`). |
| `RUSTFS_ENABLE_HEAL` | `RUSTFS_HEAL_ENABLED` | Same. |
| `RUSTFS_OBJECT_CACHE_ENABLE`, `RUSTFS_OBJECT_CACHE_TTL_SECS` | `RUSTFS_OBJECT_DATA_CACHE_ENABLE`, `RUSTFS_OBJECT_DATA_CACHE_TTL_SECS` | The old names are ignored with a warning (`rustfs/src/app/object_data_cache/adapter.rs:24-26,298-308`). |
| `RUSTFS_OBJECT_CACHE_MAX_SIZE_MB` | `RUSTFS_OBJECT_DATA_CACHE_MAX_BYTES` (bytes) or `..._MAX_MEMORY_PERCENT` | |
| `RUSTFS_OBJECT_CACHE_MAX_OBJECT_SIZE_MB` | `RUSTFS_OBJECT_DATA_CACHE_MAX_ENTRY_BYTES` (bytes) | |

Removed: `RUSTFS_FILE_CACHE_TTL_SECS`. `RUSTFS_OBS_LOG_ROTATION_SIZE_MB` is only mentioned in a doc comment
(`crates/config/src/constants/app.rs:334`), not read as a constant; not verified further. 1.0.4 honoring the
scanner and heal switches under either name is not proven: no scanner log line appeared in any variant, so it
could not be told apart from "off". The read-only mount is what protects the data.

Health paths `/health` and `/health/ready` exist (`rustfs/src/server/layer.rs:2309-2311`,
`rustfs/src/server/health.rs`). `/minio/health/live` and `/minio/health/cluster` also answer 200.

## The file cache and the "cached" approaches

The old layer had two different things called cache:

- **Approach C (HAProxy cache):** caches GET 200 responses in HAProxy. It never touched RustFS code. The cache key is
  the Host header plus the URI, a hit does not ask RustFS to re-check anything, and nothing is invalidated. The first
  version of the layer cached presigned GETs. Tested on 1.0.7 with `process-vary on`, such a hit was served after the
  presign expired, after the object was overwritten and after the root key was rotated. The config now never uses the
  cache for a request with an `Authorization` header, a cookie or a query string, and stores only responses with
  `Cache-Control: public` or `max-age`. Same test after the change: none of those cases is served from cache, a private
  object is never returned to an anonymous or wrongly signed request, and an anonymous read of a public-policy bucket
  is cached only when `process-vary` is on. RustFS 1.0.7 sends `Vary: Origin` on every object response, and HAProxy
  does not store a response with `Vary` while `process-vary` is off (the config's setting). So **on 1.0.7 the cache
  stores nothing** and approach C benchmarks an uncached proxy. Recommendation: do not count C as a supported
  topology of this layer; keep the config only as an example for public static assets, with `process-vary on`.
- **The file cache (`RUSTFS_FILE_CACHE_TTL_SECS`)** only served listing, scanner and RPC metadata reads. Gone in
  1.0.7 with no equivalent setting. The closest thing is the shard file descriptor cache (`FD_CACHE_TTL` 5 s, 512
  entries, `crates/ecstore/src/disk/local.rs:5728-5734`), not configurable by environment, and disabled with a
  warning when the open files soft limit is too low (the stacks raise it).
- **Approach D (object data cache):** the replacement is `crates/object-data-cache` and
  `rustfs/src/app/object_data_cache/`. It caches whole object bodies in process memory. Off by default.
  Configured by `RUSTFS_OBJECT_DATA_CACHE_{ENABLE,MODE,MAX_BYTES,MAX_MEMORY_PERCENT,MAX_ENTRY_BYTES,TTL_SECS,TIME_TO_IDLE_SECS,MIN_FREE_MEMORY_PERCENT,FILL_CONCURRENCY_PER_CPU,FILL_CONCURRENCY_MAX,IDENTITY_KEYS_MAX}`.
  Admin endpoints: `GET /rustfs/admin/v3/object-data-cache/stats`, `POST .../flush` (SigV4 signed, service `s3`).
  Tested (see `docs/REPLICA-CONSISTENCY.md`): `ENABLE=true` alone gives mode `fill_buffered_only`, which never filled
  from a plain GET (0 hits in 6 lookups); `MODE=fill_materialize_enabled` gave 4 hits in 5 repeated GETs, and
  four overwrites (one of equal size) and a delete were never served stale.

## Read-only replicas

How the layer does it: a normal standalone process on a shared volume, mounted `:ro` (compose) or with
`readOnly: true` (Helm), scanner and heal off, HAProxy answering 405 to non-reads. There is no server flag.

What 1.0.7 does: `check_startup_writable` (`crates/ecstore/src/disk/local.rs:8643`, called at 8017 for the data root
and at 8236 for eight `.rustfs.sys` directories) creates `.rustfs-write-check-*` in each
(`PublicationRoot::check_writable`, `crates/ecstore/src/disk/os.rs:5476`). It is unconditional.
`RUSTFS_UNSAFE_BYPASS_DISK_CHECK` only covers the endpoint topology check. Upstream issue rustfs/rustfs#10260
(opened 2026-12-10, open, `S-reproducing`, no comments when checked) tracks it.

Results, all on the test host (kernel 6.8, Docker 29.10; details and commands in `docs/REPLICA-CONSISTENCY.md`):

- Official 1.0.7 on a `:ro` volume: exits with `Read-only file system (os error 30)`. In the layer's stack the replicas
  restart in a loop.
- Official 1.0.4 on a `:ro` volume written by 1.0.7: starts, reads correct, writes fail with 500.
- 1.0.7 on an overlayfs (read-only lower, writable upper) started every time here, with upper on tmpfs or on disk,
  writer stopped, running, under write load and after `kill -9`. It is not safe, for a different reason: it keeps
  serving the old version of an object that the writer overwrote or deleted, and it acknowledges writes that
  land in the upper layer. The earlier "init retry budget exhausted" failure was not reproduced (the message
  comes from `crates/ecstore/src/store/init.rs:701`, after eleven failed `ec.init()` attempts, each logged as
  `init err: ...`; the underlying error was not captured then).
- Mounting tmpfs over only the `.rustfs.sys` directories cannot work: the data root itself is probed first.

## Runtime validation (2026-12-12)

Done on one Linux host, with the official images. Each row says what was run.

| Item | Result |
|------|--------|
| A: four nodes and HAProxy start, all healthy | Pass, about 15 s. |
| A: S3 smoke through HAProxy (bucket, put/get/head/delete, paginated list, 100 MB multipart with checksum round trip, range and suffix range read, presigned GET, bad signature refused) | Pass, 14 of 14. |
| A: kill one node under load | Pass after the HAProxy fixes, see `.docker/compose/README.md`. |
| A: kill two nodes | No quorum: reads and writes fail until the nodes return, then service resumes within about 5 s. |
| A: node rejoin and heal | Automatic. 200 objects written during an outage were on all nodes about 60 s after the restart. |
| A: `benchmark.sh distributed` | Runs end to end, labels and CSV columns are sane, no errors. Numbers not treated as results. |
| B: `benchmark.sh readonly`, C: `benchmark.sh cached` (1.0.4 replicas) | Run end to end, no errors. |
| B on 1.0.4: smoke, kill a replica, kill the writer | Pass. 59004 GETs, 0 errors, slowest 2.0 s. |
| B with a 1.0.7 writer and 1.0.4 replicas | Pass, same smoke. |
| 1.0.4 reading what 1.0.7 wrote (inline objects, boundary sizes, multipart 40 MB, versions and delete markers, strict durability) | Pass. |
| D: object data cache on a read-write 1.0.7 node | Hits occur, no stale object after overwrite or delete. Not run on a read-only replica (cannot start). |
| systemd unit | `systemd-analyze verify` (systemd 255) on a copy: no syntax problem, only the missing binary. |
| `entrypoint.sh` in the container | The layer's file runs in the 1.0.7 image and expands the distributed volume list. shellcheck clean. |
| Credentials | Empty values: compose refuses. `rustfsadmin` or no variables at all: only a warning, the server starts. Too short (under 3 bytes): the server refuses. |

Bugs found and fixed in the layer: the shared-disk check refused the distributed stack; `container_name` clashed with
other deployments; the nodes ran as root without need; HAProxy `timeout check 1s` turned one dead node into a
whole-cluster outage; a restarted node received traffic before it was ready (needs HAProxy 3.2); the benchmark
script looked up containers by fixed name; the open files limit disabled the descriptor cache.

Open: see "Open items".

## Findings about upstream

- `helm/rustfs-ha/Chart.yaml` at tag 1.0.7 says `version` and `appVersion` "1.0.4". The chart templates use
  `image.rustfs.tag | default .Chart.AppVersion`, so an unmodified chart deploys the 1.0.4 image. The layer's values
  pin the 1.0.7 image explicitly (tag and digest) in `values.yaml` and `values-production.yaml`. Read-only
  standalone mode needs 1.0.4, which is what the chart would deploy by default.
- `entrypoint.sh` line 250, `[ "$END" -eq "$END" 2>/dev/null ]`, is flagged by shellcheck as a syntax error but is
  not a runtime bug. The redirection is removed from the argument list by the shell, so `]` is still the last
  argument. Checked with the image's own shell (busybox ash) for a number, a word and an empty string: the
  upstream form and the quoted form give the same results, and the distributed volume expansion works in the
  official image. The layer's edit only silences the linter.
- The upstream image symlinks `/opt/rustfs/events` and `/opt/rustfs/audit` into `/data/.rustfs/`; on a read-only
  data volume those targets are not writable. 1.0.4 starts anyway.
- Bucket metadata refresh: every 15 minutes in 1.0.7 (`BUCKET_METADATA_REFRESH_INTERVAL`,
  `crates/ecstore/src/bucket/metadata_sys.rs:61`). IAM reload every 120 s (`crates/iam/src/manager.rs:229`).
- Admin API is under `/rustfs/admin/v3`. The image is Alpine, runs as uid and gid 10001 and ships curl.
- Rolling restarts: `docs/operations/rolling-restart.md` in upstream's repository.

## Security advisories

`gh api repos/rustfs/rustfs/security-advisories --paginate` on 2026-12-12 returned 44 published advisories. The newest
affected range is `<= 1.0.1` (fixed in 1.0.2). None lists a range that includes 1.0.4 or 1.0.7. Only published
advisories are visible; check again before relying on this. Issue #10260 is a startup regression, not an advisory.

## Durability

Default is `RUSTFS_DURABILITY_MODE=strict` (`crates/ecstore/src/disk/local.rs:1962-2036`). Other settings:
`relaxed`, `none`, the legacy `RUSTFS_DRIVE_SYNC_ENABLE`, `RUSTFS_NEW_BUCKET_DURABILITY_MODE`, a per-bucket
override through the admin API, and `RUSTFS_RUNTIME_FSYNC_BLOCKING_THREADS` (default 64). Strict fsyncs shard data,
xl.meta and the parent directory of commit renames; relaxed fsyncs shard data only. Whether a PUT is acknowledged
only after the fsync was not traced. On one host, replicas read through the same page cache, so they can see data
the writer has not synced; after a writer crash a replica may have served data that is not on disk.

## Open items

- Default credentials are only warned about by the entrypoint. The earlier layer refused them. Decision needed:
  add a refusal in the compose files (not possible in compose syntax for a value comparison) or in a wrapper.
- 1.0.5 and 1.0.6 were not tested for read-only start.
- Bucket configuration on 1.0.4 replicas did not refresh within 20 minutes (see `docs/REPLICA-CONSISTENCY.md`);
  restart replicas after bucket configuration changes.
- Helm read-only mode was not installed on a cluster. `Dockerfile`-based and source builds were not run.
- The single-host distributed stack bypasses the shared-disk check; only a multi-disk deployment tells how the
  1.0.7 check behaves on real disks.
- Scanner and heal switches on 1.0.4 are unproven (see above).

## Static validation done

- `docker compose config` for the four test stacks; the stacks fail with a clear message when a credential is
  missing. `haproxy -c` for the three configs in the 3.2.28 image. `helm lint` and `helm template` (Helm 4.3.3)
  for the default, standalone, read-only, HPA and production cases, including the pinned image string.
- `shellcheck` on `benchmark.sh` and `entrypoint.sh`, clean. No Python was changed.
