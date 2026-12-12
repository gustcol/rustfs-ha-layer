// Seven-operation battery with @aws-sdk/client-s3 v3, default checksum behavior left on.
//
// Environment:
//   S3_ENDPOINT          endpoint URL, e.g. http://rustfs:9000
//   S3_BUCKET            the application bucket
//   S3_CREDENTIALS_FILE  file with S3_ACCESS_KEY= and S3_SECRET_KEY= lines (restricted user)
//   S3_OTHER_BUCKET      a bucket the user must not reach (optional; a missing bucket name is used otherwise)
//   S3_CA_FILE           CA bundle for https (optional)
//   BATTERY_LIST_KEYS    keys for the listing test (default 2500)
//   BATTERY_SKIP         comma list of groups to skip: capture,sizes,meta,list,delete,denied
// Every key starts with nt-ci-. Prints one PASS or FAIL line per check and a RESULT line.
import { createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import { Readable } from "node:stream";
import {
  S3Client, HeadBucketCommand, PutObjectCommand, GetObjectCommand, HeadObjectCommand,
  ListObjectsV2Command, DeleteObjectCommand, DeleteObjectsCommand, ListBucketsCommand,
  CreateBucketCommand, DeleteBucketCommand, PutBucketPolicyCommand, GetBucketPolicyCommand,
  PutBucketVersioningCommand,
} from "@aws-sdk/client-s3";

const endpoint = process.env.S3_ENDPOINT ?? "";
const bucket = process.env.S3_BUCKET ?? "";
const other = process.env.S3_OTHER_BUCKET || "nt-ci-no-such-bucket-" + randomBytes(4).toString("hex");
const skip = new Set((process.env.BATTERY_SKIP ?? "").split(",").filter(Boolean));
const listKeys = Number(process.env.BATTERY_LIST_KEYS ?? 2500);
if (!endpoint || !bucket || !process.env.S3_CREDENTIALS_FILE) {
  console.error("S3_ENDPOINT, S3_BUCKET and S3_CREDENTIALS_FILE are required");
  process.exit(2);
}
const cred = Object.fromEntries(
  readFileSync(process.env.S3_CREDENTIALS_FILE, "utf8").split("\n").filter((l) => l.includes("="))
    .map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1).trim()]),
);
const credentials = { accessKeyId: cred.S3_ACCESS_KEY, secretAccessKey: cred.S3_SECRET_KEY };
const run = randomBytes(4).toString("hex");
const prefix = `nt-ci-sdk-${run}/`;
const ca = process.env.S3_CA_FILE ? readFileSync(process.env.S3_CA_FILE) : undefined;

const newClient = (ep = endpoint) =>
  new S3Client({ endpoint: ep, region: "us-east-1", forcePathStyle: true, credentials, maxAttempts: 1 });
const s3 = newClient();

let pass = 0, fail = 0;
const rec = (ok, id, detail = "") => {
  ok ? pass++ : fail++;
  console.log(`${ok ? "PASS" : "FAIL"} ${id}${detail ? " :: " + detail : ""}`);
};
const sha = (b) => createHash("sha256").update(b).digest("hex");
const status = (e) => e?.$metadata?.httpStatusCode ?? 0;
const desc = (e) => `${e?.name ?? "Error"} http=${status(e)}`;
async function expectDenied(id, fn) {
  try { await fn(); rec(false, id, "was allowed"); }
  catch (e) { rec(status(e) === 403, id, desc(e)); }
}
async function pool(items, n, fn) {
  let i = 0;
  await Promise.all(Array.from({ length: n }, async () => { while (i < items.length) { const k = i++; await fn(items[k], k); } }));
}
const created = new Set();
async function put(key, body, extra = {}) {
  created.add(key);
  return s3.send(new PutObjectCommand({ Bucket: bucket, Key: key, Body: body, ...extra }));
}
async function bodyOf(res) { return Buffer.from(await res.Body.transformToByteArray()); }

// ---- wire capture: a loopback proxy that records request headers and forwards untouched
function startProxy() {
  const target = new URL(endpoint);
  const seen = [];
  const mod = target.protocol === "https:" ? https : http;
  const srv = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const body = Buffer.concat(chunks);
      seen.push({ method: req.method, url: req.url, headers: { ...req.headers }, bodyLength: body.length, head: body.subarray(0, 64).toString("latin1") });
      const up = mod.request({ host: target.hostname, port: target.port, method: req.method, path: req.url, headers: req.headers, ca, servername: target.hostname }, (r) => {
        res.writeHead(r.statusCode ?? 502, r.headers);
        r.pipe(res);
      });
      up.on("error", () => { res.statusCode = 502; res.end(); });
      up.end(body);
    });
  });
  return new Promise((resolve) => srv.listen(0, "127.0.0.1", () => resolve({ srv, seen, port: srv.address().port })));
}

async function main() {
  // 1. HeadBucket
  try { const r = await s3.send(new HeadBucketCommand({ Bucket: bucket })); rec(r.$metadata.httpStatusCode === 200, "headbucket", "200"); }
  catch (e) { rec(false, "headbucket", desc(e)); return; }

  // 2. checksums on the wire
  if (!skip.has("capture")) {
    const px = await startProxy();
    const c2 = newClient(`http://127.0.0.1:${px.port}`);
    const key = `${prefix}capture-buffer`;
    created.add(key);
    try {
      await c2.send(new PutObjectCommand({ Bucket: bucket, Key: key, Body: Buffer.from("capture me") }));
      const r = px.seen.find((x) => x.method === "PUT");
      const h = r?.headers ?? {};
      const crc = h["x-amz-checksum-crc32"];
      rec(Boolean(crc) && h["x-amz-sdk-checksum-algorithm"] === "CRC32", "checksum-header-buffer",
        `x-amz-checksum-crc32=${crc} x-amz-sdk-checksum-algorithm=${h["x-amz-sdk-checksum-algorithm"]} content-sha256=${String(h["x-amz-content-sha256"]).slice(0, 24)}`);
      const g = await s3.send(new HeadObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: "ENABLED" }));
      rec(g.ChecksumCRC32 === crc, "checksum-stored-and-returned", `HeadObject ChecksumCRC32=${g.ChecksumCRC32}`);
    } catch (e) { rec(false, "checksum-header-buffer", desc(e)); }
    // stream body: the SDK sends a trailing checksum with aws-chunked
    px.seen.length = 0;
    const skey = `${prefix}capture-stream`;
    created.add(skey);
    const data = randomBytes(300000);
    try {
      await c2.send(new PutObjectCommand({ Bucket: bucket, Key: skey, Body: Readable.from([data]), ContentLength: data.length }));
      const r = px.seen.find((x) => x.method === "PUT");
      const h = r?.headers ?? {};
      const g = await bodyOf(await s3.send(new GetObjectCommand({ Bucket: bucket, Key: skey })));
      rec(sha(g) === sha(data), "checksum-trailer-stream-roundtrip",
        `content-encoding=${h["content-encoding"]} x-amz-trailer=${h["x-amz-trailer"]} content-sha256=${String(h["x-amz-content-sha256"]).slice(0, 40)}`);
    } catch (e) { rec(false, "checksum-trailer-stream-roundtrip", desc(e)); }
    px.srv.close();

    // wrong checksums must be refused and must not leave an object
    for (const [id, extra] of [["wrong-crc32", { ChecksumCRC32: "AAAAAA==" }], ["wrong-sha256", { ChecksumSHA256: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" }]]) {
      const k = `${prefix}${id}`;
      try { await s3.send(new PutObjectCommand({ Bucket: bucket, Key: k, Body: Buffer.from("payload"), ...extra })); rec(false, id, "was accepted"); created.add(k); }
      catch (e) {
        let absent = false;
        try { await s3.send(new HeadObjectCommand({ Bucket: bucket, Key: k })); } catch (e2) { absent = status(e2) === 404; }
        rec(status(e) === 400 && absent, id, `${desc(e)} object_absent=${absent}`);
      }
    }
  }

  // 3. sizes
  if (!skip.has("sizes")) {
    for (const [name, size] of [["0b", 0], ["1b", 1], ["5mb", 5 * 1024 * 1024], ["10mb", 10 * 1024 * 1024]]) {
      const key = `${prefix}size-${name}`;
      const body = randomBytes(size);
      try {
        const t0 = Date.now();
        const p = await put(key, body, { ContentType: "application/octet-stream", Metadata: { tipo: "documento" } });
        const h = await s3.send(new HeadObjectCommand({ Bucket: bucket, Key: key }));
        const g = await s3.send(new GetObjectCommand({ Bucket: bucket, Key: key }));
        const back = await bodyOf(g);
        rec(sha(back) === sha(body) && h.ContentLength === size && h.Metadata?.tipo === "documento" && g.ContentLength === size,
          `size-${name}`, `put=${p.$metadata.httpStatusCode} len=${h.ContentLength} sha_match=${sha(back) === sha(body)} etag=${h.ETag} ${Date.now() - t0} ms`);
      } catch (e) { rec(false, `size-${name}`, desc(e)); }
    }
  }

  // 4. tipo metadata
  if (!skip.has("meta")) {
    const cases = [
      ["ascii", "contrato"],
      ["empty", ""],
      ["spaces-and-symbols", "a b+c/d=e;f"],
      ["long-1024", "x".repeat(1024)],
      ["long-1900", "y".repeat(1900)],
      ["latin1", "ação-café"],
      ["utf8-cjk", "日本語-✓"],
      ["percent-encoded-utf8", encodeURIComponent("日本語-✓ ação")],
    ];
    for (const [name, value] of cases) {
      const key = `${prefix}meta-${name}`;
      // Raw non-ASCII header values are not valid S3 user metadata. MinIO behaves the same way as RustFS here.
      // The check passes when the value round-trips exactly or the request is refused with an error;
      // it fails only if a changed value is stored silently.
      const nonAscii = /[^\x20-\x7e]/.test(value);
      try {
        await put(key, Buffer.from("m"), { Metadata: { tipo: value } });
        const h = await s3.send(new HeadObjectCommand({ Bucket: bucket, Key: key }));
        const got = h.Metadata?.tipo;
        rec(got === value, `meta-${name}`, got === value ? `round trip exact (${value.length} chars)` : `sent ${JSON.stringify(value).slice(0, 40)} got ${JSON.stringify(got)?.slice(0, 60)}`);
      } catch (e) {
        rec(nonAscii, `meta-${name}`, `${nonAscii ? "refused, not stored (accepted behavior for raw non-ASCII): " : ""}${desc(e)} ${String(e?.message ?? "").slice(0, 80)}`);
      }
    }
  }

  // 5. listing
  if (!skip.has("list")) {
    const lp = `${prefix}list/`;
    const keys = Array.from({ length: listKeys }, (_, i) => `${lp}k${String(i).padStart(5, "0")}`);
    const decoys = Array.from({ length: 20 }, (_, i) => `${prefix}listother/d${i}`);
    const t0 = Date.now();
    try {
      await pool([...keys, ...decoys], 32, (k) => put(k, Buffer.from(k)));
      rec(true, "list-setup", `${keys.length + decoys.length} objects in ${Date.now() - t0} ms`);
    } catch (e) { rec(false, "list-setup", desc(e)); }
    async function listAll(max) {
      const out = []; let token; let pages = 0;
      do {
        const r = await s3.send(new ListObjectsV2Command({ Bucket: bucket, Prefix: lp, MaxKeys: max, ContinuationToken: token }));
        pages++;
        for (const o of r.Contents ?? []) out.push(o.Key);
        token = r.IsTruncated ? r.NextContinuationToken : undefined;
      } while (token);
      return { out, pages };
    }
    for (const max of [1000, 7, 2500]) {
      try {
        const { out, pages } = await listAll(max);
        const set = new Set(out);
        const missing = keys.filter((k) => !set.has(k)).length;
        const sorted = out.every((k, i) => i === 0 || out[i - 1] < k);
        rec(out.length === keys.length && set.size === out.length && missing === 0 && sorted, `list-max${max}`,
          `keys=${out.length} unique=${set.size} missing=${missing} pages=${pages} ascending=${sorted}`);
      } catch (e) { rec(false, `list-max${max}`, desc(e)); }
    }
    try {
      const a = (await listAll(1000)).out, b = (await listAll(333)).out;
      rec(a.length === b.length && a.every((k, i) => k === b[i]), "list-stable-order", "two listings with different page sizes are identical");
    } catch (e) { rec(false, "list-stable-order", desc(e)); }
    try {
      const r = await s3.send(new ListObjectsV2Command({ Bucket: bucket, Prefix: `${prefix}listother/` }));
      rec((r.Contents ?? []).length === 20 && (r.Contents ?? []).every((o) => o.Key.startsWith(`${prefix}listother/`)), "list-prefix-isolation", `keys=${(r.Contents ?? []).length}`);
    } catch (e) { rec(false, "list-prefix-isolation", desc(e)); }
    try {
      const r = await s3.send(new ListObjectsV2Command({ Bucket: bucket, Prefix: `${prefix}list/`, StartAfter: `${lp}k02497`, MaxKeys: 10 }));
      rec((r.Contents ?? []).map((o) => o.Key).join() === keys.slice(2498).slice(0, 10).join(), "list-startafter", `keys=${(r.Contents ?? []).length}`);
    } catch (e) { rec(false, "list-startafter", desc(e)); }
  }

  // 6. delete
  if (!skip.has("delete")) {
    const key = `${prefix}to-delete`;
    try {
      await put(key, Buffer.from("bye"));
      const d = await s3.send(new DeleteObjectCommand({ Bucket: bucket, Key: key }));
      let code = 0; try { await s3.send(new HeadObjectCommand({ Bucket: bucket, Key: key })); code = 200; } catch (e) { code = status(e); }
      let gcode = 0; try { await s3.send(new GetObjectCommand({ Bucket: bucket, Key: key })); gcode = 200; } catch (e) { gcode = status(e); }
      rec([200, 204].includes(d.$metadata.httpStatusCode) && code === 404 && gcode === 404, "delete-then-head-404", `delete=${d.$metadata.httpStatusCode} head=${code} get=${gcode}`);
      created.delete(key);
      const d2 = await s3.send(new DeleteObjectCommand({ Bucket: bucket, Key: key }));
      rec(d2.$metadata.httpStatusCode === 204, "delete-missing-key-204", String(d2.$metadata.httpStatusCode));
    } catch (e) { rec(false, "delete-then-head-404", desc(e)); }
    // overwrite then read straight away: the new bytes
    const ok = [];
    for (let i = 0; i < 20; i++) {
      const k = `${prefix}overwrite`; const v = randomBytes(2000 + i);
      await put(k, v); const g = await bodyOf(await s3.send(new GetObjectCommand({ Bucket: bucket, Key: k })));
      ok.push(sha(g) === sha(v));
    }
    rec(ok.every(Boolean), "overwrite-then-get-new-bytes", `${ok.filter(Boolean).length} of ${ok.length}`);
  }

  // 7. denied
  if (!skip.has("denied")) {
    const k = `nt-ci-denied-${run}`;
    await expectDenied("denied-other-bucket-put", () => s3.send(new PutObjectCommand({ Bucket: other, Key: k, Body: Buffer.from("x") })));
    await expectDenied("denied-other-bucket-get", () => s3.send(new GetObjectCommand({ Bucket: other, Key: k })));
    await expectDenied("denied-other-bucket-list", () => s3.send(new ListObjectsV2Command({ Bucket: other })));
    await expectDenied("denied-other-bucket-head", () => s3.send(new HeadBucketCommand({ Bucket: other })));
    // Without a real second bucket (S3_OTHER_BUCKET unset) the name does not exist, and DeleteObject then answers 404
    // where the other calls answer 403 (a known deviation); accept either in that case.
    try { await s3.send(new DeleteObjectCommand({ Bucket: other, Key: k })); rec(false, "denied-other-bucket-delete", "was allowed"); }
    catch (e) { rec(status(e) === 403 || (!process.env.S3_OTHER_BUCKET && status(e) === 404), "denied-other-bucket-delete", desc(e)); }
    await expectDenied("denied-create-bucket", () => s3.send(new CreateBucketCommand({ Bucket: `nt-ci-new-${run}` })));
    await expectDenied("denied-delete-bucket", () => s3.send(new DeleteBucketCommand({ Bucket: bucket })));
    await expectDenied("denied-put-bucket-policy", () => s3.send(new PutBucketPolicyCommand({ Bucket: bucket, Policy: JSON.stringify({ Version: "2012-10-17", Statement: [{ Effect: "Allow", Principal: "*", Action: "s3:GetObject", Resource: `arn:aws:s3:::${bucket}/*` }] }) })));
    await expectDenied("denied-get-bucket-policy", () => s3.send(new GetBucketPolicyCommand({ Bucket: bucket })));
    await expectDenied("denied-put-bucket-versioning", () => s3.send(new PutBucketVersioningCommand({ Bucket: bucket, VersioningConfiguration: { Status: "Enabled" } })));
    try {
      const r = await s3.send(new ListBucketsCommand({}));
      const names = (r.Buckets ?? []).map((b) => b.Name);
      rec(names.every((n) => n === bucket), "list-buckets-only-own", `buckets=${names.length}`);
    } catch (e) { rec(status(e) === 403, "list-buckets-only-own", desc(e)); }
  }
}

try { await main(); } catch (e) { rec(false, "battery-aborted", String(e?.message ?? e).slice(0, 200)); }
// cleanup: every key this run created
try {
  const keys = [...created];
  let n = 0;
  for (let i = 0; i < keys.length; i += 1000) {
    const r = await s3.send(new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects: keys.slice(i, i + 1000).map((Key) => ({ Key })), Quiet: true } }));
    n += keys.slice(i, i + 1000).length - (r.Errors?.length ?? 0);
  }
  const left = await s3.send(new ListObjectsV2Command({ Bucket: bucket, Prefix: prefix, MaxKeys: 5 }));
  rec((left.Contents ?? []).length === 0, "cleanup", `deleted ${n} keys, left under ${prefix}: ${(left.Contents ?? []).length}`);
} catch (e) { rec(false, "cleanup", desc(e)); }
console.log(`RESULT ${fail === 0 ? "PASS" : "FAIL"} pass=${pass} fail=${fail}`);
process.exit(fail === 0 ? 0 : 1);
