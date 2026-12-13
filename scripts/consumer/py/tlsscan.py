"""List the TLS 1.2 cipher suites a server accepts, one handshake per suite, and the TLS 1.3 ones.

  tlsscan.py <host> <port> <ca file>   exit 1 if a TLS 1.2 suite that is not AEAD (GCM or ChaCha20) is accepted

Only suites that the local OpenSSL offers can be tested; the SHA-1 CBC suites are disabled in the
client's default security level, so the client list here is a floor, not a full scan.
"""
from __future__ import annotations

import socket
import ssl
import sys


def accepted(host: str, port: int, ca: str, version: ssl.TLSVersion, suite: str) -> bool:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.load_verify_locations(ca)
    ctx.minimum_version = ctx.maximum_version = version
    try:
        ctx.set_ciphers(suite)
    except ssl.SSLError:
        return False
    try:
        with socket.create_connection((host, port), timeout=5) as s, ctx.wrap_socket(s, server_hostname="rustfs"):
            return True
    except (ssl.SSLError, OSError):
        return False


def tls13(host: str, port: int, ca: str) -> str:
    """Negotiated suite of a TLS 1.3 handshake (the suite list of TLS 1.3 cannot be narrowed from Python), or empty."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.load_verify_locations(ca)
    ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_3
    try:
        with socket.create_connection((host, port), timeout=5) as s, ctx.wrap_socket(s, server_hostname="rustfs") as t:
            c = t.cipher()
            return c[0] if c else ""
    except (ssl.SSLError, OSError):
        return ""


def main() -> int:
    host, port, ca = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    probe = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    all_suites = probe.get_ciphers()
    v12 = sorted({c["name"] for c in all_suites if c["protocol"] == "TLSv1.2"})
    acc12 = [n for n in v12 if accepted(host, port, ca, ssl.TLSVersion.TLSv1_2, n)]
    neg13 = tls13(host, port, ca)
    print("TLS1.2 accepted:", ", ".join(acc12) or "none")
    print("TLS1.3 negotiated:", neg13 or "none")
    weak = [n for n in acc12 if "GCM" not in n and "CHACHA" not in n]
    print("TLS1.2 suites that are not AEAD:", ", ".join(weak) or "none")
    return 1 if weak or not neg13 else 0


if __name__ == "__main__":
    sys.exit(main())
