#!/usr/bin/env bash
# shellcheck disable=SC2329  # the predicates below are called through "$@"
# shellcheck disable=SC2317  # the predicate functions are called through t()
# Inspect the running containers of a stack against the profile: non-root, read-only root, no capabilities,
# no-new-privileges, limits, no published ports, internal network, no secret values in the container configuration.
#
#   audit.sh <secrets dir> <container>...
# Prints one PASS or FAIL line per property and container; exit status 1 if any failed.
set -uo pipefail
sdir=${1:?secrets dir}
shift
fail=0
t() { # t <container> <property> <detail> <command...>: PASS when the command succeeds
    local c=$1 prop=$2 detail=$3
    shift 3
    if "$@"; then echo "PASS $c $prop :: $detail"; else echo "FAIL $c $prop :: $detail"; fail=1; fi
}
is_true() { [ "$1" = true ]; }
is_pos() { [ "$1" != "<nil>" ] && [ "$1" -gt 0 ]; }
is_empty() { [ -z "$1" ]; }
has() { case $1 in *"$2"*) return 0 ;; *) return 1 ;; esac; }
lacks() { ! has "$1" "$2"; }
nonroot() { [ -n "$1" ] && [ "${1%%:*}" != 0 ] && [ "${1%%:*}" != root ]; }
for c in "$@"; do
    f='{{.Config.User}}|{{.HostConfig.ReadonlyRootfs}}|{{.HostConfig.CapDrop}}|{{.HostConfig.CapAdd}}|{{.HostConfig.SecurityOpt}}|{{.HostConfig.Memory}}|{{.HostConfig.NanoCpus}}|{{.HostConfig.PidsLimit}}|{{.HostConfig.Privileged}}'
    IFS='|' read -r user ro capdrop capadd secopt mem cpus pids priv <<< "$(docker inspect -f "$f" "$c")"
    t "$c" non-root "user=$user" nonroot "$user"
    t "$c" read-only-root "ReadonlyRootfs=$ro" is_true "$ro"
    t "$c" cap-drop-all "CapDrop=$capdrop CapAdd=$capadd" has "$capdrop" ALL
    t "$c" no-new-privileges "SecurityOpt=$secopt" has "$secopt" no-new-privileges
    t "$c" not-unconfined "SecurityOpt=$secopt" lacks "$secopt" unconfined
    t "$c" memory-limit "$((mem / 1048576)) MiB" is_pos "$mem"
    t "$c" cpu-limit "$((cpus / 1000000)) milli-CPUs" is_pos "$cpus"
    t "$c" pids-limit "pids=$pids" is_pos "$pids"
    pub=$(docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{if $b}}{{$p}} {{end}}{{end}}' "$c")
    t "$c" no-published-port "published=[${pub}]" is_empty "$pub"
    t "$c" not-privileged "Privileged=$priv" is_empty "${priv#false}"
    for n in $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$c"); do
        internal=$(docker network inspect -f '{{.Internal}}' "$n")
        t "$c" "network-internal($n)" "internal=$internal" is_true "$internal"
    done
    leak=no
    # captured first: "grep -q" ends the pipe at the first match, and under pipefail the writer's SIGPIPE would hide a match
    inspect_out=$(docker inspect "$c")
    for s in "$sdir"/root_access_key "$sdir"/root_secret_key "$sdir"/app_access_key "$sdir"/app_secret_key "$sdir"/iam_master_key; do
        [ -r "$s" ] || continue
        if grep -q -F -- "$(cat "$s")" <<< "$inspect_out"; then leak=yes; fi
    done
    t "$c" no-secret-value-in-inspect "searched the container configuration for the credential and IAM master key values" is_empty "${leak#no}"
    env_hits=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" | grep -i -E '^RUSTFS_(ACCESS|SECRET)_KEY=|^RUSTFS_IAM_MASTER_KEY|rustfsadmin' || true)
    t "$c" no-credential-variable "no RUSTFS_ACCESS_KEY, RUSTFS_SECRET_KEY, RUSTFS_IAM_MASTER_KEY or rustfsadmin in the environment" is_empty "$env_hits"
done
echo "AUDIT $([ $fail -eq 0 ] && echo PASS || echo FAIL)"
exit $fail
