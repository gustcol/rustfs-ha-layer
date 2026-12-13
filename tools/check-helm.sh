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
render kind -f "${ci}/default.yaml" -f "${ci}/kind.yaml"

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

# ---------------------------------------------------------------- yq-based assertions
command -v yq >/dev/null 2>&1 || { bad "yq (mikefarah, v4) is needed for the chart assertions"; exit 1; }
q() { yq ea -r "$2" "$1" 2>/dev/null; } # q FILE EXPR
expect() { # expect DESCRIPTION ACTUAL EXPECTED
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: got [$2], want [$3]"; fi
}
# Every image of every pod template and pod, as one line each.
images() { q "$1" '[.. | select(has("containers") or has("initContainers")) | ((.containers // []) + (.initContainers // []))[] | .image] | .[]' | LC_ALL=C sort -u; }
# Selector labels of every topology spread constraint that are missing from the pod labels.
spread_mismatch() {
  local f="$1" n i
  n="$(q "${f}" '[select(.kind=="StatefulSet" or .kind=="Deployment")] | length')"
  for ((i = 0; i < n; i++)); do
    comm -23 \
      <(q "${f}" "[select(.kind==\"StatefulSet\" or .kind==\"Deployment\")] | .[${i}].spec.template.spec.topologySpreadConstraints // [] | .[].labelSelector.matchLabels // {} | to_entries[] | .key + \"=\" + .value" | LC_ALL=C sort -u) \
      <(q "${f}" "[select(.kind==\"StatefulSet\" or .kind==\"Deployment\")] | .[${i}].spec.template.metadata.labels | to_entries[] | .key + \"=\" + .value" | LC_ALL=C sort -u)
  done
}

# H1: production publishes the S3 API, not the console, with a certificate cert-manager creates.
f="${work}/production.yaml"
expect "production ingress backends are the S3 port" \
  "$(q "${f}" 'select(.kind=="Ingress") | .spec.rules[].http.paths[].backend.service.port.name' | LC_ALL=C sort -u)" endpoint
expect "production turns the console off" \
  "$(q "${f}" 'select(.kind=="ConfigMap") | .data.RUSTFS_CONSOLE_ENABLE | select(. != null)')" false
expect "production keeps the IAM master key out of the pod env" \
  "$(q "${f}" 'select(.kind=="StatefulSet") | .spec.template.spec.containers[].env[]? | select(.name=="RUSTFS_IAM_MASTER_KEY") | .name')" ""
expect "production renders one cert-manager Certificate" "$(kind_count "${f}" Certificate)" 1
expect "the Certificate writes the secret the Ingress uses" \
  "$(q "${f}" 'select(.kind=="Certificate") | .spec.secretName')" \
  "$(q "${f}" 'select(.kind=="Ingress") | .spec.tls[0].secretName')"
expect "the Certificate covers the Ingress hosts" \
  "$(q "${f}" 'select(.kind=="Certificate") | .spec.dnsNames[]' | LC_ALL=C sort | tr '\n' ' ')" \
  "$(q "${f}" 'select(.kind=="Ingress") | .spec.tls[0].hosts[]' | LC_ALL=C sort | tr '\n' ' ')"
expect "the Certificate names the configured issuer" \
  "$(q "${f}" 'select(.kind=="Certificate") | .spec.issuerRef.name + "/" + .spec.issuerRef.kind')" "letsencrypt-production/ClusterIssuer"
must_fail production-without-issuer "issuerRef.name" -f "${chart}/values-production.yaml" --set secret.existingSecret=x --set iamMasterKey.existingSecret=x
expect "production spread constraints select the pods' own labels" "$(spread_mismatch "${f}")" ""
expect "production spread constraints exist" \
  "$(q "${f}" 'select(.kind=="StatefulSet") | .spec.template.spec.topologySpreadConstraints | length')" 1
# The digest must come from values-production.yaml itself, not from helm/ci.
helm template t "${chart}" -f "${chart}/values-production.yaml" --set secret.existingSecret=x --set iamMasterKey.existingSecret=x \
  --set ingress.tls.certManager.issuerRef.name=x >"${work}/production-only.yaml" 2>/dev/null
expect "values-production.yaml pins every image by digest" \
  "$(images "${work}/production-only.yaml" | grep -v '@sha256:' || true)" ""

must_fail production-without-iam-key "iamMasterKey" -f "${chart}/values-production.yaml" --set secret.existingSecret=x --set ingress.tls.certManager.issuerRef.name=x
# M5: safe defaults.
for name in default standalone; do
  f="${work}/${name}.yaml"
  expect "${name}: no Ingress by default" "$(kind_count "${f}" Ingress)" 0
  expect "${name}: console off by default" \
    "$(q "${f}" 'select(.kind=="ConfigMap") | .data.RUSTFS_CONSOLE_ENABLE | select(. != null)')" false
  expect "${name}: service account token not mounted" \
    "$(q "${f}" 'select(.kind=="ServiceAccount") | .automountServiceAccountToken')" false
  expect "${name}: RuntimeDefault seccomp profile" \
    "$(q "${f}" 'select(.kind=="StatefulSet" or .kind=="Deployment") | .spec.template.spec.securityContext.seccompProfile.type')" RuntimeDefault
  expect "${name}: every RustFS container requests CPU and memory" \
    "$(q "${f}" 'select(.kind=="StatefulSet" or .kind=="Deployment") | .spec.template.spec.containers[] | select((.resources.requests.cpu // "") == "" or (.resources.requests.memory // "") == "") | .name')" ""
  expect "${name}: every image pinned by digest" "$(images "${f}" | grep -v '@sha256:' || true)" ""
  expect "${name}: no NetworkPolicy unless enabled" "$(kind_count "${f}" NetworkPolicy)" 0
  expect "${name}: no spread selector mismatch" "$(spread_mismatch "${f}")" ""
done

# An ingress host without servicePort serves the S3 API.
helm template t "${chart}" -f "${ci}/default.yaml" --set ingress.enabled=true \
  --set 'ingress.hosts[0].host=s3.example.org' --set 'ingress.hosts[0].paths[0].path=/' >"${work}/ingress.yaml" 2>/dev/null
expect "an ingress path without servicePort goes to the S3 port" \
  "$(q "${work}/ingress.yaml" 'select(.kind=="Ingress") | .spec.rules[].http.paths[].backend.service.port.name')" endpoint
# Spread constraints given without a labelSelector get the chart's labels.
helm template t "${chart}" -f "${ci}/default.yaml" --set topologySpreadConstraints.enabled=true \
  --set 'topologySpreadConstraints.constraints[0].maxSkew=1' \
  --set 'topologySpreadConstraints.constraints[0].topologyKey=kubernetes.io/hostname' \
  --set 'topologySpreadConstraints.constraints[0].whenUnsatisfiable=DoNotSchedule' >"${work}/spread.yaml" 2>/dev/null
expect "spread constraints without a selector get the chart's selector labels" \
  "$(q "${work}/spread.yaml" 'select(.kind=="StatefulSet") | .spec.template.spec.topologySpreadConstraints[0].labelSelector.matchLabels | keys | join(",")')" \
  "app.kubernetes.io/instance,app.kubernetes.io/name"

# NetworkPolicy, when enabled: selects the release's pods, peers on the S3 port, console port
# only while the console is on.
np=(-f "${ci}/default.yaml" --set networkPolicy.enabled=true
    --set 'networkPolicy.allowFrom[0].namespaceSelector.matchLabels.kubernetes\.io/metadata\.name=ingress-nginx')
helm template t "${chart}" "${np[@]}" >"${work}/np.yaml" 2>/dev/null
f="${work}/np.yaml"
expect "networkPolicy.enabled renders one NetworkPolicy" "$(kind_count "${f}" NetworkPolicy)" 1
expect "the NetworkPolicy selects the release's pods" \
  "$(q "${f}" 'select(.kind=="NetworkPolicy") | .spec.podSelector.matchLabels | to_entries | map(.key + "=" + .value) | join(",")')" \
  "$(q "${f}" 'select(.kind=="StatefulSet") | .spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(",")')"
expect "the NetworkPolicy opens only the S3 port while the console is off" \
  "$(q "${f}" 'select(.kind=="NetworkPolicy") | [.spec.ingress[].ports[].port] | unique | join(",")')" 9000
expect "the NetworkPolicy lets the helm test pod reach the S3 port" \
  "$(q "${f}" 'select(.kind=="NetworkPolicy") | .spec.ingress[0].from[].podSelector.matchLabels["app.kubernetes.io/component"] | select(. != null)')" test
helm template t "${chart}" "${np[@]}" --set config.rustfs.console_enable=true >"${work}/np-console.yaml" 2>/dev/null
expect "the NetworkPolicy opens the console port for allowFrom when the console is on" \
  "$(q "${work}/np-console.yaml" 'select(.kind=="NetworkPolicy") | [.spec.ingress[1].ports[].port] | join(",")')" 9000,9001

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
