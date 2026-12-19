# Wi-Fi and Bluetooth for a single Deskflow session

This experimental macOS companion sends the same Deskflow stream over Wi-Fi and encrypted Bluetooth LE in both directions. The first copy of each byte goes to Deskflow immediately. A delayed copy cannot repeat a click, key press or scroll event within that session. The two Macs run one Deskflow client and one Deskflow server.

The relay runs alongside the [standalone Bluetooth bridge](../macos-ble-bridge/README.md) and works with an existing signed Deskflow app. Leave the integrated Bluetooth option off when using these helpers. The relay does not need access to the keyboard, mouse or clipboard.

## Build and pair

Build on both Macs with Apple's Command Line Tools and Swift 5.7 or newer. Run from the repository root.

```sh
sh tools/macos-dual-path/build.sh build/dual
sh tools/macos-ble-bridge/build.sh build/dual
```

On one Mac, create a private key for this pair and a Bluetooth service ID.

```sh
mkdir -p "$HOME/Library/Deskflow"
build/dual/DeskflowDualPath keygen "$HOME/Library/Deskflow/dual-path.key"
uuidgen
```

Transfer the 32-byte file privately to the same relative path on the second Mac, for example over SSH with a verified host key. Use `chmod 600 "$HOME/Library/Deskflow/dual-path.key"` on each Mac. Keep the key out of source control and logs. Use the same `SERVICE_UUID` on both Macs. An existing paired bridge can keep its UUID.

## Connect

Keep Deskflow TLS and peer fingerprint verification enabled. Preserve the usual screen names and layout. The server needs to accept loopback connections on TCP 24800. Stop any previous standalone bridge before starting a new instance with the same role. Start the relay in a terminal on each Mac and leave it running. Use another terminal for the bridge if needed.

On the Mac sharing its keyboard and mouse, start the Deskflow server, then run the following commands. Pass `--no-batch` to the server Bluetooth bridge so it keeps `.low` BLE latency without adding a second batch timer under the dual-path scheduler.

```sh
open -n -g -a "$PWD/build/dual/Deskflow Bluetooth Bridge.app" \
  --args server SERVICE_UUID 24802 --deskflow --no-batch
build/dual/DeskflowDualPath server "$HOME/Library/Deskflow/dual-path.key" 0.0.0.0
```

On the client Mac, replace `SERVER.local` with the server's local hostname or Wi-Fi address.

```sh
open -n -g -a "$PWD/build/dual/Deskflow Bluetooth Bridge.app" \
  --args client SERVICE_UUID 24801 --deskflow
build/dual/DeskflowDualPath client "$HOME/Library/Deskflow/dual-path.key" SERVER.local
```

Set the Deskflow client address to **127.0.0.1:24802** and reconnect. Confirm the peer fingerprints and any Bluetooth pairing codes. Allow local network access if macOS asks. For a system proxy, direct the relay's connection to the server on **UDP and TCP 24803** over the LAN (if UDP 24803 is blocked, the client automatically falls back to TCP 24803). The Wi-Fi listeners accept authenticated connections on the Wi-Fi interface with interactive WMM QoS (`interactiveVideo`). The other relay listeners use loopback.

| Component | Client Mac | Server Mac |
| --- | --- | --- |
| Deskflow | Connects to 127.0.0.1:24802 | Listens on 24800 |
| Dual relay | Listens on 127.0.0.1:24802 | Connects to 127.0.0.1:24800 |
| Wi-Fi path | Connects to SERVER.local:24803 (UDP primary, TCP fallback) | Listens on Wi-Fi UDP+TCP 24803 |
| Bluetooth path | Bridge listens on 127.0.0.1:24801 | Bridge connects to the relay on 127.0.0.1:24802 |

To override defaults, append three distinct ports in the order `APP_PORT BLE_PORT WIFI_PORT` to either relay command. Optional tuning flags:

- `--wifi-mode auto|udp|tcp`: Wi-Fi transport mode (default: `auto`, tries AEAD-UDP first and falls back to AEAD-TCP).
- `--ble-hedge-ms N`: Optional server-to-client BLE hedge delay while Wi-Fi is healthy (default: `0` = immediate first packet).
- `--ble-batch-ms N`: Single BLE small-frame coalescing window to protect CoreBluetooth L2CAP credits (default: `12`).
- `--reverse-ble-delay-ms N`: Client-to-server BLE deferral after initial TLS handshake to keep Deskflow `CNOP` traffic off half-duplex BLE (default: `120`, `0` = symmetric).
- `--udp-fec-bytes N`: Max payload including piggybacked unACKed tail bytes per Wi-Fi UDP datagram (default: `256`, `0` = off).

To return to the standalone Bluetooth setup, stop the relays, change the server bridge destination back to 24800 and restart that bridge. Set the Deskflow client address back to 127.0.0.1:24801. For ordinary LAN operation, connect Deskflow to the server's original address and port.

## Check the connection

Look for `Joined wifi (udp)` (or `(tcp)`) and `Joined bluetooth` in each relay's standard error output. Either can arrive first. Send `kill -USR1 <relay-pid>` for per-session telemetry:

- `delivered`, `wifi-first`, `bluetooth-first`, `duplicate`: delivered byte counts and first-arrival attribution (`wifi-first + bluetooth-first == delivered` once any in-flight out-of-order buffer drains).
- `skipped-wifi`, `skipped-ble`: stale bytes skipped because the other path already confirmed delivery.
- `Burst gaps`: active-burst (`<250ms`) delivery gap `p50/p95/p99/max` and `>30ms / >50ms / >100ms` counts, plus EWMA `wifi-srtt`.

## Delivery, security and latency optimizations (v2)

Each session performs a replay-proof challenge-response handshake authenticated with the 32-byte shared key (1 RTT on initial open, 0.5 RTT on resume/second path), deriving distinct per-session, per-transport, per-direction AES-256-GCM keys via HKDF-SHA256 with unique `(connID, pktSeq)` nonces and sliding anti-replay protection. The original Deskflow TLS stream passes through untouched.

Key low-latency transport optimizations enabled by dual-path framing:

1. **AEAD-UDP on Wi-Fi with Piggyback Tail FEC & Out-of-Order Reassembly**: Eliminates TCP head-of-line blocking and ~200 ms TCP RTO. Small mouse updates piggyback recent unACKed tail bytes inside the same datagram to heal multi-packet Wi-Fi loss in 0 RTT, while a bounded 256 KiB out-of-order receive window enables packet-level cross-path racing. Falls back automatically to AEAD-TCP if UDP is unreachable.
2. **Cross-Path Cumulative ACK & Stale-Byte Skipping**: Both lanes share `peerAckedOffset` so a slower lane immediately skips bytes already confirmed delivered by the faster lane instead of draining stale backlog during Wi-Fi blackouts.
3. **Zero-Hedge BLE + Single L2CAP-Aligned Coalescing Window**: The first small update fires on BLE at 0 ms immediately (no hedge penalty when Wi-Fi hits an AWDL blackout), followed by a single 12 ms coalescing window (with `--no-batch` on `BLEBridge` to avoid double-batching). While Wi-Fi is healthy, Wi-Fi ACKs return within ~7–10 ms so BLE skips those bytes completely; during a Wi-Fi blackout, updates coalesce into one L2CAP SDU per connection interval instead of exhausting L2CAP credits.
4. **Asymmetric Reverse-Direction Scheduling**: After Deskflow's initial TLS handshake (~8 KiB), client-to-server traffic (dominated by Deskflow's discarded `CNOP` replies and 3 s heartbeats) stays on Wi-Fi across brief AWDL blackouts and only fails over to Bluetooth after 120 ms or Wi-Fi loss, freeing half-duplex BLE airtime for server-to-client mouse/keyboard events.

If both paths disconnect, the relay retains 512 KiB–1 MiB of history and allows up to seven seconds to resume. A new session never replays input from a previous session.

## Test locally

These tests use loopback, temporary keys and simulated links. They do not send input events.

```sh
xcrun swiftc -warnings-as-errors tools/macos-dual-path/StreamWindow.swift \
  tools/macos-dual-path/Crypto.swift tools/macos-dual-path/tests/Windows.swift \
  -o build/dual/window-tests
build/dual/window-tests
python3 tools/macos-dual-path/tests/paths.py build/dual/DeskflowDualPath
python3 tools/macos-dual-path/tests/v2_suite.py build/dual/DeskflowDualPath
```
