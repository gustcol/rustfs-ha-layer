#!/usr/bin/env bash
# Test 8: a mass delete on A, what B does with it, and what a restore looks like.
#   phase 1  default rule (delete markers and version deletes replicate)
#   phase 2  a permanent delete of specific versions
#   phase 3  a rule that replicates neither markers nor version deletes
# Requires t1_setup.sh a2b.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=repl-lib.sh
. "$here/repl-lib.sh"

n=${N_OBJECTS:-200}
M1=manifests/t8-a.csv
M3=manifests/t8-c.csv
ra rm -f "$M1" "$M3"

fill_and_wait() { # PREFIX MANIFEST
  s3 a fill --bucket "$BUCKET" --prefix "$1" --n "$n" --sizes 1024,10240,102400 --workers 8 --manifest "$2"
  s3 b watch --bucket "$BUCKET" --prefix "$1" --expect "$n" --timeout 300 --interval 2 >/dev/null
}

log "phase 1: $n objects, replicated to B, then a mass delete on A (DeleteObjects, no version ids)"
fill_and_wait t8/a/ "$M1"
t_del=$(now)
s3 a massdelete --bucket "$BUCKET" --prefix t8/a/ | tee "$RESULTS_LOCAL/t8-massdelete.json"
s3 b watch --bucket "$BUCKET" --prefix t8/a/ --count markers --expect "$n" --timeout 600 --interval 2 \
  >"$RESULTS_LOCAL/t8-markers-on-b.json" || true
python3 - "$RESULTS_LOCAL/t8-markers-on-b.json" "$t_del" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print("delete markers expected on B:", d["expect"], "seen:", d["final"], "seconds from the start of watching to complete:", d["seconds_to_complete"])
print("samples (s, count):", d["samples"][:5], "...", d["samples"][-2:])
PY
log "B after the mass delete: current reads fail, old versions are intact"
s3 b verify --bucket "$BUCKET" --site b --manifest "$M1" --current --head-only | tee "$RESULTS_LOCAL/t8-b-current-after-delete.json" || true
s3 b verify --bucket "$BUCKET" --site b --manifest "$M1" | tee "$RESULTS_LOCAL/t8-b-versions-after-delete.json" || true
s3 a verify --bucket "$BUCKET" --site a --manifest "$M1" | tee "$RESULTS_LOCAL/t8-a-versions-after-delete.json" || true

log "restore: remove the delete markers on A (S3 DELETE with the marker's version id)"
t_restore=$(now)
s3 a undelete --bucket "$BUCKET" --prefix t8/a/ | tee "$RESULTS_LOCAL/t8-undelete.json"
t0=$SECONDS
while [ $((SECONDS - t0)) -lt 300 ]; do
  out=$(s3 b verify --bucket "$BUCKET" --site b --manifest "$M1" --current || true)
  [ "$(echo "$out" | json_get ok)" = "$n" ] && break
  sleep 2
done
python3 -c "import time; print('restore visible on B after %.1f s from the first marker removal started' % (time.time() - $t_restore))" \
  | tee "$RESULTS_LOCAL/t8-restore-seconds.txt"
log "restored content compared with the original checksums, on both sites"
for site in a b; do
  s3 "$site" verify --bucket "$BUCKET" --site "$site" --manifest "$M1" --current | tee "$RESULTS_LOCAL/t8-restored-$site.json" || true
done

log "phase 2: permanent delete of 20 specific versions on A"
ra python3 - <<PY
import csv, json, os, subprocess
home = os.environ["TWOSITE_HOME"]
rows = [r for r in csv.DictReader(open(home + "/manifests/t8-a.csv")) if r["op"] == "put"][:20]
for r in rows:
    subprocess.run(["python3", home + "/scripts/s3tool.py", "delete", "--site", "a", "--bucket", "$BUCKET",
                    "--key", r["key"], "--version-id", r["version_id"]], check=True, capture_output=True)
print("deleted", len(rows), "versions permanently on A")
PY
sleep 20
s3 b verify --bucket "$BUCKET" --site b --manifest "$M1" --head-only --report manifests/t8-b-after-purge.json \
  | tee "$RESULTS_LOCAL/t8-b-after-purge.json" || true

log "phase 3: rule without delete marker and version delete replication"
arn=$(s3 a listtargets --bucket "$BUCKET" | python3 -c 'import json,sys; print(json.load(sys.stdin)["targets"][0]["arn"])')
add_rule a "$BUCKET" "$arn" a-to-b-no-deletes --no-delete-markers --no-version-deletes
fill_and_wait t8/c/ "$M3"
s3 a massdelete --bucket "$BUCKET" --prefix t8/c/ | tee "$RESULTS_LOCAL/t8-massdelete-nodel.json"
sleep 90
log "B after 90 s: current reads of the objects deleted on A"
s3 b verify --bucket "$BUCKET" --site b --manifest "$M3" --current --head-only | tee "$RESULTS_LOCAL/t8-b-nodel-current.json" || true
s3 b versions --bucket "$BUCKET" --prefix t8/c/ --json | python3 -c '
import json, sys
v = json.load(sys.stdin)
print("B versions:", sum(1 for x in v if x["type"] == "Version"), "delete markers:", sum(1 for x in v if x["type"] == "DeleteMarker"))'
log "restoring the default rule"
add_rule a "$BUCKET" "$arn" a-to-b
