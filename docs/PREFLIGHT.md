# Preflight: check the storage and host before deploying RustFS

Status: the tool and the alert rules were run on two Linux hosts on 2026-12-12 with the official `rustfs/rustfs:1.0.7`
image. Host A: kernel 6.8, Docker 29.10, Compose 5.8. Host B: kernel 7.0, Docker 26.1, Compose 2.26.1. Every
number below comes from those runs. Where a claim comes from the source tree or from an earlier test of this layer
instead, the file is named.

Several guarantees of this layer depend on how the filesystem under the data directory behaves, and nothing was
checking that. `scripts/preflight/preflight.sh` checks it before the first start. The rules in
`deploy/observability/preflight/fs-alerts.yml` keep watching the same conditions afterwards.

Contents: [What it checks](#what-it-checks), [Measured values](#measured-values),
[Decision table](#decision-table), [Running it](#running-it), [The gate](#the-gate),
[Wiring the textfile collector and the alerts](#alerts), [What it cannot tell you](#what-it-cannot-determine),
[What was not tested](#what-was-not-tested).

## What it checks

Roles select the checks: `data` (server drive directories), `backup-target`, `shared-read` (a directory read by
replicas) and `host`. A result is PASS, WARN, FAIL or SKIP. SKIP means the check could not run without a tool, a
privilege or an image, and the output gives the manual command.

| Check id | Roles | Why it exists |
|----------|-------|---------------|
| `DUR-FSTYPE` | data, backup, shared | In its default `strict` mode the server fsyncs shard data, `xl.meta` and the parent directory of commit renames before it acknowledges a write (`PORTING-NOTES.md`, "Durability"). That only protects data if the filesystem keeps it. tmpfs and overlayfs lose it (data on either is a FAIL for `data`), network filesystems are listed as unsupported storage upstream (`docs/REPLICA-CONSISTENCY.md`), FAT and NTFS-like filesystems have no POSIX permissions or case sensitivity. |
| `DUR-MOUNTOPTS` | data, backup, shared | `nobarrier`, `barrier=0`, `data=writeback`, CIFS `nostrictsync` and NFS `soft` let a filesystem acknowledge an fsync before the data is stable, or return I/O errors under load. |
| `DUR-ZFSSYNC` | data, backup, shared (ZFS) | `zfs get sync` (read-only). `sync=disabled` makes ZFS ignore fsync. On host A a pool with `sync=disabled` exists; the tool reports FAIL for it without writing anything (it is not writable by the test user). |
| `DUR-NFS-EXPORT` | NFS | The client cannot see whether the server exports with `async`. Always SKIP with the command to run on the server. |
| `DUR-WCACHE`, `DUR-WCACHE-STATE` | data, backup, shared | Reads `/sys/block/DISK/queue/write_cache` and `rotational`, which need no privilege. Whether the drive's own volatile cache is enabled needs root (`hdparm -W`, `nvme get-feature`), so that part is a SKIP with the command. |
| `DUR-FSYNC-FILE`, `DUR-FSYNC-DIR` | data, backup | Latency distribution of 300 calls each: fsync of a 4 KiB file, and fsync of a directory after creating an entry. Errors or a 99th percentile over 2 s are a FAIL; a median over 50 ms or a 99th percentile over 250 ms is a WARN (the server's drive timeouts can trip). |
| `DUR-FLUSH` | data, backup | Mean latency of a synchronous (`O_DSYNC`) 4 KiB write, measured by one `dd` process so the process start cost is spread over 200 writes. See [Thresholds](#thresholds-and-why). |
| `ACC-OWNER` | data | The image runs as uid and gid 10001 (`docs/CONTAINER-HARDENING.md`). Warns on another owner or on world read or write bits. |
| `ACC-WRITE` | data, backup | Write, rename (also across directories), read and delete, plus creating a file named like the server's startup probe. Run in a container from the pinned image as uid 10001 with `--image`, so it tests what the server will experience. A fresh named volume mounted at `/data` works; a named volume mounted at a subdirectory, or a bind mount of a host directory, fails with permission denied unless ownership is fixed (`docs/CONTAINER-HARDENING.md`, finding 1; reproduced here). Without `--image` the result is a prediction from owner and mode and is reported as such. |
| `ACC-READ` | shared | Replica uid can list the directory on a read-only mount. |
| `ACC-MOUNTFLAGS` | data, backup, shared | `ro` is a FAIL for data and backup: 1.0.7 refuses a read-only data directory at startup (`check_startup_writable`, `crates/ecstore/src/disk/local.rs`, see `docs/REPLICA-CONSISTENCY.md`). `noexec`, `nosuid`, `nodev` are listed and are not a problem for data. |
| `ACC-SPACE`, `ACC-INODES` | data, backup | Free space and free inodes, as an unprivileged user sees them. WARN under 15%, FAIL under 5% (space also under 1 GiB). Filesystems without a fixed inode table report SKIP. |
| `ACC-NESTED-MOUNT` | data | The server refuses a data path with mounts of other devices below it (`ensure_no_sub_mounts`, `crates/utils/src/os/linux.rs`). |
| `DEV-SHARED` | data (several paths of one service) | The server refuses several drive directories on one physical device unless `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true` (`validate_local_physical_disk_independence`, `crates/ecstore/src/layout/endpoints.rs`). The tool resolves devices the way the server does (`st_dev`, then `/sys/dev/block` following `slaves`). Shared and no bypass: FAIL. Shared and bypass set (`--bypass-disk-check`): WARN, safe for single-host demos only, because one device failure then takes out several shards. Paths in one ZFS pool: WARN, because the server sees different anonymous device numbers and does not refuse, but the paths share the pool's disks. |
| `XATTR-BASIC`, `XATTR-SIZE`, `XATTR-MANY` | backup | A backup to a plain directory keeps content-type and user metadata in extended attributes. Where user xattrs are not supported they are lost silently. The tool sets, reads and lists `user.*`, finds the largest value that fits (S3 user metadata can be 2 KB) and how many 32-byte attributes fit. Needs `setfattr`/`getfattr` or `python3`. |
| `TS-GRANULARITY`, `TS-INODE-REUSE` | data, backup, shared | A metadata cache validates entries by device, inode, size, mtime and ctime in nanoseconds. The tool measures the smallest step between distinct mtime and ctime values in a burst of 400 file writes (WARN above 1 ms, with a 5% tolerance for jitter), whether a freed inode number is reused at once, and whether a same-size replacement gets the identical (inode, size, mtime, ctime) tuple. |
| `SHR-FSTYPE`, `SHR-NFSOPTS`, `SHR-IMAGE` | shared | Read-only replicas on a shared directory are only supported with a 1.0.4 replica image; a 1.0.7 replica refuses the read-only directory. overlayfs over a changing lower directory served stale and deleted objects; NFS adds attribute caching. `SHR-NFSOPTS` reads `actimeo`, `acregmin`, `acdirmin`, `noac`, `lookupcache` and `nocto` and says how long a replica can serve an old size or entry. (`docs/REPLICA-CONSISTENCY.md`) |
| `NAME-MAXLEN`, `NAME-CASE`, `NAME-UNICODE` | data, backup, shared | Object keys map to paths. The tool creates a 255-byte name, tries 256 bytes (must be refused) and a 255-byte name of 3-byte characters. The server itself refuses segments over 255 bytes (`crates/ecstore/src/disk/os.rs`, `FileNameTooLong`); an earlier test of this layer saw HTTP 500 for such segments (not re-run here). A case-insensitive filesystem or one that normalizes Unicode makes distinct keys collide: FAIL for data, WARN for backup. |
| `SEC-FILE` | secrets | Credential and key files (`--secret`, `--container-secret`, and the backup environment file). World-writable is a FAIL. World-readable is a FAIL, or a WARN when a parent directory without search permission for others contains it (the layer keeps secrets as 0644 files in a 0700 directory). Group-readable, or owned by a group with other members, is a WARN. A container secret must also be readable by uid 10001; Compose bind-mounts secrets with the host file's owner and mode and ignores `uid`, `gid` and `mode` (`docs/CONTAINER-HARDENING.md`, finding 5). |
| `BKP-VERIFY` | backup | rclone cannot hash objects that were uploaded as multipart, so `rclone check` falls back to comparing size, and a same-size corruption went undetected until a full download check. `backup.sh` reads `VERIFY` from the environment and defaults to `hash`. `download` passes; `hash`, unset and `none` warn. |
| `HOST-NOFILE` | host | Below a soft `nofile` of 16384 the server disables its file descriptor cache (`MIN_SOFT_NOFILE`, `crates/ecstore/src/disk/local.rs`). Docker's default of 1024 does this silently. Measured in a container started with the flags the deployment will use. |
| `HOST-PIDS` | host | The pids limit must cover 1024 blocking threads plus workers. WARN under 2048, FAIL under 1024. |
| `HOST-APPARMOR` | host | Starts the server in a container under the profile the deployment will use and looks for `failed to create UnixStream: Permission denied`. On host B the stock `docker-default` profile fails this way (`docs/CONTAINER-HARDENING.md`); on host A it does not. |
| `HOST-CLOCK` | host | SigV4 rejects skewed clocks, and timestamp checks assume wall time does not jump. Reports NTP state and the offset from chrony or systemd-timesyncd; `--clock-ref URL` gives a coarse offset from a `Date` header. |
| `HOST-COMPOSE`, `HOST-CGROUP` | host | Compose 2.26.1 rejects a service whose merged `security_opt` has a duplicate entry. Compose 2.26.1 warns and Compose 5.8.0 says nothing, but both ignore `uid`, `gid` and `mode` of file secrets. Only 2.26.1 and 5.8.0 were tested. Both hosts run cgroup v2. |
| `HOST-PORTS`, `HOST-DNS`, `HOST-PEER-MTU`, `HOST-MTU` | host | Ports free for the stack, peer names resolve, full-size packets with the DF bit reach the peers, and the container network MTU is not larger than the host's. |

Entropy is not checked: it is not a concern on modern kernels.

### Thresholds and why

All thresholds can be changed in an `--env-file` (`scripts/preflight/preflight.env.example` lists them) or in the
environment as `PF_*` variables.

- **fsync latency.** Measured as one `sync FILE` process per call, timed from the shell. The cost of starting that
  process (1.6 to 3.7 ms on these hosts) is measured separately on a trivial command and subtracted, which limits the
  resolution to about 0.1 ms. The distribution is for stalls and errors. The 50 ms median and 250 ms 99th
  percentile limits are set well above anything seen on healthy media in these runs (largest 99th percentile: 35 ms,
  on ZFS) and well below the server's drive timeouts.
- **"Too fast to be a flush."** A real flush on a rotational disk takes milliseconds; on flash it takes at least
  tens of microseconds. `DUR-FLUSH` warns when the mean synchronous 4 KiB write is under 1000 us on a rotational disk
  (kernel `rotational=1`) or under 25 us otherwise. The limits are judgment, not measurement: no rotational disk was
  writable in these runs, and the lowest figure on a persistent filesystem was 0.08 ms (see the table). A fast result
  is also legitimate on a drive with power-loss protection or a battery-backed cache, which is why this is a WARN.
  It is an indicator only; see [What it cannot tell you](#what-it-cannot-determine).
- **Space and inodes.** 15% free warns, 5% fails, and under 1 GiB free fails. Chosen so a heal or a burst of writes
  has headroom; the self-test shows the three bands on small tmpfs mounts.
- **Timestamp granularity.** 1 ms with 5% tolerance. A cache keyed on mtime cannot tell two writes apart that fall
  in one tick.

## Measured values

Measured with `lib/fsprobe.sh` on 2026-12-12, one run per row, on a directory that held nothing else. Latencies are
net of the process start cost. The O_DSYNC column is the mean of 200 synchronous 4 KiB writes. "Reuse" is the number
of 100 delete-and-recreate rounds in which the new file got the old inode number. "Identical" is the number of 100
same-size replacements with the same (inode, size, mtime, ctime); the gap between the two writes was about 2 ms, so
this column can only be non-zero on a filesystem whose tick is longer than 2 ms.

Host A: kernel 6.8. Host B: kernel 7.0.

| Host | Filesystem (device) | fsync file p50 / p99 ms | fsync dir p50 / p99 ms | O_DSYNC mean ms | mtime step | Reuse | Identical | xattr max value / count | Max name | Case / Unicode |
|------|---------------------|------|------|------|------|------|------|------|------|------|
| A | ext4 (NVMe, consumer) | 1.30 / 4.11 | 1.26 / 2.70 | 1.39 | 1.0 ms | 100 | 0 | 4028 B / 65 | 255 | sensitive / kept |
| A | tmpfs | 0.00 / 0.36 | 0.00 / 0.27 | 0.00 | 1.0 ms | 0 | 0 | 65536 B / 128 | 255 | sensitive / kept |
| A | ZFS (NVMe pool) | 7.50 / 35.17 | 6.91 / 15.85 | 1.82 | 1.0 ms | 0 | 0 | 65536 B / 128 | 255 | sensitive / kept |
| A | SMB 3.1.1 share on a NAS | 0.41 / 1.62 | 0.00 / 0.44 | 0.11 | 1.0 ms | 0 | 0 | none (set fails) | 255 | insensitive / kept |
| B | xfs (logical volume on NVMe) | 3.12 / 12.07 | 2.72 / 9.80 | 2.93 | 0.22 ms | 0 | 0 | 65536 B / 128 | 255 | sensitive / kept |
| B | tmpfs | 0.06 / 9.89 | 0.34 / 5.33 | 0.00 | 0.12 ms | 0 | 0 | 65536 B / 128 | 255 | sensitive / kept |
| B | ZFS (NVMe pool) | 4.08 / 11.99 | 3.35 / 9.26 | 4.48 | 1.0 ms | 0 | 0 | 65536 B / 128 | 255 | sensitive / kept |
| B | ZFS (SATA SSD pool, fast) | 2.24 / 9.53 | 2.27 / 6.90 | 2.26 | 1.0 ms | 0 | 0 | 65536 B / 128 | 255 | sensitive / kept |
| B | ZFS (SATA SSD pool, bulk) | 4.00 / 11.53 | 3.74 / 10.52 | 3.98 | 1.0 ms | 0 | 0 | 65536 B / 128 | 255 | sensitive / kept |
| B | SMB 3.1.1 share on a NAS | 0.25 / 5.58 | 0.00 / 8.08 | 0.08 | 1.0 ms | 0 | 0 | none (set fails) | 255 | insensitive / kept |

What the table shows:

- **Timestamp granularity differs by kernel and filesystem.** On kernel 6.8 every filesystem tested had a 1 ms
  tick. On kernel 7.0 xfs and tmpfs gave steps of 0.12 to 0.22 ms (and 35 to 114 us in other runs of the tool), while
  ZFS on the same kernel stayed at 1 ms. So the 1 ms warning threshold did not fire on any filesystem here; it
  would on a kernel built with a 4 ms tick, which was not available.
- **Inode reuse depends on the filesystem.** ext4 reused the freed inode number every time (100 of 100); xfs reused
  it in 1 of 100 rounds in one run and 0 in the other; ZFS and tmpfs never did. Because the replacement gap (about
  2 ms) was longer than the tick, no run produced an identical tuple, so the hazard itself was not demonstrated, only
  its two ingredients measured.
- **ext4 has the smallest xattr space.** One value up to 4028 bytes and 65 attributes of 32 bytes; a 2048-byte value
  next to a content-type still fits. xfs, ZFS and tmpfs accepted 64 KiB and 128 attributes (the cap of the test).
- **Both SMB shares reject user xattrs and are case-insensitive.** The tool reports `XATTR-BASIC` FAIL for a backup
  target and `NAME-CASE` FAIL for data there. Both mounts also showed `nostrictsync` in their options, which
  `DUR-MOUNTOPTS` reports. The 0.1 ms synchronous write on those shares is below what the network flush of a
  durable write would suggest, and is consistent with `nostrictsync`.
- **fsync on a new file on ZFS costs more than a synchronous write to an existing one** (host A: 7.50 ms against
  1.82 ms), because the first has to commit the directory entry too.
- **Name limits are the same everywhere:** 255 bytes accepted, 256 refused with `ENAMETOOLONG`, and 255 bytes of
  3-byte characters accepted.
- Host A's second pool, which is rotational, was not writable by the test user, so no rotational fsync figure
  exists. The tool did read its `sync=disabled` setting.

## Decision table

"Supported" means every check passed in these runs or only informational lines appeared. "With warnings" means the
tool reports WARN with a consequence. "Not supported" means the tool reports FAIL, and the reason is given.

| Filesystem | `data` | `backup-target` | `shared-read` |
|------------|--------|-----------------|---------------|
| ext4, xfs, ZFS with `sync=standard` or `always`, on a local disk | Supported. ext4 shows an inode reuse note. Measured: ext4, xfs, ZFS. | Supported. ext4 allows 4 KB of xattrs per file, others 64 KB. | Supported on the same host (replica sees the writer's page cache at once, including data the writer has not synced, `docs/REPLICA-CONSISTENCY.md`). Replica image must be 1.0.4. |
| ZFS with `sync=disabled` | Not supported: ZFS ignores fsync, so acknowledged writes are lost on power loss. Seen on host A's second pool by a read-only `zfs get`. | With warnings: same loss window for backups. | With warnings. |
| tmpfs | Not supported: data in RAM. | Not supported. | With warnings. |
| overlayfs (container layer) | Not supported: lost with the layer. Measured as `DUR-FSTYPE` FAIL in a runner container. | With warnings: lost with the container. | Not supported: stale and deleted objects served, writes acknowledged and lost (`docs/REPLICA-CONSISTENCY.md`, option 2; not re-measured here). |
| NFS | Not supported (unsupported storage upstream, `docs/REPLICA-CONSISTENCY.md`; the tool reports FAIL). | With warnings: async exports, xattr support and caching depend on the server. | With warnings: attribute caching of 3 s (files) and 30 s (directories) by default. Measured on a read-only NFSv4.2 mount: `SHR-NFSOPTS` WARN. |
| SMB/CIFS | Not supported: tested share was case-insensitive and had `nostrictsync`. | With warnings: user xattrs were not supported on the tested shares, so content-type and user metadata would be lost (`XATTR-BASIC` FAIL). | With warnings. |
| FAT, exFAT, NTFS-like | Not supported by rule (no POSIX permissions or case sensitivity). Not tested. | Not tested; the tool warns. | Not tested; the tool warns. |
| btrfs, f2fs, others | Not tested; classified like ext4 for the first two, unknown types get a WARN. | Not tested. | Not tested. |

For the `host` role: AppArmor must let the server create unix sockets (the stock profile on host B does not),
`nofile` at 16384 or more and `pids` at 2048 or more. Both were measured with the tool.

## Running it

Needs bash 4.4 or later, coreutils, util-linux and awk. Optional: `docker` (probes as uid 10001, host checks),
`setfattr` and `getfattr` or `python3` (xattr checks; without them `XATTR-*` is SKIP), `zfs` (read-only property),
`chronyc` or `timedatectl` (clock offset), `ping`, `curl`. The gate also needs `jq`.

```
scripts/preflight/preflight.sh \
  --data /srv/rustfs/d0 --data /srv/rustfs/d1 \
  --backup-target /srv/backup --shared-read /srv/rustfs/d0 \
  --image rustfs/rustfs:1.0.7@sha256:... --host --ports 8090,8405 \
  --secret /etc/rustfs/secrets/access_key --backup-env /etc/rustfs/backup.env \
  --prom /var/lib/node_exporter/textfile/rustfs_preflight.prom
```

Each check prints one block: status, id, role, path, the measured value, the threshold, and for WARN and FAIL the
consequence and the fix. Inputs come from flags and from an optional `--env-file` of `KEY=VALUE` lines (it is parsed,
never sourced; only `PF_*` keys are read). Flags win over the file, the file over the environment.

- `--probe auto|container|host`: `auto` probes in a container when `--image` is given and the image is present.
- `--group NAME` before `--data` starts a service: drive paths are compared with each other per group.
- `--data-mount SRC=DST`, `--volume NAME[=DST]`, `--drive-path`, `--declared-tmpfs DST`: used by the gate.

**Safety.** The probes write only inside a directory `.preflight-probe.XXXXXX` that the tool creates under the target
and removes on exit (including on a signal), with small files (4 KiB, a few hundred at most), and never open existing
files. Every probe runs under a hard time limit (`PF_CHECK_TIMEOUT`, 90 s by default). Before any write, a probe running as root walks the directory and every ancestor up to `/`. If the directory is owned by a non-root user, or it or any ancestor is writable by group (other than gid 0) or others without the sticky bit, or an ancestor is owned by a non-root user, someone other than root could swap the probe directory for a symlink and make root write or delete elsewhere. In that case the write probes run as the directory's owner (`setpriv`, no extra groups). They are refused, with a pointer to container mode or a safe directory, when `setpriv` is missing or when the directory is owned by root and so there is no owner to drop to. A root-owned directory whose whole chain is safe is still probed as root. The read-only `facts` probe is never restricted. Before each phase and before cleanup the
probe also checks that its directory is still the one it created (same device and inode, not a symlink); the self-test
swaps it for a symlink in several of these layouts and checks that nothing outside is written or deleted. It is safe against a directory
that holds live data. It refuses `/`, home directories, system directories and anything that is not a directory
(exit code 2). If a probe is killed while the storage is hung, a leftover `.preflight-probe.*` directory can remain
and can be deleted. It needs no root; anything that would need root is a SKIP with the command to run.

**Exit codes.** 0: no FAIL. 1: at least one FAIL, or a WARN with `--strict`. 2: usage error or a refused path.

**Output formats.** Text by default. `--json` prints one JSON document (summary, checks, measurements). `--prom FILE`
writes Prometheus text exposition through a temporary file and a rename:

| Metric | Labels | Meaning |
|--------|--------|---------|
| `rustfs_preflight_check_status` | check, role, path (and service in a gate run) | 0 pass, 1 warn, 2 fail. Skipped checks are in `rustfs_preflight_check_skipped`. |
| `rustfs_preflight_fsync_seconds` | path, role, kind (file, dir), percentile (0.5, 0.9, 0.99, 1) | Net fsync latency. |
| `rustfs_preflight_fsync_baseline_seconds`, `rustfs_preflight_dsync_write_seconds` | path, role | Process start cost; mean synchronous write. |
| `rustfs_preflight_timestamp_granularity_seconds` | path, role, kind (mtime, ctime) | Smallest step seen. |
| `rustfs_preflight_filesystem_free_ratio`, `rustfs_preflight_filesystem_avail_bytes`, `rustfs_preflight_inodes_free_ratio` | path, role | Space and inodes. |
| `rustfs_preflight_filesystem_info`, `rustfs_preflight_block_device_info` | path, role, fstype, mountpoint, device | Always 1; the alert rules join on these. |
| `rustfs_preflight_inode_reuse_ratio`, `rustfs_preflight_replace_identical_ratio`, `rustfs_preflight_xattr_max_value_bytes`, `rustfs_preflight_xattr_max_attributes`, `rustfs_preflight_name_max_bytes`, `rustfs_preflight_clock_offset_seconds` | path, role | Other measurements. |
| `rustfs_preflight_last_run_timestamp_seconds`, `rustfs_preflight_run_duration_seconds`, `rustfs_preflight_results` | none, none, result | Run bookkeeping. |

## The gate

`scripts/preflight/gate.sh` reads `docker compose config --format json` for a stack, finds the services that run the
server image (`RUSTFS_VOLUMES` set or image `rustfs/rustfs`), and runs the preflight with their data mounts (bind
mounts, named volumes, tmpfs), drive directories below them, `ulimits`, `pids_limit`, AppArmor option, published
ports, `RUSTFS_UNSAFE_BYPASS_DISK_CHECK` and file secrets. It exits non-zero on FAIL and runs the command after
`--then` only when the preflight passes:

```
scripts/preflight/gate.sh -f deploy/compose/distributed.yaml \
  --prom /var/lib/node_exporter/textfile/rustfs_preflight.prom \
  --then docker compose -f deploy/compose/distributed.yaml up -d --wait

# or in a shell
scripts/preflight/gate.sh -f stack.yaml && docker compose -f stack.yaml up -d
```

Results of the end-to-end run on host A, with the layer's distributed stack (`deploy/compose/distributed.yaml`,
data volumes replaced by bind mounts in an override file):

- One node's data directory owned by the operator: the gate printed `FAIL ACC-WRITE` for that directory, exited 1,
  and no container was started. The `--prom` file was written with `rustfs_preflight_check_status` 2 for
  `ACC-WRITE`.
- All four directories owned by uid 10001: the gate passed (75 pass, 0 fail), the stack started and a bucket create,
  put and get through HAProxy returned the object.
- A Prometheus ran for the duration with node_exporter reading the textfile directory: `RustFSPreflightCheckFailing`
  fired for the bad case and was gone after the good run (rule `for:` shortened to 10 s for the test).
- On host B, the gate refused the same stack under the stock AppArmor profile (`HOST-APPARMOR` FAIL) and passed with
  `--pf --apparmor --pf rustfs-hardening-default`, the layer's own profile, loaded with its script. That profile
  was already loaded on the host before the test and was left loaded.

Set the variables the stack file needs (credentials, ports) in the environment before calling the gate, because it
reads the interpolated `docker compose config`.

## Alerts

`deploy/observability/preflight/fs-alerts.yml` holds three groups, `rustfs-preflight-results`,
`rustfs-preflight-filesystems` (which includes one recording rule) and `rustfs-preflight-host`. Alert
names start with `RustFSPreflight`, `RustFSFs`, `RustFSDevice` or `RustFSClock`; none of them appears in
`rustfs-ha-observ`'s `rustfs-ha-alerts.yml`.

Wiring:

1. Run the preflight regularly and write the metrics file into node_exporter's textfile directory, for example with a
   systemd timer once a day (the stale alert fires after 25 hours):

   ```
   # /etc/systemd/system/rustfs-preflight.service
   [Service]
   Type=oneshot
   ExecStart=/opt/rustfs/scripts/preflight/preflight.sh --env-file /etc/rustfs/preflight.env \
     --prom /var/lib/node_exporter/textfile/rustfs_preflight.prom --quiet
   SuccessExitCodes=0 1
   ```

2. Start node_exporter with the textfile collector (`deploy/observability/preflight/node-exporter.compose.yml`
   does, with the filesystem, diskstats, timex, zfs and textfile collectors and network filesystems excluded).
3. Load the rules (`deploy/observability/preflight/prometheus.yml` shows `rule_files`).

| Alert | Fires when | Source metrics |
|-------|------------|----------------|
| `RustFSPreflightCheckFailing`, `RustFSPreflightCheckWarning` | a check result is 2 or 1 | `rustfs_preflight_check_status` |
| `RustFSPreflightStale`, `RustFSPreflightTextfileError` | no run for 25 hours; the textfile collector cannot read a file | `rustfs_preflight_last_run_timestamp_seconds`, `node_textfile_scrape_error` |
| `RustFSFsSpaceLow`, `RustFSFsSpaceCritical`, `RustFSFsInodesLow`, `RustFSFsInodesCritical` | under 15% or 5% free | `node_filesystem_avail_bytes`, `node_filesystem_size_bytes`, `node_filesystem_files_free`, `node_filesystem_files` |
| `RustFSFsFillingFast`, `RustFSFsInodesFillingFast` | `predict_linear` over 6 hours reaches zero within 24 hours | same |
| `RustFSFsReadOnly` | a data or backup filesystem is read-only | `node_filesystem_readonly` |
| `RustFSFsDeviceError`, `RustFSFsZpoolNotOnline` | statfs fails; a pool behind a path is not online | `node_filesystem_device_error`, `node_zfs_zpool_state` |
| `RustFSFsyncLatencyDegraded` | the preflight's median file fsync is over 3 times its own 14 day average (and over 2 ms) | `rustfs_preflight_fsync_seconds` |
| `RustFSDeviceFlushLatencyDegraded` | mean flush request latency of a disk behind a path is over 3 times its own 7 day average (and over 2 ms) | `node_disk_flush_requests_total`, `node_disk_flush_requests_time_seconds_total` |
| `RustFSFsMountMissing`, `RustFSFsTypeChanged` | a mount point the preflight verified is gone, or has another filesystem type | `rustfs_preflight_filesystem_info` against `node_filesystem_size_bytes` |
| `RustFSClockOffsetHigh`, `RustFSClockNotSynchronized` | offset over 0.5 s; kernel clock unsynchronized | `node_timex_offset_seconds`, `node_timex_sync_status` |

The node_exporter alerts only look at mount points the preflight declared. Every `node_*` name was confirmed against
real scrapes of node_exporter 1.9.1 from both hosts (kernel 6.8 and 7.0), committed in
`deploy/observability/preflight/tests/fixtures`, and `tests/run.sh` fails when a name in the rules is not in a
fixture. Each alert has a firing and a non-firing case in `tests/fs-alerts.test.yml` and
`tests/fs-alerts-long.test.yml` (the two 7 and 14 day baselines need their own file because `promtool test`
limits a query to 10000 samples). Run `tests/run.sh`; it uses a local `promtool` or the Prometheus image.

Things the real scrape showed: node_exporter adds an empty `device_error` label to every `node_filesystem_*` series;
`node_filesystem_size_bytes` for ZFS carries the dataset name as `device`; a hung network mount blocks the filesystem
collector, which is why the exporter config excludes `cifs`, `nfs` and `autofs` (a path on such a filesystem is a
FAIL for data anyway, and `RustFSFsMountMissing` would fire for a declared network path that is excluded; remove it
from the exclude list or accept the alert). Block-layer I/O error counters are not exposed by node_exporter's
collectors used here, so "device I/O errors" is covered through `node_filesystem_device_error`, a read-only
remount and ZFS pool state, not through kernel error counters.

## Self-test

`scripts/preflight/tests/run.sh` builds each failure in a container or scratch directory and checks the tool
reports it: usage and refused paths; directory owned by another uid, world-writable directory, named volume at
`/data` and at `/data/rustfs0`; tmpfs, overlay and read-only bind mount (in a runner container); small tmpfs at 50%,
90% and 96% full and at 50%, 90% and 97% of inodes; four drive paths on one device, with and without the bypass, the
same path twice, and two tmpfs mounts; 256-byte names; xattrs; shared-read with 1.0.4 and 1.0.7 replica images;
group-readable, world-readable and unreadable-by-the-image secrets; backup `VERIFY` values and `--strict`;
`nofile` 1024 and 65536, pids 100 and 2048, AppArmor, a busy port; `--prom` and `--json`; the alert rule tests. With
`PREFLIGHT_TEST_GATE=1` it also runs the gate against the distributed stack.

It needs Docker, the server image and a runner image with bash (`debian:trixie-slim`); it installs `attr` in the
runner when the network allows it. On a hosted CI runner:

```
scripts/preflight/tests/run.sh --image rustfs/rustfs:1.0.7 --runner debian:trixie-slim
```

Results on 2026-12-12: both hosts passed every assertion (76 passed, 0 failed, 3 skipped each). On host A the run
included `PREFLIGHT_TEST_GATE=1` (gate refuses a bad directory and nothing starts; the good stack starts and serves
a put and a get). On host B the AppArmor profile name was supplied and the stock profile was seen to fail while the
project profile passed. The skips differ: filesystem without user xattrs (no such path supplied in the final run;
the two SMB shares showed the failure earlier), the world-readable-in-an-open-directory case (a parent of the scratch
directory blocks others), the gate on host B, and `--strict` on host A (its primary group has other members, which
the tool reports).

## What it cannot determine

Whether a device honors flushes can only be proven by a power-loss test. The tool uses indicators instead: the
kernel's write cache mode, rotational flag, the latency of `fsync` and of synchronous writes, ZFS `sync`, CIFS and
NFS options. A drive can acknowledge a flush and still lose the data; a very fast fsync can be legitimate. Manual
procedure: write numbered 4 KiB files with an fsync after each, send each number to another machine as soon as the
fsync returns, cut the power of the machine under test without a clean shutdown, boot it, and check that every
number the other machine saw is on disk with the right content. Repeat many times (a few dozen) and with the
workload that matters; one clean run proves little. Do this for each distinct storage model before trusting it.

Other limits:

- Anything needing root is a SKIP: the drive's own write cache state (`hdparm -W`, `nvme get-feature`), ZFS vdev
  devices (`zpool status`), the NFS export's `async` flag.
- `HOST-CLOCK` offset needs `chronyc` or systemd-timesyncd status; without them it only reports the NTP flag, or a
  1-second-resolution check with `--clock-ref`.
- Timestamp and inode figures are measured by a shell loop with process starts in between (gaps of about 2 ms), so a
  tick shorter than that cannot show an identical tuple.
- The tool does not look at hardware faults, RAID state or SMART.
- `DEV-SHARED` for several datasets of one ZFS pool reports WARN from the pool name; whether the server would pass
  such paths was not run with separate datasets. Same-dataset paths were refused by the server (see below).

Server behavior checked while building the tool: four drive directories in one bind mount were refused with
`local erasure endpoints must use distinct physical disks; detected shared devices` on ext4 (host A) and on a ZFS
dataset (host B, where the shared device is the anonymous `0:52`), on the first start and on a restart, and started
with `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true`. On host B the container with the stock AppArmor profile exited with
status 101 before reaching this check.

## What was not tested

- Power loss, on any device.
- A rotational disk with a writable filesystem; NFS data or backup paths (an NFSv4.2 mount was only read, in the
  shared-read role); FAT, exFAT, NTFS, btrfs, f2fs, ecryptfs; a ZFS pool where `sync=disabled` is writable.
- A kernel with a timestamp tick longer than 1 ms, so `TS-GRANULARITY` WARN and `TS-INODE-REUSE` WARN did not fire
  on real hardware (the logic was checked only through the self-test's thresholds).
- Multi-host layouts: `HOST-DNS` and `HOST-PEER-MTU` were run against `localhost` and an unresolvable name only.
- Compose versions other than 2.26.1 and 5.8.0; cgroup v1; Podman or rootless Docker.
- Helm and Kubernetes volumes (the tool checks directories and compose files).
- The gate with a named volume in the stack file (the stack's data volumes were replaced by bind mounts); named
  volumes were tested directly with `--volume`.
- A real Alertmanager. The alerts were checked with `promtool test rules` and with a Prometheus that evaluated them
  against real node_exporter scrapes.
