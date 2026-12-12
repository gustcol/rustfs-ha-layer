#!/usr/bin/env bash
# Monitoring switch (ENC_OBS=1): metrics from the nodes and from HAProxy reach Prometheus, and the
# HAProxy server alert fires when a node is stopped.
#   - Prometheus targets: job rustfs (collector) and job haproxy are up
#   - rustfs_* metrics arrive after some traffic; haproxy_backend_status exists for the backend
#     name the alert rules match (rustfs_distributed or rustfs_readonly)
#   - with alert rules mounted (ENC_OBS_RULES_DIR): stop one node, wait for HAProxyServerDown
#     (rule "for: 2m") to reach state firing, start the node again
# Usage: ENC_TOPOLOGY=readonly|distributed ENC_OBS=1 obs-check.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
BACKEND=rustfs_distributed; VICTIM=node3
[ "${ENC_TOPOLOGY}" = distributed ] || { BACKEND=rustfs_readonly; VICTIM=replica3; }
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
MON="${P}_mon"
prom() { docker run --rm --network "${MON}" "${TOOLS_IMAGE}" curl -s "http://prometheus:9090$1"; }
pq() { prom "/api/v1/query?query=$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' "$1")"; }
nres() { python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]["result"]))' 2>/dev/null || echo 0; }

head -c 100000 /dev/urandom >"${WORK}/o"
s3 "${ENC_WRITE_HOST}" s3api create-bucket --bucket obs-check >/dev/null 2>&1
for i in 1 2 3 4 5 6; do s3 "${ENC_WRITE_HOST}" s3api put-object --bucket obs-check --key "o$i" --body /work/o >/dev/null 2>&1; s3r haproxy:8443 s3api get-object --bucket obs-check --key "o$i" /work/g >/dev/null 2>&1; done
sleep 15
check_eq "Prometheus target job=haproxy is up" 1 "$(pq 'up{job="haproxy"} == 1' | nres)"
check_eq "Prometheus target job=rustfs (collector) is up" 1 "$(pq 'up{job="rustfs"} == 1' | nres)"
n="$(pq 'count({__name__=~"rustfs_.*"})' | python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(int(float(r[0]["value"][1])) if r else 0)' 2>/dev/null || echo 0)"
if [ "${n}" -gt 0 ]; then pass "rustfs_* metric series arrive from the nodes (${n} series)"; else fail "no rustfs_* series in Prometheus"; fi
nb="$(pq "haproxy_backend_status{proxy=\"${BACKEND}\"}" | nres)"
if [ "${nb}" -gt 0 ]; then pass "haproxy_backend_status exists for backend ${BACKEND}, the name the alert rules match"; else fail "no haproxy_backend_status for ${BACKEND}"; fi

rules="$(prom "/api/v1/rules" | python3 -c 'import json,sys; print(sum(len(g["rules"]) for g in json.load(sys.stdin)["data"]["groups"]))' 2>/dev/null || echo 0)"
if [ "${rules}" -eq 0 ]; then
  info "no alert rules loaded (ENC_OBS_RULES_DIR not set): alert test skipped"
else
  info "${rules} rules loaded"
  docker stop "${P}-${VICTIM}" >/dev/null
  info "${VICTIM} stopped; waiting for HAProxyServerDown (for: 2m)"
  fired=""
  for _ in $(seq 1 60); do
    st="$(prom "/api/v1/alerts" | python3 -c 'import json,sys; print(",".join(a["labels"]["alertname"]+":"+a["state"] for a in json.load(sys.stdin)["data"]["alerts"]))' 2>/dev/null)"
    case "${st}" in *HAProxyServerDown:firing*) fired=1; break ;; esac
    sleep 5
  done
  if [ -n "${fired}" ]; then pass "alert HAProxyServerDown is firing after ${VICTIM} was stopped"; else fail "alert did not fire in 5 minutes (alerts: ${st:-none})"; fi
  docker start "${P}-${VICTIM}" >/dev/null
fi
summary
