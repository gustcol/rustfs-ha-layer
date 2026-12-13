# Benchmark summary: snapshot-a106e0d on host-b

Transport `plain`, SSE `none`, key backend `none`, topology `single`. Profile `quick`: 15 s measured after 3 s warmup, 3 repetitions per case, order shuffled (seed 20261212). Host facts are in `manifest.json`.

Each number is the median over repetitions. The bracket is a 95% bootstrap interval of the median (with fewer than 5 repetitions it is simply min to max). CoV is the coefficient of variation of throughput across repetitions. A case with any error in any repetition is marked INVALID and the failing repetitions are left out of the numbers.

Host load average (1 min) was 51 when the first cell started and 83 when the last one ended; range over all cells 19 to 175. 3 of 87 cell runs saw a load above 96 (flag `heavy_host_load`). The host is shared with production work, so treat every figure as measured under background load.

| workload | size | conc | ops/s | MiB/s [95% CI] | CoV | p50 ms | p90 ms | p99 ms | p99.9 ms | srv cores | core-s/GiB | srv RSS MiB | cli CPU max | errors | flags |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| get | 4KiB | 1 | 1,705 | 6.7 [6.4, 7.7] | 9.7% | 0.54 | 0.60 | 1.15 | 10.79 | 0.93 | 138.76 | 900 | 2% | 0 | noisy_cov_over_5pct |
| get | 1MiB | 1 | 634 | 633.7 [577.9, 641.1] | 5.6% | 1.52 | 1.71 | 2.03 | 6.20 | 0.98 | 1.59 | 807 | 2% | 0 | noisy_cov_over_5pct |
| get | 16MiB | 1 | 114 | 1,826.1 [1,750.4, 1,852.8] | 2.9% | 8.47 | 9.33 | 13.19 | 85.83 | 1.64 | 0.91 | 811 | 5% | 0 | - |
| get | 4KiB | 16 | 5,579 | 21.8 [21.8, 22.6] | 2.1% | 2.76 | 3.46 | 5.42 | 11.75 | 9.23 | 433.78 | 804 | 6% | 0 | heavy_host_load |
| get | 1MiB | 16 | 2,281 | 2,281.4 [2,134.5, 2,336.7] | 4.6% | 6.77 | 8.81 | 12.11 | 20.03 | 11.26 | 5.06 | 911 | 9% | 0 | - |
| get | 16MiB | 16 | 204 | 3,267.2 [2,989.9, 3,322.7] | 5.6% | 77.43 | 88.65 | 111.78 | 127.41 | 12.94 | 4.04 | 1,005 | 11% | 0 | noisy_cov_over_5pct |
| get | 4KiB | 64 | 5,656 | 22.1 [20.8, 22.2] | 3.6% | 11.23 | 12.60 | 15.21 | 30.00 | 9.15 | 423.47 | 807 | 5% | 0 | - |
| get | 1MiB | 64 | 1,980 | 1,979.9 [1,942.9, 2,002.8] | 1.5% | 31.87 | 36.00 | 41.32 | 48.80 | 11.80 | 6.15 | 1,056 | 9% | 0 | - |
| get | 16MiB | 64 | 165 | 2,636.8 [2,323.2, 2,682.7] | 7.7% | 387.61 | 461.71 | 530.27 | 590.93 | 13.80 | 5.27 | 1,164 | 9% | 0 | noisy_cov_over_5pct |
| http1 | 4KiB | 1 | 2,246 | 8.8 [8.2, 8.8] | 4.1% | 0.42 | 0.48 | 0.64 | 5.28 | 1.06 | 127.24 | 827 | 0% | 0 | - |
| http1 | 1MiB | 1 | 741 | 741.3 [566.2, 745.3] | 14.9% | 1.32 | 1.44 | 2.00 | 5.16 | 1.04 | 1.43 | 798 | 1% | 0 | noisy_cov_over_5pct |
| http1 | 4KiB | 16 | 5,701 | 22.3 [22.2, 22.4] | 0.6% | 2.76 | 3.35 | 4.17 | 7.37 | 10.45 | 480.26 | 818 | 1% | 0 | - |
| http1 | 1MiB | 16 | 2,451 | 2,451.5 [2,445.3, 2,485.3] | 0.9% | 6.33 | 8.25 | 10.65 | 18.34 | 10.91 | 4.57 | 915 | 6% | 0 | - |
| http1 | 4KiB | 64 | 5,541 | 21.6 [21.5, 22.2] | 1.7% | 11.55 | 12.63 | 13.96 | 38.35 | 10.73 | 507.44 | 965 | 1% | 0 | - |
| http1 | 1MiB | 64 | 2,131 | 2,131.4 [2,124.1, 2,193.0] | 1.8% | 29.53 | 32.85 | 38.51 | 51.58 | 11.86 | 5.70 | 1,049 | 5% | 0 | - |
| list | 1KiB | 16 | 49 | 0.0 [0.0, 0.0] | 0.0% | 325.10 | 347.95 | 369.43 | 392.96 | 12.96 | - | 780 | 2% | 0 | heavy_host_load |
| mixed | 1MiB | 16 | 2,099 | 2,098.5 [2,005.7, 2,163.3] | 3.8% | 6.88 | 11.07 | 15.74 | 25.17 | 11.41 | 5.65 | 1,005 | 11% | 0 | - |
| mixed | 1MiB | 64 | 1,878 | 1,877.7 [1,848.2, 1,898.6] | 1.4% | 30.78 | 44.44 | 71.33 | 116.03 | 11.20 | 6.11 | 1,047 | 10% | 0 | - |
| mpart | 1GiB | 1 | 19 | 1,228.8 [1,190.4, 1,237.3] | 2.1% | 192.52 | 237.23 | 353.58 | 367.83 | 4.95 | 4.13 | 821 | 9% | 0 | - |
| put | 4KiB | 1 | 1,146 | 4.5 [4.1, 4.6] | 5.6% | 0.84 | 0.90 | 1.16 | 4.05 | 1.09 | 250.02 | 806 | 2% | 0 | noisy_cov_over_5pct |
| put | 1MiB | 1 | 210 | 209.9 [203.5, 217.1] | 3.3% | 4.54 | 4.84 | 8.08 | 31.76 | 1.05 | 5.11 | 807 | 3% | 0 | - |
| put | 16MiB | 1 | 21 | 329.6 [327.5, 331.7] | 0.6% | 47.25 | 48.12 | 76.98 | 143.70 | 1.28 | 3.98 | 784 | 3% | 0 | - |
| put | 4KiB | 16 | 4,215 | 16.5 [16.1, 16.5] | 1.3% | 3.72 | 4.37 | 6.64 | 19.99 | 7.45 | 473.91 | 805 | 7% | 0 | - |
| put | 1MiB | 16 | 1,549 | 1,548.9 [1,547.4, 1,586.0] | 1.4% | 9.17 | 13.73 | 27.10 | 39.47 | 10.65 | 6.92 | 927 | 17% | 0 | heavy_host_load |
| put | 16MiB | 16 | 134 | 2,146.1 [2,124.8, 2,282.7] | 3.9% | 111.04 | 157.41 | 218.16 | 255.13 | 11.39 | 5.42 | 945 | 17% | 0 | - |
| put | 4KiB | 64 | 4,265 | 16.7 [16.2, 17.2] | 3.1% | 14.94 | 15.99 | 19.45 | 45.18 | 7.94 | 498.45 | 383 | 6% | 0 | - |
| put | 1MiB | 64 | 1,594 | 1,594.4 [1,467.7, 1,631.5] | 5.5% | 36.53 | 50.27 | 99.45 | 136.80 | 10.91 | 7.03 | 1,047 | 17% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 64 | 121 | 1,934.9 [1,827.2, 1,993.6] | 4.4% | 499.46 | 688.13 | 816.79 | 932.63 | 13.14 | 6.84 | 1,252 | 13% | 0 | - |
| range | 1GiB | 16 | 2,404 | 150.3 [148.2, 157.8] | 3.3% | 6.47 | 8.15 | 10.32 | 24.89 | 12.24 | 83.41 | 939 | 3% | 0 | - |

## Does the client limit the result?

Throughput gain (ops/s) from the second highest to the highest concurrency level. A large gain means the server was not yet saturated at the lower level. A gain near zero or negative with low client CPU means a server-limited plateau.

| workload | size | from conc | to conc | ops/s gain |
|---|---|---|---|---|
| get | 16MiB | 16 | 64 | -19.3% |
| get | 1MiB | 16 | 64 | -13.2% |
| get | 4KiB | 16 | 64 | 1.4% |
| http1 | 1MiB | 16 | 64 | -13.1% |
| http1 | 4KiB | 16 | 64 | -2.8% |
| mixed | 1MiB | 16 | 64 | -10.5% |
| put | 16MiB | 16 | 64 | -9.8% |
| put | 1MiB | 16 | 64 | 2.9% |
| put | 4KiB | 16 | 64 | 1.2% |

## Flags

- get 4KiB c=1: noisy_cov_over_5pct
- get 1MiB c=1: noisy_cov_over_5pct
- get 4KiB c=16: heavy_host_load
- get 16MiB c=16: noisy_cov_over_5pct
- get 16MiB c=64: noisy_cov_over_5pct
- http1 1MiB c=1: noisy_cov_over_5pct
- list 1KiB c=16: heavy_host_load
- put 4KiB c=1: noisy_cov_over_5pct
- put 1MiB c=16: heavy_host_load
- put 1MiB c=64: noisy_cov_over_5pct
