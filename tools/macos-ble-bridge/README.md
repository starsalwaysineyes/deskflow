# Bluetooth LE for Deskflow on two Macs

The macOS build of this fork can send keyboard and mouse events between two Macs over an encrypted Bluetooth Low Energy L2CAP channel. Each Mac runs Deskflow. The server shares its keyboard and mouse with one client. The server advertises a service UUID, and the client reads the channel number over an encrypted Bluetooth connection. Deskflow authenticates both Macs using its existing TLS certificates.

## Use the integrated transport

Build the fork on macOS using the [Deskflow build instructions](../../docs/dev/build.md) and Apple's Swift compiler. Install the resulting app on both Macs.

1. Select the server and client roles and configure the screen layout as usual. Enable Bluetooth on both Macs.
2. On the server, open **Preferences → Network**, select **Use Bluetooth LE**, and choose **Generate ID**. Copy the service ID and save.
3. On the client, enable the same option, paste the server's ID and save. Start both sides. Allow Bluetooth access and confirm matching pairing codes if macOS asks. Verify the Deskflow certificate fingerprints when prompted.
4. To return to LAN, clear **Use Bluetooth LE** on both Macs. Deskflow retains the previous host and network interface.

The service ID selects a peer for discovery. Keep TLS and client certificate verification enabled. In Bluetooth mode, Deskflow uses the configured TCP port on each Mac's loopback interface. The two local ports can differ. The client discovers the service before listening and reconnects automatically after a disconnect. For latency-sensitive use, disable clipboard sharing on the server if another tool already syncs it.

## Use the standalone bridge with an existing Deskflow installation

To use Wi-Fi and Bluetooth together, follow the [dual-path relay setup](../macos-dual-path/README.md). That setup uses a different server bridge port.

For a signed Deskflow installation, build the companion app from the same Swift source with Apple's Command Line Tools and Swift 5.7 or later. Run these commands from the repository root.

```sh
sh tools/macos-ble-bridge/build.sh /tmp/deskflow-ble
```

Run `uuidgen` once and use the same UUID for both commands below. Enable Bluetooth on both Macs and approve access if macOS asks. Run the server-side app first on the Mac sharing its keyboard and mouse.

```sh
open -n -a "/tmp/deskflow-ble/Deskflow Bluetooth Bridge.app" \
  --stderr /tmp/deskflow-ble-server.log --args server SERVICE_UUID 24800 --deskflow
```

Then start the companion app on the Deskflow client Mac.

```sh
open -n -a "/tmp/deskflow-ble/Deskflow Bluetooth Bridge.app" \
  --stderr /tmp/deskflow-ble-client.log --args client SERVICE_UUID 24801 --deskflow
```

In Deskflow, keep the server on TCP port `24800`, accessible on its loopback address. Once the client log shows `Listening on 127.0.0.1:24801`, point the client at `127.0.0.1:24801` and reconnect. Keep TLS and certificate verification enabled. To switch back, reconnect to the previous LAN address. Stop the standalone helpers before using the integrated mode.

The optional port selects the server's local destination or the client's loopback listener. The `--deskflow` flag starts Bluetooth discovery at launch, requests low connection latency and batches small writes during bursts. Without it, discovery starts on the first TCP connection. Pass `--no-batch` together with `--deskflow` when pairing the bridge with `DeskflowDualPath` so the bridge keeps low BLE connection latency without stacking a second batch timer on top of the dual-path scheduler.

## Measure latency without changing Deskflow

Run `python3 tools/macos-ble-bridge/bench.py echo` on the server Mac. Start the helper there with `server SERVICE_UUID 25100` and start the client helper with `client SERVICE_UUID 25101`. Then measure RTT from the client Mac.

```sh
python3 tools/macos-ble-bridge/bench.py measure 127.0.0.1:25101
```

For a LAN reference, also bind the echo program to the server's LAN IPv4 address with `--bind 127.0.0.1 --bind SERVER_LAN_IP`, then add `SERVER_LAN_IP:25100` to the `measure` command. Ensure the benchmark's LAN connection goes directly to the server if a proxy client runs on either Mac. Stop the echo process after the test. The measurement checks receipt of identical payloads and reports RTT for established connections. Mouse-to-display delay also includes input capture, event injection, and rendering.
