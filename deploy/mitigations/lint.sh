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
  export MITIG_SECRETS_DIR=/nonexistent-secrets MITIG_SUBNET=198.51.100.0/28 MITIG_BACKEND_SUBNET=198.51.100.16/28 MITIG_BACKEND_RANGE=198.51.100.24/29
  docker compose -f docker-compose.mitigated.yaml -f compose.apparmor.yaml -f compose.subnet.yaml -f compose.small-disk.yaml config -q || return 1
  docker compose -f docker-compose.mitigated.yaml -f tests/compose.baseline.yaml config -q
}

# The overlay for the encrypted stack needs that stack's compose file as the base. When the directory is
# next to this one (both under .docker/compose) it is validated together with it.
# shellcheck disable=SC2329,SC2317  # called through check()
compose_config_encrypted() {
  local enc=../encryption
  [ -f "$enc/docker-compose.distributed.yml" ] || { echo "encryption directory not found, skipped"; return 0; }
  export MITIG_SECRETS_DIR=/nonexistent-secrets COMPOSE_PROJECT_NAME=lint ENC_LB_IP=198.51.100.2 ENC_SUBNET=198.51.100.0/28 \
    ENC_EDGE_PORT=1 ENC_EDGE_CPORT=1 ENC_SUFFIX=dist RUSTFS_IMAGE=x HAPROXY_IMAGE=x
  (cd "$enc" && docker compose -f docker-compose.distributed.yml -f ../mitigations/docker-compose.encrypted.yaml config -q)
}

mapfile -t scripts < <(find . -name '*.sh' | sort)
check shellcheck shellcheck shellcheck "${scripts[@]}"
check ty ty ty check canary scripts tests
metrics_auth=$(mktemp)
trap 'rm -f "$metrics_auth"' EXIT
chmod 644 "$metrics_auth"
echo "Bearer lint" >"$metrics_auth"
check "haproxy -c (mitigated)" docker docker run --rm "${aa[@]}" -v "$PWD/haproxy/haproxy-mitigated.cfg:/h.cfg:ro" -v "$metrics_auth:/run/secrets/metrics_auth:ro" "$haproxy_image" haproxy -c -f /h.cfg
# The TLS variant needs the files the encrypted stack mounts: certificate, CA, stats userlist, token file.
# shellcheck disable=SC2329,SC2317  # called through check()
haproxy_tls() {
  local d scheme out=0
  d=$(mktemp -d) || return 1
  chmod 755 "$d"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$d/k.pem" -out "$d/c.pem" \
    -subj /CN=lint -days 1 >/dev/null 2>&1 || return 1
  cat "$d/c.pem" "$d/k.pem" >"$d/haproxy.pem"
  cp "$d/c.pem" "$d/ca.crt"
  printf 'userlist stats_users\n  user admin insecure-password lint\n' >"$d/userlist.cfg"
  echo "Bearer lint" >"$d/metrics_auth"
  chmod 644 "$d"/*
  for scheme in https http; do
    docker run --rm "${aa[@]}" -e ENC_SCHEME="$scheme" -e ENC_TLS_MODE=hybrid -e ENC_MIN_TLS=TLSv1.2 \
      -e ENC_SERVER_CURVES=X25519MLKEM768 -e ENC_SERVER_MIN_TLS=TLSv1.3 \
      -v "$PWD/haproxy/haproxy-mitigated-tls.cfg:/h.cfg:ro" -v "$d:/certs:ro" -v "$d/userlist.cfg:/run/stats/userlist.cfg:ro" \
      -v "$d/metrics_auth:/run/secrets/metrics_auth:ro" "$haproxy_image" haproxy -c -f /h.cfg -f /run/stats/userlist.cfg || out=1
  done
  rm -rf "$d"
  return "$out"
}
check "haproxy -c (TLS variant, https and http)" openssl haproxy_tls
check "haproxy -c (baseline copy)" docker docker run --rm "${aa[@]}" -e HAPROXY_STATS_PASSWORD=x -v "$PWD/tests/haproxy-baseline.cfg:/h.cfg:ro" "$haproxy_image" haproxy -c -f /h.cfg
check "promtool check rules" docker docker run --rm "${aa[@]}" --entrypoint promtool -v "$PWD/alerts:/r:ro" "$prom_image" check rules /r/rustfs-ha-mitigations.rules.yml
# shellcheck disable=SC2329,SC2317  # called through check()
promtool_config() {
  local d
  d=$(mktemp -d) || return 1
  mkdir "$d/rules"
  echo token >"$d/metrics_token"
  chmod -R a+rX "$d"
  docker run --rm "${aa[@]}" --entrypoint promtool -v "$PWD/observability/prometheus-mitigated.yml:/etc/prometheus/prometheus.yml:ro" \
    -v "$d/metrics_token:/etc/prometheus/metrics_token:ro" -v "$d/rules:/etc/prometheus/rules:ro" "$prom_image" \
    check config /etc/prometheus/prometheus.yml
  local rc=$?
  rm -rf "$d"
  return "$rc"
}
check "promtool check config (token scrape)" docker promtool_config
check "promtool test rules" docker docker run --rm "${aa[@]}" --entrypoint promtool -v "$PWD/alerts:/r:ro" "$prom_image" test rules /r/rustfs-ha-mitigations.test.yml
check "docker compose config" docker compose_config
check "docker compose config (encrypted overlay)" docker compose_config_encrypted

exit "$fail"
