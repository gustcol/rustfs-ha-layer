#!/usr/bin/env bash
# Benchmark script for the HAProxy approaches:
#   A  distributed cluster          (distributed.yaml)
#   B  read-only replicas           (readonly.yaml)
#   C  B + HAProxy HTTP cache       (cached.yaml)
#   D  B + in-process object cache  (moka-cache.yaml)
#
# Usage: ./benchmark.sh [distributed|readonly|cached|moka|both|all]
#   both = distributed + readonly (default), all = all four.
#
# Requirements: docker (compose v2), curl >= 7.75 (for --aws-sigv4), hey and openssl.
# The cached approach (C) reads an anonymous-read bucket whose objects are uploaded with a public
# Cache-Control, because haproxy-cached.cfg only caches anonymous requests for responses the
# server marks cacheable (see the warning at the top of that file).
#
# Credentials: if RUSTFS_ACCESS_KEY, RUSTFS_SECRET_KEY or HAPROXY_STATS_PASSWORD are not
# set, random values are generated for this run. They are never printed. The IAM master key
# (RUSTFS_IAM_MASTER_KEY_FILE, see README) is generated into a private temporary directory that is
# removed at the end of the run, unless you point the variable at your own file.
#
# Tunables (environment): TEST_SIZES, CONCURRENCY_LEVELS, DURATION, OBJECT_COUNT,
# BURST_CONCURRENCY, BIND_HOST, REGION, VISIBILITY_TIMEOUT, KEEP_STACK=1 (do not tear down).
# RUSTFS_PROJECT_NAME sets the compose project name (and so every container, volume and network name).

set -euo pipefail

COMPOSE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../deploy/compose" && pwd)"
RESULTS_DIR="$COMPOSE_DIR/benchmark-results"

BIND_HOST="${BIND_HOST:-127.0.0.1}"
PROXY_PORT="${RUSTFS_PROXY_PORT:-8090}"
WRITER_PORT="${RUSTFS_WRITER_PORT:-8091}"
STATS_PORT="${HAPROXY_STATS_PORT:-8405}"
export RUSTFS_PROXY_PORT="$PROXY_PORT" RUSTFS_WRITER_PORT="$WRITER_PORT" HAPROXY_STATS_PORT="$STATS_PORT"
HAPROXY_URL="http://${BIND_HOST}:${PROXY_PORT}"
WRITER_URL="http://${BIND_HOST}:${WRITER_PORT}" # only for approaches B, C and D
BUCKET="${BUCKET:-testbucket}"
REGION="${REGION:-us-east-1}"
TEST_SIZES="${TEST_SIZES:-1k 10k 100k 1M}"
CONCURRENCY_LEVELS="${CONCURRENCY_LEVELS:-10 50 100 200}"
DURATION="${DURATION:-10s}"
OBJECT_COUNT="${OBJECT_COUNT:-20}"
BURST_CONCURRENCY="${BURST_CONCURRENCY:-500}"
VISIBILITY_TIMEOUT="${VISIBILITY_TIMEOUT:-60}"
KEEP_STACK="${KEEP_STACK:-0}"
UPLOAD_HEADERS=() # extra headers for uploads (approach C sets Cache-Control)
ANON_GETS=0 # set to 1 by the cached approach: GETs are sent without credentials so HAProxy may cache them

# Colors only when writing to a terminal.
if [ -t 1 ]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[1;33m'
    NC=$'\033[0m'
else
    RED=""
    GREEN=""
    YELLOW=""
    NC=""
fi

log() { echo "${GREEN}[$(date +%H:%M:%S)]${NC} $*"; }
warn() { echo "${YELLOW}[$(date +%H:%M:%S)]${NC} $*" >&2; }
err() { echo "${RED}[$(date +%H:%M:%S)]${NC} $*" >&2; }
die() {
    err "$*"
    exit 1
}

# ---------------------------------------------------------------------------
# Setup: dependencies, credentials, cleanup
# ---------------------------------------------------------------------------

require_cmd() {
    command -v "$1" > /dev/null 2>&1 || die "Required command not found: $1"
}

check_dependencies() {
    require_cmd docker
    require_cmd curl
    require_cmd hey
    require_cmd openssl
    docker compose version > /dev/null 2>&1 || die "docker compose v2 is required"
    local curl_help
    curl_help="$(curl --help all 2> /dev/null || true)"
    case "$curl_help" in
        *--aws-sigv4*) ;;
        *) die "curl >= 7.75 with --aws-sigv4 support is required" ;;
    esac
}

setup_credentials() {
    # The compose files refuse to start without these, so there is no weak default.
    : "${RUSTFS_ACCESS_KEY:=$(openssl rand -hex 12)}"
    : "${RUSTFS_SECRET_KEY:=$(openssl rand -hex 24)}"
    : "${HAPROXY_STATS_PASSWORD:=$(openssl rand -hex 16)}"
    : "${RUSTFS_BIND_ADDR:=$BIND_HOST}"
    export RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY HAPROXY_STATS_PASSWORD RUSTFS_BIND_ADDR
    if [ -z "${RUSTFS_IAM_MASTER_KEY_FILE:-}" ] && [ ! -s "$COMPOSE_DIR/.iam-master-key" ]; then
        # mktemp -d is mode 700, so the key file is private to this user
        KEY_DIR="$(mktemp -d)"
        (umask 027 && openssl rand -hex 32 > "$KEY_DIR/iam-master-key")
        RUSTFS_IAM_MASTER_KEY_FILE="$KEY_DIR/iam-master-key"
    fi
    # The container reads the key file through its group (mode 640), see the compose files
    : "${RUSTFS_IAM_KEY_GID:=$(id -g)}"
    export RUSTFS_IAM_KEY_GID
    if [ -n "${RUSTFS_IAM_MASTER_KEY_FILE:-}" ]; then
        export RUSTFS_IAM_MASTER_KEY_FILE
    fi
}

ACTIVE_COMPOSE_FILE=""
WORK_DIR=""
KEY_DIR=""

cleanup() {
    local rc=$?
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    if [ -n "$ACTIVE_COMPOSE_FILE" ] && [ "$KEEP_STACK" != "1" ]; then
        log "Cleaning up $(basename "$ACTIVE_COMPOSE_FILE")..."
        docker compose -f "$ACTIVE_COMPOSE_FILE" down -v --remove-orphans > /dev/null 2>&1 || true
    fi
    # After the teardown: compose needs the key file to parse the stack
    if [ -n "$KEY_DIR" ] && [ -d "$KEY_DIR" ] && [ "$KEEP_STACK" != "1" ]; then
        rm -rf "$KEY_DIR"
    fi
    exit "$rc"
}

# ---------------------------------------------------------------------------
# S3 helpers. RustFS speaks SigV4, not HTTP Basic auth, so every request is signed.
# The secret key is passed to curl through a config on stdin so it never shows up in the
# process list.
# ---------------------------------------------------------------------------

curl_signed() {
    printf 'user = "%s:%s"\n' "$RUSTFS_ACCESS_KEY" "$RUSTFS_SECRET_KEY" \
        | curl -K - --aws-sigv4 "aws:amz:${REGION}:s3" "$@"
}

# Print the SigV4 headers curl generates for METHOD URL, one "Name: value" per line.
# They stay valid for a few minutes, which is plenty for one hey run, and let hey
# (which cannot sign requests) replay GET, HEAD and LIST calls.
signed_headers() {
    local method="$1" url="$2"
    local -a method_args
    if [ "$method" = "HEAD" ]; then
        method_args=(-I)
    else
        method_args=(-X "$method")
    fi
    curl_signed -sS --max-time 20 "${method_args[@]}" -o /dev/null -v "$url" 2>&1 \
        | tr -d '\r' \
        | awk '
            /^> / {
                line = substr($0, 3)
                name = tolower(substr(line, 1, index(line, ":") - 1))
                if (name == "authorization" || name == "x-amz-date" || name == "x-amz-content-sha256") print line
            }'
}

wait_for_healthy() {
    local url="$1" name="$2" path="${3:-/health/ready}"
    local max_wait=180 elapsed=0
    log "Waiting for $name at $url$path ..."
    while [ "$elapsed" -lt "$max_wait" ]; do
        if curl -sf "$url$path" > /dev/null 2>&1; then
            log "$name is ready"
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    die "$name did not become ready within ${max_wait}s"
}

create_bucket() {
    local url="$1" name="$2" code
    log "Creating bucket '$BUCKET' on $name..."
    code=$(curl_signed -s -o /dev/null -w '%{http_code}' -X PUT "$url/$BUCKET") || code="000"
    case "$code" in
        200 | 409) log "Bucket ready on $name (HTTP $code)" ;;
        *) die "Failed to create bucket '$BUCKET' on $name (HTTP $code)" ;;
    esac
}

size_to_bytes() {
    case "$1" in
        *k | *K) echo $((${1%[kK]} * 1024)) ;;
        *M) echo $((${1%M} * 1024 * 1024)) ;;
        *) die "Unsupported object size: $1 (use e.g. 1k, 100k, 1M)" ;;
    esac
}

upload_test_data() {
    local url="$1" name="$2" size bytes tmpfile i pid failures
    log "Uploading $OBJECT_COUNT objects per size to $name..."

    for size in $TEST_SIZES; do
        bytes=$(size_to_bytes "$size")
        tmpfile="$WORK_DIR/payload-$size"
        head -c "$bytes" /dev/urandom > "$tmpfile"

        # Upload copies in parallel and track each PID so a failed upload is reported
        # instead of silently ignored.
        local -a pids=()
        for i in $(seq 1 "$OBJECT_COUNT"); do
            curl_signed -sf -X PUT -T "$tmpfile" ${UPLOAD_HEADERS[@]+"${UPLOAD_HEADERS[@]}"} -o /dev/null "$url/$BUCKET/obj-${size}-${i}" &
            pids+=("$!")
        done

        failures=0
        for pid in "${pids[@]}"; do
            wait "$pid" || failures=$((failures + 1))
        done
        rm -f "$tmpfile"

        [ "$failures" -eq 0 ] || die "$failures of $OBJECT_COUNT uploads failed for $size objects to $name"
        log "  Uploaded $OBJECT_COUNT x $size objects"
    done
    log "Test data upload complete"
}

# Poll the read endpoint until every object size is readable. Replaces a fixed sleep: for
# the replica approaches this is also the first proof that replicas see the writer's data.
wait_for_visibility() {
    local url="$1" name="$2" size code elapsed
    log "Checking that uploaded objects are readable through $name..."
    for size in $TEST_SIZES; do
        elapsed=0
        while true; do
            code=$(curl_signed -s -o /dev/null -w '%{http_code}' --max-time 20 "$url/$BUCKET/obj-${size}-1") || code="000"
            [ "$code" = "200" ] && break
            [ "$elapsed" -lt "$VISIBILITY_TIMEOUT" ] || die "obj-${size}-1 not readable via $name after ${VISIBILITY_TIMEOUT}s (last HTTP $code)"
            sleep 2
            elapsed=$((elapsed + 2))
        done
    done
    log "All test objects are readable via $name"
}

# ---------------------------------------------------------------------------
# Benchmark runs
# ---------------------------------------------------------------------------

# Append one CSV row per hey run and flag runs that saw non-2xx responses or transport errors.
# Status codes are only counted inside the "Status code distribution:" block and transport
# errors (timeouts, resets) only inside "Error distribution:", so lines from one block can
# never be mistaken for the other. Fails hard only when not a single request succeeded
# (broken auth or routing), because that makes every number meaningless.
record_run() {
    local label="$1" test_name="$2" size="$3" conc="$4" hey_out="$5" csv="$6"
    local rps p50 p99 ok bad errs secs ok_rps
    rps=$(awk '/Requests\/sec:/ {print $2}' "$hey_out")
    p50=$(awk '/50%+ in/ {print $3}' "$hey_out")
    p99=$(awk '/99%+ in/ {print $3}' "$hey_out")
    ok=$(awk '/^Status code distribution:/ {blk = 1; next} /^[A-Za-z]/ {blk = 0}
        blk && match($1, /^\[[0-9]+\]$/) {code = substr($1, 2, length($1) - 2); if (code ~ /^2/) n += $2} END {print n + 0}' "$hey_out")
    bad=$(awk '/^Status code distribution:/ {blk = 1; next} /^[A-Za-z]/ {blk = 0}
        blk && match($1, /^\[[0-9]+\]$/) {code = substr($1, 2, length($1) - 2); if (code !~ /^2/) n += $2} END {print n + 0}' "$hey_out")
    secs=$(awk '/Total:/ {print $2; exit}' "$hey_out")
    ok_rps=$(awk -v ok="$ok" -v s="${secs:-0}" 'BEGIN {if (s > 0) printf "%.1f", ok / s; else print ""}')
    errs=$(awk '/^Error distribution:/ {blk = 1; next} /^[A-Za-z]/ {blk = 0}
        blk && match($1, /^\[[0-9]+\]$/) {n += substr($1, 2, length($1) - 2)} END {print n + 0}' "$hey_out")
    echo "${label},${test_name},${size},${conc},${rps:-},${ok_rps:-},${p50:-},${p99:-},${ok},${bad},${errs}" >> "$csv"

    if [ "$ok" -eq 0 ]; then
        die "No successful responses for $test_name (size=$size, c=$conc). Check credentials and routing."
    fi
    if [ "$bad" -gt 0 ] || [ "$errs" -gt 0 ]; then
        warn "  $bad non-2xx responses and $errs transport errors out of $((ok + bad + errs)) for $test_name (size=$size, c=$conc)"
    fi
}

# Authentication for a run. HAProxy never stores a response to a request that carries an
# Authorization header, and haproxy-cached.cfg also skips any request with a query string, so
# presigned URLs are not cached either. The cached approach (C) therefore reads from a bucket
# with an anonymous-read policy and sends its GETs without credentials. LIST and HEAD are
# always sent with signed headers and never hit the HAProxy cache.
run_hey() {
    local label="$1" test_name="$2" size="$3" conc="$4" outfile="$5" csv="$6" method="$7" url="$8"
    local hdr tmp
    local -a hey_headers=()
    if [ "$ANON_GETS" = "1" ] && [ "$method" = "GET" ] && [ "${url#*\?}" = "$url" ]; then
        : # anonymous request, no credentials
    else
        while IFS= read -r hdr; do
            [ -n "$hdr" ] && hey_headers+=(-H "$hdr")
        done < <(signed_headers "$method" "$url")
        [ "${#hey_headers[@]}" -gt 0 ] || die "Could not generate signed headers for $method $url"
    fi

    tmp="$WORK_DIR/hey.out"
    hey -z "$DURATION" -c "$conc" -m "$method" ${hey_headers[@]+"${hey_headers[@]}"} "$url" > "$tmp" 2>&1 \
        || die "hey failed for $test_name (see output below)
$(cat "$tmp")"
    {
        echo ""
        echo "--- $test_name | size=$size | concurrency=$conc ---"
        cat "$tmp"
    } >> "$outfile"
    record_run "$label" "$test_name" "$size" "$conc" "$tmp" "$csv"
}

benchmark_approach() {
    local label="$1"
    local outfile="$RESULTS_DIR/${label}-results.txt"
    local csv="$RESULTS_DIR/${label}-results.csv"
    local size conc
    {
        echo "============================================="
        echo " BENCHMARK: $label"
        echo " Date: $(date)"
        echo " Sizes: $TEST_SIZES | Concurrency: $CONCURRENCY_LEVELS | Duration: $DURATION"
        echo " NOTE: every GET run hammers a single object per size (hot key); req/s_2xx excludes errors"
        echo "============================================="
    } > "$outfile"
    echo "approach,test,size,concurrency,requests_per_sec_all,requests_per_sec_2xx,p50_s,p99_s,responses_2xx,responses_other,transport_errors" > "$csv"

    log "===== Benchmarking: $label ====="
    log "HAProxy stats: http://${BIND_HOST}:${STATS_PORT}/stats (user admin; export HAPROXY_STATS_PASSWORD yourself to know it)"

    for size in $TEST_SIZES; do
        for conc in $CONCURRENCY_LEVELS; do
            log "  GET $size object, $conc concurrent connections"
            run_hey "$label" GET "$size" "$conc" "$outfile" "$csv" GET "$HAPROXY_URL/$BUCKET/obj-${size}-1"
        done
    done

    log "  Burst test: $BURST_CONCURRENCY concurrent connections, 100k objects"
    run_hey "$label" BURST 100k "$BURST_CONCURRENCY" "$outfile" "$csv" GET "$HAPROXY_URL/$BUCKET/obj-100k-1"

    log "  LIST objects, 100 concurrent connections"
    run_hey "$label" LIST - 100 "$outfile" "$csv" GET "$HAPROXY_URL/$BUCKET?list-type=2&max-keys=100"

    log "  HEAD obj-1k-1, 100 concurrent connections"
    run_hey "$label" HEAD 1k 100 "$outfile" "$csv" HEAD "$HAPROXY_URL/$BUCKET/obj-1k-1"

    log "===== $label benchmark complete ====="
    log "Results: $outfile (raw), $csv (summary)"
}

# Print resource usage for the given compose services of the active stack. Container names derive
# from the project name, so they are looked up through compose instead of being spelled out.
capture_resources() {
    local outfile="$1" svc id
    shift
    local -a ids=()
    for svc in "$@"; do
        id=$(docker compose -f "$ACTIVE_COMPOSE_FILE" ps -q "$svc" 2> /dev/null || true)
        [ -n "$id" ] && ids+=("$id")
    done
    log "Resource usage during test:"
    [ "${#ids[@]}" -gt 0 ] || {
        warn "No running containers found for resource capture"
        return 0
    }
    docker stats --no-stream --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.NetIO}}" "${ids[@]}" \
        | tee "$outfile" || warn "Could not capture docker stats"
}

start_stack() {
    ACTIVE_COMPOSE_FILE="$1"
    log "Removing any previous stack from $(basename "$ACTIVE_COMPOSE_FILE")..."
    docker compose -f "$ACTIVE_COMPOSE_FILE" down -v --remove-orphans > /dev/null 2>&1 || true
    log "Starting $(basename "$ACTIVE_COMPOSE_FILE")..."
    docker compose -f "$ACTIVE_COMPOSE_FILE" up -d
}

stop_stack() {
    if [ "$KEEP_STACK" = "1" ]; then
        log "KEEP_STACK=1, leaving $(basename "$ACTIVE_COMPOSE_FILE") running"
    else
        docker compose -f "$ACTIVE_COMPOSE_FILE" down -v --remove-orphans > /dev/null 2>&1 || true
    fi
    # After the teardown: compose needs the key file to parse the stack
    if [ -n "$KEY_DIR" ] && [ -d "$KEY_DIR" ] && [ "$KEEP_STACK" != "1" ]; then
        rm -rf "$KEY_DIR"
    fi
    ACTIVE_COMPOSE_FILE=""
}

test_distributed() {
    log "=========================================="
    log " APPROACH A: Distributed Cluster + HAProxy"
    log "=========================================="

    start_stack "$COMPOSE_DIR/docker-compose.test-distributed.yaml"
    wait_for_healthy "$HAPROXY_URL" "HAProxy (distributed)"

    create_bucket "$HAPROXY_URL" "distributed cluster"
    upload_test_data "$HAPROXY_URL" "distributed cluster"
    wait_for_visibility "$HAPROXY_URL" "HAProxy (distributed)"

    benchmark_approach "approach-A-distributed"
    capture_resources "$RESULTS_DIR/approach-A-resources.txt" \
        node0 node1 node2 node3 haproxy
    stop_stack
}

# Shared flow for B, C and D: one writer, four read-only replicas, one proxy.
test_replicas() {
    local compose_file="$1" label="$2" title="$3" resources_file="$4"

    log "=========================================="
    log " $title"
    log "=========================================="

    start_stack "$COMPOSE_DIR/$compose_file"
    wait_for_healthy "$WRITER_URL" "Writer node"
    wait_for_healthy "$HAPROXY_URL" "HAProxy ($label)"

    create_bucket "$WRITER_URL" "writer node"
    [ "$ANON_GETS" = "1" ] && make_bucket_public "$WRITER_URL"
    upload_test_data "$WRITER_URL" "writer node"
    wait_for_visibility "$HAPROXY_URL" "HAProxy ($label)"

    benchmark_approach "$label"
    capture_resources "$RESULTS_DIR/$resources_file" replica0 replica1 replica2 replica3 writer haproxy
    stop_stack
}

test_readonly() {
    test_replicas readonly.yaml approach-B-readonly \
        "APPROACH B: Read-Only Replicas + HAProxy" approach-B-resources.txt
}

test_cached() {
    ANON_GETS=1
    UPLOAD_HEADERS=(-H "Cache-Control: public, max-age=300")
    test_replicas cached.yaml approach-C-cached \
        "APPROACH C: Read-Only Replicas + HAProxy cache" approach-C-resources.txt
    UPLOAD_HEADERS=()
    ANON_GETS=0
}

# Approach C only: let anonymous callers read the benchmark bucket, because haproxy-cached.cfg
# never caches a request that carries credentials.
make_bucket_public() {
    local url="$1" policy code
    policy="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":[\"*\"]},\"Action\":[\"s3:GetObject\"],\"Resource\":[\"arn:aws:s3:::${BUCKET}/*\"]}]}"
    # A file, not stdin: curl cannot sign a body it reads from a pipe.
    printf '%s' "$policy" > "$WORK_DIR/policy.json"
    code=$(curl_signed -s -o /dev/null -w '%{http_code}' -X PUT --data-binary "@$WORK_DIR/policy.json" "$url/$BUCKET?policy") || code="000"
    case "$code" in
        200 | 204) log "Anonymous read policy applied to bucket '$BUCKET' (HTTP $code)" ;;
        *) die "Could not apply the anonymous-read policy to '$BUCKET' (HTTP $code)" ;;
    esac
}

test_moka() {
    test_replicas moka-cache.yaml approach-D-moka \
        "APPROACH D: Read-Only Replicas + moka object cache" approach-D-resources.txt
}

generate_comparison() {
    local outfile="$RESULTS_DIR/COMPARISON-latest.md"
    local csv
    log "Generating comparison report..."

    {
        echo "# HAProxy Load Balancing Benchmark Comparison"
        echo ""
        echo "Generated: $(date)"
        echo ""
        echo "Sizes: $TEST_SIZES | Concurrency: $CONCURRENCY_LEVELS | Duration per run: $DURATION"
        echo ""
        echo "Each GET run reads ONE object per size (obj-<size>-1), so these numbers describe a hot key."
        echo "They say little about cold reads or a large working set. req/s counts 2xx responses only."
        echo ""
        for csv in "$RESULTS_DIR"/approach-*-results.csv; do
            [ -f "$csv" ] || continue
            echo "## $(basename "$csv" -results.csv)"
            echo ""
            echo "| test | size | concurrency | req/s (2xx only) | p50 (s) | p99 (s) | 2xx | other | errors |"
            echo "|------|------|-------------|-------|---------|---------|-----|-------|--------|"
            awk -F, 'NR > 1 {printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", $2, $3, $4, $6, $7, $8, $9, $10, $11}' "$csv"
            echo ""
        done
    } > "$outfile"

    log "Comparison report: $outfile"
}

usage() {
    echo "Usage: $0 [distributed|readonly|cached|moka|both|all]" >&2
    exit 1
}

main() {
    local mode="${1:-both}"

    case "$mode" in
        distributed | a | A | readonly | b | B | cached | c | C | moka | d | D | both | all) ;;
        *) usage ;;
    esac

    check_dependencies
    setup_credentials
    mkdir -p "$RESULTS_DIR"
    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT
    trap 'exit 130' INT TERM

    case "$mode" in
        distributed | a | A) test_distributed ;;
        readonly | b | B) test_readonly ;;
        cached | c | C) test_cached ;;
        moka | d | D) test_moka ;;
        both)
            test_distributed
            test_readonly
            generate_comparison
            ;;
        all)
            test_distributed
            test_readonly
            test_cached
            test_moka
            generate_comparison
            ;;
    esac

    log "All benchmarks complete. Results in: $RESULTS_DIR/"
}

main "$@"
