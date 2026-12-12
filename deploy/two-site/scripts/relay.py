#!/usr/bin/env python3
"""Plain TCP relay used as the inter-site link in the two-site tests.

It listens on one address (the Docker bridge gateway of the local test network,
so the RustFS container can reach it) and forwards every connection to the
other site's TLS endpoint. TLS is not terminated: the bytes pass through and
RustFS verifies the remote certificate itself. Stopping this process cuts the
link; starting it again restores it.

usage: relay.py LISTEN_HOST LISTEN_PORT TARGET_HOST TARGET_PORT
"""
import asyncio
import os
import signal
import sys


async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(262144)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionError, asyncio.CancelledError, OSError):
        pass
    finally:
        try:
            writer.close()
        except Exception:  # noqa: BLE001
            pass


async def main(lh, lp, th, tp):
    async def handle(cr, cw):
        try:
            ur, uw = await asyncio.open_connection(th, tp)
        except OSError:
            cw.close()
            return
        await asyncio.gather(pipe(cr, uw), pipe(ur, cw))

    server = await asyncio.start_server(handle, lh, lp)
    loop = asyncio.get_running_loop()
    # Exit at once: a graceful close would wait for open connections, and the
    # point of stopping the relay is to cut them.
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, lambda: os._exit(0))
    async with server:
        await asyncio.Event().wait()


if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    if sys.argv[1] in ("0.0.0.0", "::", ""):
        sys.exit("refusing to listen on a wildcard address")
    asyncio.run(main(sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])))
