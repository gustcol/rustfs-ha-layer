#!/usr/bin/env bash
# Run the pinned rclone with the three drill remotes (primary:, target:, restore:) using root keys.
# Drill-only helper for experiments. Usage: drill/rc.sh <rclone args>
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
define_root_remotes
rclone_run "$@"
