#!/usr/bin/env bash
# Test 5: the link between the sites fails for a few minutes while A takes writes.
# The link is the TCP relay on A's host; stopping it cuts every replication
# connection from A to B, starting it restores them. Requires t1_setup.sh a2b.
#   LINK_DOWN=180 t5_link_failure.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=outage-lib.sh
. "$here/outage-lib.sh"

cut_link() { relay_ctl a stop; }
restore_link() { relay_ctl a start; }
# shellcheck disable=SC2034  # read by run_outage in outage-lib.sh
CUT_CMD=cut_link
# shellcheck disable=SC2034
RESTORE_CMD=restore_link
run_outage t5 "${LINK_DOWN:-180}"
