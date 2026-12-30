# HA test stacks

Four Docker Compose stacks compare ways to scale an S3 endpoint built on RustFS. They use official upstream
images pinned by digest and need no build. They are test stacks for one host, not production manifests.

| File | Approach | Image default | Status |
|------|----------|---------------|--------|
| `distributed.yaml` | A: 4 erasure-coded nodes behind HAProxy | `rustfs/rustfs:1.0.7` | Tested on 1.0.7 (smoke, failure behavior, benchmark run). |
| `readonly.yaml` | B: 1 writer + 4 read-only replicas behind HAProxy | `rustfs/rustfs:1.0.4` | Tested with 1.0.4 replicas, with a 1.0.4 or a 1.0.7 writer. Does not start with a 1.0.7 replica. |
| `cached.yaml` | C: B + HAProxy HTTP cache (anonymous GETs of public objects only) | `rustfs/rustfs:1.0.4` | Starts and benchmarks. Benchmark use only. Requests with credentials, a cookie or a query string (so presigned URLs too) never use the cache, and only responses with `Cache-Control: public` or `max-age` are stored. A hit is not re-authorized and outlives an overwrite or delete for up to 300 s. RustFS 1.0.7 sends `Vary: Origin`, which HAProxy refuses to store while `process-vary` is off, so on 1.0.7 nothing is cached. |
| `moka-cache.yaml` | D: B + object data cache | `rustfs/rustfs:1.0.7` | Experimental. Does not start (see below). |

HAProxy configs are in `../haproxy/`. `../../scripts/bench/benchmark.sh` runs one or more approaches and writes results to
`benchmark-results/` in this directory. Results measured on an older snapshot are not published
(see [docs/HISTORY.md](../../docs/HISTORY.md)).

## Running a stack

All stacks need `RUSTFS_ACCESS_KEY`, `RUSTFS_SECRET_KEY`, `HAPROXY_STATS_PASSWORD`, `RUSTFS_IAM_KEY_GID` and an
IAM master key file (see "IAM master key" below). Put the variables in a `.env`
file next to the compose file (mode 600) or export them; `.env.example` lists every variable. Do not use the
default `rustfsadmin` pair: neither RustFS nor these files refuse it, they only warn (see "Credentials").

```bash
cd deploy/compose
umask 077
{ echo RUSTFS_ACCESS_KEY="$(openssl rand -hex 12)"
  echo RUSTFS_SECRET_KEY="$(openssl rand -hex 24)"
  echo HAPROXY_STATS_PASSWORD="$(openssl rand -hex 16)"
  echo RUSTFS_IAM_KEY_GID="$(id -g)"; } > .env
(umask 027; openssl rand -hex 32 > .iam-master-key)
docker compose -f distributed.yaml up -d
curl -sf http://127.0.0.1:8090/health/ready
docker compose -f distributed.yaml down -v   # removes only this project
```

Variables:

| Variable | Default | Meaning |
|----------|---------|---------|
| `RUSTFS_PROJECT_NAME` | `rustfs-ha-test-<approach>` | Compose project name. Every container, volume and network name starts with it (no `container_name` is set), so a second copy can run beside another deployment. |
| `RUSTFS_PROXY_PORT`, `RUSTFS_WRITER_PORT`, `HAPROXY_STATS_PORT` | 8090, 8091, 8405 | Host ports. Change them when another service uses them. |
| `RUSTFS_BIND_ADDR` | `127.0.0.1` | Address the published ports bind to. |
| `RUSTFS_IMAGE` | see table | RustFS image for all RustFS containers. |
| `RUSTFS_WRITER_IMAGE` | `RUSTFS_IMAGE` | Replica stacks only: image for the writer alone. |

Every container has CPU and memory limits (2 CPUs and 2 GB per RustFS node, 1 CPU and 2 GB for HAProxy), runs
with `no-new-privileges`, and the RustFS containers run as the image user (uid 10001). A named volume takes its
ownership from the image. Bind-mounted data directories must be owned by uid and gid 10001. The RustFS
containers also raise the open files limit to 65536; with the default of 1024 RustFS logs that its file
descriptor cache is disabled.

HAProxy asks for a limit of 200000 open files, because the configs set `maxconn 50000`. A rootful Docker
daemon grants it even when its default is lower. Rootless Docker, or a daemon that is not allowed to raise the
limit that far, refuses to start the container. In that case lower both together: set `maxconn` in the HAProxy
config and the `nofile` ulimit of the `haproxy` service in the compose file, with the ulimit at least twice
`maxconn` plus a few hundred. For example, `maxconn 20000` fits under a limit of 65536. With a limit that is
too low for `maxconn`, HAProxy exits with `Cannot raise FD limit`.

## Approach A: distributed

Four nodes, four drives each (`RUSTFS_VOLUMES=http://node{0...3}:9000/data/rustfs{0...3}`), so 16 drives in one
erasure set. All four drives of a node live on one volume, which 1.0.7 refuses unless
`RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true`; the stack sets it. Do not copy that to a real deployment.

HAProxy checks `/health/ready` on each node. Measured on 1.0.7 with a mixed read/write client loop (8 workers,
70% GET, 64 KiB objects) while a node is killed with `docker kill`:

| Event | Result |
|-------|--------|
| Kill one node | 0 to 2 failed requests (in-flight PUTs), longest gap between successful requests 1.6 to 2.3 s, slowest request 3 to 8.5 s. HAProxy marks the node down about 6 s after the kill. |
| Restart that node | `/health/ready` is 503 for about 1 to 6 s, then 200. HAProxy sends traffic to it 3 to 4 s after that (`init-state fully-down`, `rise 2`). The node heals its missing shards by itself: 200 objects written during the outage were complete on all four nodes within about 60 s, with no manual step. |
| Kill two nodes | No quorum. Writes fail with `ServiceUnavailable` and reads with `SlowDownRead` (HTTP 503). The surviving nodes answer 503 on `/health/ready` at once and HAProxy takes them out. No request succeeds until the nodes return, then service resumes about 5 s after they start. |
| One node down, nobody notices | A single sequential PUT takes about 1.0 s instead of 10 ms while any peer is unreachable, and the first request that was already talking to the dead node can hang for 10 to 20 s. |

`/health` is liveness and stays 200 on every running node. `/health/ready` stays 200 with one peer down but then
takes about 1.0 s to answer, and returns 503 once quorum is lost. HAProxy's check timeout therefore has to stay
well above 1 s (it is 3 s here). With the 1 s that the config had before, killing one node made every survivor
fail its check and clients saw a 20 to 40 s outage with hundreds of errors.

The 27 s whole-cluster stall measured on the alpha-era snapshot does not occur once the check timeout is
fixed. The time a request already routed to the dead node can hang is a separate effect, listed above.

## Approaches B, C, D: read-only replicas

Read `docs/REPLICA-CONSISTENCY.md` before using these. In short:

- 1.0.7 refuses to start when its data directory is read-only (upstream issue rustfs/rustfs#10260), so B and C
  default to 1.0.4 for the replicas. A 1.0.7 writer with 1.0.4 replicas on the same volume works in the
  tested cases: set `RUSTFS_WRITER_IMAGE` to the 1.0.7 image.
- A write sent straight to a 1.0.4 replica fails with HTTP 500 and changes nothing. HAProxy additionally
  answers 405 to every method except GET, HEAD and OPTIONS.
- Replicas cache bucket configuration (versioning, tags, policy) in memory. Changes made on the writer
  did not show up on a 1.0.4 replica that had already read that bucket within 20 minutes; restart the replicas.
- D needs the 1.0.7 object data cache, which only exists in 1.0.7, which cannot be a read-only replica. Its
  replicas crash-loop on the `:ro` mount. The cache itself works (see the replica document).

## Credentials

The compose files refuse to start when a credential is empty or unset. They do not refuse weak values: the
RustFS entrypoint prints a warning when the access or secret key is the default `rustfsadmin` and starts anyway,
and started without any credential variables the server also starts, with a warning from the entrypoint.
The HAProxy stats page uses `HAPROXY_STATS_PASSWORD` and is published on loopback only.

## Edge security

HAProxy is the only client-facing hop in these stacks, and three things are set on purpose. Run
`./edge-security-test.sh <distributed|readonly|cached|moka-cache>` against a running stack to check them.

- **No query string in the access log.** The log format prints the path without the query (`%HPO`), so a presigned
  URL's `X-Amz-Signature` and `X-Amz-Credential` never reach the log.
- **Client address.** RustFS 1.0.7 trusts `X-Forwarded-For` from any private address by default. The stacks set
  `RUSTFS_TRUSTED_PROXY_IMPLEMENTATION=legacy` and `RUSTFS_TRUSTED_PROXY_NETWORKS` to loopback plus HAProxy's fixed
  address (`RUSTFS_PROXY_IP`, in the subnet `RUSTFS_NET_SUBNET`; defaults 198.18.250.0/24 to 198.18.253.0/24, one per
  stack, change both if the range is taken). HAProxy deletes client-supplied `X-Forwarded-For` and `Forwarded`
  before `option forwardfor` adds the real address. Without this, any container on the network could send a
  forged address past an `aws:SourceIp` policy. Writer ports published on the host are not behind HAProxy, so a
  client there is seen with its own address.
- **TLS.** There is no TLS edge in these stacks. A RustFS node that terminates TLS itself offers AEAD suites only
  (checked with a scan of all 71 TLS 1.2 suites that OpenSSL knows: only ECDHE with AES-GCM and ChaCha20-Poly1305
  were accepted, and TLS 1.1 was refused). If you add a TLS-terminating HAProxy, set `ssl-default-bind-ciphers` to
  AEAD suites and `ssl-min-ver TLSv1.2`.

## IAM master key

RustFS stores IAM users, with their secret keys, on the data drives. It encrypts them only when it has
`RUSTFS_IAM_MASTER_KEY`; otherwise they are plain JSON on disk, in snapshots and in backups. Every stack here
starts the server through `iam-key-entrypoint.sh`, which reads the key from `.iam-master-key` (or the file named
by `RUSTFS_IAM_MASTER_KEY_FILE`) and exports it to the server only, so it does not show in `docker inspect`.
The container reads the file through its group, so keep it mode 640 and set `RUSTFS_IAM_KEY_GID` to that group.
Your primary group (`id -g`) also covers every other file it owns, so for anything beyond a throwaway test make a group that holds only this file (`chgrp keygrp .iam-master-key`) and use its id.
The container refuses to start when the file is missing or shorter than 32 characters.

Keep the key and back it up apart from the data. A node that starts with a missing or wrong (but well-formed) key
still starts, and the encrypted users look gone until the right key is back. Existing deployments: see
`docs/operations/iam-master-key.md` for what happens to records written before the key.

## Other files

`Dockerfile.local` is not carried: building from source needs upstream's repository. For a custom image,
build it there and point `RUSTFS_IMAGE` at it.
