#!/usr/bin/env bash
# Leak audit: do object keys, user data, access keys, secret keys, signatures or presigned query strings reach the
# RustFS logs, the OTLP metrics (through compose.monitor.yaml) or the HAProxy log (cluster variant)?
#
#   leak-audit.sh
#
# For each log level in LEAK_LEVELS it starts the plain single-node stack, and once more with the monitoring add-on
# (RustFS then sends its telemetry to the OTLP endpoint and writes almost nothing to stdout, so logs and metrics are
# searched in separate runs). It sends traffic that
# carries unique markers (py/leakgen.py: put with markers in key, metadata name and value, content type and body,
# head, get, list, delete, a presigned GET, a tampered presigned GET, a wrong signature, an unknown access key,
# denied requests, an anonymous request, an unsigned request with a marker where a signature goes), waits for the
# metrics to be exported, and searches for the markers, the credentials of the stack (access and secret keys of the
# restricted and the root user, the IAM master key), the signature and credential of the presigned URL, and the
# literals X-Amz-Signature, X-Amz-Credential, X-Amz-Security-Token and AWS4-HMAC-SHA256 in:
#   - the RustFS container log (stdout and stderr)
#   - the Collector's Prometheus output, the probe output and both container logs
#   - with LEAK_CLUSTER=1: the HAProxy log and the four node logs of the cluster variant, at LEAK_CLUSTER_LEVEL
# A hit prints its source, the kind of pattern and the first matching line with every credential value masked.
# Credential values are never printed. The last line is LEAK-AUDIT PASS or FAIL.
#
# What counts as a failure: a hit in the metrics or in the HAProxy log at any level, or a hit in a RustFS or Collector
# log at a level listed in LEAK_FAIL_LEVELS (default: the profile default, written with every character other than a letter or digit as _). A hit at another level
# is printed as a finding and noted, but does not change the verdict.
#
# Needs Docker with Compose 2.24 or later, run as root, images present on the host. Everything it creates starts with
# LEAK_PROJECT and is removed at the end.
#
# Environment (all optional):
#   LEAK_PROJECT      prefix of containers, volumes and networks (default rustfsha-nt-leak)
#   LEAK_LEVELS       RustFS log levels to test with the single node (default: the profile default, then info and debug)
#   LEAK_FAIL_LEVELS  levels whose log hits fail the audit (default: the profile default)
#   LEAK_MONITOR_LEVEL  RustFS log level of the extra run with the monitoring add-on (default: the profile default)
#   LEAK_CLUSTER      1 to also audit the cluster variant behind HAProxy (default 1)
#   LEAK_CLUSTER_LEVEL  RustFS log level for the cluster run (default: the profile default)
#   LEAK_CLUSTER_SUBNET, LEAK_CLUSTER_PROXY_IP  backend network of the cluster (default 198.18.231.0/24 and .250)
#   LEAK_WORKDIR      scratch directory with secrets and raw logs (default /tmp/<project>-work), removed at the end
#   LEAK_EVIDENCE     directory for the redacted results (default <workdir>/evidence); not removed
#   LEAK_KEEP         1 to keep the stacks and the workdir (default 0)
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
need docker

proj=${LEAK_PROJECT:-rustfsha-nt-leak}
default_level="warn,rustfs::storage::access=error"
levels=${LEAK_LEVELS:-$default_level info debug}
fail_levels=${LEAK_FAIL_LEVELS:-warn_rustfs__storage__access_error}
do_cluster=${LEAK_CLUSTER:-1}
cluster_level=${LEAK_CLUSTER_LEVEL:-$default_level}
monitor_level=${LEAK_MONITOR_LEVEL:-$default_level}
subnet=${LEAK_CLUSTER_SUBNET:-198.18.231.0/24}
proxy_ip=${LEAK_CLUSTER_PROXY_IP:-198.18.231.250}
work=${LEAK_WORKDIR:-/tmp/$proj-work}
evidence=${LEAK_EVIDENCE:-$work/evidence}
keep=${LEAK_KEEP:-0}
bucket=app-data
secrets=$work/secrets
datadir=$work/data

[ "$(id -u)" -eq 0 ] || die "run as root: the test tools read root-owned credential files"
case $proj in rustfsha-nt-*) ;; *) die "LEAK_PROJECT must start with rustfsha-nt-" ;; esac
mkdir -p "$work" "$evidence"
chmod 700 "$work"

aa=()
if grep -q rustfs-hardening-default /sys/kernel/security/apparmor/profiles 2> /dev/null; then aa=(true); fi

export CONSUMER_SECRETS_DIR=$secrets CONSUMER_BUCKET=$bucket
compose_files=()
dc() { (cd "$CONSUMER_COMPOSE_DIR" && docker compose "${compose_files[@]}" "$@"); }
down() { dc down -v --remove-orphans > /dev/null 2>&1; }

# shellcheck disable=SC2329
cleanup() {
    [ "$keep" = 1 ] && return 0
    single_files monitor
    down
    cluster_files
    down
    rm -rf "$work/secrets" "$work/data"
    rmdir "$work" > /dev/null 2>&1 || true
}

single_files() { # single_files [monitor]: the single node, with the monitoring add-on when asked
    export CONSUMER_PROJECT=$proj CONSUMER_NETWORK=$proj-net CONSUMER_OTLP_NETWORK=$proj-otlp CONSUMER_MON_NETWORK=$proj-mon
    compose_files=(-f compose.single.yaml)
    [ "${1:-}" != monitor ] || compose_files+=(-f compose.monitor.yaml)
    [ ${#aa[@]} -eq 0 ] || compose_files+=(-f compose.single.apparmor.yaml)
}
cluster_files() {
    export CONSUMER_PROJECT=$proj-cl CONSUMER_NETWORK=$proj-cl-net CONSUMER_BACKEND_NETWORK=$proj-cl-backend
    export CONSUMER_BACKEND_SUBNET=$subnet CONSUMER_PROXY_IP=$proxy_ip
    compose_files=(-f compose.cluster.yaml)
    [ ${#aa[@]} -eq 0 ] || compose_files+=(-f compose.cluster.apparmor.yaml)
}

trap cleanup EXIT

hits_file=$evidence/hits.tsv
: > "$hits_file"
fail=0
notes=()

wait_healthy() { # wait_healthy <container> <seconds>
    local t0=$SECONDS
    while [ $((SECONDS - t0)) -lt "$2" ]; do
        [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2> /dev/null)" = healthy ] && return 0
        sleep 1
    done
    return 1
}

tool() { # tool <network> <script> [args]: run a stdlib tool as the restricted user with the data directory and the secrets
    local n=$1 s=$2
    shift 2
    PY_ENV=(-e "S3_ENDPOINT=http://rustfs:9000" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env -e SECRETS_DIR=/secrets)
    PY_DOCKER_OPTS=(-v "$secrets/app.env:/s/app.env:ro" -v "$datadir:/w")
    local f
    # one read-only mount per file: the directory is 0700 and owned by root, the files by the tool's uid
    for f in root_access_key root_secret_key iam_master_key; do PY_DOCKER_OPTS+=(-v "$secrets/$f:/secrets/$f:ro"); done
    run_py "$n" "$s" "$@"
}

# scan <level-or-name> <network> NAME=FILE... : search files under $datadir; append hits to hits.tsv
scan() {
    local tag=$1 n=$2
    shift 2
    tool "$n" "$here/py/leakscan.py" /w/patterns.json "$@" > "$evidence/scan-$tag.txt" 2>&1
    awk -v tag="$tag" '$1 == "HIT" { print tag "\t" $2 "\t" $3 "\t" $4 "\t" $5 }' "$evidence/scan-$tag.txt" >> "$hits_file"
}

save_log() { # save_log <container> <file>
    docker logs "$1" > "$datadir/$2" 2>&1
    chmod 644 "$datadir/$2"
}

# ---- 0. prepare
"$here/gen-secrets.sh" "$secrets" > /dev/null || die "gen-secrets failed"
shared_dir "$datadir"

# ---- 1. single node, one run per level
# With the monitoring add-on RustFS sends its telemetry to the OTLP endpoint and writes almost nothing to stdout
# (3 lines at debug level in the first run of this audit), so the log search runs on the plain single node, and the
# metrics search on a second run with the add-on (tag monitor-<level>).
runs=""
for level in $levels; do runs="$runs $level@plain"; done
runs="$runs $monitor_level@monitor"
for run in $runs; do
    level=${run%@*}
    mode=${run##*@}
    tag=$(printf '%s' "$level" | tr -c 'A-Za-z0-9\n' '_')
    [ "$mode" = plain ] || tag=monitor-$tag
    echo "== single node, log level $level, $mode"
    single_files "$mode"
    export CONSUMER_LOG_LEVEL=$level
    down
    dc up -d > "$evidence/up-$tag.log" 2>&1 || { echo "FAIL start $tag: $(tail -n 2 "$evidence/up-$tag.log" | tr '\n' ' ')"; fail=1; continue; }
    wait_healthy "$proj-rustfs-1" 180 || { echo "FAIL node not healthy at $tag"; fail=1; continue; }
    timeout 300 docker wait "$proj-init-1" > "$evidence/init-$tag.exit" 2>&1
    [ "$(cat "$evidence/init-$tag.exit")" = 0 ] || { echo "FAIL init at $tag (exit $(cat "$evidence/init-$tag.exit"))"; fail=1; continue; }
    if tool "$proj-net" "$here/py/leakgen.py" /w > "$evidence/traffic-$tag.txt" 2>&1; then :; else echo "FAIL traffic at $tag"; fail=1; fi
    grep -E '^(ok|FAIL|RESULT)' "$evidence/traffic-$tag.txt" | sed 's/^/    /'
    mkdir -p "$datadir/$tag"
    [ "$mode" = plain ] || { echo "   waiting for the metrics export"; sleep 25; }
    save_log "$proj-rustfs-1" "$tag/rustfs.log"
    nlog=$(wc -l < "$datadir/$tag/rustfs.log")
    echo "   rustfs log lines: $nlog"
    srcs=("rustfs-log=/w/$tag/rustfs.log")
    if [ "$mode" = plain ]; then
        if [ "$nlog" -lt 5 ] && [ "$level" != warn ] && [ "$level" != error ]; then echo "FAIL the RustFS log has $nlog lines at $tag, a search of it would prove nothing"; fail=1; fi
    else
        save_log "$proj-collector-1" "$tag/collector.log"
        save_log "$proj-probe-1" "$tag/probe.log"
        tool "$proj-mon" "$here/py/httpget.py" http://metrics:8889/metrics > "$datadir/$tag/metrics-collector.txt" 2> "$evidence/metrics-collector-$tag.err"
        tool "$proj-mon" "$here/py/httpget.py" http://probe:9100/metrics > "$datadir/$tag/metrics-probe.txt" 2> "$evidence/metrics-probe-$tag.err"
        series=$(grep -c '^rustfs_' "$datadir/$tag/metrics-collector.txt")
        echo "   rustfs metric series on the Collector: $series; probe series: $(grep -c -v '^#' "$datadir/$tag/metrics-probe.txt")"
        if [ "$series" -eq 0 ]; then echo "FAIL no rustfs metrics reached the Collector at $tag, the metrics part of this audit would prove nothing"; fail=1; fi
        srcs+=("collector-log=/w/$tag/collector.log" "probe-log=/w/$tag/probe.log" "metrics-collector=/w/$tag/metrics-collector.txt" "metrics-probe=/w/$tag/metrics-probe.txt")
    fi
    chmod -R a+rX "$datadir/$tag"
    scan "$tag" "$proj-net" --labels "${srcs[@]}"
    grep -E '^(HIT|SUMMARY)' "$evidence/scan-$tag.txt" | sed 's/^/    /'
    down
done

# ---- 2. cluster, HAProxy log
if [ "$do_cluster" = 1 ]; then
    echo "== cluster behind HAProxy, log level $cluster_level"
    cluster_files
    export CONSUMER_LOG_LEVEL=$cluster_level
    down
    if dc up -d > "$evidence/up-cluster.log" 2>&1 && wait_healthy "$proj-cl-haproxy-1" 240; then
        timeout 300 docker wait "$proj-cl-init-1" > "$evidence/init-cluster.exit" 2>&1
        if [ "$(cat "$evidence/init-cluster.exit")" = 0 ]; then
            if tool "$proj-cl-net" "$here/py/leakgen.py" /w > "$evidence/traffic-cluster.txt" 2>&1; then :; else echo "FAIL traffic on the cluster"; fail=1; fi
            grep -E '^(ok|FAIL|RESULT)' "$evidence/traffic-cluster.txt" | sed 's/^/    /'
            mkdir -p "$datadir/cluster"
            save_log "$proj-cl-haproxy-1" cluster/haproxy.log
            srcs=("haproxy-log=/w/cluster/haproxy.log")
            for i in 0 1 2 3; do save_log "$proj-cl-node$i-1" "cluster/node$i.log"; srcs+=("node$i-log=/w/cluster/node$i.log"); done
            chmod -R a+rX "$datadir/cluster"
            echo "   haproxy log lines: $(wc -l < "$datadir/cluster/haproxy.log")"
            scan cluster "$proj-cl-net" "${srcs[@]}"
            grep -E '^(HIT|SUMMARY)' "$evidence/scan-cluster.txt" | sed 's/^/    /'
        else
            echo "FAIL cluster init (exit $(cat "$evidence/init-cluster.exit"))"
            fail=1
        fi
    else
        echo "FAIL cluster did not start: $(tail -n 2 "$evidence/up-cluster.log" | tr '\n' ' ')"
        fail=1
    fi
    down
fi

# ---- 3. verdict
echo "== summary of hits (tag = log level or cluster, source, kind, name, count)"
if [ -s "$hits_file" ]; then sed 's/^/    /' "$hits_file"; else echo "    none"; fi
failing=0
while IFS=$'\t' read -r tag source kind name cnt; do
    case $source in
        metrics-* | haproxy-log) failing=$((failing + 1)) ;;
        *)
            for l in $fail_levels; do
                [ "${tag#monitor-}" = "$l" ] && failing=$((failing + 1))
            done
            [ "$tag" != cluster ] || failing=$((failing + 1))
            ;;
    esac
    case $kind:$name in
        marker:key | marker:metaname | marker:metavalue | marker:body | marker:ctype)
            notes+=("$source at $tag logs a $name marker ($cnt lines)") ;;
    esac
done < "$hits_file"
for n in "${notes[@]}"; do echo "note: $n"; done
total=$(wc -l < "$hits_file")
if [ "$fail" -eq 0 ] && [ "$failing" -eq 0 ]; then
    echo "LEAK-AUDIT PASS (levels: $levels; cluster: $do_cluster; findings that do not fail the audit: $total)"
    exit 0
fi
echo "LEAK-AUDIT FAIL (run problems: $fail; failing hits: $failing; all hits: $total)"
exit 1
