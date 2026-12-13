"""A small TCP proxy that adds a fixed delay, used to put distance between RustFS and its key server.

Usage: delayproxy.py LISTEN_PORT TARGET_PORT ADDED_RTT_MS

The listener binds to 127.0.0.1 and forwards to 127.0.0.1:TARGET_PORT. Every chunk is released
ADDED_RTT_MS / 2 after it was read, in both directions, so a request and its answer together
see ADDED_RTT_MS extra. Chunks are queued with their release time, so the delay does not
serialize traffic: throughput is not limited, only latency is added. The proxy does not look at
the bytes (TLS passes through untouched). With ADDED_RTT_MS = 0 it still copies, which costs a
little; the suite runs that case to show it.
"""

import asyncio
import sys
import time


async def pump(
    reader: asyncio.StreamReader, writer: asyncio.StreamWriter, half_delay: float
) -> None:
    queue: asyncio.Queue[tuple[float, bytes] | None] = asyncio.Queue()

    async def sender() -> None:
        while True:
            item = await queue.get()
            if item is None:
                break
            due, data = item
            wait = due - time.monotonic()
            if wait > 0:
                await asyncio.sleep(wait)
            writer.write(data)
            await writer.drain()
        writer.close()

    task = asyncio.create_task(sender())
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            queue.put_nowait((time.monotonic() + half_delay, data))
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        queue.put_nowait(None)
        try:
            await task
        except (ConnectionError, asyncio.CancelledError):
            pass


async def handle(
    client_r: asyncio.StreamReader,
    client_w: asyncio.StreamWriter,
    target_port: int,
    half_delay: float,
) -> None:
    try:
        up_r, up_w = await asyncio.open_connection("127.0.0.1", target_port)
    except OSError:
        client_w.close()
        return
    await asyncio.gather(
        pump(client_r, up_w, half_delay),
        pump(up_r, client_w, half_delay),
        return_exceptions=True,
    )


async def main(listen_port: int, target_port: int, rtt_ms: float) -> None:
    half = rtt_ms / 2000.0
    server = await asyncio.start_server(
        lambda r, w: handle(r, w, target_port, half), "127.0.0.1", listen_port
    )
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    if len(sys.argv) != 4:
        print(__doc__, file=sys.stderr)
        raise SystemExit(2)
    asyncio.run(main(int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3])))
