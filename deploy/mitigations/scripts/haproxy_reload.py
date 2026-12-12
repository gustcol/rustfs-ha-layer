"""Reload HAProxy without losing server state.

Runs in a throwaway container that shares the /run/haproxy volume with HAProxy:
1. save "show servers state" from the admin socket to the server state file (atomic rename),
2. send "reload" to the master socket and wait for its answer ("Success=1" or "Success=0").
The new worker reads the state file before it takes traffic, so servers stay UP.
"""

from __future__ import annotations

import os
import socket
import sys

RUN = os.environ.get("HAPROXY_RUN_DIR", "/run/haproxy")


def talk(path: str, command: str, timeout: float) -> str:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(timeout)
        sock.connect(path)
        sock.sendall((command + "\n").encode("ascii"))
        chunks: list[bytes] = []
        while True:
            data = sock.recv(65536)
            if not data:
                break
            chunks.append(data)
    return b"".join(chunks).decode("utf-8", "replace")


def main() -> int:
    state = talk(f"{RUN}/admin.sock", "show servers state", 10.0)
    if not state.startswith("1\n") or " " not in state:
        print("refusing to save an unexpected state dump", file=sys.stderr)
        return 1
    tmp = f"{RUN}/server-state.new"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(state)
    os.replace(tmp, f"{RUN}/server-state")
    lines = state.count("\n") - 2
    print(f"saved state of {lines} servers")
    answer = talk(f"{RUN}/master.sock", "reload", 60.0)
    print(answer.strip())
    return 0 if "Success=1" in answer else 1


if __name__ == "__main__":
    sys.exit(main())
