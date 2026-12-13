#!/usr/bin/env bash
# Install the Helm chart on a kind cluster and test it. tools/ci/integration.sh runs it in the
# "kubernetes" mode and adds the PASS or FAIL line; it can also be run alone:
#
#   tools/ci/k8s-kind.sh
#
# What it does: creates a kind cluster (one control plane, four workers, node image pinned in
# tools/lint/versions.conf), installs the chart with helm/ci/default.yaml and helm/ci/kind.yaml, waits
# until the four pods are ready, runs `helm test`, runs an S3 round trip from a pod inside the
# cluster through the Service (tools/ci/s3-smoke.sh and a 20 MiB multipart upload), checks the pod
# security settings, deletes one RustFS pod while a client keeps sending requests and checks that
# the Service answers again, then uninstalls and deletes the cluster.
#
# Needs kind, kubectl and helm on PATH and a Docker daemon (tools/ci/install-kind.sh installs the
# first two at the pinned versions).
#
# Environment (all optional):
#   K8S_CLUSTER        name of the kind cluster (rustfsha-ci-k8s)
#   K8S_USE_CLUSTER=1  use the cluster KUBECONFIG already points at; do not create or delete one
#   K8S_NODE_STATE_DIR host directory for the nodes' container and volume state. Needed when
#                      Docker's own storage is on ZFS: the kubelet cannot find the root file
#                      system there. Leave empty on GitHub runners.
#   K8S_MAX_GAP        longest allowed pause, in seconds, between two good answers while one pod is
#                      down (60)
#   K8S_LOAD_SECONDS   how long the client keeps sending requests (120)
#   CI_FAULT=1         allow no pause at all in the load check, so the run must FAIL
#   KEEP=1             leave the release and the cluster in place
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/../.." && pwd)"
# shellcheck source=lib.sh
. "${here}/lib.sh"
# shellcheck source=../lint/versions.conf
. "${root}/tools/lint/versions.conf"

cluster="${K8S_CLUSTER:-rustfsha-ci-k8s}"
ns="rustfs-ci"
rel="rustfs"
max_gap="${K8S_MAX_GAP:-60}"
load_secs="${K8S_LOAD_SECONDS:-120}"
# CI_FAULT=1 breaks the load check on purpose (no pause is allowed): the run must end in FAIL.
[[ -n "${CI_FAULT:-}" ]] && max_gap=0
kwork="$(mktemp -d)"
created=0
if [[ -z "${K8S_USE_CLUSTER:-}" ]]; then
  export KUBECONFIG="${kwork}/kubeconfig"
fi

kc() { kubectl -n "${ns}" "$@"; }

k8s_diag() {
  echo "--- cluster state"
  kubectl get nodes 2>&1 | head -10
  kc get pods -o wide 2>&1 | head -20
  kc get events --sort-by=.lastTimestamp 2>&1 | grep -v Normal | tail -10 | cut -c1-250
  local p
  for p in $(kc get pods -l "app.kubernetes.io/instance=${rel}" -o name 2>/dev/null | head -4); do
    echo "--- ${p}"
    kc logs "${p}" --tail=200 2>&1 | grep -E 'FATAL|ERROR|WARN' | tail -3 | cut -c1-300
  done
}

k8s_down() {
  [[ -n "${KEEP:-}" ]] && return 0
  helm uninstall "${rel}" -n "${ns}" >/dev/null 2>&1 || true
  kubectl delete ns "${ns}" --wait=false >/dev/null 2>&1 || true
  if [[ -z "${K8S_USE_CLUSTER:-}" && "${created}" == 1 ]]; then
    kind delete cluster --name "${cluster}" >/dev/null 2>&1 || true
    # Node state kept on the host would break the next cluster (stale kubelet and containerd files).
    if [[ -n "${K8S_NODE_STATE_DIR:-}" ]]; then rm -rf "${K8S_NODE_STATE_DIR:?}"/*; fi
  fi
  rm -rf "${kwork}"
}

# wait_phase POD PHASE SECONDS
wait_phase() {
  local i
  for ((i = 0; i < $3; i += 2)); do
    [[ "$(kc get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" == "$2" ]] && return 0
    [[ "$(kc get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" == Failed ]] && break
    sleep 2
  done
  echo "pod $1 did not reach $2" >&2
  kc logs "$1" --tail=30 >&2 || true
  return 1
}

# client_pod NAME SCRIPT ARGS...: run a script from the scripts ConfigMap in the AWS CLI image
# as an unprivileged user, with the credentials of the release and the Service as endpoint.
client_pod() {
  local name="$1"; shift
  local cmd='"bash"' a
  for a in "$@"; do cmd+=", \"${a}\""; done
  kc delete pod "${name}" --ignore-not-found --wait=true >/dev/null
  kc apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${name}
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 10002
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: client
      image: ${AWSCLI_IMAGE}
      command: [${cmd}]
      env:
        - {name: ENDPOINT, value: "http://${svc}:9000"}
        - {name: HOME, value: /tmp}
      envFrom:
        - secretRef: {name: rustfs-credentials}
      securityContext:
        allowPrivilegeEscalation: false
        capabilities: {drop: [ALL]}
      volumeMounts:
        - {name: scripts, mountPath: /scripts}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: scripts, configMap: {name: s3-scripts, defaultMode: 0555}}
    - {name: tmp, emptyDir: {}}
YAML
}

k8s_exit() {
  local rc=$?
  set +e
  if [[ "${rc}" -ne 0 ]]; then k8s_diag >&2; fi
  k8s_down
  exit "${rc}"
}
trap k8s_exit EXIT

step "Create the kind cluster"
if [[ -z "${K8S_USE_CLUSTER:-}" ]]; then
  if [[ -n "${K8S_NODE_STATE_DIR:-}" ]]; then rm -rf "${K8S_NODE_STATE_DIR:?}"/* 2>/dev/null || true; fi
  {
    echo "kind: Cluster"
    echo "apiVersion: kind.x-k8s.io/v1alpha4"
    echo "nodes:"
    for n in cp w1 w2 w3 w4; do
      if [[ "${n}" == cp ]]; then echo "  - role: control-plane"; else echo "  - role: worker"; fi
      echo "    image: ${KIND_NODE_IMAGE}"
      if [[ -n "${K8S_NODE_STATE_DIR:-}" ]]; then
        mkdir -p "${K8S_NODE_STATE_DIR}/${n}/containerd" "${K8S_NODE_STATE_DIR}/${n}/kubelet" "${K8S_NODE_STATE_DIR}/${n}/data"
        echo "    extraMounts:"
        echo "      - {hostPath: ${K8S_NODE_STATE_DIR}/${n}/containerd, containerPath: /var/lib/containerd}"
        echo "      - {hostPath: ${K8S_NODE_STATE_DIR}/${n}/kubelet, containerPath: /var/lib/kubelet}"
        echo "      - {hostPath: ${K8S_NODE_STATE_DIR}/${n}/data, containerPath: /var/local-path-provisioner}"
      fi
    done
  } >"${kwork}/kind.yaml"
  created=1
  kind create cluster --name "${cluster}" --config "${kwork}/kind.yaml" --kubeconfig "${KUBECONFIG}" --wait 180s
fi
# kind --wait only covers the control plane: wait for the workers as well.
# The API server can answer "unavailable" for a few seconds after the cluster is created.
for _ in $(seq 1 30); do
  kubectl wait --for=condition=Ready node --all --timeout=180s 2>/dev/null && break
  sleep 3
done
kubectl get nodes
[[ "$(kubectl get nodes --no-headers | grep -cw Ready)" == 5 ]]

step "Install the chart"
kubectl create namespace "${ns}" >/dev/null
kc create secret generic rustfs-credentials \
  --from-literal=RUSTFS_ACCESS_KEY="ci$(openssl rand -hex 8)" \
  --from-literal=RUSTFS_SECRET_KEY="$(openssl rand -hex 24)" >/dev/null
helm install "${rel}" "${root}/helm/rustfs-ha" -n "${ns}" \
  -f "${root}/helm/ci/default.yaml" -f "${root}/helm/ci/kind.yaml" --wait --timeout 8m
kc get pods -o wide
[[ "$(kc get pods -l "app.kubernetes.io/instance=${rel}" --no-headers | grep -c ' 1/1 .*Running')" == 4 ]]
svc="$(kc get svc -l "app.kubernetes.io/instance=${rel}" -o name | sed 's|^service/||' | grep -- '-svc$')"
echo "service: ${svc}"
nodes="$(kc get pods -l "app.kubernetes.io/instance=${rel}" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l | tr -d ' ')"
echo "RustFS pods run on ${nodes} different nodes"
[[ "${nodes}" == 4 ]]

step "helm test"
helm test "${rel}" -n "${ns}" --timeout 3m

step "Pod security settings"
kc get pods -l "app.kubernetes.io/instance=${rel}" -o json | python3 -c '
import json, sys
bad = []
for pod in json.load(sys.stdin)["items"]:
    spec = pod["spec"]
    psc = spec.get("securityContext", {})
    if psc.get("seccompProfile", {}).get("type") != "RuntimeDefault": bad.append(pod["metadata"]["name"] + ": seccomp")
    for c in spec["containers"] + spec.get("initContainers", []):
        sc = c.get("securityContext", {})
        if sc.get("runAsNonRoot") is not True and psc.get("runAsNonRoot") is not True: bad.append(c["name"] + ": runAsNonRoot")
        if sc.get("readOnlyRootFilesystem") is not True: bad.append(c["name"] + ": readOnlyRootFilesystem")
        if sc.get("allowPrivilegeEscalation") is not False: bad.append(c["name"] + ": allowPrivilegeEscalation")
        if sc.get("capabilities", {}).get("drop") != ["ALL"]: bad.append(c["name"] + ": capabilities")
    if any(v["name"].startswith("kube-api-access") for v in spec.get("volumes", [])): bad.append(pod["metadata"]["name"] + ": service account token mounted")
print("\n".join(bad) or "ok   non-root, read-only root, no capabilities, seccomp, no service account token")
sys.exit(1 if bad else 0)'

step "S3 round trip from inside the cluster"
kc create configmap s3-scripts \
  --from-file=s3-smoke.sh="${here}/s3-smoke.sh" \
  --from-file=s3-load.sh="${here}/k8s/s3-load.sh" \
  --from-file=s3-multipart.sh="${here}/k8s/s3-multipart.sh" >/dev/null
client_pod s3-smoke /scripts/s3-smoke.sh
wait_phase s3-smoke Succeeded 120
kc logs s3-smoke
client_pod s3-multipart /scripts/s3-multipart.sh "ci-multipart-$$"
wait_phase s3-multipart Succeeded 240
kc logs s3-multipart

step "Delete one RustFS pod under load"
client_pod s3-load /scripts/s3-load.sh "ci-load-$$" "${load_secs}"
for _ in $(seq 1 30); do
  [[ -n "$(kc logs s3-load 2>/dev/null | head -1)" ]] && break
  sleep 2
done
sleep 10
victim="$(kc get pods -l "app.kubernetes.io/instance=${rel}" -o name | sed -n 2p)"
echo "deleting ${victim}"
kc delete "${victim}" --wait=false
for _ in $(seq 1 90); do
  [[ "$(kc get pods -l "app.kubernetes.io/instance=${rel}" --no-headers | grep -c ' 1/1 .*Running')" == 4 ]] && break
  sleep 2
done
kc get pods -l "app.kubernetes.io/instance=${rel}"
[[ "$(kc get pods -l "app.kubernetes.io/instance=${rel}" --no-headers | grep -c ' 1/1 .*Running')" == 4 ]]
wait_phase s3-load Succeeded $((load_secs + 90))
kc logs s3-load >"${kwork}/load.log"
awk -v max="${max_gap}" '
  $3 == "200" { if (last && $1 - last > worst) worst = $1 - last; last = $1; good++; tail_bad = 0; next }
  $2 == "PUT" || $2 == "GET" { bad++; tail_bad++ }
  END {
    printf "requests: %d good, %d failed; longest pause between good answers: %.1f s; failures at the end: %d\n", good, bad, worst / 1000, tail_bad
    if (good < 20 || tail_bad > 0 || worst / 1000 > max) { print "load check failed" > "/dev/stderr"; exit 1 }
  }' "${kwork}/load.log"

step "Uninstall"
helm uninstall "${rel}" -n "${ns}" --wait
[[ -z "$(kc get statefulset -o name)" ]]
