#!/usr/bin/env bash
# Release gate for the single-application RustFS profile. Needs only Docker on the machine that runs it.
# Touches only keys that start with nt-ci- and removes them again. One PASS, FAIL or SKIP line per check and a final
# result line; exit status 1 if any check failed. Runs in under ten minutes without ACC_DESTRUCTIVE.
#
# Inputs (environment):
#   ACC_ENDPOINT      endpoint the application uses, e.g. http://rustfs:9000          (required)
#   ACC_BUCKET        the application bucket                                         (required)
#   ACC_CREDS         file with S3_ACCESS_KEY= and S3_SECRET_KEY= lines, restricted user (required)
#   ACC_NETWORK       Docker network the test containers join (default: host network). On the cluster the nodes sit on a
#                     separate backend network (HAProxy has the alias on both): use the backend network when ACC_NODE_URLS is set
#   ACC_CA            CA file for an https endpoint (optional)
#   ACC_ROOT_CREDS    same format, root account (optional): enables the denied-outside-the-bucket checks against a real
#                     second bucket and the multipart policy check
#   ACC_NODE_URLS     comma list of direct node URLs, e.g. http://node0:9000,http://node1:9000,... (optional, cluster):
#                     enables the IAM propagation check (needs ACC_ROOT_CREDS and ACC_POLICY_NAME)
#   ACC_POLICY_NAME   name of the application policy (default app-<bucket>)
#   ACC_VOLUMES       space separated Docker volume names of the data volumes (optional): enables the erasure bound check
#   ACC_NODES         space separated node container names (optional): enables the durability setting check; with
#                     ACC_DESTRUCTIVE=1 also the kill cycles (kills those containers!)
#   ACC_MULTIPART_ACTIONS  true when the stack runs with the multipart actions in the policy (default true, like the profile): the
#                     multipart check expects the list and abort calls to work; with false it only records what the key can do
#   ACC_DESTRUCTIVE   1 to run the kill cycles (default 0)
#   ACC_KILL_CYCLES   number of kill cycles (default 3)
#   ACC_ERASURE_OVERWRITE  1 to wait for an overwritten 3 MiB object to disappear (up to 330 s, default 1 when ACC_VOLUMES is set)
#   ACC_WORKDIR       scratch directory for logs (default: a temporary directory, removed at the end)
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
need docker

endpoint=${ACC_ENDPOINT:?set ACC_ENDPOINT}
bucket=${ACC_BUCKET:?set ACC_BUCKET}
creds=${ACC_CREDS:?set ACC_CREDS}
net=${ACC_NETWORK:-host}
ca=${ACC_CA:-}
rootcreds=${ACC_ROOT_CREDS:-}
policy=${ACC_POLICY_NAME:-app-$bucket}
work=${ACC_WORKDIR:-$(mktemp -d)}
[ -n "${ACC_WORKDIR:-}" ] || trap 'rm -rf "$work"' EXIT
mkdir -p "$work"
# only the owner may enter the scratch directory: it holds the root credentials split into single-value files
chmod 700 "$work"
for f in "$creds" ${rootcreds:+"$rootcreds"}; do [ -r "$f" ] || die "cannot read $f"; done

pass=0 fail=0 skip=0
report() { # report <id> <status> <detail>
    case $2 in
        PASS) pass=$((pass + 1)) ;;
        FAIL) fail=$((fail + 1)) ;;
        SKIP) skip=$((skip + 1)) ;;
    esac
    echo "$2 $1${3:+ :: $3}"
}
run_check() { # run_check <id> <log> <rc>
    if [ "$3" -eq 0 ]; then report "$1" PASS "$(tail -n 1 "$2" | cut -c1-160)"; else
        report "$1" FAIL "$(grep -m3 -E '^(FAIL|RESULT)' "$2" | tr '\n' ' ' | cut -c1-300)"
    fi
}

other=""
rootenv() { # PY_ENV and PY_DOCKER_OPTS for the root-side tools
    PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "BUCKET=$bucket" -e "POLICY_NAME=$policy" -e ROOT_ACCESS_KEY_FILE=/s/ra -e ROOT_SECRET_KEY_FILE=/s/rs -e APP_ACCESS_KEY_FILE=/s/aa -e S3_CA_FILE=${ca:+/s/ca.pem})
    PY_DOCKER_OPTS=(-v "$work/ra:/s/ra:ro" -v "$work/rs:/s/rs:ro" -v "$work/aa:/s/aa:ro")
    [ -z "$ca" ] || PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro")
    # shellcheck disable=SC2034
    PY_NETWORK=$net
}
if [ -n "$rootcreds" ]; then
    # split the env files into single-value files the Python tools read
    umask 077
    grep '^S3_ACCESS_KEY=' "$rootcreds" | cut -d= -f2- | tr -d '\n' > "$work/ra"
    grep '^S3_SECRET_KEY=' "$rootcreds" | cut -d= -f2- | tr -d '\n' > "$work/rs"
    grep '^S3_ACCESS_KEY=' "$creds" | cut -d= -f2- | tr -d '\n' > "$work/aa"
    # the test containers run as uid 10001. As root: hand the files to that uid, read-only, never world-readable.
    # As another user: they stay 0600 and owned by that user, so a container cannot read them; run the gate as root
    # (or with a Docker user that maps to 10001) when ACC_ROOT_CREDS is used. The directory is 0700 in both cases.
    if [ "$(id -u)" -eq 0 ]; then chown "$CONSUMER_UID:$CONSUMER_GID" "$work/ra" "$work/rs" "$work/aa"; chmod 400 "$work/ra" "$work/rs" "$work/aa"; fi
    other=nt-ci-other-$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')
    rootenv
    if run_py "$net" "$here/py/state.py" mkbucket "$other" > "$work/mk.log" 2>&1; then :; else other=""; fi
fi
cleanup_other() {
    if [ -n "$other" ]; then
        rootenv
        run_py "$net" "$here/py/state.py" rmbucket "$other" > /dev/null 2>&1
    fi
}
trap 'cleanup_other; rm -f "$work/ra" "$work/rs" "$work/aa"; [ -n "${ACC_WORKDIR:-}" ] || rm -rf "$work"' EXIT

# ---- item 4: seven operations with the SDK, checksums, metadata, sizes, listing, delete, denied operations
sdk_prepare > "$work/prep.log" 2>&1 || { report item4.sdk-prepare FAIL "npm ci failed: $(tail -n 1 "$work/prep.log")"; }
BATTERY_SKIP='' bash "$here/run-sdk.sh" "$net" "$endpoint" "$bucket" "$creds" "$other" "$ca" > "$work/sdk.log" 2>&1
rc=$?
while IFS= read -r line; do
    case $line in
        PASS\ * | FAIL\ *) report "item4.sdk.$(echo "$line" | cut -d' ' -f2)" "${line%% *}" "$(echo "$line" | sed 's/^[A-Z]* [^ ]* :: //' | cut -c1-120)" ;;
    esac
done < "$work/sdk.log"
[ -n "$other" ] || report item4.sdk.denied-other-bucket SKIP "no ACC_ROOT_CREDS: the other-bucket checks used a bucket name that does not exist"
run_check item4.sdk-battery "$work/sdk.log" "$rc"

# ---- item 4: rclone as the restricted user (same endpoint, a second prefix as the backup target)
BKP_SUFFIX=-bkp BKP_SAME_ENDPOINT=1 bash "$here/run-rclone.sh" "$([ "${ACC_MULTIPART_ACTIONS:-true}" = true ] && echo multipart || echo base)" "$net" "$endpoint" "$bucket" "$creds" "$net" "$endpoint" "$bucket" "$creds" "$ca" > "$work/rclone.log" 2>&1
run_check item4.rclone "$work/rclone.log" $?

# ---- item 2/3 effects visible from outside: anonymous access refused, init policy is in force
PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "BUCKET=$bucket" -e "S3_CA_FILE=${ca:+/s/ca.pem}")
PY_DOCKER_OPTS=()
[ -z "$ca" ] || PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro")
cat > "$work/anon.py" << 'PY'
import os, sys, uuid
sys.path.insert(0, "/init")
from s3admin import Client
c = Client(os.environ["S3_ENDPOINT"], ca_file=os.environ.get("S3_CA_FILE", ""))
b = os.environ["BUCKET"]
l = c.request("GET", f"/{b}", {"list-type": "2"}, anonymous=True).status
g = c.request("GET", f"/{b}/nt-ci-anon-{uuid.uuid4().hex}", anonymous=True).status
print(f"anonymous list={l} anonymous get={g}")
sys.exit(0 if (l, g) == (403, 403) else 1)
PY
chmod 644 "$work/anon.py"
run_py "$net" "$work/anon.py" > "$work/anon.log" 2>&1
run_check item3.bucket-not-public "$work/anon.log" $?

# ---- item 3: the application key cannot use STS (explicit Deny of sts:* in the init policy)
PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env -e "S3_CA_FILE=${ca:+/s/ca.pem}")
PY_DOCKER_OPTS=(-v "$creds:/s/app.env:ro")
[ -z "$ca" ] || PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro")
run_py "$net" "$here/py/sts_check.py" > "$work/sts.log" 2>&1
run_check item3.sts-denied "$work/sts.log" $?

# ---- item 3 (T12 h, f, g): clock skew, server-side encryption, interrupted multipart, all as the service key
t12_check() { # t12_check <id> <mode>; extra mounts in PY_DOCKER_OPTS; exit 3 from the tool means "could not judge"
    run_py "$net" "$here/py/t12_extra.py" "$2" > "$work/t12-$2.log" 2>&1
    local rc=$?
    if [ "$rc" -eq 3 ]; then report "$1" SKIP "$(grep -m1 '^INFO' "$work/t12-$2.log" | cut -c1-200)"; else run_check "$1" "$work/t12-$2.log" "$rc"; fi
}
PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env -e "EXPECT_MULTIPART_ACTIONS=${ACC_MULTIPART_ACTIONS:-true}" -e "S3_CA_FILE=${ca:+/s/ca.pem}")
PY_DOCKER_OPTS=(-v "$creds:/s/app.env:ro")
[ -z "$ca" ] || PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro")
t12_check item3.clock-skew skew
if [ -n "$rootcreds" ]; then
    PY_ENV+=(-e ROOT_ACCESS_KEY_FILE=/s/ra -e ROOT_SECRET_KEY_FILE=/s/rs)
    PY_DOCKER_OPTS+=(-v "$work/ra:/s/ra:ro" -v "$work/rs:/s/rs:ro")
fi
t12_check item3.multipart-uploads multipart
if [ -n "${ACC_VOLUMES:-}" ]; then
    i=0
    for v in $ACC_VOLUMES; do PY_DOCKER_OPTS+=(-v "$v:/vols/$i:ro"); i=$((i + 1)); done
fi
t12_check item3.sse-no-kms sse

# ---- item 6: erasure bound (needs the data volumes)
if [ -n "${ACC_VOLUMES:-}" ]; then
    over=${ACC_ERASURE_OVERWRITE:-1}
    export ACC_DUMMY=1
    cat > "$work/erasure-acc.py" << 'PY'
import os, secrets, sys, time
sys.path.insert(0, "/tool")
import erasure
c = erasure.client()
b = os.environ["S3_BUCKET"]
ok = True
for name, size in (("inline", 2048), ("big", 3 * 1024 * 1024)):
    key = f"nt-ci-erasure-acc-{name}-{secrets.token_hex(3)}"
    m = erasure.mk_marker()
    erasure.put(c, key, erasure.body(size, m))
    before = len(erasure.scan(m))
    c.request("DELETE", f"/{b}/{key}")
    t = erasure.wait_gone(m, 30, time.monotonic())
    print(f"delete {name}: present_before={before} gone_after={t}")
    ok = ok and before > 0 and t is not None and t < 30
if os.environ.get("OVER") == "1":
    key = f"nt-ci-erasure-acc-over-{secrets.token_hex(3)}"
    m = erasure.mk_marker()
    erasure.put(c, key, erasure.body(3 * 1024 * 1024, m))
    erasure.put(c, key, erasure.body(3 * 1024 * 1024, erasure.mk_marker()))
    t = erasure.wait_gone(m, 330, time.monotonic())
    print(f"overwrite big: gone_after={t}")
    ok = ok and t is not None and t < 330
    c.request("DELETE", f"/{b}/{key}")
print("RESULT", "PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
PY
    chmod 644 "$work/erasure-acc.py"
    PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env -e "OVER=$over" -e "S3_CA_FILE=${ca:+/s/ca.pem}")
    PY_DOCKER_OPTS=(-v "$creds:/s/app.env:ro" -v "$here/py/erasure.py:/tool/erasure.py:ro")
    [ -z "$ca" ] || PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro")
    i=0
    for v in $ACC_VOLUMES; do PY_DOCKER_OPTS+=(-v "$v:/vols/$i:ro"); i=$((i + 1)); done
    run_py "$net" "$work/erasure-acc.py" > "$work/erasure.log" 2>&1
    run_check item6.erasure-bound "$work/erasure.log" $?
else
    report item6.erasure-bound SKIP "set ACC_VOLUMES to the data volume names"
fi

# ---- item 10: IAM propagation across nodes
if [ -n "${ACC_NODE_URLS:-}" ] && [ -n "$rootcreds" ]; then
    rootenv
    PY_ENV+=(-e "NODES=$ACC_NODE_URLS" -e "S3_BUCKET=$bucket" -e MAXWAIT=60)
    run_py "$net" "$here/py/iamprop.py" 5 > "$work/iam.log" 2>&1
    rc=$?
    # pass when no change stayed invisible and the slowest observed propagation was under 10 s
    max=$(grep -E '^(create|detach|attach|disable|delete)' "$work/iam.log" | sed -n 's/.*max=\([0-9.]*\).*/\1/p' | sort -n | tail -n 1)
    never=$(grep -E '^(create|detach|attach|disable|delete)' "$work/iam.log" | sed -n 's/.*never=\([0-9]*\).*/\1/p' | sort -n | tail -n 1)
    if [ "$rc" -eq 0 ] && [ "${never:-1}" = 0 ] && awk -v m="${max:-999}" 'BEGIN{exit !(m < 10)}'; then
        report item10.iam-propagation PASS "slowest change visible on every node after ${max} s, none missing"
    else
        report item10.iam-propagation FAIL "max=${max:-?} s never=${never:-?} (see log)"
    fi
else
    report item10.iam-propagation SKIP "set ACC_NODE_URLS and ACC_ROOT_CREDS (cluster only)"
fi

# ---- item 5: durability setting, and kill cycles when allowed
if [ -n "${ACC_NODES:-}" ]; then
    okd=0
    # the output is captured first: "grep -q" closes the pipe at the first match, and with pipefail the writer's
    # SIGPIPE would turn a match into a failure on a log of any size
    for n in $ACC_NODES; do
        nlog=$(docker logs "$n" 2>&1)
        nenv=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$n")
        if grep -q '"message":"Storage durability mode resolved".*"mode":"strict"' <<< "$nlog" \
            && ! grep -q -E '^RUSTFS_(DURABILITY_MODE|DRIVE_SYNC_ENABLE)=' <<< "$nenv"; then okd=$((okd + 1)); fi
    done
    # shellcheck disable=SC2086
    total=$(echo $ACC_NODES | wc -w)
    noover=0
    for n in $ACC_NODES; do
        nenv=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$n")
        grep -q -E '^RUSTFS_(DURABILITY_MODE|DRIVE_SYNC_ENABLE)=' <<< "$nenv" || noover=$((noover + 1))
    done
    if [ "$okd" -eq "$total" ]; then
        report item5.durability-strict PASS "log says mode=strict, no override variable set"
    elif [ "$noover" -ne "$total" ]; then
        report item5.durability-strict FAIL "a durability override variable is set"
    else
        report item5.durability-strict SKIP "the start-up line is not in the container log (it is logged at info level; the profile default level is warn, or the log rotated); no override variable is set, so the default (strict) applies"
    fi
    # data directory ownership: nothing in the node's data mount may belong to a user other than the node's own
    # (a leftover from the image, or a file written by another user, would be a surprise for a shared host)
    badown=0 ownchecked=0 owndetail=""
    for n in $ACC_NODES; do
        nuid=$(docker inspect -f '{{.Config.User}}' "$n" | cut -d: -f1)
        vol=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$n")
        if [ -z "$nuid" ] || [ -z "$vol" ]; then owndetail="$owndetail $n:no-uid-or-volume"; continue; fi
        ownchecked=$((ownchecked + 1))
        # read-only mount; root with only the capability to read through directories the node's user owns
        other=$(docker run --rm --pull never --user 0 --cap-drop ALL --cap-add DAC_READ_SEARCH --security-opt no-new-privileges:true --read-only \
            -v "$vol:/v:ro" --entrypoint find "$CONSUMER_PYTHON_IMAGE" /v ! -user "$nuid" 2>&1 | head -n 5)
        if [ -n "$other" ]; then badown=$((badown + 1)); owndetail="$owndetail $n:uid-not-$nuid:$(echo "$other" | head -n 1 | cut -c1-80)"; fi
    done
    if [ "$ownchecked" -eq 0 ]; then
        report item5.data-ownership SKIP "no /data volume found on the node containers"
    elif [ "$badown" -eq 0 ]; then
        report item5.data-ownership PASS "every file in the data volume belongs to the node user"
    else
        report item5.data-ownership FAIL "files owned by another user:$owndetail"
    fi
    if [ "${ACC_DESTRUCTIVE:-0}" = 1 ]; then
        mkdir -p "$work/kill"
        # shellcheck disable=SC2086
        bash "$here/kill-cycles.sh" "${ACC_KILL_CYCLES:-3}" "$net" "$endpoint" "$bucket" "$creds" "$work/kill" $ACC_NODES > "$work/kill.log" 2>&1
        run_check item5.kill-cycles "$work/kill.log" $?
    else
        report item5.kill-cycles SKIP "ACC_DESTRUCTIVE=1 kills the node containers"
    fi
else
    report item5.durability-strict SKIP "set ACC_NODES to the node container names"
    report item5.kill-cycles SKIP "needs ACC_NODES and ACC_DESTRUCTIVE=1"
fi

echo "ACCEPTANCE $([ "$fail" -eq 0 ] && echo PASS || echo FAIL) passed=$pass failed=$fail skipped=$skip"
[ "$fail" -eq 0 ]
