#!/usr/bin/env bash
# Read-only audit of the running containers of one compose project against the hardening
# profile. It only runs `docker inspect` and `docker network inspect`.
#
#   audit.sh -p <compose project> [--secrets-dir DIR] [--allow-published-any] [--quiet] [--exempt-file FILE]
#
# Prints one PASS, FAIL, WARN or EXEMPT line per check and a PASS/FAIL line per container.
# Exit status is 1 if any check FAILs, 0 otherwise.
#
# Checks per container
#   user          explicit non-root numeric uid[:gid]
#   rootfs        read-only root filesystem
#   caps          cap_drop ALL and no added capabilities
#   privesc       no-new-privileges set
#   seccomp       no seccomp=unconfined (the Docker default profile is in force)
#   apparmor      no apparmor=unconfined, profile not "unconfined" (WARN if the host has none)
#   privileged    not privileged, no devices, no host pid/ipc/uts/network namespace
#   mounts        no docker socket, no sensitive host path (/, /etc, /proc, /sys, /dev, /run,
#                 /var/run, /boot, /root and /home themselves) bind-mounted; WARN for any other writable bind
#   tmpfs         every tmpfs has noexec, nosuid, nodev and a size
#   limits        memory, cpu, pids limit set; memory swap not larger than memory;
#                 nofile ulimit set
#   restart       restart policy set (not required for one-shot init containers)
#   health        a healthcheck exists (not required for one-shot init containers)
#   logging       a rotation size and file count, or the "local" driver
#   ports         published ports bound to 127.0.0.1 unless --allow-published-any
#   network       containers without published ports are only on internal networks
#   env           no environment variable named like a secret that holds a value (a *_FILE variable or a
#                 Grafana $__file{...} reference is not a value)
#   init          init: true for RustFS (HAProxy and one-shot containers exempt)
#   image         image reference pinned by digest
#
# Exemptions. A check that cannot be met (for example "health" on a distroless image with no shell or
# curl) can be exempted, never silently: the line prints EXEMPT and the reason, and the container summary
# counts it. Two ways, both need a non-empty reason:
#   - a container label  hardening.audit.exempt.<check>: "<reason>"   (set it in the compose file)
#   - --exempt-file FILE with tab-separated lines  <service or image prefix> <check> <reason>
# An exemption only applies where the check would otherwise FAIL.
#
# One-shot init containers (compose service label with the oneshot name patterns
# "init-perms" and "volume-permission-helper") may run as root, but only with all
# capabilities dropped except CHOWN and DAC_READ_SEARCH, no network, a read-only root and no restart.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker jq

project=""
secrets_dir=""
any_ip=0
quiet=0
exempt_file=""
while [ $# -gt 0 ]; do
    case "$1" in
        -p | --project) project=$2; shift 2 ;;
        --secrets-dir) secrets_dir=$2; shift 2 ;;
        --allow-published-any) any_ip=1; shift ;;
        --quiet) quiet=1; shift ;;
        --exempt-file) exempt_file=$2; shift 2 ;;
        -h | --help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$project" ] || die "-p <project> is required"

total_fail=0
declare -a summary=()

exempt_reason() {
    # exempt_reason <check>: reason from a label of the container or from the exemption file, or nothing
    local r pat chk reason
    r=$(jq -r --arg k "hardening.audit.exempt.$1" '.Config.Labels[$k] // empty' <<< "$j")
    if [ -z "$r" ] && [ -n "$exempt_file" ]; then
        while IFS=$'\t' read -r pat chk reason; do
            case "$pat" in "" | \#*) continue ;; esac
            [ "$chk" = "$1" ] || continue
            if [ "$pat" = "$svc" ] || [[ "$cur_image" == "$pat"* ]]; then r=$reason; break; fi
        done < "$exempt_file"
    fi
    printf '%s' "$r"
}

emit() {
    # emit <container> <PASS|FAIL|WARN> <check> <detail>
    local status=$2 detail=$4 reason
    if [ "$status" = FAIL ]; then
        reason=$(exempt_reason "$3")
        if [ -n "$reason" ]; then
            c_exempt=$((c_exempt + 1))
            printf '%-5s %-34s %-11s %s (check: %s)\n' EXEMPT "$1" "$3" "$reason" "$detail"
            return 0
        fi
    fi
    set -- "$1" "$status" "$3" "$detail"
    if [ "$2" = FAIL ]; then c_fail=$((c_fail + 1)); fi
    if [ "$2" = WARN ]; then c_warn=$((c_warn + 1)); fi
    if [ "$quiet" = 0 ] || [ "$2" != PASS ]; then
        printf '%-5s %-34s %-11s %s\n' "$2" "$1" "$3" "$4"
    fi
}

mapfile -t containers < <(project_containers "$project")
[ "${#containers[@]}" -gt 0 ] || die "no containers found for project $project"

for c in "${containers[@]}"; do
    c_fail=0
    c_warn=0
    c_exempt=0
    j=$(docker inspect "$c" | jq '.[0]')
    q() { jq -r "$1" <<< "$j"; }

    svc=$(q '.Config.Labels["com.docker.compose.service"] // ""')
    cur_image=$(q '.Config.Image')
    oneshot=0
    case "$svc" in init-perms | volume-permission-helper) oneshot=1 ;; esac

    # user
    user=$(q '.Config.User')
    uid=${user%%:*}
    if [ "$oneshot" = 1 ]; then
        if [ "$user" = "0:0" ] || [ "$user" = "0" ]; then
            emit "$c" PASS user "one-shot init container runs as root by design ($user)"
        else
            emit "$c" WARN user "one-shot init container user is '$user'"
        fi
    elif [[ "$uid" =~ ^[0-9]+$ ]] && [ "$uid" -ne 0 ] && [[ "$user" == *:* ]]; then
        emit "$c" PASS user "explicit uid:gid $user"
    else
        emit "$c" FAIL user "expected explicit non-root uid:gid, got '${user:-<image default>}'"
    fi

    # rootfs
    if [ "$(q '.HostConfig.ReadonlyRootfs')" = true ]; then
        emit "$c" PASS rootfs "read-only root filesystem"
    else
        emit "$c" FAIL rootfs "root filesystem is writable"
    fi

    # caps
    cap_drop=$(q '(.HostConfig.CapDrop // []) | map(ascii_upcase) | join(",")')
    cap_add=$(q '(.HostConfig.CapAdd // []) | map(ascii_upcase) | join(",")')
    if [[ ",$cap_drop," == *,ALL,* ]]; then
        if [ -z "$cap_add" ]; then
            emit "$c" PASS caps "cap_drop ALL, nothing added"
        elif [ "$oneshot" = 1 ] && [ -z "$(sed -e 's/CAP_//g' -e 's/CHOWN//' -e 's/DAC_READ_SEARCH//' -e 's/,//g' <<< "$cap_add")" ]; then
            emit "$c" PASS caps "cap_drop ALL, added only $cap_add (init container)"
        else
            emit "$c" FAIL caps "capabilities added: $cap_add"
        fi
    else
        emit "$c" FAIL caps "cap_drop does not include ALL (drop='$cap_drop')"
    fi

    # privesc
    if jq -e '(.HostConfig.SecurityOpt // []) | any(. == "no-new-privileges:true" or . == "no-new-privileges=true" or . == "no-new-privileges")' <<< "$j" > /dev/null; then
        emit "$c" PASS privesc "no-new-privileges set"
    else
        emit "$c" FAIL privesc "no-new-privileges not set"
    fi

    # seccomp
    if jq -e '(.HostConfig.SecurityOpt // []) | any(test("seccomp[=:]unconfined"))' <<< "$j" > /dev/null; then
        emit "$c" FAIL seccomp "seccomp=unconfined"
    else
        custom=$(q '(.HostConfig.SecurityOpt // []) | map(select(startswith("seccomp"))) | join(",")')
        if [ -n "$custom" ]; then
            emit "$c" WARN seccomp "custom profile in use: $custom"
        else
            emit "$c" PASS seccomp "daemon default profile (no override)"
        fi
    fi

    # apparmor
    aa=$(q '.AppArmorProfile // ""')
    if jq -e '(.HostConfig.SecurityOpt // []) | any(test("apparmor[=:]unconfined"))' <<< "$j" > /dev/null || [ "$aa" = unconfined ]; then
        emit "$c" FAIL apparmor "apparmor unconfined"
    elif [ -z "$aa" ]; then
        emit "$c" WARN apparmor "no AppArmor profile applied (host without AppArmor?)"
    elif [[ "$aa" == "docker-default"* ]]; then
        emit "$c" PASS apparmor "profile $aa"
    elif [[ "$aa" == "rustfs-hardening-default"* ]]; then
        emit "$c" PASS apparmor "profile $aa (stock docker-default rules plus a unix rule)"
    else
        emit "$c" WARN apparmor "custom profile $aa"
    fi

    # privileged and namespaces
    priv=$(q '.HostConfig.Privileged')
    ndev=$(q '(.HostConfig.Devices // []) | length')
    ns=$(q '[.HostConfig.NetworkMode, .HostConfig.PidMode, .HostConfig.IpcMode, .HostConfig.UTSMode, .HostConfig.UsernsMode] | map(select(. == "host")) | length')
    if [ "$priv" = false ] && [ "$ndev" = 0 ] && [ "$ns" = 0 ]; then
        emit "$c" PASS privileged "not privileged, no devices, no host namespaces"
    else
        emit "$c" FAIL privileged "privileged=$priv devices=$ndev host-namespaces=$ns"
    fi

    # mounts
    bad=$(q '[.Mounts[]? | select(.Type == "bind") | select(.Source == "/var/run/docker.sock" or .Source == "/run/docker.sock" or .Source == "/" or (.Source | test("^/(etc|proc|sys|dev|run|var/run|boot|var/lib/docker)(/|$)")) or .Source == "/home" or .Source == "/root")] | map(.Source) | join(",")')
    wbind=$(q '[.Mounts[]? | select(.Type == "bind" and .RW == true)] | map(.Destination) | join(",")')
    if [ -n "$bad" ]; then
        emit "$c" FAIL mounts "sensitive host path mounted: $bad"
    elif [ -n "$wbind" ]; then
        emit "$c" WARN mounts "writable bind mounts: $wbind"
    else
        vols=$(q '[.Mounts[]? | select(.Type == "volume" and .RW == true) | .Destination] | join(",")')
        emit "$c" PASS mounts "no docker socket or sensitive host path; writable volumes: ${vols:-none}"
    fi

    # tmpfs
    tbad=$(q '[(.HostConfig.Tmpfs // {}) | to_entries[] | select((.value | test("noexec") and test("nosuid") and test("nodev") and test("size=")) | not) | .key] | join(",")')
    tcount=$(q '(.HostConfig.Tmpfs // {}) | length')
    if [ -n "$tbad" ]; then
        emit "$c" FAIL tmpfs "tmpfs without noexec,nosuid,nodev,size: $tbad"
    else
        emit "$c" PASS tmpfs "$tcount tmpfs mounts, all noexec,nosuid,nodev with a size"
    fi

    # limits
    mem=$(q '.HostConfig.Memory')
    swap=$(q '.HostConfig.MemorySwap')
    cpu=$(q '.HostConfig.NanoCpus')
    quota=$(q '.HostConfig.CpuQuota')
    pids=$(q '.HostConfig.PidsLimit // 0')
    nofile=$(q '[.HostConfig.Ulimits[]? | select(.Name == "nofile") | .Soft] | first // 0')
    lim_bad=""
    [ "$mem" -gt 0 ] || lim_bad="$lim_bad memory"
    { [ "$cpu" -gt 0 ] || [ "$quota" -gt 0 ]; } || lim_bad="$lim_bad cpu"
    { [ "$pids" -gt 0 ] 2> /dev/null; } || lim_bad="$lim_bad pids"
    if [ "$swap" -gt "$mem" ] 2> /dev/null && [ "$swap" -ne -1 ]; then lim_bad="$lim_bad swap-above-memory"; fi
    if [ "$swap" = -1 ]; then lim_bad="$lim_bad swap-unlimited"; fi
    if [ "$oneshot" = 0 ] && [ "$nofile" -le 0 ]; then lim_bad="$lim_bad nofile"; fi
    if [ -n "$lim_bad" ]; then
        emit "$c" FAIL limits "missing or loose:$lim_bad"
    else
        emit "$c" PASS limits "mem=$((mem / 1048576))MiB cpus=$(awk -v n="$cpu" -v qq="$quota" 'BEGIN{ if (n>0) printf "%.2f", n/1e9; else printf "%.2f", qq/100000 }') pids=$pids nofile=$nofile"
    fi

    # restart
    rp=$(q '.HostConfig.RestartPolicy.Name')
    if [ "$oneshot" = 1 ]; then
        if [ "$rp" = no ] || [ -z "$rp" ]; then emit "$c" PASS restart "one-shot, no restart"; else emit "$c" WARN restart "one-shot with restart policy $rp"; fi
    elif [ -n "$rp" ] && [ "$rp" != no ]; then
        emit "$c" PASS restart "$rp"
    else
        emit "$c" FAIL restart "no restart policy"
    fi

    # health
    if [ "$oneshot" = 1 ]; then
        emit "$c" PASS health "one-shot, healthcheck not applicable"
    elif jq -e '.Config.Healthcheck.Test // [] | length > 0 and .[0] != "NONE"' <<< "$j" > /dev/null; then
        emit "$c" PASS health "healthcheck defined"
    else
        emit "$c" FAIL health "no healthcheck"
    fi

    # logging
    drv=$(q '.HostConfig.LogConfig.Type')
    if [ "$drv" = local ] || jq -e '.HostConfig.LogConfig.Config["max-size"] != null and .HostConfig.LogConfig.Config["max-file"] != null' <<< "$j" > /dev/null; then
        emit "$c" PASS logging "driver $drv with rotation"
    else
        emit "$c" FAIL logging "driver $drv without max-size and max-file"
    fi

    # ports
    pub=$(q '[(.HostConfig.PortBindings // {}) | to_entries[] | .value[]? | .HostIp] | map(if . == "" then "0.0.0.0" else . end) | unique | join(",")')
    npub=$(q '[(.HostConfig.PortBindings // {}) | to_entries[] | .value[]?] | length')
    if [ "$npub" = 0 ]; then
        emit "$c" PASS ports "no published ports"
    elif [ "$any_ip" = 0 ] && [ "$pub" != 127.0.0.1 ]; then
        emit "$c" FAIL ports "published on: $pub"
    else
        emit "$c" PASS ports "$npub published, bound to $pub"
    fi

    # network
    if [ "$npub" = 0 ]; then
        nets=$(q '.NetworkSettings.Networks | keys | join(" ")')
        ext=""
        for n in $nets; do
            [ "$n" = none ] && continue
            if [ "$(docker network inspect -f '{{.Internal}}' "$n" 2> /dev/null || echo true)" != true ]; then ext="$ext $n"; fi
        done
        if [ -n "$ext" ]; then
            emit "$c" FAIL network "no published port but attached to non-internal network:$ext"
        else
            emit "$c" PASS network "only internal networks (${nets:-none})"
        fi
    else
        emit "$c" PASS network "publishes ports, edge network allowed"
    fi

    # env: names that look like secrets must not carry a value unless they end in _FILE
    leaked=$(q '[.Config.Env[]? | select(test("^[A-Za-z0-9_]*(KEY|SECRET|PASSWORD|TOKEN)[A-Za-z0-9_]*=.+")) | select(test("^[A-Za-z0-9_]*_FILE=") | not) | select(test("^[A-Za-z0-9_]*(KEY_ID|ROLE_ID)=") | not) | select(test("=[$]__file[{]") | not) | split("=")[0]] | join(",")')
    if [ -n "$leaked" ]; then
        emit "$c" FAIL env "secret-like variables with values in the environment: $leaked"
    else
        emit "$c" PASS env "no secret values in the environment"
    fi

    # init: RustFS as PID 1 does not reap orphans (zombies keep counting against pids_limit)
    img=$(q '.Config.Image')
    if [ "$(q '.HostConfig.Init // false')" = true ]; then
        emit "$c" PASS init "init process (tini) is PID 1"
    elif [ "$oneshot" = 1 ] || [[ "$img" == haproxy* ]]; then
        emit "$c" PASS init "not needed (one-shot, or HAProxy's master process reaps its children)"
    else
        emit "$c" FAIL init "no init process: orphaned children stay as zombies"
    fi

    # image pin
    img=$(q '.Config.Image')
    if [[ "$img" == *@sha256:* ]]; then
        emit "$c" PASS image "pinned by digest"
    else
        emit "$c" FAIL image "not pinned by digest: $img"
    fi

    if [ "$c_fail" = 0 ]; then
        summary+=("PASS  $c  (warnings: $c_warn, exemptions: $c_exempt)")
    else
        summary+=("FAIL  $c  (failed checks: $c_fail, warnings: $c_warn, exemptions: $c_exempt)")
        total_fail=$((total_fail + 1))
    fi
done

# secret files on the host
if [ -n "$secrets_dir" ]; then
    mode=$(stat -c '%a' "$secrets_dir" 2> /dev/null || stat -f '%Lp' "$secrets_dir")
    if [ "$mode" = 700 ]; then
        echo "PASS  secrets-dir                       $secrets_dir mode 700"
    else
        echo "FAIL  secrets-dir                       $secrets_dir mode $mode, expected 700"
        total_fail=$((total_fail + 1))
    fi
fi

echo
echo "Per container:"
printf '  %s\n' "${summary[@]}"
if [ "$total_fail" -gt 0 ]; then
    echo "RESULT: FAIL ($total_fail failing)"
    exit 1
fi
echo "RESULT: PASS (${#containers[@]} containers)"
