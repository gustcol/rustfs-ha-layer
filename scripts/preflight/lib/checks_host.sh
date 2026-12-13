#!/usr/bin/env bash
# Host, secrets, same-device and backup checks. Sourced by preflight.sh.

# ---------------------------------------------------------------- same-device detection

# DEV_PATHS / DEV_IDS / DEV_POOL / DEV_REAL / DEV_INO: one entry per drive path, filled by add_drive
DEV_PATHS=(); DEV_IDS=(); DEV_POOL=(); DEV_REAL=(); DEV_INO=()

# add_drive PATH: needs FK loaded for PATH
add_drive() {
    local path=$1 ids pool=""
    ids=${FK[block.devices]:-}
    [[ -n $ids ]] || ids=${FK[dev.majmin]:-unknown-$path}
    if [[ ${FK[fs.type]:-} == zfs ]]; then pool=${FK[fs.source]%%/*}; fi
    DEV_PATHS+=("$path"); DEV_IDS+=("$ids"); DEV_POOL+=("$pool")
    DEV_REAL+=("${FK[path.real]:-$path}")
    DEV_INO+=("$(stat -c '%d:%i' -- "$path" 2> /dev/null || echo none)")
}

check_same_device() {
    local n=${#DEV_PATHS[@]} i j shared=() same_pool=() dup=()
    if ((n < 2)); then
        emit SKIP DEV-SHARED data "${DEV_PATHS[0]:-}" "$n drive path given" "drive paths on distinct devices" "" ""
        return 0
    fi
    local a b id
    for ((i = 0; i < n; i++)); do
        for ((j = i + 1; j < n; j++)); do
            if [[ ${DEV_INO[i]} == "${DEV_INO[j]}" && ${DEV_INO[i]} != none ]] || [[ ${DEV_REAL[i]} == "${DEV_REAL[j]}" ]]; then
                dup+=("${DEV_PATHS[i]} and ${DEV_PATHS[j]} are the same directory")
                continue
            fi
            case ${DEV_REAL[j]}/ in "${DEV_REAL[i]}"/*) dup+=("${DEV_PATHS[j]} is inside ${DEV_PATHS[i]}") ;; esac
            case ${DEV_REAL[i]}/ in "${DEV_REAL[j]}"/*) dup+=("${DEV_PATHS[i]} is inside ${DEV_PATHS[j]}") ;; esac
            for a in ${DEV_IDS[i]}; do
                for b in ${DEV_IDS[j]}; do
                    [[ $a == "$b" ]] && shared+=("${DEV_PATHS[i]} and ${DEV_PATHS[j]} share device $a")
                done
            done
            if [[ -n ${DEV_POOL[i]} && ${DEV_POOL[i]} == "${DEV_POOL[j]}" ]]; then
                same_pool+=("${DEV_PATHS[i]} and ${DEV_PATHS[j]} are in ZFS pool ${DEV_POOL[i]}")
            fi
        done
    done
    local th="every drive path on its own physical device"
    if ((${#dup[@]})); then
        emit FAIL DEV-SHARED data "${DEV_PATHS[*]}" "${dup[*]}" "$th" \
            "Two drive paths that are the same directory, or nested, make erasure coding store shards of one object in one place." "Give each drive its own directory on its own device."
        return 0
    fi
    id=${#shared[@]}
    if ((id > 0)); then
        if [[ $PF_BYPASS_DISK_CHECK == true ]]; then
            emit WARN DEV-SHARED data "${DEV_PATHS[*]}" "${shared[0]}${shared[1]:+; ...} (${id} shared pair(s)); the deployment sets RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true" "$th" \
                "Safe for a single-host demo only: one device failure takes out several shards at once, so erasure coding does not protect against it." \
                "For production give every drive its own device and remove RUSTFS_UNSAFE_BYPASS_DISK_CHECK."
        else
            emit FAIL DEV-SHARED data "${DEV_PATHS[*]}" "${shared[0]}${shared[1]:+; ...} (${id} shared pair(s))" "$th" \
                "The server refuses to start with several drive directories on one physical device unless RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true (crates/ecstore/src/layout/endpoints.rs)." \
                "Use separate devices per drive path. Only for a single-host demo set RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true and pass --bypass-disk-check."
        fi
    elif ((${#same_pool[@]})); then
        emit WARN DEV-SHARED data "${DEV_PATHS[*]}" "${same_pool[0]}${same_pool[1]:+; ...}; the server sees different anonymous device numbers and would not refuse" "$th" \
            "Datasets of one ZFS pool give each path its own device number, so the server's check passes, but they share the pool's disks and its failure domain." \
            "Use one pool (or one disk) per drive path for production."
    else
        emit PASS DEV-SHARED data "${DEV_PATHS[*]}" "no two paths share a device (${DEV_IDS[*]})" "$th" "" ""
    fi
}

# ---------------------------------------------------------------- secrets

group_has_others() { # group_has_others GID OWNER_UID -> number of other users in the group
    local gid=$1 owner=$2 n=0 line u
    if command -v getent > /dev/null 2>&1; then
        local members
        members=$(getent group "$gid" | awk -F: '{ print $4 }')
        for u in ${members//,/ }; do
            [[ $(id -u "$u" 2> /dev/null) == "$owner" ]] || n=$((n + 1))
        done
        while IFS=: read -r line _ uid _; do
            [[ -n $line && $uid != "$owner" ]] && n=$((n + 1))
        done < <(getent passwd | awk -F: -v g="$gid" '$4 == g { print $1 ":x:" $3 }')
    fi
    echo "$n"
}

dir_blocks_others() { # an ancestor directory without search permission for others
    local d
    d=$(dirname -- "$1")
    while [[ $d != / && $d != . ]]; do
        local m
        m=$(stat -c %a -- "$d" 2> /dev/null) || break
        if (((8#$m & 1) == 0)); then echo "$d ($m)"; return 0; fi
        d=$(dirname -- "$d")
    done
    return 1
}

# check_secret FILE CONTAINER [GIDS]: CONTAINER=1 also requires the file to be readable by the image user.
# GIDS is a comma separated list of numeric supplementary groups the container gets (compose group_add).
secret_group_granted() { # secret_group_granted GID GIDS: GID is one of the numeric ids in the comma list
    local want=$1 g
    for g in ${2//,/ }; do
        [[ $g =~ ^[0-9]+$ && $g == "$want" ]] && return 0
    done
    return 1
}

check_secret() {
    local file=$1 container=$2 extra=${3:-}
    if [[ ! -e $file ]]; then
        emit WARN SEC-FILE secrets "$file" "file not found" "present" "A configured credential or key file does not exist." "Create it or fix the path."
        return 0
    fi
    local mode uid gid
    read -r mode uid gid < <(stat -c '%a %u %g' -- "$file")
    local w=$((8#$mode & 2)) r=$((8#$mode & 4)) gr=$(((8#$mode & 040) >> 3)) gw=$(((8#$mode & 020) >> 3))
    local issues=() st=PASS shared why="" blocker
    if ((w)); then issues+=("world-writable"); st=FAIL; fi
    if ((r)); then
        if blocker=$(dir_blocks_others "$file"); then
            issues+=("world-readable, contained only by directory $blocker"); [[ $st == PASS ]] && st=WARN
        else
            issues+=("world-readable"); st=FAIL
        fi
    fi
    if ((gr || gw)); then
        issues+=("group-accessible (gid $gid)"); [[ $st == PASS ]] && st=WARN
    fi
    shared=$(group_has_others "$gid" "$uid")
    if ((shared > 0)); then
        issues+=("group $gid has $shared other member(s)"); [[ $st == PASS ]] && st=WARN
        if ((gr)) && ! blocker=$(dir_blocks_others "$file") && [[ $st != FAIL ]]; then st=FAIL; fi
    fi
    if [[ $container == 1 ]]; then
        local can=0
        if [[ $uid == "$PF_UID" ]]; then ((8#$mode & 0400)) && can=1
        elif [[ $gid == "$PF_GID" ]] || secret_group_granted "$gid" "$extra"; then ((8#$mode & 040)) && can=1
        else ((8#$mode & 04)) && can=1; fi
        if ((!can)); then
            issues+=("not readable by uid $PF_UID (owner $uid:$gid)"); st=FAIL
            why="The server runs as uid $PF_UID and cannot read the mounted secret (Compose bind-mounts file secrets with the host file's owner and mode and ignores uid, gid and mode). Add the file's group to the service's group_add or change the owner or mode."
        fi
    fi
    if [[ $st == PASS ]]; then
        emit PASS SEC-FILE secrets "$file" "mode $mode owner $uid:$gid, private group" "no group or world access, no shared group" "" ""
    else
        emit "$st" SEC-FILE secrets "$file" "mode $mode owner $uid:$gid; ${issues[*]}" "mode 0600 or 0640 for a private group, no shared group" \
            "${why:-Other local users can read the credentials or private key.}" \
            "chmod 0600 FILE (or 0640 with a group only the service uses); keep secrets in a 0700 directory."
    fi
}

# ---------------------------------------------------------------- backup verification mode

check_backup_verify() {
    local envfile=$1 verify=""
    local VERIFY="" DST_TYPE="" DST_LOCAL_DIR=""
    parse_env_file "$envfile" VERIFY DST_TYPE DST_LOCAL_DIR || return 0
    verify=${VERIFY:-hash}
    local shown=$verify
    [[ -z $VERIFY ]] && shown="hash (not set, backup.sh default)"
    case $verify in
        download)
            emit PASS BKP-VERIFY backup-target "$envfile" "VERIFY=$shown" "VERIFY=download" "" "" ;;
        hash)
            emit WARN BKP-VERIFY backup-target "$envfile" "VERIFY=$shown" "VERIFY=download" \
                "rclone cannot compute a hash for objects uploaded as multipart, so a hash check falls back to size, and a same-size corruption went undetected until a full download check." \
                "Set VERIFY=download in the backup environment file (reads every object back; slower), or run backup.sh --verify download for the periodic full check." ;;
        none)
            emit WARN BKP-VERIFY backup-target "$envfile" "VERIFY=$shown" "VERIFY=download" \
                "No verification at all: a failed or truncated copy is not noticed." "Set VERIFY=download." ;;
        *)
            emit WARN BKP-VERIFY backup-target "$envfile" "VERIFY=$verify (unknown value)" "VERIFY=download" "backup.sh accepts hash, download or none only." "Set VERIFY=download." ;;
    esac
    # shellcheck disable=SC2034  # read by preflight.sh
    BACKUP_ENV_DST_TYPE=${DST_TYPE:-}
    # shellcheck disable=SC2034
    BACKUP_ENV_LOCAL_DIR=${DST_LOCAL_DIR:-}
}

# ---------------------------------------------------------------- host role

docker_default_probe() { # prints soft hard pids mtu from a throwaway container under the deployment's flags
    local args=() name out
    [[ -n ${PF_NOFILE_SPEC:-} ]] && args+=(--ulimit "nofile=$PF_NOFILE_SPEC")
    [[ -n ${PF_PIDS_LIMIT:-} ]] && args+=(--pids-limit "$PF_PIDS_LIMIT")
    PF_SEQ=$((${PF_SEQ:-0} + 1))
    name="$PF_CONTAINER_PREFIX-$$-$PF_SEQ"
    # shellcheck disable=SC2016  # the script runs inside the container
    out=$(probe_limit 60 docker run --rm --name "$name" --pull never --cpus 0.5 --memory 64m "${args[@]}" \
        --entrypoint /bin/sh "$PF_IMAGE" -c \
        'echo soft=$(ulimit -Sn); echo hard=$(ulimit -Hn); echo pids=$(cat /sys/fs/cgroup/pids.max 2>/dev/null || echo none); echo mtu=$(cat /sys/class/net/eth0/mtu 2>/dev/null || echo none)' 2> /dev/null) || {
        docker rm -f "$name" > /dev/null 2>&1
        return 1
    }
    parse_kv <<< "$out"
}

host_listening_ports() { # decimal ports in LISTEN state, from /proc (state 0A)
    local h
    cat /proc/net/tcp /proc/net/tcp6 2> /dev/null | awk '$4 == "0A" { n = split($2, a, ":"); print a[n] }' |
        while read -r h; do printf '%d\n' "0x$h"; done
}

check_host() {
    local role=host path=""
    # cgroup version
    local fst
    fst=$(stat -fc %T /sys/fs/cgroup 2> /dev/null || echo unknown)
    case $fst in
        cgroup2fs) emit PASS HOST-CGROUP $role "$path" "cgroup v2" "v2" "" "" ;;
        tmpfs) emit WARN HOST-CGROUP $role "$path" "cgroup v1" "v2" "The pids, memory and ulimit behavior described in the hardening notes was measured on cgroup v2 hosts only." "Boot with systemd.unified_cgroup_hierarchy=1 or test limits on this host." ;;
        *) emit SKIP HOST-CGROUP $role "$path" "cannot read /sys/fs/cgroup ($fst)" "" "" "stat -fc %T /sys/fs/cgroup" ;;
    esac

    # docker and compose
    if command -v docker > /dev/null 2>&1 && docker info > /dev/null 2>&1; then
        local dv cv
        dv=$(docker version --format '{{.Server.Version}}' 2> /dev/null || echo unknown)
        cv=$(docker compose version --short 2> /dev/null || echo none)
        cv=${cv#v}
        if [[ $cv == none ]]; then
            emit WARN HOST-COMPOSE $role "$path" "docker $dv, no compose plugin" "compose >= 2.27" "The deployment files are compose files." "Install the Docker Compose plugin."
        elif version_lt "$cv" 2.27.0; then
            emit WARN HOST-COMPOSE $role "$path" "docker $dv, compose $cv" "compose >= 2.27" \
                "Compose 2.26.1 rejects a service whose merged security_opt list has a duplicate entry and ignores the uid, gid and mode of file secrets (docs/CONTAINER-HARDENING.md). Compose 5.8.0 also ignores secret uid, gid and mode, silently." \
                "Upgrade compose, and make secret files readable by uid $PF_UID on the host instead of relying on the secrets mode setting."
        else
            emit PASS HOST-COMPOSE $role "$path" "docker $dv, compose $cv (secret uid/gid/mode are ignored by compose; set host file permissions)" "compose >= 2.27" "" ""
        fi
    else
        emit SKIP HOST-COMPOSE $role "$path" "docker is not available to this user" "" "" "docker version; docker compose version"
    fi

    # limits as the deployment will apply them, measured in a container from the pinned image
    if [[ -n $PF_IMAGE ]] && have_docker; then
        if docker_default_probe; then
            local soft=${K[soft]:-?} hard=${K[hard]:-?} pids=${K[pids]:-?} mtu=${K[mtu]:-none}
            if [[ $soft == unlimited ]] || { [[ $soft =~ ^[0-9]+$ ]] && ((soft >= PF_MIN_NOFILE)); }; then
                emit PASS HOST-NOFILE $role "$path" "soft $soft hard $hard" ">= $PF_MIN_NOFILE soft" "" ""
            else
                emit WARN HOST-NOFILE $role "$path" "soft $soft hard $hard" ">= $PF_MIN_NOFILE soft" \
                    "Below 16384 the server silently disables its file descriptor cache and opens a file for every read (MIN_SOFT_NOFILE in crates/ecstore/src/disk/local.rs)." \
                    "Set ulimits nofile soft and hard to 65536 in the compose file or in daemon.json default-ulimits."
            fi
            if [[ $pids == max || $pids == none ]]; then
                emit PASS HOST-PIDS $role "$path" "no pids limit ($pids)" ">= $PF_PIDS_WARN" "" ""
            elif ((pids < PF_PIDS_FAIL)); then
                emit FAIL HOST-PIDS $role "$path" "pids.max $pids" ">= $PF_PIDS_WARN (fail below $PF_PIDS_FAIL)" \
                    "The server can run 1024 blocking threads plus workers; at the limit new threads and docker exec fail." "Set pids_limit: 2048 or higher."
            elif ((pids < PF_PIDS_WARN)); then
                emit WARN HOST-PIDS $role "$path" "pids.max $pids" ">= $PF_PIDS_WARN" "Close to what 1024 blocking threads, workers and helper processes need; a burst can hit the limit." "Set pids_limit: 2048 or higher."
            else
                emit PASS HOST-PIDS $role "$path" "pids.max $pids" ">= $PF_PIDS_WARN" "" ""
            fi
            if [[ $mtu =~ ^[0-9]+$ ]]; then
                local hmtu iface
                iface=$(awk '$2 == "00000000" { print $1; exit }' /proc/net/route 2> /dev/null)
                hmtu=$(cat "/sys/class/net/$iface/mtu" 2> /dev/null || echo "")
                if [[ -n $hmtu ]] && ((mtu > hmtu)); then
                    emit WARN HOST-MTU $role "$path" "container eth0 MTU $mtu, host $iface MTU $hmtu" "container MTU <= host MTU" \
                        "Packets larger than the host path allows are dropped, which shows up as TLS handshakes and large transfers that hang." "Set the Docker network MTU (com.docker.network.driver.mtu) to $hmtu or lower."
                else
                    emit PASS HOST-MTU $role "$path" "container eth0 MTU $mtu, host ${iface:-?} MTU ${hmtu:-?}" "container MTU <= host MTU" "" ""
                fi
            fi
        else
            emit SKIP HOST-NOFILE $role "$path" "probe container did not run (image missing locally?)" "" "" "docker run --rm --entrypoint sh $PF_IMAGE -c 'ulimit -Sn; cat /sys/fs/cgroup/pids.max'"
        fi
        check_apparmor
    else
        emit SKIP HOST-NOFILE $role "$path" "needs --image and a working docker" "" "" "docker run --rm --entrypoint sh IMAGE -c 'ulimit -Sn; ulimit -Hn'"
        emit SKIP HOST-PIDS $role "$path" "needs --image and a working docker" "" "" "docker run --rm --entrypoint sh IMAGE -c 'cat /sys/fs/cgroup/pids.max'"
        emit SKIP HOST-APPARMOR $role "$path" "needs --image and a working docker" "" "" "docker run --rm --security-opt apparmor=PROFILE IMAGE ... and look for 'failed to create UnixStream'"
    fi

    check_clock

    # ports
    if [[ -n ${PF_PORTS:-} ]]; then
        local busy=() p listening
        listening=" $(host_listening_ports | tr '\n' ' ') "
        for p in ${PF_PORTS//,/ }; do
            [[ $listening == *" $p "* ]] && busy+=("$p")
        done
        if ((${#busy[@]})); then
            emit FAIL HOST-PORTS $role "$path" "in use: ${busy[*]}" "all of ${PF_PORTS} free" "The stack cannot bind these ports and compose up fails (or, with a userland proxy, fails intermittently)." "Stop what listens there (ss -ltnp) or change the published ports."
        else
            emit PASS HOST-PORTS $role "$path" "free: ${PF_PORTS}" "all of ${PF_PORTS} free" "" ""
        fi
    fi

    # peers: DNS and path MTU for multi-host layouts
    if [[ -n ${PF_PEERS:-} ]]; then
        local peer bad=() ok=()
        for peer in ${PF_PEERS//,/ }; do
            if getent ahosts "${peer%%:*}" > /dev/null 2>&1; then ok+=("$peer"); else bad+=("$peer"); fi
        done
        if ((${#bad[@]})); then
            emit FAIL HOST-DNS $role "$path" "unresolved: ${bad[*]}" "all peers resolve" "Nodes address each other by name in RUSTFS_VOLUMES; an unresolvable name stops the cluster from forming." "Fix DNS or /etc/hosts on every node."
        else
            emit PASS HOST-DNS $role "$path" "resolved: ${ok[*]}" "all peers resolve" "" ""
        fi
        check_peer_mtu
    fi
}

check_apparmor() {
    local role=host prof=${PF_APPARMOR_PROFILE:-docker-default}
    if [[ ! -d /sys/kernel/security/apparmor && ! -d /sys/module/apparmor ]]; then
        emit SKIP HOST-APPARMOR $role "" "AppArmor is not enabled on this kernel" "" "" ""
        return 0
    fi
    local args=() name out
    [[ -n ${PF_APPARMOR_PROFILE:-} ]] && args+=(--security-opt "apparmor=$PF_APPARMOR_PROFILE")
    PF_SEQ=$((${PF_SEQ:-0} + 1))
    name="$PF_CONTAINER_PREFIX-$$-$PF_SEQ"
    # the server creates a unix socket pair at start-up: if the profile denies it, it dies within a second
    out=$(probe_limit 40 docker run --rm --name "$name" --pull never --cpus 1 --memory 512m --pids-limit 256 --network none \
        --user "$PF_UID:$PF_GID" "${args[@]}" --entrypoint /bin/sh "$PF_IMAGE" -c \
        'mkdir -p /tmp/preflight-x; timeout 8 /usr/bin/rustfs --address 127.0.0.1:19999 --access-key preflightaccess --secret-key preflightsecretkey1234 /tmp/preflight-x 2>&1 | head -n 40' 2>&1) || true
    docker rm -f "$name" > /dev/null 2>&1 || true
    if grep -q "failed to create UnixStream" <<< "$out"; then
        emit FAIL HOST-APPARMOR $role "" "profile $prof: server exited with 'failed to create UnixStream: Permission denied'" "server starts under the profile" \
            "The profile denies creating unix sockets, so the server exits at start-up." \
            "Load a profile that allows 'unix,' (deploy/hardening/apparmor/rustfs-hardening-default) and pass it with --apparmor, or run unconfined where policy allows."
    elif grep -q -i "profile.*not found\|apparmor.*not\|invalid.*profile" <<< "$out" && ! grep -q "Starting" <<< "$out"; then
        emit FAIL HOST-APPARMOR $role "" "profile $prof: ${out:0:160}" "profile loaded and server starts" "docker could not start a container under this profile." "Load the profile (apparmor_parser -r) before docker compose up."
    else
        emit PASS HOST-APPARMOR $role "" "profile $prof: server passed the unix socket step (${out//$'\n'/ | })" "server starts under the profile" "" ""
    fi
}

check_clock() {
    local role=host sync="" off="" src=""
    if command -v timedatectl > /dev/null 2>&1; then
        sync=$(timedatectl show -p NTPSynchronized --value 2> /dev/null || true)
    fi
    if command -v chronyc > /dev/null 2>&1; then
        local line
        line=$(chronyc tracking 2> /dev/null | awk -F': ' '/^System time/ { print $2 }')
        if [[ -n $line ]]; then
            off=$(awk '{ print $1 }' <<< "$line"); src="chrony"
        fi
    fi
    if [[ -z $off ]] && command -v timedatectl > /dev/null 2>&1; then
        local t
        t=$(timedatectl timesync-status 2> /dev/null | awk '/Offset:/ { print $2 }')
        if [[ -n $t ]]; then
            off=$(awk -v t="$t" 'BEGIN { s = 1; if (t ~ /^-/) { s = -1; sub(/^-/, "", t) } else sub(/^\+/, "", t)
                if (t ~ /us$/) { sub(/us$/, "", t); v = t / 1e6 } else if (t ~ /ms$/) { sub(/ms$/, "", t); v = t / 1e3 } else { sub(/s$/, "", t); v = t }
                printf "%.6f", s * v }'); src="timesyncd"
        fi
    fi
    if [[ -z $off && -n ${PF_CLOCK_REF:-} ]] && command -v curl > /dev/null 2>&1; then
        local d t1 t2
        t1=$(date +%s)
        d=$(curl -sI --max-time 5 "$PF_CLOCK_REF" 2> /dev/null | awk 'tolower($1) == "date:" { sub(/^[^:]*: /, ""); print }' | tr -d '\r')
        t2=$(date -d "$d" +%s 2> /dev/null || echo "")
        if [[ -n $t2 ]]; then off=$((t1 - t2)); src="Date header of $PF_CLOCK_REF (1 s resolution)"; fi
    fi
    gauge rustfs_preflight_clock_offset_seconds "" "${off:-0}"
    local val="NTP synchronized: ${sync:-unknown}; offset: ${off:-unknown}s${src:+ (via $src)}"
    if [[ $sync == no ]]; then
        emit WARN HOST-CLOCK $role "" "$val" "synchronized, |offset| < ${PF_CLOCK_WARN_S}s" \
            "SigV4 rejects requests when client and server clocks differ too much, and the server's timestamp based checks assume wall time does not jump." "Enable chrony or systemd-timesyncd."
    elif [[ -n $off ]] && num_gt "${off#-}" "$PF_CLOCK_FAIL_S"; then
        emit FAIL HOST-CLOCK $role "" "$val" "synchronized, |offset| < ${PF_CLOCK_WARN_S}s" "Requests signed by clients are rejected with RequestTimeTooSkewed." "Fix time synchronization."
    elif [[ -n $off ]] && num_gt "${off#-}" "$PF_CLOCK_WARN_S"; then
        emit WARN HOST-CLOCK $role "" "$val" "synchronized, |offset| < ${PF_CLOCK_WARN_S}s" "The clock is off by more than ${PF_CLOCK_WARN_S}s and a step correction can move wall time backwards." "Check the time source."
    elif [[ -z $off && -z $sync ]]; then
        emit SKIP HOST-CLOCK $role "" "no timedatectl or chronyc" "" "" "timedatectl show -p NTPSynchronized; chronyc tracking"
    elif [[ -z $off ]]; then
        emit PASS HOST-CLOCK $role "" "$val (offset not measurable without chronyc or timesyncd status; pass --clock-ref URL for a coarse check)" "synchronized" "" ""
    else
        emit PASS HOST-CLOCK $role "" "$val" "synchronized, |offset| < ${PF_CLOCK_WARN_S}s" "" ""
    fi
}

check_peer_mtu() {
    local role=host iface hmtu peer payload
    iface=$(awk '$2 == "00000000" { print $1; exit }' /proc/net/route 2> /dev/null)
    hmtu=$(cat "/sys/class/net/$iface/mtu" 2> /dev/null || echo 1500)
    if ! command -v ping > /dev/null 2>&1; then
        emit SKIP HOST-PEER-MTU $role "" "ping not installed" "" "" "ping -c1 -M do -s $((hmtu - 28)) PEER"
        return 0
    fi
    local fails=() oks=()
    payload=$((hmtu - 28))
    for peer in ${PF_PEERS//,/ }; do
        getent ahosts "${peer%%:*}" > /dev/null 2>&1 || continue
        if ping -c1 -W2 -M "do" -s "$payload" "${peer%%:*}" > /dev/null 2>&1; then oks+=("$peer"); else fails+=("$peer"); fi
    done
    if ((${#fails[@]})); then
        emit WARN HOST-PEER-MTU $role "" "no reply to a $hmtu-byte packet with DF set from: ${fails[*]} (ICMP may also be filtered)" "full-size packets pass" \
            "If the path MTU is smaller than the interface MTU, large transfers and TLS handshakes between nodes stall." "Lower the interface or tunnel MTU (for example WireGuard 1380) on both ends."
    else
        emit PASS HOST-PEER-MTU $role "" "$hmtu-byte packets with DF set reach: ${oks[*]}" "full-size packets pass" "" ""
    fi
}
