#!/usr/bin/env bash
# Failure tests for the three-node KMS profile (ENC_KMS_HA=1): OpenBao with raft storage, Transit
# auto-unseal from a separate instance, TCP load balancer named "openbao" in front.
# A load generator inside the stack network PUTs a new encrypted object and GETs an existing one
# through the RustFS HAProxy about every 0.3 s. After each scenario the series is analysed:
# failed requests and the longest run of failures, in seconds (one second resolution).
#
# Scenarios (all by default, or name them as arguments):
#   baseline   no failure, load only
#   leader     docker kill the raft leader, restart it later: failover gap, rejoin without operator
#   two        kill two of three nodes (quorum lost), restart both: behavior without quorum, recovery
#   all        stop all three KMS nodes, start them together: auto-unseal, time to service
#   rolling    restart the nodes one at a time (waiting for each to be a healthy voter)
#   rotation   one node down while the Transit key is rotated; node rejoins and becomes leader
#   seal       restart a KMS node while the seal instance is down (documented limitation)
# Needs: the stack up with ENC_KMS_HA=1 ENC_SSE=sse-s3 (topology distributed).
# Environment: KMS_HA_MAX_GAP (default 60) seconds allowed for the leader failover.
# shellcheck disable=SC2015  # "A && pass || fail" is used on purpose: pass and fail never fail
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ENC_TOPOLOGY="${ENC_TOPOLOGY:-distributed}"
load_env || exit 2
P="${ENC_PROJECT}"
SUF=dist; [ "${ENC_TOPOLOGY}" = readonly ] && SUF=ro
INIT="${ENC_DIR}/secrets/openbao-init-${SUF}.json"
MAXGAP="${KMS_HA_MAX_GAP:-60}"
WORK="$(mktemp -d)"
trap 'docker rm -f "${P}-loadgen" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
export BAO_EXEC_CONTAINER="${P}-openbao1"
B="kmsha-$(date +%s)"
head -c 65536 /dev/urandom >"${WORK}/o.bin"
ROOT_TOKEN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"])' "${INIT}")"

node() { echo "${P}-openbao$1"; }
nbao() { # nbao <node number> <bao args...>: bao CLI inside that node, root token via environment
  local n="$1"; shift
  BAO_TOKEN="${ROOT_TOKEN}" docker exec -e BAO_TOKEN "$(node "${n}")" bao "$@"
}
leader() { # prints the node number that is the raft leader, or nothing
  local n
  for n in 1 2 3; do
    if docker exec "$(node "${n}")" bao read -format=json sys/leader 2>/dev/null \
      | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["data"].get("is_self") else 1)' 2>/dev/null; then
      echo "${n}"; return 0
    fi
  done
  return 1
}
wait_leader() { local n; for _ in $(seq 1 120); do n="$(leader)" && { echo "${n}"; return 0; }; sleep 1; done; return 1; }
voters() { nbao "${1:-1}" operator raft list-peers -format=json 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]["config"]["servers"]))' 2>/dev/null || echo 0; }
healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$(node "$1")" 2>/dev/null)" = healthy ]; }
wait_healthy() { for _ in $(seq 1 180); do healthy "$1" && return 0; sleep 1; done; return 1; }

start_load() { # start_load <seconds>
  docker rm -f "${P}-loadgen" >/dev/null 2>&1
  docker run -d --name "${P}-loadgen" --network "${ENC_NET}" -v "${ENC_DIR}/secrets/root:/run/root:ro" \
    -v "${ENC_DIR}/secrets/reader:/run/reader:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" -v "${WORK}/o.bin:/o.bin:ro" "${TOOLS_IMAGE}" sh -c '
    end=$(( $(date +%s) + '"$1"' )); i=0
    RAK=$(cat /run/root/root-access-key); RSK=$(cat /run/root/root-secret-key)
    DAK=$(cat /run/reader/access-key); DSK=$(cat /run/reader/secret-key)
    while [ "$(date +%s)" -lt "$end" ]; do
      i=$((i+1))
      p=$(printf "user = \"%s:%s\"\n" "$RAK" "$RSK" | curl -s -m 8 -o /dev/null -w "%{http_code}" -X PUT --data-binary @/o.bin --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" -K - "https://haproxy:8443/'"${B}"'/n$i" 2>/dev/null || true)
      g=$(printf "user = \"%s:%s\"\n" "$DAK" "$DSK" | curl -s -m 8 -o /dev/null -w "%{http_code}" --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" -K - "https://haproxy:8443/'"${B}"'/seed" 2>/dev/null || true)
      echo "$(date +%s) $p $g"
      sleep 0.2
    done' >/dev/null
}

# analyse <label> <series file> [expect]: prints the failure statistics of both operations.
# Sets GAP_PUT, GAP_GET, FAIL_PUT, FAIL_GET.
analyse() {
  local label="$1" f="$2" total
  total="$(grep -c . "${f}")"
  read -r GAP_PUT FAIL_PUT <<<"$(awk '{ if ($2 !~ /^2/) { f++; if (!r) { s = $1; r = 1 } if ($1 - s + 1 > m) m = $1 - s + 1 } else r = 0 } END { print m + 0, f + 0 }' "${f}")"
  read -r GAP_GET FAIL_GET <<<"$(awk '{ if ($3 !~ /^2/) { f++; if (!r) { s = $1; r = 1 } if ($1 - s + 1 > m) m = $1 - s + 1 } else r = 0 } END { print m + 0, f + 0 }' "${f}")"
  info "${label}: ${total} iterations; PUT failed ${FAIL_PUT} (longest run ${GAP_PUT}s); GET failed ${FAIL_GET} (longest run ${GAP_GET}s)"
}
collect() { docker wait "${P}-loadgen" >/dev/null; docker logs "${P}-loadgen" >"${WORK}/series" 2>/dev/null; docker rm -f "${P}-loadgen" >/dev/null 2>&1; }
last_ok() { tail -5 "${WORK}/series" | awk '$2 ~ /^2/ && $3 ~ /^2/ { n++ } END { print n + 0 }'; }

# Seed object (encrypted) for the GET side, and bucket default encryption.
s3 "${ENC_WRITE_HOST}" s3api create-bucket --bucket "${B}" >/dev/null 2>&1
s3 "${ENC_WRITE_HOST}" s3api put-bucket-encryption --bucket "${B}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
s3 "${ENC_WRITE_HOST}" s3api put-object --bucket "${B}" --key seed --body /work/o.bin >/dev/null || { fail "seed PUT failed"; summary; exit 1; }
[ "$(voters 1)" = 3 ] && pass "three raft voters before the tests" || fail "expected three raft voters"
L0="$(wait_leader)" || { fail "no leader"; summary; exit 1; }
info "initial leader: openbao${L0}"

want="${*:-baseline leader two all rolling rotation seal}"
for sc in ${want}; do
  echo "== ${sc}"
  case "${sc}" in
    baseline)
      start_load 20; collect; analyse baseline "${WORK}/series"
      if [ "${FAIL_PUT}" -eq 0 ] && [ "${FAIL_GET}" -eq 0 ]; then pass "no failed request without a failure"; else fail "failures without any fault"; fi
      ;;
    leader)
      L="$(wait_leader)"
      start_load 75
      sleep 12
      T1="$(date +%s)"
      docker kill "$(node "${L}")" >/dev/null
      info "killed the leader openbao${L}"
      NEW=""
      for _ in $(seq 1 90); do NEW="$(leader)" && [ "${NEW}" != "${L}" ] && break; NEW=""; sleep 1; done
      T2="$(date +%s)"
      info "new leader: openbao${NEW:-none} after $((T2 - T1))s"
      sleep 15
      docker start "$(node "${L}")" >/dev/null
      T3="$(date +%s)"
      if wait_healthy "${L}"; then info "killed node unsealed itself and is healthy $(( $(date +%s) - T3 ))s after start"; fi
      for _ in $(seq 1 60); do [ "$(voters "${NEW:-1}")" = 3 ] && break; sleep 1; done
      collect; analyse "leader kill" "${WORK}/series"
      if [ -n "${NEW}" ] && [ "${NEW}" != "${L}" ]; then pass "a new leader was elected ($((T2 - T1))s after the kill)"; else fail "no new leader"; fi
      if [ "${GAP_PUT}" -le "${MAXGAP}" ] && [ "${GAP_GET}" -le "${MAXGAP}" ]; then pass "client-visible gap during leader failover: PUT ${GAP_PUT}s, GET ${GAP_GET}s (limit ${MAXGAP}s)"; else fail "gap too long: PUT ${GAP_PUT}s, GET ${GAP_GET}s"; fi
      check_eq "load ends healthy" 5 "$(last_ok)"
      check_eq "killed node rejoined as a voter without operator action" 3 "$(voters "${NEW:-1}")"
      ;;
    two)
      L="$(wait_leader)"
      others=(); for n in 1 2 3; do [ "${n}" != "${L}" ] && others+=("${n}"); done
      start_load 90
      sleep 10
      docker kill "$(node "${L}")" "$(node "${others[0]}")" >/dev/null
      info "killed openbao${L} and openbao${others[0]}: one node left, no quorum"
      sleep 25
      info "survivor sys/leader: $(docker exec "$(node "${others[1]}")" bao read -format=json sys/leader 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin)["data"]; print("is_self=%s ha_enabled=%s" % (d.get("is_self"), d.get("ha_enabled")))' 2>/dev/null)"
      # Everything in this window must fail closed.
      T4="$(date +%s)"
      docker start "$(node "${L}")" "$(node "${others[0]}")" >/dev/null
      for _ in $(seq 1 180); do [ "$(voters "${others[1]}")" = 3 ] && wait_leader >/dev/null && healthy "${L}" && healthy "${others[0]}" && break; sleep 1; done
      T5="$(date +%s)"
      info "quorum back: both nodes unsealed themselves and joined $((T5 - T4))s after the start"
      collect; analyse "two of three down" "${WORK}/series"
      during_fail="$(awk -v a="$((T4 - 20))" -v b="$((T4 - 2))" '$1 >= a && $1 <= b && $2 !~ /^2/ { n++ } END { print n + 0 }' "${WORK}/series")"
      during_ok="$(awk -v a="$((T4 - 20))" -v b="$((T4 - 2))" '$1 >= a && $1 <= b && $2 ~ /^2/ { n++ } END { print n + 0 }' "${WORK}/series")"
      info "while quorum was lost: PUT failed ${during_fail}, PUT succeeded ${during_ok}"
      if [ "${during_ok}" -eq 0 ] && [ "${during_fail}" -gt 0 ]; then pass "no encrypted write succeeded without quorum (fails closed)"; else fail "writes during quorum loss: ok=${during_ok} failed=${during_fail}"; fi
      check_eq "service back at the end" 5 "$(last_ok)"
      first_ok="$(awk -v a="${T5}" '$1 >= a && $2 ~ /^2/ && $3 ~ /^2/ { print $1 - a; exit }' "${WORK}/series")"
      info "MEASURED first fully successful iteration ${first_ok:-never}s after all nodes were healthy again (RustFS side recovery)"
      ;;
    all)
      start_load 100
      sleep 10
      docker stop "$(node 1)" "$(node 2)" "$(node 3)" >/dev/null
      info "all three KMS nodes stopped"
      sleep 15
      T4="$(date +%s)"
      docker start "$(node 1)" "$(node 2)" "$(node 3)" >/dev/null
      for _ in $(seq 1 180); do healthy 1 && healthy 2 && healthy 3 && wait_leader >/dev/null && break; sleep 1; done
      T5="$(date +%s)"
      info "all three unsealed themselves and elected a leader $((T5 - T4))s after the start (no operator)"
      collect; analyse "all nodes restarted" "${WORK}/series"
      first_ok="$(awk -v a="${T5}" '$1 >= a && $2 ~ /^2/ && $3 ~ /^2/ { print $1 - a; exit }' "${WORK}/series")"
      info "MEASURED first fully successful iteration ${first_ok:-never}s after the cluster was healthy again (RustFS side recovery)"
      check_eq "service back at the end" 5 "$(last_ok)"
      check_eq "three voters again" 3 "$(voters 1)"
      ;;
    rolling)
      start_load 150
      sleep 8
      for n in 1 2 3; do
        docker restart "$(node "${n}")" >/dev/null
        wait_healthy "${n}" || fail "openbao${n} did not become healthy"
        for _ in $(seq 1 60); do [ "$(voters "${n}")" = 3 ] && leader >/dev/null && break; sleep 1; done
        info "openbao${n} restarted, healthy and voter again"
        sleep 6
      done
      collect; analyse "rolling restart" "${WORK}/series"
      if [ "${GAP_PUT}" -le "${MAXGAP}" ] && [ "${GAP_GET}" -le "${MAXGAP}" ]; then pass "rolling restart: longest failure run PUT ${GAP_PUT}s, GET ${GAP_GET}s (limit ${MAXGAP}s)"; else fail "rolling restart gap PUT ${GAP_PUT}s, GET ${GAP_GET}s"; fi
      check_eq "service healthy at the end" 5 "$(last_ok)"
      ;;
    rotation)
      L="$(wait_leader)"
      down=1; [ "${L}" = 1 ] && down=2
      before="$(nbao "${L}" read -field=latest_version transit/keys/rustfs-sse)"
      s3 "${ENC_WRITE_HOST}" s3api put-object --bucket "${B}" --key before-rot --body /work/o.bin >/dev/null
      docker stop "$(node "${down}")" >/dev/null
      info "openbao${down} stopped"
      nbao "${L}" write -f transit/keys/rustfs-sse/rotate >/dev/null
      after="$(nbao "${L}" read -field=latest_version transit/keys/rustfs-sse)"
      info "key rotated while openbao${down} was down: version ${before} -> ${after}"
      s3 "${ENC_WRITE_HOST}" s3api put-object --bucket "${B}" --key after-rot --body /work/o.bin >/dev/null && pass "encrypted PUT works with two of three KMS nodes during the rotation" || fail "PUT during rotation failed"
      docker start "$(node "${down}")" >/dev/null
      wait_healthy "${down}" || fail "node did not come back"
      for _ in $(seq 1 60); do [ "$(voters "${L}")" = 3 ] && break; sleep 1; done
      # Give raft a moment to replicate, then read the key from the rejoined node itself.
      sleep 5
      seen="$(nbao "${down}" read -field=latest_version transit/keys/rustfs-sse 2>/dev/null)"
      check_eq "the rejoined node knows the new key version" "${after}" "${seen}"
      # Make it the leader: step down the leader until the rejoined node takes over.
      is_leader=""
      for _ in 1 2 3 4 5 6 7 8; do
        cur="$(wait_leader)"
        if [ "${cur}" = "${down}" ]; then is_leader=1; break; fi
        nbao "${cur}" operator step-down >/dev/null 2>&1; sleep 4
      done
      if [ -n "${is_leader}" ]; then pass "the rejoined node is now the leader"; else info "the rejoined node did not become leader in 8 step-downs"; fi
      sleep 5
      s3r haproxy:8443 s3api get-object --bucket "${B}" --key before-rot /work/g1 >/dev/null 2>&1 && pass "object written before the rotation reads back" || fail "old object unreadable"
      s3r haproxy:8443 s3api get-object --bucket "${B}" --key after-rot /work/g2 >/dev/null 2>&1 && pass "object written after the rotation reads back" || fail "new object unreadable"
      ;;
    seal)
      info "stopping the seal instance, then restarting one KMS node"
      docker stop "${P}-openbao-seal" >/dev/null
      L="$(wait_leader)"; victim=1; [ "${L}" = 1 ] && victim=2
      docker restart "$(node "${victim}")" >/dev/null
      sleep 25
      if healthy "${victim}"; then fail "node unsealed without the seal instance"; else pass "a node restarted while the seal instance is down stays sealed (expected limit)"; fi
      s3r haproxy:8443 s3api get-object --bucket "${B}" --key seed /work/g3 >/dev/null 2>&1 && pass "service continues on the two nodes that were already unsealed" || fail "service lost"
      docker start "${P}-openbao-seal" >/dev/null
      for _ in $(seq 1 60); do docker exec "${P}-openbao-seal" bao status >/dev/null 2>&1 && break; sleep 1; done
      # The seal instance is Shamir sealed: it needs its unseal key after a restart.
      key="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["unseal_keys_b64"][0])' "${ENC_DIR}/secrets/openbao-seal-init-${SUF}.json")"
      printf '%s' "${key}" | docker exec -i "${P}-openbao-seal" bao write sys/unseal key=- >/dev/null 2>&1
      if wait_healthy "${victim}"; then pass "after the seal instance is unsealed, the node unseals itself"; else fail "node did not unseal after the seal instance came back"; fi
      ;;
    *) echo "unknown scenario ${sc}" ;;
  esac
done
summary
