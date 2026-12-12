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

Also: `ENC_MIN_TLS=TLSv1.3` rejects TLS 1.2 in `classical` and `hybrid` mode. Limits are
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
OpenBao: listener `tls_key_exchange_preferences`, raft storage, `seal "pkcs11"` (OpenBao
configuration docs). Compose: `profiles`, `group_add`, `deploy.resources.limits`.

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
3. **Keys are readable by a group, not only by the owner.** Containers run as uid 10001; the
   private keys are mode 0640 and the containers get your primary group through `group_add`
   (`CERT_GID` in `.env`). For anything beyond a test, use your own PKI and secret delivery.

## Verification scripts

All in `scripts/pq/`, bash, shellcheck-clean, each prints PASS or FAIL lines with the evidence and
exits non-zero on failure. Set `ENC_TOPOLOGY=readonly` or `distributed` (default: the last
`stack.sh up`).

| Script | Proves |
| --- | --- |
| `edge-groups.sh` | key exchange group at the edge per TLS mode, TLS 1.2 behavior, refusals in strict mode |
| `hop-groups.sh` | group on HAProxy to backend and node to node, from a packet capture |
| `kms-hop-group.sh` | group on RustFS to OpenBao, listener behavior |
| `at-rest.sh` | marker found in a plain control, absent for SSE-S3 and SSE-C, inline small object included |
| `replica-read.sh` | replicas read what the writer encrypted; reader identity cannot encrypt |
| `s3-roundtrip.sh` | multipart, range GET and CopyObject on encrypted objects |
| `kms-outage.sh` | behavior with OpenBao stopped, recovery time (takes about 7 minutes) |
| `hsm-seal.sh` | OpenBao sealed by a PKCS#11 token (SoftHSM2): no unseal without the token |
| `haproxy-image-matrix.sh` | which HAProxy images negotiate the hybrid group on both sides |

## Token and secret handling

- RustFS authenticates to OpenBao with AppRole. The role id is in `.env` (not a secret); the
  secret id is a file under `secrets/<ro|dist>/kms-<role>/` mounted read-only at `/run/kms`. RustFS
  re-reads it on every login, so rotating it needs no restart.
- Writers (and all cluster nodes) use the `rustfs-writer` policy; replicas use `rustfs-reader`
  (decrypt only). Neither can create, rotate, export or delete keys. Rotation is an operator
  action on OpenBao.
- The test bootstrap keeps the single Shamir unseal key and the root token in
  `secrets/openbao-init-*.json`. That is acceptable for a throwaway test only. Production: use
  auto-unseal (see the HSM section of `docs/ENCRYPTION.md`) and revoke the root token.
- No token, secret id or password appears in a compose file, an image layer or script output.
  The HAProxy stats password is in `.env` (mode 600) and reaches the container as an environment
  variable.
