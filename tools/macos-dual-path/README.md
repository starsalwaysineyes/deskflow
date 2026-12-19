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

On the Mac sharing its keyboard and mouse, start the Deskflow server, then run the following commands.

```sh
open -n -g -a "$PWD/build/dual/Deskflow Bluetooth Bridge.app" \
  --args server SERVICE_UUID 24802 --deskflow
build/dual/DeskflowDualPath server "$HOME/Library/Deskflow/dual-path.key" 0.0.0.0
```

On the client Mac, replace `SERVER.local` with the server's local hostname or Wi-Fi address.

```sh
open -n -g -a "$PWD/build/dual/Deskflow Bluetooth Bridge.app" \
  --args client SERVICE_UUID 24801 --deskflow
build/dual/DeskflowDualPath client "$HOME/Library/Deskflow/dual-path.key" SERVER.local
```

Set the Deskflow client address to **127.0.0.1:24802** and reconnect. Confirm the peer fingerprints and any Bluetooth pairing codes. Allow local network access if macOS asks. For a system proxy, direct only the relay's connection to the server on TCP 24803 over the LAN. The Wi-Fi listener accepts authenticated connections on the Wi-Fi interface. The other relay listeners use loopback.

| Component | Client Mac | Server Mac |
| --- | --- | --- |
| Deskflow | Connects to 127.0.0.1:24802 | Listens on 24800 |
| Dual relay | Listens on 127.0.0.1:24802 | Connects to 127.0.0.1:24800 |
| Wi-Fi path | Connects to SERVER.local:24803 | Listens on Wi-Fi port 24803 |
| Bluetooth path | Bridge listens on 127.0.0.1:24801 | Bridge connects to the relay on 127.0.0.1:24802 |

To override defaults, append three distinct ports in the order `APP_PORT BLE_PORT WIFI_PORT` to either relay command. The app port is the client listener or the server's local Deskflow destination.

To return to the standalone Bluetooth setup, stop the relays, change the server bridge destination back to 24800 and restart that bridge. Set the Deskflow client address back to 127.0.0.1:24801. For ordinary LAN operation, connect Deskflow to the server's original address and port.

## Check the connection

Look for `Joined wifi` and `Joined bluetooth` in each relay's standard error output. Either can arrive first. Send `kill -USR1 <relay-pid>` for per-session byte counts. `wifi-first` plus `bluetooth-first` equals `delivered`. The `duplicate` counter covers all overlapping bytes discarded so far. It can lag behind `delivered` while the slower copy is in flight or when one path joined later. These counters include Deskflow TLS traffic and heartbeats. They do not count input events.

## Delivery and recovery

Each path uses a separate TLS connection authenticated with the pair's shared key. Inside it a 32-byte handshake identifies the protocol version, path, session UUID and next receive offset. The original Deskflow TLS stream then passes through untouched. TCP and Bluetooth can split or coalesce writes differently. Each receiver advances one cursor in each direction, trims overlaps and rejects gaps. A serial queue orders writes to the single local application connection.

Wi-Fi writes proceed independently of Bluetooth. The first small Bluetooth write goes out immediately. During a burst the relay groups further small writes for up to 16 ms to limit the queue of TLS records over Bluetooth. A path can start late or rejoin after a failure using the peer's receive offset. The sender retains 256–512 KiB of recent data after the buffer fills. If both paths disconnect, the relay allows up to seven seconds to resume. Deskflow can time out sooner, particularly during startup. A lost session or missing replay history may require a fresh Deskflow connection. A new session never replays input from the previous session.

## Test locally

These tests use loopback, temporary keys and an echo server. They do not send input events.

```sh
xcrun swiftc -warnings-as-errors tools/macos-dual-path/StreamWindow.swift \
  tools/macos-dual-path/tests/Windows.swift -o build/dual/window-tests
build/dual/window-tests
python3 tools/macos-dual-path/tests/paths.py build/dual/DeskflowDualPath
```

The integration test rejects an unpaired client, starts on Bluetooth alone, delays each path, disconnects and restores each path beyond the replay window, and briefly cuts both. It checks byte equality and a single backend connection.
