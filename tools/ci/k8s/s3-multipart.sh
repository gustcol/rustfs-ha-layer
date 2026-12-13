#!/usr/bin/env bash
# Multipart round trip with the AWS CLI, for use inside a cluster (see tools/ci/k8s-kind.sh): a
# 20 MiB object goes up in 8 MiB parts, comes back, and the two copies must be identical.
#
#   ENDPOINT=http://svc:9000 RUSTFS_ACCESS_KEY=... RUSTFS_SECRET_KEY=... s3-multipart.sh BUCKET
set -euo pipefail
: "${ENDPOINT:?set ENDPOINT}" "${RUSTFS_ACCESS_KEY:?set RUSTFS_ACCESS_KEY}" "${RUSTFS_SECRET_KEY:?set RUSTFS_SECRET_KEY}"
bucket="${1:?bucket}"
export AWS_ACCESS_KEY_ID="${RUSTFS_ACCESS_KEY}" AWS_SECRET_ACCESS_KEY="${RUSTFS_SECRET_KEY}" AWS_DEFAULT_REGION="${REGION:-us-east-1}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
aws configure set default.s3.addressing_style path
aws configure set default.s3.multipart_threshold 8MB
aws configure set default.s3.multipart_chunksize 8MB
s3() { aws --endpoint-url "${ENDPOINT}" "$@"; }

head -c 20971520 /dev/urandom >"${work}/big"
s3 s3 mb "s3://${bucket}" >/dev/null 2>&1 || true
s3 s3 cp "${work}/big" "s3://${bucket}/multipart/big" --no-progress
s3 s3 cp "s3://${bucket}/multipart/big" "${work}/back" --no-progress
[[ "$(sha256sum <"${work}/big")" == "$(sha256sum <"${work}/back")" ]] || { echo "FAIL downloaded object differs" >&2; exit 1; }
echo "ok   multipart 20 MiB round trip"
parts="$(s3 s3api head-object --bucket "${bucket}" --key multipart/big --part-number 1 --query PartsCount --output text 2>/dev/null || echo '?')"
echo "ok   object size $(s3 s3api head-object --bucket "${bucket}" --key multipart/big --query ContentLength --output text), parts reported: ${parts}"
s3 s3 rm "s3://${bucket}/multipart/big" --only-show-errors
s3 s3 rb "s3://${bucket}" >/dev/null
echo "multipart test passed against ${ENDPOINT}"
