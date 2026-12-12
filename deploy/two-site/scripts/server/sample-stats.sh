#!/usr/bin/env bash
# Runs ON a server. Samples this site's container once per interval until the
# stop file appears: CPU percent (100 = one core), memory, container network
# counters, and the host load average. Output is CSV on stdout.
#   sample-stats.sh SITE INTERVAL_SECONDS STOPFILE
set -euo pipefail

site=${1:?site}
interval=${2:-1}
stopfile=${3:?stopfile}
c="rustfsha-twosite-$site"

echo "epoch,cpu_pct,mem_bytes,net_rx_bytes,net_tx_bytes,blk_read_bytes,blk_write_bytes,load1"
while [ ! -e "$stopfile" ]; do
  line=$(docker stats --no-stream --format '{{.CPUPerc}}|{{.MemUsage}}|{{.BlockIO}}' "$c" 2>/dev/null || true)
  pid=$(docker inspect -f '{{.State.Pid}}' "$c" 2>/dev/null || echo 0)
  net=$(awk '/eth0:/ {sub(/^[^:]*:/, ""); print $1 "B / " $9 "B"}' "/proc/$pid/net/dev" 2>/dev/null || echo "0B / 0B")
  if [ -n "$line" ]; then
    cpu_mem=${line%|*}
    blk=${line##*|}
    printf '%s|%s|%s|%s|%s\n' "$(date +%s.%N)" "$cpu_mem" "$net" "$blk" "$(cut -d' ' -f1 /proc/loadavg)" |
      python3 -c '
import re, sys
def b(s):
    m = re.match(r"([0-9.]+)\s*([A-Za-z]*)", s.strip())
    if not m:
        return 0
    n = float(m.group(1)); u = m.group(2)
    f = {"": 1, "B": 1, "kB": 1e3, "KB": 1e3, "KiB": 1024, "MB": 1e6, "MiB": 1024**2,
         "GB": 1e9, "GiB": 1024**3, "TB": 1e12, "TiB": 1024**4}
    return int(n * f.get(u, 1))
for l in sys.stdin:
    ts, cpu, mem, net, blk, load = l.rstrip("\n").split("|")
    rx, tx = (x for x in net.split("/"))
    br, bw = (x for x in blk.split("/"))
    print(",".join([ts, cpu.strip().rstrip("%"), str(b(mem.split("/")[0])), str(b(rx)), str(b(tx)), str(b(br)), str(b(bw)), load]))
'
  fi
  sleep "$interval"
done
