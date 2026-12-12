#!/usr/bin/env bash
# Run promtool from the pinned Prometheus image so nothing needs installing.
# Usage: scripts/promtool.sh check rules rules/rustfs-ha-alerts.yml
#        scripts/promtool.sh test rules tests/ha-alerts.test.yml
# Paths are relative to deploy/observability.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
if command -v promtool >/dev/null 2>&1; then
  cd "$here" && exec promtool "$@"
fi
exec docker run --rm --user "$(id -u):$(id -g)" --entrypoint promtool -v "$here:/work:ro" -w /work \
  "${PROMETHEUS_IMAGE:-prom/prometheus:v3.17.0}" "$@"
