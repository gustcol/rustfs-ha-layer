#!/usr/bin/env bash
# Restarts of a single-node (Shamir sealed) OpenBao and what the RustFS nodes do about it.
#   1. Recreate OpenBao (as `docker compose up --force-recreate` would): it comes back sealed.
#      `stack.sh unseal` unseals it from the stored key and encrypted reads work again.
#   2. Stop OpenBao, restart every RustFS node while it is down (they exit at start with a KMS
#      error), start OpenBao again (sealed), and run only `stack.sh unseal`. The nodes must come
#      back on their own through their restart policy, with no manual restart, and serve an
#      encrypted PUT and GET.
#   3. Recreate OpenBao again and run `stack.sh up`: it must unseal before starting anything and
#      finish (up --wait does not hang on a sealed KMS).
# Single-node KMS profile only (ENC_KMS_HA=0), distributed topology recommended.
# Usage: ENC_TOPOLOGY=distributed kms-restart.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
[ "${ENC_KMS_HA:-0}" != 1 ] || { echo "single-node KMS profile only (ENC_KMS_HA=0)" >&2; exit 2; }
P="${ENC_PROJECT}"
OB="${P}-openbao"
W="${ENC_WRITE_HOST}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
B="kms-restart-$(date +%s)"
head -c 65536 /dev/urandom >"${WORK}/o.bin"
want="$(sha256_of "${WORK}/o.bin")"
stack() { (cd "${ENC_DIR}" && ./stack.sh "$@"); }
# bao status exits 2 while sealed, so read its output first and parse it separately.
sealed() {
  local out
  out="$(docker exec "${OB}" bao status -format=json 2>/dev/null || true)"
  python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("sealed",""))' "${out}" 2>/dev/null || echo unknown
}
wait_api() { for _ in $(seq 1 60); do [ "$(sealed)" != unknown ] && return 0; sleep 1; done; return 1; }
nodes() { docker ps -a --format '{{.Names}}' --filter "name=^${P}-(node|writer|replica)" | sort; }
get_code() { # get_code <host> <key>: "<code> <sha12>"
  docker run --rm --network "${ENC_NET}" -v "${ENC_DIR}/secrets/root:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" "${TOOLS_IMAGE}" sh -c '
    umask 077; printf "user = \"%s:%s\"\n" "$(cat /run/secrets/root-access-key)" "$(cat /run/secrets/root-secret-key)" >/tmp/c.cfg
    code=$(curl -s -m 20 -o /tmp/o -w "%{http_code}" --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" -K /tmp/c.cfg "$0://$1:9000/$2/$3")
    echo "$code $(sha256sum /tmp/o | cut -c1-12)"' "${ENC_SCHEME}" "$1" "${B}" "$2"
}
put_code() { # put_code <host> <key>
  docker run --rm --network "${ENC_NET}" -v "${ENC_DIR}/secrets/root:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" -v "${WORK}/o.bin:/body:ro" "${TOOLS_IMAGE}" sh -c '
    umask 077; printf "user = \"%s:%s\"\n" "$(cat /run/secrets/root-access-key)" "$(cat /run/secrets/root-secret-key)" >/tmp/c.cfg
    curl -s -m 40 -o /dev/null -w "%{http_code}" -X PUT --data-binary @/body --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" -K /tmp/c.cfg "$0://$1:9000/$2/$3"' "${ENC_SCHEME}" "$1" "${B}" "$2"
}
wait_get() { # wait_get <host> <key> <limit secs>: seconds until the GET returns the object, or -1
  local t0 t
  t0="$(date +%s)"
  while :; do
    [ "$(get_code "$1" "$2")" = "200 ${want:0:12}" ] && { echo $(( $(date +%s) - t0 )); return 0; }
    t=$(( $(date +%s) - t0 )); [ "${t}" -ge "$3" ] && { echo -1; return 1; }
    sleep 2
  done
}

s3 "${W}" s3api create-bucket --bucket "${B}" >/dev/null
s3 "${W}" s3api put-bucket-encryption --bucket "${B}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
check_eq "encrypted PUT before the test" 200 "$(put_code "${W}" before)"

# 1. Recreate (what `docker compose up --force-recreate` does to it): sealed, then stack.sh unseal.
recreate() { stack compose "${ENC_TOPOLOGY}" up -d --force-recreate --no-deps openbao >/dev/null 2>&1; }
recreate
wait_api || fail "OpenBao API did not come back after the recreate"
check_eq "after a recreate OpenBao is sealed" True "$(sealed)"
t0="$(date +%s)"
stack unseal "${ENC_TOPOLOGY}" >"${WORK}/unseal.log" 2>&1 || { fail "stack.sh unseal failed"; sed 's/^/      /' "${WORK}/unseal.log"; }
check_eq "stack.sh unseal unseals it" False "$(sealed)"
s="$(wait_get "${W}" before 120)"
if [ "${s}" -ge 0 ]; then pass "encrypted GET works again ${s}s after the unseal step ($(( $(date +%s) - t0 ))s in total)"; else fail "encrypted GET did not recover within 120s"; fi

# 2. Nodes restarted while the KMS is down; KMS back sealed; only stack.sh unseal.
docker stop "${OB}" >/dev/null
mapfile -t NODES < <(nodes)
docker restart "${NODES[@]}" >/dev/null 2>&1
sleep 20
crashed=0
for n in "${NODES[@]}"; do
  rc="$(docker inspect -f '{{.RestartCount}}' "${n}")"
  st="$(docker inspect -f '{{.State.Status}}' "${n}")"
  info "${n}: status ${st}, restart count ${rc}"
  grep -q 'FATAL' <<<"$(docker logs --since 30s "${n}" 2>&1)" && crashed=$((crashed + 1))
done
info "nodes that logged a FATAL start error while the KMS was down: ${crashed} of ${#NODES[@]}"
docker start "${OB}" >/dev/null
wait_api || fail "OpenBao API did not come back"
check_eq "OpenBao is sealed after its restart" True "$(sealed)"
t0="$(date +%s)"
stack unseal "${ENC_TOPOLOGY}" >/dev/null 2>&1 || fail "stack.sh unseal failed"
healthy=0
for _ in $(seq 1 90); do
  healthy=0
  for n in "${NODES[@]}"; do [ "$(docker inspect -f '{{.State.Health.Status}}' "${n}" 2>/dev/null)" = healthy ] && healthy=$((healthy + 1)); done
  [ "${healthy}" -eq "${#NODES[@]}" ] && break
  sleep 2
done
check_eq "every node healthy again after stack.sh unseal, no manual node restart" "${#NODES[@]}" "${healthy}"
info "time from the unseal step to all nodes healthy: $(( $(date +%s) - t0 ))s"
check_eq "encrypted PUT after recovery" 200 "$(put_code "${W}" after)"
s="$(wait_get "${W}" after 60)"
if [ "${s}" -ge 0 ]; then pass "encrypted GET after recovery"; else fail "encrypted GET after recovery"; fi

# 3. Recreate again, then stack.sh up: unseals first, finishes.
recreate
wait_api || true
check_eq "after another recreate OpenBao is sealed" True "$(sealed)"
t0="$(date +%s)"
if timeout 600 bash -c "cd '${ENC_DIR}' && ./stack.sh up '${ENC_TOPOLOGY}'" >"${WORK}/up.log" 2>&1; then
  pass "stack.sh up finishes with a sealed KMS ($(( $(date +%s) - t0 ))s), it unseals before starting the nodes"
else
  fail "stack.sh up did not finish"; tail -5 "${WORK}/up.log" | sed 's/^/      /'
fi
check_eq "OpenBao unsealed after up" False "$(sealed)"
s="$(wait_get "${W}" before 120)"
if [ "${s}" -ge 0 ]; then pass "object written before all restarts reads back"; else fail "object written before all restarts does not read back"; fi
summary
