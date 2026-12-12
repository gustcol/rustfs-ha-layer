#!/usr/bin/env bash
# Step 5: versioning. Enable versioning on one bucket, create versions and delete markers,
# then record what rclone can back up and restore (--s3-versions, --s3-version-deleted,
# --s3-version-at).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
out="$RESULTS/05-versioning.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
define_root_remotes
VXML='<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Enabled</Status></VersioningConfiguration>'
ts() { date -u '+%Y-%m-%d %H:%M:%S'; }

for b in tenant-v tenant-v-all tenant-v-all2 tenant-v-ver tenant-v-a; do purge_bucket primary "$b"; purge_bucket target "$b"; purge_bucket restore "$b"; done
use_s3 primary
py_run req PUT /tenant-v | head -1 | tee -a "$out"
py_run req PUT "/tenant-v?versioning" --body "$VXML" | head -1 | tee -a "$out"
say "-- GET versioning: $(py_run req GET '/tenant-v?versioning' | tail -1)"

put() { py_run put tenant-v "$1" --size "$2" --gen "$3" --content-type "text/plain" --meta "ver=$3" | tr ',' ' ' | sed "s|^|PUT $1 gen=$3 |" | tee -a "$out" >&2; sleep 2; }
del() { py_run req DELETE "/tenant-v/$1" | head -1 | sed "s|^|$1 |" | tee -a "$out" >&2; sleep 2; }

say "== creating versions (2 s apart)"
put "k1.txt" 30000 0
T1="$(ts)"; say "T1=$T1 (k1 has v1)"; sleep 1
put "k1.txt" 31000 1
T2="$(ts)"; say "T2=$T2 (k1 has v2)"; sleep 1
put "k1.txt" 32000 2
put "k2 with space.txt" 40000 0
del "k2 with space.txt"
put "k3-ü.txt" 50000 0
del "k3-ü.txt"
put "k3-ü.txt" 51000 1
T3="$(ts)"; say "T3=$T3 (k1 v3, k2 deleted, k3 re-created)"
say "== all versions on primary (independent client)"
py_run ls tenant-v --versions 2>&1 | tee -a "$out" | cut -c1-230

say "== what rclone lists"
say "-- plain"; rclone_run lsf primary:tenant-v 2>/dev/null | tee -a "$out"
say "-- --s3-versions"; rclone_run lsf primary:tenant-v --s3-versions 2>/dev/null | tee -a "$out"
say "-- --s3-versions --s3-version-deleted"; rclone_run lsf primary:tenant-v --s3-versions --s3-version-deleted 2>/dev/null | tee -a "$out"

say "== backup 5A: plain sync to an unversioned target bucket (current versions only)"
rclone_run sync primary:tenant-v target:tenant-v --checksum --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
rclone_run lsf target:tenant-v -R 2>/dev/null | tee -a "$out"

say "== backup 5B: sync with --s3-versions into a second unversioned bucket (every version becomes an object)"
rclone_run sync primary:tenant-v target:tenant-v-all --s3-versions --checksum --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
rclone_run lsf target:tenant-v-all -R 2>/dev/null | tee -a "$out"
say "-- with delete markers visible"
rclone_run sync primary:tenant-v target:tenant-v-all2 --s3-versions --s3-version-deleted --checksum --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
rclone_run lsf target:tenant-v-all2 -R 2>/dev/null | tee -a "$out"
rclone_run lsl target:tenant-v-all2 2>/dev/null | tee -a "$out"

say "== restore 5C: point-in-time views of the versioned primary with --s3-version-at"
for t in "$T1" "$T2" "$T3"; do
  say "-- view at $t"
  at_remote primaryat primary "$t"
  rclone_run lsl primaryat:tenant-v 2>&1 | grep -v NOTICE | tee -a "$out"
done
say "-- the global flag also hits the destination remote (expected to fail):"
rclone_run sync primary:tenant-v restore:tenant-v-flagtest --s3-version-at "$T2" -q 2>&1 | grep -v NOTICE | head -2 | tee -a "$out" || true
say "-- restore the view at T2 using a per-remote version_at setting"
at_remote primaryat primary "$T2"
rclone_run sync primaryat:tenant-v restore:tenant-v --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
use_s3 restore
py_run get tenant-v k1.txt | tr ',' '\n' | grep -E 'size|sha256|meta' | tee -a "$out" >&2
say "-- expected k1 v2: size 31000, gen 1"
say "-- restored copy versions (restore bucket is not versioned):"
py_run ls tenant-v --versions 2>&1 | tee -a "$out" | cut -c1-200

say "== 5D: versioned backup target. Enable versioning on target bucket, sync twice with a change between."
use_s3 target
py_run req PUT "/tenant-v-ver" | head -1 | tee -a "$out"
py_run req PUT "/tenant-v-ver?versioning" --body "$VXML" | head -1 | tee -a "$out"
rclone_run sync primary:tenant-v target:tenant-v-ver --checksum --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
sleep 2; T4="$(ts)"; say "T4=$T4 (target has state A)"; sleep 2
use_s3 primary
put "k1.txt" 33000 3
del "k3-ü.txt"
rclone_run sync primary:tenant-v target:tenant-v-ver --checksum --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
use_s3 target
say "-- target versions after second sync"
py_run ls tenant-v-ver --versions 2>&1 | tee -a "$out" | cut -c1-200
say "-- view of target at T4 (state A):"
at_remote targetat target "$T4"
rclone_run lsl targetat:tenant-v-ver 2>&1 | grep -v NOTICE | tee -a "$out"
say "-- restore state A from the versioned target into restore:tenant-v-a"
rclone_run sync targetat:tenant-v-ver restore:tenant-v-a --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
rclone_run lsl restore:tenant-v-a 2>&1 | grep -v NOTICE | tee -a "$out"
