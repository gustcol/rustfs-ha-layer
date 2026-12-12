#!/usr/bin/env bash
# Runs restore.sh against the drill instances: repository (target, or the plain directory
# with FROM_TYPE=local) -> restore instance. Extra arguments go to restore.sh.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
if [ "${FROM_TYPE:-s3}" = local ]; then
  export FROM_TYPE=local FROM_LOCAL_DIR="${FROM_LOCAL_DIR:-$FS_TARGET}"
else
  export FROM_TYPE=s3 FROM_ENDPOINT="$TARGET_URL" FROM_ACCESS_KEY="$TARGET_ACCESS_KEY" FROM_SECRET_KEY="$TARGET_SECRET_KEY"
fi
export TO_ENDPOINT="${TO_ENDPOINT:-$RESTORE_URL}" TO_ACCESS_KEY="${TO_ACCESS_KEY:-$RESTORE_ACCESS_KEY}" TO_SECRET_KEY="${TO_SECRET_KEY:-$RESTORE_SECRET_KEY}"
exec "$here/../restore.sh" "$@"
