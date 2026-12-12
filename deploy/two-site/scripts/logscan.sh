#!/usr/bin/env bash
# Summarize warnings and errors in both containers' logs: counts of distinct
# messages with timestamps, process ids and uuids removed. Evidence for the
# "known upstream issues" section; read-only.
#   logscan.sh [--since 2h]
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

since=${2:-24h}
for site in a b; do
  host=$([ "$site" = a ] && echo "$HOST_A" || echo "$HOST_B")
  echo "=== site $site: warnings and errors since $since"
  remote "$host" bash -c "docker logs --since $since rustfsha-twosite-$site 2>&1 \
    | grep -E 'WARN|ERROR|panick|remains in flight' \
    | sed -E 's/^[0-9T:.Z+-]+ //; s/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<uuid>/g; s/[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+(:[0-9]+)?/<ip>/g; s/[0-9]{3,}/<n>/g' \
    | cut -c1-220 | sort | uniq -c | sort -rn | head -25"
done
