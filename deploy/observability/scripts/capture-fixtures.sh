#!/usr/bin/env bash
# Capture scrapes from the running demo stack into tests/fixtures.
# Usage: scripts/capture-fixtures.sh [label]
# Container IPs are replaced with stable placeholders so nothing environment
# specific is committed. The RustFS scrape is trimmed to the families the rules
# and dashboard use; the full list of exported names goes to a separate file.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../tests/fixtures"
label="${1:-}"
# STACK=cluster reads the four-node stack (compose-cluster) instead of the demo.
stack="${STACK:-compose}"
set -a
# shellcheck source=/dev/null
. "$here/../$stack/.env"
set +a
if [ "$stack" = "compose-cluster" ]; then
  : "${COLLECTOR_PORT:=38889}" "${HAPROXY_METRICS_PORT:=38405}" "${BLACKBOX_PORT:=39115}"
fi
mkdir -p "$out"

rfs_raw="$(curl -fsS "http://127.0.0.1:${COLLECTOR_PORT:-18889}/metrics")"
hap_raw="$(curl -fsS "http://127.0.0.1:${HAPROXY_METRICS_PORT:-18405}/metrics")"

# Placeholder IPs: first and second distinct instance seen in the scrape.
sanitize() {
  local data="$1" n=0 ip
  while read -r ip; do
    n=$((n + 1))
    data="$(printf '%s\n' "$data" | sed "s/${ip//./\\.}/node-$n/g")"
  done < <(printf '%s\n' "$data" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | sort -u)
  printf '%s\n' "$data"
}

keep='^(# (HELP|TYPE) )?(rustfs_(http_server_(requests_total|failures_total|request_duration_seconds|active_requests)|api_requests_total|runtime_readiness_ready|process_uptime_seconds|system_process_(uptime|start_time)_seconds|cluster_(health_drives_(count|offline_count|online_count)|capacity_(free|usable_total|used|raw_total|missing|stale)[a-z_]*|erasure_set_(health|read_health|write_health|online_drives_count|write_tolerance|read_tolerance|size|healing_drives_count)|drive_(runtime_state|present))|heal_mrf_[a-z_]+|bitrot_selftest_status|start_total|kms_[a-z_]+)|target_info)'
suffix="${label:+-$label}"
printf '%s\n' "$rfs_raw" | grep -E '^# TYPE' | awk '{print $3, $4}' | sort > "$out/rustfs-1.0.7-metric-names.txt"
printf '%s\n' "$hap_raw" | grep -E '^# TYPE' | awk '{print $3, $4}' | sort > "$out/haproxy-3.0-metric-names.txt"
sanitize "$rfs_raw" | grep -E "$keep" | sed -E 's/ [0-9]{13}$//' > "$out/rustfs-1.0.7-scrape${suffix}.prom"
sanitize "$hap_raw" | grep -E '^(# (HELP|TYPE) )?haproxy_(backend|server|frontend)_(status|active_servers|backup_servers|check_status|check_code|check_up_down_total|check_failures_total|check_duration_seconds|http_responses_total|current_queue|max_queue|connection_errors_total|response_errors_total|response_time_average_seconds|total_time_average_seconds|queue_time_average_seconds|current_sessions|limit_sessions|sessions_total|retry_warnings_total|redispatch_warnings_total|request_errors_total|downtime_seconds_total)|^haproxy_process_(start_time|uptime)_seconds|^haproxy_process_build_info' > "$out/haproxy-3.0-scrape${suffix}.prom"
if [ -n "${BLACKBOX_PORT:-}" ] && [ "$stack" = "compose-cluster" ]; then
  bb="$(curl -fsS -G "http://127.0.0.1:${BLACKBOX_PORT}/probe" --data-urlencode "module=https_2xx_selfsigned" --data-urlencode "target=https://haproxy:8443/certcheck")"
  printf '%s\n' "$bb" | grep -E '^# TYPE' | awk '{print $3, $4}' | sort > "$out/blackbox-0.28-metric-names.txt"
  printf '%s\n' "$bb" | grep -E '^(# (HELP|TYPE) )?probe_(success|ssl_earliest_cert_expiry|http_status_code|http_ssl)' > "$out/blackbox-0.28-probe${suffix}.prom"
fi
wc -l "$out"/*"${suffix}".prom
