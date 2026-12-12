#!/usr/bin/env bash
# Small backup drill for CI, self-contained: it starts its own instances, creates every bucket,
# manifest and directory it uses, and removes nothing it did not create. Run by
# tools/ci/integration.sh backup, which passes DRILL_DIR (an empty directory) and BK (the copy
# of scripts/backup the drill runs from).
#
#   1  start primary, target and restore instances (restore stays empty until step 7)
#   2  seed about OBJECTS small objects plus four 12 MiB multipart ones in two buckets,
#      with a manifest of key, size, SHA-256, content type and metadata
#   3  full backup of every bucket, then an independent client (own SigV4 code, shares nothing with
#      rclone) lists the target, downloads every object and compares SHA-256 and metadata
#   4  change 5% of the objects, delete 5%, add 5%; incremental backup; independent check again
#   5  delete guard on a throwaway bucket: a mass delete on the source must be refused (exit 3),
#      the repository must stay as it was, and the same run with ALLOW_MASS_DELETE=1 must apply it
#   6  restore into the empty instance, then the independent check against the manifest
#   7  point-in-time restore of the state after the full run (needs the older versions), checked
#      against the first manifest
#
# CI_FAULT=1 overwrites one object on the target before step 4's check: the job must then FAIL.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${here}/lib.sh"
: "${BK:?BK is set by integration.sh}" "${DRILL_DIR:?DRILL_DIR is set by integration.sh}"
OBJECTS="${OBJECTS:-150}"
cd "${DRILL_DIR}"

step "start primary, target and restore instances"
"${BK}/drill/00-up.sh" >/dev/null
# shellcheck source=/dev/null  # the drill's own environment, from the copy of the tree
. "${BK}/lib/drill-env.sh"
buckets=(tenant-a tenant-b)
bucket_csv="tenant-a,tenant-b"
# Wait until the three instances answer; compose already waits for the health check.
define_root_remotes
for r in primary target restore; do rclone_run lsd "${r}:" -q >/dev/null; done

# expect_rc WANT command...: run the command, fail the step unless it exits with WANT.
expect_rc() {
  local want="$1" rc=0
  shift
  "$@" || rc=$?
  if [[ "${rc}" -ne "${want}" ]]; then echo "FAIL expected exit ${want}, got ${rc}: $*" >&2; exit 1; fi
}

# count_objects REMOTE:PATH -> number of objects
count_objects() {
  define_root_remotes
  rclone_run size "$1" --json 2>/dev/null | grep -o '"count":[0-9]*' | cut -d: -f2
}

# independent_check INSTANCE MANIFEST_DIR LABEL: download and hash everything the manifest lists.
independent_check() {
  local inst="$1" mdir="$2" label="$3" rc=0 out="${RESULTS}/verify-$3.json"
  use_s3 "${inst}"
  py_run verify --manifest-dir "/work/manifests/${mdir}" >"${out}" || rc=$?
  python3 -I - "${out}" "${label}" <<'PY' || rc=1
import json, sys
d = json.load(open(sys.argv[1]))
print("%s: %d objects, %d bytes downloaded and hashed, %d problem(s)" % (sys.argv[2], d["checked"], d["bytes"], d["problems"]))
for s in d["sample"][:5]:
    print("  ", s)
sys.exit(0 if d["problems"] == 0 and d["checked"] > 0 else 1)
PY
  [[ "${rc}" -eq 0 ]] || { echo "FAIL independent check ${label}" >&2; return 1; }
}

step "seed the primary"
use_s3 primary
for b in "${buckets[@]}"; do py_run req PUT "/${b}" | head -1; done
py_run seed --buckets "${bucket_csv}" --objects "${OBJECTS}" --big-mb "${BIG_MB:-12}" --manifest-dir /work/manifests/v0 | tee "${RESULTS}/seed.json"

step "full backup of every bucket"
expect_rc 0 env RUN_ID=full BUCKETS=all "${BK}/drill/run-backup.sh"
step "independent check of the target after the full backup"
independent_check target v0 full-target

step "change, delete and add objects on the primary"
use_s3 primary
py_run mutate --manifest-dir /work/manifests/v0 --out-dir /work/manifests/v1 --percent 5 --seed inc1 --tag inc1 | tee "${RESULTS}/mutate.json"
step "incremental backup"
expect_rc 0 env RUN_ID=inc1 BUCKETS=all "${BK}/drill/run-backup.sh"
if [[ -n "${CI_FAULT:-}" ]]; then
  # Self-test: damage one object on the target behind the backup's back.
  key="$(python3 -I -c 'import json,sys; print(json.loads(open(sys.argv[1]).readline())["key"])' "${MANIFESTS}/v1/tenant-b.jsonl")"
  use_s3 target
  py_run put tenant-b "${key}" --size 1234 --gen 99 >/dev/null
  echo "CI_FAULT: overwrote tenant-b/${key} on the target"
fi
step "independent check of the target after the incremental backup"
independent_check target v1 inc1-target

step "delete guard: baseline copy of a throwaway bucket"
define_root_remotes
rclone_run copy primary:tenant-a primary:tenant-x --exclude '*/archive/**' -q
before="$(count_objects primary:tenant-x)"
[[ "${before}" -ge 20 ]] || { echo "FAIL throwaway bucket has only ${before} objects" >&2; exit 1; }
expect_rc 0 env RUN_ID=x1 BUCKETS=tenant-x "${BK}/drill/run-backup.sh"
[[ "$(count_objects target:tenant-x)" == "${before}" ]] || { echo "FAIL baseline copy of tenant-x is incomplete" >&2; exit 1; }

step "delete guard: mass delete on the source is refused"
define_root_remotes
rclone_run delete primary:tenant-x --include '*[0-4].pdf' -q
after="$(count_objects primary:tenant-x)"
pct=$(( (before - after) * 100 / before ))
echo "tenant-x: ${before} objects, ${after} after the mass delete (${pct}%)"
[[ "${pct}" -gt 10 ]] || { echo "FAIL the delete was too small to trip the guard (${pct}%)" >&2; exit 1; }
expect_rc 3 env RUN_ID=x2 BUCKETS=tenant-x "${BK}/drill/run-backup.sh"
[[ "$(count_objects target:tenant-x)" == "${before}" ]] || { echo "FAIL the guard tripped but the repository changed" >&2; exit 1; }
step "delete guard: ALLOW_MASS_DELETE=1 applies the delete"
expect_rc 0 env RUN_ID=x3 BUCKETS=tenant-x ALLOW_MASS_DELETE=1 "${BK}/drill/run-backup.sh"
[[ "$(count_objects target:tenant-x)" == "${after}" ]] || { echo "FAIL the deliberate delete was not applied" >&2; exit 1; }

step "restore into the empty instance"
define_root_remotes
[[ "$(rclone_run lsd restore: 2>/dev/null | wc -l | tr -d ' ')" == 0 ]] || { echo "FAIL the restore instance is not empty" >&2; exit 1; }
for b in "${buckets[@]}"; do expect_rc 0 env RESTORE_ID="r-${b}" "${BK}/drill/run-restore.sh" --bucket "${b}"; done
step "independent check of the restored data"
independent_check restore v1 restored

step "point-in-time restore of the state after the full backup"
for b in "${buckets[@]}"; do purge_bucket restore "${b}"; done
for b in "${buckets[@]}"; do expect_rc 0 env RESTORE_ID="p-${b}" "${BK}/drill/run-restore.sh" --bucket "${b}" --at full; done
independent_check restore v0 restored-at-full
