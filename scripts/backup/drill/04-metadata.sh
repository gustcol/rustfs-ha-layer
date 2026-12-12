#!/usr/bin/env bash
# Step 4: metadata fidelity. Content-type, user metadata, ETag for single-part and
# multipart objects, what rclone's hash check does for multipart objects, modification time.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
out="$RESULTS/04-metadata.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
define_root_remotes

SMALL="tenant-d/docs/2026/04/doc-000003.pdf"   # any single-part object that exists in tenant-d
BIG_MP="tenant-a/archive/big-1.bin"            # seeded with a 16 MiB multipart upload (7 parts)
BIG_MP2="tenant-c/archive/big-4.bin"           # seeded with a 32 MiB multipart upload
BIG_SP="tenant-b/archive/big-3.bin"            # seeded with one single PUT of 100 MiB

say "== 4a content-type and user metadata (independent client, tolerant then strict)"
verify_s3 target v1 meta-tolerant --bucket tenant-d || say "tolerant verify failed"
verify_s3 target v1 meta-strict --bucket tenant-d --strict-meta --show 2 || say "strict verify: differences expected (rclone adds mtime and btime keys)"
use_s3 primary; say "-- primary HEAD of $SMALL"; py_run req HEAD "/tenant-d/$SMALL" | tee -a "$out"
use_s3 target;  say "-- target HEAD of $SMALL";  py_run req HEAD "/tenant-d/$SMALL" | tee -a "$out"

say "== 4b ETag format, single part vs multipart"
for pair in "tenant-b:$BIG_SP" "tenant-a:$BIG_MP" "tenant-c:$BIG_MP2"; do
  b="${pair%%:*}"; k="${pair#*:}"
  say "-- $k"
  use_s3 primary; say "primary: $(py_run req HEAD "/$b/$k" | grep -E 'etag|content-length' | tr '\n' ' ')"
  use_s3 target;  say "target:  $(py_run req HEAD "/$b/$k" | grep -E 'etag|content-length' | tr '\n' ' ')"
done

say "== 4c what rclone sees as hash (hashsum md5)"
for pair in "primary:tenant-b:$BIG_SP" "primary:tenant-a:$BIG_MP" "target:tenant-a:$BIG_MP" "primary:tenant-d:$SMALL"; do
  r="${pair%%:*}"; rest="${pair#*:}"; b="${rest%%:*}"; k="${rest#*:}"
  say "hashsum md5 $r:$b/$k -> $(rclone_run hashsum md5 "$r:$b/$k" 2>/dev/null | cut -c1-70)"
done

say "== 4d silent corruption of the backup copy: same size, different bytes"
use_s3 target
py_run put tenant-a "$BIG_MP" --size 104857600 --gen 99 --content-type application/octet-stream | tr ',' '\n' | head -2 >&2
py_run put tenant-d "$SMALL" --size "$(grep -m1 "\"key\": \"$SMALL\"" "$MANIFESTS/v1/tenant-d.jsonl" | python3 -c 'import sys,json; print(json.loads(sys.stdin.read())["size"])' 2>/dev/null || echo 100000)" --gen 99 >/dev/null || true
printf '%s\n' "$BIG_MP" > "$WORK_DIR/one-big.lst"
printf '%s\n' "$SMALL" > "$WORK_DIR/one-small.lst"
for mode in hash download; do
  extra=()
  [ "$mode" = download ] && extra=(--download)
  for pair in "tenant-a:one-big" "tenant-d:one-small"; do
    b="${pair%%:*}"; f="${pair#*:}"
    rc=0
    rclone_run check "primary:$b" "target:$b" --files-from-raw "/work/$f.lst" "${extra[@]}" --combined "/work/results/04d-$mode-$f.txt" -q 2> "$RESULTS/04d-$mode-$f.err" || rc=$?
    say "check $mode $b ($f): exit=$rc result=$(cut -c1-60 "$RESULTS/04d-$mode-$f.txt" | tr '\n' ' ') notices=$(grep -c . "$RESULTS/04d-$mode-$f.err")"
    head -3 "$RESULTS/04d-$mode-$f.err" | cut -c1-200 >> "$out" || true
  done
done
say "-- does sync --checksum heal both?"
for pair in "tenant-a:one-big" "tenant-d:one-small"; do
  b="${pair%%:*}"; f="${pair#*:}"
  rc_timed "04d-heal-$f" sync "primary:$b" "target:$b" --files-from-raw "/work/$f.lst" --checksum --metadata || true
  say "heal $b ($f): transfers=$(grep '"stats":{' "$RESULTS/04d-heal-$f.log" | tail -1 | grep -o '"transfers":[0-9]*')"
done
say "-- repair of the object that --checksum could not fix: --ignore-times forces the copy"
rc_timed "04d-repair-one-big" sync "primary:tenant-a" "target:tenant-a" --files-from-raw /work/one-big.lst --ignore-times --metadata || true
say "repair transfers=$(grep '"stats":{' "$RESULTS/04d-repair-one-big.log" | tail -1 | grep -o '"transfers":[0-9]*')"
say "-- after heal, download check on both"
for pair in "tenant-a:one-big" "tenant-d:one-small"; do
  b="${pair%%:*}"; f="${pair#*:}"
  rc=0; rclone_run check "primary:$b" "target:$b" --files-from-raw "/work/$f.lst" --download -q 2>/dev/null || rc=$?
  say "download check after heal $b: exit=$rc"
done

say "== 4e rclone's own multipart upload (cutoff 5M): ETag and hash handling"
rclone_run copyto "primary:tenant-b/$BIG_SP" "restore:mp-test/big-sp.bin" --s3-upload-cutoff 5M --s3-chunk-size 5M --metadata -q 2>&1 | grep -v NOTICE || true
use_s3 restore; say "restore HEAD: $(py_run req HEAD /mp-test/big-sp.bin | grep -E 'etag|md5|mtime' | tr '\n' ' ')"
say "hashsum md5 restore:mp-test/big-sp.bin -> $(rclone_run hashsum md5 restore:mp-test/big-sp.bin 2>/dev/null | cut -c1-70)"
say "hashsum md5 primary:tenant-b/$BIG_SP -> $(rclone_run hashsum md5 "primary:tenant-b/$BIG_SP" 2>/dev/null | cut -c1-70)"
say "== 4f modification time handling"
use_s3 primary; say "primary $BIG_SP: $(py_run req HEAD "/tenant-b/$BIG_SP" | grep -E 'last-modified|mtime' | tr '\n' ' ')"
use_s3 target;  say "target  $BIG_SP: $(py_run req HEAD "/tenant-b/$BIG_SP" | grep -E 'last-modified|mtime|btime' | tr '\n' ' ')"
rclone_run lsl "primary:tenant-b" --include "/$BIG_SP" 2>/dev/null | tee -a "$out" >&2
rclone_run lsl "target:tenant-b" --include "/$BIG_SP" 2>/dev/null | tee -a "$out" >&2
