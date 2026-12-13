#!/usr/bin/env bash
# IAM records at rest. RustFS stores IAM users (with their secret keys), service accounts and
# policies under .rustfs.sys/config/iam on the data drives. They are encrypted only when the server
# has RUSTFS_IAM_MASTER_KEY, which this stack sets through iam-key-entrypoint.sh from
# secrets/iam/iam_master_key. Checks:
#   - the key is in a process environment of every node (the server, or the init that started it) and not in `docker inspect`
#   - the IAM directory of the read-only user exists on a drive (so the search looks in the right place)
#   - neither the user's access key nor any 8-character piece of its secret key is found in any file on
#     the data drives. Pieces, because erasure coding splits a small record across drives and a piece
#     of 8 characters survives that.
#   - after restarting every RustFS container the user still authenticates (the key is read again and
#     the encrypted records decrypt) and the policy still applies (GET works, PUT is denied).
# Usage: ENC_TOPOLOGY=readonly|distributed iam-at-rest.sh   (the stack must be up; restarts the nodes)
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
if [ "${ENC_TOPOLOGY}" = readonly ]; then NODES=(writer replica0 replica1 replica2 replica3); else NODES=(node0 node1 node2 node3); fi
HOLDER="${NODES[0]}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"

AK="$(cat "${ENC_DIR}/secrets/reader/access-key" 2>/dev/null)"
SK="$(cat "${ENC_DIR}/secrets/reader/secret-key" 2>/dev/null)"
[ -n "${AK}" ] && [ ${#SK} -ge 40 ] || { echo "no reader user: run ./stack.sh reader-user" >&2; exit 2; }

env_hits=0; insp_hits=0
KEY="$(cat "${ENC_DIR}/secrets/iam/iam_master_key" 2>/dev/null)"
for n in "${NODES[@]}"; do
  # PID 1 can be an init (tini, with the hardening override) and not the server, so look at every process.
  e="$(docker exec "${P}-${n}" sh -c 'c=0; for p in /proc/[0-9]*; do tr "\0" "\n" <"$p/environ" 2>/dev/null | grep -q "^RUSTFS_IAM_MASTER_KEY=" && c=$((c + 1)); done; echo $c' 2>/dev/null || true)"
  [ "${e:-0}" -ge 1 ] && env_hits=$((env_hits + 1))
  if grep -qF "${KEY}" <<<"$(docker inspect "${P}-${n}")"; then insp_hits=$((insp_hits + 1)); fi
done
check_eq "the IAM master key is in a process of every node" "${#NODES[@]}" "${env_hits}"
check_eq "the IAM master key is in no container's docker inspect" 0 "${insp_hits}"

dirs="$(docker exec "${P}-${HOLDER}" sh -c 'ls -d /data/rustfs*/.rustfs.sys/config/iam/users/* /data/.rustfs.sys/config/iam/users/* 2>/dev/null | grep -c .' || true)"
if [ "${dirs:-0}" -gt 0 ]; then pass "IAM user records exist on the drives of ${HOLDER} (${dirs} directories)"; else fail "no IAM user directory found on ${HOLDER}: the search below would prove nothing"; fi

hits=0
for pat in "${AK}" "${SK:0:8}" "${SK:8:8}" "${SK:16:8}" "${SK:24:8}" "${SK:32:8}" "${SK:40:8}"; do
  for n in "${NODES[@]}"; do
    h="$(docker exec "${P}-${n}" sh -c "grep -rlF '${pat}' /data 2>/dev/null | wc -l" || true)"
    hits=$((hits + ${h:-0}))
  done
done
check_eq "the reader's access key and 8-character pieces of its secret key are on no drive" 0 "${hits}"

echo hello >"${WORK}/o"
s3 "${ENC_WRITE_HOST}" s3api create-bucket --bucket iam-at-rest >/dev/null 2>&1
s3 "${ENC_WRITE_HOST}" s3api put-object --bucket iam-at-rest --key o --body /work/o >/dev/null 2>&1
names=(); for n in "${NODES[@]}"; do names+=("${P}-${n}"); done
docker restart "${names[@]}" >/dev/null
ok=0
for _ in $(seq 1 60); do
  c=0; for x in "${names[@]}"; do [ "$(docker inspect -f '{{.State.Health.Status}}' "${x}" 2>/dev/null)" = healthy ] && c=$((c + 1)); done
  [ "${c}" -eq "${#names[@]}" ] && { ok=1; break; }
  sleep 5
done
if [ "${ok}" = 1 ]; then pass "all nodes healthy after a restart"; else fail "nodes not healthy 5 minutes after a restart"; fi
rm -f "${WORK}/g"
s3r haproxy:8443 s3api get-object --bucket iam-at-rest --key o /work/g >/dev/null 2>&1
check_eq "after the restart the read-only user reads an object" hello "$(cat "${WORK}/g" 2>/dev/null)"
if s3r haproxy:8443 s3api put-object --bucket iam-at-rest --key x --body /work/o >/dev/null 2>&1; then fail "the read-only user could write after the restart"; else pass "the read-only user still cannot write after the restart"; fi
s3 "${ENC_WRITE_HOST}" s3api delete-object --bucket iam-at-rest --key o >/dev/null 2>&1
s3 "${ENC_WRITE_HOST}" s3api delete-bucket --bucket iam-at-rest >/dev/null 2>&1
summary
