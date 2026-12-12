#!/usr/bin/env bash
# Step 9: what a backup taken while writes continue looks like. A writer keeps rewriting a
# pair of keys (aaa/pair.bin then zzz/pair.bin, same generation) while rclone syncs the bucket.
# Then the same with a versioned source and --s3-version-at, which gives a point-in-time view.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
out="$RESULTS/09-consistency.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
define_root_remotes
VXML='<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Enabled</Status></VersioningConfiguration>'

pair_gens() { # instance bucket -> "gen_a gen_z"
  use_s3 "$1"
  local a z
  a="$(py_run req HEAD "/$2/aaa/pair.bin" | grep -o 'x-amz-meta-gen: [0-9]*' | cut -d' ' -f2)"
  z="$(py_run req HEAD "/$2/zzz/pair.bin" | grep -o 'x-amz-meta-gen: [0-9]*' | cut -d' ' -f2)"
  echo "$a $z"
}

prepare() { # bucket [versioned]
  local b="$1"
  purge_bucket primary "$b"; purge_bucket target "$b"
  use_s3 primary
  py_run req PUT "/$b" | head -1 >&2
  [ "${2:-}" = versioned ] && py_run req PUT "/$b?versioning" --body "$VXML" | head -1 >&2
  rclone_run copy primary:tenant-d "primary:$b" --include "tenant-d/docs/**" --transfers 16 -q 2>&1 | grep -v NOTICE || true
  py_run put "$b" aaa/pair.bin --size 200000 --gen 0 --meta gen=0 >/dev/null
  py_run put "$b" zzz/pair.bin --size 200000 --gen 0 --meta gen=0 >/dev/null
  say "bucket $b prepared: $(rclone_run size "primary:$b" --json | tr -d '\n ')"
}

run_case() { # bucket label [version-at flag]
  local b="$1" label="$2" jr="$WORK_DIR/09-$2-journal.jsonl"
  use_s3 primary
  py_run writer --bucket "$b" --seconds 70 --interval 0.02 --journal "/work/09-$label-journal.jsonl" > "$RESULTS/09-$label-writer.json" &
  local wpid=$!
  sleep 12
  local t_start t_end
  t_start="$(date -u +%s.%N)"
  local srcremote=primary
  if [ "$3" = versionat ]; then
    at_remote srcat primary "$(date -u -d "@${t_start%.*}" '+%Y-%m-%d %H:%M:%S')"
    srcremote=srcat
  fi
  rc_timed "09-$label-sync" sync "$srcremote:$b" "target:$b" --checksum --metadata --fast-list --transfers 16 --checkers 32 || say "sync exit non-zero"
  t_end="$(date -u +%s.%N)"
  wait "$wpid" || true
  say "[$label] sync ran from $t_start to $t_end ($(awk -v a="$t_start" -v b="$t_end" 'BEGIN{printf "%.1f", b-a}') s), writer finished after"
  read -r ga gz < <(pair_gens target "$b")
  say "[$label] target pair generations: aaa=$ga zzz=$gz (difference $((ga - gz)))"
  python3 - "$jr" "$t_start" "$t_end" <<'PY' | tee -a "$out" >&2
import json, sys
j = [json.loads(l) for l in open(sys.argv[1])]
t0, t1 = float(sys.argv[2]), float(sys.argv[3])
def gen_at(key, t):
    g = None
    for r in j:
        if r["key"] == key and r["op"] == "put" and r["t"] <= t:
            g = r["gen"]
    return g
print(f"journal: aaa at sync start={gen_at('aaa/pair.bin', t0)}, at sync end={gen_at('aaa/pair.bin', t1)}; "
      f"zzz at start={gen_at('zzz/pair.bin', t0)}, at end={gen_at('zzz/pair.bin', t1)}")
puts = [r for r in j if r["op"] == "put" and r["key"].startswith("live/")]
print(f"journal: {len(puts)} live/ objects written in total, {sum(1 for r in puts if r['t'] < t0)} before the sync started, "
      f"{sum(1 for r in puts if t0 <= r['t'] <= t1)} during, {sum(1 for r in puts if r['t'] > t1)} after")
PY
  use_s3 target
  say "[$label] live/ objects in target: $(py_run ls "$b" --prefix live/ 2>&1 | grep -c '"key"')"
  use_s3 primary
  say "[$label] live/ objects on primary at the end: $(py_run ls "$b" --prefix live/ 2>&1 | grep -c '"key"')"
}

ONLY="${ONLY:-ab}"
if [[ "$ONLY" == *a* ]]; then
say "== 9a plain sync while writes continue"
prepare tenant-w
run_case tenant-w plain none
say "-- second sync after the writer stopped"
rclone_run sync primary:tenant-w target:tenant-w --checksum --metadata --fast-list -q 2>&1 | grep -v NOTICE || true
read -r ga gz < <(pair_gens target tenant-w)
say "after second sync: aaa=$ga zzz=$gz ; primary: $(pair_gens primary tenant-w)"
rc=0; rclone_run check primary:tenant-w target:tenant-w --fast-list -q 2>/dev/null || rc=$?
say "rclone check primary vs target after second sync: exit=$rc"

fi
if [[ "$ONLY" == *b* ]]; then
say "== 9b versioned source, sync with --s3-version-at set to the moment the sync starts"
prepare tenant-wv versioned
run_case tenant-wv versioned versionat
fi
