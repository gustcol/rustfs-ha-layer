#!/usr/bin/env bash
# shellcheck disable=SC2015  # "A && ok || bad" is the intended shape of the assertions
# Self-test for preflight.sh and gate.sh. It builds each failure condition in a container or in a
# scratch directory and checks that the tool reports it. Runs on a hosted CI runner (Linux, Docker)
# without any special servers.
#
#   scripts/preflight/tests/run.sh [--image rustfs/rustfs:1.0.7] [--runner debian:trixie-slim] [--only NAME] [--keep]
#
# Environment:
#   PREFLIGHT_TEST_DIR            scratch directory on a real filesystem (default: next to this file)
#   PREFLIGHT_TEST_PREFIX         prefix of containers it starts (default: rustfs-preflight-test)
#   PREFLIGHT_TEST_APPARMOR       name of a loaded AppArmor profile to test as the "good" profile
#   PREFLIGHT_TEST_NOXATTR_DIR    a writable directory on a filesystem without user xattrs (optional)
#   PREFLIGHT_TEST_GATE=1         also run gate.sh against the layer's distributed stack (starts containers)
#
# Needs: bash, docker, the server image (pulled if missing) and a runner image with bash and coreutils.
# The runner container installs the "attr" package when it is missing and the network allows it;
# without it the xattr checks report SKIP and the tests expect that.
# Exit code: 0 all passed, 1 at least one test failed.
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tool=$(cd "$here/.." && pwd)
pf="$tool/preflight.sh"
IMAGE=${PREFLIGHT_IMAGE:-rustfs/rustfs:1.0.7}
RUNNER=${PREFLIGHT_RUNNER:-debian:trixie-slim}
PREFIX=${PREFLIGHT_TEST_PREFIX:-rustfs-preflight-test}
ONLY=""
KEEP=0
while (($#)); do
    case $1 in
        --image) IMAGE=${2:?}; shift ;;
        --runner) RUNNER=${2:?}; shift ;;
        --only) ONLY=${2:?}; shift ;;
        --keep) KEEP=1 ;;
        -h | --help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

command -v docker > /dev/null 2>&1 && docker info > /dev/null 2>&1 || { echo "docker is required" >&2; exit 2; }
docker image inspect "$IMAGE" > /dev/null 2>&1 || docker pull -q "$IMAGE" > /dev/null || { echo "cannot get image $IMAGE" >&2; exit 2; }
docker image inspect "$RUNNER" > /dev/null 2>&1 || docker pull -q "$RUNNER" > /dev/null || { echo "cannot get image $RUNNER" >&2; exit 2; }

WORK=$(mktemp -d "${PREFLIGHT_TEST_DIR:-$here}/.work.XXXXXX")
cleanup() {
    ((KEEP)) && { echo "kept $WORK"; return; }
    # files created by containers may belong to another uid: remove them from a container
    docker run --rm --name "$PREFIX-clean-$$" --user 0 --cpus 0.5 --memory 64m --pull never --entrypoint /bin/sh \
        --mount "type=bind,src=$WORK,dst=/w" "$IMAGE" -c 'rm -rf /w/* /w/.[!.]* 2>/dev/null; true' > /dev/null 2>&1
    rm -rf "$WORK" 2> /dev/null
}
trap cleanup EXIT

# fast probes for the tests
export PF_FSYNC_SAMPLES=30 PF_FSYNC_BUDGET=4 PF_CHECK_TIMEOUT=60 PF_CONTAINER_PREFIX="$PREFIX"

PASSED=0; FAILED=0; SKIPPED=0
OUT=""; RC=0

ok() { PASSED=$((PASSED + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAILED=$((FAILED + 1)); printf '  FAIL  %s\n' "$1"; [[ -n ${2:-} ]] && printf '        %s\n' "$2"; }
skip() { SKIPPED=$((SKIPPED + 1)); printf '  skip  %s\n' "$1"; }

# status_of ID [ROLE]: first status printed for the check
status_of() {
    local id=$1 role=${2:-}
    awk -v id="$id" -v role="$role" '$2 == id && (role == "" || $3 == role) { print $1; exit }' <<< "$OUT"
}
expect() { # expect ID STATUS [ROLE] [label]
    local got
    got=$(status_of "$1" "${3:-}")
    if [[ $got == "$2" ]]; then ok "${4:-$1 is $2}"; else bad "${4:-$1 expected $2}" "got '${got:-nothing}'"; fi
}
expect_rc() { if [[ $RC == "$1" ]]; then ok "${2:-exit code $1}"; else bad "${2:-exit code $1}" "got $RC"; fi; }
expect_text() { if grep -q -- "$1" <<< "$OUT"; then ok "${2:-output has: $1}"; else bad "${2:-output has: $1}"; fi; }

# run_host ARGS: preflight on this host
run_host() { OUT=$(bash "$pf" --no-color "$@" 2>&1); RC=$?; }
# run_runner DOCKER_ARGS -- PREFLIGHT_ARGS: preflight inside a runner container (bash, coreutils, root)
run_runner() {
    local dargs=()
    while (($#)) && [[ $1 != -- ]]; do dargs+=("$1"); shift; done
    shift
    PF_SEQ=$((${PF_SEQ:-0} + 1))
    OUT=$(docker run --rm --name "$PREFIX-run-$$-$PF_SEQ" --pull never --cpus 1 --memory 256m --pids-limit 256 --network bridge \
        -e PF_FSYNC_SAMPLES -e PF_FSYNC_BUDGET -e PF_CHECK_TIMEOUT -e PF_MIN_FREE_BYTES -e PF_SPACE_WARN_PCT \
        --mount "type=bind,src=$tool,dst=/tool,readonly" "${dargs[@]}" "$RUNNER" bash -c '
            command -v setfattr > /dev/null 2>&1 || { apt-get update -qq > /dev/null 2>&1 && apt-get install -y -qq --no-install-recommends attr > /dev/null 2>&1; } || true
            exec bash /tool/preflight.sh --no-color "$@"' preflight-runner "$@" 2>&1)
    RC=$?
}
# chown a host directory to the server's uid using the server image (works without root on the host)
own10001() {
    docker run --rm --name "$PREFIX-chown-$$-$RANDOM" --pull never --cpus 0.5 --memory 64m --user 0 --entrypoint chown \
        --mount "type=bind,src=$1,dst=/d" "$IMAGE" 10001:10001 /d
}

want() { [[ -z $ONLY || $ONLY == "$1" ]]; }

echo "preflight self-test: image $IMAGE, runner $RUNNER, work dir $WORK"

# ---------------------------------------------------------------- usage and safety
if want usage; then
    echo "usage and path safety"
    run_host; expect_rc 2 "no arguments: exit 2"
    run_host --data /; expect_rc 2 "refuses /"
    run_host --data "$HOME"; expect_rc 2 "refuses the home directory"
    run_host --data /etc; expect_rc 2 "refuses /etc"
    : > "$WORK/afile"
    run_host --data "$WORK/afile"; expect_rc 2 "refuses a file"
    run_host --data "$WORK/missing"; expect_rc 2 "refuses a missing path"
    run_host --bogus; expect_rc 2 "unknown flag: exit 2"
    run_host --probe nonsense --host; expect_rc 2 "bad --probe value: exit 2"
fi

# ---------------------------------------------------------------- ownership as uid 10001
if want ownership; then
    echo "ownership and writability as uid 10001 (probe in the server image)"
    mkdir -p "$WORK/own-good" "$WORK/own-bad"
    chmod 0750 "$WORK/own-good"
    own10001 "$WORK/own-good"
    run_host --data "$WORK/own-good" --image "$IMAGE" --probe container
    expect ACC-WRITE PASS data "directory owned by 10001: write, rename, delete work"
    expect ACC-OWNER PASS data "owner and mode as expected"
    expect DUR-FSYNC-FILE PASS data "fsync series ran as uid 10001"
    run_host --data "$WORK/own-bad" --image "$IMAGE" --probe container
    expect ACC-WRITE FAIL data "directory owned by another uid: write refused"
    expect_rc 1 "exit code 1 on FAIL"
    expect DUR-FSYNC-FILE SKIP data "heavy probes are skipped when the directory is not writable"
    # world-writable is a warning, not a pass
    mkdir -p "$WORK/own-world"; chmod 0777 "$WORK/own-world"
    run_host --data "$WORK/own-world" --image "$IMAGE" --probe container
    expect ACC-WRITE PASS data "world-writable directory is writable"
    expect ACC-OWNER WARN data "world-writable directory is flagged"
    # a fresh named volume mounted at /data works; the same kind of volume below /data is root-owned
    vol="$PREFIX-vol-$$"
    docker volume create "$vol" > /dev/null
    run_host --volume "$vol" --image "$IMAGE"
    expect ACC-WRITE PASS data "fresh named volume at /data works"
    vol2="$PREFIX-vol2-$$"
    docker volume create "$vol2" > /dev/null
    run_host --volume "$vol2=/data/rustfs0" --image "$IMAGE"
    expect ACC-WRITE FAIL data "named volume mounted at /data/rustfs0 is not writable"
    docker volume rm "$vol" "$vol2" > /dev/null 2>&1
fi

# ---------------------------------------------------------------- filesystems in a runner container
if want runner-fs; then
    echo "filesystem conditions inside a runner container"
    mkdir -p "$WORK/ro"
    run_runner --tmpfs /t/mem:rw,size=64m -- --data /t/mem --probe host
    expect DUR-FSTYPE FAIL data "data on tmpfs"
    run_runner -- --data /usr --probe host
    expect_rc 2 "refuses a system directory inside the runner"
    run_runner --mount "type=bind,src=$WORK/ro,dst=/t/ro,readonly" -- --data /t/ro --probe host
    expect ACC-MOUNTFLAGS FAIL data "read-only bind mount is a failure for data"
    expect ACC-WRITE FAIL data "write to the read-only mount fails"
    run_runner --mount "type=bind,src=$WORK/ro,dst=/t/ro,readonly" -- --shared-read /t/ro --probe host
    expect ACC-MOUNTFLAGS PASS shared-read "read-only is expected for shared-read"
fi

if want overlay; then
    echo "overlayfs data directory"
    # a directory in the runner's writable layer: create it in the same container, then run the tool
    OUT=$(docker run --rm --name "$PREFIX-ovl-$$" --pull never --cpus 1 --memory 256m --pids-limit 256 \
        -e PF_FSYNC_SAMPLES -e PF_FSYNC_BUDGET --mount "type=bind,src=$tool,dst=/tool,readonly" "$RUNNER" bash -c \
        'mkdir -p /srv/pfdata && exec bash /tool/preflight.sh --no-color --data /srv/pfdata --probe host' 2>&1)
    RC=$?
    expect DUR-FSTYPE FAIL data "data in the container layer (overlay)"
    expect_text "overlay" "reports the filesystem type overlay"
fi

if want space; then
    echo "space and inode thresholds on small tmpfs mounts"
    export PF_MIN_FREE_BYTES=1000
    # 8 MiB tmpfs: fill to 50%, 90%, 96%
    for pct in 50:PASS 90:WARN 96:FAIL; do
        fill=${pct%%:*}; want_st=${pct##*:}
        # the filling has to happen in the same container as the check
        OUT=$(docker run --rm --name "$PREFIX-space-$$-$fill" --pull never --cpus 1 --memory 256m --pids-limit 256 \
            -e PF_FSYNC_SAMPLES -e PF_FSYNC_BUDGET -e PF_MIN_FREE_BYTES --tmpfs /t/small:rw,size=8m \
            --mount "type=bind,src=$tool,dst=/tool,readonly" "$RUNNER" bash -c \
            "dd if=/dev/zero of=/t/small/fill bs=1k count=\$((8192 * $fill / 100)) 2>/dev/null; exec bash /tool/preflight.sh --no-color --data /t/small --probe host" 2>&1)
        RC=$?
        expect ACC-SPACE "$want_st" data "tmpfs ${fill}% full: ACC-SPACE $want_st"
    done
    # inodes: tmpfs with 1000 inodes
    for pct in 50:PASS 90:WARN 97:FAIL; do
        fill=${pct%%:*}; want_st=${pct##*:}
        OUT=$(docker run --rm --name "$PREFIX-ino-$$-$fill" --pull never --cpus 1 --memory 256m --pids-limit 256 \
            -e PF_FSYNC_SAMPLES -e PF_FSYNC_BUDGET -e PF_MIN_FREE_BYTES --tmpfs /t/small:rw,size=64m,nr_inodes=1000 \
            --mount "type=bind,src=$tool,dst=/tool,readonly" "$RUNNER" bash -c \
            "cd /t/small; for i in \$(seq 1 \$((1000 * $fill / 100 - 1))); do : > f\$i; done; exec bash /tool/preflight.sh --no-color --data /t/small --probe host" 2>&1)
        RC=$?
        expect ACC-INODES "$want_st" data "tmpfs ${fill}% of inodes used: ACC-INODES $want_st"
    done
    unset PF_MIN_FREE_BYTES
fi

# ---------------------------------------------------------------- probe directory swapped for a symlink
if want symlink; then
    echo "probe directory swapped for a symlink (root probing directories other users can change)"
    # PREFLIGHT_TEST_FSPROBE can point at another copy of fsprobe.sh (to show an old version failing)
    fp=/tool/lib/fsprobe.sh
    altmount=(--mount "type=bind,src=$tool,dst=/tool,readonly")
    if [[ -n ${PREFLIGHT_TEST_FSPROBE:-} ]]; then
        fp=/alt/fsprobe.sh
        altmount+=(--mount "type=bind,src=$PREFLIGHT_TEST_FSPROBE,dst=/alt/fsprobe.sh,readonly")
    fi
    OUT=$(docker run --rm --name "$PREFIX-symlink-$$" --pull never --cpus 1 --memory 256m --pids-limit 256 --network none \
        -e FP="$fp" "${altmount[@]}" "$RUNNER" bash -c '
        mkdir -p /t/victim /t/out; echo keep > /t/victim/keep; chmod 1777 /t/out
        hook() { printf "#!/bin/sh\nid -u > /t/out/uid-%s\nmv \"\$1\" \"\$1.moved\"\nln -s /t/victim \"\$1\"\n" "$1" > /t/hook-$1.sh; chmod 0755 /t/hook-$1.sh; }
        # A: directory owned by the service user, hook swaps the probe directory
        mkdir /t/own; chown 10001:10001 /t/own; chmod 0755 /t/own; hook A
        for sub in access fsync ts names; do
            FSPROBE_TEST_HOOK=/t/hook-A.sh sh $FP $sub /t/own > /t/out/A-$sub.txt 2>&1; echo "rcA-$sub=$?"
            rm -rf /t/own/.preflight-probe.*
        done
        echo "victimA=$(ls -A /t/victim | tr "\n" " ")"
        # B: the same directory, a live attacker (the owner) swapping any probe directory it sees
        setpriv --reuid=10001 --regid=10001 --clear-groups sh -c "
            end=\$((\$(date +%s) + 40))
            while [ \$(date +%s) -lt \$end ]; do
                for d in /t/own/.preflight-probe.*; do
                    if [ -d \"\$d\" ] && [ ! -L \"\$d\" ]; then mv \"\$d\" \"\$d.moved\" && ln -s /t/victim \"\$d\" && exit; fi
                done
            done" &
        atk=$!
        sh $FP fsync /t/own 60 3 > /t/out/B.txt 2>&1; echo "rcB=$?"
        kill $atk 2>/dev/null; wait $atk 2>/dev/null
        echo "victimB=$(ls -A /t/victim | tr "\n" " ")"
        # C: root-owned and world-writable without sticky bit
        mkdir /t/open; chmod 0777 /t/open; hook C
        FSPROBE_TEST_HOOK=/t/hook-C.sh sh $FP access /t/open > /t/out/C.txt 2>&1; echo "rcC=$?"
        echo "victimC=$(ls -A /t/victim | tr "\n" " ")"; echo "leftC=$(ls -A /t/open | tr "\n" " ")"
        # D: root-owned 0755 below a parent that a non-root user owns
        mkdir -p /t/up; chown 10001:10001 /t/up; mkdir /t/up/dir; chmod 0755 /t/up/dir
        sh $FP access /t/up/dir > /t/out/D.txt 2>&1; echo "rcD=$?"
        echo "leftD=$(ls -A /t/up/dir | tr "\n" " ")"
        echo "victimD=$(ls -A /t/victim | tr "\n" " ")"
        # E: root-owned 0755 below root-owned directories: probed as root, no refusal
        mkdir -p /t/safe/dir; chmod 0755 /t/safe/dir
        sh $FP access /t/safe/dir > /t/out/E.txt 2>&1; echo "rcE=$?"
        echo "uidE=$(grep access.uid= /t/out/E.txt)"
        # F: world-writable with the sticky bit (like /tmp) is safe
        mkdir -p /t/sticky/dir; chmod 1777 /t/sticky/dir
        sh $FP access /t/sticky/dir > /t/out/F.txt 2>&1; echo "rcF=$?"; echo "uidF=$(grep access.uid= /t/out/F.txt)"
        # G: without setpriv the owner case is refused
        FSPROBE_TEST_NO_SETPRIV=1 sh $FP access /t/own > /t/out/G.txt 2>&1; echo "rcG=$?"
        for f in A-access C D G; do echo "msg-$f=$(tr "\n" " " < /t/out/$f.txt | cut -c1-200)"; done
        echo "uidA=$(cat /t/out/uid-A 2>/dev/null)"; echo "uidC=$(cat /t/out/uid-C 2>/dev/null)"' 2>&1)
    RC=$?
    for sub in access fsync ts names; do
        if grep -q "^rcA-$sub=3" <<< "$OUT"; then ok "A $sub: stopped when the probe directory was replaced"; else bad "A $sub: stopped on replacement" "$(grep "rcA-$sub" <<< "$OUT")"; fi
    done
    for v in A B C D; do
        if grep -q "^victim$v=keep $" <<< "$OUT"; then ok "$v: nothing was written to or deleted from the symlink target"; else bad "$v: symlink target changed" "$(grep "^victim$v=" <<< "$OUT")"; fi
    done
    if grep -q "^uidA=10001$" <<< "$OUT"; then ok "A: the probe ran as the directory owner, not root"; else bad "A: probe user" "$(grep '^uidA' <<< "$OUT")"; fi
    if grep -q "^rcC=3" <<< "$OUT" && grep -q "^leftC=$" <<< "$OUT" && ! grep -q "^uidC=." <<< "$OUT" && grep -q "^msg-C=.*refusing" <<< "$OUT"; then ok "C: root-owned 0777 directory without sticky bit is refused, nothing created, hook not run"; else bad "C: world-writable root directory" "$(grep -E '^(uidC|rcC|leftC|msg-C)' <<< "$OUT" | tr '\n' ' ')"; fi
    if grep -q "^rcD=3" <<< "$OUT" && grep -q "^leftD=$" <<< "$OUT" && grep -q "refusing" <<< "$OUT"; then ok "D: root-owned directory under a user-owned parent is refused and nothing is created"; else bad "D: user-owned ancestor" "$(grep -E '^(rcD|leftD)' <<< "$OUT" | tr '\n' ' ')"; fi
    if grep -q "^rcE=0" <<< "$OUT" && grep -q "^uidE=access.uid=0" <<< "$OUT"; then ok "E: a safe root-owned directory is still probed as root"; else bad "E: safe directory" "$(grep -E '^(rcE|uidE)' <<< "$OUT" | tr '\n' ' ')"; fi
    if grep -q "^rcF=0" <<< "$OUT" && grep -q "^uidF=access.uid=0" <<< "$OUT"; then ok "F: sticky world-writable directory is probed as root"; else bad "F: sticky directory" "$(grep -E '^(rcF|uidF)' <<< "$OUT" | tr '\n' ' ')"; fi
    if grep -q "^rcG=3" <<< "$OUT" && grep -q "setpriv is not available" <<< "$OUT"; then ok "G: refuses root probing a foreign directory when setpriv is missing"; else bad "G: refusal without setpriv"; fi
    expect_text "probe directory was replaced" "reports the replacement"
fi

# ---------------------------------------------------------------- same device
if want same-device; then
    echo "drive paths on one device"
    mkdir -p "$WORK/dev/d1" "$WORK/dev/d2" "$WORK/dev/d3" "$WORK/dev/d4"
    for d in d1 d2 d3 d4; do chmod 0750 "$WORK/dev/$d"; own10001 "$WORK/dev/$d"; done
    args=(--image "$IMAGE" --probe container --group n0)
    for d in d1 d2 d3 d4; do args+=(--data "$WORK/dev/$d"); done
    run_host "${args[@]}"
    expect DEV-SHARED FAIL data "four drive paths on one device: refused"
    run_host "${args[@]}" --bypass-disk-check
    expect DEV-SHARED WARN data "same, with the demo bypass: warning"
    expect_text "single-host demo" "says which mode it is safe for"
    run_host --image "$IMAGE" --probe container --group n0 --data "$WORK/dev/d1" --data "$WORK/dev/d1"
    expect DEV-SHARED FAIL data "the same directory twice"
    # two separate tmpfs mounts have different device numbers
    OUT=$(docker run --rm --name "$PREFIX-dev-$$" --pull never --cpus 1 --memory 256m --pids-limit 256 -e PF_FSYNC_SAMPLES -e PF_FSYNC_BUDGET \
        --tmpfs /t/a:rw,size=16m --tmpfs /t/b:rw,size=16m --mount "type=bind,src=$tool,dst=/tool,readonly" "$RUNNER" \
        bash /tool/preflight.sh --no-color --probe host --group g --data /t/a --data /t/b 2>&1)
    RC=$?
    expect DEV-SHARED PASS data "two tmpfs mounts have different devices"
fi

# ---------------------------------------------------------------- names, timestamps, xattr
if want fs-measure; then
    echo "name limits, timestamps and xattrs on a scratch directory"
    mkdir -p "$WORK/m"
    run_host --backup-target "$WORK/m" --probe host
    expect NAME-MAXLEN PASS backup-target "255-byte names work, 256 bytes refused"
    expect_text "256 bytes refused" "reports the 256-byte segment refusal"
    expect NAME-CASE PASS backup-target "case-sensitive filesystem"
    s=$(status_of XATTR-BASIC backup-target)
    case $s in
        PASS) ok "xattr set/get/list work" ;;
        SKIP) skip "xattr: no setfattr or python3 on this host" ;;
        *) bad "xattr on the scratch filesystem" "got $s" ;;
    esac
    for id in TS-GRANULARITY TS-INODE-REUSE; do
        s=$(status_of "$id" backup-target)
        if [[ $s == PASS || $s == WARN ]]; then ok "$id measured ($s)"; else bad "$id measured" "got '${s:-nothing}'"; fi
    done
    if [[ -n ${PREFLIGHT_TEST_NOXATTR_DIR:-} ]]; then
        run_host --backup-target "$PREFLIGHT_TEST_NOXATTR_DIR" --probe host
        expect XATTR-BASIC FAIL backup-target "filesystem without user xattrs"
    else
        skip "filesystem without user xattrs (set PREFLIGHT_TEST_NOXATTR_DIR)"
    fi
fi

# ---------------------------------------------------------------- shared-read
if want shared; then
    echo "shared-read role"
    mkdir -p "$WORK/shr"; chmod 0755 "$WORK/shr"
    run_host --shared-read "$WORK/shr" --image "$IMAGE" --probe container --replica-image rustfs/rustfs:1.0.7
    expect SHR-IMAGE FAIL shared-read "1.0.7 replica image is refused"
    expect ACC-READ PASS shared-read "replica uid can list the directory"
    run_host --shared-read "$WORK/shr" --image "$IMAGE" --probe container --replica-image rustfs/rustfs:1.0.4
    expect SHR-IMAGE PASS shared-read "1.0.4 replica image is accepted"
fi

# ---------------------------------------------------------------- secrets
if want secrets; then
    echo "secret files"
    mkdir -p "$WORK/sec"; chmod 0700 "$WORK/sec"
    : > "$WORK/sec/ok"; chmod 0600 "$WORK/sec/ok"
    : > "$WORK/sec/grp"; chmod 0640 "$WORK/sec/grp"
    : > "$WORK/sec/world"; chmod 0644 "$WORK/sec/world"
    mkdir -p "$WORK/open"; chmod 0755 "$WORK/open"
    : > "$WORK/open/world"; chmod 0644 "$WORK/open/world"
    : > "$WORK/sec/ww"; chmod 0666 "$WORK/sec/ww"
    run_host --secret "$WORK/sec/ok"
    s=$(status_of SEC-FILE secrets)
    if [[ $s == PASS ]] || { [[ $s == WARN ]] && grep -q "other member" <<< "$OUT"; }; then ok "mode 0600 (group shared with others is flagged separately)"; else bad "mode 0600" "got $s"; fi
    run_host --secret "$WORK/sec/grp"
    expect SEC-FILE WARN secrets "group-readable"
    run_host --secret "$WORK/sec/world"
    expect SEC-FILE WARN secrets "world-readable but inside a 0700 directory"
    run_host --secret "$WORK/open/world"
    blocked=0; d=$(dirname "$WORK/open/world")
    while [[ $d != / ]]; do (( ($(stat -c %a "$d") & 1) == 0 )) && blocked=1; d=$(dirname "$d"); done
    if ((blocked)); then skip "world-readable in an open directory (a parent of the scratch directory blocks others)"
    else expect SEC-FILE FAIL secrets "world-readable in an open directory"; fi
    run_host --secret "$WORK/sec/ww"
    expect SEC-FILE FAIL secrets "world-writable"
    run_host --container-secret "$WORK/sec/ok"
    expect SEC-FILE FAIL secrets "0600 file owned by the operator is not readable by uid 10001"
fi

# ---------------------------------------------------------------- backup verification mode
if want backup-env; then
    echo "backup verification mode"
    for v in download hash none; do printf 'DST_TYPE=s3\nVERIFY=%s\n' "$v" > "$WORK/b-$v.env"; done
    printf 'DST_TYPE=s3\n' > "$WORK/b-unset.env"
    chmod 0600 "$WORK"/b-*.env
    run_host --backup-env "$WORK/b-download.env"; expect BKP-VERIFY PASS backup-target "VERIFY=download"
    run_host --backup-env "$WORK/b-hash.env"; expect BKP-VERIFY WARN backup-target "VERIFY=hash"
    expect_text "multipart" "names the multipart consequence"
    run_host --backup-env "$WORK/b-none.env"; expect BKP-VERIFY WARN backup-target "VERIFY=none"
    run_host --backup-env "$WORK/b-unset.env"; expect BKP-VERIFY WARN backup-target "VERIFY unset defaults to hash"
    run_host --backup-env "$WORK/b-hash.env" --strict; expect_rc 1 "--strict turns the warning into exit 1"
    run_host --backup-env "$WORK/b-download.env" --strict
    if grep -q "other member" <<< "$OUT"; then skip "--strict pass (the primary group is shared with other users here)"; else expect_rc 0 "--strict passes when nothing warns"; fi
fi

# ---------------------------------------------------------------- host conditions
if want host; then
    echo "host conditions"
    run_host --host --image "$IMAGE" --nofile 1024:1024 --pids-limit 100
    expect HOST-NOFILE WARN host "nofile 1024"
    expect HOST-PIDS FAIL host "pids limit 100"
    run_host --host --image "$IMAGE" --nofile 65536:65536 --pids-limit 2048
    expect HOST-NOFILE PASS host "nofile 65536"
    expect HOST-PIDS PASS host "pids limit 2048"
    s=$(status_of HOST-APPARMOR host)
    if [[ $s == FAIL ]]; then
        ok "stock AppArmor profile blocks unix sockets here (HOST-APPARMOR FAIL)"
        if [[ -n ${PREFLIGHT_TEST_APPARMOR:-} ]]; then
            run_host --host --image "$IMAGE" --apparmor "$PREFLIGHT_TEST_APPARMOR"
            expect HOST-APPARMOR PASS host "project profile $PREFLIGHT_TEST_APPARMOR passes"
        else
            skip "project AppArmor profile (set PREFLIGHT_TEST_APPARMOR)"
        fi
    elif [[ $s == PASS ]]; then
        ok "stock AppArmor profile lets the server start here (HOST-APPARMOR PASS)"
    else
        skip "AppArmor not enabled on this host (HOST-APPARMOR ${s:-missing})"
    fi
    # a busy port
    python3 -c 'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",18999)); s.listen(); time.sleep(20)' &
    sp=$!
    sleep 1
    run_host --host --image "$IMAGE" --ports 18999,18998
    expect HOST-PORTS FAIL host "port in use"
    kill "$sp" 2> /dev/null; wait "$sp" 2> /dev/null
    run_host --host --image "$IMAGE" --ports 18997,18998
    expect HOST-PORTS PASS host "ports free"
fi

# ---------------------------------------------------------------- output formats
if want formats; then
    echo "output formats"
    mkdir -p "$WORK/fmt"
    run_host --backup-target "$WORK/fmt" --probe host --prom "$WORK/out.prom" --quiet
    if [[ -s $WORK/out.prom ]] && grep -q '^rustfs_preflight_check_status{check="DUR-FSTYPE",role="backup-target"' "$WORK/out.prom"; then ok "prom file written with check status"; else bad "prom file"; fi
    for m in rustfs_preflight_last_run_timestamp_seconds rustfs_preflight_fsync_seconds rustfs_preflight_filesystem_free_ratio rustfs_preflight_inodes_free_ratio rustfs_preflight_timestamp_granularity_seconds rustfs_preflight_filesystem_info; do
        grep -q "^$m" "$WORK/out.prom" && ok "metric $m present" || bad "metric $m missing"
    done
    if ls "$WORK"/.preflight-prom.* > /dev/null 2>&1; then bad "temporary prom file left behind"; else ok "no temporary prom file left (atomic rename)"; fi
    if command -v promtool > /dev/null 2>&1; then
        if promtool check metrics < "$WORK/out.prom" > /dev/null 2>&1; then ok "promtool check metrics accepts the file"; else bad "promtool check metrics"; fi
    fi
    OUT=$(bash "$pf" --backup-target "$WORK/fmt" --probe host --json 2> /dev/null); RC=$?
    if command -v jq > /dev/null 2>&1; then
        if jq -e '.checks | length > 0' <<< "$OUT" > /dev/null 2>&1; then ok "--json is valid JSON with checks"; else bad "--json is not valid JSON"; fi
    else
        python3 -c 'import json,sys; json.load(sys.stdin)' <<< "$OUT" 2> /dev/null && ok "--json is valid JSON" || bad "--json invalid"
    fi
    # nothing is left behind in the probed directory
    left=$(find "$WORK/fmt" -mindepth 1 | head -n 3)
    if [[ -z $left ]]; then ok "probe directory removed itself"; else bad "files left behind" "$left"; fi
fi

# ---------------------------------------------------------------- alert rules
if want alerts; then
    echo "alert rules"
    obs="$tool/../../deploy/observability/preflight/tests/run.sh"
    if [[ -x $obs ]]; then
        if o=$("$obs" 2>&1); then ok "promtool check and unit tests"; else bad "alert rule tests" "$(tail -5 <<< "$o")"; fi
    else
        skip "alert rule tests not found"
    fi
fi

# ---------------------------------------------------------------- gate (optional, starts the layer's stack)
if want gate && [[ ${PREFLIGHT_TEST_GATE:-0} == 1 ]]; then
    echo "gate with the distributed stack"
    "$here/gate-test.sh" "$IMAGE" "$WORK" && ok "gate end to end" || bad "gate end to end"
elif want gate; then
    skip "gate end to end (set PREFLIGHT_TEST_GATE=1; starts containers)"
fi

echo
echo "passed $PASSED, failed $FAILED, skipped $SKIPPED"
((FAILED == 0))
