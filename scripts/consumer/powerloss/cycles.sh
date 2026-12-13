#!/usr/bin/env bash
# Hard power-loss cycles against a throwaway VM, with the writer on the hypervisor host (outside the VM), so the log of
# acknowledged objects survives the cut. Run as root on the Proxmox host that owns the VM. Destructive for the VM.
#
#   cycles.sh --label NAME --kind stop|reset --cycles N [--first I] [--cut-min S] [--cut-max S] [--sweep] [--clean]
#
# --sweep reads back every object of every cycle of the label once more at the end; --clean then deletes them.
# --cycles 0 with --sweep or --clean only does that.
#
# One cycle: wait until the node is ready, start the writer, wait a random time, cut the power (`qm stop` is an
# immediate stop with no guest shutdown; `qm reset` is a hard reset), remove the writer, bring the VM back, wait for
# the node (the compose restart policy must do it without help), save the startup log, then read back every object
# acknowledged in this cycle, check that every earlier object is still listed, and look at keys nobody acknowledged.
#
# Environment (defaults in brackets):
#   PL_VMID [9400]  PL_VM_IP [required]  PL_SSH_KEY [required]  PL_CREDS app.env of the restricted key [required]
#   PL_BUCKET [app-data]  PL_NODE node container name in the VM [rustfsha-nt-pl-rustfs-1]
#   PL_OUT output directory [required]; the work directory holding the logs is $PL_OUT/work
#   PL_THREADS [3]  PL_IMAGE [pinned python image]
# Output: $PL_OUT/<label>/results.jsonl (one line per cycle), cNN.verify.log, cNN.startup.log, cNN.acked.log.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../../.." && pwd)
vmid=${PL_VMID:-9400}
ip=${PL_VM_IP:?set PL_VM_IP}
key=${PL_SSH_KEY:?set PL_SSH_KEY}
creds=${PL_CREDS:?set PL_CREDS}
bucket=${PL_BUCKET:-app-data}
node=${PL_NODE:-rustfsha-nt-pl-rustfs-1}
out=${PL_OUT:?set PL_OUT}
threads=${PL_THREADS:-3}
image=${PL_IMAGE:-python:3.12-alpine@sha256:bc21b0346f531d55bcf3759f1f03df668fa0f0ba6bb1f5fa50f395f9dd680ea7}
uid=${PL_TOOL_UID:-10001}
cutmin=3 cutmax=20 first=1 cycles="" label="" kind="" sweep=0 clean=0
while [ $# -gt 0 ]; do
    case $1 in
        --label) label=$2; shift 2 ;;
        --kind) kind=$2; shift 2 ;;
        --cycles) cycles=$2; shift 2 ;;
        --first) first=$2; shift 2 ;;
        --cut-min) cutmin=$2; shift 2 ;;
        --cut-max) cutmax=$2; shift 2 ;;
        --sweep) sweep=1; shift ;;
        --clean) clean=1; shift ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done
if [ -z "$label" ] || [ -z "$cycles" ] || { [ "$kind" != stop ] && [ "$kind" != reset ]; }; then
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi

work=$out/work/$label
res=$out/$label
mkdir -p "$work" "$res"
chown "$uid:$uid" "$out/work" "$work"
chmod 700 "$out/work" "$work"
install -o "$uid" -g "$uid" -m 400 "$creds" "$work/app.env"
endpoint=http://$ip:9000
ssh_vm() { ssh -i "$key" -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR "ubuntu@$ip" "$@"; }
now() { date +%s.%N; }

tool() { # tool <name> <detach 0|1> <args...>: the Python tool in a hardened container
    local name=$1 detach=$2
    shift 2
    local d=()
    [ "$detach" = 1 ] && d=(-d)
    docker run "${d[@]}" --name "$name" --rm --pull never --user "$uid:$uid" --cap-drop ALL --security-opt no-new-privileges:true --read-only \
        --tmpfs /tmp:rw,noexec,nosuid,size=64m --memory 1g --cpus 2 --pids-limit 256 -e PYTHONDONTWRITEBYTECODE=1 \
        -e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/w/app.env -v "$work:/w" \
        -v "$repo/deploy/consumer/init:/init:ro" -v "$here/powerloss.py:/tool/powerloss.py:ro" \
        "$image" python -I -B /tool/powerloss.py "$@"
}

ready() { # ready <seconds>: wait for /health/ready on the endpoint
    local end=$(($(date +%s) + $1))
    while [ "$(date +%s)" -lt "$end" ]; do
        [ "$(curl -s -o /dev/null -m 3 -w '%{http_code}' "$endpoint/health/ready" || true)" = 200 ] && return 0
        sleep 1
    done
    return 1
}

docker image inspect "$image" > /dev/null 2>&1 || docker pull -q "$image" > /dev/null
ready 300 || { echo "node not ready before the first cycle" >&2; exit 1; }

for ((i = first; i < first + cycles; i++)); do
    c=$(printf 'c%02d' "$i")
    load=$(cut -d' ' -f1 /proc/loadavg)
    : > "$work/$c.log"
    chown "$uid:$uid" "$work/$c.log"
    ready 300 || { echo "FAIL $c: node not ready before the writer"; exit 1; }
    wname=rustfsha-nt-pl-writer
    docker rm -f "$wname" > /dev/null 2>&1 || true
    tool "$wname" 1 write "/w/$c.log" --seconds 120 --threads "$threads" --tag "$label-$c" > /dev/null
    cut=$((cutmin + RANDOM % (cutmax - cutmin + 1)))
    sleep "$cut"
    if [ "$kind" = stop ]; then qm stop "$vmid" > /dev/null; else qm reset "$vmid" > /dev/null; fi
    t_cut=$(now)
    docker rm -f "$wname" > /dev/null 2>&1 || true
    if [ "$kind" = stop ]; then
        t0=$(now)
        qm start "$vmid" > /dev/null
    else
        t0=$t_cut
    fi
    for _ in $(seq 1 120); do ssh_vm true 2> /dev/null && break; sleep 2; done
    t_ssh=$(now)
    if ready 300; then t_ready=$(now); else t_ready=0; fi
    acked=$(wc -l < "$work/$c.log")
    bytes=$(awk '{s+=$3} END {print s+0}' "$work/$c.log")
    cp "$work/$c.log" "$res/$c.acked.log"
    vlog=$res/$c.verify.log
    vrc=0
    tool rustfsha-nt-pl-verify 0 verify "/w/$c.log" --all-logs "/w/c*.log" --extras-ok /w/extras.ok > "$vlog" 2>&1 || vrc=$?
    # startup evidence: node log of this start, kernel messages about the file system, restart state
    # the node log from its last "durability mode resolved" line on (one such line per start)
    ssh_vm "sudo docker logs $node 2>&1 | awk '/durability mode resolved/ {buf=\"\"} {buf = buf \$0 \"\\n\"} END {printf \"%s\", buf}' | head -n 400" > "$res/$c.startup.log" 2>&1 || true
    ssh_vm "sudo journalctl -k -b --no-pager 2>/dev/null | grep -i -E 'ext4|EXT4-fs|I/O error|recover' | head -n 20; echo ---; sudo docker ps --format '{{.Names}} {{.Status}}'" > "$res/$c.vm.txt" 2>&1 || true
    dur=$(grep -o 'disk_local_durability_mode.*' "$res/$c.startup.log" | head -n 1 | cut -c1-200 | sed -e 's/["\\]//g' || true)
    nonstrict=$(grep -c 'non_strict_mode_configured' "$res/$c.startup.log" || true)
    rline=$(grep '^RESULT ' "$vlog" | tail -n 1 | cut -c8- || true)
    [ -n "$rline" ] || rline='{"error":"no result"}'
    printf '{"label":"%s","cycle":%d,"kind":"%s","cut_after_s":%d,"load1":%s,"acked_bytes":%s,"acked_lines":%s,"boot_to_ssh_s":%.1f,"recovery_to_ready_s":%.1f,"nonstrict_lines":%s,"durability_line":"%s","verify_rc":%s,"verify":%s}\n' \
        "$label" "$i" "$kind" "$cut" "$load" "$bytes" "$acked" "$(echo "$t_ssh - $t0" | bc)" "$(echo "if ($t_ready > 0) $t_ready - $t0 else -1" | bc)" "$nonstrict" "$dur" "$vrc" "$rline" >> "$res/results.jsonl"
    echo "$c $kind cut@${cut}s load=$load acked=$acked verify_rc=$vrc $(echo "$rline" | cut -c1-200)"
done
if [ "$sweep" = 1 ]; then
    rc=0
    tool rustfsha-nt-pl-verify 0 sweep "/w/c*.log" --extras-ok /w/extras.ok > "$res/sweep.$(date +%H%M%S).log" 2>&1 || rc=$?
    echo "sweep rc=$rc $(grep '^RESULT ' "$res"/sweep.*.log | tail -n 1 | cut -c1-250)"
fi
if [ "$clean" = 1 ]; then tool rustfsha-nt-pl-verify 0 clean "/w/c*.log" | tail -n 1; fi
