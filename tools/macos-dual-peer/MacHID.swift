// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import ApplicationServices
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

    static func enableCursorInBackground() {
        guard let connFn = defaultConn, let propFn = setProp else { return }
        let cid = connFn()
        _ = propFn(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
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

/// Captures local physical HID events via `CGEventTap` and injects remote events via `CGEventPost`.
final class MacHID {
    private let controller: PeerController
    private let eventSource: CGEventSource?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var cursorHidden = false
    private var mouseDissociated = false
    private var displayCallbackRegistered = false
    private var lastInjectedPos: CGPoint?
    private var lastActivityWakeNs: UInt64 = 0
    private var activityAssertionID: IOPMAssertionID = 0
    private let powerQueue = DispatchQueue(label: "org.deskflow.peer.power", qos: .utility)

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
        CoreGraphicsHelpers.disableGlobalWarpSuppression()
        if mouseDissociated {
            CGAssociateMouseAndMouseCursorPosition(1)
            mouseDissociated = false
        }
        if cursorHidden {
            CoreGraphicsHelpers.enableCursorInBackground()
            CGDisplayShowCursor(CGMainDisplayID())
            CGAssociateMouseAndMouseCursorPosition(1)
            cursorHidden = false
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
            // 1. Disable global warp suppression (0ms freeze!) and snap local cursor flush to the exact
            //    crossing edge so fast external-mouse flicks never look stranded ~100px short of the edge.
            CoreGraphicsHelpers.disableGlobalWarpSuppression()
            CGWarpMouseCursorPosition(CGPoint(x: parkX, y: parkY))
            // 2. Re-assert SetsCursorInBackground (must run AFTER NSApplication initializes its CGS
            //    connection!) and follow exact Deskflow OSXComputer::hideCursor() + leave() sequence:
            //    HideCursor -> Associate(1) [fixes macOS cursor-not-hiding bug] -> Associate(0).
            if hide && !cursorHidden {
                CoreGraphicsHelpers.enableCursorInBackground()
                CGDisplayHideCursor(CGMainDisplayID())
                CGAssociateMouseAndMouseCursorPosition(1)
                cursorHidden = true
            }
            CoreGraphicsHelpers.disableGlobalWarpSuppression()
            CGAssociateMouseAndMouseCursorPosition(0)
            mouseDissociated = true

        case .releaseLocalCursor(let warpX, let warpY):
            // Zero global warp suppression before and after warping so returning local cursor
            // moves smoothly on the very first 120Hz frame with zero 250ms freeze!
            CoreGraphicsHelpers.disableGlobalWarpSuppression()
            CGWarpMouseCursorPosition(CGPoint(x: warpX, y: warpY))
            if cursorHidden {
                CoreGraphicsHelpers.enableCursorInBackground()
                CGDisplayShowCursor(CGMainDisplayID())
                cursorHidden = false
            }
            if mouseDissociated {
                CGAssociateMouseAndMouseCursorPosition(1)
                mouseDissociated = false
            } else {
                CGAssociateMouseAndMouseCursorPosition(1)
            }
            CoreGraphicsHelpers.disableGlobalWarpSuppression()

        case .injectMouseMove(let x, let y, let buttonsMask, let flags):
            noteRemoteUserActivity()
            let pos = CGPoint(x: x, y: y)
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
        }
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
                if !CGEvent.tapIsEnabled(tap: tap) {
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
            let loc = event.location
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            suppress = controller.handleLocalMouseMove(
                localX: Double(loc.x), localY: Double(loc.y),
                deltaX: dx, deltaY: dy, flags: flags, nowNs: peerNowNs(),
                isDragEvent: type != .mouseMoved
            )

        case .leftMouseDown, .leftMouseUp:
            let clicks = UInt8(min(255, max(1, event.getIntegerValueField(.mouseEventClickState))))
            suppress = controller.handleLocalMouseButton(button: .left, isDown: type == .leftMouseDown,
                                                         clickCount: clicks, flags: flags)

        case .rightMouseDown, .rightMouseUp:
            let clicks = UInt8(min(255, max(1, event.getIntegerValueField(.mouseEventClickState))))
            suppress = controller.handleLocalMouseButton(button: .right, isDown: type == .rightMouseDown,
                                                         clickCount: clicks, flags: flags)

        case .otherMouseDown, .otherMouseUp:
            let clicks = UInt8(min(255, max(1, event.getIntegerValueField(.mouseEventClickState))))
            suppress = controller.handleLocalMouseButton(button: .other, isDown: type == .otherMouseDown,
                                                         clickCount: clicks, flags: flags)

        case .scrollWheel:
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
            suppress = controller.handleLocalFlagsChanged(keyCode: keyCode, flags: flags)

        default:
            suppress = false
        }

        return suppress ? nil : Unmanaged.passUnretained(event)
    }
}
