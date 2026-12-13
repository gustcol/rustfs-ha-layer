#!/usr/bin/env bash
# Test 2: what arrives on B, and in what shape, after a mixed workload on A.
# Requires t1_setup.sh a2b (or both) to have run. Writes under the prefix t2/.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

M=manifests/t2.csv
ra rm -f "$M"
P=(--bucket "$BUCKET" --manifest "$M")
put() { s3 a put "${P[@]}" "$@" | json_get version_id; }

log "sizes: 1 KB, 100 KB, 1 MB, 10 MB single PUT; 100 MB multipart"
put --key t2/size-1KB --size 1024 >/dev/null
put --key t2/size-100KB --size 102400 >/dev/null
put --key t2/size-1MB --size 1048576 >/dev/null
put --key t2/size-10MB --size 10485760 >/dev/null
put --key t2/size-100MB-multipart --size 104857600 --multipart --part-size 16777216 >/dev/null

log "metadata, content type and tags"
put --key "t2/meta.txt" --size 2048 --ctype "text/x-twosite" --meta owner=alice --meta project=alpha >/dev/null
put --key "t2/tagged.txt" --size 2048 --tags "env=prod&team=core" >/dev/null

log "overwrites create versions"
v1=$(put --key t2/versions.txt --data "first")
v2=$(put --key t2/versions.txt --data "second")
v3=$(put --key t2/versions.txt --data "third")
echo "versions.txt: $v1 $v2 $v3"

log "tag update on an existing version (PutObjectTagging)"
vt=$(put --key t2/retag.txt --size 512 --tags "stage=one")
s3 a tagset --bucket "$BUCKET" --key t2/retag.txt --version-id "$vt" stage=two owner=bob >/dev/null

log "delete marker, then permanent delete of one version, then marker removal"
put --key t2/dm.txt --data "will get a delete marker" >/dev/null
s3 a delete --bucket "$BUCKET" --key t2/dm.txt --manifest "$M" | tee "$RESULTS_LOCAL/t2-delete-marker.json"
pv1=$(put --key t2/purge.txt --data "purge-v1")
put --key t2/purge.txt --data "purge-v2" >/dev/null
s3 a delete --bucket "$BUCKET" --key t2/purge.txt --version-id "$pv1" --manifest "$M" >/dev/null
put --key t2/unmark.txt --data "marker will be removed" >/dev/null
mk=$(s3 a delete --bucket "$BUCKET" --key t2/unmark.txt --manifest "$M" | json_get version_id)
s3 a delete --bucket "$BUCKET" --key t2/unmark.txt --version-id "$mk" --manifest "$M" >/dev/null

log "awkward key names"
put --key "t2/dir with spaces/file name.txt" --size 1500 >/dev/null
put --key "t2/ünï/日本語 ключ.txt" --size 1500 >/dev/null
put --key "t2/plus+and&amp=sign.txt" --size 1500 >/dev/null
put --key "t2/percent%20literal.txt" --size 1500 >/dev/null

log "waiting for convergence (poll every 2 s, up to 300 s)"
t0=$SECONDS
last=""
while [ $((SECONDS - t0)) -lt 300 ]; do
  last=$(s3 a compare --bucket "$BUCKET" --prefix t2/ || true)
  if [ "$(echo "$last" | json_get identical)" = True ]; then break; fi
  sleep 2
done
log "converged after about $((SECONDS - t0)) s"

log "full comparison with checksums and tags"
final=$(s3 a compare --bucket "$BUCKET" --prefix t2/ --sha --tags || true)
echo "$final" >"$RESULTS_LOCAL/t2-compare.json"
echo "$final" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("versions on A:", d["src_versions"], " on B:", d["dst_versions"])
print("missing on B:", d["missing_on_dst"])
print("extra on B:", d["extra_on_dst"])
print("field diffs:", json.dumps(d["field_diffs"], ensure_ascii=False))
print("status on A:", d["src_replication_status"], " status on B:", d["dst_replication_status"])
print("identical:", d["identical"])'

log "manifest check against B (every put row: version present, sha256 equal)"
s3 a verify --bucket "$BUCKET" --site b --manifest "$M" --report manifests/t2-verify.json | tee "$RESULTS_LOCAL/t2-verify.json"

log "IAM and bucket settings: does B have what A has? (informational; see iam-sync.py)"
ra python3 scripts/iam-sync.py all plan | tee "$RESULTS_LOCAL/t2-iam-settings-plan.txt" || true
