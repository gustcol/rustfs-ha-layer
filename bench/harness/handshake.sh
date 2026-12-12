#!/usr/bin/env bash
# TLS handshake-rate suite. NOT RUN YET: written now so the method is fixed before the
# encrypted server exists. Needs a server that already listens on TLS (start it the same way
# run.sh does, or point ENDPOINT at an existing one) and an h2load build linked against
# OpenSSL 3.5 or newer, because older OpenSSL has no X25519MLKEM768.
#
#   H2LOAD=/path/to/h2load ENDPOINT=127.0.0.1:19431 CA_FILE=/path/ca.pem \
#   SERVER_CONTAINER=rustfsha-perf-server CLIENT_CPUS=32-47 ./handshake.sh
#
# What it measures, per key-exchange group list in GROUPS_TO_TEST:
#   full     one request per connection, no session resumption   -> full handshakes per second
#   resumed  one request per connection, session reuse allowed   -> resumed handshakes per second
# and the server CPU (cgroup cpu.stat) per 1,000 handshakes. openssl s_time is run once per
# group as a cross-check only.
set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$HARNESS_DIR/lib/common.sh"

: "${H2LOAD:?set H2LOAD to the h2load binary}"
: "${ENDPOINT:?set ENDPOINT as host:port}"
: "${CA_FILE:?set CA_FILE to the CA certificate that signed the server}"
: "${SERVER_CONTAINER:?set SERVER_CONTAINER to the server container name}"
: "${CLIENT_CPUS:?set CLIENT_CPUS, for example 32-47}"
GROUPS_TO_TEST="${GROUPS_TO_TEST:-X25519MLKEM768 X25519}"
CONNECTIONS="${CONNECTIONS:-20000}"
CLIENTS="${CLIENTS:-64}"
REPS="${REPS:-5}"
OUT="${OUT:-handshake-results.csv}"

# Check the option names against this h2load instead of trusting memory.
help_text=$("$H2LOAD" --help 2>&1 || true)
for opt in --groups --h1 --no-tls-session-reuse; do
    grep -q -- "$opt" <<< "$help_text" || die "this h2load does not list $opt in --help; check its man page and adjust"
done
"$H2LOAD" --version
ldd "$H2LOAD" 2> /dev/null | grep -E 'libssl|libcrypto' || log "could not show linked OpenSSL; verify it is 3.5 or newer"

srv_id=$(docker inspect -f '{{.Id}}' "$SERVER_CONTAINER")
srv_cg=$(cgroup_dir "$srv_id") || die "server cgroup not found"
echo "group,mode,rep,handshakes_per_s,server_core_s_per_1000,failed" > "$OUT"

run_one() { # group mode rep
    local group="$1" mode="$2" rep="$3" extra=() before after out rate failed
    # h2load reuses TLS sessions by default; --no-tls-session-reuse forces full handshakes.
    # Confirm both names in the h2load man page for the version you use.
    [ "$mode" = full ] && extra=(--no-tls-session-reuse)
    before=$(cg_cpu_usec "$srv_cg")
    out=$(taskset -c "$CLIENT_CPUS" "$H2LOAD" --h1 -n "$CONNECTIONS" -c "$CLIENTS" -m 1 \
        --groups "$group" --cacert "$CA_FILE" "${extra[@]+"${extra[@]}"}" \
        "https://$ENDPOINT/health" 2>&1) || true
    after=$(cg_cpu_usec "$srv_cg")
    rate=$(printf '%s\n' "$out" | awk '/^finished in/ {gsub(",", "", $4); print $4}' | head -1)
    failed=$(printf '%s\n' "$out" | awk '/^requests:/ {for (i = 1; i <= NF; i++) if ($i == "failed,") print $(i - 1)}' | head -1)
    awk -v g="$group" -v m="$mode" -v r="$rep" -v n="$CONNECTIONS" -v rate="$rate" \
        -v cpu="$((after - before))" -v failed="${failed:-NA}" \
        'BEGIN { printf "%s,%s,%d,%.1f,%.3f,%s\n", g, m, r, n / rate, cpu / 1e6 / n * 1000, failed }' >> "$OUT"
}

# Interleave groups and modes so slow drift on the host does not favor one of them.
{
    for rep in $(seq 1 "$REPS"); do
        for g in $GROUPS_TO_TEST; do
            for m in full resumed; do echo "$g $m $rep"; done
        done
    done
} | awk 'BEGIN { srand(1) } { printf "%.9f\t%s\n", rand(), $0 }' | sort -n | cut -f2- \
    | while read -r g m r; do
        log "handshake $g $m rep $r"
        run_one "$g" "$m" "$r"
    done

# Cross-check, not a result.
if command -v openssl > /dev/null; then
    for g in $GROUPS_TO_TEST; do
        log "openssl s_time cross-check, group $g"
        openssl s_time -connect "$ENDPOINT" -CAfile "$CA_FILE" -groups "$g" -new -time 10 2>&1 | tail -3
    done
fi
log "wrote $OUT"
