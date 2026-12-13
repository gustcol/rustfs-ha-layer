#!/usr/bin/env bash
# gate.sh: run the preflight for the paths and limits of a compose stack, and refuse to continue
# when a check fails. Put it in front of `docker compose up`.
#
#   scripts/preflight/gate.sh -f docker-compose.yml --then docker compose -f docker-compose.yml up -d
#   scripts/preflight/gate.sh -f a.yml -f b.yml --prom /var/lib/node_exporter/textfile/rustfs_preflight.prom \
#       && docker compose -f a.yml -f b.yml up -d
#
# Options (before --then):
#   -f FILE | --file FILE      compose file (repeatable)
#   --project-directory DIR    passed to compose
#   --env-file FILE            passed to compose (variables used in the files)
#   -p NAME | --project-name NAME
#   --profile NAME             passed to compose (repeatable)
#   --services a,b             only these services (default: every service that runs the server image)
#   --image IMAGE              probe image (default: image of the first server service)
#   --backup-env FILE          also check a backup environment file
#   --pf ARG                   extra argument for preflight.sh (repeatable), e.g. --pf --strict
#   --prom FILE                write Prometheus text exposition (textfile collector)
#   --json                     JSON output
#   --then CMD...              run CMD (the rest of the line) only if the gate passes
#
# A service is a server service when its environment has RUSTFS_VOLUMES or its image name contains
# "rustfs/rustfs". Needs docker compose and jq (jq is used only here).
# Exit codes: 0 pass (and CMD's own code with --then), 1 a check failed, 2 usage or compose error.
set -o pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
files=(); pf=(); profiles=(); services=""; image=""; project=""; projdir=""; envfile=""; prom=""; backup_env=""; json=0
then_cmd=()

die() { echo "gate: $*" >&2; exit 2; }

while (($#)); do
    case $1 in
        -f | --file) files+=("${2:?}"); shift ;;
        --project-directory) projdir=${2:?}; shift ;;
        --env-file) envfile=${2:?}; shift ;;
        -p | --project-name) project=${2:?}; shift ;;
        --profile) profiles+=("${2:?}"); shift ;;
        --services) services=${2:?}; shift ;;
        --image) image=${2:?}; shift ;;
        --backup-env) backup_env=${2:?}; shift ;;
        --pf) pf+=("${2:?}"); shift ;;
        --prom) prom=${2:?}; shift ;;
        --json) json=1 ;;
        --then) shift; then_cmd=("$@"); break ;;
        -h | --help) sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done
command -v docker > /dev/null 2>&1 || die "docker not found"
command -v jq > /dev/null 2>&1 || die "jq not found (needed to read the compose configuration)"

cc=(docker compose)
for f in "${files[@]}"; do cc+=(-f "$f"); done
[[ -n $projdir ]] && cc+=(--project-directory "$projdir")
[[ -n $envfile ]] && cc+=(--env-file "$envfile")
[[ -n $project ]] && cc+=(-p "$project")
for p in "${profiles[@]}"; do cc+=(--profile "$p"); done

cfg=$("${cc[@]}" config --format json 2>&1) || { echo "$cfg" >&2; die "docker compose config failed"; }

# one line per fact; tab separated
facts=$(jq -r --arg only "$services" '
  . as $root
  | ($only | split(",") | map(select(length > 0))) as $sel
  | (.services // {}) | to_entries[]
  | select(((.value.environment // {}) | has("RUSTFS_VOLUMES")) or ((.value.image // "") | test("rustfs/rustfs")))
  | select(($sel | length == 0) or (.key as $k | $sel | index($k)))
  | .key as $svc | .value as $v
  | ("S\u001f\($svc)\u001f\($v.image // "")\u001f\($v.user // "")\u001f\(($v.environment // {}).RUSTFS_VOLUMES // "")\u001f\(($v.environment // {}).RUSTFS_UNSAFE_BYPASS_DISK_CHECK // "")\u001f\(($v.hostname // $svc))"),
    (($v.volumes // [])[] | "V\u001f\($svc)\u001f\(.type)\u001f\(.source // "")\u001f\(.target)\u001f\(.read_only // false)\u001f\(if .type == "volume" then (($root.volumes // {})[.source].name // .source) else "" end)"),
    (($v.ulimits // {}).nofile // empty | if type == "object" then "L\u001f\($svc)\u001f\(.soft):\(.hard)" else "L\u001f\($svc)\u001f\(.):\(.)" end),
    (($v.pids_limit // empty) | "P\u001f\($svc)\u001f\(.)"),
    (($v.security_opt // [])[] | select(startswith("apparmor=")) | "A\u001f\($svc)\u001f\(sub("apparmor=";""))"),
    (($v.ports // [])[] | select(.published != null) | "T\u001f\($svc)\u001f\(.published)"),
    (($v.group_add // []) | map(tostring) | join(",") | select(length > 0) | "G\u001f\($svc)\u001f\(.)"),
    (($v.secrets // [])[] | (if type == "object" then .source else . end) as $n | ($root.secrets // {})[$n].file // empty | "C\u001f\($svc)\u001f\(.)")
' <<< "$cfg") || die "cannot read the compose configuration"

[[ -n $facts ]] || die "no service that runs the server image was found"

# image: first server service unless given
if [[ -z $image ]]; then image=$(awk -F'\037' '$1 == "S" { print $3; exit }' <<< "$facts"); fi

args=(--image "$image")
ports=()
bypass=0
declare -A seen_secret=()
svcs=$(awk -F'\037' '$1 == "S" { print $2 }' <<< "$facts")
for svc in $svcs; do
    line=$(awk -F'\037' -v s="$svc" '$1 == "S" && $2 == s' <<< "$facts")
    IFS=$'\x1f' read -r _ _ _ _ rvol byp _ <<< "$line"
    [[ $byp == true ]] && bypass=1
    args+=(--group "$svc")
    # data mounts: a mount whose target is a prefix of one of the RUSTFS_VOLUMES paths (or /data when unset)
    paths=""
    if [[ -n $rvol ]]; then
        for v in $rvol; do
            pth=${v#*://}; pth=/${pth#*/}      # strip scheme and host:port
            paths+=" $pth"
        done
    else
        paths=" /data"
    fi
    while IFS=$'\x1f' read -r _ _ vtype src dst _ vname; do
        covers=0
        for pth in $paths; do
            [[ $pth == "$dst" || $pth == "$dst"/* ]] && covers=1
        done
        ((covers)) || continue
        case $vtype in
            bind) args+=(--data-mount "$src=$dst") ;;
            volume) args+=(--volume "$vname=$dst") ;;
            tmpfs) args+=(--declared-tmpfs "$dst") ;;
        esac
        # drive directories below the mount (RUSTFS_VOLUMES with {0...N} ranges), for the same-device check
        if [[ $vtype == bind ]]; then
            for pth in $paths; do
                [[ $pth == "$dst"/* ]] || continue
                rel=${pth#"$dst"/}
                if [[ $rel =~ ^(.*)\{([0-9]+)\.\.\.([0-9]+)\}(.*)$ ]]; then
                    for ((n = BASH_REMATCH[2]; n <= BASH_REMATCH[3]; n++)); do
                        d="$src/${BASH_REMATCH[1]}$n${BASH_REMATCH[4]}"
                        [[ -d $d ]] && args+=(--drive-path "$d")
                    done
                else
                    [[ -d $src/$rel ]] && args+=(--drive-path "$src/$rel")
                fi
            done
        fi
    done < <(awk -F'\037' -v s="$svc" '$1 == "V" && $2 == s' <<< "$facts")
    nf=$(awk -F'\037' -v s="$svc" '$1 == "L" && $2 == s { print $3; exit }' <<< "$facts")
    [[ -n $nf ]] && args+=(--nofile "$nf")
    pl=$(awk -F'\037' -v s="$svc" '$1 == "P" && $2 == s { print $3; exit }' <<< "$facts")
    [[ -n $pl ]] && args+=(--pids-limit "$pl")
    ap=$(awk -F'\037' -v s="$svc" '$1 == "A" && $2 == s { print $3; exit }' <<< "$facts")
    [[ -n $ap && $ap != unconfined ]] && args+=(--apparmor "$ap")
    while IFS= read -r port; do [[ -n $port ]] && ports+=("$port"); done < <(awk -F'\037' -v s="$svc" '$1 == "T" && $2 == s { print $3 }' <<< "$facts")
    ga=$(awk -F'\037' -v s="$svc" '$1 == "G" && $2 == s { print $3; exit }' <<< "$facts")
    while IFS= read -r sec; do
        [[ -n $sec && -z ${seen_secret["$sec|$ga"]:-} ]] || continue
        seen_secret["$sec|$ga"]=1
        args+=(--container-secret "$sec")
        [[ -n $ga ]] && args+=(--container-secret-groups "$ga")
    done < <(awk -F'\037' -v s="$svc" '$1 == "C" && $2 == s { print $3 }' <<< "$facts")
done
args+=(--group "")
((bypass)) && args+=(--bypass-disk-check)

# the host role: skip the port check when this stack is already running (its own ports are in use)
args+=(--host)
if ((${#ports[@]})); then
    running=$("${cc[@]}" ps -q 2> /dev/null | head -n 1)
    if [[ -z $running ]]; then
        args+=(--ports "$(IFS=,; echo "${ports[*]}")")
    else
        echo "gate: the stack is already running; skipping the free-port check" >&2
    fi
fi
[[ -n $backup_env ]] && args+=(--backup-env "$backup_env")
[[ -n $prom ]] && args+=(--prom "$prom")
((json)) && args+=(--json)

bash "$here/preflight.sh" "${args[@]}" "${pf[@]}"
rc=$?
if ((rc != 0)); then
    echo "gate: preflight reported a failure (exit $rc); not continuing" >&2
    exit "$rc"
fi
if ((${#then_cmd[@]})); then
    exec "${then_cmd[@]}"
fi
exit 0
