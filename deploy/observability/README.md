# RustFS HA observability: alert rules and dashboard

Alert rules, recording rules, unit tests and a Grafana dashboard for RustFS 1.0.7
behind HAProxy 3.0 or newer, in two layouts:

- **Topology A**: a distributed RustFS cluster behind HAProxy (backend `rustfs_distributed`).
- **Topology B**: one writer plus read-only replicas behind HAProxy. Writes go to
  backend `rustfs_writer`, reads to backend `rustfs_readonly`.

The conceptual overview, including what is not covered, is in
[docs/MONITORING.md](../../docs/MONITORING.md). This file is the reference and the
runbook.

## Contents

| Path | What it is |
|---|---|
| `rules/rustfs-ha-alerts.yml` | 13 recording rules and 29 alerts, plain Prometheus rule file |
| `tests/ha-alerts.test.yml` | `promtool test rules` unit tests, firing and non-firing case for every alert |
| `tests/fixtures/` | Real scrapes of RustFS 1.0.7 and HAProxy 3.0 used to shape the test series |
| `dashboards/rustfs-ha.json` | Grafana dashboard (classic JSON, `schemaVersion` 41) |
| `compose/` | Small stack to try everything: Prometheus, Grafana, HAProxy, two RustFS, a Collector |
| `scripts/` | `promtool.sh`, `check_ha_assets.py`, `gen_helm_rule.py`, `test-helm-rule.sh`, `capture-fixtures.sh`, `traffic.sh` |
| `../../helm/rustfs-ha/templates/prometheusrule-ha.yaml` | Generated `PrometheusRule` for the Prometheus Operator |

## How the metrics reach Prometheus

**RustFS 1.0.7 has no Prometheus endpoint.** It pushes OTLP metrics to the endpoint in
`RUSTFS_OBS_ENDPOINT`. A request to `/minio/v2/metrics/cluster`, `/rustfs/v2/metrics/cluster`
or `/metrics` returns 403 without credentials and 404 with valid S3 credentials on 1.0.7
(checked against the official image). The `rustfs-io-metrics` crate README says the same.
There is therefore no scrape path or scrape authentication to configure on RustFS itself.

The pipeline these rules assume is the one the repository already ships in
`.docker/observability/otel-collector-config.yaml`:

```
RustFS --OTLP--> OpenTelemetry Collector --prometheus exporter :8889--> Prometheus
```

Requirements on the Collector exporter, both already in the shipped config:

```yaml
exporters:
  prometheus:
    endpoint: "0.0.0.0:8889"
    send_timestamps: true            # RustFSNodeMetricsStale needs sample timestamps
    metric_expiration: 5m
    resource_to_telemetry_conversion:
      enabled: true                  # promotes rustfs.cluster.id and rustfs.node to labels
```

Give every RustFS node `OTEL_RESOURCE_ATTRIBUTES=rustfs.cluster.id=<name>` so the
`rustfs_cluster_id` label exists. The rules group by `rustfs_cluster_id` and
`rustfs_node` and do not depend on the scrape job or instance labels of the RustFS
series, which are the Collector's.

The Prometheus `up` metric for the RustFS scrape job describes the **Collector**, not
RustFS. A dead RustFS node does not make `up` drop. `RustFSNodeMetricsStale` and
`HAProxyServerDown` exist for that reason.

### HAProxy exporter

HAProxy 3.0 has a built-in exporter, available in the official images. Add a frontend
that serves it (this is what `compose/haproxy.cfg` does):

```haproxy
frontend prometheus
    bind *:8405
    http-request use-service prometheus-exporter if { path /metrics }
    no log
```

The exporter has no authentication. Bind it to an internal interface, or put an ACL or
a firewall rule in front of it. The metric names below were captured from HAProxy
3.0.30; the HAProxy 3.0 exporter has no `haproxy_backend_up` or `haproxy_server_up`.
Status is `haproxy_backend_status{state="UP|DOWN"}` and
`haproxy_server_status{state="UP|DOWN|MAINT|DRAIN|NOLB"}`, one series per state with
value 0 or 1.

Scrape configuration:

```yaml
scrape_configs:
  - job_name: haproxy
    static_configs: [{targets: ["haproxy.example.internal:8405"]}]
  - job_name: rustfs            # the Collector
    static_configs: [{targets: ["otel-collector.example.internal:8889"]}]
```

Leave `honor_labels` at its default. The Collector exposes `job="RustFS"` and
`instance=<node>` on its samples; with the default they are renamed to
`exported_job` and `exported_instance`, so the scrape job label stays `rustfs`. The
alert for a down scrape target matches `job=~"haproxy.*|rustfs.*"`.

## Names the rules assume

| Thing | Default | Change it |
|---|---|---|
| HAProxy backends | `rustfs_distributed`, `rustfs_writer`, `rustfs_readonly` | search and replace in the rules, or Helm values |
| HAProxy frontends | `rustfs_frontend*` | same |
| Scrape jobs for `ScrapeTargetDown` | `haproxy*`, `rustfs*` | same |
| Blackbox job (certificate alerts) | `blackbox*` | same |

These match `deploy/haproxy/distributed.cfg` and `deploy/haproxy/readonly.cfg`
from the earlier HA study. The writer backend name `rustfs_writer` is new; use whatever
your configuration calls it.

## Loading the rules

### Plain Prometheus

```yaml
# prometheus.yml
rule_files:
  - /etc/prometheus/rules/rustfs-ha-alerts.yml
```

Check before reloading:

```bash
scripts/promtool.sh check rules rules/rustfs-ha-alerts.yml
scripts/promtool.sh test rules tests/ha-alerts.test.yml
```

`scripts/promtool.sh` uses a local `promtool` if present, otherwise the pinned
`prom/prometheus` image through Docker. Then `curl -X POST :9090/-/reload`
(needs `--web.enable-lifecycle`) or send SIGHUP.

Route the alerts in Alertmanager by the `severity` label (`critical`, `warning`,
`info`). To avoid a warning and a critical firing for the same thing, add an
inhibition:

```yaml
inhibit_rules:
  - source_matchers: ['alertname="HAProxy5xxRatioCritical"']
    target_matchers: ['alertname="HAProxy5xxRatioHigh"']
    equal: ['proxy']
  - source_matchers: ['alertname="RustFSCapacityCritical"']
    target_matchers: ['alertname=~"RustFSCapacityHigh|RustFSCapacityFillingFast"']
    equal: ['rustfs_cluster_id']
  - source_matchers: ['alertname="HAProxyBackendNoHealthyServer"']
    target_matchers: ['alertname="HAProxyServerDown"']
    equal: ['proxy']
```

### Prometheus Operator (Helm)

The chart gets a new template, `templates/prometheusrule-ha.yaml`, which renders a
`PrometheusRule` only when `prometheusRule.enabled` is true. It reads the flag with
`default dict`, so it works without changing `values.yaml`. To document and enable
it, add this block to `helm/rustfs-ha/values.yaml`:

```yaml
# PrometheusRule with HA alerts (needs the Prometheus Operator CRDs).
# Rules come from deploy/observability/rules/rustfs-ha-alerts.yml.
prometheusRule:
  enabled: false
  # namespace: monitoring           # default: the release namespace
  labels: {}                        # often needs the operator's ruleSelector label,
                                    # for example: {release: kube-prometheus-stack}
  # runbookUrl: https://example.invalid/runbooks   # base for the runbook annotation
  # scrapeJobRegex: "haproxy.*|rustfs.*"
  # blackboxJobRegex: "blackbox.*"
  # haproxy:
  #   backendRegex: "rustfs_(distributed|writer|readonly)"
  #   readBackendRegex: "rustfs_(distributed|readonly)"
  #   writerBackend: rustfs_writer
  #   readonlyBackend: rustfs_readonly
  #   frontendRegex: "rustfs_frontend.*"
```

Install with `--set prometheusRule.enabled=true`. The template is generated from the
plain rules file so the two never drift:

```bash
python3 -I scripts/gen_helm_rule.py           # regenerate after editing the rules
python3 -I scripts/gen_helm_rule.py --check   # exit 1 if out of date
scripts/test-helm-rule.sh                     # render with helm, run promtool on the result
```

Without the chart you can apply the same rules from the plain file by wrapping them in
a `PrometheusRule` yourself (`spec.groups` takes the same list as `groups:`).

## Dashboard

`dashboards/rustfs-ha.json` is classic dashboard JSON with `schemaVersion` 41. Grafana
13.0 migrates it to its own schema (42) when it loads. It has no `uid` and no
hardcoded datasource: every panel uses the `${DS_PROMETHEUS}` datasource variable.

Import: Dashboards, New, Import, upload the file, pick your Prometheus data source.
Or provision it from disk (`compose/grafana/provisioning/dashboards/ha.yml` shows how;
a provisioned dashboard resolves the variable to the default data source). The
dashboard uses the recording rules, so load the rules first. Variables: `cluster`,
`backend`, `frontend`.

Sections: overview stats and active alerts, HAProxy (server state, response classes,
ratios, queue, connection errors, timings, flapping, failed checks), RustFS (readiness,
sample age, requests, failures, slow-request share, capacity, drives, erasure sets,
heal queue, KMS probe, uptime), a placeholder for replica lag, and optional certificate
expiry.

## Try it

```bash
cd compose
cp .env.example .env     # then fill every value, for example with: openssl rand -hex 16
docker compose -p rustfsha-observ up -d
../scripts/traffic.sh ok 40
```

All ports bind to loopback. Defaults: HAProxy A on 18080, HAProxy B on 18081, HAProxy
exporter on 18405, Collector on 18889, Prometheus on 19090, Grafana on 13000
(variables `HAPROXY_A_PORT` and so on in `.env`). The two RustFS containers are
independent single-node servers, not a cluster, so a read of an object that was written
to the other one returns 404. That is a property of the demo, not of the alerts.

Drills (Prometheus evaluates every 5 seconds in the demo; the `for:` times are the real
ones):

```bash
docker compose -p rustfsha-observ stop rustfs-b   # server down, backend without healthy server
docker compose -p rustfsha-observ stop rustfs-a   # writer down, everything 503
../scripts/traffic.sh ok 20                       # keep traffic flowing so the 5xx ratio exists
docker compose -p rustfsha-observ start rustfs-a rustfs-b
```

Stop the stack with `docker compose -p rustfsha-observ down -v`.

What was exercised live, with timings, is listed at the end of this file.

## Alert reference

Severity: `critical` pages, `warning` opens a ticket, `info` is context. Thresholds
are starting points chosen without a production baseline. Tune them.

### HAProxy

| Alert | Severity | For | Condition | Why this threshold |
|---|---|---|---|---|
| `HAProxyBackendNoHealthyServer` | critical | 1m | `haproxy_backend_status{state="DOWN"} == 1` for distributed and readonly backends | Two failed checks at 2s plus one minute. Every request to that backend gets a 503. |
| `HAProxyServerDown` | warning | 2m | server not UP while the backend is UP | Redundancy lost but traffic flows. Two minutes avoids paging on a quick restart. |
| `RustFSWriterDown` | critical | 1m | `rustfs_writer` backend DOWN (topology B) | Writes fail completely. |
| `RustFSReplicaNotReady` | warning | 2m | readonly server check status `L7STS` (answers, not 200) | Distinguishes "up but not ready" from "unreachable". |
| `HAProxy5xxRatioHigh` | warning | 10m | 5xx share of frontend responses above 2% | A slow leak. Ten minutes filters retries and rollouts. |
| `HAProxy5xxRatioCritical` | critical | 5m | above 20% | One in five requests fails. |
| `HAProxy4xxRatioHigh` | warning | 15m | 4xx share above 25% and at least 0.2 req/s | S3 clients get some 404s normally. Tune up if yours probe for missing keys. |
| `HAProxyBackendResponseSlow` | warning | 10m | `haproxy_backend_response_time_average_seconds > 1` | Average time to first response byte. Not an SLO burn, see below. |
| `HAProxyBackendQueueing` | warning | 3m | `haproxy_backend_current_queue > 0` | Requests only queue when every server is saturated or gone. |
| `HAProxyBackendConnectionErrors` | warning | 5m | more than 0.1 connect errors per second | A few errors are normal during restarts; sustained ones are not. |
| `HAProxyServerFlapping` | warning | 0m | 3 or more UP to DOWN transitions in 15m | Seen under saturation in the earlier study. |
| `HAProxyRestarted` | info | 0m | process started less than 5 minutes ago | Context for other alerts. |

### RustFS

| Alert | Severity | For | Condition |
|---|---|---|---|
| `RustFSNodeNotReady` | warning | 2m | `rustfs_runtime_readiness_ready == 0` |
| `RustFS5xxRatioHigh` | warning | 10m | 5xx failures over requests above 2% |
| `RustFSLatencyBudgetBurnFast` | critical | 2m | over 14.4% of requests slower than 5s in both 5m and 1h |
| `RustFSLatencyBudgetBurnSlow` | warning | 15m | over 6% slower than 5s in both 30m and 6h |
| `RustFSCapacityHigh` | warning | 15m | used over 80% of usable capacity |
| `RustFSCapacityCritical` | critical | 5m | over 90% |
| `RustFSCapacityFillingFast` | warning | 30m | linear projection over 6h reaches 100% within 24h, and already above 50% |
| `RustFSDrivesOffline` | warning | 5m | `rustfs_cluster_health_drives_offline_count > 0` |
| `RustFSErasureSetWriteQuorumLost` | critical | 1m | `rustfs_cluster_erasure_set_health == 0` |
| `RustFSHealBacklog` | warning | 0m | `rustfs_heal_mrf_queue_depth` above zero for 30 minutes straight |
| `RustFSKmsProbeFailing` | critical | 2m | `rustfs_kms_probe_consecutive_failures >= 3` |
| `RustFSProcessRestarted` | warning | 0m | process start time less than 15 minutes ago |
| `RustFSRestartLoop` | critical | 0m | start time changed 3 or more times in 30m on one series |
| `RustFSNodeMetricsStale` | critical | 1m | newest sample older than 180s |

The latency burn thresholds follow the usual multiwindow pattern for a 99% target
(14.4 and 6 times the 1% budget). The 180 second staleness limit is six times the
default 30 second system metrics interval.

### Monitoring itself

| Alert | Severity | For | Condition |
|---|---|---|---|
| `ScrapeTargetDown` | critical | 2m | `up == 0` for jobs matching `haproxy*` or `rustfs*` |
| `CertificateExpiresSoon` | warning | 1h | `probe_ssl_earliest_cert_expiry` less than 14 days away |
| `CertificateExpiresVerySoon` | critical | 10m | less than 3 days away |

### Recording rules

All are in group `rustfs-ha-recording`, prefixed `rustfs_ha:`.

| Rule | Meaning |
|---|---|
| `haproxy_frontend_responses:rate5m`, `haproxy_frontend_requests:rate5m` | Client-visible responses per second by frontend and class |
| `haproxy_frontend_5xx_ratio:rate5m`, `haproxy_frontend_4xx_ratio:rate5m` | Ratios, only while traffic exists |
| `haproxy_backend_servers_up` | Servers in state UP per backend |
| `rustfs_http_requests:rate5m`, `rustfs_http_5xx_ratio:rate5m` | RustFS request rate and 5xx ratio per cluster |
| `rustfs_http_slow_ratio:rate5m`, `:rate30m`, `:rate1h`, `:rate6h` | Share of requests slower than 5 seconds |
| `capacity_used_ratio` | Worst node view of used over usable capacity per cluster |
| `node_metrics_age_seconds` | Seconds since each node last reported |

### Latency: what exists and what does not

- **HAProxy has no latency histogram.** The exporter only has averages over the last
  1024 requests (`haproxy_backend_response_time_average_seconds`,
  `..._total_time_average_seconds`) and maxima. `HAProxyBackendResponseSlow` is a plain
  threshold on the average. There is no SLO burn alert on HAProxy response time.
- RustFS 1.0.7 has `rustfs_http_server_request_duration_seconds`, a real histogram.
  Its buckets are the OpenTelemetry defaults (0, 5, 10, 25, 50, 75, 100, 250, 500, 750,
  1000, 2500, 5000, 7500, 10000), and the unit is seconds, so the first useful boundary
  is 5 seconds. Every request faster than 5 seconds lands in one bucket. The burn alerts
  therefore measure the share of requests slower than 5 seconds. That catches a stuck or
  overloaded node but not a move from 10 ms to 800 ms. Large object transfers over 5
  seconds also count as slow, so exclude or tune for batch workloads.

## Runbooks

Each section: what it means, what to check, what usually fixes it.

### HAProxyBackendNoHealthyServer

All servers of a backend fail their health checks. HAProxy returns 503 for that
backend. Look at `haproxy_server_check_status` (or the stats page) per server. `L4CON`
or `L4TOUT`: the process or the network is gone, check the container or host and
`ss -ltn` on the node. `L7STS`: RustFS answers but `/health/ready` is not 200, so check
`curl -s :9000/health/ready` on a node, which lists the degraded reasons (storage, IAM,
lock quorum, peers). Fix the node, not the check. In topology A, if two or more nodes
are down in a small cluster, look for a shared cause (network, a bad deploy).

### HAProxyServerDown

One server is not UP while the backend still has others. With a `resolvers` section,
HAProxy turns a server whose DNS name stopped resolving into MAINT ("DNS NX status"),
so a stopped container shows as MAINT, not DOWN. That is why the alert tests "not UP".
It also fires for servers an operator put in MAINT or DRAIN; silence it for planned
work. Check the HAProxy log for the reason, then the RustFS process and its disks.

### RustFSWriterDown

Topology B. The writer backend is DOWN, so every write fails while reads from replicas
may continue. Check the writer process and `/health/ready` on it. If the data volume is
shared with the replicas, do not start a second writer until you are certain the first
one is stopped: two writers on one volume corrupt data. Replicas serve stale-free reads
only if the volume is shared; if they replicate, expect them to fall behind while the
writer is out (there is no lag metric yet, see the placeholder below).

### RustFSReplicaNotReady

Topology B. A replica process runs and answers the readiness check with something other
than 200, so HAProxy keeps it out of rotation. Typical causes are the data volume not
mounted or not readable, IAM still loading after a restart, or lock or peer quorum
missing. Run `curl -si :9000/health/ready` on the replica and read `degradedReasons`.
If it never becomes ready after a restart, read its startup log.

### HAProxy5xxRatioHigh

More than 2% of client-visible responses are 5xx. HAProxy counts 503s it generates
itself, so first check whether a backend has no healthy server. Compare with
`rustfs_ha:rustfs_http_5xx_ratio:rate5m`: both high means RustFS is failing requests
(see `RustFS5xxRatioHigh`), only HAProxy high means 502, 503 or 504 from the proxy path:
timeouts, queueing, connection errors, a draining node. The critical variant is the
same question at 20%.

### HAProxy4xxRatioHigh

A sustained share of 4xx. HAProxy and RustFS 1.0.7 only report the class, so you
cannot separate auth failures (401, 403) from missing keys (404) in metrics. Check the
HAProxy access log or the RustFS audit log for the codes. Common causes: a rotated
access key still used by a client (403), clock skew above 15 minutes breaking
signatures (403), a client that probes for objects with HEAD (404), a scanner.

### HAProxyBackendResponseSlow

The average time from request sent to the first response byte, over the last 1024
requests, is above 1 second. Look at disk latency and CPU on the RustFS nodes, the
"Share of requests slower than 5 seconds" panel, and whether a node is healing or
scanning heavily. Compare with the queue and connect timings on the same dashboard to
rule out the proxy. See "Latency" above for why this is a threshold and not a burn rate.

### HAProxyBackendQueueing

Requests are waiting for a free server connection. Either servers are slow, a server is
at its `maxconn`, or servers were lost and the rest are saturated. Queued requests that
wait longer than `timeout queue` become 503. Check `haproxy_server_current_sessions`
against `haproxy_server_limit_sessions`, then RustFS latency.

### HAProxyBackendConnectionErrors

HAProxy cannot open connections to servers. Check that RustFS listens on the configured
port, the server's accept queue and file descriptor limit, and network or DNS problems
between HAProxy and the node. A restart produces a short burst; a sustained rate does not.

### HAProxyServerFlapping

A server went DOWN three or more times in 15 minutes (`haproxy_server_check_up_down_total`
counts UP to DOWN transitions). Under saturation the readiness endpoint can miss the
check timeout while the node is alive. Check CPU and disk saturation on the node and
the `timeout check`, `fall` and `rise` settings. Raising the timeout hides the symptom;
find the load first.

### HAProxyRestarted

HAProxy started in the last 5 minutes. Normal after a planned reload or deploy. If it
was not planned, read the service logs for an out-of-memory kill, a bad configuration
or a crash. Context only, severity info.

### RustFSNodeNotReady

The node's own readiness gauge is 0: storage, IAM, lock quorum or peer health is not
ready. HAProxy drops the node through `/health/ready`. Read `degradedReasons` from the
health endpoint on that node, then its logs. If several nodes report not ready at once,
suspect the network between them or a shared dependency.

### RustFS5xxRatioHigh

RustFS itself returns 5xx for more than 2% of requests. Check `RustFSDrivesOffline`,
`RustFSErasureSetWriteQuorumLost` and `RustFSKmsProbeFailing` first, because they are
common causes. Then node logs for internal errors, and whether a single node is the
source (the failure counter has no per-node alert, but the dashboard shows rates per
status class).

### RustFSLatencyBudgetBurn

Two alerts, fast (critical) and slow (warning). Too many requests take longer than 5
seconds. Rule out a batch job or very large objects first. Then check disk latency,
node CPU, network between nodes, and a heal or scanner backlog. The metric is coarse,
see "Latency" above.

### RustFSCapacityHigh

Used capacity is above 80% (warning) or 90% (critical, same runbook). The value is the
worst node view of `used / usable_total`. Add capacity, or expire data with lifecycle
rules, before it reaches 90%. Nearly full erasure-coded sets heal slowly and writes
start to fail. The used and free byte panels show growth.

### RustFSCapacityFillingFast

A linear fit over the last 6 hours reaches 100% within 24 hours. Find what is writing:
a new bucket, a replication catch-up, a runaway client. If it is expected, order
capacity now. A one-off bulk load can trigger it and then stop.

### RustFSDrivesOffline

The node reporting the cluster view sees drives that are not online. The count includes
drives on nodes it cannot reach. Use `rustfs_cluster_drive_runtime_state` (labels
`server`, `drive`, `state`) to see which, then the disk, mount, or node. Redundancy is
reduced until they return and heal finishes.

### RustFSErasureSetWriteQuorumLost

An erasure set has fewer online drives than its write quorum, so writes to it fail.
`rustfs_cluster_erasure_set_read_health` tells you whether reads still work. Bring the
missing drives or nodes back. Do not restart healthy nodes meanwhile: that lowers the
online count further. Topology A only: a single-writer topology B with one drive has no
erasure set to lose.

### RustFSHealBacklog

The MRF heal queue never reached zero in 30 minutes. Healing is not keeping up or is
blocked, often by an offline drive or peer. Check `rustfs_heal_mrf_queue_depth`,
`rustfs_heal_mrf_queue_bytes`, offline drives, and heal logs. The queue refills while
the cause persists.

### RustFSKmsProbeFailing

The synthetic KMS round trip failed three rounds in a row, so encrypted reads and
writes fail on this node. Check the KMS backend (Vault or AWS): reachability, token or
credentials, seal state. The upstream rules in
`.docker/observability/prometheus-rules/rustfs-kms-alerts.yml` cover the backend
operation metrics and are complementary. This metric exists only when a KMS backend is
configured and the probe is enabled (`RUSTFS_KMS_PROBE_INTERVAL_SECS`, 0 disables it).
It was not available in the demo capture.

### RustFSProcessRestarted

A RustFS process started less than 15 minutes ago. Fires on planned rollouts too. If
nobody restarted it, check the container or pod for out-of-memory kills and read the
last log lines before the exit. Drive errors at startup are a common reason.

### RustFSRestartLoop

The same series saw its start time change three times in 30 minutes. Read the log tail
before each exit, memory limits, drive mounts, and configuration. Consider stopping the
loop if each start triggers heavy heal or scan work. If a restart changes `rustfs_node`
(for example a new pod IP before the stable name is known), the series is new each time
and this alert cannot see it; `RustFSProcessRestarted` still does.

### RustFSNodeMetricsStale

No sample from this node for more than 3 minutes while the Collector may be fine. Likely
the RustFS process is down or cannot reach the OTLP endpoint. Check the process, then
the endpoint and network. It resolves one hour after the node's last sample, so a node
removed on purpose keeps this alert for an hour; silence it.

### ScrapeTargetDown

Prometheus cannot scrape a target. For `rustfs` the target is the OpenTelemetry
Collector, so RustFS metrics are blind until it is back. For `haproxy` it is the
exporter frontend. All alerts that read the missing metrics are silent while this
fires, so treat it as urgent.

### CertificateExpiresSoon

Certificate expiry is not exported by RustFS 1.0.7 or by the HAProxy exporter. These
alerts read `probe_ssl_earliest_cert_expiry` from the Prometheus blackbox exporter and
do nothing if you do not run it. A probe module and scrape job:

```yaml
# blackbox.yml
modules:
  https_2xx:
    prober: http
    http: {valid_status_codes: [200, 403], method: GET}
# prometheus.yml
scrape_configs:
  - job_name: blackbox
    metrics_path: /probe
    params: {module: [https_2xx]}
    static_configs: [{targets: ["https://s3.example.com/health"]}]
    relabel_configs:
      - {source_labels: [__address__], target_label: __param_target}
      - {source_labels: [__param_target], target_label: instance}
      - {target_label: __address__, replacement: "blackbox-exporter:9115"}
```

Renew the certificate on HAProxy (and on RustFS if it terminates TLS itself) and reload.
The metric name and the series shape in the unit tests come from the blackbox exporter
documentation; they were not captured live here.

## Placeholder: replica staleness (topology B)

Another piece of work will provide a replica lag or staleness signal. No metric is
defined for it yet, and nothing in the rules, tests or dashboard measures it. The rules
file has a commented group `rustfs-ha-replica-lag` and the dashboard has a text panel
for it. When the metric exists: add it to the fixtures and to
`scripts/check_ha_assets.py`, write an alert with a firing and a non-firing unit test,
add a runbook section here, and replace the dashboard text panel.

## Checks

```bash
scripts/promtool.sh check rules rules/rustfs-ha-alerts.yml
scripts/promtool.sh test rules tests/ha-alerts.test.yml
python3 -I scripts/check_ha_assets.py     # dashboard lint, metrics exist in fixtures, runbook per alert
python3 -I scripts/gen_helm_rule.py --check
scripts/test-helm-rule.sh                 # same promtool tests against the Helm-rendered rules
```

`check_ha_assets.py` verifies that the dashboard is valid JSON, that every datasource is
the `${DS_PROMETHEUS}` variable, that no IP address, URL or local path is present, that
every `rustfs_*` and `haproxy_*` metric in the rules and the dashboard appears in the
captured fixtures (two documented exceptions), that every alert has a unit test that
expects it to fire, and that every alert has a runbook heading here.

## Fixtures

`tests/fixtures/` holds scrapes from the demo stack (container IPs replaced by
`node-1`, `node-2`):

| File | Content |
|---|---|
| `rustfs-1.0.7-metric-names.txt` | Every metric name and type RustFS 1.0.7 exported (533) |
| `haproxy-3.0-metric-names.txt` | Same for HAProxy 3.0.30 |
| `rustfs-1.0.7-scrape.prom`, `haproxy-3.0-scrape.prom` | Healthy state, trimmed to the families used here |
| `*-degraded.prom` | One backend stopped (server in MAINT, backend DOWN, 503s counted) |
| `*-alldown.prom` | Both servers stopped, writer backend DOWN |

Refresh with `scripts/capture-fixtures.sh [label]` against a running demo.

## Not covered

- **Replica staleness or lag** (placeholder above).
- **Certificate expiry** from RustFS or HAProxy: no metric exists. Only the optional
  blackbox probe.
- **401 and 403 separated from 404**: both sources only expose the 4xx class.
- **HAProxy latency SLO burn**: no histogram in the HAProxy exporter.
- **Finer RustFS latency**: the 1.0.7 histogram has no bucket between 0 and 5 seconds.
- **Per-bucket or per-S3-operation errors**: 1.0.7 HTTP metrics only have `method` and
  `status_class`. `rustfs_api_requests_total{name="s3:GetObject"}` has no result label.
- **A real multi-node cluster**: the demo uses two independent single-drive servers.
  Erasure set, offline drive and quorum alerts are tested with series shaped like the
  1.0.7 output and were not triggered live. Node IDs, drive labels and the cluster-scope
  metrics are the real ones from a single-node scrape.
- **KMS backend operation metrics**: covered by the upstream
  `rustfs-kms-alerts.yml`. This work adds only the probe alert.
- **Flapping under real saturation**: unit tested, not reproduced live.
- **Alertmanager routing and receivers**: not included.
- **TLS between HAProxy and RustFS**: the demo and the fixtures are plain HTTP.

## Verified live in the demo stack

Run with Prometheus 3.17.0, Grafana 13.0.2, HAProxy 3.0.30, RustFS 1.0.7 and
OpenTelemetry Collector 0.140.1. See the end of this section for the result table.

Times are local wall clock from one run (Prometheus evaluating every 5 seconds, real
`for:` values). Traffic ran continuously through both HAProxy frontends.

| Time | Action | Observed |
|---|---|---|
| 14:16:31 | stop `rustfs-b` | `HAProxyBackendNoHealthyServer` (readonly backend, its only server) firing at 14:17:51 |
| 14:21:10 | (same) | `HAProxyServerDown` for `node1` in the distributed backend, `RustFSNodeMetricsStale` at 14:21:16 |
| 14:22:19 | (503s from HAProxy) | `HAProxy5xxRatioCritical` on the topology B frontend, then `HAProxyBackendConnectionErrors` |
| 14:24:14 | stop `rustfs-a` | `RustFSWriterDown` and `HAProxyBackendNoHealthyServer` (distributed) at 14:25:27 |
| 14:26:27 | start both | server, backend and writer alerts resolved within 45 seconds; `RustFSProcessRestarted` fired for both nodes |
| 14:32:13 | traffic stopped earlier, windows drained | 5xx and connection error alerts resolved |

Findings from the run that shaped the rules:

- A stopped container does not become DOWN in HAProxy. With a `resolvers` section it
  goes to MAINT ("DNS NX status"). The first version of `HAProxyServerDown` matched
  `state="DOWN"` and stayed silent. It now matches "not UP".
- HAProxy's own 503 responses (no server available) are counted in
  `haproxy_frontend_http_responses_total{code="5xx"}`, so the ratio alert sees them.
- `timestamp(last_over_time(x[1h]))` returns the evaluation time, not the sample time.
  `RustFSNodeMetricsStale` uses `max_over_time(timestamp(x)[1h:1m])` instead.
- The Collector keeps serving a stopped node's samples for `metric_expiration` (5m),
  with their original timestamps, so a node that dies is visible as stale, not absent.

Not exercised live: `RustFSReplicaNotReady` (needs a replica that answers 503 on
`/health/ready`), `HAProxyServerFlapping`, `HAProxyBackendQueueing`, `HAProxyBackendResponseSlow`,
the latency burn alerts, capacity, drive, erasure set, heal, KMS and certificate alerts.
Those have unit tests only. The dashboard was provisioned into Grafana 13.0.2 and every
query was run through Grafana's query API with no errors. It was not inspected visually.
