// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import CryptoKit
import Foundation
import Network

private func usage() -> Never {
    log("""
    Usage:
      DeskflowDualPath keygen KEY_FILE
      DeskflowDualPath server KEY_FILE WIFI_BIND_IP [APP_PORT BLE_PORT WIFI_PORT] [OPTIONS]
      DeskflowDualPath client KEY_FILE SERVER_HOST [APP_PORT BLE_PORT WIFI_PORT] [OPTIONS]

    Options:
      --wifi-mode auto|udp|tcp        Wi-Fi transport mode (default: auto)
      --ble-hedge-ms N                Optional Server->Client BLE hedge delay (default: 0=immediate)
      --ble-batch-ms N                BLE small-frame coalescing window for L2CAP credits (default: 12)
      --reverse-ble-delay-ms N        Client->Server BLE deferral for CNOP suppression (default: 120, 0=symmetric)
      --udp-fec-bytes N               Max payload with unACKed tail FEC per UDP datagram (default: 256, 0=off)
    """)
    exit(EXIT_FAILURE)
}

private func port(_ number: String) -> NWEndpoint.Port {
    guard let raw = UInt16(number), raw > 0, let result = NWEndpoint.Port(rawValue: raw) else { usage() }
    return result
}

private func parseNonNegativeInt(_ raw: String, max limit: Int) -> Int {
    guard let val = Int(raw), val >= 0, val <= limit else { usage() }
    return val
}

var positional: [String] = []
var wifiMode: WiFiMode = .auto
var bleHedgeMs = Tuning.default.bleHedgeMs
var bleBatchMs = Tuning.default.bleBatchMs
var reverseBleDelayMs = Tuning.default.reverseBleDelayMs
var udpFecMaxBytes = Tuning.default.udpFecMaxBytes

var idx = 1
let argv = CommandLine.arguments
while idx < argv.count {
    let arg = argv[idx]
    switch arg {
    case "--wifi-mode":
        guard idx + 1 < argv.count, let parsed = WiFiMode(rawValue: argv[idx + 1]) else { usage() }
        wifiMode = parsed
        idx += 2
    case "--ble-hedge-ms":
        guard idx + 1 < argv.count else { usage() }
        bleHedgeMs = parseNonNegativeInt(argv[idx + 1], max: 500)
        idx += 2
    case "--ble-batch-ms":
        guard idx + 1 < argv.count else { usage() }
        bleBatchMs = parseNonNegativeInt(argv[idx + 1], max: 100)
        idx += 2
    case "--reverse-ble-delay-ms":
        guard idx + 1 < argv.count else { usage() }
        reverseBleDelayMs = parseNonNegativeInt(argv[idx + 1], max: 2000)
        idx += 2
    case "--udp-fec-bytes":
        guard idx + 1 < argv.count else { usage() }
        udpFecMaxBytes = parseNonNegativeInt(argv[idx + 1], max: 1100)
        idx += 2
    default:
        if arg.hasPrefix("--") { usage() }
        positional.append(arg)
        idx += 1
    }
}

guard positional.count >= 2 else { usage() }
let keyFile = URL(fileURLWithPath: positional[1])
do {
    if positional[0] == "keygen", positional.count == 2 {
        umask(0o077)
        let data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try data.write(to: keyFile, options: .withoutOverwriting)
        exit(EXIT_SUCCESS)
    }
    guard [3, 6].contains(positional.count), ["client", "server"].contains(positional[0]) else { usage() }
    let attrs = try FileManager.default.attributesOfItem(atPath: keyFile.path)
    guard attrs[.type] as? FileAttributeType == .typeRegular,
          let permissions = attrs[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0,
          (attrs[.size] as? NSNumber)?.intValue == 32 else {
        log("Use a private 32-byte key file with permissions 0600.")
        exit(EXIT_FAILURE)
    }
    let key = try Data(contentsOf: keyFile)
    guard key.count == 32 else { usage() }
    let server = positional[0] == "server"
    let defaults = server ? ["24800", "24802", "24803"] : ["24802", "24801", "24803"]
    let ports = (positional.count == 6 ? Array(positional.suffix(3)) : defaults).map(port)
    guard Set(ports.map(\.rawValue)).count == 3 else { usage() }
    let tuning = Tuning(
        wifiMode: wifiMode,
        bleHedgeMs: bleHedgeMs,
        bleBatchMs: bleBatchMs,
        reverseBleDelayMs: reverseBleDelayMs,
        udpFecMaxBytes: udpFecMaxBytes,
        udpMaxPayload: Tuning.default.udpMaxPayload,
        handshakeWarmupBytes: Tuning.default.handshakeWarmupBytes
    )
    let config = Configuration(
        server: server,
        lan: NWEndpoint.Host(positional[2]),
        lanPort: ports[2],
        blePort: ports[1],
        appPort: ports[0],
        key: key,
        tuning: tuning
    )
    let relay = Relay(config)
    signal(SIGPIPE, SIG_IGN)
    try relay.start()
    signal(SIGUSR1, SIG_IGN)
    let stats = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    stats.setEventHandler { relay.report() }
    stats.resume()
    withExtendedLifetime((relay, stats)) { RunLoop.main.run() }
} catch {
    log("Cannot start DeskflowDualPath: \(error)")
    exit(EXIT_FAILURE)
}
