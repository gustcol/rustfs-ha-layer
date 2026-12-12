# RustFS 1.0.7 backup and restore with rclone

This document describes a backup and restore procedure for RustFS 1.0.7 that was built, scripted, and measured in a drill. Every statement about behavior comes from a step that was run; anything that was not run is marked "not tested". The scripts live in `scripts/backup/`.

## 1. Summary

The consumer is an application that stores many small private files per tenant (20 KB to 2 MB), uses put, get, head, delete, and list only, and needs backup and restore with rclone. The procedure works with rclone 1.76.1 against RustFS 1.0.7 using the generic S3 provider (`provider = Other`, path-style requests).

- A backup run copies each bucket to a second, independent RustFS (or to a plain directory), verifies the copy against hashes recorded from the source, and only then removes objects that disappeared from the source. Replaced and deleted objects stay recoverable as object versions on the backup copy.
- A restore copies from the backup copy, never deletes at the destination, and verifies the result against the manifest recorded at backup time. Restores of one object, one prefix, a whole bucket, and a point in time were run and verified byte for byte by an independent client.
- Weak spot found and fixed in the scripts: rclone cannot compare hashes for objects uploaded in multiple parts (their ETag is not an MD5), so a same-size corruption of such an object in the backup copy passed `rclone check` and was not repaired by `rclone sync --checksum`. The scripts now record SHA-256 for exactly those objects by reading the source, and verify the copy against it. See section 8.
- No RustFS server defect was found during the drill. All surprises were rclone behaviors or script bugs; they are listed in section 9.

## 2. Test conditions

All numbers come from one drill on one host. Treat them as an order of magnitude, not as a benchmark.

| Item | Value |
| --- | --- |
| Host class | 64-core, 128-thread x86-64 server (AMD Threadripper PRO class), about 500 GB RAM, NVMe storage, Linux 6.8, Docker 29 |
| Host load | Shared production box. Load average was 30 to 50 during the runs, and starting a container took 7 to 11 seconds |
| RustFS | Official image `rustfs/rustfs` 1.0.7 pinned by digest `sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`; runs as uid 10001; health endpoints `/health` and `/health/ready` |
| Topology | Two independent single-node, single-drive instances (primary and backup target), a third and fourth instance for restore and cold-copy tests. Each container limited to 4 CPUs and 4 GiB |
| rclone | `rclone/rclone` v1.76.1 pinned by digest `sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134`, 4 CPUs and 2 GiB, `--transfers 16 --checkers 32` |
| Independent checker | `scripts/backup/s3lite.py`, a small standard-library SigV4 client, run in a pinned `python:3.12-alpine` image. It shares no code with rclone and is used to seed data, list, download, hash, and compare against manifests |
| Network | A private Docker bridge network. No TLS |
| Dataset | 20,004 objects, 5.35 GB, in four tenant buckets. 20,000 objects between 20 KB and 2 MB (log-normal, median about 150 KB), 4 large objects of 100 to 120 MB (three uploaded as multipart, one as a single PUT), zero-byte objects, keys with spaces, unicode, `+`, `&`, `%`, content types and user metadata on every object |

Container start time matters for the "wall" columns below: each script phase starts a fresh container, and on this loaded host that added 7 to 11 seconds per start. The "rclone" columns are rclone's own elapsed time and are the better measure of work done.

## 3. What is backed up and what is not

| Item | Backed up | Evidence |
| --- | --- | --- |
| Object bytes | Yes | Verified by SHA-256 against a manifest for all 20,004 objects, S3 target and directory target |
| Content type | Yes, S3 target and (on xattr filesystems) directory target | Compared by the independent client; custom types that differ from the file extension survived the directory round trip |
| User metadata (`x-amz-meta-*`) | Yes, with `--metadata` | Same. rclone adds its own `mtime` and `btime` keys (and `mode`, `uid`, `gid`, `atime` from the directory target) to the restored objects |
| Modification time | Kept as metadata `mtime` | The S3 `Last-Modified` of a restored object is the restore time |
| Objects without a usable MD5 (multipart uploads) | Yes, verified by SHA-256 | Section 8 |
| Older versions and delete markers (as history) | Yes on a versioned backup copy, see section 7 | Version ids and delete markers are not reproduced on restore |
| Object-lock retention and legal hold | Recorded at backup time and re-applied to current versions on restore | Section 7 |
| Object tags | Not tested | |
| Bucket configuration (lifecycle, policy, CORS, notifications, quotas) | No | The scripts copy objects only |
| IAM users, policies, access keys | No | Not tested. `rc admin iam` in the image may export them; this was not run |
| SSE-encrypted objects, TLS endpoints, multi-node or erasure-coded clusters | Not tested | |
| Objects over 200 MiB (rclone multipart upload) | Partly. The multipart upload path was exercised once with a 100 MB object and a 5 MB cutoff | Section 6 |

## 4. Design

### 4.1 Layout of the backup repository

For an S3 repository: each source bucket is mirrored under the same name, and a separate archive bucket (default `rustfs-backup-archive`) holds `_inventory/<run id>/<bucket>.{lst,md5sum,sha256sum,meta,locks,endtime}`. For a directory repository: `current/<bucket>/`, `archive/<bucket>/<run id>/`, and `inventory/<run id>/`.

The `lst` file is the key list of the copy after the run. `md5sum` and `sha256sum` are hash lists in `sha256sum` format, recorded from the source at copy time. `meta` holds size and modification time of the SHA-256 entries so unchanged ones are not read again. `locks` lists retention and legal hold per object version. `endtime` holds the end time of the run in UTC and the archive mode.

### 4.2 Phases of one run (`backup.sh`)

1. Guard. List the objects the copy has but the source no longer has. If that is more than `MAX_DELETE_COUNT` (default 1000) or `MAX_DELETE_PERCENT` (default 10) of the copy, exit with code 3 before changing anything.
2. Copy. `rclone copy` source to copy with `--checksum --metadata`. It never deletes.
3. Verify. Record MD5 (from the listing) and SHA-256 (by reading the source, for objects without a usable MD5) and check the copy against them. A mismatch is re-copied once (`REPAIR=1`) and checked again. If it is still wrong, the run exits with code 4 and skips deletions for that bucket. If rclone itself fails during verification (unreachable remote, refused credentials, a key that was not confirmed), the run exits with code 5, "verification could not run", and also skips deletions. Verification never reports success unless rclone exited 0 and confirmed every key.
4. Delete. Only now remove the objects that disappeared from the source: `rclone delete` (a delete marker on the versioned copy) or `rclone move` into the archive area. The list was fixed and counted in phase 1, so the limit never takes effect halfway through.
5. Record. Key list, hash manifests, lock settings, and end time go into the repository.

Other behavior: both sides are probed first and an unreachable side fails in seconds (exit 2). Use `--dry-run` to see what would happen. `--verify full` reads and hashes every object of the copy. `--verify rclone-hash` or `rclone-download` runs `rclone check` as an extra step.

### 4.3 Scripts

| Script | Purpose |
| --- | --- |
| `scripts/backup/backup.sh` | One backup run, parameterized by environment variables (see `scripts/backup/backup.env.example`) |
| `scripts/backup/restore.sh` | Restore one object, a prefix, a bucket, or a point in time, then verify against the manifest |
| `scripts/backup/verify.sh` | Periodic verification of the repository against its own manifests, no source needed. `--mode quick` or `--mode full` |
| `scripts/backup/s3lite.py` | Independent checker and helper (seed, verify, mutate, lock export and import, xattr probe). Passes `ty` |
| `scripts/backup/compose.drill.yml`, `scripts/backup/drill/` | The drill environment and the scripted drill steps 00 to 11 |
| `scripts/backup/lib/` | Shared shell helpers |

All shell scripts are shellcheck-clean. Credentials are only read from the environment and passed to containers by name, never on a command line.

### 4.4 Why a custom checker, and why not rclone's hasher

`s3lite.py` exists because the checker must not share code with rclone, and the pinned rclone image contains only rclone. It is used for seeding, manifests, and verification and could be reduced to those later.

rclone's `hasher` backend was considered and not used. It keeps its hash cache in a local database outside the backup repository and keys it on size and modification time. The scripts store the hash lists inside the repository instead, so they travel with the backup.

## 5. Measured results

### 5.1 Seed

20,004 objects, 5.35 GB, 16 threads: 53.7 s, 372 objects/s, 99.6 MB/s.

### 5.2 Full backup, primary to backup target (first script version, `rclone sync --checksum -M --fast-list`)

| Target | Objects | Bytes | rclone time (4 buckets) | Rate | Requests |
| --- | --- | --- | --- | --- | --- |
| Second RustFS | 20,004 | 5.35 GB | 54.2 s | 99 MB/s, 369 objects/s | Per 5,000-object bucket: about 5,000 GET, 5,000 PUT, 5,000 HEAD (15,015 for the largest) |
| Plain directory | 20,004 | 5.35 GB | 8.4 s | 640 MB/s | not counted |

The HEAD per new object is rclone checking the upload. A repeat run with request logging on took 98.8 s because header dumping is slow; the request counts come from that run and the times above come from a run without it. The whole script took 339 s of wall time, almost all of it container starts.

Verification of this backup: `rclone check` (hash mode) and `rclone check --download` both reported 0 differences on all 20,004 objects. The independent client listed and downloaded every object of the copy and compared SHA-256, content type, and user metadata with the manifest: 0 problems, 12.3 s (434 MB/s). The directory target was verified the same way by SHA-256: 0 problems.

### 5.3 Incremental backup (200 changed, 200 deleted, 200 added in total, 50 of each per bucket)

| Item | Result |
| --- | --- |
| rclone time per bucket | 1.1 to 3.6 s (with request logging) |
| Bytes transferred per bucket | 45 to 59 MB |
| Requests per 5,000-object bucket | About 800 (for example 206 PUT, 119 GET, 404 HEAD, 98 DELETE) |
| No-change run | One listing per side. For a 750-object bucket: 2 list requests and 1 HEAD of the bucket |
| Result | The copy matched the new manifest exactly; the archive area held exactly the 400 replaced and deleted objects with the right bytes |

With `--checksum`, rclone takes the MD5 from the ETag in the listing and does not need a HEAD per object to compare. Without it, rclone would read the modification time from each object's metadata.

### 5.4 Hardened run (current scripts, versioned repository, hash manifests)

| Item | Result |
| --- | --- |
| Full backup of the four tenant buckets | 5,011 / 4,999 / 4,999 / 4,995 objects. rclone copy time 34.8 / 30.3 / 7.3 / 18.1 s. Independent verification of the copy: 0 problems |
| Manifest contents | MD5 for 20,001 single-part objects, SHA-256 for the 3 objects without a usable MD5 (two in one bucket, one in another) |
| Cost of recording SHA-256 | Reads the source objects without MD5: here 3 objects, 330 MiB. Later runs reuse the value when size and modification time are unchanged |
| `verify.sh --mode quick` | Reads only the SHA-256 objects (330 MiB). 367 s wall for four buckets, dominated by container starts |
| `verify.sh --mode full` | Reads every object of the copy (5.35 GB). 353 s wall for four buckets. The wall times do not separate the modes because container start time dominated; the bytes read do: 330 MiB against 5.35 GB |
| Incremental run, 1 percent each of change, delete, add | Per bucket 98 to 114 transfers and 44 to 54 deletions. The copy matched the new manifest. The versioned copy then held 100 older versions and 50 delete markers for one bucket |

Per-phase wall times of one run were 3 to 30 s for the guard, 10 to 41 s for the copy, 35 to 195 s for verification and 10 to 26 s for deletion. All of that is inflated by about 10 s per container start (the guard, copy, manifest build, checks, delete, and record steps each start containers). On a host with native rclone the same run would be much shorter; this was not measured.

### 5.5 Restore drills (verified against the manifest by the independent client, 0 problems each)

| Drill | Objects | Bytes | Wall | rclone time |
| --- | --- | --- | --- | --- |
| Single object | 1 | 22 KB | 6.3 s | 0.1 s |
| One tenant prefix (unicode prefix) | 988 | 239 MB | 24.3 s | 9.3 s |
| All four buckets into an empty server | 20,004 | 5.35 GB | 85.6 s | 44.8 s (about 119 MB/s) |
| Point in time, before the incremental run (archive-area mode) | 20,004 | 5.35 GB | 132 s | 35.1 s |
| One bucket, latest state, versioned repository, manifest-verified | 5,011 | 1.45 GB | copy 44 s, manifest check 26 s | |
| One bucket, point in time from versions (`--at h3`), manifest-verified | 5,011 | 1.45 GB | copy 58 s, manifest check 34 s, 195 s with start-up and bookkeeping | |
| One bucket from the directory target | 4,995 | 1.22 GB | 22.1 s | 11.6 s |
| Point in time from the directory target (archive-area mode) | 5,000 | 1.23 GB | 59.5 s | 25.9 s |

The archive-area point-in-time restore and the directory-target restores were run with the first version of `restore.sh`. After the rewrite for hash manifests, only the versioned-repository restores above were run again; see section 10.

### 5.6 Recovery point and recovery time observed

- Recovery point: the state at the end of the last completed run. With a schedule of N hours the worst case is N hours plus the run duration. The runs here took about 8 s of rclone time for a 1 percent change set and about 54 s for a full copy of 5.35 GB.
- Recovery time: about 90 s wall for a full 5.35 GB restore into an empty server, plus about 30 s to verify against the manifest. A cold copy of the data directory took 115 s to copy and 6 s to start (section 7.5). Time scales with data size; these were 5 GB tests on fast local storage.

## 6. Metadata, ETags, and hashes

| Question | Observed |
| --- | --- |
| Content type and user metadata, S3 to S3 | Preserved exactly. rclone adds `x-amz-meta-mtime` (epoch seconds) and, with `--metadata`, `x-amz-meta-btime` |
| Single-part ETag | MD5 of the content, equal on source and copy |
| Multipart ETag on the source | Not an MD5, for example `33d72c9e657d0d52863d3d2f53d537d0-7` for a 100 MB object uploaded in 16 MiB parts. `rclone hashsum md5` prints an empty hash for it |
| The copy of a multipart object | rclone uploads it as one PUT (its default cutoff is 200 MiB), so the copy has a plain MD5 ETag |
| `rclone check` (hash mode) on a multipart-source object | It cannot compare hashes and falls back to size. It reported the object as matching even after the copy was overwritten with different bytes of the same size. `--download` caught it |
| `rclone sync --checksum` on the same object | Transferred nothing, so it did not repair the damage. `--ignore-times` forced the copy and repaired it |
| Objects rclone uploads in multiple parts (tested with a 5 MB cutoff) | ETag has the `-N` form, rclone stores `x-amz-meta-md5chksum`, and `rclone hashsum md5` returns the correct MD5 through it |
| Modification time | Kept in `x-amz-meta-mtime`; `rclone lsl` shows the original time on the copy. `Last-Modified` on the copy is the upload time |
| Directory target | Content type and user metadata are stored as extended attributes (`user.content-type`, `user.<key>`). Verified on ext4 with objects whose content type differs from the extension. Restoring from the directory adds `mode`, `uid`, `gid`, `atime`, `btime`, and `mtime` to the object metadata |

An S3-side ETag cannot detect rot of the data file behind it. Only reading the data detects it, which is what `verify.sh --mode full` and `--download` checks do.

## 7. Versions, object lock, filesystem copy

### 7.1 Versioning: two strategies, and the default

Tested on a versioned source bucket (several versions, delete markers, a deleted and re-created key, a key with spaces and unicode).

| Strategy | What happens | Verdict |
| --- | --- | --- |
| A. `--s3-versions` on the source | Every version is listed as a separate object named `key-vYYYY-MM-DD-HHMMSS-mmm.ext`. A sync stores each version as a plain object in an unversioned bucket. Delete markers (`--s3-version-deleted`) appear in the listing but cannot be copied ("object not found" errors) | Works for keeping old content as separate objects. Restoring them as versions is not possible, and the names must be mapped back by hand |
| B. Versioned backup copy with a plain sync | The copy bucket has versioning enabled. Replaced objects become older versions, deletions become delete markers. A view of the copy at a time T (`version_at`) shows the state at T, and `rclone copy` from that view restores it | Chosen as the default (`ARCHIVE_MODE=versioning` for an S3 repository) |

Restore reproduces the latest state and any point in time under strategy B: `restore.sh --bucket B` and `restore.sh --bucket B --at RUN_ID` (or `--at-time 'YYYY-MM-DD HH:MM:SS'`). Verified: a one-bucket point-in-time restore of 5,011 objects matched the manifest of that run in the manifest check and in the independent check. A view of a versioned source bucket at three different times showed k1 at version 1, 2, and 3 and the deleted key absent after its delete marker.

Not reproduced: version ids (restored objects are new objects with new ids), the delete markers themselves, and the version history as such. What comes back is the visible state at the chosen time.

The `version_at` setting must be applied to one remote only. Passing `--s3-version-at` as a global flag also applies it to the destination and every write fails with "can't modify or delete files in --s3-version-at mode". The scripts use a per-remote environment setting (`RCLONE_CONFIG_<REMOTE>_VERSION_AT`).

The archive-area mode (`ARCHIVE_MODE=backup-dir`) is still available for repositories without versioning and is the default for a directory repository. It moves replaced and deleted objects into `archive/<bucket>/<run id>/`.

Clocks: point-in-time restore from versions compares the end time recorded by the backup host with server timestamps. Keep the clocks of the backup host and both servers synchronized.

### 7.2 Object lock and retention

RustFS 1.0.7 accepts a bucket created with object lock, per-object GOVERNANCE and COMPLIANCE retention, legal hold, and a default retention rule on a bucket. A versioned delete of a locked version returned 403, and the governance bypass header allowed it.

rclone does not copy retention or legal hold, so a plain backup and restore does not reproduce them (observed: no lock headers on the copy or on the restored object). The scripts therefore record a list of lock settings per object version at backup time (`.locks`, via `s3lite.py lock-export`) and re-apply them to the current versions on restore (`lock-import`). Verified: after restore, the governance retention date and the legal hold were present on the restored objects; a compliance retention that had already expired was skipped. Not reproduced: lock settings of non-current versions, because a restore creates new versions, and the original retention if the dates have passed.

A backup copy bucket with object lock and a default retention rule applies its own retention to the objects written into it; syncs into it, including overwrites and moves, succeeded with exit code 0. The lock export needs read access to retention and legal hold on the source. The read-only policy used in the drill (section 8.4) did not include those actions, and the export with the read-only user was not tested.

### 7.3 Plain directory as the third target

The directory target keeps bytes, and content type and user metadata as extended attributes. `backup.sh` probes the directory at start. If user xattrs cannot be set it refuses to run (exit 1, with a clear message) unless `ALLOW_NO_XATTR=1`, in which case it backs up bytes only and warns. Tested: a tmpfs mount supports user xattrs; the refusal and the override were tested with a simulated failure (`XATTR_PROBE_FORCE_FAIL=1`), because no filesystem without xattr support was at hand. Copying the directory with tools that do not preserve xattrs (plain `cp`, `tar` without xattr options, `rsync` without `-X`) loses the metadata; this was not tested.

### 7.4 Which target for what

The second RustFS gives versions, fast restore, and live S3 access. The directory gives the fastest copy (8.4 s against 54 s for the full set here) and can be snapshotted by the filesystem. Neither protects against the operator deleting the repository; keep a copy where the source's credentials cannot reach.

### 7.5 Filesystem-level alternative (cold copy), tested inside the drill's own volumes only

| Step | Result |
| --- | --- |
| Data directory | 7.1 GB, 44,222 files for 20,004 objects, owned by uid 10001 |
| Stop the server | 0.84 s (graceful) |
| Copy with ownership preserved (`cp -a` as root) | 114.9 s |
| Start a new container on the copy | Ready after 5.7 s |
| Verification | All 20,004 objects matched the manifest, 0 problems |
| Copy without ownership (`cp -r` as root) | The container exits: `[FATAL] Server runtime failed: File access denied` |
| Copy of a running server | `cp` failed ("cannot stat" on a temporary file that disappeared); no usable copy |

A snapshot-based variant (filesystem or ZFS snapshot of the data directory, then clone or send) is described here as an option and was not executed. It needs the same care: take the snapshot with the server stopped or frozen, keep ownership, and verify with the manifest after a test start.

## 8. Failure cases

### 8.1 Corruption of the backup copy, multipart objects first (the serious one)

Test: overwrite a multipart-source object in the copy with different bytes of the same size (100 MB), and a single-part object likewise.

| Check | Result |
| --- | --- |
| `rclone sync --checksum` (old behavior) | 0 transfers for the multipart object; not repaired |
| `rclone check` (hash) | Reported the multipart object as matching; flagged the single-part object ("md5 differ") |
| `verify.sh --mode quick` | Exit 4, one mismatch in each bucket |
| `backup.sh` with `REPAIR=0` | Exit 4, "VERIFICATION MISMATCH", deletions skipped for the bucket |
| `backup.sh` with the default `REPAIR=1` | The mismatch was re-copied and re-verified, exit 0, "1 object(s) repaired"; the independent client then found 0 problems |

The single-part object is also caught by the copy phase because rclone sees a different MD5 and copies it again.

Fail-closed check (drill step 12, run on a second host with a small dataset): a clean run passed; a corrupted multipart-source object, a corrupted single-part object, a missing object of each kind, and an unreachable remote each made `verify.sh` fail (exit 4 for mismatches and missing objects, exit 5 for the unreachable remote), and the restore verification failed with exit 4 for a corrupted and a missing object. The first version of this check found that `verify.sh` exited 1 instead of 5 when the repository was down and that a corrupted zero-byte test object cannot be corrupted at the same size; both were fixed in the scripts and the test.

### 8.2 Interrupted backup

rclone was killed (`docker kill`) after about 1,640 objects. The copy held 1,667 complete objects and no partial objects or incomplete multipart uploads were found. The next run transferred the remaining 3,344 objects, skipped the 1,667 that were fine, and the result matched the manifest.

### 8.3 Unavailable systems

| Case | Result |
| --- | --- |
| Backup target down, first script version | The run did not finish within a 600 s limit (retries) and was killed; nothing changed |
| Same, with the reachability probe | Exit 2 after 9 s |
| Source down | Exit 2 after 5 s; the copy still held all 4,995 objects |
| Source bucket removed while the server is up | Guard tripped (100 percent), exit 3, copy untouched |

### 8.4 Read-only source user

`rc admin` in the RustFS image can create the user and the policy from the command line: `rc admin policy create`, `rc admin user add`, `rc admin policy attach` worked against `/rustfs/admin/v3` without any other tooling. The policy that sufficed for a full backup of eight buckets (including versioned and locked ones) allowed `s3:ListAllMyBuckets`, `s3:GetBucketLocation`, `s3:ListBucket`, `s3:ListBucketVersions`, `s3:GetObject`, and `s3:GetObjectVersion`. With that user: list returned 200; `PUT` object, `DELETE` object, `PUT` bucket, and `PUT ?versioning` each returned `403 AccessDenied`. Backup of lock settings needs further read actions that were not tested.

### 8.5 Delete guard and the partial-delete case

In the first script version, with the guard bypassed, rclone's own `--max-delete 50` aborted with exit 7 after 18 objects had already been deleted and 32 copied to the archive. The scripts now count the deletions first and run them as a separate phase after the copy is verified. Retest on a 2,937-object bucket after deleting 1,963 objects on the source: with the limit at 50 the run exited 3 and the copy still held 2,937 objects; with `ALLOW_MASS_DELETE=1` it completed, the copy held 974 objects, and the 1,963 deleted objects were kept behind delete markers. In the first version the default guard also tripped with exit 3 and changed nothing.

### 8.6 Source object changing during the backup

A 100 MB object was overwritten every second while rclone copied it (limited to 25 MB/s). rclone exited 0 with no errors, and the copy equalled one complete generation (a consistent but older one); the next sync after the writer stopped brought the copy to the final generation. No torn object was observed.

## 9. Consistency of a backup taken while writes continue

rclone gives no point-in-time snapshot. It lists, then copies, so each object is read at a different moment. Demonstration: a writer rewrote a pair of keys (`aaa/pair.bin`, then `zzz/pair.bin`) about 6 times a second and created and deleted small objects, while rclone synced a 3,019-object bucket for 20 s.

- The copy held the pair at generation 182. At the start of the sync the pair was at generation 60 and at the end at 216, so the copy was neither state.
- The copy held 144 of the "live" objects. The journal showed 60 existed before the sync, 156 were written during it, and 296 after it.
- The pair was equal in this run. A mismatched pair is possible, because the keys are read at different moments, but it was not observed in this single run.
- After the writer stopped, one more sync made the copy equal to the source (`rclone check` exit 0).

What rclone does guarantee: each object is copied whole (a PUT is atomic), and a failed transfer is retried and reported. What it does not: any relation between objects.

A consistent view needs a versioned source bucket: syncing a view of the source at a fixed time (`version_at` set to the start of the run) gave a copy that matched the state at that time (pair at generation 65 against 70 at the exact start; the setting truncates to whole seconds, and about 0.8 s of writer progress separates the two). For buckets that are not versioned, quiesce the writers or accept that the backup is fuzzy and run a second pass.

## 10. Known limits and surprises

- rclone cannot compare hashes of multipart-uploaded objects (section 6). Handled by SHA-256 manifests; the cost is one read of each such object per change.
- `rclone hashsum -C` checks the whole remote and reports every other object as "sum not found" unless you pass `--files-from-raw`. The scripts always pass it.
- `rclone copy --files-from-raw` into a destination bucket that does not exist fails with "error reading destination root directory: directory not found". `restore.sh` creates the bucket first. The same flag silently ignores keys that do not exist.
- In `rclone check A B --one-way --combined`, objects present in A and missing in B are marked `+`, not `-`. The guard relies on this.
- With `--dump headers` rclone raises the log level to debug and the run is about twice as slow. Use it only to count requests.
- `rclone backend versioning remote:bucket Enabled` works on RustFS 1.0.7 and the scripts use it.
- The independent client and rclone each add metadata keys the other must tolerate: `s3lite.py verify` ignores `mtime` and `btime` unless `--strict-meta`.
- A bucket with object lock reports versioning as enabled, and deleting an object there creates a delete marker.
- The delete phase works from the list counted in phase 1. A key recreated on the source between the two moments is deleted from the copy and copied again by the next run.
- Hash manifests are taken from the source after the copy. An object changed on the source between the copy and the manifest is reported as a mismatch, repaired once, and normally passes.
- Not retested after the scripts were reworked for manifests: archive-area mode (`backup-dir`), and a full run to a directory target with the hardened phases. These paths ran in the first script version and the shared code was changed afterwards. Run the drill (`scripts/backup/drill/`) against them before relying on them.
- A fresh restore into a bucket that already holds objects is allowed (copy never deletes) but the manifest check only looks at keys in the manifest, so extra objects are not reported.
- Not tested: more than about 20,000 objects per bucket, objects over 200 MiB uploaded by rclone with default settings, multiple drives or nodes, TLS, SSE, object tags, bucket configuration, IAM export, filesystems without xattrs.

## 11. Procedures

### 11.1 Set up

1. Create a read-only user on the source and attach a policy as in section 8.4 (use `rc admin policy create`, `rc admin user add`, `rc admin policy attach` from the RustFS image).
2. Create credentials on the backup target with full access to the mirrored buckets and the archive bucket.
3. Copy `scripts/backup/backup.env.example` to a file outside the repository, fill it in, `chmod 600` it. Never commit it.
4. Run `scripts/backup/backup.sh --dry-run` and read the plan, then run it without `--dry-run`.

### 11.2 Routine run and verification

1. `backup.sh` after each change window or on a schedule. Exit 0 means the copy was verified. Exit 3 means the guard tripped: look at the source before setting `ALLOW_MASS_DELETE=1`. Exit 4 means a verification mismatch that repair did not fix: look at the `.bad` list in the run's log directory. Exit 5 means verification could not run: look at the `.bad.err` files next to it. Exit 2 means a system was unreachable or rclone failed.
2. `verify.sh --mode quick` daily and `verify.sh --mode full` weekly or monthly. The full mode reads everything in the copy.
3. Keep the log directory (`WORK_DIR/backup-logs`) for at least a few runs; it has the per-phase times and the lists of mismatches.

### 11.3 Restore

Set `FROM_*` to the repository and `TO_*` to the destination, then:

1. One object: `restore.sh --bucket B --object 'tenant-1/a b.pdf'`.
2. One tenant prefix: `restore.sh --bucket B --prefix tenant-1/`.
3. A whole bucket into an empty server: `restore.sh --bucket B` for each bucket. The destination bucket is created if needed.
4. A point in time: `restore.sh --list-runs --bucket B`, then `restore.sh --bucket B --at RUN_ID` or `--at-time 'YYYY-MM-DD HH:MM:SS'` (UTC).
5. Each restore ends with a manifest verification (`--verify manifest`, or `full` to read every restored object). Exit 4 means a mismatch.
6. After a restore into a lock-enabled destination, check retention with `HEAD` on a few objects.

### 11.4 Cold restore of a data directory

Stop the server, copy the data directory preserving ownership (uid 10001), start a new container on the copy, wait for `/health/ready`, and verify with the manifest or an independent listing. Do not copy a running server.

### 11.5 Scheduling (documentation only, not installed or run)

A systemd service and timer, run daily at 02:15:

    # /etc/systemd/system/rustfs-backup.service
    [Unit]
    Description=RustFS backup run
    [Service]
    Type=oneshot
    EnvironmentFile=/etc/rustfs-backup/backup.env
    ExecStart=/opt/rustfs/scripts/backup/backup.sh
    # /etc/systemd/system/rustfs-backup.timer
    [Timer]
    OnCalendar=*-*-* 02:15:00
    Persistent=true
    [Install]
    WantedBy=timers.target

A cron line for the weekly full verification, Sundays at 04:00:

    0 4 * * 0  set -a; . /etc/rustfs-backup/backup.env; set +a; /opt/rustfs/scripts/backup/verify.sh --mode full >> /var/log/rustfs-backup-verify.log 2>&1

## 12. Verification checklist

- [ ] `backup.sh --dry-run` shows the expected deletion counts and no errors.
- [ ] The last run exited 0; the summary shows 0 repaired objects or an explained count.
- [ ] `verify.sh --mode quick` ran today and `--mode full` this month, both exit 0.
- [ ] The repository contains `_inventory/<latest run>/` with `.lst`, `.md5sum`, `.sha256sum` for every bucket.
- [ ] A restore of one object and one prefix into a scratch server was done this quarter and verified with the manifest.
- [ ] A full restore into an empty server was done this year; the time was recorded.
- [ ] The source user used for backup is read-only (a `PUT` returns 403).
- [ ] The guard limits fit the real change rate; a test mass delete on a scratch bucket exits 3.
- [ ] Clocks on the backup host and both servers are synchronized (needed for point in time).
- [ ] The directory target (if used) is on a filesystem that supports user xattrs (the script probes it).
- [ ] The backup credentials cannot be used to delete the repository from the source side.
- [ ] Anything marked "not tested" in this document that matters to you was tested in your environment.
