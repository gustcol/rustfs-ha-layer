#!/usr/bin/env bash
# Step 8: failure cases.
#  a backup interrupted mid-run (rclone killed) and resumed
#  b target unavailable, source unavailable, source bucket gone
#  c source object changing during the backup
#  d least-privilege read-only backup user on the source
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
run="$here/run-backup.sh"
out="$RESULTS/08-failures.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
count() { rclone_run size "$1" --json 2>/dev/null | grep -o '"count":[0-9]*' | cut -d: -f2; }
define_root_remotes

only="${ONLY:-abcd}"

if [[ "$only" == *a* ]]; then
  say "== 8a interrupted backup"
  purge_bucket target tenant-a
  export RCLONE_NAME=rustfsha-backup-killme
  RUN_ID=int1 VERIFY=none BUCKETS=tenant-a "$run" > "$RESULTS/08a-int1.out" 2>&1 &
  bgpid=$!
  for _ in $(seq 1 240); do
    n="$(grep -c 'Copied (new)' "$WORK_DIR/backup-logs/int1/tenant-a.sync.log" 2>/dev/null || true)"
    [ "${n:-0}" -ge 1500 ] && break
    sleep 1
  done
  say "objects copied when killed (log lines): ${n:-0}"
  docker kill rustfsha-backup-killme >/dev/null 2>&1 || say "kill failed (container already gone?)"
  wait "$bgpid" || say "backup.sh exit after kill: $?"
  unset RCLONE_NAME
  define_root_remotes
  say "tenant-a objects on target after kill: $(count target:tenant-a) of $(count primary:tenant-a)"
  use_s3 target
  say "-- incomplete multipart uploads on target: $(py_run req GET '/tenant-a?uploads' | grep -c '<Upload>')"
  say "-- partially visible object check (every listed object must have the right size):"
  rclone_run check primary:tenant-a target:tenant-a --one-way --size-only --fast-list -q 2>&1 | grep -c 'ERROR' | sed 's/^/size/hash differences among existing objects: /' | tee -a "$out" >&2 || true
  t0="$(now_s)"
  rc=0; RUN_ID=int2 VERIFY=manifest BUCKETS=tenant-a "$run" > "$RESULTS/08a-int2.out" 2>&1 || rc=$?
  say "resume run exit=$rc"
  say "resume wall: $(elapsed_since "$t0")s; summary: $(tail -1 "$WORK_DIR/backup-logs/int2/summary.tsv")"
  rc=0; verify_s3 target v1 int-resume --bucket tenant-a || rc=$?
  say "independent verify after resume: exit=$rc"
fi

if [[ "$only" == *b* ]]; then
  say "== 8b target unavailable"
  define_root_remotes
  before="$(count target:tenant-d)"
  docker stop rustfsha-backup-target >/dev/null
  t0="$(now_s)"
  rc=0; RUN_ID=down1 VERIFY=none BUCKETS=tenant-d timeout 180 "$run" > "$RESULTS/08b-down1.out" 2>&1 || rc=$?
  say "target down: backup exit=$rc after $(elapsed_since "$t0")s"
  grep -iE 'error|failed|refused' "$WORK_DIR/backup-logs/down1/tenant-d.sync.log" 2>/dev/null | head -2 | cut -c1-260 | tee -a "$out" >&2 || true
  docker start rustfsha-backup-target >/dev/null
  for _ in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' rustfsha-backup-target)" = healthy ] && break; sleep 2; done
  define_root_remotes
  say "target back up, tenant-d count before=$before after=$(count target:tenant-d)"
  rc=0; RUN_ID=down2 VERIFY=manifest BUCKETS=tenant-d "$run" > "$RESULTS/08b-down2.out" 2>&1 || rc=$?
  say "backup after recovery: exit=$rc"

  say "== 8b2 source unavailable (must not delete anything on the target)"
  before="$(count target:tenant-d)"
  docker stop rustfsha-backup-primary >/dev/null
  t0="$(now_s)"
  rc=0; RUN_ID=srcdown VERIFY=none BUCKETS=tenant-d timeout 180 "$run" > "$RESULTS/08b-srcdown.out" 2>&1 || rc=$?
  say "source down: backup exit=$rc after $(elapsed_since "$t0")s"
  docker start rustfsha-backup-primary >/dev/null
  for _ in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' rustfsha-backup-primary)" = healthy ] && break; sleep 2; done
  define_root_remotes
  say "tenant-d on target: before=$before after=$(count target:tenant-d)"

  say "== 8b3 source bucket removed (server up)"
  rclone_run purge primary:tenant-x -q >/dev/null 2>&1 || true
  bx="$(count target:tenant-x)"
  rc=0; RUN_ID=nobucket VERIFY=none BUCKETS=tenant-x "$run" > "$RESULTS/08b-nobucket.out" 2>&1 || rc=$?
  say "source bucket gone: backup exit=$rc, target tenant-x before=$bx after=$(count target:tenant-x)"
  grep -iE 'error|not found|guard' "$RESULTS/08b-nobucket.out" | head -3 | cut -c1-260 | tee -a "$out" >&2 || true
fi

if [[ "$only" == *c* ]]; then
  say "== 8c source object changes while it is being copied"
  use_s3 primary
  purge_bucket primary tenant-chg; purge_bucket target tenant-chg
  py_run req PUT /tenant-chg | head -1 >&2
  py_run put tenant-chg chg.bin --size 104857600 --gen 0 --content-type application/octet-stream | tr ',' ' ' | tee -a "$out" >&2
  py_run put tenant-chg other.bin --size 100000 --gen 0 | tr ',' ' ' >&2
  # writer: overwrite chg.bin with a new generation every ~1 s for 40 s, journal sha256 of each
  : > "$WORK_DIR/chg-journal.txt"
  (
    for g in $(seq 1 25); do
      py_run put tenant-chg chg.bin --size 104857600 --gen "$g" --content-type application/octet-stream | python3 -c "import sys,json; d=json.loads(sys.stdin.read()); print($g, d['sha256'], d['etag'])" >> "$WORK_DIR/chg-journal.txt"
    done
  ) &
  wpid=$!
  sleep 8
  rc=0
  rclone_run sync primary:tenant-chg target:tenant-chg --checksum --metadata --bwlimit 25M -v --use-json-log --stats 1h --log-file /work/results/08c-sync.log || rc=$?
  say "sync during overwrites: exit=$rc"
  grep -E '"level":"(error|warning)"' "$RESULTS/08c-sync.log" | head -4 | cut -c1-300 | tee -a "$out" >&2 || true
  say "retries/errors in stats: $(grep '"stats":{' "$RESULTS/08c-sync.log" | tail -1 | grep -o '"errors":[0-9]*,\|"retryError":[a-z]*' | tr '\n' ' ')"
  wait "$wpid" || true
  use_s3 target
  tsha="$(py_run get tenant-chg chg.bin | python3 -c 'import sys,json; d=json.loads(sys.stdin.read()); print(d["sha256"], d["etag"])')"
  say "target chg.bin: $tsha"
  say "journal generations (gen sha etag):"
  sed 's/^/  /' "$WORK_DIR/chg-journal.txt" | tee -a "$out" >&2
  match="$(grep -c "$(echo "$tsha" | cut -d' ' -f1)" "$WORK_DIR/chg-journal.txt" || true)"
  say "target content equals a journaled complete generation: $([ "$match" -ge 1 ] && echo yes || echo NO)"
  use_s3 primary
  psha="$(py_run get tenant-chg chg.bin | python3 -c 'import sys,json; d=json.loads(sys.stdin.read()); print(d["sha256"])')"
  say "primary final sha256 $psha ; target sha256 $(echo "$tsha" | cut -d' ' -f1)"
  rc=0; rclone_run sync primary:tenant-chg target:tenant-chg --checksum --metadata -q || rc=$?
  say "re-sync after the writer stopped: exit=$rc"
  use_s3 target
  say "target after re-sync: $(py_run get tenant-chg chg.bin | python3 -c 'import sys,json; d=json.loads(sys.stdin.read()); print(d["sha256"])')"
fi

if [[ "$only" == *d* ]]; then
  say "== 8d least-privilege read-only user on the source"
  if ! grep -q '^BKP_READER_ACCESS_KEY=' "$DRILL_DIR/.env"; then
    umask 077
    { echo "BKP_READER_ACCESS_KEY=rdr$(openssl rand -hex 6)"; echo "BKP_READER_SECRET_KEY=$(openssl rand -hex 20)"; } >> "$DRILL_DIR/.env"
    set -a
    # shellcheck disable=SC1091
    . "$DRILL_DIR/.env"
    set +a
  fi
  cat > "$WORK_DIR/policy-backup-reader.json" <<'JSON'
{
  "Version": "2012-10-17",
  "Statement": [
    {"Effect": "Allow", "Action": ["s3:ListAllMyBuckets", "s3:GetBucketLocation"], "Resource": ["arn:aws:s3:::*"]},
    {"Effect": "Allow", "Action": ["s3:ListBucket", "s3:ListBucketVersions"], "Resource": ["arn:aws:s3:::*"]},
    {"Effect": "Allow", "Action": ["s3:GetObject", "s3:GetObjectVersion"], "Resource": ["arn:aws:s3:::*/*"]}
  ]
}
JSON
  chmod 644 "$WORK_DIR/policy-backup-reader.json"
  export RC_NEWAK="$BKP_READER_ACCESS_KEY" RC_NEWSK="$BKP_READER_SECRET_KEY"
  # shellcheck disable=SC2016
  rc_admin "$PRIMARY_URL" "$PRIMARY_ACCESS_KEY" "$PRIMARY_SECRET_KEY" \
    'rc admin policy create t backup-reader /work/policy-backup-reader.json && rc admin user add t "$RC_NEWAK" "$RC_NEWSK" && rc admin policy attach t backup-reader --user "$RC_NEWAK" && rc admin user info t "$RC_NEWAK"' \
    2>&1 | sed -e 's/[A-Za-z0-9]\{30,\}/<redacted>/g' | tee -a "$out" >&2 || say "rc admin sequence failed"
  unset RC_NEWAK RC_NEWSK

  say "-- backup of all buckets with the read-only user as the source"
  rc=0
  SRC_ACCESS_KEY_OVERRIDE="$BKP_READER_ACCESS_KEY" SRC_SECRET_KEY_OVERRIDE="$BKP_READER_SECRET_KEY" \
    RUN_ID=ro1 VERIFY=none "$run" > "$RESULTS/08d-ro1.out" 2>&1 || rc=$?
  say "backup with read-only source user: exit=$rc"
  tail -12 "$RESULTS/08d-ro1.out" | cut -c1-200 | tee -a "$out" >&2

  say "-- what the read-only user is not allowed to do (exact requests and responses)"
  export S3_ENDPOINT="$PRIMARY_URL" S3_ACCESS_KEY="$BKP_READER_ACCESS_KEY" S3_SECRET_KEY="$BKP_READER_SECRET_KEY"
  py_run req GET "/tenant-d?list-type=2&max-keys=1" --max-body 300 | tee -a "$out" >&2
  py_run req PUT "/tenant-d/ro-test.txt" --body "x" --max-body 400 | tee -a "$out" >&2
  py_run req DELETE "/tenant-d/tenant-d/docs/2026/04/doc-000003.pdf" --max-body 400 | tee -a "$out" >&2
  py_run req PUT "/ro-bucket" --max-body 400 | tee -a "$out" >&2
  py_run req PUT "/tenant-d?versioning" --body '<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Suspended</Status></VersioningConfiguration>' --max-body 400 | tee -a "$out" >&2
fi
