#!/usr/bin/env bash
# promtool check and unit tests for fs-alerts.yml, plus a check that every node_* metric the rules use
# is present in the committed node_exporter scrapes (so no name is invented) and that every
# rustfs_preflight_* metric the rules use is produced by the tool.
#
#   tests/run.sh
# Uses a local promtool, or the Prometheus image (PROMETHEUS_IMAGE, default prom/prometheus:v3.17.0, pinned by digest).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$here"

pt() {
    if command -v promtool > /dev/null 2>&1; then
        promtool "$@"
    else
        docker run --rm --entrypoint promtool -v "$here:/work:ro" -w /work "${PROMETHEUS_IMAGE:-prom/prometheus:v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c}" "$@"
    fi
}

pt check rules fs-alerts.yml
for f in tests/fs-alerts.test.yml tests/fs-alerts-long.test.yml; do pt test rules "$f"; done

missing=0
while read -r n; do
    if ! grep -q -h "^${n}[{ ]" tests/fixtures/node_exporter-*.prom; then
        echo "metric $n is not in any committed scrape under tests/fixtures" >&2
        missing=1
    fi
done < <(grep -o 'node_[a-z_0-9]*' fs-alerts.yml | sort -u | grep -v -x -e node_ -e node_exporter)
root=$(cd "$here/../../.." && pwd)
while read -r n; do
    if ! grep -rq "$n" "$root/scripts/preflight/lib"; then
        echo "metric $n is not produced by the tool" >&2
        missing=1
    fi
done < <(grep -o 'rustfs_preflight_[a-z_0-9]*' fs-alerts.yml | grep -v '^rustfs_preflight_$' | sort -u)
((missing == 0)) || exit 1
echo "all metric names confirmed"
