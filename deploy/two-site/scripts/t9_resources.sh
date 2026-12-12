#!/usr/bin/env bash
# Test 9: CPU, memory and network of the RustFS container on both sites during
# a burst (2000 x 1 KB, then 300 x 1 MB) and while idle. Requires t1_setup.sh a2b.
# Sampling uses `docker stats` of the test container only (CPU 100 = one core),
# about once every 2 seconds, on each server.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

n_small=${N_BURST:-2000}
n_mb=${N_BURST_MB:-300}

start_sampler() { # SITE
  remote "$([ "$1" = a ] && echo "$HOST_A" || echo "$HOST_B")" bash -c \
    "rm -f run/stop-$1; nohup scripts/server/sample-stats.sh $1 1 run/stop-$1 > metrics/t9-$1.csv 2>/dev/null &"
}
stop_sampler() {
  local site=$1 host
  host=$([ "$site" = a ] && echo "$HOST_A" || echo "$HOST_B")
  remote "$host" touch "run/stop-$site"
  sleep 4
  remote "$host" cat "metrics/t9-$site.csv" >"$RESULTS_LOCAL/t9-$site.csv"
}

start_sampler a
start_sampler b
sleep 20
t_idle_end=$(now)

log "burst 1: $n_small x 1 KB"
t1s=$(now)
ra python3 scripts/s3tool.py lag --bucket "$BUCKET" --prefix t9/small/ --mode burst --n "$n_small" --size 1024 \
  --workers 16 --poll 0.05 --timeout 900 >"$RESULTS_LOCAL/t9-burst-small.json"
t1e=$(now)
sleep 15
log "burst 2: $n_mb x 1 MB"
t2s=$(now)
ra python3 scripts/s3tool.py lag --bucket "$BUCKET" --prefix t9/mb/ --mode burst --n "$n_mb" --size 1048576 \
  --workers 8 --poll 0.1 --timeout 900 >"$RESULTS_LOCAL/t9-burst-mb.json"
t2e=$(now)
sleep 20
stop_sampler a
stop_sampler b

python3 - "$RESULTS_LOCAL" "$t_idle_end" "$t1s" "$t1e" "$t2s" "$t2e" <<'PY'
import csv, json, sys
d, idle_end, t1s, t1e, t2s, t2e = sys.argv[1], *map(float, sys.argv[2:])
def load(site):
    rows = list(csv.DictReader(open("%s/t9-%s.csv" % (d, site))))
    return [{k: float(v) for k, v in r.items()} for r in rows]
def window(rows, a, b):
    return [r for r in rows if a <= r["epoch"] <= b]
def stats(rows, label):
    if not rows:
        return "%s: no samples" % label
    cpu = [r["cpu_pct"] for r in rows]
    mem = [r["mem_bytes"] for r in rows]
    rx = rows[-1]["net_rx_bytes"] - rows[0]["net_rx_bytes"]
    tx = rows[-1]["net_tx_bytes"] - rows[0]["net_tx_bytes"]
    return ("%s: samples %d, cpu avg %.0f%% peak %.0f%% (of one core), mem peak %.0f MiB, net rx %.1f MB tx %.1f MB, host load1 %.1f"
            % (label, len(rows), sum(cpu) / len(cpu), max(cpu), max(mem) / 2**20, rx / 1e6, tx / 1e6, rows[-1]["load1"]))
for site in ("a", "b"):
    rows = load(site)
    first = rows[0]["epoch"]
    print("site", site.upper())
    print("  ", stats(window(rows, first, idle_end), "idle"))
    print("  ", stats(window(rows, t1s, t1e + 15), "burst 2000 x 1 KB (+15 s drain)"))
    print("  ", stats(window(rows, t2s, t2e + 20), "burst 300 x 1 MB (+20 s drain)"))
for name in ("small", "mb"):
    r = json.load(open("%s/t9-burst-%s.json" % (d, name)))
    print(name, "write phase %.1f s, %.0f puts/s, lag p50 %.2f p95 %.2f max %.2f, drain after last ack %.2f s"
          % (r["write_phase_s"], r["write_rate_per_s"], r["lag_seconds"]["p50"], r["lag_seconds"]["p95"],
             r["lag_seconds"]["max"], r.get("drain_after_last_ack_s", float("nan"))))
PY
