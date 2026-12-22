// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import AppKit
import Foundation

/// Persisted user configuration so Deskflow Peer.app can launch standalone (e.g. from Finder
/// or Login Items) and remember the exact 2D multi-display offset across restarts.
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
    var peerOffsetX: Int16?
    var peerOffsetY: Int16?
    var allowVerticalCrossing: Bool?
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
    let peerOffsetX: Double
    let peerOffsetY: Double
    let allowVerticalCrossing: Bool
    let localDisplays: [DisplayRect]
    let peerDisplays: [DisplayRect]
    let sharedSeams: [SharedSeam]
    let switches: UInt64
    let reclaims: UInt64
    let unackedReliable: Int
    let isPaused: Bool
}

// MARK: - True 2D Multi-Display Interactive Arrangement Canvas

private final class ArrangementCanvasView: NSView {
    var snapshot: PeerUISnapshot? {
        didSet {
            if !draggingPeer { needsDisplay = true }
        }
    }
    var onSnapPreview: ((Double, Double) -> (Double, Double))?
    var onCommitOffset: ((Double, Double) -> Void)?
    var onSwapRequested: (() -> Void)?

    private var draggingPeer = false
    private var dragStartMouse = NSPoint.zero
    private var dragStartOffset = (dx: 0.0, dy: 0.0)
    private var previewOffset = (dx: 0.0, dy: 0.0)
    private var currentScale: CGFloat = 0.06
    private var currentOrigin = NSPoint.zero

    // Flipped Y matches macOS Quartz display coordinates (top = smaller Y, bottom = larger Y)!
    override var isFlipped: Bool { true }

    private func computeTransform(local: [DisplayRect], peer: [DisplayRect],
                                  dx: Double, dy: Double) -> (scale: CGFloat, origin: NSPoint) {
        let all = local + peer.map { $0.translated(dx: dx, dy: dy) }
        guard let first = all.first else { return (0.05, NSPoint(x: bounds.midX, y: bounds.midY)) }
        var minX = first.minX, maxX = first.maxX, minY = first.minY, maxY = first.maxY
        for r in all.dropFirst() {
            minX = min(minX, r.minX); maxX = max(maxX, r.maxX)
            minY = min(minY, r.minY); maxY = max(maxY, r.maxY)
        }
        let worldW = max(1200.0, maxX - minX)
        let worldH = max(900.0, maxY - minY)
        let padX: CGFloat = 26
        let padTop: CGFloat = 18
        let padBot: CGFloat = 28
        let availW = max(80, bounds.width - padX * 2)
        let availH = max(80, bounds.height - padTop - padBot)
        let scale = min(availW / CGFloat(worldW), availH / CGFloat(worldH))
        let drawnW = CGFloat(worldW) * scale
        let drawnH = CGFloat(worldH) * scale
        let ox = padX + (availW - drawnW) * 0.5 - CGFloat(minX) * scale
        let oy = padTop + (availH - drawnH) * 0.5 - CGFloat(minY) * scale
        return (scale, NSPoint(x: ox, y: oy))
    }

    private func toViewRect(_ r: DisplayRect, scale: CGFloat, origin: NSPoint) -> NSRect {
        NSRect(
            x: origin.x + CGFloat(r.x) * scale,
            y: origin.y + CGFloat(r.y) * scale,
            width: CGFloat(r.width) * scale,
            height: CGFloat(r.height) * scale
        )
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let s = snapshot else { return }
        let dx = draggingPeer ? previewOffset.dx : s.peerOffsetX
        let dy = draggingPeer ? previewOffset.dy : s.peerOffsetY
        let (scale, origin) = computeTransform(local: s.localDisplays, peer: s.peerDisplays, dx: dx, dy: dy)
        for p in s.peerDisplays {
            let vr = toViewRect(p.translated(dx: dx, dy: dy), scale: scale, origin: origin)
            addCursorRect(vr, cursor: draggingPeer ? .closedHand : .openHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let s = snapshot else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            onSwapRequested?()
            return
        }
        let (scale, origin) = computeTransform(local: s.localDisplays, peer: s.peerDisplays,
                                               dx: s.peerOffsetX, dy: s.peerOffsetY)
        currentScale = scale
        currentOrigin = origin
        let hitPeer = s.peerDisplays.contains { p in
            toViewRect(p.translated(dx: s.peerOffsetX, dy: s.peerOffsetY), scale: scale, origin: origin).contains(pt)
        }
        if hitPeer {
            draggingPeer = true
            dragStartMouse = pt
            dragStartOffset = (s.peerOffsetX, s.peerOffsetY)
            previewOffset = (s.peerOffsetX, s.peerOffsetY)
            NSCursor.closedHand.push()
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggingPeer, currentScale > 0.001 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let rawDx = dragStartOffset.dx + Double((pt.x - dragStartMouse.x) / currentScale)
        let rawDy = dragStartOffset.dy + Double((pt.y - dragStartMouse.y) / currentScale)
        if let snap = onSnapPreview {
            previewOffset = snap(rawDx, rawDy)
        } else {
            previewOffset = (rawDx.rounded(), rawDy.rounded())
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard draggingPeer else { return }
        draggingPeer = false
        NSCursor.pop()
        let finalOffset = previewOffset
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
        onCommitOffset?(finalOffset.dx, finalOffset.dy)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let bgPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.controlBackgroundColor.setFill()
        bgPath.fill()
        NSColor.separatorColor.withAlphaComponent(0.6).setStroke()
        bgPath.lineWidth = 1
        bgPath.stroke()

        // Subtle alignment grid dots
        NSColor.tertiaryLabelColor.withAlphaComponent(0.20).setFill()
        var gx: CGFloat = 18
        while gx < bounds.width - 12 {
            var gy: CGFloat = 18
            while gy < bounds.height - 20 {
                NSRect(x: gx, y: gy, width: 1.5, height: 1.5).fill()
                gy += 18
            }
            gx += 18
        }

        guard let s = snapshot else { return }
        let activeDx = draggingPeer ? previewOffset.dx : s.peerOffsetX
        let activeDy = draggingPeer ? previewOffset.dy : s.peerOffsetY
        let (scale, origin) = draggingPeer
            ? (currentScale, currentOrigin)
            : computeTransform(local: s.localDisplays, peer: s.peerDisplays, dx: activeDx, dy: activeDy)

        let localActive = s.controlState == .local || s.controlState == .controllingRemote
        let localBorder = NSColor.controlAccentColor.withAlphaComponent(localActive ? 0.95 : 0.45)
        let localFill = NSColor.controlAccentColor.withAlphaComponent(localActive ? 0.16 : 0.08)

        // Draw THIS Mac's physical displays
        for (i, d) in s.localDisplays.enumerated() {
            let vr = toViewRect(d, scale: scale, origin: origin).insetBy(dx: 1, dy: 1)
            let label = i == 0 ? "本机 · 主屏" : "本机 · 副屏\(i)"
            let sub = "\(Int(d.width))×\(Int(d.height))"
            let badge: String? = (i == 0 && s.controlState == .controllingRemote) ? "输出键鼠中" : nil
            drawDisplayCard(rect: vr, title: label, subtitle: sub, fill: localFill, border: localBorder, badge: badge)
        }

        // Draw PEER Mac's physical displays
        let peerAccent = s.peerOnline ? NSColor.systemTeal : NSColor.secondaryLabelColor
        let peerFill = peerAccent.withAlphaComponent(draggingPeer ? 0.25 : (s.peerOnline ? 0.15 : 0.07))
        let peerBorder = peerAccent.withAlphaComponent(s.peerOnline ? 0.92 : 0.45)
        for (i, d) in s.peerDisplays.enumerated() {
            let vr = toViewRect(d.translated(dx: activeDx, dy: activeDy), scale: scale, origin: origin).insetBy(dx: 1, dy: 1)
            let label = i == 0 ? "\(s.peerDisplayName) · 主屏" : "\(s.peerDisplayName) · 外接屏"
            let sub = "\(Int(d.width))×\(Int(d.height))"
            let badge: String?
            if i == 0 {
                badge = s.controlState == .controllingRemote ? "正被控制"
                    : (s.controlState == .controlledByRemote ? "正在控本机" : nil)
            } else {
                badge = nil
            }
            drawDisplayCard(rect: vr, title: label, subtitle: sub, fill: peerFill, border: peerBorder, badge: badge)
        }

        // Draw active crossing seams (computed dynamically during drag too!)
        let seamColor: NSColor = s.isPaused ? .systemOrange : (s.peerOnline ? .systemGreen : .tertiaryLabelColor)
        let seams = computeSeamsForDrawing(local: s.localDisplays, peer: s.peerDisplays,
                                           dx: activeDx, dy: activeDy,
                                           allowVertical: s.allowVerticalCrossing)
        for seam in seams {
            let p1 = NSPoint(x: origin.x + CGFloat(seam.x1) * scale, y: origin.y + CGFloat(seam.y1) * scale)
            let p2 = NSPoint(x: origin.x + CGFloat(seam.x2) * scale, y: origin.y + CGFloat(seam.y2) * scale)
            let seamPath = NSBezierPath()
            seamPath.move(to: p1)
            seamPath.line(to: p2)
            seamPath.lineWidth = 3.5
            seamPath.lineCapStyle = .round
            seamColor.withAlphaComponent(0.9).setStroke()
            seamPath.stroke()
        }

        // Hint footer inside canvas
        let hint = "2D 拖拽「\(s.peerDisplayName)」屏幕组自由对齐 · 绿线 = 实际跨屏边 · 双击互换"
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let hintSize = hint.size(withAttributes: hintAttrs)
        hint.draw(at: NSPoint(x: bounds.midX - hintSize.width / 2, y: bounds.height - 18), withAttributes: hintAttrs)
    }

    private func computeSeamsForDrawing(local: [DisplayRect], peer: [DisplayRect],
                                        dx: Double, dy: Double, allowVertical: Bool) -> [SharedSeam] {
        var result: [SharedSeam] = []
        let peerInLocal = peer.map { $0.translated(dx: dx, dy: dy) }
        let tol = 12.0
        for l in local {
            for p in peerInLocal {
                if abs(p.minX - l.maxX) <= tol {
                    let y1 = max(l.minY, p.minY), y2 = min(l.maxY, p.maxY)
                    if y2 - y1 >= 4 { result.append(SharedSeam(isVerticalSeam: true, x1: l.maxX, y1: y1, x2: l.maxX, y2: y2)) }
                }
                if abs(p.maxX - l.minX) <= tol {
                    let y1 = max(l.minY, p.minY), y2 = min(l.maxY, p.maxY)
                    if y2 - y1 >= 4 { result.append(SharedSeam(isVerticalSeam: true, x1: l.minX, y1: y1, x2: l.minX, y2: y2)) }
                }
                if allowVertical {
                    if abs(p.maxY - l.minY) <= tol {
                        let x1 = max(l.minX, p.minX), x2 = min(l.maxX, p.maxX)
                        if x2 - x1 >= 4 { result.append(SharedSeam(isVerticalSeam: false, x1: x1, y1: l.minY, x2: x2, y2: l.minY)) }
                    }
                    if abs(p.minY - l.maxY) <= tol {
                        let x1 = max(l.minX, p.minX), x2 = min(l.maxX, p.maxX)
                        if x2 - x1 >= 4 { result.append(SharedSeam(isVerticalSeam: false, x1: x1, y1: l.maxY, x2: x2, y2: l.maxY)) }
                    }
                }
            }
        }
        return result
    }

    private func drawDisplayCard(rect: NSRect, title: String, subtitle: String,
                                 fill: NSColor, border: NSColor, badge: String?) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        fill.setFill()
        path.fill()
        border.setStroke()
        path.lineWidth = 1.5
        path.stroke()

        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byTruncatingMiddle

        let titleFontSize: CGFloat = rect.width < 95 ? 9.5 : 11
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: titleFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para,
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: para,
        ]

        let inset = rect.insetBy(dx: 4, dy: 4)
        let centerY = rect.midY
        let titleRect = NSRect(x: inset.minX, y: max(inset.minY, centerY - 15), width: inset.width, height: 15)
        title.draw(in: titleRect, withAttributes: titleAttrs)

        if rect.height >= 36 {
            let subRect = NSRect(x: inset.minX, y: titleRect.maxY + 1, width: inset.width, height: 14)
            subtitle.draw(in: subRect, withAttributes: subAttrs)
        }
        if let badge, rect.height >= 54 {
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9, weight: .medium),
                .foregroundColor: border,
                .paragraphStyle: para,
            ]
            let bRect = NSRect(x: inset.minX, y: rect.maxY - 15, width: inset.width, height: 13)
            badge.draw(in: bRect, withAttributes: badgeAttrs)
        }
    }
}

// MARK: - Main Status & 2D Arrangement Window

private final class PeerWindowController: NSWindowController {
    private let headerDot = NSTextField(labelWithString: "●")
    private let headerTitle = NSTextField(labelWithString: "正在连接…")
    private let controlPill = NSTextField(labelWithString: "本机控制中")
    private let axWarningButton = NSButton(title: "⚠️ 需要辅助功能权限 — 点此打开系统设置（授权后自动生效）", target: nil, action: nil)
    private let wifiCardLabel = NSTextField(wrappingLabelWithString: "Wi-Fi UDP: 等待中")
    private let bleCardLabel = NSTextField(wrappingLabelWithString: "蓝牙 L2CAP: 等待中")
    private let canvas = ArrangementCanvasView()
    private let verticalCheckbox = NSButton(checkboxWithTitle: "允许上下跨屏（如头顶外接屏）", target: nil, action: nil)
    private let edgeSegment = NSSegmentedControl(labels: ["对方在左", "对方在右", "对方在上", "对方在下"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private let swapButton = NSButton(title: "⇄ 交换左右位置", target: nil, action: nil)
    private let pauseButton = NSButton(title: "暂停跨屏", target: nil, action: nil)
    private let releaseButton = NSButton(title: "紧急释放 (⌃⌥⌘⎋)", target: nil, action: nil)
    private let footerLabel = NSTextField(labelWithString: "")

    var onSelectEdge: ((PeerEdge) -> Void)?
    var onSnapPreview: ((Double, Double) -> (Double, Double))?
    var onCommitOffset: ((Double, Double) -> Void)?
    var onToggleVertical: ((Bool) -> Void)?
    var onSwapPosition: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onEmergencyRelease: (() -> Void)?
    var onOpenAccessibilitySettings: (() -> Void)?

    private let edgeOrder: [PeerEdge] = [.left, .right, .top, .bottom]

    init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 476, height: 506),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Deskflow Peer · 双路无主从 2D 布局"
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

        axWarningButton.bezelStyle = .rounded
        axWarningButton.contentTintColor = .systemOrange
        axWarningButton.target = self
        axWarningButton.action = #selector(axWarningClicked)
        axWarningButton.isHidden = true

        let wifiBox = makeCardContainer(wifiCardLabel)
        let bleBox = makeCardContainer(bleCardLabel)
        let lanesRow = NSStackView(views: [wifiBox, bleBox])
        lanesRow.orientation = .horizontal
        lanesRow.distribution = .fillEqually
        lanesRow.spacing = 10

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.heightAnchor.constraint(equalToConstant: 244).isActive = true
        canvas.onSnapPreview = { [weak self] dx, dy in
            self?.onSnapPreview?(dx, dy) ?? (dx, dy)
        }
        canvas.onCommitOffset = { [weak self] dx, dy in self?.onCommitOffset?(dx, dy) }
        canvas.onSwapRequested = { [weak self] in self?.onSwapPosition?() }

        edgeSegment.target = self
        edgeSegment.action = #selector(segmentChanged)
        edgeSegment.segmentStyle = .rounded

        verticalCheckbox.font = NSFont.systemFont(ofSize: 11.5)
        verticalCheckbox.target = self
        verticalCheckbox.action = #selector(verticalToggled)

        let layoutControlsRow = NSStackView(views: [edgeSegment, NSView(), verticalCheckbox])
        layoutControlsRow.orientation = .horizontal
        layoutControlsRow.alignment = .centerY
        layoutControlsRow.spacing = 8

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

        footerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.alignment = .center

        let stack = NSStackView(views: [headerRow, axWarningButton, lanesRow, canvas, layoutControlsRow, btnRow, footerLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 11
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
            layoutControlsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footerLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    @objc private func segmentChanged() {
        let idx = edgeSegment.selectedSegment
        guard edgeOrder.indices.contains(idx) else { return }
        onSelectEdge?(edgeOrder[idx])
    }

    @objc private func verticalToggled() {
        onToggleVertical?(verticalCheckbox.state == .on)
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
        verticalCheckbox.state = s.allowVerticalCrossing ? .on : .off
        pauseButton.title = s.isPaused ? "恢复跨屏" : "暂停跨屏"
        canvas.snapshot = s
        footerLabel.stringValue = "偏移: (\(Int(s.peerOffsetX)), \(Int(s.peerOffsetY))) · 切屏: \(s.switches) · 抢回: \(s.reclaims) · 丢弃旧包: \(s.staleDroppedMoves) · 未确认: \(s.unackedReliable)"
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
    private var uiRefreshPending = false

    private let menuStatusItem = NSMenuItem(title: "状态: 初始化中…", action: nil, keyEquivalent: "")
    private let menuLayoutItem = NSMenuItem(title: "布局: —", action: nil, keyEquivalent: "")
    private let menuVerticalItem = NSMenuItem(title: "允许上下跨屏（头顶外接屏）", action: #selector(toggleVerticalFromMenu), keyEquivalent: "")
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
        // Defer & coalesce AppKit updates off the CGEventTap hot path so screen crossing never stalls!
        guard !uiRefreshPending else { return }
        uiRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.uiRefreshPending = false
            self.refreshUI()
        }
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

        let openItem = NSMenuItem(title: "打开状态与 2D 布局窗口…", action: #selector(openWindow), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let swapItem = NSMenuItem(title: "⇄ 交换两台 Mac 位置", action: #selector(swapPosition), keyEquivalent: "s")
        swapItem.target = self
        menu.addItem(swapItem)

        let posMenu = NSMenu()
        let labels: [(PeerEdge, String)] = [
            (.left, "对方主屏在左侧"),
            (.right, "对方主屏在右侧"),
            (.top, "对方在上方"),
            (.bottom, "对方在下方"),
        ]
        for (edge, title) in labels {
            let sub = NSMenuItem(title: title, action: #selector(selectEdgeFromMenu(_:)), keyEquivalent: "")
            sub.target = self
            sub.tag = Int(edge.rawValue)
            posMenu.addItem(sub)
            edgeMenuItems[edge] = sub
        }
        let posRoot = NSMenuItem(title: "快捷对齐", action: nil, keyEquivalent: "")
        posRoot.submenu = posMenu
        menu.addItem(posRoot)

        menuVerticalItem.target = self
        menu.addItem(menuVerticalItem)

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
        wc.onSnapPreview = { [weak self] dx, dy in
            self?.controller.snapPeerOffset(candidateX: dx, candidateY: dy) ?? (dx, dy)
        }
        wc.onCommitOffset = { [weak self] dx, dy in
            self?.controller.setLocalPeerOffset(dx: dx, dy: dy, broadcast: true)
            self?.refreshUI()
        }
        wc.onToggleVertical = { [weak self] allow in
            self?.controller.setAllowVerticalCrossing(allow, broadcast: true)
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
            peerOffsetX: controller.peerOffsetX,
            peerOffsetY: controller.peerOffsetY,
            allowVerticalCrossing: controller.allowVerticalCrossing,
            localDisplays: controller.localDisplays,
            peerDisplays: controller.peerDisplays,
            sharedSeams: controller.sharedSeams(),
            switches: controller.controlSwitches,
            reclaims: controller.physicalReclaims,
            unackedReliable: t.unackedReliable,
            isPaused: controller.isSharingPaused
        )
    }

    private func layoutSummary(_ s: PeerUISnapshot) -> String {
        let base: String
        switch s.peerEdge {
        case .right: base = "本机在左 ⇄ 对方在右"
        case .left:  base = "对方在左 ⇄ 本机在右"
        case .top:   base = "对方在上 ⇅ 本机在下"
        case .bottom: base = "本机在上 ⇅ 对方在下"
        }
        return s.allowVerticalCrossing ? "\(base) (含上下)" : "\(base) (仅左右)"
    }

    private func refreshUI() {
        let s = makeSnapshot()

        if let btn = statusItem?.button {
            let dotColor: NSColor
            if !s.hidActive || s.isPaused {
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
            btn.toolTip = "Deskflow Peer · \(layoutSummary(s))"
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
        menuLayoutItem.title = "布局: \(layoutSummary(s))"
        menuVerticalItem.state = s.allowVerticalCrossing ? .on : .off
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

    @objc private func toggleVerticalFromMenu() {
        controller.setAllowVerticalCrossing(!controller.allowVerticalCrossing, broadcast: true)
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
