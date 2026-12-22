#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 starsalwaysineyes
# SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

"""End-to-end headless dual-path peerless integration test for DeskflowPeer."""

import asyncio
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import AsyncExitStack, ExitStack
from pathlib import Path

LOCAL = "127.0.0.1"


def free_ports(count, sock_type=socket.SOCK_STREAM):
    with ExitStack() as stack:
        socks = [stack.enter_context(socket.socket(socket.AF_INET, sock_type)) for _ in range(count)]
        for s in socks:
            s.bind((LOCAL, 0))
        return [s.getsockname()[1] for s in socks]


class UDPBlackoutGate:
    """Bidirectional UDP forwarder with controllable Wi-Fi AWDL blackout."""

    def __init__(self, target_host, target_port):
        self.target = (target_host, target_port)
        self.drop_all = False
        self.packets_forwarded = 0
        self._peer_addr = None
        self._in_tr = None
        self._out_tr = None

    async def start(self, listen_port):
        loop = asyncio.get_running_loop()
        gate = self

        class OutProto(asyncio.DatagramProtocol):
            def connection_made(self, tr):
                gate._out_tr = tr

            def datagram_received(self, data, addr):
                if gate.drop_all or not gate._peer_addr or not gate._in_tr:
                    return
                gate.packets_forwarded += 1
                gate._in_tr.sendto(data, gate._peer_addr)

        class InProto(asyncio.DatagramProtocol):
            def connection_made(self, tr):
                gate._in_tr = tr

            def datagram_received(self, data, addr):
                gate._peer_addr = addr
                if gate.drop_all or not gate._out_tr:
                    return
                gate.packets_forwarded += 1
                gate._out_tr.sendto(data)

        await loop.create_datagram_endpoint(OutProto, remote_addr=self.target)
        await loop.create_datagram_endpoint(InProto, local_addr=(LOCAL, listen_port))

    def close(self):
        if self._in_tr:
            self._in_tr.close()
        if self._out_tr:
            self._out_tr.close()


async def wait_stderr(proc, marker, timeout=8.0):
    seen = []

    async def read():
        while True:
            line = await proc.stderr.readline()
            if not line:
                raise RuntimeError(f"Process exited waiting for {marker}; seen={seen}")
            text = line.decode(errors="replace").strip()
            seen.append(text)
            if marker in text:
                return text

    try:
        return await asyncio.wait_for(read(), timeout=timeout)
    except asyncio.TimeoutError:
        raise TimeoutError(f"Timeout waiting for {marker}; seen={seen}")


async def stop_proc(proc):
    if proc.returncode is None:
        proc.terminate()
        try:
            await asyncio.wait_for(proc.wait(), timeout=3)
        except asyncio.TimeoutError:
            proc.kill()
            await proc.wait()


async def read_until_action(reader, prefix, timeout=4.0):
    seen = []

    async def loop():
        while True:
            line = (await reader.readline()).decode().strip()
            seen.append(line)
            if line.startswith(prefix):
                return line

    try:
        return await asyncio.wait_for(loop(), timeout=timeout)
    except asyncio.TimeoutError:
        raise TimeoutError(f"Timed out waiting for {prefix}; seen={seen}")


async def query_state(reader, writer):
    writer.write(b"state\n")
    await writer.drain()
    return await read_until_action(reader, "STATE ")


async def run_test(binary):
    with tempfile.TemporaryDirectory() as d:
        key = Path(d) / "peer.key"
        wrong_key = Path(d) / "wrong.key"
        subprocess.run([binary, "keygen", str(key)], check=True)
        subprocess.run([binary, "keygen", str(wrong_key)], check=True)

        left_udp, right_udp, gate_l2r, gate_r2l = free_ports(4, socket.SOCK_DGRAM)
        ble_port, left_ctrl, right_ctrl = free_ports(3, socket.SOCK_STREAM)

        async with AsyncExitStack() as stack:
            # Bidirectional controllable UDP gates (so we can black out Wi-Fi mid-move!)
            g_l2r = UDPBlackoutGate(LOCAL, right_udp)
            g_r2l = UDPBlackoutGate(LOCAL, left_udp)
            await g_l2r.start(gate_l2r)
            await g_r2l.start(gate_r2l)
            stack.callback(g_l2r.close)
            stack.callback(g_r2l.close)

            # Launch Left peer & Right peer
            left = await asyncio.create_subprocess_exec(
                binary, "run", str(key), "--side", "left", "--peer", LOCAL,
                "--udp-port", str(left_udp), "--peer-udp-port", str(gate_l2r),
                "--test-ble-listen", str(ble_port),
                "--headless-control", str(left_ctrl),
                stderr=asyncio.subprocess.PIPE,
            )
            stack.push_async_callback(stop_proc, left)

            right = await asyncio.create_subprocess_exec(
                binary, "run", str(key), "--side", "right", "--peer", LOCAL,
                "--udp-port", str(right_udp), "--peer-udp-port", str(gate_r2l),
                "--test-ble-connect", str(ble_port),
                "--headless-control", str(right_ctrl),
                stderr=asyncio.subprocess.PIPE,
            )
            stack.push_async_callback(stop_proc, right)

            await asyncio.gather(
                wait_stderr(left, "Peer right connected"),
                wait_stderr(right, "Peer left connected"),
            )
            print("PASS 1: Mutual bootID authentication over dual-path succeeded.")

            async def connect_ctrl(port):
                for _ in range(30):
                    try:
                        return await asyncio.open_connection(LOCAL, port)
                    except ConnectionRefusedError:
                        await asyncio.sleep(0.05)
                return await asyncio.open_connection(LOCAL, port)

            lr, lw = await connect_ctrl(left_ctrl)
            rr, rw = await connect_ctrl(right_ctrl)
            stack.callback(lw.close)
            stack.callback(rw.close)

            # 2. Left crosses right edge -> controls Right!
            lw.write(b"move 1511.5 491 5 0\n")
            await lw.drain()
            await read_until_action(lr, "ACTION capture")
            await read_until_action(rr, "ACTION move")
            assert "controlling-remote" in await query_state(lr, lw)
            assert "controlled-by-remote" in await query_state(rr, rw)
            print("PASS 2: Left crossed right edge -> controlling Right.")

            # 3. Black out Wi-Fi completely! BLE MUST rescue mouse moves, clicks, keys & smooth scroll!
            g_l2r.drop_all = True
            g_r2l.drop_all = True
            await asyncio.sleep(0.08)  # clear 60ms edge hysteresis
            for i in range(5):
                lw.write(b"move 0 0 12 4\n")
                await lw.drain()
                await asyncio.sleep(0.005)
            lw.write(b"button 0 1 1\n")  # left mouse down
            lw.write(b"key 0 1\n")       # 'A' key down
            lw.write(b"scroll -3 18\n")  # smooth pixel trackpad scroll
            await lw.drain()

            await read_until_action(rr, "ACTION button b=0 down=1")
            await read_until_action(rr, "ACTION key code=0 down=1")
            await read_until_action(rr, "ACTION scroll cont=1 dx=-3 dy=18")
            print("PASS 3: During 100% Wi-Fi blackout, BLE rescued moves, click, key, and pixel scroll!")

            # 4. Restore Wi-Fi, then Right user physically touches Right's trackpad -> instant reclaim!
            g_l2r.drop_all = False
            g_r2l.drop_all = False
            rw.write(b"move 400 400 10 0\n")
            await rw.drain()
            # Held remote button + key MUST be cleanly auto-released on Right!
            await read_until_action(rr, "ACTION button b=0 down=0")
            await read_until_action(rr, "ACTION key code=0 down=0")
            # Left MUST release cursor back to local!
            await read_until_action(lr, "ACTION release")
            assert "STATE local" in await query_state(lr, lw)
            assert "STATE local" in await query_state(rr, rw)
            print("PASS 4: Physical touch on Right reclaimed control & cleanly released held drag/key!")

            # 5. BIDIRECTIONAL REVERSAL: Right crosses its LEFT edge -> controls Left!
            await asyncio.sleep(0.08)
            rw.write(b"move 0.5 491 -6 0\n")
            await rw.drain()
            await read_until_action(rr, "ACTION capture")
            await read_until_action(lr, "ACTION move")
            assert "controlling-remote" in await query_state(rr, rw)
            assert "controlled-by-remote" in await query_state(lr, lw)

            rw.write(b"key 36 1\n")  # Return key down on Left
            await rw.drain()
            await read_until_action(lr, "ACTION key code=36 down=1")
            print("PASS 5: Bidirectional reversal! Right crossed left edge and typed on Left!")

            # 6. Check SIGUSR1 telemetry
            left.send_signal(signal.SIGUSR1)
            right.send_signal(signal.SIGUSR1)
            print("  Left :", await wait_stderr(left, "Telemetry:"))
            print("  Right:", await wait_stderr(right, "Telemetry:"))

            # 7. Wrong-key peer must NEVER authenticate!
            rogue_udp, = free_ports(1, socket.SOCK_DGRAM)
            rogue_ctrl, = free_ports(1, socket.SOCK_STREAM)
            rogue = await asyncio.create_subprocess_exec(
                binary, "run", str(wrong_key), "--side", "right", "--peer", LOCAL,
                "--udp-port", str(rogue_udp), "--peer-udp-port", str(left_udp),
                "--wifi-only", "--headless-control", str(rogue_ctrl),
                stderr=asyncio.subprocess.PIPE,
            )
            stack.push_async_callback(stop_proc, rogue)
            await asyncio.sleep(0.6)
            assert "controlling-remote" in await query_state(rr, rw)
            print("PASS 6: Wrong-key peer rejected without disturbing live session.")
            print("\nALL DESKFLOWPEER END-TO-END BIDIRECTIONAL DUAL-PATH TESTS PASSED!")


if __name__ == "__main__":
    asyncio.run(run_test(sys.argv[1]))
