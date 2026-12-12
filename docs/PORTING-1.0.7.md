# Porting the HA layer to RustFS 1.0.7

Base: upstream tag `1.0.7` (commit `03c8a1733`, 2026-11-26), cloned from https://github.com/rustfs/rustfs.
Branch: `ha-layer`. Nothing was pushed, and no remote other than upstream `origin` exists.
Source of the layer: branch `improvements-2026-11` of the old HA study, which was
copied from upstream commit `af6c32efa` (after 1.0.0-alpha.83). Where the hardening branch
`fix/publication-hardening` had fixes, their intent was taken from there. At the
time of writing that branch had changed the Helm chart, the entrypoint and `Dockerfile.local`, and had an
uncommitted change to the observability compose file, none of which could be copied as files because the base
moved.

Only static checks were done on this machine. The one runtime test is the read-only start described in the
"Read-only replicas" section.

## Result in one paragraph

The distributed topology (approach A) carries over and only needs a runtime run. The read-only replica
topologies (B, C, D) do not start with the official 1.0.7 image: 1.0.7 refuses a read-only data directory at
startup, and upstream has an open issue about it. The old file cache is gone and had no direct replacement; the
HAProxy cache (C) does not depend on it, and the in-process cache (D) has a new mechanism with different
settings. The metrics patch, the dependency pins, most of the Helm changes and most of the Docker changes are
already in upstream or obsolete and were dropped.

## Commits on `ha-layer`

1. Add HA benchmark stacks and HAProxy configs, adapted to 1.0.7
2. helm: add read-only standalone mode, HPA and a production values example
3. docs: add scaling, replica consistency and PBS integration guides
4. Add example env file and mount ordering for the systemd unit
5. Remove upstream tooling configuration not used by this project

## File table

| Layer file | Result | Reason |
|------------|--------|--------|
| `deploy/compose/distributed.yaml` | adapted | Image default is the official 1.0.7 image pinned by digest (`RUSTFS_IMAGE` overrides), HAProxy pinned by digest, fixed project name, host ports from env. Env vars all exist in 1.0.7. |
| `deploy/compose/readonly.yaml` | adapted, does not start on 1.0.7 | Same changes. `RUSTFS_ENABLE_SCANNER/HEAL` became `RUSTFS_SCANNER_ENABLED/HEAL_ENABLED`. `RUSTFS_FILE_CACHE_TTL_SECS` removed (no such variable). Replicas fail at startup on the `:ro` volume. |
| `deploy/compose/cached.yaml` | adapted, does not start on 1.0.7 | As above. The HAProxy cache itself is independent of RustFS. |
| `deploy/compose/moka-cache.yaml` | adapted, does not start on 1.0.7 | `RUSTFS_OBJECT_CACHE_*` replaced by `RUSTFS_OBJECT_DATA_CACHE_*` (see below). |
| `deploy/haproxy/distributed.cfg`, `deploy/haproxy/readonly.cfg` | carried unchanged | `haproxy -c` passes on 3.0.30. Health path `/health/ready` still exists and returns 503 when not ready. |
| `deploy/haproxy/cached.cfg` | adapted | Cache now only used for presigned GETs without an Authorization header or cookie, never for private/no-store responses. Still benchmark only: a hit outlives revocation and expiry for up to 300 s. |
| `.docker/compose/benchmark.sh` | adapted | Explicit project names and ports, requests/s counts 2xx only, results are labelled as a single hot key per size, shellcheck SC2337 fixed. Still reads one object per size. |
| `.docker/compose/Dockerfile.local` | adapted | `rust:1.99.1-alpine` (workspace needs 1.99.0), `protoc` added, `bootstrap/` and entrypoint path as in the upstream image, no baked credentials or CORS. Not built. Optional, the stacks use the release image. |
| `.docker/compose/.env.example` | adapted | Adds `RUSTFS_IMAGE`. |
| `.docker/compose/benchmark-results/*` | carried as `alpha83/` | Historical numbers from the old snapshot, with a README saying so. |
| `.docker/compose/README.md` | adapted | Section describing the stacks and the 1.0.7 limitation. |
| `.docker/compose/docker-compose.cluster.yaml` | adapted, minimal | Credentials now required (upstream had `rustfsadmin-local` defaults), ports bind to loopback. The bind-mounted local binary stays as upstream has it. |
| `docker-compose.yml`, `docker-compose-simple.yml` | adapted, minimal | Console CORS and Grafana password from the environment. The credential interpolation was already upstream. |
| `entrypoint.sh` | adapted, one fix | `[ "$END" -eq "$END" 2>/dev/null ]` is still a shellcheck syntax error upstream (line 250). Fixed, plus an SC2086 disable for the intentional word splitting. Not carried: the old default-credentials refusal. 1.0.7 only warns (lines 151 and 173). Decision needed. |
| `Dockerfile` (HEALTHCHECK, STOPSIGNAL) | dropped | SIGTERM is already the default. The healthcheck is defined in compose where TLS is handled; upstream's root Dockerfile also downloads a release binary instead of building the tree. |
| `deploy/build/rustfs.service`, `rustfs.run.md` | adapted, minimal | Upstream already moved to `EnvironmentFile`, `rustfs server` and journald. Only `RequiresMountsFor` and the ZFS/LVM mkdir warning were missing. |
| `.env.example` (root) | adapted | Trimmed to the variables the root compose files read. |
| `helm/rustfs-ha/templates/deployment.yaml` | adapted | Standalone `readOnly` mode: required data claim, access-mode check on a live cluster, read-only mounts, per-pod `emptyDir` for logs, scanner and heal off, replicas follow `replicaCount`. |
| `helm/rustfs-ha/templates/pvc.yaml`, `values.yaml` | adapted | `storageclass.dataAccessMode`, `mode.standalone.readOnly`, `terminationGracePeriodSeconds`, optional `startupProbe`, `autoscaling`. |
| `helm/rustfs-ha/templates/statefulset.yaml`, `_helpers.tpl` | adapted, minimal | `terminationGracePeriodSeconds`, startup probe in the shared probe helper. |
| `helm/rustfs-ha/templates/hpa.yaml` | adapted | Standalone only, renders a failure for distributed mode. |
| `helm/rustfs-ha/values-production.yaml` | adapted | Rewritten to upstream value shapes (`topologySpreadConstraints.enabled/constraints`, fail-closed secrets). ServiceMonitor removed. |
| `helm/rustfs-ha/templates/servicemonitor.yaml` | dropped | 1.0.7 has no Prometheus scrape endpoint; metrics go out over OTLP. |
| Helm `drivesPerNode` generalization | dropped | Upstream has it (`rustfs.poolDrives`, pools). |
| Helm `extraEnv` | dropped | Upstream has it. |
| Helm fail-closed credentials (`allowDefaultCredentials`) | dropped | Upstream fails closed with `secret.allowInsecureDefaults` (`templates/secret.yaml`). |
| Helm topologySpread / PDB default | dropped | Upstream has `topologySpreadConstraints.{enabled,constraints}`; PDB stays off by default and is turned on in the production values. |
| `docs/SCALING.md`, `docs/PBS-INTEGRATION.md` | carried, edited | SCALING: ServiceMonitor, old metric names and the HPA text changed. PBS: unchanged. |
| `docs/REPLICA-CONSISTENCY.md` | rewritten | Old version described the removed file cache and an old bucket-metadata behavior. |
| `docs/IMPLEMENTATION.md`, `docs/DEPENDENCY-NOTES.md` | dropped | They describe the metrics patch, the file cache change and the dependency pins, all obsolete. |
| `crates/ecstore/src/file_cache.rs` | dropped | Upstream deleted it (PR #2258). Not ported back. |
| `rustfs/src/server/http.rs` metrics patch, Grafana dashboard label rename | dropped | See "Metrics labels". |
| `Cargo.toml`/`Cargo.lock` pins, `crates/obs`, `crates/s3select-api` build fixes | dropped | Upstream lockfile wins. |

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

Removed: `RUSTFS_FILE_CACHE_TTL_SECS` (it only existed in the old layer). `RUSTFS_OBS_LOG_ROTATION_SIZE_MB` is
only mentioned in a doc comment (`crates/config/src/constants/app.rs:334`), not read as a constant; not verified further.
`RUSTFS_OPTS` and `RUSTFS_UID/GID/USERNAME/GROUPNAME` appear only in the old Dockerfile and systemd paths, not as
server variables. Health paths `/health` and `/health/ready` exist (`rustfs/src/server/layer.rs:2309-2311`,
`rustfs/src/server/health.rs`). `/health/ready` covers storage, IAM, lock quorum and peer health.

## The file cache and the "cached" approaches

The old layer had two different things called cache, and only one used `file_cache.rs`:

- **Approach C (HAProxy cache):** caches GET 200 responses in HAProxy. It never touched RustFS code. Carried over.
  Per the HAProxy documentation, a request with an `Authorization` header is not cached, which is why the
  benchmark uses presigned URLs. No invalidation. A hit does not ask RustFS to re-check anything.
- **The file cache (`RUSTFS_FILE_CACHE_TTL_SECS`)** only served listing, scanner and RPC metadata reads. Gone in
  1.0.7 with no equivalent setting. The thing in 1.0.7 that comes closest is the descriptor cache for shard files
  (`FD_CACHE_TTL` 5 s, 512 entries, `crates/ecstore/src/disk/local.rs:5728-5734`, described in
  `docs/architecture/local-descriptor-cache.md`), which is not configurable by environment.
- **Approach D (moka object cache):** the replacement is the object data cache
  (`crates/object-data-cache`, `rustfs/src/app/object_data_cache/`). What is cached: whole object bodies, in
  process memory. Off by default (`ObjectDataCacheConfig::default`, `crates/object-data-cache/src/config.rs:106-120`).
  Configured by `RUSTFS_OBJECT_DATA_CACHE_{ENABLE,MODE,MAX_BYTES,MAX_MEMORY_PERCENT,MAX_ENTRY_BYTES,TTL_SECS,TIME_TO_IDLE_SECS,MIN_FREE_MEMORY_PERCENT,FILL_CONCURRENCY_PER_CPU,FILL_CONCURRENCY_MAX,IDENTITY_KEYS_MAX}`
  (`crates/config/src/constants/runtime.rs:150-160`). Defaults: 5% of memory, 1 MiB entries, TTL 60 s, idle 30 s.
  `ENABLE=true` alone selects `fill_buffered_only`; `fill_materialize_enabled` also fills from streamed bodies
  (`adapter.rs:358-366`, `parse_object_data_cache_mode` at 406). How it is invalidated: the key holds bucket, object, version, ETag, size, data dir and
  modification time, and a lookup runs after fresh metadata has been read, so a changed object misses.
  Explicit invalidation after put, delete, copy, multipart completion, prefix and bucket delete is process-local and
  only frees memory (`crates/object-data-cache/src/lib.rs:20-27`, `rustfs/src/app/object_data_cache/invalidation.rs`).
  Admin endpoints: `GET /rustfs/admin/v3/object-data-cache/stats`, `POST .../flush`. The documented side channel:
  a hit is faster than a miss, so readers can learn whether others read an object recently.
  So approach D still has an equivalent. It is kept, but cannot be run until replicas can start.

## Read-only replicas (item 4)

How the old project did it: a normal standalone process on a shared volume, mounted `:ro` (compose) or with
`readOnly: true` (Helm), scanner and heal off, `RUSTFS_FILE_CACHE_TTL_SECS` short, HAProxy 405 for non-reads.
There is no server flag.

What 1.0.7 does: `check_startup_writable` (`crates/ecstore/src/disk/local.rs:8643`, called at 8017 for the data
root and at 8236 for eight `.rustfs.sys` directories) creates `.rustfs-write-check-*` in each
(`PublicationRoot::check_writable`, `crates/ecstore/src/disk/os.rs:5476`). It is unconditional. No variable skips it
(`RUSTFS_UNSAFE_BYPASS_DISK_CHECK` only covers endpoint topology checks, `crates/ecstore/src/layout/endpoints.rs:1600`).

Reproduction with the official image, digest `sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`:

```
docker volume create v
docker run -d --name w -p 127.0.0.1:39000:9000 -v v:/data -e RUSTFS_ACCESS_KEY=... -e RUSTFS_SECRET_KEY=... IMAGE
# create a bucket (4+ characters) and put an object with curl --aws-sigv4, then stop and remove w
docker run -d --name ro -v v:/data:ro -e RUSTFS_ACCESS_KEY=... -e RUSTFS_SECRET_KEY=... IMAGE
docker logs ro
```

- `rustfs/rustfs:1.0.7`: exits with `[FATAL] Server runtime failed: Io error: Read-only file system (os error 30) at path "/proc/self/fd/18/./.rustfs-write-check-..."`.
- `rustfs/rustfs:1.0.4` on a volume it wrote: starts, `/health/ready` 200, GET 200, PUT and DELETE 500.
- 1.0.7 with an overlayfs (read-only lower volume, tmpfs upper) on a volume the 1.0.7 writer had initialized:
  failed with `store init failed: init retry budget exhausted`; cause not found. On an empty volume the same
  overlay started, but then everything lives in tmpfs, which is not a replica.

Upstream stance: issue rustfs/rustfs#10260, opened 2026-12-10, open, label `S-reproducing`, no comments, no linked
fix. Its supported-storage checkbox and the issue templates exclude NFS/SMB and other shared filesystems.

Options (details in `docs/REPLICA-CONSISTENCY.md`): treat B, C, D as unavailable on 1.0.7; run replicas on 1.0.4
(no published advisory covers it, see below, but it misses later fixes and mixes versions on one volume; 1.0.5 and
1.0.6 not tested); an overlay (not working, and unsupported by the kernel when the lower layer changes); or patch
or wait for upstream. If any of these is used, the HAProxy 405 filter must stay, because writes that reach a tmpfs
layer succeed silently.

## Metrics labels (item 5)

1.0.7 already uses bounded labels. `HttpMethodMetrics` uses only `method` and `HttpStatusClassMetrics` only
`status_class` (`rustfs/src/server/http.rs:279-305`, label names at 128-129). No raw URI path is a label, and
`key_request_uri_path` appears nowhere in the tree. The patch and the Grafana label rename were dropped.

## Security advisories (item 7)

`gh api repos/rustfs/rustfs/security-advisories --paginate` on 2026-12-12 returned 44 published advisories. The
newest affected range is `<= 1.0.1` (fixed in 1.0.2), published 2026-12-08 (GHSA-cg33-pxfp-qcj3, and the
2026-10-18 group). None lists a range that includes 1.0.7, or 1.0.4. The API only shows published ones; draft or
embargoed advisories are not visible, so "no newer tag needed" is limited to what is public. Check again before
publishing, and note that issue #10260 is a startup regression, not an advisory.

## Durability (coordinator item 1)

Default is `RUSTFS_DURABILITY_MODE=strict` (`crates/ecstore/src/disk/local.rs:1962-2036`,
`docs/operations/durability-modes.md`). Settings: `RUSTFS_DURABILITY_MODE=strict|relaxed|none`, legacy
`RUSTFS_DRIVE_SYNC_ENABLE` (default true; `false` means `legacy-off`, no fsync even for system metadata),
`RUSTFS_NEW_BUCKET_DURABILITY_MODE` (`inherit` by default), a per-bucket override through the admin API, and
`RUSTFS_RUNTIME_FSYNC_BLOCKING_THREADS` (default 64, `crates/config/src/constants/runtime.rs:64-65`). Strict
fsyncs shard data, xl.meta and the parent directory of commit renames (`os.rs`, the grouped directory fsync
around lines 645-665 and 1078-1090). Relaxed fsyncs shard data only. None fsyncs none of it except system-critical
namespaces. Whether a PUT is acknowledged only after the fsync was not traced and is not claimed here.
Replicas: on one host they read through the same page cache, so unsynced data is visible to them; a crash of the
writer can then mean a replica served data that is not on disk afterwards. Across hosts, visibility depends on the
network filesystem, which upstream does not support.

## Other 1.0.7 facts recorded

- Bucket metadata refresh: every 15 minutes (`BUCKET_METADATA_REFRESH_INTERVAL`,
  `crates/ecstore/src/bucket/metadata_sys.rs:61`). The old snapshot had none.
- IAM reload on a 120 s timer (`crates/iam/src/manager.rs:229`).
- API rate limiting: `RUSTFS_API_RATE_LIMIT_{ENABLE,RPM,BURST,BUCKET_RPM,BUCKET_BURST}`
  (`crates/config/src/constants/api.rs`).
- Admin API is under `/rustfs/admin/v3`. The image is Alpine without bash, runs as uid/gid 10001 and ships curl
  (checked in the digest-pinned image).
- The root `Dockerfile` downloads the latest release binary and does not build the tree. The tree's own
  Dockerfiles compile with Rust 1.99.1 (`Dockerfile.source`, `Dockerfile.decommission-local`), and `Cargo.toml`
  requires 1.99.0 (`rust-version`). A report that they use 1.86/1.91 and require 1.93 does not match this tag.
- Rolling restarts: `docs/operations/rolling-restart.md`. Unchanged chart gaps: upstream has no ServiceMonitor,
  PrometheusRule or NetworkPolicy template; only the HPA was added here.
- The upstream image symlinks `/opt/rustfs/events` and `/opt/rustfs/audit` into `/data/.rustfs/` (Dockerfile lines
  115-119). On a read-only data volume those targets are not writable. Not tested because startup fails first.

## What still needs runtime testing

Approach A (distributed):

```
export RUSTFS_ACCESS_KEY=$(openssl rand -hex 12) RUSTFS_SECRET_KEY=$(openssl rand -hex 24) HAPROXY_STATS_PASSWORD=$(openssl rand -hex 16)
cd deploy/compose
docker compose -f deploy/compose/distributed.yaml up -d
curl -sf http://127.0.0.1:8090/health/ready
../../scripts/bench/benchmark.sh distributed        # needs hey, curl >= 7.75, openssl
docker compose -f deploy/compose/distributed.yaml down -v   # only removes project rustfs-ha-test-distributed
```

Check that four nodes reach ready with `RUSTFS_VOLUMES=http://node{0...3}:9000/data/rustfs{0...3}`, that the
`user: root` plus `mkdir` command still matches the image entrypoint, and that HAProxy marks all four up.
Ports are `RUSTFS_PROXY_PORT`, `RUSTFS_WRITER_PORT` and `HAPROXY_STATS_PORT`. The compose files use fixed container
names, so run one stack at a time and do not use them on a host where those names or ports are taken.

Approaches B, C, D: they cannot start with 1.0.7 (above). To exercise the rest of the layer anyway, use
`RUSTFS_IMAGE=rustfs/rustfs:1.0.4`, which starts read-only (not tested with the compose files; also check that
1.0.4 honors `RUSTFS_SCANNER_ENABLED`, since only the `RUSTFS_ENABLE_*` names are certain there). Then:
`../../scripts/bench/benchmark.sh readonly`, `../../scripts/bench/benchmark.sh cached` (needs the AWS CLI), `../../scripts/bench/benchmark.sh moka` (the object data
cache settings do not exist in 1.0.4, so D means nothing there).

Also to verify: object data cache hit rate and the `fill_buffered_only` versus `fill_materialize_enabled` choice
(read the stats endpoint), whether replicas serve an overwritten object correctly, `Dockerfile.local` building
on musl, the Helm read-only mode against a real RWX volume, and the `/health/ready` path with a stopped peer.

## Static validation done

- `docker compose config` for all four test stacks with dummy values, and for the cluster and both root files.
  The test stacks fail with a clear message when a credential is missing.
- `haproxy -c` for all three configs, in `haproxy:3.0.30-alpine` (3.0.30), exit 0. Server names do not resolve
  outside Docker, which only produces notices.
- `helm lint` and `helm template` (Helm 4.3.3): default with credentials, default without credentials (fails as
  intended), standalone, read-only with a claim, read-only without a claim (fails as intended), HPA standalone,
  HPA distributed (fails as intended), and the production values.
- `shellcheck` on `benchmark.sh` and `entrypoint.sh`, clean. No Python was changed, so `ty` was not needed.
- Not done: any Rust build or test, `Dockerfile.local` build, helm install on a cluster.
