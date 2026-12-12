#!/bin/sh
# fsprobe.sh: measure one directory and print KEY=VALUE lines. No verdicts here; preflight.sh
# applies the thresholds.
#
# Plain POSIX sh plus the tools in the RustFS image's busybox (dd, stat, sync, date, awk, sort,
# mktemp, readlink), so the same file runs on the host and inside the pinned image as uid 10001.
#
#   fsprobe.sh facts   DIR            read-only: mount, device, space, owner, nested mounts, ZFS sync
#   fsprobe.sh access  DIR            write, rename, delete, exec bit as the current user
#   fsprobe.sh fsync   DIR [N] [SEC]  fsync latency of files and directories
#   fsprobe.sh ts      DIR [N]        timestamp granularity, inode reuse, same-size replacement
#   fsprobe.sh names   DIR            name length, case folding, Unicode normalization
#   fsprobe.sh xattr   DIR            user xattr set/get/list, value size and count limits
#
# Every write happens inside a new directory DIR/.preflight-probe.XXXXXX which is removed on exit.
# Existing files are never opened. Small files only (4 KiB each, a few hundred at most).
set -u

die() { printf 'error=%s\n' "$*"; exit 3; }

sub=${1:-}
dir=${2:-}
[ -n "$sub" ] && [ -n "$dir" ] || die "usage: fsprobe.sh SUBCOMMAND DIR [ARGS]"
[ -d "$dir" ] || die "not a directory: $dir"
shift 2

# Running as root where another user could rename the probe directory and put a symlink in its place
# would let that user make root write and delete elsewhere. So when root would probe a directory that
#   - another user owns, or
#   - is writable by group or others without the sticky bit, or
#   - has an ancestor owned by a non-root user or writable by group or others without the sticky bit,
# the write probes drop to the directory's owner when that is not root, and are refused otherwise.
# A root-owned directory with a safe ancestor chain is probed as root.
# Group write counts only for groups other than gid 0.

# unsafe_root_dir DIR: print why root must not write here, return 0 when it must not
unsafe_root_dir() {
    p=$(readlink -f "$1") || return 1
    first=1
    while :; do
        # shellcheck disable=SC2046
        set -- $(stat -c '%u %g %a' "$p" 2>/dev/null)
        u=${1:-0}; g=${2:-0}; m=$((0${3:-0}))
        w=0
        [ $((m & 2)) -ne 0 ] && w=1
        [ $((m & 16)) -ne 0 ] && [ "$g" != 0 ] && w=1
        if [ "$w" = 1 ] && [ $((m & 512)) -eq 0 ]; then
            [ "$first" = 1 ] && echo "$p is writable by group or others without the sticky bit" || echo "ancestor $p is writable by group or others without the sticky bit"
            return 0
        fi
        if [ "$first" = 0 ] && [ "$u" != 0 ]; then echo "ancestor $p is owned by uid $u"; return 0; fi
        first=0
        [ "$p" = / ] && break
        p=$(dirname "$p")
    done
    return 1
}

case $sub in
    facts) ;;
    *)
        if [ "$(id -u)" = 0 ] && [ -z "${FSPROBE_DROPPED:-}" ]; then
            owner=$(stat -c '%u %g %a' "$dir" 2>/dev/null) || die "cannot stat $dir"
            # shellcheck disable=SC2086
            set -- $owner "$@"
            ouid=$1; ogid=$2; shift 3
            target_uid=""; target_gid=""; why=""
            if [ "$ouid" != 0 ]; then
                target_uid=$ouid; target_gid=$ogid; why="owned by uid $ouid"
            else
                why=$(unsafe_root_dir "$dir") || why=""
            fi
            if [ -n "$why" ] && [ -n "$target_uid" ]; then
                if [ -z "${FSPROBE_TEST_NO_SETPRIV:-}" ] && command -v setpriv >/dev/null 2>&1; then
                    FSPROBE_DROPPED=1 exec setpriv --reuid="$target_uid" --regid="$target_gid" --clear-groups sh "$0" "$sub" "$dir" "$@"
                fi
                die "refusing: running as root here is unsafe ($why) and setpriv is not available; use container mode (--image) or run as an unprivileged user"
            elif [ -n "$why" ]; then
                die "refusing: running as root here is unsafe ($why); use container mode (--image), run as an unprivileged user, or probe a directory that only root can change"
            fi
        fi ;;
esac

work=""
work_id=""

# verify_work: the probe directory is still the directory mktemp made (same device and inode, a real
# directory, not a symlink). Stops the probe when it is not.
verify_work() {
    [ -n "$work" ] && [ ! -L "$work" ] && [ -d "$work" ] && [ "$(stat -c '%d:%i' "$work" 2>/dev/null)" = "$work_id" ] ||
        die "probe directory was replaced while the probe ran; stopped without writing further"
}

cleanup() {
    case "$work" in
        */.preflight-probe.*)
            # only remove what is still the directory created here; rm does not follow symlinks
            if [ ! -L "$work" ] && [ -d "$work" ] && [ "$(stat -c '%d:%i' "$work" 2>/dev/null)" = "$work_id" ]; then
                rm -rf "$work"
            fi ;;
    esac
}
trap cleanup EXIT
trap 'exit 143' INT TERM

# mkwork [soft]: create the probe directory; with "soft" return 1 instead of stopping
mkwork() {
    work=$(mktemp -d "$dir/.preflight-probe.XXXXXX" 2>/dev/null) || {
        work=""
        [ "${1:-}" = soft ] && return 1
        die "cannot create probe directory in $dir"
    }
    work_id=$(stat -c '%d:%i' "$work" 2>/dev/null)
    # test hook: lets the self-test swap the directory right here, which is where the race is
    if [ -n "${FSPROBE_TEST_HOOK:-}" ]; then "$FSPROBE_TEST_HOOK" "$work"; fi
    verify_work
}

now_ns() { date +%s%N; }

# percentile helper: reads sorted numbers on stdin, prints the value at percentile $1
pct() {
    awk -v p="$1" '{ a[NR] = $1 } END {
        if (NR == 0) { print "na"; exit }
        i = int(p / 100 * NR + 0.999999); if (i < 1) i = 1; if (i > NR) i = NR
        print a[i] }'
}

# ---------------------------------------------------------------- facts

# collapse a space separated list (word splitting is intended)
# shellcheck disable=SC2048,SC2086
trim() { echo $*; }

# longest mountinfo entry that contains the real path
mount_line() {
    real=$1
    awk -v p="$real" '
    function unesc(s) { gsub(/\\040/, " ", s); gsub(/\\011/, "\t", s); gsub(/\\134/, "\\", s); return s }
    {
        mp = unesc($5)
        if (mp == "/" || p == mp || index(p, mp "/") == 1) {
            if (length(mp) >= best) { best = length(mp); line = $0 }
        }
    }
    END { print line }' /proc/self/mountinfo
}

# whole-device ids behind a major:minor, the way the server resolves them: follow "slaves"
# (device mapper, md) down to the leaves, name the leaf, and also report its parent disk
resolve_devs() {
    mm=$1
    [ -e "/sys/dev/block/$mm" ] || { echo "$mm"; return; }
    p=$(readlink -f "/sys/dev/block/$mm" 2>/dev/null) || { echo "$mm"; return; }
    walk_dev "$p"
}
walk_dev() {
    p=$1
    if [ -d "$p/slaves" ] && [ -n "$(ls "$p/slaves" 2>/dev/null)" ]; then
        for s in "$p"/slaves/*; do
            [ -e "$s" ] || continue
            walk_dev "$(readlink -f "$s")"
        done
    else
        echo "$p"
    fi
}
disk_of() {
    # sysfs path of a partition has its parent disk as the directory above
    if [ -e "$1/partition" ]; then dirname "$1"; else echo "$1"; fi
}

do_facts() {
    real=$(readlink -f "$dir" 2>/dev/null) && [ -n "$real" ] || die "cannot resolve $dir"
    printf 'path.real=%s\n' "$real"
    ml=$(mount_line "$real")
    if [ -n "$ml" ]; then
        # fields before " - " are fixed up to the options; after it: fstype source superopts
        printf '%s\n' "$ml" | awk '
        function unesc(s) { gsub(/\\040/, " ", s); gsub(/\\011/, "\t", s); gsub(/\\134/, "\\", s); return s }
        {
            sep = 0
            for (i = 7; i <= NF; i++) if ($i == "-") { sep = i; break }
            printf "mount.devnum=%s\nmount.root=%s\nmount.point=%s\nmount.opts=%s\n", $3, unesc($4), unesc($5), $6
            printf "fs.type=%s\nfs.source=%s\nfs.superopts=%s\n", $(sep + 1), unesc($(sep + 2)), $(sep + 3)
        }'
    else
        printf 'fs.type=unknown\n'
    fi
    mm=$(printf '%s\n' "$ml" | awk '{ print $3 }')
    printf 'dev.majmin=%s\n' "${mm:-unknown}"
    if [ -n "${mm:-}" ]; then
        devs=""
        disks=""
        rot=""
        wc=""
        for p in $(resolve_devs "$mm"); do
            case "$p" in
                /sys/*)
                    n=$(basename "$p"); devs="$devs $n"
                    dk=$(disk_of "$p"); dn2=$(basename "$dk"); disks="$disks $dn2"
                    [ -r "$dk/queue/rotational" ] && rot="$rot $(cat "$dk/queue/rotational")"
                    [ -r "$dk/queue/write_cache" ] && wc="$wc $(cat "$dk/queue/write_cache" | tr ' ' '_')"
                    ;;
                *) devs="$devs $p" ;;
            esac
        done
        printf 'block.devices=%s\nblock.disks=%s\nblock.rotational=%s\nblock.write_cache=%s\n' \
            "$(trim "$devs")" "$(trim "$disks")" "$(trim "$rot")" "$(trim "$wc")"
    fi
    # space and inodes (as the unprivileged user sees them)
    # %S block size, %b blocks, %a avail to non-root, %f free, %c inodes, %d free inodes, %l name max
    # shellcheck disable=SC2046
    set -- $(stat -f -c '%S %b %a %f %c %d %l' "$real" 2>/dev/null)
    if [ $# -ge 7 ]; then
        printf 'space.total_bytes=%s\nspace.avail_bytes=%s\nspace.free_bytes=%s\n' \
            "$(awk -v s="$1" -v b="$2" 'BEGIN { printf "%.0f", s * b }')" \
            "$(awk -v s="$1" -v b="$3" 'BEGIN { printf "%.0f", s * b }')" \
            "$(awk -v s="$1" -v b="$4" 'BEGIN { printf "%.0f", s * b }')"
        printf 'inodes.total=%s\ninodes.free=%s\nname.max_statfs=%s\n' "$5" "$6" "$7"
    fi
    # owner, group, mode of the directory itself
    # shellcheck disable=SC2046
    set -- $(stat -c '%u %g %a' "$real" 2>/dev/null)
    printf 'owner.uid=%s\nowner.gid=%s\nowner.mode=%s\n' "${1:-}" "${2:-}" "${3:-}"
    printf 'self.uid=%s\nself.gid=%s\n' "$(id -u)" "$(id -g)"
    # nested mounts below the directory (the server refuses a data path with child mounts)
    awk -v p="$real" '
    function unesc(s) { gsub(/\\040/, " ", s); return s }
    { mp = unesc($5); if (index(mp, p "/") == 1) { n++; first = (n == 1 ? mp : first) } }
    END { printf "nested.count=%d\nnested.first=%s\n", n, first }' /proc/self/mountinfo
    # ZFS: read-only property lookup, only possible on the host with access to /dev/zfs
    if [ "$(printf '%s\n' "$ml" | awk '{ for (i = 7; i <= NF; i++) if ($i == "-") { print $(i + 1); exit } }')" = zfs ]; then
        ds=$(printf '%s\n' "$ml" | awk '{ for (i = 7; i <= NF; i++) if ($i == "-") { print $(i + 2); exit } }')
        if command -v zfs >/dev/null 2>&1; then
            v=$(zfs get -H -o value sync "$ds" 2>/dev/null) && printf 'zfs.sync=%s\n' "$v" || printf 'zfs.sync=unreadable\n'
            v=$(zfs get -H -o value xattr "$ds" 2>/dev/null) && printf 'zfs.xattr=%s\n' "$v"
            v=$(zfs get -H -o value casesensitivity "$ds" 2>/dev/null) && printf 'zfs.casesensitivity=%s\n' "$v"
            v=$(zfs get -H -o value normalization "$ds" 2>/dev/null) && printf 'zfs.normalization=%s\n' "$v"
        else
            printf 'zfs.sync=notool\n'
        fi
        printf 'zfs.dataset=%s\n' "$ds"
    fi
    # ulimits and cgroup facts of this process (meaningful when run inside a container)
    printf 'proc.nofile_soft=%s\nproc.nofile_hard=%s\n' "$(ulimit -Sn)" "$(ulimit -Hn)"
    if [ -r /sys/fs/cgroup/pids.max ]; then printf 'proc.pids_max=%s\n' "$(cat /sys/fs/cgroup/pids.max)"; fi
}

# ---------------------------------------------------------------- access

do_access() {
    if ! mkwork soft; then
        # read-only mount, wrong owner, full disk: report it instead of stopping
        printf 'access.uid=%s\naccess.gid=%s\naccess.write=fail\naccess.rename=skip\naccess.rename_across_dirs=skip\naccess.read=skip\naccess.delete=skip\naccess.startup_probe=fail\n' "$(id -u)" "$(id -g)"
        if ls "$dir" >/dev/null 2>&1; then printf 'access.list=ok\n'; else printf 'access.list=fail\n'; fi
        return 0
    fi
    printf 'access.uid=%s\naccess.gid=%s\n' "$(id -u)" "$(id -g)"
    if { printf 'preflight\n' > "$work/w1"; } 2>/dev/null; then
        printf 'access.write=ok\n'
    else
        printf 'access.write=fail\n'
    fi
    verify_work
    if [ -f "$work/w1" ]; then
        if mv "$work/w1" "$work/w2" 2>/dev/null; then printf 'access.rename=ok\n'; else printf 'access.rename=fail\n'; fi
        if mkdir "$work/sub" 2>/dev/null && printf x > "$work/sub/f" 2>/dev/null && mv "$work/sub/f" "$work/f2" 2>/dev/null; then
            printf 'access.rename_across_dirs=ok\n'
        else
            printf 'access.rename_across_dirs=fail\n'
        fi
        # read back what was written
        if [ "$(cat "$work/w2" 2>/dev/null)" = preflight ]; then printf 'access.read=ok\n'; else printf 'access.read=fail\n'; fi
        if rm -f "$work/w2" 2>/dev/null && [ ! -e "$work/w2" ]; then printf 'access.delete=ok\n'; else printf 'access.delete=fail\n'; fi
    else
        printf 'access.rename=skip\naccess.rename_across_dirs=skip\naccess.read=skip\naccess.delete=skip\n'
    fi
    verify_work
    # the server's own startup probe creates a file in the data root: same operation
    if { true > "$work/.rustfs-write-check-probe"; } 2>/dev/null; then printf 'access.startup_probe=ok\n'; else printf 'access.startup_probe=fail\n'; fi
    # can the directory be listed
    if ls "$dir" >/dev/null 2>&1; then printf 'access.list=ok\n'; else printf 'access.list=fail\n'; fi
}

# ---------------------------------------------------------------- fsync

do_fsync() {
    n=${1:-300}
    budget=${2:-25}
    mkwork
    # spawn baseline: same bracket, a trivial applet in place of sync
    true > "$work/base"
    true > "$work/b.txt"
    i=0
    while [ "$i" -lt 60 ]; do
        t0=$(now_ns); stat -c %s "$work/base" >/dev/null; t1=$(now_ns)
        echo $(((t1 - t0) / 1000)) >> "$work/b.txt"
        i=$((i + 1))
    done
    base=$(sort -n "$work/b.txt" | pct 50)
    printf 'fsync.baseline_us=%s\n' "$base"

    # file fsync: write 4 KiB into a new file, then time fsync(file)
    true > "$work/f.txt"
    ferr=0
    start=$(now_ns)
    i=0
    while [ "$i" -lt "$n" ]; do
        f="$work/f$i"
        { printf '%04096d' 0 > "$f"; } 2>/dev/null || { ferr=$((ferr + 1)); i=$((i + 1)); continue; }
        t0=$(now_ns)
        sync "$f" 2>/dev/null || ferr=$((ferr + 1))
        t1=$(now_ns)
        echo $(((t1 - t0) / 1000)) >> "$work/f.txt"
        i=$((i + 1))
        if [ $(((t1 - start) / 1000000000)) -ge "$budget" ] && [ "$i" -ge 30 ]; then break; fi
    done
    summarize file "$work/f.txt" "$base" "$ferr"

    verify_work
    # directory fsync: create a new entry, then time fsync(dir)
    true > "$work/d.txt"
    derr=0
    start=$(now_ns)
    i=0
    while [ "$i" -lt "$n" ]; do
        true > "$work/e$i" || { derr=$((derr + 1)); i=$((i + 1)); continue; }
        t0=$(now_ns)
        sync "$work" 2>/dev/null || derr=$((derr + 1))
        t1=$(now_ns)
        echo $(((t1 - t0) / 1000)) >> "$work/d.txt"
        i=$((i + 1))
        if [ $(((t1 - start) / 1000000000)) -ge "$budget" ] && [ "$i" -ge 30 ]; then break; fi
    done
    summarize dir "$work/d.txt" "$base" "$derr"

    verify_work
    # O_DSYNC mean: one process, so the spawn cost is spread over the writes
    m=$n; [ "$m" -gt 200 ] && m=200
    t0=$(now_ns)
    if dd if=/dev/zero of="$work/dsync.bin" bs=4096 count="$m" oflag=dsync 2>/dev/null; then
        t1=$(now_ns)
        printf 'fsync.dsync_mean_us=%s\nfsync.dsync_n=%s\n' "$(awk -v a="$t0" -v b="$t1" -v n="$m" -v base="$base" 'BEGIN { v = ((b - a) / 1000 - base) / n; if (v < 0) v = 0; printf "%.1f", v }')" "$m"
    else
        printf 'fsync.dsync_mean_us=na\nfsync.dsync_n=0\n'
    fi
}

# summarize KIND FILE BASELINE ERRORS: gross and net (baseline removed) quantiles in microseconds
summarize() {
    kind=$1; file=$2; base=$3; errs=$4
    cnt=$(wc -l < "$file" | tr -d ' ')
    printf 'fsync.%s.n=%s\nfsync.%s.errors=%s\n' "$kind" "$cnt" "$kind" "$errs"
    [ "$cnt" -gt 0 ] || return 0
    sort -n "$file" > "$file.s"
    for q in 50 90 99; do
        g=$(pct "$q" < "$file.s")
        printf 'fsync.%s.p%s_gross_us=%s\n' "$kind" "$q" "$g"
        printf 'fsync.%s.p%s_us=%s\n' "$kind" "$q" "$(awk -v g="$g" -v b="$base" 'BEGIN { v = g - b; if (v < 0) v = 0; printf "%d", v }')"
    done
    mx=$(tail -n 1 "$file.s")
    printf 'fsync.%s.max_gross_us=%s\n' "$kind" "$mx"
    printf 'fsync.%s.max_us=%s\n' "$kind" "$(awk -v g="$mx" -v b="$base" 'BEGIN { v = g - b; if (v < 0) v = 0; printf "%d", v }')"
}

# ---------------------------------------------------------------- timestamps

# stat all files in creation order: prints "sec frac_ns ctime_sec ctime_frac ino size"
stat_burst() {
    prefix=$1
    stat -c '%Y %y %Z %z %i %s' "$work/$prefix"* 2>/dev/null | awk '
    function frac(s,   m) { if (match(s, /:[0-9][0-9]\.[0-9]+/)) { m = substr(s, RSTART + 4, RLENGTH - 4); while (length(m) < 9) m = m "0"; return substr(m, 1, 9) } return "0" }
    { # fields: Y date time tz Z date time tz ino size
      printf "%s %s %s %s %s %s\n", $1, frac($3), $5, frac($7), $9, $10 }'
}

do_ts() {
    n=${1:-400}
    mkwork
    # burst A: create files back to back, as fast as the shell can
    i=0
    start=$(now_ns)
    while [ "$i" -lt "$n" ]; do
        printf 'aaaaaaaa' > "$work/a$(printf %05d "$i")"
        i=$((i + 1))
    done
    endA=$(now_ns)
    stat_burst a > "$work/A.txt"
    printf 'ts.files=%s\nts.burst_ms=%s\n' "$i" "$(( (endA - start) / 1000000 ))"
    # granularity: smallest step between consecutive distinct values, plus the common power of ten
    for kind in mtime ctime; do
        if [ "$kind" = mtime ]; then sc=1; fc=2; else sc=3; fc=4; fi
        awk -v sc="$sc" -v fc="$fc" -v kind="$kind" '
        {
            s = $sc; f = $fc + 0
            if (NR == 1) { s0 = s }
            t = (s - s0) * 1e9 + f
            if (NR > 1 && t != prev) { distinct++; d = t - prev; if (d > 0 && (min == 0 || d < min)) min = d }
            if (NR == 1) distinct = 1
            prev = t
            # trailing zeros common to all nanosecond fields
            v = f; z = 0
            if (v == 0) z = 9; else while (v % 10 == 0) { v = v / 10; z++ }
            if (NR == 1 || z < zmin) zmin = z
        }
        END { printf "ts.%s.distinct=%d\nts.%s.min_step_ns=%d\nts.%s.ns_unit=1e%d\n", kind, distinct, kind, min, kind, zmin }' "$work/A.txt"
    done
    verify_work
    # inode reuse and same-size replacement: write 8 bytes, record (inode, size, mtime, ctime) with
    # nanoseconds, delete, write 8 different bytes under the same name, record again. A pair that
    # is identical in every field is a replacement that a (dev, inode, size, mtime, ctime) check
    # cannot tell apart from the original.
    rn=100
    i=0; reused=0; same=0; gaps=0
    while [ "$i" -lt "$rn" ]; do
        printf 'aaaaaaaa' > "$work/p"
        sa=$(stat -c '%i %s %Y %y %Z %z' "$work/p")
        g0=$(now_ns)
        rm -f "$work/p"
        printf 'bbbbbbbb' > "$work/p"
        g1=$(now_ns)
        sb=$(stat -c '%i %s %Y %y %Z %z' "$work/p")
        gaps=$((gaps + (g1 - g0) / 1000))
        [ "${sa%% *}" = "${sb%% *}" ] && reused=$((reused + 1))
        [ "$sa" = "$sb" ] && same=$((same + 1))
        i=$((i + 1))
    done
    printf 'ts.inode_reused=%s\nts.replace_identical=%s\nts.replace_n=%s\nts.replace_gap_us=%s\n' "$reused" "$same" "$rn" "$((gaps / rn))"
}

# ---------------------------------------------------------------- names

do_names() {
    mkwork
    # maximum name length in bytes: 255 expected, 256 must be refused
    n255=$(printf '%0255d' 0)
    n256=$(printf '%0256d' 0)
    if { true > "$work/$n255"; } 2>/dev/null && [ -e "$work/$n255" ]; then printf 'name.255=ok\n'; else printf 'name.255=fail\n'; fi
    if { true > "$work/$n256"; } 2>/dev/null; then printf 'name.256=accepted\n'; else printf 'name.256=refused\n'; fi
    # largest length that works, searched downward when 255 fails (ecryptfs: 143)
    m=255
    if [ ! -e "$work/$n255" ]; then
        lo=1; hi=254
        while [ "$lo" -le "$hi" ]; do
            mid=$(((lo + hi) / 2))
            nm=$(printf "%0${mid}d" 0)
            if { true > "$work/$nm"; } 2>/dev/null; then lo=$((mid + 1)); m=$mid; else hi=$((mid - 1)); fi
        done
    fi
    printf 'name.max_bytes=%s\n' "$m"
    verify_work
    # 255 bytes made of 3-byte characters (85 x U+20AC)
    mb=""
    i=0
    while [ "$i" -lt 85 ]; do mb="$mb$(printf '\342\202\254')"; i=$((i + 1)); done
    if { true > "$work/$mb"; } 2>/dev/null; then printf 'name.multibyte255=ok\n'; else printf 'name.multibyte255=fail\n'; fi
    verify_work
    # case folding
    true > "$work/CaseProbe"
    if [ -e "$work/caseprobe" ]; then printf 'name.case=insensitive\n'; else printf 'name.case=sensitive\n'; fi
    # Unicode normalization: create the composed form, look for the decomposed form
    nfc=$(printf 'caf\303\251')
    nfd=$(printf 'cafe\314\201')
    true > "$work/$nfc"
    if [ -e "$work/$nfd" ]; then printf 'name.unicode=normalizing\n'; else printf 'name.unicode=preserving\n'; fi
    # and the reverse for filesystems that store NFD (APFS-like)
    cnt=0
    for e in "$work"/caf*; do [ -e "$e" ] && cnt=$((cnt + 1)); done
    printf 'name.unicode_entries=%s\n' "$cnt"
}

# ---------------------------------------------------------------- xattr

XT=""
xattr_tool() {
    if command -v setfattr >/dev/null 2>&1 && command -v getfattr >/dev/null 2>&1; then XT=attr
    elif command -v python3 >/dev/null 2>&1; then XT=python
    else XT=none; fi
}
# xset FILE NAME VALUE_LENGTH: set an attribute whose value is that many 'x' bytes
xset() {
    case $XT in
        attr) v=$(head -c "$3" /dev/zero | tr '\0' x); setfattr -n "$2" -v "$v" "$1" 2>/dev/null ;;
        python) python3 -I -c 'import os,sys; os.setxattr(sys.argv[1], sys.argv[2], b"x"*int(sys.argv[3]))' "$1" "$2" "$3" 2>/dev/null ;;
    esac
}
xlen() {
    case $XT in
        attr) getfattr -n "$2" --only-values "$1" 2>/dev/null | wc -c | tr -d ' ' ;;
        python) python3 -I -c 'import os,sys; print(len(os.getxattr(sys.argv[1], sys.argv[2])))' "$1" "$2" 2>/dev/null ;;
    esac
}
xlist() {
    case $XT in
        attr) getfattr -d "$1" 2>/dev/null | grep -c '^user\.' ;;
        python) python3 -I -c 'import os,sys; print(len([a for a in os.listxattr(sys.argv[1]) if a.startswith("user.")]))' "$1" 2>/dev/null ;;
    esac
}

do_xattr() {
    xattr_tool
    printf 'xattr.tool=%s\n' "$XT"
    if [ "$XT" = none ]; then return 0; fi
    mkwork
    f="$work/x"
    { printf 'data' > "$f"; } 2>/dev/null || { printf 'xattr.set=fail\n'; return 0; }
    if xset "$f" user.preflight.a 16; then
        printf 'xattr.set=ok\n'
        [ "$(xlen "$f" user.preflight.a)" = 16 ] && printf 'xattr.get=ok\n' || printf 'xattr.get=fail\n'
        [ "$(xlist "$f")" -ge 1 ] 2>/dev/null && printf 'xattr.list=ok\n' || printf 'xattr.list=fail\n'
    else
        printf 'xattr.set=fail\nxattr.get=skip\nxattr.list=skip\n'
        return 0
    fi
    verify_work
    # largest single value (bytes), binary search 1..65536
    lo=1; hi=65536; best=16
    while [ "$lo" -le "$hi" ]; do
        mid=$(((lo + hi) / 2))
        if xset "$f" user.preflight.big "$mid" && [ "$(xlen "$f" user.preflight.big)" = "$mid" ]; then best=$mid; lo=$((mid + 1)); else hi=$((mid - 1)); fi
    done
    printf 'xattr.max_value_bytes=%s\n' "$best"
    # S3 user metadata shaped load: 2048 bytes in one value must survive
    h="$work/z"; true > "$h"
    if xset "$h" user.preflight.mime 24 && xset "$h" user.preflight.meta 2048 && [ "$(xlen "$h" user.preflight.meta)" = 2048 ]; then printf 'xattr.value_2048=ok\n'; else printf 'xattr.value_2048=fail\n'; fi
    verify_work
    # many small attributes on a fresh file
    g="$work/y"; true > "$g"
    c=0
    while [ "$c" -lt 128 ]; do
        if xset "$g" "user.preflight.n$c" 32; then c=$((c + 1)); else break; fi
    done
    printf 'xattr.max_count_32b=%s\n' "$c"
    printf 'xattr.count_listed=%s\n' "$(xlist "$g")"
}

case "$sub" in
    facts) do_facts ;;
    access) do_access ;;
    fsync) do_fsync "$@" ;;
    ts) do_ts "$@" ;;
    names) do_names ;;
    xattr) do_xattr ;;
    *) die "unknown subcommand: $sub" ;;
esac
