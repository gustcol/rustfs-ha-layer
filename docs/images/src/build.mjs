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

const diagrams = { overview, topologies, encryption, hardening };
for (const [name, fn] of Object.entries(diagrams)) {
  for (const mode of ['light', 'dark']) {
    writeFileSync(join(outDir, `${name}-${mode}.svg`), fn(themes[mode]));
  }
}
console.log(`wrote ${Object.keys(diagrams).length * 2} files to ${outDir}`);
