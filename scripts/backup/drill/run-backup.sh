#!/usr/bin/env bash
# Runs backup.sh against the drill instances: primary -> target (DST_TYPE=local for the
# plain directory target). Extra arguments go to backup.sh.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
export SRC_ENDPOINT="$PRIMARY_URL" SRC_ACCESS_KEY="${SRC_ACCESS_KEY_OVERRIDE:-$PRIMARY_ACCESS_KEY}" SRC_SECRET_KEY="${SRC_SECRET_KEY_OVERRIDE:-$PRIMARY_SECRET_KEY}"
if [ "${DST_TYPE:-s3}" = local ]; then
  export DST_TYPE=local DST_LOCAL_DIR="${DST_LOCAL_DIR:-$FS_TARGET}"
else
  export DST_TYPE=s3 DST_ENDPOINT="$TARGET_URL" DST_ACCESS_KEY="$TARGET_ACCESS_KEY" DST_SECRET_KEY="$TARGET_SECRET_KEY"
fi
exec "$here/../backup.sh" "$@"
