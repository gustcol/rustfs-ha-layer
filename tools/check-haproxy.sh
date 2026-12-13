#!/usr/bin/env bash
# Run "haproxy -c" on every HAProxy config, in the HAProxy image and with the environment that
# its compose stack gives it. The encryption stacks are checked in a temporary copy with
# throwaway certificates, once per TLS mode.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
# shellcheck source=lib/stacks.sh
. "${here}/lib/stacks.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
fail=0

check_stack() { # check_stack LABEL DIR ENVFN FILES...
  local label="$1" dir="$2" envfn="$3" json svc
  shift 3
  local args=()
  for f in "$@"; do args+=(-f "${f}"); done
  json="$(cd "${dir}" && "${envfn}" "${dir}" && docker compose "${args[@]}" config --format json)"
  for svc in $(jq -r '.services | to_entries[] | select(.value.image | test("(^|/)haproxy[:@]")) | .key' <<<"${json}"); do
    local image run=(docker run --rm --entrypoint haproxy)
    image="$(jq -r --arg s "${svc}" '.services[$s].image' <<<"${json}")"
    while IFS= read -r kv; do run+=(-e "${kv}"); done < <(jq -r --arg s "${svc}" '.services[$s].environment // {} | to_entries[] | "\(.key)=\(.value)"' <<<"${json}")
    while IFS=$'\t' read -r src tgt; do run+=(-v "${src}:${tgt}:ro"); done < <(jq -r --arg s "${svc}" '.services[$s].volumes // [] | .[] | select(.type=="bind") | "\(.source)\t\(.target)"' <<<"${json}")
    # File secrets that exist (a stack's env function may have written throwaway ones) are mounted
    # where the service sees them, for configs that read a credential file.
    while IFS=$'\t' read -r src tgt; do
      [[ -f "${src}" ]] || continue
      [[ "${tgt}" == /* ]] || tgt="/run/secrets/${tgt}"
      run+=(-v "${src}:${tgt}:ro")
    done < <(jq -r --arg s "${svc}" '. as $r | .services[$s].secrets // [] | .[] | [($r.secrets[.source].file // ""), (.target // .source)] | @tsv' <<<"${json}")
    # The config files the service loads: the -f arguments of its command, or the image default.
    local cfgs=()
    while IFS= read -r c; do cfgs+=(-f "${c}"); done < <(jq -r --arg s "${svc}" '.services[$s].command // [] | . as $a | range(length) | select($a[.] == "-f") | $a[. + 1]' <<<"${json}")
    [[ ${#cfgs[@]} -gt 0 ]] || cfgs=(-f /usr/local/etc/haproxy/haproxy.cfg)
    if out="$("${run[@]}" "${image}" -c "${cfgs[@]}" 2>&1)"; then
      echo "ok   ${label} ${svc} (${image%%@*})"
    else
      echo "FAIL ${label} ${svc} (${image%%@*})" >&2
      printf '%s\n' "${out}" | grep -v -E '^\[NOTICE\]' >&2 || true
      fail=1
    fi
  done
}

for entry in "${STACKS[@]}"; do
  IFS='|' read -r id dir files envfn <<<"${entry}"
  # shellcheck disable=SC2086  # files is a space separated list
  if [[ "${envfn}" == env_encryption* ]]; then
    # Keep the deploy/ layout: overrides refer to sibling directories (../hardening).
    mkdir -p "${work}/${id}"
    cp -R "${root}/deploy/encryption" "${root}/deploy/hardening" "${root}/deploy/mitigations" "${work}/${id}/"
    copy="${work}/${id}/${dir#deploy/}"
    rm -rf "${copy}/certs" "${copy}/secrets"
    "${copy}/gen-certs.sh" >/dev/null
    # stack.sh init writes the stats userlist (a password hash) that HAProxy loads as a second file.
    mkdir -p "${copy}/secrets/stats"
    printf 'userlist stats_users\n  user admin password %s\n' "$(printf 'ci-stats-value' | openssl passwd -6 -stdin)" >"${copy}/secrets/stats/userlist.cfg"
    # The HAProxy image runs as an unprivileged user; let it read the throwaway certificates.
    chmod -R a+rX "${copy}"
    for mode in classical hybrid strict; do
      ENC_SCHEME=https ENC_TLS_MODE="${mode}" check_stack "${id}/https-${mode}" "${copy}" "${envfn}" ${files}
    done
    ENC_SCHEME=http ENC_TLS_MODE=classical check_stack "${id}/http" "${copy}" "${envfn}" ${files}
  elif [[ "${envfn}" == env_extkms ]]; then
    # The external-KMS scripts write the run state, the TLS front certificate among it, to
    # XK_STATE. Give the check a throwaway one.
    state="${work}/${id}-state"
    mkdir -p "${state}/certs/gcp"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=cloudkms.googleapis.com \
      -keyout "${state}/key.pem" -out "${state}/crt.pem" 2>/dev/null
    cat "${state}/crt.pem" "${state}/key.pem" >"${state}/certs/gcp/front.pem"
    chmod -R a+rX "${state}"
    XK_STATE_CI="${state}" check_stack "${id}" "${root}/${dir}" "${envfn}" ${files}
  elif [[ "${envfn}" == env_consumer ]]; then
    # gen-tls.sh writes the certificates the TLS variant mounts; give the check a throwaway set.
    tls="${work}/${id}-tls"
    "${root}/scripts/consumer/gen-tls.sh" init "${tls}" 1 >/dev/null
    chmod -R a+rX "${tls}"
    CONSUMER_TLS_DIR_CI="${tls}" check_stack "${id}" "${root}/${dir}" "${envfn}" ${files}
  elif [[ -x "${root}/${dir}/prepare.sh" ]]; then
    # prepare.sh writes the TLS certificates HAProxy loads. Run it on a copy; its chown of the data
    # directories needs root, and the checks only need the certificates.
    copy="${work}/${id}"
    cp -R "${root}/${dir}" "${copy}"
    rm -rf "${copy}/certs" "${copy}/data" "${copy}/.env"
    sed -i.bak 's/^chown /: chown /' "${copy}/prepare.sh" && rm -f "${copy}/prepare.sh.bak"
    "${copy}/prepare.sh" >/dev/null
    chmod -R a+rX "${copy}"
    check_stack "${id}" "${copy}" "${envfn}" ${files}
  else
    check_stack "${id}" "${root}/${dir}" "${envfn}" ${files}
  fi
done
exit "${fail}"
