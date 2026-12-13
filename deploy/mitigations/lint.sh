#!/usr/bin/env bash
# Lint gate for this directory: shellcheck, ty, haproxy -c (pinned image), promtool (rules and unit
# tests), docker compose config. A tool that is not installed is reported as SKIP and counted as a failure
# unless LINT_ALLOW_SKIP=1. Containers run only for haproxy and promtool and need Docker.
#
#   deploy/mitigations/lint.sh
set -uo pipefail

cd "$(dirname "$0")" || exit 2
haproxy_image=${MITIG_HAPROXY_IMAGE:-haproxy:3.2.28-alpine@sha256:eafff59d618230cbbfac285637a1d4e8320b44f36d5fafde41926e86b2bb126e}
prom_image=${MITIG_PROM_IMAGE:-prom/prometheus:v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c}
read -r -a aa <<<"${APPARMOR_OPT:-}"
fail=0

# check NAME TOOL CMD...  runs CMD when TOOL exists; prints ok, FAIL with the output, or SKIP
check() {
  local name=$1 tool=$2 out
  shift 2
  printf '%s: ' "$name"
  if ! command -v "$tool" >/dev/null; then
    echo "SKIP ($tool not installed)"
    [ "${LINT_ALLOW_SKIP:-0}" = 1 ] || fail=1
    return
  fi
  if out=$("$@" 2>&1); then
    echo ok
  else
    echo FAIL
    echo "$out" | tail -15
    fail=1
  fi
}

# shellcheck disable=SC2329,SC2317  # called through check()
compose_config() {
  export MITIG_SECRETS_DIR=/nonexistent-secrets MITIG_SUBNET=198.51.100.0/28
  docker compose -f docker-compose.mitigated.yaml -f compose.apparmor.yaml -f compose.subnet.yaml -f compose.small-disk.yaml config -q || return 1
  docker compose -f docker-compose.mitigated.yaml -f tests/compose.baseline.yaml config -q
}

mapfile -t scripts < <(find . -name '*.sh' | sort)
check shellcheck shellcheck shellcheck "${scripts[@]}"
check ty ty ty check canary scripts tests
metrics_auth=$(mktemp)
trap 'rm -f "$metrics_auth"' EXIT
chmod 644 "$metrics_auth"
echo "Bearer lint" >"$metrics_auth"
check "haproxy -c (mitigated)" docker docker run --rm "${aa[@]}" -v "$PWD/haproxy/haproxy-mitigated.cfg:/h.cfg:ro" -v "$metrics_auth:/run/secrets/metrics_auth:ro" "$haproxy_image" haproxy -c -f /h.cfg
check "haproxy -c (baseline copy)" docker docker run --rm "${aa[@]}" -e HAPROXY_STATS_PASSWORD=x -v "$PWD/tests/haproxy-baseline.cfg:/h.cfg:ro" "$haproxy_image" haproxy -c -f /h.cfg
check "promtool check rules" docker docker run --rm "${aa[@]}" --entrypoint promtool -v "$PWD/alerts:/r:ro" "$prom_image" check rules /r/rustfs-ha-mitigations.rules.yml
check "promtool test rules" docker docker run --rm "${aa[@]}" --entrypoint promtool -v "$PWD/alerts:/r:ro" "$prom_image" test rules /r/rustfs-ha-mitigations.test.yml
check "docker compose config" docker compose_config

exit "$fail"
