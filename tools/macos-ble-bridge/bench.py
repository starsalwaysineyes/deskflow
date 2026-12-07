#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 starsalwaysineyes
# SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import argparse
import math
import secrets
import socket
import socketserver
import statistics
import threading
import time
from contextlib import ExitStack


class EchoHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        while block := self.request.recv(4096):
            self.request.sendall(block)


class EchoServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def echo(port, addresses):
    with ExitStack() as stack:
        servers = [stack.enter_context(EchoServer((address, port), EchoHandler)) for address in addresses]
        for server in servers:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        print("Echo ready on", ", ".join(f"{address}:{port}" for address in addresses), flush=True)
        threading.Event().wait()


def round_trip(connection, payload):
    start = time.perf_counter_ns()
    connection.sendall(payload)
    received = bytearray()
    while len(received) < len(payload):
        block = connection.recv(len(payload) - len(received))
        if not block:
            raise ConnectionError("Echo connection closed before a complete response")
        received.extend(block)
    elapsed_ms = (time.perf_counter_ns() - start) / 1_000_000
    if received != payload:
        raise ValueError("Echo data did not match")
    return elapsed_ms


def measure(endpoints, count, interval, size):
    with ExitStack() as stack:
        connections = {}
        for endpoint in endpoints:
            host, port = endpoint.rsplit(":", 1)
            connection = stack.enter_context(socket.create_connection((host, int(port)), timeout=40))
            connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            # Complete Bluetooth discovery and pairing before timing steady-state traffic.
            round_trip(connection, b"warmup")
            connections[endpoint] = connection
        samples = {endpoint: [] for endpoint in connections}
        for _ in range(count):
            payload = secrets.token_bytes(size)
            for endpoint, connection in connections.items():
                samples[endpoint].append(round_trip(connection, payload))
            time.sleep(interval)
        for endpoint, values in samples.items():
            p95 = sorted(values)[math.ceil(0.95 * len(values)) - 1]
            print(f"{endpoint}  {len(values)} x {size} B  "
                  f"min={min(values):.2f} ms  p50={statistics.median(values):.2f} ms  "
                  f"p95={p95:.2f} ms  max={max(values):.2f} ms")


def main():
    parser = argparse.ArgumentParser(description="Measure TCP echo RTT with or without the BLE bridge")
    commands = parser.add_subparsers(dest="command", required=True)
    server = commands.add_parser("echo")
    server.add_argument("--port", type=int, default=25100)
    server.add_argument("--bind", action="append", help="IPv4 bind address. Default: 127.0.0.1")
    client = commands.add_parser("measure")
    client.add_argument("endpoints", metavar="HOST:PORT", nargs="+")
    client.add_argument("--count", type=int, default=100)
    client.add_argument("--interval", type=float, default=0.05)
    client.add_argument("--size", type=int, default=32)
    args = parser.parse_args()
    if args.command == "echo":
        echo(args.port, args.bind or ["127.0.0.1"])
    else:
        if args.count <= 0 or args.interval < 0 or args.size <= 0:
            parser.error("count and size must be positive, and interval must be nonnegative")
        measure(args.endpoints, args.count, args.interval, args.size)


if __name__ == "__main__":
    main()
