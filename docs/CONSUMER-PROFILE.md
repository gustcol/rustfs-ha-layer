# Consumer guide: one application on RustFS 1.0.7

A short guide for a team that moves one application from MinIO to RustFS. The evidence behind every statement is in
`docs/CONSUMER-ACCEPTANCE.md`; file names below are under `deploy/consumer/` and `scripts/consumer/`.

## What to deploy

| Need | Files |
|------|-------|
| One node | `compose.single.yaml` |
| Four nodes behind HAProxy (survives the loss of one node, not of the host) | `compose.cluster.yaml` and `haproxy/haproxy.cfg` |
| Hosts where the stock AppArmor profile stops the server | add `compose.*.apparmor.yaml` |
| TLS with a private CA | add `compose.*.tls.yaml`, certificates from `gen-tls.sh` |
| Monitoring (single node) | add `compose.monitor.yaml` |

Image, pinned by digest and unmodified: `rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`.

```sh
scripts/consumer/gen-secrets.sh /path/to/secrets   # random credentials and the IAM master key, mode 0600, owner uid 10001
export CONSUMER_SECRETS_DIR=/path/to/secrets CONSUMER_BUCKET=app-data
cd deploy/consumer
docker compose -f compose.single.yaml up -d        # or compose.cluster.yaml
```

The application joins the network named by `CONSUMER_NETWORK` (declare it `external: true`) and uses
`http://rustfs:9000` with the credentials in `app_access_key` and `app_secret_key`. Nothing is published on the host.
The console is off. Only port 9000 listens, and it also serves the admin API, which answers 403 to everyone but the
root account. The root credentials are used by the node and by init only; keep them away from the application.

In the cluster the application network carries only the application and HAProxy; the four nodes sit on a separate
`backend` network (fixed subnet, see `CONSUMER_BACKEND_SUBNET`), so the application cannot reach a node directly and
the nodes believe forwarding headers only from HAProxy. A source-IP policy (`aws:SourceIp`) therefore sees the real client
address and cannot be fooled with `X-Forwarded-For`. Test tools that talk to the nodes must join the backend network.

## Init and the policy

`docker compose run --rm init` creates the bucket, the policy and the service user through the admin API. Run it at
every deploy: it converges to the same state (three runs and a run over a different pre-existing policy were
tested). It exits 2 and prints a reason if an unsigned list, read or write is not answered with 403, or if the bucket has any bucket policy (the profile uses IAM alone; `INIT_REQUIRE_NO_BUCKET_POLICY=false` tolerates only a policy it can show is private). It never
prints a secret. The policy for the seven operations:

```json
{"Version": "2012-10-17", "Statement": [
  {"Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], "Resource": ["arn:aws:s3:::BUCKET/*"]},
  {"Effect": "Allow", "Action": ["s3:ListBucket"], "Resource": ["arn:aws:s3:::BUCKET"]},
  {"Effect": "Deny", "Action": ["sts:*"], "Resource": ["*"]}]}
```

The last statement keeps the key away from STS: without it any authenticated key can call AssumeRole, and the tokens
are signed with the root secret (see `ADVISORIES-1.0.7.md`).

The three multipart actions are not needed for objects up to 10 MB with the SDK or rclone defaults (rclone switches to
multipart above 200 MiB). Set `CONSUMER_MULTIPART_ACTIONS=true` only if you want to list and abort multipart uploads
as that user.

## Readiness is not write health

`/health/ready` answers 200 while the node cannot write: with a full disk, and on a 4-node cluster with two nodes down
(reads work, writes and deletes return 503, the surviving nodes still say ready). Do not use it alone as an alert.
Add a write probe: `monitor/probe.py` writes, reads and deletes a 4 KB object as the service user every 15 seconds and
exposes `rustfs_probe_canary_success`. Alert when it is 0 for 2 minutes. `monitor/alerts.yml` has the full rule set.

The collector's OTLP receiver has no authentication, so keep it off the application's network. `compose.monitor.yaml`
puts it on its own internal `otlp` network (node and collector only) and its Prometheus output on a `mon` network
(collector, probe, your Prometheus). Do not attach the application or the collector's receiver to anything else.

## Disk full

At 100% of the volume PutObject returns 503 `ServiceUnavailable`, and so does DeleteObject, so the application cannot free
space through the API. Reads and listing keep working and nothing acknowledged is damaged. Alert on free space: warn
below 15%, page below 5% or below 512 MiB. Recovery: stop the node, move the data to a larger volume or grow the
filesystem, start the node (`diskfull-recover.sh` shows the steps); writes resume at once.

## Erasure bound (a bucket that is never versioned)

After an acknowledged DeleteObject no byte of the object is left on any data volume within 2 seconds (measured at most
1.4 s). An overwritten larger object leaves its old bytes in a trash directory for up to about 5 minutes (measured at most
285 s); the 5-minute sweep interval is a constant in the server and cannot be configured. A node restart clears it at
once. If you need a hard bound, write a new key and delete the old one instead of overwriting.

## Retry advice

Treat 503 and 502 as retryable, with backoff, for at least 30 seconds. They appear for a few seconds when a node is lost or
rejoins, when HAProxy is reloaded (about 1 s), and permanently when the disk is full or two of four nodes are down. A
retry after a lost connection can repeat a PutObject; that is safe for your use because a PutObject with the same key
replaces the object.

## Acceptance script

`scripts/consumer/acceptance.sh` is the release gate and needs only Docker. It touches only keys that begin with
`nt-ci-`. Minimal run against a running stack:

```sh
ACC_ENDPOINT=http://rustfs:9000 ACC_BUCKET=app-data ACC_CREDS=/path/to/secrets/app.env \
ACC_NETWORK=the-storage-network scripts/consumer/acceptance.sh
```

Optional inputs add checks: `ACC_ROOT_CREDS` (a real second bucket for the denied checks), `ACC_NODE_URLS` (IAM
propagation, cluster; set `ACC_NETWORK` to the backend network then), `ACC_VOLUMES` (erasure bound), `ACC_NODES` (durability setting), `ACC_DESTRUCTIVE=1` (kills the
node containers for kill cycles; never on a live system), `ACC_CA` (TLS). It prints one PASS, FAIL or SKIP line per check
and one final line, and exits non-zero on any failure. It ran in 93 s (single node) and 202 s (cluster).

## Migration from MinIO and rollback

1. Seed: `rclone copy MINIO:bucket RUSTFS:bucket -M --checksum` while the old system is live (`-M` keeps user metadata
   and Content-Type; use the restricted user as destination and `--s3-no-check-bucket`).
2. Freeze writes in the application.
3. Final `rclone sync` with `--max-delete`, previewed with `--dry-run`.
4. Verify: `py/migrate.py verify` compares key set, size, SHA-256 of every downloaded object, user metadata and
   Content-Type, and prints one `MIGRATION-VERIFY PASS|FAIL` line. Do not switch on a FAIL.
5. Switch the application to RustFS. Keep MinIO unchanged and read-only for an agreed period.
6. Rollback: stop the application, `rclone sync RUSTFS:bucket MINIO:bucket -M --checksum` (preview first), verify with the
   sides swapped, switch back.

The drill (`migration-test.sh`, 3,000 objects up to 10 MB with awkward keys) passed in both directions.

## Known deviations

- A `tipo` value with raw non-ASCII characters is refused (403 `SignatureDoesNotMatch` or a client error); MinIO behaves
  the same. Percent-encode such values or keep them ASCII. Values up to 1,900 ASCII characters round-trip.
- `/health/ready` stays 200 when writes fail (above).
- DeleteObject on a bucket that does not exist answers 404, other calls answer 403.
- `ListObjectsV2` with `encoding-type=url` encodes a space as `%20` where MinIO uses `+`. The SDKs handle both.
- rclone adds `mtime` metadata keys to objects it uploads. Backing up to a local directory drops `tipo`.
- A HAProxy reload gives about 1 second of 503.
- Two hosts do not give availability for the loss of a host: a 2 and 2 split loses writes, a 3 and 1 split survives only the
  loss of the single-node side. Use asynchronous bucket replication with manual promotion for a second site; writes in
  the last 1.5 s before a primary loss can be missing there.

## IAM master key

`gen-secrets.sh` also writes `iam_master_key`. RustFS encrypts its stored user records only when that key is set; without it
the service user's secret key sits in cleartext on the data volumes. The compose files pass the key to the node through an
entrypoint wrapper, so it does not show in `docker inspect`. Keep the file with the other secrets, give every cluster node
the same file, and back it up apart from the data: without it the user records cannot be read. The monitoring probe mounts
only the multipart and tmp directories of the data volume, not the whole volume. The wrapper refuses to start a node with an
empty, whitespace-only or short (under 32 characters) key. With a wrong but well-formed key the 4-node cluster stays
unhealthy and even root gets 503 until the right key returns (it fails closed); keep the file and its backup safe.
