"""Write canary for a RustFS cluster behind HAProxy.

RustFS 1.0.7 answers 200 on /health/ready while every write fails with 503
(write quorum lost, or a full drive). This sidecar finds out by doing what a
client does: for every node it PUTs a small object and DELETEs it again, with
signed requests, directly against that node. The result is offered two ways:

* HAProxy agent-check: HAProxy connects to the agent port, sends the node name
  (the "agent-send" string) and reads one line: "up" or "down # reason".
* Prometheus text format on /metrics, plus /healthz and /status (JSON).

Credentials come from files only. Nothing secret is logged or exported.
Standard library only.
"""

from __future__ import annotations

import datetime
import hashlib
import hmac
import http.client
import http.server
import json
import os
import socketserver
import sys
import threading
import time
import urllib.parse
from dataclasses import dataclass, field
from typing import cast


def env(name: str, default: str) -> str:
    return os.environ.get(name, default)


def read_secret(path: str) -> str:
    with open(path, encoding="utf-8") as handle:
        value = handle.read().strip()
    if not value:
        raise SystemExit(f"canary: credential file {os.path.basename(path)} is empty")
    return value


def log(message: str) -> None:
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"{stamp} canary: {message}", flush=True)


def _hmac(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def sign(
    method: str,
    host: str,
    path: str,
    query: str,
    body: bytes,
    access_key: str,
    secret_key: str,
    region: str,
    extra: dict[str, str] | None = None,
) -> dict[str, str]:
    """AWS Signature Version 4 headers for service s3, path-style. "extra" headers are signed and returned."""
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    day = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(body).hexdigest()
    canonical_path = urllib.parse.quote(path, safe="/-_.~")
    headers = {"host": host, "x-amz-content-sha256": payload_hash, "x-amz-date": amz_date}
    for name, value in (extra or {}).items():
        headers[name.lower()] = value
    signed = ";".join(sorted(headers))
    canonical_headers = "".join(f"{k}:{headers[k]}\n" for k in sorted(headers))
    canonical = "\n".join([method, canonical_path, query, canonical_headers, signed, payload_hash])
    scope = f"{day}/{region}/s3/aws4_request"
    to_sign = "\n".join(
        ["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode("utf-8")).hexdigest()]
    )
    k = _hmac(("AWS4" + secret_key).encode("utf-8"), day)
    k = _hmac(k, region)
    k = _hmac(k, "s3")
    k = _hmac(k, "aws4_request")
    signature = hmac.new(k, to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    out = {
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amz_date,
        "Authorization": (
            f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, SignedHeaders={signed}, Signature={signature}"
        ),
    }
    out.update(extra or {})
    if body:
        out["Content-Length"] = str(len(body))
    return out


@dataclass
class NodeState:
    name: str
    write_ok: bool = True  # optimistic until proven otherwise: matches the plain readiness check
    put_ok: bool = False
    delete_ok: bool = False
    put_seconds: float = 0.0
    delete_seconds: float = 0.0
    consecutive_fail: int = 0
    consecutive_ok: int = 0
    last_probe: float = 0.0
    last_ok_time: float = 0.0
    last_error: str = "not probed yet"
    probes_total: int = 0
    failures_total: int = 0
    flips_total: int = 0
    sse_ok: int = -1  # -1 not probed, 0 failed, 1 worked
    sse_error: str = ""
    lock: threading.Lock = field(default_factory=threading.Lock)


class Canary:
    def __init__(self) -> None:
        self.access_key = read_secret(env("CANARY_ACCESS_KEY_FILE", "/run/secrets/access_key"))
        self.secret_key = read_secret(env("CANARY_SECRET_KEY_FILE", "/run/secrets/secret_key"))
        self.region = env("CANARY_REGION", "us-east-1")
        self.bucket = env("CANARY_BUCKET", "ha-canary")
        self.interval = float(env("CANARY_INTERVAL", "1"))
        self.timeout = float(env("CANARY_TIMEOUT", "3"))
        self.fall = int(env("CANARY_FALL", "2"))
        self.rise = int(env("CANARY_RISE", "2"))
        self.size = int(env("CANARY_OBJECT_BYTES", "4096"))
        # Optional encrypted probe: "AES256" (SSE-S3) or "aws:kms" (with CANARY_SSE_KEY_ID). It never
        # changes the agent answer: a KMS outage must not stop plain writes.
        self.sse = env("CANARY_SSE", "")
        self.sse_key_id = env("CANARY_SSE_KEY_ID", "")
        self.stale_after = float(env("CANARY_STALE_AFTER", str(max(10.0, self.interval * 5 + self.timeout))))
        nodes = [n.strip() for n in env("CANARY_NODES", "node0:9000,node1:9000,node2:9000,node3:9000").split(",")]
        self.targets: dict[str, str] = {}
        for target in nodes:
            if target:
                self.targets[target.split(":")[0]] = target
        self.state = {name: NodeState(name) for name in self.targets}
        self.stop = threading.Event()
        self.bucket_ready = False
        self.bucket_lock = threading.Lock()
        self.started = time.time()

    # -- one signed request -------------------------------------------------
    def request(self, target: str, method: str, path: str, query: str = "", body: bytes = b"",
                extra: dict[str, str] | None = None) -> tuple[int, str]:
        headers = sign(method, target, path, query, body, self.access_key, self.secret_key, self.region, extra)
        conn = http.client.HTTPConnection(target, timeout=self.timeout)
        try:
            url = path + (("?" + query) if query else "")
            conn.request(method, urllib.parse.quote(url, safe="/-_.~?=&"), body=body or None, headers=headers)
            resp = conn.getresponse()
            data = resp.read(2048).decode("utf-8", "replace")
            return resp.status, data
        finally:
            conn.close()

    def ensure_bucket(self, target: str) -> None:
        with self.bucket_lock:
            if self.bucket_ready:
                return
            status, _ = self.request(target, "HEAD", f"/{self.bucket}")
            if status == 200:
                self.bucket_ready = True
                return
            if status == 404:
                status, _ = self.request(target, "PUT", f"/{self.bucket}")
                if status in (200, 409):
                    self.bucket_ready = True
                    log(f"canary bucket {self.bucket} created")
                    return
                raise RuntimeError(f"create bucket: HTTP {status}")
            raise RuntimeError(f"head bucket: HTTP {status}")

    def probe(self, node: NodeState) -> None:
        target = self.targets[node.name]
        key = f"/{self.bucket}/probe-{node.name}"
        body = os.urandom(self.size)
        put_ok = delete_ok = False
        put_s = delete_s = 0.0
        error = ""
        try:
            if not self.bucket_ready:
                self.ensure_bucket(target)
            t0 = time.monotonic()
            status, text = self.request(target, "PUT", key, body=body)
            put_s = time.monotonic() - t0
            put_ok = status == 200
            if not put_ok:
                error = f"PUT HTTP {status}" + (" " + _code(text) if _code(text) else "")
            t0 = time.monotonic()
            status, text = self.request(target, "DELETE", key)
            delete_s = time.monotonic() - t0
            delete_ok = status in (200, 204)
            if not delete_ok and not error:
                error = f"DELETE HTTP {status}" + (" " + _code(text) if _code(text) else "")
        except (OSError, http.client.HTTPException, RuntimeError) as exc:
            error = f"{type(exc).__name__}"
        ok = put_ok and delete_ok
        with node.lock:
            node.probes_total += 1
            node.put_ok, node.delete_ok = put_ok, delete_ok
            node.put_seconds, node.delete_seconds = put_s, delete_s
            node.last_probe = time.time()
            before = node.write_ok
            if ok:
                node.consecutive_ok += 1
                node.consecutive_fail = 0
                node.last_ok_time = node.last_probe
                node.last_error = ""
                if not node.write_ok and node.consecutive_ok >= self.rise:
                    node.write_ok = True
            else:
                node.failures_total += 1
                node.consecutive_fail += 1
                node.consecutive_ok = 0
                node.last_error = error or "probe failed"
                if node.write_ok and node.consecutive_fail >= self.fall:
                    node.write_ok = False
            if node.write_ok != before:
                node.flips_total += 1
                log(f"{node.name} write {'recovered' if node.write_ok else 'LOST'} ({node.last_error or 'ok'})")

    def probe_sse(self, node: NodeState) -> None:
        target = self.targets[node.name]
        key = f"/{self.bucket}/probe-sse-{node.name}"
        extra = {"x-amz-server-side-encryption": self.sse}
        if self.sse == "aws:kms" and self.sse_key_id:
            extra["x-amz-server-side-encryption-aws-kms-key-id"] = self.sse_key_id
        error = ""
        ok = False
        try:
            status, text = self.request(target, "PUT", key, body=os.urandom(1024), extra=extra)
            if status != 200:
                error = f"SSE PUT HTTP {status} {_code(text)}".strip()
            else:
                status, text = self.request(target, "GET", key)
                ok = status == 200
                if not ok:
                    error = f"SSE GET HTTP {status} {_code(text)}".strip()
                self.request(target, "DELETE", key)
        except (OSError, http.client.HTTPException) as exc:
            error = type(exc).__name__
        with node.lock:
            node.sse_ok = int(ok)
            node.sse_error = error

    def loop(self, node: NodeState) -> None:
        while not self.stop.is_set():
            began = time.monotonic()
            self.probe(node)
            if self.sse:
                self.probe_sse(node)
            self.stop.wait(max(0.05, self.interval - (time.monotonic() - began)))

    # -- reading the state ----------------------------------------------------
    def agent_answer(self, name: str) -> str:
        node = self.state.get(name)
        if node is None:
            return "down # unknown node"
        with node.lock:
            if time.time() - node.last_probe > self.stale_after and node.last_probe > 0:
                return "down # canary probe is stale"
            if node.write_ok:
                return "up"
            return "down # " + _clean(node.last_error)

    def metrics(self) -> str:
        lines = [
            "# HELP rustfs_canary_write_ok 1 when the node accepted a canary PUT and DELETE (debounced).",
            "# TYPE rustfs_canary_write_ok gauge",
        ]
        now = time.time()
        rows = []
        for node in self.state.values():
            with node.lock:
                rows.append(
                    (
                        node.name,
                        int(node.write_ok),
                        int(node.put_ok),
                        int(node.delete_ok),
                        node.put_seconds,
                        node.delete_seconds,
                        node.probes_total,
                        node.failures_total,
                        node.flips_total,
                        (now - node.last_probe) if node.last_probe else -1.0,
                    )
                )
        spec = [
            ("rustfs_canary_write_ok", 1, "gauge", None),
            ("rustfs_canary_last_put_ok", 2, "gauge", "1 when the last canary PUT succeeded."),
            ("rustfs_canary_last_delete_ok", 3, "gauge", "1 when the last canary DELETE succeeded."),
            ("rustfs_canary_put_seconds", 4, "gauge", "Duration of the last canary PUT."),
            ("rustfs_canary_delete_seconds", 5, "gauge", "Duration of the last canary DELETE."),
            ("rustfs_canary_probes_total", 6, "counter", "Canary probes made."),
            ("rustfs_canary_probe_failures_total", 7, "counter", "Canary probes that failed."),
            ("rustfs_canary_write_state_changes_total", 8, "counter", "Times the debounced write state changed."),
            ("rustfs_canary_last_probe_age_seconds", 9, "gauge", "Seconds since the last probe finished, -1 if none yet."),
        ]
        out: list[str] = []
        for metric, idx, kind, helptext in spec:
            if helptext:
                out.append(f"# HELP {metric} {helptext}")
            else:
                out.append(lines[0])
            out.append(f"# TYPE {metric} {kind}")
            for row in rows:
                value = row[idx]
                text = f"{value:.4f}" if isinstance(value, float) else str(value)
                out.append(f'{metric}{{node="{row[0]}"}} {text}')
        if self.sse:
            out.append("# HELP rustfs_canary_sse_ok 1 when an encrypted PUT and GET worked, 0 when not.")
            out.append("# TYPE rustfs_canary_sse_ok gauge")
            for node in self.state.values():
                with node.lock:
                    if node.sse_ok >= 0:
                        out.append(f'rustfs_canary_sse_ok{{node="{node.name}"}} {node.sse_ok}')
        out.append("# HELP rustfs_canary_uptime_seconds Seconds since the canary started.")
        out.append("# TYPE rustfs_canary_uptime_seconds gauge")
        out.append(f"rustfs_canary_uptime_seconds {time.time() - self.started:.0f}")
        return "\n".join(out) + "\n"

    def status(self) -> dict[str, object]:
        result: dict[str, object] = {}
        for node in self.state.values():
            with node.lock:
                result[node.name] = {
                    "write_ok": node.write_ok,
                    "put_ok": node.put_ok,
                    "delete_ok": node.delete_ok,
                    "last_error": node.last_error,
                    "probes": node.probes_total,
                }
        return result


def _code(xml: str) -> str:
    start = xml.find("<Code>")
    end = xml.find("</Code>")
    if start >= 0 and end > start:
        return _clean(xml[start + 6 : end])
    return ""


def _clean(text: str) -> str:
    return "".join(c if c.isalnum() or c in " ._:-" else "_" for c in text)[:80]


class AgentHandler(socketserver.StreamRequestHandler):
    def handle(self) -> None:
        self.request.settimeout(2.0)
        try:
            line = self.rfile.readline(64).decode("ascii", "replace").strip()
        except OSError:
            return
        answer = cast("AgentServer", self.server).canary.agent_answer(line)
        try:
            self.wfile.write((answer + "\n").encode("ascii", "replace"))
        except OSError:
            return


class AgentServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, addr: tuple[str, int], canary: Canary) -> None:
        super().__init__(addr, AgentHandler)
        self.canary = canary


class WebHandler(http.server.BaseHTTPRequestHandler):
    canary: Canary

    def do_GET(self) -> None:  # noqa: N802 (stdlib name)
        if self.path == "/metrics":
            body, ctype = self.canary.metrics().encode(), "text/plain; version=0.0.4"
        elif self.path == "/status":
            body, ctype = json.dumps(self.canary.status(), indent=1).encode(), "application/json"
        elif self.path == "/healthz":
            body, ctype = b"ok\n", "text/plain"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return


def main() -> int:
    canary = Canary()
    log(f"nodes={','.join(canary.targets)} bucket={canary.bucket} interval={canary.interval}s fall={canary.fall} rise={canary.rise}")
    for node in canary.state.values():
        threading.Thread(target=canary.loop, args=(node,), daemon=True).start()
    agent = AgentServer((env("CANARY_AGENT_BIND", "127.0.0.1"), int(env("CANARY_AGENT_PORT", "9100"))), canary)
    threading.Thread(target=agent.serve_forever, daemon=True).start()
    WebHandler.canary = canary
    web = http.server.ThreadingHTTPServer((env("CANARY_METRICS_BIND", "0.0.0.0"), int(env("CANARY_METRICS_PORT", "9101"))), WebHandler)
    try:
        web.serve_forever()
    except KeyboardInterrupt:
        pass
    canary.stop.set()
    return 0


if __name__ == "__main__":
    sys.exit(main())
