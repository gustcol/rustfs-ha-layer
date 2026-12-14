"""Small SigV4 client for the S3 API and the RustFS admin API, standard library only.

Used by init.py and by the test tools. Never prints credentials.
"""
from __future__ import annotations

import datetime
import hashlib
import hmac
import http.client
import json
import ssl
import time
from urllib.parse import quote, urlsplit

ADMIN = "/rustfs/admin/v3"


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _hmac(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def _enc(value: str) -> str:
    return quote(value, safe="-_.~")


class Response:
    def __init__(self, status: int, headers: dict[str, str], body: bytes) -> None:
        self.status = status
        self.headers = headers
        self.body = body

    @property
    def text(self) -> str:
        return self.body.decode("utf-8", "replace")

    def error_code(self) -> str:
        """S3 error code from an XML error body, or an empty string."""
        t = self.text
        a = t.find("<Code>")
        b = t.find("</Code>")
        if a >= 0 and b > a:
            return t[a + 6 : b]
        return ""


class Client:
    def __init__(self, endpoint: str, access: str = "", secret: str = "", ca_file: str = "", region: str = "us-east-1", timeout: float = 30.0, service: str = "s3") -> None:
        u = urlsplit(endpoint)
        self.scheme = u.scheme or "http"
        self.host = u.hostname or ""
        self.port = u.port or (443 if self.scheme == "https" else 80)
        self.access = access
        self.secret = secret
        self.region = region
        self.service = service
        self.timeout = timeout
        self.ctx: ssl.SSLContext | None = None
        if self.scheme == "https":
            self.ctx = ssl.create_default_context(cafile=ca_file or None)

    @property
    def host_header(self) -> str:
        default = 443 if self.scheme == "https" else 80
        return self.host if self.port == default else f"{self.host}:{self.port}"

    def request(
        self,
        method: str,
        path: str,
        query: dict[str, str] | None = None,
        body: bytes = b"",
        headers: dict[str, str] | None = None,
        anonymous: bool = False,
        unsigned_headers: dict[str, str] | None = None,
        now: datetime.datetime | None = None,
    ) -> Response:
        """Send a signed request. `now` overrides the signing time (for clock skew tests)."""
        query = query or {}
        hdrs = {k.lower(): v for k, v in (headers or {}).items()}
        canon_path = quote(path, safe="/~")
        pairs = sorted((_enc(k), _enc(v)) for k, v in query.items())
        canon_query = "&".join(f"{k}={v}" for k, v in pairs)
        if not anonymous:
            now = now or datetime.datetime.now(datetime.timezone.utc)
            amz_date = now.strftime("%Y%m%dT%H%M%SZ")
            day = now.strftime("%Y%m%d")
            payload_hash = _sha256(body)
            hdrs["host"] = self.host_header
            hdrs["x-amz-date"] = amz_date
            hdrs["x-amz-content-sha256"] = payload_hash
            names = sorted(hdrs)
            canon_headers = "".join(f"{n}:{hdrs[n].strip()}\n" for n in names)
            signed = ";".join(names)
            canonical = "\n".join([method, canon_path, canon_query, canon_headers, signed, payload_hash])
            scope = f"{day}/{self.region}/{self.service}/aws4_request"
            sts = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, _sha256(canonical.encode())])
            k = _hmac(("AWS4" + self.secret).encode(), day)
            k = _hmac(k, self.region)
            k = _hmac(k, self.service)
            k = _hmac(k, "aws4_request")
            sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
            hdrs["authorization"] = f"AWS4-HMAC-SHA256 Credential={self.access}/{scope}, SignedHeaders={signed}, Signature={sig}"
        # sent as given and left out of the signature (for tests of what a proxy or server does with a header)
        hdrs.update(unsigned_headers or {})
        target = canon_path + (f"?{canon_query}" if canon_query else "")
        conn: http.client.HTTPConnection
        if self.scheme == "https":
            conn = http.client.HTTPSConnection(self.host, self.port, timeout=self.timeout, context=self.ctx)
        else:
            conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
        try:
            conn.request(method, target, body=body if body else None, headers=hdrs)
            r = conn.getresponse()
            data = r.read()
            return Response(r.status, {k.lower(): v for k, v in r.getheaders()}, data)
        finally:
            conn.close()

    # ---- admin API
    def admin(self, method: str, name: str, query: dict[str, str] | None = None, body: object | None = None) -> Response:
        raw = json.dumps(body).encode() if body is not None else b""
        return self.request(method, f"{ADMIN}/{name}", query, raw, {"content-type": "application/json"})

    # ---- helpers
    def wait_ready(self, seconds: float) -> bool:
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            try:
                if self.request("GET", "/health/ready", anonymous=True).status == 200:
                    return True
            except OSError:
                pass
            time.sleep(1)
        return False
