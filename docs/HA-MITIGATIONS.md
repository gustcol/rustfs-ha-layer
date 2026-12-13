# HA mitigations for RustFS 1.0.7

Acceptance testing of the official `rustfs/rustfs:1.0.7` image found four defects that the HA layer can soften
without touching RustFS. This page says what the layer ships for each one, what was measured before and after,
and what only a RustFS change can fix. The files live in `deploy/mitigations/`.

All numbers come from one test stack: four nodes with one drive each (erasure set 2+2) behind HAProxy 3.2.28,
64 MiB tmpfs drives where a full disk was needed, one run per arm. They show the shape of the problem, not
production capacity. Treat them as measurements of behavior, not as sizing advice.

## Running the stack

```
scripts/prepare-secrets.sh /path/to/secrets            # once, random credentials, mode 600
MITIG_SECRETS_DIR=/path/to/secrets docker compose -f docker-compose.mitigated.yaml up -d
```

No port is published. Applications join the Docker network and use the service name `rustfs`. Credentials are
read from files and are never in the configuration or in logs. `prepare-secrets.sh` creates seven files: the root
key pair for the nodes, a separate key pair for the canary, a metrics token (see "Canary hardening" below), and the
IAM master key (see "IAM records at rest").
A one-shot `canary-init` service creates the canary user with the root key before the canary starts. Add
`compose.apparmor.yaml` on hosts that need the hardening profile, `compose.subnet.yaml` to pin the network range.
`lint.sh` runs shellcheck, `ty`, `haproxy -c` on the pinned image, `promtool` on the rules and their unit tests,
and `docker compose config`.

### IAM records at rest

RustFS 1.0.7 stores IAM users, with their secret keys, on the data drives as plain JSON unless the server has
`RUSTFS_IAM_MASTER_KEY`. That includes the canary user. The nodes now start through `iam-key-entrypoint.sh` (the same
wrapper as the base stacks), which reads the key from the secret file `iam_master_key` and exports it to the server
process only, so it is not in `docker inspect`. The image is not modified. The file is 48 random hex characters;
keep a copy apart from the data, because drives without the key cannot be read back as users.

A wrong key fails closed. Starting the nodes with a key that is well formed but not the one the records were written
with leaves the four-node cluster unhealthy (readiness 503) for at least 240 s in the security test, and even the root
user gets 503. Nothing is served and nothing is overwritten; starting with the original key restores it. So after a key
change or a restore, check that the key file is the right one before looking anywhere else.

Check, on the test stack, with the canary user's secret key as the known value. The IAM record is erasure coded, so
no drive holds the whole key; the check looks for each of six 8 character pieces of the key in plain text on any of
the four drives. Before (no key): 6 of 6 pieces found, and the record in the file starts with the readable JSON
`{"version":1,"credentials":{"accessKey":"...","secretKey":"..."`. After (key set): 0 of 6. The environment of the
node container shows no `RUSTFS_IAM_MASTER_KEY` value either way.

### Forwarded addresses (aws:SourceIp)

RustFS 1.0.7 believes `X-Forwarded-For` and `Forwarded` from any private address by default, so a client that
reaches a node directly can claim any source address and pass a policy with an `aws:SourceIp` condition. Through
HAProxy that was already refused (the proxy sees the client's own address). Now:

- Nodes run with `RUSTFS_TRUSTED_PROXY_IMPLEMENTATION=legacy` and `RUSTFS_TRUSTED_PROXY_NETWORKS` set to loopback and
  HAProxy's fixed address only (the 1.0.7 default ignores that list).
- HAProxy deletes `X-Forwarded-For` and `Forwarded` from the client request before `option forwardfor` adds its own.
- The nodes sit on a separate `backend` network with HAProxy at a fixed address. Applications join `storage`, which
  has HAProxy only, so they cannot reach a node at all. The canary shares HAProxy's namespace and keeps its access.
  Docker gives the other containers addresses from the upper half of the backend range, so the fixed address cannot be
  taken by a node that starts first. Set `MITIG_BACKEND_SUBNET`, `MITIG_BACKEND_RANGE` and `MITIG_HAPROXY_IP` with
  `compose.subnet.yaml`.

Test (`tests/s3tool.py ipcheck`): a user may read one object only from 203.0.113.0/24; the request carries a spoofed
`X-Forwarded-For: 203.0.113.5`. Before: through the proxy 403, straight to a node 200 (bypassed). After: through the proxy
403; straight to a node from the application network, no connection at all (the name does not resolve); straight to a
node from a container on the backend network (not HAProxy), 403. On the encrypted stack (its own nodes already ran in
legacy mode with the proxy address): 403 both ways. That stack still puts applications and nodes on one network
(`edge`), so a direct connection is possible there but harmless for this attack; separating them is a change in that
stack's compose files.

Regression after the network change (plain stack): 2 nodes stopped, 14 failed PUTs, all fast (longest 0.8 s); 20 reloads
under load, 0 failed of 27,191 requests.

## 1. Writes fail while `/health/ready` says 200

The defect. With write quorum lost (two of four nodes down) or a full drive, every PUT returns 503 while
`/health/ready` keeps answering 200. A health check built on it keeps sending writes to a cluster that cannot
take them, and each write waits for RustFS to give up (up to 12 s in the runs below).

What ships:

- `canary/canary.py`, a sidecar that shares the HAProxy network namespace. Every second it does a signed PUT and
  DELETE of a 4 KiB object against each node and keeps a debounced state per node (2 failures to go down, 2
  successes to come back). It answers a small HTTP check per node on loopback and exports Prometheus metrics.
  Standard library only; credentials from files.
- `haproxy/haproxy-mitigated.cfg`, two backends. `rustfs_write` uses the canary answer as the health check of
  each node (a passing canary PUT and DELETE implies the node is ready). `rustfs_read` (reads, HEAD, LIST,
  DELETE) needs readiness only. When no write server is usable, PUT, POST and PATCH get an immediate 503 from
  HAProxy with a clear message, `Retry-After: 5` and `X-Ha-Reason`. DELETE stays on the read path on purpose: on a
  drive that is nearly full it can still work.
- Alerts `RustFSReadyButNotWritable`, `RustFSNodeCannotWrite`, `RustFSCanaryStale`, `RustFSCanaryAbsent`,
  `RustFSCanaryFlapping`.

### Canary hardening and failure behavior

A security review of the first version found three problems, all fixed:

- The metrics port was open to every client on the application network, with node state and the last error text
  in it. Now the canary listens on loopback only. HAProxy publishes `/metrics` (its own) and `/canary/metrics`,
  `/canary/status` on port 8405, and only for a request with `Authorization: Bearer <token>`. The token lives in
  a file (`metrics_token` for the scraper, `metrics_auth` for HAProxy, read as a pattern file so it is never in
  the configuration). Without the token the answer is 401. `/healthz` stays open and has no data. In a Prometheus
  job use `authorization: {credentials_file: metrics_token}` and `metrics_path: /canary/metrics`.
- 80 idle connections to the metrics port used up the container's process limit, and the agent stopped answering.
  The check server is now a single-thread selector loop: an idle or slow client costs a table entry for 0.5 s and
  never delays an answer; when 64 entries are in use the oldest is dropped. The metrics server caps concurrent
  connections at 8 and uses a 3 s timeout per read.
- The canary used the root key. Now `canary-init` uses the root key once to create a user with a policy that only
  allows `s3:PutObject`, `s3:GetObject`, `s3:DeleteObject` on objects of the canary bucket and `s3:ListBucket` on
  the bucket itself. The canary container never mounts the root key.

Checked after the fixes, on the test stack:

- From a client container on the application network: the canary ports 9100 and 9101 refuse the connection
  (0 of 80 opened). Port 8405 answers 401 without the token or with a wrong one, and 200 with it.
- From inside the HAProxy namespace (the worst case, a process next to the canary), 80 idle connections to each
  of the two canary ports for 20 s: all 40 check polls in that time were answered, writes stayed at 200, the
  canary stayed at 6 processes of its limit of 64. The first version lost the check server in the same test.
- Two nodes killed while five such flood containers ran (application network and namespace), twice: HAProxy
  switched writes to the immediate 503 within 5 to 9 s after RustFS itself began to fail (first failed PUT at 13.2 s and
  24.5 s after the kill: RustFS kept accepting writes for that long in these runs), so the flood did not delay the
  detection.
- Canary killed on a healthy cluster: writes got the immediate 503 within about 3 s, and worked again 5.4 s after
  the container started. Reads were not affected.

What HAProxy does when the canary is silent. This is the reason the write backend uses a normal HTTP check
instead of an `agent-check`. HAProxy does not treat a failed connection or a silent agent as an error: "failure to
connect to the agent is not considered an error", the state stays as the last answer said. A hung canary would
leave every write server UP and hide a quorum loss. With a normal check (`check addr 127.0.0.1 port 9100`, `fall
2`, `rise 2`, one second apart), a refused connection, a timeout or a 503 marks the server down after two
failures, so the write path fails closed: writes get the immediate 503 and reads keep working. The cost: if the
canary container is stopped or crashes while the cluster is healthy, writes are refused until it is back (the
container restarts on its own, about 5 s with two passing probes). `RustFSCanaryAbsent` is critical for this
reason. The canary starts in the failed state, so a fresh stack takes no writes until the first probes pass.

Measured, `tests/test-write-quorum.sh`, a load of one PUT, GET and DELETE per poll, nodes stopped for 30 s:

| Nodes stopped | Baseline PUT failures | Mitigated PUT failures | Longest PUT wait, baseline | Longest PUT wait, mitigated |
|---|---|---|---|---|
| 1 | 2 and 0 (two runs) | 0 and 0 | 5.0 s | none |
| 2 | 12, 5, 7 (three runs) | 6, 11, 13 | 12.0 s, 10.0 s, 5.1 s | 2.0 s, 7.0 s, 7.4 s |
| 3 | 146 | 149 | 3.5 s | 4.4 s |

The table is from the first version of the canary. After the hardening below, the runs were repeated (the
test host was busier, so timings vary by a few seconds): 1 node stopped, 0 and 1 failed PUTs; 2 nodes, 7, 11 and
19 (longest wait 5.1 s, 7.5 s, 2.0 s); 3 nodes, 110. The same picture: no loss with one node, and with two or
three the failures are fast proxy answers except for the first request or two.

Reading it honestly:

- One node down: the mitigated stack lost no writes. The baseline lost two in one of two runs.
- Two or three nodes down: writes cannot succeed, so the number of failed PUTs does not fall. What changes is how
  they fail. Once the canary has noticed (about 3 to 5 s after the first failure), PUTs get an answer in about 1 ms
  from HAProxy, marked `(proxy)` in the logs, with `Retry-After`, instead of a slow answer from RustFS. The long
  waits that remain, 2 to 7 s, are the first requests before the canary has seen the failure.
- DELETE failures did not improve with two nodes down (5 to 19, against 5 to 12 in the baseline). DELETE needs
  quorum too, and it stays on the read path.
- Reads kept working with one and two nodes down in every run. With three nodes down reads fail in both arms
  (133 and 146 failures): no quorum, no reads.
- Recovery: writes worked again 4 to 15 s after the stopped nodes were started.

The same behavior applies on a full drive (see below): the canary fails, HAProxy refuses writes at once.

Not possible in the layer: making RustFS itself return 503 on `/health/ready` when it cannot write. The canary
costs one extra PUT and DELETE per node per second and detects the problem late by design. A readiness check that
reflects write quorum and free space would be better and needs a RustFS change.

## 2. Full disk

The defect. When a drive is full, PUT and DELETE both return 503. Space cannot be freed through the API.

Measured on 64 MiB drives, filled with 64 KiB objects until PUT stopped (all four drives at 0 KiB free):

| Free space left on every drive | Direct 1 KiB PUT | DELETE of a stored object |
|---|---|---|
| 0 KiB | 503 | 503 |
| 4 KiB | 200 | 503 |
| 8 KiB | 200 | 503 |
| 16 KiB and more (tested to 64 KiB) | 200 | 204 |

So DELETE needs about 16 KiB of free space per drive, and a small PUT needs about 4 KiB. These are small
numbers for a test object size; real deletes of large or versioned objects write more metadata. Do not read 16
KiB as a safe reserve. It says only that DELETE needs a little room, and that a reserve file brings it back.

Reserve file, `tests/test-full-disk.sh`, filled to the point where PUT stops:

| Reserve per drive | Drive free when PUT stopped | Deleting 50 stored objects, reserve kept | After releasing the reserve |
|---|---|---|---|
| none | 0 KiB | 50 of 50 failed (503) | nothing to release, no way out through the API |
| 64 KiB | 28 KiB | 50 of 50 deleted (204) | 204, PUT 200 |
| 256 KiB, 1 MiB, 4 MiB | 0 KiB | 50 of 50 failed (503) | 50 of 50 deleted (204), PUT 200 |

With a reserve of 64 KiB, RustFS stopped writing before the drive was truly full, and DELETE worked without
releasing anything. With larger reserves the fill went to the end and the reserve had to be released first, then
deletes worked. In every case with a reserve, space came back through the API and writes resumed, which is the
point. Without a reserve the only way out is to delete files on the drive by hand.

What ships:

- `scripts/reserve-space.sh create SIZE_MIB | release | status`: keeps a random-data file (random on purpose,
  zeros cost nothing on a compressing file system such as ZFS) outside the object namespace on every drive.
- Alerts at 75% (`RustFSCapacityWarning`, 10 min), 90% (`RustFSCapacityCritical`, 5 min), a 24 hour projection
  (`RustFSFullWithin24h`), and `RustFSWritesFailingWhileCapacityHigh` when the canary cannot write above 85%.
  The capacity rules read the `rustfs_cluster_capacity_*` metrics of the observability branch.

How big a reserve? The test says a few KiB are enough for the mechanism. In production size it for the work a
bulk delete does, and keep it simple: the larger of 1 GiB and 0.5% of the drive. That number is an engineering
choice, not a measurement. Measure on your own drives with `tests/test-headroom.sh` before relying on it.

### Disk full runbook

1. Confirm. `RustFSWritesFailingWhileCapacityHigh` or `RustFSReadyButNotWritable` fires, writes get a 503 from
   HAProxy, reads work. On a node, `df` shows the drive at or near 100%.
2. Stop the sources of writes if you can (ingest jobs, backups). Retrying only keeps the drives full.
3. If DELETE through the API already works, delete data now and skip to step 6.
4. Release the reserve: `scripts/reserve-space.sh release`. Space returns at once on every drive.
5. Delete objects through the API, through HAProxy, until each drive has headroom. Do not delete files from the
   drive directories by hand: that breaks RustFS metadata. Check with `reserve-space.sh status`.
6. Verify: a test PUT and DELETE through HAProxy, and `rustfs_canary_write_ok` at 1 on all nodes.
7. Recreate the reserve: `scripts/reserve-space.sh create SIZE_MIB`. If you freed less than the reserve needs,
   add capacity or delete more before you recreate it, or the next full disk comes sooner.
8. Find the cause: growth rate (`RustFSFullWithin24h`), a job that did not clean up, lifecycle rules missing.

If the drives are full and no reserve exists, the layer cannot help: free space outside RustFS (logs, other
files on the same file system), then delete through the API.

Not possible in the layer: RustFS reserving space for deletes itself, or answering DELETE on a full drive.

## 3. HAProxy reload gives a burst of 503

The defect. A plain reload starts a new process whose servers begin in `fully-down` (`init-state fully-down`
keeps a server down until its check passes). For about a second every request gets a 503.

What ships:

- `master-worker` mode with an admin socket, `server-state-file`, and `load-server-state-from-file global`, so the
  new worker starts with the server states of the old one.
- `scripts/haproxy-reload.sh`: checks the new configuration with `haproxy -c` first (a bad file never reaches the
  master), saves `show servers state` through the admin socket (atomic rename), then reloads through the master
  socket and waits for the answer. A plain `SIGUSR2` still works but skips the state save, which brings the burst
  back.
- `hard-stop-after 150s` bounds how long an old worker may finish a slow transfer.

Measured, `tests/test-reload.sh`, 20 reloads under 16 threads of mixed reads and writes (30% writes), counting
every response:

| Arm | Connection style | Requests | Failed | Share failed | Longest gap between successes |
|---|---|---|---|---|---|
| Baseline, `SIGUSR2` | new connection per request | 35,804 | 14,127 | 39% | 1.95 s |
| Baseline, `SIGUSR2` | keep-alive | 45,507 | 16,102 | 35% | 1.37 s |
| Mitigated | new connection per request | 28,965 | 0 | 0% | 1.73 s |
| Mitigated | keep-alive | 43,127 | 4 | 0.009% | 1.61 s |

After the hardening the 20-reload runs gave the same result: 0 failed of 38,854 requests with a new connection
per request, 2 failed of 34,392 with keep-alive (resets of connections the old worker closed).

The baseline failures were 503 from HAProxy. The mitigated run had no 503. The four keep-alive failures were
connections that the old worker closed (`RemoteDisconnected`, one `BrokenPipeError`), which a client retry on a
fresh connection covers. The longest gap between successes is a latency number from the load generator on a
busy host, not a 503: it appears in both arms, and the mitigated requests in that gap were slow but answered.
A full run of 20 reloads took 54 to 60 s in the mitigated arm, against 22 s in the baseline, because each
reload checks the configuration, saves state and waits for the master.

`tests/test-reload-degraded.sh` reloads five times with two nodes down. All 7 polls made during the reloads got the
immediate 503 from HAProxy (1 ms), so the canary's "down" survived the reloads and no write reached RustFS. The
poll count is low because each DELETE waits 5 s for RustFS while quorum is lost.

Not possible in the layer: nothing important. A keep-alive connection that the old worker closes at the end of
its life can still show up as one reset; clients should retry idempotent requests once.

## 4. KMS failover gap of about 31 s

The defect. RustFS has a compiled-in KMS circuit breaker: 5 failures, then 30 s of rejection. Encrypted requests
fail for about 31 s after a KMS backend problem, even when a healthy KMS node exists.

The layer cannot shorten it. It ships client retry guidance and alerts. See
`docs/KMS-FAILOVER-CLIENT-GUIDANCE.md`: backoff schedule (about 64 s in total), SDK examples, what to do when the
alert fires, and what needs a RustFS change (make the threshold and open duration configurable, or fail over to
another KMS endpoint before the circuit opens). The alerts are `RustFSKmsCircuitOpen` (after 15 s) and
`RustFSFrontend5xxBurst` (client view). The test stack has no KMS backend, so the 31 s figure comes from the
acceptance run, not from this layer. The optional SSE canary (`CANARY_SSE`) exports `rustfs_canary_sse_ok` for an
encrypted PUT and GET per node.

## Combined with the encrypted stack (TLS on every hop)

`docker-compose.encrypted.yaml` and `haproxy/haproxy-mitigated-tls.cfg` put the mitigations on top of the
encryption branch's distributed stack, which keeps its TLS frontend, verified TLS to every node and per-server
curves. Use it through that stack's extra-file hook:

```
scripts/prepare-secrets.sh /path/to/secrets --group 10443        # the stack's ENC_SECRET_GID
cd deploy/encryption
MITIG_SECRETS_DIR=/path/to/secrets \
ENC_EXTRA_COMPOSE_FILES="../mitigations/docker-compose.encrypted.yaml" ./stack.sh up distributed
```

What it changes: HAProxy runs the TLS variant of the configuration (same `ENC_*` variables as the stack's own
file, plus write routing, seamless reload and the token-protected metrics), the nodes get the IAM master key, and
the canary and its init service join. The canary connects to the nodes over HTTPS with `CANARY_SCHEME=https` and
`CANARY_CA_FILE`. The certificate chain and the node name are always verified, there is no option to skip that, and
a missing CA file stops the canary at start. Its answer to HAProxy stays plain HTTP on loopback, so the write
backend's check uses `no-check-ssl` while the traffic to the node stays verified TLS. Reload with
`COMPOSE_CMD="./stack.sh compose distributed"` and `HAPROXY_CONFIG_FILES` set as described in the overlay header.
HAProxy's own metrics port now needs the token. With the stack's observability switch (`ENC_OBS=1`), also add
`docker-compose.encrypted.obs.yaml`: it mounts `observability/prometheus-mitigated.yml` and the token file into
Prometheus, with a job for HAProxy and one for `/canary/metrics`. No change is needed in the encryption stack. The
configuration is checked with `promtool check config`; I did not run the full observability stack for this.

Tested on that stack (tip b9dbcd5db of the encryption branch, hybrid TLS mode, SSE-S3 through OpenBao, four nodes
with four drive directories each):

- All hops verified: the canary reached the nodes over HTTPS and created its user through the admin API over TLS.
  With a CA file that does not match, the canary stays down with `SSLCertVerificationError` and never reports a
  node as writable. With `CANARY_SCHEME=https` and no CA file it refuses to start.
- Two nodes stopped (three runs): writes got the immediate 503 from HAProxy 4 to 9 s after the stop and until the
  nodes were back (all 175 polls in the degraded reload test, 3 ms each, never reached RustFS).
- One node stopped (a RustFS behavior, not caused by this layer): 9 failed PUTs of 61 polls. One was a 1.1 s
  disconnect 6.2 s after the stop. The other eight came about 19 s after the stopped node was started again
  (it restarted at 37.6 s, the failures were at 56 to 60 s): a DELETE got 503 from RustFS itself, and for about
  2 s the canary saw every node refuse writes, so HAProxy answered PUT with the immediate 503 and then went
  back to 200. A node that rejoins briefly made the whole cluster refuse writes. Clients need the retry
  behavior in the KMS guidance for this too.
- Reads with two nodes down: a GET fails on this layout (106 to 131 failed GETs per run), unlike the four-drive
  plain stack where reads survive. The stack has 4 nodes with 4 drive directories each, 16 drives in one erasure
  set. Reads survived 4 lost drives (one node) and failed at 8 (two nodes), so the parity is at least 4 and below 8.
  With the usual default of 4 for a 16-drive set (the stack does not set it, and I did not read it back), read
  and write quorum are both 12 of 16 drives: one node down leaves exactly 12, no slack for any other hiccup, and
  two nodes down leaves 8, below both quorums. The plain stack's set is 2 data and 2 parity drives (one per node),
  so reads need 2 of 4 and writes need 3 of 4 (data equals parity, so write quorum is one higher): two nodes down
  keeps reads and loses writes, which is the case the canary is built for.
- 20 reloads under load through the stack's own compose wrapper: 0 failed of 10,158 requests (new connection per
  request) and 0 failed of 15,336 (keep-alive). Each reload takes about 13 s through `stack.sh`, so the run is slow;
  the requests were not.
- The 80 connection flood and canary kill tests were run on the plain stack only; the canary code is the same.

## Summary of what needs a RustFS change

| Defect | Layer result | Needs RustFS |
|---|---|---|
| Ready but not writable | Writes refused fast and clearly once the canary notices; reads keep working | Readiness that reflects write quorum and free space; fewer slow failures while quorum is lost |
| Full disk | Alerts, reserve file, runbook; space returns through the API | Space held back for DELETE inside RustFS |
| Reload 503 | 0 503 in 20 reloads, against about 35 to 39% failed | None |
| KMS gap | Guidance and alerts only | Configurable circuit breaker or earlier failover |

## Files

| Path (under `deploy/mitigations/`) | Purpose |
|---|---|
| `docker-compose.mitigated.yaml`, `compose.*.yaml` | Stack, AppArmor option, subnet pin, small-disk test volumes |
| `haproxy/haproxy-mitigated.cfg` | Write-aware routing, seamless reload settings |
| `canary/canary.py` | Write canary, HTTP check server, metrics, `init` (canary user) |
| `scripts/` | Secrets, reserve file, reload |
| `alerts/` | Prometheus rules and their unit tests |
| `tests/` | Quorum, full disk, headroom and reload tests, plus the baseline arm |
| `lint.sh` | Lint gate |
