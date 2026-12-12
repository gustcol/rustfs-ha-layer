"""Create an S3 SigV4 presigned GET URL using only the standard library.

Credentials come from the environment (PERF_ACCESS_KEY, PERF_SECRET_KEY) so they never
appear on a command line. The URL is printed to stdout. It carries a signature, not the secret.
"""

import datetime
import hashlib
import hmac
import os
import sys
import urllib.parse


def _sign(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def presign(base: str, bucket: str, key: str, region: str, expires: int) -> str:
    access = os.environ["PERF_ACCESS_KEY"]
    secret = os.environ["PERF_SECRET_KEY"]
    parsed = urllib.parse.urlsplit(base)
    host = parsed.netloc
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    day = now.strftime("%Y%m%d")
    scope = f"{day}/{region}/s3/aws4_request"
    path = "/" + urllib.parse.quote(f"{bucket}/{key}", safe="/")
    params = {
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{access}/{scope}",
        "X-Amz-Date": amz_date,
        "X-Amz-Expires": str(expires),
        "X-Amz-SignedHeaders": "host",
    }
    query = "&".join(
        f"{urllib.parse.quote(k, safe='')}={urllib.parse.quote(v, safe='')}"
        for k, v in sorted(params.items())
    )
    canonical = "\n".join(["GET", path, query, f"host:{host}\n", "host", "UNSIGNED-PAYLOAD"])
    to_sign = "\n".join(
        ["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()]
    )
    k = _sign(("AWS4" + secret).encode(), day)
    k = _sign(k, region)
    k = _sign(k, "s3")
    k = _sign(k, "aws4_request")
    signature = hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest()
    return f"{parsed.scheme}://{host}{path}?{query}&X-Amz-Signature={signature}"


def main() -> int:
    if len(sys.argv) != 5:
        print("usage: presign.py BASE_URL BUCKET KEY REGION", file=sys.stderr)
        return 2
    print(presign(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], 3600))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
