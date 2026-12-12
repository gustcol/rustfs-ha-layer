#!/usr/bin/env bash
# gate-test.sh IMAGE WORKDIR: gate.sh in front of the layer's distributed stack. A data directory with the
# wrong owner must stop the gate (and the stack must not start); with the right owner the gate passes,
# the stack starts and answers a put and a get. Starts and removes containers named rustfs-preflight-gate*.
set -u
image=$1
work=$2
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tool=$(cd "$here/.." && pwd)
repo=$(cd "$tool/../.." && pwd)
stack="$repo/deploy/compose/distributed.yaml"
[[ -f $stack ]] || { echo "stack file not found: $stack" >&2; exit 2; }

g="$work/gate"
mkdir -p "$g"
port=${PREFLIGHT_TEST_GATE_PORT:-18090}
export RUSTFS_PROJECT_NAME="${PREFLIGHT_TEST_PREFIX:-rustfs-preflight-test}-gate"
export RUSTFS_IMAGE=$image
export RUSTFS_ACCESS_KEY=preflightgate$$
export RUSTFS_SECRET_KEY=preflightgatesecret$$abcdef
export HAPROXY_STATS_PASSWORD=preflightgatestats$$
export RUSTFS_PROXY_PORT=$port
export HAPROXY_STATS_PORT=$((port + 1))
export RUSTFS_WRITER_PORT=$((port + 2))

override="$g/override.yaml"
{
    echo "services:"
    for n in 0 1 2 3; do
        printf '  node%s:\n    volumes:\n      - type: bind\n        source: %s/n%s\n        target: /data\n' "$n" "$g" "$n"
    done
} > "$override"
for n in 0 1 2 3; do mkdir -p "$g/n$n"; chmod 0750 "$g/n$n"; done

own() { docker run --rm --pull never --name "${RUSTFS_PROJECT_NAME}-chown-$RANDOM" --cpus 0.5 --memory 64m --user 0 --entrypoint chown --mount "type=bind,src=$1,dst=/d" "$image" "$2" /d; }
compose=(docker compose -f "$stack" -f "$override")
down() { "${compose[@]}" down -v --remove-orphans > /dev/null 2>&1; }
trap down EXIT

# 1. bad: node2's directory belongs to the invoking user
for n in 0 1 3; do own "$g/n$n" 10001:10001; done
rc=0
"$tool/gate.sh" -f "$stack" -f "$override" --then "${compose[@]}" up -d --wait > "$g/bad.out" 2>&1 || rc=$?
if ((rc == 0)); then echo "gate let a bad data directory through"; cat "$g/bad.out"; exit 1; fi
if [[ -n $("${compose[@]}" ps -q 2> /dev/null) ]]; then echo "stack started despite the failed gate"; exit 1; fi
grep -q "ACC-WRITE" "$g/bad.out" || { echo "no ACC-WRITE line in the gate output"; cat "$g/bad.out"; exit 1; }
echo "gate refused (exit $rc) and nothing started"

# 2. good: all four owned by 10001
own "$g/n2" 10001:10001
"$tool/gate.sh" -f "$stack" -f "$override" --prom "$g/gate.prom" --then "${compose[@]}" up -d --wait > "$g/good.out" 2>&1 || { echo "gate or compose up failed"; tail -40 "$g/good.out"; exit 1; }
[[ -s $g/gate.prom ]] || { echo "no prom file from the gate"; exit 1; }
base="http://127.0.0.1:$port"
auth=(--aws-sigv4 "aws:amz:us-east-1:s3" --user "$RUSTFS_ACCESS_KEY:$RUSTFS_SECRET_KEY")
ready=0
for _ in $(seq 1 30); do
    if curl -sS -f "${auth[@]}" -X PUT "$base/pfgate" > /dev/null 2>&1; then ready=1; break; fi
    sleep 2
done
((ready)) || { echo "bucket create failed"; exit 1; }
printf 'hello preflight' | curl -sS -f "${auth[@]}" -X PUT --data-binary @- "$base/pfgate/obj" > /dev/null || { echo "put failed"; exit 1; }
got=$(curl -sS -f "${auth[@]}" "$base/pfgate/obj") || { echo "get failed"; exit 1; }
[[ $got == "hello preflight" ]] || { echo "get returned '$got'"; exit 1; }
echo "gate passed, stack started, put/get ok"
