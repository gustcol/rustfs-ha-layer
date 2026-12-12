#!/usr/bin/env bash
# S3 smoke test through an endpoint (normally HAProxy): create a bucket, put an object, read it
# back and compare, list, delete. Uses curl's SigV4 signing, so it needs curl 7.75 or newer.
#
#   ENDPOINT=http://127.0.0.1:8090 RUSTFS_ACCESS_KEY=... RUSTFS_SECRET_KEY=... tools/ci/s3-smoke.sh
set -euo pipefail
endpoint="${ENDPOINT:-http://127.0.0.1:8090}"
region="${REGION:-us-east-1}"
: "${RUSTFS_ACCESS_KEY:?set RUSTFS_ACCESS_KEY}" "${RUSTFS_SECRET_KEY:?set RUSTFS_SECRET_KEY}"
bucket="smoke-$(date +%s)-${RANDOM}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

s3() { # s3 METHOD PATH [curl args...] ; prints the HTTP status
  local method="$1" path="$2"; shift 2
  # Credentials go through a config file on stdin, not the command line.
  printf 'user = "%s:%s"\n' "${RUSTFS_ACCESS_KEY}" "${RUSTFS_SECRET_KEY}" |
    curl -sS -K - --aws-sigv4 "aws:amz:${region}:s3" -X "${method}" \
      -o "${work}/body" -w '%{http_code}' "$@" "${endpoint}${path}"
}

expect() { # expect WANT GOT WHAT
  if [[ "$2" == "$1" ]]; then echo "ok   $3 ($2)"; else echo "FAIL $3: HTTP $2, expected $1" >&2; cat "${work}/body" >&2 || true; exit 1; fi
}

head -c 1048576 /dev/urandom >"${work}/object"
want="$(sha256sum "${work}/object" | cut -d' ' -f1)"

expect 200 "$(s3 PUT "/${bucket}")" "create bucket"
expect 200 "$(s3 PUT "/${bucket}/dir/object.bin" -H "x-amz-content-sha256: ${want}" --data-binary "@${work}/object")" "put 1 MiB object"
expect 200 "$(s3 GET "/${bucket}/dir/object.bin")" "get object"
got="$(sha256sum "${work}/body" | cut -d' ' -f1)"
if [[ "${got}" == "${want}" ]]; then echo "ok   content matches"; else echo "FAIL content differs" >&2; exit 1; fi
expect 200 "$(s3 GET "/${bucket}?list-type=2")" "list objects"
grep -q 'dir/object.bin' "${work}/body" || { echo "FAIL object missing from listing" >&2; exit 1; }
expect 204 "$(s3 DELETE "/${bucket}/dir/object.bin")" "delete object"
expect 204 "$(s3 DELETE "/${bucket}")" "delete bucket"
echo "s3 smoke test passed against ${endpoint}"
