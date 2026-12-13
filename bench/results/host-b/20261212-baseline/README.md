# host-b baseline, 12 December 2026

Single node, plain HTTP, no server-side encryption. Two servers measured with the same harness and
matrix, one after the other:

- `snapshot-a106e0d/`: the project snapshot (commit a106e0d), built locally.
- `upstream-1.0.7/`: the official `rustfs/rustfs:1.0.7` image.
- `COMPARISON.md`: the two side by side. The ratio column is the upstream median over the snapshot
  median. The "rough range" is wide on purpose (it divides the ends of the two intervals).

Each directory has `SUMMARY.md` (table), `results.json` and `results.csv` (machine readable),
`manifest.json` (host, image and tool facts) and `cells/` (one folder per case and repetition).

Read these first:

- Reduced matrix. 15 s measured after 3 s warmup, 3 repetitions, 3 sizes (4 KiB, 1 MiB, 16 MiB),
  range, mixed, list and multipart at one or two concurrency levels. The 64 KiB size and the 120 s,
  5-repetition profile were not run. With 3 repetitions the interval is just min to max.
- The host was busy with other work the whole time (load average 19 to 175, see `SUMMARY.md`).
  Cells are flagged `noisy_cov_over_5pct`, `heavy_host_load` or `contended`. The upstream run is
  noisier (17 of 29 cases above 5 percent CoV, 11 cases started on contended cores) than the
  snapshot run (7 of 29).
- Mixed 1 MiB at concurrency 64 on upstream had one repetition with 33 request errors. It is marked
  invalid and left out of the numbers.
- Both runs used the AppArmor setting `unconfined` (see the harness README). Both were interrupted
  once and resumed on a fresh server instance (`RESUME_NOTE.txt`).
- Cache state: warm. Data sets are a few GiB against hundreds of GiB of RAM. Reads are served from
  memory.
