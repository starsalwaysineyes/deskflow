// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import CryptoKit
import Foundation
import Security

enum WireVersion {
    static let current: UInt8 = 2
}

enum ControlKind: UInt8 {
    case helloRequest = 0x10
    case helloChallenge = 0x11
    case helloConfirm = 0x12
    case helloAccepted = 0x13
    case helloReset = 0x14
}

enum DataKind: UInt8 {
    case data = 0x20
    case ack = 0x21
    case ping = 0x22
    case fin = 0x23
}

struct ControlFlags: OptionSet {
    let rawValue: UInt8
    static let resume = ControlFlags(rawValue: 1 << 0)
}

struct DataFlags: OptionSet {
    let rawValue: UInt8
    static let urgentAck = DataFlags(rawValue: 1 << 0)
    static let finAck = DataFlags(rawValue: 1 << 1)
}

enum ControlMessage: Equatable {
    case request(isResume: Bool, transport: TransportKind, session: UUID, clientSalt: Data, received: UInt64)
    case challenge(transport: TransportKind, session: UUID, clientSalt: Data, serverNonce: Data)
    case confirm(isResume: Bool, transport: TransportKind, session: UUID, serverNonce: Data, connID: UInt32, received: UInt64)
    case accepted(transport: TransportKind, session: UUID, connID: UInt32, received: UInt64)
    case reset(transport: TransportKind, session: UUID, connID: UInt32)

    var transport: TransportKind {
        switch self {
        case .request(_, let t, _, _, _),
             .challenge(let t, _, _, _),
             .confirm(_, let t, _, _, _, _),
             .accepted(let t, _, _, _),
             .reset(let t, _, _):
            return t
        }
    }

    var session: UUID {
        switch self {
        case .request(_, _, let s, _, _),
             .challenge(_, let s, _, _),
             .confirm(_, _, let s, _, _, _),
             .accepted(_, let s, _, _),
             .reset(_, let s, _):
            return s
        }
    }
}

enum DataPayload: Equatable {
    case data(offset: UInt64, peerAck: UInt64, payload: Data)
    case ack(peerAck: UInt64, echoTs: UInt64)
    case ping(peerAck: UInt64, pingTs: UInt64)
    case fin(eofOffset: UInt64, peerAck: UInt64)
}

struct DecodedDataFrame: Equatable {
    let transport: TransportKind
    let flags: DataFlags
    let connID: UInt32
    let pktSeq: UInt64
    let body: DataPayload
}

enum WireEncoding {
    static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func appendUInt64(_ value: UInt64, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func appendUUID(_ id: UUID, to data: inout Data) {
        withUnsafeBytes(of: id.uuid) { data.append(contentsOf: $0) }
    }

    static func readUInt32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let start = data.startIndex + offset
        var value: UInt32 = 0
        for i in 0..<4 {
            value = (value << 8) | UInt32(data[start + i])
        }
        return value
    }

    static func readUInt64(_ data: Data, at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= data.count else { return nil }
        let start = data.startIndex + offset
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[start + i])
        }
        return value
    }

    static func readUUID(_ data: Data, at offset: Int) -> UUID? {
        guard offset >= 0, offset + 16 <= data.count else { return nil }
        let start = data.startIndex + offset
        var uuid = UUID().uuid
        withUnsafeMutableBytes(of: &uuid) { dst in
            dst.copyBytes(from: data[start..<(start + 16)])
        }
        return UUID(uuid: uuid)
    }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, count, buf.baseAddress!)
        }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return data
    }

    static func randomConnID() -> UInt32 {
        while true {
            let bytes = randomBytes(4)
            let id = readUInt32(bytes, at: 0)!
            if id != 0 { return id }
        }
    }
}

/// Authenticated handshake codec keyed by the shared 32-byte key.
struct HelloCodec {
    private let keys: [PathID: SymmetricKey]

    init(masterKey: Data) {
        let ikm = SymmetricKey(data: masterKey)
        let salt = Data("DeskflowDual/2/Hello".utf8)
        var map: [PathID: SymmetricKey] = [:]
        for path in PathID.allCases {
            map[path] = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: ikm,
                salt: salt,
                info: Data("path/\(path.rawValue)".utf8),
                outputByteCount: 32
            )
        }
        self.keys = map
    }

    func seal(_ message: ControlMessage) -> Data {
        let kind: ControlKind
        let flags: ControlFlags
        let transport = message.transport
        let session = message.session
        var plaintext = Data()

        switch message {
        case .request(let isResume, _, _, let salt, let received):
            precondition(salt.count == 16)
            kind = .helloRequest
            flags = isResume ? [.resume] : []
            plaintext.append(salt)
            WireEncoding.appendUInt64(received, to: &plaintext)
        case .challenge(_, _, let salt, let serverNonce):
            precondition(salt.count == 16 && serverNonce.count == 16)
            kind = .helloChallenge
            flags = []
            plaintext.append(salt)
            plaintext.append(serverNonce)
        case .confirm(let isResume, _, _, let serverNonce, let connID, let received):
            precondition(serverNonce.count == 16)
            kind = .helloConfirm
            flags = isResume ? [.resume] : []
            plaintext.append(serverNonce)
            WireEncoding.appendUInt32(connID, to: &plaintext)
            WireEncoding.appendUInt64(received, to: &plaintext)
        case .accepted(_, _, let connID, let received):
            kind = .helloAccepted
            flags = []
            WireEncoding.appendUInt32(connID, to: &plaintext)
            WireEncoding.appendUInt64(received, to: &plaintext)
        case .reset(_, _, let connID):
            kind = .helloReset
            flags = []
            WireEncoding.appendUInt32(connID, to: &plaintext)
        }

        // AAD (20 bytes): version, kind, transport, flags, sessionID[16]
        var aad = Data(capacity: 20)
        aad.append(contentsOf: [WireVersion.current, kind.rawValue, transport.rawValue, flags.rawValue])
        WireEncoding.appendUUID(session, to: &aad)

        let nonce = AES.GCM.Nonce()
        let key = keys[transport.path]!
        let sealed = try! AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)

        var frame = Data(capacity: 20 + 12 + sealed.ciphertext.count + 16)
        frame.append(aad)
        frame.append(contentsOf: nonce)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    func open(_ frame: Data, expectedPath: PathID? = nil) -> ControlMessage? {
        // Minimum: 20 (AAD) + 12 (nonce) + 4 (min body) + 16 (tag) = 52 bytes
        guard frame.count >= 52 else { return nil }
        let base = frame.startIndex
        guard frame[base] == WireVersion.current,
              let kind = ControlKind(rawValue: frame[base + 1]),
              let transport = TransportKind(rawValue: frame[base + 2]),
              let session = WireEncoding.readUUID(frame, at: 4) else {
            return nil
        }
        if let expectedPath, transport.path != expectedPath { return nil }
        let flags = ControlFlags(rawValue: frame[base + 3])
        let aad = frame[base..<(base + 20)]
        let nonceSlice = frame[(base + 20)..<(base + 32)]
        let tagStart = frame.endIndex - 16
        let ciphertext = frame[(base + 32)..<tagStart]
        let tag = frame[tagStart..<frame.endIndex]

        guard let nonce = try? AES.GCM.Nonce(data: nonceSlice),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let plain = try? AES.GCM.open(box, using: keys[transport.path]!, authenticating: aad) else {
            return nil
        }

        switch kind {
        case .helloRequest:
            guard plain.count == 24, let received = WireEncoding.readUInt64(plain, at: 16) else { return nil }
            let salt = Data(plain.prefix(16))
            return .request(isResume: flags.contains(.resume), transport: transport, session: session, clientSalt: salt, received: received)
        case .helloChallenge:
            guard plain.count == 32 else { return nil }
            let salt = Data(plain.prefix(16))
            let serverNonce = Data(plain.suffix(16))
            return .challenge(transport: transport, session: session, clientSalt: salt, serverNonce: serverNonce)
        case .helloConfirm:
            guard plain.count == 28,
                  let connID = WireEncoding.readUInt32(plain, at: 16),
                  let received = WireEncoding.readUInt64(plain, at: 20) else { return nil }
            let serverNonce = Data(plain.prefix(16))
            return .confirm(isResume: flags.contains(.resume), transport: transport, session: session, serverNonce: serverNonce, connID: connID, received: received)
        case .helloAccepted:
            guard plain.count == 12,
                  let connID = WireEncoding.readUInt32(plain, at: 0),
                  let received = WireEncoding.readUInt64(plain, at: 4) else { return nil }
            return .accepted(transport: transport, session: session, connID: connID, received: received)
        case .helloReset:
            guard plain.count == 4, let connID = WireEncoding.readUInt32(plain, at: 0) else { return nil }
            return .reset(transport: transport, session: session, connID: connID)
        }
    }
}

/// Per-session directional AEAD cipher suite (hardware-accelerated AES-256-GCM).
/// Each (transport, direction) pair gets a distinct HKDF subkey; implicit 12-byte
/// nonces are constructed from `(connID: UInt32 || pktSeq: UInt64)`.
struct SessionCrypto {
    let sessionTag: UInt32
    private let laneKeys: [UInt16: SymmetricKey]

    init(masterKey: Data, session: UUID, clientSalt: Data, serverNonce: Data) {
        precondition(clientSalt.count == 16 && serverNonce.count == 16)
        let ikm = SymmetricKey(data: masterKey)
        var salt = Data(capacity: 48)
        WireEncoding.appendUUID(session, to: &salt)
        salt.append(clientSalt)
        salt.append(serverNonce)

        let sessionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("DeskflowDual/2/Session".utf8),
            outputByteCount: 32
        )
        let tagKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: sessionKey,
            salt: Data(),
            info: Data("DeskflowDual/2/Tag".utf8),
            outputByteCount: 4
        )
        self.sessionTag = tagKey.withUnsafeBytes { raw in
            WireEncoding.readUInt32(Data(raw), at: 0)!
        }

        var keys: [UInt16: SymmetricKey] = [:]
        for transport in TransportKind.allCases {
            for dir in [Direction.serverToClient, Direction.clientToServer] {
                let id = Self.keyID(transport, dir)
                keys[id] = HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: sessionKey,
                    salt: Data(),
                    info: Data("DeskflowDual/2/Lane/\(transport.rawValue)/\(dir.rawValue)".utf8),
                    outputByteCount: 32
                )
            }
        }
        self.laneKeys = keys
    }

    private static func keyID(_ transport: TransportKind, _ direction: Direction) -> UInt16 {
        (UInt16(transport.rawValue) << 8) | UInt16(direction.rawValue)
    }

    private static func makeNonce(connID: UInt32, pktSeq: UInt64) -> AES.GCM.Nonce {
        var bytes = Data(capacity: 12)
        WireEncoding.appendUInt32(connID, to: &bytes)
        WireEncoding.appendUInt64(pktSeq, to: &bytes)
        return try! AES.GCM.Nonce(data: bytes)
    }

    func seal(transport: TransportKind, direction: Direction, connID: UInt32, pktSeq: UInt64,
              flags: DataFlags = [], body: DataPayload) -> Data {
        let kind: DataKind
        var plaintext: Data
        switch body {
        case .data(let offset, let peerAck, let payload):
            kind = .data
            plaintext = Data(capacity: 16 + payload.count)
            WireEncoding.appendUInt64(offset, to: &plaintext)
            WireEncoding.appendUInt64(peerAck, to: &plaintext)
            plaintext.append(payload)
        case .ack(let peerAck, let echoTs):
            kind = .ack
            plaintext = Data(capacity: 16)
            WireEncoding.appendUInt64(peerAck, to: &plaintext)
            WireEncoding.appendUInt64(echoTs, to: &plaintext)
        case .ping(let peerAck, let pingTs):
            kind = .ping
            plaintext = Data(capacity: 16)
            WireEncoding.appendUInt64(peerAck, to: &plaintext)
            WireEncoding.appendUInt64(pingTs, to: &plaintext)
        case .fin(let eofOffset, let peerAck):
            kind = .fin
            plaintext = Data(capacity: 16)
            WireEncoding.appendUInt64(eofOffset, to: &plaintext)
            WireEncoding.appendUInt64(peerAck, to: &plaintext)
        }

        // AAD (20 bytes): version, kind, transport, flags, sessionTag[4], connID[4], pktSeq[8]
        var aad = Data(capacity: 20)
        aad.append(contentsOf: [WireVersion.current, kind.rawValue, transport.rawValue, flags.rawValue])
        WireEncoding.appendUInt32(sessionTag, to: &aad)
        WireEncoding.appendUInt32(connID, to: &aad)
        WireEncoding.appendUInt64(pktSeq, to: &aad)

        let nonce = Self.makeNonce(connID: connID, pktSeq: pktSeq)
        let key = laneKeys[Self.keyID(transport, direction)]!
        let sealed = try! AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)

        var frame = Data(capacity: 20 + sealed.ciphertext.count + 16)
        frame.append(aad)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    func open(_ frame: Data, expectedTransport: TransportKind, expectedDirection: Direction) -> DecodedDataFrame? {
        // Minimum: 20 (AAD) + 16 (min plaintext body) + 16 (tag) = 52 bytes
        guard frame.count >= 52 else { return nil }
        let base = frame.startIndex
        guard frame[base] == WireVersion.current,
              let kind = DataKind(rawValue: frame[base + 1]),
              let transport = TransportKind(rawValue: frame[base + 2]),
              transport == expectedTransport,
              let tag = WireEncoding.readUInt32(frame, at: 4),
              tag == sessionTag,
              let connID = WireEncoding.readUInt32(frame, at: 8),
              let pktSeq = WireEncoding.readUInt64(frame, at: 12),
              pktSeq > 0 else {
            return nil
        }

        let flags = DataFlags(rawValue: frame[base + 3])
        let aad = frame[base..<(base + 20)]
        let tagStart = frame.endIndex - 16
        let ciphertext = frame[(base + 20)..<tagStart]
        let gcmTag = frame[tagStart..<frame.endIndex]
        let nonce = Self.makeNonce(connID: connID, pktSeq: pktSeq)

        guard let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: gcmTag),
              let plain = try? AES.GCM.open(box, using: laneKeys[Self.keyID(transport, expectedDirection)]!, authenticating: aad) else {
            return nil
        }

        switch kind {
        case .data:
            guard plain.count >= 16,
                  let offset = WireEncoding.readUInt64(plain, at: 0),
                  let peerAck = WireEncoding.readUInt64(plain, at: 8) else { return nil }
            let payload = Data(plain.dropFirst(16))
            return DecodedDataFrame(transport: transport, flags: flags, connID: connID, pktSeq: pktSeq,
                                    body: .data(offset: offset, peerAck: peerAck, payload: payload))
        case .ack:
            guard plain.count == 16,
                  let peerAck = WireEncoding.readUInt64(plain, at: 0),
                  let echoTs = WireEncoding.readUInt64(plain, at: 8) else { return nil }
            return DecodedDataFrame(transport: transport, flags: flags, connID: connID, pktSeq: pktSeq,
                                    body: .ack(peerAck: peerAck, echoTs: echoTs))
        case .ping:
            guard plain.count == 16,
                  let peerAck = WireEncoding.readUInt64(plain, at: 0),
                  let pingTs = WireEncoding.readUInt64(plain, at: 8) else { return nil }
            return DecodedDataFrame(transport: transport, flags: flags, connID: connID, pktSeq: pktSeq,
                                    body: .ping(peerAck: peerAck, pingTs: pingTs))
        case .fin:
            guard plain.count == 16,
                  let eofOffset = WireEncoding.readUInt64(plain, at: 0),
                  let peerAck = WireEncoding.readUInt64(plain, at: 8) else { return nil }
            return DecodedDataFrame(transport: transport, flags: flags, connID: connID, pktSeq: pktSeq,
                                    body: .fin(eofOffset: eofOffset, peerAck: peerAck))
        }
    }

    static func peekKind(_ frame: Data) -> UInt8? {
        guard frame.count >= 2, frame[frame.startIndex] == WireVersion.current else { return nil }
        return frame[frame.startIndex + 1]
    }
}
