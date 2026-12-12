#!/usr/bin/env bash
# Copy the consumer files to the test server working directory (helper for the author).
#   sync.sh <host> <remote-dir>
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
host=${1:?host}
dest=${2:?remote dir}
rsync -a --delete "$here/deploy/consumer/" "$host:$dest/compose/"
rsync -a --delete --exclude node_modules "$here/scripts/consumer/" "$host:$dest/scripts/"
