#!/usr/bin/env bash
# (c) Ciphertext on disk. Objects made of a repeated random marker are written
#   - to a bucket without encryption (control: the marker MUST be found on disk, otherwise the
#     search proves nothing),
#   - to a bucket with default encryption AES256 (SSE-S3 through OpenBao Transit),
#   - with SSE-C (customer key in the request).
# Each size is written twice: 4 MiB (stored as part files) and 120 bytes (small enough to be
# stored inline in xl.meta). The marker is 6 bytes so that it survives being split across
# erasure-coding shards (a shard of a 120 byte object is still longer than 11 bytes).
# Then grep -rF runs over the whole data directory of every data container, including
# .rustfs.sys. The encrypted copies must give zero hits, the control must give hits.
# Needs the stack to be running with ENC_SSE=sse-s3.
# Usage: ENC_TOPOLOGY=readonly|distributed at-rest.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
if [ "${ENC_TOPOLOGY}" = readonly ]; then HOLDERS=(writer); else HOLDERS=(node0 node1 node2 node3); fi
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"

TOKEN="$(LC_ALL=C tr -dc "[:upper:]" </dev/urandom | head -c 6)"
python3 - "${TOKEN}" "${WORK}" <<'PY'
import sys
t, w = sys.argv[1], sys.argv[2]
open(f"{w}/big.bin", "wb").write((t * (4 * 1024 * 1024 // len(t) + 1))[: 4 * 1024 * 1024].encode())
open(f"{w}/small.bin", "wb").write((t * 30)[:120].encode())
PY
head -c 32 /dev/urandom >"${WORK}/ssec.key"

SUF="$(date +%s)"
PLAIN="plain-${SUF}"
ENC="enc-${SUF}"
SSEC="ssec-${SUF}"
W="${ENC_WRITE_HOST}"
for b in "${PLAIN}" "${ENC}" "${SSEC}"; do s3 "${W}" s3api create-bucket --bucket "${b}" >/dev/null 2>&1; done
s3 "${W}" s3api put-bucket-encryption --bucket "${ENC}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null

for n in big small; do
  s3 "${W}" s3api put-object --bucket "${PLAIN}" --key "${n}" --body "/work/${n}.bin" >/dev/null || fail "PUT ${n} to the control bucket failed"
  s3 "${W}" s3api put-object --bucket "${ENC}" --key "${n}" --body "/work/${n}.bin" >/dev/null || fail "PUT ${n} with SSE-S3 failed"
  s3 "${W}" s3api put-object --bucket "${SSEC}" --key "${n}" --body "/work/${n}.bin" \
    --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/ssec.key >/dev/null || fail "PUT ${n} with SSE-C failed"
done

hdr_plain="$(s3 "${W}" s3api head-object --bucket "${PLAIN}" --key small | grep -c ServerSideEncryption || true)"
check_eq "control bucket objects carry no server-side encryption header" 0 "${hdr_plain}"
hdr_enc="$(s3 "${W}" s3api head-object --bucket "${ENC}" --key small | sed -n 's/.*"ServerSideEncryption": "\(.*\)".*/\1/p')"
check_eq "default-encrypted object reports ServerSideEncryption" AES256 "${hdr_enc}"

hits() { # hits <bucket> <object>: number of files under that object's path holding the marker, all holders
  local total=0 c n
  for c in "${HOLDERS[@]}"; do
    # Single-drive layout is /data/<bucket>/<object>; the cluster layout is /data/rustfsN/<bucket>/<object>.
    n="$(docker exec "${P}-${c}" sh -c "grep -rlF '${TOKEN}' /data/$1/$2 /data/rustfs*/$1/$2 2>/dev/null | wc -l")"
    total=$((total + n))
  done
  echo "${total}"
}
anywhere() { # marker anywhere in the data dir (includes .rustfs.sys), per holder summed
  local total=0 c n
  for c in "${HOLDERS[@]}"; do
    n="$(docker exec "${P}-${c}" sh -c "grep -rlF '${TOKEN}' /data 2>/dev/null | grep -v '/${PLAIN}/' | wc -l")"
    total=$((total + n))
  done
  echo "${total}"
}

for n in big small; do
  h="$(hits "${PLAIN}" "${n}")"
  if [ "${h}" -gt 0 ]; then pass "control ${n} object: marker found on disk in ${h} file(s) (the search can see plaintext)"; else fail "control ${n} object: marker NOT found, the test cannot prove anything"; fi
done
inline="$(docker exec "${P}-${HOLDERS[0]}" sh -c "grep -rlF '${TOKEN}' /data/${PLAIN}/small /data/rustfs*/${PLAIN}/small 2>/dev/null | head -3 | tr '\\n' ' '")"
info "control small object hit in: ${inline}"
for n in big small; do
  check_eq "SSE-S3 ${n} object: marker files on disk" 0 "$(hits "${ENC}" "${n}")"
  check_eq "SSE-C ${n} object: marker files on disk" 0 "$(hits "${SSEC}" "${n}")"
done
check_eq "marker anywhere else in the data directories (encrypted objects, .rustfs.sys, tmp, trash), outside the control bucket" 0 "$(anywhere)"

# Round trip, so a missing marker is not just a lost object.
for n in big small; do
  s3r haproxy:8443 s3api get-object --bucket "${ENC}" --key "${n}" "/work/out-enc-${n}" >/dev/null 2>&1
  check_eq "SSE-S3 ${n} reads back identical through the edge" "$(sha256_of "${WORK}/${n}.bin")" "$(sha256_of "${WORK}/out-enc-${n}" 2>/dev/null)"
  s3r haproxy:8443 s3api get-object --bucket "${SSEC}" --key "${n}" --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/ssec.key "/work/out-ssec-${n}" >/dev/null 2>&1
  check_eq "SSE-C ${n} reads back identical through the edge" "$(sha256_of "${WORK}/${n}.bin")" "$(sha256_of "${WORK}/out-ssec-${n}" 2>/dev/null)"
done
if s3r haproxy:8443 s3api get-object --bucket "${SSEC}" --key small "/work/nokey" >/dev/null 2>&1; then
  fail "SSE-C object readable without the key"
else
  pass "SSE-C object refused without the key"
fi
summary
