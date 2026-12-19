// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import CryptoKit
import Foundation
import Network

private func usage() -> Never {
    log("""
    Usage:
      DeskflowDualPath keygen KEY_FILE
      DeskflowDualPath server KEY_FILE WIFI_BIND_IP [APP_PORT BLE_PORT WIFI_PORT]
      DeskflowDualPath client KEY_FILE SERVER_HOST [APP_PORT BLE_PORT WIFI_PORT]
    """)
    exit(EXIT_FAILURE)
}

private func port(_ number: String) -> NWEndpoint.Port {
    guard let raw = UInt16(number), raw > 0, let result = NWEndpoint.Port(rawValue: raw) else { usage() }
    return result
}

let args = CommandLine.arguments
guard args.count >= 3 else { usage() }
let keyFile = URL(fileURLWithPath: args[2])
do {
    if args[1] == "keygen", args.count == 3 {
        umask(0o077)
        let data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try data.write(to: keyFile, options: .withoutOverwriting)
        exit(EXIT_SUCCESS)
    }
    guard [4, 7].contains(args.count), ["client", "server"].contains(args[1]) else { usage() }
    let attrs = try FileManager.default.attributesOfItem(atPath: keyFile.path)
    guard attrs[.type] as? FileAttributeType == .typeRegular,
          let permissions = attrs[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0,
          (attrs[.size] as? NSNumber)?.intValue == 32 else {
        log("Use a private 32-byte key file with permissions 0600.")
        exit(EXIT_FAILURE)
    }
    let key = try Data(contentsOf: keyFile)
    guard key.count == 32 else { usage() }
    let server = args[1] == "server"
    let defaults = server ? ["24800", "24802", "24803"] : ["24802", "24801", "24803"]
    let ports = (args.count == 7 ? Array(args.suffix(3)) : defaults).map(port)
    guard Set(ports.map(\.rawValue)).count == 3 else { usage() }
    let config = Configuration(server: server, lan: NWEndpoint.Host(args[3]), lanPort: ports[2],
                               blePort: ports[1], appPort: ports[0], key: key)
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
