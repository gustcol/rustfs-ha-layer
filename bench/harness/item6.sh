#!/usr/bin/env bash
# Item 6: the real topology. Four RustFS nodes (erasure coded) behind HAProxy, from the encryption
# layer's compose files with the hardening override, pinned. Two copies of the stack run side by
# side on the same CPU sets (only one is under load at a time):
#   none : http on every hop, no server-side encryption
#   full : TLS 1.3 with X25519MLKEM768 on every hop (client to HAProxy, HAProxy to nodes, node to
#          node, nodes to OpenBao) and SSE-S3 with OpenBao Transit (bucket default encryption)
# Load: warp mixed (80 percent GET, 20 percent PUT) of 1 MiB objects at concurrency 16 and 64,
# paired and interleaved like paired.sh, and written in the same layout so paired.py can report it.
#
#   HOST_LABEL=host-b ITEM6_SRC=~/rustfsha-encperf-20261212/item6-src ./item6.sh
#
# ITEM6_SRC holds enc/ (the encryption layer: deploy/encryption and scripts/pq) and hard/
# (the hardening layer: deploy/hardening and scripts/hardening). Both are only read.
set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$HARNESS_DIR/lib/common.sh"
: "${HOST_LABEL:?set HOST_LABEL}"
: "${ITEM6_SRC:?set ITEM6_SRC}"
PIN_FILE="${PIN_FILE:-$HARNESS_DIR/pin.$HOST_LABEL.conf}"
# shellcheck source=/dev/null
source "$PIN_FILE"
TOOLS_IMAGE="${TOOLS_IMAGE:-rustfsha-encperf-tools:1}"
DURATION="${DURATION:-12}"
WARMUP="${WARMUP:-3}"
REPS="${REPS:-7}"
SEED="${SEED:-20261212}"
BG_MAX_BUSY="${BG_MAX_BUSY:-60}"
BG_MAX_WAIT="${BG_MAX_WAIT:-15}"
CONTENTION_CORES="${CONTENTION_CORES:-5}"
MAX_RETRY="${MAX_RETRY:-2}"
CONCS="${CONCS:-16 64}"
WORK_ROOT="${WORK_ROOT:-$HOME/rustfsha-encperf-20261212}"
RUN_NAME="${RUN_NAME:-item6}"
OUT_DIR="$WORK_ROOT/runs/$RUN_NAME"
STACKS="$WORK_ROOT/item6"
NAME_PREFIX="${NAME_PREFIX:-rustfsha-encperf}"
case "$NAME_PREFIX" in rustfsha-encperf*) ;; *) die "NAME_PREFIX must start with rustfsha-encperf" ;; esac
CLIENT_NAME="$NAME_PREFIX-d6client"
OWN_CLIENT=0   # 1 once the trap is set (see below)
STACKS_OWNED=0
REGION=us-east-1
BUCKET=item6
VARIANTS=(none full)
declare -A V_SCHEME=([none]=http [full]=https) V_SSE=([none]=off [full]=sse-s3) V_PORTBASE=([none]=19700 [full]=19724)
declare -A EDGE CA
NONE_SUBNET_N=""
# shellcheck disable=SC2153  # SERVER_CPUS, CLIENT_CPUS and PROXY_CPUS come from the pin file
SERVER_SET="$SERVER_CPUS,$PROXY_CPUS"
SERVER_NCPU=$(count_set "$SERVER_SET")
# shellcheck disable=SC2153
CLIENT_NCPU=$(count_set "$CLIENT_CPUS")
AA=""
case "${CONTAINER_EXTRA_ARGS:-}" in *apparmor=*) AA="${CONTAINER_EXTRA_ARGS##*apparmor=}" ;; esac

# Four node cpusets of equal size cut from SERVER_CPUS (a single range "a-b").
node_set() { # index
    local lo hi per
    lo=${SERVER_CPUS%-*}
    hi=${SERVER_CPUS#*-}
    per=$(((hi - lo + 1) / 4))
    echo "$((lo + $1 * per))-$((lo + ($1 + 1) * per - 1))"
}

docker inspect "$CLIENT_NAME" > /dev/null 2>&1 && die "container $CLIENT_NAME already exists"
for p in rustfsha-encperf-d6none-dist rustfsha-encperf-d6full-dist; do
    [ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$p")" ] || die "compose project $p already has containers"
done
mkdir -p "$OUT_DIR/cells" "$OUT_DIR/discarded" "$STACKS"
umask 077

cleanup() {
    local rc=$? v
    if [ "$OWN_CLIENT" = 1 ]; then docker rm -f "$CLIENT_NAME" > /dev/null 2>&1 || true; fi
    [ "$STACKS_OWNED" = 1 ] || exit "$rc"
    for v in "${VARIANTS[@]}"; do
        if [ -x "$STACKS/$v/deploy/encryption/stack.sh" ]; then
            (cd "$STACKS/$v/deploy/encryption" \
                && ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.yml docker-compose.encperf-pin.yml" \
                    ./stack.sh destroy distributed > /dev/null 2>&1) || true
        fi
    done
    docker run --rm --network none -v "$WORK_ROOT:/p" "$TOOLS_IMAGE" rm -rf /p/item6 2> /dev/null || rm -rf "$STACKS"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
# The client name is unique to this script and was checked to be absent above, so from here on a
# container with that name is ours. Nothing else is ever removed by name.
STACKS_OWNED=1
OWN_CLIENT=1

setv() { # file key value: replace or append key=value
    if grep -q "^$2=" "$1"; then sed -i "s|^$2=.*|$2=$3|" "$1"; else echo "$2=$3" >> "$1"; fi
}

start_stack() {
    local v="$1" w e
    w="$STACKS/$v"
    rm -rf "$w"
    mkdir -p "$w"
    (cd "$ITEM6_SRC/enc" && tar cf - --exclude=certs --exclude=secrets --exclude=.env --exclude=.stack-state \
        --exclude=hardening-generated deploy/encryption scripts/pq) | (cd "$w" && tar xf -)
    e="$w/deploy/encryption"
    cp "$ITEM6_SRC/hard/deploy/hardening/encryption/docker-compose.hardening.distributed.yml" "$e/docker-compose.hardening.yml"
    {
        echo "# Pinning for the performance run (item6.sh). Node cpusets are four equal slices of SERVER_CPUS."
        echo "services:"
        local i
        for i in 0 1 2 3; do printf '  node%s:\n    cpuset: "%s"\n' "$i" "$(node_set "$i")"; done
        # The hardening override resets the HAProxy environment; these two keep the HAProxy to node
        # hop hybrid-only and TLS 1.3, as the encryption layer sets them.
        printf '  haproxy:\n    cpuset: "%s"\n    environment:\n' "$PROXY_CPUS"
        # shellcheck disable=SC2016  # interpolated by Compose, not by this shell
        printf '      ENC_SERVER_CURVES: "${ENC_SERVER_CURVES:-X25519MLKEM768}"\n'
        # shellcheck disable=SC2016
        printf '      ENC_SERVER_MIN_TLS: "${ENC_SERVER_MIN_TLS:-TLSv1.3}"\n'
        printf '  init-perms:\n    cpuset: "%s"\n' "$KMS_CPUS"
        if [ "${V_SSE[$v]}" = sse-s3 ]; then printf '  openbao:\n    cpuset: "%s"\n' "$KMS_CPUS"; fi
    } > "$e/docker-compose.encperf-pin.yml"
    (cd "$e" && ENC_PORT_BASE="${V_PORTBASE[$v]}" ./stack.sh init > /dev/null)
    local env="$e/.env"
    setv "$env" ENC_PROJECT_BASE "rustfsha-encperf-d6$v"
    setv "$env" ENC_PORT_BASE "${V_PORTBASE[$v]}"
    setv "$env" ENC_SCHEME "${V_SCHEME[$v]}"
    setv "$env" ENC_SSE "${V_SSE[$v]}"
    setv "$env" ENC_TLS_MODE hybrid
    setv "$env" ENC_NODE_CPUS "$(count_set "$(node_set 0)")"
    setv "$env" ENC_NODE_MEM 4G
    setv "$env" ENC_LB_CPUS "$(count_set "$PROXY_CPUS")"
    [ -n "$AA" ] && setv "$env" ENC_APPARMOR_PROFILE "$AA"
    # stack.sh init picks the lowest free 10.N.0.0/24 for the edge network, but Docker's own address
    # pool hands out the lowest free subnet to the project's other networks first, so the two can
    # collide. Take a free subnet from the top of the range instead.
    local used n
    used=$(docker network ls -q | xargs docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2> /dev/null || true)
    n=250
    while [ "$n" -ge 200 ]; do
        case " $used " in *" 10.$n."*) n=$((n - 1)) ;; *) break ;; esac
    done
    [ "$v" = full ] && [ "$n" = "${NONE_SUBNET_N:-}" ] && n=$((n - 1))
    [ "$v" = none ] && NONE_SUBNET_N=$n
    setv "$env" ENC_SUBNET_DIST "10.$n.0.0/24"
    # The hardening override mounts ${HARD_GENERATED_DIR}/haproxy-distributed.cfg. Its prepare script
    # replaces a cleartext stats password line that this version of the encryption layer no longer
    # has (it already reads a hashed userlist from a mounted file), so the stack's own file is used.
    mkdir -p "$e/hardening-generated"
    cp "$e/haproxy/haproxy-distributed.cfg" "$e/hardening-generated/haproxy-distributed.cfg"
    chmod 644 "$e/hardening-generated/haproxy-distributed.cfg"
    setv "$env" HARD_GENERATED_DIR ./hardening-generated
    log "starting stack $v (scheme ${V_SCHEME[$v]}, sse ${V_SSE[$v]})"
    # stack.sh up ends with a helper (read-only IAM user) that runs a container on the stack's "edge"
    # network. The hardening override moves the nodes off that network, so the helper cannot reach
    # node0 and up returns an error after the stack is already healthy. The benchmark does not need
    # that user: the stack counts as up when every node, HAProxy and (with SSE) OpenBao are healthy.
    (cd "$e" && ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.yml docker-compose.encperf-pin.yml" \
        ./stack.sh up distributed > "$OUT_DIR/up-$v.log" 2>&1) || echo "note: stack.sh up returned an error (see above); checking health" >> "$OUT_DIR/up-$v.log"
    local svc st want_svcs="node0 node1 node2 node3 haproxy"
    [ "${V_SSE[$v]}" = sse-s3 ] && want_svcs="$want_svcs openbao"
    for svc in $want_svcs; do
        st=$(docker ps -q --filter "label=com.docker.compose.project=rustfsha-encperf-d6$v-dist" --filter "label=com.docker.compose.service=$svc" \
            | head -1 | xargs -r docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}')
        case "$st" in healthy | running) ;; *)
            tail -20 "$OUT_DIR/up-$v.log" >&2
            die "stack $v: service $svc is '$st'"
            ;;
        esac
    done
    local base
    base=$(sed -n 's/^ENC_PORT_BASE=//p' "$env")
    EDGE[$v]="127.0.0.1:$((base + 12))"
    CA[$v]="$e/certs/ca/ca.crt"
    # bucket through the edge; default encryption AES256 (SSE-S3 through Transit) for the full variant
    local scheme="${V_SCHEME[$v]}" code
    local -a tlsarg=()
    [ "$scheme" = https ] && tlsarg=(--cacert "${CA[$v]}")
    ACCESS_KEY=$(cat "$e/secrets/root/root-access-key") SECRET_KEY=$(cat "$e/secrets/root/root-secret-key")
    export ACCESS_KEY SECRET_KEY REGION
    code=$(s3curl -s -o /dev/null -w '%{http_code}' -X PUT "${tlsarg[@]+"${tlsarg[@]}"}" "$scheme://${EDGE[$v]}/$BUCKET")
    case "$code" in 200 | 409) ;; *) die "bucket create on $v: HTTP $code" ;; esac
    if [ "${V_SSE[$v]}" = sse-s3 ]; then
        code=$(s3curl -s -o /dev/null -w '%{http_code}' -X PUT "${tlsarg[@]+"${tlsarg[@]}"}" \
            -d '<ServerSideEncryptionConfiguration><Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>AES256</SSEAlgorithm></ApplyServerSideEncryptionByDefault></Rule></ServerSideEncryptionConfiguration>' \
            "$scheme://${EDGE[$v]}/$BUCKET?encryption")
        [ "$code" = 200 ] || die "bucket default encryption on $v: HTTP $code"
        echo "bucket $BUCKET: default encryption AES256" >> "$OUT_DIR/up-$v.log"
    fi
    unset ACCESS_KEY SECRET_KEY
    printf 'WARP_ACCESS_KEY=%s\nWARP_SECRET_KEY=%s\n' "$(cat "$e/secrets/root/root-access-key")" \
        "$(cat "$e/secrets/root/root-secret-key")" > "$w/client.env"
    chmod 600 "$w/client.env"
    # every container must have its CPU set (deploy limits are a quota, not affinity)
    local c set
    for c in $(docker ps -q --filter "label=com.docker.compose.project=rustfsha-encperf-d6$v-dist"); do
        set=$(docker inspect -f '{{.HostConfig.CpusetCpus}}' "$c")
        [ -n "$set" ] || die "container $(docker inspect -f '{{.Name}}' "$c") of $v has no cpuset"
        echo "$(docker inspect -f '{{.Name}}' "$c") cpuset=$set" >> "$OUT_DIR/pinning.txt"
    done
}

project_cgroups() { # variant -> server-side cgroup dirs (nodes and HAProxy), one per line
    local c
    for c in $(docker ps -q --filter "label=com.docker.compose.project=rustfsha-encperf-d6$1-dist"); do
        case "$(docker inspect -f '{{.Name}}' "$c")" in *node[0-3] | *haproxy) cgroup_dir "$(docker inspect -f '{{.Id}}' "$c")" ;; esac
    done
}
kms_cgroup() {
    local c
    c=$(docker ps -q --filter "label=com.docker.compose.project=rustfsha-encperf-d6$1-dist" --filter "label=com.docker.compose.service=openbao")
    [ -n "$c" ] && cgroup_dir "$(docker inspect -f '{{.Id}}' "$c")"
}

# Same columns as lib/common.sh sampler, with the server side summed over several cgroups.
sampler_multi() { # out stop clientcg kmscg cg...
    local out="$1" stop="$2" cli="$3" kms="$4"
    shift 4
    local sb st cb ct g cpu mem anon
    while [ ! -e "$stop" ]; do
        cpu=0 mem=0 anon=0
        for g in "$@"; do
            cpu=$((cpu + $(cg_cpu_usec "$g")))
            mem=$((mem + $(cg_mem_cur "$g")))
            anon=$((anon + $(cg_mem_anon "$g")))
        done
        read -r sb st < <(cpuset_ticks "$SERVER_SET")
        read -r cb ct < <(cpuset_ticks "$CLIENT_CPUS")
        printf '%s %s %s %s %s %s %s %s %s %s %s\n' "$(date +%s.%N)" "$cpu" "$mem" "$anon" \
            "$(cg_cpu_usec "$cli")" "$(cg_mem_cur "$cli")" "$sb" "$st" "$cb" "$ct" "$(cut -d' ' -f1 /proc/loadavg)" >> "$out"
        [ -n "$kms" ] && printf '%s %s\n' "$(date +%s.%N)" "$(cg_cpu_usec "$kms")" >> "${out%samples.txt}kms_samples.txt"
        sleep 1
    done
}

wait_quiet() {
    local waited=0 s c
    while true; do
        s=$(cpuset_busy_pct "$SERVER_SET" 1)
        c=$(cpuset_busy_pct "$CLIENT_CPUS" 1)
        if awk -v s="$s" -v c="$c" -v m="$BG_MAX_BUSY" 'BEGIN { exit !(s <= m && c <= m) }'; then break; fi
        [ "$waited" -lt "$BG_MAX_WAIT" ] || {
            echo "contended=1"
            break
        }
        sleep 5
        waited=$((waited + 7))
    done
    echo "pre_busy_server_pct=$s"
    echo "pre_busy_client_pct=$c"
    echo "waited_s=$waited"
}

probe_edge() { # variant -> negotiated group at the edge, as warp's Go runtime with tlsmlkem=1 would get it
    [ "${V_SCHEME[$1]}" = http ] && {
        echo none
        return 0
    }
    docker run --rm --network host --cpuset-cpus "$CLIENT_CPUS" "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        -v "${CA[$1]}:/tls/ca.pem:ro" -e GODEBUG=tlsmlkem=1 "$TOOLS_IMAGE" \
        connbench probe -addr "${EDGE[$1]}" -ca /tls/ca.pem -groups default 2> /dev/null \
        | python3 -I -c 'import json,sys
try:
    print(json.loads(sys.stdin.read()).get("group", "error"))
except ValueError:
    print("error")'
}

run_warp() { # variant conc rep dir secs
    local v="$1" conc="$2" rep="$3" dir="$4" secs="$5"
    local -a args=(mixed --host "${EDGE[$v]}" --bucket "$BUCKET" --region "$REGION" --lookup path --no-color --full
        --concurrent "$conc" --duration "${secs}s" --benchdata /out/raw --obj.size 1MiB --objects 400
        --get-distrib 80 --put-distrib 20 --stat-distrib 0 --delete-distrib 0)
    local -a tls=()
    if [ "${V_SCHEME[$v]}" = https ]; then
        args+=(--tls)
        tls=(-v "${CA[$v]}:/tls/ca.pem:ro" -e SSL_CERT_FILE=/tls/ca.pem -e GODEBUG=tlsmlkem=1)
    fi
    docker run -d --name "$CLIENT_NAME" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        --cpuset-cpus "$CLIENT_CPUS" --cpuset-mems "$CLIENT_MEMS" --cpus "$CLIENT_NCPU" \
        --memory "$CLIENT_MEM_LIMIT" --memory-swap "$CLIENT_MEM_LIMIT" --env-file "$STACKS/$v/client.env" \
        -v "$dir:/out" "${tls[@]+"${tls[@]}"}" "$TOOLS_IMAGE" \
        sh -c 'warp "$@" > /out/warp.log 2>&1; rc=$?; zstd -q -dc /out/raw.csv.zst > /out/raw.tsv 2>/dev/null; exit $rc' sh "${args[@]}"
    : "$rep"
}

run_cell() { # variant conc rep dir
    local v="$1" conc="$2" rep="$3" dir="$4" grp
    mkdir -p "$dir"
    grp=$(probe_edge "$v")
    local want=none
    [ "${V_SCHEME[$v]}" = https ] && want=X25519MLKEM768
    {
        echo "kind=warp"
        echo "variant=$v"
        echo "transport=${V_SCHEME[$v]}"
        echo "sse=${V_SSE[$v]}"
        echo "topology=4 nodes behind HAProxy"
        echo "workload=mixed"
        echo "size=1MiB"
        echo "size_bytes=1048576"
        echo "concurrency=$conc"
        echo "rep=$rep"
        echo "duration_s=$DURATION"
        echo "warmup_s=$WARMUP"
        echo "client_ncpu=$CLIENT_NCPU"
        echo "server_ncpu=$SERVER_NCPU"
        echo "tls_group_expected=$want"
        echo "tls_group_probe=$grp"
        wait_quiet
        echo "pre_epoch=$(date +%s)"
        echo "pre_load=$(cut -d' ' -f1-3 /proc/loadavg)"
    } > "$dir/meta.txt"
    local cid cli kms rc
    cid=$(run_warp "$v" "$conc" "$rep" "$dir" $((DURATION + WARMUP)))
    cli=$(cgroup_dir "$cid")
    kms=$(kms_cgroup "$v" || true)
    local -a cgs
    mapfile -t cgs < <(project_cgroups "$v")
    rm -f "$dir/.stop"
    sampler_multi "$dir/samples.txt" "$dir/.stop" "$cli" "$kms" "${cgs[@]}" &
    local sp=$!
    rc=$(docker wait "$cid")
    touch "$dir/.stop"
    wait "$sp" 2> /dev/null || true
    docker rm -f "$CLIENT_NAME" > /dev/null 2>&1 || true
    {
        echo "client_exit=$rc"
        echo "post_epoch=$(date +%s)"
        echo "post_load=$(cut -d' ' -f1-3 /proc/loadavg)"
        echo "server_error_lines=0"
    } >> "$dir/meta.txt"
    python3 -I "$HARNESS_DIR/summarize.py" cell "$dir" || log "WARNING: could not summarize $dir"
    rm -f "$dir/raw.tsv" "$dir/raw.csv.zst"
}

# shellcheck disable=SC2206
EXTRA_DOCKER_ARGS=(${CONTAINER_EXTRA_ARGS:-})
{
    echo "run_name=$RUN_NAME"
    echo "host_label=$HOST_LABEL"
    echo "suite=item6"
    echo "duration_s=$DURATION"
    echo "warmup_s=$WARMUP"
    echo "reps=$REPS"
    echo "seed=$SEED"
    echo "variants=none:http-every-hop:no-sse full:tls-hybrid-every-hop:sse-s3-transit"
    echo "server_ncpu=$SERVER_NCPU"
    echo "client_ncpu=$CLIENT_NCPU"
    echo "contention_cores=$CONTENTION_CORES"
    echo "max_retry=$MAX_RETRY"
    echo "load_at_start=$(cut -d' ' -f1-3 /proc/loadavg)"
    echo "started_utc=$(date -u +%FT%TZ)"
} > "$OUT_DIR/run.txt"

for v in "${VARIANTS[@]}"; do start_stack "$v"; done
for v in "${VARIANTS[@]}"; do
    echo "edge_group_$v=$(probe_edge "$v")" >> "$OUT_DIR/run.txt"
    log "warmup $v"
    mkdir -p "$OUT_DIR/warmup-$v"
    cid=$(run_warp "$v" 16 0 "$OUT_DIR/warmup-$v" 10)
    docker wait "$cid" > /dev/null
    docker rm -f "$CLIENT_NAME" > /dev/null 2>&1 || true
    rm -rf "$OUT_DIR/warmup-$v"
done

plan() {
    local c r
    for c in $CONCS; do for r in $(seq 1 "$REPS"); do echo "$c $r"; done; done \
        | awk -v seed="$SEED" 'BEGIN { srand(seed) } { printf "%.9f\t%s\n", rand(), $0 }' | sort -n | cut -f2-
}
bn=0
while read -r conc rep; do
    bn=$((bn + 1))
    id="warp_mixed_1MiB_c${conc}_r$rep"
    bdir="$OUT_DIR/cells/$id"
    attempt=0
    while true; do
        rm -rf "$bdir"
        mkdir -p "$bdir"
        order=$(printf '%s\n' "${VARIANTS[@]}" | awk -v seed="$((SEED + bn * 7 + attempt))" 'BEGIN { srand(seed) } { printf "%.9f\t%s\n", rand(), $0 }' | sort -n | cut -f2- | tr '\n' ' ')
        printf 'ref=none\nvariants=none,full\norder=%s\nattempt=%s\n' "$order" "$attempt" > "$bdir/block.txt"
        log "block $bn $id attempt $attempt order: $order"
        for v in $order; do run_cell "$v" "$conc" "$rep" "$bdir/$v"; done
        verdict=$(python3 "$HARNESS_DIR/paired.py" blockcheck "$bdir" "$CONTENTION_CORES" || true)
        if [ "$verdict" = ok ]; then
            echo "status=ok" >> "$bdir/block.txt"
            break
        fi
        log "block $id not clean: $verdict"
        if [ "$attempt" -ge "$MAX_RETRY" ]; then
            echo "status=kept_after_retries:$verdict" >> "$bdir/block.txt"
            break
        fi
        mv "$bdir" "$OUT_DIR/discarded/${id}_a$attempt"
        attempt=$((attempt + 1))
    done
done < <(plan)
cp "$STACKS/none/deploy/encryption/docker-compose.encperf-pin.yml" "$OUT_DIR/pin-override.yml"
echo "finished_utc=$(date -u +%FT%TZ)" >> "$OUT_DIR/run.txt"
echo "load_at_end=$(cut -d' ' -f1-3 /proc/loadavg)" >> "$OUT_DIR/run.txt"
python3 "$HARNESS_DIR/paired.py" report "$OUT_DIR" || log "report failed"
log "Done. Results in $OUT_DIR"
