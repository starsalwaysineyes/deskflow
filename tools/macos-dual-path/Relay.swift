// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation
import Network
import Security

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

    static let loopback: NWEndpoint.Host = "127.0.0.1"
    static let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!

    func parameters(for path: PathID?) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        guard let path else { return NWParameters(tls: nil, tcp: tcp) }

        // Use a different PSK identity on each link. Only authenticated peers
        // can open a backend connection, claim a cursor or supply stream data.
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let identity = Data("DeskflowDual/1/\(path.rawValue)".utf8)
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let name = identity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, name as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, Self.suite)
        if path == .wifi {
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 5
            tcp.keepaliveInterval = 2
            tcp.keepaliveCount = 3
            tcp.connectionDropTime = 4
        }
        let params = NWParameters(tls: tls, tcp: tcp)
        if path == .wifi && lan != Self.loopback {
            params.requiredInterfaceType = .wifi
        }
        return params
    }
}

// All callbacks run on the main queue, including handshakes on the two paths.
final class Relay {
    private let config: Configuration
    private var listeners: [NWListener] = []
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var dialing: Set<PathID> = []
    private var retryMs: [PathID: Int] = [:]
    private var session: Session?
    private var retired: [UUID] = []

    init(_ config: Configuration) {
        self.config = config
    }

    func start() throws {
        if config.server {
            try listen(.bluetooth, port: config.blePort)
            listenForWiFi()
        } else {
            try listen(nil, port: config.appPort)
        }
    }

    func report() {
        if let session { session.report() } else { log("No active session") }
    }

    private func listenForWiFi() {
        do {
            try listen(.wifi, port: config.lanPort)
        } catch {
            retryWiFiListener(error)
        }
    }

    private func retryWiFiListener(_ error: Error) {
        log("Wi-Fi listener unavailable, retrying: \(error)")
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
            self?.listenForWiFi()
        }
    }

    private func listen(_ path: PathID?, port: NWEndpoint.Port) throws {
        let host = path == .wifi ? config.lan : Configuration.loopback
        let params = config.parameters(for: path)
        params.requiredLocalEndpoint = .hostPort(host: host, port: port)
        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                log("Listening on \(host):\(port)")
            case .failed(let error):
                if path == .wifi {
                    self?.listeners.removeAll { $0 === listener }
                    listener?.cancel()
                    self?.retryWiFiListener(error)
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
            if let path {
                let limit = path == .wifi ? 8 : 9
                guard self.pending.count < limit else { connection.cancel(); return }
                self.negotiate(connection, path: path)
            } else {
                self.acceptApp(connection)
            }
        }
        listeners.append(listener)
        listener.start(queue: .main)
    }

    private func acceptApp(_ connection: NWConnection) {
        if let session {
            guard session.appEnded || session.links.isEmpty else { connection.cancel(); return }
            session.stop("Replacing disconnected local session")
        }
        let current = makeSession(UUID(), app: connection)
        for path in PathID.allCases { dial(path, for: current) }
    }

    private func makeSession(_ id: UUID, app: NWConnection) -> Session {
        let current = Session(id: id, isServer: config.server, app: app)
        session = current
        current.onStop = { [weak self, weak current] in
            guard let self, let current, self.session === current else { return }
            self.session = nil
            self.retired.append(current.id)
            if self.retired.count > 16 { self.retired.removeFirst() }
            if !self.config.server {
                for connection in self.pending.values { connection.cancel() }
                self.pending.removeAll()
                self.dialing.removeAll()
                self.retryMs.removeAll()
            }
        }
        if !config.server {
            current.onLost = { [weak self, weak current] path in
                guard let self, let current else { return }
                self.redial(path, for: current)
            }
        }
        current.start()
        return current
    }

    private func redial(_ path: PathID, for current: Session) {
        let delay = current.links.isEmpty ? 250 : retryMs[path, default: 250]
        retryMs[path] = min(4000, delay * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self, weak current] in
            guard let self, let current else { return }
            self.dial(path, for: current)
        }
    }

    private func dial(_ path: PathID, for current: Session) {
        guard session === current, current.links[path] == nil, dialing.insert(path).inserted else { return }
        let host = path == .wifi ? config.lan : Configuration.loopback
        let port = path == .wifi ? config.lanPort : config.blePort
        negotiate(NWConnection(host: host, port: port, using: config.parameters(for: path)), path: path)
    }

    private func negotiate(_ connection: NWConnection, path: PathID) {
        let token = ObjectIdentifier(connection)
        pending[token] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.pending[token] != nil else { return }
            switch state {
            case .ready:
                guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                      sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == Configuration.suite
                else { self.failed(connection, path: path); return }
                self.exchangeHello(connection, path: path)
            case .failed, .waiting, .cancelled:
                self.failed(connection, path: path)
            default:
                break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(6)) { [weak self, weak connection] in
            if let connection { self?.failed(connection, path: path) }
        }
    }

    private func failed(_ connection: NWConnection, path: PathID) {
        guard pending.removeValue(forKey: ObjectIdentifier(connection)) != nil else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        if !config.server, let session {
            dialing.remove(path)
            redial(path, for: session)
        }
    }

    private func exchangeHello(_ connection: NWConnection, path: PathID) {
        // Freeze the offered cursor. The other path can advance while this
        // handshake is in flight, so its reply may overlap delivered data.
        let offered = config.server ? 0 : (session?.received.next ?? 0)
        if !config.server, let session {
            let hello = Hello(session.hasJoined ? .resume : .open, path: path, session: session.id, received: offered)
            connection.send(content: hello.encoded, completion: .idempotent)
        }
        connection.receive(minimumIncompleteLength: Hello.size, maximumLength: Hello.size) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, self.pending[ObjectIdentifier(connection)] != nil else { return }
            guard error == nil, !complete, let data, let hello = Hello(data), hello.path == path else {
                self.failed(connection, path: path)
                return
            }
            if self.config.server {
                self.acceptLink(connection, request: hello)
            } else {
                self.finishDial(connection, reply: hello, offered: offered)
            }
        }
    }

    private func acceptLink(_ connection: NWConnection, request: Hello) {
        let path = request.path
        guard request.kind == .open || request.kind == .resume else { failed(connection, path: path); return }
        let fresh = request.kind == .open && request.received == 0 && !retired.contains(request.session)
        if let session, session.id != request.session, session.appEnded || session.links.isEmpty, fresh {
            session.stop("Previous session ended")
        }
        if session == nil && fresh {
            let target = NWConnection(host: Configuration.loopback, port: config.appPort, using: config.parameters(for: nil))
            _ = makeSession(request.session, app: target)
        }
        guard let session, session.id == request.session, session.canResume(at: request.received) else {
            let reply = Hello(.reset, path: path, session: request.session, received: 0)
            connection.send(content: reply.encoded, completion: .contentProcessed { [weak self, weak connection] _ in
                if let connection { self?.failed(connection, path: path) }
            })
            return
        }
        let offered = session.received.next
        let response = Hello(.accepted, path: path, session: session.id, received: offered)
        connection.send(content: response.encoded, completion: .idempotent)
        pending.removeValue(forKey: ObjectIdentifier(connection))
        session.attach(connection, path: path, readFrom: offered, writeFrom: request.received)
    }

    private func finishDial(_ connection: NWConnection, reply: Hello, offered: UInt64) {
        let path = reply.path
        guard let session, reply.session == session.id else { failed(connection, path: path); return }
        if reply.kind == .reset && session.links.isEmpty {
            session.stop("Peer no longer has this session")
            return
        }
        guard reply.kind == .accepted, session.canResume(at: reply.received) else {
            failed(connection, path: path)
            return
        }
        pending.removeValue(forKey: ObjectIdentifier(connection))
        dialing.remove(path)
        retryMs[path] = nil
        session.attach(connection, path: path, readFrom: offered, writeFrom: reply.received)
    }
}
