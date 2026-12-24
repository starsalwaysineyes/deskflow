// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import AppKit
import CryptoKit
import Foundation
import Network

private func usage() -> Never {
    peerLog("""
    Usage:
      DeskflowPeer keygen KEY_FILE
      DeskflowPeer run KEY_FILE --side left|right --peer HOST [OPTIONS]
      DeskflowPeer [--background]     (Load ~/Library/Deskflow/peer-config.json; --background hides window)

    Options:
      --peer-name NAME                   Display name of peer Mac shown in GUI
      --peer-edge left|right|top|bottom  Override initial physical peer position
      --udp-port PORT                    Local Wi-Fi UDP port (default: 24813)
      --peer-udp-port PORT               Remote Wi-Fi UDP port (default: same as --udp-port)
      --ble-uuid UUID                    Shared BLE service UUID (omit or pass --wifi-only for Wi-Fi only)
      --ble-batch-ms N                   BLE latest-mouse-wins coalescing window (default: 12)
      --wifi-only                        Disable CoreBluetooth L2CAP lane
      --show-ui                          Open the status & layout window immediately on launch
      --no-ui                            Run without menu bar UI
      --test-ble-listen PORT             (Test only) Simulate BLE lane as loopback TCP listener
      --test-ble-connect PORT            (Test only) Simulate BLE lane as loopback TCP client
      --headless-control PORT            (Test only) Headless NDJSON control socket instead of CGEventTap
    """)
    exit(EXIT_FAILURE)
}

private func parsePeerEdge(_ raw: String) -> PeerEdge? {
    switch raw {
    case "left": return .left
    case "right": return .right
    case "top": return .top
    case "bottom": return .bottom
    default: return nil
    }
}

private func parsePort(_ raw: String) -> UInt16 {
    guard let p = UInt16(raw), p > 0 else { usage() }
    return p
}

/// Optional headless TCP NDJSON driver for automated end-to-end integration tests
/// (exercises the exact real DualTransport + PeerController without Accessibility permission).
final class HeadlessDriver {
    private let controller: PeerController
    private var listener: NWListener?
    private var clientConn: NWConnection?
    private var readBuf = Data()

    init(controller: PeerController, port: UInt16) throws {
        self.controller = controller
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { state in
            if case .ready = state { peerLog("Headless control listening on 127.0.0.1:\(port)") }
        }
        l.start(queue: .main)
        listener = l
    }

    func emit(_ action: HostAction) {
        let line: String
        switch action {
        case .captureLocalCursor(let hide, _, _): line = "ACTION capture hide=\(hide)\n"
        case .releaseLocalCursor(let x, let y): line = String(format: "ACTION release x=%.1f y=%.1f\n", x, y)
        case .hidePassiveCursor(let x, let y): line = String(format: "ACTION hide_passive x=%.1f y=%.1f\n", x, y)
        case .showLocalCursor: line = "ACTION show_local\n"
        case .injectMouseMove(let x, let y, let b, _): line = String(format: "ACTION move x=%.1f y=%.1f b=%d\n", x, y, b)
        case .injectMouseButton(let b, let d, let c, let x, let y, _): line = String(format: "ACTION button b=%d down=%d clicks=%d x=%.1f y=%.1f\n", b.rawValue, d ? 1 : 0, c, x, y)
        case .injectScroll(let cont, let dx, let dy, _, _, _): line = "ACTION scroll cont=\(cont ? 1 : 0) dx=\(dx) dy=\(dy)\n"
        case .injectKey(let k, let d, let r, let f): line = "ACTION key code=\(k) down=\(d ? 1 : 0) rep=\(r ? 1 : 0) flags=\(f)\n"
        case .injectFlags(let k, let f): line = "ACTION flags code=\(k) flags=\(f)\n"
        case .toggleInputSource: line = "ACTION toggle_ime\n"
        }
        clientConn?.send(content: Data(line.utf8), completion: .idempotent)
    }

    private func accept(_ conn: NWConnection) {
        clientConn?.cancel()
        clientConn = conn
        readBuf.removeAll(keepingCapacity: true)
        conn.start(queue: .main)
        readLoop(conn)
    }

    private func readLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] data, _, complete, err in
            guard let self, let conn, self.clientConn === conn else { return }
            if let data, !data.isEmpty {
                if self.readBuf.count + data.count > 64 * 1024 {
                    conn.cancel()
                    return
                }
                self.readBuf.append(data)
                while let nl = self.readBuf.firstIndex(of: 0x0a) {
                    let lineData = self.readBuf.prefix(upTo: nl)
                    self.readBuf.removeSubrange(...nl)
                    if let line = String(data: lineData, encoding: .utf8) {
                        self.handleCommand(line.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
            }
            if complete || err != nil { conn.cancel() } else { self.readLoop(conn) }
        }
    }

    private func handleCommand(_ cmd: String) {
        let parts = cmd.split(separator: " ").map(String.init)
        guard let op = parts.first else { return }
        switch op {
        case "move" where parts.count == 5:
            if let lx = Double(parts[1]), let ly = Double(parts[2]),
               let dx = Double(parts[3]), let dy = Double(parts[4]) {
                _ = controller.handleLocalMouseMove(localX: lx, localY: ly, deltaX: dx, deltaY: dy, flags: 0, nowNs: peerNowNs())
            }
        case "button" where parts.count == 4:
            if let bRaw = UInt8(parts[1]), let btn = MouseButton(rawValue: bRaw),
               let down = Int(parts[2]), let clicks = UInt8(parts[3]) {
                _ = controller.handleLocalMouseButton(button: btn, isDown: down != 0, clickCount: clicks, flags: 0)
            }
        case "key" where parts.count == 3:
            if let code = UInt16(parts[1]), let down = Int(parts[2]) {
                _ = controller.handleLocalKey(keyCode: code, isDown: down != 0, isRepeat: false, flags: 0)
            }
        case "scroll" where parts.count == 3:
            if let dx = Int16(parts[1]), let dy = Int16(parts[2]) {
                _ = controller.handleLocalScroll(isContinuous: true, deltaX: dx, deltaY: dy, scrollPhase: 0, momentumPhase: 0, flags: 0)
            }
        case "state":
            let reply = "STATE \(controller.state) epoch=\(controller.currentEpoch)\n"
            clientConn?.send(content: Data(reply.utf8), completion: .idempotent)
        default:
            break
        }
    }
}

let rawArgs = CommandLine.arguments
// Strip macOS LaunchServices `-psn_*` argument if launched from Finder/Spotlight.
let args = [rawArgs[0]] + rawArgs.dropFirst().filter { !$0.hasPrefix("-psn_") }

if args.count == 3, args[1] == "keygen" {
    do {
        umask(0o077)
        let data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try data.write(to: URL(fileURLWithPath: args[2]), options: .withoutOverwriting)
        exit(EXIT_SUCCESS)
    } catch {
        peerLog("keygen failed: \(error)")
        exit(EXIT_FAILURE)
    }
}

var keyPath: String?
var side: PeerSide?
var peerHost: String?
var peerName: String?
var explicitPeerEdge: PeerEdge?
var udpListenPort: UInt16 = 24813
var udpPeerPort: UInt16?
var bleUUID: UUID?
var bleBatchMs = 12
var wifiOnly = false
var showUI = false
var disableUI = false
var testBleListen: UInt16?
var testBleConnect: UInt16?
var headlessControl: UInt16?
var loadedFromSavedConfig = false

let loadSavedStandalone = (args.count == 1) || (args.count == 2 && args[1] == "--background")
let existingSaved = loadSavedStandalone ? PeerSavedConfig.load() : nil

if loadSavedStandalone {
    guard let saved = existingSaved else { usage() }
    keyPath = saved.keyPath
    side = saved.side == "left" ? .left : (saved.side == "right" ? .right : nil)
    peerHost = saved.peerHost
    peerName = saved.peerName
    udpListenPort = saved.udpListenPort
    udpPeerPort = saved.udpPeerPort
    bleUUID = saved.bleUUID.flatMap(UUID.init(uuidString:))
    bleBatchMs = saved.bleBatchMs
    wifiOnly = saved.wifiOnly
    showUI = (args.count == 1)
    loadedFromSavedConfig = true
} else {
    guard args.count >= 3, args[1] == "run" else { usage() }
    keyPath = args[2]
    var idx = 3
    while idx < args.count {
        switch args[idx] {
        case "--side":
            guard idx + 1 < args.count else { usage() }
            if args[idx + 1] == "left" { side = .left }
            else if args[idx + 1] == "right" { side = .right }
            else { usage() }
            idx += 2
        case "--peer":
            guard idx + 1 < args.count else { usage() }
            peerHost = args[idx + 1]
            idx += 2
        case "--peer-name":
            guard idx + 1 < args.count else { usage() }
            peerName = args[idx + 1]
            idx += 2
        case "--peer-edge":
            guard idx + 1 < args.count, let e = parsePeerEdge(args[idx + 1]) else { usage() }
            explicitPeerEdge = e
            idx += 2
        case "--udp-port":
            guard idx + 1 < args.count else { usage() }
            udpListenPort = parsePort(args[idx + 1])
            idx += 2
        case "--peer-udp-port":
            guard idx + 1 < args.count else { usage() }
            udpPeerPort = parsePort(args[idx + 1])
            idx += 2
        case "--ble-uuid":
            guard idx + 1 < args.count, let id = UUID(uuidString: args[idx + 1]) else { usage() }
            bleUUID = id
            idx += 2
        case "--ble-batch-ms":
            guard idx + 1 < args.count, let v = Int(args[idx + 1]), (0...100).contains(v) else { usage() }
            bleBatchMs = v
            idx += 2
        case "--wifi-only":
            wifiOnly = true
            idx += 1
        case "--show-ui":
            showUI = true
            idx += 1
        case "--no-ui":
            disableUI = true
            idx += 1
        case "--test-ble-listen":
            guard idx + 1 < args.count else { usage() }
            testBleListen = parsePort(args[idx + 1])
            idx += 2
        case "--test-ble-connect":
            guard idx + 1 < args.count else { usage() }
            testBleConnect = parsePort(args[idx + 1])
            idx += 2
        case "--headless-control":
            guard idx + 1 < args.count else { usage() }
            headlessControl = parsePort(args[idx + 1])
            idx += 2
        default:
            usage()
        }
    }
}

guard let chosenSide = side, let resolvedKeyPath = keyPath else { usage() }

let savedForMerge = (headlessControl == nil) ? (existingSaved ?? PeerSavedConfig.load()) : nil

do {
    let keyURL = URL(fileURLWithPath: resolvedKeyPath)
    let attrs = try FileManager.default.attributesOfItem(atPath: keyURL.path)
    guard attrs[.type] as? FileAttributeType == .typeRegular,
          let perms = attrs[.posixPermissions] as? NSNumber, perms.intValue & 0o077 == 0,
          (attrs[.size] as? NSNumber)?.intValue == 32 else {
        peerLog("Use a private 32-byte key file with permissions 0600.")
        exit(EXIT_FAILURE)
    }
    let key = try Data(contentsOf: keyURL)
    guard key.count == 32 else { usage() }

    signal(SIGPIPE, SIG_IGN)
    let config = PeerConfig(
        side: chosenSide,
        key: key,
        peerHost: peerHost,
        udpListenPort: udpListenPort,
        udpPeerPort: udpPeerPort ?? udpListenPort,
        bleServiceUUID: bleUUID,
        bleBatchMs: bleBatchMs,
        wifiOnly: wifiOnly,
        testBleListenPort: testBleListen,
        testBleConnectPort: testBleConnect,
        headlessTestControlPort: headlessControl
    )

    let initialPeerEdge: PeerEdge
    let initialOffsetX: Double?
    let initialOffsetY: Double?
    let initialAllowVertical: Bool
    let initialLayoutVersion: UInt64
    if let explicit = explicitPeerEdge {
        initialPeerEdge = explicit
        initialOffsetX = nil
        initialOffsetY = nil
        initialAllowVertical = savedForMerge?.allowVerticalCrossing ?? true
        initialLayoutVersion = 0
    } else if let saved = savedForMerge, saved.side == chosenSide.description {
        initialPeerEdge = saved.peerEdge
        initialOffsetX = saved.peerOffsetX.map(Double.init)
        initialOffsetY = saved.peerOffsetY.map(Double.init)
        initialAllowVertical = saved.allowVerticalCrossing ?? true
        initialLayoutVersion = (saved.peerOffsetX != nil && saved.peerOffsetY != nil) ? saved.layoutVersion : 0
    } else {
        initialPeerEdge = PeerEdge.defaultFor(side: chosenSide)
        initialOffsetX = nil
        initialOffsetY = nil
        initialAllowVertical = true
        initialLayoutVersion = 0
    }

    var savedRecord = PeerSavedConfig(
        keyPath: resolvedKeyPath,
        side: chosenSide.description,
        peerHost: peerHost,
        peerName: peerName ?? savedForMerge?.peerName,
        udpListenPort: udpListenPort,
        udpPeerPort: udpPeerPort ?? udpListenPort,
        bleUUID: bleUUID?.uuidString,
        bleBatchMs: bleBatchMs,
        wifiOnly: wifiOnly,
        peerEdge: initialPeerEdge,
        peerOffsetX: initialOffsetX.map { Int16(max(-32000, min(32000, Int($0.rounded())))) },
        peerOffsetY: initialOffsetY.map { Int16(max(-32000, min(32000, Int($0.rounded())))) },
        allowVerticalCrossing: initialAllowVertical,
        layoutVersion: initialLayoutVersion
    )
    if headlessControl == nil && !loadedFromSavedConfig {
        savedRecord.save()
    }

    let controller = PeerController(
        side: chosenSide,
        peerEdge: initialPeerEdge,
        peerOffsetX: initialOffsetX,
        peerOffsetY: initialOffsetY,
        allowVerticalCrossing: initialAllowVertical,
        layoutVersion: initialLayoutVersion
    )
    let transport = DualTransport(config: config)
    var macHID: MacHID?
    var headless: HeadlessDriver?
    var uiController: PeerUIController?

    controller.onNetSend = { [weak transport] intent in transport?.send(intent) }
    controller.onLayoutChanged = { [weak controller] ox, oy, allowVert, ver in
        peerLog("Layout updated: peerOffset=(\(ox),\(oy)) allowVertical=\(allowVert) (ver=\(ver))")
        if headlessControl == nil {
            savedRecord.peerEdge = controller?.peerEdge ?? savedRecord.peerEdge
            savedRecord.peerOffsetX = ox
            savedRecord.peerOffsetY = oy
            savedRecord.allowVerticalCrossing = allowVert
            savedRecord.layoutVersion = ver
            savedRecord.save()
        }
    }
    transport.queryLocalScreen = { [weak controller] in controller?.localScreen ?? .defaultBounds }
    transport.queryCurrentEpoch = { [weak controller] in controller?.currentEpoch ?? 0 }
    transport.onPeerPresenceChanged = { [weak controller] connected, screen, epoch in
        controller?.updatePeerConnected(connected, peerScreen: screen, peerEpoch: epoch)
        peerLog("Peer \(chosenSide.opposite) \(connected ? "connected" : "disconnected")")
    }
    transport.onNewSession = { [weak controller] in
        controller?.resetForNewSession()
    }
    transport.onMessage = { [weak controller] msg, lane in
        controller?.handleRemoteMessage(msg, lane: lane)
    }

    if let hPort = headlessControl {
        let drv = try HeadlessDriver(controller: controller, port: hPort)
        controller.onHostAction = { [weak drv] action in drv?.emit(action) }
        headless = drv
    } else {
        let hid = MacHID(controller: controller)
        controller.onHostAction = { [weak hid] action in hid?.perform(action) }
        let hidStarted = hid.start(prompt: true)
        if !hidStarted && disableUI { exit(EXIT_FAILURE) }
        macHID = hid
    }

    try transport.start()

    // SIGUSR1 live telemetry
    signal(SIGUSR1, SIG_IGN)
    let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    usr1.setEventHandler {
        peerLog("Telemetry: \(controller.telemetrySummary()) | \(transport.telemetrySummary())")
    }
    usr1.resume()

    // Safe cleanup on SIGINT / SIGTERM / Quit: notify peer, flush briefly, and ALWAYS restore local cursor!
    let shutdown: () -> Void = {
        controller.emergencyRelease()
        macHID?.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) {
            transport.stop()
            exit(EXIT_SUCCESS)
        }
    }
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigInt.setEventHandler(handler: shutdown)
    sigInt.resume()
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigTerm.setEventHandler(handler: shutdown)
    sigTerm.resume()

    peerLog("DeskflowPeer (\(chosenSide), offset=(\(Int(controller.peerOffsetX)),\(Int(controller.peerOffsetY))), vert=\(controller.allowVerticalCrossing)) running")
    if headlessControl == nil && !disableUI {
        let app = NSApplication.shared
        let ui = PeerUIController(
            controller: controller,
            transport: transport,
            macHID: macHID,
            peerDisplayName: savedRecord.peerName,
            showWindowOnLaunch: showUI,
            onQuitRequested: shutdown
        )
        controller.onStateChanged = { [weak ui] in ui?.notifyStateChanged() }
        app.delegate = ui
        uiController = ui
        withExtendedLifetime((controller, transport, macHID, headless, uiController, usr1, sigInt, sigTerm)) {
            app.run()
        }
    } else {
        withExtendedLifetime((controller, transport, macHID, headless, usr1, sigInt, sigTerm)) {
            RunLoop.main.run()
        }
    }
} catch {
    peerLog("Cannot start DeskflowPeer: \(error)")
    exit(EXIT_FAILURE)
}
