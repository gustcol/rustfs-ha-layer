// Regenerates the SVG diagrams in docs/images/ (a light and a dark file for each).
//
//   node docs/images/src/build.mjs
//
// The other diagrams in docs/ARCHITECTURE.md and README.md are Mermaid and live in those files.
// Colors come from lib.mjs. Nothing here reads the network or the rest of the repository.
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Canvas, chipW, themes } from './lib.mjs';

const outDir = join(dirname(fileURLToPath(import.meta.url)), '..');

// ---------------------------------------------------------------- 1. overview
function overview(t) {
  const c = new Canvas(t, 760, 650, 'RustFS HA layer: overview',
    'An S3 client talks to HAProxy, which balances over a four-node RustFS distributed cluster with erasure coding. ' +
    'Four optional parts hang off the cluster: OpenBao Transit as key server, monitoring through an OpenTelemetry Collector, ' +
    'Prometheus and Grafana, a backup target filled by rclone, and a second site fed by asynchronous bucket replication.');
  c.box({ x: 280, y: 20, w: 200, h: 54, kind: 'box', title: 'S3 client' });
  c.arrow([[380, 74], [380, 122]]);
  c.text(392, 104, 'S3 API over HTTP or TLS', { size: 14, fill: t.muted });
  c.box({ x: 170, y: 124, w: 420, h: 78, kind: 'blue', title: 'HAProxy 3.2',
    lines: ['round robin, health check on /health/ready', 'retries only if the connection never opened'], lsize: 14 });
  c.arrow([[380, 202], [380, 244]]);
  c.text(392, 228, 'any node serves any request', { size: 14, fill: t.muted });
  c.frame({ x: 40, y: 246, w: 680, h: 176, label: 'RustFS 1.0.7, official image, unmodified', kind: 'green', fillOpacity: 0.3 });
  for (let i = 0; i < 4; i++) {
    c.box({ x: 60 + i * 165, y: 292, w: 150, h: 78, kind: 'green', title: `node${i}`, lines: ['4 drives'] });
  }
  c.text(380, 402, '16 drives in one erasure set. One node down is fine, two is not.', { size: 14, fill: t.muted, anchor: 'middle' });

  const opt = [
    { title: 'OpenBao Transit', lines: ['wraps the data keys', 'of encrypted objects', '(SSE-S3)'], arrow: 'data keys' },
    { title: 'Monitoring', lines: ['RustFS pushes OTLP', 'to a Collector, then', 'Prometheus, Grafana'], arrow: 'OTLP push' },
    { title: 'Backup target', lines: ['rclone sync from the', 'cluster to a second', 'server, delete guard'], arrow: 'rclone' },
    { title: 'Second site', lines: ['another RustFS,', 'bucket replication,', 'asynchronous'], arrow: 'replication' },
  ];
  opt.forEach((o, i) => {
    const x = 40 + i * 175;
    const cx = x + 77;
    c.arrow([[cx, 422], [cx, 478]], { dashed: true });
    c.text(cx + 8, 456, o.arrow, { size: 13, fill: t.muted });
    c.box({ x, y: 480, w: 155, h: 118, kind: 'box', dashed: true, title: o.title, lines: o.lines, lsize: 14, tsize: 17 });
  });
  c.add(`<path d="M40 628 H76" stroke="${t.line}" stroke-width="1.8" fill="none" marker-end="url(#ah)"/>`);
  c.text(86, 633, 'request path', { size: 14, fill: t.muted });
  c.add(`<path d="M200 628 H236" stroke="${t.line}" stroke-width="1.8" stroke-dasharray="6 5" fill="none" marker-end="url(#ah)"/>`);
  c.text(246, 633, 'optional part, off by default', { size: 14, fill: t.muted });
  return c.render();
}

// ---------------------------------------------------------------- 2. topologies
function topologies(t) {
  const c = new Canvas(t, 840, 612, 'Three topologies and their status',
    'Three columns. A, distributed cluster, is the default and is tested: HAProxy in front of four erasure-coded nodes. ' +
    'B, read-only replicas, is tested with caveats and works only with a 1.0.4 replica image: HAProxy answers GET and HEAD only, ' +
    'replicas read a volume that one writer owns. C, the HAProxy cache, is experimental: B plus a 256 MB cache that skips any request with credentials or a query string and stores only responses marked public; on 1.0.7 it stores nothing.');
  const cols = [
    { x: 20, name: 'A  Distributed cluster', chip: 'tested', kind: 'green' },
    { x: 300, name: 'B  Read-only replicas', chip: 'tested with caveats', kind: 'amber' },
    { x: 580, name: 'C  HAProxy cache', chip: 'experimental', kind: 'purple' },
  ];
  cols.forEach((col) => {
    c.add(`<rect x="${col.x}" y="14" width="240" height="584" rx="14" fill="${t.box.fill}" fill-opacity="0.5" stroke="${t.box.stroke}" stroke-width="1.6"/>`);
    c.text(col.x + 16, 44, col.name, { size: 18, weight: 700 });
    c.chip(col.x + 16 + Math.round(chipW(col.chip) / 2), 72, col.chip, col.kind);
  });
  // A
  {
    const x = 20;
    c.box({ x: x + 36, y: 106, w: 168, h: 52, kind: 'blue', title: 'HAProxy', lines: ['health check per node'], lsize: 13, tsize: 17, pad: 10 });
    for (let i = 0; i < 4; i++) {
      const nx = x + 16 + i * 54;
      c.arrow([[x + 120, 158], [nx + 23, 206]]);
      c.box({ x: nx, y: 208, w: 46, h: 44, kind: 'green', title: `n${i}`, tsize: 15, pad: 10 });
    }
    c.text(x + 120, 276, '4 nodes, one erasure set', { size: 13, fill: t.muted, anchor: 'middle' });
    c.text(x + 120, 295, 'any node reads and writes', { size: 13, fill: t.muted, anchor: 'middle' });
  }
  // B and C
  [300, 580].forEach((x, k) => {
    c.box({ x: x + 36, y: 106, w: 168, h: 52, kind: k ? 'amber' : 'blue', title: k ? 'HAProxy + cache' : 'HAProxy', lines: [k ? 'GET, HEAD only, 256 MB' : 'GET and HEAD only'], lsize: 13, tsize: 17, pad: 10 });
    [x + 16, x + 126].forEach((rx) => {
      c.arrow([[x + 120, 158], [rx + 49, 196]]);
      c.box({ x: rx, y: 198, w: 98, h: 40, kind: 'box', title: 'replica', tsize: 15, pad: 9 });
      c.arrow([[rx + 49, 238], [rx + 49, 262]], { dashed: true });
    });
    c.box({ x: x + 16, y: 264, w: 208, h: 34, kind: 'box', title: 'shared volume', tsize: 15, pad: 8 });
    c.arrow([[x + 120, 340], [x + 120, 298]]);
    c.box({ x: x + 70, y: 342, w: 100, h: 34, kind: 'blue', title: 'writer', tsize: 15, pad: 8 });
  });
  const bullets = [
    ['Any node reads and writes.', 'HAProxy drops a node when', '/health/ready stops saying', '200.', 'Needs quorum: one node down', 'is survivable, two is not.', 'Smoke test runs in CI.', 'Failure runs: see the timeline.'],
    ['One writer, read-only readers', 'on the same volume.', 'Works with a 1.0.4 replica', 'image only. 1.0.7 exits on a', 'read-only data directory.', 'An overlay workaround served', 'stale and deleted objects.', 'Bucket config on replicas can', 'be stale: restart them.'],
    ['B plus an HAProxy cache.', 'Skips any request with', 'credentials or a query', 'string, so presigned URLs', 'are not cached. Stores only', 'responses marked public.', '1.0.7 sends Vary: Origin,', 'so it stores nothing.', 'No invalidation. Benchmark', 'only.'],
  ];
  bullets.forEach((b, i) => c.text(cols[i].x + 16, 412, b, { size: 14, gap: 19 }));
  return c.render();
}

// ---------------------------------------------------------------- 3. encryption
function encryption(t) {
  const c = new Canvas(t, 760, 812, 'Encryption: every network hop and where the keys are',
    'A client connects to HAProxy, HAProxy to a RustFS node, nodes to each other, and a node to OpenBao Transit. ' +
    'Each hop is TLS 1.3 with the hybrid key exchange group X25519MLKEM768 when both ends offer it. ' +
    'RustFS generates the data key for each object and has OpenBao Transit wrap it; objects are AES-256-GCM ciphertext on disk. ' +
    'An HSM can optionally seal OpenBao. Authentication is classical everywhere.');
  const grp = 'X25519MLKEM768';
  c.box({ x: 30, y: 24, w: 250, h: 66, kind: 'box', title: 'S3 client' });
  c.arrow([[155, 90], [155, 150]]);
  c.chip(155, 120, grp, 'purple');
  c.text(240, 125, 'if offered', { size: 13, fill: t.muted });
  c.box({ x: 30, y: 150, w: 250, h: 70, kind: 'blue', title: 'HAProxy 3.2', lines: ['TLS edge, OpenSSL 3.5'], lsize: 14 });
  c.arrow([[155, 220], [155, 276]]);
  c.chip(155, 248, grp, 'purple');
  c.box({ x: 30, y: 276, w: 250, h: 84, kind: 'blue', title: 'RustFS node', lines: ['generates the data key', 'encrypts with AES-256-GCM'], lsize: 14 });
  c.arrow([[280, 318], [480, 318]], { both: true });
  c.chip(380, 296, grp, 'purple');
  c.box({ x: 480, y: 276, w: 250, h: 84, kind: 'blue', title: 'other RustFS nodes', lines: ['cluster traffic between', 'the four nodes'], lsize: 14 });
  c.arrow([[200, 360], [200, 482], [480, 482]]);
  c.chip(340, 482, grp, 'purple');
  c.box({ x: 480, y: 440, w: 250, h: 84, kind: 'purple', title: 'OpenBao Transit', lines: ['key rustfs-sse, aes256-gcm96', 'never leaves OpenBao'], lsize: 14 });
  c.arrow([[90, 360], [90, 572]]);
  c.text(102, 470, 'ciphertext', { size: 14, fill: t.muted });
  c.box({ x: 30, y: 574, w: 350, h: 90, kind: 'purple', title: 'On disk: ciphertext only', lines: ['SSE-S3 and SSE-C objects, including', 'small ones kept inside xl.meta'], lsize: 14 });
  c.arrow([[605, 574], [605, 524]], { dashed: true });
  c.text(617, 556, 'unseals', { size: 13, fill: t.muted });
  c.box({ x: 480, y: 576, w: 250, h: 88, kind: 'box', dashed: true, title: 'HSM seal (optional)', lines: ['PKCS#11, tested with SoftHSM2', 'and one run on a YubiHSM 2'], lsize: 13 });

  c.frame({ x: 380, y: 24, w: 350, h: 214, label: '', kind: 'purple', fillOpacity: 0.25 });
  c.text(396, 52, 'Where the data key lives', { size: 17, weight: 700 });
  const steps = [
    ['1  The node makes a random data key per', '    object and encrypts the data with it.'],
    ['2  The plaintext key goes to OpenBao over', '    the TLS hop. Transit returns it wrapped.'],
    ['3  The wrapped key is stored with the object.', '    The plaintext key is not stored.'],
    ['4  A read sends the wrapped key to Transit.', '    OpenBao down: reads and writes fail.'],
  ];
  steps.forEach((s, i) => c.text(396, 80 + i * 40, s, { size: 14, gap: 18 }));

  c.text(30, 700, [
    `Every chip is TLS 1.3 with key exchange group ${grp} (hybrid: X25519 plus ML-KEM-768).`,
    'Default mode falls back to X25519 for clients that do not offer it; strict mode refuses them.',
    'Authentication stays classical: ECDSA P-256 certificates, SigV4, AppRole secrets.',
    'RustFS 1.0.7 also has a native AWS KMS backend (RUSTFS_KMS_BACKEND=aws);',
    'tested against an emulator only, not a real AWS account.',
  ], { size: 14, fill: t.muted, gap: 20 });
  return c.render();
}

// ---------------------------------------------------------------- 7. hardening and preflight
function hardening(t) {
  const c = new Canvas(t, 760, 770, 'Container hardening layers and the preflight gate',
    'A filesystem preflight gate runs before docker compose up and stops the start if the data directory fails its checks. ' +
    'The hardened stack then wraps each container in layers: kernel seccomp and AppArmor, an internal network with only HAProxy published on loopback, ' +
    'and per container a non-root user, read-only root filesystem, dropped capabilities, resource limits and secrets as files. Images are pinned by digest.');
  c.box({ x: 30, y: 20, w: 700, h: 124, kind: 'blue', align: 'left', title: 'Preflight gate (scripts/preflight/gate.sh)',
    lines: ['preflight.sh checks the data directory and returns pass, warn or fail:', 'filesystem and mount options, write/rename/delete as uid 10001,', 'fsync latency, free space, timestamps, xattr limits, shared devices.', 'The gate starts the stack only when nothing fails.'], lsize: 14 });
  c.arrow([[380, 144], [380, 196]]);
  c.chip(380, 170, 'pass', 'green');
  c.arrow([[412, 170], [530, 170]]);
  c.chip(632, 170, 'fail: do not start', 'red');
  c.box({ x: 230, y: 198, w: 300, h: 50, kind: 'blue', title: 'docker compose up', lines: ['base stack plus hardening override'], lsize: 13, tsize: 17, pad: 9 });
  c.arrow([[380, 248], [380, 274]]);

  c.frame({ x: 30, y: 274, w: 700, h: 382, kind: 'box', fillOpacity: 0.4 });
  c.text(46, 300, 'Kernel and runtime', { size: 16, weight: 700 });
  c.text(46, 320, 'default seccomp profile, AppArmor docker-default (the stock profile plus one unix rule where a host needs it)', { size: 13, fill: t.muted });
  c.frame({ x: 50, y: 338, w: 660, h: 300, kind: 'blue', fillOpacity: 0.25 });
  c.text(66, 364, 'Network', { size: 16, weight: 700 });
  c.text(66, 384, 'internal backend network; only HAProxy is published, on 127.0.0.1; the stats port is not published', { size: 13, fill: t.muted });
  c.frame({ x: 70, y: 402, w: 620, h: 220, kind: 'green', fillOpacity: 0.25 });
  c.text(86, 428, 'Each container (RustFS 10001, HAProxy 99)', { size: 16, weight: 700 });
  c.text(86, 448, ['non-root, read-only root filesystem, /tmp as noexec tmpfs,', 'all capabilities dropped, no-new-privileges'], { size: 13, fill: t.muted, gap: 18 });
  const inner = [
    { t: 'Limits', l: ['cpus, memory, pids', 'nofile 65536, init: true', 'log rotation'] },
    { t: 'Secrets as files', l: ['/run/secrets, not in', 'the environment or in', 'docker inspect'] },
    { t: 'Health checks', l: ['/health/ready on nodes', 'loopback check on', 'HAProxy'] },
  ];
  inner.forEach((b, i) => c.box({ x: 90 + i * 200, y: 492, w: 180, h: 112, kind: 'box', title: b.t, lines: b.l, lsize: 13, tsize: 16, pad: 10 }));

  c.box({ x: 30, y: 678, w: 700, h: 64, kind: 'box', align: 'left', title: 'Supply chain', lines: ['images pinned by digest; Trivy and Grype scans, Syft SBOM, signature check (results age quickly)'], lsize: 13, tsize: 16, pad: 10 });
  return c.render();
}

// ---------------------------------------------------------------- 4. HA mitigations
function mitigations(t) {
  const c = new Canvas(t, 760, 690, 'HA mitigations: write canary and write-aware routing',
    'A client sends requests to HAProxy. HAProxy has two backends over the same four RustFS nodes: rustfs_read for GET, HEAD, LIST and DELETE, which needs only readiness, ' +
    'and rustfs_write for PUT, POST and PATCH, where a node counts as up only while its canary check passes. A canary sidecar sharing the HAProxy network namespace does a signed PUT and DELETE on every node once a second. ' +
    'When no node can write, HAProxy answers writes itself with 503 and Retry-After. Every drive also holds a reserve file so DELETE still works when the drive is full.');
  c.box({ x: 30, y: 20, w: 250, h: 50, kind: 'box', title: 'S3 client' });
  c.arrow([[155, 70], [155, 112]]);
  c.box({ x: 30, y: 114, w: 250, h: 96, kind: 'blue', title: 'HAProxy 3.2', lines: ['splits traffic by method', 'into two backends'], lsize: 14 });
  c.box({ x: 340, y: 40, w: 360, h: 84, kind: 'blue', title: 'rustfs_read', lines: ['GET, HEAD, LIST, DELETE', 'node is up while /health/ready says 200'], lsize: 14 });
  c.box({ x: 340, y: 150, w: 360, h: 84, kind: 'green', title: 'rustfs_write', lines: ['PUT, POST, PATCH', 'node is up only while its canary passes'], lsize: 14 });
  c.arrow([[280, 140], [310, 140], [310, 82], [340, 82]]);
  c.arrow([[280, 184], [310, 184], [310, 192], [340, 192]]);

  c.box({ x: 30, y: 262, w: 250, h: 108, kind: 'amber', title: 'Canary sidecar', lines: ['signed PUT and DELETE per node', 'every second; 2 fails = down,', '2 passes = up'], lsize: 14 });
  c.arrow([[155, 262], [155, 210]]);
  c.text(167, 244, 'check answer per node', { size: 13, fill: t.muted });
  c.arrow([[155, 370], [155, 440]]);
  c.text(167, 410, 'PUT + DELETE of 4 KiB', { size: 13, fill: t.muted });

  c.box({ x: 330, y: 270, w: 250, h: 92, kind: 'red', title: 'No node can write', lines: ['HAProxy answers PUT itself:', '503, Retry-After: 5, in about 1 ms'], lsize: 13 });
  c.arrow([[455, 234], [455, 270]], { dashed: true, color: t.red.stroke });
  c.text(467, 258, 'none left', { size: 13, fill: t.muted });

  c.arrow([[640, 234], [640, 440]]);
  c.arrow([[700, 82], [724, 82], [724, 440]]);

  c.frame({ x: 30, y: 440, w: 700, h: 170, label: 'RustFS 1.0.7, four nodes, same nodes behind both backends', kind: 'green', fillOpacity: 0.3 });
  for (let i = 0; i < 4; i++) {
    c.box({ x: 50 + i * 168, y: 484, w: 152, h: 94, kind: 'green', title: `node${i}`, lines: ['one drive, with a', 'reserve file on it'], lsize: 14 });
  }
  c.text(30, 640, [
    'Reserve file: space kept free on every drive, so DELETE still works when the drive fills.',
    'Release it, delete through the API, then create it again.',
  ], { size: 14, fill: t.muted, gap: 20 });
  return c.render();
}

// ---------------------------------------------------------------- 5. two-site replication
function twosite(t) {
  const c = new Canvas(t, 760, 712, 'Two-site replication: normal operation, failover and failback',
    'Three bands. Normal operation: clients use site A, a single-node RustFS with a versioned bucket, a replication rule and a remote target. Site A replicates asynchronously over TLS, through a TCP relay in the test setup, to site B, ' +
    'a single-node RustFS with a versioned bucket and a least-privilege replication user. Failover when site A is lost: create the application user on site B and point clients there. ' +
    'Failback: start site A, let its backlog drain, add a reverse rule from site B with ExistingObjectReplication and resync, then move clients back.');
  // band 1
  c.text(20, 30, '1  Normal operation', { size: 17, weight: 700 });
  c.frame({ x: 20, y: 46, w: 290, h: 178, label: 'Site A, primary', kind: 'blue', fillOpacity: 0.25 });
  c.box({ x: 40, y: 82, w: 250, h: 120, kind: 'blue', title: 'RustFS, one node', lines: ['versioned bucket', 'replication rule + remote target', 'own key server'], lsize: 13 });
  c.frame({ x: 450, y: 46, w: 290, h: 178, label: 'Site B, standby', kind: 'green', fillOpacity: 0.25 });
  c.box({ x: 470, y: 82, w: 250, h: 120, kind: 'green', title: 'RustFS, one node', lines: ['versioned bucket', 'replication user, least privilege', 'own key server'], lsize: 13 });
  c.arrow([[290, 142], [332, 142]]);
  c.box({ x: 334, y: 112, w: 92, h: 60, kind: 'box', title: 'relay', lines: ['test link'], lsize: 13, tsize: 16, pad: 10 });
  c.arrow([[426, 142], [470, 142]]);
  c.chip(380, 96, 'async', 'purple');
  c.box({ x: 75, y: 252, w: 180, h: 44, kind: 'box', title: 'Clients' });
  c.arrow([[165, 252], [165, 224]]);
  c.text(450, 262, ['lag, 1 KB objects: median 25 ms', 'recovery point: a few seconds'], { size: 13, fill: t.muted, gap: 19 });

  // band 2
  c.text(20, 340, '2  Failover, site A is lost', { size: 17, weight: 700 });
  c.box({ x: 20, y: 358, w: 290, h: 100, kind: 'red', dashed: true, title: 'Site A', lines: ['down; in one run the last 1.5 s', 'of writes (3 of 586) were not on B'], lsize: 13 });
  c.box({ x: 330, y: 372, w: 100, h: 44, kind: 'box', title: 'Clients', tsize: 17 });
  c.arrow([[430, 394], [466, 394]]);
  c.box({ x: 450, y: 358, w: 290, h: 100, kind: 'green', title: 'Site B takes the writes', lines: ['create the application user', 'point clients here: about 4 s'], lsize: 13 });

  // band 3
  c.text(20, 506, '3  Failback', { size: 17, weight: 700 });
  c.box({ x: 20, y: 524, w: 290, h: 110, kind: 'blue', title: 'Site A, started again', lines: ['drains its own backlog (34 s)', 'then receives the resync from B', '(1,529 versions in 18 s)'], lsize: 13 });
  c.arrow([[450, 579], [312, 579]]);
  c.text(380, 568, 'reverse rule', { size: 13, fill: t.muted, anchor: 'middle' });
  c.text(380, 604, 'resync', { size: 13, fill: t.muted, anchor: 'middle' });
  c.box({ x: 450, y: 524, w: 290, h: 110, kind: 'green', title: 'Site B', lines: ['add a target and a rule to A', 'with ExistingObjectReplication', 'then compare version lists'], lsize: 13 });
  c.text(20, 668, 'When both sides match: move clients back, then remove the reverse rule.', { size: 14, fill: t.muted });
  c.text(20, 690, 'Times are from single runs on two servers on one LAN.', { size: 14, fill: t.muted });
  return c.render();
}

// ---------------------------------------------------------------- 6. monitoring
function monitoring(t) {
  const c = new Canvas(t, 760, 640, 'Monitoring: from RustFS metrics to alerts and a dashboard',
    'RustFS 1.0.7 has no Prometheus endpoint, so the nodes push OTLP to an OpenTelemetry Collector with a Prometheus exporter. Prometheus scrapes the Collector and the HAProxy built-in exporter, ' +
    'and evaluates recording rules and alert rules. Grafana reads the same recording rules. The up metric describes the Collector, not a node; a dead node shows in haproxy_server_status and in stale samples.');
  c.box({ x: 30, y: 20, w: 300, h: 70, kind: 'green', title: 'RustFS nodes', lines: ['no Prometheus endpoint in 1.0.7'], lsize: 14 });
  c.box({ x: 430, y: 20, w: 300, h: 70, kind: 'blue', title: 'HAProxy 3.2', lines: ['built-in exporter, canary metrics'], lsize: 14 });
  c.arrow([[180, 90], [180, 160]]);
  c.text(192, 130, 'OTLP push', { size: 13, fill: t.muted });
  c.box({ x: 30, y: 162, w: 300, h: 80, kind: 'purple', title: 'OpenTelemetry Collector', lines: ['prometheus exporter, send_timestamps'], lsize: 14, tsize: 17 });
  c.arrow([[260, 242], [260, 300]]);
  c.text(272, 276, 'scrape', { size: 13, fill: t.muted });
  c.arrow([[560, 90], [560, 300]]);
  c.text(572, 200, 'scrape', { size: 13, fill: t.muted });
  c.box({ x: 190, y: 302, w: 380, h: 84, kind: 'blue', title: 'Prometheus', lines: ['scrapes the Collector and HAProxy', 'recording rules, prefix rustfs_ha:'], lsize: 14 });
  c.arrow([[300, 386], [190, 444]]);
  c.arrow([[460, 386], [570, 444]]);
  c.box({ x: 20, y: 446, w: 340, h: 92, kind: 'amber', title: 'Alert rules', lines: ['availability, errors, latency, storage', 'promtool unit tests run in CI'], lsize: 14 });
  c.box({ x: 400, y: 446, w: 340, h: 92, kind: 'box', title: 'Grafana dashboard', lines: ['reads the same recording rules', 'as the alerts', ], lsize: 14 });
  c.text(20, 570, [
    'Most alerts were fired in live drills on a four-node cluster.',
    'up describes the Collector, not a node. A dead node shows in haproxy_server_status',
    'and as stale samples.',
  ], { size: 14, fill: t.muted, gap: 20 });
  return c.render();
}

// ---------------------------------------------------------------- 7. backup and restore
function backup(t) {
  const c = new Canvas(t, 760, 690, 'Backup with rclone and restore with a verified manifest',
    'One backup run has five phases. Guard: stop if too many objects would be deleted. Copy: rclone copy with checksums, never deleting. Verify: check the copy against MD5 or SHA-256 manifests recorded from the source. ' +
    'Delete: remove disappeared objects only after verification passes. Record: write key lists, hash manifests and lock settings into the repository. The copy goes to a second RustFS or a plain directory. ' +
    'Restore copies from the backup, never deletes at the destination, and verifies against the manifest.');
  c.box({ x: 20, y: 150, w: 200, h: 90, kind: 'green', title: 'Source RustFS', lines: ['cluster or single node'], lsize: 14 });
  c.frame({ x: 250, y: 30, w: 260, h: 420, label: 'backup.sh, one run', kind: 'blue', fillOpacity: 0.25 });
  const steps = [
    ['1  Guard', 'stop if too many deletions'],
    ['2  Copy', 'rclone copy, never deletes'],
    ['3  Verify', 'MD5 or SHA-256 manifest'],
    ['4  Delete', 'only after verify passes'],
    ['5  Record', 'key list, hashes, locks'],
  ];
  steps.forEach((s, i) => c.box({ x: 265, y: 66 + i * 76, w: 230, h: 64, kind: i === 3 ? 'amber' : 'box', title: s[0], lines: [s[1]], lsize: 14, tsize: 16, pad: 10 }));
  c.arrow([[220, 195], [243, 195], [243, 174], [265, 174]]);
  c.arrow([[495, 174], [530, 174]]);
  c.box({ x: 540, y: 120, w: 200, h: 120, kind: 'purple', title: 'Backup copy', lines: ['second RustFS or', 'a plain directory;', 'old versions kept'], lsize: 14 });
  c.text(540, 262, ['Hash manifests are stored in', 'the repository, so they travel', 'with the backup.'], { size: 13, fill: t.muted, gap: 18 });

  c.text(20, 492, 'Restore', { size: 17, weight: 700 });
  c.box({ x: 20, y: 510, w: 200, h: 96, kind: 'purple', title: 'Backup copy', lines: ['read only during', 'a restore'], lsize: 14 });
  c.arrow([[220, 558], [270, 558]]);
  c.box({ x: 270, y: 510, w: 220, h: 96, kind: 'blue', title: 'restore.sh', lines: ['one object, a prefix,', 'a bucket or a point in time'], lsize: 13 });
  c.arrow([[490, 558], [540, 558]]);
  c.box({ x: 540, y: 510, w: 200, h: 96, kind: 'green', title: 'Restored server', lines: ['checked against the', 'manifest, never deletes'], lsize: 13 });
  c.text(20, 642, [
    'Drill: 20,004 objects, 5.35 GB, full restore into an empty server in 86 s.',
    'verify.sh checks the repository against its own manifests without the source.',
  ], { size: 14, fill: t.muted, gap: 20 });
  return c.render();
}

// ---------------------------------------------------------------- 8. Kubernetes
function kubernetes(t) {
  const c = new Canvas(t, 760, 600, 'Helm chart rustfs-ha on Kubernetes',
    'Clients reach a Service, which spreads requests over the pods of a StatefulSet in distributed mode. By default there are four pods with four PVCs each. ' +
    'Credentials come from a Secret, and an optional second Secret holds the IAM master key, which the pods read as a file. ' +
    'Optional parts: a NetworkPolicy around the pods, a PodDisruptionBudget, a PrometheusRule for alerts, and cert-manager certificates for mTLS. Pods run with hardened defaults.');
  c.box({ x: 280, y: 20, w: 200, h: 50, kind: 'box', title: 'S3 client' });
  c.arrow([[380, 70], [380, 108]]);
  c.box({ x: 230, y: 110, w: 300, h: 60, kind: 'blue', title: 'Service', lines: ['S3 API; console off by default'], lsize: 13, tsize: 17, pad: 10 });
  c.arrow([[380, 170], [380, 206]]);
  c.frame({ x: 20, y: 206, w: 720, h: 232, label: 'NetworkPolicy (optional) around the pods', kind: 'purple', dashed: true, fillOpacity: 0.15 });
  c.frame({ x: 36, y: 240, w: 688, h: 184, label: 'StatefulSet, distributed mode, replicaCount 4 by default', kind: 'green', fillOpacity: 0.3 });
  for (let i = 0; i < 4; i++) {
    const x = 52 + i * 166;
    c.box({ x, y: 276, w: 150, h: 64, kind: 'green', title: `rustfs-${i}`, lines: ['non-root, seccomp', 'hardened defaults'], lsize: 12, tsize: 16, pad: 10 });
    c.arrow([[x + 75, 340], [x + 75, 358]]);
    c.box({ x, y: 360, w: 150, h: 50, kind: 'box', title: 'PVCs', lines: ['4 drives per pod'], lsize: 12, tsize: 15, pad: 8 });
  }
  c.box({ x: 20, y: 470, w: 220, h: 84, kind: 'amber', title: 'Secret: credentials', lines: ['read through envFrom;', 'render fails without it'], lsize: 13, tsize: 16, pad: 10 });
  c.box({ x: 270, y: 470, w: 220, h: 84, kind: 'amber', title: 'Secret: IAM master key', lines: ['mounted as a file, so it is', 'not in the Pod spec'], lsize: 13, tsize: 16, pad: 10 });
  c.arrow([[130, 470], [130, 438]], { dashed: true });
  c.arrow([[380, 470], [380, 438]], { dashed: true });
  c.box({ x: 520, y: 470, w: 220, h: 96, kind: 'box', dashed: true, title: 'Optional', lines: ['PodDisruptionBudget', 'PrometheusRule', 'cert-manager mTLS'], lsize: 13, tsize: 16, pad: 10 });
  c.text(20, 586, 'Derived from the upstream 1.0.7 chart. Rendered and linted in CI; see the status table for what was run.', { size: 13, fill: t.muted });
  return c.render();
}

const diagrams = { overview, topologies, encryption, hardening, mitigations, twosite, monitoring, backup, kubernetes };
for (const [name, fn] of Object.entries(diagrams)) {
  for (const mode of ['light', 'dark']) {
    writeFileSync(join(outDir, `${name}-${mode}.svg`), fn(themes[mode]));
  }
}
console.log(`wrote ${Object.keys(diagrams).length * 2} files to ${outDir}`);
