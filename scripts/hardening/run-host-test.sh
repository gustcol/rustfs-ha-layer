#!/usr/bin/env bash
# Full test run of the hardening profile on one Docker host. Everything it creates is named
# with the given prefix, lives under the given directory, and is removed at the end.
#
#   run-host-test.sh -d <work dir> [-x <name prefix>] [--skip-perf | --perf-only | --only-migration | --only-single] [--keep]
#
# Phases, each written to <work dir>/out/NN-name.txt:
#   00 host facts (kernel, Docker, Compose, cgroup, AppArmor, default nofile)
#   01 why a stack might have been given `user: root` (ownership-experiment.sh)
#   10 single-node layout: up, audit, smoke, restart each container, negative tests,
#      audit again, peak process counts
#   20 distributed layout: the unhardened base file first (audit is expected to FAIL, an
#      object is written), then the hardened override on the same volumes (migration of root-owned data),
#      audit, smoke, restart each container, kill one node, negative tests, audit again, peaks
#   30 performance: base file and hardened override alternated, indicative only
#   99 cleanup
#
# Requirements: docker with compose v2.24 or later, mc, curl, jq, openssl, bash 4.
# Nothing outside <work dir> and the prefixed docker objects is touched, and no existing
# container, volume or network is stopped or modified.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker mc curl jq openssl ss

work=""
prefix=rustfsha-hard
skip_perf=0
perf_only=0
only_migration=0
only_single=0
keep=0
while [ $# -gt 0 ]; do
    case "$1" in
        -d) work=$2; shift 2 ;;
        -x) prefix=$2; shift 2 ;;
        --skip-perf) skip_perf=1; shift ;;
        --perf-only) perf_only=1; shift ;;
        --only-migration) only_migration=1; skip_perf=1; shift ;;
        --only-single) only_single=1; skip_perf=1; shift ;;
        --keep) keep=1; shift ;;
        -h | --help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$work" ] || die "-d <work dir> is required"
mkdir -p "$work/out"
secrets="$work/secrets"
out="$work/out"

RUSTFS_IMAGE_DEFAULT="rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c"
HAPROXY_IMAGE_DEFAULT="haproxy:3.2.28-alpine@sha256:eafff59d618230cbbfac285637a1d4e8320b44f36d5fafde41926e86b2bb126e"

C="$here/compose.sh"
port_main=$(free_port 18400)
port_stats=$(free_port $((port_main + 1)))
export RUSTFS_SECRETS_DIR="$secrets"
export RUSTFS_PROXY_PORT="$port_main" HAPROXY_STATS_PORT="$port_stats"
export RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true
export RUSTFS_BIND_ADDR=127.0.0.1

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
phase() { log "== $1"; }
run_to() { # run_to <file> <command...>   (output of up_stack goes to its own log file)
    local f=$1
    shift
    if [ "$1" = up_stack ]; then "$@" > /dev/null 2>&1; else "$@" > "$out/$f" 2>&1; fi
    local rc=$?
    log "   $f rc=$rc"
    return $rc
}

peaks() { # peaks <project>: cgroup peaks per container
    local c pid cg
    for c in $(project_containers "$1"); do
        [ "$(docker inspect -f '{{.State.Running}}' "$c")" = true ] || continue
        pid=$(docker inspect -f '{{.State.Pid}}' "$c")
        cg="/sys/fs/cgroup$(cut -d: -f3 "/proc/$pid/cgroup" | head -n 1)"
        printf '%-44s pids.current=%s pids.peak=%s pids.max=%s mem.peak=%sMiB mem.max=%sMiB\n' "$c" \
            "$(cat "$cg/pids.current")" "$(cat "$cg/pids.peak" 2> /dev/null || echo n/a)" "$(cat "$cg/pids.max")" \
            "$(($(cat "$cg/memory.peak" 2> /dev/null || echo 0) / 1048576))" "$(($(cat "$cg/memory.max") / 1048576))"
    done
}

cleanup() {
    phase "99 cleanup"
    local p
    for p in "$prefix-single" "$prefix-dist"; do
        RUSTFS_PROJECT_NAME=$p "$C" distributed down -v --remove-orphans > /dev/null 2>&1 || true
        RUSTFS_PROJECT_NAME=$p "$C" single down -v --remove-orphans > /dev/null 2>&1 || true
    done
    {
        echo "containers left with the prefix:"
        docker ps -a --format '{{.Names}}' | grep -c "^$prefix" || true
        echo "volumes left with the prefix:"
        docker volume ls --format '{{.Name}}' | grep -c "^$prefix" || true
        echo "networks left with the prefix:"
        docker network ls --format '{{.Name}}' | grep -c "^$prefix" || true
    } > "$out/99-cleanup.txt" 2>&1
    cat "$out/99-cleanup.txt"
}

# up_stack <layout> <log file> [--baseline] [--purge]: docker compose up -d with a fresh published
# port on every attempt. On a busy host another process can take the chosen port between "is it
# free" and the bind (both test hosts have wide ephemeral port ranges), and a cluster sometimes
# fails to form on the first try; a failed start keeps the last log lines of each container and
# is retried. --purge also removes the volumes before a retry (only for fresh stacks, never
# for the migration step, which must keep its data).
# pick_port: a free port. If the host's ephemeral range starts high (outgoing connections can then
# grab any port above it), choose below it; otherwise use a high fixed range.
pick_port() {
    local low
    low=$(cut -f1 /proc/sys/net/ipv4/ip_local_port_range)
    if [ "$low" -gt 3000 ]; then free_port $((low - 700 + RANDOM % 600)); else free_port $((18400 + RANDOM % 400)); fi
}

# wait_proxy_ready: HAProxy starts servers "fully-down" and needs a few health checks before it routes.
wait_proxy_ready() {
    local end=$((SECONDS + 90))
    until curl -fs -m 3 -o /dev/null "http://127.0.0.1:$port_main/health/ready"; do
        [ "$SECONDS" -lt "$end" ] || return 1
        sleep 2
    done
}

up_stack() {
    local layout=$1 log=$2 purge=0 flag=() attempt n
    shift 2
    for a in "$@"; do
        case "$a" in --baseline | --baseline-root) flag=("$a") ;; --purge) purge=1 ;; esac
    done
    for attempt in 1 2 3 4 5; do
        port_main=$(pick_port)
        export RUSTFS_PROXY_PORT="$port_main"
        if "$C" "${flag[@]}" "$layout" up -d > "$log" 2>&1 && wait_proxy_ready; then return 0; fi
        echo "$(basename "$log") attempt $attempt failed (port $port_main)" >> "$out/retries.txt"
        ss -tanH "( sport = :$port_main )" 2>&1 | head -n 5 >> "$out/retries.txt"
        for n in $(project_containers "$RUSTFS_PROJECT_NAME"); do
            docker logs --tail 15 "$n" 2>&1 | cut -c1-300 > "$out/fail-$(basename "$log" .txt)-a$attempt-$n.txt"
        done
        tail -n 3 "$log" | cut -c1-300 >> "$out/retries.txt"
        if [ "$purge" = 1 ]; then "$C" "${flag[@]}" "$layout" down -v --remove-orphans > /dev/null 2>&1; else "$C" "${flag[@]}" "$layout" down --remove-orphans > /dev/null 2>&1; fi
        sleep 3
    done
    return 1
}

phase "00 host facts"
{
    echo "kernel: $(uname -r)"
    echo "docker server: $(docker version --format '{{.Server.Version}}')"
    echo "compose: $(docker compose version --short)"
    echo "cgroup version/driver: $(docker info --format '{{.CgroupVersion}} {{.CgroupDriver}}')"
    echo "security options: $(docker info --format '{{.SecurityOptions}}')"
    echo "default runtime: $(docker info --format '{{.DefaultRuntime}}')"
    echo "apparmor enabled in kernel: $(cat /sys/module/apparmor/parameters/enabled 2> /dev/null || echo n/a)"
    echo "cpus: $(nproc)  load: $(cut -d' ' -f1-3 /proc/loadavg)"
    echo "ephemeral port range: $(cat /proc/sys/net/ipv4/ip_local_port_range)"
    echo "default container nofile (soft/hard): $(docker run --rm --pull never --entrypoint sh "${RUSTFS_IMAGE:-$RUSTFS_IMAGE_DEFAULT}" -c 'echo $(ulimit -Sn)/$(ulimit -Hn)')"
    echo "mc: $(mc --version | head -n 1 | cut -c1-40)"
    echo "curl: $(curl --version | head -n 1 | cut -d' ' -f1-2)"
} > "$out/00-host.txt" 2>&1
cat "$out/00-host.txt"

# AppArmor: some hosts need the stock-plus-unix profile (see apparmor/rustfs-hardening-default)
loaded_profile=0
if "$here/apparmor-profile.sh" needed; then
    log "stock docker-default blocks unix sockets on this host: loading rustfs-hardening-default"
    "$here/apparmor-profile.sh" load > "$out/00-apparmor-load.txt" 2>&1 && loaded_profile=1
    export RUSTFS_APPARMOR_PROFILE=rustfs-hardening-default
    echo "AppArmor profile in use: rustfs-hardening-default (docker-default blocks unix sockets here)" >> "$out/00-host.txt"
else
    echo "AppArmor profile in use: docker-default (stock)" >> "$out/00-host.txt"
fi

# secrets
if [ ! -e "$secrets/rustfs_access_key" ]; then "$here/gen-secrets.sh" "$secrets" > /dev/null; fi

# images by digest (pull only what is missing; nothing existing is touched)
phase "images"
for img in "$RUSTFS_IMAGE_DEFAULT" "$HAPROXY_IMAGE_DEFAULT"; do
    if docker image inspect "$img" > /dev/null 2>&1; then log "   present: ${img%%@*}"; else docker pull -q "$img" > /dev/null && log "   pulled: ${img%%@*}" && echo "${img%%@*}" >> "$work/pulled-images"; fi
done
docker image inspect rustfs/rustfs:1.0.7 > /dev/null 2>&1 || docker tag "$RUSTFS_IMAGE_DEFAULT" rustfs/rustfs:1.0.7 2> /dev/null || true

phase "01 ownership experiment"
run_to 01-ownership.txt "$here/ownership-experiment.sh" rustfs/rustfs:1.0.7 "$prefix-ownership"

if [ "$perf_only" = 0 ]; then
if [ "$only_migration" = 0 ] && [ "$only_single" = 0 ]; then
    phase "02 writable paths (measured)"
    run_to 02-writable-paths.txt "$here/writable-paths.sh" "$prefix-wp"
fi

# ---------------------------------------------------------------- single
if [ "$only_migration" = 0 ]; then
phase "10 single-node layout"
export RUSTFS_PROJECT_NAME="$prefix-single"
run_to 10-single-up.txt up_stack single "$out/10-single-up.txt" --purge
run_to 10-single-ps.txt "$C" single ps -a
run_to 11-single-audit.txt "$here/audit.sh" -p "$prefix-single" --secrets-dir "$secrets"
run_to 12-single-smoke.txt "$here/smoke.sh" -e "127.0.0.1:$port_main" -s "$secrets" -p "$prefix-single"
run_to 16-single-peaks-after-smoke.txt peaks "$prefix-single"
run_to 13-single-restart.txt "$here/resilience.sh" -p "$prefix-single" -e "127.0.0.1:$port_main" -s "$secrets" --no-kill
run_to 14-single-negative.txt "$here/negative.sh" -p "$prefix-single" -s "$secrets" -P "$port_main"
run_to 15-single-audit-after.txt "$here/audit.sh" -p "$prefix-single" --secrets-dir "$secrets"
docker logs "$(service_container "$prefix-single" haproxy)" 2>&1 | tail -n 5 > "$out/17-single-haproxy-log-tail.txt"
"$C" single down -v --remove-orphans > "$out/18-single-down.txt" 2>&1
fi

# ---------------------------------------------------------------- distributed
if [ "$only_single" = 0 ]; then
phase "20 distributed layout"
export RUSTFS_PROJECT_NAME="$prefix-dist"
# the original stack, as the layer ships it
run_to 20-dist-baseline-up.txt up_stack distributed "$out/20-dist-baseline-up.txt" --baseline-root --purge
run_to 21-dist-baseline-audit.txt "$here/audit.sh" -p "$prefix-dist" --quiet
mapfile -t base_containers < <(project_containers "$prefix-dist")
docker inspect -f '{{.Name}} user={{printf "%q" .Config.User}} readonly={{.HostConfig.ReadonlyRootfs}} caps_dropped={{.HostConfig.CapDrop}} secopt={{.HostConfig.SecurityOpt}}' "${base_containers[@]}" > "$out/22-dist-baseline-inspect.txt" 2>&1
run_to 23-dist-baseline-smoke.txt "$here/smoke.sh" -e "127.0.0.1:$port_main" -s "$secrets" -p "$prefix-dist"
# leave an object behind on the root-owned volumes to prove migration
load_client_env "$secrets"
mig_dir=$(mktemp -d)
dd if=/dev/urandom of="$mig_dir/migrate.bin" bs=1024 count=512 status=none
mig_sum=$(sha256sum < "$mig_dir/migrate.bin" | cut -d' ' -f1)
export MC_HOST_hard="http://${S3_ACCESS_KEY}:${S3_SECRET_KEY}@127.0.0.1:${port_main}"
mc --config-dir "$mig_dir/mc" --no-color --quiet mb hard/migrate > "$out/24-migration-write.txt" 2>&1
mc --config-dir "$mig_dir/mc" --no-color --quiet cp "$mig_dir/migrate.bin" hard/migrate/migrate.bin >> "$out/24-migration-write.txt" 2>&1
{
    echo "owners of the data directory on node0 volume while the stack still runs as root:"
    docker run --rm --pull never --entrypoint sh -v "$prefix-dist_dist-node0-data:/d:ro" "$RUSTFS_IMAGE_DEFAULT" -c 'find /d -maxdepth 2 -exec stat -c "%u:%g %n" {} + 2>&1' 2>&1 || true
} >> "$out/24-migration-write.txt"
"$C" --baseline-root distributed down --remove-orphans > "$out/25-dist-baseline-down.txt" 2>&1
# the hardened override on the same volumes
run_to 26-dist-hardened-up.txt up_stack distributed "$out/26-dist-hardened-up.txt"
# the published port is chosen again on every start, so point the client at the new one
export MC_HOST_hard="http://${S3_ACCESS_KEY}:${S3_SECRET_KEY}@127.0.0.1:${port_main}"
{
    grep -i "init-perms" "$out/26-dist-hardened-up.txt" || true
    docker logs "$(service_container "$prefix-dist" init-perms)" 2>&1
} > "$out/27-dist-init-perms-log.txt"
{
    echo "owners after the init step (volume read through a throwaway container):"
    docker run --rm --pull never --entrypoint sh -v "$prefix-dist_dist-node0-data:/d:ro" "$RUSTFS_IMAGE_DEFAULT" -c 'find /d -maxdepth 2 -exec stat -c "%u:%g %n" {} + 2>&1' 2>&1 || true
    mc --config-dir "$mig_dir/mc" --no-color --quiet cp hard/migrate/migrate.bin "$mig_dir/migrate.back" 2>&1
    if [ "$(sha256sum < "$mig_dir/migrate.back" | cut -d' ' -f1)" = "$mig_sum" ]; then echo "PASS  object written by the root-run stack reads back intact after migration"; else echo "FAIL  object differs after migration"; fi
    mc --config-dir "$mig_dir/mc" --no-color --quiet rb --force hard/migrate 2>&1
} > "$out/28-migration-read.txt" 2>&1
tail -n 3 "$out/28-migration-read.txt"
rm -rf "$mig_dir"
if [ "$only_migration" = 1 ]; then
    cleanup
    if [ "$loaded_profile" = 1 ]; then "$here/apparmor-profile.sh" unload > "$out/99-apparmor-unload.txt" 2>&1 || true; fi
    exit 0
fi
run_to 30-dist-audit.txt "$here/audit.sh" -p "$prefix-dist" --secrets-dir "$secrets"
run_to 31-dist-smoke.txt "$here/smoke.sh" -e "127.0.0.1:$port_main" -s "$secrets" -p "$prefix-dist"
run_to 35-dist-peaks-after-smoke.txt peaks "$prefix-dist"
run_to 32-dist-resilience.txt "$here/resilience.sh" -p "$prefix-dist" -e "127.0.0.1:$port_main" -s "$secrets"
run_to 33-dist-negative.txt "$here/negative.sh" -p "$prefix-dist" -s "$secrets" -P "$port_main"
run_to 34-dist-audit-after.txt "$here/audit.sh" -p "$prefix-dist" --secrets-dir "$secrets"
fi
fi

# ---------------------------------------------------------------- performance
if [ "$skip_perf" = 0 ]; then
    phase "30 performance (alternating base file and hardened override)"
    "$C" distributed down -v --remove-orphans > /dev/null 2>&1
    : > "$out/40-perf.txt"
    for round in 1 2; do
        for mode in baseline hardened; do
            if [ "$mode" = baseline ]; then flag=(--baseline); else flag=(); fi
            if up_stack distributed "$out/40-perf-up-$mode-$round.txt" "${flag[@]}" --purge; then
                "$here/bench.sh" -e "127.0.0.1:$port_main" -s "$secrets" -l "$mode-r$round" -r 3 >> "$out/40-perf.txt" 2>&1
                if [ "$mode" = hardened ]; then peaks "$prefix-dist" > "$out/41-perf-peaks-hardened-$round.txt" 2>&1; fi
            else
                echo "$mode-r$round: stack did not start, no measurement" >> "$out/40-perf.txt"
            fi
            "$C" "${flag[@]}" distributed down -v --remove-orphans > /dev/null 2>&1
            log "   perf round $round $mode done"
        done
    done
fi

# the patches proposed for the existing files, tested on their own (not possible where the stock
# AppArmor profile blocks the server, because the unmodified files cannot start there)
if [ "$perf_only" = 0 ] && [ "$only_migration" = 0 ] && [ "$only_single" = 0 ]; then
    phase "50 proposed patches"
    if [ -n "${RUSTFS_APPARMOR_PROFILE:-}" ]; then
        echo "skipped: the unmodified base files cannot start under the stock AppArmor profile on this host" > "$out/50-proposed-patches.txt"
    else
        run_to 50-proposed-patches.txt "$here/test-proposed-patches.sh" -d "$work/patch-test" -x "$prefix-prop"
    fi
fi

[ "$keep" = 1 ] || cleanup
# images pulled by this run are removed (rmi fails harmlessly if something else uses them)
if [ "$keep" = 0 ] && [ -r "$work/pulled-images" ]; then
    while read -r i; do
        if docker rmi "$i" > /dev/null 2>&1; then log "removed image $i"; else log "image $i kept (in use)"; fi
    done < "$work/pulled-images"
fi
if [ "$loaded_profile" = 1 ] && [ "$keep" = 0 ]; then
    if "$here/apparmor-profile.sh" unload > "$out/99-apparmor-unload.txt" 2>&1; then log "unloaded AppArmor profile"; else log "AppArmor profile still loaded"; fi
fi
log "finished"
