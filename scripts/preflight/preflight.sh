#!/usr/bin/env bash
# preflight.sh: check the filesystems and host conditions a RustFS deployment depends on,
# before anything is deployed. See docs/PREFLIGHT.md.
#
# Roles: data, backup-target, shared-read, host. Output: text (default), --json, --prom FILE.
# Exit codes: 0 no FAIL, 1 at least one FAIL (or WARN with --strict), 2 usage error.
#
# Needs: bash >= 4.4, coreutils, util-linux, awk. Optional: docker (probes as the image user,
# host checks), setfattr/getfattr or python3 (xattr checks), zfs (read-only property lookup),
# chronyc or timedatectl (clock offset), ping (path MTU), curl (--clock-ref).
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2034  # variables shared with the sourced files in lib/
set -o pipefail

PF_VERSION=1.0
PF_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PF_LIB=$PF_ROOT/lib

# shellcheck source=lib/common.sh
. "$PF_LIB/common.sh"
# shellcheck source=lib/checks_fs.sh
. "$PF_LIB/checks_fs.sh"
# shellcheck source=lib/checks_host.sh
. "$PF_LIB/checks_host.sh"

usage() {
    cat << 'EOF'
Usage: preflight.sh [roles and paths] [options]

Roles and paths (repeatable):
  --data PATH             a server drive directory (checks durability, ownership, space, names, timestamps)
  --data-mount SRC=DST    same, with the path the deployment mounts it at inside the container
  --volume NAME[=DST]     a named Docker volume holding data (needs --image)
  --drive-path PATH       an extra drive directory inside a data mount (same-device check only)
  --declared-tmpfs DST    the deployment mounts a tmpfs at DST for data (always a failure)
  --group NAME            later data items belong to this service; drive paths are compared per group
  --backup-target PATH    a directory that receives backups (adds xattr checks)
  --shared-read PATH      a directory shared with read-only replicas
  --host                  host conditions: limits, AppArmor, clock, Docker, ports, DNS, MTU
  --role ROLE --path P    long form: --path applies to the most recent --role

Deployment facts:
  --image IMAGE           pinned server image; probes run in it as uid 10001 (--uid/--gid to change)
  --container-path DIR    where the deployment mounts the path in the container (default /data)
  --apparmor PROFILE      AppArmor profile the deployment uses (default: Docker's stock profile)
  --nofile SOFT:HARD      ulimit nofile the deployment sets;  --pids-limit N  the pids limit it sets
  --bypass-disk-check     the deployment sets RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true (demo)
  --replica-image IMAGE   image replicas will run (shared-read role)
  --secret FILE           credential or key file to check (repeatable)
  --container-secret FILE same, and it must also be readable by the image user
  --container-secret-groups GIDS  numeric supplementary groups (compose group_add) the container gets
                          for the preceding --container-secret, comma separated
  --backup-env FILE       backup environment file (verification mode, and DST_LOCAL_DIR as target)
  --ports 8090,8405       ports that must be free (host role)
  --peers host1,host2     peer names to resolve and reach with full-size packets (host role)
  --clock-ref URL         measure clock offset from this server's Date header (coarse)
  --env-file FILE         KEY=VALUE file with PF_* settings (never sourced as code)

Output and behavior:
  --json                  JSON on stdout instead of text
  --prom FILE             also write Prometheus text exposition (atomic rename), for the textfile collector
  --strict                a WARN counts as a failure for the exit code
  --probe MODE            auto (default), container or host
  --quiet                 no text output (use with --json/--prom or the exit code)
  --no-color
  -h, --help

Exit codes: 0 no FAIL, 1 FAIL (or WARN with --strict), 2 usage error.
EOF
}

die_usage() { echo "preflight: $*" >&2; echo "Try: preflight.sh --help" >&2; exit 2; }

# ---------------------------------------------------------------- arguments

DATA_ITEMS=()   # "group, kind, source, container path" joined by $US, kind: bind, volume, drive, tmpfs
BACKUP_PATHS=(); SHARED_PATHS=(); SECRETS=(); CSECRETS=(); CSECRET_GROUPS=()
CUR_GRP=""
US=$'\x1f'   # field separator that read does not collapse when a field is empty
add_item() { DATA_ITEMS+=("$CUR_GRP$US$1$US$2$US${3:-}"); }
DO_HOST=0; BACKUP_ENV=""; ENV_FILE=""; OUT_JSON=0; PROM_FILE=""; STRICT=0; PROBE_PREF=auto
CUR_ROLE=""
declare -A CLI=()   # settings given on the command line; they win over the env file

setcli() { CLI[$1]=$2; }

while (($#)); do
    case $1 in
        -h | --help) usage; exit 0 ;;
        --data) [[ $# -ge 2 ]] || die_usage "--data needs a path"; add_item bind "$2" ""; shift ;;
        --data-mount)
            [[ $# -ge 2 && $2 == *=/* ]] || die_usage "--data-mount needs SRC=/container/path"
            add_item bind "${2%%=*}" "${2#*=}"; shift ;;
        --volume)
            [[ $# -ge 2 ]] || die_usage "--volume needs a name"
            if [[ $2 == *=/* ]]; then add_item volume "${2%%=*}" "${2#*=}"; else add_item volume "$2" ""; fi
            shift ;;
        --drive-path) [[ $# -ge 2 ]] || die_usage "--drive-path needs a path"; add_item drive "$2" ""; shift ;;
        --declared-tmpfs) [[ $# -ge 2 ]] || die_usage "--declared-tmpfs needs a container path"; add_item tmpfs "$2" "$2"; shift ;;
        --group) [[ $# -ge 2 ]] || die_usage "--group needs a name"; CUR_GRP=$2; shift ;;
        --backup-target) [[ $# -ge 2 ]] || die_usage "--backup-target needs a path"; BACKUP_PATHS+=("$2"); shift ;;
        --shared-read) [[ $# -ge 2 ]] || die_usage "--shared-read needs a path"; SHARED_PATHS+=("$2"); shift ;;
        --host) DO_HOST=1 ;;
        --role)
            [[ $# -ge 2 ]] || die_usage "--role needs a value"
            case $2 in
                data | backup-target | shared-read) CUR_ROLE=$2 ;;
                host) DO_HOST=1; CUR_ROLE="" ;;
                *) die_usage "unknown role: $2 (data, backup-target, shared-read, host)" ;;
            esac
            shift ;;
        --path)
            [[ $# -ge 2 ]] || die_usage "--path needs a value"
            case $CUR_ROLE in
                data) add_item bind "$2" "" ;;
                backup-target) BACKUP_PATHS+=("$2") ;;
                shared-read) SHARED_PATHS+=("$2") ;;
                *) die_usage "--path must follow --role data, backup-target or shared-read" ;;
            esac
            shift ;;
        --image) setcli PF_IMAGE "${2:?}"; shift ;;
        --uid) setcli PF_UID "${2:?}"; shift ;;
        --gid) setcli PF_GID "${2:?}"; shift ;;
        --container-path) setcli PF_CONTAINER_PATH "${2:?}"; shift ;;
        --apparmor) setcli PF_APPARMOR_PROFILE "${2:?}"; shift ;;
        --nofile) setcli PF_NOFILE_SPEC "${2:?}"; shift ;;
        --pids-limit) setcli PF_PIDS_LIMIT "${2:?}"; shift ;;
        --bypass-disk-check) setcli PF_BYPASS_DISK_CHECK true ;;
        --replica-image) setcli PF_REPLICA_IMAGE "${2:?}"; shift ;;
        --secret) SECRETS+=("${2:?}"); shift ;;
        --container-secret) CSECRETS+=("${2:?}"); CSECRET_GROUPS+=(""); shift ;;
        --container-secret-groups)
            ((${#CSECRETS[@]})) || die_usage "--container-secret-groups needs a --container-secret before it"
            CSECRET_GROUPS[${#CSECRET_GROUPS[@]} - 1]=${2:?}; shift ;;
        --backup-env) BACKUP_ENV=${2:?}; shift ;;
        --ports) setcli PF_PORTS "${2:?}"; shift ;;
        --peers) setcli PF_PEERS "${2:?}"; shift ;;
        --clock-ref) setcli PF_CLOCK_REF "${2:?}"; shift ;;
        --env-file) ENV_FILE=${2:?}; shift ;;
        --json) OUT_JSON=1 ;;
        --prom) PROM_FILE=${2:?}; shift ;;
        --strict) STRICT=1 ;;
        --probe) PROBE_PREF=${2:?}; shift ;;
        --quiet) OUT_HUMAN=0 ;;
        --no-color) USE_COLOR=0 ;;
        *) die_usage "unknown argument: $1" ;;
    esac
    shift
done

if [[ -n $ENV_FILE ]]; then
    # shellcheck disable=SC2086
    parse_env_file "$ENV_FILE" $PF_ENV_KEYS || exit 2
    # paths given in the file are added to the command line ones
    for p in ${PF_DATA_PATHS:-}; do add_item bind "$p" ""; done
    for p in ${PF_BACKUP_PATHS:-}; do BACKUP_PATHS+=("$p"); done
    for p in ${PF_SHARED_PATHS:-}; do SHARED_PATHS+=("$p"); done
    for p in ${PF_SECRET_FILES:-}; do SECRETS+=("$p"); done
fi
for k in "${!CLI[@]}"; do printf -v "$k" '%s' "${CLI[$k]}"; done
PF_CONTAINER_PATH_DEFAULT=$PF_CONTAINER_PATH

((${#DATA_ITEMS[@]} + ${#BACKUP_PATHS[@]} + ${#SHARED_PATHS[@]} + ${#SECRETS[@]} + ${#CSECRETS[@]} + DO_HOST)) ||
    [[ -n $BACKUP_ENV ]] || die_usage "nothing to check: give --data, --backup-target, --shared-read, --volume, --host, --secret or --backup-env"
case $PROBE_PREF in auto | container | host) ;; *) die_usage "--probe must be auto, container or host" ;; esac
[[ $PF_UID =~ ^[0-9]+$ && $PF_GID =~ ^[0-9]+$ ]] || die_usage "--uid and --gid must be numbers"
((OUT_JSON)) && OUT_HUMAN=0
[[ -t 1 && -z ${NO_COLOR:-} && $OUT_HUMAN == 1 ]] && USE_COLOR=1

# ---------------------------------------------------------------- path safety

# safe_dir PATH: print the canonical path or refuse with exit 2. Refuses roots, home directories,
# system directories and anything that is not a directory.
safe_dir() {
    local raw=$1 real
    [[ -n $raw ]] || die_usage "empty path"
    [[ $raw == /* ]] || raw=$PWD/$raw
    [[ -d $raw ]] || die_usage "not a directory (create it first, with the right owner): $raw"
    real=$(readlink -f -- "$raw" 2> /dev/null) && [[ -n $real ]] || die_usage "cannot resolve: $raw"
    case $real in
        / | /bin | /boot | /dev | /etc | /home | /lib | /lib32 | /lib64 | /media | /mnt | /opt | /proc | /root | /run | /sbin | /srv | /sys | /tmp | /usr | /var | /var/lib | /var/lib/docker | /Users | /Volumes | /private | /Library | /System)
            die_usage "refusing a system directory: $real" ;;
    esac
    # a home directory: $HOME, or exactly /home/NAME or /Users/NAME
    local h
    h=$(readlink -f -- "${HOME:-/nonexistent}" 2> /dev/null || true)
    [[ -n $h && $real == "$h" ]] && die_usage "refusing a home directory: $real"
    [[ $real =~ ^/(home|Users)/[^/]+$ ]] && die_usage "refusing a home directory: $real"
    printf '%s\n' "$real"
}

# ---------------------------------------------------------------- probe mode

PROBE_MODE=host
if [[ $PROBE_PREF != host ]]; then
    if [[ -n $PF_IMAGE ]] && have_docker && docker image inspect "$PF_IMAGE" > /dev/null 2>&1; then
        PROBE_MODE=container
    elif [[ $PROBE_PREF == container ]]; then
        die_usage "--probe container needs --image IMAGE present locally and a working docker"
    fi
fi

# ---------------------------------------------------------------- per-path runners

RUN_TS=$(date +%s)

skip_heavy() {
    local role=$1 path=$2 why=$3
    emit SKIP DUR-FSYNC-FILE "$role" "$path" "not run: $why" "" "" ""
    emit SKIP TS-GRANULARITY "$role" "$path" "not run: $why" "" "" ""
    emit SKIP NAME-MAXLEN "$role" "$path" "not run: $why" "" "" ""
}

run_data() {
    local path=$1 target=$2 label=$3 role=data
    if ! load_facts "$path" "$target"; then
        emit FAIL FACTS "$role" "$label" "could not read mount facts for this path" "" "The path cannot be inspected, so nothing about it can be promised." "Check the path and, for a named volume, --image."
        return 0
    fi
    check_fstype "$role" "$label"
    check_mountopts "$role" "$label"
    check_zfs_sync "$role" "$label"
    check_wcache "$role" "$label"
    check_mountflags "$role" "$label"
    check_nested "$role" "$label"
    check_owner "$role" "$label"
    check_space "$role" "$label"
    check_inodes "$role" "$label"
    check_access "$role" "$label" "$PROBE_MODE" "$target"
    local writable=0
    [[ ${K[access.write]:-} == ok ]] && writable=1
    if ((writable)); then
        check_fsync "$role" "$label" "$PROBE_MODE" "$target"
        check_timestamps "$role" "$label" "$PROBE_MODE" "$target"
        check_names "$role" "$label" "$PROBE_MODE" "$target"
    else
        skip_heavy "$role" "$label" "the directory is not writable as the probing user"
    fi
    [[ $target == bind:* ]] && add_drive "$path"
    return 0
}

run_backup() {
    local path=$1 role=backup-target
    local target=bind:$path
    if ! load_facts "$path" "$target"; then
        emit FAIL FACTS "$role" "$path" "could not read mount facts" "" "" ""
        return 0
    fi
    check_fstype "$role" "$path"
    check_mountopts "$role" "$path"
    check_zfs_sync "$role" "$path"
    check_wcache "$role" "$path"
    check_mountflags "$role" "$path"
    check_space "$role" "$path"
    check_inodes "$role" "$path"
    # the backup tool runs as the invoking user, so probe on the host
    probe_host access "$path" || true
    if [[ ${K[access.write]:-} == ok && ${K[access.rename]:-} == ok && ${K[access.delete]:-} == ok ]]; then
        emit PASS ACC-WRITE "$role" "$path" "as uid ${K[access.uid]}: write, rename, delete ok" "write, rename and delete work as the backup user" "" ""
        check_fsync "$role" "$path" host "$target"
        check_xattr "$role" "$path"
        check_timestamps "$role" "$path" host "$target"
        check_names "$role" "$path" host "$target"
    else
        emit FAIL ACC-WRITE "$role" "$path" "as uid ${K[access.uid]:-?}: write=${K[access.write]:-?} rename=${K[access.rename]:-?} delete=${K[access.delete]:-?}" "write, rename and delete work as the backup user" \
            "The backup cannot write its repository here." "Fix ownership or permissions of the directory for the user that runs the backup."
        emit SKIP XATTR-BASIC "$role" "$path" "not run: directory not writable" "" "" ""
    fi
}

run_shared() {
    local path=$1 role=shared-read
    local target=bind:$path
    if ! load_facts "$path" "$target"; then
        emit FAIL FACTS "$role" "$path" "could not read mount facts" "" "" ""
        return 0
    fi
    check_fstype "$role" "$path"
    check_mountopts "$role" "$path"
    check_mountflags "$role" "$path"
    check_shared "$role" "$path"
    if [[ $PROBE_MODE == container ]]; then
        check_access "$role" "$path" container "$target"
    else
        emit SKIP ACC-READ "$role" "$path" "needs --image to test as uid $PF_UID" "" "" "docker run --rm --user $PF_UID:$PF_GID -v DIR:/data:ro --entrypoint ls IMAGE /data"
    fi
    # timestamps and names need a writable copy of the same kind of filesystem; the shared directory
    # itself is not written to, so measure only when it is writable for this user (the writer's side)
    if [[ -w $path ]]; then
        check_timestamps "$role" "$path" host "$target"
        check_names "$role" "$path" host "$target"
    else
        emit SKIP TS-GRANULARITY "$role" "$path" "directory is not writable for this user; the replica side never writes" "" "" "Run the tool on the writer's directory, or on a scratch directory of the same filesystem"
    fi
}

# ---------------------------------------------------------------- run

if ((OUT_HUMAN)); then
    printf 'rustfs preflight %s  %s  kernel %s  probe mode: %s%s\n' "$PF_VERSION" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(uname -r)" "$PROBE_MODE" \
        "${PF_IMAGE:+  image: $PF_IMAGE}"
fi

# data items, grouped by service: drive paths are compared within a group
group_end() {
    ((${#DEV_PATHS[@]} > 1)) && check_same_device
    DEV_PATHS=(); DEV_IDS=(); DEV_POOL=(); DEV_REAL=(); DEV_INO=()
}
last_group="__none__"
for item in "${DATA_ITEMS[@]}"; do
    IFS=$US read -r grp kind src cpath <<< "$item"
    if [[ $grp != "$last_group" ]]; then
        [[ $last_group != __none__ ]] && group_end
        last_group=$grp
    fi
    CUR_GROUP=$grp
    PF_CONTAINER_PATH=${cpath:-${CLI[PF_CONTAINER_PATH]:-${PF_CONTAINER_PATH_DEFAULT}}}
    case $kind in
        bind)
            real=$(safe_dir "$src") || exit 2
            run_data "$real" "bind:$real" "$real" ;;
        drive)
            real=$(safe_dir "$src") || exit 2
            if load_facts "$real" "bind:$real"; then add_drive "$real"; fi ;;
        tmpfs)
            emit FAIL DUR-FSTYPE data "tmpfs:$src" "the deployment mounts a tmpfs at $src" "not tmpfs, overlay, network, FAT/NTFS-like" \
                "tmpfs keeps data in RAM: every acknowledged write is lost on container restart or power loss." "Mount a named volume or a host directory at the data path." ;;
        volume)
            if [[ -z $PF_IMAGE ]] || ! have_docker; then die_usage "--volume needs --image and a working docker"; fi
            docker volume inspect "$src" > /dev/null 2>&1 || die_usage "no such volume: $src"
            PROBE_MODE_SAVED=$PROBE_MODE
            PROBE_MODE=container
            run_data "volume:$src" "volume:$src" "volume:$src"
            PROBE_MODE=$PROBE_MODE_SAVED ;;
    esac
done
[[ $last_group != __none__ ]] && group_end
CUR_GROUP=""
PF_CONTAINER_PATH=$PF_CONTAINER_PATH_DEFAULT

# backup environment: verification mode, and the local repository path when no target was given
if [[ -n $BACKUP_ENV ]]; then
    check_backup_verify "$BACKUP_ENV"
    if ((${#BACKUP_PATHS[@]} == 0)) && [[ ${BACKUP_ENV_DST_TYPE:-} == local && -n ${BACKUP_ENV_LOCAL_DIR:-} ]]; then
        BACKUP_PATHS+=("$BACKUP_ENV_LOCAL_DIR")
    fi
    SECRETS+=("$BACKUP_ENV")
fi
for p in "${BACKUP_PATHS[@]}"; do
    real=$(safe_dir "$p") || exit 2
    run_backup "$real"
done
for p in "${SHARED_PATHS[@]}"; do
    real=$(safe_dir "$p") || exit 2
    run_shared "$real"
done
((DO_HOST)) && check_host
for f in "${SECRETS[@]}"; do check_secret "$f" 0; done
for i in "${!CSECRETS[@]}"; do check_secret "${CSECRETS[$i]}" 1 "${CSECRET_GROUPS[$i]}"; done

# ---------------------------------------------------------------- output and exit code

((OUT_JSON)) && write_json
if [[ -n $PROM_FILE ]]; then
    write_prom "$PROM_FILE" || { echo "preflight: cannot write $PROM_FILE" >&2; exit 2; }
fi
if ((OUT_HUMAN)); then
    printf '\nsummary: %d pass, %d warn, %d fail, %d skip\n' "$N_PASS" "$N_WARN" "$N_FAIL" "$N_SKIP"
fi
((N_FAIL > 0)) && exit 1
((STRICT && N_WARN > 0)) && exit 1
exit 0
