#!/usr/bin/env bash
# Test 6: site B is stopped (clean docker stop) for a few minutes while A takes
# writes, then started again. Requires t1_setup.sh a2b.
#   B_DOWN=180 t6_site_b_failure.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=outage-lib.sh
. "$here/outage-lib.sh"

stop_b() { site_ctl b stop; }
start_b() {
  local t0 t1
  t0=$(now)
  site_ctl b start
  t1=$(now)
  python3 -c "print('site B healthy again after %.1f s' % ($t1 - $t0))" | tee "$RESULTS_LOCAL/t6-b-start-seconds.txt"
}
# shellcheck disable=SC2034  # read by run_outage in outage-lib.sh
CUT_CMD=stop_b
# shellcheck disable=SC2034
RESTORE_CMD=start_b
run_outage t6 "${B_DOWN:-180}"
