// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation
import Network

func log(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
}

struct Configuration {
    let server: Bool
    let lan: NWEndpoint.Host
    let lanPort: NWEndpoint.Port
    let blePort: NWEndpoint.Port
    let appPort: NWEndpoint.Port
    let key: Data
    let tuning: Tuning

    static let loopback: NWEndpoint.Host = "127.0.0.1"

    func parameters(for transport: TransportKind?) -> NWParameters {
        guard let transport else {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.serviceClass = .interactiveVideo
            return params
        }

        switch transport {
        case .wifiUDP:
            let udp = NWProtocolUDP.Options()
            let params = NWParameters(dtls: nil, udp: udp)
            params.serviceClass = .interactiveVideo
            if lan != Self.loopback {
                params.requiredInterfaceType = .wifi
            }
            return params

        case .wifiTCP:
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 5
            tcp.keepaliveInterval = 2
            tcp.keepaliveCount = 3
            tcp.connectionDropTime = 4
            let params = NWParameters(tls: nil, tcp: tcp)
            params.serviceClass = .interactiveVideo
            if lan != Self.loopback {
                params.requiredInterfaceType = .wifi
            }
            return params

        case .bluetooth:
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.serviceClass = .interactiveVideo
            return params
        }
    }
}

/// Manages handshaking, listeners, UDP-to-TCP auto fallback, and active Session lifecycle.
/// All callbacks execute serially on the main queue.
final class Relay {
    private let config: Configuration
    private let helloCodec: HelloCodec

    private var listeners: [NWListener] = []
    private var pending: [ObjectIdentifier: PendingHandshake] = [:]
    private var dialing: Set<PathID> = []
    private var retryMs: [PathID: Int] = [:]
    private var preferWiFiTCP = false

    private var session: Session?
    private var retired: [UUID] = []
    private var challenges: [UUID: PendingChallenge] = [:]

    private struct PendingChallenge {
        let clientSalt: Data
        let serverNonce: Data
        let createdNs: UInt64
    }

    private final class PendingHandshake {
        let connection: NWConnection
        let transport: TransportKind
        let sessionRef: Session?
        var frameBuffer = FrameBuffer()
        var offered: UInt64 = 0
        var connID: UInt32 = 0
        var authenticated = false
        var lastOutboundFrame: Data?
        var resendTimer: DispatchSourceTimer?
        var timeoutWork: DispatchWorkItem?
        var fallbackWork: DispatchWorkItem?

        init(connection: NWConnection, transport: TransportKind, sessionRef: Session?) {
            self.connection = connection
            self.transport = transport
            self.sessionRef = sessionRef
        }

        func cancelTimers() {
            resendTimer?.cancel()
            resendTimer = nil
            timeoutWork?.cancel()
            timeoutWork = nil
            fallbackWork?.cancel()
            fallbackWork = nil
        }
    }

    init(_ config: Configuration) {
        self.config = config
        self.helloCodec = HelloCodec(masterKey: config.key)
    }

    func start() throws {
        if config.server {
            try listen(.bluetooth, port: config.blePort)
            startServerWiFiListeners()
        } else {
            try listen(nil, port: config.appPort)
        }
    }

    func report() {
        if let session { session.report() } else { log("No active session") }
    }

    // MARK: - Listeners

    private func startServerWiFiListeners() {
        // Start TCP listener first in auto mode so loopback tests waiting for 2 "Listening" lines
        // always see both BLE and Wi-Fi TCP ready immediately, then bind UDP on the same port.
        if config.tuning.wifiMode != .udp {
            listenWiFi(.wifiTCP)
        }
        if config.tuning.wifiMode != .tcp {
            listenWiFi(.wifiUDP)
        }
    }

    private func listenWiFi(_ transport: TransportKind) {
        do {
            try listen(transport, port: config.lanPort)
        } catch {
            retryWiFiListener(transport, error: error)
        }
    }

    private func retryWiFiListener(_ transport: TransportKind, error: Error) {
        log("Wi-Fi \(transport) listener unavailable, retrying: \(error)")
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
            self?.listenWiFi(transport)
        }
    }

    private func listen(_ transport: TransportKind?, port: NWEndpoint.Port) throws {
        let host = (transport?.path == .wifi) ? config.lan : Configuration.loopback
        let params = config.parameters(for: transport)
        params.requiredLocalEndpoint = .hostPort(host: host, port: port)
        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                let label = transport.map { " (\($0))" } ?? ""
                log("Listening on \(host):\(port)\(label)")
            case .failed(let error):
                if let transport, transport.path == .wifi {
                    self?.listeners.removeAll { $0 === listener }
                    listener?.cancel()
                    self?.retryWiFiListener(transport, error: error)
                    return
                }
                log("Listener failed on \(port): \(error)")
                exit(EXIT_FAILURE)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            if let transport {
                // Enforce independent pending caps per path so LAN traffic can never starve BLE.
                let limit = transport.path == .wifi ? 16 : 8
                let pathCount = self.pending.values.reduce(0) { $0 + ($1.transport.path == transport.path ? 1 : 0) }
                guard pathCount < limit else { connection.cancel(); return }
                self.beginNegotiation(connection, transport: transport, session: nil)
            } else {
                self.acceptApp(connection)
            }
        }
        listeners.append(listener)
        listener.start(queue: .main)
    }

    // MARK: - Session Lifecycle

    private func acceptApp(_ connection: NWConnection) {
        if let session {
            guard session.appEnded || session.links.isEmpty else { connection.cancel(); return }
            session.stop("Replacing disconnected local session")
        }
        let salt = WireEncoding.randomBytes(16)
        let current = makeSession(UUID(), clientSalt: salt, app: connection)
        preferWiFiTCP = (config.tuning.wifiMode == .tcp)
        for path in PathID.allCases { dial(path, for: current) }
    }

    private func makeSession(_ id: UUID, clientSalt: Data, app: NWConnection) -> Session {
        let current = Session(
            id: id,
            isServer: config.server,
            clientSalt: clientSalt,
            masterKey: config.key,
            app: app,
            tuning: config.tuning
        )
        session = current
        current.onStop = { [weak self, weak current] in
            guard let self, let current, self.session === current else { return }
            self.session = nil
            self.retired.append(current.id)
            if self.retired.count > 32 { self.retired.removeFirst() }
            if !self.config.server {
                for hs in self.pending.values {
                    hs.cancelTimers()
                    hs.connection.stateUpdateHandler = nil
                    hs.connection.cancel()
                }
                self.pending.removeAll()
                self.dialing.removeAll()
                self.retryMs.removeAll()
            }
        }
        if config.server {
            current.onUDPControl = { [weak self, weak current] raw, link in
                guard let self, let current, self.session === current else { return }
                guard let msg = self.helloCodec.open(raw, expectedPath: .wifi),
                      case .confirm(_, let transport, let sid, let nonce, let connID, _) = msg,
                      transport == link.transport, sid == current.id,
                      nonce == current.serverNonce, connID == link.connID else { return }
                let reply = ControlMessage.accepted(transport: transport, session: sid,
                                                    connID: connID, received: link.initialOffered)
                link.connection.send(content: self.helloCodec.seal(reply), completion: .idempotent)
            }
        } else {
            current.onLost = { [weak self, weak current] path in
                guard let self, let current else { return }
                if path == .wifi && self.config.tuning.wifiMode == .auto {
                    // Try UDP again on reconnect so transient UDP blocks can upgrade back.
                    self.preferWiFiTCP = false
                }
                self.redial(path, for: current)
            }
        }
        current.start()
        return current
    }

    // MARK: - Client Dialing & Fast Backoff

    private func redial(_ path: PathID, for current: Session) {
        guard session === current else { return }
        let delay = current.links.isEmpty ? 150 : retryMs[path, default: 200]
        retryMs[path] = min(3000, delay * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self, weak current] in
            guard let self, let current else { return }
            self.dial(path, for: current)
        }
    }

    private func dial(_ path: PathID, for current: Session) {
        guard session === current, current.links[path] == nil, dialing.insert(path).inserted else { return }
        let transport: TransportKind
        switch path {
        case .bluetooth:
            transport = .bluetooth
        case .wifi:
            switch config.tuning.wifiMode {
            case .udp: transport = .wifiUDP
            case .tcp: transport = .wifiTCP
            case .auto: transport = preferWiFiTCP ? .wifiTCP : .wifiUDP
            }
        }
        startClientDial(transport, for: current)
    }

    private func startClientDial(_ transport: TransportKind, for current: Session) {
        let host = transport.path == .wifi ? config.lan : Configuration.loopback
        let port = transport.path == .wifi ? config.lanPort : config.blePort
        let connection = NWConnection(host: host, port: port, using: config.parameters(for: transport))
        beginNegotiation(connection, transport: transport, session: current)
    }

    // MARK: - Authenticated Handshake (1-RTT Open / 0.5-RTT Resume)

    private func beginNegotiation(_ connection: NWConnection, transport: TransportKind, session current: Session?) {
        let token = ObjectIdentifier(connection)
        let hs = PendingHandshake(connection: connection, transport: transport, sessionRef: current)
        pending[token] = hs

        connection.stateUpdateHandler = { [weak self, weak hs] state in
            guard let self, let hs, self.pending[token] === hs else { return }
            switch state {
            case .ready:
                self.onHandshakeReady(hs)
            case .failed(let error):
                self.failHandshake(hs, allowFallback: true, reason: "\(error)")
            case .cancelled:
                self.failHandshake(hs, allowFallback: true, reason: "cancelled")
            case .waiting(let error):
                // UDP may briefly enter .waiting during cold mDNS resolution; let timeoutSec decide.
                if !hs.transport.isDatagram {
                    self.failHandshake(hs, allowFallback: true, reason: "\(error)")
                }
            default:
                break
            }
        }

        let timeoutSec: Double = (!config.server && transport == .wifiUDP && config.tuning.wifiMode == .auto) ? 1.2 : 5.0
        let timeout = DispatchWorkItem { [weak self, weak hs] in
            if let hs { self?.failHandshake(hs, allowFallback: true, reason: "timeout") }
        }
        hs.timeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: timeout)

        connection.start(queue: .main)
    }

    private func onHandshakeReady(_ hs: PendingHandshake) {
        if !config.server {
            guard let current = hs.sessionRef, session === current else {
                failHandshake(hs, allowFallback: false)
                return
            }
            if let serverNonce = current.serverNonce {
                // Fast path (0.5 RTT): already know serverNonce from the other lane or earlier join.
                sendClientConfirm(hs, session: current, serverNonce: serverNonce, isResume: current.hasJoined)
            } else {
                // Initial session open: send HelloRequest to obtain server challenge nonce.
                hs.offered = current.received.next
                let msg = ControlMessage.request(
                    isResume: current.hasJoined,
                    transport: hs.transport,
                    session: current.id,
                    clientSalt: current.clientSalt,
                    received: hs.offered
                )
                sendHandshakeFrame(helloCodec.seal(msg), on: hs)
            }
        }
        readHandshakeFrame(hs)
    }

    private func sendClientConfirm(_ hs: PendingHandshake, session current: Session,
                                   serverNonce: Data, isResume: Bool) {
        hs.offered = current.received.next
        hs.connID = WireEncoding.randomConnID()
        let confirm = ControlMessage.confirm(
            isResume: isResume,
            transport: hs.transport,
            session: current.id,
            serverNonce: serverNonce,
            connID: hs.connID,
            received: hs.offered
        )
        sendHandshakeFrame(helloCodec.seal(confirm), on: hs)
    }

    private func sendHandshakeFrame(_ raw: Data, on hs: PendingHandshake) {
        hs.lastOutboundFrame = raw
        let wire = hs.transport.isDatagram ? raw : FrameBuffer.encode(raw)
        hs.connection.send(content: wire, completion: .contentProcessed { [weak self, weak hs] error in
            guard let self, let hs, error != nil else { return }
            self.failHandshake(hs, allowFallback: true)
        })

        // On UDP, retransmit the current handshake flight every 150ms until peer replies.
        if !config.server && hs.transport.isDatagram {
            hs.resendTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .milliseconds(150), repeating: .milliseconds(150))
            timer.setEventHandler { [weak self, weak hs] in
                guard let self, let hs, self.pending[ObjectIdentifier(hs.connection)] === hs,
                      let frame = hs.lastOutboundFrame else { return }
                hs.connection.send(content: frame, completion: .contentProcessed { _ in })
            }
            timer.resume()
            hs.resendTimer = timer
        }
    }

    private func readHandshakeFrame(_ hs: PendingHandshake) {
        let token = ObjectIdentifier(hs.connection)
        guard pending[token] === hs else { return }

        if hs.transport.isDatagram {
            hs.connection.receiveMessage { [weak self, weak hs] data, _, _, error in
                guard let self, let hs, self.pending[token] === hs else { return }
                guard error == nil, let data, !data.isEmpty else {
                    self.failHandshake(hs, allowFallback: true)
                    return
                }
                self.handleHandshakeFrame(data, on: hs)
            }
        } else {
            hs.connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) {
                [weak self, weak hs] data, _, complete, error in
                guard let self, let hs, self.pending[token] === hs else { return }
                guard error == nil, let data, !data.isEmpty else {
                    self.failHandshake(hs, allowFallback: true)
                    return
                }
                hs.frameBuffer.append(data)
                switch hs.frameBuffer.nextFrame() {
                case .frame(let frame):
                    self.handleHandshakeFrame(frame, on: hs)
                case .needMore:
                    if complete {
                        self.failHandshake(hs, allowFallback: true)
                    } else {
                        self.readHandshakeFrame(hs)
                    }
                case .invalid:
                    self.failHandshake(hs, allowFallback: false)
                }
            }
        }
    }

    private func handleHandshakeFrame(_ raw: Data, on hs: PendingHandshake) {
        guard let message = helloCodec.open(raw, expectedPath: hs.transport.path),
              message.transport == hs.transport else {
            if hs.transport.isDatagram && (!config.server || hs.authenticated) {
                // Ignore stray/reordered/early-data UDP datagrams while waiting for the
                // next control flight (e.g. Data arriving ahead of a lost HelloAccepted).
                readHandshakeFrame(hs)
                return
            }
            failHandshake(hs, allowFallback: false)
            return
        }
        hs.authenticated = true

        if config.server {
            handleServerHandshake(message, on: hs)
        } else {
            handleClientHandshake(message, on: hs)
        }
    }

    // MARK: - Server Handshake Logic

    private func pruneChallenges() {
        let nowNs = monotonicNowNs()
        challenges = challenges.filter { nowNs - $0.value.createdNs < 10_000_000_000 }
        if challenges.count > 16 {
            let sorted = challenges.sorted { $0.value.createdNs < $1.value.createdNs }
            for entry in sorted.prefix(challenges.count - 16) {
                challenges.removeValue(forKey: entry.key)
            }
        }
    }

    private func handleServerHandshake(_ message: ControlMessage, on hs: PendingHandshake) {
        pruneChallenges()
        switch message {
        case .request(let isResume, let transport, let sessionID, let clientSalt, let received):
            guard !retired.contains(sessionID) else {
                failHandshake(hs, allowFallback: false)
                return
            }
            // If session already active for this ID, return its existing serverNonce so
            // the second path derives the identical SessionCrypto. Never emit HelloReset
            // on unchallenged HelloRequest (prevents reset-oracle replay attacks).
            if let existing = session, existing.id == sessionID, let nonce = existing.serverNonce {
                guard existing.clientSalt == clientSalt, existing.canResume(at: received) else {
                    failHandshake(hs, allowFallback: false)
                    return
                }
                let challenge = ControlMessage.challenge(transport: transport, session: sessionID,
                                                         clientSalt: clientSalt, serverNonce: nonce)
                sendHandshakeFrame(helloCodec.seal(challenge), on: hs)
                readHandshakeFrame(hs)
                return
            }
            // Reject resume for a non-existent session, or open while another live session is active.
            if isResume || received != 0 {
                failHandshake(hs, allowFallback: false)
                return
            }
            if let existing = session, existing.id != sessionID, !(existing.appEnded || existing.links.isEmpty) {
                failHandshake(hs, allowFallback: false)
                return
            }
            let nonce: Data
            if let pendingChallenge = challenges[sessionID], pendingChallenge.clientSalt == clientSalt {
                nonce = pendingChallenge.serverNonce
            } else {
                nonce = WireEncoding.randomBytes(16)
                challenges[sessionID] = PendingChallenge(clientSalt: clientSalt, serverNonce: nonce,
                                                         createdNs: monotonicNowNs())
            }
            let challenge = ControlMessage.challenge(transport: transport, session: sessionID,
                                                     clientSalt: clientSalt, serverNonce: nonce)
            sendHandshakeFrame(helloCodec.seal(challenge), on: hs)
            readHandshakeFrame(hs)

        case .confirm(let isResume, let transport, let sessionID, let serverNonce, let connID, let received):
            guard connID != 0 else {
                failHandshake(hs, allowFallback: false)
                return
            }
            if retired.contains(sessionID) {
                sendServerReset(on: hs, sessionID: sessionID, connID: connID)
                return
            }
            let targetSession: Session
            if let existing = session, existing.id == sessionID {
                guard existing.serverNonce == serverNonce else {
                    failHandshake(hs, allowFallback: false)
                    return
                }
                // Silently drop replayed or cross-endpoint duplicate connIDs (idempotent retry
                // happens strictly on the active link's own 4-tuple via Session.onUDPControl).
                guard !existing.seenConnIDs.contains(connID) else {
                    failHandshake(hs, allowFallback: false)
                    return
                }
                guard existing.canResume(at: received), existing.registerConnID(connID) else {
                    sendServerReset(on: hs, sessionID: sessionID, connID: connID)
                    return
                }
                targetSession = existing
            } else {
                if isResume {
                    // Server no longer has this session (e.g. restarted or expired); bind Reset to fresh connID.
                    sendServerReset(on: hs, sessionID: sessionID, connID: connID)
                    return
                }
                guard received == 0,
                      let ch = challenges[sessionID], ch.serverNonce == serverNonce else {
                    failHandshake(hs, allowFallback: false)
                    return
                }
                if let existing = session, existing.id != sessionID {
                    guard existing.appEnded || existing.links.isEmpty else {
                        sendServerReset(on: hs, sessionID: sessionID, connID: connID)
                        return
                    }
                    existing.stop("Previous session ended")
                }
                challenges.removeValue(forKey: sessionID)
                let appTarget = NWConnection(host: Configuration.loopback, port: config.appPort,
                                             using: config.parameters(for: nil))
                let created = makeSession(sessionID, clientSalt: ch.clientSalt, app: appTarget)
                guard created.installServerNonce(serverNonce), created.registerConnID(connID) else {
                    created.stop("Crypto init failed")
                    failHandshake(hs, allowFallback: false)
                    return
                }
                targetSession = created
            }

            let offered = targetSession.received.next
            let accepted = ControlMessage.accepted(transport: transport, session: sessionID,
                                                   connID: connID, received: offered)
            let wire = transport.isDatagram ? helloCodec.seal(accepted) : FrameBuffer.encode(helloCodec.seal(accepted))
            hs.connection.send(content: wire, completion: .idempotent)

            completeHandshake(hs)
            targetSession.attach(hs.connection, transport: transport, connID: connID,
                                 readFrom: offered, writeFrom: received, initialBuffer: hs.frameBuffer)

        default:
            failHandshake(hs, allowFallback: false)
        }
    }

    private func sendServerReset(on hs: PendingHandshake, sessionID: UUID, connID: UInt32) {
        let reset = ControlMessage.reset(transport: hs.transport, session: sessionID, connID: connID)
        let wire = hs.transport.isDatagram ? helloCodec.seal(reset) : FrameBuffer.encode(helloCodec.seal(reset))
        hs.connection.send(content: wire, completion: .contentProcessed { [weak self, weak hs] _ in
            if let hs { self?.failHandshake(hs, allowFallback: false) }
        })
    }

    // MARK: - Client Handshake Logic

    private func handleClientHandshake(_ message: ControlMessage, on hs: PendingHandshake) {
        guard let current = hs.sessionRef, session === current, message.session == current.id else {
            failHandshake(hs, allowFallback: false)
            return
        }

        switch message {
        case .challenge(_, _, let salt, let serverNonce):
            // Ignore duplicate/retransmitted Challenge once we have already sent Confirm.
            if hs.connID != 0 {
                readHandshakeFrame(hs)
                return
            }
            guard salt == current.clientSalt, current.installServerNonce(serverNonce) else {
                failHandshake(hs, allowFallback: false)
                return
            }
            sendClientConfirm(hs, session: current, serverNonce: serverNonce, isResume: false)
            readHandshakeFrame(hs)

        case .accepted(_, _, let connID, let serverReceived):
            guard connID == hs.connID, current.canResume(at: serverReceived) else {
                failHandshake(hs, allowFallback: false)
                return
            }
            completeHandshake(hs)
            dialing.remove(hs.transport.path)
            retryMs[hs.transport.path] = nil
            current.attach(hs.connection, transport: hs.transport, connID: connID,
                           readFrom: hs.offered, writeFrom: serverReceived, initialBuffer: hs.frameBuffer)

        case .reset(_, _, let connID):
            // Only honor Reset bound to this exact handshake's fresh connID (blocks replay).
            guard hs.connID != 0 && connID == hs.connID else {
                if hs.transport.isDatagram {
                    readHandshakeFrame(hs)
                } else {
                    failHandshake(hs, allowFallback: false)
                }
                return
            }
            if current.links.isEmpty {
                completeHandshake(hs)
                hs.connection.cancel()
                current.stop("Peer no longer has this session")
            } else {
                failHandshake(hs, allowFallback: false)
            }

        default:
            if hs.transport.isDatagram {
                readHandshakeFrame(hs)
            } else {
                failHandshake(hs, allowFallback: false)
            }
        }
    }

    private func completeHandshake(_ hs: PendingHandshake) {
        hs.cancelTimers()
        pending.removeValue(forKey: ObjectIdentifier(hs.connection))
    }

    private func failHandshake(_ hs: PendingHandshake, allowFallback: Bool, reason: String = "") {
        let token = ObjectIdentifier(hs.connection)
        guard pending.removeValue(forKey: token) != nil else { return }
        hs.cancelTimers()
        hs.connection.stateUpdateHandler = nil
        hs.connection.cancel()

        guard !config.server, let current = hs.sessionRef, session === current else { return }

        // Seamless automatic UDP -> TCP fallback when UDP is blocked or unreachable.
        if allowFallback && hs.transport == .wifiUDP && config.tuning.wifiMode == .auto {
            preferWiFiTCP = true
            let detail = reason.isEmpty ? "" : " (\(reason))"
            log("Wi-Fi UDP unavailable\(detail), falling back to Wi-Fi TCP")
            startClientDial(.wifiTCP, for: current)
            return
        }

        // If TCP fallback also failed (e.g. server was still restarting), retry UDP next round.
        if hs.transport == .wifiTCP && config.tuning.wifiMode == .auto {
            preferWiFiTCP = false
        }

        dialing.remove(hs.transport.path)
        redial(hs.transport.path, for: current)
    }
}
