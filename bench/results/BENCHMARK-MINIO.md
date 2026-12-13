# RustFS 1.0.7 and MinIO on one host: single-node comparison

This page compares the throughput, latency and resource use of RustFS 1.0.7 and a MinIO community build on one machine, one drive, plain HTTP over loopback, with default settings on both sides. It is a single-node result from a shared host. It says nothing about distributed mode, erasure coding, TLS, encryption or a real network. Read the limits section before quoting a number.

Raw results are in `bench/results/host-b/20261213-rustfs/` and `bench/results/host-b/20261213-minio/`. The same tables are in `bench/results/host-b/COMPARISON-MINIO.md`.

## Setup

| Item | RustFS | MinIO |
|---|---|---|
| Image | `rustfs/rustfs:1.0.7` | `coollabsio/minio:RELEASE.2025-10-15T17-29-55Z` |
| Digest | `sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c` | `sha256:69b55a1c1c5dc285ce04db96689f5b2102317fc77a50680a1874ca6efd1c87f9` |
| Build | upstream release, commit 03c8a17 | third-party rebuild of the upstream source, Go 1.24.9, `commit-id=DEVELOPMENT.GOGET` |
| User in container | unprivileged (uid 10001) | root (uid 0) |
| Started as | image default, `RUSTFS_VOLUMES=/data`, console off | `server /data --address 127.0.0.1:PORT --console-address 127.0.0.1:PORT2` |
| Tuning | none | none |

About the MinIO image. MinIO stopped publishing community images in late 2025. The registry paths `quay.io/minio/minio` and `minio/minio` could not be pulled from the test host (the first answered "unauthorized", the second does not exist on the Docker Hub namespace). The only MinIO image available and verifiable on the host was the `coollabsio/minio` rebuild above. It is not an official MinIO build. Its version string is the upstream release `RELEASE.2025-10-15T17-29-55Z`, but the binary was compiled by a third party, so differences from the last official binary are possible and were not checked.

Host and placement (host-b): 64-core x86-64 server CPU, SMT off, 8 NUMA nodes of 16 cores. Server on one whole node (16 cores, 24 GiB limit), load generator on another node (16 cores, 16 GiB limit), memory bound to the same node, host networking over 127.0.0.1. Data directory on striped NVMe SSDs in one ZFS pool with lz4 and a 16K record size, one directory per server, default sync setting. Same container security profile for both servers. Kernel 7.0.14, Docker 26.1.5.

Load generators: warp 1.8.2 (Go 1.25.14) for PUT, GET, range, mixed, LIST and multipart; oha 1.17.0 for single-URL GETs. Both are in one tools image used for both runs.

## Method

The method is the one in the harness README (`bench/harness/README.md`, sections "Method" and "Comparing with MinIO"). In short:

- Profile `quick`: 20 s measured after 5 s warmup, 3 repetitions per case, 123 cell runs per server.
- Matrix: PUT and GET at 4 KiB, 64 KiB, 1 MiB and 16 MiB; 64 KiB range GETs from 1 GiB objects; 80/20 GET/PUT at 1 MiB; LIST over 5,000 objects; 1 GiB multipart upload; oha GET of one URL at 4 KiB and 1 MiB. Concurrency 1, 16 and 64 (1 and 4 for multipart).
- The order of all (case, repetition) pairs is shuffled with the same seed for both servers.
- Server and load generator are pinned to separate NUMA nodes. The harness records how busy those cores were with other tenants' work and flags it.
- Both runs used the same harness, the same pin file and the same credentials file generation. MinIO ran first (from 10:32 to about 12:05 local time on the host), RustFS started right after (about 12:08 to 14:12). No tuning on either side.

How to read the tables. "MinIO/RustFS" is the ratio of median ops/s. The interval is built from the lowest and highest repetition of each side (lowest MinIO over highest RustFS, to highest MinIO over lowest RustFS). With three repetitions it is deliberately wide. A difference is named only when the whole interval is on one side of 1.00. The word "flagged" means that at least one side carries the flag `noisy` (coefficient of variation of throughput over 5 percent), `heavy-load` (host load average above 96 during the cell), `client-cpu`, `contended` or `invalid`. Flagged rows are shown, but treat them as indications.

## Durability in the default configuration

Neither server was tuned, so this matters for the write results. Sync-related system calls were counted with `strace` on the running server container while it handled sequential PUTs (50 each of 4 KiB and 64 KiB, 20 of 16 MiB, one client, empty bucket, idle server showed none).

| Server | 4 KiB PUT | 64 KiB PUT | 16 MiB PUT |
|---|---|---|---|
| RustFS | about 3.5 `fsync` and 1.7 `fdatasync` per PUT | about 2.4 `fsync` and 1.2 `fdatasync` | about 4 `fsync` and 2.5 `fdatasync` |
| MinIO | 1 `fdatasync` | 1 `fdatasync` | 1 `fdatasync`, and the data file opened with `O_DSYNC` |

Both servers flush to stable storage before acknowledging a PUT in their default configuration. RustFS 1.0.7 does it with several calls per object (several files and directories are synced), MinIO with one `fdatasync` per object. The counts come from all threads of the container, so they are approximate, and they say how many sync calls were made, not how long they took. The durability mode of either server was not changed (defaults only), so how much of the PUT difference below comes from this is not known. It is a plausible contributor, not a measured one.

On this file system the ZFS `sync` property is `standard`, so a sync call is honored.

## Results

Ratios are MinIO divided by RustFS. Values above 1.00 mean MinIO was higher.

### Throughput

| workload | size | conc | RustFS ops/s | MinIO ops/s | MinIO/RustFS | interval | verdict |
|---|---|---|---|---|---|---|---|
| get | 4KiB | 1 | 3,423 | 2,200 | 0.64 | 0.63 to 0.70 | RustFS higher |
| get | 64KiB | 1 | 2,943 | 2,003 | 0.68 | 0.67 to 0.71 | RustFS higher |
| get | 1MiB | 1 | 544 | 810 | 1.49 | 1.43 to 1.56 | MinIO higher |
| get | 16MiB | 1 | 46 | 92 | 1.99 | 1.63 to 2.16 | MinIO higher (flagged) |
| get | 4KiB | 16 | 47,923 | 33,236 | 0.69 | 0.67 to 0.79 | RustFS higher (flagged) |
| get | 64KiB | 16 | 40,920 | 27,953 | 0.68 | 0.67 to 0.71 | RustFS higher |
| get | 1MiB | 16 | 3,221 | 5,080 | 1.58 | 1.51 to 1.59 | MinIO higher |
| get | 16MiB | 16 | 195 | 443 | 2.27 | 1.90 to 2.36 | MinIO higher (flagged) |
| get | 4KiB | 64 | 75,875 | 42,231 | 0.56 | 0.52 to 0.60 | RustFS higher (flagged) |
| get | 64KiB | 64 | 61,910 | 30,690 | 0.50 | 0.46 to 0.55 | RustFS higher (flagged) |
| get | 1MiB | 64 | 3,094 | 4,615 | 1.49 | 1.46 to 1.52 | MinIO higher |
| get | 16MiB | 64 | 182 | 313 | 1.72 | 1.56 to 1.99 | MinIO higher (flagged) |
| http1 | 4KiB | 1 | 5,057 | 2,661 | 0.53 | 0.50 to 0.53 | RustFS higher |
| http1 | 1MiB | 1 | 615 | 968 | 1.57 | 1.49 to 1.58 | MinIO higher |
| http1 | 4KiB | 16 | 70,681 | 39,138 | 0.55 | 0.54 to 0.56 | RustFS higher |
| http1 | 1MiB | 16 | 3,561 | 5,141 | 1.44 | 1.39 to 1.48 | MinIO higher (flagged) |
| http1 | 4KiB | 64 | 82,805 | 41,159 | 0.50 | 0.49 to 0.51 | RustFS higher (flagged) |
| http1 | 1MiB | 64 | 3,357 | 4,784 | 1.43 | 1.31 to 1.46 | MinIO higher |
| list | 1KiB | 1 | 2 | 2 | 0.98 | 0.89 to 1.00 | inside noise |
| list | 1KiB | 16 | 652 | 191 | 0.29 | 0.28 to 0.30 | RustFS higher |
| list | 1KiB | 64 | 4,043 | 792 | 0.20 | 0.19 to 0.21 | RustFS higher |
| mixed | 1MiB | 1 | 165 | 214 | 1.30 | 0.40 to 3.38 | inside noise (flagged) |
| mixed | 1MiB | 16 | 434 | 1,139 | 2.62 | 1.56 to 7.03 | MinIO higher (flagged) |
| mixed | 1MiB | 64 | 1,037 | 1,516 | 1.46 | 0.87 to 2.09 | inside noise (flagged) |
| mpart | 1GiB | 1 | 3 | 5 | 1.41 | 0.50 to 3.00 | inside noise (flagged) |
| mpart | 1GiB | 4 | 6 | 7 | 1.29 | 0.24 to 1.72 | inside noise (flagged) |
| put | 4KiB | 1 | 130 | 428 | 3.29 | 1.20 to 5.82 | MinIO higher (flagged) |
| put | 64KiB | 1 | 122 | 205 | 1.68 | 1.17 to 2.96 | MinIO higher (flagged) |
| put | 1MiB | 1 | 37 | 97 | 2.62 | 1.36 to 3.39 | MinIO higher (flagged) |
| put | 16MiB | 1 | 4 | 8 | 1.97 | 0.86 to 3.39 | inside noise (flagged) |
| put | 4KiB | 16 | 1,282 | 1,612 | 1.26 | 0.80 to 3.07 | inside noise (flagged) |
| put | 64KiB | 16 | 347 | 951 | 2.75 | 0.83 to 4.07 | inside noise (flagged) |
| put | 1MiB | 16 | 179 | 281 | 1.57 | 0.88 to 2.56 | inside noise (flagged) |
| put | 16MiB | 16 | 14 | 11 | 0.76 | 0.29 to 3.15 | inside noise (flagged) |
| put | 4KiB | 64 | 1,056 | 3,295 | 3.12 | 2.71 to 4.64 | MinIO higher (flagged) |
| put | 64KiB | 64 | 401 | 1,138 | 2.84 | 1.43 to 5.16 | MinIO higher (flagged) |
| put | 1MiB | 64 | 173 | 103 | 0.60 | 0.27 to 4.20 | inside noise (flagged) |
| put | 16MiB | 64 | 16 | 47 | 3.02 | 1.79 to 3.41 | MinIO higher (flagged) |
| range | 1GiB | 1 | 600 | 953 | 1.59 | 1.26 to 1.70 | MinIO higher (flagged) |
| range | 1GiB | 16 | 4,290 | 5,478 | 1.28 | 1.25 to 1.32 | MinIO higher (flagged) |
| range | 1GiB | 64 | 3,504 | 3,917 | 1.12 | 0.87 to 1.37 | inside noise (flagged) |

### Latency, server CPU cost and server memory

Latency is the median over repetitions of the per-repetition percentile. Core-s/GiB is server CPU seconds per GiB moved in the measured window (lower is cheaper); for 4 KiB objects it is dominated by the per-request cost. Peak RSS is the anonymous memory of the server's cgroup. The server lives for the whole run and keeps what it allocated for earlier cells, so these values are peaks over the cell, not the memory needed for that cell alone. LIST has no core-s/GiB because it moves almost no payload.

| workload | size | conc | p50 ms RustFS | p50 ms MinIO | p99 ms RustFS | p99 ms MinIO | core-s/GiB RustFS | core-s/GiB MinIO | peak RSS MiB RustFS | peak RSS MiB MinIO | flags RustFS | flags MinIO |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| get | 4KiB | 1 | 0.27 | 0.44 | 0.45 | 0.59 | 53.27 | 128.60 | 338 | 874 | - | - |
| get | 64KiB | 1 | 0.31 | 0.49 | 0.53 | 0.62 | 3.82 | 8.01 | 570 | 2,465 | - | - |
| get | 1MiB | 1 | 1.81 | 1.20 | 2.36 | 1.59 | 1.84 | 1.37 | 539 | 2,641 | - | - |
| get | 16MiB | 1 | 21.27 | 10.09 | 28.20 | 16.83 | 1.65 | 0.78 | 426 | 3,130 | - | noisy |
| get | 4KiB | 16 | 0.30 | 0.46 | 0.70 | 0.77 | 50.06 | 103.60 | 418 | 2,587 | noisy | - |
| get | 64KiB | 16 | 0.35 | 0.55 | 0.81 | 1.04 | 3.68 | 7.89 | 572 | 2,727 | - | - |
| get | 1MiB | 16 | 4.81 | 2.90 | 8.23 | 7.17 | 4.01 | 2.84 | 454 | 2,895 | - | - |
| get | 16MiB | 16 | 80.73 | 35.30 | 118.68 | 52.87 | 4.82 | 2.02 | 613 | 950 | - | noisy |
| get | 4KiB | 64 | 0.75 | 1.34 | 1.89 | 4.16 | 47.49 | 97.26 | 492 | 2,617 | noisy | - |
| get | 64KiB | 64 | 0.98 | 1.76 | 2.29 | 7.10 | 3.65 | 7.77 | 575 | 2,691 | noisy | heavy-load |
| get | 1MiB | 64 | 20.09 | 10.27 | 38.95 | 52.70 | 5.09 | 2.99 | 498 | 2,971 | - | - |
| get | 16MiB | 64 | 332.78 | 204.19 | 669.07 | 344.85 | 5.18 | 2.84 | 1,465 | 3,401 | - | noisy |
| http1 | 4KiB | 1 | 0.19 | 0.37 | 0.24 | 0.47 | 48.28 | 110.70 | 572 | 2,599 | - | - |
| http1 | 1MiB | 1 | 1.59 | 1.01 | 2.25 | 1.40 | 1.68 | 1.26 | 418 | 2,706 | - | - |
| http1 | 4KiB | 16 | 0.21 | 0.39 | 0.45 | 0.66 | 50.92 | 104.84 | 396 | 2,587 | - | - |
| http1 | 1MiB | 16 | 4.31 | 2.69 | 7.83 | 8.44 | 3.60 | 2.68 | 563 | 2,945 | - | heavy-load |
| http1 | 4KiB | 64 | 0.77 | 1.28 | 1.37 | 5.28 | 49.06 | 101.05 | 432 | 2,587 | - | heavy-load |
| http1 | 1MiB | 64 | 18.57 | 11.01 | 35.98 | 46.03 | 4.50 | 2.89 | 486 | 2,901 | - | - |
| list | 1KiB | 1 | 481.43 | 507.43 | 500.83 | 520.09 | - | - | 512 | 2,649 | - | - |
| list | 1KiB | 16 | 24.13 | 86.00 | 32.05 | 136.41 | - | - | 423 | 4,042 | - | - |
| list | 1KiB | 64 | 14.25 | 90.33 | 39.68 | 114.89 | - | - | 475 | 2,849 | - | - |
| mixed | 1MiB | 1 | 2.00 | 1.34 | 59.97 | 20.21 | 3.05 | 2.17 | 536 | 2,592 | noisy | noisy |
| mixed | 1MiB | 16 | 3.29 | 2.01 | 558.54 | 175.44 | 4.06 | 2.76 | 502 | 2,930 | noisy | noisy |
| mixed | 1MiB | 64 | 3.50 | 3.73 | 858.62 | 616.50 | 4.26 | 3.24 | 521 | 2,821 | noisy | noisy |
| mpart | 1GiB | 1 | 874.01 | 552.97 | 3,123.39 | 3,561.92 | 5.27 | 3.80 | 459 | 2,509 | noisy | noisy |
| mpart | 1GiB | 4 | 2,417.73 | 1,816.57 | 3,983.05 | 6,962.08 | 5.84 | 4.57 | 450 | 2,846 | noisy | heavy-load,noisy |
| put | 4KiB | 1 | 4.83 | 1.58 | 23.64 | 4.57 | 267.92 | 235.03 | 439 | 2,544 | noisy | - |
| put | 64KiB | 1 | 4.89 | 2.75 | 36.88 | 14.51 | 20.54 | 20.33 | 422 | 3,255 | noisy | noisy |
| put | 1MiB | 1 | 16.91 | 7.92 | 90.54 | 38.75 | 7.14 | 4.88 | 438 | 2,440 | noisy | heavy-load,noisy |
| put | 16MiB | 1 | 126.62 | 71.71 | 1,762.30 | 778.91 | 5.20 | 3.98 | 441 | 2,601 | noisy | noisy |
| put | 4KiB | 16 | 9.46 | 4.90 | 74.33 | 90.66 | 315.53 | 301.37 | 517 | 2,543 | noisy | noisy |
| put | 64KiB | 16 | 25.66 | 11.27 | 1,082.02 | 132.45 | 26.20 | 22.32 | 483 | 2,975 | noisy | noisy |
| put | 1MiB | 16 | 52.02 | 34.90 | 1,168.48 | 711.24 | 8.02 | 6.18 | 602 | 2,654 | noisy | noisy |
| put | 16MiB | 16 | 901.99 | 1,571.18 | 3,907.46 | 3,455.62 | 6.17 | 4.64 | 908 | 2,690 | noisy | noisy |
| put | 4KiB | 64 | 42.72 | 10.16 | 639.28 | 64.59 | 320.08 | 280.16 | 172 | 347 | noisy | noisy |
| put | 64KiB | 64 | 100.60 | 37.10 | 2,008.47 | 537.55 | 27.33 | 24.06 | 551 | 3,105 | noisy | heavy-load,noisy |
| put | 1MiB | 64 | 294.41 | 326.63 | 3,037.34 | 2,396.94 | 7.83 | 6.43 | 639 | 2,816 | noisy | noisy |
| put | 16MiB | 64 | 2,856.12 | 1,353.62 | 9,849.97 | 3,823.06 | 6.81 | 5.02 | 1,637 | 2,654 | noisy | noisy |
| range | 1GiB | 1 | 1.63 | 1.00 | 2.72 | 1.64 | 25.63 | 18.06 | 318 | 2,512 | noisy | heavy-load,noisy |
| range | 1GiB | 16 | 3.51 | 2.70 | 6.76 | 7.06 | 45.21 | 42.13 | 547 | 2,851 | - | heavy-load |
| range | 1GiB | 64 | 14.50 | 12.67 | 53.07 | 61.57 | 66.84 | 55.47 | 497 | 2,925 | noisy | invalid,errors,heavy-load,no_data,noisy |

## What the numbers say

Reads of small objects (4 KiB and 64 KiB GET, oha 4 KiB). RustFS was higher in every cell. MinIO reached 0.50 to 0.69 of RustFS throughput, and the intervals are clear of 1.00 in all of them. Where the cells carry no flag (GET 4 KiB and 64 KiB at concurrency 1, 64 KiB at 16, oha 4 KiB at 1 and 16), the ratio is 0.53 to 0.70. RustFS also used about half the server CPU per GiB and less memory at peak (0.3 to 0.6 GiB against 0.9 to 2.7 GiB). p99 was lower on RustFS in all of these cells; the gap is small at low concurrency (0.45 against 0.59 ms) and larger at 64 (for 4 KiB GET, 1.9 against 4.2 ms).

Reads of larger objects (1 MiB and 16 MiB GET, oha 1 MiB, range GET). MinIO was higher. At 1 MiB the ratio is 1.43 to 1.58 with intervals clear of 1.00. At 16 MiB it is 1.7 to 2.3, but all three of those cells are flagged noisy on the MinIO side. Range GETs of 64 KiB from 1 GiB objects: 1.59 at concurrency 1 and 1.28 at 16 (both flagged for host load on the MinIO side), 1.12 at 64 with an interval that includes 1.00. MinIO used less CPU per GiB in these cells, for example 2.8 against 4.0 at 1 MiB, concurrency 16. The p50 for 1 MiB and 16 MiB GET was lower on MinIO; at concurrency 64 and 1 MiB the p99 was lower on RustFS in the GET case (39 against 53 ms) and in oha (36 against 46 ms).

LIST. RustFS was higher at concurrency 16 and 64: 652 against 191 and 4,043 against 792 ops/s, ratios 0.29 and 0.20, intervals clear of 1.00, no flags. At concurrency 1 both servers did about 2 ops/s with a p50 near 0.5 s, and there is no difference. These are LIST calls over 5,000 small objects in one bucket, so this is one listing shape only.

PUT. MinIO had the higher median in 10 of the 12 cells, with ratios from 1.26 to 3.29, and RustFS in two (16 MiB at concurrency 16, 0.76, and 1 MiB at 64, 0.60, both with intervals that include 1.00). In 6 of the 12 PUT cells the intervals include 1.00. The cells where the interval is clear of 1.00 are 4 KiB at concurrency 1 and 64, 64 KiB at 1 and 64, 1 MiB at 1, and 16 MiB at 64, all MinIO higher, and all flagged because both servers were noisy on writes (CoV above 5 percent in every PUT cell on both sides, and the MinIO side also ran under heavy host load in several). PUT p99 on RustFS was high in many cells (for example 2.0 s for 64 KiB at concurrency 64 against 0.54 s). The single-object write path of this storage, a ZFS pool shared with other tenants, adds variance that three repetitions cannot average out. The honest reading is that MinIO tends to be faster at small and mid-size PUTs under these defaults, by a factor that is somewhere between 1.2 and 4, and that the data here does not pin it down further.

Mixed 80/20 at 1 MiB. MinIO was higher at all three concurrencies (1.30, 2.62, 1.46) but only the middle one has an interval clear of 1.00 and all are flagged noisy on both sides.

Multipart upload of 1 GiB. 1.41 and 1.29, intervals include 1.00, flagged. No difference is shown.

CPU and memory. For GET and oha of objects up to 64 KiB, RustFS used about half the CPU per GiB of MinIO. For 1 MiB and larger, and for PUT, RustFS used 1.1 to 2.4 times as much (see the table). MinIO's peak anonymous memory was 2.4 to 3.4 GiB in most cells, RustFS's 0.2 to 1.6 GiB.

## Flags and anything that does not look right

- MinIO range GET 1 GiB at concurrency 64 is marked invalid. In repetition 3 warp failed while preparing the data set (it could not upload the 1 GiB objects: "You did not provide the number of bytes specified by the Content-Length HTTP header") and exited with an error before any measurement. The other two repetitions are valid, so that cell is a median of two. The server log showed no error. Whether this is a MinIO behavior, a warp behavior on very long uploads, or an effect of host load was not investigated, and the cell was not rerun.
- The two runs were not under the same host load. During the MinIO run the 1-minute load average ranged from 30 to 204 and 11 of 123 cells were over the heavy-load threshold. During the RustFS run it ranged from 16 to 69 and no cell was over it. If heavy load slows a server, this favors RustFS, most visibly in the PUT and multipart rows. The harness pins and measures the cores but cannot isolate them from other tenants. A rerun of both in alternating order, or on a quiet host, would be the proper check, and was not done.
- PUT and mixed cells are noisy on both servers. Use them as a direction, not a size.
- Several GET 16 MiB cells show lower throughput at concurrency 64 than at 16 on both servers, so those cells are limited by something other than the server's request handling (memory bandwidth, the file system cache or the client). Which one was not identified.
- The durability counts above come from a short strace sample, not from a latency measurement.

## Limits

- One host, one run per server, three repetitions per cell. The intervals are range-based and wide.
- Shared host. Other tenants were running. The harness measures it and flags it, as above, but cannot remove it.
- Loopback only. The network stack and any NIC are not in the result. A real client over a real network will see different numbers, and for large objects the network is likely to become the limit before either server does.
- Warm cache. Caches were not dropped, the data sets are far smaller than RAM, and reads came from memory. Disk read speed was not measured.
- Single drive, no erasure coding, no replication. A distributed deployment was not measured here.
- Defaults only. Neither server was tuned, and the default durability behavior differs as described above.
- Plain HTTP, no encryption.
- The MinIO binary is a third-party rebuild of an upstream release from October 2025, not the official image, and it ran as root inside its container while RustFS ran as an unprivileged user.
- Warp's data generator produces random bytes, so lz4 on the storage did no work.
- One object size mix and one LIST shape. Other mixes, key counts and hot-key patterns were not tried.

## Reproduce

```sh
HOST_LABEL=host-b PROFILE=quick RUN_NAME=20261213-minio SERVER_KIND=minio \
  SERVER_IMAGE=coollabsio/minio@sha256:69b55a1c1c5dc285ce04db96689f5b2102317fc77a50680a1874ca6efd1c87f9 \
  IMAGE_LABEL=minio-2025-10-15 ./run.sh
HOST_LABEL=host-b PROFILE=quick RUN_NAME=20261213-rustfs SERVER_KIND=rustfs \
  SERVER_IMAGE=rustfs/rustfs@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c \
  IMAGE_LABEL=upstream-1.0.7 ./run.sh
python3 compare.py runs/20261213-rustfs runs/20261213-minio RustFS MinIO --servers
```
