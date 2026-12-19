// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation
import Network

enum WiFiMode: String {
    case auto
    case udp
    case tcp
}

struct Tuning {
    let wifiMode: WiFiMode
    /// Optional hedge delay (ms) for Server->Client BLE writes during healthy Wi-Fi bursts.
    /// Default 0: send the first update immediately at 0ms so AWDL blackouts never incur hedge lag.
    let bleHedgeMs: Int
    /// Single coalescing window (ms) after a small BLE frame (<256B) to protect CoreBluetooth
    /// L2CAP CoC credits (replaces v1's 16ms + 12ms double-batching with one 12ms window).
    /// During healthy Wi-Fi, peerAckedOffset advances within this window so BLE skips stale bytes.
    let bleBatchMs: Int
    /// Deferral delay (ms) for Client->Server BLE writes after initial handshake.
    /// Keeps reverse CNOP traffic off half-duplex BLE while Wi-Fi is healthy.
    let reverseBleDelayMs: Int
    /// Target max payload (bytes) when piggybacking unACKed FEC tail bytes on Wi-Fi UDP.
    let udpFecMaxBytes: Int
    /// Hard max payload per Wi-Fi UDP datagram (safe under 1500B MTU).
    let udpMaxPayload: Int
    /// Client->Server byte threshold during which initial Deskflow TLS handshake races aggressively.
    let handshakeWarmupBytes: UInt64

    static let `default` = Tuning(
        wifiMode: .auto,
        bleHedgeMs: 0,
        bleBatchMs: 12,
        reverseBleDelayMs: 120,
        udpFecMaxBytes: 256,
        udpMaxPayload: 1100,
        handshakeWarmupBytes: 8 * 1024
    )
}

@inline(__always)
func monotonicNowNs() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

/// One authenticated transport link attached to a Session.
final class Link {
    let connection: NWConnection
    let transport: TransportKind
    let connID: UInt32
    var path: PathID { transport.path }
    var isDatagram: Bool { transport.isDatagram }

    var outputOffset: UInt64
    var nextPktSeq: UInt64 = 1
    var writing = false
    var readPaused = false
    var inFlightUDP = 0
    var finSent = false
    var initialOffered: UInt64

    var lastActivityNs: UInt64
    var lastAckSentOffset: UInt64 = 0
    var lastBleAckSentNs: UInt64 = 0
    var lastPingSentNs: UInt64 = 0

    var udpReplay = ReplayWindow()
    var tcpSeq = StrictSequence()
    var frameBuffer = FrameBuffer()

    init(_ connection: NWConnection, _ transport: TransportKind, connID: UInt32,
         readFrom: UInt64, writeFrom: UInt64) {
        self.connection = connection
        self.transport = transport
        self.connID = connID
        self.initialOffered = readFrom
        self.outputOffset = writeFrom
        self.lastActivityNs = monotonicNowNs()
    }

    func takeSeq() -> UInt64 {
        let seq = nextPktSeq
        nextPktSeq &+= 1
        return seq
    }
}

final class Session {
    let id: UUID
    let isServer: Bool
    let clientSalt: Data
    let tuning: Tuning
    private let masterKey: Data
    private let app: NWConnection

    private(set) var serverNonce: Data?
    private(set) var crypto: SessionCrypto?
    private(set) var links: [PathID: Link] = [:]
    private(set) var seenConnIDs: Set<UInt32> = []
    private(set) var received = ReceiveWindow()
    private(set) var hasJoined = false
    private(set) var appEnded = false

    var onLost: ((PathID) -> Void)?
    var onStop: (() -> Void)?
    var onUDPControl: ((Data, Link) -> Void)?

    private var sendDirection: Direction { isServer ? .serverToClient : .clientToServer }
    private var recvDirection: Direction { isServer ? .clientToServer : .serverToClient }

    private var history = SendWindow()
    private var peerAckedOffset: UInt64 = 0
    private var unackedMarks: [(endOffset: UInt64, tsNs: UInt64)] = []
    private var lastAppReadNs: UInt64 = 0
    private var idleTransitionBurst = false
    private var wifiSuspectStall = false

    private var closed = false
    private var reading = false
    private var appPendingBytes = 0
    private var peerEOFOffset: UInt64?
    private var appFinSent = false
    private var appFinDelivered = false
    private var finAcknowledged = false

    // Timers
    private var expiry: DispatchWorkItem?
    private var bleScheduleTimer: DispatchWorkItem?
    private var bleScheduleDeadlineNs: UInt64 = 0
    private var udpTLPTimer: DispatchWorkItem?
    private var udpTLPBackoffMs: Int = 20
    private var wifiAckTimer: DispatchWorkItem?
    private var bleAckTimer: DispatchWorkItem?
    private var livenessTimer: DispatchSourceTimer?

    // Telemetry
    private var firstBytes: [PathID: UInt64] = [:]
    private var duplicates: UInt64 = 0
    private var skippedBytes: [PathID: UInt64] = [:]
    private var bleSentBytes: UInt64 = 0
    private var wifiSentBytes: UInt64 = 0
    private var udpPacketsSent: UInt64 = 0
    private var udpTLPPackets: UInt64 = 0
    private var wifiStallCount: UInt64 = 0
    private var oooBufferedCount: UInt64 = 0
    private var stats = LatencyStats()

    init(id: UUID, isServer: Bool, clientSalt: Data, masterKey: Data, app: NWConnection, tuning: Tuning) {
        self.id = id
        self.isServer = isServer
        self.clientSalt = clientSalt
        self.masterKey = masterKey
        self.app = app
        self.tuning = tuning
    }

    func installServerNonce(_ nonce: Data) -> Bool {
        guard nonce.count == 16 else { return false }
        if let existing = serverNonce {
            return existing == nonce
        }
        serverNonce = nonce
        crypto = SessionCrypto(masterKey: masterKey, session: id, clientSalt: clientSalt, serverNonce: nonce)
        return true
    }

    func start() {
        log("Opening one local stream")
        expireIfOffline()
        startLivenessTimer()
        app.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.readApp()
            case .waiting, .failed, .cancelled:
                self?.stop("Local connection unavailable")
            default:
                break
            }
        }
        app.start(queue: .main)
    }

    func report() {
        let wifiFirst = firstBytes[.wifi, default: 0]
        let bleFirst = firstBytes[.bluetooth, default: 0]
        let skipWifi = skippedBytes[.wifi, default: 0]
        let skipBle = skippedBytes[.bluetooth, default: 0]
        let wifiLabel = links[.wifi]?.transport.description ?? "offline"
        log("Bytes delivered=\(received.next) wifi-first=\(wifiFirst) bluetooth-first=\(bleFirst) duplicate=\(duplicates) skipped-wifi=\(skipWifi) skipped-ble=\(skipBle) sent=\(history.end)")
        log("Paths wifi=\(wifiLabel) wifi-tx=\(wifiSentBytes) ble-tx=\(bleSentBytes) udp-pkts=\(udpPacketsSent) tlp=\(udpTLPPackets) stalls=\(wifiStallCount) ooo=\(oooBufferedCount) | \(stats.summary())")
    }

    func stop(_ reason: String) {
        guard !closed else { return }
        closed = true
        expiry?.cancel()
        bleScheduleTimer?.cancel()
        udpTLPTimer?.cancel()
        wifiAckTimer?.cancel()
        bleAckTimer?.cancel()
        livenessTimer?.cancel()
        livenessTimer = nil
        log(reason)
        report()
        app.stateUpdateHandler = nil
        app.cancel()
        for link in links.values {
            link.connection.stateUpdateHandler = nil
            link.connection.cancel()
        }
        links.removeAll()
        onStop?()
    }

    func canResume(at offset: UInt64) -> Bool {
        history.start <= max(offset, peerAckedOffset) && offset <= history.end
    }

    func isActiveConnID(_ connID: UInt32, on path: PathID) -> Link? {
        guard let link = links[path], link.connID == connID else { return nil }
        return link
    }

    func registerConnID(_ connID: UInt32) -> Bool {
        guard connID != 0, !seenConnIDs.contains(connID) else { return false }
        seenConnIDs.insert(connID)
        return true
    }

    func attach(_ connection: NWConnection, transport: TransportKind, connID: UInt32,
                readFrom: UInt64, writeFrom: UInt64, initialBuffer: FrameBuffer = FrameBuffer()) {
        guard !closed else { connection.cancel(); return }
        expiry?.cancel()
        expiry = nil
        hasJoined = true

        if writeFrom > peerAckedOffset && writeFrom <= history.end {
            advancePeerAck(to: writeFrom, fromWiFi: transport.path == .wifi, nowNs: monotonicNowNs())
        }
        let startWrite = max(writeFrom, peerAckedOffset)
        let link = Link(connection, transport, connID: connID, readFrom: readFrom, writeFrom: startWrite)
        link.frameBuffer = initialBuffer
        if let previous = links.updateValue(link, forKey: transport.path) {
            previous.connection.stateUpdateHandler = nil
            previous.connection.cancel()
        }
        if transport.path == .wifi {
            // Clear any timers tied to a replaced Wi-Fi link so TLP can re-arm cleanly.
            udpTLPTimer?.cancel()
            udpTLPTimer = nil
            wifiAckTimer?.cancel()
            wifiAckTimer = nil
            wifiSuspectStall = false
            udpTLPBackoffMs = 20
        } else {
            cancelBleSchedule()
            bleAckTimer?.cancel()
            bleAckTimer = nil
        }
        let modeNote = transport.path == .wifi ? " (\(transport == .wifiUDP ? "udp" : "tcp"))" : ""
        log("Joined \(transport.path)\(modeNote) at rx=\(readFrom) tx=\(startWrite)")

        connection.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .failed, .cancelled, .waiting:
                self.detach(link)
            default:
                break
            }
        }
        if !link.isDatagram {
            drainLoop: while true {
                switch link.frameBuffer.nextFrame() {
                case .frame(let frame):
                    handleInboundFrame(frame, on: link)
                    guard !closed, links[link.path] === link else { return }
                case .needMore:
                    break drainLoop
                case .invalid:
                    detach(link)
                    return
                }
            }
        }
        readLink(link)
        scheduleWrite(link)
        readApp()
    }

    private func detach(_ link: Link) {
        guard links[link.path] === link else { return }
        links.removeValue(forKey: link.path)
        link.connection.stateUpdateHandler = nil
        link.connection.cancel()
        if link.path == .wifi {
            udpTLPTimer?.cancel()
            udpTLPTimer = nil
            wifiAckTimer?.cancel()
            wifiAckTimer = nil
            wifiSuspectStall = true
            // Wake Bluetooth immediately if it was waiting on a hedge/deferral timer.
            if let ble = links[.bluetooth] {
                cancelBleSchedule()
                writeBluetooth(ble)
            }
        } else {
            cancelBleSchedule()
            bleAckTimer?.cancel()
            bleAckTimer = nil
        }
        log("Lost \(link.path), \(links.count) path(s) remain")
        if appEnded && finAcknowledged && (peerEOFOffset == nil || appFinDelivered) {
            checkFinished()
            return
        }
        if links.isEmpty { expireIfOffline() }
        onLost?(link.path)
    }

    private func expireIfOffline() {
        expiry?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.links.isEmpty else { return }
            self.stop("Both paths unavailable")
        }
        expiry = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(7), execute: timer)
    }

    private func startLivenessTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(1000), repeating: .milliseconds(1000))
        timer.setEventHandler { [weak self] in self?.checkLiveness() }
        timer.resume()
        livenessTimer = timer
    }

    private func checkLiveness() {
        guard !closed else { return }
        let nowNs = monotonicNowNs()

        if let wifi = links[.wifi] {
            let idleMs = nowNs >= wifi.lastActivityNs ? (nowNs - wifi.lastActivityNs) / 1_000_000 : 0
            if !isServer {
                // Retry pings every ~1.5s while idle and only detach after 5s of total silence,
                // so a single lost UDP ping/pong datagram never tears down a healthy link.
                if idleMs >= 5000 && wifi.lastPingSentNs > 0 {
                    log("Wi-Fi liveness probe timed out")
                    detach(wifi)
                    return
                }
                let sincePingMs = wifi.lastPingSentNs > 0 && nowNs >= wifi.lastPingSentNs
                    ? (nowNs - wifi.lastPingSentNs) / 1_000_000 : 5000
                if idleMs >= 1500 && sincePingMs >= 1500 {
                    sendPing(on: wifi, nowNs: nowNs)
                }
            } else if wifi.isDatagram && idleMs >= 15_000 {
                // Clean up stale server-side UDP flow if client vanished.
                detach(wifi)
            }
        }

        // Periodic health ping on idle Bluetooth TCP when Wi-Fi is down.
        if !isServer, links[.wifi] == nil, let ble = links[.bluetooth] {
            let idleMs = nowNs >= ble.lastActivityNs ? (nowNs - ble.lastActivityNs) / 1_000_000 : 0
            if idleMs >= 8000 && ble.lastPingSentNs > 0 {
                detach(ble)
            } else {
                let sincePingMs = ble.lastPingSentNs > 0 && nowNs >= ble.lastPingSentNs
                    ? (nowNs - ble.lastPingSentNs) / 1_000_000 : 8000
                if idleMs >= 3000 && sincePingMs >= 3000 {
                    sendPing(on: ble, nowNs: nowNs)
                }
            }
        }
    }

    // MARK: - Local App Read / Write

    private func readApp() {
        guard !closed, !reading, !appEnded, app.state == .ready else { return }
        // Bound read-ahead relative to fastest sent offset AND confirmed peer ACK,
        // keeping memory bounded while never stalling on a single slow lane.
        let fastest = max(peerAckedOffset, links.values.map(\.outputOffset).max() ?? 0)
        guard history.end - fastest < 64 * 1024 else { return }
        guard history.end - peerAckedOffset < 256 * 1024 else { return }

        reading = true
        app.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            self.reading = false
            guard error == nil else { self.stop("Local read failed"); return }
            let nowNs = monotonicNowNs()
            if let data, !data.isEmpty {
                if self.lastAppReadNs == 0 || (nowNs - self.lastAppReadNs) >= 25_000_000 {
                    // First event after idle (e.g. crossing screen edge or clicking):
                    // send immediately on BOTH paths with 0ms hedge delay.
                    self.idleTransitionBurst = true
                }
                self.lastAppReadNs = nowNs
                self.history.append(data, keepFrom: self.peerAckedOffset)
                self.unackedMarks.append((endOffset: self.history.end, tsNs: nowNs))
                if self.unackedMarks.count > 512 {
                    self.unackedMarks.removeFirst(self.unackedMarks.count - 512)
                }
            }
            if complete {
                self.appEnded = true
            }
            if let wifi = self.links[.wifi] { self.writeWiFi(wifi) }
            if let ble = self.links[.bluetooth] { self.writeBluetooth(ble) }

            if complete {
                // Don't leave a closed Deskflow session hanging indefinitely if the peer
                // never closes the reverse direction, while allowing clean FIN delivery.
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                    guard let self, !self.closed else { return }
                    if self.finAcknowledged && self.peerEOFOffset == nil {
                        self.stop("Local stream finished")
                    } else {
                        self.stop("Local stream closed with writes pending")
                    }
                }
                self.checkFinished()
            } else {
                self.readApp()
            }
        }
    }

    private func checkFinished() {
        guard appEnded, peerAckedOffset == history.end, finAcknowledged, appPendingBytes == 0 else { return }
        if peerEOFOffset != nil {
            guard appFinDelivered else { return }
            stop("Local stream finished")
        }
    }

    private func deliverToApp(_ data: Data) {
        guard !closed, !data.isEmpty else { return }
        appPendingBytes += data.count
        app.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            self.appPendingBytes = max(0, self.appPendingBytes - data.count)
            guard error == nil else { self.stop("Local write failed"); return }
            self.checkPeerEOF()
            self.checkFinished()
            // Resume reading if any link paused due to app backpressure.
            for link in self.links.values where !link.isDatagram && link.readPaused {
                link.readPaused = false
                self.readLink(link)
            }
        })
    }

    private func checkPeerEOF() {
        guard !closed, !appFinSent, let eof = peerEOFOffset, received.next >= eof, appPendingBytes == 0 else { return }
        appFinSent = true
        app.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self, !self.closed else { return }
            self.appFinDelivered = true
            self.checkFinished()
        })
    }

    // MARK: - Outbound Dual-Path Scheduling

    private func scheduleWrite(_ link: Link) {
        if link.path == .wifi {
            writeWiFi(link)
        } else {
            writeBluetooth(link)
        }
    }

    private func writeWiFi(_ link: Link) {
        guard !closed, links[.wifi] === link, let crypto else { return }
        if !link.isDatagram && link.writing { return }

        // Skip any bytes already confirmed delivered via Bluetooth!
        if link.outputOffset < peerAckedOffset {
            skippedBytes[.wifi, default: 0] += peerAckedOffset - link.outputOffset
            link.outputOffset = peerAckedOffset
        }

        if link.outputOffset < history.start {
            detach(link)
            return
        }

        if link.isDatagram {
            writeWiFiUDP(link, crypto: crypto)
        } else {
            writeWiFiTCP(link, crypto: crypto)
        }
    }

    private func writeWiFiUDP(_ link: Link, crypto: SessionCrypto) {
        let maxInFlight = 16
        while link.outputOffset < history.end && link.inFlightUDP < maxInFlight {
            let sendEnd = min(history.end, link.outputOffset + UInt64(tuning.udpMaxPayload))
            let newLen = Int(sendEnd - link.outputOffset)
            let fecFloor = max(peerAckedOffset, history.start)
            let spare = max(0, tuning.udpFecMaxBytes - newLen)
            let pktStart: UInt64
            if spare > 0 && link.outputOffset > fecFloor {
                let back = min(UInt64(spare), link.outputOffset - fecFloor)
                pktStart = link.outputOffset - back
            } else {
                pktStart = link.outputOffset
            }
            guard let payload = history.slice(from: pktStart, to: sendEnd) else {
                detach(link)
                return
            }
            link.outputOffset = sendEnd
            let frame = crypto.seal(
                transport: .wifiUDP,
                direction: sendDirection,
                connID: link.connID,
                pktSeq: link.takeSeq(),
                body: .data(offset: pktStart, peerAck: received.next, payload: payload)
            )
            link.lastAckSentOffset = received.next
            wifiAckTimer?.cancel()
            wifiAckTimer = nil
            wifiSentBytes += UInt64(frame.count)
            udpPacketsSent += 1
            sendDatagram(frame, on: link)
        }

        if appEnded && link.outputOffset == history.end && !link.finSent {
            link.finSent = true
            let frame = crypto.seal(
                transport: .wifiUDP,
                direction: sendDirection,
                connID: link.connID,
                pktSeq: link.takeSeq(),
                body: .fin(eofOffset: history.end, peerAck: received.next)
            )
            link.lastAckSentOffset = received.next
            udpPacketsSent += 1
            sendDatagram(frame, on: link)
        }

        if peerAckedOffset < history.end || (appEnded && !finAcknowledged) {
            armUDPTLP(for: link)
        }
    }

    private func sendDatagram(_ frame: Data, on link: Link) {
        link.inFlightUDP += 1
        link.connection.send(content: frame, completion: .contentProcessed { [weak self, weak link] error in
            guard let self, let link, self.links[.wifi] === link else { return }
            link.inFlightUDP = max(0, link.inFlightUDP - 1)
            if let error {
                // Transient send failure on UDP: detach only if fatal/cancelled.
                if case .posix(let code) = error, code == .ENOBUFS || code == .EAGAIN {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self, weak link] in
                        if let self, let link { self.writeWiFi(link) }
                    }
                    return
                }
                self.detach(link)
                return
            }
            if link.outputOffset < self.history.end {
                self.writeWiFi(link)
            }
            self.readApp()
            self.checkFinished()
        })
    }

    private func armUDPTLP(for link: Link) {
        guard udpTLPTimer == nil, links[.wifi] === link, link.isDatagram else { return }
        let baseDelay = max(14, min(28, Int((stats.wifiBaseRTTMs * 2.0).rounded())))
        let delayMs = max(baseDelay, udpTLPBackoffMs)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.udpTLPTimer = nil
            if let currentWiFi = self.links[.wifi], currentWiFi.isDatagram {
                self.fireUDPTLP(on: currentWiFi)
            }
        }
        udpTLPTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    private func fireUDPTLP(on link: Link) {
        guard !closed, links[.wifi] === link, link.isDatagram, let crypto else { return }
        guard peerAckedOffset < history.end || (appEnded && !finAcknowledged) else { return }

        // UnACKed data survived a TLP interval: mark Wi-Fi as suspect stalled and wake BLE
        // immediately for latency-critical Server->Client traffic (or initial handshake),
        // without prematurely dumping Client->Server CNOP replies onto half-duplex BLE!
        if !wifiSuspectStall && peerAckedOffset < history.end {
            wifiSuspectStall = true
            wifiStallCount += 1
            if (isServer || history.end < tuning.handshakeWarmupBytes), let ble = links[.bluetooth] {
                cancelBleSchedule()
                writeBluetooth(ble)
            }
        }

        if peerAckedOffset < history.end {
            guard peerAckedOffset >= history.start else {
                detach(link)
                return
            }
            // Send up to 4 recovery packets starting at peerAckedOffset so both tail
            // packets and lost bulk segments recover without waiting for TCP's 200ms RTO.
            var cursor = peerAckedOffset
            var sentCount = 0
            while cursor < history.end && sentCount < 4 && link.inFlightUDP < 16 {
                let end = min(history.end, cursor + UInt64(tuning.udpMaxPayload))
                guard let payload = history.slice(from: cursor, to: end) else { break }
                let frame = crypto.seal(
                    transport: .wifiUDP,
                    direction: sendDirection,
                    connID: link.connID,
                    pktSeq: link.takeSeq(),
                    body: .data(offset: cursor, peerAck: received.next, payload: payload)
                )
                link.lastAckSentOffset = received.next
                wifiSentBytes += UInt64(frame.count)
                udpPacketsSent += 1
                udpTLPPackets += 1
                sendDatagram(frame, on: link)
                cursor = end
                sentCount += 1
            }
        }
        if appEnded && peerAckedOffset == history.end && !finAcknowledged {
            let frame = crypto.seal(
                transport: .wifiUDP,
                direction: sendDirection,
                connID: link.connID,
                pktSeq: link.takeSeq(),
                body: .fin(eofOffset: history.end, peerAck: received.next)
            )
            sendDatagram(frame, on: link)
        }

        udpTLPBackoffMs = min(300, max(20, udpTLPBackoffMs * 2))
        if peerAckedOffset < history.end || (appEnded && !finAcknowledged) {
            armUDPTLP(for: link)
        }
    }

    private func writeWiFiTCP(_ link: Link, crypto: SessionCrypto) {
        guard !link.writing else { return }
        if link.outputOffset < history.end {
            guard let payload = history.data(from: link.outputOffset, limit: 16 * 1024) else {
                detach(link)
                return
            }
            let offset = link.outputOffset
            let frame = FrameBuffer.encode(crypto.seal(
                transport: .wifiTCP,
                direction: sendDirection,
                connID: link.connID,
                pktSeq: link.takeSeq(),
                body: .data(offset: offset, peerAck: received.next, payload: payload)
            ))
            link.writing = true
            link.lastAckSentOffset = received.next
            wifiAckTimer?.cancel()
            wifiAckTimer = nil
            wifiSentBytes += UInt64(frame.count)
            link.connection.send(content: frame, completion: .contentProcessed { [weak self, weak link] error in
                guard let self, let link, self.links[.wifi] === link else { return }
                guard error == nil else { self.detach(link); return }
                link.outputOffset = max(link.outputOffset, offset + UInt64(payload.count))
                link.writing = false
                self.writeWiFi(link)
                self.readApp()
                self.checkFinished()
            })
            return
        }
        if appEnded && !link.finSent {
            link.finSent = true
            link.writing = true
            let frame = FrameBuffer.encode(crypto.seal(
                transport: .wifiTCP,
                direction: sendDirection,
                connID: link.connID,
                pktSeq: link.takeSeq(),
                body: .fin(eofOffset: history.end, peerAck: received.next)
            ))
            link.connection.send(content: frame, completion: .contentProcessed { [weak self, weak link] error in
                guard let self, let link, self.links[.wifi] === link else { return }
                guard error == nil else { self.detach(link); return }
                link.writing = false
                self.checkFinished()
            })
        }
    }

    private func cancelBleSchedule() {
        bleScheduleTimer?.cancel()
        bleScheduleTimer = nil
        bleScheduleDeadlineNs = 0
    }

    private func scheduleBleWrite(atNs deadlineNs: UInt64) {
        if bleScheduleTimer != nil && bleScheduleDeadlineNs <= deadlineNs {
            return
        }
        cancelBleSchedule()
        bleScheduleDeadlineNs = deadlineNs
        let nowNs = monotonicNowNs()
        let delayNs = deadlineNs > nowNs ? (deadlineNs - nowNs) : 0
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.bleScheduleTimer = nil
            self.bleScheduleDeadlineNs = 0
            if let ble = self.links[.bluetooth] {
                self.writeBluetooth(ble)
            }
        }
        bleScheduleTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(min(delayNs, 1_000_000_000))), execute: work)
    }

    private func writeBluetooth(_ link: Link) {
        guard !closed, links[.bluetooth] === link, !link.writing, let crypto else { return }

        // CORE DUAL-PATH WIN: Jump straight over any bytes already confirmed delivered!
        if link.outputOffset < peerAckedOffset {
            skippedBytes[.bluetooth, default: 0] += peerAckedOffset - link.outputOffset
            link.outputOffset = peerAckedOffset
        }

        if link.outputOffset == history.end {
            cancelBleSchedule()
            if appEnded && !link.finSent {
                link.finSent = true
                link.writing = true
                let frame = FrameBuffer.encode(crypto.seal(
                    transport: .bluetooth,
                    direction: sendDirection,
                    connID: link.connID,
                    pktSeq: link.takeSeq(),
                    body: .fin(eofOffset: history.end, peerAck: received.next)
                ))
                bleSentBytes += UInt64(frame.count)
                link.connection.send(content: frame, completion: .contentProcessed { [weak self, weak link] error in
                    guard let self, let link, self.links[.bluetooth] === link else { return }
                    guard error == nil else { self.detach(link); return }
                    link.writing = false
                    self.checkFinished()
                })
            }
            return
        }

        if link.outputOffset < history.start {
            detach(link)
            return
        }

        let nowNs = monotonicNowNs()
        let wifiLink = links[.wifi]
        let oldestTs = unackedMarks.first?.tsNs ?? nowNs
        let pendingBytes = history.end - link.outputOffset

        // Decide whether to transmit immediately or wait for Wi-Fi ACK / micro-coalesce.
        if let wifi = wifiLink {
            let wifiAlive = (nowNs - wifi.lastActivityNs) < 2_000_000_000
            let wifiFresh = !wifiSuspectStall && wifiAlive

            // 1. Asymmetric reverse-direction deferral (Client -> Server CNOP suppression):
            //    After Deskflow's initial TLS handshake completes, keep useless CNOP traffic
            //    off half-duplex BLE across brief Wi-Fi AWDL blackouts (~75-95ms), failing over
            //    to BLE only if Wi-Fi drops or fails to ACK within reverseBleDelayMs (120ms).
            if !isServer && history.end >= tuning.handshakeWarmupBytes && tuning.reverseBleDelayMs > 0 && wifiAlive {
                let targetNs = oldestTs + UInt64(tuning.reverseBleDelayMs) * 1_000_000
                if nowNs < targetNs {
                    scheduleBleWrite(atNs: targetNs)
                    return
                }
            }

            // 2. Server -> Client hybrid hedging:
            //    - First event after idle (edge crossing / click): 0ms immediate race!
            //    - Wi-Fi already suspect stalled (AWDL blackout): 0ms immediate rescue!
            //    - Rapid burst while Wi-Fi is healthy: short adaptive hedge based on base RTT (~8-12ms);
            //      if Wi-Fi ACKs in ~6-9ms, BLE skips the burst and stays 0-depth empty!
            if isServer && tuning.bleHedgeMs > 0 && wifiFresh && !idleTransitionBurst {
                let adaptiveHedgeMs = min(max(tuning.bleHedgeMs, Int((stats.wifiBaseRTTMs * 1.25).rounded())), tuning.bleHedgeMs + 4)
                let targetNs = oldestTs + UInt64(adaptiveHedgeMs) * 1_000_000
                if nowNs < targetNs {
                    scheduleBleWrite(atNs: targetNs)
                    return
                }
                // Wi-Fi missed its ACK deadline: enter AWDL-stall rescue mode!
                wifiSuspectStall = true
                wifiStallCount += 1
            }
        }

        // 3. Single L2CAP-credit-friendly coalescing window after a small BLE frame (<256B).
        //    First small update goes out at 0ms immediately; subsequent small updates wait up to
        //    bleBatchMs (12ms, aligned to macOS 15ms BLE interval). While Wi-Fi is healthy, Wi-Fi
        //    ACKs arrive within ~7-10ms so BLE skips those bytes completely and stays unloaded;
        //    during an AWDL blackout, multiple mouse updates coalesce into one L2CAP SDU.
        if tuning.bleBatchMs > 0 && pendingBytes < 256 && lastBleSmallSendNs > 0 {
            let minGapNs = UInt64(tuning.bleBatchMs) * 1_000_000
            let targetNs = lastBleSmallSendNs + minGapNs
            if nowNs < targetNs {
                scheduleBleWrite(atNs: targetNs)
                return
            }
        }

        cancelBleSchedule()
        idleTransitionBurst = false

        guard let payload = history.data(from: link.outputOffset, limit: 8 * 1024) else {
            detach(link)
            return
        }
        let offset = link.outputOffset
        if payload.count < 256 {
            lastBleSmallSendNs = nowNs
        }
        let frame = FrameBuffer.encode(crypto.seal(
            transport: .bluetooth,
            direction: sendDirection,
            connID: link.connID,
            pktSeq: link.takeSeq(),
            body: .data(offset: offset, peerAck: received.next, payload: payload)
        ))
        link.writing = true
        link.lastAckSentOffset = received.next
        link.lastBleAckSentNs = nowNs
        bleAckTimer?.cancel()
        bleAckTimer = nil
        bleSentBytes += UInt64(frame.count)

        link.connection.send(content: frame, completion: .contentProcessed { [weak self, weak link] error in
            guard let self, let link, self.links[.bluetooth] === link else { return }
            guard error == nil else { self.detach(link); return }
            link.outputOffset = max(link.outputOffset, offset + UInt64(payload.count))
            link.writing = false
            self.writeBluetooth(link)
            self.readApp()
            self.checkFinished()
        })
    }

    private var lastBleSmallSendNs: UInt64 = 0

    // MARK: - Control Frames (ACK / Ping)

    private func scheduleAckFeedback() {
        let nowNs = monotonicNowNs()

        // Prefer sending fast ACK feedback over Wi-Fi (micro-coalesced 1ms so Deskflow's
        // immediate CNOP usually piggybacks it with 0 extra packets).
        if let wifi = links[.wifi], wifi.lastAckSentOffset < received.next, wifiAckTimer == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.wifiAckTimer = nil
                self.sendStandaloneAck(on: .wifi, echoTs: 0)
            }
            wifiAckTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1), execute: work)
        }

        // Only send standalone ACK on BLE if Wi-Fi is missing or quiet (>25ms since Wi-Fi activity)
        // to keep half-duplex BLE clear of reverse ACK chatter during healthy Wi-Fi.
        let wifiQuiet: Bool
        if let wifi = links[.wifi] {
            wifiQuiet = wifiSuspectStall || (nowNs - wifi.lastActivityNs) > 25_000_000
        } else {
            wifiQuiet = true
        }
        if wifiQuiet, let ble = links[.bluetooth], ble.lastAckSentOffset < received.next, bleAckTimer == nil {
            // When Wi-Fi is still attached (likely just a brief ~65ms AWDL blackout), avoid
            // crowding half-duplex BLE with reverse ACK frames; when Wi-Fi is truly offline,
            // ACK every 25ms to keep Server's flow-control window sliding smoothly.
            let minIntervalMs = links[.wifi] == nil ? 25 : 60
            let elapsedMs = ble.lastBleAckSentNs > 0 && nowNs >= ble.lastBleAckSentNs
                ? Int(min(UInt64(minIntervalMs), (nowNs - ble.lastBleAckSentNs) / 1_000_000)) : minIntervalMs
            let delayMs = max(2, minIntervalMs - elapsedMs)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.bleAckTimer = nil
                self.sendStandaloneAck(on: .bluetooth, echoTs: 0)
            }
            bleAckTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
    }

    private func sendStandaloneAck(on path: PathID, echoTs: UInt64, flags: DataFlags = [], force: Bool = false) {
        guard !closed, let link = links[path], let crypto else { return }
        if !force && echoTs == 0 && link.lastAckSentOffset >= received.next { return }
        let frame = crypto.seal(
            transport: link.transport,
            direction: sendDirection,
            connID: link.connID,
            pktSeq: link.takeSeq(),
            flags: flags,
            body: .ack(peerAck: received.next, echoTs: echoTs)
        )
        link.lastAckSentOffset = received.next
        if path == .bluetooth {
            link.lastBleAckSentNs = monotonicNowNs()
        }
        sendControlFrame(frame, on: link)
    }

    private func sendPing(on link: Link, nowNs: UInt64) {
        guard !closed, links[link.path] === link, let crypto else { return }
        link.lastPingSentNs = nowNs
        let frame = crypto.seal(
            transport: link.transport,
            direction: sendDirection,
            connID: link.connID,
            pktSeq: link.takeSeq(),
            body: .ping(peerAck: received.next, pingTs: nowNs)
        )
        link.lastAckSentOffset = received.next
        sendControlFrame(frame, on: link)
    }

    private func sendControlFrame(_ rawFrame: Data, on link: Link) {
        if link.isDatagram {
            udpPacketsSent += 1
            wifiSentBytes += UInt64(rawFrame.count)
            link.connection.send(content: rawFrame, completion: .contentProcessed { [weak self, weak link] error in
                guard let self, let link, self.links[link.path] === link, let error else { return }
                if case .posix(let code) = error, code == .ENOBUFS || code == .EAGAIN { return }
                self.detach(link)
            })
        } else {
            // For TCP/BLE, avoid interleaving while a framed write is active?
            // NWConnection preserves send ordering on a single serial queue!
            let encoded = FrameBuffer.encode(rawFrame)
            if link.path == .wifi { wifiSentBytes += UInt64(encoded.count) } else { bleSentBytes += UInt64(encoded.count) }
            link.connection.send(content: encoded, completion: .contentProcessed { [weak self, weak link] error in
                guard let self, let link, self.links[link.path] === link, error != nil else { return }
                self.detach(link)
            })
        }
    }

    // MARK: - Inbound Reading & Cross-Path Deduplication

    private func readLink(_ link: Link) {
        guard !closed, links[link.path] === link else { return }
        if link.isDatagram {
            link.connection.receiveMessage { [weak self, weak link] data, _, _, error in
                guard let self, let link, self.links[.wifi] === link else { return }
                if let error {
                    // ICMP port unreachable or socket closed
                    if case .posix(let code) = error, code == .EAGAIN {
                        self.readLink(link)
                        return
                    }
                    self.detach(link)
                    return
                }
                if let data, !data.isEmpty {
                    self.handleInboundFrame(data, on: link)
                }
                self.readLink(link)
            }
        } else {
            if appPendingBytes > 64 * 1024 {
                link.readPaused = true
                return
            }
            link.connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
                [weak self, weak link] data, _, complete, error in
                guard let self, let link, self.links[link.path] === link else { return }
                guard let data, !data.isEmpty else {
                    self.detach(link)
                    return
                }
                link.frameBuffer.append(data)
                while true {
                    switch link.frameBuffer.nextFrame() {
                    case .frame(let frame):
                        self.handleInboundFrame(frame, on: link)
                        guard !self.closed, self.links[link.path] === link else { return }
                    case .needMore:
                        if complete || error != nil {
                            self.detach(link)
                        } else {
                            self.readLink(link)
                        }
                        return
                    case .invalid:
                        self.detach(link)
                        return
                    }
                }
            }
        }
    }

    private func handleInboundFrame(_ raw: Data, on link: Link) {
        if link.isDatagram, SessionCrypto.peekKind(raw) == ControlKind.helloConfirm.rawValue {
            onUDPControl?(raw, link)
            return
        }
        guard let crypto else { return }
        guard let decoded = crypto.open(raw, expectedTransport: link.transport, expectedDirection: recvDirection),
              decoded.connID == link.connID else {
            // Silently ignore spoofed/stray UDP datagrams; detach corrupted TCP/BLE streams.
            if !link.isDatagram { detach(link) }
            return
        }

        if link.isDatagram {
            guard link.udpReplay.accept(decoded.pktSeq) else { return }
        } else {
            guard link.tcpSeq.accept(decoded.pktSeq) else {
                detach(link)
                return
            }
        }

        let nowNs = monotonicNowNs()
        link.lastActivityNs = nowNs

        switch decoded.body {
        case .data(let offset, let peerAck, let payload):
            advancePeerAck(to: peerAck, fromWiFi: link.path == .wifi, nowNs: nowNs)
            // Enforce receiver memory bound over UDP when local app stalls.
            if link.isDatagram && appPendingBytes > 128 * 1024 {
                return
            }
            guard let result = received.accept(payload, at: offset) else {
                if link.isDatagram {
                    // Out-of-window future UDP packet: drop and notify sender of our cursor.
                    sendStandaloneAck(on: .wifi, echoTs: 0, force: true)
                } else {
                    detach(link)
                }
                return
            }
            firstBytes[link.path, default: 0] += UInt64(result.unseenCount)
            duplicates += UInt64(result.duplicateCount)
            if result.bufferedFuture { oooBufferedCount += 1 }
            if !result.deliverable.isEmpty {
                stats.recordDelivery(nowNs: nowNs)
                deliverToApp(result.deliverable)
            }
            scheduleAckFeedback()

        case .ack(let peerAck, let echoTs):
            if decoded.flags.contains(.finAck) {
                finAcknowledged = true
            }
            advancePeerAck(to: peerAck, fromWiFi: link.path == .wifi, nowNs: nowNs)
            if echoTs > 0 && link.path == .wifi && nowNs >= echoTs {
                let rttMs = Double(nowNs - echoTs) / 1_000_000.0
                stats.recordWiFiRTT(ms: rttMs)
                wifiSuspectStall = false
            }
            checkFinished()

        case .ping(let peerAck, let pingTs):
            advancePeerAck(to: peerAck, fromWiFi: link.path == .wifi, nowNs: nowNs)
            sendStandaloneAck(on: link.path, echoTs: pingTs, force: true)

        case .fin(let eofOffset, let peerAck):
            advancePeerAck(to: peerAck, fromWiFi: link.path == .wifi, nowNs: nowNs)
            peerEOFOffset = eofOffset
            sendStandaloneAck(on: link.path, echoTs: 0, flags: [.finAck], force: true)
            checkPeerEOF()
        }
    }

    private func advancePeerAck(to newAck: UInt64, fromWiFi: Bool, nowNs: UInt64) {
        guard newAck > peerAckedOffset, newAck <= history.end else {
            if fromWiFi && wifiSuspectStall && newAck == history.end {
                wifiSuspectStall = false
                udpTLPBackoffMs = 20
            }
            return
        }

        // Measure genuine Wi-Fi RTT from the most recent mark acknowledged by Wi-Fi.
        var latestMatchedTs: UInt64 = 0
        while let first = unackedMarks.first, first.endOffset <= newAck {
            latestMatchedTs = first.tsNs
            unackedMarks.removeFirst()
        }
        if fromWiFi {
            if latestMatchedTs > 0 && nowNs >= latestMatchedTs {
                let rttMs = Double(nowNs - latestMatchedTs) / 1_000_000.0
                if rttMs < 200.0 {
                    stats.recordWiFiRTT(ms: rttMs)
                }
            }
            wifiSuspectStall = false
            udpTLPBackoffMs = 20
        }

        peerAckedOffset = newAck

        if peerAckedOffset == history.end && (!appEnded || finAcknowledged) {
            udpTLPTimer?.cancel()
            udpTLPTimer = nil
            cancelBleSchedule()
            idleTransitionBurst = false
        } else if let ble = links[.bluetooth], !ble.writing {
            // Peer ACK advanced (possibly freeing BLE pacing or letting BLE skip stale bytes).
            writeBluetooth(ble)
        }

        readApp()
        checkFinished()
    }
}
