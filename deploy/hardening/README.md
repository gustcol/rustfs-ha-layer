# Container hardening profile

Compose overrides and helper files that harden the layer's stacks without editing them.
The full description, the threat model and the test evidence are in
[docs/CONTAINER-HARDENING.md](../../docs/CONTAINER-HARDENING.md).

## What is here

| Path | Purpose |
|------|---------|
| `docker-compose.hardening.distributed.yaml` | Override for `../docker-compose.test-distributed.yaml` (HAProxy and four RustFS nodes). |
| `docker-compose.hardening.single.yaml` | Override for `docker-compose-simple.yml` at the repository root (one RustFS node). It also adds HAProxy, which that file does not have. |
| `haproxy/haproxy-distributed.hardened.cfg`, `haproxy/haproxy-single.hardened.cfg` | HAProxy configuration with a loopback health listener and a hard stop limit. |
| `apparmor/rustfs-hardening-default` | The stock Docker AppArmor profile plus one unix socket rule. Needed only on hosts where the stock profile blocks the server (see the document, section on host differences). |
| `docker-compose.hardening.apparmor.*.yaml` | Select that profile. `compose.sh` adds them when `RUSTFS_APPARMOR_PROFILE` is set. |
| `docker-compose.baseline.root.yaml` | Test aid: forces the base nodes to root so the migration to the override can be tested. |
| `encryption/docker-compose.hardening.monitoring.yml` | Override for the stack's own monitoring switch (`ENC_OBS=1`: `otel-collector` and `prometheus`). Needs only the stack's shipped files. |
| `encryption/docker-compose.hardening.monitoring-grafana.yml` | Override for the Collector, Prometheus and Grafana of a separate monitoring stack joined to the encrypted stack (used after the monitoring services' own file). |
| `encryption/docker-compose.hardening.distributed.yml` | Override for the encrypted distributed stack in `deploy/encryption` (run it with `scripts/hardening/encryption-test.sh` or as described under "Encrypted stack and monitoring"). |
| `docker-compose.baseline.apparmor.yaml` | Test aid for comparing against the unhardened base file on such hosts. |
| `helm/values-hardening.yaml`, `helm/networkpolicy-example.yaml` | The same controls for the Helm chart. |
| `scan/` | Ignore files for the vulnerability scans. Empty on purpose, see its README. |

Scripts are in `scripts/hardening/`. Everything needs Docker Compose 2.24 or later (the override
files use `!override` and `!reset`) and bash 4.

## Quick start

```bash
# 1. credentials, as files in a 0700 directory (values are never printed)
scripts/hardening/gen-secrets.sh "$HOME/rustfs-secrets"
export RUSTFS_SECRETS_DIR="$HOME/rustfs-secrets"

# 2. start a layout; compose.sh adds the override and a project name
scripts/hardening/compose.sh distributed up -d      # or: single up -d
# the published port is 127.0.0.1:8090 (RUSTFS_PROXY_PORT, RUSTFS_BIND_ADDR change it)

# 3. check what is running against the profile
scripts/hardening/audit.sh -p rustfs-hardened-distributed --secrets-dir "$RUSTFS_SECRETS_DIR"

# 4. exercise it
scripts/hardening/smoke.sh -e 127.0.0.1:8090 -s "$RUSTFS_SECRETS_DIR" -p rustfs-hardened-distributed
```

If the nodes exit at start with `failed to create UnixStream: Permission denied`, run
`scripts/hardening/apparmor-profile.sh status`. When it says the stock profile blocks unix
sockets, load the profile once as root with `apparmor-profile.sh load` and add
`RUSTFS_APPARMOR_PROFILE=rustfs-hardening-default` to the environment.

On a single machine where the four data directories share one disk, RustFS refuses to start
unless `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true` is set. That is a test setting, as in the base files.

## Reading the HAProxy stats page

The stats page is not published. Read it from inside the HAProxy container, where the password is
in the secret file:

```bash
docker compose -p rustfs-hardened-distributed exec -T haproxy sh -c \
  'wget -q -O - --header "Authorization: Basic $(printf "admin:%s" "$(cat /run/secrets/haproxy_stats_password)" | base64)" "http://127.0.0.1:8404/stats;csv"'
```

## Migrating a stack that ran as root

Data written by the old `user: root` stack is owned by root. The init container changes the owner of
looks at the owner of the first two directory levels and, only if something is not owned by
10001, runs `chown -R` once. Start the hardened override on the same project name and volumes and it migrates
the data in place. This was tested: an object written by the root stack was read back intact. Take
a copy of important data before you try it on a real deployment.

## Scripts

| Script | What it does |
|--------|--------------|
| `gen-secrets.sh` | Creates the secret files and a 0600 `client.env` for test clients. |
| `compose.sh` | Runs `docker compose` for a layout with the override, project name and secrets directory set. `--baseline` runs the unhardened base file. |
| `audit.sh` | Read-only audit of a running project against the profile. PASS or FAIL per container and check. |
| `config-check.sh` | The same rules applied to the rendered compose model, without starting anything. Needs a merged tree (base layer plus this layer); it reports SKIPPED and exits 0 when the base compose files are missing. |
| `grafana-secret.sh` | Sets mode 0640 on the Grafana password file and prints its group id for `GRAFANA_SECRET_GID`; fails closed. |
| `smoke.sh`, `resilience.sh`, `negative.sh`, `bench.sh` | S3 smoke test, restart and node-kill test, negative tests of each control, short performance workload. |
| `run-host-test.sh` | Runs all of the above on one Docker host and cleans up. |
| `encryption-test.sh` | Starts the encrypted stack from a copy of the `deploy/encryption` directory through its `ENC_EXTRA_COMPOSE_FILES` hook, audits it, runs the negative tests, the smoke test over TLS and an environment scan. |
| `ownership-experiment.sh` | Shows when the image can and cannot write its data directory as uid 10001. |
| `apparmor-profile.sh` | Load, unload or check the AppArmor profile. |
| `scan-images.sh`, `sbom.sh`, `verify-signatures.sh`, `lint.sh` | Trivy and Grype scan, Syft SBOM, signature and attestation check, hadolint and Trivy config. |

## Encrypted stack and monitoring

Files in `encryption/` are extra compose files for the stack in `deploy/encryption`. The stack's `stack.sh` takes
them through `ENC_EXTRA_COMPOSE_FILES` (a space separated list of files in the encryption directory, added after the
stack's own files and before its AppArmor files). There is no preparation step:

```bash
cd deploy/encryption
cp ../hardening/encryption/docker-compose.hardening.distributed.yml .
./stack.sh init
ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.distributed.yml" ./stack.sh up distributed
```

The override uses what the stack already provides. HAProxy's stats login is the stack's own hashed userlist
(`secrets/stats/userlist.cfg`), so no plaintext password reaches the container, and the Grafana admin password is the
monitoring stack's own secret file read with `$__file{}` (that case uses the `-grafana` file, see below).

With the stack's own monitoring switch, copy `docker-compose.hardening.monitoring.yml` next to the other one and list it after it.
It matches the services and networks the switch ships (`otel-collector`, `prometheus`, `otlp`, `mon`), so no other file is needed:

```bash
cd deploy/encryption
cp ../hardening/encryption/docker-compose.hardening.*.yml .
./stack.sh init
ENC_OBS=1 ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.distributed.yml docker-compose.hardening.monitoring.yml" ./stack.sh up distributed
```

The stack makes `otlp` and `mon` internal, so the nodes, which join `otlp`, have no route out. Nothing is published; to query Prometheus
run a container on the `<project>_mon` network (`scripts/pq/obs-check.sh` does). Use the file only together with `ENC_OBS=1`: without
it there is no `prometheus` service and compose refuses the file. To join a separate monitoring stack that defines Grafana too, use
`docker-compose.hardening.monitoring-grafana.yml` instead, listed last, after the file that defines those services:
`ENC_EXTRA_COMPOSE_FILES="docker-compose.hardening.distributed.yml <monitoring file> docker-compose.hardening.monitoring-grafana.yml"`.
That file needs `GRAFANA_SECRET_GID`: Compose file secrets are bind mounts, so the mode of `secrets/grafana_admin_password` is whatever
`prepare.sh` left (0644 when run as a regular user). Run `export GRAFANA_SECRET_GID=$(scripts/hardening/grafana-secret.sh <that file>)`
first; it sets 0640 and prints the group id that the override adds to Grafana, and it fails (so compose refuses to start) if the mode
cannot be set. It also adds an internal `hap` network joined only by HAProxy and Prometheus, so the `haproxy` scrape job works. Prometheus
listens on its address in `obs` only (`--web.listen-address`), so HAProxy cannot reach its API on 9090. That needs fixed addresses: set
`MON_OBS_SUBNET` (a free /24) and `MON_PROM_IP` (an address in it); compose refuses to start without them. The admin API, lifecycle API,
remote-write receiver and OTLP receiver stay off. HAProxy's exporter listener itself (`bind *:8405` in the stack's configuration) is also
reachable from the RustFS nodes on `edge`; it serves only metrics and only to private addresses.
Networks: `edge` and `kms` become internal and a new `pub` network, joined only by HAProxy, carries the published TLS port.

`scripts/hardening/encryption-test.sh` does exactly this on a scratch copy and then audits, runs the negative tests,
the S3 smoke test over TLS, a credential-in-environment scan and a network reachability matrix.

## Audit exemptions

Some checks cannot be met by some images, for example "health" for a distroless image with no shell or curl.
`audit.sh` supports exemptions that are never silent: a container label `hardening.audit.exempt.<check>: "<reason>"`,
or `--exempt-file FILE` with tab-separated lines `<service or image prefix>  <check>  <reason>`. The audit prints
an `EXEMPT` line with the reason and counts it in the container summary. An exemption only applies where the check
would fail, and a missing reason is a failure. The monitoring override uses the label for the Collector.
