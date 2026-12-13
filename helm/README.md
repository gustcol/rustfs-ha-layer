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
