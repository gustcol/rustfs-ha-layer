# Paired results: suite item1 on host-a

Every ratio is variant over reference inside one block (same repetition, run back to back, shuffled order). Values are the median over blocks; the interval is a 95 percent bootstrap interval of that median, and the range is min to max. Latency deltas are variant minus reference, as medians of the per-pair differences.

- duration_s: 12
- warmup_s: 3
- reps: 7
- seed: 20261212
- server_ncpu: 16
- client_ncpu: 16
- kms_ncpu: 4
- load_at_start: 56.64 53.78 44.86
- load_at_end: 83.04 106.02 123.16
- max_retry: 2
- contention_cores: 5

## warp get 16MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 44.25 (17.92 to 47.25) | 1 | 22.30 | 27.99 | 46.92 | 30.371 | 0.004 | probe:none | - |
| sse-s3 | 7 | 16.17 (8.17 to 17.08) | 0.378 [0.363, 0.429] (0.342 to 0.456) | 62.06 (40.66) | 72.40 (47.77) | 72.58 (30.72) | 66.444 (2.123) | 0.027 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 16.33 (7.75 to 17.08) | 0.368 [0.362, 0.411] (0.264 to 0.623) | 60.42 (38.11) | 87.45 (60.60) | 109.78 (62.87) | 65.661 (2.154) | 0.005 | probe:none | noisy_ratio_cov_over_10pct |

## warp get 16MiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 252.75 (95.08 to 272.92) | 1 | 62.16 | 91.62 | 123.35 | 56.282 | 0.005 | probe:none | - |
| sse-s3 | 7 | 118.92 (84.08 to 127.17) | 0.477 [0.470, 0.761] (0.466 to 0.884) | 132.30 (66.79) | 183.95 (78.48) | 205.69 (77.64) | 117.854 (2.096) | 0.163 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 120.08 (56.08 to 128.08) | 0.476 [0.469, 0.590] (0.469 to 0.671) | 130.85 (67.83) | 205.01 (85.92) | 237.28 (89.29) | 117.466 (2.089) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp get 16MiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 273.83 (249.17 to 287.50) | 1 | 230.11 | 369.96 | 444.04 | 55.857 | 0.006 | probe:none | - |
| sse-s3 | 7 | 131.42 (117.50 to 132.08) | 0.472 [0.457, 0.474] (0.455 to 0.481) | 482.15 (262.86) | 674.69 (326.95) | 802.53 (353.05) | 116.637 (2.118) | 0.174 | probe:none | - |
| sse-c | 7 | 130.58 (123.00 to 137.25) | 0.479 [0.477, 0.492] (0.464 to 0.506) | 486.27 (251.81) | 661.51 (299.92) | 751.47 (324.11) | 117.826 (2.073) | 0.005 | probe:none | - |

## warp get 1MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 412.50 (153.33 to 450.67) | 1 | 2.36 | 3.85 | 7.75 | 2.476 | 0.004 | probe:none | - |
| sse-s3 | 7 | 151.42 (103.83 to 173.08) | 0.387 [0.364, 0.402] (0.344 to 0.677) | 6.28 (3.70) | 11.77 (8.68) | 30.48 (15.85) | 5.737 (2.347) | 0.174 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 199.50 (86.75 to 209.42) | 0.479 [0.466, 0.504] (0.457 to 0.566) | 4.90 (2.58) | 6.81 (3.36) | 11.12 (4.03) | 5.167 (2.138) | 0.004 | probe:none | - |

## warp get 1MiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 3,007 (1,409 to 3,368) | 1 | 4.99 | 9.79 | 24.29 | 3.629 | 0.004 | probe:none | - |
| sse-s3 | 7 | 1,315 (798.58 to 1,518) | 0.442 [0.428, 0.451] (0.402 to 0.567) | 11.10 (6.09) | 23.09 (12.74) | 71.71 (33.96) | 7.550 (2.052) | 1.332 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 1,631 (699.17 to 1,775) | 0.527 [0.518, 0.547] (0.496 to 0.746) | 8.88 (3.88) | 19.75 (9.74) | 34.31 (12.75) | 7.010 (1.931) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp get 1MiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 2,246 (1,527 to 3,857) | 1 | 18.89 | 118.94 | 204.81 | 5.148 | 0.007 | probe:none | - |
| sse-s3 | 7 | 1,286 (829.83 to 2,118) | 0.549 [0.539, 0.566] (0.376 to 0.632) | 34.90 (15.15) | 271.29 (167.18) | 418.80 (213.98) | 9.072 (1.777) | 1.398 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 1,402 (941.67 to 2,258) | 0.588 [0.478, 0.732] (0.419 to 0.789) | 30.96 (9.25) | 266.97 (119.31) | 505.91 (201.98) | 8.701 (1.711) | 0.007 | probe:none | noisy_ratio_cov_over_10pct |

## warp get 4KiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 2,972 (2,809 to 3,179) | 1 | 0.31 | 0.66 | 1.99 | 0.247 | 0.004 | probe:none | - |
| sse-s3 | 7 | 693.08 (676.58 to 808.75) | 0.240 [0.233, 0.250] (0.224 to 0.271) | 1.35 (1.03) | 2.91 (2.22) | 4.68 (2.38) | 0.742 (3.207) | 0.656 | probe:none | - |
| sse-c | 7 | 2,254 (2,056 to 2,514) | 0.751 [0.723, 0.799] (0.692 to 0.842) | 0.41 (0.11) | 0.83 (0.14) | 2.53 (0.46) | 0.358 (1.483) | 0.004 | probe:none | - |

## warp get 4KiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 31,374 (15,036 to 34,711) | 1 | 0.45 | 1.22 | 3.75 | 0.235 | 0.006 | probe:none | - |
| sse-s3 | 7 | 4,082 (1,498 to 4,528) | 0.119 [0.100, 0.130] (0.073 to 0.136) | 3.56 (3.15) | 9.38 (8.32) | 16.76 (13.01) | 0.674 (2.898) | 3.237 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 24,300 (11,998 to 26,393) | 0.752 [0.599, 0.775] (0.466 to 0.970) | 0.60 (0.15) | 1.55 (0.35) | 4.38 (1.08) | 0.344 (1.474) | 0.006 | probe:none | noisy_ratio_cov_over_10pct |

## warp get 4KiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 56,205 (27,842 to 60,939) | 1 | 1.01 | 3.58 | 7.64 | 0.229 | 0.006 | probe:none | - |
| sse-s3 | 7 | 5,029 (2,034 to 5,178) | 0.088 [0.083, 0.091] (0.073 to 0.093) | 12.76 (11.71) | 24.12 (20.31) | 42.99 (36.32) | 0.591 (2.760) | 3.687 | probe:none | - |
| sse-c | 7 | 42,373 (14,946 to 44,226) | 0.752 [0.602, 0.770] (0.537 to 0.807) | 1.38 (0.37) | 4.37 (0.86) | 9.23 (2.91) | 0.325 (1.447) | 0.005 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 16MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 9.75 (6.75 to 11.00) | 1 | 96.03 | 138.82 | 206.45 | 95.692 | 0.004 | probe:none | - |
| sse-s3 | 7 | 10.92 (3.00 to 13.08) | 1.023 [0.444, 1.200] (0.410 to 1.228) | 89.50 (-13.30) | 223.72 (-2.46) | 225.13 (-10.38) | 100.500 (1.065) | 0.018 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 11.25 (4.33 to 12.83) | 1.227 [0.992, 1.316] (0.642 to 1.518) | 80.08 (-17.50) | 112.72 (-30.80) | 119.21 (-21.39) | 102.892 (1.079) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 16MiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 38.67 (21.75 to 70.67) | 1 | 331.32 | 1,170 | 1,577 | 114.295 | 0.006 | probe:none | - |
| sse-s3 | 7 | 41.33 (15.08 to 68.08) | 0.963 [0.722, 1.629] (0.341 to 3.065) | 375.93 (8.04) | 943.79 (184.20) | 1,001 (211.57) | 125.136 (1.084) | 0.050 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 21.25 (17.17 to 42.00) | 0.683 [0.480, 0.794] (0.372 to 0.828) | 582.47 (57.58) | 2,125 (638.92) | 2,136 (1,012) | 125.385 (1.058) | 0.006 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 16MiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 34.75 (12.25 to 108.33) | 1 | 1,463 | 4,212 | 4,242 | 112.479 | 0.005 | probe:none | - |
| sse-s3 | 7 | 39.50 (17.67 to 114.92) | 2.007 [0.403, 3.224] (0.163 to 3.508) | 1,460 (-884.21) | 4,164 (-983.96) | 4,430 (-981.81) | 124.210 (1.174) | 0.058 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 39.33 (23.92 to 89.67) | 0.802 [0.687, 2.800] (0.221 to 4.521) | 1,347 (-782.18) | 4,289 (77.45) | 4,419 (176.51) | 129.302 (1.152) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 1MiB concurrency 1

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 57.42 (11.42 to 71.75) | 1 | 15.86 | 44.45 | 81.25 | 8.862 | 0.005 | probe:none | - |
| sse-s3 | 7 | 50.58 (8.75 to 64.92) | 0.811 [0.601, 0.882] (0.157 to 5.686) | 18.77 (3.25) | 39.42 (18.15) | 90.92 (14.92) | 10.819 (1.221) | 0.087 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 56.25 (15.08 to 70.50) | 0.880 [0.642, 1.514] (0.256 to 6.175) | 15.36 (1.85) | 26.30 (3.07) | 87.40 (25.46) | 9.675 (1.080) | 0.005 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 1MiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 85.83 (40.00 to 488.25) | 1 | 171.78 | 393.24 | 458.11 | 8.864 | 0.004 | probe:none | - |
| sse-s3 | 7 | 324.50 (45.67 to 482.17) | 1.030 [0.952, 8.902] (0.904 to 9.558) | 45.49 (-0.08) | 138.65 (5.28) | 202.98 (-102.19) | 10.422 (1.176) | 0.426 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 336.75 (41.83 to 499.83) | 1.088 [0.988, 8.040] (0.980 to 9.228) | 43.10 (-127.10) | 185.31 (6.94) | 329.78 (0.62) | 10.189 (1.115) | 0.005 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 1MiB concurrency 64

Blocks: 7. Repeated after contention: 1. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 262.92 (36.17 to 501.83) | 1 | 173.17 | 619.18 | 647.29 | 8.132 | 0.004 | probe:none | - |
| sse-s3 | 7 | 465.17 (184.50 to 493.08) | 1.265 [0.954, 7.780] (0.927 to 12.862) | 133.82 (-35.44) | 262.95 (-45.75) | 342.82 (35.19) | 10.201 (1.221) | 0.459 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 68.67 (40.42 to 394.33) | 0.792 [0.221, 1.200] (0.130 to 1.561) | 624.06 (8.15) | 1,626 (643.19) | 1,697 (687.52) | 9.752 (1.106) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 4KiB concurrency 1

Blocks: 7. Repeated after contention: 1. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 240.75 (119.33 to 253.83) | 1 | 3.81 | 8.18 | 14.12 | 1.346 | 0.004 | probe:none | - |
| sse-s3 | 7 | 190.17 (18.58 to 196.42) | 0.810 [0.668, 0.943] (0.077 to 1.010) | 4.94 (1.24) | 10.29 (1.31) | 19.85 (2.07) | 2.008 (1.568) | 0.196 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 222.42 (9.25 to 239.83) | 0.947 [0.660, 1.181] (0.038 to 1.321) | 4.00 (0.22) | 8.59 (0.29) | 26.85 (-0.49) | 1.449 (1.146) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 4KiB concurrency 16

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 1,022 (330.00 to 1,048) | 1 | 15.38 | 46.91 | 87.22 | 1.277 | 0.004 | probe:none | - |
| sse-s3 | 7 | 966.42 (778.75 to 1,015) | 0.959 [0.902, 0.987] (0.743 to 3.021) | 15.57 (0.31) | 76.84 (29.92) | 127.87 (39.67) | 1.744 (1.381) | 0.931 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 829.50 (319.42 to 1,043) | 0.977 [0.391, 1.020] (0.309 to 1.521) | 16.08 (0.48) | 159.97 (47.56) | 232.88 (84.15) | 1.406 (1.099) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## warp put 4KiB concurrency 64

Blocks: 7. Repeated after contention: 0. Kept after retries: 0. Reference: none.

| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| none (ref) | 7 | 889.08 (77.42 to 1,099) | 1 | 61.19 | 135.72 | 146.65 | 1.459 | 0.004 | probe:none | - |
| sse-s3 | 7 | 709.75 (65.17 to 1,119) | 0.985 [0.576, 1.018] (0.341 to 13.867) | 62.13 (0.94) | 227.22 (77.12) | 258.71 (112.06) | 1.721 (1.320) | 0.945 | probe:none | noisy_ratio_cov_over_10pct |
| sse-c | 7 | 783.75 (82.92 to 1,116) | 0.973 [0.882, 1.071] (0.817 to 1.404) | 67.11 (3.90) | 174.48 (24.38) | 288.83 (40.53) | 1.548 (1.133) | 0.004 | probe:none | noisy_ratio_cov_over_10pct |

## Fixed cost per object and cost per byte

Least squares fit of the paired difference (variant minus reference, median over pairs) against object size, over the sizes of the cell group. `fixed` is the intercept, the cost an object pays whatever its size (key server round trip and data key handling). `per GiB` is the slope, the cost that grows with the bytes (the cipher). Three points per fit, so read it as an estimate, not a measurement with an interval.

| workload | concurrency | variant | fixed latency ms per op (p50 delta) | slope latency ms per MiB | fixed server cpu ms per op | server cpu core-s per GiB |
|---|---|---|---|---|---|---|
| get | 1 | sse-s3 | 1.120 | 2.472 | 0.682 | 2.403 |
| get | 1 | sse-c | 0.156 | 2.373 | 0.372 | 2.238 |
| get | 16 | sse-s3 | 2.625 | 4.008 | 0.326 | 3.737 |
| get | 16 | sse-c | -0.105 | 4.245 | -0.199 | 3.927 |
| get | 64 | sse-s3 | 5.574 | 16.055 | -0.005 | 3.992 |
| get | 64 | sse-c | -3.069 | 15.916 | -0.350 | 3.905 |
| put | 1 | sse-s3 | 2.696 | -0.994 | 1.208 | 0.297 |
| put | 1 | sse-c | 1.581 | -1.187 | 0.189 | 0.467 |
| put | 16 | sse-s3 | -0.126 | 0.508 | 0.750 | 0.536 |
| put | 16 | sse-c | -64.846 | 7.380 | 0.396 | 0.374 |
| put | 64 | sse-s3 | 10.485 | -55.880 | 0.490 | 1.216 |
| put | 64 | sse-c | 30.589 | -50.688 | 0.039 | 1.086 |

