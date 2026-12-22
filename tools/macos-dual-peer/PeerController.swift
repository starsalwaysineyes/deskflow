// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

/// Control ownership state of this peer. Both Macs run the exact same state machine.
enum ControlState: Equatable, CustomStringConvertible {
    case local
    case controllingRemote
    case controlledByRemote

    var description: String {
        switch self {
        case .local: return "local"
        case .controllingRemote: return "controlling-remote"
        case .controlledByRemote: return "controlled-by-remote"
        }
    }
}

/// Platform actions emitted by `PeerController` so the entire bidirectional state machine
/// can be unit-tested deterministically without Quartz/CoreGraphics.
enum HostAction: Equatable {
    case captureLocalCursor(hide: Bool)
    case releaseLocalCursor(warpX: Double, warpY: Double)
    case injectMouseMove(x: Double, y: Double, buttonsMask: UInt8, flags: UInt64)
    case injectMouseButton(button: MouseButton, isDown: Bool, clickCount: UInt8, x: Double, y: Double, flags: UInt64)
    case injectScroll(isContinuous: Bool, deltaX: Int16, deltaY: Int16, scrollPhase: UInt8, momentumPhase: UInt8, flags: UInt64)
    case injectKey(keyCode: UInt16, isDown: Bool, isRepeat: Bool, flags: UInt64)
    case injectFlags(keyCode: UInt16, flags: UInt64)
}

/// Outbound network intent produced by `PeerController`.
enum NetSend: Equatable {
    case mouseMove(PeerMessage)
    case scroll(PeerMessage)
    case reliable(eventSeq: UInt64, message: PeerMessage)
    case ack(ackEventSeq: UInt64, lastMoveSeq: UInt64)
}

struct ScreenBounds: Equatable {
    var originX: Double
    var originY: Double
    var width: Double
    var height: Double

    var minX: Double { originX }
    var maxX: Double { originX + width }
    var minY: Double { originY }
    var maxY: Double { originY + height }

    static let defaultBounds = ScreenBounds(originX: 0, originY: 0, width: 1512, height: 982)
}

/// Pure bidirectional peerless controller.
/// - Either Mac can enter the other by crossing the shared screen edge (when not mid-drag).
/// - Touching the controlled Mac's own physical trackpad/keyboard immediately reclaims control.
/// - Mouse moves use 64-bit latest-state-wins dedup (`moveSeq > lastAppliedMoveSeq`).
/// - Clicks, keys, modifiers, Enter, Leave, and Reclaim use strictly ordered exact-once `eventSeq`.
final class PeerController {
    let side: PeerSide
    var localScreen: ScreenBounds
    var peerScreen: ScreenBounds

    private(set) var peerEdge: PeerEdge
    private(set) var layoutVersion: UInt64 = 0
    var isSharingPaused: Bool = false {
        didSet {
            if isSharingPaused && state == .controllingRemote {
                forceReleaseToLocal(notifyPeer: true)
            }
            onStateChanged?()
        }
    }

    private(set) var state: ControlState = .local
    private(set) var currentEpoch: UInt64 = 0
    private(set) var peerConnected = false

    // Virtual cursor position on the peer screen while `state == .controllingRemote`.
    private(set) var remoteX: Double = 0
    private(set) var remoteY: Double = 0
    private var localButtonsMask: UInt8 = 0
    private var localHeldButtons: Set<MouseButton> = []

    // Edge crossing guard so brief touch on entry doesn't immediately bounce back.
    private var edgeCooldownUntilNs: UInt64 = 0

    // Outbound 64-bit sequence generators (reset cleanly together on confirmed new peer session).
    private var nextMoveSeq: UInt64 = 1
    private var nextScrollSeq: UInt64 = 1
    private var nextReliableSeq: UInt64 = 1

    // Inbound dedup state (reset together with outbound on confirmed new peer session).
    private var lastAppliedMoveEpoch: UInt64 = 0
    private var lastAppliedMoveSeq: UInt64 = 0
    private var lastAppliedScrollEpoch: UInt64 = 0
    private var lastAppliedScrollSeq: UInt64 = 0
    private var expectedReliableSeq: UInt64 = 1
    private var pendingReliable: [UInt64: ReliableEvent] = [:]

    // Track held remote inputs while `.controlledByRemote` so reclaim/leave/disconnect
    // ALWAYS releases every held button/key/modifier/scroll gesture cleanly.
    private var heldRemoteButtons: Set<MouseButton> = []
    private var heldRemoteKeys: Set<UInt16> = []
    private var heldRemoteModKeyCodes: Set<UInt16> = []
    private var heldRemoteFlags: UInt64 = 0
    private var remoteScrollActive = false
    private var lastRemoteX: Double = 0
    private var lastRemoteY: Double = 0

    // Physical reclaim micro-deadzone (3px) prevents desk vibration from reclaiming mid-move,
    // while any click/key/active-finger-scroll reclaims immediately (0px).
    private var reclaimAccumPx: Double = 0

    // Telemetry
    private(set) var movesApplied: UInt64 = 0
    private(set) var movesDroppedStale: UInt64 = 0
    private(set) var movesFirstByLane: [Lane: UInt64] = [:]
    private(set) var reliableApplied: UInt64 = 0
    private(set) var reliableDroppedDup: UInt64 = 0
    private(set) var controlSwitches: UInt64 = 0
    private(set) var physicalReclaims: UInt64 = 0

    var onHostAction: ((HostAction) -> Void)?
    var onNetSend: ((NetSend) -> Void)?
    var onLayoutChanged: ((PeerEdge, UInt64) -> Void)?
    var onStateChanged: (() -> Void)?

    init(side: PeerSide,
         peerEdge: PeerEdge? = nil,
         layoutVersion: UInt64 = 0,
         localScreen: ScreenBounds = .defaultBounds,
         peerScreen: ScreenBounds = .defaultBounds) {
        self.side = side
        self.peerEdge = peerEdge ?? PeerEdge.defaultFor(side: side)
        self.layoutVersion = layoutVersion
        self.localScreen = localScreen
        self.peerScreen = peerScreen
    }

    private func bumpEpoch() {
        if currentEpoch < UInt64.max - 1 {
            currentEpoch += 1
        }
    }

    private func adoptEpoch(_ peerEpoch: UInt64) {
        let capped = min(peerEpoch, UInt64.max - 1024)
        if capped > currentEpoch {
            currentEpoch = capped
        }
    }

    func updatePeerConnected(_ connected: Bool, peerScreen newScreen: ScreenBounds? = nil, peerEpoch: UInt64 = 0) {
        let wasConnected = peerConnected
        if let newScreen, newScreen.width >= 320, newScreen.height >= 200 {
            peerScreen = newScreen
        }
        if state == .local {
            adoptEpoch(peerEpoch)
        }
        peerConnected = connected
        if !connected {
            forceReleaseToLocal(notifyPeer: false)
        } else if !wasConnected && layoutVersion > 0 {
            // Re-sync most recent user-chosen layout whenever peer reconnects.
            sendReliable(.setLayout(peerEdge: peerEdge.opposite, layoutVersion: layoutVersion))
        }
        onStateChanged?()
    }

    /// Updates the physical edge where the peer sits relative to THIS Mac, safely releases
    /// any active remote session, and immediately broadcasts the mirrored edge to the peer!
    func setLocalPeerEdge(_ newEdge: PeerEdge, broadcast: Bool = true) {
        if state != .local {
            forceReleaseToLocal(notifyPeer: true)
        }
        let nowMs = UInt64(max(1.0, Date().timeIntervalSince1970 * 1000.0))
        let newVersion = max(layoutVersion + 1, nowMs)
        peerEdge = newEdge
        layoutVersion = newVersion
        onLayoutChanged?(peerEdge, layoutVersion)
        if broadcast && peerConnected {
            sendReliable(.setLayout(peerEdge: newEdge.opposite, layoutVersion: newVersion))
        }
        onStateChanged?()
    }

    /// One-click convenience for swapping two Macs' physical desk positions (left<->right or top<->bottom).
    func swapRelativePosition() {
        setLocalPeerEdge(peerEdge.opposite, broadcast: true)
    }

    /// Called when a brand-new mutually confirmed peer session begins (e.g. peer rebooted).
    /// Resets BOTH inbound and outbound sequence spaces symmetrically and releases any active control.
    func resetForNewSession() {
        forceReleaseToLocal(notifyPeer: false)
        nextMoveSeq = 1
        nextScrollSeq = 1
        nextReliableSeq = 1
        lastAppliedMoveEpoch = 0
        lastAppliedMoveSeq = 0
        lastAppliedScrollEpoch = 0
        lastAppliedScrollSeq = 0
        expectedReliableSeq = 1
        pendingReliable.removeAll()
    }

    /// Emergency escape hotkey or SIGINT/SIGTERM: notifies peer before releasing locally so
    /// neither Mac is left with stuck modifiers or a hidden cursor.
    func emergencyRelease() {
        forceReleaseToLocal(notifyPeer: true)
    }

    private func forceReleaseToLocal(notifyPeer: Bool) {
        switch state {
        case .local:
            return
        case .controllingRemote:
            let leaveEpoch = currentEpoch
            let normPos = normAlongEdge(x: remoteX, y: remoteY, bounds: peerScreen)
            if notifyPeer && peerConnected {
                sendReliable(.leave(epoch: leaveEpoch, normY: normPos))
            }
            let (localX, localY) = localPointNearEdge(normPos: normPos, inset: 8)
            state = .local
            localButtonsMask = 0
            onHostAction?(.releaseLocalCursor(warpX: localX, warpY: localY))
            onStateChanged?()

        case .controlledByRemote:
            releaseHeldRemoteInputs()
            state = .local
            reclaimAccumPx = 0
            if notifyPeer && peerConnected {
                bumpEpoch()
                sendReliable(.reclaim(epoch: currentEpoch))
            }
            onStateChanged?()
        }
    }

    private func releaseHeldRemoteInputs() {
        if remoteScrollActive {
            // Cancel any open continuous trackpad scroll phase so AppKit doesn't stay stuck.
            onHostAction?(.injectScroll(isContinuous: true, deltaX: 0, deltaY: 0,
                                        scrollPhase: 8, momentumPhase: 3, flags: 0))
            remoteScrollActive = false
        }
        for btn in heldRemoteButtons {
            onHostAction?(.injectMouseButton(button: btn, isDown: false, clickCount: 1,
                                             x: lastRemoteX, y: lastRemoteY, flags: 0))
        }
        heldRemoteButtons.removeAll()
        for code in heldRemoteKeys {
            onHostAction?(.injectKey(keyCode: code, isDown: false, isRepeat: false, flags: 0))
        }
        heldRemoteKeys.removeAll()
        if !heldRemoteModKeyCodes.isEmpty || (heldRemoteFlags & kStandardModifierFlagsMask) != 0 {
            for modCode in heldRemoteModKeyCodes {
                onHostAction?(.injectFlags(keyCode: modCode, flags: 0))
            }
            heldRemoteModKeyCodes.removeAll()
            heldRemoteFlags = 0
        }
    }

    // MARK: - Local Physical HID Events (returns true to SUPPRESS local delivery)

    func handleLocalMouseMove(localX: Double, localY: Double, deltaX: Double, deltaY: Double,
                              flags: UInt64, nowNs: UInt64, isDragEvent: Bool? = nil) -> Bool {
        let cleanFlags = flags & kStandardModifierFlagsMask
        switch state {
        case .local:
            // If macOS explicitly delivers a plain non-drag `.mouseMoved` while local, no mouse
            // button is physically held; clear stale `localHeldButtons` in case an OS gesture
            // swallowed a mouseUp event.
            if isDragEvent == false && !localHeldButtons.isEmpty {
                localHeldButtons.removeAll()
            }
            // Never hijack mid-drag; do not gate on localHeldKeys because OS-intercepted
            // shortcuts (Spotlight/Mission Control) can swallow keyUp events.
            guard peerConnected, !isSharingPaused, nowNs >= edgeCooldownUntilNs,
                  isDragEvent != true, localHeldButtons.isEmpty else { return false }
            // Check exact outer boundary of this Mac's full desktop union on the configured peerEdge.
            let crossed: Bool
            switch peerEdge {
            case .right:
                crossed = (localX >= localScreen.maxX - 1.5) && (deltaX > 0)
            case .left:
                crossed = (localX <= localScreen.minX + 1.5) && (deltaX < 0)
            case .top:
                crossed = (localY <= localScreen.minY + 1.5) && (deltaY < 0)
            case .bottom:
                crossed = (localY >= localScreen.maxY - 1.5) && (deltaY > 0)
            }
            guard crossed else { return false }
            enterRemote(atLocalX: localX, atLocalY: localY, initialDeltaX: deltaX, initialDeltaY: deltaY, nowNs: nowNs)
            return true

        case .controlledByRemote:
            reclaimAccumPx += hypot(deltaX, deltaY)
            if reclaimAccumPx >= 3.0 {
                reclaimLocalFromRemote()
            }
            return false

        case .controllingRemote:
            remoteX += deltaX
            remoteY += deltaY

            // Do not cross back while holding a mouse button (prevents orphaned drag-up events!).
            let returned: Bool
            if localButtonsMask == 0 && nowNs >= edgeCooldownUntilNs {
                switch peerEdge {
                case .right:
                    returned = (remoteX < peerScreen.minX) && (deltaX < 0)
                case .left:
                    returned = (remoteX > peerScreen.maxX - 1.0) && (deltaX > 0)
                case .top:
                    returned = (remoteY > peerScreen.maxY - 1.0) && (deltaY > 0)
                case .bottom:
                    returned = (remoteY < peerScreen.minY) && (deltaY < 0)
                }
            } else {
                returned = false
            }
            if returned {
                leaveRemote(nowNs: nowNs)
                return true
            }

            remoteX = clamp(remoteX, peerScreen.minX, max(peerScreen.minX + 1, peerScreen.maxX - 1))
            remoteY = clamp(remoteY, peerScreen.minY, max(peerScreen.minY + 1, peerScreen.maxY - 1))
            let seq = takeMoveSeq()
            let msg = PeerMessage.mouseMove(
                epoch: currentEpoch,
                moveSeq: seq,
                normX: toNormX(remoteX, bounds: peerScreen),
                normY: toNormY(remoteY, bounds: peerScreen),
                buttonsMask: localButtonsMask,
                flags: cleanFlags
            )
            onNetSend?(.mouseMove(msg))
            return true
        }
    }

    func handleLocalMouseButton(button: MouseButton, isDown: Bool, clickCount: UInt8, flags: UInt64) -> Bool {
        let cleanFlags = flags & kStandardModifierFlagsMask
        switch state {
        case .local:
            if isDown { localHeldButtons.insert(button) } else { localHeldButtons.remove(button) }
            return false
        case .controlledByRemote:
            if isDown { localHeldButtons.insert(button) } else { localHeldButtons.remove(button) }
            reclaimLocalFromRemote()
            return false
        case .controllingRemote:
            let bit: UInt8 = 1 << button.rawValue
            if isDown { localButtonsMask |= bit } else { localButtonsMask &= ~bit }
            sendReliable(.mouseButton(
                epoch: currentEpoch,
                button: button,
                isDown: isDown,
                clickCount: clickCount,
                normX: toNormX(remoteX, bounds: peerScreen),
                normY: toNormY(remoteY, bounds: peerScreen),
                flags: cleanFlags
            ))
            return true
        }
    }

    func handleLocalScroll(isContinuous: Bool, deltaX: Int16, deltaY: Int16,
                           scrollPhase: UInt8, momentumPhase: UInt8, flags: UInt64) -> Bool {
        let cleanFlags = flags & kStandardModifierFlagsMask
        switch state {
        case .local:
            return false
        case .controlledByRemote:
            // Only reclaim on active finger scroll (not residual momentum inertia after lifting fingers!).
            if (deltaX != 0 || deltaY != 0) && momentumPhase == 0 {
                reclaimLocalFromRemote()
            }
            return false
        case .controllingRemote:
            let seq = takeScrollSeq()
            let msg = PeerMessage.scroll(
                epoch: currentEpoch,
                scrollSeq: seq,
                isContinuous: isContinuous,
                deltaX: deltaX,
                deltaY: deltaY,
                scrollPhase: scrollPhase,
                momentumPhase: momentumPhase,
                flags: cleanFlags
            )
            onNetSend?(.scroll(msg))
            return true
        }
    }

    func handleLocalKey(keyCode: UInt16, isDown: Bool, isRepeat: Bool, flags: UInt64) -> Bool {
        let cleanFlags = flags & kStandardModifierFlagsMask
        switch state {
        case .local:
            return false
        case .controlledByRemote:
            reclaimLocalFromRemote()
            return false
        case .controllingRemote:
            sendReliable(.key(epoch: currentEpoch, keyCode: keyCode, isDown: isDown,
                              isRepeat: isRepeat, flags: cleanFlags))
            return true
        }
    }

    func handleLocalFlagsChanged(keyCode: UInt16, flags: UInt64) -> Bool {
        let cleanFlags = flags & kStandardModifierFlagsMask
        switch state {
        case .local:
            return false
        case .controlledByRemote:
            reclaimLocalFromRemote()
            return false
        case .controllingRemote:
            sendReliable(.flagsChanged(epoch: currentEpoch, keyCode: keyCode, flags: cleanFlags))
            return true
        }
    }

    // MARK: - Control Transitions

    private func normAlongEdge(x: Double, y: Double, bounds: ScreenBounds) -> UInt16 {
        peerEdge.isHorizontal ? toNormY(y, bounds: bounds) : toNormX(x, bounds: bounds)
    }

    /// Position inside `localScreen` right next to `peerEdge` (where cursor enters/returns).
    private func localPointNearEdge(normPos: UInt16, inset: Double) -> (Double, Double) {
        switch peerEdge {
        case .right:
            return (max(localScreen.minX + 4, localScreen.maxX - inset), fromNormY(normPos, bounds: localScreen))
        case .left:
            return (min(localScreen.maxX - 4, localScreen.minX + inset), fromNormY(normPos, bounds: localScreen))
        case .top:
            return (fromNormX(normPos, bounds: localScreen), min(localScreen.maxY - 4, localScreen.minY + inset))
        case .bottom:
            return (fromNormX(normPos, bounds: localScreen), max(localScreen.minY + 4, localScreen.maxY - inset))
        }
    }

    /// Initial position inside `peerScreen` when we enter the peer across `peerEdge`.
    private func peerEntryPoint(normPos: UInt16) -> (Double, Double) {
        switch peerEdge {
        case .right:
            return (peerScreen.minX + 4.0, fromNormY(normPos, bounds: peerScreen))
        case .left:
            return (max(peerScreen.minX, peerScreen.maxX - 5.0), fromNormY(normPos, bounds: peerScreen))
        case .top:
            return (fromNormX(normPos, bounds: peerScreen), max(peerScreen.minY, peerScreen.maxY - 5.0))
        case .bottom:
            return (fromNormX(normPos, bounds: peerScreen), peerScreen.minY + 4.0)
        }
    }

    private func enterRemote(atLocalX localX: Double, atLocalY localY: Double,
                             initialDeltaX: Double, initialDeltaY: Double, nowNs: UInt64) {
        bumpEpoch()
        controlSwitches += 1
        state = .controllingRemote
        edgeCooldownUntilNs = nowNs + 60_000_000

        let normPos = normAlongEdge(x: localX, y: localY, bounds: localScreen)
        let (entryX, entryY) = peerEntryPoint(normPos: normPos)
        remoteX = clamp(entryX + initialDeltaX, peerScreen.minX, max(peerScreen.minX + 1, peerScreen.maxX - 1))
        remoteY = clamp(entryY + initialDeltaY, peerScreen.minY, max(peerScreen.minY + 1, peerScreen.maxY - 1))
        localButtonsMask = 0

        onHostAction?(.captureLocalCursor(hide: true))
        sendReliable(.enter(epoch: currentEpoch, normY: normPos))
        onStateChanged?()
    }

    private func leaveRemote(nowNs: UInt64) {
        let leaveEpoch = currentEpoch
        let normPos = normAlongEdge(x: remoteX, y: remoteY, bounds: peerScreen)
        state = .local
        localButtonsMask = 0
        edgeCooldownUntilNs = nowNs + 60_000_000

        let (localX, localY) = localPointNearEdge(normPos: normPos, inset: 6)
        sendReliable(.leave(epoch: leaveEpoch, normY: normPos))
        onHostAction?(.releaseLocalCursor(warpX: localX, warpY: localY))
        onStateChanged?()
    }

    private func reclaimLocalFromRemote() {
        physicalReclaims += 1
        releaseHeldRemoteInputs()
        bumpEpoch()
        state = .local
        reclaimAccumPx = 0
        sendReliable(.reclaim(epoch: currentEpoch))
        onStateChanged?()
    }

    // MARK: - Inbound Peer Messages (from EITHER Wi-Fi OR Bluetooth)

    func handleRemoteMessage(_ msg: PeerMessage, lane: Lane) {
        switch msg {
        case .hello(_, _, let w, let h, let peerEpoch, _):
            if w >= 320 && h >= 200 {
                peerScreen = ScreenBounds(originX: 0, originY: 0, width: Double(w), height: Double(h))
            }
            if state == .local {
                adoptEpoch(peerEpoch)
            }

        case .mouseMove(let epoch, let moveSeq, let nx, let ny, let buttons, let flags):
            guard state == .controlledByRemote, epoch == currentEpoch else {
                movesDroppedStale += 1
                return
            }
            if epoch == lastAppliedMoveEpoch && moveSeq <= lastAppliedMoveSeq {
                movesDroppedStale += 1
                return
            }
            lastAppliedMoveEpoch = epoch
            lastAppliedMoveSeq = moveSeq
            movesApplied += 1
            movesFirstByLane[lane, default: 0] += 1
            let x = fromNormX(nx, bounds: localScreen)
            let y = fromNormY(ny, bounds: localScreen)
            lastRemoteX = x
            lastRemoteY = y
            onHostAction?(.injectMouseMove(x: x, y: y, buttonsMask: buttons, flags: flags & kStandardModifierFlagsMask))

        case .scroll(let epoch, let seq, let cont, let dx, let dy, let sp, let mp, let flags):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            // Strict forward ordering prevents reordered scrollPhase Ended/Changed inversions.
            if epoch == lastAppliedScrollEpoch && seq <= lastAppliedScrollSeq { return }
            lastAppliedScrollEpoch = epoch
            lastAppliedScrollSeq = seq
            if cont {
                if sp == 1 || sp == 2 || sp == 128 { remoteScrollActive = true }
                else if sp == 4 || sp == 8 { remoteScrollActive = false }
            }
            onHostAction?(.injectScroll(isContinuous: cont, deltaX: dx, deltaY: dy,
                                        scrollPhase: sp, momentumPhase: mp, flags: flags & kStandardModifierFlagsMask))

        case .reliable(let eventSeq, _, let event):
            if eventSeq < expectedReliableSeq {
                reliableDroppedDup += 1
                onNetSend?(.ack(ackEventSeq: expectedReliableSeq - 1, lastMoveSeq: lastAppliedMoveSeq))
                return
            }
            if eventSeq > expectedReliableSeq {
                if eventSeq - expectedReliableSeq <= 64 && pendingReliable[eventSeq] == nil {
                    pendingReliable[eventSeq] = event
                } else {
                    reliableDroppedDup += 1
                }
                onNetSend?(.ack(ackEventSeq: expectedReliableSeq - 1, lastMoveSeq: lastAppliedMoveSeq))
                return
            }
            applyReliable(event)
            expectedReliableSeq += 1
            while let next = pendingReliable.removeValue(forKey: expectedReliableSeq) {
                applyReliable(next)
                expectedReliableSeq += 1
            }
            onNetSend?(.ack(ackEventSeq: expectedReliableSeq - 1, lastMoveSeq: lastAppliedMoveSeq))

        case .ack:
            break
        }
    }

    private func applyReliable(_ event: ReliableEvent) {
        reliableApplied += 1
        switch event {
        case .enter(let epoch, let normPos):
            // Deterministic tie-break: strictly higher epoch wins; equal epoch gives .left transport role priority
            // ONLY when both peers simultaneously raced into .controllingRemote (never re-enters same epoch).
            let winsTie = (epoch == currentEpoch && side == .right && state == .controllingRemote)
            guard epoch > currentEpoch || winsTie else { return }
            if state == .controllingRemote {
                let (x, y) = localPointNearEdge(normPos: normPos, inset: 5)
                localButtonsMask = 0
                onHostAction?(.releaseLocalCursor(warpX: x, warpY: y))
            } else if state == .controlledByRemote {
                releaseHeldRemoteInputs()
            }
            adoptEpoch(epoch)
            state = .controlledByRemote
            reclaimAccumPx = 0
            lastAppliedMoveEpoch = currentEpoch
            lastAppliedMoveSeq = 0
            lastAppliedScrollEpoch = currentEpoch
            lastAppliedScrollSeq = 0
            let (entryX, entryY) = localPointNearEdge(normPos: normPos, inset: 5)
            lastRemoteX = entryX
            lastRemoteY = entryY
            onHostAction?(.injectMouseMove(x: entryX, y: entryY, buttonsMask: 0, flags: 0))
            onStateChanged?()

        case .leave(let epoch, _):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            releaseHeldRemoteInputs()
            state = .local
            onStateChanged?()

        case .reclaim(let epoch):
            guard epoch >= currentEpoch else { return }
            adoptEpoch(epoch)
            if state == .controllingRemote {
                let normPos = normAlongEdge(x: remoteX, y: remoteY, bounds: peerScreen)
                let (localX, localY) = localPointNearEdge(normPos: normPos, inset: 8)
                state = .local
                localButtonsMask = 0
                onHostAction?(.releaseLocalCursor(warpX: localX, warpY: localY))
                onStateChanged?()
            }

        case .mouseButton(let epoch, let btn, let isDown, let clicks, let nx, let ny, let flags):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            if isDown { heldRemoteButtons.insert(btn) } else { heldRemoteButtons.remove(btn) }
            let x = fromNormX(nx, bounds: localScreen)
            let y = fromNormY(ny, bounds: localScreen)
            lastRemoteX = x
            lastRemoteY = y
            onHostAction?(.injectMouseButton(button: btn, isDown: isDown, clickCount: clicks,
                                             x: x, y: y, flags: flags & kStandardModifierFlagsMask))

        case .key(let epoch, let code, let isDown, let isRepeat, let flags):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            if isDown { heldRemoteKeys.insert(code) } else { heldRemoteKeys.remove(code) }
            onHostAction?(.injectKey(keyCode: code, isDown: isDown, isRepeat: isRepeat,
                                     flags: flags & kStandardModifierFlagsMask))

        case .flagsChanged(let epoch, let code, let flags):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            let clean = flags & kStandardModifierFlagsMask
            if clean == 0 {
                heldRemoteModKeyCodes.removeAll()
            } else if code != 0 {
                heldRemoteModKeyCodes.insert(code)
            }
            heldRemoteFlags = clean
            onHostAction?(.injectFlags(keyCode: code, flags: clean))

        case .setLayout(let newPeerEdge, let newVersion):
            guard newVersion > layoutVersion else { return }
            if state != .local {
                forceReleaseToLocal(notifyPeer: false)
            }
            peerEdge = newPeerEdge
            layoutVersion = newVersion
            onLayoutChanged?(peerEdge, layoutVersion)
            onStateChanged?()
        }
    }

    // MARK: - Helpers

    private func sendReliable(_ event: ReliableEvent) {
        guard peerConnected else { return }
        let seq = nextReliableSeq
        nextReliableSeq += 1
        let msg = PeerMessage.reliable(eventSeq: seq, ackEventSeq: expectedReliableSeq - 1, event: event)
        onNetSend?(.reliable(eventSeq: seq, message: msg))
    }

    private func takeMoveSeq() -> UInt64 {
        let s = nextMoveSeq
        nextMoveSeq += 1
        return s
    }

    private func takeScrollSeq() -> UInt64 {
        let s = nextScrollSeq
        nextScrollSeq += 1
        return s
    }

    private func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(hi, max(lo, v))
    }

    private func toNormX(_ x: Double, bounds: ScreenBounds) -> UInt16 {
        let denom = max(1.0, bounds.width - 1.0)
        return UInt16(clamp(((x - bounds.originX) / denom) * 65535.0, 0, 65535).rounded())
    }

    private func toNormY(_ y: Double, bounds: ScreenBounds) -> UInt16 {
        let denom = max(1.0, bounds.height - 1.0)
        return UInt16(clamp(((y - bounds.originY) / denom) * 65535.0, 0, 65535).rounded())
    }

    private func fromNormX(_ n: UInt16, bounds: ScreenBounds) -> Double {
        bounds.originX + (Double(n) / 65535.0) * max(1.0, bounds.width - 1.0)
    }

    private func fromNormY(_ n: UInt16, bounds: ScreenBounds) -> Double {
        bounds.originY + (Double(n) / 65535.0) * max(1.0, bounds.height - 1.0)
    }

    func telemetrySummary() -> String {
        let wf = movesFirstByLane[.wifi, default: 0]
        let bf = movesFirstByLane[.bluetooth, default: 0]
        return "state=\(state) edge=\(peerEdge) epoch=\(currentEpoch) moves=\(movesApplied)(wifi-first=\(wf) ble-first=\(bf) stale-drop=\(movesDroppedStale)) rel=\(reliableApplied)(dup=\(reliableDroppedDup)) switches=\(controlSwitches) reclaims=\(physicalReclaims)"
    }
}
