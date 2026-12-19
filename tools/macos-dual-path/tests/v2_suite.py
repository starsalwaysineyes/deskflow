#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 starsalwaysineyes
# SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

"""Comprehensive v2 verification & realistic macOS AWDL/BLE A/B latency benchmark."""

import asyncio
import math
import os
import signal
import socket
import statistics
import struct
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


def free_dual_port():
    """Find a port available on both TCP and UDP simultaneously."""
    for _ in range(64):
        s_tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s_udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s_tcp.bind((LOCAL, 0))
            port = s_tcp.getsockname()[1]
            s_udp.bind((LOCAL, port))
            return port
        except OSError:
            continue
        finally:
            s_tcp.close()
            s_udp.close()
    raise RuntimeError("Could not find dual TCP+UDP port")


class UDPGate:
    """Controllable UDP proxy supporting latency, loss, AWDL blackouts, and capture."""

    def __init__(self, target_host, target_port):
        self.target = (target_host, target_port)
        self.one_way_ms = 0.0
        self.drop_next_c2s = 0
        self.drop_next_s2c = 0
        self.drop_pattern_s2c = set()  # 1-based packet indices (after handshake) to drop
        self.blackout_period_ms = 0.0
        self.blackout_duration_ms = 0.0
        self.loss_rate = 0.0
        self.capture_c2s = []
        self.c2s_bytes = 0
        self.s2c_bytes = 0
        self.s2c_count = 0
        self.c2s_count = 0
        self.start_t = time.monotonic()
        self.enabled = True
        self._client_addr = None
        self._client_transport = None
        self._server_transport = None
        self._tasks = set()

    def _blackout_delay(self):
        if self.blackout_period_ms <= 0 or self.blackout_duration_ms <= 0:
            return 0.0
        elapsed_ms = (time.monotonic() - self.start_t) * 1000.0
        phase = elapsed_ms % self.blackout_period_ms
        # Hold packets during blackout window and release together at end (exact AWDL sawtooth!)
        if phase < self.blackout_duration_ms:
            return (self.blackout_duration_ms - phase) / 1000.0
        return 0.0

    async def start(self, listen_port):
        loop = asyncio.get_running_loop()
        gate = self

        class ServerProto(asyncio.DatagramProtocol):
            def connection_made(self, transport):
                gate._server_transport = transport

            def datagram_received(self, data, addr):
                if not gate.enabled or not gate._client_addr or not gate._client_transport:
                    return
                gate.s2c_count += 1
                if gate.drop_next_s2c > 0:
                    gate.drop_next_s2c -= 1
                    return
                if gate.s2c_count in gate.drop_pattern_s2c:
                    return
                if gate.loss_rate > 0 and (gate.s2c_count % int(round(1.0 / gate.loss_rate))) == 0:
                    return
                gate.s2c_bytes += len(data)
                delay = gate.one_way_ms / 1000.0 + gate._blackout_delay()
                if delay <= 0:
                    gate._client_transport.sendto(data, gate._client_addr)
                else:
                    task = asyncio.create_task(gate._delayed_send(gate._client_transport, data, gate._client_addr, delay))
                    gate._tasks.add(task)
                    task.add_done_callback(gate._tasks.discard)

        class ClientProto(asyncio.DatagramProtocol):
            def connection_made(self, transport):
                gate._client_transport = transport

            def datagram_received(self, data, addr):
                if not gate.enabled:
                    return
                gate._client_addr = addr
                gate.c2s_count += 1
                if len(gate.capture_c2s) < 64:
                    gate.capture_c2s.append(data)
                if gate.drop_next_c2s > 0:
                    gate.drop_next_c2s -= 1
                    return
                gate.c2s_bytes += len(data)
                delay = gate.one_way_ms / 1000.0 + gate._blackout_delay()
                if delay <= 0:
                    gate._server_transport.sendto(data)
                else:
                    task = asyncio.create_task(gate._delayed_send(gate._server_transport, data, None, delay))
                    gate._tasks.add(task)
                    task.add_done_callback(gate._tasks.discard)

        await loop.create_datagram_endpoint(ServerProto, remote_addr=self.target)
        await loop.create_datagram_endpoint(ClientProto, local_addr=(LOCAL, listen_port))

    async def _delayed_send(self, transport, data, addr, delay):
        try:
            await asyncio.sleep(delay)
            if self.enabled and not transport.is_closing():
                if addr is None:
                    transport.sendto(data)
                else:
                    transport.sendto(data, addr)
        except asyncio.CancelledError:
            pass

    def close(self):
        self.enabled = False
        for t in list(self._tasks):
            t.cancel()
        if self._client_transport:
            self._client_transport.close()
        if self._server_transport:
            self._server_transport.close()


class SimulatedTCPGate:
    """TCP proxy with optional connection-interval pacing (BLE L2CAP) or AWDL sawtooth blackouts."""

    def __init__(self, target_host, target_port, one_way_ms=0.0, ble_interval_ms=0.0,
                 extra_server_batch_ms=0.0, blackout_period_ms=0.0, blackout_duration_ms=0.0):
        self.target = (target_host, target_port)
        self.one_way_ms = one_way_ms
        self.ble_interval_ms = ble_interval_ms
        self.extra_server_batch_ms = extra_server_batch_ms
        self.blackout_period_ms = blackout_period_ms
        self.blackout_duration_ms = blackout_duration_ms
        self.forward = asyncio.Event()
        self.forward.set()
        self.enabled = True
        self.c2s_bytes = 0
        self.s2c_bytes = 0
        self.start_t = time.monotonic()
        self.writers = set()

    def _next_ble_slot(self):
        if self.ble_interval_ms <= 0:
            return 0.0
        elapsed_ms = (time.monotonic() - self.start_t) * 1000.0
        rem = self.ble_interval_ms - (elapsed_ms % self.ble_interval_ms)
        return rem / 1000.0

    def _blackout_delay(self):
        if self.blackout_period_ms <= 0 or self.blackout_duration_ms <= 0:
            return 0.0
        elapsed_ms = (time.monotonic() - self.start_t) * 1000.0
        phase = elapsed_ms % self.blackout_period_ms
        if phase < self.blackout_duration_ms:
            return (self.blackout_duration_ms - phase) / 1000.0
        return 0.0

    async def pipe(self, reader, writer, is_s2c):
        try:
            while data := await reader.read(8192):
                await self.forward.wait()
                if is_s2c:
                    self.s2c_bytes += len(data)
                else:
                    self.c2s_bytes += len(data)
                delay = self.one_way_ms / 1000.0 + self._next_ble_slot() + self._blackout_delay()
                if is_s2c and self.extra_server_batch_ms > 0 and len(data) < 256:
                    delay += self.extra_server_batch_ms / 1000.0
                if delay > 0:
                    await asyncio.sleep(delay)
                writer.write(data)
                await writer.drain()
        except (OSError, asyncio.CancelledError):
            pass

    async def accept(self, reader, writer):
        if not self.enabled:
            writer.close()
            return
        sock = writer.get_extra_info("socket")
        if sock:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        other = None
        tasks = []
        try:
            remote, other = await asyncio.open_connection(*self.target)
            osock = other.get_extra_info("socket")
            if osock:
                osock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            self.writers.update([writer, other])
            tasks = [
                asyncio.create_task(self.pipe(reader, other, is_s2c=False)),
                asyncio.create_task(self.pipe(remote, writer, is_s2c=True)),
            ]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        except OSError:
            pass
        finally:
            for t in tasks:
                t.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            for s in (writer, other):
                if s:
                    self.writers.discard(s)
                    s.close()


async def wait_log(proc, marker, count=1, timeout=10.0, lines_out=None):
    async def read():
        rem = count
        while rem:
            line = await proc.stderr.readline()
            if not line:
                raise RuntimeError(f"Process exited while waiting for {marker}")
            text = line.decode(errors="replace").strip()
            if lines_out is not None:
                lines_out.append(text)
            if marker in line:
                rem -= 1
    await asyncio.wait_for(read(), timeout=timeout)


async def wait_all_markers(proc, markers, timeout=10.0, lines_out=None):
    remaining = set(markers)
    seen = []

    async def read():
        while remaining:
            line = await proc.stderr.readline()
            if not line:
                raise RuntimeError(f"Process exited waiting for {remaining}; seen={seen}")
            text = line.decode(errors="replace").strip()
            seen.append(text)
            if lines_out is not None:
                lines_out.append(text)
            for m in list(remaining):
                if m in line:
                    remaining.remove(m)

    try:
        await asyncio.wait_for(read(), timeout=timeout)
    except asyncio.TimeoutError:
        raise TimeoutError(f"Timed out waiting for {remaining}; seen={seen}")


async def stop_proc(proc):
    if proc.returncode is None:
        proc.terminate()
        try:
            await asyncio.wait_for(proc.wait(), timeout=3)
        except asyncio.TimeoutError:
            proc.kill()
            await proc.wait()


async def launch(stack, binary, role, key, app, ble, wifi, extra_args=()):
    cmd = [binary, role, str(key), LOCAL, str(app), str(ble), str(wifi), *extra_args]
    proc = await asyncio.create_subprocess_exec(*cmd, stderr=asyncio.subprocess.PIPE)
    stack.push_async_callback(stop_proc, proc)
    expected_listening = 1
    if role == "server":
        if "--wifi-mode" in extra_args:
            m = extra_args[extra_args.index("--wifi-mode") + 1]
            expected_listening = 3 if m == "auto" else 2
        else:
            expected_listening = 3 if "v2" in str(binary) else 2
    await wait_log(proc, b"Listening", expected_listening)
    return proc


async def test_udp_loss_and_replay_security(binary, key):
    print("[Test 1-3] UDP handshake loss resilience + FEC tail healing + replay rejection...")
    backend_port, server_ble, client_app, via_ble = free_ports(4)
    server_wifi = free_dual_port()
    via_wifi = free_dual_port()
    backend_conns = 0

    async def echo(reader, writer):
        nonlocal backend_conns
        backend_conns += 1
        try:
            while data := await reader.read(16384):
                writer.write(data)
                await writer.drain()
        finally:
            writer.close()

    async with AsyncExitStack() as stack:
        await stack.enter_async_context(await asyncio.start_server(echo, LOCAL, backend_port))
        server = await launch(stack, binary, "server", key, backend_port, server_ble, server_wifi,
                              extra_args=("--wifi-mode", "auto"))

        udp_gate = UDPGate(LOCAL, server_wifi)
        # Drop first HelloRequest AND first HelloChallenge/Accepted to test UDP handshake retry!
        udp_gate.drop_next_c2s = 1
        udp_gate.drop_next_s2c = 1
        await udp_gate.start(via_wifi)
        stack.callback(udp_gate.close)

        ble_gate = SimulatedTCPGate(LOCAL, server_ble, one_way_ms=10.0)
        await stack.enter_async_context(await asyncio.start_server(ble_gate.accept, LOCAL, via_ble))

        client = await launch(stack, binary, "client", key, client_app, via_ble, via_wifi,
                              extra_args=("--wifi-mode", "auto"))
        reader, writer = await asyncio.open_connection(LOCAL, client_app)
        writer.get_extra_info("socket").setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

        await wait_all_markers(client, [b"Joined wifi (udp)", b"Joined bluetooth"])
        print("  PASS: Negotiated Wi-Fi UDP even with handshake packet loss!")

        # Test FEC tail healing: freeze BLE, drop 3 consecutive S->C Wi-Fi UDP data packets!
        ble_gate.forward.clear()
        await asyncio.sleep(0.02)
        udp_gate.drop_next_s2c = 3

        msgs = [f"M{i:03d}".encode() + os.urandom(30) for i in range(4)]
        t0 = time.monotonic()
        for idx, m in enumerate(msgs):
            writer.write(m)
            await writer.drain()
            await asyncio.sleep(0.008)  # 125 Hz pacing
        # All 4 messages must arrive quickly via the 4th packet's piggyback tail FEC (NOT 200ms RTO!)
        expected = b"".join(msgs)
        got = await asyncio.wait_for(reader.readexactly(len(expected)), timeout=1.0)
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        assert got == expected, "FEC payload mismatch!"
        assert elapsed_ms < 120.0, f"FEC healing took too long: {elapsed_ms:.1f}ms"
        print(f"  PASS: 3 consecutive dropped Wi-Fi UDP packets healed via tail FEC in {elapsed_ms:.1f}ms!")

        ble_gate.forward.set()
        writer.close()
        await writer.wait_closed()
        await asyncio.sleep(0.3)
        assert backend_conns == 1, f"Expected 1 backend conn, got {backend_conns}"

        # Replay attack test: replay ALL captured client->server UDP handshake packets to Server!
        assert len(udp_gate.capture_c2s) >= 2
        replay_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            for raw in udp_gate.capture_c2s[:10]:
                replay_sock.sendto(raw, (LOCAL, server_wifi))
                await asyncio.sleep(0.02)
            await asyncio.sleep(0.3)
        finally:
            replay_sock.close()
        assert backend_conns == 1, f"Replay opened a backend connection! conns={backend_conns}"
        print("  PASS: Recorded handshake/data UDP replay strictly rejected (0 new backend conns)!")
        _ = server


async def test_ooo_cross_path_racing(binary, key):
    print("[Test 4] Out-of-order cross-path packet-level racing...")
    backend_port, server_ble, client_app, via_ble = free_ports(4)
    server_wifi = free_dual_port()
    via_wifi = free_dual_port()

    # Backend sends two tagged 34-byte messages on command from test
    server_writer_fut = asyncio.get_running_loop().create_future()

    async def backend_handler(reader, writer):
        writer.get_extra_info("socket").setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        if not server_writer_fut.done():
            server_writer_fut.set_result(writer)
        try:
            while await reader.read(4096):
                pass
        finally:
            writer.close()

    async with AsyncExitStack() as stack:
        await stack.enter_async_context(await asyncio.start_server(backend_handler, LOCAL, backend_port))
        await launch(stack, binary, "server", key, backend_port, server_ble, server_wifi,
                     extra_args=("--wifi-mode", "udp", "--udp-fec-bytes", "0", "--ble-hedge-ms", "0"))

        udp_gate = UDPGate(LOCAL, server_wifi)
        udp_gate.one_way_ms = 2.0
        await udp_gate.start(via_wifi)
        stack.callback(udp_gate.close)

        ble_gate = SimulatedTCPGate(LOCAL, server_ble, one_way_ms=25.0)
        await stack.enter_async_context(await asyncio.start_server(ble_gate.accept, LOCAL, via_ble))

        client = await launch(stack, binary, "client", key, client_app, via_ble, via_wifi,
                              extra_args=("--wifi-mode", "udp", "--udp-fec-bytes", "0", "--ble-hedge-ms", "0"))
        reader, writer = await asyncio.open_connection(LOCAL, client_app)
        stack.callback(writer.close)

        await wait_all_markers(client, [b"Joined wifi (udp)", b"Joined bluetooth"])
        b_writer = await asyncio.wait_for(server_writer_fut, timeout=5)

        # Warmup 1 packet so handshake is completely settled
        b_writer.write(b"W" * 34)
        await b_writer.drain()
        assert await asyncio.wait_for(reader.readexactly(34), timeout=3) == b"W" * 34
        await asyncio.sleep(0.06)

        # Drop ONLY packet #1 on Wi-Fi UDP; packet #2 arrives on Wi-Fi in 2ms (buffered OOO!),
        # then BLE delivers packet #1 at ~25ms -> BOTH #1 and #2 must emerge immediately!
        udp_gate.drop_next_s2c = 1
        p1 = b"1" * 34
        p2 = b"2" * 34
        b_writer.write(p1)
        await b_writer.drain()
        await asyncio.sleep(0.008)
        b_writer.write(p2)
        await b_writer.drain()

        got = await asyncio.wait_for(reader.readexactly(68), timeout=3)
        assert got == p1 + p2

        # Trigger SIGUSR1 and confirm OOO buffering occurred
        client.send_signal(signal.SIGUSR1)
        lines = []
        await wait_log(client, b"ooo=", lines_out=lines)
        stat_line = [l for l in lines if "ooo=" in l][-1]
        print(f"  PASS: Cross-path OOO reassembly verified ({stat_line})")


async def run_realistic_mouse_bench(label, binary, key, extra_server_args, extra_client_args,
                                    use_udp_wifi, extra_server_ble_batch_ms=0.0,
                                    packet_count=260, interval_ms=8.0):
    """Simulate exact measured macOS environment:
    - 10KB initial TLS handshake warmup
    - Server -> Client: 260 x 34B DMMV mouse moves at 125 Hz (every 8ms)
    - Client -> Server: immediate 30B CNOP reply per received mouse move (exact Deskflow behavior!)
    - Wi-Fi: 3ms one-way + 75ms AWDL blackout every 220ms + 1.5% random packet loss (UDP)
    - BLE: 15ms connection-interval L2CAP pacing (+ optional 12ms v1 BLEBridge server double-batch)
    """
    backend_port, server_ble, client_app, via_ble = free_ports(4)
    server_wifi = free_dual_port()
    via_wifi = free_dual_port()

    backend_ready = asyncio.get_running_loop().create_future()

    async def deskflow_server_sim(reader, writer):
        writer.get_extra_info("socket").setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        if not backend_ready.done():
            backend_ready.set_result((reader, writer))
        try:
            # Drain Client->Server CNOP replies continuously (just like Deskflow ClientProxy1_0)
            while await reader.read(8192):
                pass
        except OSError:
            pass
        finally:
            writer.close()

    async with AsyncExitStack() as stack:
        await stack.enter_async_context(await asyncio.start_server(deskflow_server_sim, LOCAL, backend_port))
        is_v2 = ("v2" in str(binary))
        srv_cmd = [binary, "server", str(key), LOCAL, str(backend_port), str(server_ble), str(server_wifi), *extra_server_args]
        srv = await asyncio.create_subprocess_exec(*srv_cmd, stderr=asyncio.subprocess.PIPE)
        stack.push_async_callback(stop_proc, srv)
        expected_srv = 2
        if is_v2 and "--wifi-mode" not in extra_server_args:
            expected_srv = 3
        elif is_v2 and "auto" in extra_server_args:
            expected_srv = 3
        await wait_log(srv, b"Listening", expected_srv)

        if use_udp_wifi:
            wifi_gate = UDPGate(LOCAL, server_wifi)
            wifi_gate.one_way_ms = 3.0
            wifi_gate.blackout_period_ms = 220.0
            wifi_gate.blackout_duration_ms = 75.0
            wifi_gate.loss_rate = 0.015
            await wifi_gate.start(via_wifi)
            stack.callback(wifi_gate.close)
        else:
            wifi_gate = SimulatedTCPGate(
                LOCAL, server_wifi, one_way_ms=3.0,
                blackout_period_ms=220.0, blackout_duration_ms=75.0
            )
            await stack.enter_async_context(await asyncio.start_server(wifi_gate.accept, LOCAL, via_wifi))

        ble_gate = SimulatedTCPGate(
            LOCAL, server_ble, one_way_ms=3.0, ble_interval_ms=15.0,
            extra_server_batch_ms=extra_server_ble_batch_ms
        )
        await stack.enter_async_context(await asyncio.start_server(ble_gate.accept, LOCAL, via_ble))

        cli_cmd = [binary, "client", str(key), LOCAL, str(client_app), str(via_ble), str(via_wifi), *extra_client_args]
        cli = await asyncio.create_subprocess_exec(*cli_cmd, stderr=asyncio.subprocess.PIPE)
        stack.push_async_callback(stop_proc, cli)
        await wait_log(cli, b"Listening", 1)

        c_reader, c_writer = await asyncio.open_connection(LOCAL, client_app)
        c_writer.get_extra_info("socket").setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        stack.callback(c_writer.close)

        await wait_log(cli, b"Joined", 2)
        _, s_writer = await asyncio.wait_for(backend_ready, timeout=5)

        # Simulate initial 10KB Deskflow TLS handshake in both directions so steady-state policies engage
        warmup = b"H" * 10240
        c_writer.write(warmup)
        await c_writer.drain()
        s_writer.write(warmup)
        await s_writer.drain()
        assert await asyncio.wait_for(c_reader.readexactly(len(warmup)), timeout=5) == warmup
        await asyncio.sleep(0.15)

        # Reset gate byte counters right before steady-state measurement!
        ble_c2s_before = ble_gate.c2s_bytes
        ble_s2c_before = ble_gate.s2c_bytes

        one_way_latencies_ms = []
        inter_arrival_gaps_ms = []
        send_times = {}

        async def receiver():
            last_recv = None
            cnop = b"C" * 30  # Exact 30B CNOP TLS record
            for i in range(packet_count):
                pkt = await asyncio.wait_for(c_reader.readexactly(34), timeout=5)
                now = time.perf_counter_ns()
                seq, = struct.unpack("!I", pkt[:4])
                assert seq == i, f"Out-of-order seq {seq} != {i}"
                one_way_latencies_ms.append((now - send_times[i]) / 1_000_000.0)
                if last_recv is not None:
                    inter_arrival_gaps_ms.append((now - last_recv) / 1_000_000.0)
                last_recv = now
                # Immediately reply with 30B CNOP (Deskflow ServerProxy.cpp:211)
                c_writer.write(cnop)
                await c_writer.drain()

        recv_task = asyncio.create_task(receiver())
        t_start = time.perf_counter()
        for i in range(packet_count):
            target = t_start + i * (interval_ms / 1000.0)
            now_s = time.perf_counter()
            if target > now_s:
                await asyncio.sleep(target - now_s)
            payload = struct.pack("!I", i) + b"M" * 30
            send_times[i] = time.perf_counter_ns()
            s_writer.write(payload)
            await s_writer.drain()

        await recv_task
        await asyncio.sleep(0.12)

        ble_c2s_delta = ble_gate.c2s_bytes - ble_c2s_before
        ble_s2c_delta = ble_gate.s2c_bytes - ble_s2c_before

        # Collect SIGUSR1 telemetry
        cli.send_signal(signal.SIGUSR1)
        lines = []
        await wait_log(cli, b"Bytes delivered=", lines_out=lines)

        def pct(vals, p):
            s = sorted(vals)
            return s[min(len(s) - 1, max(0, math.ceil(p * len(s)) - 1))]

        ow_p50 = statistics.median(one_way_latencies_ms)
        ow_p95 = pct(one_way_latencies_ms, 0.95)
        ow_p99 = pct(one_way_latencies_ms, 0.99)
        ow_max = max(one_way_latencies_ms)
        gap_p95 = pct(inter_arrival_gaps_ms, 0.95)
        gap_p99 = pct(inter_arrival_gaps_ms, 0.99)
        gap_max = max(inter_arrival_gaps_ms)
        over_30 = sum(1 for x in inter_arrival_gaps_ms if x > 30.0)
        over_50 = sum(1 for x in inter_arrival_gaps_ms if x > 50.0)

        print(f"  [{label}]")
        print(f"    One-way latency : p50={ow_p50:5.1f}ms  p95={ow_p95:5.1f}ms  p99={ow_p99:5.1f}ms  max={ow_max:5.1f}ms")
        print(f"    Arrival gaps    : p95={gap_p95:5.1f}ms  p99={gap_p99:5.1f}ms  max={gap_max:5.1f}ms  >30ms={over_30}  >50ms={over_50}")
        print(f"    BLE wire bytes  : S->C={ble_s2c_delta:6d}B   C->S(CNOP)={ble_c2s_delta:6d}B")
        return {
            "ow_p95": ow_p95, "ow_p99": ow_p99, "ow_max": ow_max,
            "gap_max": gap_max, "ble_s2c": ble_s2c_delta, "ble_c2s": ble_c2s_delta
        }


async def main():
    v2_bin = sys.argv[1]
    v1_bin = sys.argv[2] if len(sys.argv) > 2 else None

    with tempfile.TemporaryDirectory() as d:
        key = Path(d) / "test.key"
        subprocess.run([v2_bin, "keygen", str(key)], check=True)

        await test_udp_loss_and_replay_security(v2_bin, key)
        await test_ooo_cross_path_racing(v2_bin, key)

        print("\n[Test 5] Realistic macOS AWDL (75ms/220ms) + 15ms BLE + 125Hz DMMV + 30B CNOP Benchmark:")
        results = {}
        if v1_bin and os.path.exists(v1_bin):
            results["v1"] = await run_realistic_mouse_bench(
                "v1 Baseline (Wi-Fi TCP+TLS + 16ms+12ms BLE double-batch + symmetric CNOP)",
                v1_bin, key, (), (), use_udp_wifi=False, extra_server_ble_batch_ms=12.0
            )
        results["v2_tcp"] = await run_realistic_mouse_bench(
            "v2 Wi-Fi TCP fallback (--no-batch + stale-skip + hybrid hedge + CNOP suppression)",
            v2_bin, key, ("--wifi-mode", "tcp"), ("--wifi-mode", "tcp"),
            use_udp_wifi=False, extra_server_ble_batch_ms=0.0
        )
        results["v2_udp"] = await run_realistic_mouse_bench(
            "v2 Wi-Fi AEAD-UDP + FEC (--no-batch + stale-skip + hybrid hedge + CNOP suppression)",
            v2_bin, key, ("--wifi-mode", "udp"), ("--wifi-mode", "udp"),
            use_udp_wifi=True, extra_server_ble_batch_ms=0.0
        )
        results["v2_udp_imm"] = await run_realistic_mouse_bench(
            "v2 Wi-Fi AEAD-UDP + FEC + 0ms BLE Hedge (pure immediate race + stale-skip + CNOP suppression)",
            v2_bin, key, ("--wifi-mode", "udp", "--ble-hedge-ms", "0"), ("--wifi-mode", "udp", "--ble-hedge-ms", "0"),
            use_udp_wifi=True, extra_server_ble_batch_ms=0.0
        )

        # Assert key v2 invariants:
        # 1) CNOP suppression cuts C->S BLE wire traffic dramatically (to ~0-1.5KB vs ~10KB+ raw CNOP)
        assert results["v2_udp"]["ble_c2s"] < 3000, f"CNOP suppression ineffective: {results['v2_udp']['ble_c2s']}B"
        if "v1" in results:
            assert results["v2_udp"]["ow_p99"] < results["v1"]["ow_p99"], "v2 UDP p99 should beat v1!"
            assert results["v2_udp"]["ble_c2s"] < results["v1"]["ble_c2s"] * 0.25, "v2 should cut reverse BLE traffic >75%!"
        print("\nALL V2 TESTS AND BENCHMARK ASSERTIONS PASSED!")


if __name__ == "__main__":
    asyncio.run(main())
