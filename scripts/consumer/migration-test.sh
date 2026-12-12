#!/usr/bin/env bash
# MinIO to RustFS migration drill: seed, first copy, writes during the window, freeze, final sync, verify,
# cutover, writes on the new side, rollback sync back to MinIO, verify; plus a negative check that verify notices.
#
#   migration-test.sh <minio net> <minio endpoint> <minio bucket> <minio.env> <rustfs net> <rustfs endpoint> <bucket> <app.env> [objects]
# Every step prints its result; the last line is MIGRATION-DRILL PASS or FAIL.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
mnet=${1:?} mep=${2:?} mbucket=${3:?} menv=${4:?} rnet=${5:?} rep=${6:?} rbucket=${7:?} renv=${8:?}
n=${9:-3000}
fail=0

# multi <image> <entrypoint-or-empty> <extra docker args array name> -- cmd...  (attach to both networks)
two_nets() { # two_nets <image> <name-of-arg-array> cmd...
    local image=$1 arr=$2
    shift 2
    local -n extra=$arr
    local opts=() cid rc
    mapfile -t opts < <(tool_opts | grep -v -x -e --rm)
    cid=$(docker create "${opts[@]}" --network "$mnet" "${extra[@]}" "$image" "$@")
    docker network connect "$rnet" "$cid"
    docker start -a "$cid"
    rc=$?
    docker rm -f "$cid" > /dev/null 2>&1
    return $rc
}
py_step() { # py_step <args...>  (A = MinIO, B = RustFS unless swapped by the caller through ROLE_SWAP=1)
    local a_ep=$mep a_b=$mbucket a_env=$menv b_ep=$rep b_b=$rbucket b_env=$renv
    if [ "${ROLE_SWAP:-0}" = 1 ]; then a_ep=$rep a_b=$rbucket a_env=$renv b_ep=$mep b_b=$mbucket b_env=$menv; fi
    # shellcheck disable=SC2034
    local args=(-e PYTHONDONTWRITEBYTECODE=1 -e "A_ENDPOINT=$a_ep" -e "A_BUCKET=$a_b" -e A_ENV=/c/a.env -e "B_ENDPOINT=$b_ep" -e "B_BUCKET=$b_b" -e B_ENV=/c/b.env
        -v "$a_env:/c/a.env:ro" -v "$b_env:/c/b.env:ro" -v "$CONSUMER_INIT_DIR:/init:ro" -v "$here/py/migrate.py:/tool/migrate.py:ro")
    two_nets "$CONSUMER_PYTHON_IMAGE" args python -I -B /tool/migrate.py "$@"
}
rc_step() { # rc_step <copy|sync|preview> [src net/creds swap]
    local s_ep=$mep s_b=$mbucket s_env=$menv d_ep=$rep d_b=$rbucket d_env=$renv
    if [ "${ROLE_SWAP:-0}" = 1 ]; then s_ep=$rep s_b=$rbucket s_env=$renv d_ep=$mep d_b=$mbucket d_env=$menv; fi
    # shellcheck disable=SC2034
    local args=(--entrypoint sh -e "SRC_ENDPOINT=$s_ep" -e "SRC_BUCKET=$s_b" -e "DST_ENDPOINT=$d_ep" -e "DST_BUCKET=$d_b"
        -v "$s_env:/creds/src.env:ro" -v "$d_env:/creds/dst.env:ro" -v "$here/migrate/rclone-inner.sh:/inner.sh:ro")
    two_nets "$CONSUMER_RCLONE_IMAGE" args /inner.sh "$@"
}
step() { echo "=== $*"; }
must() { "$@" || { echo "FAILED: $*"; fail=1; }; }

step "0 start clean: delete the test prefix on both sides"
rc_step clean mig/ > /dev/null 2>&1
step "1 seed MinIO with $n objects"
must py_step seed "$n"
step "2 first copy while the old system is live"
must rc_step copy mig/ 2>&1 | tail -n 3
step "3 writes during the window: add 20, modify 10, delete 5 on MinIO"
ROLE_SWAP=0 must py_step mutate A 20 10 5
step "4 freeze writes, preview the final sync, run it, verify"
must rc_step preview mig/ 2>&1 | tail -n 3
must rc_step sync mig/ 2>&1 | tail -n 3
out=$(py_step verify); echo "$out"
echo "$out" | grep >/dev/null "MIGRATION-VERIFY PASS" || fail=1
step "5 cutover: the application now writes to RustFS (add 15, modify 8, delete 4)"
# on this drill the tool's side A is MinIO, so mutate B
must py_step mutate B 15 8 4
step "6 rollback: copy the changes made after cutover back to MinIO, verify"
ROLE_SWAP=1 must rc_step preview mig/ 2>&1 | tail -n 3
ROLE_SWAP=1 must rc_step sync mig/ 2>&1 | tail -n 3
out=$(py_step verify); echo "$out"
echo "$out" | grep >/dev/null "MIGRATION-VERIFY PASS" || fail=1
step "7 negative check: change one object's metadata on RustFS, verify must fail"
must py_step corrupt B
out=$(py_step verify); echo "$out" | tail -n 1
echo "$out" | grep >/dev/null "MIGRATION-VERIFY FAIL" || { echo "verify did not notice the change"; fail=1; }
rc_step clean mig/ > /dev/null 2>&1
echo "MIGRATION-DRILL $([ $fail -eq 0 ] && echo PASS || echo FAIL)"
exit $fail
