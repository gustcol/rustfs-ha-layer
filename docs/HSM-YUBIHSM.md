# OpenBao sealed by a YubiHSM 2, with RustFS SSE on top

Status: the harness ran against a real YubiHSM 2 (firmware 2.4.1) through a relay, and against
SoftHSM2 in the same image. 27 of 27 checks passed on the device. Numbers and differences are in
"Device result" below.

OpenBao version: this harness is pinned to the OpenBao HSM image 2.6.6 (`OPENBAO_HSM_IMAGE` in
`deploy/encryption/.env.example`). From OpenBao 2.7 the PKCS#11 seal is an external plugin
(`kms-pkcs11`); the encrypted stack uses it that way, see [ENCRYPTION.md](ENCRYPTION.md) sections
6.2 and 6.3. Moving this harness to 2.7 needs the same plugin setup.

## What this tests

RustFS generates a data key for every object and has OpenBao Transit wrap it. OpenBao keeps its
own barrier key encrypted in storage, and with the PKCS#11 seal that key is wrapped by a key that
lives in an HSM. So the root of the hierarchy is the HSM key: without the device, a restarted
OpenBao cannot unseal and the Transit key is unreachable.

```
object --(data key)--> RustFS --wrap--> OpenBao Transit key --(barrier key)--> PKCS#11 seal key in the HSM
```

The HSM is on the unseal path only. Transit calls and S3 requests do not touch it. The harness
checks that with the device's audit-log counter, which must not move during a few hundred Transit
and S3 operations.

## What the YubiHSM 2 can and cannot do here

- Firmware 2.4.1 offers RSA (2048, 3072, 4096), elliptic curves, HMAC and AES in the Yubico CCM
  wrap format. It has no AES-GCM, no ML-KEM and no ML-DSA.
- The OpenBao PKCS#11 seal supports two mechanisms: `AES_GCM` and `RSA_PKCS_OAEP`. On this device
  only the second one works. The PKCS#11 module lists `RSA-PKCS-OAEP` for 2048 and 4096 bit keys
  and no GCM mechanism.
- The barrier key is therefore wrapped with RSA-OAEP. RSA is not post-quantum. An attacker who
  records the encrypted storage today and has a quantum computer later could unwrap the barrier
  key, but only if they also get the stored wrapped key, which does not leave the device in the
  clear. The HSM protects against theft of the storage and of the host. It does not make the root of
  the hierarchy quantum-resistant, and this document does not claim it does.
- The data path is a separate matter: the RustFS data keys are AES-256 and the Transit key is
  `aes256-gcm96`. Those are symmetric and are not what a quantum computer breaks first.

## Layout

| File | Purpose |
|---|---|
| `fetch-source.sh` | Downloads the yubihsm-shell source release, checks the OpenPGP signature against Yubico's published release keys and the pinned SHA-256. |
| `Dockerfile` | Multi-stage build: the PKCS#11 module and the shell are built from that source on Alpine and copied into the standard OpenBao 2.7 image. Nothing from the host is mounted. |
| `docker-compose.yml` | OpenBao, one RustFS node, and a relay that is in its own profile. Own project, own bridge, loopback ports only, CPU and memory limits. |
| `run.sh` | The test driver. Modes: `softhsm`, `probe`, `yubihsm`, `clean`. |
| `lib.sh` | Small helpers. |

### Build

```
./fetch-source.sh
docker build -t rustfsha-hsm-openbao:local .
```

The base image is the standard `openbao/openbao:2.7.3`, pinned by digest in the Dockerfile
(`OPENBAO_IMAGE` build argument). The OpenBao HSM distribution is discontinued and from 2.7 the
`pkcs11` seal is no longer built in: it is the `kms-pkcs11` plugin. `run.sh` declares it in the
server configuration by OCI image, pinned by digest (`PKCS11_PLUGIN_IMAGE`), and OpenBao pulls it
into a volume at the first start, so the OpenBao container needs egress to `ghcr.io` once. The
plugin is a glibc binary and runs on the Alpine image through `gcompat`, which the image
includes. The plugin starts as its own process; the module settings reach it through the
`env` list of the `plugin` stanza (`LD_PRELOAD` for the stack shim, `LD_LIBRARY_PATH`, and the
two module configuration paths). The container runs under the confined AppArmor profile
(`HSM_APPARMOR_PROFILE`, default `rustfs-hardening-default`), because the plugin talks to OpenBao
over a unix socket and the stock profile can block that on some hosts.

Two build-only patches are applied to Yubico's source, and both are in the Dockerfile where you
can read them. The project adds `-pie` to its shared-library link flags, which fails on musl, so
that line is removed. GCC 15 also rejects string initializers in the project's own test sources,
so that one warning is not an error. The tests are not installed.

### Why a relay

The connector listens on loopback only, and it should stay that way. A container on a bridge
network cannot reach the host's loopback. The relay is a `socat` container with host networking.
It listens on the gateway address of this project's own bridge and forwards to the connector. The
connector configuration does not change, nothing else can reach the relay, and stopping the relay
is also how the harness simulates an unreachable device. It runs only while a test needs the device.

## Preparing the device (owner, once)

Use an authentication key that exists only for this test. It sees one domain and can do only what
the test needs. Pick a domain that holds no other objects and ids that are free, and check with
`list objects 0` in your own admin session first.

Type the commands in the interactive shell so the new password is read from the prompt and does
not appear in a process list:

```
yubihsm-shell -C http://127.0.0.1:12345
connect
session open <your admin key id>
put authkey 0 <new key id> rustfsha-test-authkey <domain> \
  generate-asymmetric-key,delete-asymmetric-key,decrypt-oaep \
  decrypt-oaep -
list objects 0
session close 0
```

- `-` as the last argument makes the shell ask for the password. Use a random one of 32 characters
  or more and save it in a file with mode 600.
- Capabilities of the key itself: create and delete asymmetric keys, and `decrypt-oaep`. The
  delegated capabilities (second list) limit what keys created through it can be allowed to do.
  Check the names with `help` in your shell before running this, since they come from the Yubico
  documentation and not from the firmware.
- There is no capability to delete authentication keys, to export, to wrap or to change options.
  Deleting this authentication key afterwards is the owner's step.

Also check the audit log before the run. The device keeps 62 entries. The test adds a few dozen,
which wraps the buffer and overwrites older entries. If the device is set to refuse operations
when the log is full (`force-audit`), a full log blocks every user of the device. Save the log
and move the log index first (`get-logs`, `set-log-index`), and read `force-audit` with
`get-option`.

## Running

```
./run.sh softhsm                                # dry run, no hardware
./run.sh probe                                  # relay up, pkcs11-tool -L without login, relay down
./run.sh yubihsm --pw-file <file> --auth-id <4 hex digits> --domain <n> \
                 --key-id <4 hex digits> [--key-id2 <4 hex digits>]
./run.sh clean --pw-file ... (same options)     # remove test objects and the project
```

`run.sh` stops with exit code 3 when the device audit log reaches 50 entries, so the owner can
save and advance it. Results land in `run-<mode>/results/` under the work directory.

The tests:

1. OpenBao initializes with the seal key in the device, unseals itself, and unseals again after
   five restarts (time recorded).
2. RustFS SSE-S3 through that OpenBao: round trips of 1 MiB and 20 MiB (multipart) objects,
   response header, and a plaintext marker that must not appear in the encrypted bucket's files.
3. Device unreachable (relay stopped, or the token directory moved for SoftHSM2): an unsealed
   OpenBao keeps working; a restarted OpenBao cannot unseal; what RustFS answers meanwhile;
   recovery when the device is back.
4. Seal key rotation as a seal migration from the first key to a second one, then deletion of the
   old key and a restart, to show the old key no longer matters. This takes two migrations, see
   the findings below.
5. Latency of Transit encrypt and decrypt, S3 PUT and GET, and the audit-log counter before and
   after.
6. The session number the device hands to a new session, before OpenBao starts, while it runs,
   and after it stops. The device gives out the lowest free number, so this shows how many
   sessions OpenBao holds.
7. Deletion of every object the test created, confirmed by listing, then removal of the relay,
   containers, volumes and network.

All device objects are in the test domain and carry the label prefix `rustfsha-test-`.

## SoftHSM2 dry run: what it showed

- The seal key pair, OpenBao init and auto-unseal work with `RSA_PKCS_OAEP`, and a restart
  unseals in about 130 ms.
- SoftHSM2 implements RSA-OAEP with SHA-1 only. OpenBao defaults to SHA-256 and fails at
  `DecryptInit` with `CKR_ARGUMENTS_BAD`. The dry run sets `rsa_oaep_hash = "sha1"`. The device
  run keeps SHA-256, which the YubiHSM 2 lists (`rsa-oaep-sha256`).
- RustFS refuses a plain-HTTP Vault Transit address outside development mode ("Vault Transit
  requires HTTPS"). The harness gives OpenBao a TLS listener with a throwaway CA.
- OpenBao cannot load two `pkcs11` seal blocks in one process: starting with the old seal marked
  `disabled` and a new `pkcs11` seal for a second key fails with
  `CKR_CRYPTOKI_ALREADY_INITIALIZED`. The documented auto-unseal to auto-unseal migration
  therefore does not work between two keys of the same PKCS#11 module. The harness goes through
  Shamir instead: migration 1 (old device key to Shamir, with the old seal marked `disabled` and
  the recovery key supplied with `-migrate`), then migration 2 (Shamir to the new device key).
  Both need the device to be reachable. Whether the YubiHSM 2 module behaves the same is the
  open question for the device run.
- The module needs a PKCS#11 PIN as an argument for `pkcs11-tool`, which would put it in a
  process list, so the device run uses `yubihsm-shell` with a password file instead. The SoftHSM2
  run puts its random throwaway PIN in the arguments of a container that lives for seconds.

## Re-validation on OpenBao 2.7.3 (software token only)

The harness moved from the discontinued OpenBao 2.6.6 HSM build to the standard OpenBao 2.7.3
image with the `kms-pkcs11` plugin v0.2.1 (see Build). Run on 2026-12-13 against SoftHSM2
(`run.sh softhsm`): 26 of 26 checks passed. Restart to unsealed, median 268 ms (five restarts:
608, 268, 249, 251, 369 ms; the 2.6.6 dry run gave 230 ms, the plugin adds a process start).
Transit encrypt mean 5.93 ms, decrypt mean 6.29 ms. Both seal migrations through Shamir worked
(137 ms and 175 ms), the new key unsealed alone (376 ms), and OpenBao still unsealed with the old
key deleted (363 ms). The host was under heavy load from other jobs, so latencies are noisy.

One behavior differs from 2.6.6 and the harness now measures it. After the device comes back and
OpenBao unseals, the first successful encrypted read through RustFS took 2.4 s in one run and
18.6 s in another, where the 2.6.6 run read at once after a 3 s wait. The health endpoint of
OpenBao answered 200 within 15 to 230 ms of the unseal, so the delay is on the RustFS side,
which retries its Vault connection with a back-off. `run.sh` now polls for up to 60 s and reports
the wait, instead of failing after a fixed 3 s.

**The YubiHSM device was not rerun on 2.7.3.** The device is attached to the server that ran the
first device test and its connector answers (`run.sh probe` lists the token, serial number and
firmware 2.41, and the audit log counter reads 0 of 62), but the limited authentication key of
the first run was deleted afterwards, as designed, and creating a new one is the owner's step
(see Preparing the device). So the device numbers below are from OpenBao 2.6.6 (HSM build).

What was checked without the device, to cover the one part that changed: the YubiHSM module
runs inside the plugin process now, not inside OpenBao. The module needs more than 256 KiB of
stack in `C_Initialize`, and the plugin, a glibc binary running on Alpine through `gcompat`, has
the same musl thread limit. Two throwaway runs with the module configured and its connector
address unreachable (nothing reaches the device): with the stack shim passed through the `env`
list of the `plugin` stanza the module initializes and OpenBao reports a clean error ("no
matching token"); with the shim removed the plugin process exits with status 2 and OpenBao
reports "rpc error: code = Unavailable ... EOF". So the shim is still required and the `env`
list does carry it into the plugin.

## Device result

One run, YubiHSM 2 firmware 2.4.1, PKCS#11 module 2.6.0 built from source, OpenBao 2.6.6 (HSM
build, no longer produced), RustFS 1.0.7. The test authentication key saw one domain and could only create and delete
asymmetric keys and use them for OAEP decryption. It could not see any other object on the device.
Seal mechanism `RSA_PKCS_OAEP` with SHA-256, RSA-2048 key, non-exportable.

| Test | Result |
|---|---|
| 1. Init with the seal key in the device, auto-unseal | passed. Five restarts to unsealed: 401, 394, 413, 458, 403 ms (median 403 ms). SoftHSM2 median in the dry run: 230 ms. |
| 2. RustFS SSE-S3 through that OpenBao | passed. 1 MiB and 20 MiB (multipart) round trips identical, header `AES256`, no plaintext marker in the encrypted bucket's files. |
| 3. Device unreachable | OpenBao already unsealed: PUT and GET with SSE keep working. OpenBao restarted without the device: it exits (`failed to find token with label: YubiHSM`). Meanwhile RustFS answers `ServiceUnavailable` for encrypted objects, serves unencrypted ones, and accepts writes to the unencrypted bucket. The result of the PUT to the encrypted bucket during the outage was cut off in the log (only the progress lines survived), so it is not reported. After the device is back OpenBao unseals (388 ms), the data is intact and RustFS reads again without a restart. |
| 4. Seal key rotation | two migrations through Shamir, both worked: device key to Shamir 864 ms, Shamir to the second device key 1152 ms. Then auto-unseal with the new key only (419 ms). After deleting the old key from the device, OpenBao still auto-unsealed (673 ms) and the data was intact. |
| 5. Latency | Transit encrypt mean 5.31 ms (p95 6.11), decrypt mean 5.34 ms (p95 6.25). SoftHSM2 run: 5.03 and 5.04 ms. S3 GET 1 MiB mean 8.4 ms (SoftHSM2 run 7.6 ms). S3 PUT 1 MiB mean 173 ms, p50 84 ms (SoftHSM2 run 47 ms); the host was heavily loaded and the p95 is noisy. |
| 6. Sessions | The session number a new session received was 0 before the run, after init, after 40 s idle with OpenBao unsealed, and after OpenBao stopped. OpenBao does not hold a device session while it runs: it logs in to unseal and closes the session. |
| 7. Removal | Both key pairs were deleted with the limited key. Listing afterwards showed the same two objects as before the run. |

What this shows about the data path: Transit and S3 timings are the same on the device as on
SoftHSM2 (5.3 ms against 5.0 ms), the device was unreachable while OpenBao kept serving, and no
device session was open while OpenBao ran. The device's audit-log counter stayed at 0 of 62 for the
whole run, including the unseals, so it could not serve as the measurement the harness meant it to
be; the three observations above are the evidence.

### What the real device does differently from SoftHSM2

- Unseal takes about 400 ms instead of about 230 ms, which is the connector round trip and the RSA
  operation on the device.
- RSA-OAEP with SHA-256 works. SoftHSM2 needed SHA-1.
- The YubiHSM PKCS#11 module crashes OpenBao on musl. `C_Initialize` needs more than 256 KiB of stack
  and musl gives new threads 128 KiB. It works at 1 MiB. The image therefore preloads
  `stackshim.so`, which raises the default thread stack to 8 MiB for the OpenBao process. Without
  it OpenBao dies with SIGSEGV in `C_Initialize`.
- libyubihsm loads its HTTP backend with `dlopen`, so `LD_LIBRARY_PATH` must contain the library
  directory.
- A key made with `yubihsm-shell` is one object on the device. The module presents it as a private
  and a public key object.
- Two migrations through Shamir also worked with the device module, so the
  `CKR_CRYPTOKI_ALREADY_INITIALIZED` limit seen with SoftHSM2 applies to the device as well and the
  workaround is the same.

### What could not be done or was not measured

- Whether the device keeps the barrier key's RSA key safe against extraction was not tested. The
  key was created without export capability and nothing in the run tried to export it.
- The audit-log counter did not move at all, so the harness cannot use it to prove that nothing
  reached the device during Transit calls. The inference above rests on timings and the outage test.
- The run used one device and one test authentication key. Behavior with other users of the device
  holding many sessions at the same time was not tested.
