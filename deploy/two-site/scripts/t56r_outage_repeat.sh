#!/usr/bin/env bash
# Tests 5 and 6 repeated: cut the link (KIND=link) or stop site B (KIND=b) RUNS times,
# record host load and the catch-up time after the restore. Optional LABEL and
# EXTRA_A (environment lines for site A's container, for example
# "RUSTFS_SCANNER_CYCLE=10") re-create site A with those settings first.
#   KIND=b RUNS=5 DOWN=60 LABEL=default t56r_outage_repeat.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=outage-lib.sh
. "$here/outage-lib.sh"

kind=${KIND:?KIND=link|b}
runs=${RUNS:-5}
down=${DOWN:-60}
label=${LABEL:-default}
out="$RESULTS_LOCAL/t56r-$kind-$label.jsonl"
: >"$out"

if [ -n "${EXTRA_A+x}" ]; then
  # shellcheck disable=SC2046,SC2086  # EXTRA_A holds space-separated NAME=value words
  ra bash -c "printf '%s\n' $(printf '%q ' $EXTRA_A) > etc/extra-a.env"
  site_ctl a up >/dev/null
  log "site A re-created with: ${EXTRA_A:-nothing}"
  sleep 20
fi

cut_link() { relay_ctl a stop; }
restore_link() { relay_ctl a start; }
stop_b() { site_ctl b stop; }
start_b() { site_ctl b start; }
if [ "$kind" = link ]; then
  CUT_CMD=cut_link
  RESTORE_CMD=restore_link
else
  CUT_CMD=stop_b
  RESTORE_CMD=start_b
fi
export CUT_CMD RESTORE_CMD

for i in $(seq 1 "$runs"); do
  name="t${kind}r-$label-$i"
  la=$(remote "$HOST_A" cut -d' ' -f1 /proc/loadavg)
  lb=$(remote "$HOST_B" cut -d' ' -f1 /proc/loadavg)
  run_outage "$name" "$down" >"$RESULTS_LOCAL/$name.out" 2>&1 || true
  python3 - "$RESULTS_LOCAL/$name-watch.json" "$RESULTS_LOCAL/$name-verify.json" "$i" "$la" "$lb" "$kind" "$label" >>"$out" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
v = json.load(open(sys.argv[2]))
first = next((s[0] for s in w["samples"] if s[1] > 0), None)
print(json.dumps({"kind": sys.argv[6], "label": sys.argv[7], "run": int(sys.argv[3]), "expect": w["expect"], "final": w["final"],
                  "first_object_after_s": first, "complete_after_s": w["seconds_to_complete"],
                  "verify_ok": v["ok"], "verify_missing": v["missing"], "load_a": float(sys.argv[4]), "load_b": float(sys.argv[5])}))
PY
  tail -1 "$out"
done
python3 - "$out" <<'PY'
import json, statistics, sys
ds = [json.loads(l) for l in open(sys.argv[1])]
c = [d["complete_after_s"] for d in ds if d["complete_after_s"] is not None]
f = [d["first_object_after_s"] for d in ds if d["first_object_after_s"] is not None]
print("runs %d: first object after %s s, complete after %s s; median complete %s; lost objects %s"
      % (len(ds), f, c, statistics.median(c) if c else None, sum(d["verify_missing"] for d in ds)))
PY
