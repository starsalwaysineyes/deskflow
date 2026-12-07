# Experimental macOS Bluetooth bridge

The bridge relays one Deskflow connection over a Bluetooth Low Energy L2CAP channel. The server Mac advertises a per-pair service UUID and publishes the channel number in a read-only characteristic that requires encryption. Core Bluetooth requires link encryption on the L2CAP channel as well. Deskflow's TLS and certificate checks continue across the tunnel.

## Build and run

Build on each Mac with Apple's Command Line Tools and Swift 5.7 or later.

```sh
sh tools/macos-ble-bridge/build.sh /tmp/deskflow-ble
```

Run `uuidgen` once and use the same UUID for both commands below. Enable Bluetooth on both Macs and approve access if macOS asks. Run the server-side app first on the Mac sharing its keyboard and mouse.

```sh
open -n -a "/tmp/deskflow-ble/Deskflow Bluetooth Bridge.app" \
  --stderr /tmp/deskflow-ble-server.log --args server SERVICE_UUID
```

Then start the companion app on the Deskflow client Mac.

```sh
open -n -a "/tmp/deskflow-ble/Deskflow Bluetooth Bridge.app" \
  --stderr /tmp/deskflow-ble-client.log --args client SERVICE_UUID
```

In Deskflow, leave the server on TCP port `24800`, accessible on its loopback address. On the client, point Deskflow at `127.0.0.1:24801` and keep TLS enabled. If macOS asks to pair the Macs on the first connection, verify the displayed codes and confirm on both Macs. The bridge's optional final argument overrides the server target port or client listening port, respectively. Return the Deskflow client to its previous address to switch back. Stop each helper with Activity Monitor or terminate its `DeskflowBLEBridge` process to remove its temporary listener and advertisement.

The client helper binds only to `127.0.0.1`. The service UUID selects the experiment's peer during discovery. Keep Deskflow's certificate fingerprints configured for peer identity.

## Measure latency without changing Deskflow

Run `python3 tools/macos-ble-bridge/bench.py echo` on the server Mac. Start the helper there with `server SERVICE_UUID 25100` and start the client helper with `client SERVICE_UUID 25101`. Then measure RTT from the client Mac.

```sh
python3 tools/macos-ble-bridge/bench.py measure 127.0.0.1:25101
```

For a LAN reference, also bind the echo program to the server's LAN IPv4 address with `--bind 127.0.0.1 --bind SERVER_LAN_IP`, then add `SERVER_LAN_IP:25100` to the `measure` command. Ensure the benchmark's LAN connection goes directly to the server if a proxy client runs on either Mac. Stop the echo process after the test. The measurement checks receipt of identical payloads and reports RTT for established connections. Mouse-to-display delay also includes input capture, event injection, and rendering.
