# Benchmark summary: upstream-1.0.7 on host-b

Transport `plain`, SSE `none`, key backend `none`, topology `single`. Profile `quick`: 20 s measured after 5 s warmup, 3 repetitions per case, order shuffled (seed 20261212). Host facts are in `manifest.json`.

Each number is the median over repetitions. The bracket is a 95% bootstrap interval of the median (with fewer than 5 repetitions it is simply min to max). CoV is the coefficient of variation of throughput across repetitions. A case with any error in any repetition is marked INVALID and the failing repetitions are left out of the numbers.

Host load average (1 min) was 32 when the first cell started and 19 when the last one ended; range over all cells 16 to 69. 0 of 123 cell runs saw a load above 96 (flag `heavy_host_load`). The host is shared with production work, so treat every figure as measured under background load.

| workload | size | conc | ops/s | MiB/s [95% CI] | CoV | p50 ms | p90 ms | p99 ms | p99.9 ms | srv cores | core-s/GiB | srv RSS MiB | cli CPU max | errors | flags |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| get | 4KiB | 1 | 3,423 | 13.4 [12.7, 13.4] | 3.0% | 0.27 | 0.36 | 0.45 | 1.04 | 0.70 | 53.27 | 338 | 3% | 0 | - |
| get | 64KiB | 1 | 2,943 | 183.9 [176.7, 185.2] | 2.5% | 0.31 | 0.44 | 0.53 | 1.20 | 0.68 | 3.82 | 570 | 3% | 0 | - |
| get | 1MiB | 1 | 544 | 543.9 [524.4, 555.6] | 2.9% | 1.81 | 1.98 | 2.36 | 3.00 | 0.97 | 1.84 | 539 | 2% | 0 | - |
| get | 16MiB | 1 | 46 | 740.8 [723.2, 765.6] | 2.9% | 21.27 | 24.98 | 28.20 | 30.40 | 1.20 | 1.65 | 426 | 2% | 0 | - |
| get | 4KiB | 16 | 47,923 | 187.2 [165.5, 188.2] | 7.1% | 0.30 | 0.39 | 0.70 | 1.33 | 9.15 | 50.06 | 418 | 39% | 0 | noisy_cov_over_5pct |
| get | 64KiB | 16 | 40,920 | 2,557.5 [2,473.5, 2,601.6] | 2.6% | 0.35 | 0.48 | 0.81 | 1.63 | 9.25 | 3.68 | 572 | 39% | 0 | - |
| get | 1MiB | 16 | 3,221 | 3,220.8 [3,211.1, 3,260.1] | 0.8% | 4.81 | 6.32 | 8.23 | 9.96 | 12.61 | 4.01 | 454 | 13% | 0 | - |
| get | 16MiB | 16 | 195 | 3,123.2 [3,061.6, 3,148.0] | 1.4% | 80.73 | 100.17 | 118.68 | 134.92 | 14.64 | 4.82 | 613 | 10% | 0 | - |
| get | 4KiB | 64 | 75,875 | 296.4 [277.8, 312.7] | 5.9% | 0.75 | 1.08 | 1.89 | 4.22 | 13.75 | 47.49 | 492 | 62% | 0 | noisy_cov_over_5pct |
| get | 64KiB | 64 | 61,910 | 3,869.4 [3,733.8, 4,119.7] | 5.0% | 0.98 | 1.43 | 2.29 | 4.58 | 13.30 | 3.65 | 575 | 61% | 0 | noisy_cov_over_5pct |
| get | 1MiB | 64 | 3,094 | 3,094.5 [3,040.8, 3,122.3] | 1.3% | 20.09 | 29.57 | 38.95 | 49.29 | 15.39 | 5.09 | 498 | 13% | 0 | - |
| get | 16MiB | 64 | 182 | 2,911.2 [2,877.6, 3,132.0] | 4.6% | 332.78 | 499.32 | 669.07 | 786.89 | 15.70 | 5.18 | 1,465 | 9% | 0 | - |
| http1 | 4KiB | 1 | 5,057 | 19.8 [19.7, 20.1] | 0.9% | 0.19 | 0.20 | 0.24 | 0.39 | 0.93 | 48.28 | 572 | 1% | 0 | - |
| http1 | 1MiB | 1 | 615 | 614.7 [612.1, 634.3] | 2.0% | 1.59 | 1.77 | 2.25 | 4.30 | 1.01 | 1.68 | 418 | 1% | 0 | - |
| http1 | 4KiB | 16 | 70,681 | 276.1 [273.5, 279.7] | 1.1% | 0.21 | 0.24 | 0.45 | 1.07 | 13.60 | 50.92 | 396 | 9% | 0 | - |
| http1 | 1MiB | 16 | 3,561 | 3,561.2 [3,553.8, 3,648.4] | 1.5% | 4.31 | 5.89 | 7.83 | 9.54 | 12.64 | 3.60 | 563 | 9% | 0 | - |
| http1 | 4KiB | 64 | 82,805 | 323.5 [318.9, 325.2] | 1.0% | 0.77 | 1.09 | 1.37 | 2.00 | 15.46 | 49.06 | 432 | 11% | 0 | - |
| http1 | 1MiB | 64 | 3,357 | 3,357.0 [3,353.2, 3,481.1] | 2.1% | 18.57 | 27.17 | 35.98 | 47.08 | 14.74 | 4.50 | 486 | 9% | 0 | - |
| list | 1KiB | 1 | 2 | 0.0 [0.0, 0.0] | 0.0% | 481.43 | 490.20 | 500.83 | 500.83 | 1.18 | - | 512 | 2% | 0 | - |
| list | 1KiB | 16 | 652 | 0.0 [0.0, 0.0] | 0.0% | 24.13 | 27.20 | 32.05 | 46.42 | 10.53 | - | 423 | 32% | 0 | - |
| list | 1KiB | 64 | 4,043 | 0.0 [0.0, 0.0] | 0.0% | 14.25 | 25.35 | 39.68 | 54.78 | 14.60 | - | 475 | 51% | 0 | - |
| mixed | 1MiB | 1 | 165 | 164.7 [110.3, 278.6] | 46.5% | 2.00 | 10.08 | 59.97 | 278.70 | 0.49 | 3.05 | 536 | 1% | 0 | noisy_cov_over_5pct |
| mixed | 1MiB | 16 | 434 | 434.1 [182.8, 577.8] | 50.2% | 3.29 | 61.03 | 558.54 | 2,316.54 | 1.66 | 4.06 | 502 | 3% | 0 | noisy_cov_over_5pct |
| mixed | 1MiB | 64 | 1,037 | 1,037.1 [772.2, 1,176.7] | 20.6% | 3.50 | 212.56 | 858.62 | 2,431.18 | 4.31 | 4.26 | 521 | 6% | 0 | noisy_cov_over_5pct |
| mpart | 1GiB | 1 | 3 | 217.6 [179.2, 320.0] | 30.5% | 874.01 | 1,435.34 | 3,123.39 | 3,123.39 | 1.12 | 5.27 | 459 | 2% | 0 | noisy_cov_over_5pct |
| mpart | 1GiB | 4 | 6 | 358.4 [355.2, 416.0] | 9.1% | 2,417.73 | 3,887.80 | 3,983.05 | 3,983.10 | 2.03 | 5.84 | 450 | 3% | 0 | noisy_cov_over_5pct |
| put | 4KiB | 1 | 130 | 0.5 [0.3, 1.4] | 78.4% | 4.83 | 7.65 | 23.64 | 843.62 | 0.13 | 267.92 | 439 | 1% | 0 | noisy_cov_over_5pct |
| put | 64KiB | 1 | 122 | 7.6 [7.1, 10.8] | 23.6% | 4.89 | 7.56 | 36.88 | 542.80 | 0.16 | 20.54 | 422 | 0% | 0 | noisy_cov_over_5pct |
| put | 1MiB | 1 | 37 | 37.1 [30.4, 44.0] | 18.2% | 16.91 | 24.07 | 90.54 | 1,917.17 | 0.26 | 7.14 | 438 | 0% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 1 | 4 | 62.4 [55.2, 120.8] | 45.3% | 126.62 | 384.90 | 1,762.30 | 1,762.30 | 0.31 | 5.20 | 441 | 1% | 0 | noisy_cov_over_5pct |
| put | 4KiB | 16 | 1,282 | 5.0 [2.8, 7.3] | 44.9% | 9.46 | 14.83 | 74.33 | 262.41 | 1.54 | 315.53 | 517 | 3% | 0 | noisy_cov_over_5pct |
| put | 64KiB | 16 | 347 | 21.7 [15.4, 51.5] | 65.4% | 25.66 | 36.67 | 1,082.02 | 1,618.36 | 0.55 | 26.20 | 483 | 2% | 0 | noisy_cov_over_5pct |
| put | 1MiB | 16 | 179 | 179.2 [118.2, 212.8] | 28.2% | 52.02 | 132.59 | 1,168.48 | 1,427.84 | 1.43 | 8.02 | 602 | 2% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 16 | 14 | 229.6 [196.0, 315.2] | 24.9% | 901.99 | 1,981.86 | 3,907.46 | 3,907.77 | 1.38 | 6.17 | 908 | 3% | 0 | noisy_cov_over_5pct |
| put | 4KiB | 64 | 1,056 | 4.1 [2.9, 4.2] | 20.0% | 42.72 | 59.26 | 639.28 | 2,395.16 | 1.26 | 320.08 | 172 | 2% | 0 | noisy_cov_over_5pct |
| put | 64KiB | 64 | 401 | 25.0 [17.9, 41.1] | 42.4% | 100.60 | 125.74 | 2,008.47 | 3,103.83 | 0.67 | 27.33 | 551 | 2% | 0 | noisy_cov_over_5pct |
| put | 1MiB | 64 | 173 | 173.2 [104.8, 276.9] | 46.8% | 294.41 | 564.82 | 3,037.34 | 3,052.27 | 1.33 | 7.83 | 639 | 3% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 64 | 16 | 248.0 [224.8, 314.4] | 17.7% | 2,856.12 | 7,873.08 | 9,849.97 | 9,876.64 | 1.77 | 6.81 | 1,637 | 2% | 0 | noisy_cov_over_5pct |
| range | 1GiB | 1 | 600 | 37.5 [37.3, 41.0] | 5.5% | 1.63 | 1.91 | 2.72 | 3.13 | 0.94 | 25.63 | 318 | 1% | 0 | noisy_cov_over_5pct |
| range | 1GiB | 16 | 4,290 | 268.1 [263.0, 270.2] | 1.4% | 3.51 | 4.95 | 6.76 | 8.68 | 11.84 | 45.21 | 547 | 5% | 0 | - |
| range | 1GiB | 64 | 3,504 | 219.0 [206.7, 238.5] | 7.2% | 14.50 | 29.23 | 53.07 | 77.99 | 14.66 | 66.84 | 497 | 4% | 0 | noisy_cov_over_5pct |

## Does the client limit the result?

Throughput gain (ops/s) from the second highest to the highest concurrency level. A large gain means the server was not yet saturated at the lower level. A gain near zero or negative with low client CPU means a server-limited plateau.

| workload | size | from conc | to conc | ops/s gain |
|---|---|---|---|---|
| get | 16MiB | 16 | 64 | -6.8% |
| get | 1MiB | 16 | 64 | -3.9% |
| get | 4KiB | 16 | 64 | 58.3% |
| get | 64KiB | 16 | 64 | 51.3% |
| http1 | 1MiB | 16 | 64 | -5.7% |
| http1 | 4KiB | 16 | 64 | 17.2% |
| list | 1KiB | 16 | 64 | 520.4% |
| mixed | 1MiB | 16 | 64 | 138.9% |
| mpart | 1GiB | 1 | 4 | 64.7% |
| put | 16MiB | 16 | 64 | 8.0% |
| put | 1MiB | 16 | 64 | -3.3% |
| put | 4KiB | 16 | 64 | -17.6% |
| put | 64KiB | 16 | 64 | 15.6% |
| range | 1GiB | 16 | 64 | -18.3% |

## Flags

- get 4KiB c=16: noisy_cov_over_5pct
- get 4KiB c=64: noisy_cov_over_5pct
- get 64KiB c=64: noisy_cov_over_5pct
- mixed 1MiB c=1: noisy_cov_over_5pct
- mixed 1MiB c=16: noisy_cov_over_5pct
- mixed 1MiB c=64: noisy_cov_over_5pct
- mpart 1GiB c=1: noisy_cov_over_5pct
- mpart 1GiB c=4: noisy_cov_over_5pct
- put 4KiB c=1: noisy_cov_over_5pct
- put 64KiB c=1: noisy_cov_over_5pct
- put 1MiB c=1: noisy_cov_over_5pct
- put 16MiB c=1: noisy_cov_over_5pct
- put 4KiB c=16: noisy_cov_over_5pct
- put 64KiB c=16: noisy_cov_over_5pct
- put 1MiB c=16: noisy_cov_over_5pct
- put 16MiB c=16: noisy_cov_over_5pct
- put 4KiB c=64: noisy_cov_over_5pct
- put 64KiB c=64: noisy_cov_over_5pct
- put 1MiB c=64: noisy_cov_over_5pct
- put 16MiB c=64: noisy_cov_over_5pct
- range 1GiB c=1: noisy_cov_over_5pct
- range 1GiB c=64: noisy_cov_over_5pct
