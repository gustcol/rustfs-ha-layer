#!/usr/bin/env bash
# Test 11: replication of encrypted objects (SSE-S3, SSE-KMS with a separate KMS per
# site, SSE-C). Needs the KMS overlays running
# (server/kms-setup.sh on both servers) and t1_setup.sh a2b (for the destination user).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=repl-lib.sh
. "$here/repl-lib.sh"

sb="$BUCKET-sse"

log "SSE: bucket pair, target, rule; default encryption (aws:kms, key of site A) on A's bucket only"
reset_bucket a "$sb"
reset_bucket b "$sb"
wire a b "$sb"
s3 a raw PUT "/$sb?encryption" --json '<ServerSideEncryptionConfiguration><Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>aws:kms</SSEAlgorithm><KMSMasterKeyID>site-key-a</KMSMasterKeyID></ApplyServerSideEncryptionByDefault></Rule></ServerSideEncryptionConfiguration>' --status-only
log "SSE matrix (A -> B)"
ra python3 scripts/sse_test.py "$sb" site-key-a | tee "$RESULTS_LOCAL/t11-sse-matrix.jsonl"

log "SSE with the KMS of site B paused (docker pause), then resumed"
rb docker pause rustfsha-twosite-bao-b >/dev/null
ra python3 scripts/sse_test.py "$sb" site-key-a paused | tee "$RESULTS_LOCAL/t11-sse-kms-b-paused.jsonl"
rb docker unpause rustfsha-twosite-bao-b >/dev/null
sleep 150
log "state of the paused-run objects 150 s after the KMS of B returned"
{ ra python3 scripts/s3tool.py compare --bucket "$sb" --prefix sse/ || true; } | tee "$RESULTS_LOCAL/t11-sse-after-resume.json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("A versions", d["src_versions"], "B versions", d["dst_versions"], "missing on B", len(d["missing_on_dst"]), "status on A", d["src_replication_status"])'

