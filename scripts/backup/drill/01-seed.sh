#!/usr/bin/env bash
# Step 1: create tenant buckets on the primary and seed about 20,000 objects plus a few
# large ones. Writes a manifest (key, size, sha256, content-type, metadata) per bucket.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"

OBJECTS="${OBJECTS:-20000}"
use_s3 primary
IFS=, read -r -a buckets <<<"$TENANTS"
for b in "${buckets[@]}"; do
  py_run req PUT "/$b" | head -1
done
rm -rf "${MANIFESTS:?}/v0"
timed seed py_run seed --buckets "$TENANTS" --objects "$OBJECTS" --big-mb "${BIG_MB:-100}" --manifest-dir /work/manifests/v0 \
  | tee "$RESULTS/01-seed.json"
du -sh "$MANIFESTS/v0" >&2
