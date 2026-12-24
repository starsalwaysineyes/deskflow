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
    case captureLocalCursor(hide: Bool, parkX: Double, parkY: Double)
    case releaseLocalCursor(warpX: Double, warpY: Double)
    case hidePassiveCursor(nearX: Double, nearY: Double)
    case showLocalCursor
    case injectMouseMove(x: Double, y: Double, buttonsMask: UInt8, flags: UInt64)
    case injectMouseButton(button: MouseButton, isDown: Bool, clickCount: UInt8, x: Double, y: Double, flags: UInt64)
    case injectScroll(isContinuous: Bool, deltaX: Int16, deltaY: Int16, scrollPhase: UInt8, momentumPhase: UInt8, flags: UInt64)
    case injectKey(keyCode: UInt16, isDown: Bool, isRepeat: Bool, flags: UInt64)
    case injectFlags(keyCode: UInt16, flags: UInt64)
    case toggleInputSource
}

/// Outbound network intent produced by `PeerController`.
enum NetSend: Equatable {
    case mouseMove(PeerMessage)
    case scroll(PeerMessage)
    case reliable(eventSeq: UInt64, message: PeerMessage)
    case ack(ackEventSeq: UInt64, lastMoveSeq: UInt64)
    case preWakeWiFi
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

    static func union(of displays: [DisplayRect]) -> ScreenBounds {
        guard let first = displays.first else { return .defaultBounds }
        var minX = first.minX, maxX = first.maxX, minY = first.minY, maxY = first.maxY
        for d in displays.dropFirst() {
            minX = min(minX, d.minX); maxX = max(maxX, d.maxX)
            minY = min(minY, d.minY); maxY = max(maxY, d.maxY)
        }
        return ScreenBounds(originX: minX, originY: minY,
                            width: max(320, maxX - minX), height: max(200, maxY - minY))
    }
}

/// Shared active crossing seam segment in THIS Mac's local coordinate space (for GUI rendering).
struct SharedSeam: Equatable {
    let isVerticalSeam: Bool // true = left/right crossing (x1==x2); false = top/bottom crossing (y1==y2)
    let x1: Double
    let y1: Double
    let x2: Double
    let y2: Double
}

/// Pure bidirectional peerless controller with unified 2D multi-display geometry.
/// - Each Mac tracks its exact array of physical `DisplayRect`s (index 0 = primary/laptop screen).
/// - Both Macs share a single 2D relative offset `peerOffset = (peerOffsetX, peerOffsetY)` where
///   Mac B's offset is always the exact negation `(-dx, -dy)` of Mac A's offset.
/// - Crossing only happens across actual adjacent display edges (no bounding-box teleportation
///   into overhanging external monitors and zero L-shaped dead-zone walls).
/// - Touching the controlled Mac's own physical trackpad/keyboard immediately reclaims control.
final class PeerController {
    let side: PeerSide

    private(set) var localDisplays: [DisplayRect]
    private(set) var peerDisplays: [DisplayRect]
    private var hasReceivedPeerDisplays = false

    var localScreen: ScreenBounds {
        get { ScreenBounds.union(of: localDisplays) }
        set {
            localDisplays = [DisplayRect(x: newValue.originX, y: newValue.originY,
                                         width: newValue.width, height: newValue.height)]
        }
    }
    var peerScreen: ScreenBounds {
        get { ScreenBounds.union(of: peerDisplays) }
        set {
            peerDisplays = [DisplayRect(x: newValue.originX, y: newValue.originY,
                                        width: newValue.width, height: newValue.height)]
        }
    }

    // 2D position of peer's (0,0) origin in THIS Mac's local Quartz coordinate space.
    private(set) var peerOffsetX: Double
    private(set) var peerOffsetY: Double
    private(set) var allowVerticalCrossing: Bool
    private(set) var layoutVersion: UInt64
    private var preferredInitialEdge: PeerEdge
    private var hasExplicit2DOffset: Bool
    private var cachedSeams: [SharedSeam] = []

    var isSharingPaused: Bool = false {
        didSet {
            if isSharingPaused {
                if state == .controllingRemote {
                    forceReleaseToLocal(notifyPeer: true)
                } else if state == .local {
                    onHostAction?(.showLocalCursor)
                }
            }
            onStateChanged?()
        }
    }

    private(set) var state: ControlState = .local
    private(set) var currentEpoch: UInt64 = 0
    private(set) var peerConnected = false

    // Virtual cursor position in PEER's native Quartz coordinate space while `.controllingRemote`.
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
    // Buffers latest mouseMove if it beats `.enter` on Wi-Fi UDP by a few ms so crossing never drops/snaps back.
    private var pendingFutureMove: (epoch: UInt64, moveSeq: UInt64, x16: Int32, y16: Int32, buttons: UInt8, flags: UInt64, lane: Lane)?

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
    var onLayoutChanged: ((Int16, Int16, Bool, UInt64) -> Void)?
    var onStateChanged: (() -> Void)?

    init(side: PeerSide,
         peerEdge: PeerEdge? = nil,
         peerOffsetX: Double? = nil,
         peerOffsetY: Double? = nil,
         allowVerticalCrossing: Bool = true,
         layoutVersion: UInt64 = 0,
         localDisplays: [DisplayRect]? = nil,
         peerDisplays: [DisplayRect]? = nil,
         localScreen: ScreenBounds? = nil,
         peerScreen: ScreenBounds? = nil) {
        self.side = side
        let lDisps: [DisplayRect]
        if let localDisplays, !localDisplays.isEmpty {
            lDisps = localDisplays
        } else if let ls = localScreen {
            lDisps = [DisplayRect(x: ls.originX, y: ls.originY, width: ls.width, height: ls.height)]
        } else {
            lDisps = [.defaultDisplay]
        }
        let pDisps: [DisplayRect]
        if let peerDisplays, !peerDisplays.isEmpty {
            pDisps = peerDisplays
            self.hasReceivedPeerDisplays = true
        } else if let ps = peerScreen {
            pDisps = [DisplayRect(x: ps.originX, y: ps.originY, width: ps.width, height: ps.height)]
        } else {
            pDisps = [.defaultDisplay]
        }
        self.localDisplays = lDisps
        self.peerDisplays = pDisps
        self.allowVerticalCrossing = allowVerticalCrossing
        self.layoutVersion = layoutVersion
        let initialEdge = peerEdge ?? PeerEdge.defaultFor(side: side)
        self.preferredInitialEdge = initialEdge

        if let ox = peerOffsetX, let oy = peerOffsetY {
            self.peerOffsetX = ox
            self.peerOffsetY = oy
            self.hasExplicit2DOffset = true
        } else {
            let preset = Self.computePresetOffset(for: initialEdge, localDisplays: lDisps, peerDisplays: pDisps)
            self.peerOffsetX = preset.0
            self.peerOffsetY = preset.1
            self.hasExplicit2DOffset = false
        }
        self.rebuildCachedSeams()
    }

    /// Approximate cardinal edge of Peer's primary display relative to Local's primary display.
    var peerEdge: PeerEdge {
        let lm = localDisplays.first ?? .defaultDisplay
        let pm = (peerDisplays.first ?? .defaultDisplay).translated(dx: peerOffsetX, dy: peerOffsetY)
        let dx = pm.midX - lm.midX
        let dy = pm.midY - lm.midY
        if abs(dx) >= abs(dy) {
            return dx >= 0 ? .right : .left
        } else {
            return dy >= 0 ? .bottom : .top
        }
    }

    /// Returns cached active crossing seam segments in local coordinates (zero-alloc on 120Hz hot path).
    func sharedSeams() -> [SharedSeam] {
        cachedSeams
    }

    private func rebuildCachedSeams() {
        var result: [SharedSeam] = []
        let peerInLocal = peerDisplays.map { $0.translated(dx: peerOffsetX, dy: peerOffsetY) }
        let tol = 12.0
        for l in localDisplays {
            for p in peerInLocal {
                if abs(p.minX - l.maxX) <= tol {
                    let y1 = max(l.minY, p.minY)
                    let y2 = min(l.maxY, p.maxY)
                    if y2 - y1 >= 4 {
                        result.append(SharedSeam(isVerticalSeam: true, x1: l.maxX, y1: y1, x2: l.maxX, y2: y2))
                    }
                }
                if abs(p.maxX - l.minX) <= tol {
                    let y1 = max(l.minY, p.minY)
                    let y2 = min(l.maxY, p.maxY)
                    if y2 - y1 >= 4 {
                        result.append(SharedSeam(isVerticalSeam: true, x1: l.minX, y1: y1, x2: l.minX, y2: y2))
                    }
                }
                if allowVerticalCrossing {
                    if abs(p.maxY - l.minY) <= tol {
                        let x1 = max(l.minX, p.minX)
                        let x2 = min(l.maxX, p.maxX)
                        if x2 - x1 >= 4 {
                            result.append(SharedSeam(isVerticalSeam: false, x1: x1, y1: l.minY, x2: x2, y2: l.minY))
                        }
                    }
                    if abs(p.minY - l.maxY) <= tol {
                        let x1 = max(l.minX, p.minX)
                        let x2 = min(l.maxX, p.maxX)
                        if x2 - x1 >= 4 {
                            result.append(SharedSeam(isVerticalSeam: false, x1: x1, y1: l.maxY, x2: x2, y2: l.maxY))
                        }
                    }
                }
            }
        }
        cachedSeams = result
    }

    // MARK: - 2D Geometry & Snapping

    private static func rectsOverlap(_ a: DisplayRect, _ b: DisplayRect, eps: Double = 0.5) -> Bool {
        min(a.maxX, b.maxX) - max(a.minX, b.minX) > eps &&
        min(a.maxY, b.maxY) - max(a.minY, b.minY) > eps
    }

    private static func hasAnyOverlap(local: [DisplayRect], peer: [DisplayRect], dx: Double, dy: Double) -> Bool {
        for l in local {
            for p in peer {
                if rectsOverlap(l, p.translated(dx: dx, dy: dy)) { return true }
            }
        }
        return false
    }

    /// Computes a clean, non-overlapping flush placement aligning the two Macs' primary displays.
    static func computePresetOffset(for edge: PeerEdge,
                                    localDisplays: [DisplayRect],
                                    peerDisplays: [DisplayRect]) -> (Double, Double) {
        let lm = localDisplays.first ?? .defaultDisplay
        let pm = peerDisplays.first ?? .defaultDisplay
        let lUnion = ScreenBounds.union(of: localDisplays)
        let pUnion = ScreenBounds.union(of: peerDisplays)

        var dx: Double
        var dy: Double
        switch edge {
        case .right:
            dx = lm.maxX - pm.minX
            dy = lm.minY - pm.minY
            // If an external display on either Mac still overlaps, push cleanly right until flush.
            for _ in 0..<8 where hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx, dy: dy) {
                var push = 0.0
                for l in localDisplays {
                    for p in peerDisplays {
                        let pt = p.translated(dx: dx, dy: dy)
                        if rectsOverlap(l, pt) { push = max(push, l.maxX - pt.minX) }
                    }
                }
                guard push > 0.5 else { break }
                dx += push
            }
        case .left:
            dx = lm.minX - pm.maxX
            dy = lm.minY - pm.minY
            for _ in 0..<8 where hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx, dy: dy) {
                var push = 0.0
                for l in localDisplays {
                    for p in peerDisplays {
                        let pt = p.translated(dx: dx, dy: dy)
                        if rectsOverlap(l, pt) { push = max(push, pt.maxX - l.minX) }
                    }
                }
                guard push > 0.5 else { break }
                dx -= push
            }
        case .top:
            dx = (lUnion.originX + lUnion.width * 0.5) - (pUnion.originX + pUnion.width * 0.5)
            dy = lUnion.minY - pUnion.maxY
        case .bottom:
            dx = (lUnion.originX + lUnion.width * 0.5) - (pUnion.originX + pUnion.width * 0.5)
            dy = lUnion.maxY - pUnion.minY
        }
        return (dx.rounded(), dy.rounded())
    }

    /// Resolves any overlap with `localDisplays` and snaps `peerDisplays` flush to the closest
    /// touching edge (with gentle magnetic alignment to matching screen edges), just like macOS Displays Arrangement.
    func snapPeerOffset(candidateX: Double, candidateY: Double) -> (Double, Double) {
        var dx = candidateX
        var dy = candidateY

        // 1. Resolve strict overlap by minimum-displacement push-out along X or Y.
        for _ in 0..<8 {
            var bestMove: (Double, Double, Double)? // (moveX, moveY, dist)
            var overlapping = false
            for l in localDisplays {
                for p in peerDisplays {
                    let pt = p.translated(dx: dx, dy: dy)
                    guard Self.rectsOverlap(l, pt) else { continue }
                    overlapping = true
                    let candidates: [(Double, Double)] = [
                        (l.maxX - pt.minX, 0),   // push right
                        (l.minX - pt.maxX, 0),   // push left
                        (0, l.minY - pt.maxY),   // push up
                        (0, l.maxY - pt.minY),   // push down
                    ]
                    for (mx, my) in candidates {
                        let dist = abs(mx) + abs(my)
                        if bestMove == nil || dist < bestMove!.2 {
                            bestMove = (mx, my, dist)
                        }
                    }
                }
            }
            guard overlapping, let m = bestMove else { break }
            dx += m.0
            dy += m.1
        }
        // Fallback if complex multi-display concavity still overlaps: push away from local union center.
        if Self.hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx, dy: dy) {
            let lm = localDisplays.first ?? .defaultDisplay
            let pm = (peerDisplays.first ?? .defaultDisplay).translated(dx: dx, dy: dy)
            let edge: PeerEdge = abs(pm.midX - lm.midX) >= abs(pm.midY - lm.midY)
                ? (pm.midX >= lm.midX ? .right : .left)
                : (pm.midY >= lm.midY ? .bottom : .top)
            return Self.computePresetOffset(for: edge, localDisplays: localDisplays, peerDisplays: peerDisplays)
        }

        // 2. Snap flush to closest touching edge so the two Macs never float detached.
        var bestSnap: (sx: Double, sy: Double, dist: Double, horizontalTouch: Bool)?
        for l in localDisplays {
            for p in peerDisplays {
                let pt = p.translated(dx: dx, dy: dy)
                // Peer to right of local (overlap on Y or close)
                let yOverlap = min(l.maxY, pt.maxY) - max(l.minY, pt.minY)
                let xOverlap = min(l.maxX, pt.maxX) - max(l.minX, pt.minX)

                if yOverlap > -180 {
                    let gapR = l.maxX - pt.minX
                    let dR = abs(gapR) + max(0, -yOverlap)
                    if !Self.hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx + gapR, dy: dy) {
                        if bestSnap == nil || dR < bestSnap!.dist {
                            bestSnap = (gapR, 0, dR, true)
                        }
                    }
                    let gapL = l.minX - pt.maxX
                    let dL = abs(gapL) + max(0, -yOverlap)
                    if !Self.hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx + gapL, dy: dy) {
                        if bestSnap == nil || dL < bestSnap!.dist {
                            bestSnap = (gapL, 0, dL, true)
                        }
                    }
                }
                if xOverlap > -180 {
                    let gapT = l.minY - pt.maxY
                    let dT = abs(gapT) + max(0, -xOverlap)
                    if !Self.hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx, dy: dy + gapT) {
                        if bestSnap == nil || dT < bestSnap!.dist {
                            bestSnap = (0, gapT, dT, false)
                        }
                    }
                    let gapB = l.maxY - pt.minY
                    let dB = abs(gapB) + max(0, -xOverlap)
                    if !Self.hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx, dy: dy + gapB) {
                        if bestSnap == nil || dB < bestSnap!.dist {
                            bestSnap = (0, gapB, dB, false)
                        }
                    }
                }
            }
        }
        if let snap = bestSnap {
            dx += snap.sx
            dy += snap.sy

            // 3. Gentle magnetic alignment (<= 45pt) to matching perpendicular edges (e.g. y == 0).
            let mag = 45.0
            if snap.horizontalTouch {
                var bestDy: Double?
                for l in localDisplays {
                    for p in peerDisplays {
                        let pt = p.translated(dx: dx, dy: dy)
                        for delta in [l.minY - pt.minY, l.maxY - pt.maxY, l.minY - pt.maxY, l.maxY - pt.minY] {
                            if abs(delta) <= mag,
                               !Self.hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx, dy: dy + delta),
                               bestDy == nil || abs(delta) < abs(bestDy!) {
                                bestDy = delta
                            }
                        }
                    }
                }
                if let mdy = bestDy { dy += mdy }
            } else {
                var bestDx: Double?
                for l in localDisplays {
                    for p in peerDisplays {
                        let pt = p.translated(dx: dx, dy: dy)
                        for delta in [l.minX - pt.minX, l.maxX - pt.maxX, l.minX - pt.maxX, l.maxX - pt.minX] {
                            if abs(delta) <= mag,
                               !Self.hasAnyOverlap(local: localDisplays, peer: peerDisplays, dx: dx + delta, dy: dy),
                               bestDx == nil || abs(delta) < abs(bestDx!) {
                                bestDx = delta
                            }
                        }
                    }
                }
                if let mdx = bestDx { dx += mdx }
            }
        }

        dx = max(-20000, min(20000, dx.rounded()))
        dy = max(-20000, min(20000, dy.rounded()))
        return (dx, dy)
    }

    // MARK: - Display & Layout Updates

    func updateLocalDisplays(_ displays: [DisplayRect]) {
        guard !displays.isEmpty else { return }
        localDisplays = displays
        if !hasExplicit2DOffset {
            let preset = Self.computePresetOffset(for: preferredInitialEdge,
                                                  localDisplays: localDisplays,
                                                  peerDisplays: peerDisplays)
            peerOffsetX = preset.0
            peerOffsetY = preset.1
        }
        rebuildCachedSeams()
        if peerConnected {
            sendReliable(.setDisplays(displays: localDisplays))
        }
        onStateChanged?()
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
        if let newScreen, newScreen.width >= 320, newScreen.height >= 200, !hasReceivedPeerDisplays {
            peerDisplays = [DisplayRect(x: newScreen.originX, y: newScreen.originY,
                                        width: newScreen.width, height: newScreen.height)]
            if !hasExplicit2DOffset {
                let preset = Self.computePresetOffset(for: preferredInitialEdge,
                                                      localDisplays: localDisplays,
                                                      peerDisplays: peerDisplays)
                peerOffsetX = preset.0
                peerOffsetY = preset.1
            }
            rebuildCachedSeams()
        }
        if state == .local {
            adoptEpoch(peerEpoch)
        }
        peerConnected = connected
        if !connected {
            forceReleaseToLocal(notifyPeer: false)
            onHostAction?(.showLocalCursor)
        } else if !wasConnected {
            // Always send our exact physical display rectangles immediately upon connect.
            sendReliable(.setDisplays(displays: localDisplays))
            if hasExplicit2DOffset && layoutVersion > 0 {
                sendLayoutToPeer()
            }
        }
        onStateChanged?()
    }

    private func sendLayoutToPeer() {
        guard peerConnected else { return }
        let peerOx = Int16(max(-32000, min(32000, Int((-peerOffsetX).rounded()))))
        let peerOy = Int16(max(-32000, min(32000, Int((-peerOffsetY).rounded()))))
        sendReliable(.setLayout(peerOffsetX: peerOx, peerOffsetY: peerOy,
                                allowVerticalCrossing: allowVerticalCrossing,
                                layoutVersion: layoutVersion))
    }

    /// Sets an exact 2D peer offset (snapped cleanly to avoid overlaps) and broadcasts mirrored offset to peer.
    func setLocalPeerOffset(dx: Double, dy: Double, allowVertical: Bool? = nil, broadcast: Bool = true) {
        if state != .local {
            forceReleaseToLocal(notifyPeer: true)
        }
        let snapped = snapPeerOffset(candidateX: dx, candidateY: dy)
        let nowMs = UInt64(max(1.0, Date().timeIntervalSince1970 * 1000.0))
        let newVersion = max(layoutVersion + 1, nowMs)
        peerOffsetX = snapped.0
        peerOffsetY = snapped.1
        if let allowVertical { allowVerticalCrossing = allowVertical }
        hasExplicit2DOffset = true
        layoutVersion = newVersion
        rebuildCachedSeams()

        let ox16 = Int16(max(-32000, min(32000, Int(peerOffsetX.rounded()))))
        let oy16 = Int16(max(-32000, min(32000, Int(peerOffsetY.rounded()))))
        onLayoutChanged?(ox16, oy16, allowVerticalCrossing, layoutVersion)
        if broadcast && peerConnected {
            sendLayoutToPeer()
        }
        onStateChanged?()
    }

    /// Preset alignment on left/right/top/bottom edge of primary displays.
    func setLocalPeerEdge(_ newEdge: PeerEdge, broadcast: Bool = true) {
        preferredInitialEdge = newEdge
        let preset = Self.computePresetOffset(for: newEdge, localDisplays: localDisplays, peerDisplays: peerDisplays)
        setLocalPeerOffset(dx: preset.0, dy: preset.1, broadcast: broadcast)
    }

    func setAllowVerticalCrossing(_ allow: Bool, broadcast: Bool = true) {
        setLocalPeerOffset(dx: peerOffsetX, dy: peerOffsetY, allowVertical: allow, broadcast: broadcast)
    }

    /// One-click convenience for swapping two Macs' physical desk positions (left<->right or top<->bottom).
    func swapRelativePosition() {
        setLocalPeerEdge(peerEdge.opposite, broadcast: true)
    }

    /// Called when a brand-new mutually confirmed peer session begins (e.g. peer rebooted).
    func resetForNewSession() {
        forceReleaseToLocal(notifyPeer: false)
        hasReceivedPeerDisplays = false
        nextMoveSeq = 1
        nextScrollSeq = 1
        nextReliableSeq = 1
        lastAppliedMoveEpoch = 0
        lastAppliedMoveSeq = 0
        lastAppliedScrollEpoch = 0
        lastAppliedScrollSeq = 0
        expectedReliableSeq = 1
        pendingReliable.removeAll()
        pendingFutureMove = nil
    }

    func emergencyRelease() {
        forceReleaseToLocal(notifyPeer: true)
        onHostAction?(.showLocalCursor)
    }

    private func clampToNearestLocal(_ x: Double, _ y: Double, inset: Double = 6) -> (Double, Double) {
        if let d = localDisplays.first(where: { $0.contains(x, y, margin: 2) }) {
            return d.clamped(x, y, inset: inset)
        }
        let nearest = localDisplays.min(by: { $0.distanceSquared(to: x, y) < $1.distanceSquared(to: x, y) }) ?? .defaultDisplay
        return nearest.clamped(x, y, inset: inset)
    }

    private func clampToNearestPeer(_ x: Double, _ y: Double, inset: Double = 0) -> (Double, Double) {
        if let d = peerDisplays.first(where: { $0.contains(x, y, margin: 1) }) {
            return d.clamped(x, y, inset: inset)
        }
        let nearest = peerDisplays.min(by: { $0.distanceSquared(to: x, y) < $1.distanceSquared(to: x, y) }) ?? .defaultDisplay
        return nearest.clamped(x, y, inset: inset)
    }

    private func forceReleaseToLocal(notifyPeer: Bool) {
        switch state {
        case .local:
            return
        case .controllingRemote:
            let leaveEpoch = currentEpoch
            if notifyPeer && peerConnected {
                sendReliable(.leave(epoch: leaveEpoch, x16: toCoord16(remoteX), y16: toCoord16(remoteY)))
            }
            let (localX, localY) = clampToNearestLocal(remoteX + peerOffsetX, remoteY + peerOffsetY, inset: 8)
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

    // MARK: - 2D Edge-Crossing Hit Detection

    private func pointInAny(_ x: Double, _ y: Double, displays: [DisplayRect], margin: Double = 0) -> Bool {
        displays.contains { $0.contains(x, y, margin: margin) }
    }

    /// Determines if local mouse movement crosses an actual outer boundary into an adjacent peer display.
    /// Returns both the peer entry coordinate `(peerX, peerY)` and the exact local edge point `(parkX, parkY)`
    /// so fast external mouse flicks visually reach the exact crossing edge before hiding.
    private func findCrossOutTarget(localX: Double, localY: Double,
                                    deltaX: Double, deltaY: Double) -> (peerX: Double, peerY: Double, parkX: Double, parkY: Double)? {
        let curDisp = localDisplays.first(where: { $0.contains(localX, localY, margin: 2.0) })
            ?? localDisplays.min(by: { $0.distanceSquared(to: localX, localY) < $1.distanceSquared(to: localX, localY) })
            ?? .defaultDisplay

        let seamTol = 12.0
        let cornerTol = 240.0

        // 1. Right edge of curDisp
        if localX >= curDisp.maxX - 1.5 && deltaX > 0 &&
            !pointInAny(curDisp.maxX + 2.0, localY, displays: localDisplays) {
            let (pkX, pkY) = curDisp.clamped(curDisp.maxX - 1.0, localY + deltaY)
            let facing = peerDisplays.filter { abs(($0.minX + peerOffsetX) - curDisp.maxX) <= seamTol }
            if let direct = facing.first(where: {
                let py = localY - peerOffsetY
                return py >= $0.minY - 2.0 && py <= $0.maxY + 2.0
            }) {
                let (_, cy) = direct.clamped(direct.minX + 3.0, localY - peerOffsetY + deltaY)
                let (cx, _) = direct.clamped(direct.minX + 3.0 + max(0, deltaX), cy)
                return (cx, cy, pkX, pkY)
            }
            if let near = facing.min(by: {
                $0.distanceSquared(to: $0.minX, localY - peerOffsetY) < $1.distanceSquared(to: $1.minX, localY - peerOffsetY)
            }) {
                let dist = sqrt(near.distanceSquared(to: near.minX, localY - peerOffsetY))
                if dist <= cornerTol {
                    let (cx, cy) = near.clamped(near.minX + 3.0 + max(0, deltaX), localY - peerOffsetY)
                    return (cx, cy, pkX, pkY)
                }
            }
        }

        // 2. Left edge of curDisp
        if localX <= curDisp.minX + 1.5 && deltaX < 0 &&
            !pointInAny(curDisp.minX - 2.0, localY, displays: localDisplays) {
            let (pkX, pkY) = curDisp.clamped(curDisp.minX, localY + deltaY)
            let facing = peerDisplays.filter { abs(($0.maxX + peerOffsetX) - curDisp.minX) <= seamTol }
            if let direct = facing.first(where: {
                let py = localY - peerOffsetY
                return py >= $0.minY - 2.0 && py <= $0.maxY + 2.0
            }) {
                let (_, cy) = direct.clamped(direct.maxX - 4.0, localY - peerOffsetY + deltaY)
                let (cx, _) = direct.clamped(direct.maxX - 4.0 + min(0, deltaX), cy)
                return (cx, cy, pkX, pkY)
            }
            if let near = facing.min(by: {
                $0.distanceSquared(to: $0.maxX, localY - peerOffsetY) < $1.distanceSquared(to: $1.maxX, localY - peerOffsetY)
            }) {
                let dist = sqrt(near.distanceSquared(to: near.maxX, localY - peerOffsetY))
                if dist <= cornerTol {
                    let (cx, cy) = near.clamped(near.maxX - 4.0 + min(0, deltaX), localY - peerOffsetY)
                    return (cx, cy, pkX, pkY)
                }
            }
        }

        if allowVerticalCrossing {
            // 3. Top edge of curDisp (strict horizontal overlap so menu bar outside overhang never crosses)
            if localY <= curDisp.minY + 1.5 && deltaY < 0 &&
                !pointInAny(localX, curDisp.minY - 2.0, displays: localDisplays) {
                let (pkX, pkY) = curDisp.clamped(localX + deltaX, curDisp.minY)
                let facing = peerDisplays.filter { abs(($0.maxY + peerOffsetY) - curDisp.minY) <= seamTol }
                if let direct = facing.first(where: {
                    let px = localX - peerOffsetX
                    return px >= $0.minX - 2.0 && px <= $0.maxX + 2.0
                }) {
                    let (cx, _) = direct.clamped(localX - peerOffsetX + deltaX, direct.maxY - 4.0)
                    let (_, cy) = direct.clamped(cx, direct.maxY - 4.0 + min(0, deltaY))
                    return (cx, cy, pkX, pkY)
                }
            }

            // 4. Bottom edge of curDisp (strict horizontal overlap)
            if localY >= curDisp.maxY - 1.5 && deltaY > 0 &&
                !pointInAny(localX, curDisp.maxY + 2.0, displays: localDisplays) {
                let (pkX, pkY) = curDisp.clamped(localX + deltaX, curDisp.maxY - 1.0)
                let facing = peerDisplays.filter { abs(($0.minY + peerOffsetY) - curDisp.maxY) <= seamTol }
                if let direct = facing.first(where: {
                    let px = localX - peerOffsetX
                    return px >= $0.minX - 2.0 && px <= $0.maxX + 2.0
                }) {
                    let (cx, _) = direct.clamped(localX - peerOffsetX + deltaX, direct.minY + 3.0)
                    let (_, cy) = direct.clamped(cx, direct.minY + 3.0 + max(0, deltaY))
                    return (cx, cy, pkX, pkY)
                }
            }
        }

        return nil
    }

    /// Checks if stepping to `(candX, candY)` outside `peerDisplays` returns cleanly to an adjacent local display.
    /// Also returns the exact peer edge exit coordinate `(peerExitX, peerExitY)` so fast flicks back
    /// leave the peer's pointer parked neatly flush at the crossing edge instead of stranded mid-screen.
    private func findReturnToLocalTarget(curPeerDisp: DisplayRect,
                                         candX: Double, candY: Double,
                                         deltaX: Double, deltaY: Double) -> (localX: Double, localY: Double, peerExitX: Double, peerExitY: Double)? {
        let lx = candX + peerOffsetX
        let ly = candY + peerOffsetY
        let seamTol = 12.0
        let cornerTol = 240.0

        // Stepped past left edge of curPeerDisp
        if candX < curPeerDisp.minX && deltaX < 0 {
            let (peX, peY) = curPeerDisp.clamped(curPeerDisp.minX, candY)
            let seamX = curPeerDisp.minX + peerOffsetX
            let facing = localDisplays.filter { abs($0.maxX - seamX) <= seamTol }
            if let direct = facing.first(where: { ly >= $0.minY - 2.0 && ly <= $0.maxY + 2.0 }) {
                let (rx, ry) = direct.clamped(direct.maxX - 6.0, ly)
                return (rx, ry, peX, peY)
            }
            if let near = facing.min(by: { $0.distanceSquared(to: $0.maxX, ly) < $1.distanceSquared(to: $1.maxX, ly) }),
               sqrt(near.distanceSquared(to: near.maxX, ly)) <= cornerTol {
                let (rx, ry) = near.clamped(near.maxX - 6.0, ly)
                return (rx, ry, peX, peY)
            }
        }

        // Stepped past right edge of curPeerDisp
        if candX > curPeerDisp.maxX - 1.0 && deltaX > 0 {
            let (peX, peY) = curPeerDisp.clamped(curPeerDisp.maxX - 1.0, candY)
            let seamX = curPeerDisp.maxX + peerOffsetX
            let facing = localDisplays.filter { abs($0.minX - seamX) <= seamTol }
            if let direct = facing.first(where: { ly >= $0.minY - 2.0 && ly <= $0.maxY + 2.0 }) {
                let (rx, ry) = direct.clamped(direct.minX + 6.0, ly)
                return (rx, ry, peX, peY)
            }
            if let near = facing.min(by: { $0.distanceSquared(to: $0.minX, ly) < $1.distanceSquared(to: $1.minX, ly) }),
               sqrt(near.distanceSquared(to: near.minX, ly)) <= cornerTol {
                let (rx, ry) = near.clamped(near.minX + 6.0, ly)
                return (rx, ry, peX, peY)
            }
        }

        if allowVerticalCrossing {
            // Stepped past bottom edge of curPeerDisp
            if candY > curPeerDisp.maxY - 1.0 && deltaY > 0 {
                let (peX, peY) = curPeerDisp.clamped(candX, curPeerDisp.maxY - 1.0)
                let seamY = curPeerDisp.maxY + peerOffsetY
                let facing = localDisplays.filter { abs($0.minY - seamY) <= seamTol }
                if let direct = facing.first(where: { lx >= $0.minX - 2.0 && lx <= $0.maxX + 2.0 }) {
                    let (rx, ry) = direct.clamped(lx, direct.minY + 6.0)
                    return (rx, ry, peX, peY)
                }
            }
            // Stepped past top edge of curPeerDisp
            if candY < curPeerDisp.minY && deltaY < 0 {
                let (peX, peY) = curPeerDisp.clamped(candX, curPeerDisp.minY)
                let seamY = curPeerDisp.minY + peerOffsetY
                let facing = localDisplays.filter { abs($0.maxY - seamY) <= seamTol }
                if let direct = facing.first(where: { lx >= $0.minX - 2.0 && lx <= $0.maxX + 2.0 }) {
                    let (rx, ry) = direct.clamped(lx, direct.maxY - 6.0)
                    return (rx, ry, peX, peY)
                }
            }
        }

        return nil
    }

    // MARK: - Local Physical HID Events (returns true to SUPPRESS local delivery)

    func handleLocalMouseMove(localX: Double, localY: Double, deltaX: Double, deltaY: Double,
                              flags: UInt64, nowNs: UInt64, isDragEvent: Bool? = nil) -> Bool {
        let cleanFlags = flags & kStandardModifierFlagsMask
        switch state {
        case .local:
            if isDragEvent == false && !localHeldButtons.isEmpty {
                localHeldButtons.removeAll()
            }
            guard peerConnected, !isSharingPaused, nowNs >= edgeCooldownUntilNs,
                  isDragEvent != true, localHeldButtons.isEmpty else { return false }
            guard let target = findCrossOutTarget(localX: localX, localY: localY,
                                                  deltaX: deltaX, deltaY: deltaY) else {
                // Predictive pre-edge Wi-Fi radio wakeup: if cursor is within 240pt of a crossing seam
                // and heading toward it, wake both Macs out of 802.11 Power Save Mode BEFORE crossing!
                if isApproachingCrossingSeam(localX: localX, localY: localY, deltaX: deltaX, deltaY: deltaY) {
                    onNetSend?(.preWakeWiFi)
                }
                return false
            }
            enterRemote(peerEntryX: target.peerX, peerEntryY: target.peerY,
                        localParkX: target.parkX, localParkY: target.parkY, nowNs: nowNs)
            return true

        case .controlledByRemote:
            reclaimAccumPx += hypot(deltaX, deltaY)
            if reclaimAccumPx >= 3.0 {
                reclaimLocalFromRemote()
            }
            return false

        case .controllingRemote:
            let curPeerDisp = peerDisplays.first(where: { $0.contains(remoteX, remoteY, margin: 2.0) })
                ?? peerDisplays.min(by: { $0.distanceSquared(to: remoteX, remoteY) < $1.distanceSquared(to: remoteX, remoteY) })
                ?? .defaultDisplay
            let candX = remoteX + deltaX
            let candY = remoteY + deltaY

            // 1. Inside any physical display of the peer Mac? Move smoothly (handles multi-monitor peer!).
            if let targetDisp = peerDisplays.first(where: {
                candX >= $0.minX && candX <= $0.maxX - 1.0 && candY >= $0.minY && candY <= $0.maxY - 1.0
            }) {
                let (nx, ny) = targetDisp.clamped(candX, candY)
                remoteX = nx
                remoteY = ny
            } else {
                // 2. Stepped outside peer displays: check return to local Mac (when not mid-drag).
                if localButtonsMask == 0 && nowNs >= edgeCooldownUntilNs,
                   let ret = findReturnToLocalTarget(curPeerDisp: curPeerDisp,
                                                     candX: candX, candY: candY,
                                                     deltaX: deltaX, deltaY: deltaY) {
                    leaveRemote(localReturnX: ret.localX, localReturnY: ret.localY,
                                peerExitX: ret.peerExitX, peerExitY: ret.peerExitY, nowNs: nowNs)
                    return true
                }
                // 3. Outer wall of peer with no local screen beyond it: allow smooth corner sliding
                //    (check axis-separated motion across all peer displays before clamping to curPeerDisp).
                if let dX = peerDisplays.first(where: {
                    candX >= $0.minX && candX <= $0.maxX - 1.0 && remoteY >= $0.minY && remoteY <= $0.maxY - 1.0
                }) {
                    let (nx, ny) = dX.clamped(candX, candY)
                    remoteX = nx
                    remoteY = ny
                } else if let dY = peerDisplays.first(where: {
                    remoteX >= $0.minX && remoteX <= $0.maxX - 1.0 && candY >= $0.minY && candY <= $0.maxY - 1.0
                }) {
                    let (nx, ny) = dY.clamped(candX, candY)
                    remoteX = nx
                    remoteY = ny
                } else {
                    let (nx, ny) = curPeerDisp.clamped(candX, candY)
                    remoteX = nx
                    remoteY = ny
                }
            }

            let seq = takeMoveSeq()
            let msg = PeerMessage.mouseMove(
                epoch: currentEpoch,
                moveSeq: seq,
                x16: toCoord16(remoteX),
                y16: toCoord16(remoteY),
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
                x16: toCoord16(remoteX),
                y16: toCoord16(remoteY),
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

    /// Triggered when the controlling Mac detects a Caps Lock (or Globe) input-source switch
    /// while controlling the peer Mac.
    func handleLocalToggleInputSource() -> Bool {
        switch state {
        case .local:
            return false
        case .controlledByRemote:
            reclaimLocalFromRemote()
            return false
        case .controllingRemote:
            sendReliable(.toggleInputSource(epoch: currentEpoch))
            return true
        }
    }

    // MARK: - Control Transitions

    private func isApproachingCrossingSeam(localX: Double, localY: Double, deltaX: Double, deltaY: Double) -> Bool {
        let zone = 240.0
        for seam in sharedSeams() {
            if seam.isVerticalSeam {
                guard localY >= seam.y1 - 240 && localY <= seam.y2 + 240 else { continue }
                let dist = seam.x1 - localX
                if (dist > 1.5 && dist <= zone && deltaX > 0) ||
                   (dist < -1.5 && dist >= -zone && deltaX < 0) {
                    return true
                }
            } else {
                guard localX >= seam.x1 - 2 && localX <= seam.x2 + 2 else { continue }
                let dist = seam.y1 - localY
                if (dist > 1.5 && dist <= zone && deltaY > 0) ||
                   (dist < -1.5 && dist >= -zone && deltaY < 0) {
                    return true
                }
            }
        }
        return false
    }

    private func enterRemote(peerEntryX: Double, peerEntryY: Double,
                             localParkX: Double, localParkY: Double, nowNs: UInt64) {
        bumpEpoch()
        controlSwitches += 1
        state = .controllingRemote
        edgeCooldownUntilNs = nowNs + 60_000_000

        let (cx, cy) = clampToNearestPeer(peerEntryX, peerEntryY)
        remoteX = cx
        remoteY = cy
        localButtonsMask = 0

        // Send `.enter` over Wi-Fi + BLE FIRST (0.05ms) BEFORE running local cursor-hide IPC!
        sendReliable(.enter(epoch: currentEpoch, x16: toCoord16(remoteX), y16: toCoord16(remoteY)))
        onHostAction?(.captureLocalCursor(hide: true, parkX: localParkX, parkY: localParkY))
        onStateChanged?()
    }

    private func leaveRemote(localReturnX: Double, localReturnY: Double,
                             peerExitX: Double, peerExitY: Double, nowNs: UInt64) {
        let leaveEpoch = currentEpoch
        state = .local
        localButtonsMask = 0
        edgeCooldownUntilNs = nowNs + 60_000_000

        sendReliable(.leave(epoch: leaveEpoch, x16: toCoord16(peerExitX), y16: toCoord16(peerExitY)))
        onHostAction?(.releaseLocalCursor(warpX: localReturnX, warpY: localReturnY))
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
            if w >= 320 && h >= 200 && !hasReceivedPeerDisplays {
                peerDisplays = [DisplayRect(x: 0, y: 0, width: Double(w), height: Double(h))]
                if !hasExplicit2DOffset {
                    let preset = Self.computePresetOffset(for: preferredInitialEdge,
                                                          localDisplays: localDisplays,
                                                          peerDisplays: peerDisplays)
                    peerOffsetX = preset.0
                    peerOffsetY = preset.1
                }
                rebuildCachedSeams()
            }
            if state == .local {
                adoptEpoch(peerEpoch)
            }

        case .mouseMove(let epoch, let moveSeq, let x16, let y16, let buttons, let flags):
            if state != .controlledByRemote || epoch != currentEpoch {
                // If this mouseMove belongs to a strictly newer epoch (beat `.enter` by a few ms on UDP),
                // buffer the latest position so `.enter` immediately jumps to it instead of snapping back!
                if epoch > currentEpoch {
                    if pendingFutureMove == nil || epoch > pendingFutureMove!.epoch ||
                        (epoch == pendingFutureMove!.epoch && moveSeq > pendingFutureMove!.moveSeq) {
                        pendingFutureMove = (epoch, moveSeq, x16, y16, buttons, flags, lane)
                    }
                } else {
                    movesDroppedStale += 1
                }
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
            let (x, y) = clampToNearestLocal(fromCoord16(x16), fromCoord16(y16), inset: 0)
            lastRemoteX = x
            lastRemoteY = y
            onHostAction?(.injectMouseMove(x: x, y: y, buttonsMask: buttons, flags: flags & kStandardModifierFlagsMask))

        case .scroll(let epoch, let seq, let cont, let dx, let dy, let sp, let mp, let flags):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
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
        case .enter(let epoch, let x16, let y16):
            let winsTie = (epoch == currentEpoch && side == .right && state == .controllingRemote)
            guard epoch > currentEpoch || winsTie else { return }
            let (entryX, entryY) = clampToNearestLocal(fromCoord16(x16), fromCoord16(y16), inset: 1)
            if state == .controllingRemote {
                localButtonsMask = 0
                onHostAction?(.releaseLocalCursor(warpX: entryX, warpY: entryY))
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

            // If a newer mouseMove for this exact epoch beat `.enter` over UDP, apply it immediately!
            if let buffered = pendingFutureMove, buffered.epoch == currentEpoch {
                pendingFutureMove = nil
                lastAppliedMoveSeq = buffered.moveSeq
                movesApplied += 1
                movesFirstByLane[buffered.lane, default: 0] += 1
                let (bx, by) = clampToNearestLocal(fromCoord16(buffered.x16), fromCoord16(buffered.y16), inset: 0)
                lastRemoteX = bx
                lastRemoteY = by
                onHostAction?(.injectMouseMove(x: bx, y: by, buttonsMask: buffered.buttons, flags: buffered.flags & kStandardModifierFlagsMask))
            } else {
                if let buffered = pendingFutureMove, buffered.epoch <= currentEpoch {
                    pendingFutureMove = nil
                }
                lastRemoteX = entryX
                lastRemoteY = entryY
                onHostAction?(.injectMouseMove(x: entryX, y: entryY, buttonsMask: 0, flags: 0))
            }
            onStateChanged?()

        case .leave(let epoch, let x16, let y16):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            releaseHeldRemoteInputs()
            // Hide this Mac's idle cursor (parked off Menu Bar / Dock) when pointer leaves back
            // to peer, matching Deskflow OSXComputer::leave() so only ONE cursor is visible at a time.
            // Any subsequent .enter or physical trackpad/mouse touch restores it immediately.
            let (ex, ey) = clampToNearestLocal(fromCoord16(x16), fromCoord16(y16), inset: 0)
            state = .local
            onHostAction?(.hidePassiveCursor(nearX: ex, nearY: ey))
            onStateChanged?()

        case .reclaim(let epoch):
            guard epoch >= currentEpoch else { return }
            adoptEpoch(epoch)
            if state == .controllingRemote {
                let (localX, localY) = clampToNearestLocal(remoteX + peerOffsetX, remoteY + peerOffsetY, inset: 8)
                state = .local
                localButtonsMask = 0
                onHostAction?(.releaseLocalCursor(warpX: localX, warpY: localY))
                onStateChanged?()
            }

        case .mouseButton(let epoch, let btn, let isDown, let clicks, let x16, let y16, let flags):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            if isDown { heldRemoteButtons.insert(btn) } else { heldRemoteButtons.remove(btn) }
            let (x, y) = clampToNearestLocal(fromCoord16(x16), fromCoord16(y16), inset: 0)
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

        case .setLayout(let ox, let oy, let allowVert, let newVersion):
            guard newVersion > layoutVersion else { return }
            if state != .local {
                forceReleaseToLocal(notifyPeer: false)
            }
            peerOffsetX = Double(ox)
            peerOffsetY = Double(oy)
            allowVerticalCrossing = allowVert
            hasExplicit2DOffset = true
            layoutVersion = newVersion
            rebuildCachedSeams()
            onLayoutChanged?(ox, oy, allowVert, newVersion)
            onStateChanged?()

        case .setDisplays(let displays):
            guard !displays.isEmpty else { return }
            peerDisplays = displays
            hasReceivedPeerDisplays = true
            if !hasExplicit2DOffset {
                let preset = Self.computePresetOffset(for: preferredInitialEdge,
                                                      localDisplays: localDisplays,
                                                      peerDisplays: peerDisplays)
                peerOffsetX = preset.0
                peerOffsetY = preset.1
            }
            rebuildCachedSeams()
            onStateChanged?()

        case .toggleInputSource(let epoch):
            guard state == .controlledByRemote, epoch == currentEpoch else { return }
            onHostAction?(.toggleInputSource)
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
        let s = nextMoveSeq; nextMoveSeq += 1; return s
    }

    private func takeScrollSeq() -> UInt64 {
        let s = nextScrollSeq; nextScrollSeq += 1; return s
    }

    func telemetrySummary() -> String {
        let wf = movesFirstByLane[.wifi, default: 0]
        let bf = movesFirstByLane[.bluetooth, default: 0]
        return "state=\(state) offset=(\(Int(peerOffsetX)),\(Int(peerOffsetY))) vert=\(allowVerticalCrossing ? 1 : 0) displays=\(localDisplays.count)/\(peerDisplays.count) epoch=\(currentEpoch) moves=\(movesApplied)(wifi-first=\(wf) ble-first=\(bf) stale-drop=\(movesDroppedStale)) rel=\(reliableApplied)(dup=\(reliableDroppedDup)) switches=\(controlSwitches) reclaims=\(physicalReclaims)"
    }
}
