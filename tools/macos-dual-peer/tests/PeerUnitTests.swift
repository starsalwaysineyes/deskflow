// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

@main
struct PeerUnitTests {
    static func main() {
        testMessageRoundTrip()
        testCryptoAndEphemeralSession()
        testBidirectionalPeerlessStateMachine()
        testMidDragGuardAndStuckInputRelease()
        testDynamicLayoutSwapAndVerticalEdges()
        print("All hardened DeskflowPeer protocol, ephemeral crypto, bidirectional state machine, dynamic layout, and HID safety tests passed.")
    }

    static func testMessageRoundTrip() {
        let s1 = PeerCrypto.randomSalt16()
        let s2 = PeerCrypto.randomSalt16()
        let msgs: [PeerMessage] = [
            .hello(senderSalt: s1, echoedPeerSalt: s2, screenW: 1512, screenH: 982, currentEpoch: 7, pingTs: 999_123),
            .mouseMove(epoch: 3, moveSeq: 42, normX: 32768, normY: 16384, buttonsMask: 1, flags: 0x0010_0000),
            .scroll(epoch: 3, scrollSeq: 99, isContinuous: true, deltaX: -12, deltaY: 34, scrollPhase: 4, momentumPhase: 2, flags: 0),
            .reliable(eventSeq: 1, ackEventSeq: 0, event: .enter(epoch: 1, normY: 20000)),
            .reliable(eventSeq: 2, ackEventSeq: 1, event: .leave(epoch: 1, normY: 25000)),
            .reliable(eventSeq: 3, ackEventSeq: 2, event: .reclaim(epoch: 2)),
            .reliable(eventSeq: 4, ackEventSeq: 3, event: .mouseButton(epoch: 2, button: .right, isDown: true, clickCount: 2, normX: 1000, normY: 2000, flags: 0x20000)),
            .reliable(eventSeq: 5, ackEventSeq: 4, event: .key(epoch: 2, keyCode: 36, isDown: true, isRepeat: true, flags: 0x100000)),
            .reliable(eventSeq: 6, ackEventSeq: 5, event: .flagsChanged(epoch: 2, keyCode: 56, flags: 0x20000)),
            .reliable(eventSeq: 7, ackEventSeq: 6, event: .setLayout(peerEdge: .top, layoutVersion: 1_797_906_901_000)),
            .ack(ackEventSeq: 10, lastMoveSeq: 55, echoPingTs: 123456),
        ]
        for m in msgs {
            let encoded = MessageCodec.encode(m)
            let decoded = MessageCodec.decode(kind: m.kind, body: encoded)
            precondition(decoded == m, "Round-trip failed for \(m)")
        }
    }

    static func testCryptoAndEphemeralSession() {
        let k1 = Data((0..<32).map { UInt8($0 + 1) })
        let k2 = Data((0..<32).map { UInt8($0 + 99) })
        let c1 = PeerCrypto(masterKey: k1)
        let c2 = PeerCrypto(masterKey: k2)

        let leftSalt = PeerCrypto.randomSalt16()
        let rightSalt = PeerCrypto.randomSalt16()
        let otherRightSalt = PeerCrypto.randomSalt16()

        // Hello round-trip + tamper + wrong key
        let hMsg = PeerMessage.hello(senderSalt: leftSalt, echoedPeerSalt: rightSalt,
                                     screenW: 1512, screenH: 982, currentEpoch: 1, pingTs: 42)
        let hFrame = c1.sealHello(hMsg, senderSide: .left, lane: .wifi, helloSeq: 1)
        let hOpen = c1.openHello(hFrame, expectedSender: .left, expectedLane: .wifi)
        precondition(hOpen?.message == hMsg && hOpen?.helloSeq == 1)
        precondition(c2.openHello(hFrame, expectedSender: .left, expectedLane: .wifi) == nil)
        var badHello = hFrame
        badHello[0] ^= 1
        precondition(c1.openHello(badHello, expectedSender: .left, expectedLane: .wifi) == nil)

        // Ephemeral session cipher bound to (leftSalt, rightSalt)
        let sc1 = c1.makeSessionCipher(leftSalt: leftSalt, rightSalt: rightSalt)
        let scOtherBoot = c1.makeSessionCipher(leftSalt: leftSalt, rightSalt: otherRightSalt)
        let scWrongKey = c2.makeSessionCipher(leftSalt: leftSalt, rightSalt: rightSalt)

        let msg = PeerMessage.mouseMove(epoch: 5, moveSeq: 100, normX: 12345, normY: 54321, buttonsMask: 1, flags: 0)
        let frame = sc1.seal(msg, senderSide: .left, lane: .wifi, pktSeq: 7)!
        precondition(frame.count == 16 + 29 + 16) // 61 bytes total

        let opened = sc1.open(frame, expectedSender: .left, expectedLane: .wifi)
        precondition(opened?.message == msg && opened?.pktSeq == 7)

        // Different boot salt, wrong key, wrong side, wrong lane all rejected!
        precondition(scOtherBoot.open(frame, expectedSender: .left, expectedLane: .wifi) == nil)
        precondition(scWrongKey.open(frame, expectedSender: .left, expectedLane: .wifi) == nil)
        precondition(sc1.open(frame, expectedSender: .right, expectedLane: .wifi) == nil)
        precondition(sc1.open(frame, expectedSender: .left, expectedLane: .bluetooth) == nil)

        for idx in [0, 1, 2, 3, 4, 8, 15, 16, frame.count - 1] {
            var bad = frame
            bad[idx] ^= 0x01
            precondition(sc1.open(bad, expectedSender: .left, expectedLane: .wifi) == nil)
        }
    }

    static func testBidirectionalPeerlessStateMachine() {
        let left = PeerController(side: .left,
                                  localScreen: ScreenBounds(originX: 0, originY: 0, width: 1512, height: 982),
                                  peerScreen: ScreenBounds(originX: 0, originY: 0, width: 1728, height: 1117))
        let right = PeerController(side: .right,
                                   localScreen: ScreenBounds(originX: 0, originY: 0, width: 1728, height: 1117),
                                   peerScreen: ScreenBounds(originX: 0, originY: 0, width: 1512, height: 982))
        left.updatePeerConnected(true)
        right.updatePeerConnected(true)

        var leftActions: [HostAction] = []
        var rightActions: [HostAction] = []
        var leftSent: [NetSend] = []
        var rightSent: [NetSend] = []

        left.onHostAction = { leftActions.append($0) }
        right.onHostAction = { rightActions.append($0) }
        left.onNetSend = { leftSent.append($0) }
        right.onNetSend = { rightSent.append($0) }

        var t: UInt64 = 1_000_000_000

        // 1. Left sweeps across RIGHT edge -> enters Right!
        let suppressed = left.handleLocalMouseMove(localX: 1511.5, localY: 491, deltaX: 5, deltaY: 0, flags: 0, nowNs: t)
        precondition(suppressed && left.state == .controllingRemote)
        precondition(leftActions.contains(.captureLocalCursor(hide: true)))
        guard case .reliable(_, let enterMsg) = leftSent.removeFirst() else { preconditionFailure("Expected enter") }

        // Deliver enter TWICE (Wi-Fi + BLE) -> exact-once!
        right.handleRemoteMessage(enterMsg, lane: .wifi)
        right.handleRemoteMessage(enterMsg, lane: .bluetooth)
        precondition(right.state == .controlledByRemote)
        precondition(right.reliableApplied == 1 && right.reliableDroppedDup == 1)

        // 2. Latest-mouse-wins: BLE delivers #3 before Wi-Fi delivers stale #1 & #2 -> NO snap-back!
        t += 100_000_000
        leftSent.removeAll()
        rightActions.removeAll()
        _ = left.handleLocalMouseMove(localX: 0, localY: 0, deltaX: 10, deltaY: 2, flags: 0, nowNs: t)
        _ = left.handleLocalMouseMove(localX: 0, localY: 0, deltaX: 10, deltaY: 2, flags: 0, nowNs: t + 8_000_000)
        _ = left.handleLocalMouseMove(localX: 0, localY: 0, deltaX: 10, deltaY: 2, flags: 0, nowNs: t + 16_000_000)
        let moves = leftSent.compactMap { intent -> PeerMessage? in
            if case .mouseMove(let m) = intent { return m } else { return nil }
        }
        precondition(moves.count == 3)
        right.handleRemoteMessage(moves[2], lane: .bluetooth)
        right.handleRemoteMessage(moves[0], lane: .wifi)
        right.handleRemoteMessage(moves[1], lane: .wifi)
        precondition(right.movesApplied == 1 && right.movesDroppedStale == 2)

        // 3. Momentum inertia scroll on Right MUST NOT falsely reclaim!
        _ = right.handleLocalScroll(isContinuous: true, deltaX: 0, deltaY: 10, scrollPhase: 0, momentumPhase: 2, flags: 0)
        precondition(right.state == .controlledByRemote)

        // 4. Physical trackpad move on Right (>= 3px) -> instant reclaim!
        rightSent.removeAll()
        leftActions.removeAll()
        let rightSuppress = right.handleLocalMouseMove(localX: 500, localY: 500, deltaX: 4, deltaY: 0, flags: 0, nowNs: t + 30_000_000)
        precondition(!rightSuppress && right.state == .local && right.physicalReclaims == 1)
        guard case .reliable(_, let reclaimMsg) = rightSent.removeFirst() else { preconditionFailure("Expected reclaim") }
        left.handleRemoteMessage(reclaimMsg, lane: .wifi)
        precondition(left.state == .local)

        // 5. Bidirectional reversal: Right crosses LEFT edge -> enters Left!
        rightSent.removeAll()
        leftActions.removeAll()
        let rightEnterSuppress = right.handleLocalMouseMove(localX: 0.5, localY: 558, deltaX: -6, deltaY: 0, flags: 0, nowNs: t + 200_000_000)
        precondition(rightEnterSuppress && right.state == .controllingRemote)
        guard case .reliable(_, let reverseEnter) = rightSent.removeFirst() else { preconditionFailure("Expected reverse enter") }
        left.handleRemoteMessage(reverseEnter, lane: .bluetooth)
        precondition(left.state == .controlledByRemote)

        // 6. Symmetric session reset (peer reboot) resets BOTH inbound & outbound sequences to 1!
        left.resetForNewSession()
        right.resetForNewSession()
        precondition(left.state == .local && right.state == .local)
        leftSent.removeAll()
        _ = left.handleLocalMouseMove(localX: 1511.5, localY: 491, deltaX: 5, deltaY: 0, flags: 0, nowNs: t + 400_000_000)
        guard case .reliable(let seqAfterReset, _) = leftSent.first else { preconditionFailure("Expected seq 1") }
        precondition(seqAfterReset == 1)
    }

    static func testMidDragGuardAndStuckInputRelease() {
        let left = PeerController(side: .left)
        left.updatePeerConnected(true)
        // Holding local left mouse button while hitting edge MUST NOT cross mid-drag!
        _ = left.handleLocalMouseButton(button: .left, isDown: true, clickCount: 1, flags: 0)
        let crossedMidDrag = left.handleLocalMouseMove(localX: 1511.5, localY: 491, deltaX: 5, deltaY: 0, flags: 0, nowNs: 1_000_000_000)
        precondition(!crossedMidDrag && left.state == .local)
        _ = left.handleLocalMouseButton(button: .left, isDown: false, clickCount: 1, flags: 0)

        let right = PeerController(side: .right)
        right.updatePeerConnected(true)
        var actions: [HostAction] = []
        var sent: [NetSend] = []
        right.onHostAction = { actions.append($0) }
        right.onNetSend = { sent.append($0) }

        right.handleRemoteMessage(.reliable(eventSeq: 1, ackEventSeq: 0, event: .enter(epoch: 1, normY: 32768)), lane: .wifi)
        right.handleRemoteMessage(.reliable(eventSeq: 2, ackEventSeq: 0, event: .flagsChanged(epoch: 1, keyCode: 56, flags: 0x20000)), lane: .wifi)
        right.handleRemoteMessage(.reliable(eventSeq: 3, ackEventSeq: 0, event: .mouseButton(epoch: 1, button: .left, isDown: true, clickCount: 1, normX: 1000, normY: 1000, flags: 0x20000)), lane: .wifi)
        right.handleRemoteMessage(.reliable(eventSeq: 4, ackEventSeq: 0, event: .key(epoch: 1, keyCode: 0, isDown: true, isRepeat: false, flags: 0x20000)), lane: .wifi)

        // Emergency release MUST release held button, key, real modifier keyCode 56 (NOT keyCode 0!), and notify peer!
        actions.removeAll()
        sent.removeAll()
        right.emergencyRelease()
        precondition(right.state == .local)
        precondition(actions.contains { if case .injectMouseButton(.left, false, _, _, _, 0) = $0 { return true } else { return false } })
        precondition(actions.contains { if case .injectKey(0, false, false, 0) = $0 { return true } else { return false } })
        precondition(actions.contains { if case .injectFlags(56, 0) = $0 { return true } else { return false } })
        precondition(!actions.contains { if case .injectFlags(0, _) = $0 { return true } else { return false } })
        precondition(sent.contains { if case .reliable(_, .reliable(_, _, .reclaim)) = $0 { return true } else { return false } })
    }

    static func testDynamicLayoutSwapAndVerticalEdges() {
        let a = PeerController(side: .left,
                               localScreen: ScreenBounds(originX: 0, originY: 0, width: 1800, height: 1169),
                               peerScreen: ScreenBounds(originX: 0, originY: 0, width: 2056, height: 1329))
        let b = PeerController(side: .right,
                               localScreen: ScreenBounds(originX: 0, originY: 0, width: 2056, height: 1329),
                               peerScreen: ScreenBounds(originX: 0, originY: 0, width: 1800, height: 1169))
        a.updatePeerConnected(true)
        b.updatePeerConnected(true)
        precondition(a.peerEdge == .right && b.peerEdge == .left)

        var aSent: [NetSend] = []
        var bSent: [NetSend] = []
        a.onNetSend = { aSent.append($0) }
        b.onNetSend = { bSent.append($0) }

        // 1. User swaps physical Mac positions on A: A now has peer on LEFT -> B auto-syncs to RIGHT!
        a.swapRelativePosition()
        precondition(a.peerEdge == .left)
        guard case .reliable(_, let swapMsg) = aSent.removeLast() else { preconditionFailure("Expected setLayout") }
        b.handleRemoteMessage(swapMsg, lane: .wifi)
        precondition(b.peerEdge == .right && b.layoutVersion == a.layoutVersion)

        // Now A crosses its LEFT edge (minX) to control B, and B enters from its RIGHT edge!
        let t: UInt64 = 5_000_000_000
        aSent.removeAll()
        let crossedLeft = a.handleLocalMouseMove(localX: 0.5, localY: 500, deltaX: -5, deltaY: 0, flags: 0, nowNs: t)
        precondition(crossedLeft && a.state == .controllingRemote)
        guard case .reliable(_, let enterMsg) = aSent.removeFirst() else { preconditionFailure("Expected enter") }
        var bActions: [HostAction] = []
        b.onHostAction = { bActions.append($0) }
        b.handleRemoteMessage(enterMsg, lane: .bluetooth)
        precondition(b.state == .controlledByRemote)
        // B's peer is on B's RIGHT, so remote cursor MUST enter near B.maxX (2056 - 5 = 2051)!
        precondition(bActions.contains {
            if case .injectMouseMove(let x, _, _, _) = $0 { return x > 2040 } else { return false }
        })

        // 2. Vertical layout: B puts A on TOP -> A auto-syncs to BOTTOM (releasing active control cleanly)!
        bSent.removeAll()
        b.setLocalPeerEdge(.top, broadcast: true)
        precondition(b.state == .local && b.peerEdge == .top)
        for intent in bSent {
            if case .reliable(_, let m) = intent { a.handleRemoteMessage(m, lane: .wifi) }
        }
        precondition(a.state == .local && a.peerEdge == .bottom)

        // A crosses its BOTTOM edge (maxY) -> enters B from B's TOP edge (minY)!
        aSent.removeAll()
        let crossedBottom = a.handleLocalMouseMove(localX: 900, localY: 1168.5, deltaX: 0, deltaY: 5, flags: 0, nowNs: t + 200_000_000)
        precondition(crossedBottom && a.state == .controllingRemote)
        guard case .reliable(_, let enterTopMsg) = aSent.removeFirst() else { preconditionFailure("Expected top enter") }
        bActions.removeAll()
        b.handleRemoteMessage(enterTopMsg, lane: .wifi)
        precondition(b.state == .controlledByRemote)
        precondition(bActions.contains {
            if case .injectMouseMove(_, let y, _, _) = $0 { return y < 20 } else { return false }
        })
    }
}
