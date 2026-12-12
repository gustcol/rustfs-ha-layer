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

## Sizing Prometheus

Measured on the four-node cluster of the live tests (RustFS 1.0.7, HAProxy 3.0.30, the
rules and recording rules of this directory, Prometheus 3.17.0, scrape and evaluation
interval 5 seconds). The numbers come from `prometheus_tsdb_*` metrics and `du` after 47
minutes of data, with a second instance using 10 minute blocks so that compacted blocks
could be measured without waiting two hours.

| Measured | Value |
|---|---|
| Active series | about 23,000: RustFS 21,600 (about 5,400 per node), HAProxy 1,100, blackbox 60, recording rules 35 |
| Biggest families | `rustfs_io_get_object_stage_duration_seconds_bucket` 5,200 series, then `..._by_size_bucket` 750 and four more histograms at 450 to 650 each |
| Compacted chunk data | 1.7 bytes per sample |
| Compacted block with index (10 minute blocks) | 3.8 bytes per sample; the index cost is per block, so 2 hour blocks cost less per sample (about 2 bytes per sample) |
| Write-ahead log, with compression | 4.75 bytes per sample |
| Disk before the first compaction (WAL, head chunks) | 6.0 bytes per sample |
| Memory | 196 to 223 MB resident for 23,000 series, about 9 KB per series (heap 5 to 8 KB per series) |

Formula, with `S` active series, `I` scrape interval in seconds, `R` retention in hours:

```
samples_per_hour = S * 3600 / I
blocks_bytes     = samples_per_hour * R * 2
wal_head_bytes   = samples_per_hour * 2.5 * 6       # up to about 2.5 hours of recent data
disk_peak        = blocks_bytes + wal_head_bytes
```

Per series and hour at 5 seconds (720 samples): about 1.4 KB in blocks and 4.3 KB while the
data is still in the WAL and head. For 23,000 series:

| Scrape interval | Samples per hour | Blocks per retained hour | WAL and head (2.5 h) | Disk for 12 h retention |
|---|---|---|---|---|
| 5 s | 16.6 M | 33 MB | 250 MB | about 650 MB |
| 15 s | 5.5 M | 11 MB | 83 MB | about 220 MB |
| 30 s | 2.8 M | 5.5 MB | 42 MB | about 110 MB |
| 60 s | 1.4 M | 2.8 MB | 21 MB | about 55 MB |

Notes:

- **Series count is the lever, and it is mostly RustFS.** The 5 second scrape interval is
  the test setting; the rules need no more than 30 or 60 seconds. If you do not use the
  per-stage latency histograms, drop them with `metric_relabel_configs` on the RustFS job
  (`action: drop`, `regex: rustfs_io_get_object_stage_duration_seconds.*|rustfs_internal_stage_duration_ms.*|rustfs_system_network_internode_operation.*_ms.*`);
  that removes roughly a third of the series. The dashboard and the rules do not use them.
- **`--storage.tsdb.retention.size` counts the WAL and head chunks but deletes only blocks.**
  Set it above the WAL and head peak (about 250 MB here, reached every 2 hours), or
  Prometheus drops every block and still uses the space. The shipped value is 2GB for the
  cluster stack and 1GB for the demo stack, with time limits of 12h and 6h. While a
  compaction runs, source and result blocks coexist, so the volume needs headroom above the
  limit. A Docker named volume has no quota of its own: the limit is what protects the host.
- **A tmpfs is the wrong place for it.** A 256 MB tmpfs at 5 seconds and 23,000 series is
  full after about 2 hours (WAL and head alone reach 250 MB), which is what happened in
  the combined battery. Use a named volume and set the size limit.
- **Memory** needs about 10 KB per active series plus the query load. The stacks give
  Prometheus 768 MB to 1 GB.
- **Docker networks.** Each compose project network takes an address block from Docker's
  default pools. The combined encrypted and monitoring stack now uses six networks; on a
  shared host with many projects, check that the pools are not exhausted
  (`docker network ls | wc -l`) or set `default-address-pools` in the Docker daemon
  configuration.

## What an integrating stack must provide

The rules and the dashboard select series by these names and labels. Anything not listed
(server names, node host names, ports, TLS between HAProxy and RustFS) does not matter.

| Needed | Used by | If it is missing |
|---|---|---|
| HAProxy 3.0 or newer with the built-in exporter (`prometheus-exporter` service) | all `haproxy_*` rules | HAProxy alerts and panels are empty |
| HAProxy backend named `rustfs_distributed` (topology A) or `rustfs_readonly` (reads in topology B), label `proxy` | `HAProxyBackendNoHealthyServer`, `HAProxyServerDown`, queue, connection error, response time, flapping alerts; dashboard `backend` variable | those alerts never fire for a differently named backend |
| HAProxy backend named `rustfs_writer` | `RustFSWriterDown` only | the alert never fires; harmless in a stack that has no writer backend |
| HAProxy health check with `option httpchk` on `/health/ready` | `RustFSReplicaNotReady` reads check status `L7STS` of the `rustfs_readonly` servers | that alert cannot fire |
| HAProxy frontend whose name starts with `rustfs_frontend`, label `proxy` | `HAProxy5xxRatioHigh`, `HAProxy5xxRatioCritical`, `HAProxy4xxRatioHigh`, recording rules, dashboard `frontend` variable | the ratio alerts never fire. Rename the frontend or change the regex (Helm value `prometheusRule.haproxy.frontendRegex`) |
| Scrape jobs whose names start with `haproxy` and `rustfs` (the second is the Collector) | `ScrapeTargetDown` | a target that is down is not reported; adjust `scrapeJobRegex` |
| Label `rustfs_cluster_id` on RustFS metrics (`OTEL_RESOURCE_ATTRIBUTES=rustfs.cluster.id=<name>` on every node, Collector `resource_to_telemetry_conversion`) | every RustFS rule | aggregation by cluster fails and alerts do not group |
| Label `rustfs_node` (RustFS sets it itself) | per-node alerts | per-node alerts lose their identity |
| Collector exporter with `send_timestamps: true` | `RustFSNodeMetricsStale` | a dead node is not noticed for five minutes |
| RustFS with a KMS backend and the probe enabled | `RustFSKmsProbeFailing` | the alert cannot fire (no series); upstream KMS rules are separate |
| Blackbox exporter job named `blackbox*` probing a path HAProxy answers itself | certificate alerts | no certificate alerts; adjust `blackboxJobRegex` |

The encrypted stack renames its backends to `rustfs_distributed` and `rustfs_readonly`.
Nothing else in the rules or the dashboard needs a backend it does not have: the writer
alert and the writer panels stay quiet when `rustfs_writer` does not exist. The rules were
written against HAProxy 3.0.30; check the metric names against your HAProxy version
(`curl .../metrics`) before relying on a newer one, for example 3.2.

## How each alert was verified

"Fired live" means the alert reached the firing state on a real four-node distributed
RustFS 1.0.7 cluster (two drive directories per node, local KMS backend) behind HAProxy
3.0.30, using the drills in the README, on 2026-12-12 (all dates and times below). The label set of the live alert
matched the rule in every case. `RustFSHealResponsibilitiesHeld` was added and verified on a second, fresh cluster the same day. Times are UTC from a poller with about 3 seconds of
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
| `RustFSHealBacklog` | unit test only | - | - | Changed after the live run: it now looks at repair work only (queue depth minus held responsibilities). The first version fired on 2026-12-12 from the held ones, which is not repair work. On a fresh four-node cluster the active queue stayed at zero, so the new version could not be fired live |
| `RustFSHealResponsibilitiesHeld` | fired live (fresh four-node cluster, 2026-12-12) | 20:56:07 | not cleared (3 nodes held 65, 98 and 26 responsibilities for the 35 minutes observed) | node paused 12 minutes while writes continued; the held ones need an operator and do not clear when the node returns |
| `RustFSKmsProbeFailing` | fired live | 14:59:59 | 15:00:23 | chmod 000 on the key directory, local KMS backend |
| `RustFSProcessRestarted` | fired live | 14:47:48 | 14:53:54 | after restarts |
| `RustFSRestartLoop` | fired live | 15:22:32 | 15:49:40 | node restarted three times in about 3 minutes |
| `RustFSNodeMetricsStale` | fired live | 14:31:14 | 15:31:14 | node stopped; also for IPs that moved between nodes after a restart |
| `ScrapeTargetDown` | fired live | 15:28:31 | 15:30:41 | Collector stopped for 4 minutes |
| `CertificateExpiresSoon` | fired live | 16:16:08 | still firing | certificate valid 10 days |
| `CertificateExpiresVerySoon` | fired live | 14:27:28 | 14:38:10 | certificate valid 2 days |

Alerts that could not be fired live: `RustFSHealBacklog` (see its row). Things the live run could not show:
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
- **An active heal backlog.** On 1.0.7 the writes made while a node was away became held
  responsibilities, not queued work, so `RustFSHealBacklog` was never fired live. Held ones
  are covered by `RustFSHealResponsibilitiesHeld`.

Thresholds are starting points. None of them comes from a production baseline.
