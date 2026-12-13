#!/usr/bin/env bash
# Small S3 requests in a loop, for use inside a cluster (see tools/ci/k8s-kind.sh). Each request
# prints one line, "MILLISECONDS METHOD HTTP_CODE" (000 means no answer within the time limit),
# so the caller can count errors and measure the longest gap between two good answers.
#
#   ENDPOINT=http://svc:9000 RUSTFS_ACCESS_KEY=... RUSTFS_SECRET_KEY=... s3-load.sh BUCKET SECONDS
set -uo pipefail
endpoint="${ENDPOINT:?set ENDPOINT}"
region="${REGION:-us-east-1}"
: "${RUSTFS_ACCESS_KEY:?set RUSTFS_ACCESS_KEY}" "${RUSTFS_SECRET_KEY:?set RUSTFS_SECRET_KEY}"
bucket="${1:?bucket}" secs="${2:?seconds}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
head -c 65536 /dev/urandom >"${work}/payload"
sum="$(sha256sum "${work}/payload" | cut -d' ' -f1)"

req() { # req METHOD PATH [curl args...] ; prints the HTTP status
  local method="$1" path="$2"; shift 2
  printf 'user = "%s:%s"\n' "${RUSTFS_ACCESS_KEY}" "${RUSTFS_SECRET_KEY}" |
    curl -sS -K - --aws-sigv4 "aws:amz:${region}:s3" -X "${method}" --connect-timeout 2 --max-time 5 \
      -o /dev/null -w '%{http_code}' "$@" "${endpoint}${path}" 2>/dev/null || true
}

# The bucket may already exist (409) or the first answer may be an error while the cluster is
# busy: retry the create for a short time.
for _ in $(seq 1 30); do
  code="$(req PUT "/${bucket}")"
  [[ "${code}" == 200 || "${code}" == 409 ]] && break
  sleep 1
done

end=$(( $(date +%s) + secs ))
i=0
while (( $(date +%s) < end )); do
  key="/${bucket}/load/obj-$((i % 16))"
  code="$(req PUT "${key}" -H "x-amz-content-sha256: ${sum}" --data-binary "@${work}/payload")"
  echo "$(date +%s%3N) PUT ${code}"
  code="$(req GET "${key}")"
  echo "$(date +%s%3N) GET ${code}"
  i=$((i + 1))
  sleep 0.2
done
echo "done ${i}"
