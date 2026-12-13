#!/usr/bin/env bash
# Paired, interleaved comparison of server variants (encryption, TLS, durability, KMS distance).
# Runs on the host that is measured. See README.md ("Paired suites") for the method.
#
#   HOST_LABEL=host-b SUITE=item1 SERVER_IMAGE=rustfs/rustfs:1.0.7 ./paired.sh
#
# What it does differently from run.sh: all variants of a suite are started once (each in its
# own container, own port, own data directory, same pinned CPU set, so only one of them is under
# load at any time). The plan is a list of blocks. A block is one cell (workload, size,
# concurrency) and one repetition; inside a block every variant runs once, back to back, in a
# shuffled order. The ratio of two variants is computed inside the block, so slow drift on the
# host hits both sides of a pair. A block that started or ran under heavy contention on the
# pinned cores is thrown away (kept under discarded/) and repeated.
#
# Everything this script creates is named rustfsha-encperf-*. It never touches other containers.
set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$HARNESS_DIR/lib/common.sh"

: "${HOST_LABEL:?set HOST_LABEL (host-a or host-b)}"
: "${SUITE:?set SUITE (a file name in suites/, without .sh)}"
PIN_FILE="${PIN_FILE:-$HARNESS_DIR/pin.$HOST_LABEL.conf}"
[ -r "$PIN_FILE" ] || die "pin file $PIN_FILE not found"
# shellcheck source=/dev/null
source "$PIN_FILE"
SUITE_FILE="$HARNESS_DIR/suites/$SUITE.sh"
[ -r "$SUITE_FILE" ] || die "suite file $SUITE_FILE not found"

: "${SERVER_IMAGE:?set SERVER_IMAGE}"
TOOLS_IMAGE="${TOOLS_IMAGE:-rustfsha-encperf-tools:1}"
BAO_IMAGE="${BAO_IMAGE:-openbao/openbao:2.6.6}"
PROXY_IMAGE="${PROXY_IMAGE:-python:3.12-alpine}"
DURATION="${DURATION:-15}"
WARMUP="${WARMUP:-3}"
REPS="${REPS:-7}"
SEED="${SEED:-20261212}"
BG_MAX_BUSY="${BG_MAX_BUSY:-30}"
BG_MAX_WAIT="${BG_MAX_WAIT:-15}"
CONTENTION_CORES="${CONTENTION_CORES:-5}"   # other tenants' busy cores (average over a cell) that make a block "heavy"
MAX_RETRY="${MAX_RETRY:-2}"
REGION="${REGION:-us-east-1}"
BUCKET="${BUCKET:-rustfsha-encperf}"
KEEP_RAW="${KEEP_RAW:-0}"
DRY_RUN="${DRY_RUN:-0}"
SOURCE_COMMIT="${SOURCE_COMMIT:-upstream-image}"
IMAGE_LABEL="${IMAGE_LABEL:-upstream-1.0.7}"
WORK_ROOT="${WORK_ROOT:-$HOME/rustfsha-encperf-20261212}"
DATA_ROOT="${ENCPERF_DATA_ROOT:-$WORK_ROOT/data}"
SERVER_MEM_LIMIT="${ENCPERF_SERVER_MEM_LIMIT:-8g}"
KMS_CPUS="${KMS_CPUS:?pin file must set KMS_CPUS}"
KMS_MEMS="${KMS_MEMS:?pin file must set KMS_MEMS}"
KMS_MEM_LIMIT="${KMS_MEM_LIMIT:-4g}"
PROXY_CPUS="${PROXY_CPUS:?pin file must set PROXY_CPUS}"
PORT_BASE="${PORT_BASE:-19531}"
KMS_PORT="${KMS_PORT:-19521}"
# NAME_PREFIX must start with rustfsha-encperf; a second prefix lets a smoke test run beside a measurement.
NAME_PREFIX="${NAME_PREFIX:-rustfsha-encperf}"
case "$NAME_PREFIX" in rustfsha-encperf*) ;; *) echo "NAME_PREFIX must start with rustfsha-encperf" >&2; exit 1 ;; esac
KMS_NAME=$NAME_PREFIX-kms
PROXY_NAME=$NAME_PREFIX-proxy
CLIENT_NAME=$NAME_PREFIX-client
KMS_KEY=rustfs-sse
USE_KMS=0
TRANSIT=0
KMS_DELAYS=""
VARIANTS=()
CELLS=()
# shellcheck source=/dev/null
source "$SUITE_FILE"
RUN_NAME="${RUN_NAME:-$(date -u +%Y%m%d-%H%M%S)-$SUITE}"
OUT_DIR="${OUT_DIR:-$WORK_ROOT/runs/$RUN_NAME}"
# shellcheck disable=SC2206
EXTRA_DOCKER_ARGS=(${CONTAINER_EXTRA_ARGS:-})
ENV_FILE="$WORK_ROOT/.env"
CLIENT_ENV_FILE="$WORK_ROOT/.env.client"
CA_DIR="$WORK_ROOT/tls-ca"
TLS_DIR="$WORK_ROOT/tls"

# shellcheck disable=SC2153
overlap=$({
    expand_set "$SERVER_CPUS"
    expand_set "$CLIENT_CPUS"
    expand_set "$KMS_CPUS"
    expand_set "$PROXY_CPUS"
} | sort -n | uniq -d | tr '\n' ' ')
[ -z "$overlap" ] || die "CPU sets overlap: $overlap"
SERVER_NCPU=$(count_set "$SERVER_CPUS")
CLIENT_NCPU=$(count_set "$CLIENT_CPUS")
KMS_NCPU=$(count_set "$KMS_CPUS")

# ---------------------------------------------------------------- variants and plan
declare -A V_TRANSPORT V_SSE V_DUR V_ROUTE V_HARD V_PORT
VNAMES=()
idx=0
for spec in "${VARIANTS[@]}"; do
    IFS=: read -r vn vt vs vd vr vh <<< "$spec"
    case "$vt" in plain | tls-classical | tls-hybrid) ;; *) die "variant $vn: bad transport $vt" ;; esac
    case "$vs" in none | sse-s3 | sse-c) ;; *) die "variant $vn: bad sse $vs" ;; esac
    case "$vd" in strict | relaxed | none) ;; *) die "variant $vn: bad durability $vd" ;; esac
    case "$vh" in on | off) ;; *) die "variant $vn: bad hardening flag $vh" ;; esac
    V_TRANSPORT[$vn]=$vt V_SSE[$vn]=$vs V_DUR[$vn]=$vd V_ROUTE[$vn]=$vr V_HARD[$vn]=$vh
    V_PORT[$vn]=$((PORT_BASE + idx))
    VNAMES+=("$vn")
    idx=$((idx + 1))
done

shuffle_lines() { # seed ; stdin -> stdin shuffled
    awk -v seed="$1" 'BEGIN { srand(seed) } { printf "%.9f\t%s\n", rand(), $0 }' | sort -n | cut -f2-
}

# One line per block: "<cell index> <rep>", shuffled with the suite seed.
plan() {
    local i rep
    for i in "${!CELLS[@]}"; do
        for rep in $(seq 1 "$REPS"); do echo "$i $rep"; done
    done | shuffle_lines "$SEED"
}

cell_id() { # "kind wl size conc variants" -> id
    local kind wl size conc _rest
    read -r kind wl size conc _rest <<< "$1"
    echo "${kind}_${wl}_${size}_c${conc}"
}

if [ "$DRY_RUN" = 1 ]; then
    n=0
    while read -r i rep; do
        n=$((n + 1))
        read -r kind wl size conc vlist <<< "${CELLS[$i]}"
        echo "block $n: $kind $wl $size c$conc rep $rep variants $vlist (order shuffled at run time)"
    done < <(plan)
    exit 0
fi

# ---------------------------------------------------------------- preflight
for c in docker python3 curl openssl awk; do command -v "$c" > /dev/null || die "missing command: $c"; done
for img in "$SERVER_IMAGE" "$TOOLS_IMAGE"; do
    docker image inspect "$img" > /dev/null 2>&1 || die "image $img not found locally"
done
if [ "$USE_KMS" = 1 ] || [ "$TRANSIT" = 1 ]; then
    docker image inspect "$BAO_IMAGE" > /dev/null 2>&1 || die "image $BAO_IMAGE not found locally"
fi
for n in "${VNAMES[@]}"; do
    if (echo > "/dev/tcp/127.0.0.1/${V_PORT[$n]}") 2> /dev/null; then die "port ${V_PORT[$n]} is in use"; fi
done
if (echo > "/dev/tcp/127.0.0.1/$KMS_PORT") 2> /dev/null; then die "port $KMS_PORT is in use"; fi
nd=$(wc -w <<< "$KMS_DELAYS")
[ $((KMS_PORT + 3 + nd)) -le "$PORT_BASE" ] || [ "$KMS_PORT" -gt $((PORT_BASE + ${#VNAMES[@]})) ] \
    || die "KMS_PORT $KMS_PORT and its delay proxies overlap the server ports from $PORT_BASE"
for n in "$KMS_NAME" "$PROXY_NAME" "$CLIENT_NAME" "${VNAMES[@]/#/$NAME_PREFIX-s-}"; do
    if docker inspect "$n" > /dev/null 2>&1; then die "container $n already exists"; fi
done

# Directories handed to the server user cannot be removed by the harness user: use a container.
rm_owned() {
    local d
    for d in "$@"; do
        [ -e "$d" ] || continue
        docker run --rm --network none -v "$(dirname "$d"):/p" "$TOOLS_IMAGE" rm -rf "/p/$(basename "$d")" 2> /dev/null || true
    done
}

rm_owned "$WORK_ROOT/kms"
mkdir -p "$OUT_DIR/cells" "$OUT_DIR/discarded" "$WORK_ROOT" "$DATA_ROOT"
umask 077
if [ ! -s "$ENV_FILE" ]; then
    {
        echo "RUSTFS_ACCESS_KEY=$(openssl rand -hex 12)"
        echo "RUSTFS_SECRET_KEY=$(openssl rand -hex 24)"
    } > "$ENV_FILE"
fi
chmod 600 "$ENV_FILE"
ACCESS_KEY=$(sed -n 's/^RUSTFS_ACCESS_KEY=//p' "$ENV_FILE")
SECRET_KEY=$(sed -n 's/^RUSTFS_SECRET_KEY=//p' "$ENV_FILE")
{
    echo "WARP_ACCESS_KEY=$ACCESS_KEY"
    echo "WARP_SECRET_KEY=$SECRET_KEY"
} > "$CLIENT_ENV_FILE"
chmod 600 "$CLIENT_ENV_FILE"
export ACCESS_KEY SECRET_KEY REGION

STARTED=()
SAMPLER_PID=""
KSAMPLER_PID=""
cleanup() {
    local rc=$?
    [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2> /dev/null || true
    [ -n "$KSAMPLER_PID" ] && kill "$KSAMPLER_PID" 2> /dev/null || true
    local n
    for n in "${STARTED[@]+"${STARTED[@]}"}"; do docker rm -f "$n" > /dev/null 2>&1 || true; done
    for n in "${VNAMES[@]}"; do
        case "$DATA_ROOT" in *rustfsha-encperf*) docker run --rm --network none -v "$DATA_ROOT:/d" "$TOOLS_IMAGE" rm -rf "/d/d-$n" 2> /dev/null || true ;; esac
    done
    # secrets and the throwaway CA are not kept
    rm_owned "$WORK_ROOT/kms" "$WORK_ROOT/tls"
    rm -rf "$WORK_ROOT/tls-ca" "$WORK_ROOT/.env" "$WORK_ROOT/.env.client" 2> /dev/null || true
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

server_ids() {
    local ids
    ids=$(docker run --rm --network none --entrypoint sh "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        "$SERVER_IMAGE" -c 'echo "$(id -u):$(id -g)"' 2> /dev/null || true)
    echo "${SERVER_UID_GID:-${ids:-0:0}}"
}
own_dir_ids() { docker run --rm --network none -v "$1:/d" "$TOOLS_IMAGE" sh -c "chown -R $3 /d && chmod $2 /d"; }
own_dir() { own_dir_ids "$1" "$2" "$SERVER_IDS"; }
SERVER_IDS=$(server_ids)

# throwaway CA and one server certificate (ECDSA P-256, SAN localhost and 127.0.0.1)
need_tls=0
for n in "${VNAMES[@]}"; do [ "${V_TRANSPORT[$n]}" != plain ] && need_tls=1; done
if [ "$need_tls" = 1 ] || [ "$USE_KMS" = 1 ] || [ "$TRANSIT" = 1 ]; then
    rm_owned "$TLS_DIR"
    rm -rf "$CA_DIR"
    mkdir -p "$TLS_DIR" "$CA_DIR"
    chmod 0700 "$CA_DIR"
    (
        cd "$CA_DIR" || exit 1
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout ca.key \
            -out ca.pem -days 30 -subj "/CN=perf-test-ca" 2> /dev/null
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$TLS_DIR/rustfs_key.pem" \
            -out server.csr -subj "/CN=localhost" 2> /dev/null
        printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\n' > ext.cnf
        openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
            -out "$TLS_DIR/rustfs_cert.pem" -days 30 -extfile ext.cnf 2> /dev/null
        chmod 0644 ca.pem
    )
    chmod 0600 "$TLS_DIR/rustfs_key.pem"
    chmod 0644 "$TLS_DIR/rustfs_cert.pem"
    own_dir "$TLS_DIR" 0700
fi

# ---------------------------------------------------------------- key server and delay proxies
# shellcheck source=lib/kms.sh
source "$HARNESS_DIR/lib/kms.sh"
declare -A KMS_URL
if [ "$USE_KMS" = 1 ] || [ "$TRANSIT" = 1 ]; then
    kms_start
    KMS_URL[direct]="https://127.0.0.1:$KMS_PORT"
    if [ -n "$KMS_DELAYS" ]; then
        proxy_cmd=""
        pport=$((KMS_PORT + 3))   # +1 is the OpenBao cluster port; servers start at PORT_BASE
        for d in $KMS_DELAYS; do
            proxy_cmd="$proxy_cmd python /p/delayproxy.py $pport $KMS_PORT $d &"
            KMS_URL[proxy$d]="https://127.0.0.1:$pport"
            pport=$((pport + 1))
        done
        docker run -d --name "$PROXY_NAME" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
            --cpuset-cpus "$PROXY_CPUS" --cpuset-mems "$KMS_MEMS" --cpus "$(count_set "$PROXY_CPUS")" \
            --memory 1g --memory-swap 1g --read-only -v "$HARNESS_DIR:/p:ro" \
            "$PROXY_IMAGE" sh -c "$proxy_cmd wait" > /dev/null
        STARTED+=("$PROXY_NAME")
        sleep 2
    fi
fi

# ---------------------------------------------------------------- servers
start_variant() {
    local n="$1" port="${V_PORT[$1]}" cname="$NAME_PREFIX-s-$1"
    local data="$DATA_ROOT/d-$n"
    mkdir -p "$data"
    own_dir "$data" 0700
    local -a args=(-e "RUSTFS_ADDRESS=127.0.0.1:$port" -e RUSTFS_VOLUMES=/data -e RUSTFS_CONSOLE_ENABLE=false
        -e RUSTFS_OBS_LOGGER_LEVEL=error -e "RUSTFS_DURABILITY_MODE=${V_DUR[$n]}")
    if [ "${V_TRANSPORT[$n]}" != plain ]; then
        args+=(-v "$TLS_DIR:/tls:ro" -e RUSTFS_TLS_PATH=/tls)
    fi
    if [ "$USE_KMS" = 1 ]; then
        local url="${KMS_URL[${V_ROUTE[$n]}]:-}"
        [ -n "$url" ] || die "variant $n: unknown KMS route ${V_ROUTE[$n]}"
        args+=(--env-file "$KMS_DIR/server.env" -v "$KMS_DIR/server:/kms:ro"
            -e RUSTFS_KMS_ENABLE=true -e RUSTFS_KMS_BACKEND=vault-transit -e "RUSTFS_KMS_VAULT_ADDRESS=$url"
            -e RUSTFS_KMS_VAULT_CA_CERT=/kms/ca.pem -e RUSTFS_KMS_VAULT_APPROLE_SECRET_ID_FILE=/kms/secret-id
            -e "RUSTFS_KMS_DEFAULT_KEY_ID=$KMS_KEY")
    fi
    if [ "${V_HARD[$n]}" = on ]; then
        # the runtime controls of the hardening override for one node (see the hardening branch)
        args+=(--read-only --cap-drop ALL --security-opt no-new-privileges:true
            --tmpfs "/tmp:rw,noexec,nosuid,nodev,size=64m,mode=1777" --init --pids-limit 2048
            --log-opt max-size=10m --log-opt max-file=3 --ulimit core=0 -e RUSTFS_OBS_LOG_DIRECTORY=)
    fi
    docker run -d --name "$cname" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        --cpuset-cpus "$SERVER_CPUS" --cpuset-mems "$SERVER_MEMS" --cpus "$SERVER_NCPU" \
        --memory "$SERVER_MEM_LIMIT" --memory-swap "$SERVER_MEM_LIMIT" --ulimit nofile=65536:65536 \
        --env-file "$ENV_FILE" "${args[@]}" -v "$data:/data" "$SERVER_IMAGE" > /dev/null
    STARTED+=("$cname")
}

base_url() { # variant
    local n="$1" s=http
    [ "${V_TRANSPORT[$n]}" != plain ] && s=https
    echo "$s://127.0.0.1:${V_PORT[$n]}"
}
curl_tls() { [ "${V_TRANSPORT[$1]}" != plain ] && echo "--cacert $CA_DIR/ca.pem" || true; }

wait_ready() {
    local n="$1" i url
    url=$(base_url "$n")
    for i in $(seq 1 90); do
        # shellcheck disable=SC2046
        if curl -sf $(curl_tls "$n") "$url/health/ready" > /dev/null 2>&1; then return 0; fi
        sleep 1
    done
    docker logs --tail 20 "$NAME_PREFIX-s-$n" >&2 || true
    die "server $n did not become ready"
}

create_bucket() {
    local n="$1" code
    # shellcheck disable=SC2046
    code=$(s3curl -s -o /dev/null -w '%{http_code}' -X PUT $(curl_tls "$n") "$(base_url "$n")/$BUCKET")
    case "$code" in 200 | 409) ;; *) die "bucket create failed on $n: HTTP $code" ;; esac
    # shellcheck disable=SC2046
    code=$(s3curl -s -o /dev/null -w '%{http_code}' -X PUT $(curl_tls "$n") "$(base_url "$n")/$BUCKET-put")
    case "$code" in 200 | 409) ;; *) die "put bucket create failed on $n: HTTP $code" ;; esac
}

# ---------------------------------------------------------------- measurement helpers
wait_quiet() {
    local waited=0 s c
    while true; do
        s=$(cpuset_busy_pct "$SERVER_CPUS" 1)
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

sample_state() { # prefix variant
    echo "$1_epoch=$(date +%s)"
    echo "$1_load=$(cut -d' ' -f1-3 /proc/loadavg)"
    echo "$1_mem_free_gib=$(awk '/^MemAvailable:/ {printf "%.1f", $2/1048576}' /proc/meminfo)"
}

gofor() { # transport -> GODEBUG value for the Go clients
    case "$1" in tls-classical) echo "tlsmlkem=0" ;; tls-hybrid) echo "tlsmlkem=1" ;; *) echo "" ;; esac
}
want_group() { case "$1" in tls-classical) echo X25519 ;; tls-hybrid) echo X25519MLKEM768 ;; *) echo none ;; esac; }
cg_flag() { case "$1" in tls-classical) echo x25519 ;; tls-hybrid) echo hybrid ;; *) echo default ;; esac; }

object_count() { # size -> number of objects for a GET set (kept small: the data set must stay far below RAM)
    case "$1" in 4KiB) echo 500 ;; 1MiB) echo 200 ;; 16MiB) echo 40 ;; *) echo 100 ;; esac
}

warp_args() { # variant wl size conc secs
    local n="$1" wl="$2" size="$3" conc="$4" secs="$5"
    # PUT runs write into their own bucket and leave the objects (--noclear): deleting tens of
    # thousands of objects after each cell costs more wall time than the cell itself and is not
    # what is measured. The data directories are removed when the run ends.
    local bucket="$BUCKET"
    [ "$wl" = put ] && bucket="$BUCKET-put"
    local -a common=(--host "127.0.0.1:${V_PORT[$n]}" --bucket "$bucket" --region "$REGION" --lookup path
        --no-color --full --concurrent "$conc" --duration "${secs}s" --benchdata /out/raw)
    [ "${V_TRANSPORT[$n]}" != plain ] && common+=(--tls)
    [ "$wl" = put ] && common+=(--noclear)
    case "${V_SSE[$n]}" in sse-s3) common+=(--sse-s3-encrypt) ;; sse-c) common+=(--encrypt) ;; esac
    case "$wl" in
        put) printf '%s\n' put "${common[@]}" --obj.size "$size" ;;
        get) printf '%s\n' get "${common[@]}" --obj.size "$size" --objects "$(object_count "$size")" ;;
        mixed)
            printf '%s\n' mixed "${common[@]}" --obj.size "$size" --objects 400 \
                --get-distrib 80 --put-distrib 20 --stat-distrib 0 --delete-distrib 0
            ;;
        *) die "unknown warp workload $wl" ;;
    esac
}

client_base() { # variant outdir -> prints the docker run prefix, one word per line
    local n="$1" dir="$2"
    printf '%s\n' docker run -d --name "$CLIENT_NAME" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        --cpuset-cpus "$CLIENT_CPUS" --cpuset-mems "$CLIENT_MEMS" --cpus "$CLIENT_NCPU" \
        --memory "$CLIENT_MEM_LIMIT" --memory-swap "$CLIENT_MEM_LIMIT" \
        --env-file "$CLIENT_ENV_FILE" -v "$dir:/out"
    if [ "${V_TRANSPORT[$n]}" != plain ]; then
        printf '%s\n' -v "$CA_DIR/ca.pem:/tls/ca.pem:ro" -e SSL_CERT_FILE=/tls/ca.pem -e "GODEBUG=$(gofor "${V_TRANSPORT[$n]}")"
    fi
}

probe_group() { # variant -> "group version" as the Go client of warp would negotiate it
    local n="$1" out
    [ "${V_TRANSPORT[$n]}" = plain ] && {
        echo "none none"
        return 0
    }
    out=$(docker run --rm --network host --cpuset-cpus "$CLIENT_CPUS" --cpuset-mems "$CLIENT_MEMS" \
        "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        -v "$CA_DIR/ca.pem:/tls/ca.pem:ro" -e "GODEBUG=$(gofor "${V_TRANSPORT[$n]}")" "$TOOLS_IMAGE" \
        connbench probe -addr "127.0.0.1:${V_PORT[$n]}" -ca /tls/ca.pem -groups default 2> /dev/null || true)
    python3 -I -c 'import json,sys
try:
    d = json.loads(sys.stdin.read())
    print(d.get("group", "error"), str(d.get("version", "error")).replace(" ", ""))
except ValueError:
    print("error error")' <<< "$out"
}

# Run one variant of a block. Arguments: kind wl size conc rep variant dir
run_variant_cell() {
    local kind="$1" wl="$2" size="$3" conc="$4" rep="$5" n="$6" dir="$7"
    mkdir -p "$dir"
    local meta="$dir/meta.txt" cname="$NAME_PREFIX-s-$6" grp
    grp=$(probe_group "$n")
    {
        echo "kind=$kind"
        echo "variant=$n"
        echo "transport=${V_TRANSPORT[$n]}"
        echo "sse=${V_SSE[$n]}"
        echo "durability=${V_DUR[$n]}"
        echo "kms_route=${V_ROUTE[$n]}"
        echo "hardening=${V_HARD[$n]}"
        echo "workload=$wl"
        echo "size=$size"
        echo "size_bytes=$(size_bytes "$size")"
        echo "concurrency=$conc"
        echo "rep=$rep"
        echo "duration_s=$DURATION"
        echo "warmup_s=$WARMUP"
        echo "client_ncpu=$CLIENT_NCPU"
        echo "server_ncpu=$SERVER_NCPU"
        echo "tls_group_expected=$(want_group "${V_TRANSPORT[$n]}")"
        echo "tls_group_probe=${grp% *}"
        echo "tls_version_probe=${grp#* }"
        wait_quiet
        sample_state pre
    } > "$meta"
    local srv_id srv_cg
    srv_id=$(docker inspect -f '{{.Id}}' "$cname")
    srv_cg=$(cgroup_dir "$srv_id") || die "cannot find the server cgroup"
    local errs_before
    errs_before=$(docker logs "$cname" 2>&1 | grep -c -i -E 'error|panic' || true)
    local -a base cmd
    mapfile -t base < <(client_base "$n" "$dir")
    local total=$((DURATION + WARMUP)) cid
    case "$kind" in
        warp)
            local -a wa
            mapfile -t wa < <(warp_args "$n" "$wl" "$size" "$conc" "$total")
            cid=$("${base[@]}" "$TOOLS_IMAGE" sh -c 'warp "$@" > /out/warp.log 2>&1; rc=$?; zstd -q -dc /out/raw.csv.zst > /out/raw.tsv 2>/dev/null; exit $rc' sh "${wa[@]}")
            ;;
        creq)
            local obj="creq-$size" url
            url=$(PERF_ACCESS_KEY="$ACCESS_KEY" PERF_SECRET_KEY="$SECRET_KEY" python3 -I "$HARNESS_DIR/presign.py" "$(base_url "$n")" "$BUCKET" "$obj" "$REGION")
            cmd=(connbench req -url "$url" -groups "$(cg_flag "${V_TRANSPORT[$n]}")" -c "$conc" -d "$DURATION" -warmup "$WARMUP")
            [ "${V_TRANSPORT[$n]}" != plain ] && cmd+=(-ca /tls/ca.pem)
            cid=$("${base[@]}" "$TOOLS_IMAGE" sh -c '"$@" > /out/conn.json 2> /out/conn.err' sh "${cmd[@]}")
            ;;
        hs)
            cmd=(connbench hs -addr "127.0.0.1:${V_PORT[$n]}" -ca /tls/ca.pem -groups "$(cg_flag "${V_TRANSPORT[$n]}")" -c "$conc" -d "$DURATION" -warmup "$WARMUP")
            [ "$wl" = hsres ] && cmd+=(-resume)
            cid=$("${base[@]}" "$TOOLS_IMAGE" sh -c '"$@" > /out/conn.json 2> /out/conn.err' sh "${cmd[@]}")
            ;;
        *) die "unknown cell kind $kind" ;;
    esac
    STARTED+=("$CLIENT_NAME")
    local cli_cg
    cli_cg=$(cgroup_dir "$cid") || die "cannot find the client cgroup"
    local stop="$dir/.stop"
    rm -f "$stop"
    sampler "$dir/samples.txt" "$srv_cg" "$cli_cg" "$stop" "$SERVER_CPUS" "$CLIENT_CPUS" &
    SAMPLER_PID=$!
    if [ "$USE_KMS" = 1 ]; then
        kms_sampler "$dir/kms_samples.txt" "$KMS_CG" "$stop" &
        KSAMPLER_PID=$!
    fi
    local rc
    rc=$(docker wait "$cid")
    touch "$stop"
    wait "$SAMPLER_PID" 2> /dev/null || true
    SAMPLER_PID=""
    if [ -n "$KSAMPLER_PID" ]; then
        wait "$KSAMPLER_PID" 2> /dev/null || true
        KSAMPLER_PID=""
    fi
    docker rm -f "$CLIENT_NAME" > /dev/null 2>&1 || true
    local k
    for k in "${!STARTED[@]}"; do [ "${STARTED[$k]}" = "$CLIENT_NAME" ] && unset 'STARTED[k]'; done
    STARTED=("${STARTED[@]}")
    {
        echo "client_exit=$rc"
        sample_state post
        echo "server_error_lines=$(($(docker logs "$cname" 2>&1 | grep -c -i -E 'error|panic' || true) - errs_before))"
    } >> "$meta"
    if [ "$kind" = warp ]; then
        python3 -I "$HARNESS_DIR/summarize.py" cell "$dir" || log "WARNING: could not summarize $dir"
    else
        python3 "$HARNESS_DIR/paired.py" conncell "$dir" || log "WARNING: could not summarize $dir"
    fi
    if [ "$KEEP_RAW" != 1 ]; then rm -f "$dir/raw.tsv" "$dir/raw.csv.zst"; fi
}

kms_sampler() { # out cgroup stop
    while [ ! -e "$3" ]; do
        printf '%s %s\n' "$(date +%s.%N)" "$(cg_cpu_usec "$2")" >> "$1"
        sleep 1
    done
}

# One block: every variant of the cell once, in shuffled order. Repeats the block (and keeps the
# discarded attempt) when the pinned cores were heavily used by other tenants.
run_block() { # cellindex rep blockno
    local ci="$1" rep="$2" bn="$3"
    local kind wl size conc vlist
    read -r kind wl size conc vlist <<< "${CELLS[$ci]}"
    local id bdir attempt=0 v verdict
    id="$(cell_id "${CELLS[$ci]}")_r$rep"
    bdir="$OUT_DIR/cells/$id"
    if [ -e "$bdir/block.txt" ] && grep -q '^status=' "$bdir/block.txt"; then
        log "skip $id (done)"
        return 0
    fi
    while true; do
        rm -rf "$bdir"
        mkdir -p "$bdir"
        local order
        order=$(tr ',' '\n' <<< "$vlist" | shuffle_lines "$((SEED + bn * 7 + attempt))" | tr '\n' ' ')
        {
            echo "ref=${vlist%%,*}"
            echo "variants=$vlist"
            echo "order=$order"
            echo "attempt=$attempt"
        } > "$bdir/block.txt"
        log "block $bn/$TOTAL $id attempt $attempt order: $order"
        for v in $order; do
            run_variant_cell "$kind" "$wl" "$size" "$conc" "$rep" "$v" "$bdir/$v"
        done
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
        mv "$bdir" "$OUT_DIR/discarded/${id}_a${attempt}"
        attempt=$((attempt + 1))
    done
}

# ---------------------------------------------------------------- Transit alone (no RustFS)
run_transit() {
    local token ct plain
    token=$(cat "$KMS_DIR/bench-token")
    plain=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
    local tenv="$KMS_DIR/bench.env"
    (
        umask 077
        printf 'T=%s\n' "$token" > "$tenv"
    )
    ct=$(docker run --rm --network host --env-file "$tenv" -v "$CA_DIR/ca.pem:/tls/ca.pem:ro" "$TOOLS_IMAGE" sh -c \
        "curl -s --cacert /tls/ca.pem -H \"X-Vault-Token: \$T\" -d '{\"plaintext\":\"$plain\"}' https://127.0.0.1:$KMS_PORT/v1/transit/encrypt/$KMS_KEY" \
        | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["data"]["ciphertext"])')
    local url="https://127.0.0.1:$KMS_PORT/v1/transit"
    local ops=(encrypt decrypt) concs=(1 16 64) lines=() op c r
    for op in "${ops[@]}"; do for c in "${concs[@]}"; do for r in $(seq 1 "$REPS"); do lines+=("$op $c $r"); done; done; done
    local kcg
    kcg=$(cgroup_dir "$(docker inspect -f '{{.Id}}' "$KMS_NAME")")
    while read -r op c r; do
        local dir="$OUT_DIR/cells/transit_${op}_c${c}_r$r/bao"
        [ -e "$dir/cell.json" ] && continue
        mkdir -p "$dir"
        log "transit $op c$c rep $r"
        local body
        if [ "$op" = encrypt ]; then body="{\"plaintext\":\"$plain\"}"; else body="{\"ciphertext\":\"$ct\"}"; fi
        {
            echo "kind=transit"
            echo "variant=bao"
            echo "workload=http1"
            echo "size=32B"
            echo "size_bytes=32"
            echo "concurrency=$c"
            echo "rep=$r"
            echo "duration_s=$DURATION"
            echo "warmup_s=0"
            echo "client_ncpu=$CLIENT_NCPU"
            echo "server_ncpu=$KMS_NCPU"
            echo "op=$op"
            wait_quiet
            sample_state pre
        } > "$dir/meta.txt"
        local cid
        cid=$(docker run -d --name "$CLIENT_NAME" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
            --cpuset-cpus "$CLIENT_CPUS" --cpuset-mems "$CLIENT_MEMS" --cpus "$CLIENT_NCPU" --memory "$CLIENT_MEM_LIMIT" --memory-swap "$CLIENT_MEM_LIMIT" \
            --env-file "$tenv" -v "$dir:/out" -v "$CA_DIR/ca.pem:/tls/ca.pem:ro" "$TOOLS_IMAGE" sh -c \
            "exec oha -z ${DURATION}s -w -c $c --no-tui --output-format json -m POST -H \"X-Vault-Token: \$T\" -H 'Content-Type: application/json' -d '$body' --cacert /tls/ca.pem $url/$op/$KMS_KEY > /out/oha.json")
        STARTED+=("$CLIENT_NAME")
        local ccg
        ccg=$(cgroup_dir "$cid")
        local stop="$dir/.stop"
        rm -f "$stop"
        sampler "$dir/samples.txt" "$kcg" "$ccg" "$stop" "$KMS_CPUS" "$CLIENT_CPUS" &
        SAMPLER_PID=$!
        local rc
        rc=$(docker wait "$cid")
        touch "$stop"
        wait "$SAMPLER_PID" 2> /dev/null || true
        SAMPLER_PID=""
        docker rm -f "$CLIENT_NAME" > /dev/null 2>&1 || true
        local k
        for k in "${!STARTED[@]}"; do [ "${STARTED[$k]}" = "$CLIENT_NAME" ] && unset 'STARTED[k]'; done
        STARTED=("${STARTED[@]}")
        {
            echo "client_exit=$rc"
            sample_state post
            echo "server_error_lines=0"
        } >> "$dir/meta.txt"
        python3 -I "$HARNESS_DIR/summarize.py" cell "$dir" || true
    done < <(printf '%s\n' "${lines[@]}" | shuffle_lines "$SEED")
    rm -f "$tenv"
}

# ---------------------------------------------------------------- main
TOTAL=$(plan | wc -l | tr -d ' ')
{
    echo "run_name=$RUN_NAME"
    echo "host_label=$HOST_LABEL"
    echo "suite=$SUITE"
    echo "image_label=$IMAGE_LABEL"
    echo "duration_s=$DURATION"
    echo "warmup_s=$WARMUP"
    echo "reps=$REPS"
    echo "seed=$SEED"
    echo "variants=${VARIANTS[*]}"
    echo "server_ncpu=$SERVER_NCPU"
    echo "client_ncpu=$CLIENT_NCPU"
    echo "kms_ncpu=$KMS_NCPU"
    echo "server_mem_limit=$SERVER_MEM_LIMIT"
    echo "client_mem_limit=$CLIENT_MEM_LIMIT"
    echo "bg_max_busy_pct=$BG_MAX_BUSY"
    echo "contention_cores=$CONTENTION_CORES"
    echo "max_retry=$MAX_RETRY"
    echo "host_cpus=$(nproc)"
    echo "container_extra_args=${CONTAINER_EXTRA_ARGS:-none}"
    echo "use_kms=$USE_KMS"
    echo "kms_delays_ms=${KMS_DELAYS:-none}"
    echo "load_at_start=$(cut -d' ' -f1-3 /proc/loadavg)"
    echo "started_utc=$(date -u +%FT%TZ)"
} > "$OUT_DIR/run.txt"

# storage facts and fsync latency on the data path
if command -v findmnt > /dev/null; then
    {
        echo "fstype=$(findmnt -no FSTYPE -T "$DATA_ROOT" 2> /dev/null || echo unknown)"
        src=$(findmnt -no SOURCE -T "$DATA_ROOT" 2> /dev/null || true)
        case "$(findmnt -no FSTYPE -T "$DATA_ROOT" 2> /dev/null)" in
            zfs)
                zfs get -H -o property,value sync,compression,recordsize,logbias,primarycache,atime "$src" 2> /dev/null | tr '\t' '=' || true
                ;;
            *)
                dev=$(lsblk -no PKNAME "$src" 2> /dev/null | head -1 || true)
                [ -n "$dev" ] && echo "device_rotational=$(cat "/sys/block/$dev/queue/rotational" 2> /dev/null || echo ?)"
                [ -n "$dev" ] && echo "device_transport=$(lsblk -dno TRAN "/dev/$dev" 2> /dev/null || echo ?)"
                ;;
        esac
    } > "$OUT_DIR/storage.txt"
fi
python3 -I "$HARNESS_DIR/fsprobe.py" "$DATA_ROOT/fsprobe" 400 4096 > "$OUT_DIR/fsprobe.json" || true

for n in "${VNAMES[@]}"; do start_variant "$n"; done
for n in "${VNAMES[@]}"; do
    wait_ready "$n"
    create_bucket "$n"
done
log "all ${#VNAMES[@]} servers ready"
KMS_CG=""
if [ "$USE_KMS" = 1 ]; then KMS_CG=$(cgroup_dir "$(docker inspect -f '{{.Id}}' "$KMS_NAME")"); fi

# idle CPU of every server (all of them are up all the time)
for n in "${VNAMES[@]}"; do
    cg=$(cgroup_dir "$(docker inspect -f '{{.Id}}' "$NAME_PREFIX-s-$n")")
    a=$(cg_cpu_usec "$cg")
    sleep 5
    b=$(cg_cpu_usec "$cg")
    echo "idle_cores_$n=$(awk -v a="$a" -v b="$b" 'BEGIN { printf "%.3f", (b - a) / 5e6 }')" >> "$OUT_DIR/run.txt"
done
python3 -I "$HARNESS_DIR/manifest.py" --out "$OUT_DIR/manifest.json" --host-label "$HOST_LABEL" \
    --data-root "$DATA_ROOT" --server-image "$SERVER_IMAGE" --tools-image "$TOOLS_IMAGE" \
    --source-commit "$SOURCE_COMMIT" --note "storage=${STORAGE_NOTE:-}" --note "cpu=${CPU_NOTE:-}" \
    --note "key_backend=${BAO_IMAGE}" --note "image_label=$IMAGE_LABEL" || log "manifest failed"

# objects for the connection-per-request cells, and a warmup of every server
for n in "${VNAMES[@]}"; do
    for spec in "${CELLS[@]}"; do
        read -r kind _wl size _conc vlist <<< "$spec"
        [ "$kind" = creq ] || continue
        case ",$vlist," in *",$n,"*) ;; *) continue ;; esac
        tmp=$(mktemp)
        head -c "$(size_bytes "$size")" /dev/urandom > "$tmp"
        # shellcheck disable=SC2046
        s3curl -sf -X PUT $(curl_tls "$n") -T "$tmp" -o /dev/null "$(base_url "$n")/$BUCKET/creq-$size" || die "upload for creq failed on $n"
        rm -f "$tmp"
    done
done
mkdir -p "$OUT_DIR/warmup"
for n in "${VNAMES[@]}"; do
    log "warmup $n"
    mapfile -t base < <(client_base "$n" "$OUT_DIR/warmup")
    mapfile -t wa < <(warp_args "$n" put 1MiB 16 8)
    cid=$("${base[@]}" "$TOOLS_IMAGE" sh -c 'warp "$@" > /out/warm.log 2>&1' sh "${wa[@]}")
    STARTED+=("$CLIENT_NAME")
    docker wait "$cid" > /dev/null
    docker rm -f "$CLIENT_NAME" > /dev/null 2>&1 || true
    for k in "${!STARTED[@]}"; do [ "${STARTED[$k]}" = "$CLIENT_NAME" ] && unset 'STARTED[k]'; done
    STARTED=("${STARTED[@]}")
done
rm -rf "$OUT_DIR/warmup"

START_EPOCH=$(date +%s)
bn=0
while read -r ci rep; do
    bn=$((bn + 1))
    log "elapsed $(($(date +%s) - START_EPOCH))s"
    run_block "$ci" "$rep" "$bn"
done < <(plan)
if [ "$TRANSIT" = 1 ]; then run_transit; fi

echo "finished_utc=$(date -u +%FT%TZ)" >> "$OUT_DIR/run.txt"
echo "load_at_end=$(cut -d' ' -f1-3 /proc/loadavg)" >> "$OUT_DIR/run.txt"
python3 "$HARNESS_DIR/paired.py" report "$OUT_DIR" || log "report failed"
log "Done. Results in $OUT_DIR"
