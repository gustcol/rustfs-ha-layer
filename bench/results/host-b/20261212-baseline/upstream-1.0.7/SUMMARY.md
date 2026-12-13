# Benchmark summary: upstream-1.0.7 on host-b

Transport `plain`, SSE `none`, key backend `none`, topology `single`. Profile `quick`: 15 s measured after 3 s warmup, 3 repetitions per case, order shuffled (seed 20261212). Host facts are in `manifest.json`.

Each number is the median over repetitions. The bracket is a 95% bootstrap interval of the median (with fewer than 5 repetitions it is simply min to max). CoV is the coefficient of variation of throughput across repetitions. A case with any error in any repetition is marked INVALID and the failing repetitions are left out of the numbers.

Host load average (1 min) was 94 when the first cell started and 73 when the last one ended; range over all cells 37 to 123. 5 of 87 cell runs saw a load above 96 (flag `heavy_host_load`). The host is shared with production work, so treat every figure as measured under background load.

| workload | size | conc | ops/s | MiB/s [95% CI] | CoV | p50 ms | p90 ms | p99 ms | p99.9 ms | srv cores | core-s/GiB | srv RSS MiB | cli CPU max | errors | flags |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| get | 4KiB | 1 | 3,168 | 12.4 [9.3, 13.4] | 18.0% | 0.29 | 0.39 | 0.51 | 1.76 | 0.68 | 56.34 | 221 | 3% | 0 | noisy_cov_over_5pct |
| get | 1MiB | 1 | 535 | 534.9 [501.3, 561.4] | 5.7% | 1.83 | 2.05 | 2.63 | 4.89 | 0.97 | 1.85 | 213 | 2% | 0 | heavy_host_load, noisy_cov_over_5pct |
| get | 16MiB | 1 | 46 | 731.7 [684.8, 744.5] | 4.4% | 20.86 | 25.36 | 29.24 | 31.92 | 1.20 | 1.68 | 264 | 2% | 0 | - |
| get | 4KiB | 16 | 43,556 | 170.1 [166.0, 182.2] | 4.9% | 0.32 | 0.49 | 1.00 | 2.90 | 8.24 | 49.26 | 210 | 37% | 0 | contended |
| get | 1MiB | 16 | 3,140 | 3,139.5 [3,071.1, 3,192.3] | 1.9% | 4.93 | 6.46 | 8.49 | 10.43 | 12.63 | 4.11 | 264 | 13% | 0 | contended |
| get | 16MiB | 16 | 186 | 2,983.5 [2,556.8, 3,194.7] | 11.2% | 84.18 | 108.04 | 133.56 | 175.96 | 13.50 | 4.45 | 506 | 10% | 0 | contended, noisy_cov_over_5pct |
| get | 4KiB | 64 | 80,857 | 315.8 [299.5, 321.1] | 3.6% | 0.74 | 1.06 | 1.89 | 4.32 | 14.58 | 47.27 | 185 | 64% | 0 | contended |
| get | 1MiB | 64 | 2,969 | 2,968.6 [2,928.3, 3,063.9] | 2.3% | 20.92 | 30.61 | 40.10 | 51.36 | 15.37 | 5.27 | 274 | 12% | 0 | contended |
| get | 16MiB | 64 | 179 | 2,859.7 [2,848.0, 2,899.2] | 0.9% | 343.83 | 506.03 | 661.81 | 812.34 | 15.72 | 5.60 | 1,298 | 10% | 0 | contended |
| http1 | 4KiB | 1 | 5,068 | 19.8 [19.0, 20.0] | 2.7% | 0.19 | 0.21 | 0.25 | 0.62 | 0.93 | 47.84 | 191 | 1% | 0 | contended |
| http1 | 1MiB | 1 | 579 | 579.1 [569.4, 648.2] | 7.2% | 1.61 | 1.99 | 3.04 | 5.20 | 1.00 | 1.76 | 249 | 1% | 0 | noisy_cov_over_5pct |
| http1 | 4KiB | 16 | 65,468 | 255.7 [242.0, 265.6] | 4.7% | 0.21 | 0.32 | 0.58 | 1.65 | 12.78 | 50.90 | 213 | 9% | 0 | - |
| http1 | 1MiB | 16 | 3,561 | 3,560.6 [3,496.9, 3,627.2] | 1.8% | 4.31 | 5.93 | 7.97 | 9.80 | 12.63 | 3.56 | 256 | 9% | 0 | - |
| http1 | 4KiB | 64 | 81,544 | 318.5 [277.3, 323.4] | 8.3% | 0.77 | 1.11 | 1.48 | 3.20 | 15.04 | 49.17 | 305 | 11% | 0 | contended, noisy_cov_over_5pct |
| http1 | 1MiB | 64 | 3,346 | 3,346.3 [3,158.1, 3,378.7] | 3.6% | 18.72 | 26.93 | 36.09 | 53.22 | 14.95 | 4.76 | 294 | 9% | 0 | contended |
| list | 1KiB | 16 | 687 | 0.0 [0.0, 0.0] | 0.0% | 22.99 | 25.80 | 28.83 | 32.01 | 10.59 | - | 227 | 34% | 0 | - |
| mixed | 1MiB | 16 | 892 | 892.3 [535.5, 1,223.5] | 38.9% | 2.99 | 49.51 | 139.99 | 1,346.56 | 3.50 | 3.86 | 323 | 6% | 0 | noisy_cov_over_5pct |
| mixed | 1MiB | 64 | 626 | 626.1 [322.7, 929.5] | 68.5% | 3.33 | 359.55 | 1,854.16 | 2,278.60 | 2.56 | 4.19 | 252 | 5% | 33 | INVALID_reps_with_errors, errors, heavy_host_load, noisy_cov_over_5pct, server_log_errors |
| mpart | 1GiB | 1 | 3 | 204.8 [192.0, 238.9] | 11.4% | 836.40 | 1,607.98 | 1,690.85 | 1,690.85 | 1.01 | 5.25 | 213 | 2% | 0 | noisy_cov_over_5pct |
| put | 4KiB | 1 | 159 | 0.6 [0.3, 0.7] | 37.8% | 4.90 | 7.74 | 72.84 | 287.86 | 0.15 | 260.57 | 232 | 0% | 0 | noisy_cov_over_5pct |
| put | 1MiB | 1 | 39 | 39.1 [32.2, 43.0] | 14.4% | 16.30 | 26.37 | 219.00 | 777.34 | 0.29 | 7.68 | 230 | 1% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 1 | 7 | 115.2 [92.8, 124.8] | 14.8% | 108.75 | 217.41 | 693.31 | 732.24 | 0.61 | 5.30 | 278 | 1% | 0 | noisy_cov_over_5pct |
| put | 4KiB | 16 | 907 | 3.5 [2.5, 4.5] | 28.8% | 10.00 | 17.25 | 168.06 | 1,007.45 | 1.02 | 310.01 | 201 | 2% | 0 | contended, noisy_cov_over_5pct |
| put | 1MiB | 16 | 159 | 158.8 [106.4, 273.7] | 47.6% | 55.34 | 196.28 | 844.99 | 1,228.95 | 1.21 | 7.81 | 277 | 3% | 0 | heavy_host_load, noisy_cov_over_5pct |
| put | 16MiB | 16 | 6 | 101.3 [97.1, 235.7] | 54.5% | 2,126.11 | 3,977.27 | 7,448.03 | 7,448.03 | 0.59 | 6.14 | 611 | 2% | 0 | contended, noisy_cov_over_5pct |
| put | 4KiB | 64 | 987 | 3.9 [2.0, 4.3] | 35.0% | 54.17 | 73.01 | 773.41 | 988.74 | 1.19 | 338.38 | 148 | 2% | 0 | heavy_host_load, noisy_cov_over_5pct |
| put | 1MiB | 64 | 152 | 152.5 [55.1, 239.1] | 61.8% | 244.20 | 995.57 | 2,422.36 | 2,517.83 | 1.13 | 7.97 | 340 | 3% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 64 | 16 | 254.9 [135.5, 372.3] | 46.6% | 4,141.95 | 5,241.05 | 5,274.33 | 5,292.07 | 1.83 | 7.01 | 1,418 | 3% | 0 | noisy_cov_over_5pct |
| range | 1GiB | 16 | 4,235 | 264.7 [257.1, 269.9] | 2.4% | 3.57 | 5.00 | 6.87 | 8.88 | 11.82 | 45.69 | 223 | 5% | 0 | - |

## Does the client limit the result?

Throughput gain (ops/s) from the second highest to the highest concurrency level. A large gain means the server was not yet saturated at the lower level. A gain near zero or negative with low client CPU means a server-limited plateau.

| workload | size | from conc | to conc | ops/s gain |
|---|---|---|---|---|
| get | 16MiB | 16 | 64 | -4.1% |
| get | 1MiB | 16 | 64 | -5.4% |
| get | 4KiB | 16 | 64 | 85.6% |
| http1 | 1MiB | 16 | 64 | -6.0% |
| http1 | 4KiB | 16 | 64 | 24.6% |
| mixed | 1MiB | 16 | 64 | -29.8% |
| put | 16MiB | 16 | 64 | 151.6% |
| put | 1MiB | 16 | 64 | -4.0% |
| put | 4KiB | 16 | 64 | 8.8% |

## Flags

- get 4KiB c=1: noisy_cov_over_5pct
- get 1MiB c=1: heavy_host_load, noisy_cov_over_5pct
- get 4KiB c=16: contended
- get 1MiB c=16: contended
- get 16MiB c=16: contended, noisy_cov_over_5pct
- get 4KiB c=64: contended
- get 1MiB c=64: contended
- get 16MiB c=64: contended
- http1 4KiB c=1: contended
- http1 1MiB c=1: noisy_cov_over_5pct
- http1 4KiB c=64: contended, noisy_cov_over_5pct
- http1 1MiB c=64: contended
- mixed 1MiB c=16: noisy_cov_over_5pct
- mixed 1MiB c=64: INVALID_reps_with_errors, errors, heavy_host_load, noisy_cov_over_5pct, server_log_errors
- mpart 1GiB c=1: noisy_cov_over_5pct
- put 4KiB c=1: noisy_cov_over_5pct
- put 1MiB c=1: noisy_cov_over_5pct
- put 16MiB c=1: noisy_cov_over_5pct
- put 4KiB c=16: contended, noisy_cov_over_5pct
- put 1MiB c=16: heavy_host_load, noisy_cov_over_5pct
- put 16MiB c=16: contended, noisy_cov_over_5pct
- put 4KiB c=64: heavy_host_load, noisy_cov_over_5pct
- put 1MiB c=64: noisy_cov_over_5pct
- put 16MiB c=64: noisy_cov_over_5pct
