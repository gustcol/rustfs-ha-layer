#!/usr/bin/env bash
# (b) Key exchange on the internal hops, proven from a packet capture.
#   read-only topology : HAProxy -> replicas
#   distributed        : HAProxy -> nodes, and node -> node (inter-node RPC and data)
# Method: tcpdump runs inside the network namespace of one side (HAProxy, or node1 while node2
# is restarted so that the nodes open fresh connections to each other) and
# captures TCP port 9000. tshark reads the ServerHello of every TLS connection and prints the
# key_share group the server selected. 0x11ec (4588) is X25519MLKEM768. In TLS 1.3 the
# ServerHello is not encrypted, so the selected group is visible on the wire.
# Expectation depends on the TLS mode the stack runs with (ENC_TLS_MODE, default hybrid):
# hybrid and strict -> every observed hop is X25519MLKEM768; classical -> X25519.
# Usage: ENC_TOPOLOGY=readonly|distributed hop-groups.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
MODE="${ENC_TLS_MODE:-hybrid}"
WANT="X25519MLKEM768"
[ "${MODE}" != classical ] || WANT="X25519"
P="${ENC_PROJECT}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
head -c 12582912 /dev/urandom >"${WORK}/obj.bin"
BUCKET="hop-test"

s3 "${ENC_WRITE_HOST}" s3api create-bucket --bucket "${BUCKET}" >/dev/null 2>&1 || true

drive() { # PUT via the writer (or the cluster) and GET through the edge, several times
  for i in 1 2 3 4 5 6; do
    s3 "${ENC_WRITE_HOST}" s3api put-object --bucket "${BUCKET}" --key "k$i" --body /work/obj.bin >/dev/null 2>&1
    s3r haproxy:8443 s3api get-object --bucket "${BUCKET}" --key "k$i" /work/out.bin >/dev/null 2>&1
  done
}

report() { # report <title> <capture-output> <client-regex> <server-regex>
  local title="$1" lines="$2" cre="$3" sre="$4" sel total bad
  sel="$(grep -E "^(${cre}) -> (${sre}) " <<<"${lines}")"
  total="$(grep -c . <<<"${sel}")"
  if [ -z "${sel}" ]; then fail "${title}: no TLS handshake captured"; return; fi
  bad="$(grep -vc " ${WANT}\$" <<<"${sel}")"
  echo "${sel}" | sort | uniq -c | sed 's/^/      /'
  if [ "${bad}" -eq 0 ]; then pass "${title}: ${total} handshakes, all ${WANT}"; else fail "${title}: ${bad} of ${total} handshakes not ${WANT}"; fi
}

echo "== mode ${MODE}, topology ${ENC_TOPOLOGY}"
if [ "${ENC_TOPOLOGY}" = readonly ]; then
  capture_start "${P}-cap-hop" "${P}-haproxy" 9000 25
  drive
  raw="$(capture_result "${P}-cap-hop")"
  out="$(hello_summary <<<"${raw}")"
  report "HAProxy -> replicas" "${out}" "haproxy|${P}-haproxy" ".*replica[0-3].*"
else
  # Node-to-node connections are long lived, so a quiet capture sees no handshake. Capture in
  # node1's network namespace and restart node2: the peers reconnect to it, and node1 opens a
  # fresh connection to node2 and receives one from it. (Restarting the captured node itself
  # would not work: the container gets a new network namespace.)
  N1="${P}-node1"
  N2="${P}-node2"
  capture_start "${P}-cap-hop" "${N1}" 9000 70
  docker restart "${N2}" >/dev/null
  for _ in $(seq 1 90); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "${N2}")" = healthy ] && break
    sleep 1
  done
  drive
  raw="$(capture_result "${P}-cap-hop")"
  out="$(hello_summary <<<"${raw}")"
  report "HAProxy -> node1" "${out}" ".*haproxy.*" ".*node1.*"
  report "node-to-node (node1 -> node2)" "${out}" ".*node1.*" ".*node2.*"
  report "node-to-node (node2 -> node1)" "${out}" ".*node2.*" ".*node1.*"
fi
if [ "${MODE}" != classical ] && [ "${ENC_BACKEND_STRICT:-1}" = 1 ]; then
  offered="$(awk -F'\t' '$3 == 1 && $1 ~ /haproxy/ { print $4 }' <<<"${raw}" | sort -u | tr '\n' ' ')"
  check_eq "HAProxy offers only X25519MLKEM768 to the nodes (backend hop is hybrid-only)" "0x11ec " "${offered}"
fi
summary
