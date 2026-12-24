// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Unique tag stamped on every synthetic CGEvent injected by DeskflowPeer so our
/// CGEventTap cleanly distinguishes injected remote events from real physical HID
/// input with zero loopback or infinite ping-pong.
private let kInjectedEventMagic: Int64 = 0x4446_5045_4552_0001

/// Dynamic lookup for macOS private cursor-in-background helper and global warp suppression
/// controls (same idiom as Deskflow OSXComputer.mm).
/// CRITICAL: `CGWarpMouseCursorPosition` uses macOS's GLOBAL suppression interval (default 0.25s = 250ms),
/// NOT a per-CGEventSource property! Without zeroing global suppression, every screen-edge crossing
/// freezes local trackpad/mouse hardware input for 250ms.
private enum CoreGraphicsHelpers {
    typealias DefaultConnFn = @convention(c) () -> UInt32
    typealias SetPropFn = @convention(c) (UInt32, UInt32, CFString, CFTypeRef) -> Int32
    typealias SetSuppIntervalFn = @convention(c) (CFTimeInterval) -> CGError
    typealias SetSuppFilterFn = @convention(c) (UInt32, UInt32) -> CGError
    typealias CursorIsVisibleFn = @convention(c) () -> Bool

    private static let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
    private static let defaultConn: DefaultConnFn? = handle.flatMap { dlsym($0, "_CGSDefaultConnection") }
        .map { unsafeBitCast($0, to: DefaultConnFn.self) }
    private static let setProp: SetPropFn? = handle.flatMap { dlsym($0, "CGSSetConnectionProperty") }
        .map { unsafeBitCast($0, to: SetPropFn.self) }
    private static let setSuppInterval: SetSuppIntervalFn? = handle.flatMap { dlsym($0, "CGSetLocalEventsSuppressionInterval") }
        .map { unsafeBitCast($0, to: SetSuppIntervalFn.self) }
    private static let setSuppFilter: SetSuppFilterFn? = handle.flatMap {
        dlsym($0, "CGSetLocalEventsFilterDuringSuppressionState") ?? dlsym($0, "CGSetLocalEventsFilterDuringSupressionState")
    }.map { unsafeBitCast($0, to: SetSuppFilterFn.self) }
    private static let cursorIsVisibleFn: CursorIsVisibleFn? = handle.flatMap { dlsym($0, "CGCursorIsVisible") }
        .map { unsafeBitCast($0, to: CursorIsVisibleFn.self) }

    static func enableCursorInBackground() {
        guard let connFn = defaultConn, let propFn = setProp else { return }
        let cid = connFn()
        _ = propFn(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    static func isCursorVisible() -> Bool? {
        cursorIsVisibleFn?()
    }

    static func disableGlobalWarpSuppression() {
        // Permit all local mouse/keyboard/system events during any suppression state
        // (mask 0x07 = mouse | keyboard | systemDefined; state 0 = suppressionInterval, 1 = remoteMouseDrag)
        if let filterFn = setSuppFilter {
            _ = filterFn(0x0000_0007, 0)
            _ = filterFn(0x0000_0007, 1)
        }
        if let intervalFn = setSuppInterval {
            _ = intervalFn(0.0)
        }
    }
}

/// Manages macOS Carbon Text Input Source (TIS) toggling so Caps Lock IME switching
/// ("使用大写锁定键切换「ABC」输入法", including WeType/SCIM/third-party IMEs) works
/// identically and instantaneously across both Macs.
private final class InputSourceManager {
    private var lastObservedID: String = ""
    private var lastASCIIID: String?
    private var lastNonASCIIID: String?
    private var expectedSelfTargetID: String?
    private var ignoredTransientID: String?
    private var suppressSelfUntilNs: UInt64 = 0
    private var revertEchoUntilNs: UInt64 = 0
    private var observerToken: NSObjectProtocol?

    var onUnexpectedRemoteSwitch: (() -> Void)?

    func start(shouldForwardLocalSwitch: @escaping () -> Bool) {
        seedFromSystemHistory()
        let cur = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let curID = Self.sourceID(cur)
        lastObservedID = curID
        if Self.isASCIICapable(cur) { lastASCIIID = curID } else { lastNonASCIIID = curID }

        let name = NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        observerToken = DistributedNotificationCenter.default().addObserver(
            forName: name, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let nowNs = peerNowNs()
            let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
            let newID = Self.sourceID(current)
            guard !newID.isEmpty else { return }

            // Ignore echoes caused by our own programmatic TISSelectInputSource (WeType emits 2–3 copies).
            if let expected = self.expectedSelfTargetID, newID == expected, nowNs < self.suppressSelfUntilNs {
                self.lastObservedID = newID
                self.ignoredTransientID = nil
                return
            }
            if let transient = self.ignoredTransientID, newID == transient, nowNs < self.revertEchoUntilNs {
                return
            }
            guard newID != self.lastObservedID else { return }

            if shouldForwardLocalSwitch() {
                // WindowServer handled Caps Lock / Globe below CGEventTap while we are controlling
                // the peer Mac! Revert our own local IME cleanly and forward the toggle to peer.
                let previousID = self.lastObservedID
                self.lastObservedID = newID
                if !previousID.isEmpty, let prevSource = self.findSource(byID: previousID) {
                    self.expectedSelfTargetID = previousID
                    self.ignoredTransientID = newID
                    self.suppressSelfUntilNs = nowNs + 300_000_000
                    self.revertEchoUntilNs = nowNs + 120_000_000
                    self.lastObservedID = previousID
                    _ = TISSelectInputSource(prevSource)
                }
                self.onUnexpectedRemoteSwitch?()
            } else {
                self.lastObservedID = newID
                if Self.isASCIICapable(current) {
                    self.lastASCIIID = newID
                } else {
                    self.lastNonASCIIID = newID
                }
            }
        }
    }

    func stop() {
        if let token = observerToken {
            DistributedNotificationCenter.default().removeObserver(token)
            observerToken = nil
        }
    }

    func toggleASCIIAndIME() {
        let all = Self.selectableKeyboardSources()
        guard all.count >= 2 else { return }
        let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let curID = Self.sourceID(current)
        let curIsASCII = Self.isASCIICapable(current)

        if curIsASCII { lastASCIIID = curID } else { lastNonASCIIID = curID }

        let target: TISInputSource?
        if curIsASCII {
            target = lastNonASCIIID.flatMap { id in all.first { Self.sourceID($0) == id } }
                ?? all.first { !Self.isASCIICapable($0) }
                ?? all.first { Self.sourceID($0) != curID }
        } else {
            target = lastASCIIID.flatMap { id in all.first { Self.sourceID($0) == id } }
                ?? all.first { Self.sourceID($0) == "com.apple.keylayout.ABC" }
                ?? all.first { Self.isASCIICapable($0) }
                ?? all.first { Self.sourceID($0) != curID }
        }
        guard let chosen = target else { return }
        let chosenID = Self.sourceID(chosen)
        expectedSelfTargetID = chosenID
        suppressSelfUntilNs = peerNowNs() + 350_000_000
        lastObservedID = chosenID
        if Self.isASCIICapable(chosen) { lastASCIIID = chosenID } else { lastNonASCIIID = chosenID }
        let status = TISSelectInputSource(chosen)
        peerLog("Toggled input source: \(curID) -> \(chosenID) (status=\(status))")
    }

    private func seedFromSystemHistory() {
        let all = Self.selectableKeyboardSources()
        let byID = Dictionary(uniqueKeysWithValues: all.map { (Self.sourceID($0), $0) })

        // Respect macOS's AppleInputSourceHistory order so WeType vs SCIM and ABC vs U.S. match user's MRU!
        if let history = UserDefaults(suiteName: "com.apple.HIToolbox")?.array(forKey: "AppleInputSourceHistory") as? [[String: Any]] {
            for entry in history {
                let candidateIDs: [String] = [
                    entry["Input Mode"] as? String,
                    entry["Bundle ID"] as? String,
                    (entry["KeyboardLayout Name"] as? String).map { "com.apple.keylayout.\($0.replacingOccurrences(of: ".", with: ""))" },
                ].compactMap { $0 }
                for cid in candidateIDs {
                    if let src = byID[cid] {
                        if Self.isASCIICapable(src) {
                            if lastASCIIID == nil { lastASCIIID = cid }
                        } else {
                            if lastNonASCIIID == nil { lastNonASCIIID = cid }
                        }
                    }
                }
            }
        }
        if lastASCIIID == nil {
            lastASCIIID = all.first(where: { Self.sourceID($0) == "com.apple.keylayout.ABC" }).map(Self.sourceID)
                ?? all.first(where: { Self.isASCIICapable($0) }).map(Self.sourceID)
        }
        if lastNonASCIIID == nil {
            lastNonASCIIID = all.first(where: { !Self.isASCIICapable($0) }).map(Self.sourceID)
        }
    }

    private func findSource(byID id: String) -> TISInputSource? {
        Self.selectableKeyboardSources().first { Self.sourceID($0) == id }
    }

    private static func selectableKeyboardSources() -> [TISInputSource] {
        let filter = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true,
        ] as CFDictionary
        return (TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]) ?? []
    }

    private static func sourceID(_ s: TISInputSource) -> String {
        guard let ptr = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return "" }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private static func isASCIICapable(_ s: TISInputSource) -> Bool {
        guard let ptr = TISGetInputSourceProperty(s, kTISPropertyInputSourceIsASCIICapable) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue())
    }
}

/// Captures local physical HID events via `CGEventTap` and injects remote events via `CGEventPost`.
final class MacHID {
    private let controller: PeerController
    private let eventSource: CGEventSource?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var cursorHideCount = 0
    private var mouseDissociated = false
    private var passiveCursorHidden = false
    private var capturedAnchor: CGPoint?
    private var lastCaptureVerifyNs: UInt64 = 0
    private var lastDriftRelockNs: UInt64 = 0
    private var captureRelockWork: DispatchWorkItem?
    private var passiveHideVerifyWork: DispatchWorkItem?
    private var displayCallbackRegistered = false
    private var lastInjectedPos: CGPoint?
    private var lastActivityWakeNs: UInt64 = 0
    private var activityAssertionID: IOPMAssertionID = 0
    private let powerQueue = DispatchQueue(label: "org.deskflow.peer.power", qos: .utility)
    private let inputSources = InputSourceManager()
    private var lastLocalAlphaShift = false
    private var lastSentToggleIMENs: UInt64 = 0

    init(controller: PeerController) {
        self.controller = controller
        // CRITICAL: Configure localEventsSuppressionInterval = 0 and permit all local events
        // during suppression states so injected events NEVER trigger macOS's default 250ms
        // local-input freeze, keeping instant physical trackpad/keyboard reclaim responsive!
        let src = CGEventSource(stateID: .hidSystemState)
        src?.localEventsSuppressionInterval = 0.0
        let allLocal: CGEventFilterMask = [
            .permitLocalMouseEvents,
            .permitLocalKeyboardEvents,
            .permitSystemDefinedEvents,
        ]
        src?.setLocalEventsFilterDuringSuppressionState(allLocal, state: .eventSuppressionStateSuppressionInterval)
        src?.setLocalEventsFilterDuringSuppressionState(allLocal, state: .eventSuppressionStateRemoteMouseDrag)
        self.eventSource = src
    }

    deinit {
        stop()
    }

    /// Returns all active physical displays in Quartz coordinates, with the main display first.
    static func activeDisplays() -> [DisplayRect] {
        let mainID = CGMainDisplayID()
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            let b = CGDisplayBounds(mainID)
            return [DisplayRect(x: Double(b.origin.x), y: Double(b.origin.y),
                                width: max(320, Double(b.width)), height: max(200, Double(b.height)))]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &ids, &displayCount) == .success else {
            let b = CGDisplayBounds(mainID)
            return [DisplayRect(x: Double(b.origin.x), y: Double(b.origin.y),
                                width: max(320, Double(b.width)), height: max(200, Double(b.height)))]
        }
        // Keep main display at index 0 so both Macs align their primary displays deterministically.
        var ordered: [CGDirectDisplayID] = []
        if ids.contains(mainID) { ordered.append(mainID) }
        for id in ids where id != mainID { ordered.append(id) }
        return ordered.prefix(8).map { id in
            let b = CGDisplayBounds(id)
            return DisplayRect(x: Double(b.origin.x), y: Double(b.origin.y),
                               width: max(320, Double(b.width)), height: max(200, Double(b.height)))
        }
    }

    func refreshDisplayBounds() {
        controller.updateLocalDisplays(Self.activeDisplays())
    }

    private(set) var isActive = false

    func start(prompt: Bool = true) -> Bool {
        if isActive { return true }
        refreshDisplayBounds()
        let trusted: Bool
        if prompt {
            let promptOpts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(promptOpts)
        } else {
            trusted = AXIsProcessTrusted()
        }
        guard trusted else {
            if prompt {
                peerLog("Accessibility permission required: System Settings > Privacy & Security > Accessibility -> enable Deskflow Peer.")
            }
            return false
        }

        let events: [CGEventType] = [
            .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel,
            .keyDown, .keyUp, .flagsChanged,
        ]
        var mask: CGEventMask = 0
        for e in events { mask |= (1 << e.rawValue) }
        // Also observe NX_SYSDEFINED (rawValue 14) ONLY for CapsLock aux-key events; all other sysdefined events pass through untouched.
        mask |= (1 << 14)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let hid = Unmanaged<MacHID>.fromOpaque(userInfo).takeUnretainedValue()
                return hid.handleTapEvent(type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            peerLog("Failed to create CGEventTap (verify Accessibility / Input Monitoring permissions).")
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        if CGDisplayRegisterReconfigurationCallback(Self.displayReconfigCallback, selfPtr) == .success {
            displayCallbackRegistered = true
        }

        // Configure once at startup so crossing transitions do zero extra CGS IPC and zero 250ms warp freeze.
        CoreGraphicsHelpers.enableCursorInBackground()
        CoreGraphicsHelpers.disableGlobalWarpSuppression()

        lastLocalAlphaShift = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
        inputSources.onUnexpectedRemoteSwitch = { [weak self] in
            self?.emitDebouncedToggleIME(reason: "TISNotify")
        }
        inputSources.start { [weak self] in
            self?.controller.state == .controllingRemote
        }

        let b = controller.localScreen
        isActive = true
        peerLog("CGEventTap active (desktop \(Int(b.width))x\(Int(b.height)) @(\(Int(b.originX)),\(Int(b.originY))); emergency release: Ctrl+Opt+Cmd+Esc)")
        return true
    }

    private static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
        let hid = Unmanaged<MacHID>.fromOpaque(userInfo).takeUnretainedValue()
        DispatchQueue.main.async { [weak hid] in
            hid?.refreshDisplayBounds()
        }
    }

    func stop() {
        inputSources.stop()
        restoreCursorAndMouse()
        if displayCallbackRegistered {
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, selfPtr)
            displayCallbackRegistered = false
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
        isActive = false
    }

    func restoreCursorAndMouse() {
        captureRelockWork?.cancel()
        captureRelockWork = nil
        passiveHideVerifyWork?.cancel()
        passiveHideVerifyWork = nil
        passiveCursorHidden = false
        capturedAnchor = nil
        CoreGraphicsHelpers.disableGlobalWarpSuppression()
        if mouseDissociated {
            CGAssociateMouseAndMouseCursorPosition(1)
            mouseDissociated = false
        }
        if cursorHideCount > 0 || CoreGraphicsHelpers.isCursorVisible() == false {
            CoreGraphicsHelpers.enableCursorInBackground()
            while cursorHideCount > 0 {
                CGDisplayShowCursor(CGMainDisplayID())
                cursorHideCount -= 1
            }
            if CoreGraphicsHelpers.isCursorVisible() == false {
                CGDisplayShowCursor(CGMainDisplayID())
            }
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    private func hideLocalCursorOnce(forceRefresh: Bool = false) {
        CoreGraphicsHelpers.enableCursorInBackground()
        // If WindowServer / Dock / another app resurrected cursor visibility while our hide count
        // was already >0, unwind our per-connection hide count first so it never balloons to hundreds.
        if forceRefresh && cursorHideCount > 0 {
            while cursorHideCount > 0 {
                CGDisplayShowCursor(CGMainDisplayID())
                cursorHideCount -= 1
            }
        }
        if cursorHideCount == 0 || CoreGraphicsHelpers.isCursorVisible() == true {
            CGDisplayHideCursor(CGMainDisplayID())
            cursorHideCount += 1
        }
    }

    private func showPassiveCursorIfNeeded() {
        passiveHideVerifyWork?.cancel()
        passiveHideVerifyWork = nil
        guard passiveCursorHidden || (controller.state != .controllingRemote && cursorHideCount > 0) else { return }
        passiveCursorHidden = false
        CoreGraphicsHelpers.enableCursorInBackground()
        while cursorHideCount > 0 {
            CGDisplayShowCursor(CGMainDisplayID())
            cursorHideCount -= 1
        }
        if CoreGraphicsHelpers.isCursorVisible() == false {
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }

    /// Computes a Dock-free, MenuBar-free, HotCorner-free interior anchor in Quartz coordinates.
    /// CRITICAL: Parking a hidden cursor on the macOS Dock (bottom/left/right) or Menu Bar (top)
    /// causes Dock.app / WindowServer to continuously resurrect cursor visibility (`visible=1`),
    /// producing dual visible cursors on top/bottom or Dock-edge layouts.
    private func safeHiddenAnchor(parkX: Double, parkY: Double) -> CGPoint {
        let disp = controller.localDisplays.first(where: { $0.contains(parkX, parkY, margin: 4.0) })
            ?? controller.localDisplays.first
            ?? .defaultDisplay

        var visMinX = disp.minX
        var visMaxX = disp.maxX
        var visMinY = disp.minY
        var visMaxY = disp.maxY

        let screens = NSScreen.screens
        let primaryH = screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        for screen in screens {
            let f = screen.frame
            let qMinX = Double(f.minX)
            let qMaxX = Double(f.maxX)
            let qMinY = Double(primaryH - f.maxY)
            let qMaxY = Double(primaryH - f.minY)
            if abs(qMinX - disp.minX) <= 2.0 && abs(qMaxX - disp.maxX) <= 2.0 &&
               abs(qMinY - disp.minY) <= 2.0 && abs(qMaxY - disp.maxY) <= 2.0 {
                let vf = screen.visibleFrame
                visMinX = Double(vf.minX)
                visMaxX = Double(vf.maxX)
                visMinY = Double(primaryH - vf.maxY)
                visMaxY = Double(primaryH - vf.minY)
                break
            }
        }

        // Stay strictly clear of Dock (both fixed and auto-hide), Menu Bar, Stage Manager,
        // Hot Corners, and window resize borders on all 4 sides.
        let safeMinX = max(disp.minX + 64.0, visMinX + 24.0)
        let safeMaxX = min(disp.maxX - 64.0, visMaxX - 24.0)
        let safeMinY = max(disp.minY + 64.0, visMinY + 24.0)
        let safeMaxY = min(disp.maxY - 110.0, visMaxY - 24.0)

        let x = safeMinX <= safeMaxX ? min(safeMaxX, max(safeMinX, parkX)) : disp.midX
        let y = safeMinY <= safeMaxY ? min(safeMaxY, max(safeMinY, parkY)) : disp.midY
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    /// Re-locks mouse dissociation and cursor hiding immediately if macOS WindowServer (or another
    /// utility / Bluetooth mouse driver) dropped dissociation or un-hid the cursor while `.controllingRemote`.
    /// IMPORTANT: Check the true WindowServer cursor position via `CGEvent(source: nil)?.location`
    /// (NOT the tap's `event.location`, which continues accumulating virtual deltas even while dissociated!).
    private func enforceRemoteCaptureIfNeeded(nowNs: UInt64) {
        guard controller.state == .controllingRemote, let anchor = capturedAnchor else { return }
        guard nowNs >= lastCaptureVerifyNs && (nowNs - lastCaptureVerifyNs) >= 40_000_000 else { return }
        lastCaptureVerifyNs = nowNs

        let trueLoc = CGEvent(source: nil)?.location ?? anchor
        let drifted = abs(Double(trueLoc.x - anchor.x)) >= 1.5 || abs(Double(trueLoc.y - anchor.y)) >= 1.5
        let visible = CoreGraphicsHelpers.isCursorVisible() == true

        guard drifted || visible else { return }

        CoreGraphicsHelpers.disableGlobalWarpSuppression()
        if drifted {
            CGWarpMouseCursorPosition(anchor)
        }
        CGAssociateMouseAndMouseCursorPosition(0)
        mouseDissociated = true
        if visible {
            hideLocalCursorOnce(forceRefresh: true)
        }
        if nowNs >= lastDriftRelockNs && (nowNs - lastDriftRelockNs) >= 500_000_000 {
            lastDriftRelockNs = nowNs
            peerLog(String(format: "Re-locked local cursor capture (drifted=%d visible=%d trueLoc=%.0f,%.0f anchor=%.0f,%.0f)",
                           drifted ? 1 : 0, visible ? 1 : 0, trueLoc.x, trueLoc.y, anchor.x, anchor.y))
        }
    }

    private func noteRemoteUserActivity() {
        let nowNs = peerNowNs()
        // Rate-limit display wake assertions to once every 2 seconds, and ALWAYS run off-main
        // so synchronous powerd Mach IPC never stalls the first injected frame at screen crossing!
        guard nowNs >= lastActivityWakeNs && (nowNs - lastActivityWakeNs) >= 2_000_000_000 else { return }
        lastActivityWakeNs = nowNs
        powerQueue.async { [weak self] in
            guard let self else { return }
            var id = self.activityAssertionID
            IOPMAssertionDeclareUserActivity("DeskflowPeer remote input" as CFString,
                                             kIOPMUserActiveLocal, &id)
            self.activityAssertionID = id
        }
    }

    // MARK: - HostAction Execution

    func perform(_ action: HostAction) {
        switch action {
        case .captureLocalCursor(let hide, let parkX, let parkY):
            // 1. Disable global warp suppression (0ms freeze!) and pull local cursor strictly clear
            //    of Dock / Menu Bar / Hot Corners BEFORE hiding so Dock.app cannot resurrect it!
            passiveHideVerifyWork?.cancel()
            passiveHideVerifyWork = nil
            passiveCursorHidden = false
            let anchor = safeHiddenAnchor(parkX: parkX, parkY: parkY)
            capturedAnchor = anchor
            let nowNs = peerNowNs()
            lastCaptureVerifyNs = nowNs
            lastDriftRelockNs = nowNs
            CoreGraphicsHelpers.disableGlobalWarpSuppression()
            CGWarpMouseCursorPosition(anchor)
            // 2. Hide cursor and dissociate directly (NEVER call Associate(1) right before Associate(0)
            //    inside CGEventTap — that races with 1000Hz external mice and leaves both cursors moving!).
            if hide {
                hideLocalCursorOnce(forceRefresh: cursorHideCount > 0)
            }
            CGAssociateMouseAndMouseCursorPosition(0)
            mouseDissociated = true

            // 3. 15ms post-crossing verification catches any in-flight hardware mouse packet or
            //    Dock hover end-animation that raced with WindowServer during the crossing frame.
            captureRelockWork?.cancel()
            let verify = DispatchWorkItem { [weak self] in
                guard let self, self.controller.state == .controllingRemote, let anchor = self.capturedAnchor else { return }
                let curLoc = CGEvent(source: nil)?.location ?? anchor
                let drifted = abs(Double(curLoc.x - anchor.x)) >= 1.5 || abs(Double(curLoc.y - anchor.y)) >= 1.5
                if drifted || CoreGraphicsHelpers.isCursorVisible() == true {
                    CoreGraphicsHelpers.disableGlobalWarpSuppression()
                    if drifted { CGWarpMouseCursorPosition(anchor) }
                    CGAssociateMouseAndMouseCursorPosition(0)
                    self.mouseDissociated = true
                    if hide { self.hideLocalCursorOnce(forceRefresh: true) }
                }
            }
            captureRelockWork = verify
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(15), execute: verify)

        case .releaseLocalCursor(let warpX, let warpY):
            captureRelockWork?.cancel()
            captureRelockWork = nil
            passiveHideVerifyWork?.cancel()
            passiveHideVerifyWork = nil
            passiveCursorHidden = false
            capturedAnchor = nil
            // Zero global warp suppression before and after warping so returning local cursor
            // moves smoothly on the very first 120Hz frame with zero 250ms freeze!
            CoreGraphicsHelpers.disableGlobalWarpSuppression()
            CGWarpMouseCursorPosition(CGPoint(x: warpX, y: warpY))
            CoreGraphicsHelpers.enableCursorInBackground()
            while cursorHideCount > 0 {
                CGDisplayShowCursor(CGMainDisplayID())
                cursorHideCount -= 1
            }
            if CoreGraphicsHelpers.isCursorVisible() == false {
                CGDisplayShowCursor(CGMainDisplayID())
            }
            CGAssociateMouseAndMouseCursorPosition(1)
            mouseDissociated = false
            CoreGraphicsHelpers.disableGlobalWarpSuppression()

        case .hidePassiveCursor(let nearX, let nearY):
            // Controlled Mac after `.leave`: park hidden cursor off Menu Bar / Dock without
            // dissociating local mouse so touching this Mac's own trackpad shows it instantly.
            let anchor = safeHiddenAnchor(parkX: nearX, parkY: nearY)
            CoreGraphicsHelpers.disableGlobalWarpSuppression()
            CGWarpMouseCursorPosition(anchor)
            hideLocalCursorOnce(forceRefresh: cursorHideCount > 0)
            passiveCursorHidden = true
            passiveHideVerifyWork?.cancel()
            let verify = DispatchWorkItem { [weak self] in
                guard let self, self.passiveCursorHidden, self.controller.state == .local else { return }
                if CoreGraphicsHelpers.isCursorVisible() == true {
                    self.hideLocalCursorOnce(forceRefresh: true)
                }
            }
            passiveHideVerifyWork = verify
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25), execute: verify)

        case .showLocalCursor:
            if controller.state != .controllingRemote {
                showPassiveCursorIfNeeded()
            }

        case .injectMouseMove(let x, let y, let buttonsMask, let flags):
            noteRemoteUserActivity()
            let pos = CGPoint(x: x, y: y)
            if passiveCursorHidden {
                // Warp to exact entry point while STILL hidden, then unhide so cursor appears
                // cleanly right at the crossing seam with zero flash at the interior park point.
                CoreGraphicsHelpers.disableGlobalWarpSuppression()
                CGWarpMouseCursorPosition(pos)
                showPassiveCursorIfNeeded()
            }
            let type: CGEventType
            let btn: CGMouseButton
            if (buttonsMask & (1 << MouseButton.left.rawValue)) != 0 {
                type = .leftMouseDragged; btn = .left
            } else if (buttonsMask & (1 << MouseButton.right.rawValue)) != 0 {
                type = .rightMouseDragged; btn = .right
            } else if (buttonsMask & (1 << MouseButton.other.rawValue)) != 0 {
                type = .otherMouseDragged; btn = .center
            } else {
                type = .mouseMoved; btn = .left
            }
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pos, mouseButton: btn) {
                if let prev = lastInjectedPos {
                    ev.setDoubleValueField(.mouseEventDeltaX, value: x - Double(prev.x))
                    ev.setDoubleValueField(.mouseEventDeltaY, value: y - Double(prev.y))
                }
                lastInjectedPos = pos
                ev.flags = CGEventFlags(rawValue: flags & kStandardModifierFlagsMask)
                ev.setIntegerValueField(.eventSourceUserData, value: kInjectedEventMagic)
                ev.post(tap: .cghidEventTap)
            }

        case .injectMouseButton(let button, let isDown, let clickCount, let x, let y, let flags):
            noteRemoteUserActivity()
            let pos = CGPoint(x: x, y: y)
            if passiveCursorHidden {
                CoreGraphicsHelpers.disableGlobalWarpSuppression()
                CGWarpMouseCursorPosition(pos)
                showPassiveCursorIfNeeded()
            }
            lastInjectedPos = pos
            let (type, cgBtn): (CGEventType, CGMouseButton)
            switch button {
            case .left: (type, cgBtn) = (isDown ? .leftMouseDown : .leftMouseUp, .left)
            case .right: (type, cgBtn) = (isDown ? .rightMouseDown : .rightMouseUp, .right)
            case .other: (type, cgBtn) = (isDown ? .otherMouseDown : .otherMouseUp, .center)
            }
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pos, mouseButton: cgBtn) {
                ev.flags = CGEventFlags(rawValue: flags & kStandardModifierFlagsMask)
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
                ev.setIntegerValueField(.eventSourceUserData, value: kInjectedEventMagic)
                ev.post(tap: .cghidEventTap)
            }

        case .injectScroll(let isContinuous, let dx, let dy, let sp, let mp, let flags):
            let units: CGScrollEventUnit = isContinuous ? .pixel : .line
            if let ev = CGEvent(scrollWheelEvent2Source: eventSource, units: units, wheelCount: 2,
                                wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) {
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: isContinuous ? 1 : 0)
                if isContinuous {
                    ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
                    ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
                }
                ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(sp))
                ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(mp))
                ev.flags = CGEventFlags(rawValue: flags & kStandardModifierFlagsMask)
                ev.setIntegerValueField(.eventSourceUserData, value: kInjectedEventMagic)
                ev.post(tap: .cghidEventTap)
            }

        case .injectKey(let keyCode, let isDown, let isRepeat, let flags):
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: isDown) {
                ev.flags = CGEventFlags(rawValue: flags & kStandardModifierFlagsMask)
                if isRepeat { ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                ev.setIntegerValueField(.eventSourceUserData, value: kInjectedEventMagic)
                ev.post(tap: .cghidEventTap)
            }

        case .injectFlags(let keyCode, let flags):
            // Construct proper keyboard event with virtual modifier keyCode so WindowServer updates
            // global modifier state cleanly without emitting bogus keyCode=0 ('A') events.
            guard keyCode != 0 else { return }
            let cleanFlags = CGEventFlags(rawValue: flags & kStandardModifierFlagsMask)
            let isDown = Self.isModifierPressed(keyCode: keyCode, in: cleanFlags)
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: isDown) {
                ev.type = .flagsChanged
                ev.flags = cleanFlags
                ev.setIntegerValueField(.eventSourceUserData, value: kInjectedEventMagic)
                ev.post(tap: .cghidEventTap)
            }

        case .toggleInputSource:
            noteRemoteUserActivity()
            inputSources.toggleASCIIAndIME()
        }
    }

    /// Debounces Caps Lock IME toggles across flagsChanged / NX_SYSDEFINED / TISNotify so
    /// a single physical tap (down + up + system notification) always toggles the remote IME exactly once.
    private func emitDebouncedToggleIME(reason: String) {
        let nowNs = peerNowNs()
        guard nowNs >= lastSentToggleIMENs && (nowNs - lastSentToggleIMENs) >= 280_000_000 else { return }
        lastSentToggleIMENs = nowNs
        peerLog("Forwarding CapsLock/IME toggle to peer (via \(reason))")
        _ = controller.handleLocalToggleInputSource()
    }

    private static func isModifierPressed(keyCode: UInt16, in flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 54, 55: return flags.contains(.maskCommand)
        case 56, 60: return flags.contains(.maskShift)
        case 57:     return flags.contains(.maskAlphaShift)
        case 58, 61: return flags.contains(.maskAlternate)
        case 59, 62: return flags.contains(.maskControl)
        case 63:     return flags.contains(.maskSecondaryFn)
        default:     return !flags.isEmpty
        }
    }

    private static func safeKeyCode(_ event: CGEvent) -> UInt16? {
        let raw = event.getIntegerValueField(.keyboardEventKeycode)
        guard raw >= 0 && raw <= Int64(UInt16.max) else { return nil }
        return UInt16(raw)
    }

    // MARK: - CGEventTap Callback

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                if CGEvent.tapIsEnabled(tap: tap) {
                    peerLog("CGEventTap disabled (\(type.rawValue)); re-enabled cleanly")
                } else {
                    peerLog("CGEventTap could not be re-enabled; releasing cursor to local safely")
                    controller.emergencyRelease()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // CRITICAL ANTI-LOOP: Never re-capture synthetic events injected from peer!
        if event.getIntegerValueField(.eventSourceUserData) == kInjectedEventMagic {
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags.rawValue

        // Emergency escape hotkey: Ctrl + Opt + Cmd + Escape (keyCode 53) ALWAYS releases!
        if type == .keyDown, let keyCode = Self.safeKeyCode(event) {
            let escapeMask: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
            if keyCode == 53 && event.flags.contains(escapeMask) {
                peerLog("Emergency release hotkey pressed")
                controller.emergencyRelease()
                return nil
            }
        }

        let suppress: Bool
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if passiveCursorHidden {
                showPassiveCursorIfNeeded()
            }
            let nowNs = peerNowNs()
            let loc = event.location
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            // Self-heal immediately if macOS WindowServer ever dropped dissociation or un-hid cursor!
            if controller.state == .controllingRemote {
                enforceRemoteCaptureIfNeeded(nowNs: nowNs)
            }
            suppress = controller.handleLocalMouseMove(
                localX: Double(loc.x), localY: Double(loc.y),
                deltaX: dx, deltaY: dy, flags: flags, nowNs: nowNs,
                isDragEvent: type != .mouseMoved
            )

        case .leftMouseDown, .leftMouseUp:
            if passiveCursorHidden { showPassiveCursorIfNeeded() }
            let clicks = UInt8(min(255, max(1, event.getIntegerValueField(.mouseEventClickState))))
            suppress = controller.handleLocalMouseButton(button: .left, isDown: type == .leftMouseDown,
                                                         clickCount: clicks, flags: flags)

        case .rightMouseDown, .rightMouseUp:
            if passiveCursorHidden { showPassiveCursorIfNeeded() }
            let clicks = UInt8(min(255, max(1, event.getIntegerValueField(.mouseEventClickState))))
            suppress = controller.handleLocalMouseButton(button: .right, isDown: type == .rightMouseDown,
                                                         clickCount: clicks, flags: flags)

        case .otherMouseDown, .otherMouseUp:
            if passiveCursorHidden { showPassiveCursorIfNeeded() }
            let clicks = UInt8(min(255, max(1, event.getIntegerValueField(.mouseEventClickState))))
            suppress = controller.handleLocalMouseButton(button: .other, isDown: type == .otherMouseDown,
                                                         clickCount: clicks, flags: flags)

        case .scrollWheel:
            if passiveCursorHidden { showPassiveCursorIfNeeded() }
            let isCont = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let dyRaw = isCont
                ? event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
                : event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let dxRaw = isCont
                ? event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
                : event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
            let dx = Int16(max(Int64(Int16.min), min(Int64(Int16.max), dxRaw)))
            let dy = Int16(max(Int64(Int16.min), min(Int64(Int16.max), dyRaw)))
            let sp = UInt8(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventScrollPhase))
            let mp = UInt8(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventMomentumPhase))
            suppress = controller.handleLocalScroll(isContinuous: isCont, deltaX: dx, deltaY: dy,
                                                    scrollPhase: sp, momentumPhase: mp, flags: flags)

        case .keyDown, .keyUp:
            guard let keyCode = Self.safeKeyCode(event) else { return Unmanaged.passUnretained(event) }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            suppress = controller.handleLocalKey(keyCode: keyCode, isDown: type == .keyDown,
                                                 isRepeat: isRepeat, flags: flags)

        case .flagsChanged:
            guard let keyCode = Self.safeKeyCode(event) else { return Unmanaged.passUnretained(event) }
            if keyCode == 57 {
                // Caps Lock: distinguish long-press AlphaShift toggle vs short-tap IME switch!
                let newAlphaShift = event.flags.contains(.maskAlphaShift)
                if newAlphaShift != lastLocalAlphaShift {
                    lastLocalAlphaShift = newAlphaShift
                    // Suppress IME toggle briefly so releasing a long-press ALL-CAPS doesn't also toggle IME.
                    lastSentToggleIMENs = peerNowNs() + 200_000_000
                    suppress = controller.handleLocalFlagsChanged(keyCode: keyCode, flags: flags)
                } else if controller.state == .controllingRemote {
                    emitDebouncedToggleIME(reason: "flagsChanged-57")
                    suppress = true
                } else if controller.state == .controlledByRemote {
                    _ = controller.handleLocalFlagsChanged(keyCode: keyCode, flags: flags)
                    suppress = false
                } else {
                    suppress = false
                }
            } else {
                suppress = controller.handleLocalFlagsChanged(keyCode: keyCode, flags: flags)
            }

        default:
            // Catch NX_SYSDEFINED (rawValue 14) NX_KEYTYPE_CAPS_LOCK (keyCode 4) when controlling remote.
            if type.rawValue == 14, controller.state == .controllingRemote,
               let nsEv = NSEvent(cgEvent: event), nsEv.subtype.rawValue == 8 {
                let auxKey = (nsEv.data1 & 0xFFFF_0000) >> 16
                let auxState = (nsEv.data1 & 0x0000_FF00) >> 8
                if auxKey == 4 { // NX_KEYTYPE_CAPS_LOCK
                    if auxState == 0x0A { // key down
                        emitDebouncedToggleIME(reason: "NX_SYSDEFINED-CapsLock")
                    }
                    suppress = true
                } else {
                    suppress = false
                }
            } else {
                suppress = false
            }
        }

        return suppress ? nil : Unmanaged.passUnretained(event)
    }
}
