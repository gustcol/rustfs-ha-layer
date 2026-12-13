# External key management for RustFS 1.0.7

This document covers rooting the RustFS key hierarchy in an external key service: AWS KMS,
Azure Key Vault, Google Cloud KMS, or an OpenBao or Vault server the operator already runs.
It builds on `ENCRYPTION.md`, which describes the base design (RustFS generates data keys,
an OpenBao Transit key wraps them). Everything here is a profile you switch on; the official
RustFS image is used unmodified.

OpenBao version: these profiles are pinned to `openbao/openbao:2.6.6` (the default of
`OPENBAO_IMAGE` in `scripts/pq/external-kms/lib.sh`), where the cloud KMS seals are built in. The
encrypted stack itself runs OpenBao 2.7.3. From 2.7 these seals are external plugins, so moving
the profiles to 2.7 needs the plugin setup that [ENCRYPTION.md](ENCRYPTION.md) sections 6.2 and 6.3
describe for the PKCS#11 seal (section 3 below has the details).

Every statement below comes from one of three places: the 1.0.7 source (tag `1.0.7`, paths
under `crates/kms/src/` unless noted), a test run for this work, or a vendor page that is
cited. "Emulator" results come from local test doubles, not from a cloud account. "Real" would
mean a real account; no real-account test was run (sections 7 and 8).

## 1. What RustFS 1.0.7 supports natively

Backend selection is `RUSTFS_KMS_BACKEND` (`config.rs:1054-1063`, enum at `config.rs:163-181`,
CLI mirrors at `rustfs/src/config/cli.rs:1604-1630`). The backend is built in
`service_manager.rs:632-655`.

| Backend value | What it is | Production use |
| --- | --- | --- |
| `local` (default) | key files on the node's disk | no, development only (`config.rs:172-174`) |
| `static` | one key from a variable or file | no, development only |
| `vault` or `vault-kv2` | master keys stored in Vault KV v2, no Transit | allowed, but the key material sits in KV |
| `vault-transit` | Vault or OpenBao Transit engine | yes (`vault_transit.rs:1934`) |
| `aws` | AWS KMS, called directly | yes (`aws.rs:864`) |

There is no native Azure Key Vault or Google Cloud KMS backend. AWS KMS is native. That leaves
these shapes:

* **(a) A cloud key seals OpenBao.** RustFS uses `vault-transit`. OpenBao auto-unseals with a
  cloud key (seal `awskms`, `azurekeyvault` or `gcpckms`). The cloud key protects OpenBao's
  root (barrier) key. Per-object data keys are still wrapped by the Transit key inside OpenBao.
  This is the only way to use Azure Key Vault or Google Cloud KMS with RustFS 1.0.7, and it also
  works for AWS.
* **(b) Nothing in the cloud wraps per-object keys directly**, in every profile except (c):
  the per-object keys are wrapped by Transit, not by the provider.
* **(c) RustFS calls AWS KMS directly** (`RUSTFS_KMS_BACKEND=aws`). AWS only. The cloud key
  wraps every per-object data key and the provider is on the PUT and GET path.
* **External server.** `vault-transit` pointed at a Transit mount on an OpenBao or Vault server
  that already exists outside the stack. No cloud key is involved unless that server has its own
  seal.

### What each backend calls

`vault-transit` (`vault_transit.rs`):

* PUT: read the Transit key and a KV v2 metadata record (key state; cached for a short time,
  `vault_transit.rs:872-884`), generate the 256-bit data key inside RustFS
  (`generate_data_key`, line 1031), then `POST transit/encrypt/<key>` to wrap it. The Transit
  `datakey` endpoint is not used.
* GET: `POST transit/decrypt/<key>` (line 1124). `manager.rs:246-254` passes decrypt straight
  to the backend; the 1.0.7 source has no data-key cache in the decrypt path, so every
  uncached GET is one Transit call.
* Start-up health check: `LIST transit/keys` (line 1601). Without the list capability the
  server exits with a 403.

`aws` (`aws.rs`):

* PUT: `GenerateDataKey` with `AES_256` and the object's encryption context (line 539).
* GET: `Decrypt` of the stored blob; the blob names its own key (line 500).
* Health check: `ListKeys` with limit 1 (line 835). Rotation: `RotateKeyOnDemand` (line 819).
* Keys must exist already and be addressed by id, ARN or alias; a named create is refused, so
  SSE-S3 key auto-creation does not work with this backend (header comment, `aws.rs:28-37`).
* AWS refuses `Decrypt` with a disabled or pending-deletion key, so objects become unreadable
  until the key is enabled again; every other backend keeps decrypting (`aws.rs:20-27`).
* The SDK's own retries are off; RustFS's policy retries reads on throttling and server errors
  and never retries mutations (`aws.rs:50-54`, `311-340`).

### How each authenticates

* `aws`: only `RUSTFS_KMS_AWS_REGION` and `RUSTFS_KMS_AWS_ENDPOINT_URL` are RustFS settings
  (`config.rs:1155-1159`). Credentials come from the standard `aws-config` provider chain
  (environment, shared credentials file, web identity, container and instance roles); RustFS
  never stores them (`aws.rs:56-59`, `315-345`). A plain `http://` endpoint is refused unless
  `RUSTFS_KMS_ALLOW_INSECURE_DEV_DEFAULTS=true` (`config.rs:1011-1026`).
* `vault-transit`, exactly one of (`config.rs:1347-1410`):
  * a static token, `RUSTFS_KMS_VAULT_TOKEN`: never renewed (`vault_credentials.rs:234-252`);
  * `RUSTFS_KMS_VAULT_TOKEN_FILE`: re-read, default every 30 s (`vault_credentials.rs:58`, `637`);
  * AppRole, `RUSTFS_KMS_VAULT_APPROLE_ROLE_ID` plus `..._SECRET_ID_FILE` (re-read on each
    login) or `..._SECRET_ID`; the token is renewed at half its lease and RustFS logs in again
    when renewal is not possible (`vault_credentials.rs:15-29`);
  * Kubernetes auth, `RUSTFS_KMS_VAULT_KUBERNETES_ROLE`, with the projected service account JWT.
  Other settings: `RUSTFS_KMS_VAULT_ADDRESS`, `..._NAMESPACE`, `..._MOUNT_PATH` (default
  `transit`), `..._CA_CERT`, `..._CLIENT_CERT` and `..._CLIENT_KEY` (mTLS), `..._SKIP_TLS_VERIFY`
  (development only). An `http://` address, the default `dev-token` and skip-verify are refused
  unless the development switch is on (`config.rs:1470-1489`).
* Fail closed near expiry: a token inside the safety window (by default the 30 s KMS attempt
  timeout) is refused (`vault_credentials.rs:783-806`, `915-925`). A token or lease shorter
  than about 60 s therefore cannot be used. This was hit during testing (section 6.4).

## 2. What the cloud key protects, shape by shape

### Shape (a): the cloud key seals OpenBao

Chain of keys: object data key (made by RustFS) wrapped by the Transit key (AES-256-GCM96,
inside OpenBao) encrypted by OpenBao's barrier key, which is stored wrapped by the cloud key.
The cloud key is used when OpenBao is initialized (one wrap) and each time it unseals (one
unwrap). It is not used on PUT or GET.

An attacker who has the OpenBao storage (the raft data directory or a snapshot) but not the
cloud key:

* **Cannot** read the Transit keys, so cannot unwrap any data key or read any object. OpenBao
  storage is encrypted with the barrier key, and the only copy of that key in storage is the
  one wrapped by the cloud key. The recovery keys are not enough to decrypt it; they authorize
  operator actions on a running server.
* **Cannot** start a copy of OpenBao that unseals, unless they can also call the cloud key with
  a credential the provider accepts.
* **Can** read what is not secret by design: the seal configuration (provider, key name),
  storage layout and sizes.
* **Can** do everything if they also hold a credential that may use the cloud key. The
  credential and the storage should not be on the same host or in the same trust zone, and the
  provider audit log (CloudTrail, Azure Monitor, Cloud Audit Logs) should be watched for
  Decrypt, unwrap and decrypt calls that do not match OpenBao restarts.
* **Can** read the keys from the memory of a running, unsealed OpenBao if they compromise that
  host. Auto-unseal does not change that.

Revoking the cloud key does not stop a running OpenBao: it only blocks the next unseal
(section 6.1, step 4 and 5). That is a kill switch for a restart, not for a live server.

What the cloud key does not protect in shape (a): the Transit key itself is in OpenBao, not in
the cloud; the RustFS to OpenBao credentials; data while RustFS or OpenBao is running; and the
per-object keys' wrapping, which is Transit's.

### Shape (c): RustFS calls AWS KMS

The cloud key wraps every per-object data key; the root of trust is AWS KMS. AWS is on the PUT
and GET path. A stolen RustFS volume without AWS access is unreadable. Anyone with the RustFS
node's AWS credentials can decrypt any object, so scope the policy to one key and watch the
audit log. Disabling the key makes every object unreadable at once (AWS semantics, see above).

### Managed HSM variants (documented, not tested)

* AWS CloudHSM: create a KMS custom key store backed by a CloudHSM cluster; the key is then
  a KMS key whose material lives in your cluster. No RustFS or OpenBao setting changes, only the
  key id. Cost: standard CloudHSM charges apply, USD 1.60 per HSM per hour in the pricing
  page's example (AWS KMS pricing page, 2026-12-12).
* Azure Managed HSM: the seal needs `AZURE_AD_RESOURCE=managedhsm.azure.net` (OpenBao docs,
  seal `azurekeyvault`), an RSA-HSM key, and the local RBAC role "Managed HSM Crypto Service
  Encryption User" (`azure/managed-hsm-role-assignment.json`). Standard B1 pool: USD 3.20 per
  hour (Azure retail prices API, westeurope, 2026-12-12).
* Google Cloud HSM: create the key with protection level `HSM`. Nothing changes in the seal
  stanza. About USD 1.00 per key version per month (derived from USD 0.001369863 per hour,
  Cloud KMS pricing page, 2026-12-12).

## 3. OpenBao seal support, checked

Checked against the OpenBao documentation (seal pages for `awskms`, `azurekeyvault`,
`gcpckms`, and the seal overview), the 2.7.0 release notes, and the image used here,
`openbao/openbao:2.7.3` (the current release at the time of writing, and the version the
encryption layer uses).

* **From 2.7.0 the three seals are plugins.** The 2.7.0 release notes list `pkcs11`,
  `alicloudkms`, `awskms`, `azurekeyvault`, `gcpckms` and `ocikms` as no longer built in. They are
  `kms` plugins from the `openbao-plugins` collection (`kms-aws`, `kms-azure`, `kms-gcp`). In 2.6.x they were built in, and the
  harnesses were pinned to 2.6.6 for that reason only.
* The server configuration declares the plugin next to the seal, by OCI image pinned by digest,
  and `plugin_auto_download = true` makes OpenBao pull it into `plugin_directory` at the first
  start (`plugin "kms" "<seal name>" { image = "..." }`, the name must equal the seal name). The
  container needs egress to `ghcr.io` once; after that the plugin is cached in a volume. The
  stock image has no plugin directory, so `common/docker-compose.plugins.yml` creates a volume
  owned by the OpenBao user in a one-shot step. Plugin images used: `kms-aws` v0.1.1, `kms-azure`
  v0.1.1, `kms-gcp` v0.1.1 (digests in the three `seal.hcl` files). The plugins are glibc binaries
  and run on the Alpine image through `gcompat`.
* The seal settings keep their names and the plugin inherits the container environment, so
  `VAULT_AWSKMS_SEAL_KEY_ID`, `AWS_REGION` and `AWS_KMS_ENDPOINT` work as before. One difference
  was found: the `kms-aws` plugin does not pick up `AWS_SHARED_CREDENTIALS_FILE` from the
  environment (it fails with "failed to get shared config profile, default"), so the credentials
  file is named in the seal stanza with `shared_creds_filename`. Leave that line out when the
  instance profile, task role or IRSA supplies the credentials.
* `awskms`: `kms_key_id` (id, ARN or alias; env `VAULT_AWSKMS_SEAL_KEY_ID`), `region`,
  `endpoint` (env `AWS_KMS_ENDPOINT`, for VPC endpoints), credentials from the AWS SDK chain.
  Permissions on the key: `kms:Encrypt`, `kms:Decrypt`, `kms:DescribeKey` (OpenBao docs).
* `azurekeyvault`: `vault_name`, `key_name`, `tenant_id`, `client_id`, `client_secret` or a
  certificate or managed identity or workload identity, `environment`, `resource` (DNS suffix;
  `managedhsm.azure.net` for Managed HSM). The key is an RSA key; the seal calls `wrapKey` and
  `unwrapKey` with RSA-OAEP-256 and `GetKey` at start (wrapper source,
  `go-kms-wrapping/wrappers/azurekeyvault`). Microsoft documents the role "Key Vault Crypto
  Service Encryption User" as exactly keys/read, wrap and unwrap data actions (Microsoft Learn,
  Azure built-in roles for Security).
* `gcpckms`: `project`, `region`, `key_ring`, `crypto_key`, `credentials` (a key file path, or
  application default credentials such as GKE Workload Identity). Permissions per the OpenBao
  docs: `cloudkms.cryptoKeyVersions.useToEncrypt`, `...useToDecrypt`, `cloudkms.cryptoKeys.get`.
  Google's predefined role `roles/cloudkms.cryptoKeyEncrypterDecrypter` does **not** include
  `cloudkms.cryptoKeys.get` (Google Cloud IAM reference), so a custom role is needed
  (`gcp/custom-role-seal.yaml`).

## 4. Comparison

| | Shape (a) AWS | (a) Azure | (a) Google | (c) AWS native | External OpenBao or Vault |
| --- | --- | --- | --- | --- | --- |
| Root of trust | AWS KMS key, wraps OpenBao's barrier key | Key Vault RSA key (Managed HSM optional) | Cloud KMS key (HSM level optional) | AWS KMS key, wraps every data key | the operator's own server and its seal |
| Provider unreachable, OpenBao running | keeps serving (tested for 75 s) | same | same | PUT and GET of uncached objects fail | server down: all encrypted PUT and GET fail |
| Provider unreachable, OpenBao restarts | does not unseal; exits and restarts until the key is reachable (tested) | same | same | not applicable | server sealed (Shamir) until an operator unseals |
| Cloud calls | 1 at init, 1 per unseal | same | same | 1 per PUT, 1 per GET | none |
| Latency added | none on PUT and GET from the cloud; Transit hop to OpenBao | same | same | one cloud round trip per PUT and GET | one TLS hop per PUT and GET |
| Cost shape | key USD 1 per month; a few requests per unseal | software key: no key fee; HSM-protected RSA 2048 USD 1 per key; USD 0.03 per 10,000 operations | software key version about USD 0.06 per month; HSM about USD 1; USD 0.03 per 10,000 | key USD 1 per month plus USD 0.03 per 10,000 requests beyond 20,000 free | the server you already run |
| Post-quantum | wrap is symmetric AES-256 | wrap is RSA-OAEP-256 | symmetric (Google software key) | symmetric AES-256 | AES-256 Transit |

Prices: AWS KMS pricing page, Azure retail prices API (westeurope, USD), Google Cloud KMS
pricing page, all read on 2026-12-12; prices change. Latency was not measured against a real
endpoint; the table states where a call happens, not how long it takes.

### Post-quantum

* **AWS KMS (a), (c):** the key wrapping is symmetric AES-256-GCM inside KMS (AWS documents
  symmetric KMS keys that way; not checked by these tests). A quantum
  computer running Grover's algorithm does not break it in practice at 256 bits, so the
  harvest-now-decrypt-later risk for the wrapped keys is low. The classical part is the
  request authentication (SigV4 with an HMAC key derived from your secret key, so also
  symmetric) and the TLS connection to the endpoint.
* **Azure Key Vault:** the seal wraps with **RSA-OAEP-256**. RSA is broken by a large quantum
  computer (Shor). A recorded copy of the wrapped barrier key plus a future quantum computer
  would recover the barrier key, and with the recorded OpenBao storage, the Transit keys. This
  is the one profile with a real harvest-now-decrypt-later exposure through the wrap itself. A
  larger RSA key does not fix it. Mitigation: an attacker also needs the OpenBao storage, so the
  exposure is the storage copy; protect and rotate it, and prefer a symmetric-wrap provider if
  that exposure matters.
* **Google Cloud KMS:** the seal uses `Encrypt` and `Decrypt` on a symmetric key (Google
  documents software symmetric keys as AES-256-GCM; not checked here), so the same reasoning as
  AWS applies.
* **The TLS hop to the provider** is only hybrid if the endpoint negotiates it. Measured from a
  container with OpenSSL 3.5.4, a read-only handshake without credentials (`tls-groups.sh`,
  2026-12-12, from the test host):

```
host                               default                hybrid-only         classical-only
kms.us-east-1.amazonaws.com        X25519MLKEM768         X25519MLKEM768      X25519
kms.eu-west-1.amazonaws.com        X25519MLKEM768         X25519MLKEM768      X25519
kms-fips.us-east-1.amazonaws.com   X25519MLKEM768         X25519MLKEM768      ECDH P-256
sts.amazonaws.com                  X25519MLKEM768         X25519MLKEM768      ECDH P-256
login.microsoftonline.com          ECDH P-384             refused             ECDH P-256
management.azure.com               ECDH P-521             refused             ECDH P-256
cloudkms.googleapis.com            X25519MLKEM768         X25519MLKEM768      X25519
oauth2.googleapis.com              X25519MLKEM768         X25519MLKEM768      X25519
vault.azure.net                    does not resolve (no vault name)
```

  The AWS and Google endpoints negotiated the hybrid group `X25519MLKEM768` when it was
  offered, and also accept classical groups. `kms-fips.us-east-1.amazonaws.com` negotiated it
  by default too. The Microsoft endpoints negotiated a classical group by default and refused a
  client that offered only the hybrid group. No Key Vault data-plane hostname can be probed
  without an existing vault name (`vault.azure.net` itself does not resolve), so the group for
  `<vault>.vault.azure.net` was not measured.
* **What the clients offer** (`kms-hop-groups.sh`, local OpenSSL `s_server` as the endpoint):
  the OpenBao 2.7.3 awskms seal (the `kms-aws` plugin, Go TLS client) offered `X25519MLKEM768`, `SecP256r1MLKEM768`,
  `SecP384r1MLKEM1024` and `X25519`, and sent a key share for `X25519MLKEM768` and one for
  `X25519`. The RustFS 1.0.7 `aws` backend (rustls) offered `X25519MLKEM768` and `X25519` and
  sent key shares for both.

  Whether a given real provider endpoint ends up on the hybrid group therefore depends on the
  endpoint, as measured above.
* The API request authentication (SigV4, Entra ID tokens, Google service account JWT signed
  with RSA) is classical or symmetric either way.

## 5. Setup, per provider

All profiles are compose overlays under `deploy/encryption/external-kms/`. They use
`${XK_EXT_DIR}` (the absolute path of that directory) and the variables the test scripts write
to `compose.env`; for a real deployment set the variables yourself, as in each `env.example`.
No overlay edits an existing file. Only the standalone combination was run (the files in
`common/` plus one provider overlay); layering a seal overlay on the base `stack.sh` stack was
not tried. One thing to know when you do: the OpenBao image entrypoint already loads every file
in `/openbao/config`, so the overlay mounts `seal.hcl` there, and a command that also passes
`-config=/openbao/config` starts two listeners on port 8200 and the server exits (seen during
this work; the common overlay uses the plain `server` command).

Two rules for every provider:

* Pin `openbao/openbao` by digest to a version you have tested and read its release notes before
  moving to a new minor release (section 3).
* Run OpenBao with `restart: unless-stopped` or the Kubernetes equivalent. With an auto-unseal
  seal, OpenBao exits when it cannot reach the cloud key at start; the restart policy is
  what makes it unseal by itself once the key is reachable again (section 6.1).

### 5.1 AWS

Create first (not done by any script here): one symmetric `ENCRYPT_DECRYPT` KMS key.

* Shape (a): policy `aws/iam-policy-seal.json` (Encrypt, Decrypt, DescribeKey on that key).
  Optional key policy statement: `aws/key-policy-statement-seal.json`.
* Shape (c): policy `aws/iam-policy-rustfs-native.json` (GenerateDataKey, Decrypt, DescribeKey
  on that key; ListKeys on `*` for the start-up health check, which AWS does not allow to be
  scoped to a key).
* Credentials, in order of preference: IAM role for the workload (instance profile, ECS task
  role; on Kubernetes IRSA or EKS Pod Identity, which the AWS SDK chain picks up through the
  web identity token file with no configuration in RustFS or OpenBao); otherwise a shared
  credentials file mounted read-only with mode 600 and `AWS_SHARED_CREDENTIALS_FILE` pointing at
  it. Never `AWS_ACCESS_KEY_ID` in a compose file or an argument.
* Overlays: `aws/docker-compose.seal.real.yml` (OpenBao), `aws/docker-compose.native.real.yml`
  (RustFS direct). Seal stanza: `aws/seal.hcl`, values from the environment.
* A VPC endpoint: set `AWS_KMS_ENDPOINT` for OpenBao; for RustFS `RUSTFS_KMS_AWS_ENDPOINT_URL`
  (https only).

### 5.2 Azure

Create first: one Key Vault (or Managed HSM) and one RSA key of 2048 bits or more.

* Permission: Azure RBAC role "Key Vault Crypto Service Encryption User" scoped to the key
  (`azure/role-assignment.json`), or the same three data actions as a custom role
  (`azure/custom-role-seal.json`), or, on a vault that still uses access policies,
  `azure/access-policy.json` (keys get, wrapKey, unwrapKey). Managed HSM:
  `azure/managed-hsm-role-assignment.json`.
* Credentials, in order of preference: AKS workload identity (federated token file, no secret;
  `VAULT_AZUREKEYVAULT_AUTH_METHOD=workload_identity`, `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`);
  a managed identity on an Azure VM (`managed_identity`, `AZURE_CLIENT_ID`); a certificate
  credential, the PEM mounted read-only with mode 600 and
  `VAULT_AZUREKEYVAULT_CERTIFICATE_PATH` pointing at it. Avoid `client_secret`: it ends up in the
  container environment.
* Overlay: `azure/docker-compose.seal.real.yml`; stanza `azure/seal.hcl`.

### 5.3 Google Cloud

Create first: one key ring and one symmetric key.

* Permission: the custom role in `gcp/custom-role-seal.yaml` (useToEncrypt, useToDecrypt,
  cryptoKeys.get), bound on the crypto key (`gcp/iam-binding.json`), not on the project.
* Credentials, in order of preference: GKE Workload Identity Federation (no key file; application
  default credentials do the rest); a service account on a GCE VM; a service account key file,
  mounted read-only with mode 600, `GOOGLE_APPLICATION_CREDENTIALS` pointing at it.
* Overlay: `gcp/docker-compose.seal.real.yml`; stanza `gcp/seal.hcl`.

### 5.4 An OpenBao or Vault server you already run

Overlays: `external-bao/docker-compose.client-approle.yml` or `...-tokenfile.yml` on top of
`common/docker-compose.rustfs.yml`.

1. On the server: enable `transit/` and a KV v2 mount `secret/` (RustFS keeps a small metadata
   record per key there), create the key (`aes256-gcm96`, not exportable, deletion not allowed),
   write the policy `external-bao/rustfs-policy.hcl` with the key name filled in.
   It grants update on `transit/encrypt/<key>` and `transit/decrypt/<key>`, read on
   `transit/keys/<key>`, create/read/update on the KV metadata record for that key, and list on
   `transit/keys`. It does not grant `datakey`: RustFS 1.0.7 never calls it (section 1), so the
   brief's "encrypt, decrypt, datakey" was reduced to what the server code uses.
2. Auth: AppRole with `token_ttl` of at least 90 s (the 30 s fail-closed window and renewal at
   half the lease make shorter values unusable), the secret id in a file mode 600,
   `RUSTFS_KMS_VAULT_APPROLE_ROLE_ID` and `RUSTFS_KMS_VAULT_APPROLE_SECRET_ID_FILE`. Or a token
   file kept fresh by an agent or sidecar.
3. TLS: the server certificate must carry the name in `RUSTFS_KMS_VAULT_ADDRESS`; give RustFS the
   CA with `RUSTFS_KMS_VAULT_CA_CERT`. Never `RUSTFS_KMS_VAULT_SKIP_TLS_VERIFY`. For mTLS add
   `RUSTFS_KMS_VAULT_CLIENT_CERT` and `..._CLIENT_KEY` (not tested here).
4. Namespace: `RUSTFS_KMS_VAULT_NAMESPACE=<ns>`; policy paths are relative to the namespace.
5. Kubernetes: the Vault Kubernetes auth method is supported directly
   (`RUSTFS_KMS_VAULT_KUBERNETES_ROLE`); not tested here.

## 6. Test results

Where: a Linux host with Docker, one compose project per test, names starting with
`rustfsha-extkms`, CPU and memory limits on every container, AppArmor profile
`rustfs-hardening-default` on RustFS (the stock Docker profile on that host blocks unix
sockets and RustFS exits). Images: `rustfs/rustfs:1.0.7`, `openbao/openbao:2.7.3`, moto (AWS
KMS and IAM emulator), Lowkey Vault 7.3.37 (Azure Key Vault emulator),
`gcp-kms-emulator-dual` 0.12.0 (community Cloud KMS emulator). All credentials were generated
per run into mode 600 files and never printed. The scripts are `scripts/pq/external-kms/*.sh`.

**All results in 6.1 to 6.4 are emulator results.** They show that the configuration is right
and that the failure behavior of RustFS and OpenBao is what is described. They say nothing about
AWS, Azure or Google themselves.

### 6.1 Shape (a), the cloud key seals OpenBao (`aws.sh`, `azure.sh`, `gcp.sh`)

Same battery for the three providers, run against each emulator. Passed: AWS 29 of 29, Azure 27
of 27 (the denied-operation step cannot be run there), Google 28 of 28.

These numbers are from OpenBao 2.7.3 with the `kms-aws`, `kms-azure` and `kms-gcp` plugins
v0.1.1, run on 2026-12-13. The same batteries passed with the same counts on 2.6.6 with the
built-in seals, so moving to 2.7.3 changed no result. What the plugin changes in practice: the
first start of a fresh container pulls the plugin image from `ghcr.io` (a few seconds), and the
log line for a failed seal is now a plugin error ("plugin process exited", then "Error
configuring seal"). The restart-loop behavior with the cloud key unreachable is the same.

| Step | Result (all three providers) |
| --- | --- |
| Init | `bao operator init` with recovery keys; OpenBao unsealed itself without any unseal key in under a second. `bao status` reports the seal type (`awskms`, `azurekeyvault`, `gcpckms`) and recovery keys in use. |
| SSE-S3 round trip | RustFS 1.0.7 with `vault-transit`; objects in a bucket with default encryption round-trip with the same SHA-256. A random marker string is not found in the data volume for encrypted objects and is found for an unencrypted control object. OpenBao's audit log shows `transit/encrypt` and `transit/decrypt` calls. |
| OpenBao restart | Unsealed by itself in 0 to 1 s; objects written before are readable. |
| Cloud key unreachable, OpenBao running | OpenBao stays unsealed. PUT and GET keep working. Still unsealed after 75 s. Log lines about the seal appear (2 in that window) but nothing breaks. |
| Cloud key unreachable, OpenBao restarts | OpenBao does not come up unsealed. With the AWS emulator the process exits with code 1 ("error fetching AWS KMS wrapping key information ... no such host"), and Docker restarts it in a loop. RustFS PUT and GET of encrypted objects fail (PUT returned ServiceUnavailable, GET returned an error), no data returned. |
| Cloud key reachable again | OpenBao unsealed by itself: AWS 2 to 27 s over two runs, Google 13 to 15 s, Azure 0 s after the emulator returned (restart policy `unless-stopped`; Docker's restart delay grows during a long outage, so allow more). RustFS needed no restart and read the old object. |
| Cloud key rotation | AWS: `enable-key-rotation` and `rotate-key-on-demand` accepted; Azure: a second key version created; Google: a second key version created and made primary. OpenBao restarted and unsealed; old and new objects readable. **OpenBao needed nothing after a rotation** in these runs. For Azure the wrapper stores the key version with the wrapped root key (wrapper source) and unwraps with it; for AWS and Google the vendors document that the ciphertext identifies the key version, which the emulators were not used to prove. Old versions must stay enabled until the root key is rewrapped, which these runs did not do (OpenBao has seal rewrap tooling; not tested). The AWS emulator does not model backing key versions, so for AWS this shows the call is accepted and nothing breaks, not that old data stays decryptable. |
| Wrong credential | AWS: a wrong secret key: OpenBao does not unseal, reads fail closed. Azure and Google emulators accept any credential, so a wrong credential is modelled as an unreachable identity endpoint (Azure) and an unusable key file (Google); same result. A working credential restored: unsealed again (AWS 11 s, Azure 1 s). |
| Revoked credential | AWS: the access key deleted in the emulator's IAM, OpenBao does not unseal; a new key issued, unsealed again. Azure and Google: the key (all versions) disabled at the provider, OpenBao does not unseal; enabled again, unsealed. |
| Identity cannot do more than the seal needs | AWS (moto IAM enforcement on): `kms:ScheduleKeyDeletion` and `kms:GenerateDataKey` with the seal identity were refused with AccessDenied. Google: the seal's own permission check (it asks for the key permissions and exits when none is granted) was shown with a stub; Google IAM itself was not enforced. Azure: not testable, Lowkey Vault has no access policies. |

What the emulators could not show, and what was needed to make them work at all:

* **AWS (moto):** IAM enforcement is on (`/moto-api/reset-auth`); unauthenticated and bad-key
  requests are refused with 403. moto does not match a key ARN in a KMS `Resource` element: a
  statement naming the key ARN denied its own allowed actions. The emulator run therefore used
  `Resource: "*"` for the same three actions. The shipped policy names the key ARN, and that
  form is not proven by this run. moto keeps state in memory, so "unreachable" is done by taking
  the container off the network, not by stopping it.
* **Azure (Lowkey Vault):** the seal reached the emulator at `extkms.vault.azure.net:8443` (the
  `AZURE_AD_RESOURCE` setting accepts a host and port; `SSL_CERT_FILE` gives the Go client the
  test CA) and authenticated through the App Service style managed identity endpoint Lowkey
  simulates (`IDENTITY_ENDPOINT`, `IDENTITY_HEADER`). That path never touches Microsoft Entra
  ID, so Entra ID authentication, tenant checks and RBAC are not exercised. The seal's
  `wrapKey` and `unwrapKey` calls omit the key version; the real service resolves that to the
  latest version, Lowkey answers 405 because it reads `wrapkey` as a version. A 60-line shim
  (`azure/keyvault-shim.py`) adds the version; it is part of the test double and has no role in
  production. Lowkey also needs the key to carry the `encrypt` and `decrypt` operations in
  addition to `wrapKey` and `unwrapKey`, which real Key Vault does not.
* **Google (community emulator):** the seal has no endpoint setting (`gcpckms` takes project,
  region, key ring, crypto key and credentials only), and the client ignored
  `GOOGLE_CLOUD_UNIVERSE_DOMAIN` here. The only way to point it at an emulator is DNS and
  certificate trust: inside the test network the name `cloudkms.googleapis.com` resolves to a
  TLS-terminating HAProxy in front of the plain-gRPC emulator, and the test CA is trusted through
  `SSL_CERT_FILE`. The seal also calls `google.iam.v1.IAMPolicy/TestIamPermissions`, which the
  emulator does not serve, so a 40-line stub (`gcp/iam_stub.py`) answers it from a file. A first
  attempt, with that front down, made the seal connect to the real Google endpoint with a fake
  key and receive "Unauthenticated"; nothing was sent that could authenticate, but it shows why
  the front must be up before OpenBao starts (the compose file makes OpenBao wait for it).

### 6.2 Shape (c), RustFS calls AWS KMS directly (`aws-native.sh`, emulator)

Passed 17 of 17.

* RustFS started with `RUSTFS_KMS_BACKEND=aws` and an identity holding `GenerateDataKey`,
  `Decrypt`, `DescribeKey` and `ListKeys`; the start-up `ListKeys` check passed. `kms:ScheduleKeyDeletion`
  was refused for that identity.
* SSE-S3 round trip works; marker test as above.
* KMS endpoint unreachable: an object not read before cannot be read, an object read once
  just before the outage also cannot be read (the 1.0.7 server keeps no data key), PUT of an
  encrypted object is refused. When the endpoint is back, reads work again with no RustFS restart.
* Key rotation: old objects stay readable, new ones round-trip, with no action in RustFS.
* Key disabled: GET fails (the emulator implements it; real AWS refuses `Decrypt` too, see
  section 1).
* Revoked access key: GET and PUT fail. **A replaced credentials file is not picked up by the
  running server** (the SDK caches static profile credentials); RustFS must be restarted. With
  an instance, task or web identity role the SDK refreshes credentials itself.
* A wrong secret key at start: RustFS exits with "Failed to start KMS"; it does not serve
  encrypted data.

### 6.3 TLS to the provider

See section 4 for the measured groups of the real public endpoints, and what the two RustFS
and OpenBao clients offer. This part was tested against real endpoints but with no credentials
and no request after the handshake.

### 6.4 An OpenBao or Vault server you already run (`external-bao.sh`, local server)

Passed 37 of 37. The "existing server" is a separate OpenBao 2.7.3 compose project with its own
CA, Shamir seal and a TLS listener, reached over a shared network under the name
`vault.external.test`; RustFS runs in a second compose project.

* **TLS with CA verification.** RustFS verified the server certificate against the CA given in
  `RUSTFS_KMS_VAULT_CA_CERT`. With a different CA, or with an address whose name is not in the
  certificate, RustFS exited with "Failed to start KMS" and served nothing encrypted. With the
  right CA and name it worked again.
* **Round trip.** SSE-S3 objects round-trip; the server's audit log shows the `transit/encrypt` and
  `transit/decrypt` requests.
* **Least privilege, proven by denied operations.** Logged in as the RustFS role, the token could
  encrypt with the one key, read it and list the mount. It was refused ("permission denied") for:
  rotate the key, create another key, change key config, delete the key, export key material,
  the `datakey` endpoint, encrypt with another key, read another KV path, write a policy, and
  list auth methods. The policy is `external-bao/rustfs-policy.hcl`.
* **Renewal.** With `token_ttl` 90 s and `token_max_ttl` 180 s, PUT and GET worked at 0, 100, 200
  and 290 s. The server saw 14 token renewal requests and 3 AppRole logins (one by the test
  itself, one at start, one after the token reached its max TTL). A first attempt with a 30 s TTL
  made RustFS exit at start: "Vault token is within 30s of expiry and has not been refreshed;
  refusing to use it". Use a TTL of at least 90 s.
* **Token file.** With a non-renewable token of 60 s in `RUSTFS_KMS_VAULT_TOKEN_FILE`, RustFS
  worked, then failed closed after the token expired. A new token written to the file was
  picked up after 3 s without a restart.
* **Server sealed, stopped, restarted.** After a restart the Shamir-sealed server refused
  everything and RustFS failed closed (GET error, PUT 503). After the operator unsealed it, reads
  worked again 45 s later without restarting RustFS (RustFS backs off between retries). The same
  after stopping and starting the server container.
* **Namespace.** OpenBao 2.7.3 accepted `bao namespace create team-a`; Transit, KV, policy and
  AppRole inside the namespace worked with `RUSTFS_KMS_VAULT_NAMESPACE=team-a`; a round trip
  passed and the encrypt requests appear in the namespace's audit trail. Vault Enterprise
  namespaces were not tested.

## 7. Real accounts: what exists here, and the scripts

Checked without running any cloud command and without reading any credential value:

| | This Mac | The test host |
| --- | --- | --- |
| `aws` CLI present | yes | no |
| `az` CLI present | yes | no |
| `gcloud` CLI present | yes | no |
| AWS credentials file configured | yes | no |
| Azure CLI profile present | yes | no |
| Google credentials (user or application default) present | yes | no |
| Cloud variables in the environment (`AWS_*`, `AZURE_*`, `GOOGLE_*`) | no | no |

Nothing was used. No cloud resource was created and no cloud credential was read, copied or
run. Because of that, **no result in this document is a real-account result.**

Ready-to-run scripts, one per provider, each creating nothing in the cloud:

| Script | Needs | The one resource to create first | Expected monthly cost |
| --- | --- | --- | --- |
| `real-aws.sh` | key id, region, credentials file | one symmetric KMS key | USD 1 (key, prorated hourly); a few requests, inside the 20,000 monthly free requests |
| `real-azure.sh` | vault name, key name, tenant, client id, certificate file | one RSA key in a vault | software key in a Standard vault: no key fee, USD 0.03 per 10,000 operations; HSM-protected RSA 2048 in Premium: USD 1; Managed HSM pool: USD 3.20 per hour |
| `real-gcp.sh` | project, location, key ring, crypto key, key file | one symmetric key | USD 0.06 (software), about USD 1 (HSM); USD 0.03 per 10,000 operations |

Each script refuses to run if the credential file is readable by others, supports
`REAL_DRY_RUN=1` (validates the compose files, starts nothing, contacts no one; run for all three
during this work), and runs the same steps against the real key as the emulator battery:
init and auto-unseal, Transit and an SSE-S3 round trip, a restart that unseals by itself, and a
key name that does not exist failing closed. `real-aws.sh` with `REAL_AWS_NATIVE=1` also tests
shape (c). They do not test revocation or rotation, which would change the account. Cloud-side
effects are `DescribeKey`/`GetKey`-style reads and a handful of Encrypt and Decrypt calls, which
appear in the provider's audit log and bill (fractions of a cent).

## 8. Not tested

* Any real AWS, Azure or Google account (section 7). In particular: real key rotation with
  backing key versions, real IAM or RBAC denial, the key-ARN form of the AWS policy, Microsoft
  Entra ID authentication, certificate and workload identity credentials, IRSA, GKE Workload
  Identity, managed identity on a VM, a private endpoint or VPC endpoint.
* The latency a cloud call adds. Not measured.
* Managed HSM variants (CloudHSM key store, Azure Managed HSM, Google HSM level): documented only.
* OpenBao 2.7 or later with the seal plugins (section 3).
* The seal profiles layered onto `stack.sh`'s HAProxy stacks, and three-node OpenBao with a cloud
  seal. Only the single-node standalone combination was run.
* mTLS to the server, the Kubernetes auth method, RustFS in distributed mode with these backends.
* A recorded harvest-now-decrypt-later scenario: the PQ statements are reasoning from the
  algorithms, not an experiment.

