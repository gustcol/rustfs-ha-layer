# Integration checks

The integration jobs of CI (`Integration (distributed)`, `(quickstart)`, `(hardened)`, `(encryption)`, `(backup)`,
`(preflight)`, `(consumer)`, `(twosite)`, `(extkms)`, `(hsm)` and `(kmsha)`, plus `Kubernetes (kind)`) are one script, `integration.sh MODE`. You can run the same script, with the same
images and environment, on a Docker host before you push.

**Run it before you push changes that touch `deploy/`, `scripts/` or `tools/ci/`.**

```sh
tools/ci/run-local.sh all                 # every job, one after the other
tools/ci/run-local.sh backup              # one job
CI_REMOTE=myhost tools/ci/run-local.sh all
```

With `CI_REMOTE=host` the tree is copied with rsync to a scratch directory on that host over ssh
(tracked files and new files that are not ignored), the job runs there, the log is fetched into
`${TMPDIR:-/tmp}/rustfsha-ci-logs/` and the scratch directory is removed. Without it the job runs
on the machine you are on, which needs Docker. Stacks are named `rustfsha-ci-<random>-*`, so a
stack someone else runs on the same host is not touched. Run one `run-local.sh` per host at a
time: the stacks use fixed local ports.

The last line of every job is the result:

```
PASS integration backup in 221s
FAIL integration encryption: step 'encrypted multipart, range and copy round trip' (status 1) after 131s
```

On failure the job also prints the last 20 to 30 log lines of each container. Nothing follows
logs (`tail -f`), and each suite stays bounded.

## Jobs

| Mode | What it checks |
| --- | --- |
| `distributed` | 4 RustFS nodes behind HAProxy, all four up, S3 smoke test |
| `quickstart` | The commands of the Quick start section of `README.md`, run as written |
| `hardened` | the same stack with `deploy/hardening`: non-root, read-only root, credentials as files |
| `encryption` | `deploy/encryption` with hybrid post-quantum TLS and SSE-S3 (OpenBao Transit): multipart, range and copy on encrypted objects |
| `backup` | small and self-contained (`backup-ci.sh`): seed about 150 objects, full backup, incremental, the delete guard (refused with exit 3, applied with `ALLOW_MASS_DELETE=1`), restore into an empty server, point-in-time restore. Every restore is checked by an independent client (own SigV4 code) that lists, downloads and hashes each object against the manifest |
| `preflight` | `scripts/preflight/tests/run.sh`: 90 checks of `preflight.sh` (ownership as uid 10001, space, inodes, fsync, xattrs, symlinks, ports, output formats) and `gate.sh` in front of the distributed stack (a wrong data directory stops it, a right one starts it, put and get work). About 12 to 20 minutes |
| `consumer` | the `policycheck` unit tests (22), then a single-node consumer stack and `scripts/consumer/init-tests.sh`: three init runs, convergence from a wider policy, refusal of public bucket policies, a passing run again. About 3 minutes |
| `twosite` | `deploy/two-site` on one host: `deploy.sh up` (certificates, both sites with TLS, relays), `t1_setup.sh a2b` (replication user, target, rule, target check) and one object that must arrive on site B. `tools/ci/twosite-ssh` stands in for ssh and gives each site its own home directory. About 30 seconds |
| `extkms` | `scripts/pq/aws-kms-emulator.sh`: RustFS with `RUSTFS_KMS_BACKEND=aws` against the moto emulator, SSE-S3 round trip, KMS calls seen by the emulator, an unread object fails closed with the emulator stopped. About 2 minutes |
| `extkms-full` | the full battery of `scripts/pq/external-kms/aws-native.sh` (17 checks). Weekly and on request: `.github/workflows/kms-batteries.yml`. About 15 minutes. The Azure, Google and external-bao batteries and the `real-*` ones are not run in CI, the reasons are in that workflow file |
| `hsm` | `scripts/pq/hsm-seal.sh`: OpenBao sealed by a PKCS#11 token (SoftHSM2): initializes without unseal keys, unseals itself after a restart, stays down with the token missing or the PIN wrong, unseals again with the token back. This tests the seal mechanics, not hardware. The YubiHSM profile needs a device and is not run. About 2 minutes |
| `kmsha` | the encryption stack with the three-node KMS (`ENC_KMS_HA=1`): the encrypted round trip of the `encryption` job, then `scripts/pq/kms-ha.sh baseline leader` (raft leader killed under load, new leader, client gap under 60 s, node rejoins). `KMSHA_SCENARIOS` adds more. If the first `stack.sh up` fails, it runs once more, as the docs describe. About 8 to 14 minutes |
| `kubernetes` | `k8s-kind.sh`: a kind cluster (one control plane, four workers, node image pinned by digest in `tools/lint/versions.conf`), the Helm chart with `helm/ci/default.yaml` and `helm/ci/kind.yaml`, four pods Ready on four nodes, `helm test`, the pod security settings, an S3 round trip from a pod through the Service (`s3-smoke.sh` and a 20 MiB multipart upload with the AWS CLI), then one RustFS pod deleted under load: no more than `K8S_MAX_GAP` seconds (60) without a good answer and none failing at the end. Needs Docker, kind, kubectl and Helm on PATH; `install-kind.sh` installs kind and kubectl at the pinned versions after checking their SHA-256. About 4 to 8 minutes |
| `backup-large` | the same sequence with `OBJECTS` (default 5000) objects and the full-size large objects. Weekly and on request: `.github/workflows/backup-drill.yml` |

The exploratory drill steps (consistency under concurrent writes, cold copy, failure injection)
are not part of CI. Run them by hand from `scripts/backup/drill/`.

## Variables

| Variable | Meaning |
| --- | --- |
| `CI_REMOTE` | ssh host for `run-local.sh` |
| `CI_PREFIX` | prefix of projects, containers, volumes and networks (default `rustfsha-ci`; `run-local.sh` adds a random suffix) |
| `CI_APPARMOR_PROFILE` | name of a loaded AppArmor profile for the RustFS containers. Empty on GitHub runners. Set it on hosts where the stock profile blocks unix sockets. Never `unconfined` |
| `CI_NET_PREFIX` | for example `10.251`: each stack gets its own `/24` (`.41` to `.44`). For hosts whose default Docker address pools are used up. Empty on GitHub runners |
| `CI_FAULT=1` | break one check on purpose (also in `kubernetes`: no pause allowed in the load check). The job must then end in FAIL; this is how to check that a failing check still fails the job |
| `K8S_NODE_STATE_DIR` | `kubernetes` job on a host whose Docker storage is on ZFS: a host directory for the nodes' container and volume state (the kubelet cannot start without it). Empty on GitHub runners |
| `K8S_MAX_GAP`, `K8S_LOAD_SECONDS` | `kubernetes` job: longest allowed pause in seconds while a pod is down (60), and how long the load client runs (120) |
| `CI_TIMEOUT` | seconds per job in `run-local.sh` (default 1500) |
| `KEEP=1` | leave the stack running after the job |
| `OBJECTS` | number of small objects in the backup case |
| `CI_PASS` | names of more variables `run-local.sh` forwards to the host (`TWOSITE_S3_PORT`, `TWOSITE_RELAY_PORT_A`, `TWOSITE_RELAY_PORT_B` when the default ports are taken; `EXTKMS_SCRIPTS`; `KMSHA_SCENARIOS`) |

## Notes on how it works

- Scripts that write state (certificates, `.env` files, the drill's compose project) run on a
  copy of the tree in a temporary directory. The copy is where the AppArmor profile, the network,
  the project names and the HAProxy file limit are applied, so the files under `deploy/` and
  `scripts/` are never edited here.
- The modes of the second group (`preflight` to `kmsha`) are in `extra-modes.sh`, which
  `integration.sh` sources.
- `tools/check-dependabot.sh` (part of the lint job) fails when a directory with a Dockerfile, an
  image or an npm manifest is missing from `.github/dependabot.yml`.

## Pins that Dependabot cannot read

Dependabot's docker ecosystem reads `image:` values that are a plain reference. Values written as
`${NAME:-repo:tag@sha256:...}` (the consumer profile, the external KMS and two-site compose files,
`scripts/consumer/lib.sh`, `scripts/pq/*`, `tools/lint/versions.conf`, the `Makefile`) are not
parsed. Bump those by hand together with the digest, and run the matching job here.
- Cleanup runs in an `EXIT` trap, in a subshell, with everything it needs in global variables. A
  `local` variable of the mode function is unset when the trap runs, and with `set -u` that used to
  turn a passing job into exit status 1.
- `CI_FAULT=1` for `encryption` expects a wrong encryption header; for `backup` it overwrites one
  object on the backup target before the independent check.
