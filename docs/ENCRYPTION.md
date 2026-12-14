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
  RustFS to the key server. What is negotiated differs by hop and by mode, and "accepted" is not
  "negotiated": in the default `hybrid` mode the client edge also accepts TLS 1.2 and classical
  groups, so only `strict` mode guarantees a hybrid key exchange at the edge. The table in section 3.1
  gives, per mode and per hop, what the configuration forces and what each test showed.
- Object data is encrypted by RustFS with AES-256-GCM before it reaches the disk. The key that
  protects each object's data key is an AES-256 key held in OpenBao Transit, reached over TLS.
- An HSM can protect OpenBao's own root key (the seal). That was tested with SoftHSM2 and, in one
  run, with a real YubiHSM 2 (see [HSM-YUBIHSM.md](HSM-YUBIHSM.md)).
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
   directory. Server-side encryption with keys held outside the data directory is the answer for
   objects. RustFS also keeps IAM records (users with their secret keys, service accounts, policies)
   on the data drives, and in 1.0.7 it encrypts them only when it has `RUSTFS_IAM_MASTER_KEY`; without
   it they are plain JSON, so a stolen drive would give every IAM user's secret key. `stack.sh init`
   generates that key into `secrets/iam/iam_master_key` (group `ENC_SECRET_GID`, mode 0640, in the
   0700 `secrets/` directory) and a small wrapper, `iam-key-entrypoint.sh`, reads the file and sets the
   variable for the server process only, so it is not in `docker inspect`. The image is not modified.
   The wrapper refuses to start a node when the file is missing or a key in it is shorter than 32
   characters. Tested by `iam-at-rest.sh`: the reader user's access key and every 8-character piece of
   its secret key are found on no drive, and the user still authenticates after a restart of every
   node. Before the change, on the same stack, the access key and six of the seven pieces were found
   in the user's record on a drive (a small record is split by erasure coding, so one piece straddled
   two shards).
   The key is the one thing that is not recoverable: keep a copy apart from the data. With a wrong
   but well-formed key (observed on this stack with the hardening override, 240 s): all four nodes go
   from starting to unhealthy, `/health/ready` never answers, and root gets 503 through the edge. The
   stack fails closed. Nothing on the drives is overwritten, and the original key brings the users
   back. (The unhardened distributed stack behaved differently in earlier tests, where a node with a
   wrong key started and the encrypted users looked missing, so do not rely on either behavior: check
   `/health/ready` after any key change.) Without the file the wrapper refuses to start the node.
   A deployment that already has IAM users
   keeps plain records until RustFS reads and rewrites them; old snapshots and backups stay plain.
   Rotation: put the new key on the first line of the file and keep the old ones below it (one key
   per line), restart, then drop the old lines once every record has been read.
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

### 3.1 Per mode and per hop: forced, accepted, observed

"Forced" is what the configuration makes the server side insist on. "Accepted" is what it also
lets through. "Observed" is what the capture or handshake test showed.

| Hop | `classical` | `hybrid` (default) | `strict` |
| --- | --- | --- | --- |
| Client to HAProxy | Offers X25519 and P-256 only; TLS 1.2 accepted. A client offering only the hybrid group is refused. Observed: no hybrid group is ever selected (`edge-groups.sh`). | Prefers X25519MLKEM768. Accepts classical groups and TLS 1.2 as fallback (TLS 1.2 refused with `ENC_MIN_TLS=TLSv1.3`). Observed: hybrid for a hybrid-capable client, X25519 or P-256 for others, TLS 1.2 works. | Forced: X25519MLKEM768 only, TLS 1.3 only. Classical clients and TLS 1.2 are refused. Observed in `edge-groups.sh` and `client-matrix.sh`. |
| HAProxy to RustFS node | Offers classical groups. | Forced (default `ENC_BACKEND_STRICT=1`): HAProxy offers only X25519MLKEM768, TLS 1.3. With `ENC_BACKEND_STRICT=0` it also offers classical groups. Observed: every handshake X25519MLKEM768, and HAProxy's ClientHello lists only that group (`hop-groups.sh`). | Same as `hybrid` with the default. |
| RustFS node to node | Not configurable in 1.0.7. Observed hybrid (`hop-groups.sh`). A classical-only peer would be accepted: the node listener accepts both. | Same. | Same. Enforcing it needs a server change. |
| RustFS to OpenBao | Forced in all modes: the OpenBao listener offers only X25519MLKEM768 and requires TLS 1.3 (`tls_key_exchange_preferences`, `tls_min_version`). A classical-only client is refused. Observed in `kms-hop-group.sh`. | Same. | Same. |

Because the node-to-node hop cannot be forced from this layer, "hybrid on every hop" is a statement
about what was observed, and the client edge is hybrid-only only in `strict` mode. The choice made for the
proxy to node hop (hybrid-only by default) follows from both ends supporting it and nothing
in the stack needing the classical fallback there. The client edge stays `hybrid` by default so that ordinary
clients keep working (section 3.2).

### 3.2 Which clients work against a strict edge

Strict mode refuses every client that does not offer X25519MLKEM768 with TLS 1.3. It cannot tell a
client with a missing library feature from an attacker, so the client sees a TLS handshake failure and
nothing else. `client-matrix.sh` ran each client from its official image against the edge in `hybrid`
and in `strict` mode, with a packet capture of each ClientHello (OpenBao 2.7.3 stack, Linux host,
`ENC_TOPOLOGY=distributed`). "Offers" is read from the captured `supported_groups` extension.

| Client (image) | Version and TLS library, as the tool or image reported | `hybrid` edge | `strict` edge | Offers X25519MLKEM768 |
| --- | --- | --- | --- | --- |
| AWS CLI v2, `amazon/aws-cli:2.34.0` | aws-cli 2.34.0, Python 3.13.11 (the bundled TLS library was not reported) | works | refused | no |
| AWS CLI v2, `amazon/aws-cli:2.43.7` (the pin used by the scripts) | aws-cli 2.43.7, Python 3.14.10 (bundled TLS library not reported) | works | works | yes |
| rclone, `rclone/rclone:latest` | rclone v1.76.1 on Alpine 3.25 (Go TLS) | works | works | yes |
| AWS SDK for JavaScript v3, `node:lts-alpine` with `@aws-sdk/client-s3` | Node v26.15.0, OpenSSL 3.5.10 | works | works | yes |
| Python boto3, `python:3-slim` | Python 3.15.3, OpenSSL 3.5.10 | works | works | yes |
| curl, `nicolaka/netshoot` | curl 8.23.0, OpenSSL 3.5.9 | works | works | yes |
| curl, `curlimages/curl:latest` | curl 8.24.0, OpenSSL 3.5.10 | works | works | yes |

Only what is in the table was tested. Clients built on OpenSSL older than 3.5, Go older than 1.24,
Java, browsers, `mc`, `s3cmd` and Windows clients were not tested; whether they offer the hybrid
group depends on their TLS library. For such clients use the `hybrid` edge. The scripts need a client
that offers the group: `s3-roundtrip.sh` uses the pinned AWS CLI 2.43.7 and passes in `strict` mode
(20 of 20); with the earlier pin 2.34.0 every request to a strict edge is refused (first row), so the script cannot
pass there.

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
   list only, and replicas start and read with it (`replica-read.sh`). On the first use of a key
   without a metadata record RustFS writes one with a create-only write, so the writer needs `create`
   on that record once and `read` afterwards, never `update` or `delete` (`writer-policy.sh`).
6. **RustFS generates the data key itself** and has Transit encrypt it (`generate_data_key`
   in `crates/kms/src/backends/vault_transit.rs`). So the policy needs `encrypt`, not `datakey`,
   and the plaintext data key travels to OpenBao on every write. That is why the RustFS to OpenBao
   hop is in the hybrid scope.
7. **RustFS refuses a plain-http Vault address** outside its development switch, so the KMS hop
   stays TLS even in the `http` scheme switch.
8. **`openbao-hsm:2.6.6` does not understand `tls_key_exchange_preferences` or `disable_mlock`**
   (it logs "unknown or unsupported field"). The HSM build is discontinued: the OpenBao 2.7.0 release
   notes say the `pkcs11`, `awskms`, `azurekeyvault`, `gcpckms`, `alicloudkms` and `ocikms` seals are no
   longer built in and must be installed as external KMS plugins, and the HSM distribution is gone. Only
   `static`, `kmip` and `transit` stay built in. `hsm-seal.sh` therefore runs by default on the standard
   2.7.3 image with the `kms-pkcs11` plugin (`ENC_HSM_SEAL=plugin`, `hsm/openbao-hsm-plugin.hcl`), and the
   2.6.6 HSM build is kept only as `ENC_HSM_SEAL=builtin`. Both pass 11/11 (section 6.2).

9. **RustFS 1.0.7 trusts forwarding headers from every private address by default.** The default
   trusted-proxy implementation (`simple`, `crates/trusted-proxies/src/simple.rs`, `is_internal_ip`) believes
   `X-Forwarded-For` from any private or loopback peer and ignores `RUSTFS_TRUSTED_PROXY_NETWORKS`. A node
   reached directly from another container could be told any client address, which defeats source-IP
   policies and the audit log. Setting `RUSTFS_TRUSTED_PROXY_IMPLEMENTATION=legacy` makes the list count.
   The stacks set it, with only the HAProxy address listed. `proxy-ip.sh` shows both that the real client
   address reaches the policy engine and that a spoofed header is ignored, through the proxy and
   directly at a node.
10. **`tls_key_exchange_preferences` does not exist in OpenBao 2.6.6.** The OpenBao 2.6.6 images log it as an unknown field
    and ignore it, so the OpenBao listener of the first version of this layer only looked hybrid-only: the
    hybrid group came from the Go default and classical clients were still served. OpenBao 2.7.3 accepts it.
    The stacks now use 2.7.3, and so does the default HSM test (finding 8). With the
    option set, the listener offers only X25519MLKEM768 with TLS 1.3, and a classical-only client is refused
    (`kms-hop-group.sh`).
11. **The AWS CLI pinned earlier (2.34.0) cannot connect to a strict edge**, because its bundled TLS library
    does not offer the hybrid group. The pin is now 2.43.7, which does, and `s3-roundtrip.sh` passes in strict
    mode with it (section 3.2).
12. **A KMS plugin needs a unix socket.** OpenBao talks to the `kms-pkcs11` plugin process over a unix
    socket. On the test host, whose stock `docker-default` AppArmor profile blocks unix sockets (the same
    limit that stops RustFS itself, README section on `ENC_APPARMOR_PROFILE`), the seal fails with
    `listen unix /tmp/plugin...: socket: permission denied` and OpenBao does not start. Under the confined
    `rustfs-hardening-default` profile it works. `hsm-seal.sh` and `aws-kms-emulator.sh` apply that profile
    when `ENC_APPARMOR_PROFILE` is set.

## 6. Key custody

| Model | Where the key encryption key lives | What it protects | What it does not |
| --- | --- | --- | --- |
| `local` backend | Files on each node's disk, wrapped with a local master key | Nothing useful in HA: upstream documents that each node derives different keys, so multi-node reads fail intermittently. Development only. | Everything else |
| `static` backend | One key from an environment variable or file | Development only | |
| Transit on OpenBao, Shamir seal (this test setup) | Inside OpenBao; never leaves it. OpenBao's storage is encrypted with a barrier key that is split into unseal shares. | A stolen data directory (objects are unreadable without OpenBao). A stolen RustFS volume snapshot. | A stolen OpenBao storage plus the unseal shares. A compromised RustFS node while OpenBao is reachable. In the test the single unseal key sits in a local file, which is only acceptable for a throwaway test. |
| Transit on OpenBao, PKCS#11 seal | Same, but the barrier key is wrapped by a key held in an HSM. OpenBao cannot unseal without the token. | Adds: OpenBao storage and its host are not enough to unseal; the HSM must be present. | A compromised running OpenBao (the barrier key is in its memory while unsealed). The Transit keys themselves are not stored in the HSM, only the wrapping key of the barrier. |
| AWS KMS | Inside AWS KMS (HSMs operated by AWS). RustFS calls GenerateDataKey and Decrypt. | Same threats, with AWS as the trust anchor. | Not tested against AWS (see 6.4). |

### 6.1 Transit on OpenBao (tested)

- Key: `transit/keys/rustfs-sse`, type `aes256-gcm96`, not exportable, deletion not allowed.
- Writers and every cluster node use the policy `rustfs-writer`: update on `transit/encrypt/<key>` and
  `transit/decrypt/<key>`, read on `transit/keys/<key>`, create and read on the KV v2 data path of the
  key's metadata record and read on its metadata path (`create` is used once, when RustFS writes the
  record on the first use of a key; nothing grants `update` or `delete` on it), list on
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
  layer runs OpenBao 2.7.3 with TLS.

### 6.2 HSM as the root of trust

**Tested (SoftHSM2, `hsm-seal.sh`).** A throwaway OpenBao sealed with `seal "pkcs11"`, mechanism
`AES_GCM`, backed by a SoftHSM2 token with a non-extractable AES-256 key, in two builds:

- `ENC_HSM_SEAL=plugin` (default): standard `openbao/openbao:2.7.3` with the external `kms-pkcs11`
  plugin v0.2.1, declared with a `plugin "kms" "pkcs11"` stanza pinned by digest and downloaded once
  into `plugin_directory` (`plugin_auto_download = true`). The container needs egress to ghcr.io on
  first start, a plugin directory the OpenBao user owns, and an AppArmor profile that allows unix
  sockets (finding 12).
- `ENC_HSM_SEAL=builtin`: the discontinued `openbao-hsm:2.6.6` build with the seal built in.

Results, both 11/11: it initializes with recovery keys and no unseal key; it unseals itself on restart
with the token present; data written earlier is readable; with the token directory missing it exits
("no matching token" on 2.7.3, "failed to find token" on 2.6.6); with the token back it unseals and the
data is intact. One difference: with a wrong PIN, 2.6.6 exits ("CKR_PIN_INCORRECT") while 2.7.3 keeps
running and stays sealed. Both fail closed. On 2.7.3 the API also answers a few seconds before the
plugin has unwrapped the barrier, so a check for "unsealed" has to wait for it rather than read the
first status. SoftHSM2 keeps its keys in files, so this proves the mechanics of the seal and nothing
about hardware protection.

**YubiHSM 2.** A later run on a real device passed 27 of 27 checks; its harness and results are in
[HSM-YUBIHSM.md](HSM-YUBIHSM.md). The steps below are the plan written before that run. Nothing in
this section was run against the production OpenBao, or any service on the host, and several
statements come from Yubico's and OpenBao's documentation.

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
5. OpenBao config (parameter names from the OpenBao pkcs11 seal docs). On 2.7 or later the seal
   also needs the plugin stanza and plugin directory of `hsm/openbao-hsm-plugin.hcl`. Not verified:
   the standard image is Alpine (musl), and whether the plugin can load Yubico's `yubihsm_pkcs11.so`
   there depends on how that module is built; a glibc-only module needs a glibc-based image.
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

### 6.3 Highly available KMS profile (three OpenBao nodes)

`ENC_KMS_HA=1 ./stack.sh up distributed` replaces the single OpenBao by a cluster. Files:
`docker-compose.openbao-ha.yml`, `openbao/openbao-ha-node.hcl.tpl`, `openbao/openbao-seal.hcl`,
`haproxy/haproxy-kms.cfg`, phases in `openbao-bootstrap.sh`, tests in `scripts/pq/kms-ha.sh`.

- **Storage and quorum.** Three nodes with integrated raft storage (`storage "raft"`, `retry_join`
  to the three names, TLS with the private CA). Any two nodes make a quorum.
- **Auto-unseal: Transit from a separate instance.** OpenBao's documentation (configuration/seal)
  lists `transit` and `pkcs11` among the seals. From 2.7 `pkcs11` is an external plugin (finding 8)
  and it needs a PKCS#11 device per node. The `transit` seal works in
  the regular image and needs only a second OpenBao that holds one AES-256 Transit key
  (`autounseal`) and a periodic token limited to encrypt and decrypt on that key. So the Transit
  seal was chosen; the PKCS#11 path stays what `hsm-seal.sh` shows (single instance, SoftHSM2) and the
  YubiHSM 2 run (6.2) was a single instance. The seal token is read from a file and
  exported to the one process.
- **How RustFS finds the active node.** A TCP HAProxy named `openbao` in front, with a health
  check on `/v1/sys/health`, which answers 200 only on the active node (429 on standbys, 503 when
  sealed). TLS is not terminated there, so the connection from RustFS to OpenBao is still one
  TLS session end to end, verified by RustFS against the private CA (the load balancer's own health
  check is not verified, it only reads a status code). This is the arrangement upstream recommends
  (`docs/operations/kms-openbao-compatibility.md`: route only to the active node). Alternatives
  considered: a client-side list (RustFS 1.0.7 takes a single `RUSTFS_KMS_VAULT_ADDRESS`, so it is not
  possible) and DNS (failover would be bounded by the TTL and by client caching). The load balancer
  needed no change on the RustFS side.
- **What the seal instance is.** It is a single node and Shamir-sealed. It is only needed when a KMS
  node starts. Nodes that are running stay unsealed without it. If it is down when a KMS node
  restarts, that node stays sealed until the seal instance is back and unsealed by hand
  (tested in the `seal` scenario). So the seal instance is a single point of failure for restarts, not for
  service; protect and back it up accordingly, or back it with an HSM.
- **Test results** (`kms-ha.sh`, Linux host, distributed stack, load of one encrypted PUT and one
  encrypted GET about every 0.3 s through HAProxy; "gap" is the longest run of failed requests):

  | Scenario | What happened | Client-visible result |
  | --- | --- | --- |
  | Baseline, no fault | 65 iterations | 0 failed requests |
  | Kill the raft leader (`docker kill`) | New leader after 9 to 10 s; the killed node unsealed itself and was healthy 4 s after `docker start`, and rejoined as voter with no operator action | Longest failure run 31 to 32 s for PUT and GET (two runs, 130 failed requests each), service back at the end |
  | Kill two of three | No quorum; the survivor reported no leader; no encrypted PUT succeeded while quorum was lost (81 failed, 0 succeeded). After the start of the two nodes both unsealed themselves and joined within 4 s | Longest run 32 s; first fully successful iteration 3 s after the nodes were healthy |
  | Stop all three, start all three | All three unsealed themselves and elected a leader 21 s after the start (17 s in a second run); no operator | Longest run 62 to 63 s; first success 18 s (29 s in the second run) after the cluster was healthy |
  | Rolling restart, one node at a time, each waited to be a healthy voter | All restarts completed with the leader moving | Longest failure run 1 s for PUT and for GET (51 failed PUTs and 1 failed GET in 452 iterations) |
  | One node down during a key rotation | With two nodes up, the encrypted PUT worked while the key moved from version 1 to 2. The node came back, knew version 2, and after step-downs became leader | Objects written before and after the rotation read back |
  | Seal instance stopped, one KMS node restarted | The node stayed sealed (expected); the service continued on the two other nodes; after the seal instance was unsealed by hand the node unsealed itself | No outage of the service |


- **Why an unplanned leader loss costs about 30 seconds although a new leader exists after about 10.**
  RustFS has a circuit breaker for KMS calls: after five consecutive failed attempts it rejects calls
  for a fixed 30 seconds (`DEFAULT_CIRCUIT_FAILURE_THRESHOLD = 5` and
  `DEFAULT_CIRCUIT_OPEN_DURATION = 30 s` in `crates/kms/src/policy.rs`). They are constants. Neither an
  environment variable nor the admin configuration sets them (the admin API and `RUSTFS_KMS_TIMEOUT_SECS`
  only set the per-operation timeout and retry count). `RUSTFS_KMS_PROBE_INTERVAL_SECS` (minimum 5) was
  tested at 5 and at the default of 60: it made no difference to the gap or to the recovery time
  (31 s and 29 s against 32 s and 18 s). Shortening the breaker needs a server change, which was not made. A
  planned restart does not trigger it, because a stopping leader hands over leadership: the rolling
  restart had a longest failure run of one second.
- **The 30 to 35 seconds seen with a single OpenBao** after a full outage were mostly the OpenBao restart and
  unseal step, as measured by the script, plus the breaker window when the outage was short.

### 6.4 AWS KMS (documented, partly tested with an emulator)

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
was not checked. The read-only replica topology in `deploy/compose` is subject to the same 1.0.7 startup problem as
section 5.3.

### 7.1 Monitoring, networks, published ports, logs

- **Monitoring switch (`ENC_OBS=1`).** Adds an OpenTelemetry Collector and a Prometheus. The nodes get the
  OTLP settings (`RUSTFS_OBS_ENDPOINT`, `RUSTFS_OBS_METER_INTERVAL`, trace and log export off, and
  `OTEL_RESOURCE_ATTRIBUTES=rustfs.cluster.id=<project>`). HAProxy has a Prometheus exporter frontend on
  an internal port (8405, not published). The exporter exists only with `ENC_OBS=1` and binds the proxy's fixed address on the `mon` network (`ENC_MON_IP`, `.1.250` of the stack's second octet), so it is not reachable from `edge` or from the published-port network, where the stats page is (the stats page needs the stats login). The collector's OTLP receiver binds its fixed address on `otlp` (`ENC_OTLP_IP`, `.2.250`), so Prometheus, which is only on `mon`, cannot push to it (`net-check.sh`). With `ENC_OBS=1` HAProxy's S3 front and stats port reject connections from the `mon` subnet (`tcp-request connection reject`: the TCP handshake completes and the connection is then closed, so a bare port scan still shows 8443 and 8404 as open there, while a request gets no answer), so Prometheus and the collector cannot use them either (`net-check.sh`). The listeners bind every address because the proxy's address on the published-port network is assigned by Docker and cannot be named in the config. `ENC_HAP_SUBNET` (empty by default) refuses S3, plain and stats connections from that subnet whatever address they use. `ENC_HAP_EXPORTER_ADDR` (empty by default) adds a second exporter listener on an address of the proxy's choice, for a monitoring stack that scrapes over its own network. Connections to the S3 front and the stats port that arrive on that address are refused, so only the exporter answers there. The HAProxy backends are named
  `rustfs_distributed` and `rustfs_readonly` and the frontend `rustfs_frontend`, as the HA alert rules match
  them. OTLP between the nodes and the collector is plain HTTP on its own internal network; it carries metrics only.
  `obs-check.sh` showed that rustfs_* series and `haproxy_backend_status` arrive in Prometheus and
  that `HAProxyServerDown` reaches state `firing` when a node is stopped (42 rules loaded from the observability layer).
- **Networks.** `edge` (HAProxy, nodes), `kms` (nodes and OpenBao), `otlp` (nodes and the collector), `mon`
  (collector, Prometheus, HAProxy). HAProxy cannot reach OpenBao; Prometheus cannot reach a node's S3 port or
  OpenBao. Members of the same network can reach each other (the nodes and OpenBao on `kms`).
  `otlp` and `mon` are internal, so the nodes' attachment to `otlp` gives them no route out; Prometheus is
  reached from a container on the `mon` network, nothing is published. Checked by `net-check.sh`.
- **Published ports.** Only the HAProxy edge, and in the read-only topology the writer (for uploads). OpenBao
  and the stats page are published only with `ENC_DEBUG_PUBLISH=1`.
- **Logs.** The HAProxy request log carries `"%HM %HPO %HV"` (method, path without query string, version),
  so a presigned URL signature is not written to the log. The TLS version and cipher are in each line.
- **HAProxy stats.** `stats hide-version`; the stats user comes from a hashed userlist, not from an environment
  variable; the page is not published unless `ENC_DEBUG_PUBLISH=1`, which is refused with the plain `http`
  scheme unless the bind address is loopback.
- **Site overrides.** `ENC_EXTRA_COMPOSE_FILES` (names relative to the encryption directory) adds compose files after the
  stack's own files and before the AppArmor overlays, for every `stack.sh` command.
- **Files and secrets.** Secrets are read from files; the dedicated group `ENC_SECRET_GID`; see the encryption
  README. `perms-check.sh` fails on any file readable by other users on the host or in a container.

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

**Restarts of OpenBao (sealed KMS at node start).** RustFS 1.0.7 exits with a fatal KMS error when the
KMS is sealed or unreachable at its start; it does not retry inside the process (a server-side retry is a
separate patch series). The layer therefore (a) keeps `restart: unless-stopped` on every RustFS service, so
Docker restarts a node with a growing delay until the KMS answers, (b) makes Compose start the nodes only
after OpenBao reports unsealed (`depends_on` on its healthcheck, or on the KMS load balancer's readiness in
the HA profile), and (c) adds `./stack.sh unseal <topology>`. With the single-node Shamir seal a stopped or
recreated OpenBao comes back sealed and needs that manual step; the stored unseal key makes this a
one-command demo, not a production procedure. Use the HA profile with Transit auto-unseal beyond a demo.
Start and recreate the stack with `stack.sh up`, not with a raw `docker compose up --force-recreate`: the raw
command waits about 7 minutes on the sealed OpenBao healthcheck and exits 1. `stack.sh` remembers the switches
that choose the compose files (`ENC_OBS`, `ENC_EXTRA_COMPOSE_FILES`, `ENC_APPARMOR_PROFILE`,
`ENC_OBS_RULES_DIR`) per topology, prints them on every `up`, and refuses to drop one silently
(`ENC_CHANGE_SWITCHES=1` to change on purpose), so a later `up`, `unseal` or `kms-restart.sh` from a fresh shell
does not recreate a hardened or monitored stack without its overrides. Checked with the hardening and monitoring
overrides: `up` from an empty environment left the containers untouched, a dropped override was refused,
`kms-restart.sh` passed 12 of 12 and `audit.sh` still passed afterwards.
`kms-restart.sh` (Linux test host, distributed, 12/12): OpenBao recreated with `--force-recreate --no-deps` came back
sealed and `stack.sh unseal` had encrypted reads working 3 s later. With OpenBao stopped, a restart of the four
nodes made all four exit with a fatal KMS error and crash-loop; after OpenBao came back sealed, `stack.sh
unseal` (which restarts the nodes together once the KMS is unsealed) had all four healthy in about 40 s, with
encrypted PUT and GET working. Without that coordinated restart the nodes kept crash-looping for more than five
minutes: each was restarted on its own delay and the start-up never found all peers. A recreated, sealed OpenBao
followed by `stack.sh up` finished in 13 s. Two more things showed up: nodes that keep retrying with an
invalid AppRole secret id trip OpenBao's user lockout, which then also refuses the correct secret id, so the
bootstrap now checks stored secret ids against the running OpenBao and clears the lockout; and the bootstrap
waits until the node reports itself active before writing.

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


### 8.1 Availability: what each KMS profile gives

Encrypted data is unavailable whenever the KMS is. Every encrypted read and write calls OpenBao
(measured: no cache window, section 8). This holds for the object store as a whole: HA of the
RustFS nodes does not help while the KMS is down, and HA of the KMS does not help while RustFS is
down.

| Profile | Survives | Does not survive | Measured |
| --- | --- | --- | --- |
| Single OpenBao (default) | Nothing: it is a single point of failure | Any restart, crash, unseal wait or upgrade of OpenBao stops all encrypted reads and writes. After a restart a Shamir seal needs an operator. | `kms-outage.sh` |
| Three nodes, raft, Transit auto-unseal, load balancer (`ENC_KMS_HA=1`) | One node down at any time, planned or not; restart of any node without an operator; rolling restart; a node returning after a key rotation | Loss of two nodes (no quorum, writes and reads fail closed until two are back); loss of all three; a failure of the load balancer or of the seal instance at the wrong moment (see below) | `kms-ha.sh` |

Unplanned loss of the leader is not invisible: about 30 seconds of failed requests (election about
10 s, then the fixed 30 s RustFS circuit breaker, section 6.3). A planned restart of a node was
seen as a failure run of one second. The profile is meant for a failure domain of one host or
one rack in this test; the three nodes ran on one Docker host, so it shows protection against
process and container failure, not against host or disk loss. For host loss, place the three nodes
on three hosts (not tested) and back up raft snapshots.

Single points that remain in the HA profile: the `openbao` load balancer container (restart it, or
run two behind a virtual address; not tested), the seal instance (needed only when a KMS node
starts), and the RustFS circuit breaker window above. The YubiHSM 2 run (see
[HSM-YUBIHSM.md](HSM-YUBIHSM.md)) was a single instance; the HA profile does not use any hardware device.

## 9. Performance

This document makes no performance claim. Measurements for the matrix of the three switches (scheme,
TLS mode, SSE) come from a separate load-test run and are reported with that run.

## 10. Limitations

- Replicas are not read-only at the filesystem level on 1.0.7 (section 5.3).
- The distributed test cluster is four containers on one host with the disk check bypassed.
- No post-quantum authentication, no post-quantum certificates, TLS 1.2 stays classical.
- The AWS KMS path was tested with an emulator only ([EXTERNAL-KMS.md](EXTERNAL-KMS.md)); the Helm
  values were read and not run; the YubiHSM 2 was tested once, as a single instance, outside this
  HA profile; secret id rotation, snapshot restore, certificate rotation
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

## 10.1 Open defects that need a server change

- RustFS refuses a read-only data directory (section 5.3).
- The KMS circuit breaker open time and threshold are constants (section 6.3); an unplanned KMS
  failover therefore costs about 30 seconds of failed requests whatever the load balancer does.
- A node exits at start when the KMS is sealed or unreachable instead of retrying, and once peers
  crash-loop on independent restart delays the distributed start-up does not converge (section 8). The
  layer works around it (dependency on an unsealed KMS, coordinated restart in `stack.sh`); the
  in-process retry belongs in RustFS.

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
| IAM records (users, secret keys) are encrypted on the drives with the IAM master key; users still authenticate after a restart | `iam-at-rest.sh` |
| Encrypted objects, including small inline ones, contain no plaintext marker on disk; the control does | `at-rest.sh` |
| SSE-C objects need the key | `at-rest.sh`, `s3-roundtrip.sh` |
| Replicas read objects the writer encrypted; the reader identity cannot encrypt | `replica-read.sh` |
| Multipart, range GET and CopyObject of encrypted objects round-trip on 1.0.7 | `s3-roundtrip.sh` |
| Encrypted reads (also of objects read just before) and all encrypted writes fail while OpenBao is down | `kms-outage.sh` |
| Killing one node of the TLS cluster does not interrupt reads through HAProxy | `node-kill.sh` |
| A replica has no credential of the writer, clients use a read-only user that cannot write | `replica-read.sh` |
| Reads and writes resume after OpenBao is back and unsealed | `kms-outage.sh` |
| Three-node KMS: leader kill, two of three down (fail closed), all restarted, rolling restart, rotation with a node down, rejoin without an operator | `kms-ha.sh` |
| The writer OpenBao policy is the documented minimum (create and read on the key's KV record, no update or delete) and works | `writer-policy.sh` |
| Source-IP policies see the client through HAProxy; spoofed `X-Forwarded-For` is ignored | `proxy-ip.sh` |
| The edge offers AEAD suites only on TLS 1.2 (no CBC); the exporter and the OTLP receiver are not reachable from the networks that should not use them | `net-check.sh` |
| Only the edge is published; HAProxy cannot reach OpenBao; Prometheus cannot reach the nodes or OpenBao | `net-check.sh` |
| No secret file is readable by other users | `perms-check.sh` |
| Metrics from nodes and HAProxy reach Prometheus; the server-down alert fires | `obs-check.sh` |
| Strict edge refuses clients that do not offer the hybrid group; the listed clients work or not as stated | `client-matrix.sh`, `s3-roundtrip.sh` in strict mode |
| The KMS circuit breaker window (5 failures, 30 s) is not changed by `RUSTFS_KMS_PROBE_INTERVAL_SECS` | `kms-ha.sh` with `ENC_KMS_PROBE_SECS=5` against the default |
| Old objects stay readable after Transit key rotation | `rotation.sh` |
| OpenBao with a PKCS#11 seal does not unseal without the token or with a wrong PIN (SoftHSM2) | `hsm-seal.sh` |
| The AWS backend configuration works against an emulator | `aws-kms-emulator.sh` |
