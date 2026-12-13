| workload | size | conc | snapshot ops/s | upstream-1.0.7 ops/s | upstream-1.0.7/snapshot | rough range | snapshot p99 ms | upstream-1.0.7 p99 ms | snapshot core-s/GiB | upstream-1.0.7 core-s/GiB | verdict |
|---|---|---|---|---|---|---|---|---|---|---|---|
| get | 16MiB | 1 | 114 | 46 | 0.40 | 0.37 to 0.43 | 13.19 | 29.24 | 0.91 | 1.68 | intervals apart |
| get | 16MiB | 16 | 204 | 186 | 0.91 | 0.77 to 1.07 | 111.78 | 133.56 | 4.04 | 4.45 | overlap, no difference shown |
| get | 16MiB | 64 | 165 | 179 | 1.08 | 1.06 to 1.25 | 530.27 | 661.81 | 5.27 | 5.60 | intervals apart (but flagged) |
| get | 1MiB | 1 | 634 | 535 | 0.84 | 0.78 to 0.97 | 2.03 | 2.63 | 1.59 | 1.85 | intervals apart (but flagged) |
| get | 1MiB | 16 | 2,281 | 3,140 | 1.38 | 1.31 to 1.50 | 12.11 | 8.49 | 5.06 | 4.11 | intervals apart (but flagged) |
| get | 1MiB | 64 | 1,980 | 2,969 | 1.50 | 1.46 to 1.58 | 41.32 | 40.10 | 6.15 | 5.27 | intervals apart (but flagged) |
| get | 4KiB | 1 | 1,705 | 3,168 | 1.86 | 1.22 to 2.10 | 1.15 | 0.51 | 138.76 | 56.34 | intervals apart (but flagged) |
| get | 4KiB | 16 | 5,579 | 43,556 | 7.81 | 7.36 to 8.37 | 5.42 | 1.00 | 433.78 | 49.26 | intervals apart (but flagged) |
| get | 4KiB | 64 | 5,656 | 80,857 | 14.29 | 13.51 to 15.44 | 15.21 | 1.89 | 423.47 | 47.27 | intervals apart (but flagged) |
| http1 | 1MiB | 1 | 741 | 579 | 0.78 | 0.76 to 1.14 | 2.00 | 3.04 | 1.43 | 1.76 | overlap, no difference shown |
| http1 | 1MiB | 16 | 2,451 | 3,561 | 1.45 | 1.41 to 1.48 | 10.65 | 7.97 | 4.57 | 3.56 | intervals apart |
| http1 | 1MiB | 64 | 2,131 | 3,346 | 1.57 | 1.44 to 1.59 | 38.51 | 36.09 | 5.70 | 4.76 | intervals apart (but flagged) |
| http1 | 4KiB | 1 | 2,246 | 5,068 | 2.26 | 2.15 to 2.44 | 0.64 | 0.25 | 127.24 | 47.84 | intervals apart (but flagged) |
| http1 | 4KiB | 16 | 5,701 | 65,468 | 11.48 | 10.79 to 11.99 | 4.17 | 0.58 | 480.26 | 50.90 | intervals apart |
| http1 | 4KiB | 64 | 5,541 | 81,544 | 14.72 | 12.52 to 15.08 | 13.96 | 1.48 | 507.44 | 49.17 | intervals apart (but flagged) |
| list | 1KiB | 16 | 49 | 687 | 13.99 | 13.76 to 14.16 | 369.43 | 28.83 | - | - | intervals apart (but flagged) |
| mixed | 1MiB | 16 | 2,099 | 892 | 0.43 | 0.25 to 0.61 | 15.74 | 139.99 | 5.65 | 3.86 | intervals apart (but flagged) |
| mixed | 1MiB | 64 | 1,878 | 626 | 0.33 | 0.17 to 0.50 | 71.33 | 1,854.16 | 6.11 | 4.19 | intervals apart (but flagged) |
| mpart | 1GiB | 1 | 19 | 3 | 0.17 | 0.16 to 0.20 | 353.58 | 1,690.85 | 4.13 | 5.25 | intervals apart (but flagged) |
| put | 16MiB | 1 | 21 | 7 | 0.35 | 0.28 to 0.38 | 76.98 | 693.31 | 3.98 | 5.30 | intervals apart (but flagged) |
| put | 16MiB | 16 | 134 | 6 | 0.05 | 0.04 to 0.11 | 218.16 | 7,448.03 | 5.42 | 6.14 | intervals apart (but flagged) |
| put | 16MiB | 64 | 121 | 16 | 0.13 | 0.07 to 0.20 | 816.79 | 5,274.33 | 6.84 | 7.01 | intervals apart (but flagged) |
| put | 1MiB | 1 | 210 | 39 | 0.19 | 0.15 to 0.21 | 8.08 | 219.00 | 5.11 | 7.68 | intervals apart (but flagged) |
| put | 1MiB | 16 | 1,549 | 159 | 0.10 | 0.07 to 0.18 | 27.10 | 844.99 | 6.92 | 7.81 | intervals apart (but flagged) |
| put | 1MiB | 64 | 1,594 | 152 | 0.10 | 0.03 to 0.16 | 99.45 | 2,422.36 | 7.03 | 7.97 | intervals apart (but flagged) |
| put | 4KiB | 1 | 1,146 | 159 | 0.14 | 0.06 to 0.16 | 1.16 | 72.84 | 250.02 | 260.57 | intervals apart (but flagged) |
| put | 4KiB | 16 | 4,215 | 907 | 0.22 | 0.15 to 0.28 | 6.64 | 168.06 | 473.91 | 310.01 | intervals apart (but flagged) |
| put | 4KiB | 64 | 4,265 | 987 | 0.23 | 0.12 to 0.27 | 19.45 | 773.41 | 498.45 | 338.38 | intervals apart (but flagged) |
| range | 1GiB | 16 | 2,404 | 4,235 | 1.76 | 1.63 to 1.82 | 10.32 | 6.87 | 83.41 | 45.69 | intervals apart |

Ratio columns are upstream 1.0.7 over the snapshot. Cases marked "(but flagged)" have a noisy,
contended, heavily loaded or partly invalid side. See README.md.
