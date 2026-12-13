#!/usr/bin/env bash
# Upgrade and rollback test for the single-node consumer stack, with data in place.
#
#   upgrade-test.sh
#
# Steps (each prints PASS, FAIL, OBS or SKIP lines; the last line is the verdict):
#   1  start the old image, init, write data set A (default 2,000 objects, 20 KB to 25 MB, user metadata "tipo"),
#      record the SHA-256 of each, run acceptance.sh as the baseline
#   2  copy the data volume while the node is stopped (the backup of the upgrade procedure)
#   3  upgrade: change the image to the one the profile pins, "up -d", init, acceptance.sh, verify A, write set B
#   4  roll back in place: put the old image back with the data in place. Records whether the node starts, whether
#      A and B (written by the newer version) read back, writes set C, then returns to the new image and verifies all
#   5  restore path: stop, restore the copy from step 2 into a fresh volume, start the old image, verify A
#      (UPG_RESTORE=auto runs it only when step 4 was not clean, always runs it, never skips it)
#   6  forward check to a newer image (UPG_NEWER_IMAGE, optional): upgrade, init, acceptance.sh, verify all
#
# Needs Docker with Compose 2.24 or later, run as root (the root credentials are handed to the test tools), and the
# images already on the host (tools run with --pull never). Everything it creates starts with the project name and is
# removed at the end. Evidence (logs, results.txt) goes to UPG_EVIDENCE.
#
# Environment (all optional):
#   UPG_PROJECT      project name and prefix of every container, volume and network (default rustfsha-nt-upg)
#   UPG_OLD_IMAGE    image to start on (default: the 1.0.6 digest)
#   UPG_NEW_IMAGE    image to upgrade to (default: empty, which means the digest the profile pins in compose.single.yaml)
#   UPG_NEWER_IMAGE  image for the forward check; empty skips it
#   UPG_COUNT        objects in set A (default 2000); set B is a seventh of it, set C a twentieth
#   UPG_WORKDIR      scratch directory with the secrets and manifests (default /tmp/<project>-work), removed at the end
#   UPG_EVIDENCE     where logs and results.txt go (default <workdir>/evidence); not removed
#   UPG_RESTORE      auto, always or never (default auto)
#   UPG_ACCEPTANCE   1 to run acceptance.sh at each stage (default 1)
#   UPG_KEEP         1 to keep the stack, volumes and workdir at the end (default 0)
#   UPG_THREADS      parallel requests of the data set tool (default 4)
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
need docker

proj=${UPG_PROJECT:-rustfsha-nt-upg}
old_image=${UPG_OLD_IMAGE:-rustfs/rustfs:1.0.6@sha256:ee717072290bec9b11abfc0365f8310b00df1cd9b3639943edae47bdef05044a}
new_image=${UPG_NEW_IMAGE:-}
newer_image=${UPG_NEWER_IMAGE:-}
count=${UPG_COUNT:-2000}
count_b=$((count / 7))
count_c=$((count / 20))
work=${UPG_WORKDIR:-/tmp/$proj-work}
evidence=${UPG_EVIDENCE:-$work/evidence}
restore_mode=${UPG_RESTORE:-auto}
run_acc=${UPG_ACCEPTANCE:-1}
keep=${UPG_KEEP:-0}
threads=${UPG_THREADS:-4}
bucket=app-data
net=$proj-net
node=$proj-rustfs-1
vol=$proj-data
backup_vol=$proj-backup
secrets=$work/secrets
datadir=$work/data
export CONSUMER_PROJECT=$proj CONSUMER_NETWORK=$net CONSUMER_BUCKET=$bucket CONSUMER_SECRETS_DIR=$secrets
export CONSUMER_SDK_VOLUME=${CONSUMER_SDK_VOLUME:-$proj-sdk-modules}

[ "$(id -u)" -eq 0 ] || die "run as root: the test tools read root-owned credential copies"
case $proj in rustfsha-nt-*) ;; *) die "UPG_PROJECT must start with rustfsha-nt-" ;; esac

mkdir -p "$work" "$evidence"
chmod 700 "$work"
results=$evidence/results.txt
: > "$results"
failures=0

res() { # res <PASS|FAIL|OBS|SKIP> <id> <detail>
    [ "$1" != FAIL ] || failures=$((failures + 1))
    echo "$1 $2${3:+ :: $3}" | tee -a "$results"
}

files=(-f compose.single.yaml)
if grep -q rustfs-hardening-default /sys/kernel/security/apparmor/profiles 2> /dev/null; then files+=(-f compose.single.apparmor.yaml); fi
dc() { (cd "$CONSUMER_COMPOSE_DIR" && docker compose "${files[@]}" "$@"); }

cleanup() {
    [ "$keep" = 1 ] && return 0
    dc down -v --remove-orphans > /dev/null 2>&1
    docker volume rm "$backup_vol" "$CONSUMER_SDK_VOLUME" > /dev/null 2>&1
    rm -rf "$work/secrets" "$work/data"
    rmdir "$work" > /dev/null 2>&1 || true
}
trap cleanup EXIT

wait_healthy() { # wait_healthy <seconds>: prints the seconds it took, returns 1 on timeout
    local t0=$SECONDS st
    while [ $((SECONDS - t0)) -lt "$1" ]; do
        st=$(docker inspect -f '{{.State.Health.Status}}' "$node" 2> /dev/null || echo none)
        if [ "$st" = healthy ]; then echo $((SECONDS - t0)); return 0; fi
        sleep 1
    done
    echo "$1"
    return 1
}

run_init() { # run_init <label>
    dc run --rm init > "$evidence/init-$1.log" 2>&1
    local rc=$?
    if [ "$rc" -eq 0 ]; then res PASS "init.$1" "$(tail -n 1 "$evidence/init-$1.log" | cut -c1-120)"; else res FAIL "init.$1" "exit $rc"; fi
    return "$rc"
}

ds() { # ds <args...>: the data set tool, as the restricted user, on the storage network
    PY_ENV=(-e "S3_ENDPOINT=http://rustfs:9000" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env -e "THREADS=$threads")
    PY_DOCKER_OPTS=(-v "$secrets/app.env:/s/app.env:ro" -v "$datadir:/w")
    run_py "$net" "$here/py/dataset.py" "$@"
}

put_set() { # put_set <label> <count> <prefix>
    ds put "/w/manifest-$1.txt" "$2" "$3" "nt-upg" > "$evidence/put-$1.log" 2>&1
    local rc=$?
    if [ "$rc" -eq 0 ]; then res PASS "write.$1" "$(grep '^put ' "$evidence/put-$1.log" | cut -c1-140)"; else res FAIL "write.$1" "$(grep -m2 -E '^(FAIL|RESULT)' "$evidence/put-$1.log" | tr '\n' ' ')"; fi
    return "$rc"
}

verify_sets() { # verify_sets <stage> <label>...
    local stage=$1 mf=() l
    shift
    for l in "$@"; do mf+=("/w/manifest-$l.txt"); done
    ds verify "${mf[@]}" > "$evidence/verify-$stage.log" 2>&1
    local rc=$?
    if [ "$rc" -eq 0 ]; then res PASS "verify.$stage" "$(grep '^verify ' "$evidence/verify-$stage.log" | cut -c1-140)"; else
        res FAIL "verify.$stage" "$(grep '^verify ' "$evidence/verify-$stage.log" | cut -c1-120) $(grep -m2 '^FAIL' "$evidence/verify-$stage.log" | tr '\n' ' ' | cut -c1-200)"
    fi
    return "$rc"
}

acceptance() { # acceptance <label>
    [ "$run_acc" = 1 ] || { res SKIP "acceptance.$1" "UPG_ACCEPTANCE=0"; return 0; }
    ACC_ENDPOINT=http://rustfs:9000 ACC_BUCKET=$bucket ACC_CREDS=$secrets/app.env ACC_ROOT_CREDS=$secrets/root.env \
        ACC_NETWORK=$net ACC_NODES=$node ACC_VOLUMES=$vol ACC_ERASURE_OVERWRITE=0 ACC_WORKDIR=$evidence/acc-$1 \
        bash "$here/acceptance.sh" > "$evidence/acceptance-$1.log" 2>&1
    local rc=$?
    local last
    last=$(tail -n 1 "$evidence/acceptance-$1.log")
    if [ "$rc" -eq 0 ]; then res PASS "acceptance.$1" "$last"; else res FAIL "acceptance.$1" "$last; $(grep -m3 '^FAIL' "$evidence/acceptance-$1.log" | tr '\n' ' ' | cut -c1-240)"; fi
    return "$rc"
}

durability_line() { # durability_line <label>: the start-up durability line of the current container, as observation
    docker logs "$node" > "$evidence/node-$1.log" 2>&1
    local l
    l=$(grep -m1 -i 'durability' "$evidence/node-$1.log" | cut -c1-200)
    res OBS "durability-line.$1" "${l:-none in the log}"
    if grep -q 'non_strict_mode_configured' "$evidence/node-$1.log"; then res FAIL "durability-strict.$1" "non_strict_mode_configured is in the log"; fi
}

image_id() { docker inspect -f '{{.Image}}' "$node" 2> /dev/null | cut -c1-19; }

set_image() { # set_image <image or empty>: empty means the digest in the compose file
    if [ -n "$1" ]; then export CONSUMER_RUSTFS_IMAGE=$1; else unset CONSUMER_RUSTFS_IMAGE; fi
}

# ---- 0. prepare
echo "work=$work evidence=$evidence count=$count/$count_b/$count_c restore=$restore_mode" | tee -a "$results" > /dev/null
"$here/gen-secrets.sh" "$secrets" > /dev/null || die "gen-secrets failed"
shared_dir "$datadir"
docker image inspect "$old_image" > /dev/null 2>&1 || docker pull -q "$old_image" > /dev/null || die "cannot get $old_image"
sdk_prepare > "$evidence/sdk-prepare.log" 2>&1 || res FAIL prepare.sdk "$(tail -n 1 "$evidence/sdk-prepare.log")"

# ---- 1. old image
set_image "$old_image"
dc up -d > "$evidence/up-old.log" 2>&1 || { res FAIL start.old "compose up failed: $(tail -n 2 "$evidence/up-old.log" | tr '\n' ' ')"; exit 1; }
if t=$(wait_healthy 180); then res PASS start.old "healthy after ${t} s, image $(image_id)"; else res FAIL start.old "not healthy in ${t} s"; exit 1; fi
timeout 300 docker wait "$proj-init-1" > "$evidence/init-first-exit.txt" 2>&1
if [ "$(cat "$evidence/init-first-exit.txt")" = 0 ]; then res PASS init.old "init container exited 0"; else run_init old || exit 1; fi
durability_line old
put_set A "$count" nt-upg-a- || exit 1
verify_sets old-baseline A
acceptance old-baseline

# ---- 2. copy the volume (backup of the procedure)
dc stop rustfs > /dev/null 2>&1
docker volume create "$backup_vol" > /dev/null
t0=$SECONDS
if docker run --rm --pull never --name "$proj-copy" -v "$vol:/from:ro" -v "$backup_vol:/to" "$CONSUMER_PYTHON_IMAGE" sh -c 'cp -a /from/. /to/' > "$evidence/backup.log" 2>&1; then res PASS backup.copy "volume copied in $((SECONDS - t0)) s, $(docker run --rm --pull never --name "$proj-du" -v "$backup_vol:/b:ro" "$CONSUMER_PYTHON_IMAGE" sh -c 'du -sm /b | cut -f1') MB"; else res FAIL backup.copy "$(tail -n 1 "$evidence/backup.log")"; fi

# ---- 3. upgrade to the pinned image, data in place
set_image "$new_image"
t0=$SECONDS
dc up -d > "$evidence/up-new.log" 2>&1
if t=$(wait_healthy 180); then res PASS upgrade.start "restart to healthy $((SECONDS - t0)) s, image $(image_id)"; else res FAIL upgrade.start "not healthy in ${t} s"; fi
run_init new
durability_line new
verify_sets upgraded A
acceptance new
put_set B "$count_b" nt-upg-b- && verify_sets upgraded-AB A B

# ---- 4. roll back in place
set_image "$old_image"
t0=$SECONDS
dc up -d > "$evidence/up-rollback.log" 2>&1
rb_clean=1
if t=$(wait_healthy 120); then
    res OBS rollback.start "old image started with the data in place, healthy after $((SECONDS - t0)) s, image $(image_id)"
    docker logs "$node" > "$evidence/node-rollback.log" 2>&1
    res OBS rollback.log "$(grep -c -i -E 'error|panic|fatal' "$evidence/node-rollback.log") lines with error, panic or fatal; first: $(grep -m1 -i -E 'error|panic|fatal' "$evidence/node-rollback.log" | cut -c1-160)"
    run_init rollback || rb_clean=0
    verify_sets rollback-A A || rb_clean=0
    verify_sets rollback-B B || rb_clean=0
    if put_set C "$count_c" nt-upg-c-; then verify_sets rollback-ABC A B C || rb_clean=0; else rb_clean=0; fi
    acceptance rollback || rb_clean=0
else
    rb_clean=0
    st=$(docker inspect -f '{{.State.Status}} restarts={{.RestartCount}} exit={{.State.ExitCode}}' "$node" 2> /dev/null)
    res OBS rollback.start "old image did not become healthy in ${t} s ($st)"
    docker logs "$node" > "$evidence/node-rollback.log" 2>&1
    res OBS rollback.log "last line: $(tail -n 1 "$evidence/node-rollback.log" | cut -c1-200)"
fi
if [ "$rb_clean" = 1 ]; then res OBS rollback.inplace "SAFE: old image started, objects written by the newer image read back, new writes worked"; else res OBS rollback.inplace "NOT CLEAN: see the lines above"; fi

# back to the new image: everything written so far must still read back
set_image "$new_image"
dc up -d > "$evidence/up-again.log" 2>&1
if t=$(wait_healthy 180); then
    run_init again
    if [ -s "$datadir/manifest-C.txt" ]; then verify_sets after-roundtrip A B C; else verify_sets after-roundtrip A B; fi
else
    res FAIL roundtrip.start "new image not healthy again in ${t} s"
fi

restored=0
# ---- 5. restore path: the copy from step 2 into a fresh volume, old image
if [ "$restore_mode" = always ] || { [ "$restore_mode" = auto ] && [ "$rb_clean" != 1 ]; }; then
    dc down > /dev/null 2>&1
    docker volume rm "$vol" > /dev/null 2>&1
    docker volume create "$vol" > /dev/null
    restored=1
    if docker run --rm --pull never --name "$proj-restore" -v "$backup_vol:/from:ro" -v "$vol:/to" "$CONSUMER_PYTHON_IMAGE" sh -c 'cp -a /from/. /to/' > "$evidence/restore.log" 2>&1; then
        res PASS restore.copy "backup copied into a fresh volume"
    else
        res FAIL restore.copy "$(tail -n 1 "$evidence/restore.log")"
    fi
    set_image "$old_image"
    dc up -d > "$evidence/up-restore.log" 2>&1
    if t=$(wait_healthy 180); then
        res PASS restore.start "old image healthy after ${t} s on the restored volume"
        run_init restore
        verify_sets restored A
        acceptance restore
        # set B was written after the copy: it must be absent, not damaged
        ds verify /w/manifest-B.txt > "$evidence/verify-restored-B.log" 2>&1
        res OBS restore.B-after-copy "$(grep '^verify ' "$evidence/verify-restored-B.log" | cut -c1-140) (writes after the copy are lost unless copied out first)"
    else
        res FAIL restore.start "old image not healthy in ${t} s"
    fi
else
    res SKIP restore "UPG_RESTORE=$restore_mode and the in-place rollback was clean"
fi

# ---- 6. forward check
if [ -n "$newer_image" ]; then
    docker image inspect "$newer_image" > /dev/null 2>&1 || docker pull -q "$newer_image" > /dev/null 2>&1
    [ "$restored" != 1 ] || res OBS forward.base "stack is on the restored volume (sets B and C absent)"
    set_image "$newer_image"
    t0=$SECONDS
    dc up -d > "$evidence/up-newer.log" 2>&1
    if t=$(wait_healthy 180); then
        res PASS forward.start "restart to healthy $((SECONDS - t0)) s, image $(image_id)"
        run_init newer
        durability_line newer
        if [ "$restored" = 1 ]; then verify_sets newer A; elif [ -s "$datadir/manifest-C.txt" ]; then verify_sets newer A B C; else verify_sets newer A B; fi
        acceptance newer
    else
        res FAIL forward.start "newer image not healthy in ${t} s"
    fi
else
    res SKIP forward "UPG_NEWER_IMAGE is empty (no release after the pinned one existed when this ran)"
fi

echo "UPGRADE-TEST $([ "$failures" -eq 0 ] && echo PASS || echo FAIL) failures=$failures in-place-rollback=$([ "$rb_clean" = 1 ] && echo safe || echo not-clean)" | tee -a "$results"
[ "$failures" -eq 0 ]
