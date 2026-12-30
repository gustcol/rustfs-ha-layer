# Helm chart

`rustfs-ha/` is a copy of the upstream RustFS chart (`helm/rustfs` at tag 1.0.7, commit
`03c8a1733`) with this project's changes applied. It has its own name so that it is never
mistaken for the upstream chart. The upstream license (Apache-2.0) applies; see `NOTICE` in the
repository root for attribution and the list of changes.

## Why a copy and not a wrapper

Upstream publishes its chart at `https://charts.rustfs.com` (chart version 1.0.7 for RustFS
1.0.7), so a wrapper chart with upstream as a dependency was the first option. It does not work
for the read-only replica mode: a parent chart can only pass values to a subchart, it cannot
change the subchart's templates. Read-only replicas need template changes in the Deployment
(read-only data mounts, `replicas` following `replicaCount` instead of `min 1`, scanner and heal
turned off, a per-pod log volume) and in the PVC (access mode). Helm 4 post-renderers would
need a plugin, and a Kustomize patch of the rendered Deployment would have to track upstream's
template output instead of its source.

Keeping it in sync costs one step per upstream release: update the working branch the chart is imported from to
the new tag, rerun `tools/import-layer.sh`, and run `make helm-upstream`, which fails until
`helm/upstream-deviations.txt` and `NOTICE` describe the new differences.

## Files

| Path | Owner |
|------|-------|
| `rustfs-ha/Chart.yaml` | this repository |
| everything else in `rustfs-ha/` | imported, do not edit here; change the source or `tools/import/rewrites.tsv` |
| `ci/*.yaml` | values used by `make helm` and CI |
| `upstream-deviations.txt` | files that differ from the published upstream chart |

## Use

```bash
kubectl create secret generic rustfs-credentials \
  --from-literal=RUSTFS_ACCESS_KEY="$(openssl rand -hex 12)" \
  --from-literal=RUSTFS_SECRET_KEY="$(openssl rand -hex 24)"
helm install rustfs ./helm/rustfs-ha --set secret.existingSecret=rustfs-credentials
```

The pods read the Secret through `envFrom`, so its keys are the variable names. Rendering
fails without credentials on purpose.

Values added by this project: `mode.standalone.readOnly`, `storageclass.dataAccessMode`,
`terminationGracePeriodSeconds`, `startupProbe`, `autoscaling`, `mtls.insecureSkipVerify`, and
`prometheusRule` (read with defaults, see `deploy/observability/README.md`). The read-only mode
renders, but RustFS 1.0.7 does not start on a read-only data directory; see
`docs/REPLICA-CONSISTENCY.md`.

## IAM master key

RustFS encrypts IAM records (users and their secret keys, service accounts, policies) on the data drives only
when `RUSTFS_IAM_MASTER_KEY` is set. Set `iamMasterKey.enabled=true` and give it a Secret you manage
(`iamMasterKey.existingSecret`, key `iam-master-key`, at least 32 characters). The chart mounts the key as a file
and starts the server through a wrapper, so the key is not in the Pod spec. It is off in `values.yaml` and on in
`values-production.yaml`, where rendering fails until a key is supplied. For a release that already has IAM users,
and for what a missing or wrong key does, read `docs/operations/iam-master-key.md`.

The service exposes the console port only when `config.rustfs.console_enable` is `"true"`.

## Installing on Kubernetes

The chart installs and runs on kind, the only kind of cluster it has been tried on. The test used (Kubernetes 1.37, one control plane and
four workers); CI repeats the install on every push (job "Kubernetes (kind)", `tools/ci/integration.sh kubernetes`).
Things to know before the first install:

- **Storage.** The chart asks for `storageclass.name: local-path`. Set it to a class your cluster has (kind:
  `standard`).
- **One disk per drive.** RustFS refuses to start when two of its drives are directories on the same physical disk
  ("local erasure endpoints must use distinct physical disks"). The default is four drives per pod for four replicas,
  so it needs four separate volumes per pod. With the node-local provisioners of kind and k3s every volume lives on
  the node's one disk, so set `drivesPerNode: 1` (four pods with one drive each is a four-drive erasure set on four
  nodes). `helm/ci/kind.yaml` does this.
- **Four nodes for four pods.** Pod anti-affinity is required, so four replicas need four schedulable nodes.
- **Production values.** `values-production.yaml` spreads pods over `topology.kubernetes.io/zone` with
  `DoNotSchedule`: label the nodes with a zone first or the pods stay Pending. It asks for 16 replicas and 2 CPUs and
  4 GiB per pod; lower `replicaCount` and `resources` for a small cluster.
- **`helm test`** needs a pod that can reach the Service. With `networkPolicy.enabled=true` the chart allows its own
  test pod.

```bash
helm install rustfs ./helm/rustfs-ha -f helm/ci/default.yaml -f helm/ci/kind.yaml
helm test rustfs
```

(`helm/ci/kind.yaml` expects a Secret named `rustfs-credentials` in the namespace, as in "Use" above.)

### What was tested on kind

Each row started from a clean namespace. Clients ran inside the cluster and used the Service.

| Check | Result |
|-------|--------|
| Distributed, 4 pods, `helm install --wait` | all pods Ready in about 45 s, one pod per node; `helm test` passes |
| S3 round trip through the Service | bucket, 1 MiB PUT, GET with the same hash, list, delete; 20 MiB multipart upload and download with the same hash |
| One pod deleted under steady PUT and GET load | no failed request in 488, longest pause between good answers 1.0 s, pod back in 16 s |
| Two pods deleted at once | 22 of 614 requests failed (21 PUT answered 503, one timed out), none after 3 s, pods back in 13 s |
| Two pods kept down (StatefulSet scaled to 2) | reads and listing still work, writes fail with 503 (SlowDown), and the remaining pods still report Ready. Back to four pods: old and new data readable |
| IAM master key | without the key a marker secret is found in plain text on the data volumes, with it it is not found; users survive restarts; an empty key stops the pods with a clear message; with every pod on a wrong key none becomes Ready (503, "IAM bootstrap retry failed"); rotation with the old key on a second line works |
| Standalone | works with `ReadWriteOnce` (`helm/ci/standalone.yaml` uses the default; `ReadWriteMany` needs a shared-storage class, and a node-local provisioner leaves the claim Pending). `helm install --wait` returns before the pod is ready (the Deployment allows one pod to be unavailable), so wait for the rollout yourself |
| `values-production.yaml` | with the worker-thread fix, works with 4 replicas, zone labels on the nodes, a Secret for the IAM key and no ingress. Not installed: the Certificate and Ingress path (needs cert-manager) and the PrometheusRule (needs the Prometheus Operator CRDs) |
| NetworkPolicy | enforced by kind's default network plugin: a pod without the allowed label, and a pod in another namespace, cannot reach the S3 port; an allowed pod can, also after a RustFS pod restarts; the console port is closed |
| Pod security | uid 10001, read-only root file system, no capabilities, `NoNewPrivs`, seccomp `RuntimeDefault`, no service account token mounted; the service account has no permissions |
| `helm upgrade` under load, then `helm rollback` | upgrade of the pod template took 198 s for 4 pods, 1 failed request in 748, longest pause 3.5 s; rollback restores the old spec; objects written before are identical afterwards |
| PodDisruptionBudget (`pdb.create=true`) | the first eviction is accepted, the second one right after is refused (429) |

Not covered: the encrypted stack, OpenBao and external KMS, and two-site replication have no Kubernetes version
yet; TLS inside the cluster (`tls`, `mtls`), the Gateway API and HPA objects were rendered only; no multi-zone or
real disk-failure tests; one Kubernetes version and one network plugin.

On a host whose Docker storage sits on ZFS the kubelet cannot start inside the kind nodes ("cannot find filesystem
info for device"); `tools/ci/k8s-kind.sh` takes `K8S_NODE_STATE_DIR` for that case.

