# S3 performance harness for RustFS

A repeatable way to measure one S3 server in a container on one host, so that two builds or two
configurations (for example plain HTTP against TLS with a hybrid post-quantum key exchange, or
no server-side encryption against SSE) can be compared with the same method. It was written
for the rustfs-ha project and is meant to be run on each host separately. Results from
different hosts are never pooled.

Host names are replaced by labels (`host-a`, `host-b`). Nothing in the output files names a
machine, an address, a pool or a dataset.

## What it measures

| Workload | Tool | What it does |
|---|---|---|
| `put` | warp | PUT of 4 KiB, 64 KiB, 1 MiB, 16 MiB objects |
| `get` | warp | GET of the same sizes from a pre-loaded set of objects (random key per request) |
| `range` | warp | 64 KiB range GETs at random offsets from 1 GiB objects |
| `mixed` | warp | 80 percent GET, 20 percent PUT, 1 MiB objects, no deletes or stats |
| `list` | warp | LIST over 5,000 small objects |
| `mpart` | warp | Multipart upload of 1 GiB (16 parts of 64 MiB, 4 parts in parallel) |
| `http1` | oha | GET of one presigned URL (4 KiB and 1 MiB), the single-URL comparison |

Concurrency levels are 1, 16 and 64 (1 and 4 for `mpart`, because 64 parallel 1 GiB uploads is a
test of the disk, not of the server). Each (case, repetition) pair is one container run of the
load generator.

For every cell it records: throughput (ops/s and MiB/s), latency p50, p90, p99 and p99.9,
errors, server CPU (cores in use and core-seconds per GiB moved), server peak memory (anonymous
memory of the container's cgroup, which is its RSS, and total cgroup memory), client CPU, how
busy the pinned cores were with other tenants' work, and the load average before and after.

## Method

1. **Placement.** Server and client run in separate containers with `--cpuset-cpus`,
   `--cpuset-mems`, `--cpus` and `--memory`. The CPU sets come from `pin.<host-label>.conf` and
   must not overlap (the script checks). On a NUMA host give each side its own node. On an SMT
   host use physical cores only and leave the siblings idle. Both containers use host
   networking and the server binds to 127.0.0.1 only, so the path is plain loopback with no NAT
   or docker-proxy in it.
2. **Least privilege.** Containers run the image's non-root user. The data directory is owned by
   that user with mode 0700, TLS key files are 0600 and the throwaway CA key stays outside every
   container. Nothing is world-writable. The server gets `nofile` 65536 (below the server's
   own file-descriptor-cache threshold of 16384 the cache is switched off, which would make hosts
   with a low default incomparable). `CONTAINER_EXTRA_ARGS` in the pin file adds options such as an
   AppArmor profile; on host-b the stock Docker profile denies `socketpair()` and the server
   panics at start, so the pin file names a profile that allows it and is still enforced.
3. **One server, many cells.** The server is started once per run and stays up. Warp clears its
   own objects after each cell. The data directory is on the storage named in the pin file.
4. **Warmup.** Each warp run lasts `WARMUP + DURATION` seconds. The first `WARMUP` seconds after
   the first request are thrown away. Only requests that finish inside the measured window count.
   oha has no warmup phase; its whole run is measured and the summary says so.
5. **Repetitions and order.** `quick` profile: 20 s measured, 5 s warmup, 3 repetitions.
   `full` profile: 120 s, 15 s, 5 repetitions. The list of (case, repetition) pairs is shuffled
   with a fixed seed, so repetitions of one case are spread over the whole run. That spreads
   the noise from other tenants of the host instead of putting it all into one case. Rerun with
   the same `SEED` to get the same order.
6. **Statistics.** Per case: median over repetitions, 95 percent bootstrap interval of that
   median (5,000 resamples; with fewer than 5 repetitions the interval is just min to max, which
   is the honest answer), and the coefficient of variation (CoV) of throughput. Cases with CoV
   above 5 percent get the flag `noisy_cov_over_5pct`. Latency percentiles are computed per
   repetition from every request in the window (nearest rank), then the median over repetitions is
   reported.
7. **Errors.** Any request error in any repetition marks the case `INVALID_reps_with_errors`. The
   failing repetitions are left out of the statistics and still counted and shown. The server log
   is also checked for new error lines per cell.
8. **Is the client the bottleneck?** The client's cgroup CPU use is recorded for each cell. Above
   70 percent of its CPU set the cell is flagged `client_cpu_over_70`. The summary also lists
   the throughput gain between the two highest concurrency levels of each case. A server-limited
   plateau shows a gain near zero. A large gain means the server was not saturated at the lower
   level. To check a particular case, add `128` to `CONCS` and rerun it.
9. **CPU cost.** `server_core_s_per_gib` is the server cgroup's `cpu.stat` usage delta over the
   measured window divided by the bytes moved in the same window. It is the number to compare
   when a run is limited by disk or network, because throughput then hides CPU cost.
10. **Other tenants.** Before each cell the script measures how busy the server and client cores
   are. If either is above `BG_MAX_BUSY` (30 percent) it waits up to `BG_MAX_WAIT` seconds and
   then runs anyway with the flag `contended`. During the cell it records the busy time of those
   cores minus what our containers used (`other_tenants_busy_*_cores_max` in `results.json`).
   Cores are pinned, not isolated: other containers and VMs can still be scheduled on them.
11. **Cache state.** Runs are warm-cache. Caches are not dropped, because that is not allowed on
    shared hosts and would also hide the steady state. The data set of every case is far smaller
    than the RAM of the hosts, so reads are served from memory (ZFS ARC or page cache). See
    Known limits.

## Switches

All switches are environment variables of `run.sh`.

| Variable | Values | Meaning |
|---|---|---|
| `HOST_LABEL` | `host-a`, `host-b` | Picks `pin.<label>.conf`. Required. |
| `SERVER_IMAGE` | image reference | Server under test. Any local image. Required. |
| `SERVER_KIND` | `rustfs` (default), `minio` | What `SERVER_IMAGE` contains. See "Comparing with MinIO" below. |
| `CONSOLE_PORT` | port | MinIO only: console listener on loopback, default `PORT`+1. |
| `IMAGE_LABEL` | free text | Short name for the image in file names and tables. |
| `SOURCE_COMMIT` | commit hash | Recorded in the manifest. |
| `TRANSPORT` | `plain`, `tls-classical`, `tls-hybrid` | Endpoint scheme and client TLS group offer. |
| `SSE` | `none`, `sse-s3`, `sse-c`, `sse-kms` | Encryption mode (see below). |
| `KEY_BACKEND` | free text | Label for the key backend (`local`, `kms`, `hsm`). Recorded only. |
| `TOPOLOGY` | `single` | `replicas-behind-haproxy` and `cluster` are accepted names but not implemented in `run.sh`; `item6.sh` measures the four-node stack. |
| `PROFILE` | `quick`, `full` | Duration, warmup and repetitions. Each can be overridden by `DURATION`, `WARMUP`, `REPS`. |
| `WORKLOADS`, `SIZES`, `CONCS`, `MPART_CONCS`, `HTTP1_SIZES` | lists | Restrict or extend the matrix. |
| `SERVER_EXTRA_ENV` | `KEY=VALUE ...` | Extra server environment (for example KMS settings). |
| `KEEP_RAW`, `KEEP_DATA` | `0`, `1` | Keep per-request data / the test data directory. |
| `DRY_RUN` | `1` | Print the shuffled plan and exit. |

TLS details. For `tls-*` the harness creates a throwaway CA and a server certificate (ECDSA P-256,
valid 30 days, subject alternative names `localhost` and `127.0.0.1`) and gives the server the
files `rustfs_cert.pem` and `rustfs_key.pem` through `RUSTFS_TLS_PATH`. The client trusts the CA
through `SSL_CERT_FILE`; certificate checking stays on. The load generator `warp` is built with
Go 1.25 (see `tools/Dockerfile`; the exact toolchain is in `manifest.json`). From Go 1.24 on a
Go client offers the hybrid group X25519MLKEM768 by default, and `GODEBUG=tlsmlkem=0` removes
it. `tls-hybrid` sets `tlsmlkem=1` and `tls-classical` sets `tlsmlkem=0`. The harness cannot see
which group was actually negotiated; check that once with a packet capture or the server's own
TLS logging before you trust a hybrid run, and note that the server must also support the group.
`oha` is a Rust client and has no such switch here, so `http1` is meaningful for `plain` and for
the classical case only.

SSE details. `sse-s3` passes warp's `--sse-s3-encrypt`. `sse-c` passes `--encrypt` (warp
generates random customer keys; it describes this as server-side encryption with random keys).
This warp version has no SSE-KMS flag, so `sse-kms` is implemented as a default encryption
rule on the bucket (`aws:kms` and `KMS_KEY_ID`) that is set before the run. The server needs a
working key backend for `sse-s3` and `sse-kms`; configure it through `SERVER_EXTRA_ENV`.
`http1` is skipped when `SSE` is not `none`.

## How to run

On the host to be measured (needs docker, python3, curl, openssl, awk; no root needed beyond
docker access):

```sh
# 1. Copy the harness and build or load the images
rsync -a bench/harness/ HOST:rustfsha-perf-20261212/harness/
docker build -t rustfsha-perf-tools:warp1.8.2-oha1.17.0 harness/tools
# server image: build your own, or use an official one
docker pull rustfs/rustfs:1.0.7

# 2. Edit harness/pin.<label>.conf: CPU sets, memory, DATA_ROOT, notes. Check them against lscpu -e.

# 3. See the plan, then run it (in tmux or nohup: a quick run takes about an hour)
cd harness
HOST_LABEL=host-b SERVER_IMAGE=rustfs/rustfs:1.0.7 IMAGE_LABEL=upstream-1.0.7 DRY_RUN=1 ./run.sh | head
HOST_LABEL=host-b SERVER_IMAGE=rustfs/rustfs:1.0.7 IMAGE_LABEL=upstream-1.0.7 PROFILE=quick ./run.sh

# Later, the encrypted run with the same everything else:
HOST_LABEL=host-b SERVER_IMAGE=... IMAGE_LABEL=... TRANSPORT=tls-hybrid SSE=sse-s3 KEY_BACKEND=kms ./run.sh
```

The run directory (`$WORK_ROOT/runs/<name>`, default under the work directory) gets:
`manifest.json`, `run.txt`, `results.json` (aggregated and per repetition), `results.csv`,
`SUMMARY.md`, and one `cells/<case>_r<n>/` folder with `cell.json`, `meta.txt`, `samples.txt`
(one line per second) and the load generator's own log. Copy these back and compare two runs
case by case; do not compare across host labels.

Before every measurement run on a shared host, check `docker ps` and the load average, and wait
if somebody else's load test is running. The harness also measures and flags this, but it
cannot make a busy host quiet.

`handshake.sh` is a separate suite for TLS handshake rate (full and resumed) with `h2load`. It
has not been run; see "TLS checks" below for what replaced it. It checks the `h2load` option names against `--help` and stops if they
differ, because the options were not verified on a machine that has `h2load`.

## Comparing with MinIO

`SERVER_KIND=minio` runs the same matrix against MinIO, with everything else unchanged: same pin
file, CPU and memory limits, data directory, warmup, repetitions, seed, cell order and load
generators. What changes is only how the server container is started:

- Credentials: the generated key pair is written to `$WORK_ROOT/.env.minio` (mode 0600) as
  `MINIO_ROOT_USER` and `MINIO_ROOT_PASSWORD` and passed with `--env-file`. No `RUSTFS_*` variable
  is set.
- Command: `server /data --address 127.0.0.1:$PORT --console-address 127.0.0.1:$CONSOLE_PORT`. The
  RustFS side runs with its console disabled; MinIO has no such switch in this command line, so its
  console listener exists on loopback and sits idle.
- Readiness: `/minio/health/ready`.
- Plain HTTP and no encryption only. The script stops if `TRANSPORT` or `SSE` ask for more.
- Defaults only. Nothing is tuned on either side. `manifest.json` and `run.txt` record
  `server_kind`, the image reference and its digest.
- User: the image's own user. The RustFS image runs as an unprivileged user; the MinIO image used on
  host-b runs as root inside the container. `server_ids` handles both.

Example, same seed and profile for both, back to back, with images pinned by digest:

```sh
HOST_LABEL=host-b PROFILE=quick RUN_NAME=20261213-minio SERVER_KIND=minio \
  SERVER_IMAGE=<minio image>@sha256:... IMAGE_LABEL=minio ./run.sh
HOST_LABEL=host-b PROFILE=quick RUN_NAME=20261213-rustfs SERVER_KIND=rustfs \
  SERVER_IMAGE=rustfs/rustfs@sha256:... IMAGE_LABEL=upstream-1.0.7 ./run.sh
python3 compare.py runs/20261213-rustfs runs/20261213-minio RustFS MinIO --servers > comparison.md
```

`compare.py --servers` prints two tables: throughput with the ratio of B to A and an interval, and
latency, server CPU cost, peak memory and flags. The interval of the ratio is the lowest B
repetition over the highest A repetition up to the highest B over the lowest A, so it is wide on
purpose. A difference is only named when that whole interval is on one side of 1. Rows where either
side carries a `noisy`, `contended`, `heavy-load`, `client-cpu` or `invalid` flag are marked
"(flagged)".

Compare runs from the same host and the same few hours only. Runs of different days are not
comparable on a shared host.

## Hypotheses for the later encrypted runs

These are hypotheses written down before any encrypted run exists. They are not results.

1. Hybrid TLS keeps at least 85 percent of plain-HTTP throughput for 4 KiB GETs on keep-alive
   connections.
2. SSE keeps at least 90 percent of the plain throughput for 16 MiB objects when the run is
   disk or network bound.
3. The full-handshake rate with X25519MLKEM768 is at least 80 percent of the rate with X25519.

A hypothesis counts as supported only if the whole 95 percent interval of the ratio is on the
right side of the threshold and the cases are not flagged noisy, contended or invalid.

## Known limits

- Client and server share one machine: memory bandwidth, last-level cache and (for the NUMA
  host) the interconnect. The load is loopback traffic, so the network stack and the NIC are not
  part of the result, and a real client over a real network will see different numbers.
- Other tenants. The measured hosts run production VMs and containers. Pinning does not
  isolate. Treat every number as measured under background load, and read the CoV and the
  `other_tenants_busy_*` figures.
- Page cache and ZFS ARC. Data sets are a few gigabytes at most and the hosts have hundreds of
  gigabytes of RAM, so the data is larger than RAM only in the sense of never. Reads come from
  memory. Writes go through ZFS (or the file system of `DATA_ROOT`) and are asynchronous unless
  the server syncs. Caches are not dropped. Disk read speed is therefore not measured.
- Compression. Warp's default generator produces random data, which does not compress, so
  lz4 does no work and plaintext and ciphertext writes cost the same on disk. The physical bytes
  written per cell are not measured. If you switch to a compressible generator, plaintext and
  ciphertext runs stop being comparable.
- Single storage volume per server (`/data`), so no erasure coding is exercised in the single
  topology.
- warp's PUT computes a SHA-256 of each payload on the client unless told not to. That is part of
  the client's cost for both plain and encrypted runs and is left on.
- The server accumulates state across the cells of one run (metadata, ARC contents). The shuffle
  spreads that effect over the cases but does not remove it.
- `replicas-behind-haproxy` and `cluster` topologies are not implemented. The project's compose
  files use fixed container names and ports, so they need a wrapper that renames everything to
  the `rustfsha-perf` prefix first.
- Latency percentiles at p99.9 need at least about 1,000 requests per window to mean anything.
  At concurrency 1 with 16 MiB objects or multipart the count is far below that; read those as
  rough.

## Why this is not `.docker/compose/benchmark.sh`

The project's own script compares HAProxy topologies and has weaknesses that this harness is
built to avoid:

- One run per case, 10 seconds, no warmup, no repetitions and no spread, so a single noisy
  second decides a published number.
- It only reads: no PUT, no multipart, no mixed load, no range reads. LIST uses a few dozen
  objects.
- Every GET hits one object (`obj-<size>-1`), a hot key. The README itself traces the 9.8 s p99 of
  approach A to lock contention on a hot key, which says more about the test than the product.
- `hey` replays one SigV4 header set captured by curl, so every request carries the same
  signature and timestamp.
- Resource usage is taken with `docker stats --no-stream` after the load has stopped, so the
  published figures are idle values.
- Client and server are not pinned. Containers have CPU limits but `hey` does not, and on the
  published runs both ran inside one Docker Desktop VM.
- Approaches run one after another with no interleaving, so any drift on the host lands on one
  approach.
- Failed and timed-out requests stay in the latency percentiles. The script warns on errors but
  only stops when not one request succeeded, and the markdown tables do not show the error counts
  next to the numbers.
- Results carry no host facts (CPU, kernel, image ID, commit). The image tag
  `rustfs/rustfs:local` is mutable.
- Fixed container names and ports, so it cannot share a host with other work, and it cannot be
  switched to TLS or SSE.

## Images and pins

| Item | Pin |
|---|---|
| warp | v1.8.2, built with Go 1.25.14 (`go version -m` output is stored in the image and copied into `manifest.json`) |
| oha | v1.17.0, SHA-256 checked at build time |
| tool image bases | `golang:1.25-alpine` and `alpine:3.23`, by digest in `tools/Dockerfile` |
| server, snapshot | built from commit a106e0d with `rust:1.99-alpine@sha256:44819b27...` (rustc 1.99.1) |
| server, upstream | `rustfs/rustfs:1.0.7`, image ID in `manifest.json` |

The tool image used for the host-b baseline was built a few hours before the digests were added to
the Dockerfile. The tag resolved to the same Go release (1.25.14), but the digest of that moment was
not recorded, so a rebuild from this Dockerfile gives the same versions and not necessarily the same
bytes.

## Notes from the first baseline

- The snapshot server was compiled with `docker run` rather than `docker build` because the host's
  default AppArmor profile breaks cargo 1.99 inside BuildKit steps (`socketpair` denied). The steps
  are those of the builder stage in the project's `Dockerfile.local`.
- The first baseline on host-b ran with `apparmor=unconfined` for both servers. Later versions of the
  pin file use an existing confined profile instead, and the run metadata (`run.txt`,
  `container_extra_args`) says which one was used. Numbers from the two settings should not be mixed.
- Interrupted runs resume: `run.sh` skips every cell that already has a `cell.json`, so rerunning the
  same command with the same `RUN_NAME` finishes the rest on a fresh server. Resumes are noted in
  `RESUME_NOTE.txt` in the run directory.

## Paired suites (paired.sh)

`run.sh` runs one server and compares cells across runs. For comparisons of variants on a busy
host that is not enough, because drift between two runs is larger than many of the effects.
`paired.sh` was added for that. `run.sh` and its switches are unchanged.

How it works:

- A suite file in `suites/` lists variants (`name:transport:sse:durability:kms-route:hardening`)
  and cells (`kind workload size concurrency variant,variant,...`, the first variant is the
  reference). All variants of a suite run as separate containers at the same time, each with its
  own port and data directory, on the same pinned CPU set. Only one is under load at a time.
- The plan is a list of blocks (cell, repetition), shuffled with a fixed seed. In a block every
  variant runs once, back to back, in a shuffled order. Ratios are computed inside the block and
  summarized over the blocks: median, 95 percent bootstrap interval of the median, range.
- After a block, `paired.py blockcheck` looks at the cells. A block is thrown away (moved to
  `discarded/`) and repeated, up to `MAX_RETRY` times, when other tenants used more than
  `CONTENTION_CORES` of the pinned cores on average during a cell, when the cores were busy before
  the cell and stayed busy for `BG_MAX_WAIT` seconds, when a cell had errors, or when the
  negotiated TLS group was not the expected one. A block that is still not clean after the retries
  is kept and flagged `kept_after_retries`.
- Cell kinds: `warp` (put, get, mixed), `creq` (GET with a new TCP and TLS connection for every
  request, `connbench req`), `hs` (bare TLS handshakes, full or resumed, `connbench hs`). A suite
  with `TRANSIT=1` also measures OpenBao Transit alone with oha.
- `connbench` (tools/connbench, Go) records the key exchange group of every connection it makes.
  For warp cells the group is probed before each cell with the same Go runtime and the same
  GODEBUG setting warp gets, and stored in `meta.txt`. This is a probe of the client's offer
  against this server, not a capture of warp's own sockets.
- Key server: OpenBao Transit in its own pinned container (`lib/kms.sh`), TLS listener, raft
  storage, an AppRole identity with the policy of the encryption layer. RustFS runs with
  `RUSTFS_KMS_BACKEND=vault-transit`. Every variant of a suite has the same KMS configuration, so
  two variants differ only in the request headers (or in the setting under test).
- `delayproxy.py` adds a delay in both directions of a TCP connection (used for the KMS distance).
- `fsprobe.py` measures fsync and fdatasync latency in the data directory.
- Results: `PAIRED.md` and `paired.json` per run, plus `cells/<cell>_r<n>/<variant>/cell.json`.
- Run it as `HOST_LABEL=host-b SUITE=item1 SERVER_IMAGE=rustfs/rustfs:1.0.7 ./paired.sh`, or a list
  of suites with `chain.sh`. Do not edit `paired.sh` in place while a run is going: bash reads it as
  it runs. Replacing the file (rsync's default write to a temporary file and rename) is safe, because
  the running shell keeps the old file open.
- `NAME_PREFIX` (must start with `rustfsha-encperf`) and `PIN_FILE`, `WORK_ROOT`, `PORT_BASE`,
  `KMS_PORT` let a short smoke test run beside a measurement on other cores without sharing a
  container name, a port or a credential file.
- The pin file needs `KMS_CPUS`, `KMS_MEMS` and `PROXY_CPUS` in addition to the `run.sh` keys, and
  may set `ENCPERF_DATA_ROOT` and `ENCPERF_SERVER_MEM_LIMIT`.
- `tables.py RUN_DIR` prints the compact tables used in the published summary, including the
  comparisons between two non-reference variants (cipher versus key server for item 1, SSE inside
  each durability mode for item 4, one KMS delay step against the next for item 5).

Suites used for the encryption measurements of 2026-12-12 (all at 7 repetitions):

| Suite | Variants | Cells |
|---|---|---|
| `item1` | none, SSE-S3 (OpenBao Transit), SSE-C; plain HTTP | PUT and GET, 4 KiB, 1 MiB, 16 MiB, concurrency 1, 16, 64 |
| `item23` | plain, TLS 1.3 X25519, TLS 1.3 X25519MLKEM768, hybrid TLS plus SSE-S3 | PUT and GET at three sizes, concurrency 16; GET with a new connection per request (4 KiB, 1 MiB); full and resumed handshakes at concurrency 64 |
| `item4` | durability strict, relaxed, none, each without and with SSE-S3 | PUT at three sizes, concurrency 16 |
| `item5` | none, SSE-S3 direct, SSE-S3 through a proxy adding 0, 1, 5, 20 ms | PUT and GET, 4 KiB and 1 MiB, concurrency 16; OpenBao Transit alone at concurrency 1, 16, 64 |
| `item7` | SSE-S3 with and without the hardening controls | PUT and GET at three sizes, concurrency 16 |

### TLS checks: connbench instead of handshake.sh

`handshake.sh` needs an `h2load` linked against OpenSSL 3.5 or newer, which neither host has, and it
cannot report the group a connection actually used. It is kept for reference and was not run. The
handshake measurements use `tools/connbench` instead (Go 1.25, built into the tools image):

- `connbench probe` opens one TLS connection and prints the negotiated group, version and cipher.
  It runs before every warp cell with the same `GODEBUG` setting warp gets, and the result is
  stored in `meta.txt` (`tls_group_probe`). A block whose probe does not show the expected group is
  repeated, then kept with a flag.
- `connbench req` does GET requests with keep-alive off (one TCP connection and one TLS handshake
  per request) and records the group of every connection.
- `connbench hs` does bare handshakes (full, or resumed with a session cache per worker), then one
  small request, and reports handshake latency, bytes on the wire during the handshake in each
  direction, the groups seen and the share of resumed sessions.

The groups are offered in a fixed list (`x25519`: X25519 only; `hybrid`: X25519MLKEM768 then
X25519), so a hybrid cell that falls back to classical shows up as a group mismatch.

### Item 6: four nodes behind HAProxy (item6.sh)

`item6.sh` starts two copies of the encryption layer's distributed stack (HAProxy 3.2 and four RustFS
nodes with erasure coding, plus OpenBao for the encrypted copy) with the hardening layer's override
and a pin override, and measures them with the same block, retry and report logic. The source
trees are copied in, never edited in place. Three adjustments were needed for the current versions
of the two layers, and each is commented in the script: the HAProxy configuration of the stack is
used as is (the hardening prepare script expects a cleartext password line that the encryption
layer no longer has); the two environment variables that keep the HAProxy to node hop hybrid-only
are restored after the hardening override resets the HAProxy environment; and the bucket is
created through the edge port because the stack's own helper cannot reach the nodes once the
override moves them off the edge network. `deploy.resources.limits.cpus` in Compose is a CPU quota,
not affinity, so the pin override sets `cpuset` and the script checks every container with
`docker inspect` before measuring (`pinning.txt`).

### Fixes to existing scripts

- `summarize.py`: oha's `summary.total` is the run time in seconds, not a request count; `ops` is now
  the number of 2xx responses. Requests that oha cancels when the time is up ("aborted due to
  deadline") are counted as `aborted_at_deadline` and no longer as errors. `ops_per_s` was not
  affected. The window of each warp cell is stored as `window_epoch`.
- `pin.host-a.conf` was empty. It now holds a checked placement (see the comments in the file).
