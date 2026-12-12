#!/usr/bin/env bash
# Lint and render the derived chart with every values set in helm/ci, and assert the behavior
# the layer depends on.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
chart="${root}/helm/rustfs-ha"
ci="${root}/helm/ci"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
# Keep locally installed Helm plugins out of the checks.
export HELM_PLUGINS="${work}/plugins"
fail=0

ok() { echo "ok   $*"; }
bad() { echo "FAIL $*" >&2; fail=1; }

render() { # render NAME VALUES-ARGS...
  local name="$1"; shift
  if helm lint "${chart}" "$@" >"${work}/${name}.lint" 2>&1; then ok "lint ${name}"; else bad "lint ${name}"; cat "${work}/${name}.lint" >&2; fi
  if helm template t "${chart}" "$@" >"${work}/${name}.yaml" 2>"${work}/${name}.err"; then ok "template ${name}"; else bad "template ${name}"; cat "${work}/${name}.err" >&2; fi
}

must_fail() { # must_fail NAME EXPECTED-TEXT ARGS...
  local name="$1" text="$2"; shift 2
  if helm template t "${chart}" "$@" >/dev/null 2>"${work}/${name}.err"; then
    bad "${name}: rendered, expected a failure"
  elif grep -q -- "${text}" "${work}/${name}.err"; then
    ok "${name} fails as intended"
  else
    bad "${name}: failed for another reason"; cat "${work}/${name}.err" >&2
  fi
}

# helm template never renders NOTES.txt, and a client-side install dry run needs a cluster on
# Helm 3 because the chart uses lookup. Render a copy of NOTES.txt as an ordinary template;
# --debug prints it even though it is not YAML.
render_notes() { # render_notes VALUES-ARGS...
  local copy="${work}/notes-chart"
  rm -rf "${copy}"
  cp -R "${chart}" "${copy}"
  cp "${copy}/templates/NOTES.txt" "${copy}/templates/zz-notes.txt"
  helm template t "${copy}" "$@" --show-only templates/zz-notes.txt --debug 2>/dev/null || true
}

kind_count() { # kind_count FILE KIND
  grep -c -E "^kind: $2\$" "$1" || true
}

render default -f "${ci}/default.yaml"
render standalone -f "${ci}/standalone.yaml"
render read-only -f "${ci}/read-only.yaml"
render production -f "${chart}/values-production.yaml" -f "${ci}/production.yaml"
render mtls-traefik -f "${ci}/mtls-traefik.yaml"

must_fail no-credentials "existingSecret"
must_fail read-only-without-claim "existingClaim.dataClaim" -f "${ci}/default.yaml" \
  --set mode.standalone.enabled=true --set mode.distributed.enabled=false --set mode.standalone.readOnly=true
must_fail hpa-distributed "autoscaling.enabled needs mode.standalone.enabled" -f "${ci}/default.yaml" --set autoscaling.enabled=true

# Read-only replicas: data mounted read-only, scanner and heal off, replicas follow replicaCount, HPA present.
f="${work}/read-only.yaml"
if grep -q 'readOnly: true' "${f}" && grep -q '"false"' < <(grep -A1 'RUSTFS_SCANNER_ENABLED' "${f}") \
   && grep -q -E '^  replicas: 3$' "${f}" && [[ "$(kind_count "${f}" HorizontalPodAutoscaler)" == 1 ]]; then
  ok "read-only renders read-only mounts, scanner off, 3 replicas and an HPA"
else
  bad "read-only output is missing read-only mounts, scanner off, replicas or HPA"
fi
if [[ "$(kind_count "${work}/default.yaml" StatefulSet)" == 1 && "$(kind_count "${work}/default.yaml" HorizontalPodAutoscaler)" == 0 ]]; then
  ok "default renders a StatefulSet and no HPA"
else
  bad "default should render a StatefulSet and no HPA"
fi
if [[ "$(kind_count "${work}/production.yaml" PrometheusRule)" == 1 ]] && grep -q 'rustfs/rustfs:1.0.7@sha256:' "${work}/production.yaml"; then
  ok "production renders the PrometheusRule and the pinned image"
else
  bad "production should render a PrometheusRule and the digest-pinned image"
fi
if [[ "$(kind_count "${work}/default.yaml" PrometheusRule)" == 0 ]]; then ok "no PrometheusRule by default"; else bad "PrometheusRule rendered by default"; fi

# Backend TLS verification stays on unless explicitly turned off.
f="${work}/mtls-traefik.yaml"
if [[ "$(kind_count "${f}" ServersTransport)" != 1 ]]; then
  bad "mtls-traefik did not render a ServersTransport"
elif grep -q -i 'insecureSkipVerify: *true' "${f}"; then
  bad "ServersTransport has insecureSkipVerify: true by default"
else
  sni="$(awk '/^kind: ServersTransport/{s=1} s && /serverName:/{gsub(/"/,"",$2); print $2; exit}' "${f}")"
  if grep -q -F -- "- \"${sni}\"" < <(awk '/^kind: Certificate/{c=1} c && /dnsNames:/{d=1} d' "${f}"); then
    ok "ServersTransport verifies the backend and its serverName ${sni} is a certificate SAN"
  else
    bad "ServersTransport serverName ${sni} is not a SAN of the server certificate"
  fi
fi
helm template t "${chart}" -f "${ci}/mtls-traefik.yaml" --set mtls.insecureSkipVerify=true >"${work}/insecure.yaml" 2>/dev/null
render_notes -f "${ci}/mtls-traefik.yaml" --set mtls.insecureSkipVerify=true >"${work}/insecure-notes.txt"
if grep -q 'insecureSkipVerify: true' "${work}/insecure.yaml" && grep -q 'WARNING: mtls.insecureSkipVerify=true' "${work}/insecure-notes.txt"; then
  ok "mtls.insecureSkipVerify=true is honored and NOTES.txt warns"
else
  bad "mtls.insecureSkipVerify=true is not rendered or NOTES.txt does not warn"
fi

# Disabled verification anywhere else in the rendered output.
if grep -l -i -E 'insecureSkipVerify: *true|tls_skip_verify|NODE_TLS_REJECT_UNAUTHORIZED' \
     "${work}"/{default,standalone,read-only,production,mtls-traefik}.yaml >/dev/null 2>&1; then
  bad "rendered output disables TLS verification"
else
  ok "no disabled TLS verification in the rendered output"
fi
exit "${fail}"
