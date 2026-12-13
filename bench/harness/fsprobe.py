"""Measure fsync latency on the data path: write a small block, fsync it, repeat.

Usage: fsprobe.py DIR [COUNT] [BLOCK_BYTES]

Writes COUNT blocks (default 400, 4096 bytes) to a new file under DIR, calling fsync after each
and fdatasync in a second pass, and prints one JSON line with the latency percentiles in
milliseconds. The file is removed afterwards.
"""

import json
import os
import sys
import time


def pct(vals: list[float], p: float) -> float:
    s = sorted(vals)
    return s[min(len(s) - 1, max(0, int(p / 100.0 * len(s) + 0.999999) - 1))]


def run(path: str, count: int, block: int, data_only: bool) -> list[float]:
    out: list[float] = []
    payload = os.urandom(block)
    fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
    try:
        for _ in range(count):
            os.write(fd, payload)
            t0 = time.perf_counter()
            if data_only and hasattr(os, "fdatasync"):
                os.fdatasync(fd)
            else:
                os.fsync(fd)
            out.append((time.perf_counter() - t0) * 1000.0)
    finally:
        os.close(fd)
        os.unlink(path)
    return out


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    directory = sys.argv[1]
    count = int(sys.argv[2]) if len(sys.argv) > 2 else 400
    block = int(sys.argv[3]) if len(sys.argv) > 3 else 4096
    os.makedirs(directory, exist_ok=True)
    res: dict[str, float | int] = {"count": count, "block_bytes": block}
    for name, data_only in (("fsync", False), ("fdatasync", True)):
        v = run(os.path.join(directory, f".fsprobe-{os.getpid()}"), count, block, data_only)
        for label, p in (("p50", 50.0), ("p90", 90.0), ("p99", 99.0)):
            res[f"{name}_{label}_ms"] = round(pct(v, p), 3)
        res[f"{name}_max_ms"] = round(max(v), 3)
    print(json.dumps(res))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
