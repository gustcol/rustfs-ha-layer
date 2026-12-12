#!/usr/bin/env bash
# Shared helpers for the performance harness. Sourced, not executed.

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() {
    log "ERROR: $*"
    exit 1
}

# Expand "48-63,70" into one CPU number per line.
expand_set() {
    awk -v set="$1" 'BEGIN {
        n = split(set, p, ",")
        for (i = 1; i <= n; i++) {
            if (p[i] ~ /-/) { split(p[i], r, "-"); for (c = r[1]; c <= r[2]; c++) print c }
            else if (p[i] != "") print p[i]
        }
    }'
}

count_set() { expand_set "$1" | wc -l | tr -d ' '; }

# Print "busy total" jiffies summed over the CPUs in a set, from /proc/stat.
cpuset_ticks() {
    awk -v set="$1" 'BEGIN {
        n = split(set, p, ",")
        for (i = 1; i <= n; i++) {
            if (p[i] ~ /-/) { split(p[i], r, "-"); for (c = r[1]; c <= r[2]; c++) w[c] = 1 }
            else if (p[i] != "") w[p[i]] = 1
        }
    }
    /^cpu[0-9]+ / {
        id = substr($1, 4) + 0
        if (id in w) {
            tot = 0
            for (i = 2; i <= NF; i++) tot += $i
            b += tot - ($5 + $6); t += tot
        }
    }
    END { print b + 0, t + 0 }' /proc/stat
}

# Busy percentage of a CPU set over N seconds (all tenants, including us).
cpuset_busy_pct() {
    local set="$1" secs="${2:-3}" b1 t1 b2 t2
    read -r b1 t1 < <(cpuset_ticks "$set")
    sleep "$secs"
    read -r b2 t2 < <(cpuset_ticks "$set")
    awk -v b="$((b2 - b1))" -v t="$((t2 - t1))" 'BEGIN { printf "%.1f", (t > 0 ? 100 * b / t : 0) }'
}

size_bytes() {
    case "$1" in
        *KiB) echo $((${1%KiB} * 1024)) ;;
        *MiB) echo $((${1%MiB} * 1024 * 1024)) ;;
        *GiB) echo $((${1%GiB} * 1024 * 1024 * 1024)) ;;
        *) die "unsupported size '$1' (use KiB, MiB or GiB)" ;;
    esac
}

cgroup_dir() {
    local id="$1" d
    for d in "/sys/fs/cgroup/system.slice/docker-${id}.scope" "/sys/fs/cgroup/docker/${id}"; do
        [ -d "$d" ] && {
            echo "$d"
            return 0
        }
    done
    return 1
}

cg_cpu_usec() { awk '/^usage_usec/ {print $2}' "$1/cpu.stat" 2> /dev/null || echo 0; }
cg_mem_cur() { cat "$1/memory.current" 2> /dev/null || echo 0; }
cg_mem_anon() { awk '/^anon / {print $2}' "$1/memory.stat" 2> /dev/null || echo 0; }

# One line per second until the stop file appears.
# Columns: epoch srv_cpu_usec srv_mem_cur srv_anon cli_cpu_usec cli_mem_cur
#          srv_busy srv_total cli_busy cli_total load1
sampler() {
    local out="$1" srv_cg="$2" cli_cg="$3" stop="$4" srv_set="$5" cli_set="$6"
    local sb st cb ct
    while [ ! -e "$stop" ]; do
        read -r sb st < <(cpuset_ticks "$srv_set")
        read -r cb ct < <(cpuset_ticks "$cli_set")
        printf '%s %s %s %s %s %s %s %s %s %s %s\n' "$(date +%s.%N)" \
            "$(cg_cpu_usec "$srv_cg")" "$(cg_mem_cur "$srv_cg")" "$(cg_mem_anon "$srv_cg")" \
            "$(cg_cpu_usec "$cli_cg")" "$(cg_mem_cur "$cli_cg")" \
            "$sb" "$st" "$cb" "$ct" "$(cut -d' ' -f1 /proc/loadavg)" >> "$out"
        sleep 1
    done
}

# Signed request with curl. Credentials go through a config on stdin, never argv.
# Needs ACCESS_KEY, SECRET_KEY, REGION in the environment.
s3curl() {
    printf 'user = "%s:%s"\n' "$ACCESS_KEY" "$SECRET_KEY" \
        | curl -K - --aws-sigv4 "aws:amz:${REGION}:s3" "$@"
}
