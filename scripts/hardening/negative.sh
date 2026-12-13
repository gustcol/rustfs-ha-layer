#!/usr/bin/env bash
# Negative tests: show that each control blocks what it is meant to block.
#
#   negative.sh -p <compose project> -s <secrets dir> -P <published proxy port>
#
# Runs commands inside the project's running containers with `docker exec` and expects
# them to fail (or to show the restriction). Each line prints PASS when the control held,
# with the evidence in brackets. The pids test starts many short `sleep` processes inside
# one container and removes them again; the container must stay healthy afterwards.
# Exit status 1 if any control did not hold.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker

project=""
secrets=""
port=""
while [ $# -gt 0 ]; do
    case "$1" in
        -p) project=$2; shift 2 ;;
        -s) secrets=$2; shift 2 ;;
        -P) port=$2; shift 2 ;;
        -h | --help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$project" ] && [ -n "$secrets" ] || die "-p and -s are required"
load_client_env "$secrets"

fails=0
pass() { printf 'PASS  %-58s [%s]\n' "$1" "$2"; }
fail() { printf 'FAIL  %-58s [%s]\n' "$1" "$2"; fails=$((fails + 1)); }
first() { head -n 1 | tr -d '\r' | cut -c1-110; }

node=$(service_container "$project" node0)
[ -n "$node" ] || node=$(service_container "$project" rustfs)
proxy=$(service_container "$project" haproxy)
[ -n "$node" ] && [ -n "$proxy" ] || die "could not find the RustFS and HAProxy containers of $project"
echo "targets: RustFS container and HAProxy container of project $project"

# expect_denied <label> <container> <user> <shell command> <regex that the error must match>
expect_denied() {
    local label=$1 c=$2 u=$3 cmd=$4 re=$5 out rc=0
    out=$(docker exec -u "$u" "$c" sh -c "$cmd" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ] && grep -Eqi "$re" <<< "$out"; then
        pass "$label" "$(first <<< "$out")"
    else
        fail "$label" "rc=$rc $(first <<< "$out")"
    fi
}

echo "--- 1. read-only root filesystem"
expect_denied "RustFS: create a file in /" "$node" 10001 'touch /newfile' 'read-only'
expect_denied "RustFS: overwrite the binary" "$node" 10001 'echo x >> /usr/bin/rustfs' 'read-only|permission denied'
expect_denied "RustFS: create a file in /etc" "$node" 10001 'touch /etc/newfile' 'read-only|permission denied'
expect_denied "HAProxy: create a file in /" "$proxy" 99 'touch /newfile' 'read-only'
expect_denied "HAProxy: change its configuration" "$proxy" 99 'echo x >> /usr/local/etc/haproxy/haproxy.cfg' 'read-only|permission denied'
if docker exec "$node" sh -c 'touch /tmp/ok && touch /data/ok-write && rm /tmp/ok /data/ok-write' > /dev/null 2>&1; then
    pass "RustFS: the intended writable paths (/tmp, /data) still work" "touch ok"
else
    fail "RustFS: the intended writable paths (/tmp, /data) still work" "write failed"
fi
expect_denied "RustFS: run a binary copied into /tmp (noexec)" "$node" 10001 'cp /bin/busybox /tmp/bb && /tmp/bb true' 'permission denied|not permitted'

echo "--- 2. non-root user and no capabilities"
for c in "$node" "$proxy"; do
    uid=$(docker exec "$c" id -u)
    if [ "$uid" != 0 ]; then pass "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c"): main process runs as uid $uid, not 0" "id -u"; else fail "container runs as root" "uid 0"; fi
done
pid1_uid=$(docker exec "$node" sh -c "awk '/^Uid:/ {print \$2}' /proc/1/status")
if [ "$pid1_uid" = 10001 ]; then pass "RustFS: PID 1 has uid 10001" "/proc/1/status"; else fail "RustFS PID 1 uid" "$pid1_uid"; fi
capeff=$(docker exec "$node" sh -c "awk '/^CapEff:/ {print \$2}' /proc/1/status")
if [ "$capeff" = 0000000000000000 ]; then pass "RustFS: effective capability set is empty" "CapEff=$capeff"; else fail "RustFS effective capabilities" "$capeff"; fi
expect_denied "RustFS: root inside the container cannot chown (no CAP_CHOWN)" "$node" 0 'touch /tmp/c && chown 1234 /tmp/c' 'not permitted'
expect_denied "RustFS: root inside the container cannot mount (no CAP_SYS_ADMIN)" "$node" 0 'mount -t tmpfs none /mnt' 'not permitted|permission denied|must be superuser'
expect_denied "RustFS: root inside the container cannot create a device node" "$node" 0 'mknod /tmp/null c 1 3' 'not permitted'
nnp=$(docker exec "$node" sh -c "awk '/^NoNewPrivs:/ {print \$2}' /proc/1/status")
if [ "$nnp" = 1 ]; then pass "RustFS: NoNewPrivs is set (setuid binaries cannot raise privileges)" "NoNewPrivs=1"; else fail "NoNewPrivs" "$nnp"; fi
expect_denied "HAProxy: root inside the container cannot chown" "$proxy" 0 'touch /tmp/c 2>/dev/null; chown 1234 /var/lib/haproxy' 'not permitted|read-only'

echo "--- 3. default seccomp and AppArmor stay on"
sec=$(docker exec "$node" sh -c "awk '/^Seccomp:/ {print \$2}' /proc/1/status")
if [ "$sec" = 2 ]; then pass "RustFS: a seccomp filter is attached to PID 1" "Seccomp=2 (filter mode)"; else fail "seccomp" "Seccomp=$sec"; fi
aa=$(docker exec "$node" cat /proc/1/attr/current 2> /dev/null || echo none)
if [[ "$aa" == docker-default* ]]; then
    pass "RustFS: AppArmor profile docker-default is enforced" "$aa"
elif [[ "$aa" == rustfs-hardening-default* ]]; then
    pass "RustFS: AppArmor profile rustfs-hardening-default (stock rules plus unix) is enforced" "$aa"
else
    printf 'WARN  %-58s [%s]\n' "RustFS: AppArmor profile" "$aa"
fi
expect_denied "RustFS: unshare a user namespace is blocked" "$node" 10001 'unshare -U true' 'not permitted|permission denied|operation not|invalid argument|not found' || true

echo "--- 4. pids_limit"
# Read the container's cgroup (v2) from the host: pids.events counts the times the limit was hit
# ("max N"). Reading from the host matters, because inside a container that is at its limit
# even `docker exec` cannot start a new process.
cg_dir() {
    local pid
    pid=$(docker inspect -f '{{.State.Pid}}' "$1")
    echo "/sys/fs/cgroup$(cut -d: -f3 "/proc/$pid/cgroup" | head -n 1)"
}
for c in "$proxy" "$node"; do
    svc=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c")
    limit=$(docker inspect -f '{{.HostConfig.PidsLimit}}' "$c")
    cg=$(cg_dir "$c")
    ev0=$(awk '/^max/ {print $2}' "$cg/pids.events")
    # The shell loop tries to start limit+200 sleeping children; busybox sh stops at the first refused fork.
    out=$(docker exec -u 0 "$c" sh -c "n=0; while [ \$n -lt $((limit + 200)) ]; do sleep 8 & n=\$((n+1)); done; true" 2>&1 || true)
    peak=$(cat "$cg/pids.peak")
    ev1=$(awk '/^max/ {print $2}' "$cg/pids.events")
    refused=$(grep -ci "can't fork\|resource temporarily" <<< "$out" || true)
    # pids.events "max" is the kernel's own count of forks refused because of the limit. pids.peak can
    # read a few above the limit, because it also counts the attempts that were refused.
    if [ "$refused" -gt 0 ] && [ "$ev1" -gt "$ev0" ]; then
        pass "$svc: fork bomb stopped at pids_limit=$limit" "fork refused, kernel counted $((ev1 - ev0)) refused fork(s), cgroup peak $peak (limit $limit)"
    else
        fail "$svc: fork bomb stopped at pids_limit=$limit" "refused=$refused peak=$peak events $ev0 -> $ev1"
    fi
    # The sleeps end after 8 s; wait until the cgroup is back to normal before moving on.
    end=$((SECONDS + 90))
    while [ "$SECONDS" -lt "$end" ] && [ "$(cat "$cg/pids.current")" -gt 100 ]; do sleep 2; done
    now=$(cat "$cg/pids.current")
    if [ "$now" -le 100 ]; then pass "$svc: pids back to $now after the children exit (init reaps them)" "pids.current=$now"; else fail "$svc: processes not reaped" "pids.current=$now"; fi
    if wait_healthy "$c" 120; then pass "$svc: still healthy after the fork test" "healthy"; else fail "$svc: unhealthy after the fork test" "see docker logs"; fi
done

echo "--- 5. secrets and environment"
mapfile -t all < <(project_containers "$project")
leak=0
for v in "$S3_SECRET_KEY" "$S3_ACCESS_KEY" "$STATS_PASSWORD"; do
    n=$(docker inspect "${all[@]}" | grep -cF -- "$v" || true)
    leak=$((leak + n))
done
if [ "$leak" = 0 ]; then pass "no credential value appears in docker inspect output" "0 matches for 3 values"; else fail "credential found in docker inspect" "$leak matches"; fi
env_keys=$(docker exec "$node" sh -c 'env | grep -cE "^RUSTFS_(ACCESS|SECRET)_KEY=" || true')
if [ "$env_keys" = 0 ]; then pass "RustFS: no RUSTFS_ACCESS_KEY or RUSTFS_SECRET_KEY variable at all" "0 variables"; else fail "credential variables present" "$env_keys"; fi
sfile=$(docker exec "$node" sh -c 'ls -l /run/secrets | tail -n +2 | wc -l')
# Two credential files, plus the IAM master key file when the base layer has the IAM key feature.
expected_files=2
if docker exec "$node" test -e /run/secrets/iam_master_key; then expected_files=3; fi
if [ "$sfile" = "$expected_files" ]; then pass "RustFS: secrets delivered as $expected_files files under /run/secrets" "$sfile files"; else fail "secret files" "$sfile, expected $expected_files"; fi
if [ "$expected_files" = 3 ]; then
    kmode=$(docker exec "$node" stat -c %a /run/secrets/iam_master_key)
    if [ "$kmode" = 640 ]; then pass "RustFS: the IAM master key file is mode 640 (group read only)" "$kmode"; else fail "IAM master key file mode" "$kmode"; fi
    if docker exec "$node" sh -c 'env | grep -q "^RUSTFS_IAM_MASTER_KEY"'; then fail "IAM master key in the exec environment" "present"; else pass "RustFS: the IAM master key is not in the container environment" "absent"; fi
fi
expect_denied "RustFS: the secret files are read-only" "$node" 10001 'echo x >> /run/secrets/rustfs_secret_key' 'read-only|permission denied'

echo "--- 6. network exposure"
expect_denied "RustFS: no route to the internet (internal network)" "$node" 10001 'curl -sS -m 5 -o /dev/null https://example.com' 'could not resolve|failed to connect|timed out|network is unreachable|resolve host'
if [ -z "$(docker port "$node")" ]; then pass "RustFS: no published ports" "docker port is empty"; else fail "RustFS publishes ports" "$(docker port "$node" | first)"; fi
published=$(docker port "$proxy" | sed 's/ -> .*://' | sort -u | tr '\n' ' ')
pub_ip=$(docker port "$proxy" | sed 's/.* -> //' | sed 's/:[0-9]*$//' | sort -u | tr '\n' ' ')
if [ "$pub_ip" = "127.0.0.1 " ] && [ "$(docker port "$proxy" | wc -l)" = 1 ]; then pass "HAProxy: one published port, on loopback only" "$(docker port "$proxy" | first | sed 's/[0-9.]*:/ADDR:/2')"; else fail "HAProxy published ports" "$pub_ip $published"; fi
if [ -n "$port" ]; then
    other=$(ip -4 route get 192.0.2.1 2> /dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)
    if [ -n "$other" ]; then
        if curl -sS -m 4 -o /dev/null "http://$other:$port/" 2> /dev/null; then fail "published port is reachable on a non-loopback address" "connected"; else pass "published port is not reachable on the host's other address" "connection refused or timed out"; fi
    fi
    code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/health/ready" || true)
    printf 'INFO  loopback request through HAProxy returned HTTP %s\n' "$code"
fi
# The stats page is plain HTTP in the layer's own stacks and HTTPS in the encrypted one. Detect which: a plain
# request to a TLS listener gets no HTTP answer.
probe=$(docker exec "$proxy" sh -c 'wget -q -S -O /dev/null http://127.0.0.1:8404/stats 2>&1 | head -n 1' || true)
if grep -q 'HTTP/' <<< "$probe"; then
    stats_scheme=http
    unauth=$probe
    if docker exec "$proxy" test -r /run/secrets/haproxy_stats_password 2> /dev/null; then
        auth=$(docker exec "$proxy" sh -c 'pw=$(cat /run/secrets/haproxy_stats_password); h=$(printf "admin:%s" "$pw" | base64); wget -q -S -O /dev/null --header "Authorization: Basic $h" http://127.0.0.1:8404/stats 2>&1 | head -n 1' || true)
    else
        # no secret file in the container (hashed userlist): send the header computed here, over stdin
        auth=$(printf 'Basic %s\n' "$(printf 'admin:%s' "$STATS_PASSWORD" | base64)" | docker exec -i "$proxy" sh -c 'read -r h; wget -q -S -O /dev/null --header "Authorization: $h" http://127.0.0.1:8404/stats 2>&1 | head -n 1' || true)
    fi
else
    # TLS: ask from a RustFS node, which has curl and the stack's CA, through the haproxy name.
    stats_scheme=https
    curl_stats=(curl -sS -m 8 -o /dev/null -w '%{http_code}' --cacert /tls/ca.crt --connect-to localhost:8404:haproxy:8404 https://localhost:8404/stats)
    unauth="HTTP $(docker exec "$node" "${curl_stats[@]}" 2>&1 || true)"
    auth="HTTP $(printf 'user = "admin:%s"\n' "$STATS_PASSWORD" | docker exec -i "$node" "${curl_stats[@]}" -K - 2>&1 || true)"
fi
echo "stats scheme: $stats_scheme"
if grep -q '401' <<< "$unauth"; then pass "HAProxy stats page ($stats_scheme) without credentials is refused" "$(tr -s ' ' <<< "$unauth" | first)"; else fail "stats page without credentials" "$unauth"; fi
if grep -q '200' <<< "$auth"; then pass "HAProxy stats page ($stats_scheme) with the right credentials works" "$(tr -s ' ' <<< "$auth" | first)"; else fail "stats page with credentials" "$auth"; fi
expect_denied "no Docker socket inside the RustFS container" "$node" 10001 'ls /var/run/docker.sock' 'no such file'

if [ "$fails" -gt 0 ]; then
    echo "NEGATIVE: FAIL ($fails controls did not hold)"
    exit 1
fi
echo "NEGATIVE: PASS"
