# Compose stacks

Four stacks that compare ways to scale reads behind HAProxy. They share `.env.example` (copy it to
`.env` in this directory; Compose reads it from here) and the HAProxy configs in
[`../haproxy`](../haproxy). Every stack has a fixed project name, so `down -v` only removes its own
volumes, and every port binds to `127.0.0.1` unless `RUSTFS_BIND_ADDR` says otherwise. Images are
pinned by digest.

| File | Approach | HAProxy config | Runs on 1.0.7 |
|------|----------|----------------|---------------|
| `distributed.yaml` | A: 4 erasure-coded nodes, any node serves any request | `../haproxy/distributed.cfg` | yes |
| `readonly.yaml` | B: 1 writer and 4 read-only replicas of its volume | `../haproxy/readonly.cfg` | no |
| `cached.yaml` | C: B plus the HAProxy HTTP cache for presigned GETs | `../haproxy/cached.cfg` | no |
| `moka-cache.yaml` | D: B plus RustFS's in-process object data cache | `../haproxy/readonly.cfg` | no |

B, C and D stop at startup because RustFS 1.0.7 refuses a read-only data directory. They are kept
for when that changes; [docs/REPLICA-CONSISTENCY.md](../../docs/REPLICA-CONSISTENCY.md) has the
details and the options.

```bash
cp .env.example .env            # then fill in the three required values
docker compose -f distributed.yaml up -d --wait
docker compose -f distributed.yaml down -v
```

`RUSTFS_IMAGE` swaps the RustFS image, for example to test a release candidate. The benchmark driver
is [`scripts/bench/benchmark.sh`](../../scripts/bench/benchmark.sh); it writes its output to
`benchmark-results/` in this directory, which git ignores.

The distributed stack sets `RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true` because its four "drives" per node
share one volume. Remove it on real hardware, where every drive is its own disk.

Everything here except this README is imported from the `ha-layer` branch; see
[CONTRIBUTING.md](../../CONTRIBUTING.md).
