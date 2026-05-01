#!/usr/bin/env python3
"""
IMAP proxy for 163/Coremail - injects ID command on server greeting.
"""
import asyncio, sys, logging, os

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
log = logging.getLogger("imap163-proxy")

IMAP_HOST = "imap.163.com"
IMAP_PORT = 993
PROXY_PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 11433


async def handle_client(c_reader, c_writer):
    addr = c_writer.get_extra_info("peername")
    log.info(f"Connect: {addr}")

    # Connect upstream
    try:
        s_reader, s_writer = await asyncio.open_connection(
            IMAP_HOST, IMAP_PORT, ssl=True
        )
    except Exception as e:
        log.error(f"Upstream failed: {e}")
        c_writer.close()
        return

    # Read server greeting
    greeting = await s_reader.readline()
    g_text = greeting.decode("utf-8", errors="replace").strip()
    log.info(f"Server greeting: {g_text}")

    # Inject ID command BEFORE forwarding greeting
    log.info("Injecting IMAP ID command...")
    id_cmd = b"a100 ID (\"name\" \"himalaya\" \"version\" \"1.2.0\")\r\n"
    s_writer.write(id_cmd)
    await s_writer.drain()

    # Read ID response (TWO lines: untagged + tagged OK)
    id_resp1 = await s_reader.readline()
    id_resp2 = await s_reader.readline()
    i1 = id_resp1.decode("utf-8", errors="replace").strip()
    i2 = id_resp2.decode("utf-8", errors="replace").strip()
    log.info(f"ID response: {i1}")
    log.info(f"ID result: {i2}")

    # Check it was OK
    if "OK ID completed" not in i2:
        log.warning(f"ID command failed: {i2}")

    # Forward greeting to client (discard both ID response lines)
    c_writer.write(greeting)
    await c_writer.drain()

    # NOW start transparent proxying
    async def pipe(r, w, name):
        try:
            while True:
                line = await asyncio.wait_for(r.readline(), timeout=600)
                if not line:
                    break
                log.debug(f"  {name}: {line.decode(errors='replace').strip()[:120]}")
                w.write(line)
                await w.drain()
        except (asyncio.TimeoutError, ConnectionResetError, BrokenPipeError, OSError):
            pass
        except Exception as e:
            log.error(f"Pipe {name}: {e}")

    t1 = asyncio.create_task(pipe(s_reader, c_writer, "163->C"))
    t2 = asyncio.create_task(pipe(c_reader, s_writer, "C->163"))

    try:
        await asyncio.wait_for(asyncio.gather(t1, t2), timeout=600)
    except asyncio.TimeoutError:
        pass
    except Exception as e:
        log.error(f"Proxy error: {e}")
    finally:
        for t in (t1, t2):
            t.cancel()
        log.info(f"Disconnect: {addr}")


async def main():
    pidfile = f"/tmp/imap163-proxy-{PROXY_PORT}.pid"
    if os.path.exists(pidfile):
        try:
            old_pid = int(open(pidfile).read().strip())
            os.kill(old_pid, 0)
            log.info(f"Already running (PID {old_pid}), exiting.")
            return
        except (ProcessLookupError, ValueError, OSError):
            pass
    open(pidfile, "w").write(str(os.getpid()))

    server = await asyncio.start_server(handle_client, "127.0.0.1", PROXY_PORT)
    addr = server.sockets[0].getsockname()
    print(f"163 IMAP proxy on 127.0.0.1:{addr[1]} (PID {os.getpid()})")
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
