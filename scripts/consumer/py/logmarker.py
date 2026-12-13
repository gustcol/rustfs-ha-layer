"""Send two unsigned GETs whose query string carries a marker where a presigned URL has its signature.

  logmarker.py <endpoint> <bucket> <marker> [ca file]

The caller then searches the proxy log for the marker: it must not be there. The answer (403 or 400)
does not matter; only the request line that the proxy writes to its log does.
"""
from __future__ import annotations

import ssl
import sys
import urllib.error
import urllib.request


def main() -> int:
    endpoint, bucket, marker = sys.argv[1], sys.argv[2], sys.argv[3]
    ca = sys.argv[4] if len(sys.argv) > 4 else ""
    ctx = ssl.create_default_context(cafile=ca) if ca else None
    for i in (1, 2):
        url = f"{endpoint}/{bucket}/nt-ci-marker?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Signature={marker}{i}"
        try:
            print(urllib.request.urlopen(url, context=ctx, timeout=10).status)
        except urllib.error.HTTPError as e:
            print("HTTP", e.code)
    return 0


if __name__ == "__main__":
    sys.exit(main())
