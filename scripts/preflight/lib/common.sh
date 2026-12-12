#!/usr/bin/env bash
# Shared helpers for preflight.sh: configuration, result store, output formats, probe runners.
# Sourced, not executed. Needs bash >= 4.4, coreutils, util-linux.

# ---------------------------------------------------------------- configuration

# Defaults. Every PF_* value can be set in the environment, in --env-file, or (where a flag
# exists) on the command line. Flags win over the file, the file wins over the environment.
: "${PF_UID:=10001}"
: "${PF_GID:=10001}"
: "${PF_IMAGE:=}"                 # pinned server image; enables probes as PF_UID in a container
: "${PF_CONTAINER_PATH:=/data}"   # where the deployment mounts the path inside the container
: "${PF_APPARMOR_PROFILE:=}"      # profile the deployment uses; empty means Docker's stock default
: "${PF_CONTAINER_PREFIX:=rustfs-preflight}"
: "${PF_CHECK_TIMEOUT:=90}"       # hard limit per probe, seconds
: "${PF_FSYNC_SAMPLES:=300}"
: "${PF_FSYNC_BUDGET:=25}"        # seconds per fsync series (file, directory)
# space and inodes, percent free
: "${PF_SPACE_WARN_PCT:=15}"
: "${PF_SPACE_FAIL_PCT:=5}"
: "${PF_MIN_FREE_BYTES:=1073741824}"
: "${PF_INODE_WARN_PCT:=15}"
: "${PF_INODE_FAIL_PCT:=5}"
# fsync latency, milliseconds, net of the measured process spawn cost
: "${PF_FSYNC_P50_WARN_MS:=50}"
: "${PF_FSYNC_P99_WARN_MS:=250}"
: "${PF_FSYNC_P99_FAIL_MS:=2000}"
# "too fast to be a real flush", microseconds per synchronous 4 KiB write
: "${PF_FLUSH_FAST_ROT_US:=1000}"
: "${PF_FLUSH_FAST_SSD_US:=25}"
: "${PF_TS_GRANULARITY_WARN_NS:=1000000}"
: "${PF_MIN_NOFILE:=16384}"
: "${PF_PIDS_WARN:=2048}"
: "${PF_PIDS_FAIL:=1024}"
: "${PF_CLOCK_WARN_S:=0.5}"
: "${PF_CLOCK_FAIL_S:=60}"
: "${PF_XATTR_VALUE_MIN:=2048}"
: "${PF_XATTR_COUNT_MIN:=32}"
: "${PF_BYPASS_DISK_CHECK:=false}" # true when the deployment sets RUSTFS_UNSAFE_BYPASS_DISK_CHECK

# Variables a file passed with --env-file is allowed to set (no sourcing, no code execution).
# shellcheck disable=SC2034  # used by preflight.sh
PF_ENV_KEYS="PF_UID PF_GID PF_IMAGE PF_CONTAINER_PATH PF_APPARMOR_PROFILE PF_CONTAINER_PREFIX PF_CHECK_TIMEOUT
 PF_FSYNC_SAMPLES PF_FSYNC_BUDGET PF_SPACE_WARN_PCT PF_SPACE_FAIL_PCT PF_MIN_FREE_BYTES PF_INODE_WARN_PCT
 PF_INODE_FAIL_PCT PF_FSYNC_P50_WARN_MS PF_FSYNC_P99_WARN_MS PF_FSYNC_P99_FAIL_MS PF_FLUSH_FAST_ROT_US
 PF_FLUSH_FAST_SSD_US PF_TS_GRANULARITY_WARN_NS PF_MIN_NOFILE PF_PIDS_WARN PF_PIDS_FAIL PF_CLOCK_WARN_S
 PF_CLOCK_FAIL_S PF_XATTR_VALUE_MIN PF_XATTR_COUNT_MIN PF_BYPASS_DISK_CHECK PF_DATA_PATHS PF_BACKUP_PATHS
 PF_SHARED_PATHS PF_SECRET_FILES PF_PORTS PF_PEERS PF_REPLICA_IMAGE PF_NOFILE_SPEC PF_PIDS_LIMIT
 PF_COMPOSE_NOTE PF_CLOCK_REF"

# parse_env_file FILE KEYS...: read KEY=VALUE lines; only listed keys are accepted
parse_env_file() {
    local file=$1 line key val k ok
    shift
    [[ -r $file ]] || { echo "cannot read env file: $file" >&2; return 2; }
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*# ]] && continue
        [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key=${BASH_REMATCH[2]}
        val=${BASH_REMATCH[3]}
        val=${val%%[[:space:]]#*}
        val=${val%"${val##*[![:space:]]}"}
        if [[ $val =~ ^\"(.*)\"$ || $val =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}; fi
        ok=0
        for k in "$@"; do [[ $k == "$key" ]] && ok=1; done
        ((ok)) || continue
        printf -v "$key" '%s' "$val"
        # shellcheck disable=SC2163
        export "$key"
    done < "$file"
}

# ---------------------------------------------------------------- results

R_ID=(); R_ROLE=(); R_PATH=(); R_STATUS=(); R_VALUE=(); R_THRESH=(); R_WHY=(); R_FIX=(); R_GRP=()
M_NAME=(); M_LABELS=(); M_VALUE=(); M_GRP=()    # extra gauges for --prom
CUR_GROUP=""                           # service name of the drive group being checked (label "service")
N_PASS=0; N_WARN=0; N_FAIL=0; N_SKIP=0
OUT_HUMAN=1
USE_COLOR=0

# emit STATUS ID ROLE PATH VALUE THRESHOLD WHY FIX
emit() {
    local status=$1 id=$2 role=$3 path=$4 value=$5 thresh=$6 why=${7:-} fix=${8:-}
    R_ID+=("$id"); R_ROLE+=("$role"); R_PATH+=("$path"); R_STATUS+=("$status")
    R_VALUE+=("$value"); R_THRESH+=("$thresh"); R_WHY+=("$why"); R_FIX+=("$fix"); R_GRP+=("$CUR_GROUP")
    case $status in
        PASS) N_PASS=$((N_PASS + 1)) ;;
        WARN) N_WARN=$((N_WARN + 1)) ;;
        FAIL) N_FAIL=$((N_FAIL + 1)) ;;
        SKIP) N_SKIP=$((N_SKIP + 1)) ;;
    esac
    ((OUT_HUMAN)) || return 0
    local c="" z=""
    if ((USE_COLOR)); then
        z=$'\e[0m'
        case $status in PASS) c=$'\e[32m' ;; WARN) c=$'\e[33m' ;; FAIL) c=$'\e[31m' ;; SKIP) c=$'\e[36m' ;; esac
    fi
    printf '%s%-4s%s %-18s %-13s %s\n' "$c" "$status" "$z" "$id" "$role" "${path:--}"
    printf '       value: %s\n' "$value"
    [[ -n $thresh ]] && printf '       threshold: %s\n' "$thresh"
    if [[ $status == WARN || $status == FAIL ]]; then
        [[ -n $why ]] && printf '       consequence: %s\n' "$why"
        [[ -n $fix ]] && printf '       fix: %s\n' "$fix"
    elif [[ $status == SKIP && -n $fix ]]; then
        printf '       manual: %s\n' "$fix"
    fi
    return 0
}

# gauge NAME LABELS VALUE: LABELS is a ready-made label body such as: path="/x",role="data"
gauge() {
    M_NAME+=("$1"); M_LABELS+=("$2"); M_VALUE+=("$3"); M_GRP+=("$CUR_GROUP")
}

# ---------------------------------------------------------------- output formats

json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

write_json() {
    local i n=${#R_ID[@]}
    printf '{"tool":"rustfs-preflight","timestamp":%s,"summary":{"pass":%d,"warn":%d,"fail":%d,"skip":%d},"checks":[' \
        "$RUN_TS" "$N_PASS" "$N_WARN" "$N_FAIL" "$N_SKIP"
    for ((i = 0; i < n; i++)); do
        ((i > 0)) && printf ','
        printf '{"id":"%s","role":"%s","group":"%s","path":"%s","status":"%s","value":"%s","threshold":"%s","consequence":"%s","fix":"%s"}' \
            "$(json_escape "${R_ID[i]}")" "$(json_escape "${R_ROLE[i]}")" "$(json_escape "${R_GRP[i]}")" "$(json_escape "${R_PATH[i]}")" \
            "${R_STATUS[i]}" "$(json_escape "${R_VALUE[i]}")" "$(json_escape "${R_THRESH[i]}")" \
            "$(json_escape "${R_WHY[i]}")" "$(json_escape "${R_FIX[i]}")"
    done
    printf '],"measurements":['
    n=${#M_NAME[@]}
    for ((i = 0; i < n; i++)); do
        ((i > 0)) && printf ','
        printf '{"name":"%s","labels":"%s","value":%s}' "$(json_escape "${M_NAME[i]}")" "$(json_escape "${M_LABELS[i]}")" "${M_VALUE[i]}"
    done
    printf ']}\n'
}

prom_label() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    printf '%s' "$s"
}

# grp_label GROUP [EXISTING_LABELS]: ',service="x"' (or 'service="x"' when there are no other labels)
grp_label() {
    [[ -n $1 ]] || return 0
    if [[ $# -ge 2 && -z $2 ]]; then printf 'service="%s"' "$(prom_label "$1")"; else printf ',service="%s"' "$(prom_label "$1")"; fi
}

prom_help() {
    case $1 in
        rustfs_preflight_fsync_seconds) echo "fsync latency of a 4 KiB file or directory commit, net of process spawn cost; percentile 1 is the maximum" ;;
        rustfs_preflight_fsync_baseline_seconds) echo "measured cost of spawning the timing helper, removed from the fsync figures" ;;
        rustfs_preflight_dsync_write_seconds) echo "mean latency of a synchronous (O_DSYNC) 4 KiB write" ;;
        rustfs_preflight_filesystem_free_ratio) echo "available bytes over total bytes of the filesystem under the path" ;;
        rustfs_preflight_filesystem_avail_bytes) echo "bytes available to non-root users" ;;
        rustfs_preflight_inodes_free_ratio) echo "free inodes over total inodes" ;;
        rustfs_preflight_filesystem_info) echo "1 per checked path, labeled with filesystem type, mount point and device" ;;
        rustfs_preflight_block_device_info) echo "1 per whole disk behind a checked path" ;;
        rustfs_preflight_timestamp_granularity_seconds) echo "smallest step between distinct mtime or ctime values seen in a burst of writes" ;;
        rustfs_preflight_inode_reuse_ratio) echo "share of delete and recreate rounds in which the inode number was reused" ;;
        rustfs_preflight_replace_identical_ratio) echo "share of same-size replacements with identical inode, size, mtime and ctime" ;;
        rustfs_preflight_xattr_max_value_bytes) echo "largest single user xattr value accepted" ;;
        rustfs_preflight_xattr_max_attributes) echo "number of 32-byte user xattrs that fit on one file (capped at 128)" ;;
        rustfs_preflight_name_max_bytes) echo "longest file name accepted, in bytes" ;;
        rustfs_preflight_clock_offset_seconds) echo "clock offset measured by the host role (0 when not measurable)" ;;
        *) echo "preflight measurement" ;;
    esac
}

# write_prom FILE: Prometheus text exposition, written atomically (temp file in the same directory, then rename)
write_prom() {
    local file=$1 dir tmp i n
    dir=$(dirname -- "$file")
    tmp=$(mktemp "$dir/.preflight-prom.XXXXXX") || return 1
    {
        echo '# HELP rustfs_preflight_check_status Result of one preflight check: 0 pass, 1 warn, 2 fail. Skipped checks are not listed.'
        echo '# TYPE rustfs_preflight_check_status gauge'
        n=${#R_ID[@]}
        for ((i = 0; i < n; i++)); do
            case ${R_STATUS[i]} in PASS) v=0 ;; WARN) v=1 ;; FAIL) v=2 ;; *) continue ;; esac
            printf 'rustfs_preflight_check_status{check="%s",role="%s",path="%s"%s} %s\n' \
                "$(prom_label "${R_ID[i]}")" "$(prom_label "${R_ROLE[i]}")" "$(prom_label "${R_PATH[i]}")" "$(grp_label "${R_GRP[i]}")" "$v"
        done
        echo '# HELP rustfs_preflight_check_skipped 1 when a check could not run (missing tool, privilege or image).'
        echo '# TYPE rustfs_preflight_check_skipped gauge'
        for ((i = 0; i < n; i++)); do
            [[ ${R_STATUS[i]} == SKIP ]] || continue
            printf 'rustfs_preflight_check_skipped{check="%s",role="%s",path="%s"%s} 1\n' \
                "$(prom_label "${R_ID[i]}")" "$(prom_label "${R_ROLE[i]}")" "$(prom_label "${R_PATH[i]}")" "$(grp_label "${R_GRP[i]}")"
        done
        # measured values, grouped by metric name
        local seen=" " name
        n=${#M_NAME[@]}
        for ((i = 0; i < n; i++)); do
            name=${M_NAME[i]}
            [[ $seen == *" $name "* ]] && continue
            seen+="$name "
            printf '# HELP %s %s\n' "$name" "$(prom_help "$name")"
            printf '# TYPE %s gauge\n' "$name"
            local j
            for ((j = i; j < n; j++)); do
                [[ ${M_NAME[j]} == "$name" ]] && printf '%s{%s%s} %s\n' "$name" "${M_LABELS[j]}" "$(grp_label "${M_GRP[j]}" "${M_LABELS[j]}")" "${M_VALUE[j]}"
            done
        done
        echo '# HELP rustfs_preflight_last_run_timestamp_seconds unix time the preflight finished'
        echo '# TYPE rustfs_preflight_last_run_timestamp_seconds gauge'
        echo "rustfs_preflight_last_run_timestamp_seconds $RUN_TS"
        echo '# HELP rustfs_preflight_run_duration_seconds wall time of the run'
        echo '# TYPE rustfs_preflight_run_duration_seconds gauge'
        echo "rustfs_preflight_run_duration_seconds $(($(date +%s) - RUN_TS))"
        echo '# HELP rustfs_preflight_results number of checks per result'
        echo '# TYPE rustfs_preflight_results gauge'
        printf 'rustfs_preflight_results{result="pass"} %d\nrustfs_preflight_results{result="warn"} %d\n' "$N_PASS" "$N_WARN"
        printf 'rustfs_preflight_results{result="fail"} %d\nrustfs_preflight_results{result="skip"} %d\n' "$N_FAIL" "$N_SKIP"
    } > "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$file"
}

# ---------------------------------------------------------------- small helpers

# num_lt A B: floating point a < b
num_lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }
num_gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }
join_semi() { local out='' x; for x in "$@"; do out+="${out:+; }$x"; done; printf '%s' "$out"; }
fmt_ms() { awk -v u="$1" 'BEGIN { if (u == "" || u == "na") print "na"; else printf "%.2f", u / 1000 }'; }
fmt_bytes() { awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB PiB", u, " "); i = 1; while (b >= 1024 && i < 6) { b /= 1024; i++ } printf "%.1f %s", b, u[i] }'; }
# version_lt A B: A < B as dotted versions
version_lt() { [[ $1 != "$2" && $(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1) == "$1" ]]; }

# ---------------------------------------------------------------- probe runners

declare -A K=()     # key/value result of the last probe

# parse_kv: read KEY=VALUE lines from stdin into K
parse_kv() {
    local line
    K=()
    while IFS= read -r line; do
        [[ $line == *=* ]] || continue
        K[${line%%=*}]=${line#*=}
    done
}

# probe_limit SECONDS CMD...: run with a hard limit; rc 124 on timeout
probe_limit() {
    local secs=$1
    shift
    timeout -k 3 "$secs" "$@"
}

# probe_host SUB DIR [ARGS...]: run fsprobe.sh on the host as the current user
probe_host() {
    local sub=$1 dir=$2 secs=${PROBE_SECS:-$PF_CHECK_TIMEOUT} out rc
    shift 2
    out=$(probe_limit "$secs" sh "$PF_LIB/fsprobe.sh" "$sub" "$dir" "$@" 2>/dev/null)
    rc=$?
    parse_kv <<< "$out"
    K[probe.rc]=$rc
    return "$rc"
}

# probe_container SUB TARGET [ARGS...]: run fsprobe.sh in the pinned image as PF_UID:PF_GID.
# TARGET is "bind:<host dir>" or "volume:<name>"; it is mounted at PF_CONTAINER_PATH.
# PROBE_RO=1 mounts it read-only (shared-read role).
probe_container() {
    local sub=$1 target=$2 secs=${PROBE_SECS:-$PF_CHECK_TIMEOUT} out rc name mount ro=""
    shift 2
    [[ ${PROBE_RO:-0} == 1 ]] && ro=",readonly"
    case $target in
        bind:*) mount="type=bind,src=${target#bind:},dst=$PF_CONTAINER_PATH$ro" ;;
        volume:*) mount="type=volume,src=${target#volume:},dst=$PF_CONTAINER_PATH$ro" ;;
        *) return 3 ;;
    esac
    PF_SEQ=$((${PF_SEQ:-0} + 1))
    name="$PF_CONTAINER_PREFIX-$$-$PF_SEQ"
    out=$(probe_limit "$secs" docker run --rm --name "$name" --pull never --network none --read-only \
        --cap-drop ALL --security-opt no-new-privileges --user "$PF_UID:$PF_GID" \
        --cpus 1 --memory 128m --pids-limit 64 --entrypoint /bin/sh \
        --mount "$mount" --mount "type=bind,src=$PF_LIB,dst=/preflight,readonly" \
        "$PF_IMAGE" /preflight/fsprobe.sh "$sub" "$PF_CONTAINER_PATH" "$@" 2>&1)
    rc=$?
    if ((rc == 124 || rc == 137)); then docker rm -f "$name" > /dev/null 2>&1; fi
    parse_kv <<< "$out"
    K[probe.rc]=$rc
    if ((rc != 0)) && [[ -z ${K[error]:-} ]]; then K[probe.output]=${out:0:300}; fi
    return "$rc"
}

# have_docker: the docker CLI works and the image (if any) is present locally
have_docker() { command -v docker > /dev/null 2>&1 && docker info > /dev/null 2>&1; }
