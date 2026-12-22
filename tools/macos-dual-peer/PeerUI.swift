// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import AppKit
import Foundation

/// Persisted user configuration so Deskflow Peer.app can launch standalone (e.g. from Finder
/// or Login Items) and remember the latest swapped relative screen position across restarts.
struct PeerSavedConfig: Codable {
    var keyPath: String
    var side: String
    var peerHost: String?
    var peerName: String?
    var udpListenPort: UInt16
    var udpPeerPort: UInt16
    var bleUUID: String?
    var bleBatchMs: Int
    var wifiOnly: Bool
    var peerEdge: PeerEdge
    var layoutVersion: UInt64

    static var defaultURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Deskflow/peer-config.json")
    }

    static func load(from url: URL = defaultURL) -> PeerSavedConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PeerSavedConfig.self, from: data)
    }

    func save(to url: URL = defaultURL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Snapshot passed to the native AppKit UI at ~2.5 Hz (zero impact on the 120 Hz HID loop).
struct PeerUISnapshot {
    let localName: String
    let peerDisplayName: String
    let peerHost: String
    let hidActive: Bool
    let peerOnline: Bool
    let wifiUp: Bool
    let wifiRttMs: Double?
    let wifiFirstMoves: UInt64
    let wifiTxPackets: UInt64
    let bleUp: Bool
    let bleRssi: Int?
    let bleFirstMoves: UInt64
    let bleCoalesced: UInt64
    let staleDroppedMoves: UInt64
    let controlState: ControlState
    let peerEdge: PeerEdge
    let localScreen: ScreenBounds
    let peerScreen: ScreenBounds
    let switches: UInt64
    let reclaims: UInt64
    let unackedReliable: Int
    let isPaused: Bool
}

// MARK: - Interactive Relative-Position Canvas (Drag Peer Card to Left / Right / Top / Bottom)

private final class ArrangementCanvasView: NSView {
    var snapshot: PeerUISnapshot? {
        didSet { needsDisplay = true }
    }
    var onSelectEdge: ((PeerEdge) -> Void)?

    private var draggingPeer = false
    private var dragOffset = NSPoint.zero
    private var dragCenter = NSPoint.zero
    private var hoverSnapEdge: PeerEdge?

    override var isFlipped: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        let (_, peerRect) = computeRects(for: snapshot?.peerEdge ?? .right)
        addCursorRect(peerRect, cursor: draggingPeer ? .closedHand : .openHand)
    }

    private func scaledCardSize(for screen: ScreenBounds, maxW: CGFloat, maxH: CGFloat) -> NSSize {
        let aspect = max(0.75, min(1.9, CGFloat(screen.width / max(1.0, screen.height))))
        var w = maxW
        var h = w / aspect
        if h > maxH {
            h = maxH
            w = h * aspect
        }
        return NSSize(width: round(w), height: round(h))
    }

    private func computeRects(for edge: PeerEdge) -> (local: NSRect, peer: NSRect) {
        let localBounds = snapshot?.localScreen ?? .defaultBounds
        let peerBounds = snapshot?.peerScreen ?? .defaultBounds
        let maxW: CGFloat = edge.isHorizontal ? 132 : 114
        let maxH: CGFloat = edge.isHorizontal ? 96 : 70
        let localSize = scaledCardSize(for: localBounds, maxW: maxW, maxH: maxH)
        let peerSize = scaledCardSize(for: peerBounds, maxW: maxW, maxH: maxH)
        let gap: CGFloat = 14
        let cx = bounds.midX
        let cy = bounds.midY

        switch edge {
        case .right:
            let totalW = localSize.width + gap + peerSize.width
            let leftX = round(cx - totalW / 2)
            let local = NSRect(x: leftX, y: round(cy - localSize.height / 2), width: localSize.width, height: localSize.height)
            let peer = NSRect(x: local.maxX + gap, y: round(cy - peerSize.height / 2), width: peerSize.width, height: peerSize.height)
            return (local, peer)
        case .left:
            let totalW = peerSize.width + gap + localSize.width
            let leftX = round(cx - totalW / 2)
            let peer = NSRect(x: leftX, y: round(cy - peerSize.height / 2), width: peerSize.width, height: peerSize.height)
            let local = NSRect(x: peer.maxX + gap, y: round(cy - localSize.height / 2), width: localSize.width, height: localSize.height)
            return (local, peer)
        case .top:
            let totalH = localSize.height + gap + peerSize.height
            let botY = round(cy - totalH / 2)
            let local = NSRect(x: round(cx - localSize.width / 2), y: botY, width: localSize.width, height: localSize.height)
            let peer = NSRect(x: round(cx - peerSize.width / 2), y: local.maxY + gap, width: peerSize.width, height: peerSize.height)
            return (local, peer)
        case .bottom:
            let totalH = peerSize.height + gap + localSize.height
            let botY = round(cy - totalH / 2)
            let peer = NSRect(x: round(cx - peerSize.width / 2), y: botY, width: peerSize.width, height: peerSize.height)
            let local = NSRect(x: round(cx - localSize.width / 2), y: peer.maxY + gap, width: localSize.width, height: localSize.height)
            return (local, peer)
        }
    }

    private func closestEdge(to point: NSPoint, localCenter: NSPoint) -> PeerEdge {
        let dx = point.x - localCenter.x
        let dy = point.y - localCenter.y
        if abs(dx) >= abs(dy) {
            return dx >= 0 ? .right : .left
        } else {
            return dy >= 0 ? .top : .bottom
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let currentEdge = snapshot?.peerEdge ?? .right
        let (_, peerRect) = computeRects(for: currentEdge)

        if event.clickCount == 2 {
            onSelectEdge?(currentEdge.opposite)
            return
        }

        if peerRect.contains(pt) {
            draggingPeer = true
            dragOffset = NSPoint(x: pt.x - peerRect.midX, y: pt.y - peerRect.midY)
            dragCenter = NSPoint(x: peerRect.midX, y: peerRect.midY)
            hoverSnapEdge = currentEdge
            NSCursor.closedHand.push()
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggingPeer else { return }
        let pt = convert(event.locationInWindow, from: nil)
        dragCenter = NSPoint(x: pt.x - dragOffset.x, y: pt.y - dragOffset.y)
        hoverSnapEdge = closestEdge(to: dragCenter, localCenter: NSPoint(x: bounds.midX, y: bounds.midY))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard draggingPeer else { return }
        draggingPeer = false
        NSCursor.pop()
        let chosen = hoverSnapEdge ?? (snapshot?.peerEdge ?? .right)
        hoverSnapEdge = nil
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
        if chosen != snapshot?.peerEdge {
            onSelectEdge?(chosen)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let activeEdge = hoverSnapEdge ?? snapshot?.peerEdge ?? .right
        let bgPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.controlBackgroundColor.setFill()
        bgPath.fill()
        NSColor.separatorColor.withAlphaComponent(0.6).setStroke()
        bgPath.lineWidth = 1
        bgPath.stroke()

        // Subtle alignment grid dots
        NSColor.tertiaryLabelColor.withAlphaComponent(0.22).setFill()
        var gx: CGFloat = 18
        while gx < bounds.width - 12 {
            var gy: CGFloat = 18
            while gy < bounds.height - 12 {
                NSRect(x: gx, y: gy, width: 1.5, height: 1.5).fill()
                gy += 18
            }
            gx += 18
        }

        let (localRect, snappedPeerRect) = computeRects(for: activeEdge)

        // Draw snap target ghost while dragging
        if draggingPeer {
            let ghostPath = NSBezierPath(roundedRect: snappedPeerRect, xRadius: 9, yRadius: 9)
            NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
            ghostPath.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.75).setStroke()
            ghostPath.lineWidth = 1.5
            let pattern: [CGFloat] = [5, 4]
            ghostPath.setLineDash(pattern, count: 2, phase: 0)
            ghostPath.stroke()
        }

        // Draw active crossing seam between the two screens
        drawCrossingSeam(local: localRect, peer: snappedPeerRect, edge: activeEdge)

        // Draw THIS Mac card
        let localActive = snapshot?.controlState == .local || snapshot?.controlState == .controllingRemote
        let localTitle = "本机"
        let localSub = snapshot.map { "\($0.localName)\n\(Int($0.localScreen.width))×\(Int($0.localScreen.height))" } ?? "This Mac"
        drawScreenCard(
            rect: localRect,
            title: localTitle,
            subtitle: localSub,
            fill: NSColor.controlAccentColor.withAlphaComponent(localActive ? 0.16 : 0.08),
            border: NSColor.controlAccentColor.withAlphaComponent(localActive ? 0.95 : 0.45),
            badge: snapshot?.controlState == .controllingRemote ? "输出键鼠中" : nil
        )

        // Draw PEER Mac card (either snapped or following drag cursor)
        let peerRect: NSRect
        if draggingPeer {
            peerRect = NSRect(
                x: dragCenter.x - snappedPeerRect.width / 2,
                y: dragCenter.y - snappedPeerRect.height / 2,
                width: snappedPeerRect.width,
                height: snappedPeerRect.height
            )
        } else {
            peerRect = snappedPeerRect
        }
        let peerOnline = snapshot?.peerOnline ?? false
        let peerControlled = snapshot?.controlState == .controllingRemote
        let peerControllingUs = snapshot?.controlState == .controlledByRemote
        let peerAccent = peerOnline ? NSColor.systemTeal : NSColor.secondaryLabelColor
        let peerSub = snapshot.map {
            "\($0.peerDisplayName)\n\(Int($0.peerScreen.width))×\(Int($0.peerScreen.height))"
        } ?? "Peer"
        let peerBadge: String? = peerControlled ? "正被控制" : (peerControllingUs ? "正在控本机" : (peerOnline ? "可拖拽调位" : "未连接"))
        drawScreenCard(
            rect: peerRect,
            title: "对方",
            subtitle: peerSub,
            fill: peerAccent.withAlphaComponent(draggingPeer ? 0.24 : (peerOnline ? 0.15 : 0.07)),
            border: peerAccent.withAlphaComponent(peerOnline ? 0.9 : 0.45),
            badge: peerBadge
        )

        // Small hint at bottom-right
        let hint = "拖拽「对方」屏幕调整位置 · 双击一键互换"
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let hintSize = hint.size(withAttributes: hintAttrs)
        hint.draw(at: NSPoint(x: bounds.midX - hintSize.width / 2, y: 6), withAttributes: hintAttrs)
    }

    private func drawCrossingSeam(local: NSRect, peer: NSRect, edge: PeerEdge) {
        let online = snapshot?.peerOnline ?? false
        let paused = snapshot?.isPaused ?? false
        let seamColor: NSColor = paused ? .systemOrange : (online ? .systemGreen : .tertiaryLabelColor)

        let seamRect: NSRect
        let arrow: String
        switch edge {
        case .right:
            let x = (local.maxX + peer.minX) / 2
            let y1 = max(local.minY, peer.minY) + 10
            let y2 = min(local.maxY, peer.maxY) - 10
            seamRect = NSRect(x: x - 1.5, y: y1, width: 3, height: max(12, y2 - y1))
            arrow = "⇄"
        case .left:
            let x = (peer.maxX + local.minX) / 2
            let y1 = max(local.minY, peer.minY) + 10
            let y2 = min(local.maxY, peer.maxY) - 10
            seamRect = NSRect(x: x - 1.5, y: y1, width: 3, height: max(12, y2 - y1))
            arrow = "⇄"
        case .top:
            let y = (local.maxY + peer.minY) / 2
            let x1 = max(local.minX, peer.minX) + 12
            let x2 = min(local.maxX, peer.maxX) - 12
            seamRect = NSRect(x: x1, y: y - 1.5, width: max(12, x2 - x1), height: 3)
            arrow = "⇅"
        case .bottom:
            let y = (peer.maxY + local.minY) / 2
            let x1 = max(local.minX, peer.minX) + 12
            let x2 = min(local.maxX, peer.maxX) - 12
            seamRect = NSRect(x: x1, y: y - 1.5, width: max(12, x2 - x1), height: 3)
            arrow = "⇅"
        }

        let bar = NSBezierPath(roundedRect: seamRect, xRadius: 1.5, yRadius: 1.5)
        seamColor.withAlphaComponent(0.7).setFill()
        bar.fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 12),
            .foregroundColor: seamColor,
        ]
        let s = arrow.size(withAttributes: attrs)
        let pill = NSRect(x: seamRect.midX - 9, y: seamRect.midY - 9, width: 18, height: 18)
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(ovalIn: pill).fill()
        arrow.draw(at: NSPoint(x: seamRect.midX - s.width / 2, y: seamRect.midY - s.height / 2), withAttributes: attrs)
    }

    private func drawScreenCard(rect: NSRect, title: String, subtitle: String,
                                fill: NSColor, border: NSColor, badge: String?) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
        fill.setFill()
        path.fill()
        border.setStroke()
        path.lineWidth = 1.75
        path.stroke()

        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byTruncatingMiddle

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 12.5),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para,
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: para,
        ]

        let inset = rect.insetBy(dx: 6, dy: 6)
        let titleRect = NSRect(x: inset.minX, y: rect.maxY - 22, width: inset.width, height: 17)
        title.draw(in: titleRect, withAttributes: titleAttrs)

        let subRect = NSRect(x: inset.minX, y: rect.midY - 14, width: inset.width, height: 28)
        subtitle.draw(in: subRect, withAttributes: subAttrs)

        if let badge {
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .medium),
                .foregroundColor: border,
                .paragraphStyle: para,
            ]
            let bRect = NSRect(x: inset.minX, y: rect.minY + 4, width: inset.width, height: 14)
            badge.draw(in: bRect, withAttributes: badgeAttrs)
        }
    }
}

// MARK: - Main Status & Arrangement Window

private final class PeerWindowController: NSWindowController {
    private let headerDot = NSTextField(labelWithString: "●")
    private let headerTitle = NSTextField(labelWithString: "正在连接…")
    private let controlPill = NSTextField(labelWithString: "本机控制中")
    private let wifiCardLabel = NSTextField(wrappingLabelWithString: "Wi-Fi UDP: 等待中")
    private let bleCardLabel = NSTextField(wrappingLabelWithString: "蓝牙 L2CAP: 等待中")
    private let canvas = ArrangementCanvasView()
    private let edgeSegment = NSSegmentedControl(labels: ["对方在左", "对方在右", "对方在上", "对方在下"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private let swapButton = NSButton(title: "⇄ 交换两台 Mac 位置", target: nil, action: nil)
    private let pauseButton = NSButton(title: "暂停跨屏", target: nil, action: nil)
    private let releaseButton = NSButton(title: "紧急释放 (⌃⌥⌘⎋)", target: nil, action: nil)
    private let axWarningButton = NSButton(title: "⚠️ 需要辅助功能权限 — 点此打开系统设置（授权后自动生效）", target: nil, action: nil)
    private let footerLabel = NSTextField(labelWithString: "")

    var onSelectEdge: ((PeerEdge) -> Void)?
    var onSwapPosition: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onEmergencyRelease: (() -> Void)?
    var onOpenAccessibilitySettings: (() -> Void)?

    private let edgeOrder: [PeerEdge] = [.left, .right, .top, .bottom]

    init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 456, height: 446),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Deskflow Peer · 双路无主从"
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func makeCardContainer(_ label: NSTextField) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 8
        box.borderWidth = 1
        box.borderColor = NSColor.separatorColor.withAlphaComponent(0.5)
        box.fillColor = NSColor.controlBackgroundColor
        box.contentViewMargins = NSSize(width: 10, height: 8)
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(label)
        if let cv = box.contentView {
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
                label.topAnchor.constraint(equalTo: cv.topAnchor),
                label.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
            ])
        }
        return box
    }

    private func buildUI() {
        guard let root = window?.contentView else { return }

        headerDot.font = NSFont.systemFont(ofSize: 14)
        headerTitle.font = NSFont.boldSystemFont(ofSize: 14)
        controlPill.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        controlPill.textColor = .secondaryLabelColor
        controlPill.alignment = .right

        let headerRow = NSStackView(views: [headerDot, headerTitle, NSView(), controlPill])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6

        let wifiBox = makeCardContainer(wifiCardLabel)
        let bleBox = makeCardContainer(bleCardLabel)
        let lanesRow = NSStackView(views: [wifiBox, bleBox])
        lanesRow.orientation = .horizontal
        lanesRow.distribution = .fillEqually
        lanesRow.spacing = 10

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.heightAnchor.constraint(equalToConstant: 212).isActive = true
        canvas.onSelectEdge = { [weak self] edge in self?.onSelectEdge?(edge) }

        edgeSegment.target = self
        edgeSegment.action = #selector(segmentChanged)
        edgeSegment.segmentStyle = .rounded

        swapButton.bezelStyle = .rounded
        swapButton.keyEquivalent = "s"
        swapButton.keyEquivalentModifierMask = [.command, .shift]
        swapButton.target = self
        swapButton.action = #selector(swapClicked)

        pauseButton.bezelStyle = .rounded
        pauseButton.target = self
        pauseButton.action = #selector(pauseClicked)

        releaseButton.bezelStyle = .rounded
        releaseButton.target = self
        releaseButton.action = #selector(releaseClicked)

        let btnRow = NSStackView(views: [swapButton, pauseButton, releaseButton])
        btnRow.orientation = .horizontal
        btnRow.distribution = .fillProportionally
        btnRow.spacing = 8

        axWarningButton.bezelStyle = .rounded
        axWarningButton.contentTintColor = .systemOrange
        axWarningButton.target = self
        axWarningButton.action = #selector(axWarningClicked)
        axWarningButton.isHidden = true

        footerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.alignment = .center

        let stack = NSStackView(views: [headerRow, axWarningButton, lanesRow, canvas, edgeSegment, btnRow, footerLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            lanesRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            canvas.widthAnchor.constraint(equalTo: stack.widthAnchor),
            btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footerLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    @objc private func segmentChanged() {
        let idx = edgeSegment.selectedSegment
        guard edgeOrder.indices.contains(idx) else { return }
        onSelectEdge?(edgeOrder[idx])
    }

    @objc private func swapClicked() { onSwapPosition?() }
    @objc private func pauseClicked() { onTogglePause?() }
    @objc private func releaseClicked() { onEmergencyRelease?() }
    @objc private func axWarningClicked() { onOpenAccessibilitySettings?() }

    func update(with s: PeerUISnapshot) {
        axWarningButton.isHidden = s.hidActive
        if !s.hidActive {
            headerDot.textColor = .systemOrange
            headerTitle.stringValue = "等待辅助功能权限"
        } else if !s.peerOnline {
            headerDot.textColor = .systemRed
            headerTitle.stringValue = "等待对端连接 (\(s.peerHost))"
        } else if s.wifiUp && s.bleUp {
            headerDot.textColor = .systemGreen
            headerTitle.stringValue = "双路在线 · Wi-Fi + 蓝牙"
        } else if s.wifiUp {
            headerDot.textColor = .systemOrange
            headerTitle.stringValue = "单路在线 · 仅 Wi-Fi"
        } else {
            headerDot.textColor = .systemOrange
            headerTitle.stringValue = "单路在线 · 仅蓝牙"
        }

        if s.isPaused {
            controlPill.stringValue = "已暂停跨屏"
            controlPill.textColor = .systemOrange
        } else {
            switch s.controlState {
            case .local:
                controlPill.stringValue = "本机控制中"
                controlPill.textColor = .secondaryLabelColor
            case .controllingRemote:
                controlPill.stringValue = "正在控制对方 →"
                controlPill.textColor = .systemBlue
            case .controlledByRemote:
                controlPill.stringValue = "← 正被对方控制"
                controlPill.textColor = .systemTeal
            }
        }

        let totalMoves = s.wifiFirstMoves + s.bleFirstMoves
        let wifiPct = totalMoves > 0 ? String(format: "%.1f%%", Double(s.wifiFirstMoves) * 100.0 / Double(totalMoves)) : "-"
        let blePct = totalMoves > 0 ? String(format: "%.1f%%", Double(s.bleFirstMoves) * 100.0 / Double(totalMoves)) : "-"
        let rttText = s.wifiRttMs.map { String(format: "%.1f ms", $0) } ?? "—"
        let rssiText = s.bleRssi.map { "\($0) dBm" } ?? "已连接"

        wifiCardLabel.stringValue = "Wi-Fi UDP · \(s.wifiUp ? "在线" : "离线")\nRTT: \(rttText) · 抢先: \(wifiPct) (\(s.wifiFirstMoves))"
        bleCardLabel.stringValue = "蓝牙 L2CAP · \(s.bleUp ? "在线" : "离线")\n\(s.bleUp ? rssiText : "等待中") · 救场: \(blePct) (\(s.bleFirstMoves)) · 合并 \(s.bleCoalesced)"

        if let segIdx = edgeOrder.firstIndex(of: s.peerEdge) {
            edgeSegment.selectedSegment = segIdx
        }
        pauseButton.title = s.isPaused ? "恢复跨屏" : "暂停跨屏"
        canvas.snapshot = s
        footerLabel.stringValue = "切屏: \(s.switches) · 物理抢回: \(s.reclaims) · 丢弃旧包: \(s.staleDroppedMoves) · 未确认: \(s.unackedReliable)"
    }
}

// MARK: - Menu Bar Controller + App Delegate

final class PeerUIController: NSObject, NSApplicationDelegate {
    private let controller: PeerController
    private let transport: DualTransport
    private let macHID: MacHID?
    private let localHostName: String
    private let peerDisplayName: String
    private let showWindowOnLaunch: Bool
    private let onQuitRequested: () -> Void

    private var statusItem: NSStatusItem?
    private var windowController: PeerWindowController?
    private var refreshTimer: Timer?
    private var axRetryTimer: Timer?

    private let menuStatusItem = NSMenuItem(title: "状态: 初始化中…", action: nil, keyEquivalent: "")
    private let menuLayoutItem = NSMenuItem(title: "布局: —", action: nil, keyEquivalent: "")
    private let menuPauseItem = NSMenuItem(title: "暂停跨屏", action: #selector(togglePause), keyEquivalent: "")
    private var edgeMenuItems: [PeerEdge: NSMenuItem] = [:]

    init(controller: PeerController, transport: DualTransport, macHID: MacHID?,
         peerDisplayName: String?, showWindowOnLaunch: Bool, onQuitRequested: @escaping () -> Void) {
        self.controller = controller
        self.transport = transport
        self.macHID = macHID
        self.localHostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let fallbackPeer = (transport.statusSnapshot().peerHost).replacingOccurrences(of: ".local", with: "")
        self.peerDisplayName = (peerDisplayName?.isEmpty == false) ? peerDisplayName! : fallbackPeer
        self.showWindowOnLaunch = showWindowOnLaunch
        self.onQuitRequested = onQuitRequested
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        setupWindow()
        refreshUI()

        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.refreshUI()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer

        if let hid = macHID, !hid.isActive {
            // Silently poll AXIsProcessTrusted() so granting permission activates CGEventTap automatically.
            let axTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] t in
                guard let self, let hid = self.macHID else { t.invalidate(); return }
                if hid.start(prompt: false) {
                    t.invalidate()
                    self.axRetryTimer = nil
                    self.refreshUI()
                }
            }
            RunLoop.main.add(axTimer, forMode: .common)
            axRetryTimer = axTimer
            openWindow()
        } else if showWindowOnLaunch {
            openWindow()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func notifyStateChanged() {
        refreshUI()
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            let img = NSImage(systemSymbolName: "display.2", accessibilityDescription: "Deskflow Peer")
            img?.isTemplate = true
            btn.image = img
            btn.imagePosition = .imageLeading
        }

        let menu = NSMenu()
        menuStatusItem.isEnabled = false
        menuLayoutItem.isEnabled = false
        menu.addItem(menuStatusItem)
        menu.addItem(menuLayoutItem)
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "打开状态与布局窗口…", action: #selector(openWindow), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let swapItem = NSMenuItem(title: "⇄ 交换两台 Mac 位置", action: #selector(swapPosition), keyEquivalent: "s")
        swapItem.target = self
        menu.addItem(swapItem)

        let posMenu = NSMenu()
        let labels: [(PeerEdge, String)] = [
            (.left, "对方在左侧 (本机在右)"),
            (.right, "对方在右侧 (本机在左)"),
            (.top, "对方在上方 (本机在下)"),
            (.bottom, "对方在下方 (本机在上)"),
        ]
        for (edge, title) in labels {
            let sub = NSMenuItem(title: title, action: #selector(selectEdgeFromMenu(_:)), keyEquivalent: "")
            sub.target = self
            sub.tag = Int(edge.rawValue)
            posMenu.addItem(sub)
            edgeMenuItems[edge] = sub
        }
        let posRoot = NSMenuItem(title: "相对位置", action: nil, keyEquivalent: "")
        posRoot.submenu = posMenu
        menu.addItem(posRoot)

        menu.addItem(.separator())
        menuPauseItem.target = self
        menu.addItem(menuPauseItem)

        let relItem = NSMenuItem(title: "紧急释放光标 (⌃⌥⌘⎋)", action: #selector(emergencyRelease), keyEquivalent: "")
        relItem.target = self
        menu.addItem(relItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 Deskflow Peer", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    private func setupWindow() {
        let wc = PeerWindowController()
        wc.onSelectEdge = { [weak self] edge in
            self?.controller.setLocalPeerEdge(edge, broadcast: true)
            self?.refreshUI()
        }
        wc.onSwapPosition = { [weak self] in
            self?.controller.swapRelativePosition()
            self?.refreshUI()
        }
        wc.onTogglePause = { [weak self] in
            self?.togglePause()
        }
        wc.onEmergencyRelease = { [weak self] in
            self?.emergencyRelease()
        }
        wc.onOpenAccessibilitySettings = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
        windowController = wc
    }

    private func makeSnapshot() -> PeerUISnapshot {
        let t = transport.statusSnapshot()
        return PeerUISnapshot(
            localName: localHostName,
            peerDisplayName: peerDisplayName,
            peerHost: t.peerHost,
            hidActive: macHID?.isActive ?? true,
            peerOnline: t.peerOnline,
            wifiUp: t.wifiUp,
            wifiRttMs: t.wifiRttMs,
            wifiFirstMoves: controller.movesFirstByLane[.wifi, default: 0],
            wifiTxPackets: t.wifiTxPackets,
            bleUp: t.bleUp,
            bleRssi: t.bleRssi,
            bleFirstMoves: controller.movesFirstByLane[.bluetooth, default: 0],
            bleCoalesced: t.bleCoalesced,
            staleDroppedMoves: controller.movesDroppedStale,
            controlState: controller.state,
            peerEdge: controller.peerEdge,
            localScreen: controller.localScreen,
            peerScreen: controller.peerScreen,
            switches: controller.controlSwitches,
            reclaims: controller.physicalReclaims,
            unackedReliable: t.unackedReliable,
            isPaused: controller.isSharingPaused
        )
    }

    private func layoutSummary(_ edge: PeerEdge) -> String {
        switch edge {
        case .right: return "本机在左 ⇄ 对方在右"
        case .left:  return "对方在左 ⇄ 本机在右"
        case .top:   return "对方在上 ⇅ 本机在下"
        case .bottom: return "本机在上 ⇅ 对方在下"
        }
    }

    private func refreshUI() {
        let s = makeSnapshot()

        // Menu bar status dot color
        if let btn = statusItem?.button {
            let dotColor: NSColor
            if s.isPaused {
                dotColor = .systemOrange
            } else if !s.peerOnline {
                dotColor = .systemRed
            } else if s.controlState == .controllingRemote {
                dotColor = .systemBlue
            } else if s.wifiUp && s.bleUp {
                dotColor = .systemGreen
            } else {
                dotColor = .systemOrange
            }
            let dot = NSAttributedString(string: " ●", attributes: [
                .font: NSFont.systemFont(ofSize: 8.5),
                .foregroundColor: dotColor,
                .baselineOffset: 1.0,
            ])
            btn.attributedTitle = dot
            btn.toolTip = "Deskflow Peer · \(layoutSummary(s.peerEdge))"
        }

        if !s.peerOnline {
            menuStatusItem.title = "状态: 离线 (\(s.peerHost))"
        } else {
            let rtt = s.wifiRttMs.map { String(format: " %.0fms", $0) } ?? ""
            let laneText: String
            if s.wifiUp && s.bleUp { laneText = "Wi-Fi\(rtt) + 蓝牙双路在线" }
            else if s.wifiUp { laneText = "仅 Wi-Fi\(rtt)" }
            else { laneText = "仅蓝牙" }
            menuStatusItem.title = "状态: \(laneText)"
        }
        menuLayoutItem.title = "布局: \(layoutSummary(s.peerEdge))"
        menuPauseItem.state = s.isPaused ? .on : .off
        for (edge, item) in edgeMenuItems {
            item.state = (edge == s.peerEdge) ? .on : .off
        }

        if let wc = windowController, wc.window?.isVisible == true {
            wc.update(with: s)
        }
    }

    @objc func openWindow() {
        guard let wc = windowController else { return }
        wc.update(with: makeSnapshot())
        wc.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func swapPosition() {
        controller.swapRelativePosition()
        refreshUI()
    }

    @objc private func selectEdgeFromMenu(_ sender: NSMenuItem) {
        guard let edge = PeerEdge(rawValue: UInt8(sender.tag)) else { return }
        controller.setLocalPeerEdge(edge, broadcast: true)
        refreshUI()
    }

    @objc private func togglePause() {
        controller.isSharingPaused.toggle()
        refreshUI()
    }

    @objc private func emergencyRelease() {
        controller.emergencyRelease()
        refreshUI()
    }

    @objc private func quitApp() {
        onQuitRequested()
    }
}
