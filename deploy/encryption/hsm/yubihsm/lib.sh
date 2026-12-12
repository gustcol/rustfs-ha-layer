#!/usr/bin/env bash
# Shared helpers for run.sh. Source this file, do not run it.
# shellcheck disable=SC2034  # variables are used by run.sh

AWSCLI_IMAGE="${AWSCLI_IMAGE:-amazon/aws-cli:2.34.0}"
PQ_PASS=0
PQ_FAIL=0

die() { echo "error: $*" >&2; exit 2; }
_rec() { echo "$*"; [ -z "${SUMMARY:-}" ] || echo "$*" >>"${SUMMARY}"; }
pass() { _rec "PASS: $*"; PQ_PASS=$((PQ_PASS + 1)); }
fail() { _rec "FAIL: $*"; PQ_FAIL=$((PQ_FAIL + 1)); }
info() { _rec "      $*"; }
check_eq() { if [ "$2" = "$3" ] && [ -n "$3" ]; then pass "$1 (got: $3)"; else fail "$1 (expected: $2, got: $3)"; fi; }
summary() { _rec "----"; _rec "passed: ${PQ_PASS}  failed: ${PQ_FAIL}"; [ "${PQ_FAIL}" -eq 0 ]; }

now_ms() { date +%s%3N; }

# stats: seconds, one per line, on stdin -> "n= mean= p50= p95=" in milliseconds.
stats() {
  sort -n | awk '{a[NR]=$1; s+=$1} END {
    if (NR == 0) { print "n=0"; exit }
    i50 = int(NR * 0.5); if (i50 < 1) i50 = 1
    i95 = int(NR * 0.95); if (i95 < 1) i95 = 1
    printf "n=%d mean=%.2fms p50=%.2fms p95=%.2fms\n", NR, s / NR * 1000, a[i50] * 1000, a[i95] * 1000 }'
}

# median_ms: numbers on stdin (ms) -> median
median_ms() { sort -n | awk '{a[NR]=$1} END { if (NR) print a[int((NR + 1) / 2)] }'; }
