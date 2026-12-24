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
        testLShapedMultiDisplayOverheadMonitorLayout()
        print("All hardened DeskflowPeer protocol, ephemeral crypto, 2D multi-display geometry, dynamic layout, and HID safety tests passed.")
    }

    static func testMessageRoundTrip() {
        let s1 = PeerCrypto.randomSalt16()
        let s2 = PeerCrypto.randomSalt16()
        let displays = [
            DisplayRect(x: 0, y: 0, width: 1800, height: 1169),
            DisplayRect(x: -760, y: -1440, width: 2560, height: 1440),
        ]
        let msgs: [PeerMessage] = [
            .hello(senderSalt: s1, echoedPeerSalt: s2, screenW: 1512, screenH: 982, currentEpoch: 7, pingTs: 999_123),
            .mouseMove(epoch: 3, moveSeq: 42, x16: toCoord16(-420.5), y16: toCoord16(-900.25), buttonsMask: 1, flags: 0x0010_0000),
            .scroll(epoch: 3, scrollSeq: 99, isContinuous: true, deltaX: -12, deltaY: 34, scrollPhase: 4, momentumPhase: 2, flags: 0),
            .reliable(eventSeq: 1, ackEventSeq: 0, event: .enter(epoch: 1, x16: toCoord16(4), y16: toCoord16(500))),
            .reliable(eventSeq: 2, ackEventSeq: 1, event: .leave(epoch: 1, x16: toCoord16(0), y16: toCoord16(500))),
            .reliable(eventSeq: 3, ackEventSeq: 2, event: .reclaim(epoch: 2)),
            .reliable(eventSeq: 4, ackEventSeq: 3, event: .mouseButton(epoch: 2, button: .right, isDown: true, clickCount: 2, x16: toCoord16(100), y16: toCoord16(-200), flags: 0x20000)),
            .reliable(eventSeq: 5, ackEventSeq: 4, event: .key(epoch: 2, keyCode: 36, isDown: true, isRepeat: true, flags: 0x100000)),
            .reliable(eventSeq: 6, ackEventSeq: 5, event: .flagsChanged(epoch: 2, keyCode: 56, flags: 0x20000)),
            .reliable(eventSeq: 7, ackEventSeq: 6, event: .setLayout(peerOffsetX: -2056, peerOffsetY: 0, allowVerticalCrossing: true, layoutVersion: 1_797_906_901_000)),
            .reliable(eventSeq: 8, ackEventSeq: 7, event: .setDisplays(displays: displays)),
            .reliable(eventSeq: 9, ackEventSeq: 8, event: .toggleInputSource(epoch: 3)),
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

        let hMsg = PeerMessage.hello(senderSalt: leftSalt, echoedPeerSalt: rightSalt,
                                     screenW: 1512, screenH: 982, currentEpoch: 1, pingTs: 42)
        let hFrame = c1.sealHello(hMsg, senderSide: .left, lane: .wifi, helloSeq: 1)
        let hOpen = c1.openHello(hFrame, expectedSender: .left, expectedLane: .wifi)
        precondition(hOpen?.message == hMsg && hOpen?.helloSeq == 1)
        precondition(c2.openHello(hFrame, expectedSender: .left, expectedLane: .wifi) == nil)
        var badHello = hFrame
        badHello[0] ^= 1
        precondition(c1.openHello(badHello, expectedSender: .left, expectedLane: .wifi) == nil)

        let sc1 = c1.makeSessionCipher(leftSalt: leftSalt, rightSalt: rightSalt)
        let scOtherBoot = c1.makeSessionCipher(leftSalt: leftSalt, rightSalt: otherRightSalt)
        let scWrongKey = c2.makeSessionCipher(leftSalt: leftSalt, rightSalt: rightSalt)

        let msg = PeerMessage.mouseMove(epoch: 5, moveSeq: 100, x16: toCoord16(123.5), y16: toCoord16(456.25), buttonsMask: 1, flags: 0)
        let frame = sc1.seal(msg, senderSide: .left, lane: .wifi, pktSeq: 7)!
        precondition(frame.count == 16 + 33 + 16) // 65 bytes total

        let opened = sc1.open(frame, expectedSender: .left, expectedLane: .wifi)
        precondition(opened?.message == msg && opened?.pktSeq == 7)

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

        var leftActions: [HostAction] = []
        var rightActions: [HostAction] = []
        var leftSent: [NetSend] = []
        var rightSent: [NetSend] = []

        left.onHostAction = { leftActions.append($0) }
        right.onHostAction = { rightActions.append($0) }
        left.onNetSend = { leftSent.append($0) }
        right.onNetSend = { rightSent.append($0) }

        left.updatePeerConnected(true)
        right.updatePeerConnected(true)
        // Deliver initial .setDisplays messages
        for intent in leftSent { if case .reliable(_, let m) = intent { right.handleRemoteMessage(m, lane: .wifi) } }
        for intent in rightSent { if case .reliable(_, let m) = intent { left.handleRemoteMessage(m, lane: .wifi) } }
        leftSent.removeAll(); rightSent.removeAll()
        let baseRel = right.reliableApplied

        var t: UInt64 = 1_000_000_000

        // 1. Left sweeps across RIGHT edge -> enters Right!
        let suppressed = left.handleLocalMouseMove(localX: 1511.5, localY: 491, deltaX: 5, deltaY: 0, flags: 0, nowNs: t)
        precondition(suppressed && left.state == .controllingRemote)
        precondition(leftActions.contains {
            if case .captureLocalCursor(true, let px, _) = $0 { return px >= 1510.5 } else { return false }
        })
        guard case .reliable(_, let enterMsg) = leftSent.removeFirst() else { preconditionFailure("Expected enter") }

        // Deliver enter TWICE (Wi-Fi + BLE) -> exact-once!
        right.handleRemoteMessage(enterMsg, lane: .wifi)
        right.handleRemoteMessage(enterMsg, lane: .bluetooth)
        precondition(right.state == .controlledByRemote)
        precondition(right.reliableApplied == baseRel + 1 && right.reliableDroppedDup == 1)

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

        right.handleRemoteMessage(.reliable(eventSeq: 1, ackEventSeq: 0, event: .enter(epoch: 1, x16: toCoord16(4), y16: toCoord16(400))), lane: .wifi)
        right.handleRemoteMessage(.reliable(eventSeq: 2, ackEventSeq: 0, event: .flagsChanged(epoch: 1, keyCode: 56, flags: 0x20000)), lane: .wifi)
        right.handleRemoteMessage(.reliable(eventSeq: 3, ackEventSeq: 0, event: .mouseButton(epoch: 1, button: .left, isDown: true, clickCount: 1, x16: toCoord16(100), y16: toCoord16(200), flags: 0x20000)), lane: .wifi)
        right.handleRemoteMessage(.reliable(eventSeq: 4, ackEventSeq: 0, event: .key(epoch: 1, keyCode: 0, isDown: true, isRepeat: false, flags: 0x20000)), lane: .wifi)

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
        var aSent: [NetSend] = []
        var bSent: [NetSend] = []
        a.onNetSend = { aSent.append($0) }
        b.onNetSend = { bSent.append($0) }
        a.updatePeerConnected(true)
        b.updatePeerConnected(true)
        for intent in aSent { if case .reliable(_, let m) = intent { b.handleRemoteMessage(m, lane: .wifi) } }
        for intent in bSent { if case .reliable(_, let m) = intent { a.handleRemoteMessage(m, lane: .wifi) } }
        aSent.removeAll(); bSent.removeAll()

        precondition(a.peerEdge == .right && b.peerEdge == .left)

        // 1. Swap on A -> B mirrors automatically!
        a.swapRelativePosition()
        precondition(a.peerEdge == .left && a.peerOffsetX == -2056)
        guard case .reliable(_, let swapMsg) = aSent.removeLast() else { preconditionFailure("Expected setLayout") }
        b.handleRemoteMessage(swapMsg, lane: .wifi)
        precondition(b.peerEdge == .right && b.peerOffsetX == 2056 && b.layoutVersion == a.layoutVersion)

        let t: UInt64 = 5_000_000_000
        aSent.removeAll()
        let crossedLeft = a.handleLocalMouseMove(localX: 0.5, localY: 500, deltaX: -5, deltaY: 0, flags: 0, nowNs: t)
        precondition(crossedLeft && a.state == .controllingRemote)
        guard case .reliable(_, let enterMsg) = aSent.removeFirst() else { preconditionFailure("Expected enter") }
        var bActions: [HostAction] = []
        b.onHostAction = { bActions.append($0) }
        b.handleRemoteMessage(enterMsg, lane: .bluetooth)
        precondition(b.state == .controlledByRemote)
        precondition(bActions.contains {
            if case .injectMouseMove(let x, _, _, _) = $0 { return x > 2040 } else { return false }
        })

        // 2. Vertical layout: B puts A on TOP -> A auto-syncs to BOTTOM!
        bSent.removeAll()
        b.setLocalPeerEdge(.top, broadcast: true)
        precondition(b.state == .local && b.peerEdge == .top)
        for intent in bSent {
            if case .reliable(_, let m) = intent { a.handleRemoteMessage(m, lane: .wifi) }
        }
        precondition(a.state == .local && a.peerEdge == .bottom)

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

    /// Exact real-desk regression test:
    /// - aurora (Left): 1 laptop display (0, 0, 2056, 1329)
    /// - shiuing (Right): main laptop (0, 0, 1800, 1169) + overhead external (-760, -1440, 2560, 1440)
    static func testLShapedMultiDisplayOverheadMonitorLayout() {
        let auroraDisplays = [DisplayRect(x: 0, y: 0, width: 2056, height: 1329)]
        let shiuingDisplays = [
            DisplayRect(x: 0, y: 0, width: 1800, height: 1169),
            DisplayRect(x: -760, y: -1440, width: 2560, height: 1440),
        ]

        let aurora = PeerController(side: .right, peerEdge: .right, localDisplays: auroraDisplays)
        let shiuing = PeerController(side: .left, peerEdge: .left, localDisplays: shiuingDisplays)

        var aSent: [NetSend] = []
        var sSent: [NetSend] = []
        var aActions: [HostAction] = []
        var sActions: [HostAction] = []
        aurora.onNetSend = { aSent.append($0) }
        shiuing.onNetSend = { sSent.append($0) }
        aurora.onHostAction = { aActions.append($0) }
        shiuing.onHostAction = { sActions.append($0) }

        aurora.updatePeerConnected(true)
        shiuing.updatePeerConnected(true)
        for intent in aSent { if case .reliable(_, let m) = intent { shiuing.handleRemoteMessage(m, lane: .wifi) } }
        for intent in sSent { if case .reliable(_, let m) = intent { aurora.handleRemoteMessage(m, lane: .wifi) } }
        aSent.removeAll(); sSent.removeAll()

        // Must automatically nest aurora cleanly at (-2056, 0) relative to shiuing (+2056, 0 on aurora)!
        precondition(aurora.peerOffsetX == 2056 && aurora.peerOffsetY == 0, "Got (\(aurora.peerOffsetX), \(aurora.peerOffsetY))")
        precondition(shiuing.peerOffsetX == -2056 && shiuing.peerOffsetY == 0, "Got (\(shiuing.peerOffsetX), \(shiuing.peerOffsetY))")

        var t: UInt64 = 10_000_000_000

        // 1. Moving RIGHT from UPPER half of aurora (y=200) MUST land on shiuing LAPTOP (y>=0, x>=0), NEVER external (y<0)!
        let c1 = aurora.handleLocalMouseMove(localX: 2055.5, localY: 200, deltaX: 5, deltaY: 0, flags: 0, nowNs: t)
        precondition(c1 && aurora.state == .controllingRemote)
        precondition(aurora.remoteX >= 0 && aurora.remoteX < 30 && aurora.remoteY >= 190 && aurora.remoteY <= 210,
                     "Must land on shiuing laptop, got (\(aurora.remoteX), \(aurora.remoteY))")

        // 2. Moving LEFT inside shiuing laptop past x=0 MUST immediately return to aurora (NO 760px L-notch wall!)
        t += 100_000_000
        aActions.removeAll()
        _ = aurora.handleLocalMouseMove(localX: 0, localY: 0, deltaX: -20, deltaY: 0, flags: 0, nowNs: t)
        precondition(aurora.state == .local, "Should return cleanly at x=0 without L-notch wall!")

        // 3. Moving RIGHT from BOTTOM corner of aurora (y=1280 > 1169) uses corner forgiveness -> lands cleanly at bottom of shiuing laptop!
        t += 100_000_000
        let c2 = aurora.handleLocalMouseMove(localX: 2055.5, localY: 1280, deltaX: 5, deltaY: 0, flags: 0, nowNs: t)
        precondition(c2 && aurora.state == .controllingRemote)
        precondition(aurora.remoteX >= 0 && aurora.remoteY >= 1150 && aurora.remoteY <= 1169)
        aurora.emergencyRelease()
        shiuing.emergencyRelease()

        // 4. Moving LEFT from shiuing's LAPTOP left edge (x=0.5, y=500) MUST cross directly into aurora!
        t += 200_000_000
        let sCross = shiuing.handleLocalMouseMove(localX: 0.5, localY: 500, deltaX: -5, deltaY: 0, flags: 0, nowNs: t)
        precondition(sCross && shiuing.state == .controllingRemote && shiuing.remoteX > 2040 && shiuing.remoteY >= 490 && shiuing.remoteY <= 510)
        shiuing.emergencyRelease()

        // 5. Moving UP from aurora top-left Apple menu (x=200, y=0.5) MUST NEVER cross (external monitor is at x=[1296..3856])!
        t += 200_000_000
        let appleMenuCross = aurora.handleLocalMouseMove(localX: 200, localY: 0.5, deltaX: 0, deltaY: -5, flags: 0, nowNs: t)
        precondition(!appleMenuCross && aurora.state == .local)

        // 6. Moving UP from aurora right overhang (x=1600, y=0.5) enters shiuing external monitor (x=-456, y<0) when allowVertical=true!
        let overheadCross = aurora.handleLocalMouseMove(localX: 1600, localY: 0.5, deltaX: 0, deltaY: -5, flags: 0, nowNs: t)
        precondition(overheadCross && aurora.state == .controllingRemote && aurora.remoteY < 0 && aurora.remoteX < 0)

        // And moving DOWN from shiuing external overhang back past y=0 returns cleanly to aurora!
        t += 100_000_000
        _ = aurora.handleLocalMouseMove(localX: 0, localY: 0, deltaX: 0, deltaY: 20, flags: 0, nowNs: t)
        precondition(aurora.state == .local)

        // 7. When allowVerticalCrossing = false, moving UP under overhang stays cleanly on aurora's menu bar!
        aurora.setAllowVerticalCrossing(false, broadcast: false)
        t += 200_000_000
        let blockedUp = aurora.handleLocalMouseMove(localX: 1600, localY: 0.5, deltaX: 0, deltaY: -5, flags: 0, nowNs: t)
        precondition(!blockedUp && aurora.state == .local)

        // 8. Predictive pre-edge Wi-Fi wakeup fires when approaching seam within 240pt, NOT when moving away!
        aSent.removeAll()
        _ = aurora.handleLocalMouseMove(localX: 1900, localY: 500, deltaX: 10, deltaY: 0, flags: 0, nowNs: t + 10_000_000)
        precondition(aSent.contains(.preWakeWiFi), "Expected preWakeWiFi when approaching right seam")
        aSent.removeAll()
        _ = aurora.handleLocalMouseMove(localX: 1900, localY: 500, deltaX: -10, deltaY: 0, flags: 0, nowNs: t + 20_000_000)
        precondition(!aSent.contains(.preWakeWiFi), "Should NOT preWakeWiFi when moving away from seam")

        // 9. Out-of-order mouseMove arriving BEFORE .enter for a newer epoch is buffered and applied cleanly!
        shiuing.resetForNewSession()
        sActions.removeAll()
        shiuing.handleRemoteMessage(.mouseMove(epoch: 5, moveSeq: 2, x16: toCoord16(65), y16: toCoord16(300), buttonsMask: 0, flags: 0), lane: .wifi)
        precondition(shiuing.state == .local) // Must NOT enter prematurely before reliable .enter!
        shiuing.handleRemoteMessage(.reliable(eventSeq: 1, ackEventSeq: 0, event: .enter(epoch: 5, x16: toCoord16(4), y16: toCoord16(300))), lane: .bluetooth)
        precondition(shiuing.state == .controlledByRemote)
        precondition(sActions.contains {
            if case .injectMouseMove(let x, _, _, _) = $0 { return abs(x - 65.0) < 1.0 } else { return false }
        }, "Buffered mouseMove(x=65) should take effect immediately on .enter without snapping back to x=4!")

        // 10. CapsLock / IME toggle while controlling remote forwards reliably to controlled peer!
        let a2 = PeerController(side: .right, peerEdge: .right, localDisplays: auroraDisplays, peerDisplays: shiuingDisplays)
        let s2 = PeerController(side: .left, peerEdge: .left, localDisplays: shiuingDisplays, peerDisplays: auroraDisplays)
        var a2Sent: [NetSend] = []
        var s2Actions: [HostAction] = []
        a2.onNetSend = { a2Sent.append($0) }
        s2.onHostAction = { s2Actions.append($0) }
        a2.updatePeerConnected(true); s2.updatePeerConnected(true)
        for intent in a2Sent { if case .reliable(_, let m) = intent { s2.handleRemoteMessage(m, lane: .wifi) } }
        a2Sent.removeAll()
        _ = a2.handleLocalMouseMove(localX: 2055.5, localY: 400, deltaX: 5, deltaY: 0, flags: 0, nowNs: t + 500_000_000)
        for intent in a2Sent { if case .reliable(_, let m) = intent { s2.handleRemoteMessage(m, lane: .wifi) } }
        a2Sent.removeAll(); s2Actions.removeAll()
        precondition(a2.handleLocalToggleInputSource())
        for intent in a2Sent { if case .reliable(_, let m) = intent { s2.handleRemoteMessage(m, lane: .wifi) } }
        precondition(s2Actions.contains(.toggleInputSource), "Peer must receive toggleInputSource action!")

        // 11. Leaving peer back to local hides peer's passive cursor (no lingering dual cursor); disconnect restores it!
        s2Actions.removeAll(); a2Sent.removeAll()
        _ = a2.handleLocalMouseMove(localX: 0, localY: 0, deltaX: -50, deltaY: 0, flags: 0, nowNs: t + 700_000_000)
        precondition(a2.state == .local)
        for intent in a2Sent { if case .reliable(_, let m) = intent { s2.handleRemoteMessage(m, lane: .wifi) } }
        precondition(s2.state == .local)
        precondition(s2Actions.contains {
            if case .hidePassiveCursor = $0 { return true } else { return false }
        }, "Controlled peer must hide passive cursor on .leave!")
        s2Actions.removeAll()
        s2.updatePeerConnected(false)
        precondition(s2Actions.contains(.showLocalCursor), "Peer disconnect must restore local cursor visibility!")
    }
}
