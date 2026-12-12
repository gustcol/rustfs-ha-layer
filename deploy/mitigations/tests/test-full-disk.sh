#!/usr/bin/env bash
# Full-disk behavior and the value of a reserve file, on a stack whose node volumes are small tmpfs
# volumes (compose.small-disk.yaml). For every reserve size: fresh stack, reserve file written on each
# drive, objects written until PUT fails, then what PUT, GET and DELETE do through HAProxy, with the
# reserve still in place and after it is released.
#
#   COMPOSE_FILES="-f docker-compose.mitigated.yaml -f compose.apparmor.yaml -f compose.subnet.yaml -f compose.small-disk.yaml" \
#   MITIG_PROJECT=... MITIG_NETWORK=... MITIG_SECRETS_DIR=... MITIG_SUBNET=... tests/test-full-disk.sh [RESERVE_KIB...]
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
files=${COMPOSE_FILES:?}
project=${MITIG_PROJECT:?}
net=${MITIG_NETWORK:?}
secrets=${MITIG_SECRETS_DIR:?}
sizes=("$@")
[ ${#sizes[@]} -gt 0 ] || sizes=(0 64 256 1024 4096)

# shellcheck disable=SC2086  # COMPOSE_FILES is a list of options on purpose
compose() { (cd "$root" && docker compose $files "$@"); }
tool() { "$here/run-tool.sh" "$net" "$secrets" "$@"; }

df_all() {
  local n
  for n in 0 1 2 3; do
    printf '    node%s: ' "$n"
    docker exec "${project}-node${n}-1" df -k /data | awk 'NR==2 { printf "size %s KiB, used %s KiB, avail %s KiB\n", $2, $3, $4 }'
  done
}

wait_steady() {
  local ok=0 line=
  for _ in $(seq 1 90); do
    line=$(tool ops --prefix steady- 2>&1 || true)
    if [[ $line == "PUT 200"* && $line == *"DELETE 204"* ]]; then
      ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0
    else
      ok=0
    fi
    sleep 2
  done
  echo "not steady: $line" >&2
  return 1
}

for kib in "${sizes[@]}"; do
  echo "=== reserve $kib KiB per drive ==="
  compose down -v >/dev/null 2>&1 || true
  compose up -d >/dev/null 2>&1
  wait_steady
  if [ "$kib" -gt 0 ]; then
    # reserve-space.sh takes MiB; use a direct dd for KiB sizes
    for n in 0 1 2 3; do
      docker run --rm --user 10001:10001 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
        --security-opt apparmor=rustfs-hardening-default --network none --cpus 0.5 --memory 64m --pids-limit 32 \
        -v "${project}-node${n}-data:/data" "${MITIG_TOOLS_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}" \
        sh -c "dd if=/dev/urandom of=/data/.ha-reserve bs=1024 count=$kib 2>/dev/null; sync" >/dev/null
    done
  fi
  echo "  before filling:"; df_all
  echo "  $(tool fill --size 65536 --tag f)"
  sleep 4
  echo "  drives when PUT stopped:"; df_all
  echo "  through HAProxy, reserve in place: $(tool ops --prefix full-)"
  echo "  delete 50 stored objects: $(tool delfill --count 50 --tag f)"
  if [ "$kib" -gt 0 ]; then
    for n in 0 1 2 3; do
      docker run --rm --user 10001:10001 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
        --security-opt apparmor=rustfs-hardening-default --network none --cpus 0.5 --memory 64m --pids-limit 32 \
        -v "${project}-node${n}-data:/data" "${MITIG_TOOLS_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}" \
        sh -c "rm -f /data/.ha-reserve; sync" >/dev/null
    done
    echo "  reserve released:"; df_all
    echo "  delete 50 stored objects: $(tool delfill --count 50 --tag f)"
    sleep 4
    echo "  after the deletes: $(tool ops --prefix freed-)"
    df_all
  fi
done
