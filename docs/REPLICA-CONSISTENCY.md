# Read-only replicas: what works and what does not

Status: read-only replicas (one writer, several read-only processes on the same data) work with the official
1.0.4 image, with a 1.0.4 or a 1.0.7 writer, inside the limits below. They do not work with a 1.0.7
replica. Everything here was run on one Linux host (kernel 6.8, Docker 29.10, official images by digest) on
2026-12-12 unless it says "not verified".

## What a replica is

There is no read-only mode in RustFS. A replica is a normal standalone process (`RUSTFS_VOLUMES=/data`)
started on a volume that another process owns. What keeps it from writing is what surrounds it:

| Safeguard | Where | Measured |
|-----------|-------|----------|
| Read-only mount (`:ro`, or `readOnly: true` on the Kubernetes volume) | compose files, Helm `mode.standalone.readOnly` | A PUT, DELETE or bucket create sent straight to a 1.0.4 replica returns 500 InternalError and changes nothing on the writer. |
| Scanner and heal off (`RUSTFS_SCANNER_ENABLED=false`, `RUSTFS_HEAL_ENABLED=false`) | compose files, Helm | Not proven on 1.0.4 (no scanner log line appeared in any variant). The `:ro` mount makes it harmless anyway. |
| HAProxy answers 405 to anything but GET, HEAD and OPTIONS | `deploy/haproxy/readonly.cfg`, `deploy/haproxy/cached.cfg` | PUT, DELETE and POST through the proxy return 405. It also blocks POST based reads such as SelectObjectContent. |

Writes go to the writer directly, never through the read proxy.

## 1.0.7 refuses to start on a read-only data directory

`LocalDisk::new` calls `check_startup_writable` for the data root and again for eight `.rustfs.sys` directories
(`crates/ecstore/src/disk/local.rs`, around lines 8017 and 8236, function at 8643). It creates a file named
`.rustfs-write-check-*` in each (`PublicationRoot::check_writable`, `crates/ecstore/src/disk/os.rs`, around line
5476). On a read-only mount that fails: `[FATAL] Server runtime failed: Io error: Read-only file system (os error
30) at path "/proc/self/fd/10/./.rustfs-write-check-..."`. No variable skips it (`RUSTFS_UNSAFE_BYPASS_DISK_CHECK`
only covers the endpoint topology check). In the layer's stack the replicas restart in a loop.

Upstream issue rustfs/rustfs#10260 tracks it: open, label `S-reproducing`, no comment or fix when checked. The
upstream issue template also lists NFS, SMB and other shared filesystems as unsupported storage.

Mounting tmpfs over only the `.rustfs.sys` directories does not help: the data root is probed first, and it
is the volume mount itself. Tested with `--tmpfs` on five of the directories over a `:ro` bind mount: same
fatal error on the root file.

## Option 1: 1.0.4 replicas on the same volume (works, with limits)

Tested through the layer's stack (`deploy/compose/readonly.yaml`, default image 1.0.4), and with a 1.0.7
writer by setting `RUSTFS_WRITER_IMAGE`.

Does 1.0.4 read what 1.0.7 wrote? Yes, for everything tried, written by a 1.0.7 writer with the default
`strict` durability mode, read by a 1.0.4 replica on a `:ro` mount, checksum compared with what was uploaded:

| Case | Result |
|------|--------|
| Inline objects (100 B, 20 KB), 0 bytes, 128 KiB and 128 KiB + 1 byte, 1 MiB | Correct |
| Multipart, 40 MB and 100 MB | Correct |
| Versioned bucket: three versions, then a delete marker | Version listing identical to the writer's; each version has the right content; latest is 404 |
| Overwrite, delete and new object on the writer | Visible on the replica on the next request (about 1 s including client start) |
| Concurrent writer churn (6 threads, 17000 puts and deletes) while the replica reads | 944 reads of fixed objects all correct, churned keys either whole (3000 bytes) or NoSuchKey; no 5xx, no error in the replica log |
| Direct write, delete, bucket create on the replica | 500 InternalError, nothing changed on the writer |
| Replica restart | No writes to the volume needed |

Not tested: server-side encryption, compressed objects, lifecycle or tiered objects, replicated objects,
objects larger than a few hundred MB, 1.0.5 and 1.0.6. A later 1.0.x may change the on-disk format; upgrade
the writer to a newer release only after reading its notes and testing the 1.0.4 replicas against it.

Same-version topology on 1.0.4 (writer and replicas): the smoke test passed (small GET, HEAD, 100 MB multipart
checksum, range read, paginated list, presigned GET, 405 for writes). Failure test with 8 reader threads and
59004 GETs through HAProxy: kill a replica at 10 s and restart it at 40 s, kill the writer at 55 s and restart
it at 90 s: 0 errors, slowest request 2.0 s, HAProxy marked the dead replica down about 5.3 s after the kill and
up again about 4 s after the restart. Reads do not depend on the writer being up.

Costs and limits:

- The replicas run an old release and miss every fix after it. No published advisory covers 1.0.4 (the
  newest published ones are fixed in 1.0.2), but only published advisories are visible.
- Bucket configuration is cached in each replica's memory. A replica that has already read a bucket keeps its
  old versioning, tag, policy and similar settings: after the writer enabled versioning on a bucket, two of four
  replicas had not seen it after 20 minutes of polling (the other two had not read that bucket before the change
  and saw it at once). 1.0.7 refreshes every 15 minutes; 1.0.4 showed no refresh in 20 minutes. Treat bucket
  configuration changes as taking effect only after the replicas restart, and do the restart before relying on a
  new policy, lock or versioning setting.
- IAM changes (users, policies, revoked keys): 1.0.7 reloads every 120 s. The 1.0.4 interval was not measured.
  A revoked key can keep reading on a replica for some time. To make revocation immediate, restart the replicas.
- Root credentials are per process, from the environment. Rotate on every container at once.
- Reads see the writer's data as soon as the writer has written it into the page cache, not when it is
  synced. With the default `strict` mode the writer fsyncs at commit; with `relaxed` or `none` a writer
  crash can leave a replica having served data the disk does not have. Replicas on another host over a
  network filesystem depend on that filesystem; upstream does not support it.
- The writer is a single point of failure for writes, and the shared volume for everything.

## Option 2: 1.0.7 replica on an overlayfs (not safe)

Tried because a writable layer lets 1.0.7 pass its write probe. The probe and the store init succeed. The
overlay was built both ways: mounted inside the container (`mount -t overlay`, lower bind-mounted `:ro`) and as a
Docker volume with the `local` driver (`type=overlay`), as root and as uid 10001, upper on tmpfs (`/dev/shm` and
`--tmpfs`) and on ext4, writer stopped, running, under heavy write load, and after `kill -9` of the writer, with
scanner and heal on and off, and restarting the replica on a used upper layer. All of these started and became ready
in about 2 s and served correct reads. The earlier "init retry budget exhausted" failure was not reproduced. That
message comes from `crates/ecstore/src/store/init.rs` (line 701), after eleven failed attempts of `ec.init()` that each
log `init err: <cause>`; the cause line was not captured in the failed attempt, so it is still unknown. If it
shows up again, read the `init err` lines at ERROR level first.

Why it is still not acceptable:

1. Stale reads. After the writer overwrote an object or deleted it, the replica kept returning the old version
   and the deleted object for as long as the overlay stayed mounted (checked for 30 s; the replica's own view of
   the directory showed the old inode with link count 0). New objects appeared at once. Restarting the
   container, which remounts the overlay, showed the new state. The kernel documentation says: "Changes to the
   underlying filesystems while part of a mounted overlay filesystem are not allowed" and that the behavior is
   then undefined. The writer changes the lower layer all the time, by design.
2. Writes are acknowledged and go nowhere. A PUT, DELETE, bucket create and bucket versioning change sent
   directly to the overlay replica all returned success. They landed in the upper layer: the replica served
   them (including a deleted object disappearing) while the writer never saw any of it. This is a correctness
   hazard. The HAProxy method filter is then the only protection, and a request that reaches the replica by
   another path (the container network, a port mapping) diverges the replica silently.
3. The lower layer was not modified by the replica: with scanner and heal on and five direct writes, the
   name, size and mtime of all 36 files under the lower directory were identical before and after (checked
   with a stopped writer). So the writer's data is safe from the replica, which is the main thing to know
   about running two 1.0.7 processes on one directory in this form. With a running writer, replica reads
   under write churn were correct and the writer's log had only its normal start-up warnings.
4. With `redirect_dir` off (the host default) the kernel returns EXDEV for rename of a lower or merged
   directory (kernel documentation). That did not stop the start here, but it is another place where an
   overlay differs from a plain filesystem.

Conclusion: do not use an overlay for a replica.

## Option 3: object data cache on replicas (approach D)

The cache only exists in 1.0.7, and a 1.0.7 replica cannot run read-only, so D has no supported form. The cache
itself was tested on a read-write 1.0.7 node that shared the data directory with a second 1.0.7 process (the
writer), scanner and heal off, never written through:

| Setting | Result |
|---------|--------|
| `RUSTFS_OBJECT_DATA_CACHE_ENABLE=true` only (mode `fill_buffered_only`) | 6 lookups, 0 hits, 0 fills for 200 KB GETs. No benefit. |
| plus `RUSTFS_OBJECT_DATA_CACHE_MODE=fill_materialize_enabled` | 5 GETs: 4 hits, 1 fill. |
| Writer overwrites the object, replica GETs right after (three times, then once with the same size) | New content every time, never stale. |
| Writer deletes the object | HEAD and GET return 404. |

So the key (ETag, size, data dir, modification time, checked after fresh metadata is read) does what the source
says. Stale entries stay in memory until they expire (`entries` kept growing, `invalidations` 0 on the replica).
Hits are faster than misses, so a client can learn that others read an object recently.
Stats: `GET /rustfs/admin/v3/object-data-cache/stats`, signed with SigV4 (service `s3`).

The compose file for D sets the materialize mode, and stays labeled experimental.

## Caches in front of replicas

- HAProxy cache (approach C): no invalidation. A hit does not ask RustFS anything, so a stored response survives the
  object changing or being deleted, for up to `max-age` (300 s). `deploy/haproxy/cached.cfg` never uses the cache for a
  request with credentials or a query string (so presigned URLs are not cached) and stores only responses marked
  `public`, `max-age` or `s-maxage`. 1.0.7 sends `Vary: Origin` and no `Cache-Control` on object GETs, so on 1.0.7 it
  stores nothing. Benchmark use only.
- Object data cache (approach D): see above. Not shared between replicas.

## Failover

HAProxy probes `/health/ready` (`/health` is liveness only). The replica stack with 1.0.4 behaved as in the
failure test above. The 1.0.4 replicas answered within the 1 s check timeout in every run. Distributed 1.0.7 nodes are
different (their readiness answer takes about 1 s with a peer down), which is why that config uses 3 s.

## Recommendation

- Supported by this layer, with the warnings above: 1.0.4 replicas (same version, or behind a 1.0.7 writer), HAProxy
  405 filter kept, writes sent to the writer only, bucket configuration changes treated as not immediately visible,
  restart the replicas after policy, versioning or IAM changes that must take effect.
  The same-version 1.0.4 topology is the most proven. The 1.0.7 writer with 1.0.4 replicas passed the smoke and read
  matrix, not the failure test, and carries the unknown of future format changes.
- Not supported: any 1.0.7 replica (it does not start read-only; the overlay form returns stale data and acknowledges
  writes), approach D, and approach C outside benchmarks.
- If none of the above is acceptable, use approach A (distributed): it needs no read-only trick.
