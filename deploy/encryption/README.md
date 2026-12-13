# Encrypted RustFS HA stacks

TLS on every hop (hybrid post-quantum key exchange where both ends support it), server-side
encryption with keys in OpenBao Transit, an optional HSM root of trust for OpenBao, and
verification scripts for all of it. Everything here is deployment configuration around the
official RustFS 1.0.7 image. No RustFS code is changed or built.

The long version, with the threat model, the hop table and what is and is not post-quantum, is in
`docs/ENCRYPTION.md`. This file is the how-to.

## What is in this directory

| Path | Purpose |
| --- | --- |
| `stack.sh` | init, up, stop, down, destroy, mode, env, bucket |
| `gen-certs.sh` | private CA and ECDSA P-256 leaf certificates, written to `certs/` (gitignored) |
| `docker-compose.readonly.yml` | HAProxy, one writer, four replicas on one shared volume |
| `docker-compose.distributed.yml` | HAProxy and a 4-node erasure-coded cluster |
| `docker-compose.openbao.yml` | OpenBao (server mode, TLS listener, raft storage), profile `kms` |
| `haproxy/haproxy-readonly.cfg`, `haproxy/haproxy-distributed.cfg` | TLS frontend, verified TLS to backends, no cache |
| `openbao/openbao.hcl`, `openbao/policies/*.hcl` | listener and least-privilege policies |
| `openbao-bootstrap.sh` | init, unseal, Transit key, policies, AppRole identities (test setup) |
| `hsm/` | SoftHSM2-sealed OpenBao for the HSM test, and nothing for production |
| `../../scripts/pq/` | the verification scripts |

Secrets (`.env`, `secrets/`, `certs/`) are generated locally and gitignored. Nothing in this
directory prints a credential.

## Quick start

```bash
cd deploy/encryption
./stack.sh init                       # certs, root credentials, .env (mode 600)
./stack.sh up readonly                # or: ./stack.sh up distributed
./stack.sh bucket mybucket            # default encryption AES256 when ENC_SSE=sse-s3
./stack.sh env                        # endpoints and client options for the current switches
../../scripts/pq/edge-groups.sh    # first proof
./stack.sh down                       # stop and remove containers, keep volumes
./stack.sh stop                       # stop only
./stack.sh destroy                    # also remove this project's volumes
```

Requirements: Docker with Compose v2, `openssl` and `python3` on the host. The scripts run all
clients (OpenSSL 3.5, curl, tcpdump, tshark, AWS CLI) from pinned container images on the stack
network, so the host OpenSSL version does not matter.

## The three switches

Set them in `.env` or on the command line (`ENC_SSE=off ./stack.sh up readonly`). `up` recreates
only what changed. `./stack.sh mode <topology> <classical|hybrid|strict>` recreates only HAProxy.

| Switch | Values | Effect |
| --- | --- | --- |
| `ENC_SCHEME` | `https` (default), `http` | `https`: RustFS listens with TLS (`RUSTFS_TLS_PATH`), HAProxy terminates TLS on the frontend and verifies TLS to every backend, cluster nodes talk https to each other. `http`: none of that. The KMS channel to OpenBao stays TLS in both cases, because RustFS refuses a plain-http Vault address outside its development mode. |
| `ENC_TLS_MODE` | `classical`, `hybrid` (default), `strict` | `classical`: HAProxy offers only X25519 and P-256. `hybrid`: X25519MLKEM768 first, classical fallback. `strict`: X25519MLKEM768 only and TLS 1.3 only, on the frontend and towards the backends. Ignored when the scheme is `http`. |
| `ENC_SSE` | `off`, `sse-s3` (default), `sse-c` | `off`: no KMS, no default encryption. `sse-s3`: OpenBao is started, RustFS runs the `vault-transit` backend, `./stack.sh bucket NAME` sets default encryption AES256 on the bucket. `sse-c`: no KMS; the client sends a customer key per request (`aws s3api ... --sse-customer-algorithm AES256 --sse-customer-key fileb://key`). |

Also: `ENC_MIN_TLS=TLSv1.3` rejects TLS 1.2 in `classical` and `hybrid` mode.
`ENC_BACKEND_STRICT=1` (default) makes the HAProxy to node hop hybrid-only and TLS 1.3 in
`hybrid` mode, while the client edge stays open to classical clients; `0` allows classical there. Limits are
`ENC_NODE_CPUS/MEM`, `ENC_REPLICA_CPUS/MEM`, `ENC_LB_CPUS`.

For a load-test harness: `./stack.sh env` prints `ENDPOINT` (the proxy), `WRITER_ENDPOINT`
(direct writer, needed for writes in the read-only topology), `CA_BUNDLE`, and the paths of the
root credential files. Connect to `localhost` (the certificate names include `localhost` and
`127.0.0.1`) or add your own names with `EXTRA_SANS="DNS:lb.example"` before `gen-certs.sh`.
In the read-only topology the proxy answers 405 to everything except GET, HEAD and OPTIONS.

## RustFS options used (all verified in the 1.0.7 source and by running the image)

| Option | Used for | Source |
| --- | --- | --- |
| `RUSTFS_TLS_PATH` | directory with `rustfs_cert.pem`, `rustfs_key.pem`, `ca.crt` | `crates/tls-runtime/src/source.rs`, `crates/config/src/constants/app.rs` |
| `ca.crt` in that directory | trust anchor for outbound calls, including node-to-node | `crates/tls-runtime/src/material.rs` |
| `RUSTFS_VOLUMES=https://node{0...3}:9000/data/rustfs{0...3}` | https between cluster nodes | image `entrypoint.sh` |
| `RUSTFS_ACCESS_KEY_FILE`, `RUSTFS_SECRET_KEY_FILE` | root credentials from files | image `entrypoint.sh` |
| `RUSTFS_KMS_ENABLE=true`, `RUSTFS_KMS_BACKEND=vault-transit` | SSE through Transit | `rustfs/src/config/cli.rs`, `rustfs/src/init.rs` |
| `RUSTFS_KMS_VAULT_ADDRESS`, `RUSTFS_KMS_VAULT_CA_CERT` | OpenBao URL and private CA | `crates/kms/src/config.rs` |
| `RUSTFS_KMS_VAULT_APPROLE_ROLE_ID`, `RUSTFS_KMS_VAULT_APPROLE_SECRET_ID_FILE` | AppRole login, secret id read from a file on each login | `crates/kms/src/config.rs`, `docs/operations/vault-kms-authentication.md` |
| `RUSTFS_KMS_DEFAULT_KEY_ID` | Transit key used for SSE-S3 | `rustfs/src/config/cli.rs` |
| `RUSTFS_SCANNER_ENABLED=false`, `RUSTFS_HEAL_ENABLED=false` | replicas | HA layer notes |
| `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true` | single-host test cluster only | HA layer notes |

HAProxy directives (HAProxy configuration manual): `ssl-default-bind-curves`,
`ssl-default-server-curves` (3.0 and later; the keyword does not exist in 2.6 and 2.8), `init-state fully-down` and `timeout check 3s` (as in the base configs; `init-state` needs 3.2),
`ssl-default-bind-options ssl-min-ver`, `ssl-default-server-options ssl-min-ver`, server keywords
`ssl verify required ca-file verifyhost sni`, and `.if streq(...)` / `.alert` conditional blocks.
OpenBao: listener `tls_key_exchange_preferences`, raft storage, `seal "pkcs11"` with the `kms-pkcs11` plugin stanza (OpenBao
configuration docs and the 2.7.0 release notes). Compose: `profiles`, `group_add`, `deploy.resources.limits`.

## Things that differ from the plain HA stacks

0. **The read-only replica topology is experimental.** The base HA layer only supports read-only
   replicas with a 1.0.4 replica image; 1.0.7 refuses a read-only data directory. This stack runs
   1.0.7 replicas on a read-write mount instead (next item), which is not the supported design.
   The distributed topology is the one without that caveat.

1. **Replicas are not read-only at the filesystem level.** RustFS 1.0.7 writes a probe file into
   its data directories at startup and exits on a `:ro` mount (upstream issue #10260). The
   replicas therefore mount the shared volume read-write and are read-only by policy only:
   scanner and heal off, no published port, HAProxy 405 on writes. A process that reaches a replica
   directly can write. This is a limit of 1.0.7, not something this layer can fix.
2. **Image pins.** RustFS `1.0.7` and HAProxy `3.2.28-alpine` (the same pin as the base HA configs) by digest of
   the multi-arch index. The alpine HAProxy image is built with OpenSSL 3.5, which is what makes the hybrid group work.
   The Debian image (`haproxy:3.0-bookworm`, OpenSSL 3.0.17) refuses the configuration. See
   `scripts/pq/haproxy-image-matrix.sh`; the config also stops with an `.alert` if the TLS
   library is older than OpenSSL 3.5.
3. **Secret files belong to a dedicated group.** Containers run as unprivileged users (RustFS uid
   10001, OpenBao uid 100, HAProxy uid 99). Private keys, credentials and secret ids are mode 0640 in
   group `ENC_SECRET_GID` (default 10443, joined by the containers with `group_add`), nothing for "other".
   See "Token and secret handling".

## KMS restarts and sealed OpenBao

- The RustFS services have `restart: unless-stopped` and `depends_on: openbao` with
  `condition: service_healthy` (`required: false`, since the KMS exists only with SSE-S3). RustFS 1.0.7
  exits when the KMS is sealed or unreachable at its start; Docker restarts it with a growing delay, and
  Compose does not start it at all until OpenBao reports unsealed. In the HA profile the dependency is
  the KMS load balancer, which is healthy only while an active, unsealed node is behind it.
- The restart policy alone does not bring a distributed cluster back after its nodes crashed on a
  sealed KMS: each node is restarted on its own delay, a restarting peer has no DNS name, and the
  start-up needs every peer ("local-host detection did not converge"), so the nodes keep crash-looping.
  `./stack.sh unseal` and `./stack.sh up` therefore restart all RustFS containers of the project
  together, once, after the KMS is unsealed, when any of them is not healthy.
- The single-node profile uses a Shamir seal. After any OpenBao restart or recreate (including
  `docker compose up --force-recreate`) it is sealed and stays sealed, and an `up --wait` waits for it.
  Use `./stack.sh up`, not a raw `docker compose up --force-recreate`: the raw command waits about 7
  minutes on the sealed OpenBao healthcheck and then exits 1, while `stack.sh up` unseals first.
  `./stack.sh up <topology>` unseals it before starting the nodes, and `./stack.sh unseal <topology>`
  does only that, from the key in `secrets/openbao-init-*.json`. That stored key is a demo shortcut. If
  the init file is not there, the command prints the manual command
  (`docker exec -it <project>-openbao bao operator unseal`, once per key holder).
- For anything beyond a demo use the HA profile (`ENC_KMS_HA=1`): its nodes unseal themselves through
  the Transit seal instance. That instance is itself Shamir sealed; `./stack.sh unseal` unseals it and
  waits for the three nodes to follow.
- `stack.sh up` also checks that the subnet reserved in `.env` for the topology is still free (another
  project may have taken it since `init`) and reserves another one if not, and the bootstrap checks
  stored AppRole secret ids against the running OpenBao (they become stale when the KMS profile or its
  volume changes) and issues new ones when needed.

## High availability KMS profile

`ENC_KMS_HA=1 ./stack.sh up distributed` starts three OpenBao nodes (raft storage), a separate
seal instance for Transit auto-unseal, and a TCP load balancer named `openbao` that follows the
active node. `ENC_APPARMOR_PROFILE=rustfs-hardening-default` runs every container under the
confined profile in `apparmor/` (load it once with `apparmor_parser -r -W apparmor/rustfs-hardening-default`;
on kernel 7 hosts the stock `docker-default` blocks the RustFS runtime, see the profile header).
`scripts/pq/kms-ha.sh` runs the failure scenarios. Use the same `ENC_KMS_HA` value for `stop`,
`down` and `destroy` as for `up`. Details and measurements: `docs/ENCRYPTION.md` section 6.3.

## Verification scripts

All in `scripts/pq/`, bash, shellcheck-clean, each prints PASS or FAIL lines with the evidence and
exits non-zero on failure. Set `ENC_TOPOLOGY=readonly` or `distributed` (default: the last
`stack.sh up`).

| Script | Proves |
| --- | --- |
| `edge-groups.sh` | key exchange group at the edge per TLS mode, TLS 1.2 behavior, refusals in strict mode |
| `hop-groups.sh` | group on HAProxy to backend and node to node, from a packet capture |
| `kms-hop-group.sh` | group on RustFS to OpenBao, listener behavior |
| `iam-at-rest.sh` | IAM user records are encrypted on the drives (no access key or secret key piece found), the key is not in `docker inspect`, the user authenticates after restarting every node |
| `at-rest.sh` | marker found in a plain control, absent for SSE-S3 and SSE-C, inline small object included |
| `replica-read.sh` | replicas read what the writer encrypted; reader identity cannot encrypt |
| `s3-roundtrip.sh` | multipart, range GET and CopyObject on encrypted objects |
| `kms-outage.sh` | behavior with OpenBao stopped, recovery time (takes about 7 minutes) |
| `kms-ha.sh` | three-node KMS: failover, quorum loss, restart of all, rolling restart, rotation, seal instance down |
| `node-kill.sh` | one RustFS node killed under load, TLS to the backends |
| `perms-check.sh` | no secret or key readable by other users, on the host and in containers |
| `net-check.sh` | published ports, which container reaches which, internal monitoring networks, and AEAD-only TLS 1.2 on the edge |
| `proxy-ip.sh` | client address through the proxy, spoofed headers ignored |
| `writer-policy.sh` | the writer OpenBao policy is the documented minimum and works |
| `obs-check.sh` | metrics from nodes and HAProxy reach Prometheus, the server-down alert fires |
| `client-matrix.sh` | which common clients work in hybrid and strict mode, and what they offer |
| `kms-restart.sh` | Single-node KMS recreated (comes back sealed) and stopped while the nodes restart: `stack.sh unseal` and `stack.sh up` bring everything back without a manual node restart |
| `hsm-seal.sh` | OpenBao sealed by a PKCS#11 token (SoftHSM2): no unseal without the token. `ENC_HSM_SEAL=plugin` (default) uses OpenBao 2.7.3 with the `kms-pkcs11` plugin, `builtin` the discontinued 2.6.6 HSM build |
| `haproxy-image-matrix.sh` | which HAProxy images negotiate the hybrid group on both sides |

## Other switches and hooks

| Variable | Meaning |
| --- | --- |
| Remembered switches | `ENC_OBS`, `ENC_EXTRA_COMPOSE_FILES`, `ENC_APPARMOR_PROFILE` and `ENC_OBS_RULES_DIR` are saved by `up` in `.stack-switches.<topology>` (mode 600, gitignored) and printed on every `up`. Any later `stack.sh` command (`up`, `unseal`, `mode`, `compose`, and `scripts/pq/kms-restart.sh`, which calls it) uses them, also from a fresh shell, so a stack started with the hardening or monitoring files is not recreated without them. A variable set on the command line wins over the saved value, but `up` refuses to drop or change a saved one (an unset value, a different file list, `ENC_OBS=0` after `1`) unless you also set `ENC_CHANGE_SWITCHES=1`. A value that only repeats what `.env` says does not count as a change. `destroy` forgets them. Containers of a service that a change removes (for example the collector after `ENC_OBS=0`) are left running as orphans; stop them with `./stack.sh compose <topology> down --remove-orphans` before the change or remove them by name. |
| `ENC_EXTRA_COMPOSE_FILES` | Space-separated compose files appended last, each as `-f`. This is the supported hook for site overrides (hardening, resource changes, extra services). It is applied by every `stack.sh` command (`up`, `stop`, `down`, `ps`, `mode`), so an override never needs a patched `stack.sh`. The variable and its behavior are kept stable. |
| `ENC_HAP_EXPORTER_ADDR` | Empty by default. An IPv4 address that HAProxy has on a network of its own: the config then also binds the exporter (port 8405) there. Connections that arrive on that address to the S3 front or the stats port are refused, so only the exporter answers there (checked from a client on a separate network: 8443 and 8404 give no answer, 8405 gives 200). For a monitoring stack that scrapes over its own network with `ENC_OBS=0` (the container hardening override sets it to HAProxy's address on that network). |
| `ENC_HAP_SUBNET` | Empty by default. The subnet of that monitoring network: connections from it to the S3 front, the plain port (8080) and the stats port are refused, whatever address they use, independent of `ENC_OBS`. `net-check.sh` tests it when the variable is set. |
| `ENC_OBS=1` | Adds an OpenTelemetry Collector and a Prometheus (`docker-compose.obs.yml` and `docker-compose.obs.<topology>.yml`). The nodes get `RUSTFS_OBS_ENDPOINT`, `RUSTFS_OBS_METER_INTERVAL`, `RUSTFS_OBS_TRACES_EXPORT_ENABLED=false`, `RUSTFS_OBS_LOGS_EXPORT_ENABLED=false` and `OTEL_RESOURCE_ATTRIBUTES=rustfs.cluster.id=<project>`. HAProxy's built-in exporter listens on 8405, internal only, not published. `ENC_OBS_RULES_DIR` points at the HA alert rules (`rustfs-ha-alerts.yml` of the observability layer); the backends are named `rustfs_distributed` and `rustfs_readonly` and the frontend `rustfs_frontend`, which is what those rules match. HAProxy's S3 front (8443/8080) and stats port (8404) refuse connections that come from the `mon` subnet (`tcp-request connection reject`; the TCP handshake completes and the connection is then closed, so test with an HTTPS request, not a bare connect), so Prometheus and the collector reach only the exporter. HAProxy's exporter binds its fixed `mon` address (`ENC_MON_IP`) and the collector's OTLP receiver its fixed `otlp` address (`ENC_OTLP_IP`); both addresses are derived from the stack's subnet (second octet of `ENC_SUBNET_*`, `.1.250` and `.2.250`), so nothing else on those networks, and nothing on `edge`, reaches them. Prometheus and the collector are not published and their networks (`otlp`, `mon`) are internal; query Prometheus from a container on the `mon` network. |
| `ENC_DEBUG_PUBLISH=1` | Publishes the OpenBao API (`ENC_BAO_PORT`) and the HAProxy stats page (`ENC_STATS_PORT`) on `ENC_BIND_ADDR`. Off by default: only the HAProxy edge (and the writer in the read-only topology, for uploads) is published. With `ENC_SCHEME=http` the switch is refused unless `ENC_BIND_ADDR` is loopback, because the stats page uses HTTP Basic authentication. |
| `ENC_PROJECT_BASE` | Compose project prefix (default `rustfsha-enc`, suffix `-ro` or `-dist`). Two copies of this directory on one host must use different values: with the same names they share containers, networks and volumes, and one copy's `down` or `destroy` removes the other's data (seen on the test host). `stack.sh` refuses `up`, `stop`, `down` and `destroy` when the project's containers were started from another directory (Compose's `working_dir` label). |
| `ENC_SUBNET_BASE` | Second octet where the search for the two stack subnets starts (`10.N.0.0/24`, default 230); set it in the environment of `init` or `up`. `init` skips every subnet an existing Docker network uses and the one reserved for the other topology, and writes `ENC_SUBNET_RO` and `ENC_SUBNET_DIST` to `.env`. `up` checks again: if the project's network does not exist yet and another network has taken the reserved subnet since `init` (another stack on the same host, for example), it reserves the next free one and says so. Two encrypted stacks on one host therefore get different subnets; give each its own `ENC_PORT_BASE` as well. |
| `ENC_PORT_BASE` | First of 24 consecutive host ports. `init` picks the first free block from 19600 if you do not set it; set it in the environment or in `.env` to choose one. If `up` fails because a port was taken in the meantime, the message names the port and says to pick another block (edit `ENC_PORT_BASE` in `.env`, or run `ENC_PORT_BASE=<n> ./stack.sh up ...`). |
| `ENC_APPARMOR_PROFILE` | Runs every container under the named AppArmor profile (`docker-compose.apparmor.<topology>.yml`, `...kms.yml` or `...kmsha.yml`, and `...obs.yml`). `apparmor/rustfs-hardening-default` is the stock Docker profile plus one `unix,` rule. Hosts whose stock `docker-default` profile blocks unix sockets (observed: kernel 7.0 with AppArmor 4.1, where RustFS exits with "failed to create UnixStream: Permission denied") need it: load it once as root with `apparmor_parser -r -W apparmor/rustfs-hardening-default` and set `ENC_APPARMOR_PROFILE=rustfs-hardening-default`. On other hosts the stock profile works and the variable can stay unset. Do not use `apparmor=unconfined` instead. |
| `ENC_HSM_SEAL` | `hsm-seal.sh` only. `plugin` (default): `OPENBAO_IMAGE` plus the `kms-pkcs11` plugin pulled from ghcr.io on first start (`hsm/openbao-hsm-plugin.hcl`, `hsm/docker-compose.hsm-plugin.yml`); from OpenBao 2.7 the pkcs11 seal is not built in. `builtin`: `OPENBAO_HSM_IMAGE` (2.6.6), where it still is. The HSM test container also gets `ENC_APPARMOR_PROFILE` when set, because the plugin needs a unix socket. |
| `ENC_SECRET_GID` | Dedicated numeric group (default 10443) that owns certificates and secrets and that the containers join through `group_add`. It does not have to exist on the host. See "Token and secret handling". |

## Networks

Three separate networks per project (names `<project>_edge`, `_kms`, `_otlp`, `_mon`):

| Network | Members | Purpose |
| --- | --- | --- |
| `edge` | HAProxy, the RustFS nodes | client traffic and node-to-node traffic. HAProxy has a fixed address (`ENC_SUBNET_RO` or `ENC_SUBNET_DIST` in `.env`, host `.250`). |
| `kms` | the RustFS nodes, OpenBao (and the seal instance and load balancer in the HA profile) | the KMS hop. HAProxy is not on it, so a compromised proxy cannot reach OpenBao. |
| `otlp` | the RustFS nodes, the collector | metrics push (ENC_OBS only). Internal: no route out, so the nodes have none through it. |
| `mon` | the collector, Prometheus, HAProxy | scrape (ENC_OBS only). Internal. Prometheus is not on any network with the S3 ports or OpenBao. To query it, run a container on `<project>_mon` (`docker run --rm --network <project>_mon <image with curl> curl -s http://prometheus:9090/-/healthy`); nothing is published. |

`scripts/pq/net-check.sh` probes this from inside the containers.

## Forwarded client addresses

HAProxy removes any client-supplied `X-Forwarded-For` and `Forwarded` header, adds the real
client address (`option forwardfor`) and sets `X-Forwarded-Proto` itself (`https` or `http`).
RustFS 1.0.7 has two implementations of its trusted-proxy handling. The default, `simple`, trusts
forwarding headers from any private or loopback peer and ignores `RUSTFS_TRUSTED_PROXY_NETWORKS`.
The stacks set `RUSTFS_TRUSTED_PROXY_IMPLEMENTATION=legacy` and
`RUSTFS_TRUSTED_PROXY_NETWORKS=127.0.0.1,::1,<HAProxy address>/32`, so only HAProxy is believed.
`scripts/pq/proxy-ip.sh` shows that source-IP policies see the client behind the proxy and that a
spoofed `X-Forwarded-For`, through the proxy or sent straight to a node, is ignored. Without the
setting the audit log and source-IP policy conditions would see the proxy's address.

## Clients and strict mode

`strict` mode (client edge) refuses any client that does not offer the hybrid group
X25519MLKEM768 with TLS 1.3. The result for common clients, with the TLS library of each, is in
`docs/ENCRYPTION.md` section 3.2 and is reproduced by `scripts/pq/client-matrix.sh`. A client that
cannot connect in strict mode shows `SSLV3_ALERT_HANDSHAKE_FAILURE` or a similar alert; use
`hybrid` mode for such clients.

## Token and secret handling

- RustFS authenticates to OpenBao with AppRole. The role id is in `.env` (not a secret); the
  secret id is a file under `secrets/<ro|dist>/kms-<role>/` mounted read-only at `/run/kms`. RustFS
  re-reads it on every login, so rotating it needs no restart.
- Writers (and all cluster nodes) use the `rustfs-writer` policy; replicas use `rustfs-reader`
  (decrypt only). Neither can create, rotate, export or delete keys. Rotation is an operator
  action on OpenBao.
- The test bootstrap keeps the single Shamir unseal key and the root token in
  `secrets/openbao-init-*.json` (mode 600). That is acceptable for a throwaway test only.
  Production: use auto-unseal (see `docs/ENCRYPTION.md`) and revoke the root token.
- No secret is placed on a command line or in the environment of a container by this layer:
  root credentials are read by RustFS from files (`RUSTFS_ACCESS_KEY_FILE`); the HAProxy stats
  user is a password hash in a second config file, with the plaintext only in
  `secrets/stats-password` (mode 600) on the host; the OpenBao seal token is read from a file into a
  mode-600 config file inside the container; the scripts hand the OpenBao token to `docker exec` through
  the environment of the client process (`-e BAO_TOKEN` without a value), the OpenBao unseal key and
  AppRole secret ids through stdin, and curl credentials through a curl config written by the shell
  builtin `printf`. One exception, in `hsm-seal.sh`: `softhsm2-util` and `pkcs11-tool` only take the
  PIN as an argument, so the throwaway SoftHSM2 PIN of that test appears in the argument list of those
  two short-lived processes inside a throwaway container.
- IAM master key: `secrets/iam/iam_master_key` is generated once by `init` and never replaced (the IAM records on the drives need the key they were written with). It is mounted read-only at `/run/iam` in every RustFS container and read by `iam-key-entrypoint.sh`, which wraps the image's own entrypoint; it is not in the compose environment or in `docker inspect`. Back it up apart from the data. With a wrong but well-formed key the nodes fail closed: all four stay unhealthy (observed for 240 s), `/health/ready` never answers and root gets 503 through the edge. Nothing on the drives is overwritten, and restoring the original key brings the users back.
- Files: certificates, keys and secrets are group `ENC_SECRET_GID` (default 10443), mode 0640 for
  files and 0750 for directories, nothing for "other"; the CA key, the OpenBao init files, the stats
  password and `.env` are 0600, and the top-level `secrets/` directory is always 0700 (every container
  mounts a subdirectory, so none needs to list it). `stack.sh init` and `up` apply this (`fix_perms`); on a
  Linux host without root the group is set from a throwaway container. The group bits are opened only
  after every path is verified (with `stat`) to carry `ENC_SECRET_GID`. If setting the group fails (macOS
  Docker Desktop bind mounts, some rootless setups, no permission), everything is left at 0700/0600 and
  the command stops with instructions, instead of opening the files to whatever group they had before.
  `ENC_OPERATOR_UID_CONTAINERS=1` is the explicit opt-in for setups where the containers run as the
  operator's uid; it keeps everything owner-only and continues. `scripts/pq/perms-check.sh` fails on any
  other mode, on the host and inside the containers.
