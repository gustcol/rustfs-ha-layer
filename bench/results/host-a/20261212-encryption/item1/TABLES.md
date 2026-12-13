## item1 on host-a

Discarded and repeated blocks: 3.

| fact | value |
|---|---|
| started_utc | 2026-12-12T20:59:50Z |
| finished_utc | 2026-12-13T00:40:28Z |
| load_at_start | 56.64 53.78 44.86 |
| load_at_end | 83.04 106.02 123.16 |
| duration_s | 12 |
| warmup_s | 3 |
| reps | 7 |
| server_ncpu | 16 |
| client_ncpu | 16 |
| kms_ncpu | 4 |
| server_mem_limit | 8g |
| container_extra_args | none |
| storage fstype | ext4 |
| storage device_rotational | 0 |
| storage device_transport | nvme |
| fsync probe (4 KiB writes) | {"count": 400, "block_bytes": 4096, "fsync_p50_ms": 1.342, "fsync_p90_ms": 1.545, "fsync_p99_ms": 2.643, "fsync_max_ms": 68.835, "fdatasync_p50_ms": 1.372, "fdatasync_p90_ms": 1.541, "fdatasync_p99_ms": 2.368, "fdatasync_max_ms": 4.364} |
| idle server cores | none=0.001, sse-s3=0.001, sse-c=0.000 |

#### warp get 4KiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 2,972 | 11.6 | 1 | 0.31 | 0.66 | 1.99 | 0.247 | 0.004 | - |
| sse-s3 | 693.1 | 2.7 | 0.240 [0.233, 0.250] | 1.35 (1.03) | 2.91 (2.22) | 4.68 (2.38) | 0.742 | 0.656 | - |
| sse-c | 2,254 | 8.8 | 0.751 [0.723, 0.799] | 0.41 (0.11) | 0.83 (0.14) | 2.53 (0.46) | 0.358 | 0.004 | - |

#### warp get 4KiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 31,374 | 122.6 | 1 | 0.45 | 1.22 | 3.75 | 0.235 | 0.006 | - |
| sse-s3 | 4,082 | 15.9 | 0.119 [0.100, 0.130] | 3.56 (3.15) | 9.38 (8.32) | 16.76 (13.01) | 0.674 | 3.237 | noisy_ratio |
| sse-c | 24,300 | 94.9 | 0.752 [0.599, 0.775] | 0.60 (0.15) | 1.55 (0.35) | 4.38 (1.08) | 0.344 | 0.006 | noisy_ratio |

#### warp get 4KiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 56,205 | 219.5 | 1 | 1.01 | 3.58 | 7.64 | 0.229 | 0.006 | - |
| sse-s3 | 5,029 | 19.6 | 0.088 [0.083, 0.091] | 12.76 (11.71) | 24.12 (20.31) | 42.99 (36.32) | 0.591 | 3.687 | - |
| sse-c | 42,373 | 165.5 | 0.752 [0.602, 0.770] | 1.38 (0.37) | 4.37 (0.86) | 9.23 (2.91) | 0.325 | 0.005 | noisy_ratio |

#### warp get 1MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 412.5 | 412.5 | 1 | 2.36 | 3.85 | 7.75 | 2.476 | 0.004 | - |
| sse-s3 | 151.4 | 151.4 | 0.387 [0.364, 0.402] | 6.28 (3.70) | 11.77 (8.68) | 30.48 (15.85) | 5.737 | 0.174 | noisy_ratio |
| sse-c | 199.5 | 199.5 | 0.479 [0.466, 0.504] | 4.90 (2.58) | 6.81 (3.36) | 11.12 (4.03) | 5.167 | 0.004 | - |

#### warp get 1MiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 3,007 | 3,007 | 1 | 4.99 | 9.79 | 24.29 | 3.629 | 0.004 | - |
| sse-s3 | 1,315 | 1,315 | 0.442 [0.428, 0.451] | 11.10 (6.09) | 23.09 (12.74) | 71.71 (33.96) | 7.550 | 1.332 | noisy_ratio |
| sse-c | 1,631 | 1,631 | 0.527 [0.518, 0.547] | 8.88 (3.88) | 19.75 (9.74) | 34.31 (12.75) | 7.010 | 0.004 | noisy_ratio |

#### warp get 1MiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 2,246 | 2,246 | 1 | 18.89 | 118.94 | 204.81 | 5.148 | 0.007 | - |
| sse-s3 | 1,286 | 1,286 | 0.549 [0.539, 0.566] | 34.90 (15.15) | 271.29 (167.18) | 418.80 (213.98) | 9.072 | 1.398 | noisy_ratio |
| sse-c | 1,402 | 1,402 | 0.588 [0.478, 0.732] | 30.96 (9.25) | 266.97 (119.31) | 505.91 (201.98) | 8.701 | 0.007 | noisy_ratio |

#### warp get 16MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 44.2 | 708.0 | 1 | 22.30 | 27.99 | 46.92 | 30.371 | 0.004 | - |
| sse-s3 | 16.2 | 258.7 | 0.378 [0.363, 0.429] | 62.06 (40.66) | 72.40 (47.77) | 72.58 (30.72) | 66.444 | 0.027 | noisy_ratio |
| sse-c | 16.3 | 261.3 | 0.368 [0.362, 0.411] | 60.42 (38.11) | 87.45 (60.60) | 109.78 (62.87) | 65.661 | 0.005 | noisy_ratio |

#### warp get 16MiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 252.8 | 4,044 | 1 | 62.16 | 91.62 | 123.35 | 56.282 | 0.005 | - |
| sse-s3 | 118.9 | 1,903 | 0.477 [0.470, 0.761] | 132.30 (66.79) | 183.95 (78.48) | 205.69 (77.64) | 117.854 | 0.163 | noisy_ratio |
| sse-c | 120.1 | 1,921 | 0.476 [0.469, 0.590] | 130.85 (67.83) | 205.01 (85.92) | 237.28 (89.29) | 117.466 | 0.004 | noisy_ratio |

#### warp get 16MiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 273.8 | 4,381 | 1 | 230.11 | 369.96 | 444.04 | 55.857 | 0.006 | - |
| sse-s3 | 131.4 | 2,103 | 0.472 [0.457, 0.474] | 482.15 (262.86) | 674.69 (326.95) | 802.53 (353.05) | 116.637 | 0.174 | - |
| sse-c | 130.6 | 2,089 | 0.479 [0.477, 0.492] | 486.27 (251.81) | 661.51 (299.92) | 751.47 (324.11) | 117.826 | 0.005 | - |

#### warp put 4KiB, concurrency 1

7 blocks, 1 repeated after contention.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 240.8 | 0.9 | 1 | 3.81 | 8.18 | 14.12 | 1.346 | 0.004 | - |
| sse-s3 | 190.2 | 0.7 | 0.810 [0.668, 0.943] | 4.94 (1.24) | 10.29 (1.31) | 19.85 (2.07) | 2.008 | 0.196 | noisy_ratio |
| sse-c | 222.4 | 0.9 | 0.947 [0.660, 1.181] | 4.00 (0.22) | 8.59 (0.29) | 26.85 (-0.49) | 1.449 | 0.004 | noisy_ratio |

#### warp put 4KiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 1,022 | 4.0 | 1 | 15.38 | 46.91 | 87.22 | 1.277 | 0.004 | - |
| sse-s3 | 966.4 | 3.8 | 0.959 [0.902, 0.987] | 15.57 (0.31) | 76.84 (29.92) | 127.87 (39.67) | 1.744 | 0.931 | noisy_ratio |
| sse-c | 829.5 | 3.2 | 0.977 [0.391, 1.020] | 16.08 (0.48) | 159.97 (47.56) | 232.88 (84.15) | 1.406 | 0.004 | noisy_ratio |

#### warp put 4KiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 889.1 | 3.5 | 1 | 61.19 | 135.72 | 146.65 | 1.459 | 0.004 | - |
| sse-s3 | 709.8 | 2.8 | 0.985 [0.576, 1.018] | 62.13 (0.94) | 227.22 (77.12) | 258.71 (112.06) | 1.721 | 0.945 | noisy_ratio |
| sse-c | 783.8 | 3.1 | 0.973 [0.882, 1.071] | 67.11 (3.90) | 174.48 (24.38) | 288.83 (40.53) | 1.548 | 0.004 | noisy_ratio |

#### warp put 1MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 57.4 | 57.4 | 1 | 15.86 | 44.45 | 81.25 | 8.862 | 0.005 | - |
| sse-s3 | 50.6 | 50.6 | 0.811 [0.601, 0.882] | 18.77 (3.25) | 39.42 (18.15) | 90.92 (14.92) | 10.819 | 0.087 | noisy_ratio |
| sse-c | 56.2 | 56.2 | 0.880 [0.642, 1.514] | 15.36 (1.85) | 26.30 (3.07) | 87.40 (25.46) | 9.675 | 0.005 | noisy_ratio |

#### warp put 1MiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 85.8 | 85.8 | 1 | 171.78 | 393.24 | 458.11 | 8.864 | 0.004 | - |
| sse-s3 | 324.5 | 324.5 | 1.030 [0.952, 8.902] | 45.49 (-0.08) | 138.65 (5.28) | 202.98 (-102.19) | 10.422 | 0.426 | noisy_ratio |
| sse-c | 336.8 | 336.8 | 1.088 [0.988, 8.040] | 43.10 (-127.10) | 185.31 (6.94) | 329.78 (0.62) | 10.189 | 0.005 | noisy_ratio |

#### warp put 1MiB, concurrency 64

7 blocks, 1 repeated after contention.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 262.9 | 262.9 | 1 | 173.17 | 619.18 | 647.29 | 8.132 | 0.004 | - |
| sse-s3 | 465.2 | 465.2 | 1.265 [0.954, 7.780] | 133.82 (-35.44) | 262.95 (-45.75) | 342.82 (35.19) | 10.201 | 0.459 | noisy_ratio |
| sse-c | 68.7 | 68.7 | 0.792 [0.221, 1.200] | 624.06 (8.15) | 1,626 (643.19) | 1,697 (687.52) | 9.752 | 0.004 | noisy_ratio |

#### warp put 16MiB, concurrency 1

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 9.8 | 156.0 | 1 | 96.03 | 138.82 | 206.45 | 95.692 | 0.004 | - |
| sse-s3 | 10.9 | 174.7 | 1.023 [0.444, 1.200] | 89.50 (-13.30) | 223.72 (-2.46) | 225.13 (-10.38) | 100.500 | 0.018 | noisy_ratio |
| sse-c | 11.2 | 180.0 | 1.227 [0.992, 1.316] | 80.08 (-17.50) | 112.72 (-30.80) | 119.21 (-21.39) | 102.892 | 0.004 | noisy_ratio |

#### warp put 16MiB, concurrency 16

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 38.7 | 618.7 | 1 | 331.32 | 1,170 | 1,577 | 114.295 | 0.006 | - |
| sse-s3 | 41.3 | 661.3 | 0.963 [0.722, 1.629] | 375.93 (8.04) | 943.79 (184.20) | 1,001 (211.57) | 125.136 | 0.050 | noisy_ratio |
| sse-c | 21.2 | 340.0 | 0.683 [0.480, 0.794] | 582.47 (57.58) | 2,125 (638.92) | 2,136 (1,012) | 125.385 | 0.006 | noisy_ratio |

#### warp put 16MiB, concurrency 64

7 blocks.

| variant | ops/s (median) | MiB/s | ratio to none [95% CI] | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |
|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 34.8 | 556.0 | 1 | 1,463 | 4,212 | 4,242 | 112.479 | 0.005 | - |
| sse-s3 | 39.5 | 632.0 | 2.007 [0.403, 3.224] | 1,460 (-884.21) | 4,164 (-983.96) | 4,430 (-981.81) | 124.210 | 0.058 | noisy_ratio |
| sse-c | 39.3 | 629.3 | 0.802 [0.687, 2.800] | 1,347 (-782.18) | 4,289 (77.45) | 4,419 (176.51) | 129.302 | 0.004 | noisy_ratio |

### Cipher and key server, separated

SSE-C does the same AES-GCM work on the data as SSE-S3 but needs no key server: the key comes with the request. So sse-c over none is the cipher (plus the key handling of SSE-C), and sse-s3 over sse-c is what the key server round trip adds on top.

| cell | comparison | pairs | throughput ratio [95% CI] | p50 delta ms | p99 delta ms | server CPU delta ms/op |
|---|---|---|---|---|---|---|
| get 4KiB c1 | sse-s3 over sse-c | 7 | 0.322 [0.312, 0.331] | 0.92 | 2.03 | 0.426 |
| get 4KiB c1 | sse-c over none | 7 | 0.751 [0.723, 0.799] | 0.11 | 0.14 | 0.126 |
| get 4KiB c16 | sse-s3 over sse-c | 7 | 0.169 [0.122, 0.175] | 3.00 | 8.05 | 0.321 |
| get 4KiB c16 | sse-c over none | 7 | 0.752 [0.599, 0.775] | 0.15 | 0.35 | 0.107 |
| get 4KiB c64 | sse-s3 over sse-c | 7 | 0.118 [0.115, 0.136] | 11.22 | 19.71 | 0.274 |
| get 4KiB c64 | sse-c over none | 7 | 0.752 [0.602, 0.770] | 0.37 | 0.86 | 0.101 |
| get 1MiB c1 | sse-s3 over sse-c | 7 | 0.799 [0.782, 0.840] | 1.17 | 5.32 | 0.421 |
| get 1MiB c1 | sse-c over none | 7 | 0.479 [0.466, 0.504] | 2.58 | 3.36 | 2.830 |
| get 1MiB c16 | sse-s3 over sse-c | 7 | 0.831 [0.808, 0.870] | 2.10 | 1.77 | 0.430 |
| get 1MiB c16 | sse-c over none | 7 | 0.527 [0.518, 0.547] | 3.88 | 9.74 | 3.326 |
| get 1MiB c64 | sse-s3 over sse-c | 7 | 0.916 [0.689, 1.314] | 3.58 | -0.95 | 0.378 |
| get 1MiB c64 | sse-c over none | 7 | 0.588 [0.478, 0.732] | 9.25 | 119.31 | 2.999 |
| get 16MiB c1 | sse-s3 over sse-c | 7 | 0.990 [0.946, 1.046] | 1.97 | -6.60 | -0.029 |
| get 16MiB c1 | sse-c over none | 7 | 0.368 [0.362, 0.411] | 38.11 | 60.60 | 35.322 |
| get 16MiB c16 | sse-s3 over sse-c | 7 | 1.003 [0.990, 1.134] | 0.51 | -4.53 | -0.412 |
| get 16MiB c16 | sse-c over none | 7 | 0.476 [0.469, 0.590] | 67.83 | 85.92 | 61.182 |
| get 16MiB c64 | sse-s3 over sse-c | 7 | 0.972 [0.957, 0.991] | 10.46 | 11.71 | 2.840 |
| get 16MiB c64 | sse-c over none | 7 | 0.479 [0.477, 0.492] | 251.81 | 299.92 | 60.692 |
| put 4KiB c1 | sse-s3 over sse-c | 7 | 0.839 [0.765, 1.167] | 0.98 | 1.25 | 0.436 |
| put 4KiB c1 | sse-c over none | 7 | 0.947 [0.660, 1.181] | 0.22 | 0.29 | 0.178 |
| put 4KiB c16 | sse-s3 over sse-c | 7 | 1.010 [0.939, 2.506] | -0.42 | -22.95 | 0.318 |
| put 4KiB c16 | sse-c over none | 7 | 0.977 [0.391, 1.020] | 0.48 | 47.56 | 0.153 |
| put 4KiB c64 | sse-s3 over sse-c | 7 | 0.943 [0.706, 1.066] | 2.35 | 52.75 | 0.224 |
| put 4KiB c64 | sse-c over none | 7 | 0.973 [0.882, 1.071] | 3.90 | 24.38 | 0.201 |
| put 1MiB c1 | sse-s3 over sse-c | 7 | 0.921 [0.536, 1.018] | 1.41 | 0.96 | 0.986 |
| put 1MiB c1 | sse-c over none | 7 | 0.880 [0.642, 1.514] | 1.85 | 3.07 | 0.658 |
| put 1MiB c16 | sse-s3 over sse-c | 7 | 0.964 [0.870, 0.998] | 1.52 | 10.33 | 0.444 |
| put 1MiB c16 | sse-c over none | 7 | 1.088 [0.988, 8.040] | -127.10 | 6.94 | 1.021 |
| put 1MiB c64 | sse-s3 over sse-c | 7 | 4.565 [1.204, 9.764] | -497.04 | -1,268 | 0.449 |
| put 1MiB c64 | sse-c over none | 7 | 0.792 [0.221, 1.200] | 8.15 | 643.19 | 0.931 |
| put 16MiB c1 | sse-s3 over sse-c | 7 | 0.897 [0.476, 0.987] | 1.64 | 111.00 | 0.559 |
| put 16MiB c1 | sse-c over none | 7 | 1.227 [0.992, 1.316] | -17.50 | -30.80 | 7.491 |
| put 16MiB c16 | sse-s3 over sse-c | 7 | 1.621 [0.926, 2.384] | -48.28 | -667.58 | 2.889 |
| put 16MiB c16 | sse-c over none | 7 | 0.683 [0.480, 0.794] | 57.58 | 638.92 | 6.220 |
| put 16MiB c64 | sse-s3 over sse-c | 7 | 0.924 [0.537, 1.607] | 772.62 | 1,256 | -3.382 |
| put 16MiB c64 | sse-c over none | 7 | 0.802 [0.687, 2.800] | -782.18 | 77.45 | 17.018 |

