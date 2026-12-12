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

Three consequences:

- `up` for the RustFS job is the state of the Collector, not of a RustFS node. A dead
  node is found through HAProxy (`haproxy_server_status`) and through stale samples
  (`RustFSNodeMetricsStale`).
- Use the S3 counter and the GetObject histogram, not the generic `rustfs_http_server_*`
  metrics: the generic ones also count node to node RPC (hundreds of requests per second on
  four nodes). Prometheus 3 stores the histogram label `le` as `1.0` where the Collector
  exports `1`; the rules match both.
- If HAProxy uses a `resolvers` section, a stopped container or removed pod becomes
  `MAINT` ("DNS NX status"), not `DOWN`. Alerts must treat "not UP" as down.

## What the alerts cover

| Area | Alerts |
|---|---|
| Availability | backend with no healthy server, server not UP, writer down (B), replica not ready (B), node not ready, node silent, scrape target down |
| Errors | 5xx ratio at HAProxy (warning and critical) and at RustFS (S3 requests only), 4xx ratio at HAProxy |
| Latency | HAProxy average response time threshold, GetObject slow-request burn rate (fast and slow) |
| Saturation | HAProxy queueing, connect errors, health-check flapping |
| Storage | capacity high, critical and filling fast, offline drives, erasure set write quorum lost, heal backlog |
| Dependencies | KMS probe failing, certificate expiry (optional, needs the blackbox exporter) |
| Lifecycle | HAProxy restarted, RustFS restarted, restart loop |

Recording rules (prefix `rustfs_ha:`) hold the ratios and the capacity figure, so the
alerts and the dashboard read the same numbers.

## How each alert was verified

"Fired live" means the alert reached the firing state on a real four-node distributed
RustFS 1.0.7 cluster (two drive directories per node, local KMS backend) behind HAProxy
3.0.30, using the drills in the README, on 2026-12-12 (all dates and times below). The label set of the live alert
matched the rule in every case. Times are UTC from a poller with about 3 seconds of
resolution. Every alert also has a promtool unit test with a firing and a non-firing
case.

Test conditions to keep in mind: all nodes ran on one host, node failures were container
stop, pause and CPU limits, and the capacity alerts were driven on a separate four-node
cluster with 256 MB RAM-backed drives.

| Alert | Verified | First firing (UTC) | Cleared (UTC) | Notes |
|---|---|---|---|---|
| `HAProxyBackendNoHealthyServer` | fired live | 14:39:07 | 14:44:08 | fired for the read-only and distributed backends when only one node was left |
| `HAProxyServerDown` | fired live | 14:29:07 | 14:38:07 | stopped nodes show as MAINT (DNS NX), the alert tests not UP |
| `RustFSWriterDown` | fired live | 14:39:13 | 14:47:48 | node1 stopped |
| `RustFSReplicaNotReady` | fired live | 14:40:07 | 14:47:42 | node2 running but without read quorum answered 503 on /health/ready (L7STS) |
| `HAProxy5xxRatioHigh` | fired live | 14:43:41 | 14:56:43 | HAProxy 503s plus RustFS 503s while quorum was lost, and again under the CPU limit |
| `HAProxy5xxRatioCritical` | fired live | 14:39:13 | 14:55:42 | same |
| `HAProxy4xxRatioHigh` | fired live | 15:41:44 | 15:59:43 | 75 percent unsigned requests at about 8 req/s |
| `HAProxyBackendResponseSlow` | fired live | 15:07:28 | 15:18:46 | nodes limited to 0.02 CPU, 80 parallel GET clients, about 8 s average |
| `HAProxyBackendQueueing` | fired live | 15:03:18 | 15:03:24 | fired once, for 6 seconds (the queue went to zero as servers dropped out) |
| `HAProxyBackendConnectionErrors` | fired live | 14:43:23 | 14:55:21 | quorum loss and CPU limit |
| `HAProxyServerFlapping` | fired live | 14:27:07 | 14:32:26 | also fired for 11 minutes after the cluster start, before the 15 minute start guard was added |
| `HAProxyRestarted` | fired live | 14:21:08 | 14:22:26 | after the HAProxy reload |
| `RustFSNodeNotReady` | fired live | 14:40:13 | 14:47:48 | node2 alone, read quorum lost |
| `RustFS5xxRatioHigh` | fired live | 14:47:12 | 14:48:12 | S3 counter outcome 5xx while write quorum was lost |
| `RustFSLatencyBudgetBurnFast` | fired live | 15:03:15 | 15:21:44 | GetObject slower than 1 s under the CPU limit |
| `RustFSLatencyBudgetBurnSlow` | fired live | 15:13:45 | 15:45:45 | same, 15 minutes later |
| `RustFSCapacityHigh` | fired live | 14:41:44 | 15:55:45 | on the RAM-backed capacity cluster, 84 percent. The main cluster also fired because its drives sit on a host file system that reached 86 percent (not caused by this test) |
| `RustFSCapacityCritical` | fired live | 15:06:43 | 15:55:45 | capacity cluster at 95 percent |
| `RustFSCapacityFillingFast` | fired live | 14:55:42 | 15:55:45 | capacity cluster while it was being filled |
| `RustFSDrivesOffline` | fired live | 14:32:05 | 14:48:43 | one node stopped, two drives |
| `RustFSErasureSetWriteQuorumLost` | fired live | 14:35:03 | 14:43:05 | two of four nodes stopped (4 of 8 drives); a cluster start also raised it for about 6 seconds with the old 1 minute for |
| `RustFSHealBacklog` | fired live | 14:56:55 | still firing | fired 30 minutes after a node was stopped. The queue did not drain after the node came back, so it kept firing |
| `RustFSKmsProbeFailing` | fired live | 14:59:59 | 15:00:23 | chmod 000 on the key directory, local KMS backend |
| `RustFSProcessRestarted` | fired live | 14:47:48 | 14:53:54 | after restarts |
| `RustFSRestartLoop` | fired live | 15:22:32 | 15:49:40 | node restarted three times in about 3 minutes |
| `RustFSNodeMetricsStale` | fired live | 14:31:14 | 15:31:14 | node stopped; also for IPs that moved between nodes after a restart |
| `ScrapeTargetDown` | fired live | 15:28:31 | 15:30:41 | Collector stopped for 4 minutes |
| `CertificateExpiresSoon` | fired live | 16:16:08 | still firing | certificate valid 10 days |
| `CertificateExpiresVerySoon` | fired live | 14:27:28 | 14:38:10 | certificate valid 2 days |

Alerts that could not be fired live: none. Things the live run could not show:
replica lag (no metric), certificate expiry exported by RustFS or HAProxy (no metric),
and any failure that needs more than one host (network partitions, slow disks).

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
- **Certificate expiry from RustFS or HAProxy.** Neither exports it. The alerts read the
  blackbox exporter's `probe_ssl_earliest_cert_expiry`, which exists only while the probe
  gets an HTTP answer, so probe a path that HAProxy answers itself.
- **Auth failures as such.** HAProxy and RustFS 1.0.7 only report the 4xx class. 401,
  403 and 404 look the same in metrics.
- **HAProxy latency as an SLO.** The exporter has averages and maxima, no histogram.
- **Latency of operations other than GetObject.** Only GetObject has a latency histogram
  in 1.0.7. The generic HTTP histogram also counts node to node traffic and is not used.
- **Per-bucket error rates.** The S3 counter has the operation and the outcome class.
- **Failures that need more than one host.** All nodes of the test cluster shared one
  machine. Partitions, slow disks and clock skew were not reproduced.
- **KMS backends other than local.** The probe alert was driven against the local
  backend. Vault and AWS were not exercised, and the upstream KMS backend rules were not
  re-tested here.
- **Heal progress.** In the live run the heal queue did not shrink after the missing node
  returned, so `RustFSHealBacklog` kept firing. What the queue holds, and how to clear it,
  was not investigated.

Thresholds are starting points. None of them comes from a production baseline.
