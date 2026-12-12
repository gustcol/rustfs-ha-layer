#!/usr/bin/env bash
# Short, indicative S3 workload for comparing two deployments of the same stack.
#
#   bench.sh -e <host:port> -s <secrets dir> [-l label] [-r reps] [-n small objects]
#            [-k small KiB] [-b big MB] [-B big objects] [-c concurrency]
#
# Each repetition does, through the given endpoint:
#   - n PUTs and n GETs of k KiB objects with c parallel curl processes
#   - B PUTs and B GETs of b MB objects, one at a time
# and prints one tab-separated line: label, rep, small PUT ops/s, small GET ops/s, small
# PUT median ms, small GET median ms, big PUT MB/s, big GET MB/s. A mean and spread
# (min, max, standard deviation) follows. Requests are signed by curl (--aws-sigv4) with
# an unsigned payload; credentials come from <secrets dir>/client.env through a curl
# config file with mode 0600 and never reach a command line.
#
# This is a rough tool. Run it on a busy host and the spread will be large; use the same
# host, same time window and alternate the two configurations before reading anything
# into a difference.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need curl dd awk xargs sort

endpoint=""
secrets=""
label=run
reps=3
nsmall=200
ksmall=64
bigmb=64
nbig=3
conc=8
while [ $# -gt 0 ]; do
    case "$1" in
        -e) endpoint=$2; shift 2 ;;
        -s) secrets=$2; shift 2 ;;
        -l) label=$2; shift 2 ;;
        -r) reps=$2; shift 2 ;;
        -n) nsmall=$2; shift 2 ;;
        -k) ksmall=$2; shift 2 ;;
        -b) bigmb=$2; shift 2 ;;
        -B) nbig=$2; shift 2 ;;
        -c) conc=$2; shift 2 ;;
        -h | --help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$endpoint" ] && [ -n "$secrets" ] || die "-e and -s are required"
load_client_env "$secrets"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
printf 'user = "%s:%s"\naws-sigv4 = "aws:amz:us-east-1:s3"\nheader = "x-amz-content-sha256: UNSIGNED-PAYLOAD"\nsilent\nshow-error\nfail\n' \
    "$S3_ACCESS_KEY" "$S3_SECRET_KEY" > "$work/curl.conf"
export WORK_CONF="$work/curl.conf" BASE="http://$endpoint"

bucket="bench-$(date +%s)-$RANDOM"
export BUCKET="$bucket"
dd if=/dev/urandom of="$work/small" bs=1024 count="$ksmall" status=none
dd if=/dev/urandom of="$work/big" bs=1048576 count="$bigmb" status=none
export SMALL="$work/small" BIG="$work/big"

c() { curl --config "$WORK_CONF" "$@"; }
export -f c

c -X PUT "$BASE/$bucket" -o /dev/null

now() { date +%s.%N; }

one_put() { c -X PUT --data-binary "@$SMALL" -o /dev/null -w '%{time_total}\n' "$BASE/$BUCKET/s$1"; }
one_get() { c -o /dev/null -w '%{time_total}\n' "$BASE/$BUCKET/s$1"; }
export -f one_put one_get

median() { sort -n | awk '{a[NR]=$1} END {if (NR) printf "%.1f", a[int((NR+1)/2)]*1000; else printf "0"}'; }

printf 'label\trep\tsmall_put_ops\tsmall_get_ops\tsmall_put_p50_ms\tsmall_get_p50_ms\tbig_put_MBps\tbig_get_MBps\n'
: > "$work/rows"
for rep in $(seq 1 "$reps"); do
    t0=$(now)
    seq 1 "$nsmall" | xargs -P "$conc" -I{} bash -c 'one_put {}' > "$work/put.t"
    t1=$(now)
    seq 1 "$nsmall" | xargs -P "$conc" -I{} bash -c 'one_get {}' > "$work/get.t"
    t2=$(now)
    pops=$(awk -v n="$nsmall" -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", n/(b-a)}')
    gops=$(awk -v n="$nsmall" -v a="$t1" -v b="$t2" 'BEGIN{printf "%.1f", n/(b-a)}')
    pmed=$(median < "$work/put.t")
    gmed=$(median < "$work/get.t")
    t3=$(now)
    for i in $(seq 1 "$nbig"); do c -X PUT --data-binary "@$BIG" -o /dev/null "$BASE/$bucket/b$i"; done
    t4=$(now)
    for i in $(seq 1 "$nbig"); do c -o /dev/null "$BASE/$bucket/b$i"; done
    t5=$(now)
    bput=$(awk -v n="$nbig" -v m="$bigmb" -v a="$t3" -v b="$t4" 'BEGIN{printf "%.1f", n*m/(b-a)}')
    bget=$(awk -v n="$nbig" -v m="$bigmb" -v a="$t4" -v b="$t5" 'BEGIN{printf "%.1f", n*m/(b-a)}')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$rep" "$pops" "$gops" "$pmed" "$gmed" "$bput" "$bget" | tee -a "$work/rows"
done

awk -F'\t' -v label="$label" '
{ for (i = 3; i <= 8; i++) { v[i, NR] = $i; s[i] += $i; if (NR == 1 || $i < mn[i]) mn[i] = $i; if (NR == 1 || $i > mx[i]) mx[i] = $i } n = NR }
END {
  printf "%s\tmean", label
  for (i = 3; i <= 8; i++) printf "\t%.1f", s[i] / n
  printf "\n%s\tmin", label
  for (i = 3; i <= 8; i++) printf "\t%.1f", mn[i]
  printf "\n%s\tmax", label
  for (i = 3; i <= 8; i++) printf "\t%.1f", mx[i]
  printf "\n%s\tstdev", label
  for (i = 3; i <= 8; i++) { m = s[i] / n; q = 0; for (k = 1; k <= n; k++) q += (v[i, k] - m) ^ 2; printf "\t%.1f", (n > 1 ? sqrt(q / (n - 1)) : 0) }
  printf "\n"
}' "$work/rows"

# clean up: objects first, then the bucket
one_del() { c -X DELETE -o /dev/null "$BASE/$BUCKET/$1" || true; }
export -f one_del
{ seq 1 "$nsmall" | sed 's/^/s/'; seq 1 "$nbig" | sed 's/^/b/'; } | xargs -P "$conc" -I{} bash -c 'one_del {}'
c -X DELETE "$BASE/$bucket" -o /dev/null || true
