## item1 on host-b

Discarded and repeated blocks: 1.

| fact | value |
|---|---|
| started_utc | 2026-12-12T20:58:53Z |
| finished_utc | 2026-12-12T23:52:34Z |
| load_at_start | 73.40 80.70 79.47 |
| load_at_end | 78.69 73.55 79.11 |
| duration_s | 12 |
| warmup_s | 3 |
| reps | 7 |
| server_ncpu | 16 |
| client_ncpu | 16 |
| kms_ncpu | 4 |
| server_mem_limit | 8g |
| container_extra_args | --security-opt apparmor=rustfs-hardening-default |
| storage fstype | zfs |
| storage sync | standard |
| storage compression | lz4 |
| storage recordsize | 16K |
| storage logbias | latency |
| storage primarycache | all |
| storage atime | off |
| fsync probe (4 KiB writes) | {"count": 400, "block_bytes": 4096, "fsync_p50_ms": 2.21, "fsync_p90_ms": 4.865, "fsync_p99_ms": 9.028, "fsync_max_ms": 505.805, "fdatasync_p50_ms": 3.237, "fdatasync_p90_ms": 5.543, "fdatasync_p99_ms": 9.222, "fdatasync_max_ms": 68.278} |
| idle server cores | none=0.000, sse-s3=0.001, sse-c=0.000 |

#### warp get 4KiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 3,171 | 12.4 | 1 | 0.29 | 0.52 | 1.66 | 0.206 | 0.004 | - |
| sse-s3 | 746.8 | 2.9 | 0.250 [0.225, 0.252] | 1.18 (0.89) | 2.69 (2.17) | 4.76 (2.94) | 0.571 | 0.637 | - |
| sse-c | 2,458 | 9.6 | 0.769 [0.676, 0.794] | 0.38 (0.09) | 0.65 (0.13) | 1.67 (0.14) | 0.311 | 0.004 | noisy_ratio |

#### warp get 4KiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 40,100 | 156.6 | 1 | 0.34 | 1.10 | 2.89 | 0.191 | 0.004 | - |
| sse-s3 | 4,862 | 19.0 | 0.106 [0.104, 0.119] | 3.04 (2.74) | 6.65 (5.94) | 11.04 (7.78) | 0.530 | 3.296 | - |
| sse-c | 31,004 | 121.1 | 0.734 [0.701, 0.765] | 0.45 (0.12) | 1.19 (0.32) | 3.00 (0.90) | 0.285 | 0.004 | - |

#### warp get 4KiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 66,391 | 259.3 | 1 | 0.86 | 2.41 | 5.53 | 0.183 | 0.004 | - |
| sse-s3 | 5,585 | 21.8 | 0.077 [0.072, 0.085] | 11.45 (10.61) | 21.10 (19.07) | 49.02 (43.48) | 0.525 | 3.668 | - |
| sse-c | 50,093 | 195.7 | 0.753 [0.719, 0.770] | 1.16 (0.30) | 3.21 (0.75) | 5.91 (0.37) | 0.265 | 0.004 | - |

#### warp get 1MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 478.9 | 478.9 | 1 | 1.91 | 2.80 | 5.75 | 1.895 | 0.004 | - |
| sse-s3 | 168.0 | 168.0 | 0.386 [0.344, 0.387] | 5.11 (3.10) | 7.65 (4.75) | 12.39 (6.25) | 4.609 | 0.162 | - |
| sse-c | 230.6 | 230.6 | 0.495 [0.481, 0.519] | 4.14 (2.24) | 5.75 (2.51) | 10.29 (4.26) | 4.099 | 0.003 | - |

#### warp get 1MiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 2,981 | 2,981 | 1 | 5.06 | 8.90 | 11.13 | 4.052 | 0.004 | - |
| sse-s3 | 1,635 | 1,635 | 0.542 [0.522, 0.580] | 8.96 (3.84) | 18.62 (8.68) | 51.65 (38.96) | 5.897 | 1.317 | - |
| sse-c | 1,989 | 1,989 | 0.640 [0.583, 0.732] | 7.35 (2.21) | 14.99 (5.78) | 19.78 (8.56) | 5.989 | 0.004 | noisy_ratio |

#### warp get 1MiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 2,961 | 2,961 | 1 | 20.81 | 42.85 | 65.46 | 5.053 | 0.004 | - |
| sse-s3 | 1,825 | 1,825 | 0.633 [0.610, 0.648] | 32.83 (12.00) | 78.52 (35.93) | 156.85 (100.77) | 7.540 | 1.429 | - |
| sse-c | 1,996 | 1,996 | 0.676 [0.674, 0.695] | 27.71 (7.16) | 87.40 (45.07) | 121.94 (65.42) | 7.493 | 0.004 | - |

#### warp get 16MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 44.0 | 704.0 | 1 | 20.96 | 27.23 | 757.59 | 26.915 | 0.003 | - |
| sse-s3 | 15.8 | 253.3 | 0.370 [0.358, 0.375] | 55.36 (34.08) | 396.01 (363.40) | 780.29 (138.49) | 55.739 | 0.027 | - |
| sse-c | 17.3 | 277.3 | 0.389 [0.371, 0.428] | 54.91 (33.32) | 65.96 (37.62) | 481.77 (-242.28) | 56.415 | 0.004 | - |

#### warp get 16MiB, concurrency 16

7 blocks, 1 repeated after contention.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 197.7 | 3,163 | 1 | 78.95 | 122.17 | 152.26 | 69.795 | 0.004 | - |
| sse-s3 | 140.7 | 2,251 | 0.701 [0.685, 0.720] | 111.99 (33.26) | 150.12 (26.79) | 167.17 (24.55) | 98.296 | 0.141 | - |
| sse-c | 135.7 | 2,171 | 0.683 [0.659, 0.694] | 115.79 (36.59) | 156.25 (34.24) | 266.28 (66.10) | 103.817 | 0.004 | - |

#### warp get 16MiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 184.1 | 2,945 | 1 | 333.24 | 704.64 | 868.41 | 81.725 | 0.004 | - |
| sse-s3 | 131.4 | 2,103 | 0.691 [0.672, 0.714] | 480.20 (157.26) | 720.77 (54.46) | 844.36 (5.10) | 117.460 | 0.134 | - |
| sse-c | 124.2 | 1,988 | 0.678 [0.668, 0.707] | 502.92 (171.04) | 771.27 (75.78) | 978.36 (165.81) | 119.448 | 0.004 | - |

#### warp put 4KiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 113.5 | 0.4 | 1 | 6.67 | 23.71 | 512.25 | 1.162 | 0.003 | - |
| sse-s3 | 74.8 | 0.3 | 0.809 [0.733, 0.973] | 8.82 (1.22) | 52.27 (11.49) | 528.77 (64.61) | 2.043 | 0.094 | noisy_ratio |
| sse-c | 91.5 | 0.4 | 1.044 [0.768, 1.263] | 7.15 (0.37) | 19.09 (-2.87) | 547.88 (7.94) | 1.401 | 0.004 | noisy_ratio |

#### warp put 4KiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 594.5 | 2.3 | 1 | 22.02 | 98.43 | 557.98 | 1.487 | 0.004 | - |
| sse-s3 | 517.0 | 2.0 | 0.728 [0.655, 1.114] | 23.64 (-0.26) | 252.51 (102.85) | 1,213 (138.45) | 1.789 | 0.430 | noisy_ratio |
| sse-c | 557.8 | 2.2 | 0.945 [0.875, 1.293] | 24.78 (-1.87) | 105.99 (4.31) | 547.51 (-9.48) | 1.673 | 0.004 | noisy_ratio |

#### warp put 4KiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 594.6 | 2.3 | 1 | 85.82 | 654.28 | 1,248 | 1.408 | 0.004 | - |
| sse-s3 | 605.8 | 2.4 | 1.013 [0.740, 1.034] | 88.18 (2.36) | 683.72 (415.45) | 967.91 (-95.95) | 1.792 | 0.565 | noisy_ratio |
| sse-c | 612.4 | 2.4 | 1.030 [0.917, 1.115] | 80.72 (5.58) | 419.28 (-151.34) | 754.20 (-552.95) | 1.682 | 0.004 | noisy_ratio |

#### warp put 1MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 30.1 | 30.1 | 1 | 21.83 | 233.44 | 1,307 | 7.888 | 0.003 | - |
| sse-s3 | 23.2 | 23.2 | 0.821 [0.676, 0.892] | 27.99 (3.77) | 483.73 (9.07) | 1,690 (417.53) | 9.359 | 0.033 | noisy_ratio |
| sse-c | 27.1 | 27.1 | 1.008 [0.622, 1.760] | 24.24 (1.56) | 376.85 (30.82) | 674.36 (137.50) | 9.808 | 0.004 | noisy_ratio |

#### warp put 1MiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 181.8 | 181.8 | 1 | 71.88 | 1,096 | 1,427 | 8.059 | 0.004 | - |
| sse-s3 | 162.2 | 162.2 | 1.156 [0.745, 1.796] | 68.06 (-5.78) | 610.15 (-304.65) | 874.64 (-365.28) | 9.473 | 0.159 | noisy_ratio |
| sse-c | 169.9 | 169.9 | 0.989 [0.906, 1.108] | 67.49 (-1.32) | 609.85 (-19.00) | 1,868 (217.99) | 9.346 | 0.004 | noisy_ratio |

#### warp put 1MiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 152.4 | 152.4 | 1 | 336.28 | 1,652 | 1,776 | 7.700 | 0.004 | - |
| sse-s3 | 146.4 | 146.4 | 1.177 [0.874, 1.417] | 266.39 (-27.34) | 1,710 (-152.41) | 1,896 (-175.12) | 9.050 | 0.138 | noisy_ratio |
| sse-c | 167.2 | 167.2 | 1.325 [0.843, 1.995] | 265.08 (-28.64) | 1,262 (-730.76) | 1,391 (-787.27) | 9.181 | 0.003 | noisy_ratio |

#### warp put 16MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 5.8 | 92.0 | 1 | 122.07 | 744.33 | 744.33 | 86.020 | 0.004 | - |
| sse-s3 | 6.6 | 105.3 | 1.000 [0.886, 1.463] | 102.70 (-13.49) | 838.67 (21.28) | 838.67 (-257.39) | 91.332 | 0.013 | noisy_ratio |
| sse-c | 7.8 | 125.3 | 1.315 [1.227, 1.662] | 99.54 (-21.93) | 692.12 (-394.88) | 697.63 (-52.21) | 91.232 | 0.003 | noisy_ratio |

#### warp put 16MiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 13.3 | 213.3 | 1 | 1,079 | 3,608 | 3,695 | 98.928 | 0.003 | - |
| sse-s3 | 15.7 | 250.7 | 1.595 [0.824, 1.738] | 545.17 (-394.77) | 3,687 (-160.84) | 4,524 (828.94) | 109.209 | 0.023 | noisy_ratio |
| sse-c | 14.2 | 226.7 | 0.953 [0.757, 1.062] | 1,131 (-89.60) | 3,485 (-202.65) | 3,544 (-151.44) | 103.766 | 0.003 | noisy_ratio |

#### warp put 16MiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 21.4 | 342.7 | 1 | 3,307 | 6,697 | 6,844 | 110.226 | 0.004 | - |
| sse-s3 | 21.0 | 336.0 | 1.045 [0.724, 1.384] | 3,208 (33.62) | 6,054 (-366.22) | 6,055 (-347.75) | 110.998 | 0.027 | noisy_ratio |
| sse-c | 17.3 | 277.3 | 1.318 [0.580, 1.415] | 3,387 (-463.17) | 6,321 (-1,052) | 6,757 (303.50) | 111.854 | 0.003 | noisy_ratio |

### Cipher and key server, separated

SSE-C does the same AES-GCM work on the data as SSE-S3 but needs no key server: the key comes with the request. So sse-c over none is the cipher (plus the key handling of SSE-C), and sse-s3 over sse-c is what the key server round trip adds on top.

| cell | comparison | pairs | throughput ratio [95% CI] | p50 delta ms | p99 delta ms | server CPU delta ms/op |
|---|---|---|---|---|---|---|
| get 4KiB c1 | sse-s3 over sse-c | 7 | 0.317 [0.297, 0.325] | 0.80 | 1.99 | 0.270 |
| get 4KiB c1 | sse-c over none | 7 | 0.769 [0.676, 0.794] | 0.09 | 0.13 | 0.095 |
| get 4KiB c16 | sse-s3 over sse-c | 7 | 0.149 [0.145, 0.155] | 2.62 | 5.62 | 0.245 |
| get 4KiB c16 | sse-c over none | 7 | 0.734 [0.701, 0.765] | 0.12 | 0.32 | 0.097 |
| get 4KiB c64 | sse-s3 over sse-c | 7 | 0.107 [0.100, 0.111] | 10.32 | 18.08 | 0.260 |
| get 4KiB c64 | sse-c over none | 7 | 0.753 [0.719, 0.770] | 0.30 | 0.75 | 0.083 |
| get 1MiB c1 | sse-s3 over sse-c | 7 | 0.756 [0.722, 0.779] | 1.01 | 2.37 | 0.508 |
| get 1MiB c1 | sse-c over none | 7 | 0.495 [0.481, 0.519] | 2.24 | 2.51 | 2.219 |
| get 1MiB c16 | sse-s3 over sse-c | 7 | 0.843 [0.761, 0.938] | 1.61 | 3.39 | -0.006 |
| get 1MiB c16 | sse-c over none | 7 | 0.640 [0.583, 0.732] | 2.21 | 5.78 | 1.806 |
| get 1MiB c64 | sse-s3 over sse-c | 7 | 0.914 [0.891, 0.925] | 5.03 | -6.19 | 0.116 |
| get 1MiB c64 | sse-c over none | 7 | 0.676 [0.674, 0.695] | 7.16 | 45.07 | 2.429 |
| get 16MiB c1 | sse-s3 over sse-c | 7 | 0.952 [0.852, 1.000] | 1.93 | 1.41 | 1.820 |
| get 16MiB c1 | sse-c over none | 7 | 0.389 [0.371, 0.428] | 33.32 | 37.62 | 28.534 |
| get 16MiB c16 | sse-s3 over sse-c | 7 | 1.044 [0.999, 1.092] | -4.39 | -9.05 | -2.256 |
| get 16MiB c16 | sse-c over none | 7 | 0.683 [0.659, 0.694] | 36.59 | 34.24 | 34.555 |
| get 16MiB c64 | sse-s3 over sse-c | 7 | 1.020 [0.972, 1.072] | -13.78 | -22.51 | -2.731 |
| get 16MiB c64 | sse-c over none | 7 | 0.678 [0.668, 0.707] | 171.04 | 75.78 | 38.549 |
| put 4KiB c1 | sse-s3 over sse-c | 7 | 0.868 [0.779, 0.918] | 1.45 | 33.18 | 0.307 |
| put 4KiB c1 | sse-c over none | 7 | 1.044 [0.768, 1.263] | 0.37 | -2.87 | 0.211 |
| put 4KiB c16 | sse-s3 over sse-c | 7 | 0.693 [0.483, 1.240] | 0.95 | 124.94 | 0.282 |
| put 4KiB c16 | sse-c over none | 7 | 0.945 [0.875, 1.293] | -1.87 | 4.31 | 0.049 |
| put 4KiB c64 | sse-s3 over sse-c | 7 | 0.927 [0.869, 1.119] | 0.64 | 85.26 | 0.167 |
| put 4KiB c64 | sse-c over none | 7 | 1.030 [0.917, 1.115] | 5.58 | -151.34 | 0.167 |
| put 1MiB c1 | sse-s3 over sse-c | 7 | 0.933 [0.494, 1.087] | 0.20 | -116.26 | 0.069 |
| put 1MiB c1 | sse-c over none | 7 | 1.008 [0.622, 1.760] | 1.56 | 30.82 | 2.025 |
| put 1MiB c16 | sse-s3 over sse-c | 7 | 1.100 [0.974, 1.617] | -2.49 | -149.76 | 0.127 |
| put 1MiB c16 | sse-c over none | 7 | 0.989 [0.906, 1.108] | -1.32 | -19.00 | 1.068 |
| put 1MiB c64 | sse-s3 over sse-c | 7 | 1.069 [0.362, 2.130] | 1.31 | 270.99 | 0.057 |
| put 1MiB c64 | sse-c over none | 7 | 1.325 [0.843, 1.995] | -28.64 | -730.76 | 1.246 |
| put 16MiB c1 | sse-s3 over sse-c | 7 | 0.759 [0.602, 1.113] | 5.99 | 456.37 | -2.296 |
| put 16MiB c1 | sse-c over none | 7 | 1.315 [1.227, 1.662] | -21.93 | -394.88 | 7.055 |
| put 16MiB c16 | sse-s3 over sse-c | 7 | 1.216 [0.995, 2.610] | -265.92 | 999.01 | 5.443 |
| put 16MiB c16 | sse-c over none | 7 | 0.953 [0.757, 1.062] | -89.60 | -202.65 | -1.677 |
| put 16MiB c64 | sse-s3 over sse-c | 7 | 1.019 [0.793, 1.248] | -42.44 | -709.12 | -0.856 |
| put 16MiB c64 | sse-c over none | 7 | 1.318 [0.580, 1.415] | -463.17 | -1,052 | 8.958 |

