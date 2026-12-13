#!/usr/bin/env bash
# Static check of the hardening profile against the rendered compose model, without starting
# anything. Trivy config and Checkov do not parse Compose files, so this fills that gap for the
# layer's own override files. It renders `docker compose config --format json` for both layouts
# and applies the same rules that audit.sh applies to running containers.
#
#   config-check.sh
#
# Needs docker compose (v2.24 or later) and jq. No daemon access is needed. Exit status 1 on any FAIL.
#
# This check only works on a merged tree. The override files of this layer are not complete compose
# files: they are applied on top of distributed.yaml and docker-compose-simple.yml,
# which belong to the base layer. When either of those is missing (for example in a checkout that holds
# only the hardening layer) the script prints which files are missing and exits 0 without checking
# anything. Exit status 0 with "SKIPPED" is therefore not a pass.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker jq

base_files=(deploy/compose/distributed.yaml docker-compose-simple.yml)
missing=()
for f in "${base_files[@]}"; do [ -f "$REPO_ROOT/$f" ] || missing+=("$f"); done
if [ "${#missing[@]}" -gt 0 ]; then
    echo "CONFIG CHECK: SKIPPED. This check needs a merged tree: the hardening override files are applied on top"
    echo "of base-layer compose files, and these are missing from $REPO_ROOT:"
    printf '  %s\n' "${missing[@]}"
    echo "Run it from a checkout that has both the base layer and this layer."
    exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for f in rustfs_access_key rustfs_secret_key haproxy_stats_password; do echo placeholder > "$tmp/$f"; done
export RUSTFS_SECRETS_DIR="$tmp"
export RUSTFS_ACCESS_KEY=placeholder RUSTFS_SECRET_KEY=placeholder HAPROXY_STATS_PASSWORD=placeholder

fails=0
layout_fails=0
check_layout() {
    local layout=$1 json svc
    shift
    json=$("$@" config --format json)
    echo "== $layout"
    for svc in $(jq -r '.services | keys[]' <<< "$json"); do
        jq -r --arg s "$svc" '
          .services[$s] as $x
          | ($s | test("^(init-perms|volume-permission-helper)$")) as $oneshot
          | [
              ["user", ($oneshot or (($x.user // "") | test("^[1-9][0-9]*:[0-9]+$")))],
              ["read_only", ($x.read_only == true)],
              ["cap_drop ALL", (($x.cap_drop // []) | index("ALL") != null)],
              ["no added caps", (($x.cap_add // []) | map(select(. != "CHOWN" and . != "DAC_READ_SEARCH")) | length == 0)],
              ["no-new-privileges", (($x.security_opt // []) | any(. == "no-new-privileges:true"))],
              ["no unconfined", (($x.security_opt // []) | any(test("unconfined")) | not)],
              ["not privileged", (($x.privileged // false) | not)],
              ["no host network", (($x.network_mode // "") != "host")],
              ["no docker.sock", (([$x.volumes[]?.source] | any(. != null and test("docker.sock"))) | not)],
              ["ports on loopback", (([$x.ports[]? | .host_ip // ""] | all(. == "127.0.0.1")))],
              ["memory limit", ($x.mem_limit != null or $x.deploy.resources.limits.memory != null)],
              ["cpu limit", ($x.cpus != null or $x.deploy.resources.limits.cpus != null)],
              ["pids limit", ($x.pids_limit != null or $x.deploy.resources.limits.pids != null)],
              ["log rotation", (($x.logging.options["max-size"] // "") != "" and ($x.logging.options["max-file"] // "") != "")],
              ["healthcheck", ($oneshot or ($x.healthcheck.test // [] | length > 0))],
              ["image digest", (($x.image // "") | test("@sha256:[0-9a-f]{64}$"))],
              ["no secret env", (([($x.environment // {}) | to_entries[] | select(.key | test("(KEY|SECRET|PASSWORD|TOKEN)")) | select(.key | test("_FILE$") | not) | select((.value // "") | test("placeholder") | not)] | length) == 0)],
              ["no placeholder env", (([($x.environment // {}) | to_entries[] | select((.value // "") | test("placeholder"))] | length) == 0)]
            ]
          | map("\(if .[1] then "PASS" else "FAIL" end)  \($s)  \(.[0])") | .[]' <<< "$json"
    done > "$tmp/out"
    cat "$tmp/out"
    layout_fails=$(grep -c '^FAIL' "$tmp/out" || true)
}

cd "$REPO_ROOT/deploy/compose"
check_layout distributed docker compose -p cfgcheck \
    -f distributed.yaml -f ../hardening/docker-compose.hardening.distributed.yaml
fails=$((fails + layout_fails))
cd "$REPO_ROOT"
check_layout single docker compose -p cfgcheck \
    -f docker-compose-simple.yml -f deploy/hardening/docker-compose.hardening.single.yaml
fails=$((fails + layout_fails))

# Self-test: the unhardened base file must fail, otherwise the rules above prove nothing.
check_layout "single base file alone (self-test, failures expected)" docker compose -p cfgcheck -f docker-compose-simple.yml > "$tmp/selftest" 2>&1
if [ "$layout_fails" -gt 0 ]; then
    echo "self-test ok: the unhardened base file fails $layout_fails checks"
else
    echo "FAIL  self-test: the unhardened base file passed the check"
    fails=$((fails + 1))
fi

if [ "$fails" -gt 0 ]; then
    echo "CONFIG CHECK: FAIL"
    exit 1
fi
echo "CONFIG CHECK: PASS"
