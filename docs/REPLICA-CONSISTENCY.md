# Read-only replicas on RustFS 1.0.7

Status: the replica approach (one writer, several read-only processes on the same data) does not work
with the official 1.0.7 image, and upstream does not support it. This page records what was checked, so
the decision about the approach can be made on facts. Items marked "not verified" were read from source
and not run.

## What a replica is

There is no read-only mode in RustFS. A replica is a normal standalone process (`RUSTFS_VOLUMES=/data`)
started on a volume that another process owns. The things that keep it from writing are mount options and
settings around it:

| Safeguard | Where |
|-----------|-------|
| Read-only mount (`:ro`, or `readOnly: true` on the Kubernetes volume) | compose files, Helm `mode.standalone.readOnly` |
| `RUSTFS_SCANNER_ENABLED=false`, `RUSTFS_HEAL_ENABLED=false` | compose files, Helm (the old `RUSTFS_ENABLE_*` names still work as deprecated aliases) |
| HAProxy answers 405 to anything but GET, HEAD and OPTIONS | `deploy/haproxy/readonly.cfg`, `deploy/haproxy/cached.cfg` |

Writes go to the writer directly, never through the read proxy.

## 1.0.7 refuses to start on a read-only data directory

`LocalDisk::new` calls `check_startup_writable` for the data root and again for eight `.rustfs.sys`
directories (`crates/ecstore/src/disk/local.rs`, around lines 8017 and 8236, function at 8643). It creates a
file named `.rustfs-write-check-*` in each directory (`PublicationRoot::check_writable`,
`crates/ecstore/src/disk/os.rs`, around line 5476). On a read-only mount that fails, and startup ends with
"Read-only file system (os error 30)". No environment variable or flag skips it. `RUSTFS_UNSAFE_BYPASS_DISK_CHECK`
only affects the endpoint topology checks (`crates/ecstore/src/layout/endpoints.rs`).

Reproduced with the official image `rustfs/rustfs:1.0.7` (digest `sha256:69bd3c4d...`, amd64) on a Docker volume
mounted `:ro`: the container exits within seconds with
`[FATAL] Server runtime failed: Io error: Read-only file system (os error 30) at path "/proc/self/fd/18/./.rustfs-write-check-..."`.
The same volume, initialized by `rustfs/rustfs:1.0.4` and mounted `:ro`, starts with 1.0.4, `/health/ready` returns
200, a GET returns the object, and a PUT or DELETE returns 500 InternalError.

Upstream issue rustfs/rustfs#10260 ("RustFS 1.0.7 does not start on a read-only data directory (1.0.4
does)") reports the same thing. It was open on 2026-12-12 with the label `S-reproducing`, no maintainer
comment and no linked fix. The upstream issue template also lists NFS, SMB and other shared filesystems as
unsupported storage.

## Options

1. Declare the replica approach unavailable on 1.0.7 (what the compose files in this branch assume; they stay
   for reference and for a future release that skips the check).
2. Pin the replicas to a release that still starts read-only. Tested: 1.0.4. No published security advisory
   lists a range that includes 1.0.4 (the newest ones are fixed in 1.0.2), but 1.0.4 lacks every fix after it,
   and the writer and replicas would run different versions on the same data. Not verified: 1.0.5 and 1.0.6.
3. Overlay a writable layer (tmpfs) over the read-only volume. Tried once with overlayfs in the container
   (lower = the read-only volume, upper = tmpfs): the server then failed in store init
   ("init retry budget exhausted"). The cause was not diagnosed. Even if it worked, writes would succeed into
   the tmpfs layer and be lost on restart, and the kernel documents changing the lower layer under a mounted
   overlay as unsupported, which is what the writer does. A plain tmpfs over single directories cannot work,
   because the probed directories (`/data`, `.rustfs.sys`, `buckets`, `config`, `datausage`) hold the data
   the replica has to read. The HAProxy 405 filter would have to stay in place.
4. Ask upstream for a read-only mode (issue #10260) or carry a patch. Out of scope here.

## If a read-only start becomes possible again

How replicas see changes, from the 1.0.7 source (not verified at runtime):

| State | Visibility on a replica |
|-------|-------------------------|
| New and overwritten objects | A GET resolves object metadata from disk each time. Shard files live under a data directory that changes on every write, and the descriptor cache for them (`FD_CACHE_TTL` = 5 s, `crates/ecstore/src/disk/local.rs`) holds immutable shard files, so an overwrite should not be served stale. Not verified. |
| Object data cache (`RUSTFS_OBJECT_DATA_CACHE_*`) | The key includes ETag, size, data dir and modification time, and the lookup runs after fresh metadata was read, so an overwrite misses (`crates/object-data-cache/src/lib.rs`, "Correctness boundary"). Invalidation is process-local and only frees memory. Not verified. |
| Bucket configuration (policy, versioning, lock, CORS, lifecycle, tags) | Refreshed every 15 minutes (`BUCKET_METADATA_REFRESH_INTERVAL`, `crates/ecstore/src/bucket/metadata_sys.rs`, line 61). The old snapshot never refreshed. |
| IAM users, service accounts, policies | Reloaded every 120 s (`crates/iam/src/manager.rs`, line 229). A revoked user can keep reading for up to two minutes. |
| Root credentials | Per process, from the environment. Rotate everywhere at once. |

Revocation is therefore not immediate. If it has to be, restart the replicas or take them out of the proxy
first.

Durability: with the default `RUSTFS_DURABILITY_MODE=strict` the writer fsyncs shard files, xl.meta and
directory entries at commit. In `relaxed` and `none` mode metadata commits stay in the page cache. Replicas on
the same host read through the same page cache, so they see data the writer has not yet synced. If the writer
host crashes, a replica may have served data that the disk does not have afterwards. Replicas on another host
over a network filesystem depend on that filesystem's own consistency, which upstream does not support.
See `docs/operations/durability-modes.md`.

## Caches in front of replicas

- HAProxy cache (approach C): no invalidation. A hit does not ask RustFS anything. Only presigned GETs are
  cached in `deploy/haproxy/cached.cfg`, and a hit survives the object changing, the key being revoked and the
  presign expiring, for up to `max-age` (300 s). Benchmark use only.
- Object data cache (approach D): see above. Not shared between replicas.

## Failover

HAProxy probes `/health/ready` (`/health` is liveness only). `/health/ready` returns 503 when storage, IAM,
lock quorum or peer health is not ready (`rustfs/src/server/health.rs`). A replica that fails two probes leaves
rotation, and reads are retried on another replica. The writer is a single point of failure for writes and
the shared volume for everything. The failure measurements recorded for the old snapshot
(kept on the historical branch, see [HISTORY.md](HISTORY.md)) do not apply to 1.0.7.
