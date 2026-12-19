# Deskflow Peer — Peerless Bidirectional Dual-Path Input Sharing (macOS)

`Deskflow Peer.app` is an experimental native macOS companion that lets **either Mac control the other seamlessly** over **Wi-Fi (encrypted UDP) + in-process encrypted Bluetooth LE L2CAP**, with no fixed server/client roles and no Deskflow core daemon required.

## Why build a peerless native transport?

- **Touch either trackpad to take control immediately**: Both Macs run the same app (`--side left` on the left Mac, `--side right` on the right Mac). Sweep across the shared screen edge from either Mac to enter the other; touch the controlled Mac's physical trackpad or keyboard at any time to reclaim control instantaneously (all held remote buttons/modifiers/keys are automatically released so nothing ever gets stuck).
- **Zero stale cursor backlog during Wi-Fi AWDL blackouts**:
  - Mouse moves are sent as tiny 57-byte AES-256-GCM UDP datagrams (zero FEC amplification, zero TCP head-of-line blocking, zero `CNOP` echo traffic) AND raced over in-process CoreBluetooth L2CAP using a **latest-state-wins overwrite slot** inside a 12 ms L2CAP-credit window (always delivering the freshest cursor position, never snapping backward).
  - Clicks, keys, modifier changes, and control handoffs fire at **0 ms on both Wi-Fi and BLE** with exact-once ordered deduplication.
- **Native macOS trackpad & keyboard fidelity**: Preserves `kCGScrollEventUnitPixel` continuous two-finger scrolling (with inertia/scroll phases), native macOS `CGKeyCode` / IME input, and click counts (double/triple click).
- **Safety first**: `Ctrl + Opt + Cmd + Esc` always forces immediate local cursor/mouse release, as do peer disconnects (>3.5 s) and `SIGINT`/`SIGTERM`.

## Build

```sh
sh tools/macos-dual-peer/build.sh build/dual-peer
```

## Permissions (both Macs)

Because `Deskflow Peer.app` captures and injects HID events directly and speaks CoreBluetooth L2CAP in-process, grant both permissions once in **System Settings → Privacy & Security**:

1. **Accessibility** (and **Input Monitoring** if prompted): enable `Deskflow Peer.app`.
2. **Bluetooth**: allow `Deskflow Peer.app` when prompted.

> Stop or disconnect Deskflow while testing `Deskflow Peer.app` so both apps do not capture the same screen edge simultaneously.

## Run

Reuse an existing 32-byte `0600` key file (or generate a new one with `DeskflowPeer keygen`), plus a shared BLE service UUID (`uuidgen`).

On the **left Mac** (e.g. `shiuing-uu`):

```sh
open -n -a "$PWD/build/dual-peer/Deskflow Peer.app" \
  --stderr "$HOME/Library/Logs/Deskflow-Peer.log" \
  --args run "$HOME/Library/Deskflow/dual-path.key" \
  --side left --peer RIGHT_MAC.local --ble-uuid SERVICE_UUID
```

On the **right Mac** (e.g. `auroraMacBook-Pro`):

```sh
open -n -a "$PWD/build/dual-peer/Deskflow Peer.app" \
  --stderr "$HOME/Library/Logs/Deskflow-Peer.log" \
  --args run "$HOME/Library/Deskflow/dual-path.key" \
  --side right --peer LEFT_MAC.local --ble-uuid SERVICE_UUID
```

Send `kill -USR1 <pid>` to print live telemetry (`wifi-first`, `ble-first`, `stale-drop`, `switches`, `reclaims`, Wi-Fi RTT, BLE coalesced moves) to the log.

## Test locally

```sh
xcrun swiftc -warnings-as-errors -target "$(uname -m)-apple-macosx12.0" \
  tools/macos-dual-peer/Protocol.swift \
  tools/macos-dual-peer/Crypto.swift \
  tools/macos-dual-peer/PeerController.swift \
  tools/macos-dual-peer/tests/PeerUnitTests.swift \
  -o build/dual-peer/peer-unit-tests
build/dual-peer/peer-unit-tests
python3 tools/macos-dual-peer/tests/peer_loopback.py "build/dual-peer/Deskflow Peer.app/Contents/MacOS/DeskflowPeer"
```
