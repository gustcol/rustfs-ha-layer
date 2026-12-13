# Single-application consumer profile

Drop-in compose definitions for one application that keeps its files in one bucket of RustFS 1.0.7 (the unmodified
official image, pinned by digest). Two variants, same interface: the application joins the Docker network and talks to
`http://rustfs:9000`.

| File | What it is |
|------|-----------|
| `compose.single.yaml` | one node, one data volume |
| `compose.cluster.yaml` | four nodes (one drive each, erasure coded) behind HAProxy |
| `compose.*.apparmor.yaml` | adds `apparmor=rustfs-hardening-default` for hosts where Docker's stock profile stops the server |
| `compose.*.tls.yaml`, `haproxy/haproxy-tls.cfg` | TLS with a private CA (`scripts/consumer/gen-tls.sh`) |
| `compose.monitor.yaml`, `monitor/` | OTLP Collector, probe and alert rules (single node) |
| `compose.single.capped.yaml` | test only: run on an existing, size-capped volume |
| `compose.subnet.yaml` | explicit subnet when the host's Docker address pools are used up |
| `init/` | the one-shot init (bucket, policy, user, public-access check) |

Everything the application team needs is in `docs/CONSUMER-ACCEPTANCE.md`: evidence per item, limits, the environment
variable table, upgrade and rollback draft. This file is the short version.

## Start

```sh
scripts/consumer/gen-secrets.sh /path/to/secrets            # as root: files are chowned to uid 10001
export CONSUMER_SECRETS_DIR=/path/to/secrets CONSUMER_BUCKET=app-data
cd deploy/consumer
docker compose -f compose.single.yaml up -d                 # node, then init once
docker compose -f compose.single.yaml run --rm init         # init again at any deploy: it converges
```

Add `-f compose.single.apparmor.yaml` where the stock AppArmor profile blocks the server. The cluster variant is the
same with `compose.cluster.yaml`.

The application's compose file declares the network as external and reads its own credentials from the files
`app_access_key` and `app_secret_key` (or `app.env`). `iam_master_key` is for the nodes only (it encrypts the stored user records):

```yaml
networks:
  storage:
    external: true
    name: rustfsha-consumer-single-net   # CONSUMER_NETWORK
```

Make the application wait for `init` with `depends_on: init: condition: service_completed_successfully` in a
compose project that includes it, or run the init service before starting the application.

## Tests

`scripts/consumer/acceptance.sh` is the release gate (see its header for the inputs). The other scripts in
`scripts/consumer/` are the individual tests; the document says which one produced which evidence.
