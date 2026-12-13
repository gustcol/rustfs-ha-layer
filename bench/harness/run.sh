#!/usr/bin/env bash
# Performance harness for an S3 server (RustFS) in a container.
# Runs on the host that is being measured. See README.md for the method and the switches.
#
#   HOST_LABEL=host-b SERVER_IMAGE=rustfsha-perf:a106e0d ./run.sh
#
# Everything this script creates is named rustfsha-perf-*. It never touches other containers.
set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$HARNESS_DIR/lib/common.sh"

# ---------------------------------------------------------------- configuration
: "${HOST_LABEL:?set HOST_LABEL (for example host-a or host-b)}"
PIN_FILE="${PIN_FILE:-$HARNESS_DIR/pin.$HOST_LABEL.conf}"
[ -r "$PIN_FILE" ] || die "pin file $PIN_FILE not found"
# shellcheck source=/dev/null
source "$PIN_FILE"

: "${SERVER_IMAGE:?set SERVER_IMAGE (a local image reference)}"
TOOLS_IMAGE="${TOOLS_IMAGE:-rustfsha-perf-tools:warp1.8.2-oha1.17.0}"
SERVER_KIND="${SERVER_KIND:-rustfs}"   # rustfs | minio (what SERVER_IMAGE contains)
TRANSPORT="${TRANSPORT:-plain}"     # plain | tls-classical | tls-hybrid
SSE="${SSE:-none}"                  # none | sse-s3 | sse-c | sse-kms (bucket default, needs KMS_KEY_ID)
KEY_BACKEND="${KEY_BACKEND:-none}"  # label only: none | local | kms | hsm ...
TOPOLOGY="${TOPOLOGY:-single}"      # single | replicas-behind-haproxy | cluster
SOURCE_COMMIT="${SOURCE_COMMIT:-unknown}"
IMAGE_LABEL="${IMAGE_LABEL:-snapshot}"
PROFILE="${PROFILE:-quick}"         # quick | full
case "$PROFILE" in
    quick) : "${DURATION:=20}" "${WARMUP:=5}" "${REPS:=3}" ;;
    full) : "${DURATION:=120}" "${WARMUP:=15}" "${REPS:=5}" ;;
    *) die "PROFILE must be quick or full" ;;
esac
WORKLOADS="${WORKLOADS:-put get range mixed list mpart http1}"
SIZES="${SIZES:-4KiB 64KiB 1MiB 16MiB}"
CONCS="${CONCS:-1 16 64}"
MPART_CONCS="${MPART_CONCS:-1 4}"
RANGE_CONCS="${RANGE_CONCS:-$CONCS}"
MIXED_CONCS="${MIXED_CONCS:-$CONCS}"
LIST_CONCS="${LIST_CONCS:-$CONCS}"
HTTP1_SIZES="${HTTP1_SIZES:-4KiB 1MiB}"
MIXED_SIZE="${MIXED_SIZE:-1MiB}"
SEED="${SEED:-20261212}"
PORT="${PORT:-19431}"
CONSOLE_PORT="${CONSOLE_PORT:-$((PORT + 1))}"   # minio only
REGION="${REGION:-us-east-1}"
BUCKET="${BUCKET:-rustfsha-perf}"
BG_MAX_BUSY="${BG_MAX_BUSY:-30}"    # percent busy on our cores before a cell starts
BG_MAX_WAIT="${BG_MAX_WAIT:-180}"   # seconds to wait for a quieter moment
KEEP_RAW="${KEEP_RAW:-0}"
KEEP_DATA="${KEEP_DATA:-0}"
SERVER_EXTRA_ENV="${SERVER_EXTRA_ENV:-}"   # space separated KEY=VALUE passed to the server
RUN_NAME="${RUN_NAME:-$(date -u +%Y%m%d-%H%M%S)-${IMAGE_LABEL}-${TRANSPORT}-${SSE}}"
WORK_ROOT="${WORK_ROOT:-$HOME/rustfsha-perf-20261212}"
OUT_DIR="${OUT_DIR:-$WORK_ROOT/runs/$RUN_NAME}"
DRY_RUN="${DRY_RUN:-0}"

# Extra arguments for every container we start (set in the pin file when the host needs them).
# shellcheck disable=SC2206
EXTRA_DOCKER_ARGS=(${CONTAINER_EXTRA_ARGS:-})

SERVER_NAME=rustfsha-perf-server
CLIENT_NAME=rustfsha-perf-client
ENV_FILE="$WORK_ROOT/.env"
SERVER_ENV_FILE="$ENV_FILE"   # what the server container reads; for minio it is $WORK_ROOT/.env.minio
CLIENT_ENV_FILE="$WORK_ROOT/.env.client"

case "$TRANSPORT" in
    plain) SCHEME=http ;;
    tls-classical | tls-hybrid) SCHEME=https ;;
    *) die "TRANSPORT must be plain, tls-classical or tls-hybrid" ;;
esac
case "$SERVER_KIND" in rustfs | minio) ;; *) die "SERVER_KIND must be rustfs or minio" ;; esac
if [ "$SERVER_KIND" = minio ]; then
    # The MinIO side is plain HTTP, no encryption, defaults only. Anything else was not set up or checked.
    [ "$TRANSPORT" = plain ] || die "SERVER_KIND=minio supports TRANSPORT=plain only"
    [ "$SSE" = none ] || die "SERVER_KIND=minio supports SSE=none only"
fi
case "$SSE" in none | sse-s3 | sse-c | sse-kms) ;; *) die "SSE must be none, sse-s3, sse-c or sse-kms" ;; esac
case "$TOPOLOGY" in
    single) ;;
    replicas-behind-haproxy | cluster) die "TOPOLOGY=$TOPOLOGY is not implemented yet (see README, Known limits)" ;;
    *) die "TOPOLOGY must be single, replicas-behind-haproxy or cluster" ;;
esac
if [ "$SSE" = sse-kms ] && [ -z "${KMS_KEY_ID:-}" ]; then die "SSE=sse-kms needs KMS_KEY_ID"; fi

# CPU sets must not overlap.
# shellcheck disable=SC2153
overlap=$({
    expand_set "$SERVER_CPUS"
    expand_set "$CLIENT_CPUS"
    expand_set "${LB_CPUS:-}"
} | sort -n | uniq -d | tr '\n' ' ')
[ -z "$overlap" ] || die "server, client and load balancer CPU sets overlap: $overlap"
SERVER_NCPU=$(count_set "$SERVER_CPUS")
CLIENT_NCPU=$(count_set "$CLIENT_CPUS")

# ---------------------------------------------------------------- cell list
cell_list() {
    local wl size conc
    for wl in $WORKLOADS; do
        case "$wl" in
            put | get)
                for size in $SIZES; do for conc in $CONCS; do echo "$wl $size $conc"; done; done
                ;;
            range) for conc in $RANGE_CONCS; do echo "range 1GiB $conc"; done ;;
            mixed) for conc in $MIXED_CONCS; do echo "mixed $MIXED_SIZE $conc"; done ;;
            list) for conc in $LIST_CONCS; do echo "list 1KiB $conc"; done ;;
            mpart) for conc in $MPART_CONCS; do echo "mpart 1GiB $conc"; done ;;
            http1)
                if [ "$SSE" = none ]; then
                    for size in $HTTP1_SIZES; do for conc in $CONCS; do echo "http1 $size $conc"; done; done
                fi
                ;;
            *) die "unknown workload $wl" ;;
        esac
    done
}

# Every (cell, repetition) pair, shuffled with a fixed seed so the order is random but repeatable.
# Repetitions of one cell are therefore spread over the whole run instead of running back to back.
plan() {
    local line rep
    while IFS= read -r line; do
        for rep in $(seq 1 "$REPS"); do echo "$line $rep"; done
    done < <(cell_list) \
        | awk -v seed="$SEED" 'BEGIN { srand(seed) } { printf "%.9f\t%s\n", rand(), $0 }' \
        | sort -n | cut -f2-
}

if [ "$DRY_RUN" = 1 ]; then
    plan
    exit 0
fi

# ---------------------------------------------------------------- preflight
for c in docker python3 curl openssl awk; do command -v "$c" > /dev/null || die "missing command: $c"; done
docker image inspect "$SERVER_IMAGE" > /dev/null 2>&1 || die "server image $SERVER_IMAGE not found locally"
docker image inspect "$TOOLS_IMAGE" > /dev/null 2>&1 \
    || die "tools image $TOOLS_IMAGE not found; build it: docker build -t $TOOLS_IMAGE $HARNESS_DIR/tools"
if (echo > "/dev/tcp/127.0.0.1/$PORT") 2> /dev/null; then die "port $PORT on loopback is already in use"; fi
if [ "$SERVER_KIND" = minio ] && (echo > "/dev/tcp/127.0.0.1/$CONSOLE_PORT") 2> /dev/null; then
    die "console port $CONSOLE_PORT on loopback is already in use"
fi
for n in "$SERVER_NAME" "$CLIENT_NAME"; do
    if docker inspect "$n" > /dev/null 2>&1; then die "container $n already exists; remove it first (it is ours)"; fi
done

mkdir -p "$OUT_DIR/cells" "$WORK_ROOT"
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
if [ "$SERVER_KIND" = minio ]; then
    # Same generated credentials, under the names MinIO reads. Never on the command line.
    SERVER_ENV_FILE="$WORK_ROOT/.env.minio"
    {
        echo "MINIO_ROOT_USER=$ACCESS_KEY"
        echo "MINIO_ROOT_PASSWORD=$SECRET_KEY"
    } > "$SERVER_ENV_FILE"
    chmod 600 "$SERVER_ENV_FILE"
fi
export ACCESS_KEY SECRET_KEY REGION

DATA_DIR="$DATA_ROOT/data"
TLS_DIR="$WORK_ROOT/tls"
STARTED=()
SAMPLER_PID=""

cleanup() {
    local rc=$?
    [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2> /dev/null || true
    local n
    for n in "${STARTED[@]+"${STARTED[@]}"}"; do
        docker rm -f "$n" > /dev/null 2>&1 || true
    done
    if [ "$KEEP_DATA" != 1 ] && [ -d "$DATA_DIR" ]; then
        case "$DATA_DIR" in *rustfsha-perf*) rm -rf "$DATA_DIR" ;; esac
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- ownership and TLS material
# The server runs as the image's non-root user. Data and key files are owned by that user and
# closed to everyone else; nothing is world-writable. A short-lived root container does the chown
# so that the harness itself does not need to be root.
server_ids() {
    local ids
    ids=$(docker run --rm --network none --entrypoint sh "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        "$SERVER_IMAGE" -c 'echo "$(id -u):$(id -g)"' 2> /dev/null || true)
    echo "${SERVER_UID_GID:-${ids:-0:0}}"
}
own_dir() { # dir mode  (applies to the whole tree: owner = server user)
    docker run --rm --network none -v "$1:/d" "$TOOLS_IMAGE" sh -c "chown -R $SERVER_IDS /d && chmod $2 /d"
}
SERVER_IDS=$(server_ids)

SERVER_TLS_ARGS=()
CLIENT_TLS_ARGS=()
CURL_TLS=()
CLIENT_GODEBUG=""
CA_DIR="$WORK_ROOT/tls-ca"   # CA key stays here, never mounted into a container
if [ "$SCHEME" = https ]; then
    if [ ! -s "$CA_DIR/ca.pem" ]; then
        rm -rf "$TLS_DIR" "$CA_DIR"
        mkdir -p "$TLS_DIR" "$CA_DIR"
        chmod 0700 "$CA_DIR"
        (
            cd "$CA_DIR"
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
    fi
    own_dir "$TLS_DIR" 0700
    SERVER_TLS_ARGS=(-v "$TLS_DIR:/tls:ro" -e RUSTFS_TLS_PATH=/tls)
    CLIENT_TLS_ARGS=(-v "$CA_DIR/ca.pem:/tls/ca.pem:ro" -e SSL_CERT_FILE=/tls/ca.pem)
    CURL_TLS=(--cacert "$CA_DIR/ca.pem")
    # Go 1.24+ offers X25519MLKEM768 by default; tlsmlkem=0 turns it off.
    if [ "$TRANSPORT" = tls-classical ]; then CLIENT_GODEBUG="tlsmlkem=0"; else CLIENT_GODEBUG="tlsmlkem=1"; fi
fi
BASE_URL="$SCHEME://127.0.0.1:$PORT"

# ---------------------------------------------------------------- server
start_server() {
    log "Starting server container from $SERVER_IMAGE"
    mkdir -p "$DATA_DIR"
    own_dir "$DATA_DIR" 0700
    local -a extra=()
    local kv
    for kv in $SERVER_EXTRA_ENV; do extra+=(-e "$kv"); done
    local -a srv_env=() srv_cmd=()
    if [ "$SERVER_KIND" = minio ]; then
        srv_cmd=(server /data --address "127.0.0.1:$PORT" --console-address "127.0.0.1:$CONSOLE_PORT")
    else
        srv_env=(-e "RUSTFS_ADDRESS=127.0.0.1:$PORT" -e RUSTFS_VOLUMES=/data -e RUSTFS_CONSOLE_ENABLE=false
            -e RUSTFS_OBS_LOGGER_LEVEL=error)
    fi
    docker run -d --name "$SERVER_NAME" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        --cpuset-cpus "$SERVER_CPUS" --cpuset-mems "$SERVER_MEMS" --cpus "$SERVER_NCPU" \
        --memory "$SERVER_MEM_LIMIT" --memory-swap "$SERVER_MEM_LIMIT" \
        --ulimit nofile=65536:65536 \
        --env-file "$SERVER_ENV_FILE" \
        "${srv_env[@]+"${srv_env[@]}"}" \
        "${SERVER_TLS_ARGS[@]+"${SERVER_TLS_ARGS[@]}"}" "${extra[@]+"${extra[@]}"}" \
        -v "$DATA_DIR:/data" "$SERVER_IMAGE" "${srv_cmd[@]+"${srv_cmd[@]}"}" > /dev/null
    STARTED+=("$SERVER_NAME")
    local i ready_path=/health/ready
    [ "$SERVER_KIND" = minio ] && ready_path=/minio/health/ready
    for i in $(seq 1 90); do
        if curl -sf "${CURL_TLS[@]+"${CURL_TLS[@]}"}" "$BASE_URL$ready_path" > /dev/null 2>&1; then
            log "Server ready after ${i}s"
            return 0
        fi
        sleep 1
    done
    docker logs --tail 20 "$SERVER_NAME" >&2 || true
    die "server did not become ready"
}

create_bucket() {
    local code
    code=$(s3curl -s -o /dev/null -w '%{http_code}' -X PUT "${CURL_TLS[@]+"${CURL_TLS[@]}"}" "$BASE_URL/$BUCKET")
    case "$code" in 200 | 409) ;; *) die "bucket create failed: HTTP $code" ;; esac
    if [ "$SSE" = sse-kms ]; then
        local xml
        xml="<ServerSideEncryptionConfiguration><Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>aws:kms</SSEAlgorithm><KMSMasterKeyID>${KMS_KEY_ID}</KMSMasterKeyID></ApplyServerSideEncryptionByDefault></Rule></ServerSideEncryptionConfiguration>"
        code=$(s3curl -s -o /dev/null -w '%{http_code}' -X PUT "${CURL_TLS[@]+"${CURL_TLS[@]}"}" -d "$xml" "$BASE_URL/$BUCKET?encryption")
        [ "$code" = 200 ] || die "bucket default encryption (kms) failed: HTTP $code"
    fi
}

# ---------------------------------------------------------------- one cell
wait_quiet() {
    local waited=0 s c
    while true; do
        s=$(cpuset_busy_pct "$SERVER_CPUS" 2)
        c=$(cpuset_busy_pct "$CLIENT_CPUS" 2)
        if awk -v s="$s" -v c="$c" -v m="$BG_MAX_BUSY" 'BEGIN { exit !(s <= m && c <= m) }'; then break; fi
        [ "$waited" -lt "$BG_MAX_WAIT" ] || {
            echo "contended=1"
            break
        }
        sleep 10
        waited=$((waited + 14))
    done
    echo "pre_busy_server_pct=$s"
    echo "pre_busy_client_pct=$c"
    echo "waited_s=$waited"
}

warp_args() { # wl size conc -> prints one argument per line
    local wl="$1" size="$2" conc="$3" total=$((DURATION + WARMUP))
    local -a common=(--host "127.0.0.1:$PORT" --bucket "$BUCKET" --region "$REGION" --lookup path
        --no-color --full --concurrent "$conc" --duration "${total}s" --benchdata /out/raw)
    [ "$SCHEME" = https ] && common+=(--tls)
    case "$SSE" in sse-s3) common+=(--sse-s3-encrypt) ;; sse-c) common+=(--encrypt) ;; esac
    case "$wl" in
        put) printf '%s\n' put "${common[@]}" --obj.size "$size" ;;
        get)
            local n=1000
            case "$size" in 1MiB) n=400 ;; 16MiB) n=100 ;; esac
            printf '%s\n' get "${common[@]}" --obj.size "$size" --objects "$n"
            ;;
        range) printf '%s\n' get "${common[@]}" --obj.size 1GiB --objects 2 --range-size 64KiB ;;
        mixed)
            printf '%s\n' mixed "${common[@]}" --obj.size "$size" --objects 400 \
                --get-distrib 80 --put-distrib 20 --stat-distrib 0 --delete-distrib 0
            ;;
        list) printf '%s\n' list "${common[@]}" --obj.size 1KiB --objects 5000 ;;
        mpart) printf '%s\n' multipart-put "${common[@]}" --parts 16 --part.size 64MiB --part.concurrent 4 ;;
    esac
}

sample_state() { # prefix
    echo "$1_epoch=$(date +%s)"
    echo "$1_load=$(cut -d' ' -f1-3 /proc/loadavg)"
    echo "$1_mem_free_gib=$(awk '/^MemAvailable:/ {printf "%.1f", $2/1048576}' /proc/meminfo)"
    echo "$1_other_containers=$(docker ps -q | wc -l | tr -d ' ')"
    echo "$1_server_container=$(docker inspect -f '{{.Id}}' "$SERVER_NAME" | cut -c1-12)"
}

run_cell() {
    local wl="$1" size="$2" conc="$3" rep="$4"
    local id="${wl}_${size}_c${conc}_r${rep}" dir
    dir="$OUT_DIR/cells/$id"
    if [ -e "$dir/cell.json" ]; then
        log "skip $id (done)"
        return 0
    fi
    mkdir -p "$dir"
    log "cell $id"
    local meta="$dir/meta.txt"
    {
        echo "workload=$wl"
        echo "size=$size"
        echo "size_bytes=$(size_bytes "$size")"
        echo "concurrency=$conc"
        echo "rep=$rep"
        echo "duration_s=$DURATION"
        echo "warmup_s=$WARMUP"
        echo "client_ncpu=$CLIENT_NCPU"
        echo "server_ncpu=$SERVER_NCPU"
        wait_quiet
        sample_state pre
    } > "$meta"

    local srv_id srv_cg
    srv_id=$(docker inspect -f '{{.Id}}' "$SERVER_NAME")
    srv_cg=$(cgroup_dir "$srv_id") || die "cannot find the server cgroup"
    local errs_before
    errs_before=$(docker logs "$SERVER_NAME" 2>&1 | grep -c -i -E 'error|panic' || true)

    local -a base=(docker run -d --name "$CLIENT_NAME" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}"
        --cpuset-cpus "$CLIENT_CPUS" --cpuset-mems "$CLIENT_MEMS" --cpus "$CLIENT_NCPU"
        --memory "$CLIENT_MEM_LIMIT" --memory-swap "$CLIENT_MEM_LIMIT"
        --env-file "$CLIENT_ENV_FILE" -v "$dir:/out"
        "${CLIENT_TLS_ARGS[@]+"${CLIENT_TLS_ARGS[@]}"}")
    [ -n "$CLIENT_GODEBUG" ] && base+=(-e "GODEBUG=$CLIENT_GODEBUG")

    local cid
    if [ "$wl" = http1 ]; then
        local obj="http1-$size" url tmp
        tmp=$(mktemp)
        head -c "$(size_bytes "$size")" /dev/urandom > "$tmp"
        s3curl -sf -X PUT "${CURL_TLS[@]+"${CURL_TLS[@]}"}" -T "$tmp" -o /dev/null "$BASE_URL/$BUCKET/$obj" || die "upload of $obj failed"
        rm -f "$tmp"
        url=$(PERF_ACCESS_KEY="$ACCESS_KEY" PERF_SECRET_KEY="$SECRET_KEY" python3 "$HARNESS_DIR/presign.py" "$BASE_URL" "$BUCKET" "$obj" "$REGION")
        local -a oha=(oha -z "${DURATION}s" -c "$conc" --no-tui --output-format json
            -w --disable-compression)
        [ "$SCHEME" = https ] && oha+=(--cacert /tls/ca.pem)
        cid=$("${base[@]}" "$TOOLS_IMAGE" sh -c 'exec "$@" > /out/oha.json' sh "${oha[@]}" "$url")
    else
        local -a wa
        mapfile -t wa < <(warp_args "$wl" "$size" "$conc")
        cid=$("${base[@]}" "$TOOLS_IMAGE" sh -c 'warp "$@" > /out/warp.log 2>&1; rc=$?; zstd -q -dc /out/raw.csv.zst > /out/raw.tsv 2>/dev/null; exit $rc' sh "${wa[@]}")
    fi
    STARTED+=("$CLIENT_NAME")
    local cli_cg
    cli_cg=$(cgroup_dir "$cid") || die "cannot find the client cgroup"
    local stop="$dir/.stop"
    rm -f "$stop"
    sampler "$dir/samples.txt" "$srv_cg" "$cli_cg" "$stop" "$SERVER_CPUS" "$CLIENT_CPUS" &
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
        echo "server_error_lines=$(($(docker logs "$SERVER_NAME" 2>&1 | grep -c -i -E 'error|panic' || true) - errs_before))"
    } >> "$meta"
    python3 "$HARNESS_DIR/summarize.py" cell "$dir" || log "WARNING: could not summarize $id"
    if [ "$KEEP_RAW" != 1 ]; then rm -f "$dir/raw.tsv" "$dir/raw.csv.zst"; fi
}

# ---------------------------------------------------------------- main
{
    echo "run_name=$RUN_NAME"
    echo "host_label=$HOST_LABEL"
    echo "image_label=$IMAGE_LABEL"
    echo "server_kind=$SERVER_KIND"
    echo "server_image=$SERVER_IMAGE"
    echo "transport=$TRANSPORT"
    echo "scheme=$SCHEME"
    echo "sse=$SSE"
    echo "key_backend=$KEY_BACKEND"
    echo "topology=$TOPOLOGY"
    echo "profile=$PROFILE"
    echo "duration_s=$DURATION"
    echo "warmup_s=$WARMUP"
    echo "reps=$REPS"
    echo "seed=$SEED"
    echo "concs=$CONCS"
    echo "sizes=$SIZES"
    echo "workloads=$WORKLOADS"
    echo "server_ncpu=$SERVER_NCPU"
    echo "client_ncpu=$CLIENT_NCPU"
    echo "server_mem_limit=$SERVER_MEM_LIMIT"
    echo "client_mem_limit=$CLIENT_MEM_LIMIT"
    echo "bg_max_busy_pct=$BG_MAX_BUSY"
    echo "host_cpus=$(nproc)"
    echo "container_extra_args=${CONTAINER_EXTRA_ARGS:-none}"
    echo "client_godebug=${CLIENT_GODEBUG:-none}"
} > "$OUT_DIR/run.txt"

start_server
create_bucket
# Idle server CPU: shows background work (scanner, metrics) that is there even without load.
srv_cg_idle=$(cgroup_dir "$(docker inspect -f '{{.Id}}' "$SERVER_NAME")") || die "cannot find the server cgroup"
idle_a=$(cg_cpu_usec "$srv_cg_idle")
sleep 10
idle_b=$(cg_cpu_usec "$srv_cg_idle")
echo "server_idle_cores=$(awk -v a="$idle_a" -v b="$idle_b" 'BEGIN { printf "%.3f", (b - a) / 1e7 }')" >> "$OUT_DIR/run.txt"
python3 "$HARNESS_DIR/manifest.py" --out "$OUT_DIR/manifest.json" --host-label "$HOST_LABEL" \
    --data-root "$DATA_ROOT" --server-image "$SERVER_IMAGE" --tools-image "$TOOLS_IMAGE" \
    --source-commit "$SOURCE_COMMIT" --note "storage=${STORAGE_NOTE:-}" --note "cpu=${CPU_NOTE:-}" \
    --note "key_backend=$KEY_BACKEND" --note "image_label=$IMAGE_LABEL" --note "server_kind=$SERVER_KIND"

total=$(plan | wc -l | tr -d ' ')
n=0
START_EPOCH=$(date +%s)
while read -r wl size conc rep; do
    n=$((n + 1))
    log "[$n/$total] elapsed $(($(date +%s) - START_EPOCH))s"
    run_cell "$wl" "$size" "$conc" "$rep"
done < <(plan)

python3 "$HARNESS_DIR/summarize.py" run "$OUT_DIR"
log "Done. Results in $OUT_DIR"
