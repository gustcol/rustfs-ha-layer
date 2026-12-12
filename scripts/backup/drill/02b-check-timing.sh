#!/usr/bin/env bash
# Step 2b: rclone check in hash mode and in --download mode, per bucket, with rclone's own
# elapsed time (container start-up on a busy host would otherwise dominate the wall time).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
IFS=, read -r -a buckets <<<"$TENANTS"
define_root_remotes
: > "$RESULTS/02b-check-summary.txt"
for mode in hash download; do
  extra=()
  [ "$mode" = download ] && extra=(--download)
  for b in "${buckets[@]}"; do
    rc=0
    rc_timed "check-$mode-$b" check "primary:$b" "target:$b" --fast-list --transfers 16 --checkers 32 \
      "${extra[@]}" --combined "/work/results/check-$mode-$b.txt" || rc=$?
    printf 'check %s %s: exit=%s same=%s differ=%s missing=%s rclone_s=%s\n' "$mode" "$b" "$rc" \
      "$(grep -c '^= ' "$RESULTS/check-$mode-$b.txt" || true)" \
      "$(grep -c '^\* ' "$RESULTS/check-$mode-$b.txt" || true)" \
      "$(grep -c '^[-+!] ' "$RESULTS/check-$mode-$b.txt" || true)" \
      "$(stat_num_file "$RESULTS/check-$mode-$b.log" elapsedTime)" | tee -a "$RESULTS/02b-check-summary.txt" >&2
  done
done
