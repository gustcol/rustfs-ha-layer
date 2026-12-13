"""Tiny TCP relay for the power-loss VM: listens on 9000, forwards to the RustFS node on the storage network.

The consumer stack publishes nothing on the host. The test writer runs on another machine (so that its log of
acknowledged objects survives the power cut), so this test-only container sits on the storage network and on an
ordinary bridge, and publishes one port. It is not part of the profile.

  relay.py [listen_port] [target_host:target_port]
"""
from __future__ import annotations

import asyncio
import sys


async def pipe(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
    try:
        while True:
            b = await r.read(65536)
            if not b:
                break
            w.write(b)
            await w.drain()
    except OSError:
        pass
    finally:
        try:
            w.close()
        except OSError:
            pass


async def main() -> None:
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 9000
    host, _, tport = (sys.argv[2] if len(sys.argv) > 2 else "rustfs:9000").partition(":")

    async def handle(cr: asyncio.StreamReader, cw: asyncio.StreamWriter) -> None:
        try:
            ur, uw = await asyncio.open_connection(host, int(tport))
        except OSError:
            cw.close()
            return
        await asyncio.gather(pipe(cr, uw), pipe(ur, cw))

    srv = await asyncio.start_server(handle, "0.0.0.0", port)
    async with srv:
        await srv.serve_forever()


asyncio.run(main())
