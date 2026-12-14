# Single-application consumer profile for RustFS 1.0.7: acceptance record

Date of all runs: 2026-12-12. Image: `rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`
(the multi-architecture index digest; the image is the unmodified official one). Layer base: the base stacks in `deploy/compose`, as of commit
`249f2d116` of the working tree they were imported from. Files of this profile: `deploy/consumer/`, `scripts/consumer/`, this document.

This is written for any application with this usage pattern: one bucket, one service user limited to that bucket by an
IAM policy alone, no bucket policy, no presigned URLs, browsers never reach storage, `@aws-sdk/client-s3` v3,
HeadBucket, CreateBucket (init only), PutObject from a buffer up to 10 MB with one user metadata key `tipo`, GetObject,
HeadObject, ListObjectsV2 with prefix and continuation, single DeleteObject, backup with rclone.

How to read the status lines: **done** means tested with the evidence shown; **partial** says what is missing;
**not possible** says why. Results that went against the expectation are written down as they came.

All tests ran on one shared Linux server with Docker 26 and Compose 2.26, from throwaway containers on the stack's
network. Nothing was installed on the host and no host setting was changed. The stock AppArmor profile of that host
stops RustFS at start (`failed to create UnixStream`), so every RustFS and HAProxy container ran with
`--security-opt apparmor=rustfs-hardening-default` (an already loaded profile: the stock one plus one unix-socket rule).
`compose.*.apparmor.yaml` adds it; it is not needed on hosts where the stock profile works.

Short status table

| Item | Status | One line |
|------|--------|----------|
| 1 image digest, upgrade, rollback | done, run end to end from 1.0.6 | pinned digests, acceptance criteria, and an upgrade and in-place rollback run with 2,385 objects, section 1 |
| 2 compose definitions | done | single and 4-node; only TCP 9000 listens; console off; audit 13 of 13 per container |
| 3 init | done | converges, refuses a public bucket, no secrets in logs; multipart actions on by default |
| 4 operations evidence | done, with one limit | SDK, rclone, both variants and TLS; raw non-ASCII `tipo` is refused (same on MinIO) |
| 5 durability | done, disk-full recovery needs an operator | strict is the default; kill cycles lost nothing; a full volume cannot be freed through the API |
| 6 erasure bound | done | delete: gone within 1.5 s; overwrite: up to about 300 s, not configurable; a restart empties it at once |
| 7 TLS | done | private CA, hot reload of certificates; HAProxy certificate change costs about 1 s of 503 |
| 9 monitoring | done | health, capacity, failed requests, latency, multipart and trash signals each moved |
| 10 high availability | done for one node lost; two hosts: no | IAM change visible on other nodes in under 25 ms |
| 11 migration from MinIO | done | 3,000 objects, verify script, cutover and rollback tested |
| 13 acceptance script | done | `scripts/consumer/acceptance.sh` |
| 14 logs, metrics and proxy log audit | done, one setting changed | no key, secret or signature in the metrics; denial events logged key and access key, now silenced by default; HAProxy no longer logs the path, section 14 |

## 1. Image digest, acceptance criteria, upgrade and rollback

Image to pin: `rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`. The digest
is the index of the official tag; it resolved to the same image ID
(`sha256:4e6d414b92e62aa96a4a1b7bbe7e2f147f661ea23ffc11b3faef7e2c69a97b2e`) as the one the earlier reports used.
HAProxy: `haproxy:3.2.28-alpine@sha256:eafff59d618230cbbfac285637a1d4e8320b44f36d5fafde41926e86b2bb126e`. Init and
probe: `python:3.12-alpine@sha256:bc21b0346f531d55bcf3759f1f03df668fa0f0ba6bb1f5fa50f395f9dd680ea7`. Test tools:
`node:22-bookworm-slim@sha256:bb1bfa8eeb0ecbb463fc52f1b689d147b73f53cc57ab6cf0d22eb27504e27070`,
`rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134`.

**Acceptance criteria.** The profile's tested contract is the set of checks that `scripts/consumer/acceptance.sh` and the
test scripts in sections 2 to 11 run against the pinned images above. A deployment meets the profile when all of them
pass: the hardening audit of every container, init converging and refusing public access, the seven operations with the
SDK and rclone as the restricted user, strict durability with no acknowledged write lost, the erasure bounds of section
6, the health, capacity and canary signals of section 9, and (for the cluster) the node-loss and propagation checks of
section 10. The same checks are the gate for any change of image digest or layer version.

**Security advisories.** All 44 published upstream advisories are mapped to this release in
[ADVISORIES-1.0.7.md](ADVISORIES-1.0.7.md); none covers 1.0.7. Rerun `scripts/consumer/advisories-check.sh 1.0.7` on
the day of the decision and on upgrade day.

The upgrade and rollback steps below follow from those checks. They were run once, single node, from 1.0.6 to 1.0.7 and
back (see "Result of the run" after the rollback steps). `scripts/consumer/upgrade-test.sh` repeats that run.

**Before the change**

1. Read the release notes of the target RustFS version and of this layer for a change of on-disk format, of the
   admin API, or of environment variables (the 1.0.4 to 1.0.7 changes in `PORTING-NOTES.md` are an example).
2. Take a copy of the data. Single node: stop the node (`docker compose stop rustfs`), copy the volume with a
   throwaway container (`docker run --rm -v VOL:/from:ro -v BACKUP:/to ... cp -a /from/. /to/`), start it again. For a
   consistent copy of a running system use the rclone backup (`scripts/consumer/run-rclone.sh`), which also proves
   the credentials work. Cluster: the same per node volume while all four nodes are stopped, or the rclone backup.
3. Keep the secrets directory and, for TLS, the TLS directory with the CA. Save `docker compose config` of the
   current layer version and `docker image inspect` of the running image IDs.
4. Run `scripts/consumer/acceptance.sh` against the running system and keep the output as the baseline.

**Order of operations**

1. Stage the new layer version next to the old one (different directory, same project name and volumes).
2. Single node: `docker compose pull` is not needed when the digest is pinned; change the digest, then
   `docker compose up -d`. The node restarts, the application sees errors for about 15 s (measured: 11 s from
   restart to healthy). Run the init again (`docker compose run --rm init`); it converges the policy.
3. Cluster: one node at a time. `docker compose up -d --no-deps node0`, wait until `docker inspect` says healthy,
   wait until the heal has finished (watch the objects on that volume, as `scripts/consumer/ha-replace.sh` does;
   the measured heal of an empty drive was 38 s for about 2,000 objects), then the next node. HAProxy last. Never take two nodes down at
   once: with two nodes down writes fail (section 10).
4. Run the init, then `acceptance.sh` again.

**Verify**

`acceptance.sh` passes; the application's own smoke test passes; `docker logs` of every node shows the durability
line `mode strict` (it is logged at info level, so start once with `CONSUMER_LOG_LEVEL=info`, see section 14); the audit (`scripts/consumer/audit.sh`) passes; an object written before the upgrade reads back with
its SHA-256 and `tipo` intact (the acceptance script does not keep objects across runs, so write a few marker
objects before the change and read them afterwards).

**Rollback**

1. If the on-disk format was not changed by the new version (check the release notes): put the old digest back and
   `docker compose up -d` node by node, same order.
2. If it may have changed (or if in doubt): stop everything, restore the volume copies from step 2, start the old
   layer version, run the init and the acceptance script. Writes made after the upgrade are lost unless you copy them out
   first with rclone (`rclone copy` of the bucket, then copy back after the restore; metadata is kept with `-M`).
3. Keep the old image digest and the old layer directory until the new version has run for a full backup cycle.

**Result of the run (2026-12-13, `scripts/consumer/upgrade-test.sh`)**

Single node, hardened profile, project on a shared Linux host. Old image `rustfs/rustfs:1.0.6@sha256:ee717072290bec9b11abfc0365f8310b00df1cd9b3639943edae47bdef05044a`,
new image the pin of section 1. Data: set A 2,000 objects (1,570,010,696 bytes; sizes 20 KB to 25 MiB, mostly under
2 MB; user metadata `tipo`), set B 285 objects written after the upgrade (302,069,385 bytes), set C 100 objects
written after the rollback (65,491,359 bytes). Every object was read back and compared by size, SHA-256 and `tipo`,
and every key was found by listing.

| Step | Result |
|------|--------|
| 1.0.6, init, write A, verify A, `acceptance.sh` | A written in 27.7 s, verified in 2.3 s; acceptance 44 passed, 0 failed, 3 skipped |
| Copy of the stopped volume | 1,543 MB in 4 s |
| Upgrade to 1.0.7 (`up -d`, then init) | healthy 12 s after the restart; durability line `mode strict`; A verified (2,000 of 2,000); acceptance 44 passed; B written, A and B verified (2,285 of 2,285) |
| Rollback in place to 1.0.6, same volume | started and healthy in 12 s; no line with error, panic or fatal; init ran; A (2,000), B (285, written by 1.0.7) read back intact; C written; A, B, C verified (2,385 of 2,385); acceptance 44 passed |
| Back to 1.0.7 | A, B and C verified (2,385 of 2,385) |
| Restore of the copy into a fresh volume, 1.0.6 | healthy; A verified (2,000); acceptance 44 passed; B and C absent, as the procedure says |
| Newest release after 1.0.7 | none exists (the `latest` tag has the 1.0.7 digest, the newest GitHub release is 1.0.7 of 2026-11-26, the `rc` tag is v1.0.0-rc.6). Not run |

Conclusions. Between 1.0.6 and 1.0.7 the on-disk format is compatible in both directions for this data: rollback in
place with the data in place is safe, and objects written by the newer version are readable by the older one. This
holds for what was tested: one node, no versioning, no multipart objects, no writes during the change, a
few minutes of running time between the steps (so no long scanner or heal cycle). The restore path is the fallback
when a release note announces a format change. The 3 skipped checks of `acceptance.sh` are the IAM propagation check
(cluster only), the kill cycles (destructive, off) and, in the first runs, the durability line: that check was
skipped because of a defect in the script (see below), fixed afterwards. Run again at log level info with the fix,
the check passes and 45 checks pass with 2 skipped. With the new default level (warn filter) the start-up line is not
logged, so the check is skipped with a message that says why and 44 pass.

The `acceptance.sh` durability check piped `docker logs` into `grep -q` under `pipefail`; `grep -q` closes the pipe at
the first match and the writer's SIGPIPE made the check fail, so it always fell through to the skip. The output is
now captured first.

## 2. Compose definitions: status done

Files: `compose.single.yaml`, `compose.cluster.yaml` (+ `compose.*.apparmor.yaml`, `compose.*.tls.yaml`,
`compose.monitor.yaml`, `compose.subnet.yaml`, `compose.single.capped.yaml`). Usage: `deploy/consumer/README.md`.

What each service has (checked on the running containers by `scripts/consumer/audit.sh`, 13 properties per
container, all PASS for the single node, the four nodes, HAProxy and init; output in the evidence folder):

| Property | Value |
|----------|-------|
| Image | pinned by digest (section 1) |
| User | 10001:10001 (HAProxy 99:99) |
| Root filesystem | read-only; `/tmp` is a 64 MB tmpfs with `noexec,nosuid,nodev` |
| Capabilities | `cap_drop: [ALL]`, none added |
| `no-new-privileges` | on |
| AppArmor | `rustfs-hardening-default` on this host, never `unconfined` |
| Limits | pids 2048 (node), 256 (HAProxy), 64 (init); memory 2 GiB per node (no swap), 512 MiB HAProxy, 128 MiB init; CPUs 2 per node |
| Volumes | one named volume per node, `/data` |
| Network | one network, `internal: true`; no `ports:` anywhere; the application joins it by name |
| Health check | node: `curl -fsS http://127.0.0.1:9000/health/ready` (TLS: with `--cacert`); HAProxy: its own `/healthz` |
| Console | `RUSTFS_CONSOLE_ENABLE=false` |
| Credentials | files mounted at `/run/secrets` (`RUSTFS_ACCESS_KEY_FILE`, `RUSTFS_SECRET_KEY_FILE`); compose refuses to start without `CONSUMER_SECRETS_DIR`; no credential value in `docker inspect` (searched for all four values) and no `RUSTFS_ACCESS_KEY`, `RUSTFS_SECRET_KEY` or `rustfsadmin` in any environment |
| Root credentials | mounted into the node (the server needs its root account to start) and into init. The application and the test tools never get them. `init` refuses `rustfsadmin` as a root key or secret. |

`pids_limit: 2048` is not tight on purpose: RustFS may start up to 1,024 blocking threads plus workers (see
[CONTAINER-HARDENING.md](CONTAINER-HARDENING.md)); the peak seen in the earlier work was about 65.

Credential files are made by `scripts/consumer/gen-secrets.sh`: random, mode 0600, owner 10001 (Compose bind-mounts a
file secret with the host file's owner and mode, so the container user has to own it; run as root, or pass `--owner`).
Host user names and paths do not appear in any file of the profile.

The cluster is four nodes with **one drive each** (`RUSTFS_VOLUMES=http://node{0...3}:9000/data`), so it starts without
`RUSTFS_UNSAFE_BYPASS_DISK_CHECK` (the earlier stacks needed it with four directories per node on one disk). Erasure
set: 4 drives, 2 data and 2 parity (`crates/ecstore/src/config/storageclass.rs:24`); write quorum 3
(`crates/ecstore/src/set_disk/metadata.rs:560`).

### Environment variables set

Node (all services named `rustfs` or `node0` to `node3`):

| Variable | Value | What it does | Secret? |
|----------|-------|--------------|---------|
| `RUSTFS_VOLUMES` | `/data` (single); `http://node{0...3}:9000/data` (cluster); `https://...` with TLS | the drives | no |
| `RUSTFS_ADDRESS` | `0.0.0.0:9000` | S3 and admin API listener | no |
| `RUSTFS_CONSOLE_ENABLE` | `false` | no console listener | no |
| `RUSTFS_ACCESS_KEY_FILE`, `RUSTFS_SECRET_KEY_FILE` | `/run/secrets/root_access_key`, `/run/secrets/root_secret_key` | path of the root account files | the files are secrets, the variables are not |
| `RUSTFS_IAM_MASTER_KEY` | read from `/run/secrets/iam_master_key` by the container entrypoint, exported only into the server process (not in the container configuration) | encrypts the IAM records (users and their secret keys) at rest | yes (the file) |
| `RUSTFS_TRUSTED_PROXY_IMPLEMENTATION`, `RUSTFS_TRUSTED_PROXY_NETWORKS` | `legacy`, `127.0.0.1,::1` (single node) or `127.0.0.1,::1,<proxy ip>/32` (cluster) | believe `X-Forwarded-For` and similar headers only from these addresses; the 1.0.7 default trusts any private address | no |
| `RUSTFS_OBS_LOG_DIRECTORY` | empty | log to stdout (the default `/logs` is not writable on a read-only root) | no |
| `RUSTFS_OBS_LOGGER_LEVEL` | `warn,rustfs::storage::access=error` | log level and filter: warnings and errors, but not the denial events of the access module, which carry the object key and the access key (section 14). Set `info` to see the start-up durability line | no |
| `RUSTFS_TLS_PATH`, `RUSTFS_TLS_RELOAD_ENABLE`, `RUSTFS_TLS_RELOAD_INTERVAL` | `/tls`, `true`, `30` (TLS add-on only) | certificate directory; reload without restart every 30 s | the key file in that directory is |
| `RUSTFS_OBS_ENDPOINT`, `RUSTFS_OBS_METER_INTERVAL`, `RUSTFS_OBS_TRACES_EXPORT_ENABLED`, `RUSTFS_OBS_LOGS_EXPORT_ENABLED` | `http://otlp-receiver:4318`, `5`, `false`, `false` (monitor add-on only) | push metrics to the Collector | no |

No durability variable is set on purpose: the default is `strict` (section 5).

**IAM records at rest (defect 8).** RustFS 1.0.7 encrypts the IAM records (`.rustfs.sys/config/iam/...`) only when
`RUSTFS_IAM_MASTER_KEY` is set (`crates/iam/src/keyring.rs`; without it the records are stored as plain JSON). Before
this change the profile did not set it, and the service user's 40-character secret key sat in cleartext in
the user's `identity.json/xl.meta` under `.rustfs.sys/config/iam/` on every data volume, readable by anything that can
read the volume, including the monitoring probe, which mounted the whole volume read-only. Now `gen-secrets.sh` writes
a random 64-character `iam_master_key` file, and the node entrypoint (`iam-key-entrypoint.sh`, mounted read-only,
image unmodified; trims the file, requires 32 characters per key, accepts further lines as old keys for rotation) reads it and exports `RUSTFS_IAM_MASTER_KEY` just before running the image's own entrypoint, so the
value is not in `docker inspect` (audit check `no-credential-variable` and `no-secret-value-in-inspect` cover it). The
server has no `_FILE` variant for this key. It is still in the server process's environment, so root on the host and the
container user can read it through `/proc`. All cluster nodes must get the same file. Losing the file makes the IAM
records unreadable: back it up with the other secrets, separately from the data. The probe now mounts only
`.rustfs.sys/multipart` and `.rustfs.sys/tmp` of the data volume (Docker volume subpath, read-only): it cannot read
`config/iam` or object data. What those two directories can hold: parts of open multipart uploads and the trash (deleted
or overwritten files for up to about 300 s, see section 6). The application encrypts objects before upload, but the
trash may also hold superseded IAM records (not measured), so on an upgrade from a deployment that had no key an old
plaintext user record may sit there for up to 5 minutes after it is rewritten. Do not give the probe's volume mounts to anything else.

Evidence of 2026-12-13 (before: previous commit; after: this change), single node and 4-node cluster, scratch stack:

| Check | Before | After |
|-------|--------|-------|
| search every file of the data volume for the service user's secret key (`grep -rlF`) | found in `identity.json/xl.meta` | not found (single node, and each of the 4 cluster volumes) |
| same search for the root secret key and the master key | not found | not found |
| master key in `docker inspect` of the node | not applicable | 0 matches; no `IAM_MASTER_KEY` variable in the container configuration |
| node restarted | not applicable | healthy; the service user still gets 200 on HeadBucket, a wrong secret gets 403 |
| `init-tests.sh` (3 runs, convergence, refusals) | | RESULT PASS |
| `audit.sh` | | AUDIT PASS, including the two secret checks with the master key |
| `acceptance.sh` single node, with volumes and node names | | 44 passed, 0 failed, 3 skipped (cluster-only propagation, log line rotated, kill cycles) |
| 4-node cluster start with the same key file on all nodes | | all nodes healthy, init exit 0, service user works through HAProxy |
| probe after the change | | canary put, get and delete 1; free space, multipart and trash series present |

`scripts/consumer/iamkey-test.sh` runs the wrapper in the image's shell: empty, whitespace-only, blank-line and 31-character files and a short old key stop the start; good keys (CRLF, rotation line) pass (10 of 10). A first version only counted bytes, so a file of 40 spaces passed, was trimmed to empty by the server and stored users in clear.

Not tested: an upgrade of a deployment that already has plaintext records (the node rewrites them lazily on read, per
the source; init rewrites the user at once); rotation of the master key (`RUSTFS_IAM_MASTER_KEY_OLD_KEYS` exists).

Init (`python -I -B /init/init.py`):

| Variable | Value | What it does | Secret? |
|----------|-------|--------------|---------|
| `PYTHONDONTWRITEBYTECODE` | `1` | no bytecode files on a read-only root | no |
| `S3_ENDPOINT` | `http://rustfs:9000` | where to connect | no |
| `S3_CA_FILE` | empty, or `/tls/ca.crt` | CA for https | no |
| `BUCKET` | `CONSUMER_BUCKET` | the bucket | no |
| `POLICY_NAME` | empty (then `app-<bucket>`) | policy name | no |
| `INIT_EXTRA_MULTIPART_ACTIONS` | `true` | add the three multipart actions | no |
| `INIT_VERIFY_TIMEOUT` | `180` | seconds to wait until the service user works through the endpoint | no |
| `ROOT_ACCESS_KEY_FILE`, `ROOT_SECRET_KEY_FILE`, `APP_ACCESS_KEY_FILE`, `APP_SECRET_KEY_FILE` | `/run/secrets/...` | paths of the credential files | the files are |
| `INIT_READY_TIMEOUT`, `INIT_REQUIRE_NO_BUCKET_POLICY` | not set (120, true) | wait for the endpoint; fail on any bucket policy (the profile uses IAM alone; set `false` to tolerate a policy that is provably private) | no |

Compose-level variables (`.env.example`): `CONSUMER_SECRETS_DIR` (required), `CONSUMER_BUCKET`, `CONSUMER_PROJECT`,
`CONSUMER_NETWORK`, `CONSUMER_POLICY_NAME`, `CONSUMER_NODE_MEMORY`, `CONSUMER_NODE_CPUS`, `CONSUMER_MULTIPART_ACTIONS`,
`CONSUMER_LOG_LEVEL`, image overrides, TLS and subnet settings. None holds a credential.

### Source address and the proxy (cluster networks)

The cluster uses two internal networks. `storage` carries the application and HAProxy only. `backend` carries HAProxy
and the four nodes, with HAProxy at a fixed address (`CONSUMER_PROXY_IP`, default `198.18.248.250` in
`CONSUMER_BACKEND_SUBNET`, default `198.18.248.0/24`; change both if the subnet overlaps another network on the host).
The application reaches HAProxy and nothing else: from `storage`, `node0` does not resolve. The nodes get
`RUSTFS_TRUSTED_PROXY_IMPLEMENTATION=legacy` and `RUSTFS_TRUSTED_PROXY_NETWORKS=127.0.0.1,::1,<proxy ip>/32`, and the
single node gets the same with only the two loopback entries. HAProxy deletes `X-Forwarded-For`, `Forwarded` and
`X-Real-IP` from client requests and adds the real client address with `option forwardfor`. Test tools that must reach
the nodes directly (IAM propagation, `ha-twohost.sh`) join `backend`; HAProxy has the alias `rustfs` there too.

### Which ports exist and how each is closed

Proof from a sidecar on the stack network (`scripts/consumer/py/portscan.py`, a connect scan of TCP 1 to 65535 on the
node, then probes of what answers; evidence `ports-single.txt`):

```
rustfs: open TCP ports from the storage network: [9000]
  :9000 anonymous GET / -> 403 AccessDenied
  :9000 anonymous GET /health/ready -> 200
  :9000 anonymous GET /rustfs/console/index.html -> 403 AccessDenied
  :9000 anonymous GET /rustfs/admin/v3/info -> 403 AccessDenied
  :9000 app user GET /rustfs/admin/v3/list-users -> 403 AccessDenied
  :9000 app user GET /rustfs/admin/v3/info -> 403 AccessDenied
  :9000 app user PUT /rustfs/admin/v3/add-user -> 403 AccessDenied
  :9000 app user GET /minio/admin/v3/info -> 403 AccessDenied
  :9000 anonymous GET /metrics -> 403 AccessDenied
```

Listening sockets inside the container (`/proc/net/tcp`): `0.0.0.0:9000` and Docker's DNS stub `127.0.0.11`.

| Port | Exists? | How it is closed |
|------|---------|------------------|
| 9000 | yes: S3 API and the admin API (`/rustfs/admin/v3`, also answers under `/minio/admin`) on the same port | not closable separately. Reached only from the internal network. The admin routes answer 403 to anonymous requests and to the restricted user; only the root account may use them, and only init has it. |
| 9001 (console) | no | `RUSTFS_CONSOLE_ENABLE=false`: nothing listens. The console path on 9000 answers 403. |
| Host | none | no `ports:`; `docker port` is empty; the network is `internal: true`. |
| Cluster: node to node | 9000 on each node, same port | internal network; TLS add-on encrypts it. HAProxy has a stats page on `127.0.0.1:8081` inside its own container only (read with `docker exec`), no credentials in the config. |

Limit: the root credentials are the only barrier in front of the admin API on 9000. Anyone on the network who holds
them can administer the server. Keep the network to the application and the operator.

## 3. Init: status done

`deploy/consumer/init/init.py` (standard library only) uses signed calls (SigV4, service `s3`) against
`/rustfs/admin/v3` instead of `mc`, so there is no client release to pin and nothing to install. Script
`scripts/consumer/init-tests.sh` produced the evidence below.

Steps, all idempotent: wait for `/health/ready`; HeadBucket then CreateBucket if missing; `add-canned-policy` (create or
overwrite) and read it back for an order-insensitive comparison; `add-user` (existing user: secret and status reset);
`set-user-or-group-policy` (sets the whole policy list to the one policy); `user-info` must say enabled with exactly that
policy; public-access checks; HeadBucket as the service user until it answers 200 (needed on a cluster, where the
change may not have reached the node HAProxy picks).

Exit codes: 0 converged, 1 failure, 2 the bucket is public. It prints no secret (it reads them from files and only
logs access results).

**The policy** (`BUCKET` replaced by init):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {"Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], "Resource": ["arn:aws:s3:::BUCKET/*"]},
    {"Effect": "Allow", "Action": ["s3:ListBucket"], "Resource": ["arn:aws:s3:::BUCKET"]},
    {"Effect": "Deny", "Action": ["sts:*"], "Resource": ["*"]}
  ]
}
```

The Deny of `sts:*` was added after the advisory review: on a single-node stack of the pinned image, AssumeRole as the
service key answered 200 with the Allow statements only and 403 AccessDenied with the Deny. `acceptance.sh` check
`item3.sts-denied` (`py/sts_check.py`) guards it.

The seven operations map as follows. HeadBucket and ListObjectsV2 need `s3:ListBucket`; GetObject and HeadObject need
`s3:GetObject`; PutObject and DeleteObject need their own action; CreateBucket is done by init as root and is not in
the application's policy. There is no bucket policy.

Evidence, single node (`init-tests-single.txt`):

| Check | Result |
|-------|--------|
| three runs in a row | exit 0 each; first "bucket created, policy created", then "exists", "policy unchanged" |
| converge from a different pre-existing state: policy of the same name replaced by `s3:*` on `*`, a second wide policy attached, user disabled | exit 0; log "policy updated"; `user-info` afterwards: enabled, only `app-<bucket>` attached |
| public refusal: bucket policy with `Principal: "*"` and `s3:GetObject` | exit 2: "anonymous GetObject of a missing key answered HTTP 404, expected 403: anonymous read is allowed" |
| passing case after removing that policy | exit 0 |

Also on the 4-node cluster: first run created everything and the service user worked through HAProxy at once.

Public-access check details. After the bucket, policy and user exist, init probes the endpoint without credentials: an
unsigned ListObjectsV2 must answer 403, an unsigned GetObject of a random key must answer 403 (a 404 would mean the
request was authorized), and an unsigned PutObject of a random key must answer 403 (if it is accepted, init deletes the
probe object and fails). Then it reads the bucket policy. `INIT_REQUIRE_NO_BUCKET_POLICY` defaults to `true`, so any
bucket policy fails with exit 2. With `false`, the policy is still checked and fails closed: it passes only if every
statement is provably private (`init/policycheck.py`). Anything else counts as public: `Statement` as a single object, a
missing or non-string `Effect`, any casing of `Allow`, `NotPrincipal` with `Allow`, an `Allow` without `Principal`,
`Principal` as `"*"`, `{"AWS": "*"}`, `{"AWS": ["*"]}`, a list containing `*`, any wildcard (`*` or `?`) inside an ARN,
an empty or unknown principal form, and a policy that is not valid JSON. `Deny` statements are ignored. 22 unit tests
cover these shapes (`python -B -m unittest test_policycheck` in the init directory).

Evidence of 2026-12-12 on the single node (`init-tests-single2.txt`), after this change: three runs and the convergence
case pass; bucket policies stored through the API are refused with exit 2 for `Principal: "*"`, `{"AWS": "*"}`,
`{"AWS": ["*"]}` and `arn:aws:iam::*:root`; a policy with a named principal is refused by default (exit 2) and passes
only with `INIT_REQUIRE_NO_BUCKET_POLICY=false` (exit 0); the passing run after removing the policy exits 0. RustFS
1.0.7 answers 400 when asked to store a single-object `Statement`, a lowercase `allow` or a `NotPrincipal`, so those three
shapes cannot be created on the server and are covered by the unit tests only. Not tested: a public-read ACL (RustFS
1.0.7 ignores canned ACLs on PutObject according to the earlier report); the anonymous checks would catch an effective one.

**Does rclone with objects up to 10 MB need the multipart actions?** No.

- rclone's documentation (context7, rclone `s3.md`): `--s3-upload-cutoff` default 200 MiB; files below it use a single
  PutObject, larger ones are uploaded in chunks.
- Tested as the restricted user with the policy above (`rclone/inner.sh`, evidence `rclone-base-mode.txt`): copy in of
  0 B, 1 B, 100 KB, 5 MiB, 10 MiB and two awkward names with `-M --metadata-set tipo=documento`; the request dump shows no
  `?uploads` or `uploadId` request; copy out to a second S3 bucket, delete, copy back with `-M`,
  `rclone check --download` with 0 differences twice, SHA-256 of every file equal, `tipo` on 7 of 7 objects after the
  restore. 16 of 16 checks.
- Forcing multipart (`--s3-upload-cutoff 5M --s3-chunk-size 5M`, 10 MiB file) also works with the base policy: the upload
  itself needs only `s3:PutObject`.
- `rclone backend list-multipart-uploads` is denied with the narrow policy (`CONSUMER_MULTIPART_ACTIONS=false`) and works with the three extra actions (the default since 2026-12-14)
  (`s3:AbortMultipartUpload`, `s3:ListMultipartUploadParts`, `s3:ListBucketMultipartUploads`; `INIT_EXTRA_MULTIPART_ACTIONS=true`;
  evidence `rclone-multipart-mode.txt`, 16 of 16). Add them only if you want to be able to abort and list abandoned
  uploads as that user (for example after an interrupted rclone of a file over the cutoff, or with a different
  upload tool). Switching between the two policies with the init worked and is the "different policy version" case.
- The SDK needs nothing beyond the policy: a Buffer body goes out as one PutObject. `@aws-sdk/lib-storage` `Upload`
  (multipart) is not used by this application and was not tested.

### 3a. Access-control sub-checks as the service key (clock skew, SSE, interrupted multipart)

`scripts/consumer/py/t12_extra.py` holds three checks, run by `acceptance.sh` as `item3.clock-skew`,
`item3.multipart-uploads` and `item3.sse-no-kms`. Run 2026-12-14 on the single node (plain and with the multipart
actions), the cluster under 10002 and the patched image of the profile document; the results were the same each time.

Final run with the defaults (multipart actions on, 2026-12-14, single node, official image): 49 PASS, 0 FAIL, 3 SKIP
(IAM propagation is cluster only, the start-up log line, kill cycles), multipart included.

- **Clock skew: PASS.** A request signed 16 minutes in the past and one 16 minutes in the future are both refused with
  403. The limit is exactly 15 minutes: signed 894 s in the past is accepted and 900 s is refused; 900 s in the future is
  accepted and 906 s is refused (probes 6 s apart). Signed 14 minutes off in either direction is accepted (200). The 1.0.6
  behavior of accepting 20 minutes does not appear in 1.0.7.
- **SSE-S3 and SSE-KMS without a KMS: PASS, refused.** `PutObject` with `x-amz-server-side-encryption: AES256`, with
  `aws:kms`, and with `aws:kms` plus a key id each answer 400 `InvalidRequest` and store nothing. So the case the check
  was written for (stored, reported as encrypted, plaintext on disk) cannot happen on this profile. The check still
  greps a unique marker over the data volumes whenever a PutObject is accepted, and fails if the marker is in plaintext
  while the response claims encryption.
- **Interrupted multipart with the three extra actions (the default): PASS.** CreateMultipartUpload and
  UploadPart (1 MiB, never completed) work, ListMultipartUploads as the service key shows the open upload, ListParts
  answers 200, AbortMultipartUpload answers 204 and the upload is gone from the list.
- **Interrupted multipart with the narrow policy (`CONSUMER_MULTIPART_ACTIONS=false`): the key cannot clean up.** The first
  version of the check expected CreateMultipartUpload to be refused and failed. It answers 200, and UploadPart answers 200, because both need only
  `s3:PutObject`, which the key must have. ListMultipartUploads and AbortMultipartUpload answer 403, so the key can
  start uploads it can neither see nor abort; only the root key removes them (204). An application that never calls
  CreateMultipartUpload is not affected, and the monitoring probe alerts on open uploads. A key that leaks could fill
  `.rustfs.sys/multipart` with 1 MiB parts that only the root key can list and abort. That run, with the actions off, gave
  1 FAIL in each of the single node, the cluster and the patched-image runs. Decision: the profile now includes the three
  actions by default, so the key can clean up its own uploads. With `false` the check records what the key can do and
  reports SKIP. The rclone check that expects ListMultipartUploads to be denied runs in its `multipart` mode by default
  (`ACC_MULTIPART_ACTIONS` defaults to true); the denied side is still tested with `ACC_MULTIPART_ACTIONS=false`.

## 4. Operations evidence: status done

Tools: `scripts/consumer/run-sdk.sh` (Node 22 container, `@aws-sdk/client-s3` 3.1179.0, exact version and
`package-lock.json`) and `scripts/consumer/run-rclone.sh` (rclone 1.76.1). Run as the restricted user with the SDK's
default checksum behavior left on. Evidence: `sdk-battery-single.txt`, `sdk-battery-cluster.txt` (through HAProxy),
`sdk-battery-tls-single.txt`, `sdk-battery-tls-cluster.txt`, `rclone-*.txt`.

| Check | Single | Cluster (via HAProxy) | TLS single | TLS cluster |
|-------|--------|-----------------------|------------|-------------|
| HeadBucket | pass | pass | pass | pass |
| CRC32 checksum on the wire (loopback capture proxy): `x-amz-checksum-crc32` + `x-amz-sdk-checksum-algorithm: CRC32` on a Buffer PutObject, stored and returned by HeadObject | pass | pass | pass | pass |
| stream body: `aws-chunked` with trailer `x-amz-checksum-crc32`, `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, round trip | pass | pass | pass | pass |
| deliberately wrong CRC32 and wrong SHA-256: 400 BadDigest, object absent | pass | pass | pass | pass |
| sizes 0 B, 1 B, 5 MB, 10 MB: SHA-256, length, `tipo` | pass | pass | pass | pass |
| `tipo` ASCII, empty, spaces and symbols, 1,024 and 1,900 characters, percent-encoded UTF-8 | exact | exact | exact | exact |
| `tipo` raw Latin-1 (`ação-café`) | refused: 403 SignatureDoesNotMatch "invalid signed header: x-amz-meta-tipo" | same | same | same |
| `tipo` raw characters outside Latin-1 | refused inside Node before sending ("Invalid character in header content") | same | same | same |
| ListObjectsV2, 2,500 keys, prefix, page sizes 1000, 7 and 2500: no duplicates, none missing, ascending order; two listings with different page sizes identical; prefix isolation (20 other keys); StartAfter | pass | pass | pass | pass |
| DeleteObject then HeadObject and GetObject: 404; DeleteObject of a missing key: 204; 20 overwrites each read back with the new bytes | pass | pass | pass | pass |
| denied: PutObject, GetObject, ListObjectsV2, HeadBucket, DeleteObject on another bucket (403); CreateBucket, DeleteBucket, PutBucketPolicy, GetBucketPolicy, PutBucketVersioning on the own bucket (403); ListBuckets returns only the own bucket | pass | pass | pass | pass |
| cleanup: every key created is deleted | pass | pass | pass | pass |

**Limit, found and not softened:** a `tipo` value with raw non-ASCII characters cannot be stored. The Latin-1 case
fails at RustFS with 403 `SignatureDoesNotMatch` (the SDK signs one byte sequence and Node sends another); MinIO
RELEASE.2025-10-15T17-29-55Z gave the same 403 and the same client-side error for the other case (run with the same
battery against the MinIO used for the migration). The request is refused, nothing wrong is stored. The battery treats
"exact round trip or an explicit refusal" as a pass and fails only on a silently changed value. The application must
encode such values (percent-encoding round-trips exactly) or keep them ASCII.

In the first run of the cluster battery (no second bucket given) one check, "DeleteObject on a bucket that does not
exist", answered 404 NoSuchBucket instead of 403. With a real second bucket (created by root for the test) it is 403.
So a missing bucket name is distinguishable from a forbidden one for DeleteObject; GetObject, PutObject and
ListObjectsV2 gave 403 in both cases. Minor information leak, noted.

rclone as the restricted user (16 of 16 on single, cluster and TLS cluster, `run-rclone.sh`): copy out to another S3
bucket, copy back with metadata, `rclone check --download` (not the hash check: with a MinIO target the hash check works
too, but the download check is the one that compares content), SHA-256 of every file after a local copy, `tipo` kept.
Copying to a local directory keeps the content but loses `tipo` (0 of 7), so back up to an S3 target if the metadata
matters. rclone adds its own keys `mtime` (and others) to every object it uploads; they are not application metadata
but they are visible as `x-amz-meta-mtime` in HeadObject.

## 5. Durability: status done; disk-full recovery is manual

**Setting.** `RUSTFS_DURABILITY_MODE`: `strict` (default), `relaxed`, `none`. Source, `crates/ecstore/src/disk/local.rs`:
variable name line 1742; legacy `RUSTFS_DRIVE_SYNC_ENABLE` default `true` line 1738; `resolve_durability_mode` line 2018
(variable wins if valid, otherwise the legacy switch, `true` gives strict); the cached `durability_mode()` line 2041;
enum doc lines 1955 to 1980 ("Strict: Every commit point is fsynced: shard/part contents, xl.meta contents, rollback
backups, and the directory entries of commit renames").

**Effective configuration of the running container.** No durability variable is set (`docker inspect` and
`/proc/<pid>/environ` of the server process show none), and the start-up log says:
`"message":"Storage durability mode resolved","event":"disk_local_durability_mode","mode":"strict"` (emitted at
`local.rs:2053`). `acceptance.sh` repeats this check when given the node container names.

**Existing evidence (cited, not repeated).** `s3-compat-20261212.md` section 2.6: a system call trace shows `fdatasync`
on data and `xl.meta` and `fsync` on the directories before the response reaches the client in strict mode; two runs of
12 SIGKILL cycles lost no acknowledged object.

**Own kill cycles** (`scripts/consumer/kill-cycles.sh`, `kill-single.txt`, `kill-cluster.txt`). Four writer threads put
objects of 0 B to 5 MiB through the restricted user; an object is logged only after HTTP 200; after a random 3 to 8 s
every node container is killed with SIGKILL (single: the node; cluster: all four together), restarted, and every object
acknowledged so far is read back and compared by SHA-256.

| Run | Cycles | Acknowledged objects verified | Missing | Corrupt |
|-----|--------|-------------------------------|---------|---------|
| hardened single node | 12 | 6,556 | 0 | 0 |
| 4-node cluster behind HAProxy, all nodes killed together | 12 | 4,388 | 0 | 0 |

Caveat on the cluster run: another test on the same stack ran at the end and the final extra verification call
printed a connection error (a traceback in the log); all twelve per-cycle verifications completed with 0 missing and
0 corrupt, and the script's result line is PASS. The verify tool now retries and counts an unreadable object as a
failure. Not repeated.

**Disk full** (`scripts/consumer/diskfull-test.sh`, evidence `diskfull-run.txt`, `diskfull-health.txt`). A 64 MiB
tmpfs-backed Docker volume made with `docker volume create --driver local --opt type=tmpfs ...` (no host change), single
node on it.

- 63 objects of 1 MiB were acknowledged; the 64th and every later write, including 0 B and 1 B objects, answered
  **503 ServiceUnavailable** (not 507, not 500).
- Reads, HeadObject and ListObjectsV2 kept working; all 63 acknowledged objects read back with the right SHA-256.
- `/health` 200 and **`/health/ready` stays 200** with `degradedReasons: []` and storage "connected" while every write
  fails. The health endpoints do not show a full disk. Capacity has to be watched separately (section 9).
- **DeleteObject also answers 503 on a full volume**, so the application cannot free space through the API.
  Two attempts to delete objects changed nothing, and in an earlier try, writes did not resume in 400 s.
- Recovery that worked: stop the node, copy the volume to a larger one, start the node on it
  (`scripts/consumer/diskfull-recover.sh`; on a real host: grow the filesystem or move the data directory to a bigger disk,
  then start). After the restart all 63 objects verified, a write succeeded at once, and deletes worked again.
- Do not delete files under the volume by hand to make room unless you know what they are: only
  `.rustfs.sys/tmp/.trash` holds already deleted data.
- A tmpfs volume loses its content when no container has it mounted. The test keeps a holder container on the volumes;
  a first attempt without it lost the data (a test artifact, not a server finding).

## 5a. Power loss of the machine: status done for a virtual machine, host power loss not modeled

Harness: `scripts/consumer/powerloss/` (`stack.sh` brings the single-node stack up on the machine under test, `cycles.sh`
runs the cycles, `powerloss.py` writes and verifies, `report.py` makes the table). The writer runs on the hypervisor host,
outside the machine that loses power, so its log of acknowledged objects survives the cut.

**Method.** Three writer threads put objects of 20 KiB to 25 MiB (55% up to 128 KiB, 35% up to 2 MiB, the rest larger) with
single PutObject calls and user metadata, through the restricted key. A line (key, SHA-256, size, time) is logged and
fsynced only after the 200. After a random 3 to 20 s the VM is cut with `qm stop` (immediate stop, no guest shutdown) or
`qm reset`, started again, and the node must come back by itself (compose restart policy). Then every acknowledged object
is read back and compared by SHA-256, size and metadata, earlier cycles must still be listed with the acknowledged size, and
every key nobody acknowledged must be complete (its body matches the SHA-256 in its own metadata and the size in its key).
A final sweep reads back every object of every cycle.

**Machine.** Ubuntu 24.04 VM, 4 vCPU, 8 GiB, 32 GiB disk on a ZFS zvol, virtio SCSI, `cache=none`, ext4 with the default
mount options, Docker from the distribution, the stack from `compose.single.yaml` with only the test relay added.

| Run | Cut | Cycles | Acknowledged | MiB | Verified | Missing | Corrupt | Partial | Unacknowledged but complete | Ready after start (median, max) |
|-----|-----|--------|--------------|-----|----------|---------|---------|---------|-----------------------------|-------------------|
| default (strict) | `qm stop` | 20 | 9,511 | 11,349 | 9,511 | 0 | 0 | 0 | 17 | 17 s, 18 s |
| default (strict) | `qm reset` | 5 | 3,072 | 3,817 | 3,072 | 0 | 0 | 0 | 3 | 14 s, 16 s |
| negative control, `RUSTFS_DURABILITY_MODE=none` | `qm stop` | 20 | 20,502 | 25,491 | 16,541 | 979 | 2,982 | 0 | 0 | 16 s, 17 s |

In the strict runs every cycle passed, the node was healthy again without any manual step, the start-up log of every `qm reset`
cycle carries `disk_local_durability_mode` with `mode: strict` and no `non_strict_mode_configured` line, and the `qm stop`
cycles were checked on the last start (a hard stop loses the container log of earlier starts; `cycles.sh` now saves each
start). The negative control logged `non_strict_mode_configured` at every start and lost or corrupted acknowledged objects
in every cycle after the first few: the test can see loss, so the strict result means something.

**What this proves.** With the single-node profile as shipped (strict), no object acknowledged with HTTP 200 was lost,
truncated or altered in 25 cuts, in a guest whose page cache and unflushed state vanish at every cut, with a virtio disk at
`cache=none` (a guest flush reaches the host). It does not prove survival of a power cut of the physical host.

**Host storage.** The disk is a zvol on a pool of two SATA SSD raidz vdevs with an NVMe log device (SLOG) and an L2ARC. The zvol
has `sync=standard`, `logbias=latency`, `primarycache=metadata`. With `sync=standard` a guest flush becomes a ZIL commit on
the host, so acknowledged data survives a VM stop although the host RAM is kept. A `sync=disabled` dataset would have hidden a
loss (the host would keep the data anyway), so the setting matters for how the test is read; here it is the safe default and
cannot have caused a loss. Host power loss would still be covered if `sync=standard` and the devices honor flushes. That is
not tested.

**Container user 10002.** `CONSUMER_UID` and `CONSUMER_GID` (default 10001) set the user of the node, init and test
containers, and the owner `gen-secrets.sh` gives the secret files. With the volume and secrets owned by 10002 the node starts
as 10002 (`docker top` shows `rustfs` and `docker-init` as 10002) and init converges. Finding: the image ships
`/data/.rustfs/{events,audit}` owned by 10001, and Docker copies them into a new volume, so they stayed 10001 (mode 755,
empty). Both composes now run a one-shot `prep` service before the nodes that gives every file of the data
volume to `CONSUMER_UID:CONSUMER_GID` (no network, no credentials, only the chown capabilities), and the acceptance check
`item5.data-ownership` fails on any file owned by another user. Run under 10002 after the fix: `prep` exit 0, acceptance
44 passed, 3 skipped; the ownership check itself first failed only because BusyBox `find` has no `-uid` (now `-user`),
and a direct listing of the volume found 76 entries, none owned by another user or group. The cluster `prep` service covers the four node volumes. Final run on the 4-node cluster under 10002 with the defaults (multipart actions on) and
`ACC_DESTRUCTIVE=1` (2026-12-14): 51 PASS, 0 FAIL, 1 SKIP (the start-up log line). `item5.data-ownership` PASS,
`item5.kill-cycles` PASS (3 cycles), `item3.multipart-uploads` PASS, IAM propagation 0.06 s. The earlier run, described
next, was made with the actions off and the kill cycles not set.

An earlier run on the 4-node cluster with `CONSUMER_UID=CONSUMER_GID=10002`
(2026-12-14, new project name, secrets owned by 10002): `prep` exited 0, all four nodes healthy, init converged, and
`acceptance.sh` with `ACC_NODES` set to the four node containers, `ACC_VOLUMES` to the four volumes, `ACC_NODE_URLS` and
root credentials ran 49 PASS, 1 FAIL, 2 SKIP. `item5.data-ownership` PASSED (every file of the four volumes belongs to
the node user), SDK battery 40 of 40, rclone 16 of 16, erasure bound, IAM propagation (slowest change visible on every
node after 0.06 s), and the new clock skew and SSE checks. The one FAIL is the multipart check of the next section, run
with the actions off, which was the default that day. The two SKIP lines are the start-up log line (the default log level hides it) and the
kill cycles (`ACC_DESTRUCTIVE` was not set). The stack and its volumes were removed afterwards.

## 6. Erasure with a bound: status done

**What governs it** (`crates/ecstore/src/disk/local.rs`, 1.0.7):

- A plain `DeleteObject` in a bucket that was never versioned moves the object to `.rustfs.sys/tmp/.trash` and removes it
  at once (`move_to_trash_with_namespace_owner`, line 9801, with the immediate-purge branch at 9926).
- Data that is replaced (an overwrite, or an aborted multipart upload) goes to `.rustfs.sys/tmp/.trash/<id>` and waits for
  a background sweep. The sweep interval is the constant `DELETED_OBJECTS_CLEANUP_INTERVAL = 5 minutes`
  (line 160), first run 5 minutes after the disk starts (lines 8281 to 8282), then every 5 minutes; each sweep removes
  everything in the trash (`cleanup_deleted_objects`, line 8508). There is **no retention age** and **no environment
  variable or setting for the interval**: a search of `crates/` and `rustfs/` for trash, cleanup interval or retention
  settings found none. Separately, `STALE_TMP_OBJECT_EXPIRY` is 24 hours for stale temporary directories (line 161); it is
  not about deleted objects.
- **Test of changing it:** not possible, since no setting exists. What does change it is a restart: at start
  `cleanup_tmp_on_startup` (line 8355) renames the whole `.rustfs.sys/tmp` tree, trash included, and removes it in the
  background. Measured: a 3 MB object was overwritten, the old content was in the trash, the node was restarted, and the
  old bytes were gone before the node reported healthy (11 s, `erasure-restart-lever.txt`).

**Measurement** (`scripts/consumer/erasure-dist.sh`, `py/erasure.py`). The tool container mounts every data volume
read-only. Each object holds a unique marker repeated through its whole content. After the acknowledgement the tool scans
all files on all volumes, `.rustfs.sys` included, once per second until no file contains the marker. 12 objects per
case, started 25 s apart so that they fall at different points of the 5-minute cycle. Bucket never versioned.

| Case | Single node: gone after (min / median / max) | 4-node cluster: gone after (min / median / max) |
|------|----------------------------------------------|-------------------------------------------------|
| DeleteObject, 2 KB inline object | 0.0 / 0.1 / 0.5 s | 0.0 / 0.4 / 1.4 s |
| DeleteObject, 300 KB | 0.0 / 0.1 / 0.4 s | 0.1 / 0.3 / 1.3 s |
| DeleteObject, 3 MB | 0.0 / 0.1 / 0.3 s | 0.0 / 0.3 / 1.3 s |
| overwrite, 2 KB inline object (old bytes) | 0.0 / 0.1 / 0.5 s | 0.1 / 0.4 / 1.4 s |
| overwrite, 3 MB object (old bytes) | 9.1 / 159.2 / 284.8 s | 5.3 / 155.5 / 281.0 s |

Every object was found on the volumes before the delete (one file on the single node, two on the cluster, where the
erasure-coded data shards hold the marker). None was left at the end of the observation (420 s).

**The bound an operator can promise** for a never-versioned bucket on this image:

- After an acknowledged DeleteObject: no byte of the object remains within **2 s** (measured maximum 1.4 s,
  including the scan time of the tool, about 1 s on the cluster).
- After an acknowledged overwrite: inline objects (2 KB) within 2 s; larger objects within **5 minutes plus the time of
  one sweep**, about 305 s (measured maximum 285 s). This is the interval constant; it cannot be configured. Aborted
  multipart uploads follow the same trash path (the earlier report measured 290 s).
- To make it immediate: restart the node (cluster: node by node). That is a supported action but it interrupts the
  node for about 11 s.
- If the application needs a hard bound without a restart, avoid overwriting: write a new key, then delete the old one.

Not measured: objects between about 2 KB and 300 KB on overwrite (the inline threshold is not documented here; 300 KB
was measured only for delete), multipart-uploaded objects on delete, and an overwrite while a node is down.

**Never-versioned bucket and the `xl.meta` residue.** The residue seen in versioning-suspended buckets (a deleted small
object's content staying inside `xl.meta`) did not appear in the never-versioned application bucket: after DeleteObject
of the 2 KB inline objects no file on any volume still contained the marker (12 of 12 on the single node, 12 of 12 on
the cluster, `present_before` 1 or 2, then 0). The suspended-bucket case itself was not run again here.

## 7. TLS between the application and storage: status done

Files: `compose.single.tls.yaml`, `compose.cluster.tls.yaml`, `haproxy/haproxy-tls.cfg`, `scripts/consumer/gen-tls.sh`.

**Certificates.** `gen-tls.sh init DIR` makes an ECDSA P-256 CA (`ca/ca.crt`, `ca/ca.key`, 825 days) and one leaf per
service with SANs `<service name>`, `rustfs`, `localhost`, `127.0.0.1`. Layout, mounted read-only into the containers:

| Path under DIR | Contents | Owner and mode |
|----------------|----------|----------------|
| `ca/ca.crt` | public CA certificate for the application and rclone | 0644 |
| `ca/ca.key` | CA key; keep it off the server | 0600 root |
| `single/`, `node0/`..`node3/` | `rustfs_cert.pem`, `rustfs_key.pem`, `ca.crt` (the RustFS TLS directory, `RUSTFS_TLS_PATH=/tls`) | key and cert 0600, uid 10001; `ca.crt` 0644 |
| `haproxy/` | `haproxy.pem` (certificate and key), `ca.crt` | 0600, uid 99 |

The read-only, non-root profile needs nothing writable for TLS: the directory is a read-only bind mount and files are
replaced from the host side. Single node: RustFS serves TLS itself. Cluster: nodes serve TLS to each other (their
`ca.crt` is the trust for peers) and to HAProxy, which verifies the node certificate and name (`sni`, `verifyhost`);
the application talks TLS to HAProxy.

**Tested with the SDK trusting the CA** (battery 38 of 40 listed checks plus the two non-ASCII refusals as in section 4;
`NODE_EXTRA_CA_CERTS`): single, and cluster through HAProxy. A client without the CA fails the handshake
(`CERTIFICATE_VERIFY_FAILED`). rclone 16 of 16 over TLS (`ca_cert`) on the cluster. TLS 1.3 negotiated.

**Rotation.**

- Single node, no downtime: `gen-tls.sh rotate DIR single` replaced the files (atomic rename). With
  `RUSTFS_TLS_RELOAD_ENABLE=true` (interval 30 s) the new certificate was served about 8 s later, **no restart**.
  A request loop (HeadBucket every 100 ms as the restricted user) ran through it: 963 requests, 0 failed
  (`tls-rotation-single.txt`).
- Cluster, node certificates: `rotate DIR node0` and the others; each node served its new certificate within 45 s
  with no restart. In the second run, rotating node1 produced no failed request (`tls-rotation-cluster-2.txt`).
- Cluster, the HAProxy certificate: replace `haproxy.pem` and send `USR2` to the HAProxy container (`docker kill -s USR2`).
  The new certificate is served at once, **but** the reloaded HAProxy starts with all servers down
  (`init-state fully-down`) and answered **503 to 9 requests in about one second** in a 10 requests-per-second loop
  (twice: 9 of 1,030 and 9 of 739 requests). The SDK's default retries are likely to hide it; that was not tested.
  Avoid it by rotating the HAProxy certificate in a quiet moment.
- CA rotation: not tested. Distribute a bundle with old and new CA first, change the leaves, then remove the old CA (the
  upstream document `docs/operations/tls-certificate-rotation.md` says the same: an old-plus-new trust overlap).

**Plain HTTP on an isolated internal Docker network: what it does and does not protect against.** The network is
`internal: true` and nothing is published, so no host outside the Docker host can reach the storage, and traffic never
leaves the host's bridge. What that means:

- Protects against: access from other machines and from the internet (nothing is published or routed); a network
  scan from outside.
- Does not protect against: another container that you attach to the same network, or any process that can run as root
  on the host (it can read the bridge traffic, the volumes and the secret files); a compromised application container
  (it sees its own credentials in memory and all traffic it generates anyway); a later change of the compose file that
  publishes a port or joins another network (nothing then encrypts the traffic); and it gives no server authentication
  (a container that takes the name `rustfs` on that network receives the application's signed requests; SigV4 does not
  reveal the secret key, but the object content, already encrypted by the application in this case, is exposed to it).
- Because the application encrypts objects itself, the content is protected in both cases. What plain HTTP leaves
  visible is request metadata: bucket, key names, `tipo`, sizes and timing.
- Cost of TLS here: a CA, certificate rotation (the measures above), the HAProxy reload blip, and a slightly bigger
  health check. Choose TLS if other tenants, containers or administrators share the host or the network; choose plain
  HTTP on the internal network if the host is single-tenant and you accept the list above.

## 9. Monitoring without a Prometheus endpoint: status done

RustFS 1.0.7 pushes OTLP metrics and has no scrape endpoint. Smallest set that worked (`compose.monitor.yaml`,
`monitor/`):

- An OpenTelemetry Collector (contrib 0.140.1, metrics only, config of 22 lines) receives OTLP over HTTP from the
  node and exposes Prometheus text on `metrics:8889` (internal only). Series used: `rustfs_s3_http_requests_total{method,op,outcome}`,
  `rustfs_io_get_object_request_duration_seconds_*` (the metric names come from the observability layer's rules).
- `monitor/probe.py` (standard library, 140 lines): readiness of each target, a write, read and delete canary of 4 KB
  as the restricted user with latencies, free space and size of every data volume (`statvfs` on read-only subpath
  mounts of the multipart and tmp directories only, see "IAM records at rest" in section 2), open multipart uploads and bytes, trash and tmp bytes, and per-outcome request counts and the GET duration
  sum and count taken from the Collector. Serves `/metrics` on 9100 or prints once.
- `monitor/alerts.yml`: Prometheus rules.

Networks. The OTLP receiver has no authentication, so anything that can reach port 4318 can push forged series and
hide or trigger alerts. The add-on uses three internal networks: `storage` (application, init, probe and the node:
S3 traffic only), `otlp` (the node and the collector) and `mon` (the collector's Prometheus output, the probe and
your Prometheus). The receiver binds to the address of the alias `otlp-receiver`, which exists only on `otlp`, and the
Prometheus exporter binds to the alias `metrics` on `mon`. Checked on 2026-12-12 after this change: from a container
on `storage`, `otlp-receiver` and `collector` do not resolve and every collector address on 4318 refuses or times out;
from `mon`, 4318 is refused; node metrics keep arriving.

Recommended alerts (starting values; tune to the load):

| Condition | Threshold | For | Severity |
|-----------|-----------|-----|----------|
| `/health/ready` not 200 | any | 1 min | page |
| canary put, get or delete failing | any | 2 min | page (this is the one that catches a full disk) |
| canary PutObject latency | over 1 s | 5 min | warn |
| volume free ratio | under 15% warn; under 5% or under 512 MiB page | 5 min / 2 min | warn / page |
| share of 5xx among S3 requests | over 1% | 5 min | page |
| share of 4xx | over 20% | 10 min | warn |
| share of GetObject calls over 1 s | over 5% | 10 min | warn |
| open multipart uploads | over 0 | 24 h | info (this application has none) |
| trash bytes | over 0 | 15 min | info (the sweep runs every 5 min) |

Test (`scripts/consumer/mon-test.sh`, `monitor-test.txt`): each condition was induced on a single node on a 128 MiB capped
volume and the signal read before and after.

| Induced | Signal | Before | After |
|---------|--------|--------|-------|
| 30 requests answering 403 and 30 answering 404 | `rustfs_probe_s3_requests_total{outcome="4xx"}` | 7 | 67 |
| 3 multipart uploads abandoned (5 MiB part each) | `rustfs_probe_multipart_open_uploads` | 0 | 3 (15.7 MB) |
| one 3 MiB object overwritten | `rustfs_probe_trash_bytes` | 2,555 | 3,150,588 |
| node paused for 15 s (`docker pause`) | `rustfs_probe_ready_http_status`; canary | 200; success, latency ms | 0; all three fail after 10 s |
| volume filled until PutObject fails | `rustfs_probe_volume_free_ratio` | 0.999 | 0.0 |
| same moment | `rustfs_probe_canary_success{op="put"}` | 1 | 0 |
| same moment | `rustfs_probe_s3_requests_total{outcome="5xx"}` | absent | 1 (the failing PutObject); `cancelled` 5 from the pause |
| same moment | `/health/ready` | 200 | **200** (no change) |

The 5xx counter moved by one because the fill loop stops at the first failure; a client that keeps writing raises it
steadily. Latency of a slow but answering server was not induced (the pause test shows only the timeout case); the
GET duration histogram is exposed and moves with traffic (its count rose with the test traffic) but no slow-response
condition was produced.

## 10. High availability: status done for one node lost; two hosts do not give availability

Topology: four nodes, one drive each, behind HAProxy, all on one host. It survives the loss of one node process or
container (SIGKILL, SIGTERM, empty replacement drive). It does not survive the host or its disk.

**Restricted-user battery through the proxy:** SDK battery and rclone passed on the cluster (section 4).

**IAM propagation** (`scripts/consumer/py/iamprop.py`, `iam-propagation-cluster.txt`). 25 trials. In each, a fresh user is
created, attached, detached, re-attached, disabled and deleted through the admin API on node0. After every call returns
the other three nodes are polled directly with the user's own credentials (HeadBucket every 50 ms). Time until the
slowest of the other nodes gave the expected answer:

| Change | n | never seen | min | median | p90 | max |
|--------|---|-----------|-----|--------|-----|-----|
| create + attach | 25 | 0 | 0.00 s | 0.00 s | 0.01 s | 0.02 s |
| detach | 25 | 0 | 0.01 | 0.01 | 0.01 | 0.01 |
| attach | 25 | 0 | 0.00 | 0.01 | 0.01 | 0.01 |
| disable | 25 | 0 | 0.00 | 0.00 | 0.00 | 0.00 |
| delete | 25 | 0 | 0.01 | 0.01 | 0.01 | 0.02 |

So with all nodes up the change is effectively synchronous (the admin call returns after the peers were told). The
upstream notes mention a 120 s reload timer (`crates/iam/src/manager.rs:229`); that is the fallback for a node that
missed the notification (for example one that was down). **Not tested:** a change made while a node is down, and then
the node returning.

**Node loss and rejoin under a write and read loop** (`scripts/consumer/ha-nodeloss.sh`, `py/haloop.py`). 60 keys, each
with one writer thread overwriting it with versioned bodies that carry their own SHA-256; four readers check that the
hash is right and that the version is not older than the last acknowledged one; through HAProxy as the restricted user,
170 s, node1 killed (SIGKILL) at t+15 s and started 25 s later, node2 stopped (SIGTERM) at t+71 s and started 25 s later.
Result of the final run (`ha-nodeloss-final.txt`): 6,793 acknowledged PutObject, 31,577 successful reads, **0 stale reads,
0 corrupt reads, 0 lost or regressed writes** (every key read back at the end was between its last acknowledged and
last attempted version). Errors the client saw: 8 PutObject and 22 GetObject failures in total (3 and 14 as 503, 1 and 1
as 502 from HAProxy, 4 and 7 as a connection closed without an answer). They fall at t+15 s (the SIGKILL), t+20 to 43 s
(HAProxy still sending to the dead node until two failed checks, then the rejoin) and t+74 s (the SIGTERM); none after
the nodes were back. So one node lost costs a few seconds of errors for requests in flight, and the application
must retry. Two earlier runs are kept in the evidence with their causes: concurrent writers per key (below) and a load
generator that ran out of ephemeral ports (`OSError 99 Address not available`, 176 false failures; the loop is paced since).

A first run used several writer threads per key. It reported 226 "stale" reads and no corruption or loss. That was an
artifact: two writers on the same key can finish out of order, so the server legitimately ends with the older
version. With one writer per key the count is 0. The first run's evidence is kept
(`ha-nodeloss-first-run-concurrent-writers.txt`) with this explanation.

**Replace a node with an empty volume** (`scripts/consumer/ha-replace.sh`, `ha-replace.txt`): 1,975 acknowledged objects
were written, node2 was stopped and removed, its volume deleted and recreated empty, and the node started again with no
manual step. It was healthy after 11 s, and the replaced volume held a copy of every object 38 s after the start (the
heal runs by itself). All 1,975 objects verified by SHA-256 through the proxy afterwards. Procedure: stop and remove
the node, remove its volume, create an empty volume with the same name, `docker compose up -d --no-deps nodeN`, wait
until healthy, wait until the volume holds the objects (count `xl.meta` files under it), then verify.

**What the loss of nodes does** (`scripts/consumer/ha-twohost.sh`, `ha-twohost.txt`; the nodes are only stopped, on one host):

| Nodes stopped | Reads, HeadObject, listing | PutObject | DeleteObject | `/health/ready` of survivors |
|---------------|----------------------------|-----------|--------------|------------------------------|
| 1 | 200 | 200 | 204 | 200 |
| 2 | 200 | **503** | **503** | **200** |
| 3 | **503** | 503 | 503 | 503 |

**Two hosts, from the source and the test.** Four drives: 2 data and 2 parity. Read quorum 2, write quorum 3
(`set_disk/metadata.rs:560`: with data equal to parity the write quorum is data plus one). Cluster-wide and IAM
metadata writes need a majority (`set_drive_count / 2 + 1` = 3, `set_disk/ops/object.rs:9086`).

| Split | Host lost | What survives |
|-------|-----------|---------------|
| 2 and 2 | either | reads and listing only; no writes, no deletes (2 nodes left, quorum 3) |
| 3 and 1 | the host with 3 | nothing (1 node left) |
| 3 and 1 | the host with 1 | everything (3 nodes left) |

Plain statement: **two hosts cannot give real availability for the loss of a host.** In a 2 and 2 split a lost host
leaves a read-only service, and the survivors' `/health/ready` still says 200, so a load balancer keeps sending
writes that fail with 503. A 3 and 1 split survives only the loss of the small host, which is the host nobody cares about.
A third site, or an arbiter that holds one more node, is what a majority needs. The 2-node-loss behavior was shown on one host by stopping the
containers that would sit on the lost host (rows 1 to 3 above); the cross-host network behavior (partitions, latency)
was not tested.

The alternative the layer already has for two hosts is asynchronous bucket replication to a second deployment with manual
promotion. It was measured elsewhere: acknowledged writes in the last 1.5 s before a primary loss can be missing on
the second site. That gives recovery with a small loss, not continuous availability.

Also seen: a node in the cluster answers `/health/ready` 200 while the cluster has no write quorum, so health checks
of nodes cannot be used to detect "writes unavailable" (the canary in section 9 can).

## 11. Migration from MinIO: status done

Scripts: `scripts/consumer/migration-test.sh` (drill), `migrate/rclone-inner.sh` (copy and sync), `py/migrate.py`
(seed, change, verify). MinIO: `coollabsio/minio:RELEASE.2025-10-15T17-29-55Z`, own container with credentials from a file.

Test data: 3,000 objects in one bucket, prefix `mig/`, 1,331 MiB: sizes 0 B to 10 MiB (3% empty, 77% up to 100 KB, 17% up to
2 MB, 3% from 5 to 10 MiB), 9 content types, `tipo` metadata (6 values), keys such as `awkward/ação/relatório 2026
(final).pdf`, `plus+sign&and=equals.txt`, `percent%20literal%.bin`, Japanese and emoji names, a path 10 levels deep, `UPPER/Mixed Case.TXT`, `star*question?.txt`, `backslash\name.txt`. MinIO itself refused three
of my awkward keys (a `.` or `..` path segment, `//`, and a 480-character name): they are not in the set, so the test
does not cover them. The seed prints a "rejected by the source" line.

Procedure:

1. **Copy while the old system is live:** `rclone copy MINIO:bucket/prefix RUSTFS:bucket/prefix -M --checksum`
   (`-M` copies user metadata and Content-Type). The destination credentials are the restricted user's, the bucket and the
   policy exist (init ran); `--s3-no-check-bucket` is set because that user cannot create buckets.
2. **Freeze writes** in the application (stop it, or put it in read-only mode). Note the time.
3. **Final sync:** `rclone sync ... --max-delete N` (preview with `--dry-run` first; `sync` also deletes at the destination
   objects that were deleted at the source during the window).
4. **Verify:** `py/migrate.py verify` compares every object on both sides: key set, size, SHA-256 of the downloaded
   content, user metadata, Content-Type; one result line `MIGRATION-VERIFY PASS|FAIL objects_a=... missing_on_b=...`.
   The metadata comparison ignores the keys rclone adds (`mtime`, `atime`, `btime`; `VERIFY_IGNORE_META`).
5. **Switch** the application to the RustFS endpoint and credentials; start it.
6. **Keep MinIO** unchanged and read-only for an agreed period (remove the write permission of the application's MinIO
   user; not tested here, since MinIO's admin API is not the one this profile uses).
7. **Rollback:** stop the application, give MinIO write access back, `rclone sync RUSTFS:bucket/prefix MINIO:bucket/prefix -M --checksum`
   (preview first), verify with the roles swapped, switch the application back.

Drill result (`migration-drill.txt`):

```
seeded 3000 objects, 1331 MiB, largest 10485760 bytes, 9 content types
step 4 (after 20 added, 10 modified, 5 deleted on MinIO during the window):
MIGRATION-VERIFY PASS objects_a=3014 objects_b=3014 compared=3014 missing_on_b=0 extra_on_b=0 size_diff=0 sha256_diff=0 metadata_diff=0 content_type_diff=0
step 6 (after 15 added, 8 modified, 4 deleted on RustFS, rolled back to MinIO):
MIGRATION-VERIFY PASS objects_a=3025 objects_b=3025 compared=3025 missing_on_b=0 extra_on_b=0 size_diff=0 sha256_diff=0 metadata_diff=0 content_type_diff=0
step 7 (one object's tipo changed on RustFS): MIGRATION-VERIFY FAIL ... metadata_diff=1
MIGRATION-DRILL PASS
```

Findings during the drill: `ListObjectsV2` with `encoding-type=url` encodes a space as `+` on MinIO and as `%20` on
RustFS; the SDKs decode both, but a hand-written client must use `unquote_plus` (my first verify did not and reported false
differences). rclone adds `x-amz-meta-mtime` to every uploaded object (above). Not tested: objects over 10 MB (rclone
would switch to multipart above 200 MiB), versioned source buckets, ACLs.

## 13. Acceptance script

`scripts/consumer/acceptance.sh`: inputs by environment (header of the script): `ACC_ENDPOINT`, `ACC_BUCKET`, `ACC_CREDS`
(restricted credentials file with `S3_ACCESS_KEY=` and `S3_SECRET_KEY=` lines), optional `ACC_ROOT_CREDS`, `ACC_CA`,
`ACC_NETWORK`, `ACC_NODE_URLS`, `ACC_VOLUMES`, `ACC_NODES`, `ACC_MULTIPART_ACTIONS`, `ACC_DESTRUCTIVE`. Needs only Docker; it starts throwaway
containers (and installs the pinned SDK into a named volume the first time, which needs access to the npm registry
from the default bridge network). It touches only keys beginning with `nt-ci-` and a second bucket named `nt-ci-other-*`
created and deleted with the root credentials when those are given. One PASS, FAIL or SKIP line per check, one final line,
non-zero exit on any FAIL.

Checks: item 4 (every line of the SDK battery as its own result, then the rclone round trip), item 3 (the bucket is not
anonymously readable, STS denied, clock skew, multipart uploads and SSE without a KMS as in section 3a), item 6 (delete bounded at 30 s for inline and 3 MiB objects; the overwrite of a 3 MiB object gone
within 330 s), item 10 (IAM propagation, 5 trials, slowest under 10 s, none missing), item 5 (strict durability from the
node log and the absence of an override; with `ACC_DESTRUCTIVE=1` kill cycles on the listed containers).
Measured on the cluster (`acceptance-cluster-nodestructive.txt`): 45 PASS, 0 FAIL, 2 SKIP in 202 s (SDK battery 40 of 40,
rclone 16 of 16, bucket not public, erasure bound, IAM propagation slowest 0.06 s). On the single node
(`acceptance-single.txt`, 93 s) the first run had two FAIL lines that were fixed afterwards: the raw non-ASCII
`tipo` cases (now an accepted refusal, section 4) and a durability check that depended on the start-up log line
still being in the container log; when the line has rotated out of the log the check now reports SKIP if no override
variable is set. The destructive run (`ACC_DESTRUCTIVE=1`, 3 kill cycles of all four nodes, no root credentials given) passed the kill
cycles and rclone, and failed one SDK line, the DeleteObject-on-a-nonexistent-bucket 404 described in section 4; the
battery now accepts 404 there when no real second bucket is supplied. That run was not repeated after the change.

### Credential files during a run

`acceptance.sh` splits the root and application credentials into single-value files in its scratch directory. The
directory is mode 0700; as root the files are owned by uid 10001 with mode 0400 (the uid of the test containers), never
world-readable; a trap removes them on exit. The other scripts keep only non-secret data (key names, hashes, scripts) in
their scratch directories, which are created by `shared_dir` (owner 10001, mode 0700 when run as root). Checked on the
test server while the gate was running, with the scratch directory under `/tmp` (world-traversable parent): the user
`nobody` got "Permission denied" listing the directory and reading `rs` and `ra`; the run passed (45 PASS with all
optional inputs, 43 PASS with root credentials only), and no credential file was left behind. An earlier version of the
script made the directory and the files world-readable (commit `7d1a7632c`); that was fixed.

## 14. Leak audit of logs, metrics and the proxy log: status done, one setting changed

`scripts/consumer/leak-audit.sh` starts the stack, sends traffic with unique markers and searches for them. The
traffic (`py/leakgen.py`, restricted user): PutObject with a marker in the key, in the user-metadata name and value,
in the content type, in the body and in the user agent; HeadObject, GetObject, ListObjectsV2 with a marker prefix,
DeleteObject; a presigned GET and a presigned GET with a tampered signature; a request signed with a wrong secret; a
request with an unknown access key that carries a marker; a denied bucket and key, a denied admin call; an anonymous
GET; an unsigned GET with a marker where a signature goes. The search covers the markers, the access and secret key
of the restricted and the root user, the IAM master key, the signature and credential of the presigned URL, and the
literals `X-Amz-Signature`, `X-Amz-Credential`, `X-Amz-Security-Token` and `AWS4-HMAC-SHA256`. All fourteen requests
got the expected answers in every run (200, 400 or 403, 204). Sources: the RustFS log at several levels, the
Collector's Prometheus output and the probe output (monitoring add-on), both of their container logs, and for the
cluster the HAProxy log and the four node logs.

| Source | Result |
|--------|--------|
| Metrics (Collector, about 3,600 RustFS series; probe, 20 series) | no hit for any marker, key, signature or literal. Labels are bounded: `bucket` has the one bucket name, `api` and `op` the operation names, no object key, access key or user label |
| Collector and probe logs | no hit |
| RustFS log, level `error` (19 lines) | no hit |
| RustFS log, `warn` and `info` (61 and 136 lines) | one finding, below |
| RustFS log, `debug` (592 lines) | many findings, below |
| HAProxy log, as shipped before this change | the request path on every request: the object key (9 lines in the run) and the names of denied buckets and keys |
| HAProxy log, after this change | no hit |
| RustFS node logs behind HAProxy | the same finding as the single node at warn and info |

Findings, each with its exact source:

1. **Denial events log the object key and the access key.** The WARN event `request denied by authorization layer`
   (`event` `s3_authorization_denied`, target `rustfs::storage::access`, `rustfs/src/storage/access.rs:1454`) has the
   fields `bucket`, `object` (the key, chosen by the caller, so also for an anonymous request) and `account` (the
   full access key of the restricted user). It appears at levels warn, info and debug. Successful requests do not log
   keys at warn or info.
2. **Debug level logs keys and more.** Per request: the path (`ReadinessGateService: Received request for path`,
   `rustfs/src/server/readiness.rs:222`), the URI with the query (the signature value is printed as `redacted`, the
   parameter names and the credential are not), the content type and the user agent in the request span, the
   access key (masked in some events, complete in others, including the root access key, 10 lines) and the account of
   authentication events. Metadata names and values and the body did not appear. Do not run production at debug.
3. **HAProxy wrote the path.** `log-format` ended in `%HM %HPO %HV` (method, path without query, version); the path is
   the object key. Both HAProxy files now end in `%HM %HV`.
4. **With the monitoring add-on, stdout is almost empty.** RustFS writes about 3 lines when `RUSTFS_OBS_ENDPOINT`
   is set, so the logs of a monitored node cannot be searched for leaks, and the warnings of finding 1 are not there
   either. The audit searches logs on the plain stack and metrics on a second run with the add-on.

Setting. The consumer default is now `RUSTFS_OBS_LOGGER_LEVEL=warn,rustfs::storage::access=error` (variable
`CONSUMER_LOG_LEVEL`, both compose files). With it the single node and the four nodes have no hit, and the audit ends in
`LEAK-AUDIT PASS` (levels tested: this default, info, debug; the hits at info and debug are listed as findings and
do not change the verdict). Trade-offs:

- **Denied requests are no longer logged.** A denial leaves no line in the log. The request still fails with 403 and
  the proxy log (cluster) shows the status, and the metrics count failed requests by outcome (`4xx`).
- **The start-up durability line is not in the log.** It is logged at info. To check it, start once with
  `CONSUMER_LOG_LEVEL=info`. `acceptance.sh` reports the durability check as skipped (with the reason) when the line
  is missing; with info it passes.
- Plain `error` also has no hit, but it hides every warning.

Denial signal without the log. Checked on the running stack with the monitoring add-on and the audit's traffic:
`rustfs_s3_http_requests_total{method, op, outcome}` (a counter, no key, bucket or access-key label) counts requests by
outcome class. Failed authentication (wrong secret, unknown access key, tampered or anonymous request) shows as
`op="unknown", outcome="4xx"` (8 GETs and 3 PUTs in the run); a request denied after the operation is known, and a
404, show as `outcome="4xx"` with the operation name (for example `s3:GetObject`). RustFS does not split 403 from 404
or give a reason in any series (`rustfs_http_server_requests_total` has only the method, `rustfs_api_requests_total`
only the operation). `monitor/alerts.yml` has two rules on it: `RustfsRejectedRequestsBurst` (more than 20
`op="unknown"` 4xx answers in 5 minutes, a wrong credential or probing) and `RustfsClientErrorBurst` (more than 50 4xx
answers in 5 minutes; split by `op` to see where). The existing `RustfsClientErrorsHigh` stays as the ratio rule.
Thresholds are starting points. On the cluster variant HAProxy's own counters are the fallback: the statistics page
(`docker exec <haproxy> wget -qO- 'http://127.0.0.1:8081/stats;csv'`) has `hrsp_4xx` per frontend, backend and node
(14 of 28 answers in the run, matching the audit traffic), only as a class. The exact 403 count is in the HAProxy log:
the status is the `%ST` field of each line, and the path is not logged. The HAProxy 3.2 image has the Prometheus
exporter built in but the profile does not enable it; enabling it would need a listener on the monitoring network.

Unexplained: the filter `info,rustfs::storage::access=error` did not behave like `warn,rustfs::storage::access=error`.
The run printed 159 lines with keys, content types, the user agent and the access key, as if a debug filter were
active. The cause was not found; only the `warn` form was verified.

Not tested here: traces and log export over OTLP (the add-on switches both off); the TLS variants; the access log
of a proxy other than HAProxy; log files on disk (the profile logs to stdout); the application's own logs.

## Defects and findings, with reproductions

1. **`tipo` with raw non-ASCII characters is refused** (also on MinIO). Reproduction: `PutObject` with
   `Metadata: {tipo: "ação"}` through `@aws-sdk/client-s3` 3.1179.0; server answers 403 SignatureDoesNotMatch
   "invalid signed header: x-amz-meta-tipo". Workaround: percent-encode.
2. **A full volume cannot be emptied through the API**: DeleteObject answers 503 like PutObject. Reproduction:
   `scripts/consumer/diskfull-test.sh`. And **`/health/ready` stays 200** while every write fails with 503 (also
   with two of four cluster nodes down).
3. **Overwritten or aborted data stays on disk up to 5 minutes** and the interval is a hard-coded constant
   (`DELETED_OBJECTS_CLEANUP_INTERVAL`, `local.rs:160`). Not new (the earlier report measured it).
4. **DeleteObject on a nonexistent bucket answers 404 while other operations answer 403** for the restricted user. Minor.
5. **HAProxy reload gives about 1 s of 503** (`init-state fully-down`, inherited from the layer's config).
6. **`ListObjectsV2 encoding-type=url`** encodes a space as `%20` where MinIO and AWS use `+`. Clients decoding with
   `unquote` (not `unquote_plus`) see different keys on MinIO; harmless for the SDKs.
7. Docker address pools on the test server were exhausted ("could not find an available, non-overlapping IPv4
   address pool"); `compose.subnet.yaml` gives the network an explicit subnet. A host issue, not a RustFS one.

8. **The service user's secret key was stored in cleartext on the data volumes** because `RUSTFS_IAM_MASTER_KEY` was
   not set (section 2, "IAM records at rest"). Reproduction on the earlier commit: create the user with init, then
   `grep -rlF` the secret over the data volume. Fixed in this layer; upstream keeps the plaintext default.

9. **The HAProxy of the cluster logged the full request line, including the query string** (`option httplog`). A
   presigned URL carries its signature in the query, so `X-Amz-Signature=<value>` landed in the container log. The profile
   does not use presigned URLs, but a client that does would leak working signatures (valid until the URL expires).
   Reproduction on the earlier commit: send `GET /bucket/key?X-Amz-Signature=<marker>` through the proxy and search
   `docker logs` of the proxy for the marker: 2 of 2 requests found. Fixed in `haproxy/haproxy.cfg` and
   `haproxy-tls.cfg` with a `log-format` that ends in `"%HM %HPO %HV"` (method, path without the query, version).
   After the change the same test finds 0 of 2 (`scripts/consumer/edge-checks.sh log`, 6 request lines logged, none with
   the marker). Checked on 2026-12-13 on the TLS cluster. The nodes log no request lines at the default level.

10. **The TLS edge offered CBC suites with TLS 1.2.** No cipher list was set, so OpenSSL's default list applied and
    `ECDHE-ECDSA-AES128-SHA256` and `ECDHE-ECDSA-AES256-SHA384` were accepted next to the GCM and ChaCha20 suites (a
    scanner also lists the SHA-1 CBC suites, which the test client cannot offer). Fixed in `haproxy-tls.cfg`:
    `ssl-default-bind-ciphers` and `ssl-default-server-ciphers` allow only ECDHE with AES-GCM or ChaCha20 (ECDSA and RSA
    certificates), and the TLS 1.3 suites are listed too. Test, `scripts/consumer/edge-checks.sh tls` (one TLS 1.2
    handshake per suite the client knows): before, 5 suites accepted of which 2 CBC (FAIL); after, 3 accepted, none
    CBC (PASS); TLS 1.3 negotiates `TLS_AES_256_GCM_SHA384`; the restricted user still gets 200 over TLS. Checked
    on 2026-12-13 on the TLS cluster. Not run: a full scanner such as testssl.sh.

11. **A client could choose the source address that an `aws:SourceIp` policy sees** (also with the single node and
    through the nodes of the cluster directly). RustFS 1.0.7 trusts forwarding headers from any private address by
    default, and the HAProxy config kept the client's `X-Forwarded-For`. Reproduction on the earlier commit
    (`scripts/consumer/edge-checks.sh xff`): a user whose only policy allows GetObject from 203.0.113.250, an address no
    container has, sends a signed GET with `X-Forwarded-For: 203.0.113.250` (header left out of the signature): HTTP 200
    through HAProxy and HTTP 200 straight to a node; without the header 403. A real client address could not be allowed
    through the proxy at all (control 403, the nodes saw the proxy). Fixed as described under "Source address and the
    proxy": after the change, on the TLS cluster, from the application network `node0` is unreachable and the spoofed
    `X-Forwarded-For`, `Forwarded` and `X-Real-IP` get 403 through HAProxy; from the backend network the same headers sent
    straight to a node get 403 as well, and the control with the client's real address gets 200 on both paths (10 of 10
    PASS). The `Forwarded` and `X-Real-IP` headers answered 400 before the change. Also 5 of 5 on the single node and 5 of 5 plus node unreachable on the plain-HTTP cluster. Not affected: the profile ships no
    IP-based policy; this closes the door for one a team adds later, and makes the node's request logs record the real
    address.

12. **The service key could start multipart uploads it could not list or abort** (section 3a): fixed by default.
    CreateMultipartUpload and UploadPart need only `s3:PutObject`, so the policy cannot stop them. With the narrow policy the
    key got 403 on ListMultipartUploads and AbortMultipartUpload and only the root key could remove the leftover parts.
    Reproduction: `py/t12_extra.py multipart` against a stack started with `CONSUMER_MULTIPART_ACTIONS=false`. The three
    actions are now in the policy by default; with `false` abandoned uploads need a root cleanup.

## What was not tested

The full cluster acceptance run after the network split first stopped at its rclone step on the TLS cluster: rclone
has no per-remote CA setting for S3 and ignored the private CA, so the copy failed with an unknown authority and then
waited. The rclone scripts now pass a CA bundle through `RCLONE_CA_CERT`. The full TLS cluster run after that fix
passed: SDK battery 40 of 40, rclone 16 of 16 on both networks, bucket not public, erasure bound, IAM propagation, and
three destructive kill cycles.

Versioned or suspended buckets in this profile; multipart objects on delete and overwrite for the erasure bound; a power
loss of the physical host (section 5a covers a virtual machine); a real second host; network partitions; CA rotation; an upgrade of the cluster variant or with writes running; a change of IAM while a
node is down; SDK retries during an HAProxy reload; `@aws-sdk/lib-storage`; read-only MinIO during migration;
sizes above 10 MB; any browser path (there is none by design).

## Open questions

- The upgrade and rollback procedure in section 1 was run once for the single node, 1.0.6 to 1.0.7. It was not run
  for the cluster variant, between two layer versions, or with an application writing during the change.
- The maintainer decides how often the pinned digests are refreshed and who signs off a digest change.

## Evidence files

On the test server, `~/rustfsha-consumer-20261212/evidence/` (removed at the end of the work; the commands that produce
each file are the scripts named above, so the files can be regenerated).
