// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

var positional: [String] = []
var deskflowMode = false
var noBatch = false
for arg in CommandLine.arguments.dropFirst() {
    switch arg {
    case "--deskflow": deskflowMode = true
    case "--no-batch": noBatch = true
    default: positional.append(arg)
    }
}
guard (2...3).contains(positional.count), ["server", "client"].contains(positional[0]), let id = UUID(uuidString: positional[1]) else {
    fputs("Usage: DeskflowBLEBridge server|client <service-uuid> [loopback-port] [--deskflow] [--no-batch]\n", stderr)
    exit(EXIT_FAILURE)
}
let mode = positional[0]
let defaultPort = mode == "server" ? "24800" : "24801"
guard let port = UInt16(positional.count == 3 ? positional[2] : defaultPort), port > 0 else {
    fputs("The loopback port must be between 1 and 65535.\n", stderr)
    exit(EXIT_FAILURE)
}
signal(SIGPIPE, SIG_IGN)
let batchSmallWrites = deskflowMode && !noBatch
guard startBluetoothBridge(mode == "server", id.uuidString, port, deskflowMode, batchSmallWrites: batchSmallWrites) else {
    exit(EXIT_FAILURE)
}
RunLoop.main.run()
