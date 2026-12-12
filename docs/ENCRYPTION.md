# Encryption for the RustFS HA stacks

This document describes the encryption layer added around RustFS 1.0.7 for the HA topologies
(HAProxy with a writer and replicas, and the distributed cluster): what is encrypted, with
what, where the keys live, and what was actually tested. It claims only what a test in
`scripts/pq/` showed. Where something comes from reading the source or the vendor documentation
instead, it says so. Where it could not be tested, it says that too.

No RustFS code was changed or built. Everything here is configuration, scripts and
documentation around the official image `rustfs/rustfs:1.0.7`, pinned by digest.

How to run it is in `deploy/encryption/README.md`.

## 1. Short version

- TLS is on every hop: client to HAProxy, HAProxy to RustFS, RustFS node to RustFS node, and
  RustFS to the key server. All four use the hybrid key exchange X25519MLKEM768 when both ends
  offer it, and fall back to classical key exchange when they do not (default mode), or refuse
  (strict mode, edge and backends).
- Object data is encrypted by RustFS with AES-256-GCM before it reaches the disk. The key that
  protects each object's data key is an AES-256 key held in OpenBao Transit, reached over TLS.
- An HSM can protect OpenBao's own root key (the seal). That was tested with SoftHSM2 only.
  The YubiHSM 2 procedure is written down and has not been executed.
- Authentication is classical everywhere: certificates are ECDSA P-256, requests are signed with
  HMAC-SHA256 (SigV4), OpenBao identities are bearer secrets. Nothing here is post-quantum
  authentication.
- This is not end-to-end encryption. RustFS sees every object in plaintext while it handles it,
  and sees SSE-C keys.

## 2. Threat model

In scope:

1. **Harvest now, decrypt later.** An attacker records encrypted traffic today and decrypts it
   once a quantum computer can break the key exchange. This matters for traffic that carries
   something with a long life: object data, SSE-C customer keys (request headers), the plaintext
   data keys RustFS sends to OpenBao, and OpenBao tokens. Hybrid key exchange on every hop is the
   answer to this threat.
2. **Storage theft.** Someone gets the disks, a volume snapshot or a backup of the data
   directory. Server-side encryption with keys held outside the data directory is the answer.
3. **Compromised replica.** What was tested (`replica-read.sh`, and the isolation checks in it):
   - The replica has no credential that works anywhere else. It has its own random root
     credential, different from the writer's; the writer's root credential is not on it and
     does not authenticate against a replica (InvalidAccessKeyId). Clients of the replicas use a
     read-only IAM user (`./stack.sh reader-user`), which can read and list but gets AccessDenied
     on PUT.
   - Its OpenBao identity (`rustfs-reader`) can decrypt and list key names. It cannot encrypt,
     read key metadata or rotate (denied in the test). It can still decrypt any data key it can
     see, so a compromised replica can read every object it can reach.
   - **What is not prevented in 1.0.7:** 1.0.7 refuses to start on a read-only data directory, so
     the replicas mount the shared volume read-write. A compromised replica process can therefore
     delete or overwrite object files on that volume at filesystem level, and it can serve any
     request signed with its own root credential. The credential and KMS isolation above limit
     what it learns and what other components it can impersonate; they do not protect the data
     volume. The read-only replica topology is marked experimental for this reason.

Out of scope, and not addressed:

- A compromised RustFS process or node: it handles plaintext and has valid KMS credentials.
- A quantum attacker who can forge signatures or impersonate a server in real time. That needs
  post-quantum certificates, which this stack does not have.
- Traffic analysis, denial of service, side channels.
- A hostile operator of the Docker host: container keys and mounted secrets are readable by root.

## 3. Every hop, and at rest

| Hop or asset | Mechanism | Post-quantum? | How it was verified |
| --- | --- | --- | --- |
| Client to HAProxy, TLS 1.3 | X25519MLKEM768 when the client offers it, else X25519 or P-256 | Key exchange: yes, when the client offers the hybrid group (default mode falls back to classical for clients that do not). Authentication: no. | `edge-groups.sh`: OpenSSL 3.5 clients, negotiated group read from the handshake, per TLS mode |
| Client to HAProxy, TLS 1.2 | ECDHE (classical) | No. TLS 1.2 has no hybrid group. | `edge-groups.sh` (accepted in classical and hybrid mode, refused in strict) |
| HAProxy to RustFS | TLS 1.3, X25519MLKEM768, server certificate verified against the private CA with name check | Key exchange: yes. Authentication: no. | `hop-groups.sh`: packet capture, ServerHello key_share group `0x11ec` on every observed handshake |
| RustFS node to RustFS node (cluster) | TLS 1.3, X25519MLKEM768 | Key exchange: yes. Authentication: no. | `hop-groups.sh` (distributed): capture while a node restarts and reconnects |
| RustFS to OpenBao | TLS 1.3, X25519MLKEM768, OpenBao certificate verified against the private CA | Key exchange: yes. Authentication (AppRole secret id, token): bearer secrets, not post-quantum. | `kms-hop-group.sh`: capture in the OpenBao namespace while RustFS restarts and logs in |
| Object data at rest | AES-256-GCM in 1.0.7, per-block nonces (from `crates/rio/src/encrypt_reader.rs`: `Aes256Gcm`, `derive_block_nonce`) | AES-256 is generally considered quantum-resistant (Grover reduces the margin to about 128 bits). Nothing more is claimed. | `at-rest.sh`: marker absent on disk for SSE-S3 and SSE-C, present for the control; round trip. The cipher and nonce scheme come from reading the source; this layer did not test them cryptographically. |
| Data key wrap | OpenBao Transit `aes256-gcm96`, key never exported | Same as above (AES-256). | `rotation.sh` and the Transit key created by `openbao-bootstrap.sh`; `at-rest.sh` shows objects open only through the KMS |
| Small objects stored in metadata | Same encryption as above | Same as above | `at-rest.sh`: the control's 120 byte object was found inside `xl.meta`; the encrypted ones were not |
| OpenBao storage | Barrier encryption; with the PKCS#11 seal the barrier key is unwrapped by the HSM | AES-GCM with SoftHSM2 in the test. With a YubiHSM the wrap must be RSA-OAEP (see section 6), which is not post-quantum. | `hsm-seal.sh` (SoftHSM2 only) |

Hybrid on the wire is a property of the TLS handshake only. It does not change the certificate
signatures or anything stored at rest.

## 4. What is not post-quantum

- **Authentication.** Server certificates and the private CA are ECDSA P-256. An attacker with a
  quantum computer could forge them. S3 request signing is SigV4 (HMAC-SHA256 with the root
  secret), OpenBao login uses AppRole secret ids. These are classical secrets; they are only
  protected on the wire by the hybrid key exchange.
- **TLS 1.2 and clients without the hybrid group.** In `classical` and `hybrid` mode HAProxy
  accepts them and negotiates a classical group. In `strict` mode they are refused. Which clients
  do what depends on their TLS library. The macOS system `curl` (LibreSSL) was not used because
  it cannot offer or report the group.
- **Outbound connections of RustFS to third parties.** The 1.0.7 source builds some outbound
  clients with a provider restricted to X25519 only (webhook target, PostgreSQL target, the
  S3 client used for tiering and replication targets, protocol listeners helper:
  `crates/targets/src/target/webhook.rs`, `.../postgres.rs`, `crates/s3-client/src/transition_api.rs`,
  `crates/protocols/src/lib.rs`). Those hops are classical. They are not part of the HA data
  path tested here and were not tested.
- **FIPS builds.** In the source, the FIPS provider removes X25519 from the key exchange list.
  The official image tested here is the normal build. A FIPS build was not tested and may not
  negotiate the hybrid group.
- **The YubiHSM 2.** Firmware 2.4.1 offers no ML-KEM, no ML-DSA and no AES-GCM. It can only be
  an RSA-OAEP seal for OpenBao, which is classical.
- **AWS KMS API authentication** (SigV4 with IAM credentials) is classical. Only the TLS
  connection to the KMS endpoint has a hybrid option, and only if the RustFS AWS client offers
  it (not verified).
- **Anything at rest that is not AES-256.** There is no post-quantum encryption at rest beyond
  AES-256 being generally considered quantum-resistant.

## 5. Findings about RustFS 1.0.7 and the images

These are the places where reality differed from what the work was planned on.

1. **A stock 1.0.7 server negotiates X25519MLKEM768 by itself.** The workspace `Cargo.toml` has
   `rustls` with `default-features = false`, but the `rustfs`, `ecstore`, `iam`, `tls-runtime`
   and other crates enable the `prefer-post-quantum` feature, and the default provider is
   `aws_lc_rs::default_provider()` (`crates/tls-runtime/src/provider.rs`). A single container
   with `RUSTFS_TLS_PATH` set answered a hybrid-only client with `X25519MLKEM768`, an X25519
   client with `X25519`, and a TLS 1.2 client with `ECDHE-ECDSA-AES256-GCM-SHA384` (TLS 1.2 is
   accepted by the server). So no server change is needed, and the edge is not the only hybrid
   point.
2. **The pinned HAProxy image negotiates the hybrid group on both sides.** `haproxy:3.2.28-alpine`
   (the pin of the base HA configs) is built with OpenSSL 3.5.10, so `ssl-default-bind-curves` and `ssl-default-server-curves`
   accept `X25519MLKEM768` (`haproxy-image-matrix.sh`). HAProxy's documentation names 3.3 and
   AWS-LC, but with the alpine image the library is what matters. Results from the matrix:

   | Image | HAProxy | TLS library | Bind side | Server side |
   | --- | --- | --- | --- | --- |
   | `haproxy:2.6-alpine` | 2.6.37 | OpenSSL 3.5.10 | not started | `ssl-default-server-curves` is an unknown keyword |
   | `haproxy:2.8-alpine` | 2.8.33 | OpenSSL 3.5.10 | not started | same |
   | `haproxy:3.0.30-alpine` | 3.0.30 | OpenSSL 3.5.9 | hybrid | hybrid |
   | `haproxy:3.0-bookworm` | 3.0.11 | OpenSSL 3.0.17 | refused: cannot set the curve list | refused |
   | `haproxy:3.2-alpine` | 3.2.28 | OpenSSL 3.5.10 | hybrid | hybrid |
   | `haproxy:3.3-alpine` | 3.3.19 | OpenSSL 3.5.10 | hybrid | hybrid |

   The oldest LTS line that works on both sides is 3.0. The stacks use 3.2 because the base HA
   configs use `init-state fully-down` (a 3.2 keyword) and the same health-check timeout of 3 s; with
   3.0 those two lines would have to go. The 3.2 image was exercised by the matrix and by the
   stack runs. The config contains an `.alert` that stops HAProxy if the TLS library is older than
   OpenSSL 3.5, so a Debian image cannot silently run without hybrid. The tags move; the stacks
   pin the digest.
3. **Read-only replicas do not start on a read-only mount.** 1.0.7 writes a probe file into its
   data directories at startup (`check_startup_writable`, `crates/ecstore/src/disk/local.rs`) and
   exits when it cannot (upstream issue #10260, also found by the HA layer port). The replica
   topology here therefore mounts the shared volume read-write and keeps replicas read-only by
   policy only (scanner and heal off, no published ports, HAProxy 405 on writes). A client that
   reaches a replica directly can write. Fixing this needs a server change and was not attempted.
4. **The distributed single-host cluster needs `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true`**, because
   the four drives of a node share one volume. Test stack only.
5. **The OpenBao Transit policy is not just encrypt and decrypt.** RustFS lists the Transit mount
   at startup (`LIST transit/keys`), reads the key and a KV v2 metadata record for the key. Without
   the list permission the server exits with a 403. The reader policy ended up as decrypt plus
   list only, and replicas start and read with it (`replica-read.sh`).
6. **RustFS generates the data key itself** and has Transit encrypt it (`generate_data_key`
   in `crates/kms/src/backends/vault_transit.rs`). So the policy needs `encrypt`, not `datakey`,
   and the plaintext data key travels to OpenBao on every write. That is why the RustFS to OpenBao
   hop is in the hybrid scope.
7. **RustFS refuses a plain-http Vault address** outside its development switch, so the KMS hop
   stays TLS even in the `http` scheme switch.
8. **`openbao-hsm:2.6.6` does not understand `tls_key_exchange_preferences` or `disable_mlock`**
   in its listener and top-level config (it logs "unknown or unsupported field"). The HSM test
   works regardless. The regular image `openbao/openbao:2.6.6` accepts the listener setting, and
   the hybrid group was negotiated with it. The HSM image is documented by upstream as
   discontinued after this minor version, with PKCS#11 available elsewhere; check which build
   you use before relying on it.

## 6. Key custody

| Model | Where the key encryption key lives | What it protects | What it does not |
| --- | --- | --- | --- |
| `local` backend | Files on each node's disk, wrapped with a local master key | Nothing useful in HA: upstream documents that each node derives different keys, so multi-node reads fail intermittently. Development only. | Everything else |
| `static` backend | One key from an environment variable or file | Development only | |
| Transit on OpenBao, Shamir seal (this test setup) | Inside OpenBao; never leaves it. OpenBao's storage is encrypted with a barrier key that is split into unseal shares. | A stolen data directory (objects are unreadable without OpenBao). A stolen RustFS volume snapshot. | A stolen OpenBao storage plus the unseal shares. A compromised RustFS node while OpenBao is reachable. In the test the single unseal key sits in a local file, which is only acceptable for a throwaway test. |
| Transit on OpenBao, PKCS#11 seal | Same, but the barrier key is wrapped by a key held in an HSM. OpenBao cannot unseal without the token. | Adds: OpenBao storage and its host are not enough to unseal; the HSM must be present. | A compromised running OpenBao (the barrier key is in its memory while unsealed). The Transit keys themselves are not stored in the HSM, only the wrapping key of the barrier. |
| AWS KMS | Inside AWS KMS (HSMs operated by AWS). RustFS calls GenerateDataKey and Decrypt. | Same threats, with AWS as the trust anchor. | Not tested against AWS (see 6.3). |

### 6.1 Transit on OpenBao (tested)

- Key: `transit/keys/rustfs-sse`, type `aes256-gcm96`, not exportable, deletion not allowed.
- Writers and every cluster node use the policy `rustfs-writer`: update on `transit/encrypt/<key>` and
  `transit/decrypt/<key>`, read on `transit/keys/<key>` and the KV metadata record, list on
  `transit/keys`. Replicas use `rustfs-reader`: update on `transit/decrypt/<key>` and list on
  `transit/keys`. `replica-read.sh` shows with real AppRole logins that the reader role
  decrypts what the writer role encrypted, is denied encrypt and key reads, and that neither role
  can rotate. The policy files are `openbao/policies/*.hcl`.
- RustFS options: `RUSTFS_KMS_ENABLE=true`, `RUSTFS_KMS_BACKEND=vault-transit`,
  `RUSTFS_KMS_VAULT_ADDRESS`, `RUSTFS_KMS_VAULT_CA_CERT`, `RUSTFS_KMS_VAULT_APPROLE_ROLE_ID`,
  `RUSTFS_KMS_VAULT_APPROLE_SECRET_ID_FILE`, `RUSTFS_KMS_DEFAULT_KEY_ID`.
- Token handling: AppRole with the secret id in a file mounted read-only. RustFS re-reads the file
  on every login (upstream `docs/operations/vault-kms-authentication.md`); I did not test a secret
  id rotation. No credential is in a compose file.
- Default encryption: `put-bucket-encryption` with `AES256` on the bucket. With a KMS backend
  configured, SSE-S3 data keys are wrapped by the default key (upstream KMS AWS guide says the
  same for AWS; the Transit behavior was seen here: objects carry `ServerSideEncryption: AES256`
  and the data keys come from OpenBao, `at-rest.sh`).
- OpenBao runs in server mode with raft storage (OpenBao has no file storage, upstream
  `docs/operations/kms-openbao-compatibility.md`). Upstream measured OpenBao 2.7.2 without TLS; this
  layer ran OpenBao 2.6.6 with TLS.

### 6.2 HSM as the root of trust

**Tested (SoftHSM2, `hsm-seal.sh`).** A throwaway OpenBao 2.6.6 (HSM build) sealed with
`seal "pkcs11"`, mechanism `AES_GCM`, backed by a SoftHSM2 token with a non-extractable AES-256
key. Results: it initializes with recovery keys and no unseal key; it unseals itself on restart
with the token present; data written earlier is readable; with the token directory missing it
exits ("failed to find token"); with a wrong PIN it exits ("CKR_PIN_INCORRECT"); with the token
back it unseals and the data is intact. SoftHSM2 keeps its keys in files, so this proves the
mechanics of the seal and nothing about hardware protection.

**Not executed: YubiHSM 2.** The steps below are a plan. Nothing in this section was run against
the YubiHSM, the production OpenBao, or any service on the host. Several statements come from
Yubico's and OpenBao's documentation and must be confirmed on the device before use.

What the device can do (given): YubiHSM 2, firmware 2.4.1, PKCS#11 3.1 module, no ML-KEM, no
ML-DSA, no AES-GCM mechanism. So the PKCS#11 seal of OpenBao has to use the RSA mechanism
(`mechanism = "RSA_PKCS_OAEP"`, `0x0009`), not AES-GCM. Consequence to accept explicitly: the
barrier key of OpenBao is then wrapped with RSA, which is not post-quantum. The HSM protects
against theft of storage and host; it does not make the root of the key hierarchy quantum-resistant.

Procedure:

1. Use a new, empty OpenBao instance. Do not reconfigure the existing production OpenBao: it uses
   a Shamir seal today, and a seal migration is a separate, planned operation (upstream seal
   migration docs).
2. Make sure `yubihsm-connector` is reachable from where OpenBao will run and that the PKCS#11
   module `yubihsm_pkcs11.so` is installed there, with a configuration file that points to the
   connector URL (`YUBIHSM_PKCS11_CONF`).
3. The owner provisions on the YubiHSM, with their own admin credentials: a domain for this use;
   an asymmetric RSA key (2048 or 4096) with the capability to decrypt with OAEP and no export
   capability, with a label such as `bao-root-key-rsa`; and a separate authentication key for
   OpenBao whose capabilities are limited to using that one key (no management capabilities, no
   key creation, no audit or reset). Record the object ids.
4. In the PKCS#11 module the user PIN is the authentication key id followed by its password
   (confirm the exact format in Yubico's PKCS#11 documentation). Deliver it to OpenBao in
   `BAO_HSM_PIN` from a file, as `hsm-seal.sh` does with SoftHSM2.
5. OpenBao config (parameter names from the OpenBao pkcs11 seal docs):
   ```
   seal "pkcs11" {
     lib       = "/path/to/yubihsm_pkcs11.so"
     slot      = "<slot or use token_label/serial>"
     key_label = "bao-root-key-rsa"
     mechanism = "RSA_PKCS_OAEP"
   }
   ```
   With the default `disable_software_encryption = false`, OpenBao encrypts with the exported
   public key in software and needs the HSM only to decrypt, which fits the device.
6. `bao operator init -recovery-shares=N -recovery-threshold=M`. Store the recovery keys as for any
   break-glass secret. Note that recovery keys are not unseal keys.
7. Test before relying on it: restart OpenBao with the device present (expect auto-unseal), with the
   connector stopped (expect it to stay sealed or exit), with a wrong PIN, and with the device
   unplugged. The `hsm-seal.sh` script is the template.

Session limits and failure behavior to check (not verified): the YubiHSM keeps a limited number
of concurrent sessions and expires idle ones; a PKCS#11 client that holds sessions can starve
other users of the device, so give OpenBao its own authentication key and check how many sessions
the module opens. A device on a shared host also serves other consumers (`yubihsm-connector`
users); do not use the shared device for this test without the owner's agreement.

What breaks if the HSM is unplugged: an OpenBao that is already unsealed keeps serving (it holds
the barrier key in memory), so RustFS keeps working. On the next OpenBao restart it cannot unseal,
the Transit key is unreachable, and every encrypted read and write fails (section 8). That is the
point of the design, and also the operational risk: the HSM is a single point of failure unless a
second device or a recovery procedure exists.

### 6.3 AWS KMS (documented, partly tested with an emulator)

Backend code: `crates/kms/src/backends/aws.rs`. Upstream guide: `docs/operations/kms-aws-backend-guide.md`.

Configuration (all verified in `crates/kms/src/config.rs` and the guide, not against AWS):
```
RUSTFS_KMS_ENABLE=true
RUSTFS_KMS_BACKEND=aws
RUSTFS_KMS_AWS_REGION=<region>
RUSTFS_KMS_DEFAULT_KEY_ID=<key id or ARN>
# credentials: the standard AWS provider chain on each node (role, profile, environment)
# RUSTFS_KMS_AWS_ENDPOINT_URL only for emulators or private endpoints
```
The IAM identity needs `kms:ListKeys` (startup health check), and `kms:GenerateDataKey`,
`kms:Decrypt`, `kms:DescribeKey` on the key. Keep the management actions off it.

Post-quantum status, per the AWS KMS developer guide ("Using hybrid post-quantum TLS with AWS
KMS", read on the day of writing): AWS KMS supports hybrid post-quantum TLS (ECDH with ML-KEM)
on all endpoints in all Regions where it is available, including the FIPS 140-3 endpoints, with
the server side on s2n-tls. The client must offer it. The guide says the key at rest is AES-256-GCM
inside KMS and does not use the hybrid mechanism, and that CloudTrail records `tlsDetails.keyExchange`
(for example `X25519MLKEM768`) so you can check each call. **Whether the AWS SDK for Rust inside
RustFS 1.0.7 offers the hybrid group on its KMS connection was not verified**; check CloudTrail
for `keyExchange` after the first call.

Tested with an emulator (`aws-kms-emulator.sh`, moto, no AWS account, plain HTTP with the
development switch): RustFS 1.0.7 starts with the `aws` backend, an SSE-S3 object round-trips,
the emulator receives the KMS requests, and with the emulator stopped a fresh read fails. This
covers the RustFS configuration and request flow only. It says nothing about AWS, about TLS to
AWS, or about the post-quantum status of that connection. GCP and Azure backends were not
looked at.

## 7. Enabling it

Compose: `deploy/encryption/` (see its README). `./stack.sh init`, then
`./stack.sh up readonly` or `./stack.sh up distributed`. The three switches there
(`ENC_SCHEME`, `ENC_TLS_MODE`, `ENC_SSE`) select plain or TLS, classical, hybrid or strict, and
SSE off, SSE-S3 through Transit, or SSE-C.

HAProxy: `haproxy/haproxy-readonly.cfg` and `deploy/haproxy/distributed.cfg`. TLS frontend with
`ssl-default-bind-curves`, verified TLS to backends (`ssl verify required ca-file ... verifyhost
... sni`), `ssl-default-server-curves`. Mode and scheme come from environment variables through
`.if streq(...)` blocks (HAProxy configuration manual, conditional blocks). Strict mode also sets
`ssl-min-ver TLSv1.3` on both sides.

**No HAProxy response cache** is configured in these files, and the "cached" replica approach
should stay off when encryption is on. A proxy cache stores the decrypted response body in HAProxy
memory, outside every control above (it would also bypass the per-request authorization, since a
hit is not re-checked by RustFS). If you must benchmark it, use a separate non-encrypted stack.

Helm (read from `helm/rustfs-ha/values.yaml` and `templates/configmap.yaml`; not edited and **not
tested**): `tls.enabled=true` with `tls.existingSecret` (a `kubernetes.io/tls` secret, keys
`tls.crt` and `tls.key`) for the native TLS listener, and `tls.trustSecret` (key `ca.crt`) for the
outbound trust bundle. `tls.enabled` and `mtls.enabled` cannot both be on. KMS values live under
`config.rustfs.kms` (`enabled`, `type: vault`, `vault.vault_backend` for Vault KV2 or Transit,
`vault_address`, `vault_token` rendered into a Secret, `vault_mount_path`, `default_key`). The
chart's KMS block takes a static token; AppRole needs `extraEnv` with the variables listed in
6.1 and a mounted secret id file. The chart's TLS block mounts a certificate and key and a
separate trust bundle; whether it produces the same `RUSTFS_TLS_PATH` layout as the compose files
was not checked. The `ha-layer` read-only mode is subject to the same 1.0.7 startup problem as
section 5.3.

## 8. Operations

**KMS availability gates encrypted reads and writes.** Measured with `kms-outage.sh` (OpenBao
stopped, then restarted):

Result on the Linux host (details in the run log kept with the test stack):

- **No cache window.** An object that had been read successfully from two nodes a moment before
  OpenBao was stopped failed on the first poll after the stop (HTTP 503) on both nodes, in the
  read-only and the distributed topology. So every encrypted read needs OpenBao; there is no
  window in which a node serves from a cached data key.
- An object never read before fails the same way (503), and no data is returned.
- Every encrypted write fails (503) while OpenBao is down.
- `/health/ready` stayed 200 on the nodes during the outage.
- After OpenBao was started and unsealed, reads and writes worked again. The measured time from
  the start of the restart (including the unseal step) to the first successful read was about 30
  to 35 seconds on the Mac and is printed by the script on each run. In one local run, a replica
  still answered 503 for a short time after the writer had recovered; the script now polls for
  that and reports how long it took.

Consequences: OpenBao must be at least as available as the object store for encrypted buckets.
Plan for OpenBao restarts, which with a Shamir seal need an unseal step (so an unattended restart
stays down) and with a PKCS#11 seal need the HSM present. `/health/ready` on a RustFS node stayed
200 during the outage in the test, so a load balancer health check on that path will not take a
node out when only the KMS is down.

**Rotation.** Rotation is an operator action in OpenBao (`transit/keys/<key>/rotate`); the RustFS
identities cannot do it. `rotation.sh` rotated the key twice with objects in place: objects
written before the rotation still read back, new ones read back. Not tested here: the RustFS
admin rekey sweep that rewraps stored envelopes onto the new version (upstream
`docs/operations/kms-backend-security.md`), and what happens to old objects if
`min_decryption_version` is raised. Do not raise it above the oldest version that protects live
objects. RustFS caches Transit key state for up to 300 seconds (upstream doc), so a disable or
deletion takes up to that long to take effect on a node.

**Backups of OpenBao.** The Transit keys are the only way to open the objects. Back up OpenBao
raft snapshots (`bao operator raft snapshot save`) and the unseal or recovery material
separately from the object data and from each other; a snapshot restores the keys but an HSM
sealed instance also needs the HSM key that wrapped its barrier. A backup of the object data
without the OpenBao state is not recoverable. Neither a restore of OpenBao nor the snapshot
command was tested here.

**Certificates.** The private CA and leaves from `gen-certs.sh` last 825 days and are for tests.
RustFS watches the TLS directory (upstream `docs/operations/tls-certificate-rotation.md`); the
rotation was not tested here. HAProxy needs a reload for a new certificate.

**Secrets on disk.** `.env`, `secrets/` and `certs/` are gitignored. The unseal key and root token
of the test OpenBao are in `secrets/openbao-init-*.json`: remove that pattern before using this for
anything but a throwaway.

## 9. Performance

Not measured here. A separate load-test run fills this table. The columns are the three stack
switches; do not copy numbers from other documents into it.

| Scheme | TLS mode | SSE | Topology | Object size | PUT MB/s | GET MB/s | p99 latency | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| http | n/a | off | | | _todo_ | _todo_ | _todo_ | |
| https | classical | off | | | _todo_ | _todo_ | _todo_ | |
| https | hybrid | off | | | _todo_ | _todo_ | _todo_ | |
| https | strict | off | | | _todo_ | _todo_ | _todo_ | |
| https | hybrid | sse-s3 | | | _todo_ | _todo_ | _todo_ | |
| https | hybrid | sse-c | | | _todo_ | _todo_ | _todo_ | |

## 10. Limitations

- Replicas are not read-only at the filesystem level on 1.0.7 (section 5.3).
- The distributed test cluster is four containers on one host with the disk check bypassed.
- No post-quantum authentication, no post-quantum certificates, TLS 1.2 stays classical.
- The AWS KMS path was tested with an emulator only; the Helm values were read and not run; the
  YubiHSM procedure was not executed; secret id rotation, snapshot restore, certificate rotation
  and the admin rekey sweep were not exercised.
- The group on each hop is shown for connections observed during the test (including health
  checks and a restart-triggered reconnect). Other connections that were not observed are not
  covered. Long-lived connections negotiated before a configuration change keep their old group.
- All tests ran with the pinned images. Other versions, in particular other OpenBao or HAProxy
  tags, may behave differently.
- Small and large objects were checked for plaintext with a 6 byte marker. The check shows the marker
  is absent. It is not a cryptanalysis of the output.
- The macOS and Docker Desktop runs used amd64 images under emulation for the tools image; the
  confirmation run on the Linux host used native images.

## 11. Claims and the test behind each

| Claim | Test |
| --- | --- |
| A stock 1.0.7 server negotiates X25519MLKEM768 | single-container handshake during the work; `edge-groups.sh` and `hop-groups.sh` for the stacks |
| In hybrid mode a hybrid-capable client gets X25519MLKEM768, a classical client falls back, TLS 1.2 works | `edge-groups.sh` |
| In strict mode non-hybrid clients and TLS 1.2 are refused | `edge-groups.sh` |
| In classical mode the hybrid group is never selected | `edge-groups.sh` |
| HAProxy to backends is hybrid (read-only and distributed) | `hop-groups.sh` |
| Node to node is hybrid | `hop-groups.sh` (distributed) |
| RustFS to OpenBao is hybrid | `kms-hop-group.sh` |
| Only HAProxy 3.0 and later on an OpenSSL 3.5 build can do both sides | `haproxy-image-matrix.sh` |
| Encrypted objects, including small inline ones, contain no plaintext marker on disk; the control does | `at-rest.sh` |
| SSE-C objects need the key | `at-rest.sh`, `s3-roundtrip.sh` |
| Replicas read objects the writer encrypted; the reader identity cannot encrypt | `replica-read.sh` |
| Multipart, range GET and CopyObject of encrypted objects round-trip on 1.0.7 | `s3-roundtrip.sh` |
| Encrypted reads (also of objects read just before) and all encrypted writes fail while OpenBao is down | `kms-outage.sh` |
| Killing one node of the TLS cluster does not interrupt reads through HAProxy | `node-kill.sh` |
| A replica has no credential of the writer, clients use a read-only user that cannot write | `replica-read.sh` |
| Reads and writes resume after OpenBao is back and unsealed | `kms-outage.sh` |
| Old objects stay readable after Transit key rotation | `rotation.sh` |
| OpenBao with a PKCS#11 seal does not unseal without the token or with a wrong PIN (SoftHSM2) | `hsm-seal.sh` |
| The AWS backend configuration works against an emulator | `aws-kms-emulator.sh` |
