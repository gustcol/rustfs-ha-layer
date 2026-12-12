#!/usr/bin/env bash
# Init tests on a running single-node stack: three runs, convergence from a different pre-existing
# policy, refusal on a public bucket policy, then a passing run again.
#
#   init-tests.sh <compose-dir> <secrets-dir> <network> <endpoint> <bucket>
# Needs the compose project variables (CONSUMER_PROJECT, CONSUMER_NETWORK, CONSUMER_SECRETS_DIR, CONSUMER_BUCKET) exported,
# and COMPOSE_FILES (array-less, space separated -f arguments) in $CONSUMER_COMPOSE_ARGS.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
cdir=${1:?compose dir}
sdir=${2:?secrets dir}
net=${3:?network}
endpoint=${4:?endpoint}
bucket=${5:?bucket}
fail=0
# shellcheck disable=SC2206
cargs=($CONSUMER_COMPOSE_ARGS)

run_init() { (cd "$cdir" && docker compose "${cargs[@]}" run --rm "${INIT_RUN_ARGS[@]}" init 2>&1 | grep -v '^ Container'); return "${PIPESTATUS[0]}"; }
INIT_RUN_ARGS=()
state() {
    # shellcheck disable=SC2034  # read by run_py in lib.sh
    PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "BUCKET=$bucket" -e ROOT_ACCESS_KEY_FILE=/s/root_access_key -e ROOT_SECRET_KEY_FILE=/s/root_secret_key -e APP_ACCESS_KEY_FILE=/s/app_access_key)
    PY_DOCKER_OPTS=(-v "$sdir/root_access_key:/s/root_access_key:ro" -v "$sdir/root_secret_key:/s/root_secret_key:ro" -v "$sdir/app_access_key:/s/app_access_key:ro")
    run_py "$net" "$here/py/state.py" "$@"
}
expect() { # expect <label> <wanted exit> <actual exit>
    if [ "$2" -eq "$3" ]; then echo "PASS $1 (exit $3)"; else echo "FAIL $1 (exit $3, wanted $2)"; fail=1; fi
}

for i in 1 2 3; do echo "--- run $i"; run_init; expect "init run $i" 0 $?; done
echo "--- converge from a pre-existing wider policy under the same name, a second policy attached, user disabled"
state preexisting
run_init; expect "init converges" 0 $?
state show | sed 's/"updatedAt":"[^"]*"//'
echo "--- public bucket policy: init must refuse"
state public
run_init; expect "init refuses a public bucket policy" 2 $?
state unpublic
echo "--- other public policy shapes: init must refuse each (even with the no-policy rule off)"
INIT_RUN_ARGS=(-e INIT_REQUIRE_NO_BUCKET_POLICY=false)
for shape in single-object aws-star aws-star-list wildcard-arn effect-lower not-principal; do
    state unpublic > /dev/null
    put=$(state shape "$shape")
    echo "$put"
    case $put in
    *" 204") run_init; expect "init refuses policy shape $shape" 2 $? ;;
    *) echo "PASS the server refuses to store policy shape $shape (the unit tests cover it): $put" ;;
    esac
done
echo "--- private bucket policy: refused by default, tolerated only when the rule is switched off"
state shape private
INIT_RUN_ARGS=()
run_init; expect "init refuses any bucket policy by default" 2 $?
INIT_RUN_ARGS=(-e INIT_REQUIRE_NO_BUCKET_POLICY=false)
run_init; expect "init tolerates a private policy with the rule off" 0 $?
INIT_RUN_ARGS=()
state unpublic
echo "--- policy removed again: init must pass"
run_init; expect "init passes after the public policy is gone" 0 $?
echo "RESULT $([ $fail -eq 0 ] && echo PASS || echo FAIL)"
exit $fail
