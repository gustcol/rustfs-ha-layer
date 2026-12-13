# Benchmark summary: minio-2025-10-15 on host-b

Transport `plain`, SSE `none`, key backend `none`, topology `single`. Profile `quick`: 20 s measured after 5 s warmup, 3 repetitions per case, order shuffled (seed 20261212). Host facts are in `manifest.json`.

Each number is the median over repetitions. The bracket is a 95% bootstrap interval of the median (with fewer than 5 repetitions it is simply min to max). CoV is the coefficient of variation of throughput across repetitions. A case with any error in any repetition is marked INVALID and the failing repetitions are left out of the numbers.

Host load average (1 min) was 43 when the first cell started and 38 when the last one ended; range over all cells 30 to 204. 11 of 123 cell runs saw a load above 96 (flag `heavy_host_load`). The host is shared with production work, so treat every figure as measured under background load.

| workload | size | conc | ops/s | MiB/s [95% CI] | CoV | p50 ms | p90 ms | p99 ms | p99.9 ms | srv cores | core-s/GiB | srv RSS MiB | cli CPU max | errors | flags |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| get | 4KiB | 1 | 2,200 | 8.6 [8.4, 8.9] | 3.0% | 0.44 | 0.49 | 0.59 | 1.67 | 1.06 | 128.60 | 874 | 2% | 0 | - |
| get | 64KiB | 1 | 2,003 | 125.2 [124.8, 126.1] | 0.6% | 0.49 | 0.53 | 0.62 | 1.54 | 0.99 | 8.01 | 2,465 | 2% | 0 | - |
| get | 1MiB | 1 | 810 | 810.4 [796.0, 817.9] | 1.4% | 1.20 | 1.34 | 1.59 | 3.80 | 1.06 | 1.37 | 2,641 | 3% | 0 | - |
| get | 16MiB | 1 | 92 | 1,474.4 [1,247.2, 1,563.2] | 11.4% | 10.09 | 13.86 | 16.83 | 19.45 | 1.12 | 0.78 | 3,130 | 5% | 0 | noisy_cov_over_5pct |
| get | 4KiB | 16 | 33,236 | 129.8 [125.6, 129.9] | 1.9% | 0.46 | 0.53 | 0.77 | 2.12 | 13.13 | 103.60 | 2,587 | 28% | 0 | - |
| get | 64KiB | 16 | 27,953 | 1,747.1 [1,739.3, 1,751.0] | 0.3% | 0.55 | 0.62 | 1.04 | 2.49 | 13.50 | 7.89 | 2,727 | 28% | 0 | - |
| get | 1MiB | 16 | 5,080 | 5,080.2 [4,929.7, 5,102.2] | 1.9% | 2.90 | 4.03 | 7.17 | 11.08 | 14.08 | 2.84 | 2,895 | 22% | 0 | - |
| get | 16MiB | 16 | 443 | 7,088.0 [5,978.4, 7,225.6] | 10.1% | 35.30 | 43.60 | 52.87 | 60.70 | 13.81 | 2.02 | 950 | 35% | 0 | noisy_cov_over_5pct |
| get | 4KiB | 64 | 42,231 | 165.0 [161.9, 166.1] | 1.3% | 1.34 | 2.52 | 4.16 | 8.21 | 15.61 | 97.26 | 2,617 | 36% | 0 | - |
| get | 64KiB | 64 | 30,690 | 1,918.1 [1,902.4, 2,056.4] | 4.3% | 1.76 | 3.63 | 7.10 | 12.91 | 14.68 | 7.77 | 2,691 | 34% | 0 | heavy_host_load |
| get | 1MiB | 64 | 4,615 | 4,614.8 [4,556.7, 4,634.2] | 0.9% | 10.27 | 29.89 | 52.70 | 73.56 | 13.50 | 2.99 | 2,971 | 20% | 0 | - |
| get | 16MiB | 64 | 313 | 5,003.2 [4,882.4, 5,724.0] | 8.7% | 204.19 | 277.30 | 344.85 | 396.95 | 13.87 | 2.84 | 3,401 | 19% | 0 | noisy_cov_over_5pct |
| http1 | 4KiB | 1 | 2,661 | 10.4 [10.1, 10.5] | 1.9% | 0.37 | 0.40 | 0.47 | 0.91 | 1.13 | 110.70 | 2,599 | 0% | 0 | - |
| http1 | 1MiB | 1 | 968 | 968.0 [945.4, 968.9] | 1.4% | 1.01 | 1.10 | 1.40 | 3.14 | 1.19 | 1.26 | 2,706 | 2% | 0 | - |
| http1 | 4KiB | 16 | 39,138 | 152.9 [150.8, 153.3] | 0.9% | 0.39 | 0.45 | 0.66 | 2.15 | 15.61 | 104.84 | 2,587 | 7% | 0 | - |
| http1 | 1MiB | 16 | 5,141 | 5,141.0 [5,068.4, 5,259.7] | 1.9% | 2.69 | 4.75 | 8.44 | 13.61 | 13.35 | 2.68 | 2,945 | 17% | 0 | heavy_host_load |
| http1 | 4KiB | 64 | 41,159 | 160.8 [159.5, 161.1] | 0.5% | 1.28 | 2.88 | 5.28 | 10.07 | 15.89 | 101.05 | 2,587 | 7% | 0 | heavy_host_load |
| http1 | 1MiB | 64 | 4,784 | 4,784.5 [4,549.7, 4,906.4] | 3.8% | 11.01 | 26.17 | 46.03 | 84.85 | 13.04 | 2.89 | 2,901 | 14% | 0 | - |
| list | 1KiB | 1 | 2 | 0.0 [0.0, 0.0] | 0.0% | 507.43 | 513.20 | 520.09 | 520.09 | 0.44 | - | 2,649 | 2% | 0 | - |
| list | 1KiB | 16 | 191 | 0.0 [0.0, 0.0] | 0.0% | 86.00 | 111.39 | 136.41 | 341.37 | 2.84 | - | 4,042 | 9% | 0 | - |
| list | 1KiB | 64 | 792 | 0.0 [0.0, 0.0] | 0.0% | 90.33 | 104.68 | 114.89 | 126.23 | 2.62 | - | 2,849 | 10% | 0 | - |
| mixed | 1MiB | 1 | 214 | 213.5 [112.3, 373.3] | 56.5% | 1.34 | 8.01 | 20.21 | 526.56 | 0.43 | 2.17 | 2,592 | 2% | 0 | noisy_cov_over_5pct |
| mixed | 1MiB | 16 | 1,139 | 1,139.3 [900.6, 1,285.0] | 17.5% | 2.01 | 30.25 | 175.44 | 1,468.75 | 3.19 | 2.76 | 2,930 | 7% | 0 | noisy_cov_over_5pct |
| mixed | 1MiB | 64 | 1,516 | 1,516.4 [1,020.6, 1,610.4] | 22.9% | 3.73 | 103.72 | 616.50 | 1,883.06 | 5.09 | 3.24 | 2,821 | 9% | 0 | noisy_cov_over_5pct |
| mpart | 1GiB | 1 | 5 | 307.2 [160.0, 537.6] | 56.8% | 552.97 | 1,441.04 | 3,561.92 | 3,561.92 | 1.18 | 3.80 | 2,509 | 4% | 0 | noisy_cov_over_5pct |
| mpart | 1GiB | 4 | 7 | 460.8 [99.2, 611.2] | 67.4% | 1,816.57 | 6,961.15 | 6,962.08 | 6,965.21 | 1.96 | 4.57 | 2,846 | 5% | 0 | heavy_host_load, noisy_cov_over_5pct |
| put | 4KiB | 1 | 428 | 1.7 [1.7, 1.8] | 3.3% | 1.58 | 2.63 | 4.57 | 94.07 | 0.41 | 235.03 | 2,544 | 1% | 0 | - |
| put | 64KiB | 1 | 205 | 12.8 [12.7, 21.0] | 30.9% | 2.75 | 4.27 | 14.51 | 510.50 | 0.30 | 20.33 | 3,255 | 1% | 0 | noisy_cov_over_5pct |
| put | 1MiB | 1 | 97 | 97.1 [60.0, 103.1] | 26.9% | 7.92 | 13.95 | 38.75 | 742.34 | 0.46 | 4.88 | 2,440 | 1% | 0 | heavy_host_load, noisy_cov_over_5pct |
| put | 16MiB | 1 | 8 | 123.2 [104.0, 187.2] | 31.5% | 71.71 | 227.76 | 778.91 | 926.99 | 0.45 | 3.98 | 2,601 | 2% | 0 | noisy_cov_over_5pct |
| put | 4KiB | 16 | 1,612 | 6.3 [5.8, 8.5] | 21.0% | 4.90 | 7.85 | 90.66 | 737.61 | 1.85 | 301.37 | 2,543 | 4% | 0 | noisy_cov_over_5pct |
| put | 64KiB | 16 | 951 | 59.5 [42.5, 62.6] | 19.7% | 11.27 | 16.81 | 132.45 | 1,684.65 | 1.28 | 22.32 | 2,975 | 3% | 0 | noisy_cov_over_5pct |
| put | 1MiB | 16 | 281 | 281.0 [187.1, 302.4] | 23.9% | 34.90 | 75.16 | 711.24 | 1,641.75 | 1.68 | 6.18 | 2,654 | 4% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 16 | 11 | 173.6 [90.4, 616.8] | 96.4% | 1,571.18 | 2,648.74 | 3,455.62 | 3,455.68 | 0.84 | 4.64 | 2,690 | 5% | 0 | noisy_cov_over_5pct |
| put | 4KiB | 64 | 3,295 | 12.9 [11.3, 13.2] | 8.2% | 10.16 | 28.12 | 64.59 | 1,341.67 | 3.59 | 280.16 | 347 | 6% | 0 | noisy_cov_over_5pct |
| put | 64KiB | 64 | 1,138 | 71.1 [58.6, 92.3] | 23.0% | 37.10 | 53.04 | 537.55 | 1,246.42 | 1.68 | 24.06 | 3,105 | 4% | 0 | heavy_host_load, noisy_cov_over_5pct |
| put | 1MiB | 64 | 103 | 103.2 [75.0, 440.4] | 98.6% | 326.63 | 1,612.43 | 2,396.94 | 2,773.46 | 0.65 | 6.43 | 2,816 | 5% | 0 | noisy_cov_over_5pct |
| put | 16MiB | 64 | 47 | 749.6 [563.2, 765.6] | 16.2% | 1,353.62 | 2,850.99 | 3,823.06 | 3,857.97 | 3.72 | 5.02 | 2,654 | 7% | 0 | noisy_cov_over_5pct |
| range | 1GiB | 1 | 953 | 59.5 [51.8, 63.4] | 10.1% | 1.00 | 1.23 | 1.64 | 4.20 | 1.04 | 18.06 | 2,512 | 1% | 0 | heavy_host_load, noisy_cov_over_5pct |
| range | 1GiB | 16 | 5,478 | 342.4 [337.7, 347.0] | 1.4% | 2.70 | 3.88 | 7.06 | 11.41 | 14.12 | 42.13 | 2,851 | 7% | 0 | heavy_host_load |
| range | 1GiB | 64 | 3,917 | 244.8 [206.6, 283.0] | 22.1% | 12.67 | 33.92 | 61.57 | 248.39 | 13.10 | 55.47 | 2,925 | 6% | 0 | INVALID_reps_with_errors, errors, heavy_host_load, no_data, noisy_cov_over_5pct |

## Does the client limit the result?

Throughput gain (ops/s) from the second highest to the highest concurrency level. A large gain means the server was not yet saturated at the lower level. A gain near zero or negative with low client CPU means a server-limited plateau.

| workload | size | from conc | to conc | ops/s gain |
|---|---|---|---|---|
| get | 16MiB | 16 | 64 | -29.4% |
| get | 1MiB | 16 | 64 | -9.2% |
| get | 4KiB | 16 | 64 | 27.1% |
| get | 64KiB | 16 | 64 | 9.8% |
| http1 | 1MiB | 16 | 64 | -6.9% |
| http1 | 4KiB | 16 | 64 | 5.2% |
| list | 1KiB | 16 | 64 | 314.8% |
| mixed | 1MiB | 16 | 64 | 33.1% |
| mpart | 1GiB | 1 | 4 | 50.0% |
| put | 16MiB | 16 | 64 | 331.8% |
| put | 1MiB | 16 | 64 | -63.3% |
| put | 4KiB | 16 | 64 | 104.4% |
| put | 64KiB | 16 | 64 | 19.6% |
| range | 1GiB | 16 | 64 | -28.5% |

## Flags

- get 16MiB c=1: noisy_cov_over_5pct
- get 16MiB c=16: noisy_cov_over_5pct
- get 64KiB c=64: heavy_host_load
- get 16MiB c=64: noisy_cov_over_5pct
- http1 1MiB c=16: heavy_host_load
- http1 4KiB c=64: heavy_host_load
- mixed 1MiB c=1: noisy_cov_over_5pct
- mixed 1MiB c=16: noisy_cov_over_5pct
- mixed 1MiB c=64: noisy_cov_over_5pct
- mpart 1GiB c=1: noisy_cov_over_5pct
- mpart 1GiB c=4: heavy_host_load, noisy_cov_over_5pct
- put 64KiB c=1: noisy_cov_over_5pct
- put 1MiB c=1: heavy_host_load, noisy_cov_over_5pct
- put 16MiB c=1: noisy_cov_over_5pct
- put 4KiB c=16: noisy_cov_over_5pct
- put 64KiB c=16: noisy_cov_over_5pct
- put 1MiB c=16: noisy_cov_over_5pct
- put 16MiB c=16: noisy_cov_over_5pct
- put 4KiB c=64: noisy_cov_over_5pct
- put 64KiB c=64: heavy_host_load, noisy_cov_over_5pct
- put 1MiB c=64: noisy_cov_over_5pct
- put 16MiB c=64: noisy_cov_over_5pct
- range 1GiB c=1: heavy_host_load, noisy_cov_over_5pct
- range 1GiB c=16: heavy_host_load
- range 1GiB c=64: INVALID_reps_with_errors, errors, heavy_host_load, no_data, noisy_cov_over_5pct
