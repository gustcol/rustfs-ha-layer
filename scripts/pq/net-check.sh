#!/usr/bin/env bash
# Network exposure of the stack.
#   Published ports: only the HAProxy edge (and, in the read-only topology, the writer for
#   uploads) unless ENC_DEBUG_PUBLISH=1. OpenBao, the stats page and the monitoring services are
#   not published.
#   Reachability (from inside each container's network namespace):
#     HAProxy cannot reach OpenBao; RustFS nodes can; with ENC_OBS=1 Prometheus cannot reach a
#     node's S3 port or OpenBao, but can reach the collector and the HAProxy exporter; the otlp and mon networks are internal.
# Usage: ENC_TOPOLOGY=readonly|distributed net-check.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
NODE=node0; [ "${ENC_TOPOLOGY}" = readonly ] && NODE=writer

pub="$(docker ps --format '{{.Names}} {{.Ports}}' --filter "name=^${P}-" | awk '/->/ { n = $1; sub("^'"${P}"'-", "", n); print n }' | sort | tr '\n' ' ')"
info "containers with a published port: ${pub}"
want="haproxy "
[ "${ENC_TOPOLOGY}" = readonly ] && want="haproxy writer "
if [ -n "${ENC_DEBUG_PUBLISH:-}" ] && [ "${ENC_DEBUG_PUBLISH}" = 1 ]; then info "ENC_DEBUG_PUBLISH=1: expecting extra published ports"; else check_eq "only the edge (and the writer in the read-only topology) publish a port" "${want}" "${pub}"; fi

# reach <container> <host> <port> -> yes/no, probing from the container's own network namespace
reach() {
  docker run --rm --net "container:${P}-$1" "${TOOLS_IMAGE}" sh -c "nc -z -w 3 $2 $3 >/dev/null 2>&1 && echo yes || echo no" 2>/dev/null | tail -1
}
check_eq "HAProxy cannot reach OpenBao (openbao:8200)" no "$(reach haproxy openbao 8200)"
check_eq "a RustFS node reaches OpenBao (openbao:8200)" yes "$(reach "${NODE}" openbao 8200)"
check_eq "HAProxy reaches the RustFS nodes (${NODE}:9000)" yes "$(reach haproxy "${NODE}" 9000)"
if [ "$(docker inspect -f '{{.State.Running}}' "${P}-prometheus" 2>/dev/null)" = true ]; then
  check_eq "Prometheus reaches the collector (otel-collector:8889)" yes "$(reach prometheus otel-collector 8889)"
  check_eq "Prometheus reaches the HAProxy exporter (haproxy:8405)" yes "$(reach prometheus haproxy 8405)"
  check_eq "Prometheus cannot reach a node's S3 port" no "$(reach prometheus "${NODE}" 9000)"
  check_eq "Prometheus cannot reach OpenBao" no "$(reach prometheus openbao 8200)"
  check_eq "a node reaches the collector (otel-collector:4318)" yes "$(reach "${NODE}" otel-collector 4318)"
  check_eq "Prometheus cannot push to the collector's OTLP receiver (otel-collector:4318)" no "$(reach prometheus otel-collector 4318)"
  check_eq "a node cannot reach the HAProxy exporter (haproxy:8405)" no "$(reach "${NODE}" haproxy 8405)"
  check_eq "network otlp is internal (no route out for the nodes)" true "$(docker network inspect -f '{{.Internal}}' "${P}_otlp" 2>/dev/null)"
  check_eq "network mon is internal" true "$(docker network inspect -f '{{.Internal}}' "${P}_mon" 2>/dev/null)"
fi
# TLS 1.2 on the edge offers AEAD suites only (skipped when the mode refuses TLS 1.2 anyway).
if [ "${ENC_SCHEME:-https}" = https ] && [ "${ENC_TLS_MODE:-hybrid}" != strict ] && [ "${ENC_MIN_TLS:-TLSv1.2}" = TLSv1.2 ]; then
  cbc="$(tools sh -c "echo | openssl s_client -connect haproxy:8443 -servername haproxy -CAfile /certs/ca/ca.crt -tls1_2 -cipher 'ECDHE-RSA-AES128-SHA:ECDHE-RSA-AES256-SHA:ECDHE-ECDSA-AES128-SHA:ECDHE-ECDSA-AES256-SHA:AES128-SHA:AES256-SHA' 2>&1 | grep -c 'Cipher is [A-Z]'" || true)"
  aead="$(tools sh -c "echo | openssl s_client -connect haproxy:8443 -servername haproxy -CAfile /certs/ca/ca.crt -tls1_2 -cipher 'ECDHE+AESGCM:ECDHE+CHACHA20' 2>&1 | grep -c 'Cipher is [A-Z]'" || true)"
  check_eq "edge TLS 1.2: a CBC-only client is refused" 0 "${cbc:-0}"
  check_eq "edge TLS 1.2: an AEAD client is served" 1 "${aead:-0}"
fi
summary
