#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 starsalwaysineyes
# SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

"""Exercise the real relay over two independently controllable TCP streams."""

import asyncio
import os
import socket
import subprocess
import sys
import tempfile
from contextlib import AsyncExitStack, ExitStack
from pathlib import Path

LOCAL = "127.0.0.1"


def ports(count):
    with ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(count)]
        for sock in sockets:
            sock.bind((LOCAL, 0))
        return [sock.getsockname()[1] for sock in sockets]


class Gate:
    def __init__(self, host, port):
        self.target = (host, port)
        self.enabled = True
        self.forward = asyncio.Event()
        self.forward.set()
        self.writers = set()

    def cut(self):
        self.enabled = False
        for writer in self.writers:
            writer.transport.abort()

    async def pipe(self, reader, writer):
        while data := await reader.read(4096):
            await self.forward.wait()
            writer.write(data)
            await writer.drain()

    async def accept(self, reader, writer):
        if not self.enabled:
            writer.close()
            return
        other = None
        tasks = []
        try:
            remote, other = await asyncio.open_connection(*self.target)
            if not self.enabled:
                return
            self.writers.update([writer, other])
            tasks = [asyncio.create_task(self.pipe(reader, other)), asyncio.create_task(self.pipe(remote, writer))]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        except OSError:
            pass
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            for stream in (writer, other):
                if stream:
                    self.writers.discard(stream)
                    stream.close()


async def wait_log(process, marker, count=1):
    async def read():
        remaining = count
        while remaining:
            line = await process.stderr.readline()
            if not line:
                raise RuntimeError(f"Relay exited while waiting for {marker}")
            print(line.decode().strip(), flush=True)
            if marker in line:
                remaining -= 1

    await asyncio.wait_for(read(), timeout=12)


async def exchange(reader, writer, size):
    message = os.urandom(size)
    writer.write(message)
    await writer.drain()
    received = await asyncio.wait_for(reader.readexactly(size), timeout=10)
    if received != message:
        raise ValueError("Missing, reordered or duplicated bytes")


async def stop(process):
    if process.returncode is None:
        process.terminate()
    await process.wait()


async def launch(stack, binary, role, key, app, ble, wifi):
    proc = await asyncio.create_subprocess_exec(
        binary, role, str(key), LOCAL, str(app), str(ble), str(wifi), stderr=asyncio.subprocess.PIPE
    )
    stack.push_async_callback(stop, proc)
    await wait_log(proc, b"Listening", 2 if role == "server" else 1)
    return proc


async def exercise(stack, binary, key, ble, wifi, bulk=False):
    app, via_ble, via_wifi = ports(3)
    if bulk:
        wifi.enabled = False
    for gate, port in [(ble, via_ble), (wifi, via_wifi)]:
        await stack.enter_async_context(await asyncio.start_server(gate.accept, LOCAL, port))
    client = await launch(stack, binary, "client", key, app, via_ble, via_wifi)
    reader, writer = await asyncio.open_connection(LOCAL, app)
    stack.callback(writer.close)
    if bulk:
        await wait_log(client, b"Joined bluetooth")
        await exchange(reader, writer, 97)
        wifi.enabled = True
        await wait_log(client, b"Joined wifi")
    else:
        await wait_log(client, b"Joined", 2)
    await exchange(reader, writer, 34)
    for slow in [ble, wifi]:
        slow.forward.clear()
        await exchange(reader, writer, 5000 if bulk else 128)
        slow.forward.set()
        await exchange(reader, writer, 93)

    for gate, label in [(wifi, b"wifi"), (ble, b"bluetooth")]:
        gate.cut()
        await wait_log(client, b"Lost " + label)
        await exchange(reader, writer, 900_000 if bulk else 258)
        gate.enabled = True
        await wait_log(client, b"Joined " + label)
        await exchange(reader, writer, 4097 if bulk else 34)

    # In-flight bytes must survive a brief simultaneous outage.
    wifi.cut()
    ble.cut()
    await wait_log(client, b"0 path(s) remain")
    pending = asyncio.create_task(exchange(reader, writer, 4096 if bulk else 99))
    await asyncio.sleep(0.1)
    wifi.enabled = ble.enabled = True
    await wait_log(client, b"Joined", 2)
    await pending
    await exchange(reader, writer, 37)
    try:
        extra = await asyncio.wait_for(reader.read(1), 0.4)
        raise AssertionError(f"Unexpected trailing data or disconnect: {len(extra)} byte(s)")
    except asyncio.TimeoutError:
        pass
    print("All echoes matched across stalls, path loss and rejoin.", flush=True)


async def reject_wrong_key(binary, directory, ble_port, wifi_port):
    key = Path(directory) / "other.key"
    subprocess.run([binary, "keygen", str(key)], check=True)
    assert key.stat().st_mode & 0o077 == 0
    async with AsyncExitStack() as stack:
        app, = ports(1)
        client = await launch(stack, binary, "client", key, app, ble_port, wifi_port)
        reader, writer = await asyncio.open_connection(LOCAL, app)
        stack.callback(writer.close)
        writer.write(b"unauthenticated test")
        await writer.drain()
        await wait_log(client, b"Both paths unavailable")
        assert not await asyncio.wait_for(reader.read(1), 2)
        print("Unpaired client rejected.", flush=True)


async def main(binary):
    backend, ble_port, wifi_port = ports(3)
    connections = 0

    async def echo(reader, writer):
        nonlocal connections
        connections += 1
        try:
            while data := await reader.read(16384):
                writer.write(data)
                await writer.drain()
        finally:
            writer.close()

    with tempfile.TemporaryDirectory() as directory:
        key = Path(directory) / "test.key"
        subprocess.run([binary, "keygen", str(key)], check=True)
        async with AsyncExitStack() as stack:
            await stack.enter_async_context(await asyncio.start_server(echo, LOCAL, backend))
            await launch(stack, binary, "server", key, backend, ble_port, wifi_port)
            await reject_wrong_key(binary, directory, ble_port, wifi_port)
            if connections:
                raise AssertionError("Unpaired client reached the backend")
            await exercise(stack, binary, key, Gate(LOCAL, ble_port), Gate(LOCAL, wifi_port), bulk=True)
            if connections != 1:
                raise AssertionError(f"Expected one backend connection, got {connections}")


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1]))
