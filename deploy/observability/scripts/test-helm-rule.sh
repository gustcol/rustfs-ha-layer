#!/usr/bin/env bash
# Render the PrometheusRule Helm template and run the same promtool checks and
# unit tests against what Helm produces. Needs helm and either promtool or Docker.
# Also verifies a values override reaches the rendered expressions.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
chart="$here/../../helm/rustfs-ha"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

render() {
  helm template t "$chart" --set secret.existingSecret=x --set prometheusRule.enabled=true \
    -s templates/prometheusrule-ha.yaml "$@" 2>/dev/null
}

if helm template t "$chart" --set secret.existingSecret=x -s templates/prometheusrule-ha.yaml >/dev/null 2>&1; then
  echo "FAIL: template rendered with prometheusRule disabled" >&2
  exit 1
fi
echo "ok: nothing rendered while prometheusRule.enabled is unset"

render > "$tmp/rendered.yaml"
grep -q '^kind: PrometheusRule' "$tmp/rendered.yaml"
# spec.groups -> a plain rule file (strip the CR wrapper, dedent two spaces)
awk '/^spec:/{f=1;next} f' "$tmp/rendered.yaml" | sed 's/^  //' > "$tmp/rules.yml"
sed 's#\.\./rules/rustfs-ha-alerts.yml#rules.yml#' "$here/tests/ha-alerts.test.yml" > "$tmp/ha-alerts.test.yml"

run_promtool() {
  if command -v promtool >/dev/null 2>&1; then
    (cd "$tmp" && promtool "$@")
  else
    docker run --rm --user "$(id -u):$(id -g)" --entrypoint promtool -v "$tmp:/t:ro" -w /t \
      "${PROMETHEUS_IMAGE:-prom/prometheus:v3.17.0}" "$@"
  fi
}
run_promtool check rules rules.yml
run_promtool test rules ha-alerts.test.yml

# Value overrides must land in the expressions.
render --set prometheusRule.haproxy.backendRegex='s3_(a|b)' \
       --set prometheusRule.haproxy.writerBackend=s3_w > "$tmp/override.yaml"
grep -q 's3_(a|b)' "$tmp/override.yaml"
grep -q 'proxy="s3_w"' "$tmp/override.yaml"
echo "ok: values overrides reach the rendered rules"
