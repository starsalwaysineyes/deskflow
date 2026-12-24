// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import CoreBluetooth
import Foundation
import Network

private let peerPsmCharID = CBUUID(string: "975D1973-6702-4102-8F56-37B6088CD3FC")

func peerLog(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
}

@inline(__always)
func peerNowNs() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

struct PeerConfig {
    let side: PeerSide
    let key: Data
    let peerHost: String?
    let udpListenPort: UInt16
    let udpPeerPort: UInt16
    let bleServiceUUID: UUID?
    let bleBatchMs: Int
    let wifiOnly: Bool
    let testBleListenPort: UInt16?
    let testBleConnectPort: UInt16?
    let headlessTestControlPort: UInt16?
}

struct TransportSnapshot {
    let peerOnline: Bool
    let wifiUp: Bool
    let wifiRttMs: Double?
    let wifiTxPackets: UInt64
    let bleUp: Bool
    let bleRssi: Int?
    let bleTxPackets: UInt64
    let bleCoalesced: UInt64
    let unackedReliable: Int
    let peerHost: String
}

/// Hardened dual-path encrypted peer transport:
/// - Ephemeral per-boot-pair AES-256-GCM session keys derived from BOTH peers' 128-bit salts
///   (zero static-key nonce reuse, immune to cross-restart and same-boot `.hello` replay DoS).
/// - Wi-Fi lane: symmetric lean UDP with automatic recovery on Wi-Fi toggle/sleep-wake and
///   separate unverified vs verified connection tracking (immune to LAN UDP eviction DoS).
/// - BLE lane: in-process CoreBluetooth encrypted L2CAP with verified-channel promotion,
///   clean BT off/on & L2CAP-open-timeout recovery, prefix compaction, and latest-mouse-wins slot.
final class DualTransport: NSObject {
    private let config: PeerConfig
    private let helloCrypto: PeerCrypto
    private let mySalt: Data
    private let peerSide: PeerSide

    private var stopped = false
    private var helloTxSeq: UInt64 = 1

    // Confirmed session state (protected against unconfirmed .hello clobbering!)
    private var peerSalt: Data?
    private var sessionCipher: PeerSessionCipher?
    private var confirmedHelloReplay = ReplayWindow()
    private var retiredPeerSalts: [Data] = []

    // Pending candidate salt when peer starts/restarts (promoted ONLY when it echoes mySalt!)
    private var pendingPeerSalt: Data?
    private var pendingHelloReplay = ReplayWindow()

    private var peerLastSeenNs: UInt64 = 0
    private var wifiLastSeenNs: UInt64 = 0
    private var bleLastSeenNs: UInt64 = 0
    private var lastPreWakeNs: UInt64 = 0
    private var peerOnline = false

    // Monotonic per-session AEAD sequence counters (reset cleanly on new ephemeral sessionCipher)
    private var wifiTxSeq: UInt64 = 1
    private var bleTxSeq: UInt64 = 1
    private var wifiReplay = ReplayWindow()
    private var bleLastRxSeq: UInt64 = 0

    // Wi-Fi UDP endpoints (verified peer socket isolated from transient unauthenticated probes)
    private var udpListener: NWListener?
    private var udpVerifiedConn: NWConnection?
    private var udpPendingConns: [ObjectIdentifier: (conn: NWConnection, createdNs: UInt64)] = [:]
    private var udpOutbound: NWConnection?
    private var udpOutboundRetryWork: DispatchWorkItem?
    private var udpOutboundRetryDelayMs: Int = 600
    private var udpOutboundStartedNs: UInt64 = 0
    private var loggedSilentWiFiRefresh = false

    // BLE in-process L2CAP (left = Peripheral, right = Central)
    private var peripheralManager: CBPeripheralManager?
    private var centralManager: CBCentralManager?
    private var discoveredPeer: CBPeripheral?
    private var discoveredPSM: CBL2CAPPSM?
    private var bleChannel: CBL2CAPChannel?
    private var bleInput: InputStream?
    private var bleOutput: OutputStream?
    private var bleWriteBuf = Data()
    private var bleWriteOff = 0
    private var bleReadBuf = [UInt8](repeating: 0, count: 4096)
    private var bleFrameBuf = StreamFrameBuffer()
    private var bleScanDeadline: DispatchWorkItem?
    private var bleRetryWork: DispatchWorkItem?

    // Unauthenticated candidate L2CAP channel on Peripheral (prevents unauth preemption!)
    private var pendingBleChannel: CBL2CAPChannel?
    private var pendingBleInput: InputStream?
    private var pendingBleOutput: OutputStream?
    private var pendingBleFrameBuf = StreamFrameBuffer()
    private var pendingBleTimeout: DispatchWorkItem?

    // Optional loopback-TCP simulated BLE (only for automated tests)
    private var testBleListener: NWListener?
    private var testBleConn: NWConnection?
    private var testBleWriting = false
    private var testBleQueue: [Data] = []
    private var testBleFrameBuf = StreamFrameBuffer()

    // BLE latest-mouse-wins slot & coalescing timer
    private var nextBleMouseNs: UInt64 = 0
    private var pendingBleMouse: PeerMessage?
    private var bleMouseTimer: DispatchWorkItem?
    private var peerAckedMoveSeq: UInt64 = 0

    // Reliable event retransmit queue (retransmits on BOTH Wi-Fi and BLE!)
    private struct UnackedReliable {
        let seq: UInt64
        let message: PeerMessage
        var nextRetryNs: UInt64
        var backoffMs: Int
    }
    private var unackedReliable: [UnackedReliable] = []
    private var reliableRetryTimer: DispatchSourceTimer?
    private var heartbeatTimer: DispatchSourceTimer?

    // Telemetry
    private var wifiTxPackets: UInt64 = 0
    private var bleTxPackets: UInt64 = 0
    private var bleMouseOverwritten: UInt64 = 0
    private var lastBleRssi: Int?
    private var wifiRttMs: Double = 0
    private var hasWifiRtt = false

    // Callbacks
    var queryLocalScreen: (() -> ScreenBounds)?
    var queryCurrentEpoch: (() -> UInt64)?
    var onPeerPresenceChanged: ((Bool, ScreenBounds?, UInt64) -> Void)?
    var onNewSession: (() -> Void)?
    var onMessage: ((PeerMessage, Lane) -> Void)?

    init(config: PeerConfig) {
        self.config = config
        self.helloCrypto = PeerCrypto(masterKey: config.key)
        self.mySalt = PeerCrypto.randomSalt16()
        self.peerSide = config.side.opposite
        super.init()
    }

    deinit {
        stop()
    }

    func start() throws {
        stopped = false
        try startWiFiUDP()
        if let listenPort = config.testBleListenPort {
            try startTestBLEListener(port: listenPort)
        } else if let connectPort = config.testBleConnectPort {
            startTestBLEClient(port: connectPort)
        } else if !config.wifiOnly, let serviceUUID = config.bleServiceUUID {
            startCoreBluetooth(serviceUUID: serviceUUID)
        }
        startTimers()
        sendHello(on: .wifi, echoSalt: PeerCrypto.zeroSalt16)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        reliableRetryTimer?.cancel()
        reliableRetryTimer = nil
        bleMouseTimer?.cancel()
        bleMouseTimer = nil
        bleScanDeadline?.cancel()
        bleScanDeadline = nil
        bleRetryWork?.cancel()
        bleRetryWork = nil
        udpListener?.cancel()
        udpListener = nil
        udpOutboundRetryWork?.cancel()
        udpOutboundRetryWork = nil
        udpOutbound?.cancel()
        udpOutbound = nil
        udpVerifiedConn?.cancel()
        udpVerifiedConn = nil
        for entry in udpPendingConns.values { entry.conn.cancel() }
        udpPendingConns.removeAll()
        closePendingBLEChannel()
        closeBLEChannel("Stopped")
        if let p = peripheralManager, p.isAdvertising { p.stopAdvertising() }
        if let c = centralManager {
            if c.state == .poweredOn && c.isScanning { c.stopScan() }
            if let peer = discoveredPeer, c.state == .poweredOn { c.cancelPeripheralConnection(peer) }
        }
        discoveredPeer = nil
        discoveredPSM = nil
        testBleListener?.cancel()
        testBleListener = nil
        testBleConn?.cancel()
        testBleConn = nil
    }

    func statusSnapshot() -> TransportSnapshot {
        let nowNs = peerNowNs()
        let wifiUp = wifiLastSeenNs > 0 && nowNs >= wifiLastSeenNs && (nowNs - wifiLastSeenNs) < 3_500_000_000
        let bleUp = isBLEConnected && bleLastSeenNs > 0 && nowNs >= bleLastSeenNs && (nowNs - bleLastSeenNs) < 5_000_000_000
        return TransportSnapshot(
            peerOnline: peerOnline,
            wifiUp: wifiUp,
            wifiRttMs: hasWifiRtt ? wifiRttMs : nil,
            wifiTxPackets: wifiTxPackets,
            bleUp: bleUp,
            bleRssi: lastBleRssi,
            bleTxPackets: bleTxPackets,
            bleCoalesced: bleMouseOverwritten,
            unackedReliable: unackedReliable.count,
            peerHost: config.peerHost ?? "自动对端"
        )
    }

    func telemetrySummary() -> String {
        let s = statusSnapshot()
        let rttStr = s.wifiRttMs.map { String(format: "%.1fms", $0) } ?? "n/a"
        return "peer=\(s.peerOnline ? "online" : "offline") wifi=\(s.wifiUp ? "up" : "down")(\(s.wifiTxPackets)pkts,rtt=\(rttStr)) ble=\(s.bleUp ? "up" : "down")(\(s.bleTxPackets)pkts,coalesced=\(s.bleCoalesced)) unackedRel=\(s.unackedReliable)"
    }

    // MARK: - Outbound Dispatch

    func send(_ intent: NetSend) {
        guard sessionCipher != nil else { return }
        switch intent {
        case .mouseMove(let msg):
            sendWiFiSession(msg)
            scheduleBLEMouse(msg)

        case .scroll(let msg):
            sendWiFiSession(msg)
            sendBLESession(msg)

        case .reliable(let eventSeq, let msg):
            sendWiFiSession(msg)
            sendBLESession(msg)
            let nowNs = peerNowNs()
            unackedReliable.append(UnackedReliable(
                seq: eventSeq, message: msg,
                nextRetryNs: nowNs + 35_000_000, backoffMs: 35
            ))

        case .ack(let ackSeq, let lastMove):
            let msg = PeerMessage.ack(ackEventSeq: ackSeq, lastMoveSeq: lastMove, echoPingTs: 0)
            sendWiFiSession(msg)
            let nowNs = peerNowNs()
            if wifiLastSeenNs == 0 || (nowNs >= wifiLastSeenNs && (nowNs - wifiLastSeenNs) > 40_000_000) {
                sendBLESession(msg)
            }

        case .preWakeWiFi:
            // Wake both Macs' Wi-Fi NICs out of 802.11 Power Save Mode before cursor hits the seam.
            // Only fires if Wi-Fi has been quiet >120ms and at most once per 220ms (zero BLE airtime).
            let nowNs = peerNowNs()
            guard nowNs >= lastPreWakeNs && (nowNs - lastPreWakeNs) >= 220_000_000 else { return }
            guard wifiLastSeenNs == 0 || (nowNs >= wifiLastSeenNs && (nowNs - wifiLastSeenNs) >= 120_000_000) else { return }
            lastPreWakeNs = nowNs
            if let activeSalt = peerSalt {
                sendHello(on: .wifi, echoSalt: activeSalt)
            }
        }
    }

    private func scheduleBLEMouse(_ msg: PeerMessage) {
        guard isBLEConnected else { return }
        let nowNs = peerNowNs()
        if config.bleBatchMs == 0 || nowNs >= nextBleMouseNs {
            pendingBleMouse = nil
            bleMouseTimer?.cancel()
            bleMouseTimer = nil
            nextBleMouseNs = nowNs + UInt64(config.bleBatchMs) * 1_000_000
            sendBLESession(msg)
            return
        }
        if pendingBleMouse != nil { bleMouseOverwritten += 1 }
        pendingBleMouse = msg
        guard bleMouseTimer == nil else { return }
        let delayNs = nextBleMouseNs > nowNs ? (nextBleMouseNs - nowNs) : 0
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.bleMouseTimer = nil
            guard let latest = self.pendingBleMouse else { return }
            self.pendingBleMouse = nil
            if case .mouseMove(_, let seq, _, _, _, _) = latest,
               self.peerAckedMoveSeq > 0, seq <= self.peerAckedMoveSeq {
                return
            }
            self.nextBleMouseNs = peerNowNs() + UInt64(self.config.bleBatchMs) * 1_000_000
            self.sendBLESession(latest)
        }
        bleMouseTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(min(delayNs, 100_000_000))), execute: work)
    }

    private var isBLEConnected: Bool {
        bleOutput != nil || testBleConn != nil
    }

    // MARK: - Heartbeat & Dual-Lane Reliable Retry Timers

    private func startTimers() {
        let hb = DispatchSource.makeTimerSource(queue: .main)
        hb.schedule(deadline: .now() + .milliseconds(400), repeating: .milliseconds(900))
        hb.setEventHandler { [weak self] in self?.onHeartbeatTick() }
        hb.resume()
        heartbeatTimer = hb

        let rt = DispatchSource.makeTimerSource(queue: .main)
        rt.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
        rt.setEventHandler { [weak self] in self?.onReliableRetryTick() }
        rt.resume()
        reliableRetryTimer = rt
    }

    private func onHeartbeatTick() {
        guard !stopped else { return }
        let nowNs = peerNowNs()
        // Prune stale unverified UDP probes (>3s old)
        for (id, entry) in udpPendingConns where nowNs >= entry.createdNs && (nowNs - entry.createdNs) > 3_000_000_000 {
            udpPendingConns.removeValue(forKey: id)
            entry.conn.cancel()
        }

        let echo = peerSalt ?? pendingPeerSalt ?? PeerCrypto.zeroSalt16
        // Auto-recover Wi-Fi UDP if outbound is missing or stuck silent (e.g. peer changed DHCP IP
        // after sleep/wake, Wi-Fi roamed, or mDNS resolved stale address).
        if let peerHost = config.peerHost, peerHost != "127.0.0.1", udpOutboundRetryWork == nil {
            let wifiRecent = wifiLastSeenNs > 0 && nowNs >= wifiLastSeenNs && (nowNs - wifiLastSeenNs) < 10_000_000_000
            let outboundOld = udpOutboundStartedNs > 0 && nowNs >= udpOutboundStartedNs && (nowNs - udpOutboundStartedNs) >= 10_000_000_000
            if udpOutbound == nil {
                startUDPOutbound()
            } else if !wifiRecent && outboundOld {
                if !loggedSilentWiFiRefresh {
                    peerLog("Wi-Fi UDP silent >10s; refreshing outbound connection to \(peerHost)")
                    loggedSilentWiFiRefresh = true
                }
                startUDPOutbound()
            } else if wifiRecent {
                loggedSilentWiFiRefresh = false
            }
        }
        sendHello(on: .wifi, echoSalt: echo)
        if isBLEConnected {
            sendHello(on: .bluetooth, echoSalt: echo)
        }
        if peerOnline && peerLastSeenNs > 0 && nowNs >= peerLastSeenNs && (nowNs - peerLastSeenNs) > 3_500_000_000 {
            peerOnline = false
            peerLog("Peer timed out on both Wi-Fi and Bluetooth")
            onPeerPresenceChanged?(false, nil, 0)
        }
    }

    private func onReliableRetryTick() {
        guard !stopped, sessionCipher != nil, !unackedReliable.isEmpty else { return }
        let nowNs = peerNowNs()
        for idx in unackedReliable.indices {
            if nowNs >= unackedReliable[idx].nextRetryNs {
                // Retry on BOTH Wi-Fi and BLE (covers BLE reconnects during Wi-Fi outages!)
                sendWiFiSession(unackedReliable[idx].message)
                if isBLEConnected {
                    sendBLESession(unackedReliable[idx].message)
                }
                let nextBackoff = min(400, unackedReliable[idx].backoffMs * 2)
                unackedReliable[idx].backoffMs = nextBackoff
                unackedReliable[idx].nextRetryNs = nowNs + UInt64(nextBackoff) * 1_000_000
            }
        }
    }

    private func sendHello(on lane: Lane, echoSalt: Data, replyConn: NWConnection? = nil) {
        let bounds = queryLocalScreen?() ?? .defaultBounds
        let epoch = queryCurrentEpoch?() ?? 0
        let msg = PeerMessage.hello(
            senderSalt: mySalt,
            echoedPeerSalt: echoSalt,
            screenW: UInt16(min(65535, max(320, Int(bounds.width.rounded())))),
            screenH: UInt16(min(65535, max(200, Int(bounds.height.rounded())))),
            currentEpoch: epoch,
            pingTs: lane == .wifi ? peerNowNs() : 0
        )
        let seq = nextHelloSeq()
        guard seq > 0 else { return }
        let frame = helloCrypto.sealHello(msg, senderSide: config.side, lane: lane, helloSeq: seq)
        if lane == .wifi {
            sendWiFiRaw(frame, fallbackConn: replyConn)
        } else {
            sendBLERaw(frame, isDropEligible: false)
        }
    }

    private func nextHelloSeq() -> UInt64 {
        guard helloTxSeq < UInt64.max else { return 0 }
        let s = helloTxSeq; helloTxSeq += 1; return s
    }

    private func nextWiFiSeq() -> UInt64 {
        guard wifiTxSeq < UInt64.max else { return 0 }
        let s = wifiTxSeq; wifiTxSeq += 1; return s
    }

    private func nextBLESeq() -> UInt64 {
        guard bleTxSeq < UInt64.max else { return 0 }
        let s = bleTxSeq; bleTxSeq += 1; return s
    }

    // MARK: - Wi-Fi UDP Lane (With Automatic Failure Recovery)

    private func startWiFiUDP() throws {
        try startUDPListener()
        startUDPOutbound()
    }

    private func startUDPListener() throws {
        guard !stopped, config.udpListenPort > 0, let listenPort = NWEndpoint.Port(rawValue: config.udpListenPort) else { return }
        let isLoopback = config.peerHost == "127.0.0.1"
        let host: NWEndpoint.Host = isLoopback ? "127.0.0.1" : "0.0.0.0"

        let listenParams = NWParameters(dtls: nil, udp: NWProtocolUDP.Options())
        listenParams.requiredLocalEndpoint = .hostPort(host: host, port: listenPort)
        listenParams.serviceClass = .interactiveVideo
        if !isLoopback { listenParams.requiredInterfaceType = .wifi }

        let listener = try NWListener(using: listenParams)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                peerLog("Wi-Fi UDP listening on \(host):\(listenPort.rawValue)")
            case .failed(let err):
                peerLog("Wi-Fi UDP listener failed (\(err)), restarting in 2s")
                listener?.cancel()
                if self.udpListener === listener { self.udpListener = nil }
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                    try? self?.startUDPListener()
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptInboundUDP(conn)
        }
        listener.start(queue: .main)
        udpListener = listener
    }

    private func startUDPOutbound() {
        guard !stopped, let peerHost = config.peerHost,
              let peerPort = NWEndpoint.Port(rawValue: config.udpPeerPort) else { return }
        udpOutboundRetryWork?.cancel()
        udpOutboundRetryWork = nil

        let isLoopback = peerHost == "127.0.0.1"
        let outParams = NWParameters(dtls: nil, udp: NWProtocolUDP.Options())
        outParams.serviceClass = .interactiveVideo
        if !isLoopback { outParams.requiredInterfaceType = .wifi }

        udpOutbound?.cancel()
        udpOutboundStartedNs = peerNowNs()
        let out = NWConnection(host: NWEndpoint.Host(peerHost), port: peerPort, using: outParams)
        out.stateUpdateHandler = { [weak self, weak out] state in
            guard let self, !self.stopped, let out, self.udpOutbound === out else { return }
            switch state {
            case .ready:
                self.udpOutboundRetryDelayMs = 600
                self.udpOutboundRetryWork?.cancel()
                self.udpOutboundRetryWork = nil
                peerLog("Wi-Fi UDP target ready: \(peerHost):\(peerPort.rawValue)")
                self.sendHello(on: .wifi, echoSalt: self.peerSalt ?? self.pendingPeerSalt ?? PeerCrypto.zeroSalt16)
            case .waiting(let err):
                // On macOS 15/26, rebuilding the app changes its Mach-O LC_UUID; nehelper refreshes
                // the Local Network UUID cache ~100ms after the first attempt, but NWConnection
                // stays in `.waiting(ENETDOWN)` forever unless recreated! Retry with short backoff.
                let delayMs = self.udpOutboundRetryDelayMs
                peerLog("Wi-Fi UDP outbound waiting (\(err)); retrying in \(delayMs)ms")
                self.scheduleUDPOutboundRetry()
            case .failed(let err):
                let delayMs = self.udpOutboundRetryDelayMs
                peerLog("Wi-Fi UDP outbound failed (\(err)), recreating in \(delayMs)ms")
                out.cancel()
                self.udpOutbound = nil
                self.scheduleUDPOutboundRetry()
            default:
                break
            }
        }
        out.start(queue: .main)
        udpOutbound = out
        receiveUDP(on: out, isInbound: false)
    }

    private func scheduleUDPOutboundRetry() {
        guard !stopped, udpOutboundRetryWork == nil else { return }
        let delayMs = udpOutboundRetryDelayMs
        udpOutboundRetryDelayMs = min(6000, max(1200, delayMs * 2))
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.udpOutboundRetryWork = nil
            if let out = self.udpOutbound, out.state == .ready { return }
            self.startUDPOutbound()
        }
        udpOutboundRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    private func acceptInboundUDP(_ conn: NWConnection) {
        let token = ObjectIdentifier(conn)
        // Evict only oldest unauthenticated probe — NEVER evict `udpVerifiedConn`!
        if udpPendingConns.count >= 8 {
            if let oldest = udpPendingConns.min(by: { $0.value.createdNs < $1.value.createdNs })?.key {
                udpPendingConns.removeValue(forKey: oldest)?.conn.cancel()
            }
        }
        udpPendingConns[token] = (conn, peerNowNs())
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            if case .failed = state {
                self.removeInboundUDP(conn)
            } else if case .cancelled = state {
                self.removeInboundUDP(conn)
            }
        }
        conn.start(queue: .main)
        receiveUDP(on: conn, isInbound: true)
    }

    private func removeInboundUDP(_ conn: NWConnection) {
        udpPendingConns.removeValue(forKey: ObjectIdentifier(conn))
        if udpVerifiedConn === conn { udpVerifiedConn = nil }
        conn.cancel()
    }

    private func promoteInboundUDP(_ conn: NWConnection) {
        udpPendingConns.removeValue(forKey: ObjectIdentifier(conn))
        if udpVerifiedConn !== conn {
            udpVerifiedConn?.cancel()
            udpVerifiedConn = conn
        }
    }

    private func receiveUDP(on conn: NWConnection, isInbound: Bool) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self, !self.stopped, let conn else { return }
            if let error {
                if case .posix(let code) = error, code == .EAGAIN {
                    self.receiveUDP(on: conn, isInbound: isInbound)
                    return
                }
                if isInbound { self.removeInboundUDP(conn) }
                return
            }
            if let data, !data.isEmpty {
                let authOK = self.handleInboundFrame(data, lane: .wifi, inboundConn: isInbound ? conn : nil)
                if authOK && isInbound {
                    self.promoteInboundUDP(conn)
                }
            }
            self.receiveUDP(on: conn, isInbound: isInbound)
        }
    }

    private func sendWiFiSession(_ message: PeerMessage) {
        guard let cipher = sessionCipher else { return }
        let seq = nextWiFiSeq()
        guard seq > 0, let frame = cipher.seal(message, senderSide: config.side, lane: .wifi, pktSeq: seq) else { return }
        sendWiFiRaw(frame)
    }

    private func sendWiFiRaw(_ frame: Data, fallbackConn: NWConnection? = nil) {
        if let out = udpOutbound, out.state == .ready {
            wifiTxPackets += 1
            out.send(content: frame, completion: .idempotent)
        } else if let target = fallbackConn ?? udpVerifiedConn, target.state == .ready {
            wifiTxPackets += 1
            target.send(content: frame, completion: .idempotent)
        }
    }

    // MARK: - Inbound Authenticated Packet Handling (Both Lanes)

    @discardableResult
    private func handleInboundFrame(_ raw: Data, lane: Lane, inboundConn: NWConnection? = nil) -> Bool {
        guard let kind = PeerCrypto.peekKind(raw) else { return false }
        let nowNs = peerNowNs()

        if kind == .hello {
            guard let opened = helloCrypto.openHello(raw, expectedSender: peerSide, expectedLane: lane),
                  case .hello(let senderSalt, let echoedSalt, let w, let h, let peerEpoch, let pingTs) = opened.message else {
                return false
            }
            return handleVerifiedHello(
                senderSalt: senderSalt,
                echoedSalt: echoedSalt,
                helloSeq: opened.helloSeq,
                screenW: w, screenH: h,
                peerEpoch: peerEpoch,
                pingTs: pingTs,
                lane: lane,
                nowNs: nowNs,
                inboundConn: inboundConn
            )
        }

        // Session frames require a mutually confirmed ephemeral sessionCipher + strict anti-replay!
        guard let cipher = sessionCipher,
              let opened = cipher.open(raw, expectedSender: peerSide, expectedLane: lane) else {
            return false
        }
        if lane == .wifi {
            guard wifiReplay.accept(opened.pktSeq) else { return false }
            wifiLastSeenNs = nowNs
        } else {
            guard opened.pktSeq > bleLastRxSeq else { return false }
            bleLastRxSeq = opened.pktSeq
            bleLastSeenNs = nowNs
        }
        peerLastSeenNs = nowNs

        switch opened.message {
        case .reliable(_, let ackSeq, _):
            retireReliableUpTo(ackSeq)
        case .ack(let ackSeq, let lastMove, let echoTs):
            if ackSeq > 0 { retireReliableUpTo(ackSeq) }
            if lastMove > peerAckedMoveSeq { peerAckedMoveSeq = lastMove }
            if echoTs > 0 && lane == .wifi && nowNs >= echoTs {
                let ms = Double(nowNs - echoTs) / 1_000_000.0
                if ms < 500.0 {
                    wifiRttMs = hasWifiRtt ? (0.85 * wifiRttMs + 0.15 * ms) : ms
                    hasWifiRtt = true
                }
            }
        default:
            break
        }

        onMessage?(opened.message, lane)
        return true
    }

    private func handleVerifiedHello(senderSalt: Data, echoedSalt: Data, helloSeq: UInt64,
                                     screenW w: UInt16, screenH h: UInt16, peerEpoch: UInt64,
                                     pingTs: UInt64, lane: Lane, nowNs: UInt64,
                                     inboundConn: NWConnection? = nil) -> Bool {
        // Reject any retired salt from an earlier replaced session (blocks cross-boot replay DoS!).
        guard !retiredPeerSalts.contains(senderSalt) else { return false }

        // Case 1: Matches our currently confirmed session!
        if let activeSalt = peerSalt, senderSalt == activeSalt {
            guard confirmedHelloReplay.accept(helloSeq) else { return false }
            if lane == .wifi {
                wifiLastSeenNs = nowNs
                if pingTs > 0 {
                    sendWiFiSession(.ack(ackEventSeq: 0, lastMoveSeq: 0, echoPingTs: pingTs))
                }
            } else {
                bleLastSeenNs = nowNs
            }
            peerLastSeenNs = nowNs
            let wasOnline = peerOnline
            peerOnline = true
            let bounds = (w >= 320 && h >= 200) ? ScreenBounds(originX: 0, originY: 0, width: Double(w), height: Double(h)) : nil
            if !wasOnline {
                onPeerPresenceChanged?(true, bounds, peerEpoch)
            }
            onMessage?(.hello(senderSalt: senderSalt, echoedPeerSalt: echoedSalt, screenW: w, screenH: h,
                              currentEpoch: peerEpoch, pingTs: pingTs), lane)
            return true
        }

        // Case 2: Unconfirmed or new peer boot! NEVER clobber an active session until the new peer
        // proves liveness by echoing OUR fresh 128-bit `mySalt`!
        if echoedSalt == mySalt {
            // Mutually confirmed fresh session! Promote candidate -> active and derive ephemeral keys.
            if let oldSalt = peerSalt {
                retiredPeerSalts.append(oldSalt)
                if retiredPeerSalts.count > 64 { retiredPeerSalts.removeFirst() }
            }
            peerSalt = senderSalt
            pendingPeerSalt = nil
            confirmedHelloReplay.reset()
            _ = confirmedHelloReplay.accept(helloSeq)

            let leftSalt = config.side == .left ? mySalt : senderSalt
            let rightSalt = config.side == .right ? mySalt : senderSalt
            sessionCipher = helloCrypto.makeSessionCipher(leftSalt: leftSalt, rightSalt: rightSalt)

            // Reset ALL session sequence counters symmetrically for the new ephemeral key!
            wifiTxSeq = 1
            bleTxSeq = 1
            wifiReplay.reset()
            bleLastRxSeq = 0
            peerAckedMoveSeq = 0
            unackedReliable.removeAll()
            onNewSession?()

            if lane == .wifi { wifiLastSeenNs = nowNs } else { bleLastSeenNs = nowNs }
            peerLastSeenNs = nowNs
            peerOnline = true
            let bounds = (w >= 320 && h >= 200) ? ScreenBounds(originX: 0, originY: 0, width: Double(w), height: Double(h)) : nil
            peerLog("Peer \(peerSide) mutually authenticated via \(lane) (screen=\(w)x\(h))")
            // Echo back once more so peer also confirms if it hasn't yet.
            sendHello(on: lane, echoSalt: senderSalt, replyConn: inboundConn)
            onPeerPresenceChanged?(true, bounds, peerEpoch)
            return true
        }

        // Peer hasn't echoed `mySalt` yet (initial hello from fresh boot): record as candidate
        // WITHOUT disturbing any currently active session, and reply echoing `senderSalt`.
        if pendingPeerSalt != senderSalt {
            pendingPeerSalt = senderSalt
            pendingHelloReplay.reset()
        }
        guard pendingHelloReplay.accept(helloSeq) else { return false }
        sendHello(on: lane, echoSalt: senderSalt, replyConn: inboundConn)
        return true
    }

    private func retireReliableUpTo(_ ackSeq: UInt64) {
        guard ackSeq > 0 else { return }
        unackedReliable.removeAll { $0.seq <= ackSeq }
    }

    // MARK: - BLE Framing (In-Process L2CAP or Test Loopback TCP)

    private func sendBLESession(_ message: PeerMessage) {
        guard let cipher = sessionCipher else { return }
        let seq = nextBLESeq()
        guard seq > 0, let frame = cipher.seal(message, senderSide: config.side, lane: .bluetooth, pktSeq: seq) else { return }
        let dropEligible = (message.kind == .mouseMove || message.kind == .scroll)
        sendBLERaw(frame, isDropEligible: dropEligible)
    }

    private func sendBLERaw(_ frame: Data, isDropEligible: Bool) {
        let wire = StreamFrameBuffer.wrap(frame)
        if let conn = testBleConn {
            bleTxPackets += 1
            enqueueTestBLEWrite(wire, on: conn)
            return
        }
        guard bleOutput != nil else { return }
        let queued = bleWriteBuf.count - bleWriteOff
        if isDropEligible && queued > 4096 {
            bleMouseOverwritten += 1
            return
        }
        if queued > 32 * 1024 {
            // Hard cap against pathological L2CAP stall.
            return
        }
        bleTxPackets += 1
        bleWriteBuf.append(wire)
        flushBLEOutput()
    }

    // MARK: - In-Process CoreBluetooth L2CAP (Left = Peripheral, Right = Central)

    private func startCoreBluetooth(serviceUUID: UUID) {
        let cbID = CBUUID(nsuuid: serviceUUID)
        if config.side == .left {
            peerLog("Starting in-process BLE Peripheral for \(cbID.uuidString)")
            peripheralManager = CBPeripheralManager(delegate: self, queue: .main)
        } else {
            peerLog("Starting in-process BLE Central for \(cbID.uuidString)")
            centralManager = CBCentralManager(delegate: self, queue: .main)
        }
    }

    private func attachBLEChannel(_ channel: CBL2CAPChannel) {
        closeBLEChannel("Replacing BLE channel")
        guard let input = channel.inputStream, let output = channel.outputStream else {
            channel.inputStream?.close()
            channel.outputStream?.close()
            return
        }
        bleChannel = channel
        bleInput = input
        bleOutput = output
        bleWriteBuf.removeAll(keepingCapacity: true)
        bleWriteOff = 0
        bleFrameBuf = StreamFrameBuffer()
        for s: Stream in [input, output] {
            s.delegate = self
            s.schedule(in: .main, forMode: .default)
            s.open()
        }
        peerLog("In-process encrypted BLE L2CAP channel open")
        sendHello(on: .bluetooth, echoSalt: peerSalt ?? pendingPeerSalt ?? PeerCrypto.zeroSalt16)
    }

    /// Peripheral stages incoming L2CAP channel until first valid authenticated frame arrives,
    /// so an unauthenticated paired device cannot preempt an active peer channel.
    private func stagePendingBLEChannel(_ channel: CBL2CAPChannel) {
        closePendingBLEChannel()
        guard let input = channel.inputStream, let output = channel.outputStream else {
            channel.inputStream?.close()
            channel.outputStream?.close()
            return
        }
        pendingBleChannel = channel
        pendingBleInput = input
        pendingBleOutput = output
        pendingBleFrameBuf = StreamFrameBuffer()
        for s: Stream in [input, output] {
            s.delegate = self
            s.schedule(in: .main, forMode: .default)
            s.open()
        }
        let timeout = DispatchWorkItem { [weak self] in
            self?.closePendingBLEChannel()
        }
        pendingBleTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(4), execute: timeout)
    }

    private func closePendingBLEChannel() {
        pendingBleTimeout?.cancel()
        pendingBleTimeout = nil
        for s in [pendingBleInput as Stream?, pendingBleOutput as Stream?].compactMap({ $0 }) {
            s.delegate = nil
            s.remove(from: .main, forMode: .default)
            s.close()
        }
        pendingBleChannel = nil
        pendingBleInput = nil
        pendingBleOutput = nil
        pendingBleFrameBuf = StreamFrameBuffer()
    }

    private func promotePendingBLEChannel() {
        guard let ch = pendingBleChannel, let inp = pendingBleInput, let out = pendingBleOutput else { return }
        let remBuf = pendingBleFrameBuf
        pendingBleTimeout?.cancel()
        pendingBleTimeout = nil
        pendingBleChannel = nil
        pendingBleInput = nil
        pendingBleOutput = nil
        pendingBleFrameBuf = StreamFrameBuffer()

        closeBLEChannel("Promoted verified BLE channel")
        bleChannel = ch
        bleInput = inp
        bleOutput = out
        bleFrameBuf = remBuf
        bleWriteBuf.removeAll(keepingCapacity: true)
        bleWriteOff = 0
        peerLog("Promoted verified BLE L2CAP channel")
        sendHello(on: .bluetooth, echoSalt: peerSalt ?? pendingPeerSalt ?? PeerCrypto.zeroSalt16)
    }

    private func closeBLEChannel(_ reason: String) {
        guard bleChannel != nil || bleInput != nil || bleOutput != nil else { return }
        peerLog("BLE channel closed: \(reason)")
        for s in [bleInput as Stream?, bleOutput as Stream?].compactMap({ $0 }) {
            s.delegate = nil
            s.remove(from: .main, forMode: .default)
            s.close()
        }
        bleChannel = nil
        bleInput = nil
        bleOutput = nil
        bleWriteBuf.removeAll(keepingCapacity: true)
        bleWriteOff = 0
        bleMouseTimer?.cancel()
        bleMouseTimer = nil
        pendingBleMouse = nil
    }

    private func flushBLEOutput() {
        guard let output = bleOutput else { return }
        while bleWriteOff < bleWriteBuf.count {
            guard output.hasSpaceAvailable else { break }
            let written = bleWriteBuf.withUnsafeBytes { raw in
                let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return output.write(ptr + bleWriteOff, maxLength: raw.count - bleWriteOff)
            }
            if written < 0 {
                closeBLEChannel("write error: \(String(describing: output.streamError))")
                scheduleCentralReconnect()
                return
            }
            if written == 0 { break }
            bleWriteOff += written
        }
        if bleWriteOff == bleWriteBuf.count {
            bleWriteBuf.removeAll(keepingCapacity: true)
            bleWriteOff = 0
        } else if bleWriteOff > 4096 {
            // Compact consumed prefix under sustained partial writes.
            bleWriteBuf = Data(bleWriteBuf.dropFirst(bleWriteOff))
            bleWriteOff = 0
        }
    }

    private func drainBLEInput() {
        guard let input = bleInput else { return }
        while input.hasBytesAvailable {
            let count = input.read(&bleReadBuf, maxLength: bleReadBuf.count)
            if count <= 0 {
                closeBLEChannel(count == 0 ? "EOF" : "read error: \(String(describing: input.streamError))")
                scheduleCentralReconnect()
                return
            }
            bleFrameBuf.append(Data(bleReadBuf.prefix(count)))
            drainLoop: while true {
                switch bleFrameBuf.nextFrame() {
                case .frame(let frame):
                    handleInboundFrame(frame, lane: .bluetooth)
                    guard bleInput != nil else { return }
                case .needMore:
                    break drainLoop
                case .invalid:
                    closeBLEChannel("invalid frame")
                    scheduleCentralReconnect()
                    return
                }
            }
        }
    }

    private func drainPendingBLEInput() {
        guard let input = pendingBleInput else { return }
        while input.hasBytesAvailable {
            let count = input.read(&bleReadBuf, maxLength: bleReadBuf.count)
            if count <= 0 {
                closePendingBLEChannel()
                return
            }
            pendingBleFrameBuf.append(Data(bleReadBuf.prefix(count)))
            switch pendingBleFrameBuf.nextFrame() {
            case .frame(let frame):
                if handleInboundFrame(frame, lane: .bluetooth) {
                    promotePendingBLEChannel()
                    drainBLEInput()
                } else {
                    closePendingBLEChannel()
                }
                return
            case .needMore:
                return
            case .invalid:
                closePendingBLEChannel()
                return
            }
        }
    }

    private func scheduleCentralReconnect() {
        guard !stopped, config.side == .right, let central = centralManager, central.state == .poweredOn else { return }
        bleRetryWork?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            if let peer = self.discoveredPeer, let psm = self.discoveredPSM, peer.state == .connected {
                self.armBLEDeadline(seconds: 8, message: "BLE L2CAP open timed out")
                peer.openL2CAPChannel(psm)
            } else {
                self.resetCentralScan("Reconnecting BLE")
            }
        }
        bleRetryWork = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: task)
    }

    private func armBLEDeadline(seconds: Int, message: String) {
        bleScanDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            self?.resetCentralScan(message)
        }
        bleScanDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: deadline)
    }

    private func resetCentralScan(_ reason: String) {
        guard let central = centralManager else { return }
        peerLog(reason)
        bleScanDeadline?.cancel()
        bleScanDeadline = nil
        bleRetryWork?.cancel()
        bleRetryWork = nil
        discoveredPSM = nil
        if central.state == .poweredOn && central.isScanning { central.stopScan() }
        if let peer = discoveredPeer {
            discoveredPeer = nil
            peer.delegate = nil
            if central.state == .poweredOn { central.cancelPeripheralConnection(peer) }
        }
        guard !stopped, central.state == .poweredOn, config.bleServiceUUID != nil else { return }
        let task = DispatchWorkItem { [weak self] in self?.startCentralScan() }
        bleRetryWork = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1), execute: task)
    }

    private func startCentralScan() {
        guard !stopped, let central = centralManager, central.state == .poweredOn,
              !central.isScanning, discoveredPeer == nil,
              let uuid = config.bleServiceUUID else { return }
        let serviceID = CBUUID(nsuuid: uuid)
        // If both Macs already share an active BLE connection (e.g., Apple Continuity or
        // Deskflow BLE Bridge), macOS may omit advertisements; attach directly via connected peripherals!
        let connected = central.retrieveConnectedPeripherals(withServices: [serviceID])
        if let peer = connected.first {
            peerLog("Found already-connected BLE peer for \(uuid.uuidString)")
            discoveredPeer = peer
            peer.delegate = self
            armBLEDeadline(seconds: 15, message: "BLE connected-peer discovery timed out")
            central.connect(peer)
            return
        }
        peerLog("Scanning for BLE peer service \(uuid.uuidString)")
        armBLEDeadline(seconds: 30, message: "BLE scan/connect timed out")
        // Scan unfiltered with duplicates enabled: macOS CoreBluetooth places 128-bit UUIDs
        // into scan-response/overflow areas when another app (e.g. BLEBridge/Continuity) also
        // advertises from the same Mac RPA, so hardware UUID filtering drops our service ad.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    // MARK: - Loopback TCP Simulated BLE (For Automated Integration Testing)

    private func startTestBLEListener(port: UInt16) throws {
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: p)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            self?.attachTestBLE(conn)
        }
        listener.start(queue: .main)
        testBleListener = listener
    }

    private func startTestBLEClient(port: UInt16) {
        guard !stopped, let p = NWEndpoint.Port(rawValue: port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(host: "127.0.0.1", port: p, using: NWParameters(tls: nil, tcp: tcp))
        attachTestBLE(conn)
    }

    private func attachTestBLE(_ conn: NWConnection) {
        testBleConn?.cancel()
        testBleConn = conn
        testBleWriting = false
        testBleQueue.removeAll()
        testBleFrameBuf = StreamFrameBuffer()
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, !self.stopped, let conn, self.testBleConn === conn else { return }
            switch state {
            case .ready:
                peerLog("Test BLE link connected")
                self.sendHello(on: .bluetooth, echoSalt: self.peerSalt ?? self.pendingPeerSalt ?? PeerCrypto.zeroSalt16)
                self.readTestBLE(conn)
            case .failed, .cancelled:
                self.testBleConn = nil
                if !self.stopped, let port = self.config.testBleConnectPort {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                        self?.startTestBLEClient(port: port)
                    }
                }
            default:
                break
            }
        }
        conn.start(queue: .main)
    }

    private func enqueueTestBLEWrite(_ data: Data, on conn: NWConnection) {
        testBleQueue.append(data)
        flushTestBLE(conn)
    }

    private func flushTestBLE(_ conn: NWConnection) {
        guard !stopped, testBleConn === conn, !testBleWriting, !testBleQueue.isEmpty else { return }
        let next = testBleQueue.removeFirst()
        testBleWriting = true
        conn.send(content: next, completion: .contentProcessed { [weak self, weak conn] err in
            guard let self, let conn, self.testBleConn === conn else { return }
            self.testBleWriting = false
            if err != nil { conn.cancel(); return }
            self.flushTestBLE(conn)
        })
    }

    private func readTestBLE(_ conn: NWConnection) {
        guard !stopped, testBleConn === conn else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak conn] data, _, complete, err in
            guard let self, !self.stopped, let conn, self.testBleConn === conn else { return }
            guard err == nil, let data, !data.isEmpty else { conn.cancel(); return }
            self.testBleFrameBuf.append(data)
            drainLoop: while true {
                switch self.testBleFrameBuf.nextFrame() {
                case .frame(let f): self.handleInboundFrame(f, lane: .bluetooth)
                case .needMore: break drainLoop
                case .invalid: conn.cancel(); return
                }
            }
            if complete { conn.cancel() } else { self.readTestBLE(conn) }
        }
    }
}

// MARK: - StreamDelegate (In-Process BLE L2CAP)

extension DualTransport: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        if aStream === pendingBleInput || aStream === pendingBleOutput {
            switch eventCode {
            case .hasBytesAvailable: drainPendingBLEInput()
            case .errorOccurred, .endEncountered: closePendingBLEChannel()
            default: break
            }
            return
        }
        switch eventCode {
        case .hasSpaceAvailable:
            flushBLEOutput()
        case .hasBytesAvailable:
            drainBLEInput()
        case .errorOccurred, .endEncountered:
            closeBLEChannel("stream event \(eventCode.rawValue)")
            scheduleCentralReconnect()
        default:
            break
        }
    }
}

// MARK: - CBPeripheralManagerDelegate (Left Peer)

extension DualTransport: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        peerLog("BLE peripheral state: \(peripheral.state.rawValue)")
        if peripheral.state == .poweredOn {
            peripheral.removeAllServices()
            peripheral.publishL2CAPChannel(withEncryption: true)
        } else {
            closePendingBLEChannel()
            closeBLEChannel("Bluetooth unavailable")
            if peripheral.state == .unauthorized {
                peerLog("Allow Bluetooth access for Deskflow Peer in System Settings > Privacy & Security > Bluetooth.")
            }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        guard error == nil, let uuid = config.bleServiceUUID else {
            peerLog("BLE L2CAP publish failed: \(String(describing: error))")
            return
        }
        let serviceID = CBUUID(nsuuid: uuid)
        let service = CBMutableService(type: serviceID, primary: true)
        let psmValue = Data([UInt8(psm >> 8), UInt8(truncatingIfNeeded: psm)])
        service.characteristics = [
            CBMutableCharacteristic(type: peerPsmCharID, properties: .read, value: psmValue,
                                    permissions: [.readable, .readEncryptionRequired])
        ]
        peripheral.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil, let uuid = config.bleServiceUUID else { return }
        let serviceID = CBUUID(nsuuid: uuid)
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceID],
            CBAdvertisementDataLocalNameKey: String(serviceID.uuidString.prefix(8)),
        ])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            peerLog("BLE advertising failed: \(error)")
        } else {
            peerLog("BLE advertising ready for peer")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel, error == nil else {
            peerLog("Incoming BLE L2CAP failed: \(String(describing: error))")
            return
        }
        if let central = channel.peer as? CBCentral {
            peripheral.setDesiredConnectionLatency(.low, for: central)
        }
        // If we already have an active BLE channel, require the incoming channel to authenticate first.
        if bleChannel != nil {
            stagePendingBLEChannel(channel)
        } else {
            attachBLEChannel(channel)
        }
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate (Right Peer)

extension DualTransport: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        peerLog("BLE central state: \(central.state.rawValue)")
        if central.state == .poweredOn {
            startCentralScan()
        } else {
            closeBLEChannel("Bluetooth unavailable")
            // Cleanly clear stale peripheral/timers so BT off->on or sleep->wake recovers cleanly!
            bleScanDeadline?.cancel()
            bleScanDeadline = nil
            bleRetryWork?.cancel()
            bleRetryWork = nil
            discoveredPeer?.delegate = nil
            discoveredPeer = nil
            discoveredPSM = nil
            if central.state == .unauthorized {
                peerLog("Allow Bluetooth access for Deskflow Peer in System Settings > Privacy & Security > Bluetooth.")
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard discoveredPeer == nil, central.isScanning, let uuid = config.bleServiceUUID else { return }
        let serviceID = CBUUID(nsuuid: uuid)
        let services = [CBAdvertisementDataServiceUUIDsKey, CBAdvertisementDataOverflowServiceUUIDsKey]
            .flatMap { advertisementData[$0] as? [CBUUID] ?? [] }
        let matchName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) == String(serviceID.uuidString.prefix(8))
        guard services.contains(serviceID) || matchName else { return }
        lastBleRssi = rssi.intValue
        peerLog("Found BLE peer (RSSI \(rssi) dBm)")
        central.stopScan()
        discoveredPeer = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard discoveredPeer === peripheral, let uuid = config.bleServiceUUID else { return }
        peripheral.discoverServices([CBUUID(nsuuid: uuid)])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard discoveredPeer === peripheral else { return }
        resetCentralScan("BLE connect failed: \(String(describing: error))")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard discoveredPeer === peripheral else { return }
        closeBLEChannel("BLE disconnected")
        resetCentralScan("BLE peer disconnected")
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard discoveredPeer === peripheral, let uuid = config.bleServiceUUID,
              invalidatedServices.contains(where: { $0.uuid == CBUUID(nsuuid: uuid) }) else { return }
        closeBLEChannel("BLE service modified")
        resetCentralScan("BLE service modified")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard discoveredPeer === peripheral, let uuid = config.bleServiceUUID,
              error == nil, let service = peripheral.services?.first(where: { $0.uuid == CBUUID(nsuuid: uuid) }) else {
            resetCentralScan("BLE service discovery failed")
            return
        }
        peripheral.discoverCharacteristics([peerPsmCharID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard discoveredPeer === peripheral, error == nil,
              let ch = service.characteristics?.first(where: { $0.uuid == peerPsmCharID }) else {
            resetCentralScan("BLE PSM characteristic missing")
            return
        }
        peripheral.readValue(for: ch)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard discoveredPeer === peripheral, characteristic.uuid == peerPsmCharID,
              error == nil, let val = characteristic.value, val.count == 2 else {
            resetCentralScan("Invalid BLE PSM")
            return
        }
        let psm = val.reduce(CBL2CAPPSM(0)) { ($0 << 8) | CBL2CAPPSM($1) }
        guard psm != 0 else { resetCentralScan("Zero BLE PSM"); return }
        discoveredPSM = psm
        // Arm a fresh deadline covering openL2CAPChannel so a hung open recovers cleanly!
        armBLEDeadline(seconds: 8, message: "BLE L2CAP open timed out")
        peerLog("Opening BLE L2CAP channel on PSM \(psm)")
        peripheral.openL2CAPChannel(psm)
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard discoveredPeer === peripheral else {
            channel?.inputStream?.close()
            channel?.outputStream?.close()
            return
        }
        guard error == nil, let channel else {
            resetCentralScan("BLE L2CAP open failed: \(String(describing: error))")
            return
        }
        bleScanDeadline?.cancel()
        bleScanDeadline = nil
        attachBLEChannel(channel)
    }
}
