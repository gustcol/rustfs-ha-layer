# Container hardening profile

This document describes a hardening profile for the container layer of the HA deployment
(HAProxy in front of RustFS 1.0.7, official upstream image), what each control prevents, how it
is set in Compose and in Helm, and the test that shows it works. Every statement about behavior
below comes from a test that was run for this work. Where something was not tested, the text says so.

The profile is applied as Compose override files. No existing file of the layer is edited.
Changes that existing files should take are listed as patches in
`deploy/hardening/proposed/` and described in the last section.

Contents: [Findings](#findings-that-shaped-the-profile), [Threat model](#threat-model),
[Controls](#controls), [Writable paths](#writable-paths), [Host differences](#differences-between-the-two-test-hosts),
[Test results](#test-results), [Performance](#performance-cost), [Supply chain](#supply-chain),
[Not covered](#what-is-not-covered), [Known findings and accepted risks](#known-findings-and-accepted-risks),
[How to run](#how-to-run-the-scripts), [Proposed changes](#proposed-changes-to-existing-files).

## Findings that shaped the profile

1. **The nodes did not need root.** The distributed stack as first tested set `user: root` and started the node with
   `mkdir -p /data/rustfs0 ... && exec /entrypoint.sh rustfs` (the base stacks in `deploy/compose` have since dropped both; the
   reasoning below is why that works and what remains). The official image runs as
   `rustfs` (uid 10001) and owns `/data` (mode 0750). `scripts/hardening/ownership-experiment.sh`
   shows what decides whether uid 10001 can write:

   | Case | Mount point owner | Result as uid 10001 |
   |------|-------------------|---------------------|
   | Fresh named volume at `/data` (distributed layout) | 10001 | works |
   | Fresh named volume at `/data/rustfs0` (single-node layout) | root | `Permission denied` |
   | Bind mount of a host directory at `/data` | host user | `Permission denied` |

   Docker copies the image directory's owner into a new, empty named volume, so the distributed
   layout works without root. The single-node layout mounts four volumes below `/data`, whose
   mount points do not exist in the image, so they start root-owned. That layout's base file
   already has a root helper container that runs `chown -R` on every start, which is the right
   idea but runs unpinned `alpine` with all capabilities and a recursive chown every time.
   The one case where root was really needed is a stack that already ran as root: its files are root-owned,
   and 10001 cannot write them. The profile handles all three with a one-shot init container
   (see control 1).

2. **The unhardened AppArmor-default stack cannot start at all on one of the two hosts.** On the
   kernel 7.0 host the Docker 26 `docker-default` AppArmor profile denies creating a unix
   socket, and RustFS exits with `failed to create UnixStream: Permission denied`. That is why
   other RustFS stacks on that host run with `apparmor=unconfined`. The profile keeps AppArmor
   enforcing, using the stock profile plus one rule. See [host differences](#differences-between-the-two-test-hosts).

3. **RustFS as PID 1 does not reap child processes.** An exec'd shell that leaves background
   children behind left 998 zombies in the container, which used up `pids_limit` until the
   container was recreated and made `docker exec` fail. HAProxy's master process reaps its children. The
   RustFS nodes therefore run with `init: true` (control 4).

4. **Docker's default open-files limit can switch off a RustFS feature.** RustFS disables its
   descriptor cache when the soft `nofile` limit is below 16384 (`crates/ecstore/src/disk/local.rs`,
   `MIN_SOFT_NOFILE`). One of the two hosts has a Docker default of 1024. The profile sets 65536.

5. **Compose bind-mounts file secrets with the host file's permissions.** `uid`, `gid` and `mode` in
   the `secrets:` long syntax are ignored (Compose 2.26.1 prints a warning, 5.8.0 says nothing, and the file
   keeps its host owner and mode in both). A 0600 file owned by the operator is unreadable for uid 10001
   inside the container. The profile keeps the secret files in a 0700 directory with mode 0644 files.

## Threat model

The layer's containers terminate S3 traffic (HAProxy) and store data (RustFS). The profile assumes
the attacker already has one of these footholds and wants to go further:

| Foothold | Goal | What limits it |
|----------|------|----------------|
| Remote code execution in RustFS (a bug in request handling, a malicious object, a bad dependency) | Persist, tamper with the binary, pivot to the host or to other containers, read credentials | Non-root user, read-only root, no capabilities, no new privileges, seccomp and AppArmor, internal network, no credentials in the environment |
| Remote code execution in HAProxy | Same, plus reach the node network | Same controls; HAProxy has no credentials for RustFS |
| A client on the host (another local user or container) | Reach the S3 or stats ports | Ports bound to loopback, stats not published and password protected |
| A container that goes wrong (leak, fork bomb, runaway threads) | Exhaust the shared host | Memory, CPU, pids and file limits, log rotation |
| A poisoned or outdated image | Run known-vulnerable or substituted code | Digest pinning, scans, SBOM, provenance check |
| Operator mistakes | Run as root again, publish on all interfaces, leave defaults | The audit script, the config check |

Out of scope for this profile: an attacker with Docker group access or root on the host (they own every
container), kernel and runtime escapes beyond what seccomp and AppArmor already mediate,
and TLS between clients and HAProxy (the layer's stacks are plain HTTP; see
[not covered](#what-is-not-covered)).

## Controls

Files: `deploy/hardening/docker-compose.hardening.distributed.yaml` (override for
`deploy/compose/distributed.yaml`) and
`deploy/hardening/docker-compose.hardening.single.yaml` (override for
`docker-compose-simple.yml`, which also adds HAProxy). Helm values are in
`deploy/hardening/helm/values-hardening.yaml`.
The proof column names the script and the check that prints PASS; the numbers are in
[test results](#test-results). Documentation used for the Compose attributes: the Compose
Specification (`read_only`, `tmpfs`, `cap_drop`, `pids_limit`, `ulimits`, `init`, `secrets`,
`deploy.resources`) and Docker's run reference (`--security-opt`).

| # | Control | What it prevents | Compose | Helm | Proof |
|---|---------|------------------|---------|------|-------|
| 1 | Non-root user with explicit ids: RustFS `10001:10001`, HAProxy `99:99`. Data ownership fixed by a one-shot init container instead of root at runtime | Root inside the container if the process is compromised; a root-owned data volume that the server could not use without root | `user: "10001:10001"`; service `init-perms` (distributed) or `volume-permission-helper` (single): root, `cap_drop: ALL`, `cap_add: [CHOWN, DAC_READ_SEARCH]`, `network_mode: none`, read-only root, 128 MB, 32 pids, only recurses when something in the first two levels is not owned by 10001 | Already default in the chart: `podSecurityContext.runAsUser/runAsGroup/fsGroup: 10001`, `runAsNonRoot: true`. Added: `fsGroupChangePolicy: OnRootMismatch` | `negative.sh` (uid 10001, PID 1 uid, CapEff 0); `run-host-test.sh` phase 20 (migration of root-owned data) |
| 2 | Read-only root filesystem; writable mounts only for data and a small `/tmp` | Replacing binaries or configuration, planting tools or persistence in the image layer | `read_only: true`; `tmpfs: ["/tmp:rw,noexec,nosuid,nodev,size=64m,mode=1777"]` on RustFS; HAProxy needs none; config file mounted `:ro`; logs to stdout (`RUSTFS_OBS_LOG_DIRECTORY: ""`) | Already default: `containerSecurityContext.readOnlyRootFilesystem: true`. Added: in-memory `/tmp` through `extraVolumes`, `config.rustfs.obs_log_directory: ""` | `negative.sh` (writes to `/`, `/etc`, the binary and the HAProxy config fail; `/tmp` and `/data` work; a binary copied to `/tmp` cannot run); `writable-paths.sh` |
| 3 | `cap_drop: [ALL]`, no added capabilities (init container excepted), `no-new-privileges`, default seccomp, default AppArmor | Using capabilities (chown, mount, mknod, raw sockets), setuid escalation, dangerous syscalls (user namespaces, mount) | `cap_drop: [ALL]`; `security_opt: [no-new-privileges:true]`; nothing else, so Docker's default seccomp profile applies; AppArmor stays `docker-default` (or the stock-plus-unix profile on the one host that needs it) | Already default: `capabilities.drop: [ALL]`, `allowPrivilegeEscalation: false`. Added: `seccompProfile: RuntimeDefault` (pod and container) | `negative.sh`: root in the container cannot `chown`, `mount` or `mknod`; `NoNewPrivs: 1`; `Seccomp: 2`; AppArmor `docker-default (enforce)`; `unshare -U` refused |
| 4 | Resource controls | One container taking down the host; thread or process explosions; unbounded logs; zombie build-up; losing a RustFS feature to a low file limit | `deploy.resources.limits` cpus 2 / 2 GB per node, 1 cpu / 1 GB HAProxy; `memswap_limit` equal to memory (no swap); pids 1024 (node), 256 (HAProxy), 32 (init); `ulimits.nofile` 65536 (node), 262144 (HAProxy); `core: 0`; `restart: unless-stopped`; `healthcheck` on every long-running container (RustFS `/health/ready`, HAProxy loopback `/healthz`); `logging` json-file 10 MB x 3; `init: true` on RustFS only; `stop_grace_period` 30 s / 40 s | `resources.limits/requests` in values. Not expressible as chart values: ulimits (runtime default), pids (kubelet `podPidsLimit`), log rotation (kubelet `containerLogMaxSize`, `containerLogMaxFiles`) | `audit.sh` (limits, restart, health, logging, init); `negative.sh` fork test; `resilience.sh` restarts |
| 5 | Network: internal backend network, only HAProxy published, loopback bind, no host networking, stats not published | Direct access to nodes, egress from a compromised node, exposure of the S3 and stats ports to the LAN | Networks `backend` (`internal: true`, nodes and HAProxy) and `edge` (HAProxy only); `ports: !override` leaves one entry, `127.0.0.1:${RUSTFS_PROXY_PORT:-8090}:8080`; stats on 8404 not published and `stats auth` required | The chart's Service stays `ClusterIP`; add a NetworkPolicy such as `helm/networkpolicy-example.yaml` (schema-checked only, not applied to a cluster) | `negative.sh`: no route out from a node, no published port on nodes, one loopback port on HAProxy, stats 401 without and 200 with credentials, port not reachable on the host's other address |
| 6 | Supply chain: pins, scans, SBOM, provenance, lint | Substituted or outdated images, known vulnerable packages | Images pinned by digest in both overrides; `scripts/hardening/scan-images.sh`, `sbom.sh`, `verify-signatures.sh`, `lint.sh`, `config-check.sh` | `image.rustfs.tag` and `image.initImage.tag` with `@sha256:` in the values file (rendered and checked) | See [supply chain](#supply-chain) |
| 7 | Secrets as files, not environment variables | Credentials in `docker inspect`, in `/proc/<pid>/environ` of other processes, in compose output and in crash dumps of the environment | Compose `secrets:` with `RUSTFS_ACCESS_KEY_FILE` and `RUSTFS_SECRET_KEY_FILE` (supported by the 1.0.7 binary, `crates/config/src/constants/app.rs:181,187`, and by `entrypoint.sh`); HAProxy reads its stats password from a file in a wrapper entrypoint and exports it only for its own config expansion | The chart always adds the Secret through `envFrom`, so inside the pod they are environment variables; a values-only file variant is not possible (see the comments in the values file) | `negative.sh`: no credential value anywhere in `docker inspect`; no `RUSTFS_ACCESS_KEY` or `RUSTFS_SECRET_KEY` variable in the container; 2 files under `/run/secrets` |
| 8 | Host-side audit | Drift back to an unhardened configuration | `scripts/hardening/audit.sh` (running containers), `config-check.sh` (rendered compose model) | n/a | `audit.sh` PASS on every container of both layouts; FAIL on the unhardened base stack (see below) |

Notes on settings that are not obvious:

- `environment: !override` in the overrides. The base file sets `RUSTFS_ACCESS_KEY` and the
  entrypoint exits if a key and its `_FILE` twin are both present; a Compose merge cannot delete a
  key. The override therefore restates the environment. If the base file gains new variables, the
  override has to follow.
- The base distributed file refuses to load unless `RUSTFS_ACCESS_KEY`, `RUSTFS_SECRET_KEY` and
  `HAPROXY_STATS_PASSWORD` are set (`${VAR:?}`), even though the override removes them.
  `scripts/hardening/compose.sh` sets placeholders so the file loads; the audit and the negative
  tests confirm no placeholder or credential reaches a container.
- `ports: !override` and `networks: !override`: list entries from the base would otherwise be added
  to, not replaced. `!override` and `!reset` need Compose 2.24 or later.
- Compose 2.26 rejects duplicate `security_opt` entries; the single-node override replaces the
  base file's list for that reason.
- The hardened HAProxy configs follow the base file: `timeout check 3s` and `init-state fully-down` on the servers (the second is why a
  fresh HAProxy answers 503 for a few seconds). HAProxy 3.2.28 is the image the base uses.
- HAProxy's image stops with `SIGUSR1` (graceful). `hard-stop-after 25s` in the configuration and
  `stop_grace_period: 40s` keep a long S3 transfer from blocking a stop forever.
- The HAProxy health check uses a loopback listener with `monitor-uri`, which HAProxy answers
  itself; `monitor fail if { nbsrv(...) lt 1 }` makes it report 503 when no backend server is up.
  Documentation: HAProxy configuration manual, `monitor-uri`, `monitor fail`, `hard-stop-after`.
- HAProxy starts one thread per host CPU up to 64, and all of them count against the pids
  limit (65 tasks on Host A, 17 to 23 on Host B, both with 128 CPUs, because the thread count follows the CPUs the container may use). Its limit has to stay well above the highest count you see.
- Both images' healthchecks run through `docker exec`, so a container at its pids limit also fails
  its healthcheck. That is intended: it reports as unhealthy instead of hiding the problem.

## Writable paths

`scripts/hardening/writable-paths.sh` runs each image with a writable root and only the data
volume, sends real traffic (small objects, a 100 MB multipart upload, listing, delete), and prints
`docker diff`; then it runs RustFS again with `--read-only` and no tmpfs at all.

Result on both hosts (output of `writable-paths.sh`):

- RustFS with a writable root filesystem and only a data volume mounted: after start-up, small
  and 100 MB multipart uploads, a listing and deletes, `docker diff` listed **no changed path**. Everything
  RustFS wrote went to the data volume.
- RustFS with `--read-only` and **no tmpfs at all**: start-up, a 100 MB multipart upload with
  checksum check, listing and delete all worked.
- HAProxy: `docker diff` lists only the mount point of the bind-mounted configuration file
  (`/usr/local/etc/haproxy/haproxy.cfg` and its parent directories, created by the mount itself). HAProxy
  writes nothing else. The hardened stacks give it no tmpfs and it starts, serves, restarts and
  answers its health check with a read-only root.

So the minimal writable set is: the data volume(s) for RustFS and nothing for HAProxy.

The `/tmp` tmpfs is kept for one reason that the measurement does not exercise: when buckets are
configured in `bootstrap/buckets.json`, `entrypoint.sh` runs `mktemp -d "${TMPDIR:-/tmp}/..."`
and starts the server as a background child (which is also a case for `init: true`). The default
file lists no buckets. The tmpfs is 64 MB, `noexec,nosuid,nodev`.

TLS is not used in the layer's stacks. If you enable it, RustFS reads certificates from
`RUSTFS_TLS_PATH` (mount that directory read-only); HAProxy would read its certificates from a read-only
mount as well. A certificate reload needs no writable path. This was not tested, because the
stacks do not use TLS.

## Differences between the two test hosts

The two hosts are shared, busy machines (load average 30 to 90 on 128 CPUs) and were used for other
tests at the same time. Names are left out on purpose.

| | Host A | Host B |
|-|--------|--------|
| Kernel | 6.8.0 (generic) | 7.0.14 (Proxmox) |
| Docker Engine | 29.10.0 | 26.1.5 (Debian package) |
| Compose plugin | 5.8.0 | 2.26.1 |
| cgroup | v2, systemd driver | v2, systemd driver |
| AppArmor | enabled, `docker-default` works | enabled (AppArmor 4.1.1 userspace); stock `docker-default` **blocks unix socket creation** |
| Docker default `nofile` in a container | 1024 soft / 524288 hard | 1048576 / 1048576 |
| Ephemeral port range | 1024 to 65535 | 10000 to 65535 |
| `mc` / `curl` | 2024-10 build / 8.5.0 | 2025-08 build / 8.14.1 |

What the differences changed in the profile:

1. **AppArmor on Host B.** With the stock `docker-default` profile, RustFS exits at start with
   `thread 'rustfs-main' panicked ... failed to create UnixStream: Permission denied`, and the unhardened
   base file does the same. The kernel log shows `apparmor="DENIED" operation="create" class="net"
   profile="docker-default" family="unix" sock_type="stream"`. The kernel has AppArmor unix socket
   mediation (`/sys/kernel/security/apparmor/features/network_v9/af_unix` exists) and the
   `docker-default` profile of this Docker version has no unix rule. The three other RustFS containers on that
   host that were inspected all ran with `apparmor=unconfined`, which is presumably why. The fix kept for the profile is
   `apparmor/rustfs-hardening-default`: the stock template plus a `unix,` rule, still enforced. With it the stack
   starts and every test passes. It has to be loaded by root once (`apparmor-profile.sh load`) and
   is not persistent across reboots unless it is installed under `/etc/apparmor.d`. `apparmor-profile.sh needed`
   detects whether a host needs it, and `run-host-test.sh` loaded it on Host B, used it for every container of
   the run and unloaded it at the end. Host A does not need it and uses the stock profile. The audit
   and the negative tests accept either profile and reject `unconfined`.
   Loading it is a host-level kernel policy change. It is additive (a new profile name) and was removed again.
2. **Compose 2.26.1 on Host B.** It rejects a service whose merged `security_opt` list has a duplicate
   entry (the single-node base file already has `no-new-privileges`), and it ignores `uid`, `gid` and
   `mode` of file secrets with a warning (Compose 5.8.0 on Host A ignores them silently). Both are handled
   in the override files.
3. **Default `nofile`.** The same override works on both. On Host A Docker's default of 1024 is below
   RustFS's 16384 threshold for its descriptor cache, so unhardened containers there run without it.
4. **Port binding.** On Host B, one `docker compose up` of the single-node layout failed three times in a row
   with `Error starting userland proxy: listen tcp4 127.0.0.1:<port>: bind: address already in use`, each
   time on a different port that `ss` had shown as free. The cause was not found (the same start worked
   minutes later). The test driver now picks a new port on every attempt, retries and records
   the listeners on the port; the single-node run on Host B had to be repeated on its own (see test results).

## Test results

The audit, smoke, restart and negative results below were run (again) on 2026-12-12 on the hardening profile rebased onto the base stacks
of this repository, with HAProxy 3.2.28 and the base files as they are there. The performance table and the notes on Host B's single-node
run come from the earlier run on the older base (HAProxy 3.0.30, nodes still forced to root in the baseline) and were not repeated.
All of this was run on 2026-12-12 with RustFS 1.0.7 (`sha256:69bd3c4d...`) and HAProxy 3.2.28
(`sha256:d2b3567d...`). `scripts/hardening/run-host-test.sh` ran the sequence on each host and created only
objects prefixed `rustfsha-hard` under one directory. At the end the driver counted containers, volumes and
networks with the prefix: 0, 0 and 0 on both hosts.

| Test | Host A | Host B |
|------|--------|--------|
| Audit of the base distributed stack with its nodes forced to root (expected to fail) | FAIL, 40 failed checks | FAIL, 40 failed checks (started under the AppArmor profile above, because it cannot start otherwise) |
| `audit.sh`, hardened single-node layout, before and after the restarts | PASS, 55 checks each time, 3 containers | PASS, 55 checks each time, 3 containers |
| `audit.sh`, hardened distributed layout, before and after the restarts | PASS, 109 checks each time, 6 containers | PASS, 109 checks each time, 6 containers |
| S3 smoke through HAProxy, single node: create bucket, put, get, delete (and gone), 100 MB upload and download with checksum, list, recursive list, remove bucket | PASS, 13 of 13 | PASS, 13 of 13 |
| Same, distributed | PASS, 13 of 13 | PASS, 13 of 13 |
| Multipart upload really used (part requests counted in the HAProxy access log) | 7 part requests | 6 part requests |
| Restart each long-running container once (single node): healthy again, root filesystem still read-only, uid unchanged, canary object readable | PASS, 6 of 6 | PASS, 6 of 6 |
| Same for the distributed layout (HAProxy and four nodes), then SIGKILL of node2: canary readable, 5 of 5 new writes succeed with the node down, node starts again healthy, objects written during the outage read back intact | PASS, 20 of 20 | PASS, 20 of 20 |
| Negative tests, single node and distributed (read-only root, capabilities, uid, seccomp, AppArmor, pids, secrets, network) | PASS, 36 of 36 each | PASS, 36 of 36 each (the custom AppArmor profile counts as enforced) |
| Migration: object written by the unhardened (root) stack, stack stopped, hardened override started on the same volumes, init container fixed ownership, object read back with matching checksum | PASS | PASS |
| Base distributed stack without the override on new volumes (starts as uid 10001 with no init container, S3 put and get work), and the single-node patch (patched helper starts and serves) | PASS, 6 of 6 | not run: the unmodified base files cannot start under the stock AppArmor profile there |
| Cleanup: containers, volumes, networks with the prefix | 0, 0, 0 | 0, 0, 0 |

On the rebased profile the full sequence ran in one go on both hosts with no start retries. The migration step now forces the nodes of
the base stack to root with `docker-compose.baseline.root.yaml`, because the base no longer runs as root: 12 root-owned entries were
present before the hardened start on each host, the init container changed them to 10001, and the object written earlier read back with
a matching checksum on both hosts. One thing changed in the test driver: HAProxy 3.2 starts its servers `fully-down`, so right after
`up` it answers 503 for a few seconds, and the driver now waits for `/health/ready` through the proxy before testing. Without that wait one
migration check on Host B failed with a 503 (a test timing problem, not a stack fault).

The negative tests (`scripts/hardening/negative.sh`), with the evidence each one prints:

| Control | Test | Evidence printed |
|---------|------|------------------|
| Read-only root | `touch /newfile`, write to `/etc`, append to `/usr/bin/rustfs` as uid 10001; HAProxy: write to `/`, append to its config | `Read-only file system`; `Permission denied` for the binary and the read-only config mount |
| Writable paths still work | `touch /tmp/ok /data/ok-write` in a node | works |
| noexec tmpfs | copy `/bin/busybox` to `/tmp` and run it | `Permission denied` |
| Non-root | `id -u` in both containers; `Uid` of PID 1 | 10001 and 99; PID 1 uid 10001 |
| No capabilities | `CapEff` of PID 1 | `0000000000000000` |
| Capability-requiring operations fail even as root inside the container (`docker exec -u 0`) | `chown`, `mount -t tmpfs`, `mknod` | `Operation not permitted`, `permission denied`, `Operation not permitted` |
| no-new-privileges | `NoNewPrivs` in `/proc/1/status` | `1` |
| Default seccomp | `Seccomp` in `/proc/1/status`; `unshare -U` | `2` (filter mode); `Operation not permitted` |
| AppArmor enforced | `/proc/1/attr/current` | `docker-default (enforce)` on Host A, `rustfs-hardening-default (enforce)` on Host B |
| pids limit | a shell loop starts `limit + 200` sleeping children in the HAProxy and in a RustFS container | the shell reports a refused fork; the kernel's `pids.events` counter for the container rose by 1; afterwards the container returned to its normal process count and stayed healthy |
| Secrets | search `docker inspect` of every container for the three credential values; look for the credential variables in a node; list `/run/secrets`; write to a secret | 0 matches; no `RUSTFS_ACCESS_KEY` or `RUSTFS_SECRET_KEY` variable; 2 files; write refused |
| Internal network | `curl https://example.com` inside a node | `Could not resolve host` |
| Published ports | `docker port` on a node and on HAProxy; connect to the proxy port on the host's other address | nothing published on nodes; one port bound to loopback on HAProxy; connection not possible on the other address |
| Stats credentials | `wget` on the stats page without and with the password from the secret file, inside the container | `401 Unauthorized`, then `200 OK` |
| No Docker socket | `ls /var/run/docker.sock` in a node | `No such file or directory` |

The pids test only checks that the limit stops forks and that nothing else is harmed. It does not look at what other containers
were doing at the time.

Seen during development, in an exploratory run before the final scripts and not in their output: a shell started with
`docker exec` in a RustFS container without an init process left 998 zombie `sleep` processes, children of RustFS as
PID 1, which used up the container's 1024 pids until it was restarted, and `docker exec` then failed. HAProxy's master process reaped
the same kind of orphans. After adding `init: true` to the RustFS services the scripted pids test shows the process count
returning to normal (38 tasks for a node and 65 for HAProxy on Host A).

Resource use seen in the tests: during the `bench.sh` workload on the hardened distributed stack (four samples across both hosts), a RustFS node
peaked at 60 to 83 tasks and 119 to 193 MiB of memory, and HAProxy at 23 to 71 tasks (the thread count follows the host's CPU
count) and 29 to 46 MiB. The limits (2048 pids and 2 GB per node, 256 pids and 1 GB for HAProxy) are far above that workload. They
are sized from the source instead: RustFS's Tokio runtime allows up to 1024 blocking threads and 16 workers
(`DEFAULT_MAX_BLOCKING_THREADS`, `compute_default_worker_threads`), so a limit just above 1024 could make a busy node fail to
spawn threads. None of this is a measurement of a heavy workload.

## Performance cost

`bench.sh` (curl with signed requests; 200 PUT and 200 GET of 64 KiB objects with 8 parallel clients,
then 3 PUT and 3 GET of 64 MB objects one at a time, through HAProxy) was run against the unhardened
base stack and the hardened stack, alternating, two rounds of three repetitions on fresh
volumes, so six repetitions per configuration and host. **Indicative only**: both hosts were
heavily loaded by other work, and the spread is as large as any difference.

| Metric | A baseline: mean (min to max) | A hardened | B baseline | B hardened |
|--------|-------------------------------|------------|------------|------------|
| Small PUT, ops/s | 86 (42 to 123) | 90 (62 to 140) | 68 (7 to 122) | 83 (65 to 109) |
| Small GET, ops/s | 603 (556 to 673) | 608 (591 to 625) | 507 (446 to 619) | 517 (475 to 582) |
| Small PUT median, ms | 74 (55 to 87) | 71 (47 to 88) | 192 (51 to 848) | 62 (54 to 72) |
| Small GET median, ms | 4.6 (4.0 to 5.2) | 4.5 (4.4 to 4.7) | 4.2 (3.1 to 4.8) | 4.3 (3.7 to 4.8) |
| 64 MB PUT, MB/s | 185 (163 to 212) | 169 (77 to 210) | 149 (37 to 203) | 175 (60 to 236) |
| 64 MB GET, MB/s | 455 (403 to 479) | 450 (435 to 456) | 502 (452 to 526) | 546 (469 to 722) |

No difference outside the noise was found; the hardened mean is higher than the baseline in some rows
and lower in others. Two things differ besides the hardening: on Host A the baseline containers run
with Docker's 1024 `nofile` default, so RustFS runs without its descriptor cache there, while the hardened ones
have 65536; and on Host B both configurations used the custom AppArmor profile. The workload cannot find small costs and
says nothing about heavy or long runs. The parts of the profile that could matter under load (the tmpfs
`/tmp`, log rotation, the pids and CPU limits, `init`) were not isolated one by one.

## Supply chain

Run on 2026-12-12 with `scripts/hardening/scan-images.sh`, `sbom.sh`, `verify-signatures.sh` and
`lint.sh`. Scanners ran from their official container images, pinned by tag
(Trivy 0.77.0, Grype v0.122.1, Syft v1.57.2, hadolint v2.16.1), reading the images from the registry
for linux/amd64 without the Docker socket. Trivy's database was built 2026-12-12 13:08 UTC and
Grype's 2026-12-12 06:22 UTC. **Scan results age**: the same digests will show different findings
next week, and the numbers below record one day.

### Pinned images

| Image | Digest |
|-------|--------|
| `rustfs/rustfs:1.0.7` | `sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c` (OCI index, amd64 and arm64) |
| `haproxy:3.2.28-alpine` | `sha256:eafff59d618230cbbfac285637a1d4e8320b44f36d5fafde41926e86b2bb126e` (OCI index) |
| `busybox:stable` (Helm init container) | `sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662` |

Both test hosts had the same RustFS and HAProxy digests locally (`docker image inspect`).

### Vulnerability scan

Counts are CRITICAL / HIGH / MEDIUM / LOW.

| Image | Trivy | Grype | Gate (HIGH or CRITICAL) |
|-------|-------|-------|--------------------------|
| RustFS 1.0.7 | 0 / 7 / 4 / 6, all with a fixed version | 0 / 13 / 23 / 0 (all HIGH fixed; 19 of the MEDIUM unfixed) | **fails** |
| HAProxy 3.2.28-alpine | 0 / 0 / 0 / 0 | 0 / 9 / 1 / 0 (the 9 HIGH are unfixed, the MEDIUM is fixed) | **passes Trivy, fails Grype** |

Notable findings, all in Alpine 3.24 packages:

- OpenSSL `libssl3` and `libcrypto3` 3.5.9 on both images: CVE-2026-107494 (QUIC frame queueing denial of service,
  fixed in 3.5.10-r0) and CVE-2026-124709 (QUIC stream memory leak, fixed in 3.5.9-r2). Grype also reports
  CVE-2026-107493 and CVE-2026-121482 (PEM and CMS parsing, fixed in 3.5.9-r2 and 3.5.10-r0).
- busybox, busybox-binsh and ssl_client 1.37.0-r31 on both images: CVE-2026-140044 (information disclosure through an
  unconfigured httpd document root, fixed in 1.37.0-r32).
- HAProxy 3.2.28 image (Alpine 3.24 with BusyBox 1.38.0-r9): Trivy reports nothing. Grype reports 9 HIGH, which are three
  BusyBox CVEs (CVE-2026-38753 awk use-after-free, CVE-2026-38754 and CVE-2026-38755 `ash` heap overflows), each counted for the
  packages `busybox`, `busybox-binsh` and `ssl_client`. None has a fixed version yet. Its OpenSSL is not flagged. The earlier
  3.0.30 image had 7 (Trivy) and 22 (Grype) HIGH or CRITICAL findings, so the move to 3.2.28 removed most of them.
- Neither scanner lists a language package in the RustFS image, so the Rust binary's crate dependencies are not
  covered by these counts and the counts say nothing about them.

The ignore files (`deploy/hardening/scan/trivyignore.yaml` and `grype.yaml`) have **no entries**.
Every HIGH and CRITICAL finding has an Alpine fix, so none qualifies as unfixable, and saying that a given CVE is
unreachable here would need analysis that was not done (for example, whether the Rust binary or `curl` in the
image ever uses OpenSSL's QUIC code). The gate fails on both images today. The rule for adding an entry is in
`scan/README.md`: id, concrete reason, date added and an expiry no more than 90 days away.

### SBOM

Syft produced CycloneDX JSON and SPDX JSON for both images. RustFS has 38 CycloneDX packages (37 in SPDX), HAProxy 3.2.28 has 26
(25). The CycloneDX count includes one operating system entry.

### Signatures and provenance

Checked with `cosign tree`, the registry's referrers API and `docker buildx imagetools inspect`
(`scripts/hardening/verify-signatures.sh`):

| | RustFS 1.0.7 | HAProxy 3.2.28-alpine |
|-|--------------|------------------------|
| cosign signature | none found | none found |
| OCI referrers | 0 | 0 |
| Attestation manifests in the index | 2 (one per platform) | 8 (one per platform) |
| For linux/amd64 | SPDX SBOM (made with Syft 1.51.0) and SLSA provenance v1 | SPDX SBOM (Docker Scout) and SLSA provenance v0.2 |
| Attestation signed | no (plain in-toto statements, no signature envelope) | no |
| Builder identity inside the provenance | a GitHub Actions run of the RustFS repository (a claim, not verified) | `https://github.com/docker-library` (a claim, not verified) |
| Verdict | **not signed, attestations present** | **not signed, attestations present** |

Upstream's RustFS image workflow sets `provenance: true` and `sbom: true` and has no cosign step.
Docker Content Trust is retired (`notary.docker.io` answers 410 for both repositories). No
upstream document names a signing identity for either image, so no `cosign verify` was run
and none was invented. The only integrity protection is the pin by digest, which is as good as the moment the digest was taken.

### Lint and configuration checks

- `hadolint` over every Dockerfile in the tree found 22 issues (16 warnings and 6 infos) in 5 files, 4 of them in the layer's own
  `.docker/compose/Dockerfile.local` (unpinned `apk` packages twice, shell-form `CMD`, a non-numeric `USER`) and 18 in upstream
  Dockerfiles (mostly unpinned packages, a missing `pipefail`, and `DL3064` in `Dockerfile.source` and
  `Dockerfile.decommission-local`). This work added no Dockerfile.
- `trivy config` over the Dockerfiles: 2 HIGH (`DS-0002`, runs as root, in `Dockerfile.source` and
  `Dockerfile.decommission-local`, both upstream) and 4 LOW (no HEALTHCHECK). It has no Compose parser, so it checked **none** of
  the Compose files, including the hardening overrides: for them the result is "not checked", not "clean".
- `scripts/hardening/config-check.sh` fills that gap by rendering both layouts and applying the audit rules to the model:
  both hardened layouts pass every check, and the unhardened single-node base file fails 18 of them, which is the script's self-test.
- Helm: `trivy config` on the chart with default values reports 10 LOW and 3 MEDIUM; with
  `values-hardening.yaml` it reports 4 LOW (CPU and memory requests and limits of the init container, which chart values cannot set) and
  1 MEDIUM (`KSV-0125`, images not from a trusted registry list). The hardened values render with `helm template`, pass
  `kubeconform -strict` (distributed mode, standalone mode and the NetworkPolicy example) and put `seccompProfile: RuntimeDefault`,
  digest-pinned images, the `/tmp` volume and `automountServiceAccountToken: false` in the output.
- `shellcheck` is clean for every script in `scripts/hardening`.

## Known findings and accepted risks

1. **Both upstream images fail the HIGH and CRITICAL scan gate** (see above): RustFS in both scanners (all with fixes in
   Alpine), HAProxy 3.2.28 in Grype only (three unfixed BusyBox CVEs). The fix is
   a rebuilt image from upstream, which this layer does not control. The risk is accepted until then, with the other
   controls (non-root, no capabilities, internal network, no published backend ports) limiting what an exploit would reach.
   Reachability of the individual findings was not assessed.
2. **The images are not signed**, and their attestations are unsigned. Integrity rests on the digest pin.
3. **The init container runs as root** with `CHOWN` and `DAC_READ_SEARCH`, for about a second per start, with no network, a
   read-only root, 128 MB and 32 pids. It can change the owner of the data volumes, which is its job. Preparing the ownership
   of the data directories before the first start (`chown 10001:10001`) and dropping the init service avoids any root container.
4. **Secret files are mode 0644 in a 0700 directory**, because Compose bind-mounts them with host permissions
   and the container users are not the owner. Anyone who can enter that directory, which includes root and
   members of the `docker` group, can read them.
5. **Plain HTTP everywhere**, as in the layer's stacks. Loopback binding and the internal network limit who can see the traffic.
6. **No custom seccomp profile** (see above).
7. **A custom AppArmor profile is needed on hosts like Host B.** Root has to load it, it does not survive a reboot unless installed,
   and it should be compared with the stock template of the Docker version in use, because that template changes between releases.
8. **`environment` is replaced, not merged**, in the overrides, and the base distributed file still insists on
   placeholder credentials to load. If the base files change, the overrides have to be updated.
9. **One intermittent cluster formation stall, seen once**: in an earlier iteration on Host A a hardened distributed start on
   reused volumes stayed unhealthy for over six minutes (`/health/ready` kept failing) and the next start of the same stack was healthy in
   16 seconds. The cause was not found. It did not happen in the final runs (all hardened distributed starts there, including the
   migration, the perf rounds and the standalone migration runs, were healthy on the first attempt on both hosts), but the test
   driver would have retried it. It was not compared with the unhardened stack under the same conditions.
10. **Helm gaps**: ulimits, pids limits and log rotation cannot be set from chart values; the credentials Secret is exposed as
    environment variables by `envFrom`; no NetworkPolicy ships with the chart (an example is provided); the init container takes no
    resource settings.
11. **`RUSTFS_UNSAFE_BYPASS_DISK_CHECK`** is `true` in the test runs because the four data directories share one device. A real
    deployment gives each its own disk and removes it.
12. **Compose 2.24 or later** is required by the overrides (`!override`, `!reset`).

## Encrypted stacks (`deploy/encryption`)

Three override files in `deploy/hardening/encryption/` apply the same pattern to the encrypted distributed stack (HAProxy with
TLS, four nodes with TLS on every hop, OpenBao Transit for server-side encryption) and to the monitoring services that can be joined to
it (the stack's own `ENC_OBS=1` Collector and Prometheus in `docker-compose.hardening.monitoring.yml`; the Collector, Prometheus and Grafana of a separate monitoring stack in `docker-compose.hardening.monitoring-grafana.yml`). They are passed to the stack through `ENC_EXTRA_COMPOSE_FILES`; `stack.sh` is not
patched. Sequence: `./stack.sh init`, then `ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.distributed.yml" ./stack.sh up distributed`, with the
file copied into the encryption directory first. No preparation step. `scripts/hardening/encryption-test.sh` stops with an error when a
`stack.sh` lacks the variable. Files in `deploy/encryption` are only read.

- **OpenBao** runs unprivileged: no `IPC_LOCK` is needed (`disable_mlock = true`), it runs as its image user 100:1000, read-only root,
  `cap_drop: ALL`, `init: true`, no published port (the bootstrap uses `docker exec`).
- **RustFS nodes**: as in the plain override, plus `RUSTFS_OBS_LOG_DIRECTORY=""` (the default `/logs` cannot be created on a read-only root).
- **HAProxy stats password**: the override does nothing for it. The stack generates a hash-only `secrets/stats/userlist.cfg` in `init` and
  HAProxy reads it as a second `-f` file, so there is no password in the environment, in a file in the container or in `docker inspect`. The
  earlier version of this override generated its own configuration copy with a hash; that script (`encryption-prepare.sh`) is gone.
- **Networks split by purpose**: `edge` (HAProxy and nodes, internal; HAProxy keeps the fixed address the nodes trust for forwarded client
  addresses), `kms` (nodes and OpenBao, internal) and `pub` (HAProxy only, the one network with outside access, for the published TLS port).
  With monitoring: `ingest` (nodes and Collector), `obs` (Collector, Prometheus, Grafana) and `ui` (Grafana's published loopback port). All but
  `pub` and `ui` are internal.
- **Monitoring switch** (`ENC_OBS=1`, `docker-compose.hardening.monitoring.yml`, no other file needed): `ENC_OBS=1 ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.distributed.yml docker-compose.hardening.monitoring.yml" ./stack.sh up distributed`.
  The stack's `otlp` and `mon` networks are internal, so the nodes' attachment to `otlp` is not a route out; nothing is published and Prometheus is
  queried from a container on the `mon` network. The Collector and Prometheus get a read-only root, pids and swap limits, `init`, log rotation, a nofile limit,
  `noexec` tmpfs and (Prometheus) a healthcheck; the Collector's health check is exempted by label.
  `scripts/hardening/encryption-test.sh --obs` runs this combination. Result (Linux test host): `audit.sh` 161 checks on 9 containers, 0 failed,
  1 exempted (Collector health); `negative.sh` 36 of 36; smoke passed; `net-check.sh` 11 of 11 and `obs-check.sh` 4 of 4 against the same stack. Without `--obs`: 126 checks, 36 of 36.
- **Monitoring services of a separate stack** (`docker-compose.hardening.monitoring-grafana.yml`, override on top of that stack's compose file): restart policy, log rotation, pids and nofile limits, swap limit,
  `init: true`, tmpfs with `noexec,nosuid,nodev`, healthchecks for Prometheus and Grafana, Collector and Prometheus not published. Grafana's admin
  password is left to the monitoring stack, which already reads it from its own 0700 `secrets/` directory through Grafana's `$__file{}` expansion
  (the `__FILE` variant exports the password into the process environment and fails the environment scan).
- **Distroless Collector**: no shell, no curl, so no container healthcheck. The audit exempts exactly that check, with a reason printed in its output
  (see "Audit exemptions" in the hardening README). Its health is meant to be checked from outside on port 13133 (`health_check` extension); the
  monitoring configuration does not enable that extension, so the test prints a warning and only the container state is known.

Result (test host A, encryption tip `7f697d9ad`, monitoring joined with the security suite's glue file, hook emulated): `audit.sh` 179 checks on
10 containers, 0 failed, 1 exempted (Collector health); `negative.sh` 36 of 36 with the stats checks done over HTTPS with the stack's CA; the
S3 smoke test over TLS passed; no stats, root-secret or Grafana password value in the environment of any process of any container that has a shell;
a reachability matrix of 14 probes matched the intended one (a node reaches HAProxy, OpenBao and the Collector but not Grafana or Prometheus;
HAProxy does not reach OpenBao or the monitoring services; Grafana reaches Prometheus only). The same stack without monitoring (126 checks, 7 containers,
negative 36 of 36, smoke passed) also passed on test host B with the custom AppArmor profile. With monitoring the stack needs six networks, and test host B had no free
address pool for the fifth (`could not find an available, non-overlapping IPv4 address pool`), so that combination was only run on test host A. A run
of the encrypted stack once failed in OpenBao's bootstrap with "already initialized" while two test runs overlapped; it was not reproduced on a clean run.
Not done: the read-only topology, the three-node OpenBao profile, the HSM variant, a Collector health probe that succeeds, and the security suite's own `run.sh`
(it copies only the plain override and patches `stack.sh` itself, so it needs the new files and the hook before it can use these).

## What is not covered

- **Host hardening.** Kernel parameters, SSH, firewall, patching, who is in the `docker` group
  (membership is root-equivalent), file permissions on the Compose project and on the secrets
  directory beyond the 0700 check, host monitoring.
- **Docker daemon configuration.** Not changed anywhere in this work. Recommended, but only as
  recommendations because they need a daemon restart and affect every container on a host:
  - user namespace remapping (`userns-remap`) or rootless mode, so that uid 10001 in a
    container is not a real uid on the host and the init container's root is not host root;
  - `no-new-privileges: true`, `live-restore`, a default `log-driver` with rotation and a
    `default-ulimits` entry in `daemon.json`, so the profile's per-container settings are also
    the host's defaults;
  - a sized `default-pids-limit`.
- **Kernel and runtime.** A kernel or runc escape. The profile only narrows the surface (seccomp,
  AppArmor, no capabilities, no new privileges).
- **A custom seccomp profile: not done.** A custom profile was only to be added if it could be generated from
  observed syscalls and the workload could be shown to pass with it. Recording the syscalls needs
  `strace` or an audit setup on a shared production host, which was out of scope (no package
  installs, no host changes). The containers run with Docker's default seccomp profile
  (`Seccomp: 2` in `/proc/1/status`), which was verified; nothing was added or removed.
- **Transport encryption.** The layer's stacks speak plain HTTP between client, HAProxy and nodes.
  The profile bounds who can reach them (loopback, internal network) but does not encrypt anything.
  TLS termination at HAProxy and RustFS's own `RUSTFS_TLS_PATH` were not tested here.
- **Image contents.** The profile does not rebuild or patch the upstream images (see
  [known findings](#known-findings-and-accepted-risks)).
- **Helm in a cluster.** The chart values were rendered with `helm template`, schema-checked with
  kubeconform and scanned with `trivy config`. They were not installed in a cluster in this work.
- **Performance at scale, failure modes under real load, and data-path correctness beyond the
  smoke and kill tests.**

## How to run the scripts

All scripts are in `scripts/hardening/`, need bash 4, and pass `shellcheck -x`.

```bash
# the profile, on one machine
scripts/hardening/gen-secrets.sh "$HOME/rustfs-secrets"
export RUSTFS_SECRETS_DIR="$HOME/rustfs-secrets"
scripts/hardening/compose.sh distributed up -d          # or: single up -d
scripts/hardening/audit.sh -p rustfs-hardened-distributed --secrets-dir "$RUSTFS_SECRETS_DIR"
scripts/hardening/config-check.sh                       # static check, no daemon needed

# the full test used for this document (starts and removes its own prefixed objects)
scripts/hardening/run-host-test.sh -d "$HOME/hardening-test" -x rustfsha-hard

# supply chain (runs scanners from their official container images, needs Docker and a network)
scripts/hardening/scan-images.sh --out ./hardening-reports
scripts/hardening/sbom.sh --out ./hardening-reports
scripts/hardening/verify-signatures.sh --out ./hardening-reports
scripts/hardening/lint.sh --out ./hardening-reports
```

`audit.sh` exits 1 when any check fails. `scan-images.sh` exits 1 when Trivy or Grype report a HIGH
or CRITICAL finding that is not listed in `deploy/hardening/scan/trivyignore.yaml` or
`grype.yaml`. Every ignore entry needs an id, a concrete reason, the date added and an expiry date;
the files start empty and nothing was added (see below).

Docker Bench for Security was not run. As documented, it is started with the host PID and network namespaces, the Docker
socket and read-only mounts of host directories such as `/etc`, which this profile itself forbids for containers, and
nearly all of its findings are about the host and the daemon, which are outside this profile. The checks of Docker Bench's
container section that apply to this project's own containers (user, privileges, capabilities, mounts, network mode, limits,
health checks, restart policy, published ports) are made by `audit.sh`, which only reads `docker inspect` output. The Docker Bench
invocation itself was not re-checked against its current documentation in this work.

## Proposed changes to existing files

The patches in `deploy/hardening/proposed/` are made against the base files in `deploy/compose` and were applied to a scratch copy and tested (`scripts/hardening/test-proposed-patches.sh`).

1. `docker-compose-simple.yml`: pin the image by digest instead of `latest`, bind the published
   ports to loopback, and give the permission helper the pinned RustFS image, `entrypoint: []`, `cap_drop: [ALL]`,
   `cap_add: [CHOWN, DAC_READ_SEARCH]`, no network and a read-only root, instead of an unpinned
   alpine with all capabilities.

There is no patch for `deploy/compose/distributed.yaml` any more: the base stack already runs as
uid 10001 without a custom entrypoint and has `no-new-privileges` and `nofile` limits (an earlier version of this work proposed
exactly that change). What the base still lacks for the distributed layout is covered by the override.

The patch does not add the read-only root, capability drop, limits, secrets or network separation; those
stay in the override files so that the base files remain simple.
