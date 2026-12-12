#!/usr/bin/env bash
# Filesystem checks for the data, backup-target and shared-read roles. Sourced by preflight.sh.
# shellcheck disable=SC2034  # PROBE_SECS and friends are read by the probe runners in common.sh
# Each check calls emit STATUS ID ROLE PATH VALUE THRESHOLD CONSEQUENCE FIX.

declare -A FK=()   # facts of the path being checked

# fs_class FSTYPE: coarse class used for the decision table
fs_class() {
    case $1 in
        tmpfs | ramfs | devtmpfs) echo volatile ;;
        overlay | overlayfs | aufs) echo overlay ;;
        nfs | nfs4 | cifs | smb3 | smbfs | 9p | ceph | glusterfs | lustre | afs | ncpfs | davfs | fuse.sshfs | fuse.glusterfs | fuse.cephfs | fuse.rclone | virtiofs) echo network ;;
        vfat | msdos | exfat | ntfs | ntfs3 | fuseblk | hfs | hfsplus | iso9660) echo nonposix ;;
        ext2) echo nojournal ;;
        ext3 | ext4 | xfs | btrfs | zfs | f2fs | jfs | bcachefs) echo local ;;
        ecryptfs) echo stacked ;;
        fuse | fuse.*) echo fuse ;;
        *) echo unknown ;;
    esac
}

has_opt() { [[ ",${FK[mount.opts]:-},${FK[fs.superopts]:-}," == *",$1,"* ]]; }
opt_val() { # opt_val NAME: value of NAME=value in mount or super options
    local o
    for o in $(tr ',' ' ' <<< "${FK[mount.opts]:-},${FK[fs.superopts]:-}"); do
        [[ $o == "$1="* ]] && { echo "${o#*=}"; return 0; }
    done
    return 1
}

# load_facts PATH TARGET: fills FK
load_facts() {
    local path=$1 target=$2 k
    FK=()
    if [[ $target == bind:* ]]; then
        probe_host facts "$path" || true
    elif [[ -n $PF_IMAGE ]] && have_docker; then
        probe_container facts "$target" || true
    else
        return 1
    fi
    for k in "${!K[@]}"; do FK[$k]=${K[$k]}; done
    [[ -n ${FK[fs.type]:-} ]]
}

# ---------------------------------------------------------------- durability

check_fstype() {
    local role=$1 path=$2 t=${FK[fs.type]:-unknown} cls st why fix
    cls=$(fs_class "$t")
    st=PASS; why=""; fix=""
    case $cls in
        volatile)
            case $role in
                data | backup-target) st=FAIL ;;
                *) st=WARN ;;
            esac
            why="$t keeps data in RAM: every acknowledged write is lost on reboot or power loss, so the server's fsync guarantee means nothing."
            fix="Use a directory on a local journaled filesystem (ext4, xfs, btrfs, ZFS) backed by a persistent device." ;;
        overlay)
            case $role in
                data) st=FAIL ;;
                *) st=WARN ;;
            esac
            why="overlayfs data disappears with the container layer, and a replica on an overlay over a changing lower directory kept serving stale and deleted objects (docs/REPLICA-CONSISTENCY.md, option 2)."
            fix="Mount a named volume or a bind mount of a host directory at the data path." ;;
        network)
            case $role in
                data) st=FAIL ;;
                *) st=WARN ;;
            esac
            why="$t is a network filesystem: upstream lists NFS and SMB as unsupported storage (docs/REPLICA-CONSISTENCY.md), fsync semantics depend on the server's export options, and attribute caching hides changes."
            fix="Put the data path on a local disk. For a backup target, make sure the server exports with sync and test xattrs." ;;
        nonposix)
            case $role in
                data) st=FAIL ;;
                *) st=WARN ;;
            esac
            why="$t lacks POSIX permissions, case sensitivity or extended attributes, so object keys can collide and ownership cannot be set."
            fix="Use ext4, xfs, btrfs or ZFS." ;;
        nojournal)
            st=WARN
            why="ext2 has no journal: a crash can leave the directory structure inconsistent even after fsync."
            fix="Use ext4 or xfs." ;;
        stacked | fuse)
            st=WARN
            why="$t is a stacked or user space filesystem; flush behavior and name limits depend on the layer below and were not tested."
            fix="Use a kernel filesystem directly on the device." ;;
        unknown)
            st=WARN
            why="Filesystem type '$t' is not in the tested list."
            fix="Run this tool's fsync, xattr, name and timestamp checks and compare with docs/PREFLIGHT.md." ;;
    esac
    emit "$st" DUR-FSTYPE "$role" "$path" "$t (class $cls), source ${FK[fs.source]:-?}, mounted at ${FK[mount.point]:-?}" \
        "not tmpfs, overlay, network, FAT/NTFS-like" "$why" "$fix"
    if [[ -n ${FK[fs.type]:-} ]]; then
        local dev
        for dev in ${FK[block.disks]:-}; do
            gauge rustfs_preflight_block_device_info "path=\"$(prom_label "$path")\",role=\"$role\",device=\"$(prom_label "$dev")\"" 1
        done
        gauge rustfs_preflight_filesystem_info "path=\"$(prom_label "$path")\",role=\"$role\",fstype=\"$(prom_label "$t")\",mountpoint=\"$(prom_label "${FK[mount.point]:-}")\",device=\"$(prom_label "${FK[fs.source]:-}")\"" 1
    fi
}

check_mountopts() {
    local role=$1 path=$2 t=${FK[fs.type]:-} bad=() o v
    for o in nobarrier barrier=0 data=writeback nostrictsync; do
        has_opt "$o" && bad+=("$o")
    done
    # NFS soft mounts return I/O errors to the application when the server is slow
    [[ $t == nfs* ]] && has_opt soft && bad+=("soft")
    # NFS: the client cannot see the export's sync/async; list what it can see
    local seen=""
    for o in sync dirsync commit vers cache; do
        if has_opt "$o"; then seen+="$o "; fi
        if v=$(opt_val "$o"); then seen+="$o=$v "; fi
    done
    if ((${#bad[@]})); then
        emit WARN DUR-MOUNTOPTS "$role" "$path" "risky options: ${bad[*]}" "none of nobarrier, barrier=0, data=writeback, nostrictsync, NFS soft" \
            "These options let the filesystem acknowledge fsync before data is on stable storage (or return I/O errors under load), so a power loss can lose writes the server already acknowledged." \
            "Remount without them (ext4 and xfs: drop nobarrier and barrier=0; ext4: data=ordered; CIFS: drop nostrictsync; NFS: use hard)."
    else
        emit PASS DUR-MOUNTOPTS "$role" "$path" "no risky options; seen: ${seen:-defaults}" "none of nobarrier, barrier=0, data=writeback, nostrictsync, NFS soft" "" ""
    fi
    if [[ $(fs_class "$t") == network && $t == nfs* ]]; then
        emit SKIP DUR-NFS-EXPORT "$role" "$path" "client cannot see the server's export options" "export must not use async" "" \
            "On the NFS server: exportfs -v | grep -w async (an async export acknowledges writes before they reach stable storage)"
    fi
}

check_zfs_sync() {
    local role=$1 path=$2
    [[ ${FK[fs.type]:-} == zfs ]] || return 0
    local s=${FK[zfs.sync]:-notool}
    case $s in
        standard | always) emit PASS DUR-ZFSSYNC "$role" "$path" "sync=$s on ${FK[zfs.dataset]:-?}" "sync is standard or always" "" "" ;;
        disabled) emit FAIL DUR-ZFSSYNC "$role" "$path" "sync=disabled on ${FK[zfs.dataset]:-?}" "sync is standard or always" \
            "ZFS ignores fsync and commits to stable storage only at the next transaction group, so a power loss drops writes the server acknowledged (OpenZFS zfsprops sync property)." \
            "zfs set sync=standard ${FK[zfs.dataset]:-DATASET}" ;;
        *) emit SKIP DUR-ZFSSYNC "$role" "$path" "could not read sync property ($s)" "sync is standard or always" "" "zfs get sync ${FK[zfs.dataset]:-DATASET}" ;;
    esac
}

# DUR-WCACHE: what the kernel can tell without privileges
check_wcache() {
    local role=$1 path=$2 wc=${FK[block.write_cache]:-} rot=${FK[block.rotational]:-}
    if [[ -z $wc ]]; then
        emit SKIP DUR-WCACHE "$role" "$path" "no block device behind this path (${FK[fs.type]:-?})" "device write cache known" "" \
            "Find the devices (ZFS: zpool status; NFS: ask the server) and run: cat /sys/block/DEV/queue/write_cache; hdparm -W /dev/DEV (root)"
        return 0
    fi
    local note="kernel reports: $wc, rotational: ${rot:-?}"
    emit PASS DUR-WCACHE "$role" "$path" "$note" "informational" "" ""
    emit SKIP DUR-WCACHE-STATE "$role" "$path" "whether the drive's volatile cache is enabled needs root" "cache disabled or flush honored" "" \
        "As root: hdparm -W /dev/DEV (SATA), nvme get-feature /dev/DEV -f 6 (NVMe). A 'write back' kernel mode means flushes are sent; only a power-loss test shows they are obeyed."
}

check_fsync() {
    local role=$1 path=$2 mode=$3 target=$4
    local secs=$((PF_FSYNC_BUDGET * 2 + 40)) rc
    PROBE_SECS=$secs
    if [[ $mode == container ]]; then
        probe_container fsync "$target" "$PF_FSYNC_SAMPLES" "$PF_FSYNC_BUDGET"; rc=$?
    else
        probe_host fsync "$path" "$PF_FSYNC_SAMPLES" "$PF_FSYNC_BUDGET"; rc=$?
    fi
    unset PROBE_SECS
    if ((rc == 124 || rc == 137)); then
        emit FAIL DUR-FSYNC-FILE "$role" "$path" "probe timed out after ${secs}s" "finishes within ${secs}s" \
            "fsync on this path stalls for seconds: the storage is hung or extremely slow, and the server's drive timeouts would trip." \
            "Check the device and kernel log (dmesg) and remove the .preflight-probe.* directory if one was left behind."
        return 0
    fi
    if [[ -z ${K[fsync.file.n]:-} ]]; then
        emit SKIP DUR-FSYNC-FILE "$role" "$path" "probe did not run: ${K[error]:-${K[probe.output]:-rc=$rc}}" "" "" "Run as the owner of the directory, or pass --image to probe as uid $PF_UID"
        return 0
    fi
    local p50=${K[fsync.file.p50_us]} p90=${K[fsync.file.p90_us]} p99=${K[fsync.file.p99_us]} mx=${K[fsync.file.max_us]}
    local n=${K[fsync.file.n]} errs=${K[fsync.file.errors]} base=${K[fsync.baseline_us]}
    local val
    val="p50=$(fmt_ms "$p50")ms p90=$(fmt_ms "$p90")ms p99=$(fmt_ms "$p99")ms max=$(fmt_ms "$mx")ms n=$n errors=$errs (spawn baseline $(fmt_ms "$base")ms removed)"
    local th="p50 <= ${PF_FSYNC_P50_WARN_MS}ms, p99 <= ${PF_FSYNC_P99_WARN_MS}ms (fail above ${PF_FSYNC_P99_FAIL_MS}ms), no errors"
    local lbl
    lbl="path=\"$(prom_label "$path")\",role=\"$role\""
    local q v
    for q in 50:0.5 90:0.9 99:0.99; do
        v=${K[fsync.file.p${q%%:*}_us]}
        gauge rustfs_preflight_fsync_seconds "$lbl,kind=\"file\",percentile=\"${q##*:}\"" "$(awk -v u="$v" 'BEGIN { printf "%.6f", u / 1e6 }')"
    done
    gauge rustfs_preflight_fsync_seconds "$lbl,kind=\"file\",percentile=\"1\"" "$(awk -v u="$mx" 'BEGIN { printf "%.6f", u / 1e6 }')"
    gauge rustfs_preflight_fsync_baseline_seconds "$lbl" "$(awk -v u="$base" 'BEGIN { printf "%.6f", u / 1e6 }')"
    if ((errs > 0)) || num_gt "$p99" "$((PF_FSYNC_P99_FAIL_MS * 1000))"; then
        emit FAIL DUR-FSYNC-FILE "$role" "$path" "$val" "$th" \
            "fsync returned errors or took over ${PF_FSYNC_P99_FAIL_MS}ms at the 99th percentile; the server's strict mode fsyncs before every acknowledgement, so writes fail or stall." \
            "Check the device health (smartctl, dmesg) and the filesystem mount state."
    elif num_gt "$p50" "$((PF_FSYNC_P50_WARN_MS * 1000))" || num_gt "$p99" "$((PF_FSYNC_P99_WARN_MS * 1000))"; then
        emit WARN DUR-FSYNC-FILE "$role" "$path" "$val" "$th" \
            "Every PUT waits for several fsyncs in strict mode, so this latency is added to each write and can trip drive timeouts under load." \
            "Use faster storage, or check for other I/O on the same device."
    else
        emit PASS DUR-FSYNC-FILE "$role" "$path" "$val" "$th" "" ""
    fi

    local dp50=${K[fsync.dir.p50_us]:-} dp99=${K[fsync.dir.p99_us]:-} dmx=${K[fsync.dir.max_us]:-} derr=${K[fsync.dir.errors]:-0}
    if [[ -n $dp50 ]]; then
        val="p50=$(fmt_ms "$dp50")ms p90=$(fmt_ms "${K[fsync.dir.p90_us]}")ms p99=$(fmt_ms "$dp99")ms max=$(fmt_ms "$dmx")ms n=${K[fsync.dir.n]} errors=$derr"
        for q in 50:0.5 90:0.9 99:0.99; do
            v=${K[fsync.dir.p${q%%:*}_us]}
            gauge rustfs_preflight_fsync_seconds "$lbl,kind=\"dir\",percentile=\"${q##*:}\"" "$(awk -v u="$v" 'BEGIN { printf "%.6f", u / 1e6 }')"
        done
        if ((derr > 0)) || num_gt "$dp99" "$((PF_FSYNC_P99_FAIL_MS * 1000))"; then
            emit FAIL DUR-FSYNC-DIR "$role" "$path" "$val" "$th" \
                "Directory fsync after a rename is what makes a committed object survive a crash; errors or multi-second stalls here break the commit path." \
                "Check device health and mount state."
        elif num_gt "$dp50" "$((PF_FSYNC_P50_WARN_MS * 1000))" || num_gt "$dp99" "$((PF_FSYNC_P99_WARN_MS * 1000))"; then
            emit WARN DUR-FSYNC-DIR "$role" "$path" "$val" "$th" "Directory fsyncs add to the latency of every object commit." "Use faster storage."
        else
            emit PASS DUR-FSYNC-DIR "$role" "$path" "$val" "$th" "" ""
        fi
    fi

    # DUR-FLUSH: is a synchronous write too fast to include a real device flush?
    local mean=${K[fsync.dsync_mean_us]:-na} rot first_rot cls
    first_rot=${FK[block.rotational]:-}; first_rot=${first_rot%% *}
    cls=$(fs_class "${FK[fs.type]:-unknown}")
    if [[ $mean == na || $cls == volatile ]]; then
        emit SKIP DUR-FLUSH "$role" "$path" "no synchronous write timing (${FK[fs.type]:-?})" "" "" ""
    else
        gauge rustfs_preflight_dsync_write_seconds "$lbl" "$(awk -v u="$mean" 'BEGIN { printf "%.7f", u / 1e6 }')"
        local limit lim_txt
        if [[ $first_rot == 1 ]]; then limit=$PF_FLUSH_FAST_ROT_US; lim_txt="rotational disk: mean O_DSYNC 4 KiB write >= ${limit}us"
        else limit=$PF_FLUSH_FAST_SSD_US; lim_txt="mean O_DSYNC 4 KiB write >= ${limit}us (rotational=${first_rot:-unknown})"; fi
        if num_lt "$mean" "$limit"; then
            emit WARN DUR-FLUSH "$role" "$path" "mean ${mean}us per synchronous 4 KiB write over ${K[fsync.dsync_n]} writes" "$lim_txt" \
                "A real flush to a rotational disk takes milliseconds and to a flash device tens of microseconds at least; this is faster, which suggests a lying write cache, a ZFS sync override, an async NFS export or a virtual disk that ignores flushes. It can also be legitimate (power-loss-protected SSD, battery-backed RAID cache). The strict-mode guarantee depends on this." \
                "Check the device spec and run the power-loss test in docs/PREFLIGHT.md before trusting this path."
        else
            emit PASS DUR-FLUSH "$role" "$path" "mean ${mean}us per synchronous 4 KiB write over ${K[fsync.dsync_n]} writes" "$lim_txt" "" ""
        fi
    fi
}

# ---------------------------------------------------------------- access, mount flags, space

check_access() {
    local role=$1 path=$2 mode=$3 target=$4 rc ro=0
    [[ $role == shared-read ]] && ro=1
    PROBE_SECS=60
    if [[ $mode == container ]]; then
        PROBE_RO=$ro probe_container access "$target"; rc=$?
    else
        probe_host access "$path"; rc=$?
    fi
    unset PROBE_SECS
    local who="uid ${K[access.uid]:-?} gid ${K[access.gid]:-?}"
    if [[ -z ${K[access.write]:-} ]]; then
        emit SKIP ACC-WRITE "$role" "$path" "probe did not run: ${K[error]:-${K[probe.output]:-rc=$rc}}" "" "" "docker run --rm --user $PF_UID:$PF_GID -v DIR:$PF_CONTAINER_PATH --entrypoint sh IMAGE -c 'touch $PF_CONTAINER_PATH/t && rm $PF_CONTAINER_PATH/t'"
        return 0
    fi
    if [[ $role == shared-read ]]; then
        if [[ ${K[access.list]:-fail} == ok ]]; then
            emit PASS ACC-READ "$role" "$path" "listed as $who, read-only mount, write refused as expected (${K[access.write]})" "uid $PF_UID can list the directory" "" ""
        else
            emit FAIL ACC-READ "$role" "$path" "uid $PF_UID cannot list the directory" "uid $PF_UID can list the directory" \
                "Replicas run as uid $PF_UID and could not read the shared data." "chmod/chown the directory or add group access for uid $PF_UID"
        fi
        return 0
    fi
    if [[ $mode == host && ${K[access.uid]:-} != "$PF_UID" ]]; then
        # not probed as the server's uid: predict from owner and mode bits
        local ou=${FK[owner.uid]:-} og=${FK[owner.gid]:-} om=${FK[owner.mode]:-0} can=0
        if [[ $ou == "$PF_UID" ]]; then ((8#$om & 0200)) && can=1
        elif [[ $og == "$PF_GID" ]]; then ((8#$om & 020)) && can=1
        else ((8#$om & 02)) && can=1; fi
        if ((can)); then
            emit WARN ACC-WRITE "$role" "$path" "probed as $who, not uid $PF_UID; owner and mode say uid $PF_UID could write" "probe as uid $PF_UID" \
                "Writes were not tested as the server's user, so a surprise (ACLs, a different mount in the container) is possible." "Pass --image IMAGE to run the probe in a container as uid $PF_UID."
        else
            emit FAIL ACC-WRITE "$role" "$path" "probed as $who; owner ${ou:-?}:${og:-?} mode ${om} gives uid $PF_UID no write permission" "write, rename and delete work as uid $PF_UID" \
                "The server runs as uid $PF_UID and would exit at startup with a permission error." \
                "chown $PF_UID:$PF_GID the directory before the first start (docker run --rm --user 0 -v DIR:/d busybox chown $PF_UID:$PF_GID /d)."
        fi
        return 0
    fi
    local val="as $who: write=${K[access.write]} rename=${K[access.rename]} rename-across-dirs=${K[access.rename_across_dirs]:-?} read=${K[access.read]:-?} delete=${K[access.delete]:-?} startup-probe-file=${K[access.startup_probe]:-?} (mode: $mode)"
    if [[ ${K[access.write]} == ok && ${K[access.rename]} == ok && ${K[access.delete]} == ok && ${K[access.startup_probe]:-fail} == ok ]]; then
        emit PASS ACC-WRITE "$role" "$path" "$val" "write, rename and delete work as uid $PF_UID" "" ""
    else
        emit FAIL ACC-WRITE "$role" "$path" "$val" "write, rename and delete work as uid $PF_UID" \
            "The server runs as uid $PF_UID and exits at startup with a permission error (a bind mount, or a named volume mounted below /data, keeps the host or root ownership), or refuses a read-only data directory." \
            "chown $PF_UID:$PF_GID the directory before the first start (docker run --rm --user 0 -v DIR:/d busybox chown $PF_UID:$PF_GID /d), or mount a fresh named volume at $PF_CONTAINER_PATH."
    fi
}

check_owner() {
    local role=$1 path=$2 uid=${FK[owner.uid]:-} gid=${FK[owner.gid]:-} mode=${FK[owner.mode]:-}
    [[ -n $uid ]] || return 0
    local problems=()
    [[ $uid == "$PF_UID" ]] || problems+=("owner uid $uid, expected $PF_UID")
    [[ $gid == "$PF_GID" ]] || problems+=("owner gid $gid, expected $PF_GID")
    # world bits: the last octal digit
    local o=$((8#${mode: -1}))
    ((o & 2)) && problems+=("world-writable ($mode)")
    ((o & 4)) && problems+=("world-readable ($mode)")
    local val="uid=$uid gid=$gid mode=$mode"
    if ((${#problems[@]})); then
        local st=WARN
        ((o & 2)) && st=WARN
        emit "$st" ACC-OWNER "$role" "$path" "$val; $(join_semi "${problems[@]}")" "owner $PF_UID:$PF_GID, no access for others" \
            "A different owner needs group or other write bits to work (see ACC-WRITE), and world access lets any local user read or change object data." \
            "chown $PF_UID:$PF_GID DIR; chmod 0750 DIR"
    else
        emit PASS ACC-OWNER "$role" "$path" "$val" "owner $PF_UID:$PF_GID, no access for others" "" ""
    fi
}

check_mountflags() {
    local role=$1 path=$2 flags=() f
    for f in ro noexec nosuid nodev; do has_opt "$f" && flags+=("$f"); done
    local val="${flags[*]:-none of ro, noexec, nosuid, nodev}"
    if has_opt ro; then
        if [[ $role == shared-read ]]; then
            emit PASS ACC-MOUNTFLAGS "$role" "$path" "$val (read-only expected for replicas)" "ro expected" "" ""
        else
            emit FAIL ACC-MOUNTFLAGS "$role" "$path" "$val" "not mounted ro" \
                "The server refuses a read-only data directory at startup (Read-only file system, os error 30; docs/REPLICA-CONSISTENCY.md) and a backup cannot write." \
                "Remount read-write, or mount the right device."
        fi
    else
        emit PASS ACC-MOUNTFLAGS "$role" "$path" "$val" "not mounted ro (noexec, nosuid, nodev are fine for data)" "" ""
    fi
}

check_space() {
    local role=$1 path=$2 total=${FK[space.total_bytes]:-} avail=${FK[space.avail_bytes]:-}
    [[ -n $total && $total != 0 ]] || { emit SKIP ACC-SPACE "$role" "$path" "no space figures" "" "" ""; return 0; }
    local ratio pct
    ratio=$(awk -v a="$avail" -v t="$total" 'BEGIN { printf "%.4f", a / t }')
    pct=$(awk -v r="$ratio" 'BEGIN { printf "%.1f", r * 100 }')
    local lbl
    lbl="path=\"$(prom_label "$path")\",role=\"$role\""
    gauge rustfs_preflight_filesystem_free_ratio "$lbl" "$ratio"
    gauge rustfs_preflight_filesystem_avail_bytes "$lbl" "$avail"
    local val
    val="$(fmt_bytes "$avail") available of $(fmt_bytes "$total") ($pct% free)"
    local th="warn below ${PF_SPACE_WARN_PCT}%, fail below ${PF_SPACE_FAIL_PCT}% or ${PF_MIN_FREE_BYTES} bytes"
    if num_lt "$pct" "$PF_SPACE_FAIL_PCT" || num_lt "$avail" "$PF_MIN_FREE_BYTES"; then
        emit FAIL ACC-SPACE "$role" "$path" "$val" "$th" "With this little space left writes fail with ENOSPC and the server cannot commit, heal or rebalance." "Free space or add capacity before deploying."
    elif num_lt "$pct" "$PF_SPACE_WARN_PCT"; then
        emit WARN ACC-SPACE "$role" "$path" "$val" "$th" "Little headroom: a burst of writes or a heal can fill the filesystem." "Free space or add capacity."
    else
        emit PASS ACC-SPACE "$role" "$path" "$val" "$th" "" ""
    fi
}

check_inodes() {
    local role=$1 path=$2 total=${FK[inodes.total]:-0} free=${FK[inodes.free]:-0}
    if [[ -z $total || $total == 0 ]]; then
        emit SKIP ACC-INODES "$role" "$path" "filesystem reports no fixed inode table (${FK[fs.type]:-?})" "" "" ""
        return 0
    fi
    local ratio pct
    ratio=$(awk -v a="$free" -v t="$total" 'BEGIN { printf "%.4f", a / t }')
    pct=$(awk -v r="$ratio" 'BEGIN { printf "%.1f", r * 100 }')
    gauge rustfs_preflight_inodes_free_ratio "path=\"$(prom_label "$path")\",role=\"$role\"" "$ratio"
    local val="$free free of $total inodes ($pct% free)"
    local th="warn below ${PF_INODE_WARN_PCT}%, fail below ${PF_INODE_FAIL_PCT}%"
    if num_lt "$pct" "$PF_INODE_FAIL_PCT"; then
        emit FAIL ACC-INODES "$role" "$path" "$val" "$th" "Every object uses several files; with no free inodes writes fail with ENOSPC even when bytes are free." "Recreate the filesystem with more inodes or use xfs, btrfs or ZFS."
    elif num_lt "$pct" "$PF_INODE_WARN_PCT"; then
        emit WARN ACC-INODES "$role" "$path" "$val" "$th" "Small objects use inodes quickly; the filesystem may run out before it runs out of bytes." "Free inodes or use a filesystem with dynamic inodes."
    else
        emit PASS ACC-INODES "$role" "$path" "$val" "$th" "" ""
    fi
}

check_nested() {
    local role=$1 path=$2 c=${FK[nested.count]:-0}
    if [[ $c -gt 0 ]]; then
        local st=WARN
        [[ $role == data ]] && st=FAIL
        emit "$st" ACC-NESTED-MOUNT "$role" "$path" "$c mount(s) below this path, first: ${FK[nested.first]}" "no mounts below the path" \
            "The server refuses a data path that contains mount points of other devices (crates/utils/src/os/linux.rs, ensure_no_sub_mounts)." \
            "Mount each drive at its own path and pass those paths."
    else
        emit PASS ACC-NESTED-MOUNT "$role" "$path" "no mounts below the path" "no mounts below the path" "" ""
    fi
}

# ---------------------------------------------------------------- xattr, timestamps, names

check_xattr() {
    local role=$1 path=$2 rc
    # needs setfattr/getfattr or python3 on the host, and write access for the invoking user
    PROBE_SECS=90
    probe_host xattr "$path"; rc=$?
    unset PROBE_SECS
    if [[ ${K[xattr.tool]:-} == none ]]; then
        emit SKIP XATTR-BASIC "$role" "$path" "no setfattr/getfattr or python3 on this host" "user xattrs work" "" "setfattr -n user.t -v 1 FILE && getfattr -d FILE (package: attr)"
        return 0
    fi
    if [[ -z ${K[xattr.set]:-} ]]; then
        emit SKIP XATTR-BASIC "$role" "$path" "probe did not run: ${K[error]:-rc=$rc} (the invoking user must be able to write here)" "user xattrs work" "" "Run the tool as the owner of the directory"
        return 0
    fi
    if [[ ${K[xattr.set]} != ok || ${K[xattr.get]:-} != ok || ${K[xattr.list]:-} != ok ]]; then
        emit FAIL XATTR-BASIC "$role" "$path" "set=${K[xattr.set]} get=${K[xattr.get]:-?} list=${K[xattr.list]:-?}" "user.* xattr set, get and list work" \
            "A backup to a plain directory keeps content-type and user metadata in xattrs; without them they are silently lost and a restore returns objects without their metadata." \
            "Use a filesystem with user xattr support (ext4, xfs, btrfs, ZFS xattr=sa), or back up to an S3 target."
        return 0
    fi
    emit PASS XATTR-BASIC "$role" "$path" "set, get and list work (tool: ${K[xattr.tool]})" "user.* xattr set, get and list work" "" ""
    local mv=${K[xattr.max_value_bytes]:-0} mc=${K[xattr.max_count_32b]:-0}
    local lbl
    lbl="path=\"$(prom_label "$path")\",role=\"$role\""
    gauge rustfs_preflight_xattr_max_value_bytes "$lbl" "$mv"
    gauge rustfs_preflight_xattr_max_attributes "$lbl" "$mc"
    if [[ ${K[xattr.value_2048]:-fail} != ok ]] || ((mv < PF_XATTR_VALUE_MIN)); then
        emit FAIL XATTR-SIZE "$role" "$path" "largest single value ${mv} bytes; 2048-byte value next to a content-type: ${K[xattr.value_2048]:-?}" ">= ${PF_XATTR_VALUE_MIN} bytes (S3 user metadata is up to 2 KB)" \
            "Objects with user metadata near the S3 limit lose it or fail to back up." "Use a filesystem with larger xattr space (xfs, ZFS xattr=sa)."
    else
        emit PASS XATTR-SIZE "$role" "$path" "largest single value ${mv} bytes; 2048-byte value next to a content-type: ok" ">= ${PF_XATTR_VALUE_MIN} bytes" "" ""
    fi
    if ((mc < PF_XATTR_COUNT_MIN)); then
        emit WARN XATTR-MANY "$role" "$path" "$mc attributes of 32 bytes fit on one file (cap 128)" ">= ${PF_XATTR_COUNT_MIN}" \
            "Objects with many metadata keys may not fit in the xattr space of the file." "Use a filesystem with more xattr space or keep metadata small."
    else
        emit PASS XATTR-MANY "$role" "$path" "$mc attributes of 32 bytes fit on one file (cap 128)" ">= ${PF_XATTR_COUNT_MIN}" "" ""
    fi
}

check_timestamps() {
    local role=$1 path=$2 mode=$3 target=$4 rc
    PROBE_SECS=60
    if [[ $mode == container ]]; then probe_container ts "$target"; rc=$?; else probe_host ts "$path"; rc=$?; fi
    unset PROBE_SECS
    if [[ -z ${K[ts.files]:-} ]]; then
        emit SKIP TS-GRANULARITY "$role" "$path" "probe did not run: ${K[error]:-${K[probe.output]:-rc=$rc}}" "" "" ""
        return 0
    fi
    local mstep=${K[ts.mtime.min_step_ns]:-0} cstep=${K[ts.ctime.min_step_ns]:-0} gran
    gran=$mstep
    num_gt "$cstep" "$gran" && gran=$cstep
    local lbl
    lbl="path=\"$(prom_label "$path")\",role=\"$role\""
    gauge rustfs_preflight_timestamp_granularity_seconds "$lbl,kind=\"mtime\"" "$(awk -v n="$mstep" 'BEGIN { printf "%.9f", n / 1e9 }')"
    gauge rustfs_preflight_timestamp_granularity_seconds "$lbl,kind=\"ctime\"" "$(awk -v n="$cstep" 'BEGIN { printf "%.9f", n / 1e9 }')"
    local val="mtime step ${mstep}ns, ctime step ${cstep}ns, ${K[ts.mtime.distinct]} distinct mtimes in ${K[ts.files]} files over ${K[ts.burst_ms]}ms"
    if [[ $gran == 0 ]] || num_gt "$gran" "$((PF_TS_GRANULARITY_WARN_NS + PF_TS_GRANULARITY_WARN_NS / 20))"; then
        local shown=$gran
        [[ $gran == 0 ]] && shown="at least ${K[ts.burst_ms]}ms (no change seen in the whole burst)"
        emit WARN TS-GRANULARITY "$role" "$path" "$val; effective granularity $shown" "<= 1 ms (5% measurement tolerance)" \
            "The metadata cache validates entries by device, inode, size, mtime and ctime; with timestamps this coarse, two different writes inside one tick look identical." \
            "Use a filesystem with nanosecond timestamps (ext4 with 256-byte inodes, xfs, btrfs, ZFS) or avoid caches that rely on mtime."
    else
        emit PASS TS-GRANULARITY "$role" "$path" "$val" "<= 1 ms (5% measurement tolerance)" "" ""
    fi
    local reused=${K[ts.inode_reused]:-0} same=${K[ts.replace_identical]:-0} n=${K[ts.replace_n]:-0}
    gauge rustfs_preflight_inode_reuse_ratio "$lbl" "$(awk -v a="$reused" -v n="$n" 'BEGIN { printf "%.3f", (n ? a / n : 0) }')"
    gauge rustfs_preflight_replace_identical_ratio "$lbl" "$(awk -v a="$same" -v n="$n" 'BEGIN { printf "%.3f", (n ? a / n : 0) }')"
    val="inode reused right after delete in $reused of $n runs; identical (inode,size,mtime,ctime) after a same-size replacement in $same of $n runs (gap about ${K[ts.replace_gap_us]}us)"
    if ((same > 0)); then
        emit WARN TS-INODE-REUSE "$role" "$path" "$val" "no identical tuple" \
            "A file replaced by another of the same size inside one timestamp tick can reuse the inode and carry the same mtime and ctime, so a cache keyed on those fields would not notice the change." \
            "Informational for the server's default settings; avoid relying on mtime-keyed caches on this filesystem."
    else
        emit PASS TS-INODE-REUSE "$role" "$path" "$val" "information" "" ""
    fi
}

check_names() {
    local role=$1 path=$2 mode=$3 target=$4 rc
    PROBE_SECS=60
    if [[ $mode == container ]]; then probe_container names "$target"; rc=$?; else probe_host names "$path"; rc=$?; fi
    unset PROBE_SECS
    if [[ -z ${K[name.255]:-} ]]; then
        emit SKIP NAME-MAXLEN "$role" "$path" "probe did not run: ${K[error]:-${K[probe.output]:-rc=$rc}}" "" "" ""
        return 0
    fi
    local mx=${K[name.max_bytes]:-?}
    gauge rustfs_preflight_name_max_bytes "path=\"$(prom_label "$path")\",role=\"$role\"" "${mx//[!0-9]/}"
    if [[ ${K[name.255]} == ok ]]; then
        emit PASS NAME-MAXLEN "$role" "$path" "255-byte name ok, 256 bytes ${K[name.256]}, 255 bytes of 3-byte characters ${K[name.multibyte255]}" "255 bytes accepted" \
            "" ""
    else
        emit WARN NAME-MAXLEN "$role" "$path" "longest name accepted: $mx bytes" "255 bytes accepted" \
            "Object keys map to path segments; segments the filesystem refuses return HTTP 500 (the server itself refuses segments over 255 bytes)." \
            "Use a filesystem with a 255-byte name limit (not ecryptfs or similar)."
    fi
    local st=FAIL
    [[ $role == data ]] || st=WARN
    if [[ ${K[name.case]} == insensitive ]]; then
        emit "$st" NAME-CASE "$role" "$path" "case-insensitive" "case-sensitive" \
            "Object keys 'A' and 'a' are different objects but would collide on one file." "Use a case-sensitive filesystem."
    else
        emit PASS NAME-CASE "$role" "$path" "case-sensitive" "case-sensitive" "" ""
    fi
    if [[ ${K[name.unicode]} == normalizing ]]; then
        emit "$st" NAME-UNICODE "$role" "$path" "normalizes Unicode (composed and decomposed forms are one name)" "names kept byte for byte" \
            "Distinct object keys that differ only in Unicode normalization would collide." "Use a filesystem that stores names as given (ZFS normalization=none)."
    else
        emit PASS NAME-UNICODE "$role" "$path" "names kept byte for byte" "names kept byte for byte" "" ""
    fi
}

# ---------------------------------------------------------------- shared-read

check_shared() {
    local role=$1 path=$2 t=${FK[fs.type]:-unknown} cls
    cls=$(fs_class "$t")
    case $cls in
        overlay) emit WARN SHR-FSTYPE "$role" "$path" "$t" "plain local filesystem" \
            "A replica on an overlayfs whose lower directory the writer changes served stale and deleted objects for as long as the overlay stayed mounted, and it acknowledged writes that never reached the writer (docs/REPLICA-CONSISTENCY.md, option 2)." \
            "Mount the writer's directory read-only into the replica instead of layering an overlay." ;;
        network) emit WARN SHR-FSTYPE "$role" "$path" "$t" "plain local filesystem" \
            "Replicas on $t depend on its attribute and directory caching to see the writer's changes, and upstream lists NFS and SMB as unsupported storage." \
            "Share the directory between containers on one host with a bind mount, or accept the cache delay shown in SHR-NFSOPTS." ;;
        volatile) emit WARN SHR-FSTYPE "$role" "$path" "$t" "plain local filesystem" "The shared data lives in RAM and is gone after a reboot." "Use persistent storage." ;;
        local) emit PASS SHR-FSTYPE "$role" "$path" "$t (readers on the same host see the writer's page cache at once, including data the writer has not yet synced)" "plain local filesystem" "" "" ;;
        *) emit WARN SHR-FSTYPE "$role" "$path" "$t" "plain local filesystem" "Sharing behavior on this filesystem type was not tested." "Test replicas against this path before relying on it." ;;
    esac
    if [[ $t == nfs* ]]; then
        local acreg acdir noac="" actimeo look cto="" parts=()
        has_opt noac && noac=1
        actimeo=$(opt_val actimeo || true)
        acreg=$(opt_val acregmin || true); acdir=$(opt_val acdirmin || true)
        look=$(opt_val lookupcache || true)
        has_opt nocto && cto="nocto"
        [[ -n $noac ]] && parts+=("noac")
        [[ -n $actimeo ]] && parts+=("actimeo=$actimeo")
        [[ -n $acreg ]] && parts+=("acregmin=$acreg")
        [[ -n $acdir ]] && parts+=("acdirmin=$acdir")
        [[ -n $look ]] && parts+=("lookupcache=$look")
        [[ -n $cto ]] && parts+=("$cto")
        local ttl_file=${acreg:-3} ttl_dir=${acdir:-30}
        [[ -n $actimeo ]] && { ttl_file=$actimeo; ttl_dir=$actimeo; }
        local val="${parts[*]:-defaults (acregmin 3s, acdirmin 30s)}"
        if [[ -n $noac || $actimeo == 0 ]] && [[ -z $cto ]] && [[ ${look:-none} == none ]]; then
            emit PASS SHR-NFSOPTS "$role" "$path" "$val" "no attribute or lookup caching" "" ""
        else
            emit WARN SHR-NFSOPTS "$role" "$path" "$val" "noac or actimeo=0, lookupcache=none" \
                "A replica can serve an old size, mtime or directory entry for about ${ttl_file}s (files) to ${ttl_dir}s (directories) after the writer changed it, and a deleted object can stay visible that long (lookupcache=${look:-all} caches negative and positive lookups)." \
                "Mount with noac or actimeo=0 and lookupcache=none (costs a round trip per access), or avoid NFS for replica data."
        fi
    fi
    if [[ -n ${PF_REPLICA_IMAGE:-} ]]; then
        case $PF_REPLICA_IMAGE in
            *1.0.4*) emit PASS SHR-IMAGE "$role" "$path" "replica image $PF_REPLICA_IMAGE" "1.0.4 replica image" "" "" ;;
            *1.0.7*) emit FAIL SHR-IMAGE "$role" "$path" "replica image $PF_REPLICA_IMAGE" "1.0.4 replica image" \
                "1.0.7 refuses a read-only data directory at startup (check_startup_writable, upstream issue rustfs/rustfs#10260); replicas on a shared directory are only supported with a 1.0.4 image." \
                "Use the 1.0.4 image for replicas (docker-compose.test-readonly.yaml default)." ;;
            *) emit WARN SHR-IMAGE "$role" "$path" "replica image $PF_REPLICA_IMAGE" "1.0.4 replica image" "Only 1.0.4 replicas were tested; 1.0.5 and 1.0.6 were not tested for read-only start." "Use the 1.0.4 image." ;;
        esac
    fi
}
