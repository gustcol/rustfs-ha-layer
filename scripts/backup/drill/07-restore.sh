#!/usr/bin/env bash
# Step 7: timed restore drills, each verified against the manifest by the independent client.
#  a single object, b one tenant prefix, c full buckets into an empty server,
#  d point in time (state before the incremental run), e restore from the plain directory target.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
rst="$here/run-restore.sh"
out="$RESULTS/07-restore.tsv"
[ -s "$out" ] || printf 'drill\tobjects\tbytes\twall_s\trclone_s\tverify_exit\n' > "$out"
IFS=, read -r -a buckets <<<"$TENANTS"
BASE_RUN="${BASE_RUN:-full-counted}"
ONLY="${ONLY:-abcde}"   # run a subset of the drills, e.g. ONLY=b   # the backup run whose state equals manifest v0

pick_key() { # bucket manifest-dir -> a key from the middle of the manifest
  python3 - "$MANIFESTS/$2/$1.jsonl" <<'PY'
import json, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
print(json.loads(lines[len(lines) // 2])["key"])
PY
}

# record LABEL RESTORE_ID WALL VERIFY_EXIT OBJECTS BYTES
record() {
  local label="$1" id="$2" wall="$3" vrc="$4" n="$5" bytes="$6" rs=0
  for f in "$WORK_DIR/restore-logs/$id"/restore*.log; do
    [ -f "$f" ] || continue
    rs="$(awk -v a="$rs" -v b="$(stat_num_file "$f" elapsedTime)" 'BEGIN{printf "%.2f", a+b}')"
  done
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$n" "$bytes" "$wall" "$rs" "$vrc" >> "$out"
}

empty_restore() { for b in "${buckets[@]}"; do purge_bucket restore "$b"; done; }

# vsum FILE : "checked bytes" from an s3lite verify json
vsum() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["checked"], d["bytes"])' "$1"; }

if [[ "$ONLY" == *a* ]]; then
log "7a: single object"
empty_restore
key="$(pick_key tenant-a v1)"
t0="$(now_s)"
RESTORE_ID=r7a "$rst" --bucket tenant-a --object "$key" || true
wall="$(elapsed_since "$t0")"
vrc=0; use_s3 restore
py_run verify --manifest-dir /work/manifests/v1 --bucket tenant-a --prefix "$key" --ignore-extra "" > "$RESULTS/07a-verify.json" || vrc=$?
read -r n bytes < <(vsum "$RESULTS/07a-verify.json")
record "a-single-object" r7a "$wall" "$vrc" "$n" "$bytes"
fi

if [[ "$ONLY" == *b* ]]; then
log "7b: one tenant prefix (tenant-b/Relatórios/)"
[[ "$ONLY" == *a* ]] || empty_restore
t0="$(now_s)"
RESTORE_ID=r7b "$rst" --bucket tenant-b --prefix "tenant-b/Relatórios/" || true
wall="$(elapsed_since "$t0")"
vrc=0; use_s3 restore
py_run verify --manifest-dir /work/manifests/v1 --bucket tenant-b --prefix "tenant-b/Relatórios/" > "$RESULTS/07b-verify.json" || vrc=$?
read -r n bytes < <(vsum "$RESULTS/07b-verify.json")
record "b-prefix" r7b "$wall" "$vrc" "$n" "$bytes"
fi

if [[ "$ONLY" == *c* ]]; then
log "7c: full restore of all buckets into an empty server"
empty_restore
t0="$(now_s)"
for b in "${buckets[@]}"; do RESTORE_ID="r7c-$b" "$rst" --bucket "$b" || true; done
wall="$(elapsed_since "$t0")"
vrc=0; use_s3 restore
py_run verify --manifest-dir /work/manifests/v1 > "$RESULTS/07c-verify.json" || vrc=$?
read -r n bytes < <(vsum "$RESULTS/07c-verify.json")
rs=0
for b in "${buckets[@]}"; do rs="$(awk -v a="$rs" -v b="$(stat_num_file "$WORK_DIR/restore-logs/r7c-$b/restore.log" elapsedTime)" 'BEGIN{printf "%.2f", a+b}')"; done
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "c-full-all-buckets" "$n" "$bytes" "$wall" "$rs" "$vrc" >> "$out"
fi

if [[ "$ONLY" == *d* ]]; then
log "7d: point in time, state after backup run $BASE_RUN (manifest v0), restored into an empty server"
empty_restore
t0="$(now_s)"
for b in "${buckets[@]}"; do RESTORE_ID="r7d-$b" "$rst" --bucket "$b" --at "$BASE_RUN" || true; done
wall="$(elapsed_since "$t0")"
vrc=0; use_s3 restore
py_run verify --manifest-dir /work/manifests/v0 > "$RESULTS/07d-verify.json" || vrc=$?
read -r n bytes < <(vsum "$RESULTS/07d-verify.json")
rs=0
for b in "${buckets[@]}"; do for f in "$WORK_DIR/restore-logs/r7d-$b"/restore*.log; do rs="$(awk -v a="$rs" -v b="$(stat_num_file "$f" elapsedTime)" 'BEGIN{printf "%.2f", a+b}')"; done; done
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "d-point-in-time-all" "$n" "$bytes" "$wall" "$rs" "$vrc" >> "$out"
fi
cat "$out" >&2

if [[ "$ONLY" == *e* ]]; then
  log "7e: restore from the plain directory target (bytes only)"
  # Bring the directory target to manifest v1 first (it holds v0 from the full run), then restore tenant-d.
  BUCKETS="$TENANTS" DST_TYPE=local RUN_ID=inc1-fs VERIFY=none timed backup-fs-incremental "$here/run-backup.sh" || true
  cp "$WORK_DIR/backup-logs/inc1-fs/summary.tsv" "$RESULTS/07e-inc1-fs.tsv"
  purge_bucket restore tenant-d
  t0="$(now_s)"
  FROM_TYPE=local RESTORE_ID=r7e "$rst" --bucket tenant-d || true
  wall="$(elapsed_since "$t0")"
  vrc=0; use_s3 restore
  py_run verify --manifest-dir /work/manifests/v1 --bucket tenant-d --no-meta > "$RESULTS/07e-verify-bytes.json" || vrc=$?
  read -r n bytes < <(vsum "$RESULTS/07e-verify-bytes.json")
  record "e-from-directory-tenant-d" r7e "$wall" "$vrc" "$n" "$bytes"
  vrc=0
  py_run verify --manifest-dir /work/manifests/v1 --bucket tenant-d > "$RESULTS/07e-verify-meta.json" || vrc=$?
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("metadata check on directory restore: problems=%d of %d; sample: %s" % (d["problems"], d["checked"], d["sample"][:2]))' "$RESULTS/07e-verify-meta.json" >&2
  log "7e point in time from the directory target (state after run full-fs, manifest v0)"
  purge_bucket restore tenant-d
  t0="$(now_s)"
  FROM_TYPE=local RESTORE_ID=r7e2 "$rst" --bucket tenant-d --at full-fs || true
  wall="$(elapsed_since "$t0")"
  vrc=0
  py_run verify --manifest-dir /work/manifests/v0 --bucket tenant-d --no-meta > "$RESULTS/07e2-verify-bytes.json" || vrc=$?
  read -r n bytes < <(vsum "$RESULTS/07e2-verify-bytes.json")
  record "e2-point-in-time-from-directory" r7e2 "$wall" "$vrc" "$n" "$bytes"
  cat "$out" >&2
fi
