# What encryption costs in RustFS 1.0.7

DRAFT: the measurements are still running; only item 1 is in. Every number below will come from a result file in
`host-a/20261212-encryption/` or `host-b/20261212-encryption/`. Sections marked PENDING are not
filled yet.

## The short answer

Partial answer, from item 1 (encryption at rest, one node, plain HTTP). The TLS, combined, durability
and key server delay results are still being measured and are not in this draft.

- **Small objects with SSE-S3 are limited by the key server.** Every encrypted GET of a 4 KiB object
  makes one Transit decrypt call. With the key server on 4 cores of the same host, GET throughput
  fell to 0.106 of unencrypted at concurrency 16 on host-b (4,862 ops/s against 40,100) and 0.119 on
  host-a, and to 0.077 and 0.088 at concurrency 64. The key server used 3.3 to 3.7 of its 4 cores at
  that point, so this is its ceiling, not a RustFS limit.
- **SSE-C costs about a quarter of small-object GET throughput.** With the key in the request there is
  no key server: ratio 0.73 to 0.77 for 4 KiB GET on both hosts. This is the cipher and the key
  handling, without any key server call.
- **Large GETs lose 30 to 60 percent to the cipher, and the key server hardly matters.** For 16 MiB
  GET, SSE-S3 and SSE-C are the same within noise (0.70 and 0.68 on host-b at concurrency 16, 0.48
  and 0.48 on host-a). Server CPU per object rises by roughly 40 percent on host-b and 110 percent on
  host-a.
- **PUT shows no measurable encryption cost on these hosts.** PUT throughput is set by fsync and
  storage, and the paired ratios for SSE-S3 and SSE-C straddle 1 with wide intervals in almost every
  PUT cell. That says encryption is smaller than the noise, not that it is free.

## How this was measured

**What was tested.** The official image `rustfs/rustfs:1.0.7`, unmodified, as a single node with one
data directory, plain HTTP unless the cell says otherwise. Encryption at rest is RustFS's own
server-side encryption:

- SSE-S3: RustFS generates a 256-bit data key for each object, encrypts the object with AES-256-GCM
  and has a key server wrap the data key. The key server is OpenBao 2.6.6 with the Transit engine,
  reached over TLS 1.3, with the least-privilege AppRole policy of the project's encryption layer.
  In 1.0.7 RustFS calls Transit `encrypt` on every encrypted PUT and `decrypt` on every encrypted
  GET; no cache of unwrapped keys was found in the source.
- SSE-C: the client sends the key with every request. RustFS checks it against its MD5 and uses it
  with the same AES-256-GCM stream encryptor. There is no key server call.

Because SSE-C does the same cipher work without the key server, it is used to split the cost of
SSE-S3 into two parts: SSE-C compared with no encryption is the cipher, and SSE-S3 compared with
SSE-C is the key server round trip.

**Where.** Two shared machines, measured separately and never pooled:

| | host-a | host-b |
|---|---|---|
| CPU | 64-core workstation-class x86-64 (Zen 2), SMT on, one NUMA node | two 64-core server CPUs (Zen 3), 128 cores, SMT off, 8 NUMA nodes |
| Memory | 512 GB class | 512 GB class |
| Data path | ext4 on one NVMe SSD | ZFS striped over NVMe SSDs, lz4, 16K recordsize, sync=standard |
| Kernel, Docker | 6.8, Docker 29 | 7.0, Docker 26 |
| AppArmor for the containers | Docker default profile | a confined profile that allows unix sockets (the stock profile blocks them on this host) |

**Placement.** Server, load generator, key server and the delay proxy each run in their own
container with their own CPU set, a CPU limit equal to the set and a memory limit: 16 cores for the
server, 16 for the client, 4 for OpenBao, 4 for the proxy. On host-b each set is on its own NUMA
node where it fits, with memory bound to it. On host-a only the first hardware thread of each
physical core is used. Traffic is loopback (127.0.0.1, host networking, no NAT).

**Pairing.** Both hosts were busy with other work during the runs (load average often 30 to 140).
Comparing a run from one hour with a run from the next would mostly measure the neighbors. So every
comparison is paired: all variants of a suite run at the same time as separate containers on the
same cores, idle except for the one under load. A block is one cell (operation, object size,
concurrency) and one repetition; inside a block each variant runs once, back to back, in a
shuffled order. The ratio of two variants is taken inside the block, then summarized over 7
blocks: median, a 95 percent bootstrap interval of the median, and the range. Blocks are shuffled
over the whole run with a fixed seed.

**Noise control.** Before each cell the harness waits (up to 15 s) until the pinned cores are below
60 percent busy, and records the load average, the busy share of the cores before the cell, and
during the cell how many cores' worth of time other tenants used on our sets. A block is thrown
away and repeated (up to twice) if a cell started on busy cores, if other tenants used more than 5
cores' worth of our sets during a cell, if any request failed, or if the TLS group check failed.
Thrown away blocks are kept in `discarded/` and counted in the tables.

**Each cell.** warp 1.8.2 (built with Go 1.25) for PUT, GET and mixed load: 3 s warmup, then a 12 s
measured window. Only requests that finish inside the window count. Latency percentiles come from
every request in the window. Server CPU is the server container's cgroup CPU time over the window,
divided by the operations or the bytes. Key server CPU is the same for the OpenBao container.

**Data set and cache.** GET cells read from 500 objects of 4 KiB, 200 of 1 MiB or 40 of 16 MiB
(at most 640 MiB), on hosts with about 500 GB of RAM. Every read is served from memory (page cache
on host-a, ZFS ARC on host-b). These numbers say nothing about disk reads. PUT cells write new
objects for 12 to 15 s and do go through the file system and, depending on the durability mode,
fsync.

**TLS.** For TLS cells the client offers either X25519 only or X25519MLKEM768 then X25519. Before
every warp cell a probe with the same Go runtime and settings reads the group the server picked;
the connection-per-request and handshake tools record the group of every connection. RustFS 1.0.7
negotiates X25519MLKEM768 by itself when the client offers it.

## Results

### Item 1: encryption at rest, plain HTTP, one node

Seven interleaved blocks per cell. Each block runs none, SSE-S3 and SSE-C back to back in shuffled
order on the same pinned cores. The ratio columns are the median of the paired per-block ratios to
the unencrypted variant, with a 95 percent bootstrap interval. SSE-S3 uses OpenBao Transit on the
same host in its own container (4 cores). SSE-C sends the key with each request, so it needs no key
server. "KMS cores" is the key server's CPU use during the SSE-S3 cell. "noisy" means the interval
of a ratio was wide enough that the harness flagged it. Latency delta is SSE-S3 minus none at p99.

Host-b (ZFS storage, load average about 75 to 80 during the run):

| op | size | conc | none ops/s | SSE-C ratio [95% CI] | SSE-S3 ratio [95% CI] | SSE-S3 p99 delta ms | KMS cores | noisy |
|---|---|---|---|---|---|---|---|---|
| GET | 4KiB | 1 | 3,171 | 0.769 [0.676, 0.794] | 0.250 [0.225, 0.252] | 2.17 | 0.637 | yes |
| GET | 4KiB | 16 | 40,100 | 0.734 [0.701, 0.765] | 0.106 [0.104, 0.119] | 5.94 | 3.296 |  |
| GET | 4KiB | 64 | 66,391 | 0.753 [0.719, 0.770] | 0.077 [0.072, 0.085] | 19.07 | 3.668 |  |
| GET | 1MiB | 1 | 478.9 | 0.495 [0.481, 0.519] | 0.386 [0.344, 0.387] | 4.75 | 0.162 |  |
| GET | 1MiB | 16 | 2,981 | 0.640 [0.583, 0.732] | 0.542 [0.522, 0.580] | 8.68 | 1.317 | yes |
| GET | 1MiB | 64 | 2,961 | 0.676 [0.674, 0.695] | 0.633 [0.610, 0.648] | 35.93 | 1.429 |  |
| GET | 16MiB | 1 | 44.0 | 0.389 [0.371, 0.428] | 0.370 [0.358, 0.375] | 363.40 | 0.027 |  |
| GET | 16MiB | 16 | 197.7 | 0.683 [0.659, 0.694] | 0.701 [0.685, 0.720] | 26.79 | 0.141 |  |
| GET | 16MiB | 64 | 184.1 | 0.678 [0.668, 0.707] | 0.691 [0.672, 0.714] | 54.46 | 0.134 |  |
| PUT | 4KiB | 1 | 113.5 | 1.044 [0.768, 1.263] | 0.809 [0.733, 0.973] | 11.49 | 0.094 | yes |
| PUT | 4KiB | 16 | 594.5 | 0.945 [0.875, 1.293] | 0.728 [0.655, 1.114] | 102.85 | 0.430 | yes |
| PUT | 4KiB | 64 | 594.6 | 1.030 [0.917, 1.115] | 1.013 [0.740, 1.034] | 415.45 | 0.565 | yes |
| PUT | 1MiB | 1 | 30.1 | 1.008 [0.622, 1.760] | 0.821 [0.676, 0.892] | 9.07 | 0.033 | yes |
| PUT | 1MiB | 16 | 181.8 | 0.989 [0.906, 1.108] | 1.156 [0.745, 1.796] | -304.65 | 0.159 | yes |
| PUT | 1MiB | 64 | 152.4 | 1.325 [0.843, 1.995] | 1.177 [0.874, 1.417] | -152.41 | 0.138 | yes |
| PUT | 16MiB | 1 | 5.8 | 1.315 [1.227, 1.662] | 1.000 [0.886, 1.463] | 21.28 | 0.013 | yes |
| PUT | 16MiB | 16 | 13.3 | 0.953 [0.757, 1.062] | 1.595 [0.824, 1.738] | -160.84 | 0.023 | yes |
| PUT | 16MiB | 64 | 21.4 | 1.318 [0.580, 1.415] | 1.045 [0.724, 1.384] | -366.22 | 0.027 | yes |

Host-a (NVMe with ext4, load average rose from 55 to over 100 during the run):

| op | size | conc | none ops/s | SSE-C ratio [95% CI] | SSE-S3 ratio [95% CI] | SSE-S3 p99 delta ms | KMS cores | noisy |
|---|---|---|---|---|---|---|---|---|
| GET | 4KiB | 1 | 2,972 | 0.751 [0.723, 0.799] | 0.240 [0.233, 0.250] | 2.22 | 0.656 |  |
| GET | 4KiB | 16 | 31,374 | 0.752 [0.599, 0.775] | 0.119 [0.100, 0.130] | 8.32 | 3.237 | yes |
| GET | 4KiB | 64 | 56,205 | 0.752 [0.602, 0.770] | 0.088 [0.083, 0.091] | 20.31 | 3.687 | yes |
| GET | 1MiB | 1 | 412.5 | 0.479 [0.466, 0.504] | 0.387 [0.364, 0.402] | 8.68 | 0.174 | yes |
| GET | 1MiB | 16 | 3,007 | 0.527 [0.518, 0.547] | 0.442 [0.428, 0.451] | 12.74 | 1.332 | yes |
| GET | 1MiB | 64 | 2,246 | 0.588 [0.478, 0.732] | 0.549 [0.539, 0.566] | 167.18 | 1.398 | yes |
| GET | 16MiB | 1 | 44.2 | 0.368 [0.362, 0.411] | 0.378 [0.363, 0.429] | 47.77 | 0.027 | yes |
| GET | 16MiB | 16 | 252.8 | 0.476 [0.469, 0.590] | 0.477 [0.470, 0.761] | 78.48 | 0.163 | yes |
| GET | 16MiB | 64 | 273.8 | 0.479 [0.477, 0.492] | 0.472 [0.457, 0.474] | 326.95 | 0.174 |  |
| PUT | 4KiB | 1 | 240.8 | 0.947 [0.660, 1.181] | 0.810 [0.668, 0.943] | 1.31 | 0.196 | yes |
| PUT | 4KiB | 16 | 1,022 | 0.977 [0.391, 1.020] | 0.959 [0.902, 0.987] | 29.92 | 0.931 | yes |
| PUT | 4KiB | 64 | 889.1 | 0.973 [0.882, 1.071] | 0.985 [0.576, 1.018] | 77.12 | 0.945 | yes |
| PUT | 1MiB | 1 | 57.4 | 0.880 [0.642, 1.514] | 0.811 [0.601, 0.882] | 18.15 | 0.087 | yes |
| PUT | 1MiB | 16 | 85.8 | 1.088 [0.988, 8.040] | 1.030 [0.952, 8.902] | 5.28 | 0.426 | yes |
| PUT | 1MiB | 64 | 262.9 | 0.792 [0.221, 1.200] | 1.265 [0.954, 7.780] | -45.75 | 0.459 | yes |
| PUT | 16MiB | 1 | 9.8 | 1.227 [0.992, 1.316] | 1.023 [0.444, 1.200] | -2.46 | 0.018 | yes |
| PUT | 16MiB | 16 | 38.7 | 0.683 [0.480, 0.794] | 0.963 [0.722, 1.629] | 184.20 | 0.050 | yes |
| PUT | 16MiB | 64 | 34.8 | 0.802 [0.687, 2.800] | 2.007 [0.403, 3.224] | -983.96 | 0.058 | yes |

Reading the table:

- **Key server round trip (GET, 4 KiB).** SSE-S3 over SSE-C isolates it: 0.149 at concurrency 16 and
  0.107 at 64 on host-b. Per object, the key server used about 0.7 ms of CPU, and RustFS about 0.25
  ms more than with SSE-C. The throughput plateau (about 5,000 ops/s on both hosts, with the key
  server near 3.5 of 4 cores) is the key server's ceiling.
- **Cipher (GET, 16 MiB).** SSE-C over none is 0.37 to 0.39 at concurrency 1 on both hosts, and about
  0.68 (host-b) or 0.48 (host-a) once 16 or 64 requests share the cores. The key server adds
  nothing visible here: 0.03 to 0.17 cores.
- **Where the crossover sits.** At 1 MiB the two costs are of similar size on host-b (SSE-C 0.64,
  SSE-S3 0.54 at concurrency 16). Below that the key server dominates, above it the cipher does.
- **PUT.** Paired ratios for PUT jump between 0.7 and 2.5 from block to block because the storage
  sync time dominates (fsync median 2.2 ms on host-b and 1.3 ms on host-a for 4 KiB writes). The
  intervals include 1 nearly everywhere, so the only supportable statement is that any encryption
  cost on PUT is below the noise. Item 4 reruns PUT with relaxed durability to see further.

Data quality: host-b had 1 block repeated after contention, host-a had 3. The other test that ran on
host-b between about 00:15 and 00:26 local time on 2026-12-13 overlaps blocks 103 to 109 of 126. All
seven passed the harness's contention check (pre-run busy 14 to 47 percent of the pinned cores).
The GET ratios in those blocks match the other repetitions of the same cells (for example SSE-S3 over
none for 4 KiB GET at concurrency 64 was 0.085 in the overlapping block and 0.070 to 0.088 in the
others), so they stay in. PUT cells were noisy in every block and are flagged.

### Items 2 to 7

PENDING: still running.

## What these numbers do not show

- **One machine, loopback.** Client and server share memory bandwidth and caches, and no network
  card or network stack latency is involved. Over a real network the fixed costs (handshakes,
  key server calls) matter relatively less for large objects, because the transfer itself takes
  longer, and about the same for small ones.
- **Shared hosts.** Other tenants ran on the same machines. Pinning does not isolate, it only
  keeps our containers on known cores. The pairing makes ratios usable; absolute numbers move with
  the neighbors and should not be quoted as capacity figures.
- **Reads come from memory.** No GET cell touched a disk.
- **Short windows.** 12 s measured per cell after 3 s warmup. Seven repetitions spread over hours
  give the interval, but slow effects (garbage collection of old versions, scanner activity, a full
  cache) are not covered.
- **One key server node, on the same machine.** OpenBao ran as one node with raft storage, 4 cores,
  on the same host. A key server cluster, or one in another data center, behaves differently. Item 5
  adds artificial delay to show the trend.
- **Absolute numbers across hosts.** The hosts differ in CPU, storage and neighbors. Compare
  ratios, not throughput, between them.
- **Random data.** warp writes random bytes, which lz4 cannot compress, so plaintext and ciphertext
  cost the same on disk. With compressible data, encryption also removes the compression benefit,
  and that is not measured here.

## Guidance

PENDING until items 2 to 7 are in. One conclusion already stands from item 1: if the workload
is many small objects read at high rates, size the key server (or choose SSE-C with a client-held
key, or fewer, larger objects) before anything else; for large objects, plan for the cipher's CPU.
