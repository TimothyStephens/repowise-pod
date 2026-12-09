#!/usr/bin/env python3
"""Forward the published port to the dashboard, but only browser requests addressed to loopback.

    hostguard.py --listen HOST:PORT --upstream HOST:PORT

Each connection's request head is read (at most 64 KiB, 30 s) and refused with 403 unless its Host names
127.0.0.1, localhost or [::1] (any port) and its Origin, when present, is one of those too; a head over the
limit gets 431. A request that passes is sent upstream with `Connection: close`, so every request comes on a
connection of its own and is checked. Runs until killed; standard library only.
See docs/decisions.md, "9 Dec 2026: a host guard, not socat, in front of the dashboard".
"""
import argparse
import asyncio
import urllib.parse

LOOPBACK = {"127.0.0.1", "localhost", "::1"}
MAX_HEAD = 64 * 1024
HEAD_TIMEOUT = 30


def _hostname(value):
    """The host part of a Host header value (port and IPv6 brackets dropped), lower-cased."""
    value = value.strip().lower()
    if value.startswith("["):
        return value[1:value.find("]")] if "]" in value else ""
    return value.rsplit(":", 1)[0] if value.count(":") == 1 else value


def allowed(head):
    """True when the request head's Host is loopback and its Origin, if any, is a loopback http(s) origin."""
    host = origin = None
    for line in head.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        name = name.strip().lower()
        if name == b"host":
            host = value.decode("latin-1")
        elif name == b"origin":
            origin = value.decode("latin-1").strip()
    if host is None or _hostname(host) not in LOOPBACK:
        return False
    if origin is not None:
        parts = urllib.parse.urlsplit(origin)
        if parts.scheme not in ("http", "https") or (parts.hostname or "") not in LOOPBACK:
            return False
    return True


def close_after(head):
    """The head with any Connection/Keep-Alive header replaced by `Connection: close`."""
    lines = head.split(b"\r\n")
    kept = [lines[0]] + [ln for ln in lines[1:]
                         if ln.split(b":", 1)[0].strip().lower() not in (b"connection", b"keep-alive")]
    return b"\r\n".join(kept) + b"\r\nConnection: close"


async def _reply(writer, status, reason):
    body = f"{status} {reason}\n".encode()
    writer.write(f"HTTP/1.1 {status} {reason}\r\nContent-Type: text/plain\r\nContent-Length: {len(body)}\r\n"
                 "Connection: close\r\n\r\n".encode() + body)
    await writer.drain()
    writer.close()


async def _pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        writer.close()


async def _handle(reader, writer, upstream):
    try:
        head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), HEAD_TIMEOUT)
    except asyncio.LimitOverrunError:
        await _reply(writer, 431, "Request Header Fields Too Large")
        return
    except (asyncio.IncompleteReadError, asyncio.TimeoutError, ConnectionError, OSError):
        writer.close()
        return
    head = head[:-4]
    if not allowed(head):
        await _reply(writer, 403, "Forbidden")
        return
    try:
        up_reader, up_writer = await asyncio.open_connection(*upstream)
    except OSError:
        await _reply(writer, 502, "Bad Gateway")
        return
    up_writer.write(close_after(head) + b"\r\n\r\n")
    await asyncio.gather(_pipe(reader, up_writer), _pipe(up_reader, writer))


def _addr(text):
    host, _, port = text.rpartition(":")
    return host.strip("[]"), int(port)


async def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--listen", required=True, help="HOST:PORT to accept connections on")
    p.add_argument("--upstream", required=True, help="HOST:PORT of the dashboard")
    a = p.parse_args(argv)
    upstream = _addr(a.upstream)
    server = await asyncio.start_server(lambda r, w: _handle(r, w, upstream), *_addr(a.listen), limit=MAX_HEAD)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
