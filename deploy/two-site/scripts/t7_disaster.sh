#!/usr/bin/env bash
# Test 7: site A is killed hard during a write loop; B is promoted; A returns and
# is failed back. Requires t1_setup.sh a2b (one direction only).
#
# Steps and what each one measures:
#   1  app user and policy on A only (bucket replication does not copy IAM)
#   2  write loop on A (app credentials), docker kill A in the middle
#   3  recovery point: acknowledged writes missing on B
#   4  promotion: what the clients need, and how long the scripted steps take
#   5  writes on B, including a conflicting write and a delete
#   6  A restarts: does it drain its backlog to B by itself
#   7  failback: reverse replication B -> A with resync, compare, switch back
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=repl-lib.sh
. "$here/repl-lib.sh"

EV="$RESULTS_LOCAL/t7-events.txt"
: >"$EV"
missing_on_b() {
  local out
  out=$(s3 a verify --bucket "$BUCKET" --site b --manifest "$MA" --head-only || true)
  echo "$out" | json_get missing
}
ev() { printf '%s %s\n' "$1" "$(now)" >>"$EV"; log "event: $1"; }
MA=manifests/t7-a.csv
MB=manifests/t7-b.csv
ra rm -f "$MA" "$MB"

# ---- 1 clients on A
s3 a addpolicy --name twosite-app --policy-file compose/policies/app-readwrite.json --bucket-name "$BUCKET*"
s3 a adduser --user-creds a-app
s3 a attach --name twosite-app --user-creds a-app

# ---- 2 write loop, kill A
log "pre-existing data and a key that will be written on both sides later"
s3 a put --bucket "$BUCKET" --key t7/conflict --data "A original" --manifest "$MA" >/dev/null
s3 a put --bucket "$BUCKET" --key t7/will-be-deleted-on-b --data "exists on both" --manifest "$MA" >/dev/null
sleep 5
log "starting the write loop on A (sequential 1 KB PUTs, app credentials, no pause)"
ev writeloop_start
s3 a writeloop --bucket "$BUCKET" --prefix t7/live/ --manifest "$MA" --size 1024 --duration 120 --interval 0 \
  --timeout 5 --max-fail 3 --cred-name a-app >"$RESULTS_LOCAL/t7-writeloop.json" &
wl=$!
sleep 20
ev kill_issued
ra bash -c 'date +%s.%N; docker kill rustfsha-twosite-a; date +%s.%N' | tee "$RESULTS_LOCAL/t7-kill-times.txt"
ev kill_returned
wait "$wl" || true
cat "$RESULTS_LOCAL/t7-writeloop.json"

# ---- 3 recovery point
log "waiting 20 s so B can finish anything it already received, then comparing the ack log with B"
sleep 20
s3 a verify --bucket "$BUCKET" --site b --manifest "$MA" --head-only --report manifests/t7-rpo.json \
  | tee "$RESULTS_LOCAL/t7-rpo-summary.json" || true
ra python3 - <<'PY' | tee "$RESULTS_LOCAL/t7-rpo-detail.txt"
import csv, json, os
home = os.environ["TWOSITE_HOME"]
rep = json.load(open(home + "/manifests/t7-rpo.json"))
rows = list(csv.DictReader(open(home + "/manifests/t7-a.csv")))
t_ack = {r["key"]: float(r["t_ack_epoch"]) for r in rows if r["op"] == "put"}
last_ack = max(t_ack.values())
miss = sorted(t_ack[m["key"]] for m in rep["missing"])
print("acknowledged puts:", len(t_ack), "missing on B:", len(rep["missing"]), "mismatched:", len(rep["mismatch"]))
if miss:
    print("missing keys span (seconds before the last ack): newest %.3f oldest %.3f" % (last_ack - miss[-1], last_ack - miss[0]))
    print("first missing key:", sorted(m["key"] for m in rep["missing"])[0], " last missing key:", sorted(m["key"] for m in rep["missing"])[-1])
PY

# ---- 4 promotion
log "promotion: first, what an unchanged client sees on B"
ev promote_start
s3 b put --bucket "$BUCKET" --key t7/probe-before-promotion --data x --cred a-app | tee "$RESULTS_LOCAL/t7-app-on-b-before.json" || true
log "promotion: create the application user and policy on B"
s3 b addpolicy --name twosite-app --policy-file compose/policies/app-readwrite.json --bucket-name "$BUCKET*"
s3 b adduser --user-creds a-app
s3 b attach --name twosite-app --user-creds a-app
ev app_user_created_on_b
log "promotion: first write with the unchanged application credentials, now against B"
s3 b put --cred a-app --bucket "$BUCKET" --key t7/first-write-on-b --data "first write after promotion" --manifest "$MB" \
  | tee "$RESULTS_LOCAL/t7-first-write-on-b.json"
ev first_write_on_b
s3 b raw GET "/$BUCKET?replication" --status-only | tee "$RESULTS_LOCAL/t7-b-has-replication-config.txt" || true

# ---- 5 writes on B (A is down)
log "writes on B while A is down: conflicting key, a delete, and a short write loop"
s3 b put --cred a-app --bucket "$BUCKET" --key t7/conflict --data "B after promotion" --manifest "$MB" >/dev/null
s3 b delete --bucket "$BUCKET" --key t7/will-be-deleted-on-b --manifest "$MB" >/dev/null
s3 b writeloop --bucket "$BUCKET" --prefix t7/onb/ --manifest "$MB" --size 1024 --duration 30 --interval 0 \
  --cred-name a-app >"$RESULTS_LOCAL/t7-writeloop-b.json"
cat "$RESULTS_LOCAL/t7-writeloop-b.json"

# ---- 6 A comes back
log "starting A again (docker start; its data volume is untouched)"
ev a_start
site_ctl a start
ev a_healthy
log "A -> B backlog drain: watching for the missing keys to appear on B"
missing=$(ra python3 -c "
import json, os
print(len(json.load(open(os.environ['TWOSITE_HOME'] + '/manifests/t7-rpo.json'))['missing']))")
echo "missing before restart: $missing"
if [ "$missing" -gt 0 ]; then
  t0=$SECONDS
  while [ $((SECONDS - t0)) -lt 900 ]; do
    still=$(missing_on_b)
    echo "after $((SECONDS - t0)) s: still missing $still"
    [ "$still" = 0 ] && break
    sleep 15
  done
  ev backlog_drained_or_gave_up
fi
s3 a verify --bucket "$BUCKET" --site b --manifest "$MA" --head-only | tee "$RESULTS_LOCAL/t7-after-restart-verify.json" || true

# ---- 7 failback
log "failback: B -> A needs a target on B and a rule with ExistingObjectReplication, then a resync"
setup_dest_user a "$BUCKET*"
ev failback_start
arn=$(add_target b a "$BUCKET")
add_rule b "$BUCKET" "$arn" b-to-a --existing
s3 b raw PUT "/$BUCKET?replication-reset&arn=$arn" --headers | tee "$RESULTS_LOCAL/t7-failback-resync-start.txt"
t0=$SECONDS
while [ $((SECONDS - t0)) -lt 900 ]; do
  r=$(s3 a compare --src b --dst a --bucket "$BUCKET" --prefix t7/ || true)
  echo "after $((SECONDS - t0)) s: $(echo "$r" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("B versions", d["src_versions"], "A versions", d["dst_versions"], "missing on A", len(d["missing_on_dst"]), "extra on A", len(d["extra_on_dst"]), "diffs", len(d["field_diffs"]))')"
  [ "$(echo "$r" | json_get identical)" = True ] && break
  sleep 10
done
ev failback_converged
s3 b raw GET "/$BUCKET?replication-reset-status&arn=$arn" | tee "$RESULTS_LOCAL/t7-failback-resync-status.txt"
s3 a compare --src b --dst a --bucket "$BUCKET" --prefix t7/ --sha --tags | tee "$RESULTS_LOCAL/t7-failback-compare.json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("identical:", d["identical"], "B:", d["src_versions"], "A:", d["dst_versions"])
print("missing on A:", d["missing_on_dst"], "extra on A:", d["extra_on_dst"], "diffs:", d["field_diffs"])'

log "state of the conflicting key and the deleted key on both sites"
for site in a b; do
  echo "--- $site: t7/conflict"
  s3 "$site" versions --bucket "$BUCKET" --prefix t7/conflict
  echo "--- $site: t7/will-be-deleted-on-b"
  s3 "$site" versions --bucket "$BUCKET" --prefix t7/will-be-deleted-on-b
done | tee "$RESULTS_LOCAL/t7-conflict-state.txt"

log "switching clients back to A: remove the B -> A rule so B is a passive replica again"
s3 b raw DELETE "/$BUCKET?replication" --status-only
# deleting the rule also drops its remote target in 1.0.7; this call is kept for older behavior
s3 b raw DELETE "/rustfs/admin/v3/remove-remote-target?bucket=$BUCKET&arn=$arn" --status-only || true
ev failback_done
log "A is primary again; A -> B rule was never removed"
s3 a put --bucket "$BUCKET" --key t7/after-failback --data "written on A after failback" --cred a-app >/dev/null
sleep 5
s3 b head --bucket "$BUCKET" --key t7/after-failback | tee "$RESULTS_LOCAL/t7-after-failback-head-b.json"
cat "$EV"
