// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

@main
struct WindowTests {
    static func main() {
        testReceiveWindowOrderedAndOOO()
        testSendWindow()
        testReplayAndSequence()
        testFrameBuffer()
        testCryptoAndTampering()
        testLatencyStats()
        print("All v2 window, OOO reassembly, replay, framing, crypto, and latency stats tests passed.")
    }

    static func testReceiveWindowOrderedAndOOO() {
        let source = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0) })

        // 1. Overlapping splits & coalescing (v1 invariant)
        var received = ReceiveWindow()
        var output = Data()
        var totalUnseen = 0
        for (start, end) in [(0, 12), (0, 4), (4, 15), (12, 29), (15, 29), (29, 40_000), (29, 39_999)] {
            let res = received.accept(source[start..<end], at: UInt64(start))!
            output.append(res.deliverable)
            totalUnseen += res.unseenCount
        }
        precondition(output == source)
        precondition(totalUnseen == source.count)
        precondition(received.next == UInt64(source.count))
        precondition(received.bufferedSegmentCount == 0)

        // 2. Out-of-order cross-path packet-level racing
        var ooo = ReceiveWindow()
        var out2 = Data()
        var wifiFirst = 0
        var bleFirst = 0

        // Wi-Fi delivers [100..<200] and [300..<400] before [0..<100] arrives!
        let r1 = ooo.accept(source[100..<200], at: 100)!
        precondition(r1.deliverable.isEmpty && r1.unseenCount == 100 && r1.duplicateCount == 0 && r1.bufferedFuture)
        wifiFirst += r1.unseenCount

        let r2 = ooo.accept(source[300..<400], at: 300)!
        precondition(r2.deliverable.isEmpty && r2.unseenCount == 100 && r2.bufferedFuture)
        wifiFirst += r2.unseenCount
        precondition(ooo.bufferedSegmentCount == 2)

        // Wi-Fi FEC tail packet overlaps delivered/gap/buffered: [50..<350]
        let r3 = ooo.accept(source[50..<350], at: 50)!
        // Unseen within [50..<350]: [50..<100] (50) + [200..<300] (100) = 150!
        // Duplicate within [50..<350]: [100..<200] (100) + [300..<350] (50) = 150!
        precondition(r3.deliverable.isEmpty && r3.unseenCount == 150 && r3.duplicateCount == 150)
        wifiFirst += r3.unseenCount
        precondition(ooo.bufferedSegmentCount == 1) // coalesced into [50..<400]!

        // Now BLE delivers [0..<60] -> should immediately release ALL [0..<400]!
        let r4 = ooo.accept(source[0..<60], at: 0)!
        precondition(r4.unseenCount == 50 && r4.duplicateCount == 10)
        precondition(r4.deliverable == source[0..<400])
        bleFirst += r4.unseenCount
        out2.append(r4.deliverable)
        precondition(out2 == source[0..<400])
        precondition(wifiFirst + bleFirst == 400)
        precondition(ooo.next == 400 && ooo.bufferedSegmentCount == 0)

        // 3. Overflow / beyond maxGap rejected without corrupting state
        precondition(ooo.accept(Data([1]), at: ooo.next + ReceiveWindow.maxGap + 1) == nil)
        precondition(ooo.accept(Data([1]), at: UInt64.max) == nil)
        precondition(ooo.next == 400)
    }

    static func testSendWindow() {
        let source = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0) })
        var history = SendWindow()
        for _ in 0..<50 { history.append(source) }
        precondition(history.end == 2_000_000)
        precondition(history.start > 0 && history.end - history.start <= UInt64(SendWindow.maxRetained))
        precondition(history.data(from: 0, limit: 10) == nil)
        precondition(history.data(from: history.end + 1, limit: 10) == nil)
        precondition(history.data(from: history.end - 111, limit: 200) == source.suffix(111))
        precondition(history.slice(from: history.end - 500, to: history.end - 100) == source[(40_000 - 500)..<(40_000 - 100)])
    }

    static func testReplayAndSequence() {
        var rw = ReplayWindow()
        precondition(!rw.accept(0))
        precondition(rw.accept(1))
        precondition(!rw.accept(1))
        precondition(rw.accept(5))
        precondition(rw.accept(3)) // out-of-order within window
        precondition(!rw.accept(3))
        precondition(rw.accept(2))
        precondition(rw.accept(4))
        precondition(rw.accept(100)) // jump > 64
        precondition(!rw.accept(36)) // too old (100 - 36 = 64)
        precondition(rw.accept(37))  // edge of window (100 - 37 = 63)
        precondition(!rw.accept(37))

        var seq = StrictSequence()
        precondition(!seq.accept(0))
        precondition(seq.accept(1))
        precondition(!seq.accept(1))
        precondition(seq.accept(2))
        precondition(!seq.accept(1))
    }

    static func testFrameBuffer() {
        let f1 = Data([1, 2, 3, 4, 5])
        let f2 = Data(repeating: 0xAB, count: 300)
        let wire = FrameBuffer.encode(f1) + FrameBuffer.encode(f2)
        var fb = FrameBuffer()
        var decoded: [Data] = []
        // Feed 1 byte at a time
        for byte in wire {
            fb.append(Data([byte]))
            while case .frame(let f) = fb.nextFrame() {
                decoded.append(f)
            }
        }
        precondition(decoded == [f1, f2])

        // Invalid 0-length frame
        var bad = FrameBuffer()
        bad.append(Data([0, 0]))
        if case .invalid = bad.nextFrame() { } else { preconditionFailure("Expected invalid 0-length frame") }
    }

    static func testCryptoAndTampering() {
        let keyA = WireEncoding.randomBytes(32)
        let keyB = WireEncoding.randomBytes(32)
        let codecA = HelloCodec(masterKey: keyA)
        let codecB = HelloCodec(masterKey: keyB)
        let sid = UUID()
        let salt = WireEncoding.randomBytes(16)
        let nonce = WireEncoding.randomBytes(16)

        let messages: [ControlMessage] = [
            .request(isResume: false, transport: .wifiUDP, session: sid, clientSalt: salt, received: 0),
            .request(isResume: true, transport: .bluetooth, session: sid, clientSalt: salt, received: 12345),
            .challenge(transport: .wifiUDP, session: sid, clientSalt: salt, serverNonce: nonce),
            .confirm(isResume: false, transport: .wifiTCP, session: sid, serverNonce: nonce, connID: 42, received: 999),
            .accepted(transport: .bluetooth, session: sid, connID: 42, received: 777),
            .reset(transport: .wifiUDP, session: sid, connID: 42),
        ]
        for msg in messages {
            let sealed = codecA.seal(msg)
            precondition(codecA.open(sealed, expectedPath: msg.transport.path) == msg)
            precondition(codecB.open(sealed, expectedPath: msg.transport.path) == nil)
            // Wrong expected path rejected
            let otherPath: PathID = msg.transport.path == .wifi ? .bluetooth : .wifi
            precondition(codecA.open(sealed, expectedPath: otherPath) == nil)
            // Single-bit flip anywhere fails AEAD verification
            for idx in [0, 1, 2, 3, 10, 20, sealed.count - 1] {
                var tampered = sealed
                tampered[idx] ^= 0x01
                precondition(codecA.open(tampered) == nil)
            }
        }

        // Session data framing + domain separation
        let scA = SessionCrypto(masterKey: keyA, session: sid, clientSalt: salt, serverNonce: nonce)
        let scB = SessionCrypto(masterKey: keyB, session: sid, clientSalt: salt, serverNonce: nonce)
        let payloads: [DataPayload] = [
            .data(offset: 1024, peerAck: 512, payload: Data("DMMV1234".utf8)),
            .ack(peerAck: 2048, echoTs: 999_999),
            .ping(peerAck: 2048, pingTs: 123_456_789),
            .fin(eofOffset: 4096, peerAck: 4096),
        ]
        var seq: UInt64 = 1
        for body in payloads {
            let frame = scA.seal(transport: .wifiUDP, direction: .serverToClient, connID: 7, pktSeq: seq, body: body)
            let opened = scA.open(frame, expectedTransport: .wifiUDP, expectedDirection: .serverToClient)
            precondition(opened?.body == body && opened?.connID == 7 && opened?.pktSeq == seq)
            // Domain separation checks
            precondition(scA.open(frame, expectedTransport: .wifiUDP, expectedDirection: .clientToServer) == nil)
            precondition(scA.open(frame, expectedTransport: .bluetooth, expectedDirection: .serverToClient) == nil)
            precondition(scB.open(frame, expectedTransport: .wifiUDP, expectedDirection: .serverToClient) == nil)
            // Header/body/tag tamper check
            for idx in [0, 1, 4, 8, 12, 20, frame.count - 1] {
                var tampered = frame
                tampered[idx] ^= 0x80
                precondition(scA.open(tampered, expectedTransport: .wifiUDP, expectedDirection: .serverToClient) == nil)
            }
            seq += 1
        }
    }

    static func testLatencyStats() {
        var st = LatencyStats()
        var t: UInt64 = 1_000_000_000
        st.recordDelivery(nowNs: t)
        for gapMs in [8, 8, 8, 9, 10, 12, 15, 20, 40, 80] {
            t += UInt64(gapMs) * 1_000_000
            st.recordDelivery(nowNs: t)
        }
        // Idle gap >= 250ms ignored
        t += 500_000_000
        st.recordDelivery(nowNs: t)
        precondition(st.count == 10)
        precondition(st.over30 == 2 && st.over50 == 1 && st.over100 == 0)
        precondition(st.percentile(0.50) == 10)
        precondition(st.percentile(0.95) == 80)
        st.recordWiFiRTT(ms: 6.0)
        st.recordWiFiRTT(ms: 8.0)
        precondition(st.hasRTT && st.wifiSRTTMs > 5.0 && st.wifiSRTTMs < 9.0)
    }
}
