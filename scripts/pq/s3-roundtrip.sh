#!/usr/bin/env bash
# (g) Multipart, range GET and CopyObject on encrypted objects. CopyObject of an encrypted
# multipart object was a suspected bug in the old snapshot; it is tested here on 1.0.7.
# For SSE-S3 (bucket default encryption) and SSE-C:
#   - multipart upload of 15 MiB in 3 parts (6 + 6 + 3 MiB)
#   - full GET through the edge, SHA-256 compared
#   - range GETs: first bytes, a range across the part 1/2 boundary, a range inside part 2, a
#     suffix range, a range that spans parts and many 8 KiB blocks
#   - server-side CopyObject within the bucket, to a plain bucket, and (SSE-C) to a new key
#   - the part list and the encrypted ETag are printed for the record
# Usage: ENC_TOPOLOGY=readonly|distributed s3-roundtrip.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
W="${ENC_WRITE_HOST}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
SUF="$(date +%s)"
ENCB="rt-enc-${SUF}"
PLAINB="rt-plain-${SUF}"
SSECB="rt-ssec-${SUF}"
MB=1048576
head -c $((6 * MB)) /dev/urandom >"${WORK}/p1"
head -c $((6 * MB)) /dev/urandom >"${WORK}/p2"
head -c $((3 * MB)) /dev/urandom >"${WORK}/p3"
cat "${WORK}/p1" "${WORK}/p2" "${WORK}/p3" >"${WORK}/full"
head -c 32 /dev/urandom >"${WORK}/k1"
head -c 32 /dev/urandom >"${WORK}/k2"
want="$(sha256_of "${WORK}/full")"

for b in "${ENCB}" "${PLAINB}" "${SSECB}"; do s3 "${W}" s3api create-bucket --bucket "${b}" >/dev/null 2>&1; done
s3 "${W}" s3api put-bucket-encryption --bucket "${ENCB}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null

# multipart <bucket> <key> [sse-c args...]
multipart() {
  local bucket="$1" key="$2"
  shift 2
  local up etag1 etag2 etag3
  up="$(s3 "${W}" s3api create-multipart-upload --bucket "${bucket}" --key "${key}" "$@" --query UploadId --output text)"
  etag1="$(s3 "${W}" s3api upload-part --bucket "${bucket}" --key "${key}" --upload-id "${up}" --part-number 1 --body /work/p1 "$@" --query ETag --output text)"
  etag2="$(s3 "${W}" s3api upload-part --bucket "${bucket}" --key "${key}" --upload-id "${up}" --part-number 2 --body /work/p2 "$@" --query ETag --output text)"
  etag3="$(s3 "${W}" s3api upload-part --bucket "${bucket}" --key "${key}" --upload-id "${up}" --part-number 3 --body /work/p3 "$@" --query ETag --output text)"
  s3 "${W}" s3api complete-multipart-upload --bucket "${bucket}" --key "${key}" --upload-id "${up}" \
    --multipart-upload "{\"Parts\":[{\"ETag\":${etag1},\"PartNumber\":1},{\"ETag\":${etag2},\"PartNumber\":2},{\"ETag\":${etag3},\"PartNumber\":3}]}" \
    --query ETag --output text
}

# range_check <label> <bucket> <key> <first> <last> [sse args...]
range_check() {
  local label="$1" bucket="$2" key="$3" first="$4" last="$5"
  shift 5
  s3r haproxy:8443 s3api get-object --bucket "${bucket}" --key "${key}" --range "bytes=${first}-${last}" "$@" /work/range.out >/dev/null 2>&1
  tail -c +$((first + 1)) "${WORK}/full" | head -c $((last - first + 1)) >"${WORK}/range.want"
  check_eq "${label}" "$(sha256_of "${WORK}/range.want")" "$(sha256_of "${WORK}/range.out" 2>/dev/null)"
  rm -f "${WORK}/range.out"
}

suite() { # suite <label> <bucket> <sse args...>
  local label="$1" bucket="$2"
  shift 2
  local etag
  etag="$(multipart "${bucket}" mp "$@")"
  info "${label}: multipart ETag ${etag}"
  s3r haproxy:8443 s3api get-object --bucket "${bucket}" --key mp "$@" /work/full.out >/dev/null 2>&1
  check_eq "${label}: multipart object, full GET" "${want}" "$(sha256_of "${WORK}/full.out" 2>/dev/null)"
  rm -f "${WORK}/full.out"
  range_check "${label}: range first 100 bytes" "${bucket}" mp 0 99 "$@"
  range_check "${label}: range across the part 1/2 boundary" "${bucket}" mp $((6 * MB - 50)) $((6 * MB + 49)) "$@"
  range_check "${label}: range inside part 2, not 8 KiB aligned" "${bucket}" mp $((7 * MB + 12345)) $((7 * MB + 99999)) "$@"
  range_check "${label}: range spanning parts 1 to 3" "${bucket}" mp 1000000 $((13 * MB)) "$@"
  range_check "${label}: last bytes" "${bucket}" mp $((15 * MB - 100)) $((15 * MB - 1)) "$@"
  local size
  size="$(s3r haproxy:8443 s3api head-object --bucket "${bucket}" --key mp "$@" --query ContentLength --output text 2>/dev/null)"
  check_eq "${label}: ContentLength is the plaintext size" $((15 * MB)) "${size}"
}

echo "== SSE-S3 (bucket default encryption)"
suite "SSE-S3" "${ENCB}"
# CopyObject of the encrypted multipart object.
s3 "${W}" s3api copy-object --bucket "${ENCB}" --key mp-copy --copy-source "${ENCB}/mp" >/dev/null 2>&1
s3r haproxy:8443 s3api get-object --bucket "${ENCB}" --key mp-copy /work/copy.out >/dev/null 2>&1
check_eq "SSE-S3: CopyObject of the multipart object, copy reads back identical" "${want}" "$(sha256_of "${WORK}/copy.out" 2>/dev/null)"
rm -f "${WORK}/copy.out"
hdr="$(s3 "${W}" s3api head-object --bucket "${ENCB}" --key mp-copy --query ServerSideEncryption --output text 2>/dev/null)"
check_eq "SSE-S3: the copy is itself encrypted" AES256 "${hdr}"
s3 "${W}" s3api copy-object --bucket "${PLAINB}" --key mp-copy --copy-source "${ENCB}/mp" >/dev/null 2>&1
s3r haproxy:8443 s3api get-object --bucket "${PLAINB}" --key mp-copy /work/copy2.out >/dev/null 2>&1
check_eq "SSE-S3: CopyObject into a bucket without encryption reads back identical" "${want}" "$(sha256_of "${WORK}/copy2.out" 2>/dev/null)"
rm -f "${WORK}/copy2.out"
s3 "${W}" s3api copy-object --bucket "${ENCB}" --key mp-copy-range --copy-source "${ENCB}/mp" >/dev/null 2>&1
rc="$(s3 "${W}" s3api copy-object --bucket "${ENCB}" --key mp-copy-range --copy-source "${ENCB}/mp" --metadata-directive REPLACE --metadata a=b --query CopyObjectResult.ETag --output text 2>&1 | tail -1)"
info "SSE-S3: self-copy with REPLACE metadata answered: ${rc}"
s3r haproxy:8443 s3api get-object --bucket "${ENCB}" --key mp-copy-range /work/copy3.out >/dev/null 2>&1
check_eq "SSE-S3: metadata-replacing copy reads back identical" "${want}" "$(sha256_of "${WORK}/copy3.out" 2>/dev/null)"
rm -f "${WORK}/copy3.out"

echo "== SSE-C"
suite "SSE-C" "${SSECB}" --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/k1
s3 "${W}" s3api copy-object --bucket "${SSECB}" --key mp-copy --copy-source "${SSECB}/mp" \
  --copy-source-sse-customer-algorithm AES256 --copy-source-sse-customer-key fileb:///work/k1 --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/k2 >/dev/null 2>&1
s3r haproxy:8443 s3api get-object --bucket "${SSECB}" --key mp-copy --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/k2 /work/copy4.out >/dev/null 2>&1
check_eq "SSE-C: CopyObject to a new customer key, reads back identical with the new key" "${want}" "$(sha256_of "${WORK}/copy4.out" 2>/dev/null)"
rm -f "${WORK}/copy4.out"
if s3r haproxy:8443 s3api get-object --bucket "${SSECB}" --key mp-copy --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/k1 /work/copy5.out >/dev/null 2>&1; then
  fail "SSE-C: the copy opens with the OLD key"
else
  pass "SSE-C: the copy does not open with the old key"
fi
summary
