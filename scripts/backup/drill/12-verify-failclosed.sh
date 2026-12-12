#!/usr/bin/env bash
# Step 12: verification must fail closed. A clean run passes; an unreachable remote, a missing
# object and a corrupted object each make verify.sh and the restore verification fail, with the
# documented exit codes (4 mismatch, 5 verification could not run). Run after 00-up and 01-seed
# (a small OBJECTS count is enough). Exit 0 only if every case behaved as expected.
# shellcheck disable=SC2329  # functions are called through expect
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
# shellcheck source=../lib/repo.sh
. "$here/../lib/repo.sh"
# shellcheck source=../lib/manifest.sh
. "$here/../lib/manifest.sh"
out="$RESULTS/12-failclosed.txt"
: > "$out"
fails=0
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
B1=tenant-a
B2=tenant-d
BIG="tenant-a/archive/big-1.bin"   # no usable MD5 on the source: verified by SHA-256
# first non-empty object of the second bucket (a zero-byte object cannot be corrupted at the same size)
read -r SMALL_SIZE SMALL < <(python3 - "$MANIFESTS/v0/$B2.jsonl" <<'PY'
import json, sys
for line in open(sys.argv[1], encoding="utf-8"):
    r = json.loads(line)
    if r["size"] > 0 and "\t" not in r["key"]:
        print(r["size"], r["key"])
        break
PY
)
export FROM_TYPE=s3 FROM_ENDPOINT="$TARGET_URL" FROM_ACCESS_KEY="$TARGET_ACCESS_KEY" FROM_SECRET_KEY="$TARGET_SECRET_KEY"

# expect NAME "codes" cmd... : run, compare the exit status with the allowed codes
expect() {
  local name="$1" codes="$2" rc=0
  shift 2
  "$@" > "$RESULTS/12-$name.out" 2>&1 || rc=$?
  if [[ " $codes " == *" $rc "* ]]; then say "PASS $name: exit $rc (expected $codes)"; else say "FAIL $name: exit $rc (expected $codes)"; fails=$((fails + 1)); fi
}
vsh() { BUCKETS="$B1,$B2" "$here/../verify.sh" "$@"; }
repair() { RUN_ID="$1" BUCKETS="$B1,$B2" "$here/run-backup.sh" > "$RESULTS/12-$1.out" 2>&1; }
corrupt() { # bucket key size : same size, different bytes, written straight to the repository
  use_s3 target
  py_run put "$1" "$2" --size "$3" --gen 99 >/dev/null
}
remove() { use_s3 target; py_run req DELETE "/$1/$2" >/dev/null; }
restore_into_empty() { # bucket restoreid
  purge_bucket restore "$1"
  RESTORE_ID="$2" "$here/run-restore.sh" --bucket "$1"
}

define_root_remotes
say "== setup: clean backup"
for b in $B1 $B2; do purge_bucket target "$b"; done
purge_bucket target rustfs-backup-archive
expect backup-clean "0" env RUN_ID=f1 BUCKETS="$B1,$B2" "$here/run-backup.sh"

say "== clean runs must pass"
expect verify-quick-clean "0" vsh --mode quick
expect verify-full-clean "0" vsh --mode full
expect restore-clean "0" restore_into_empty "$B1" fc-clean
# a bucket with no multipart objects has an empty sha256 manifest: that is a normal case and must pass
expect restore-clean-no-multipart "0" restore_into_empty "$B2" fc-clean-nm

say "== corrupted objects (same size, different bytes)"
corrupt "$B1" "$BIG" 104857600
expect verify-quick-corrupt-nomd5 "4" vsh --mode quick
expect restore-corrupt-nomd5 "4" restore_into_empty "$B1" fc-corrupt
repair f2; expect verify-after-repair-1 "0" vsh --mode quick
corrupt "$B2" "$SMALL" "$SMALL_SIZE"
expect verify-full-corrupt-md5 "4" vsh --mode full
repair f3; expect verify-after-repair-2 "0" vsh --mode full

say "== missing objects"
remove "$B1" "$BIG"
expect verify-quick-missing-nomd5 "4 5" vsh --mode quick
expect restore-missing-nomd5 "4 5" restore_into_empty "$B1" fc-missing
remove "$B2" "$SMALL"
expect verify-quick-missing-md5 "4" vsh --mode quick
expect verify-full-missing-md5 "4 5" vsh --mode full
repair f4; expect verify-after-repair-3 "0" vsh --mode full

say "== unreachable remote"
docker stop rustfsha-backup-target >/dev/null
expect verify-quick-unreachable "5" vsh --mode quick
expect verify-full-unreachable "5" vsh --mode full
docker start rustfsha-backup-target >/dev/null
for _ in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' rustfsha-backup-target)" = healthy ] && break; sleep 2; done
sleep 5
expect verify-after-restart "0" vsh --mode quick

say "== restore-path helper against an unreachable endpoint"
unreach() {
  LOG_DIR="$WORK_DIR/12-unreach"; CLOGS="/work/12-unreach"; TRANSFERS=4; COMMON_FLAGS=(--fast-list)
  mkdir -p "$LOG_DIR"
  printf '%064d  %s\n' 0 "$BIG" > "$LOG_DIR/s.sha256sum"; printf '%s\n' "$BIG" > "$LOG_DIR/s.keys"
  define_remote dead http://primary:1 x y
  VERIFY_TOOL_ERROR=0
  verify_sha256 dead:tenant-a s.sha256sum s.keys "$LOG_DIR/bad"
  [ "$VERIFY_TOOL_ERROR" = 1 ] && [ -s "$LOG_DIR/bad" ]
}
expect restore-helper-unreachable "0" unreach

say "failures: $fails"
exit "$fails"
