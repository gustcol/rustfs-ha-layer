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
