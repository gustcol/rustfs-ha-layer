# rustfs-ha 1.0.7-ha.2

A pre-release on the same upstream RustFS 1.0.7 image as 1.0.7-ha.1, pinned by the same digest. This release
changes the consumer profile and the CI tooling; the full list is in [CHANGELOG.md](../CHANGELOG.md).

## Consumer profile

- Three more access checks in the acceptance script: a request signed more than 15 minutes off is refused,
  SSE-S3 and SSE-KMS requests are refused when no KMS is configured (nothing is stored), and the service key can
  list and abort its own multipart uploads.
- `INIT_EXTRA_MULTIPART_ACTIONS` now defaults to true. Before, the service key could start a multipart upload
  but not list or abort it, so an abandoned upload needed the root key to clean up. Set it to false for the old
  policy.
- The cluster compose runs the volume `prep` service, so the four node volumes belong to `CONSUMER_UID`.
  Acceptance on the cluster under uid 10002, with three node kill cycles: 51 passed, 0 failed, 1 skipped.
- An optional patched image upgrades the Alpine packages of the official image and keeps the RustFS binary byte
  for byte (same SHA-256). HIGH findings with a fix went from 7 (Trivy) and 13 (Grype) to 0. The official digest
  stays the default; whoever uses the patched image owns its rebuilds.

## Validation

Hosted CI was not available for this release. The same jobs ran on a Linux host instead: every lint job
(`tools/lint/run.sh --all --strict`, the Helm matrix and the upstream chart comparison, gitleaks on the history)
and every integration suite through `tools/ci/run-local.sh` (distributed, hardened, encryption, backup,
preflight, consumer, two-site, external KMS, HSM, KMS HA and the kind job). Two CI tooling bugs that only show on
such hosts were fixed on the way; see the changelog.
