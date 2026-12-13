# Paired results: suite item1 on host-b

Every ratio is variant over reference inside one block (same repetition, run back to back, shuffled order). Values are the median over blocks; the interval is a 95 percent bootstrap interval of that median, and the range is min to max. Latency deltas are variant minus reference, as medians of the per-pair differences.

- duration_s: 12
- warmup_s: 3
- reps: 7
- seed: 20261212
- server_ncpu: 16
- client_ncpu: 16
- kms_ncpu: 4
- load_at_start: 73.40 80.70 79.47
- load_at_end: 78.69 73.55 79.11
- max_retry: 2
- contention_cores: 5

## warp get 16MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 44.00 (38.58 to 47.92) | 1 | 20.96 | 27.23 | 757.59 | 26.915 | 0.003 | probe:none | - |
| sse-s3 | 7 | 15.83 (14.42 to 17.67) | 0.370 [0.358, 0.375] (0.339 to 0.414) | 55.36 (34.08) | 396.01 (363.40) | 780.29 (138.49) | 55.739 (2.086) | 0.027 | probe:none | - |
| sse-c | 7 | 17.33 (14.92 to 18.92) | 0.389 [0.371, 0.428] (0.369 to 0.438) | 54.91 (33.32) | 65.96 (37.62) | 481.77 (-242.28) | 56.415 (2.092) | 0.004 | probe:none | - |

## warp get 16MiB concurrency 16

Blocks: 7. Repeated after contention: 1. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 197.67 (174.42 to 212.08) | 1 | 78.95 | 122.17 | 152.26 | 69.795 | 0.004 | probe:none | - |
| sse-s3 | 7 | 140.67 (115.75 to 145.58) | 0.701 [0.685, 0.720] (0.664 to 0.724) | 111.99 (33.26) | 150.12 (26.79) | 167.17 (24.55) | 98.296 (1.405) | 0.141 | probe:none | - |
| sse-c | 7 | 135.67 (104.50 to 145.67) | 0.683 [0.659, 0.694] (0.599 to 0.695) | 115.79 (36.59) | 156.25 (34.24) | 266.28 (66.10) | 103.817 (1.498) | 0.004 | probe:none | - |

## warp get 16MiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 184.08 (174.67 to 193.00) | 1 | 333.24 | 704.64 | 868.41 | 81.725 | 0.004 | probe:none | - |
| sse-s3 | 7 | 131.42 (116.08 to 133.42) | 0.691 [0.672, 0.714] (0.660 to 0.737) | 480.20 (157.26) | 720.77 (54.46) | 844.36 (5.10) | 117.460 (1.443) | 0.134 | probe:none | - |
| sse-c | 7 | 124.25 (120.33 to 135.25) | 0.678 [0.668, 0.707] (0.653 to 0.735) | 502.92 (171.04) | 771.27 (75.78) | 978.36 (165.81) | 119.448 (1.476) | 0.004 | probe:none | - |

## warp get 1MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 478.92 (424.00 to 506.17) | 1 | 1.91 | 2.80 | 5.75 | 1.895 | 0.004 | probe:none | - |
| sse-s3 | 7 | 168.00 (160.67 to 187.50) | 0.386 [0.344, 0.387] (0.317 to 0.395) | 5.11 (3.10) | 7.65 (4.75) | 12.39 (6.25) | 4.609 (2.431) | 0.162 | probe:none | - |
| sse-c | 7 | 230.58 (198.25 to 246.42) | 0.495 [0.481, 0.519] (0.395 to 0.522) | 4.14 (2.24) | 5.75 (2.51) | 10.29 (4.26) | 4.099 (2.156) | 0.003 | probe:none | - |

## warp get 1MiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 2,981 (2,718 to 3,246) | 1 | 5.06 | 8.90 | 11.13 | 4.052 | 0.004 | probe:none | - |
| sse-s3 | 7 | 1,635 (1,502 to 1,741) | 0.542 [0.522, 0.580] (0.504 to 0.617) | 8.96 (3.84) | 18.62 (8.68) | 51.65 (38.96) | 5.897 (1.444) | 1.317 | probe:none | - |
| sse-c | 7 | 1,989 (1,640 to 2,108) | 0.640 [0.583, 0.732] (0.524 to 0.762) | 7.35 (2.21) | 14.99 (5.78) | 19.78 (8.56) | 5.989 (1.439) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp get 1MiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 2,961 (2,721 to 3,026) | 1 | 20.81 | 42.85 | 65.46 | 5.053 | 0.004 | probe:none | - |
| sse-s3 | 7 | 1,825 (1,664 to 1,918) | 0.633 [0.610, 0.648] (0.590 to 0.671) | 32.83 (12.00) | 78.52 (35.93) | 156.85 (100.77) | 7.540 (1.500) | 1.429 | probe:none | - |
| sse-c | 7 | 1,996 (1,900 to 2,075) | 0.676 [0.674, 0.695] (0.668 to 0.753) | 27.71 (7.16) | 87.40 (45.07) | 121.94 (65.42) | 7.493 (1.476) | 0.004 | probe:none | - |

## warp get 4KiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 3,171 (2,839 to 3,519) | 1 | 0.29 | 0.52 | 1.66 | 0.206 | 0.004 | probe:none | - |
| sse-s3 | 7 | 746.83 (695.33 to 814.67) | 0.250 [0.225, 0.252] (0.211 to 0.262) | 1.18 (0.89) | 2.69 (2.17) | 4.76 (2.94) | 0.571 (2.825) | 0.637 | probe:none | - |
| sse-c | 7 | 2,458 (1,692 to 2,519) | 0.769 [0.676, 0.794] (0.596 to 0.808) | 0.38 (0.09) | 0.65 (0.13) | 1.67 (0.14) | 0.311 (1.469) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp get 4KiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 40,100 (38,223 to 48,022) | 1 | 0.34 | 1.10 | 2.89 | 0.191 | 0.004 | probe:none | - |
| sse-s3 | 7 | 4,862 (3,530 to 5,009) | 0.106 [0.104, 0.119] (0.092 to 0.125) | 3.04 (2.74) | 6.65 (5.94) | 11.04 (7.78) | 0.530 (2.810) | 3.296 | probe:none | - |
| sse-c | 7 | 31,004 (28,456 to 33,745) | 0.734 [0.701, 0.765] (0.695 to 0.819) | 0.45 (0.12) | 1.19 (0.32) | 3.00 (0.90) | 0.285 (1.499) | 0.004 | probe:none | - |

## warp get 4KiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 66,391 (64,002 to 79,560) | 1 | 0.86 | 2.41 | 5.53 | 0.183 | 0.004 | probe:none | - |
| sse-s3 | 7 | 5,585 (5,026 to 5,617) | 0.077 [0.072, 0.085] (0.070 to 0.088) | 11.45 (10.61) | 21.10 (19.07) | 49.02 (43.48) | 0.525 (2.887) | 3.668 | probe:none | - |
| sse-c | 7 | 50,093 (48,194 to 59,114) | 0.753 [0.719, 0.770] (0.696 to 0.789) | 1.16 (0.30) | 3.21 (0.75) | 5.91 (0.37) | 0.265 (1.456) | 0.004 | probe:none | - |

## warp put 16MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 5.75 (2.50 to 8.83) | 1 | 122.07 | 744.33 | 744.33 | 86.020 | 0.004 | probe:none | - |
| sse-s3 | 7 | 6.58 (2.17 to 9.75) | 1.000 [0.886, 1.463] (0.867 to 1.696) | 102.70 (-13.49) | 838.67 (21.28) | 838.67 (-257.39) | 91.332 (1.057) | 0.013 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 7.83 (5.92 to 9.50) | 1.315 [1.227, 1.662] (0.887 to 2.933) | 99.54 (-21.93) | 692.12 (-394.88) | 697.63 (-52.21) | 91.232 (1.087) | 0.003 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 16MiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 13.33 (3.58 to 24.67) | 1 | 1,079 | 3,608 | 3,695 | 98.928 | 0.003 | probe:none | - |
| sse-s3 | 7 | 15.67 (8.92 to 23.00) | 1.595 [0.824, 1.738] (0.635 to 2.488) | 545.17 (-394.77) | 3,687 (-160.84) | 4,524 (828.94) | 109.209 (1.110) | 0.023 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 14.17 (3.42 to 18.92) | 0.953 [0.757, 1.062] (0.436 to 1.312) | 1,131 (-89.60) | 3,485 (-202.65) | 3,544 (-151.44) | 103.766 (0.983) | 0.003 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 16MiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 21.42 (12.25 to 32.33) | 1 | 3,307 | 6,697 | 6,844 | 110.226 | 0.004 | probe:none | - |
| sse-s3 | 7 | 21.00 (13.33 to 44.75) | 1.045 [0.724, 1.384] (0.675 to 1.837) | 3,208 (33.62) | 6,054 (-366.22) | 6,055 (-347.75) | 110.998 (1.070) | 0.027 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 17.33 (12.58 to 48.33) | 1.318 [0.580, 1.415] (0.545 to 1.495) | 3,387 (-463.17) | 6,321 (-1,052) | 6,757 (303.50) | 111.854 (1.078) | 0.003 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 1MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 30.08 (11.58 to 39.58) | 1 | 21.83 | 233.44 | 1,307 | 7.888 | 0.003 | probe:none | - |
| sse-s3 | 7 | 23.25 (10.25 to 32.50) | 0.821 [0.676, 0.892] (0.515 to 1.642) | 27.99 (3.77) | 483.73 (9.07) | 1,690 (417.53) | 9.359 (1.198) | 0.033 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 27.08 (14.25 to 32.08) | 1.008 [0.622, 1.760] (0.474 to 1.806) | 24.24 (1.56) | 376.85 (30.82) | 674.36 (137.50) | 9.808 (1.261) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 1MiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 181.83 (47.50 to 219.75) | 1 | 71.88 | 1,096 | 1,427 | 8.059 | 0.004 | probe:none | - |
| sse-s3 | 7 | 162.17 (76.00 to 221.17) | 1.156 [0.745, 1.796] (0.738 to 2.466) | 68.06 (-5.78) | 610.15 (-304.65) | 874.64 (-365.28) | 9.473 (1.158) | 0.159 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 169.92 (47.00 to 209.58) | 0.989 [0.906, 1.108] (0.757 to 1.632) | 67.49 (-1.32) | 609.85 (-19.00) | 1,868 (217.99) | 9.346 (1.124) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 1MiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 152.42 (32.25 to 166.25) | 1 | 336.28 | 1,652 | 1,776 | 7.700 | 0.004 | probe:none | - |
| sse-s3 | 7 | 146.42 (58.50 to 233.08) | 1.177 [0.874, 1.417] (0.527 to 4.248) | 266.39 (-27.34) | 1,710 (-152.41) | 1,896 (-175.12) | 9.050 (1.193) | 0.138 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 167.17 (46.75 to 239.58) | 1.325 [0.843, 1.995] (0.281 to 2.682) | 265.08 (-28.64) | 1,262 (-730.76) | 1,391 (-787.27) | 9.181 (1.162) | 0.003 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 4KiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 113.50 (47.83 to 142.83) | 1 | 6.67 | 23.71 | 512.25 | 1.162 | 0.003 | probe:none | - |
| sse-s3 | 7 | 74.75 (67.92 to 123.92) | 0.809 [0.733, 0.973] (0.598 to 1.552) | 8.82 (1.22) | 52.27 (11.49) | 528.77 (64.61) | 2.043 (1.445) | 0.094 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 91.50 (84.25 to 142.83) | 1.044 [0.768, 1.263] (0.713 to 1.761) | 7.15 (0.37) | 19.09 (-2.87) | 547.88 (7.94) | 1.401 (1.200) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 4KiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 594.50 (3.75 to 975.25) | 1 | 22.02 | 98.43 | 557.98 | 1.487 | 0.004 | probe:none | - |
| sse-s3 | 7 | 517.00 (167.00 to 795.00) | 0.728 [0.655, 1.114] (0.625 to 44.533) | 23.64 (-0.26) | 252.51 (102.85) | 1,213 (138.45) | 1.789 (1.203) | 0.430 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 557.75 (475.67 to 902.25) | 0.945 [0.875, 1.293] (0.800 to 138.044) | 24.78 (-1.87) | 105.99 (4.31) | 547.51 (-9.48) | 1.673 (1.030) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 4KiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 594.58 (519.83 to 981.67) | 1 | 85.82 | 654.28 | 1,248 | 1.408 | 0.004 | probe:none | - |
| sse-s3 | 7 | 605.75 (429.50 to 1,008) | 1.013 [0.740, 1.034] (0.600 to 1.073) | 88.18 (2.36) | 683.72 (415.45) | 967.91 (-95.95) | 1.792 (1.272) | 0.565 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 612.42 (352.50 to 901.58) | 1.030 [0.917, 1.115] (0.492 to 1.164) | 80.72 (5.58) | 419.28 (-151.34) | 754.20 (-552.95) | 1.682 (1.113) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## Fixed cost per object and cost per byte

Least squares fit of the paired difference (variant minus reference, median over pairs) against object size, over the sizes of the cell group. `fixed` is the intercept, the cost an object pays whatever its size (key server round trip and data key handling). `per GiB` is the slope, the cost that grows with the bytes (the cipher). Three points per fit, so read it as an estimate, not a measurement with an interval.

| workload | concurrency | variant | fixed latency ms per op (p50 delta) | slope latency ms per MiB | fixed server cpu ms per op | server cpu core-s per GiB |
|---|---|---|---|---|---|---|
| get | 1 | sse-s3 | 0.953 | 2.071 | 0.608 | 1.821 |
| get | 1 | sse-c | 0.120 | 2.075 | 0.264 | 1.810 |
| get | 16 | sse-s3 | 2.334 | 1.931 | 0.224 | 1.807 |
| get | 16 | sse-c | 0.019 | 2.286 | -0.129 | 2.219 |
| get | 64 | sse-s3 | 6.717 | 9.393 | 0.323 | 2.272 |
| get | 64 | sse-c | -1.621 | 10.783 | 0.049 | 2.464 |
| put | 1 | sse-s3 | 2.946 | -1.020 | 0.871 | 0.249 |
| put | 1 | sse-c | 1.662 | -1.469 | 0.900 | 0.397 |
| put | 16 | sse-s3 | 9.324 | -25.216 | 0.454 | 0.685 |
| put | 16 | sse-c | 1.145 | -5.659 | 0.611 | -0.144 |
| put | 64 | sse-s3 | -13.407 | 2.874 | 0.703 | 0.454 |
| put | 64 | sse-c | 3.188 | -29.158 | 0.429 | 0.547 |

