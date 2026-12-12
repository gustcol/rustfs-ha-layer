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
| `rules/rustfs-ha-alerts.yml` | 14 recording rules and 30 alerts, plain Prometheus rule file |
| `tests/ha-alerts.test.yml` | `promtool test rules` unit tests, firing and non-firing case for every alert |
| `tests/fixtures/` | Real scrapes of RustFS 1.0.7 and HAProxy 3.0 used to shape the test series |
| `dashboards/rustfs-ha.json` | Grafana dashboard (classic JSON, `schemaVersion` 41) |
| `compose/` | Small stack to try everything: Prometheus, Grafana, HAProxy, two independent RustFS, a Collector |
| `compose-cluster/` | Four-node distributed RustFS behind HAProxy, a Collector, Prometheus, blackbox exporter, local KMS, plus a small RAM-backed cluster for the capacity alerts. Used for the live drills |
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

Two kinds of HTTP metrics exist and they are not interchangeable. The generic
`rustfs_http_server_*` family counts every request the server answers, including node to
node RPC: on a four node cluster that is hundreds of POSTs per second, with their own
failure class (`status_class="transport"`). Client traffic only is in
`rustfs_s3_http_requests_total{method,op,outcome}`. The rules use the S3 counter for the 5xx
ratio, and the GetObject histogram `rustfs_io_get_object_request_duration_seconds` for
latency.

The Prometheus `up` metric for the RustFS scrape job describes the **Collector**, not
RustFS. A dead RustFS node does not make `up` drop. `rustfs_node` is the node's IP address
on the networks tested (container IPs), so it changes when a container gets another IP. `RustFSNodeMetricsStale` and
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
or send SIGHUP (`kill -HUP`, or `docker compose kill -s HUP prometheus`). The demo stacks do
not enable `--web.enable-lifecycle`: it opens an unauthenticated reload and quit endpoint.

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
./prepare.sh             # .env with generated credentials, Grafana password in secrets/
docker compose -p rustfsha-observ up -d
../scripts/traffic.sh ok 40
```

Published by default, on loopback only: HAProxy A on 18080, HAProxy B on 18081 and
Grafana on 13000 (behind its login; the admin password is in `secrets/grafana_admin_password`
and Grafana reads it from the file itself with `$__file{}` (the `__FILE` environment suffix would export the value into the process environment); Grafana's own
`/metrics` is off). Prometheus, the Collector exporter and the HAProxy metrics port are not
published. To reach them from the host (the fixture capture script needs this), add the
opt-in override, which publishes Prometheus on 19090, the exporter on 18889 and HAProxy
metrics on 18405:

```bash
docker compose -p rustfsha-observ -f docker-compose.yml -f docker-compose.expose.yml up -d
```

Port variables (`HAPROXY_A_PORT` and so on) go in `.env`. The two RustFS containers are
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

## Exposing Prometheus safely

Prometheus, the Collector's Prometheus exporter and the HAProxy exporter have no
authentication. Anyone who can reach them can read every metric, and Prometheus also
serves its configuration, targets and (if enabled) admin endpoints. The stacks here keep
all three on the compose network and publish only Grafana, which has a login. If you need
Prometheus from outside the host, add one of these first:

- **A reverse proxy with authentication and TLS** in front of Prometheus (nginx, Caddy,
  Traefik, an OIDC proxy). Bind Prometheus itself to loopback or an internal network only.
- **Prometheus's own web config** with basic auth and TLS. Create `web.yml`:

  ```yaml
  tls_server_config:
    cert_file: /etc/prometheus/tls/server.crt
    key_file: /etc/prometheus/tls/server.key
  basic_auth_users:
    ops: <bcrypt hash, for example from: htpasswd -nBC 12 "" | tr -d ':\n'>
  ```

  Start Prometheus with `--web.config.file=/etc/prometheus/web.yml`, mount the file and the
  certificate read-only, and give Grafana the credentials in its data source
  (`basicAuth: true`, with the password from a secret file). Scrape jobs that talk to a
  protected target need `basic_auth` and `tls_config` as well.

Keep `--web.enable-lifecycle` and `--web.enable-admin-api` off. Do not publish the exporter
(port 8889) or the HAProxy exporter (port 8405): Prometheus scrapes them over the network.
Keep Grafana's `/metrics` off (`GF_METRICS_ENABLED=false`) or protect it with
`GF_METRICS_BASIC_AUTH_USERNAME` and `GF_METRICS_BASIC_AUTH_PASSWORD` set to a `$__file{...}` reference (not the `__FILE` suffix).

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
| `HAProxyServerFlapping` | warning | 0m | 3 or more UP to DOWN transitions in 15m, ignored for 15 minutes after an HAProxy start | Seen under saturation in the earlier study; reproduced live. |
| `HAProxyRestarted` | info | 0m | process started less than 5 minutes ago | Context for other alerts. |

### RustFS

| Alert | Severity | For | Condition |
|---|---|---|---|
| `RustFSNodeNotReady` | warning | 2m | `rustfs_runtime_readiness_ready == 0` |
| `RustFS5xxRatioHigh` | warning | 10m | S3 requests with `outcome="5xx"` over all S3 requests above 2% |
| `RustFSLatencyBudgetBurnFast` | critical | 2m | over 14.4% of GetObject requests slower than 1s in both 5m and 1h |
| `RustFSLatencyBudgetBurnSlow` | warning | 15m | over 6% slower than 1s in both 30m and 6h |
| `RustFSCapacityHigh` | warning | 15m | used over 80% of usable capacity |
| `RustFSCapacityCritical` | critical | 5m | over 90% |
| `RustFSCapacityFillingFast` | warning | 30m | linear projection over 6h reaches 100% within 24h, and already above 50% |
| `RustFSDrivesOffline` | warning | 5m | `rustfs_cluster_health_drives_offline_count > 0` |
| `RustFSErasureSetWriteQuorumLost` | critical | 3m | `rustfs_cluster_erasure_set_health == 0` |
| `RustFSHealBacklog` | warning | 0m | repair work (`rustfs_ha:heal_mrf_active`, queue depth minus held responsibilities) above zero for 30 minutes straight |
| `RustFSHealResponsibilitiesHeld` | warning | 0m | `rustfs_heal_mrf_unverified_legacy` above zero for 30 minutes straight |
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
| `rustfs_s3_requests:rate5m`, `rustfs_s3_5xx_ratio:rate5m` | S3 client request rate and 5xx ratio per cluster |
| `rustfs_get_slow_ratio:rate5m`, `:rate30m`, `:rate1h`, `:rate6h` | Share of GetObject requests slower than 1 second |
| `heal_mrf_active` | Heal queue depth minus held (unverified) responsibilities: repair work still waiting |
| `capacity_used_ratio` | Worst node view of used over usable capacity per cluster |
| `node_metrics_age_seconds` | Seconds since each node last reported |

### Latency: what exists and what does not

- **HAProxy has no latency histogram.** The exporter only has averages over the last
  1024 requests (`haproxy_backend_response_time_average_seconds`,
  `..._total_time_average_seconds`) and maxima. `HAProxyBackendResponseSlow` is a plain
  threshold on the average. There is no SLO burn alert on HAProxy response time.
- **RustFS GetObject has a real histogram**, `rustfs_io_get_object_request_duration_seconds`,
  with buckets from 0.1 ms to 10 s. It measures the time until the response starts, so a
  slow client reading a large body does not count. The burn alerts use "slower than 1
  second" on that histogram. PutObject and the other operations have no histogram of their
  own.
- **The generic `rustfs_http_server_request_duration_seconds` histogram** has the default
  OpenTelemetry boundaries (0, 5, 10, 25, ... seconds), counts node to node RPC, and has
  only `status_class`. It is not used by the rules.
- **`le` label values:** the Collector exports `le="1"`, Prometheus 3 stores `le="1.0"`.
  The rules match both (`le=~"1|1.0"`). A rule written against `le="1"` silently matches
  nothing on Prometheus 3, and promtool unit tests with hand-written series will not
  catch it. This was found on the live cluster.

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
check timeout while the node is alive (reproduced by limiting nodes to 0.02 CPU). Counts
in the first 15 minutes after an HAProxy start are ignored, because HAProxy starts its
servers before RustFS is ready. Check CPU and disk saturation on the node and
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

RustFS returns 5xx for more than 2% of S3 requests (`rustfs_s3_http_requests_total`,
node to node traffic excluded). Check `RustFSDrivesOffline`,
`RustFSErasureSetWriteQuorumLost` and `RustFSKmsProbeFailing` first, because they are
common causes. Then node logs for internal errors, and whether a single node is the
source (the failure counter has no per-node alert, but the dashboard shows rates per
status class).

### RustFSLatencyBudgetBurn

Two alerts, fast (critical) and slow (warning). Too many GetObject requests take longer
than 1 second to start answering. Check node CPU (a CPU limit or a noisy neighbor starves
RustFS first), disk latency, network between nodes, and a heal or scanner backlog. The
HAProxy response time and queue panels show whether the proxy sees the same slowness.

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

Objects are waiting for repair and the list has not reached zero in 30 minutes. Healing is
not keeping up or is blocked, often by an offline drive or peer. Check
`RustFSDrivesOffline` and the node alerts, `rustfs_heal_mrf_queue_bytes`, and the heal logs. The value is the queue depth minus the held
responsibilities (see the next section), because the held ones never drain by themselves.
On the four-node test cluster this alert could not be fired live: writes made while a node
was away went straight to held responsibilities and the active queue stayed at zero. It is
unit tested only.

### RustFSHealResponsibilitiesHeld

`rustfs_heal_mrf_queue_depth` is not a work queue. It adds the best-effort repair queue and
the held responsibilities, which are partial writes (made while a drive or node was missing)
whose repair RustFS cannot prove without an independent digest. Held responsibilities stay
until an operator acts, and a node that comes back does not clear them. This explains what
looked like a heal queue that "does not drain" in the first live run: after a node returned,
the depth stayed at 65, 98 and 26 on three nodes for more than 20 minutes while the cluster
summary API (`GET /rustfs/admin/v4/heal/mrf/cluster`) reported `activeResponsibilityCount: 0`,
`bestEffortQueueDepth: 0` and `heldCount` equal to the depth, and `rustfs_heal_mrf_unverified_legacy`
equalled `rustfs_heal_mrf_queue_depth` on every node. The metric is not stale and the behavior
is documented in `docs/operations/mrf-responsibilities.md`, so no upstream defect was found.
What to do: list them (`GET /rustfs/admin/v4/heal/mrf/responsibilities`, admin credentials),
then refresh, recheck or accept them with the actions endpoint, or run the bounded integrity
audit, as that document describes. Expect this alert after any outage that overlapped writes.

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
removed on purpose keeps this alert for an hour; silence it. `rustfs_node` is an IP
address on the tested networks: when containers get different IPs after a restart, the
old IP shows up as a silent node for an hour. This happened in the live run.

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
The metric exists only when the probe gets an HTTP response, so a probe that waits on a
slow or dead backend has no `probe_ssl_earliest_cert_expiry` and the alert resets. The
cluster stack therefore probes a path that HAProxy answers itself (`monitor-uri`). The
metric name and its meaning (earliest NotAfter, in Unix seconds) match the blackbox
exporter documentation and a live capture (`tests/fixtures/blackbox-0.28-probe-cluster.prom`).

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

`tests/fixtures/` holds scrapes from the stacks (container IPs replaced by `node-N`):

| File | Content |
|---|---|
| `rustfs-1.0.7-metric-names.txt` | Every metric name and type the four-node cluster exported (657, KMS included) |
| `haproxy-3.0-metric-names.txt`, `blackbox-0.28-metric-names.txt` | Same for HAProxy 3.0.30 and the blackbox exporter |
| `*-scrape.prom` | Two independent servers behind HAProxy (demo stack), trimmed to the families used |
| `*-scrape-degraded.prom`, `*-scrape-alldown.prom` | Demo stack with one, then all servers stopped |
| `*-scrape-cluster.prom` | Four-node cluster, healthy, with the KMS probe metrics |
| `*-scrape-cluster-node4-down.prom` | Four-node cluster with one node stopped |
| `blackbox-0.28-probe-cluster*.prom` | Blackbox probe of a TLS endpoint with a short-lived test certificate. These two captures hit a path RustFS answered with 403 and 503, so `probe_success` is 0; the point is that `probe_ssl_earliest_cert_expiry` is present with the certificate's NotAfter |

The Collector exports histogram `le` as `5`; Prometheus 3 stores `5.0`. Refresh with
`scripts/capture-fixtures.sh [label]` (set `STACK=compose-cluster` for the cluster stack).

## Four-node cluster stack

`compose-cluster/` runs what the drills below used: four RustFS nodes with two drive
directories each (erasure set of 8, write quorum 5, read quorum 4), HAProxy with both
topologies, the Collector, Prometheus with these rules, the blackbox exporter, a local
KMS backend (shared key directory) and an optional four-node cluster on 256 MB RAM-backed
drives for the capacity alerts.

```bash
cd compose-cluster
sudo ./prepare.sh                  # data dirs for uid 10001, .env (0600), Grafana secret, two test certificates
X='-f docker-compose.yml -f docker-compose.expose.yml'   # expose Prometheus etc. on loopback (tests)
docker compose -p rustfsha-observ $X up -d
docker compose -p rustfsha-observ $X --profile cap up -d cap1 cap2 cap3 cap4   # capacity cluster
```

Notes for running it on a shared host:

- Two drive directories on one device are refused by RustFS; the stack sets
  `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true`. Never do that in production.
- AppArmor: containers use `docker-default`. On the test host (kernel 7 with AppArmor 4)
  that profile denies AF_UNIX socket creation and RustFS panics at start ("failed to create
  UnixStream"). There, load the profile `rustfs-hardening-default` from the hardening
  branch (the stock profile plus a `unix,` rule) and set
  `RUSTFS_APPARMOR_PROFILE=rustfs-hardening-default` in `.env`. All services of the stack
  ran under it in the tests. Never use `apparmor=unconfined`.
- Every service runs non-root with all capabilities dropped, a read-only root filesystem,
  CPU and memory limits, and loopback-only ports. Prometheus has no HTTP reload endpoint.
  Published by default: the two HAProxy edge ports and Grafana. Add
  `-f docker-compose.expose.yml` to publish Prometheus, the exporter, the HAProxy metrics
  port and the blackbox exporter on loopback for tests.
- Grafana's admin password is a Docker secret file read with `$__file{}` (not the `__FILE`
  suffix, which exports the value into the Grafana process environment); `prepare.sh` generates it; Grafana's `/metrics` is disabled.
- Prometheus data is on a named volume with `--storage.tsdb.retention.size` (default 2GB)
  next to the time limit. See the sizing section in `docs/MONITORING.md`.
- Images are pinned by tag and digest.

Drills used (all with `docker`, no host changes):

| Goal | How |
|---|---|
| Drives offline | stop or pause one node |
| Write quorum lost | take two nodes away (4 of 8 drives left) |
| Read quorum lost, node and replica not ready | leave one node running |
| Held heal responsibilities | write while a node is paused for 12 minutes, then unpause it |
| Restart loop | `docker restart` one node three times within 30 minutes |
| Slow responses, queueing, burn rates | `docker update --cpus 0.02` on three nodes and about 80 parallel small GET clients |
| Server flapping | the same CPU limit with 1 second health check timeouts |
| KMS probe failing | `chmod 000` on the shared key directory, then restore it |
| Capacity | write 30 MB objects into the RAM-backed cluster up to 84%, then 95% |
| 4xx ratio | a loop of unsigned and signed GETs |
| Scrape target down | stop the Collector for four minutes |
| Certificate expiry | two HAProxy listeners with certificates valid 2 and 10 days |

## Not covered

- **Replica lag or staleness** (placeholder above).
- **Certificate expiry from RustFS or HAProxy:** no metric exists. Only the blackbox probe.
- **401 and 403 separated from 404:** both sources only expose the 4xx class.
- **HAProxy latency SLO burn:** no histogram in the HAProxy exporter.
- **Latency of operations other than GetObject:** no histogram.
- **Per-bucket error rates:** the S3 counter has `op` and `outcome`, not the bucket.
- **Real multi-site or multi-host behavior:** all nodes of the test cluster share one host
  and one kernel. Network partitions and slow disks were simulated only by stopping,
  pausing and CPU limiting containers.
- **KMS backend operation metrics:** covered by the upstream `rustfs-kms-alerts.yml`. This
  work adds only the probe alert. Only the local backend was exercised, not Vault or AWS.
- **Alertmanager routing and receivers:** not included.
- **TLS between HAProxy and RustFS:** the stacks and fixtures are plain HTTP behind HAProxy.

## Live results

See the table in [docs/MONITORING.md](../../docs/MONITORING.md) for each alert and the
detailed timings below. Test host: a shared server, four RustFS 1.0.7 nodes in containers,
Prometheus 3.17.0 (evaluating every 5 seconds, real `for:` values), HAProxy 3.0.30,
Collector 0.140.1, blackbox exporter 0.28.0, all on 2026-12-12. Times are UTC, taken from a
poller that logs alert state changes every 3 seconds, so each time has about 3 seconds of
error. "Resolved" is the first poll where the alert was gone.

Drills, in order (every action was logged):

| Time (UTC) | Action |
|---|---|
| 14:26:53 | stop node4 |
| 14:33:00 | stop node3 (2 nodes down, write quorum lost expected) |
| 14:38:01 | stop node1 (only node2 left: read quorum lost, writer down) |
| 14:44:00 | start node1 node3 |
| 14:47:29 | start node1 node3 node4 together (node1/node3 could not start alone: peer name node4 did not resolve) |
| 14:48:55 | pause node4 (heal window start; steady writes continue) |
| 14:51:22 | start 60 slow readers (20 MB at 3 MB/s, over 5 s each) + stop steady load |
| 14:55:31 | haproxy drill config: check timeout 6s (throttled node must keep passing checks); reload |
| 14:57:04 | throttle node1-3 to 0.02 CPU (was 2.0) + 80 parallel GET clients |
| 14:57:19 | break KMS: chmod 000 on the shared key dir (probe must fail) |
| 15:00:01 | restore KMS key dir permissions |
| 15:00:56 | cap4: write two more 30 MB objects (to about 95 percent) |
| 15:16:00 | stop GET load; restore node1-3 CPU to 2.0 |
| 15:16:18 | resume throttle 0.02 CPU on node1-3 and 80 GET clients (slow burn needs for: 15m) |
| 15:16:29 | stop GET load again; restore node1-3 CPU to 2.0 (burn fast and slow had already fired) |
| 15:16:48 | unpause node4 (end of heal window) |
| 15:18:41 | haproxy cfg: monitor-uri for TLS probes, check timeout back to 1s; prometheus reload (HUP) |
| 15:19:32 | restart node2 (round 1 of 3) |
| 15:20:53 | restart node2 (round 2 of 3) |
| 15:22:21 | restart node2 (round 3 of 3) |
| 15:25:28 | recreate haproxy with final repo config (hardened, monitor-uri, 1s checks) |
| 15:26:22 | start unauthenticated GET mix (75 percent 4xx at about 8 req/s) for HAProxy4xxRatioHigh |
| 15:26:22 | stop otel-collector for 4 minutes (ScrapeTargetDown) |
| 15:30:31 | start otel-collector again |
| 15:54:24 | stop 4xx mix |
| 15:54:24 | cap4: delete 12 objects (resolve capacity alerts) |

The per-alert result table, with first firing and clearing times, is in
[docs/MONITORING.md](../../docs/MONITORING.md). No alert that exists in the rules was left
unfired.

### What the live run changed in the rules

- `le="5"` matched nothing on Prometheus 3 (`5.0`): rules now match both.
- The generic HTTP metrics include node to node RPC. The 5xx ratio moved to the S3 counter
  and the latency burn to the GetObject histogram (thresholds changed from "5 seconds" to
  "1 second").
- `RustFSHealBacklog` looks at repair work only; the new `RustFSHealResponsibilitiesHeld` covers the held responsibilities that make up the whole of `rustfs_heal_mrf_queue_depth` on a recovered cluster.
- `HAProxyServerDown` now tests "not UP" (stopped containers become MAINT).
- `RustFSErasureSetWriteQuorumLost`: `for` raised from 1m to 3m (the gauge is 0 for about two
  minutes while a cluster starts).
- `HAProxyServerFlapping` ignores the first 15 minutes after an HAProxy start.
- The certificate probe in the cluster stack targets a path HAProxy answers itself.
- `RustFSNodeMetricsStale` and `RustFSRestartLoop` identify a node by `rustfs_node`, which
  is the container IP here: IP changes show up as a silent node, or hide restarts.

### Earlier demo run (two independent servers)

The first version of the rules was exercised on two independent single-drive servers (which
is not a cluster) on a laptop. It fired the backend, server, writer, 5xx, connection error,
stale and restart alerts, and found that a stopped container shows as MAINT, that
`timestamp(last_over_time())` returns the evaluation time, and that HAProxy's own 503s count
as 5xx.
