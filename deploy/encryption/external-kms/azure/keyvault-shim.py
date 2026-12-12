"""Compatibility shim between OpenBao's Azure Key Vault seal and Lowkey Vault. Test profile only.

The seal calls  POST /keys/<name>/wrapkey  and  /unwrapkey  without a key version, which real Azure
Key Vault resolves to the latest version. Lowkey Vault 7.3.x only knows the form with a version
(/keys/<name>/<version>/wrapkey) and answers the versionless form with 405, because it reads
"wrapkey" as a version. This shim terminates TLS for the vault host name, looks up the latest
version of the key, and forwards the request with the version in the path. Everything else is
passed through unchanged. It has no role outside this test.
"""
import http.server
import json
import re
import ssl
import sys
import urllib.error
import urllib.request

UPSTREAM = "https://lowkey:8443"
VAULT_HOST = "extkms.vault.azure.net:8443"
OPS = r"(wrapkey|unwrapkey|encrypt|decrypt|sign|verify)"
PATTERN = re.compile(r"^/keys/([^/?]+)/" + OPS + r"(\?.*)?$")
CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE


def call(method, path, headers, body):
    req = urllib.request.Request(UPSTREAM + path, data=body, method=method)
    for k, v in headers.items():
        req.add_header(k, v)
    req.add_header("Host", VAULT_HOST)
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=30) as r:
            return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        sys.stderr.write("shim: " + format % args + "\n")

    def latest_version(self, name, headers):
        status, _, data = call("GET", "/keys/%s?api-version=7.4" % name, headers, None)
        if status != 200:
            return None
        return json.loads(data)["key"]["kid"].rstrip("/").rsplit("/", 1)[1]

    def handle_any(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "content-length", "connection")}
        path = self.path
        m = PATTERN.match(path)
        if m:
            version = self.latest_version(m.group(1), headers)
            if version:
                path = "/keys/%s/%s/%s%s" % (m.group(1), version, m.group(2), m.group(3) or "")
        status, rheaders, data = call(self.command, path, headers, body)
        self.send_response(status)
        for k, v in rheaders.items():
            if k.lower() in ("content-type", "www-authenticate"):
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any


if __name__ == "__main__":
    srv = http.server.ThreadingHTTPServer(("0.0.0.0", 8443), Handler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain("/srv/tls.crt", "/srv/tls.key")
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    srv.serve_forever()
