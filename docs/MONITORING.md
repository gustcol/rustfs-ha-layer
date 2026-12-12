# Monitoring RustFS behind HAProxy

**Use this when:** you run RustFS 1.0.7 behind HAProxy, either as a distributed
cluster (topology A) or as one writer plus read-only replicas (topology B), and you
want alerts and a dashboard that match what these versions really export.

The rules, tests, dashboard and a demo stack are in
[`deploy/observability/`](../deploy/observability/README.md). That README has
the alert reference and one runbook section per alert. This page explains how the pieces
fit and what you cannot see.

## What gets scraped

RustFS 1.0.7 does not serve Prometheus metrics. It pushes OTLP to `RUSTFS_OBS_ENDPOINT`.
You need an OpenTelemetry Collector with a `prometheus` exporter, which the existing
`.docker/observability/otel-collector-config.yaml` already provides. Two exporter
settings matter: `send_timestamps: true` (the node-silent alert reads sample
timestamps) and `resource_to_telemetry_conversion` (so `rustfs_cluster_id` and
`rustfs_node` become labels). Set `OTEL_RESOURCE_ATTRIBUTES=rustfs.cluster.id=<name>` on
every node.

HAProxy 3.0 has a built-in exporter. Serve it from its own frontend with
`http-request use-service prometheus-exporter if { path /metrics }` and keep that port
off the public network, because it has no authentication.

Two consequences:

- `up` for the RustFS job is the state of the Collector, not of a RustFS node. A dead
  node is found through HAProxy (`haproxy_server_status`) and through stale samples
  (`RustFSNodeMetricsStale`).
- If HAProxy uses a `resolvers` section, a stopped container or removed pod becomes
  `MAINT` ("DNS NX status"), not `DOWN`. Alerts must treat "not UP" as down.

## What the alerts cover

| Area | Alerts |
|---|---|
| Availability | backend with no healthy server, server not UP, writer down (B), replica not ready (B), node not ready, node silent, scrape target down |
| Errors | 5xx ratio at HAProxy (warning and critical) and at RustFS, 4xx ratio at HAProxy |
| Latency | HAProxy average response time threshold, RustFS slow-request burn rate (fast and slow) |
| Saturation | HAProxy queueing, connect errors, health-check flapping |
| Storage | capacity high, critical and filling fast, offline drives, erasure set write quorum lost, heal backlog |
| Dependencies | KMS probe failing, certificate expiry (optional, needs the blackbox exporter) |
| Lifecycle | HAProxy restarted, RustFS restarted, restart loop |

Recording rules (prefix `rustfs_ha:`) hold the ratios and the capacity figure, so the
alerts and the dashboard read the same numbers.

## How to load it

Plain Prometheus: add `rules/rustfs-ha-alerts.yml` to `rule_files`, run
`promtool check rules` first. Prometheus Operator: the Helm chart has a new template,
`templates/prometheusrule-ha.yaml`, enabled with `prometheusRule.enabled=true` (the
values block to add is in the README). Dashboard: import `dashboards/rustfs-ha.json`
and pick your Prometheus data source.

Run the tests before you change a threshold:

```bash
cd deploy/observability
scripts/promtool.sh test rules tests/ha-alerts.test.yml
python3 -I scripts/check_ha_assets.py
```

## What is not covered

- **Replica lag or staleness.** No metric exists yet. The rules, tests and dashboard
  have a marked placeholder. Until it lands, nothing tells you how far a read-only
  replica is behind.
- **Certificate expiry.** Neither RustFS nor the HAProxy exporter exports it. Only an
  optional alert on the blackbox exporter's `probe_ssl_earliest_cert_expiry`.
- **Auth failures as such.** HAProxy and RustFS 1.0.7 only report the 4xx class. 401,
  403 and 404 look the same in metrics.
- **HAProxy latency as an SLO.** The exporter has averages and maxima, no histogram.
- **Fine RustFS latency.** The 1.0.7 request duration histogram has no bucket between
  0 and 5 seconds, so the burn alerts measure requests slower than 5 seconds.
- **Per-bucket and per-operation error rates.** HTTP metrics carry only `method` and
  `status_class`.
- **Real cluster failure modes in a live test.** The demo has two independent
  single-drive servers. Drive, quorum and heal alerts are unit tested against series
  shaped like real 1.0.7 output, not triggered on a live multi-node cluster.

Thresholds are starting points. None of them comes from a production baseline.
