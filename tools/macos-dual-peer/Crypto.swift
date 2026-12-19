// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import CryptoKit
import Foundation
import Security

/// Hardware-accelerated AES-256-GCM symmetric peer cipher with two key domains:
/// 1. `Hello` frames use random 96-bit GCM nonces under master-derived handshake keys.
/// 2. Session frames (mouse/scroll/reliable/ack) use ephemeral per-boot-pair HKDF-SHA256
///    subkeys bound to `(leftBootSalt || rightBootSalt)` (256 bits of fresh entropy per pair!),
///    eliminating static-key nonce reuse and cross-restart replay attacks completely.
struct PeerCrypto {
    private let masterKey: Data
    private let helloKeys: [UInt16: SymmetricKey]

    init(masterKey: Data) {
        self.masterKey = masterKey
        let ikm = SymmetricKey(data: masterKey)
        let salt = Data("DeskflowPeer/1/Hello".utf8)
        var map: [UInt16: SymmetricKey] = [:]
        for side in [PeerSide.left, PeerSide.right] {
            for lane in [Lane.wifi, Lane.bluetooth] {
                map[Self.keyID(side, lane)] = HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: ikm,
                    salt: salt,
                    info: Data("hello/\(side.rawValue)/\(lane.rawValue)".utf8),
                    outputByteCount: 32
                )
            }
        }
        self.helloKeys = map
    }

    static func randomSalt16() -> Data {
        var bytes = Data(count: 16)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return bytes
    }

    static let zeroSalt16 = Data(repeating: 0, count: 16)

    private static func keyID(_ sender: PeerSide, _ lane: Lane) -> UInt16 {
        (UInt16(sender.rawValue) << 8) | UInt16(lane.rawValue)
    }

    /// Derive ephemeral directional session cipher bound to BOTH peers' fresh 128-bit boot salts.
    func makeSessionCipher(leftSalt: Data, rightSalt: Data) -> PeerSessionCipher {
        PeerSessionCipher(masterKey: masterKey, leftSalt: leftSalt, rightSalt: rightSalt)
    }

    struct OpenedHello: Equatable {
        let senderSide: PeerSide
        let lane: Lane
        let helloSeq: UInt64
        let message: PeerMessage
    }

    /// Seal a `.hello` control packet with a fresh 96-bit random GCM nonce.
    func sealHello(_ message: PeerMessage, senderSide: PeerSide, lane: Lane, helloSeq: UInt64) -> Data {
        precondition(message.kind == .hello && helloSeq > 0)
        // AAD (12 bytes): version(1), kind(1), senderSide(1), lane(1), helloSeq(8)
        var aad = Data(capacity: 12)
        aad.append(contentsOf: [PeerWireVersion.current, PacketKind.hello.rawValue, senderSide.rawValue, lane.rawValue])
        Bin.putU64(helloSeq, into: &aad)

        let body = MessageCodec.encode(message)
        let nonce = AES.GCM.Nonce()
        let key = helloKeys[Self.keyID(senderSide, lane)]!
        let sealed = try! AES.GCM.seal(body, using: key, nonce: nonce, authenticating: aad)

        var frame = Data(capacity: 12 + 12 + sealed.ciphertext.count + 16)
        frame.append(aad)
        frame.append(contentsOf: nonce)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    func openHello(_ frame: Data, expectedSender: PeerSide, expectedLane: Lane) -> OpenedHello? {
        // 12 (AAD) + 12 (nonce) + 52 (hello body) + 16 (tag) = 92 bytes
        guard frame.count == 92 else { return nil }
        let base = frame.startIndex
        guard frame[base] == PeerWireVersion.current,
              frame[base + 1] == PacketKind.hello.rawValue,
              let sender = PeerSide(rawValue: frame[base + 2]), sender == expectedSender,
              let lane = Lane(rawValue: frame[base + 3]), lane == expectedLane,
              let seq = Bin.getU64(frame, at: 4), seq > 0 else {
            return nil
        }

        let aad = frame[base..<(base + 12)]
        let nonceSlice = frame[(base + 12)..<(base + 24)]
        let tagStart = frame.endIndex - 16
        let ciphertext = frame[(base + 24)..<tagStart]
        let tag = frame[tagStart..<frame.endIndex]

        guard let nonce = try? AES.GCM.Nonce(data: nonceSlice),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let plain = try? AES.GCM.open(box, using: helloKeys[Self.keyID(sender, lane)]!, authenticating: aad),
              let msg = MessageCodec.decode(kind: .hello, body: plain) else {
            return nil
        }
        return OpenedHello(senderSide: sender, lane: lane, helloSeq: seq, message: msg)
    }

    static func peekKind(_ frame: Data) -> PacketKind? {
        guard frame.count >= 2, frame[frame.startIndex] == PeerWireVersion.current else { return nil }
        return PacketKind(rawValue: frame[frame.startIndex + 1])
    }
}

/// Ephemeral per-boot-pair AES-256-GCM session cipher.
/// Nonce = `[0,0,0,0 || pktSeq(8B)]` (guaranteed unique for 2^64 packets under the ephemeral key).
/// Total fixed wire overhead: 16B AAD + 16B GCM tag = 32 bytes.
struct PeerSessionCipher {
    let sessionTag: UInt32
    private let keys: [UInt16: SymmetricKey]

    init(masterKey: Data, leftSalt: Data, rightSalt: Data) {
        precondition(leftSalt.count == 16 && rightSalt.count == 16)
        let ikm = SymmetricKey(data: masterKey)
        var salt = Data(capacity: 32)
        salt.append(leftSalt)
        salt.append(rightSalt)

        let sessionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("DeskflowPeer/1/Session".utf8),
            outputByteCount: 32
        )
        let tagKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: sessionKey,
            salt: Data(),
            info: Data("DeskflowPeer/1/Tag".utf8),
            outputByteCount: 4
        )
        self.sessionTag = tagKey.withUnsafeBytes { Bin.getU32(Data($0), at: 0)! }

        var map: [UInt16: SymmetricKey] = [:]
        for side in [PeerSide.left, PeerSide.right] {
            for lane in [Lane.wifi, Lane.bluetooth] {
                map[Self.keyID(side, lane)] = HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: sessionKey,
                    salt: Data(),
                    info: Data("lane/\(side.rawValue)/\(lane.rawValue)".utf8),
                    outputByteCount: 32
                )
            }
        }
        self.keys = map
    }

    private static func keyID(_ sender: PeerSide, _ lane: Lane) -> UInt16 {
        (UInt16(sender.rawValue) << 8) | UInt16(lane.rawValue)
    }

    private static func makeNonce(pktSeq: UInt64) -> AES.GCM.Nonce {
        var bytes = Data(capacity: 12)
        Bin.putU32(0, into: &bytes)
        Bin.putU64(pktSeq, into: &bytes)
        return try! AES.GCM.Nonce(data: bytes)
    }

    struct OpenedPacket: Equatable {
        let senderSide: PeerSide
        let lane: Lane
        let pktSeq: UInt64
        let message: PeerMessage
    }

    func seal(_ message: PeerMessage, senderSide: PeerSide, lane: Lane, pktSeq: UInt64) -> Data? {
        guard message.kind != .hello, pktSeq > 0 else { return nil }
        // AAD (16 bytes): version(1), kind(1), senderSide(1), lane(1), sessionTag(4), pktSeq(8)
        var aad = Data(capacity: 16)
        aad.append(contentsOf: [PeerWireVersion.current, message.kind.rawValue, senderSide.rawValue, lane.rawValue])
        Bin.putU32(sessionTag, into: &aad)
        Bin.putU64(pktSeq, into: &aad)

        let body = MessageCodec.encode(message)
        let nonce = Self.makeNonce(pktSeq: pktSeq)
        let key = keys[Self.keyID(senderSide, lane)]!
        let sealed = try! AES.GCM.seal(body, using: key, nonce: nonce, authenticating: aad)

        var frame = Data(capacity: 16 + sealed.ciphertext.count + 16)
        frame.append(aad)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    func open(_ frame: Data, expectedSender: PeerSide, expectedLane: Lane) -> OpenedPacket? {
        guard frame.count >= 33 else { return nil }
        let base = frame.startIndex
        guard frame[base] == PeerWireVersion.current,
              let kind = PacketKind(rawValue: frame[base + 1]), kind != .hello,
              let sender = PeerSide(rawValue: frame[base + 2]), sender == expectedSender,
              let lane = Lane(rawValue: frame[base + 3]), lane == expectedLane,
              let tag = Bin.getU32(frame, at: 4), tag == sessionTag,
              let pktSeq = Bin.getU64(frame, at: 8), pktSeq > 0 else {
            return nil
        }

        let aad = frame[base..<(base + 16)]
        let tagStart = frame.endIndex - 16
        let ciphertext = frame[(base + 16)..<tagStart]
        let gcmTag = frame[tagStart..<frame.endIndex]
        let nonce = Self.makeNonce(pktSeq: pktSeq)

        guard let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: gcmTag),
              let plain = try? AES.GCM.open(box, using: keys[Self.keyID(sender, lane)]!, authenticating: aad),
              let msg = MessageCodec.decode(kind: kind, body: plain) else {
            return nil
        }
        return OpenedPacket(senderSide: sender, lane: lane, pktSeq: pktSeq, message: msg)
    }
}
