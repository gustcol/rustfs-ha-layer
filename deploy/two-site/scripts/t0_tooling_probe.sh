#!/usr/bin/env bash
# Test 0: which client tools work against this RustFS admin and S3 API.
# Runs the MinIO `mc` client that is installed on host A (if any) against site A
# and records the exact output. Read-mostly; the resync start touches only the
# test bucket. Requires t1_setup.sh a2b.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

out="$RESULTS_LOCAL/t0-mc-probe.txt"
: >"$out"
if ! ra bash -c 'command -v mc >/dev/null'; then
  echo "mc not installed on host A, skipping" | tee -a "$out"
  exit 0
fi
ra bash -c 'mc --version | head -1' | tee -a "$out"
ra bash -c 'mkdir -p mcconf/certs/CAs && cp tls/ca.crt mcconf/certs/CAs/'

mcrun() {
  ra bash -c ". creds/a-root.env && export MC_HOST_a=\"https://\$ACCESS_KEY:\$SECRET_KEY@\$(sed -n 's/^A_ENDPOINT=https:\\/\\///p' etc/endpoints.env)\" && mc --config-dir mcconf $*" 2>&1
}
for c in "ls a" "version info a/$BUCKET" "replicate ls a/$BUCKET" "replicate status a/$BUCKET" \
  "replicate resync status a/$BUCKET" "admin replicate info a" "admin bucket remote ls a/$BUCKET --service replication"; do
  {
    echo "### mc $c"
    mcrun "$c" | cut -c1-400 | head -20 || true
  } | tee -a "$out"
done
ra bash -c 'rm -rf mcconf'
