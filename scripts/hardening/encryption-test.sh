#!/usr/bin/env bash
# Starts the encrypted distributed stack (deploy/encryption: OpenBao Transit, TLS on every hop)
# with the hardening overrides, then audits it, runs the negative tests and the S3 smoke test over TLS.
#
#   encryption-test.sh -s <encryption directory> -d <scratch dir> [-x <name prefix>] [--keep]
#                      [--obs | --monitoring-glue <compose file> --observ <monitoring ha directory>]
#
# <encryption directory> is deploy/encryption of the other branch. It is only read: the
# script copies it (and the scripts/pq helpers that stack.sh sources) to <scratch dir> in the same
# layout, copies the overrides next to it and runs the documented sequence with the stack's own
# `stack.sh`:
#
#   ./stack.sh init
#   ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.distributed.yml" ./stack.sh up distributed
#
# ENC_EXTRA_COMPOSE_FILES is the stack's hook (a space separated list of compose files in that
# directory, added after the stack's own files and before its AppArmor files). If this copy of stack.sh
# does not honor it the script stops with an error.
#
# --obs sets ENC_OBS=1 (the stack's own Collector and Prometheus) and adds
# docker-compose.hardening.monitoring.yml, so the whole thing comes from shipped files:
#
#   ENC_OBS=1 ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.distributed.yml docker-compose.hardening.monitoring.yml" ./stack.sh up distributed
#
# --monitoring-glue <file> --observ <dir> joins the monitoring services (Collector, Prometheus, Grafana)
# to the stack from a compose file that defines them (for example the one in the security verification suite)
# and adds docker-compose.hardening.monitoring-grafana.yml. <dir> is the monitoring worktree's
# deploy/observability directory; its compose/secrets/grafana_admin_password (made by its prepare.sh)
# is required. The script makes it mode 0640 with grafana-secret.sh (it fails closed if that is not possible),
# exports GRAFANA_SECRET_GID for the override's group_add, checks the mode inside the Grafana container, and
# includes the password in the check that no secret is in a process environment. The glue file must mount the
# secret at /run/secrets/grafana_admin_password and read it with $__file{}.
#
# Everything runs under the project name <prefix>-enc-dist and is removed at the end (stack.sh destroy,
# then the scratch dir), and the AppArmor profile is unloaded again if this script loaded it.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker openssl python3 mc

src=""
work=""
prefix=rustfsha-hard
keep=0
glue=""
observ=""
obs=0
while [ $# -gt 0 ]; do
    case "$1" in
        -s) src=$2; shift 2 ;;
        -d) work=$2; shift 2 ;;
        -x) prefix=$2; shift 2 ;;
        --keep) keep=1; shift ;;
        --monitoring-glue) glue=$2; shift 2 ;;
        --observ) observ=$2; shift 2 ;;
        --obs) obs=1; shift ;;
        -h | --help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -d "$src" ] && [ -n "$work" ] || die "-s <encryption dir> and -d <scratch dir> are required"
if [ -n "$glue" ]; then [ -f "$glue" ] && [ -d "$observ" ] || die "--monitoring-glue needs an existing file and --observ <dir>"; fi
if [ -n "$glue" ]; then
    [ -f "$observ/compose/secrets/grafana_admin_password" ] || die "$observ/compose/secrets/grafana_admin_password is missing (run the monitoring stack's compose/prepare.sh first)"
    GRAFANA_SECRET_GID=$("$here/grafana-secret.sh" "$observ/compose/secrets/grafana_admin_password") || die "cannot restrict the Grafana password file; not starting"
    export GRAFANA_SECRET_GID
    # A free /24 and a fixed Prometheus address in it (Prometheus listens on that address only).
    mn=150
    while grep -q "^10\.$mn\." <<< "$(docker network ls -q | xargs docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' 2> /dev/null)"; do mn=$((mn + 1)); done
    MON_OBS_SUBNET="10.$mn.0.0/24"
    MON_PROM_IP="10.$mn.0.10"
    hn=$((mn + 1))
    while grep -q "^10\.$hn\." <<< "$(docker network ls -q | xargs docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' 2> /dev/null)"; do hn=$((hn + 1)); done
    MON_HAP_SUBNET="10.$hn.0.0/24"
    MON_HAP_IP="10.$hn.0.250"
    export MON_OBS_SUBNET MON_PROM_IP MON_HAP_SUBNET MON_HAP_IP
fi
rm -rf "$work"
repo_src=$(cd "$src/../.." && pwd)
enc="$work/deploy/encryption"
mkdir -p "$enc" "$work/scripts"
# stack.sh sources scripts/pq/lib.sh relative to its own directory, so keep the repository layout.
cp -R "$repo_src/scripts/pq" "$work/scripts/pq"
(cd "$src" && tar cf - --exclude=certs --exclude=secrets --exclude=.env --exclude=.stack-state .) | (cd "$enc" && tar xf -)
ov="$REPO_ROOT/deploy/hardening/encryption"
cp "$ov/docker-compose.hardening.distributed.yml" "$enc/"
cd "$enc"

extra="docker-compose.hardening.distributed.yml"
if [ -n "$glue" ]; then
    cp "$glue" docker-compose.glue-monitoring.yml
    cp "$ov/docker-compose.hardening.monitoring-grafana.yml" docker-compose.hardening.monitoring-grafana.yml
    extra="$extra docker-compose.glue-monitoring.yml docker-compose.hardening.monitoring-grafana.yml"
fi
if [ "$obs" = 1 ]; then
    [ -z "$glue" ] || die "--obs and --monitoring-glue are alternatives"
    cp "$ov/docker-compose.hardening.monitoring.yml" docker-compose.hardening.monitoring.yml
    extra="$extra docker-compose.hardening.monitoring.yml"
    export ENC_OBS=1
fi

grep -q 'ENC_EXTRA_COMPOSE_FILES' stack.sh || die "this stack.sh does not honor ENC_EXTRA_COMPOSE_FILES (the hook the encryption layer provides for extra compose files); use a newer encryption layer"

loaded_profile=0
cleanup() {
    if [ "$keep" = 0 ]; then
        ./stack.sh destroy distributed > /dev/null 2>&1 || true
        if [ "$loaded_profile" = 1 ]; then "$here/apparmor-profile.sh" unload > /dev/null 2>&1 || true; fi
        cd / && rm -rf "$work"
    fi
}
trap cleanup EXIT

./stack.sh init > /dev/null
sed -i -e "s/^ENC_PROJECT_BASE=.*/ENC_PROJECT_BASE=$prefix-enc/" .env
# stack.sh init looks for a free subnet for the edge network, but its list of used subnets is
# newline separated and it only matches a space, so it can pick one that is taken (seen on a host with
# other stacks). Pick our own here, from the subnets of all existing docker networks.
used=$(docker network ls -q | xargs docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' 2> /dev/null || true)
n=240
while grep -q "^10\.$n\." <<< "$used"; do n=$((n + 1)); done
sed -i -e "s|^ENC_SUBNET_DIST=.*|ENC_SUBNET_DIST=10.$n.0.0/24|" .env
proj="$prefix-enc-dist"
base=$(sed -n 's/^ENC_PORT_BASE=//p' .env)
if "$here/apparmor-profile.sh" needed; then
    if ! grep -q '^rustfs-hardening-default ' /sys/kernel/security/apparmor/profiles 2> /dev/null; then
        "$here/apparmor-profile.sh" load > /dev/null
        loaded_profile=1
    fi
    echo "ENC_APPARMOR_PROFILE=rustfs-hardening-default" >> .env
    echo "note: the stock docker-default profile blocks unix sockets on this host; using rustfs-hardening-default"
fi
if [ -n "$glue" ]; then
    {
        echo "SV_OBSERV=$observ"
        echo "SV_COLLECTOR_PORT=$((base + 16))"
        echo "SV_PROMETHEUS_PORT=$((base + 17))"
        echo "SV_GRAFANA_PORT=$((base + 18))"
    } >> .env
fi
export ENC_EXTRA_COMPOSE_FILES="$extra"
fails=0
./stack.sh up distributed > "$work/up.log" 2>&1 || { echo "FAIL  stack did not come up"; tail -n 12 "$work/up.log"; exit 1; }
echo "PASS  encrypted distributed stack is up (OpenBao initialized, nodes healthy${glue:+, monitoring started})"

echo "== audit"
"$here/audit.sh" -p "$proj" > "$work/audit.log" 2>&1 || fails=$((fails + 1))
grep -v '^PASS' "$work/audit.log" || true
echo "audit: $(grep -c '^PASS' "$work/audit.log") checks passed, $(grep -c '^FAIL' "$work/audit.log") failed, $(grep -c '^WARN' "$work/audit.log") warnings, $(grep -c '^EXEMPT' "$work/audit.log") exempted"

mkdir -p "$work/hard-client"
{
    printf 'S3_ACCESS_KEY=%s\n' "$(cat secrets/root/root-access-key)"
    printf 'S3_SECRET_KEY=%s\n' "$(cat secrets/root/root-secret-key)"
    printf 'STATS_PASSWORD=%s\n' "$(cat secrets/stats-password)"
} > "$work/hard-client/client.env"
chmod 600 "$work/hard-client/client.env"
port=$((base + 12))

echo "== negative tests"
"$here/negative.sh" -p "$proj" -s "$work/hard-client" -P "$port" > "$work/negative.log" 2>&1 || fails=$((fails + 1))
grep -v '^PASS' "$work/negative.log" || true
echo "negative: $(grep -c '^PASS' "$work/negative.log") passed, $(grep -c '^FAIL' "$work/negative.log") failed"

echo "== no credential value in any process environment"
leak=0
checked=0
gpw=""
if [ -n "$observ" ] && [ -r "$observ/compose/secrets/grafana_admin_password" ]; then gpw=$(cat "$observ/compose/secrets/grafana_admin_password"); fi
for c in $(project_containers "$proj"); do
    envs=$(docker exec "$c" sh -c 'cat /proc/[0-9]*/environ 2>/dev/null' 2> /dev/null | tr '\0' '\n') || continue
    [ -n "$envs" ] || continue
    checked=$((checked + 1))
    for kind in stats root-secret grafana; do
        case "$kind" in
            stats) v=$(cat secrets/stats-password) ;;
            root-secret) v=$(cat secrets/root/root-secret-key) ;;
            grafana) v=$gpw ;;
        esac
        [ -n "$v" ] || continue
        n=$(grep -cF -- "$v" <<< "$envs" || true)
        if [ "$n" -gt 0 ]; then echo "  found the $kind value in the environment of $c ($n variable(s): $(grep -F -- "$v" <<< "$envs" | cut -d= -f1 | sort -u | tr '\n' ' '))"; fi
        leak=$((leak + n))
    done
done
if [ "$leak" = 0 ]; then echo "PASS  no stats, root secret or Grafana password in the environment of any process ($checked containers with a shell checked)"; else echo "FAIL  $leak credential values found in process environments"; fails=$((fails + 1)); fi

echo "== network reach (a container reaches only what its role needs)"
# reach <from service> <tool: curl|nc|wget> <host:port> <expect: yes|no>
reach() {
    local c ok=no
    c=$(service_container "$proj" "$1")
    case "$2" in
        curl) docker exec "$c" curl -sk -m 4 -o /dev/null "https://$3/" > /dev/null 2>&1 && ok=yes ;;
        nc) docker exec "$c" nc -z -w 3 "${3%:*}" "${3#*:}" > /dev/null 2>&1 && ok=yes ;;
        wget) docker exec "$c" wget -q -T 4 -O /dev/null --spider "http://$3/" > /dev/null 2>&1 && ok=yes ;;
    esac
    # curl and wget exit non-zero on an HTTP error status, so a refused or timed-out connection is what "no" means here
    if [ "$ok" = "$4" ]; then echo "PASS  $1 -> $3: $4"; else echo "FAIL  $1 -> $3: expected $4, got $ok"; fails=$((fails + 1)); fi
}
reach node0 nc haproxy:8443 yes
reach node0 nc openbao:8200 yes
reach haproxy nc node0:9000 yes
reach haproxy nc openbao:8200 no
if [ -n "$glue" ]; then
    reach node0 nc otel-collector:4318 yes
    reach node0 nc grafana:3000 no
    reach node0 nc prometheus:9090 no
    reach haproxy nc grafana:3000 no
    # HAProxy and Prometheus share the hap network (the exporter scrape), but Prometheus listens on its obs
    # address only, so HAProxy must not reach its API.
    reach haproxy nc prometheus:9090 no
    reach haproxy nc "$MON_PROM_IP:9090" no
    reach haproxy nc otel-collector:4318 no
    reach grafana nc prometheus:9090 yes
    # Prometheus's lifecycle and admin APIs and its write receivers must be off (checked from Grafana, which reaches it).
    gc0=$(service_container "$proj" grafana)
    # shellcheck disable=SC2337  # the result is only tested, a race on the pipe is harmless
    if docker inspect -f '{{join .Config.Cmd " "}}' "$(service_container "$proj" prometheus)" | grep -q -e '--web.enable' ; then
        echo "FAIL  Prometheus is started with a --web.enable-* flag"; fails=$((fails + 1))
    else
        echo "PASS  Prometheus has no --web.enable-* flag (admin API, lifecycle API, remote-write and OTLP receivers off)"
    fi
    for ep in /-/quit /-/reload /api/v1/admin/tsdb/snapshot /api/v1/write /api/v1/otlp/v1/metrics; do
        code=$(docker exec "$gc0" wget -S -q -O /dev/null --post-data= "http://$MON_PROM_IP:9090$ep" 2>&1 | sed -n 's/.*HTTP\/1\.[01] \([0-9]*\).*/\1/p' | head -n 1 || true)
        case "$code" in
            403 | 404 | 405) echo "PASS  Prometheus $ep is disabled (HTTP $code)" ;;
            500) # Prometheus answers its disabled admin API with 500 ("admin APIs disabled"); the flag check below confirms it
                if [ "$ep" = /api/v1/admin/tsdb/snapshot ]; then echo "PASS  Prometheus $ep is refused (HTTP 500, admin API disabled)"; else echo "FAIL  Prometheus $ep answered 500"; fails=$((fails + 1)); fi ;;
            *) echo "FAIL  Prometheus $ep answered '${code:-no status}', expected 403, 404 or 405"; fails=$((fails + 1)) ;;
        esac
    done
    reach grafana nc haproxy:8443 no
    reach grafana nc node0:9000 no
    reach grafana nc openbao:8200 no
    # HAProxy's exporter is scraped over the dedicated hap network, which only HAProxy and Prometheus join.
    # (nc and wget in the Prometheus image cannot resolve names here, so ask Prometheus for its target state.)
    reach grafana nc haproxy:8405 no
    pc=$(service_container "$proj" prometheus)
    hstate=""
    for _ in $(seq 1 12); do
        hstate=$(docker exec "$pc" wget -qO- "http://$MON_PROM_IP:9090/api/v1/targets" 2> /dev/null \
            | python3 -c 'import sys, json; print(" ".join(t["health"] for t in json.load(sys.stdin)["data"]["activeTargets"] if t["labels"]["job"] == "haproxy"))' 2> /dev/null || true)
        [ "$hstate" = up ] && break
        sleep 5
    done
    # Prometheus shares hap with HAProxy: it may reach the exporter (8405) and nothing else of HAProxy.
    # A rejected connection still completes the TCP handshake (nc -z would say "open"), so send a request and
    # count the bytes that come back: a listener that serves the client answers, a rejected one says nothing.
    for hp in 8443 8404 8080; do
        got=$(docker exec "$pc" sh -c "printf 'GET / HTTP/1.0\\r\\n\\r\\n' | nc -w 3 $MON_HAP_IP $hp 2> /dev/null | wc -c" 2> /dev/null || echo err)
        if [ "$got" = 0 ]; then
            echo "PASS  Prometheus gets no answer from HAProxy port $hp over hap"
        else
            echo "FAIL  Prometheus got '$got' bytes from HAProxy $MON_HAP_IP:$hp over hap"; fails=$((fails + 1))
        fi
    done
    if docker exec "$pc" nc -z -w 3 "$MON_HAP_IP" 8405 > /dev/null 2>&1; then echo "PASS  Prometheus reaches the HAProxy exporter on hap (8405)"; else echo "FAIL  Prometheus cannot reach $MON_HAP_IP:8405"; fails=$((fails + 1)); fi
    if [ "$hstate" = up ]; then
        echo "PASS  Prometheus job haproxy is up"
    else
        echo "FAIL  Prometheus job haproxy is '${hstate:-missing}', expected up"; fails=$((fails + 1))
    fi
fi
if [ "$obs" = 1 ]; then
    # HAProxy shares the mon network with the Collector and Prometheus (it serves the exporter), so only the
    # node side is probed here; the Prometheus side is probed by the stack's own scripts/pq/net-check.sh.
    reach node0 nc otel-collector:4318 yes
    reach node0 nc prometheus:9090 no
    for net in otlp mon; do
        if [ "$(docker network inspect -f '{{.Internal}}' "${proj}_$net")" = true ]; then
            echo "PASS  network ${proj}_$net is internal"
        else
            echo "FAIL  network ${proj}_$net is not internal"
            fails=$((fails + 1))
        fi
    done
fi

echo "== smoke"
SMOKE_SCHEME=https SMOKE_CA="$enc/certs/ca/ca.crt" "$here/smoke.sh" -e "127.0.0.1:$port" -s "$work/hard-client" || fails=$((fails + 1))

if [ -n "$glue" ]; then
    echo "== grafana password file inside the container"
    gc=$(service_container "$proj" grafana)
    st=$(docker exec "$gc" stat -c '%a %g' /run/secrets/grafana_admin_password 2> /dev/null || true)
    if [ "${st%% *}" = 640 ] && [ "${st##* }" = "$GRAFANA_SECRET_GID" ]; then
        echo "PASS  /run/secrets/grafana_admin_password is mode 640, group $GRAFANA_SECRET_GID"
    else
        echo "FAIL  grafana password file: mode and group are '$st', expected '640 $GRAFANA_SECRET_GID'"; fails=$((fails + 1))
    fi
    if docker exec "$gc" sh -c 'cat /run/secrets/grafana_admin_password > /dev/null' 2> /dev/null; then
        echo "PASS  the Grafana user ($(docker exec "$gc" id -u)) can read it through group_add"
    else
        echo "FAIL  the Grafana user cannot read its password file"; fails=$((fails + 1))
    fi
    echo "== collector health from outside (port 13133)"
    node=$(service_container "$proj" node0)
    if docker exec "$node" curl -fsS -m 5 -o /dev/null http://otel-collector:13133/ 2> /dev/null; then
        echo "PASS  collector answers on 13133"
    else
        echo "WARN  collector does not answer on 13133 (the health_check extension is not enabled in its configuration, so only the container state is known)"
    fi
fi

if [ "$fails" -gt 0 ]; then echo "ENCRYPTION TEST: FAIL"; exit 1; fi
echo "ENCRYPTION TEST: PASS"
