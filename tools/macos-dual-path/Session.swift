// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation
import Network

// Each ordered link has independent cursors and at most one pending send
// and receive. A stalled Bluetooth write must never block a Wi-Fi write.
final class Link {
    let connection: NWConnection
    let path: PathID
    var inputOffset: UInt64
    var outputOffset: UInt64
    var writing = false
    var nextBatch = DispatchTime.now()

    init(_ connection: NWConnection, _ path: PathID, readFrom: UInt64, writeFrom: UInt64) {
        self.connection = connection
        self.path = path
        self.inputOffset = readFrom
        self.outputOffset = writeFrom
    }
}

final class Session {
    let id: UUID
    private let isServer: Bool
    private let app: NWConnection
    private(set) var links: [PathID: Link] = [:]
    private(set) var received = ReceiveWindow()
    private(set) var hasJoined = false
    var onLost: ((PathID) -> Void)?
    var onStop: (() -> Void)?

    private var history = SendWindow()
    private var closed = false
    private var reading = false
    private(set) var appEnded = false
    private var expiry: DispatchWorkItem?
    private var firstBytes: [PathID: UInt64] = [:]
    private var duplicates: UInt64 = 0

    init(id: UUID, isServer: Bool, app: NWConnection) {
        self.id = id
        self.isServer = isServer
        self.app = app
    }

    func start() {
        log("Opening one local stream")
        expireIfOffline()
        app.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.readApp()
            case .waiting, .failed, .cancelled: self?.stop("Local connection unavailable")
            default: break
            }
        }
        app.start(queue: .main)
    }

    func report() {
        let wifi = firstBytes[.wifi, default: 0]
        let bluetooth = firstBytes[.bluetooth, default: 0]
        log("Bytes delivered=\(received.next) wifi-first=\(wifi) bluetooth-first=\(bluetooth) duplicate=\(duplicates) sent=\(history.end)")
    }

    func stop(_ reason: String) {
        guard !closed else { return }
        closed = true
        expiry?.cancel()
        log(reason)
        report()
        app.stateUpdateHandler = nil
        app.cancel()
        for link in links.values { link.connection.cancel() }
        links.removeAll()
        onStop?()
    }

    func canResume(at offset: UInt64) -> Bool {
        history.start <= offset && offset <= history.end
    }

    func attach(_ connection: NWConnection, path: PathID, readFrom: UInt64, writeFrom: UInt64) {
        expiry?.cancel()
        expiry = nil
        hasJoined = true
        let link = Link(connection, path, readFrom: readFrom, writeFrom: writeFrom)
        let previous = links.updateValue(link, forKey: path)
        previous?.connection.cancel()
        log("Joined \(path) at rx=\(readFrom) tx=\(writeFrom)")
        connection.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .failed, .cancelled, .waiting: self.detach(link)
            default: break
            }
        }
        readLink(link)
        writeLink(link)
        readApp()
    }

    private func detach(_ link: Link) {
        guard links[link.path] === link else { return }
        links.removeValue(forKey: link.path)
        link.connection.stateUpdateHandler = nil
        link.connection.cancel()
        log("Lost \(link.path), \(links.count) path(s) remain")
        if appEnded {
            finishWrites()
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

    private func readApp() {
        guard !closed, !reading, !appEnded, app.state == .ready else { return }
        // Bound read-ahead relative to the fastest link. History is also
        // bounded, so an indefinitely delayed link cannot grow this queue.
        let fastest = links.values.map(\.outputOffset).max() ?? 0
        guard history.end - fastest < 64 * 1024 else { return }
        reading = true
        app.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            self.reading = false
            guard error == nil else { self.stop("Local read failed"); return }
            if let data { self.history.append(data) }
            self.appEnded = complete
            for link in self.links.values { self.writeLink(link) }
            if complete {
                // Don't keep a closed Deskflow session alive indefinitely if
                // the slow path has an outstanding write when the app exits.
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
                    self?.stop("Local stream closed with writes pending")
                }
                self.finishWrites()
            } else {
                self.readApp()
            }
        }
    }

    private func finishWrites() {
        guard appEnded, links.values.allSatisfy({ $0.outputOffset == history.end }) else { return }
        stop("Local stream finished")
    }

    private func writeLink(_ link: Link) {
        guard !closed, links[link.path] === link, !link.writing, link.outputOffset < history.end else { return }
        // Keep the first update immediate. During rapid movement the BLE
        // controller can otherwise queue seconds of separate TLS records.
        if link.path == .bluetooth && link.nextBatch > .now() {
            link.writing = true
            DispatchQueue.main.asyncAfter(deadline: link.nextBatch) { [weak self, weak link] in
                guard let self, let link else { return }
                link.writing = false
                self.writeLink(link)
            }
            return
        }
        guard let data = history.data(from: link.outputOffset, limit: 16 * 1024) else {
            // The surviving link has advanced beyond this path's history.
            // Rejoining negotiates a fresh offset from the receiver.
            detach(link)
            return
        }
        link.writing = true
        if link.path == .bluetooth && data.count < 256 {
            // Keep Server->Client bursts responsive (16ms). On Client->Server after Deskflow's
            // initial TLS handshake (~8 KiB), coalesce reverse CNOP traffic over 60ms while Wi-Fi
            // is online so half-duplex BLE stays clear for Server->Client mouse rescue.
            let batchMs = (!isServer && links[.wifi] != nil && history.end >= 8 * 1024) ? 60 : 16
            link.nextBatch = .now() + .milliseconds(batchMs)
        }
        link.connection.send(content: data, completion: .contentProcessed { [weak self, weak link] error in
            guard let self, let link, self.links[link.path] === link else { return }
            guard error == nil else { self.detach(link); return }
            link.outputOffset += UInt64(data.count)
            link.writing = false
            self.writeLink(link)
            self.readApp()
            self.finishWrites()
        })
    }

    private func readLink(_ link: Link) {
        guard !closed, links[link.path] === link else { return }
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
            [weak self, weak link] data, _, complete, error in
            guard let self, let link, self.links[link.path] === link else { return }
            guard let data, !data.isEmpty else { self.detach(link); return }
            guard let unseen = self.received.accept(data, at: link.inputOffset) else {
                self.detach(link)
                return
            }
            link.inputOffset += UInt64(data.count)
            self.duplicates += UInt64(data.count - unseen.count)
            self.firstBytes[link.path, default: 0] += UInt64(unseen.count)
            let ended = complete || error != nil
            if unseen.isEmpty {
                if ended { self.detach(link) } else { self.readLink(link) }
                return
            }
            // On the serial main queue, advancing next and enqueueing the
            // local write are atomic with respect to the other path.
            self.app.send(content: unseen, completion: .contentProcessed { [weak self, weak link] sendError in
                guard let self, !self.closed else { return }
                guard sendError == nil else { self.stop("Local write failed"); return }
                guard let link else { return }
                if ended { self.detach(link) } else { self.readLink(link) }
            })
        }
    }
}
