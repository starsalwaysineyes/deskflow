// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

var args = CommandLine.arguments
let deskflowMode = args.last == "--deskflow"
if deskflowMode { args.removeLast() }
guard (3...4).contains(args.count), ["server", "client"].contains(args[1]), let id = UUID(uuidString: args[2]) else {
    fputs("Usage: DeskflowBLEBridge server|client <service-uuid> [loopback-port] [--deskflow]\n", stderr)
    exit(EXIT_FAILURE)
}
let mode = args[1]
let defaultPort = mode == "server" ? "24800" : "24801"
guard let port = UInt16(args.count == 4 ? args[3] : defaultPort), port > 0 else {
    fputs("The loopback port must be between 1 and 65535.\n", stderr)
    exit(EXIT_FAILURE)
}
guard startBluetooth(mode == "server", id.uuidString, port, deskflowMode) else {
    exit(EXIT_FAILURE)
}
RunLoop.main.run()
