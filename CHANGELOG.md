# Changelog

## Unreleased

First import of the layer for RustFS 1.0.7.

- Compose stacks for the distributed cluster and the read-only replica variants, with HAProxy
  configs (HAProxy 3.2 for the base stacks).
- Encrypted stacks with hybrid post-quantum TLS and SSE through OpenBao Transit.
- Alert rules, unit tests, a Grafana dashboard and a PrometheusRule template.
- Helm chart `rustfs-ha`, derived from upstream's chart at 1.0.7 with a read-only standalone mode,
  an HPA and production values. Deviation from upstream: backend certificate verification in the
  Traefik ServersTransport is on (upstream turns it off); `mtls.insecureSkipVerify` turns it off
  explicitly and NOTES.txt warns.
- Chart defaults that differ from upstream: no ingress, console off, no service account token,
  RuntimeDefault seccomp, resource requests, init image pinned by digest, optional NetworkPolicy.
  Ingress paths without `servicePort` go to the S3 API, and `ingress.tls.certManager.enabled`
  now renders a cert-manager Certificate.
- `values-production.yaml` publishes the S3 API (not the console), needs a certificate issuer,
  and its spread constraint selects the chart's real pod labels.
- Performance harness, without results yet.
- Import tool, publication checks and CI.
