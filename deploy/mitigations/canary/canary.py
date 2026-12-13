"""Write canary for a RustFS cluster behind HAProxy.

RustFS 1.0.7 answers 200 on /health/ready while every write fails with 503
(write quorum lost, or a full drive). This sidecar finds out by doing what a
client does: for every node it PUTs a small object and DELETEs it again, with
signed requests, directly against that node. The result is offered two ways:

* HAProxy health check: a tiny HTTP server on 127.0.0.1 answers GET /node/<name>
  with 200 (the node took the canary PUT and DELETE) or 503 (it did not, the
  probe is stale, or nothing was probed yet). HAProxy uses it as the health check of
  the write backend, so a dead, hung or overloaded canary makes the check fail and
  writes are refused at once (fail closed). A plain agent-check would keep the last
  state when the agent is silent, which is the wrong way round here.
* Prometheus text format on /metrics, plus /healthz and /status (JSON), on
  127.0.0.1 only. HAProxy publishes them behind a bearer token.

"canary.py init" creates the canary user and a policy limited to the canary bucket
with the root key, then exits. The probe loop never sees the root key.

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
import selectors
import socket
import ssl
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


def tls_context() -> ssl.SSLContext | None:
    """TLS to the nodes: CANARY_SCHEME=https needs CANARY_CA_FILE. The server certificate is always verified
    (chain and host name, the host name is the node name); there is no switch to turn that off."""
    scheme = env("CANARY_SCHEME", "http")
    if scheme == "http":
        return None
    if scheme != "https":
        raise SystemExit("canary: CANARY_SCHEME must be http or https")
    ca_file = env("CANARY_CA_FILE", "")
    if not ca_file:
        raise SystemExit("canary: CANARY_SCHEME=https needs CANARY_CA_FILE")
    context = ssl.create_default_context(ssl.Purpose.SERVER_AUTH, cafile=ca_file)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    return context


def connect(target: str, timeout: float, context: ssl.SSLContext | None) -> http.client.HTTPConnection:
    if context is None:
        return http.client.HTTPConnection(target, timeout=timeout)
    return http.client.HTTPSConnection(target, timeout=timeout, context=context)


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
    write_ok: bool = False  # fail closed until the first probes have passed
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
        self.access_key = read_secret(env("CANARY_ACCESS_KEY_FILE", "/run/secrets/canary_access_key"))
        self.secret_key = read_secret(env("CANARY_SECRET_KEY_FILE", "/run/secrets/canary_secret_key"))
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
        self.tls = tls_context()
        self.stop = threading.Event()
        self.bucket_ready = False
        self.bucket_lock = threading.Lock()
        self.started = time.time()

    # -- one signed request -------------------------------------------------
    def request(self, target: str, method: str, path: str, query: str = "", body: bytes = b"",
                extra: dict[str, str] | None = None) -> tuple[int, str]:
        headers = sign(method, target, path, query, body, self.access_key, self.secret_key, self.region, extra)
        conn = connect(target, self.timeout, self.tls)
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
        except Exception as exc:  # any failure of the probe itself counts as "cannot write"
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
        except Exception as exc:
            error = type(exc).__name__
        with node.lock:
            node.sse_ok = int(ok)
            node.sse_error = error

    def loop(self, node: NodeState) -> None:
        while not self.stop.is_set():
            began = time.monotonic()
            try:
                self.probe(node)
                if self.sse:
                    self.probe_sse(node)
            except Exception as exc:  # never let the loop die silently: the stale check turns it into "down"
                log(f"{node.name} probe loop error: {type(exc).__name__}")
            self.stop.wait(max(0.05, self.interval - (time.monotonic() - began)))

    # -- reading the state ----------------------------------------------------
    def check_answer(self, name: str) -> tuple[int, str]:
        """HTTP status and one-line text for the HAProxy health check of one node. Anything but a fresh,
        passing probe is a 503, so HAProxy takes the node out of the write backend."""
        node = self.state.get(name)
        if node is None:
            return 503, "down # unknown node"
        with node.lock:
            if node.last_probe == 0:
                return 503, "down # not probed yet"
            if time.time() - node.last_probe > self.stale_after:
                return 503, "down # canary probe is stale"
            if node.write_ok:
                return 200, "up"
            return 503, "down # " + _clean(node.last_error)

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


class CheckServer:
    """The HAProxy health check endpoint, one thread, no blocking on any client.

    Connections are handled with a selector: a client that sends nothing, or sends slowly, only costs a
    table entry for CHECK_IDLE seconds and never delays an answer to another client. At most
    CHECK_MAX_CONNECTIONS are open; when the table is full the oldest connection is dropped, so a flood of
    idle connections cannot lock out the real check. A request is "GET /node/<name>"; the answer is one
    small HTTP response and the connection is closed. Reachable only on loopback in the HAProxy namespace."""

    def __init__(self, addr: tuple[str, int], canary: Canary) -> None:
        self.canary = canary
        self.idle = float(env("CANARY_CHECK_IDLE", "0.5"))
        self.limit = int(env("CANARY_CHECK_MAX_CONNECTIONS", "64"))
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(addr)
        self.listener.listen(32)
        self.listener.setblocking(False)

    def answer(self, request: bytes) -> bytes:
        parts = request.split(b"\n", 1)[0].decode("ascii", "replace").split()
        try:
            if len(parts) >= 2 and parts[0] in ("GET", "HEAD") and parts[1].startswith("/node/"):
                status, text = self.canary.check_answer(parts[1][len("/node/") :])
            else:
                status, text = 404, "not found"
        except Exception:  # a failing canary must say "down", not stay silent
            status, text = 503, "down # internal error"
        reason = {200: "OK", 404: "Not Found", 503: "Service Unavailable"}.get(status, "Error")
        body = (text + "\n").encode("ascii", "replace")
        head = f"HTTP/1.1 {status} {reason}\r\nContent-Type: text/plain\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n"
        return head.encode("ascii") + (b"" if parts[:1] == ["HEAD"] else body)

    def serve_forever(self) -> None:
        sel = selectors.DefaultSelector()
        sel.register(self.listener, selectors.EVENT_READ)
        pending: dict[socket.socket, tuple[bytearray, float]] = {}

        def drop(conn: socket.socket) -> None:
            pending.pop(conn, None)
            try:
                sel.unregister(conn)
            except (KeyError, ValueError):
                pass
            conn.close()

        while not self.canary.stop.is_set():
            for key, _ in sel.select(timeout=0.2):
                if key.fileobj is self.listener:
                    while True:
                        try:
                            conn, _addr = self.listener.accept()
                        except OSError:
                            break
                        if len(pending) >= self.limit:
                            drop(next(iter(pending)))
                        conn.setblocking(False)
                        pending[conn] = (bytearray(), time.monotonic() + self.idle)
                        sel.register(conn, selectors.EVENT_READ)
                    continue
                conn = cast("socket.socket", key.fileobj)
                if conn not in pending:
                    continue
                buf, deadline = pending[conn]
                try:
                    chunk = conn.recv(1024)
                except BlockingIOError:
                    continue
                except OSError:
                    drop(conn)
                    continue
                if not chunk:
                    drop(conn)
                    continue
                buf += chunk
                if b"\r\n\r\n" in buf or b"\n\n" in buf or len(buf) >= 4096:
                    try:
                        conn.settimeout(0.2)
                        conn.sendall(self.answer(bytes(buf)))
                    except OSError:
                        pass
                    drop(conn)
            now = time.monotonic()
            for conn in [c for c, (_b, dl) in pending.items() if dl < now]:
                drop(conn)


class WebHandler(http.server.BaseHTTPRequestHandler):
    canary: Canary
    timeout = 3.0  # seconds per socket operation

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


class WebServer(http.server.ThreadingHTTPServer):
    """Threaded, but with a hard cap on concurrent connections: a client over the cap is closed at once."""

    daemon_threads = True
    request_queue_size = 16

    def __init__(self, addr: tuple[str, int], limit: int) -> None:
        super().__init__(addr, WebHandler)
        self.slots = threading.BoundedSemaphore(limit)

    def process_request(self, request: socket.socket | tuple[bytes, socket.socket], client_address: object) -> None:
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request: socket.socket | tuple[bytes, socket.socket], client_address: object) -> None:
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()


# -- one-time setup: canary user and policy ----------------------------------------------------------
POLICY_NAME = "ha-canary-probe"


def admin_call(
    target: str, method: str, path: str, query: str, body: bytes, ak: str, sk: str, region: str, context: ssl.SSLContext | None
) -> tuple[int, str]:
    headers = sign(method, target, path, query, body, ak, sk, region)
    if body:
        headers["Content-Type"] = "application/json"
    conn = connect(target, 10, context)
    try:
        conn.request(method, path + (("?" + query) if query else ""), body=body or None, headers=headers)
        resp = conn.getresponse()
        return resp.status, resp.read(2048).decode("utf-8", "replace")
    finally:
        conn.close()


def init_user() -> int:
    """Create the bucket, the canary user and a policy that only allows what the probe does."""
    root_ak = read_secret(env("CANARY_ROOT_ACCESS_KEY_FILE", "/run/secrets/access_key"))
    root_sk = read_secret(env("CANARY_ROOT_SECRET_KEY_FILE", "/run/secrets/secret_key"))
    user = read_secret(env("CANARY_ACCESS_KEY_FILE", "/run/secrets/canary_access_key"))
    user_secret = read_secret(env("CANARY_SECRET_KEY_FILE", "/run/secrets/canary_secret_key"))
    bucket = env("CANARY_BUCKET", "ha-canary")
    region = env("CANARY_REGION", "us-east-1")
    context = tls_context()
    targets = [n.strip() for n in env("CANARY_NODES", "node0:9000,node1:9000,node2:9000,node3:9000").split(",") if n.strip()]
    policy = json.dumps(
        {
            "Version": "2012-10-17",
            "Statement": [
                {"Effect": "Allow", "Action": ["s3:ListBucket"], "Resource": [f"arn:aws:s3:::{bucket}"]},
                {
                    "Effect": "Allow",
                    "Action": ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"],
                    "Resource": [f"arn:aws:s3:::{bucket}/*"],
                },
            ],
        }
    ).encode()
    user_body = json.dumps({"secretKey": user_secret, "status": "enabled"}).encode()
    steps = [
        ("bucket", "PUT", f"/{bucket}", "", b""),
        ("user", "PUT", "/rustfs/admin/v3/add-user", f"accessKey={user}", user_body),
        ("policy", "PUT", "/rustfs/admin/v3/add-canned-policy", f"name={POLICY_NAME}", policy),
        (
            "attach",
            "PUT",
            "/rustfs/admin/v3/set-user-or-group-policy",
            f"isGroup=false&policyName={POLICY_NAME}&userOrGroup={user}",
            b"",
        ),
    ]
    deadline = time.monotonic() + float(env("CANARY_INIT_TIMEOUT", "180"))
    last = "no attempt"
    while time.monotonic() < deadline:
        for target in targets:
            done = []
            try:
                for name, method, path, query, body in steps:
                    status, text = admin_call(target, method, path, query, body, root_ak, root_sk, region, context)
                    # 409 on the bucket means it exists already.
                    if status in (200, 201, 204) or (name == "bucket" and status == 409):
                        done.append(name)
                        continue
                    last = f"{name}: HTTP {status} {_code(text)}".strip()
                    break
            except (OSError, http.client.HTTPException) as exc:
                last = f"{target}: {type(exc).__name__}"
            if len(done) == len(steps):
                log(f"init: bucket {bucket}, user and policy {POLICY_NAME} are in place")
                return 0
        time.sleep(3)
    log(f"init failed, last error: {last}")
    return 1


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] == "init":
        return init_user()
    canary = Canary()
    log(f"nodes={','.join(canary.targets)} bucket={canary.bucket} interval={canary.interval}s fall={canary.fall} rise={canary.rise}")
    for node in canary.state.values():
        threading.Thread(target=canary.loop, args=(node,), daemon=True).start()
    check = CheckServer((env("CANARY_AGENT_BIND", "127.0.0.1"), int(env("CANARY_AGENT_PORT", "9100"))), canary)
    threading.Thread(target=check.serve_forever, daemon=True).start()
    WebHandler.canary = canary
    web = WebServer(
        (env("CANARY_METRICS_BIND", "127.0.0.1"), int(env("CANARY_METRICS_PORT", "9101"))),
        int(env("CANARY_WEB_MAX_CONNECTIONS", "8")),
    )
    try:
        web.serve_forever()
    except KeyboardInterrupt:
        pass
    canary.stop.set()
    return 0


if __name__ == "__main__":
    sys.exit(main())
