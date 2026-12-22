// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

/// Physical screen side of this Mac in the side-by-side pair.
/// Both peers are 100% equal for input control; `side` only defines shared edge
/// geometry and deterministic CoreBluetooth advertiser/scanner roles.
enum PeerSide: UInt8, CustomStringConvertible {
    case left = 1
    case right = 2

    var opposite: PeerSide { self == .left ? .right : .left }

    var description: String { self == .left ? "left" : "right" }
}

/// Physical edge of THIS Mac where the peer Mac is located.
/// Kept completely separate from `PeerSide` (fixed crypto/BLE transport role) so users can
/// freely swap physical desk positions (left/right/top/bottom) live with zero reconnect!
enum PeerEdge: UInt8, CaseIterable, CustomStringConvertible, Codable {
    case right = 1
    case left = 2
    case top = 3
    case bottom = 4

    var opposite: PeerEdge {
        switch self {
        case .right: return .left
        case .left: return .right
        case .top: return .bottom
        case .bottom: return .top
        }
    }

    var isHorizontal: Bool { self == .left || self == .right }

    var description: String {
        switch self {
        case .right: return "right"
        case .left: return "left"
        case .top: return "top"
        case .bottom: return "bottom"
        }
    }

    static func defaultFor(side: PeerSide) -> PeerEdge {
        side == .left ? .right : .left
    }
}

enum Lane: UInt8, CustomStringConvertible {
    case wifi = 1
    case bluetooth = 2

    var description: String { self == .wifi ? "wifi" : "bluetooth" }
}

enum PeerWireVersion {
    static let current: UInt8 = 2
}

/// Physical display rectangle in a Mac's native Quartz coordinate space (points).
/// Index 0 is always the Mac's primary display (typically origin (0, 0)).
struct DisplayRect: Equatable, Codable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var minX: Double { x }
    var maxX: Double { x + width }
    var minY: Double { y }
    var maxY: Double { y + height }
    var midX: Double { x + width * 0.5 }
    var midY: Double { y + height * 0.5 }

    func translated(dx: Double, dy: Double) -> DisplayRect {
        DisplayRect(x: x + dx, y: y + dy, width: width, height: height)
    }

    func contains(_ px: Double, _ py: Double, margin: Double = 0) -> Bool {
        px >= minX - margin && px <= maxX + margin &&
        py >= minY - margin && py <= maxY + margin
    }

    func clamped(_ px: Double, _ py: Double, inset: Double = 0) -> (Double, Double) {
        let hiX = max(minX, maxX - max(1.0, inset))
        let hiY = max(minY, maxY - max(1.0, inset))
        let loX = min(hiX, minX + inset)
        let loY = min(hiY, minY + inset)
        return (min(hiX, max(loX, px)), min(hiY, max(loY, py)))
    }

    func distanceSquared(to px: Double, _ py: Double) -> Double {
        let cx = min(maxX, max(minX, px))
        let cy = min(maxY, max(minY, py))
        let dx = px - cx
        let dy = py - cy
        return dx * dx + dy * dy
    }

    static let defaultDisplay = DisplayRect(x: 0, y: 0, width: 1512, height: 982)
}

@inline(__always)
func toCoord16(_ v: Double) -> Int32 {
    Int32(max(-500_000.0, min(500_000.0, (v * 16.0).rounded())))
}

@inline(__always)
func fromCoord16(_ v: Int32) -> Double {
    Double(v) / 16.0
}

enum PacketKind: UInt8 {
    case hello = 1        // 128-bit bootSalt mutual handshake + screen geometry + heartbeat
    case mouseMove = 2    // Latest-state-wins absolute normalized cursor position
    case scroll = 3       // Native pixel/line scroll with monotonic sequence
    case reliable = 4     // Strictly ordered reliable control & button/key events
    case ack = 5          // Lightweight ACK for reliable events + ping echo
}

enum MouseButton: UInt8, Hashable {
    case left = 0
    case right = 1
    case other = 2
}

/// Device-independent macOS modifier flag mask (strips non-coalesced & device-dependent bits).
let kStandardModifierFlagsMask: UInt64 = 0x00FF_0000

/// Strictly ordered reliable input/control event carried inside `.reliable` packets.
enum ReliableEvent: Equatable {
    case enter(epoch: UInt64, x16: Int32, y16: Int32)
    case leave(epoch: UInt64, x16: Int32, y16: Int32)
    case reclaim(epoch: UInt64)
    case mouseButton(epoch: UInt64, button: MouseButton, isDown: Bool, clickCount: UInt8, x16: Int32, y16: Int32, flags: UInt64)
    case key(epoch: UInt64, keyCode: UInt16, isDown: Bool, isRepeat: Bool, flags: UInt64)
    case flagsChanged(epoch: UInt64, keyCode: UInt16, flags: UInt64)
    case setLayout(peerOffsetX: Int16, peerOffsetY: Int16, allowVerticalCrossing: Bool, layoutVersion: UInt64)
    case setDisplays(displays: [DisplayRect])
    case toggleInputSource(epoch: UInt64)
}

enum PeerMessage: Equatable {
    case hello(senderSalt: Data, echoedPeerSalt: Data, screenW: UInt16, screenH: UInt16, currentEpoch: UInt64, pingTs: UInt64)
    case mouseMove(epoch: UInt64, moveSeq: UInt64, x16: Int32, y16: Int32, buttonsMask: UInt8, flags: UInt64)
    case scroll(epoch: UInt64, scrollSeq: UInt64, isContinuous: Bool, deltaX: Int16, deltaY: Int16, scrollPhase: UInt8, momentumPhase: UInt8, flags: UInt64)
    case reliable(eventSeq: UInt64, ackEventSeq: UInt64, event: ReliableEvent)
    case ack(ackEventSeq: UInt64, lastMoveSeq: UInt64, echoPingTs: UInt64)

    var kind: PacketKind {
        switch self {
        case .hello: return .hello
        case .mouseMove: return .mouseMove
        case .scroll: return .scroll
        case .reliable: return .reliable
        case .ack: return .ack
        }
    }
}

enum Bin {
    static func putU16(_ v: UInt16, into d: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }

    static func putI16(_ v: Int16, into d: inout Data) {
        putU16(UInt16(bitPattern: v), into: &d)
    }

    static func putU32(_ v: UInt32, into d: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }

    static func putI32(_ v: Int32, into d: inout Data) {
        putU32(UInt32(bitPattern: v), into: &d)
    }

    static func putU64(_ v: UInt64, into d: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }

    static func getU16(_ d: Data, at o: Int) -> UInt16? {
        guard o >= 0, o + 2 <= d.count else { return nil }
        let s = d.startIndex + o
        return (UInt16(d[s]) << 8) | UInt16(d[s + 1])
    }

    static func getI16(_ d: Data, at o: Int) -> Int16? {
        getU16(d, at: o).map { Int16(bitPattern: $0) }
    }

    static func getU32(_ d: Data, at o: Int) -> UInt32? {
        guard o >= 0, o + 4 <= d.count else { return nil }
        let s = d.startIndex + o
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(d[s + i]) }
        return v
    }

    static func getI32(_ d: Data, at o: Int) -> Int32? {
        getU32(d, at: o).map { Int32(bitPattern: $0) }
    }

    static func getU64(_ d: Data, at o: Int) -> UInt64? {
        guard o >= 0, o + 8 <= d.count else { return nil }
        let s = d.startIndex + o
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(d[s + i]) }
        return v
    }
}

enum MessageCodec {
    private enum RelTag: UInt8 {
        case enter = 1
        case leave = 2
        case reclaim = 3
        case mouseButton = 4
        case key = 5
        case flagsChanged = 6
        case setLayout = 7
        case setDisplays = 8
        case toggleInputSource = 9
    }

    static func encode(_ msg: PeerMessage) -> Data {
        var d = Data()
        switch msg {
        case .hello(let ss, let ps, let w, let h, let epoch, let ts):
            precondition(ss.count == 16 && ps.count == 16)
            d.reserveCapacity(52)
            d.append(ss)
            d.append(ps)
            Bin.putU16(w, into: &d)
            Bin.putU16(h, into: &d)
            Bin.putU64(epoch, into: &d)
            Bin.putU64(ts, into: &d)

        case .mouseMove(let epoch, let moveSeq, let x16, let y16, let buttons, let flags):
            d.reserveCapacity(33)
            Bin.putU64(epoch, into: &d)
            Bin.putU64(moveSeq, into: &d)
            Bin.putI32(x16, into: &d)
            Bin.putI32(y16, into: &d)
            d.append(buttons)
            Bin.putU64(flags, into: &d)

        case .scroll(let epoch, let seq, let cont, let dx, let dy, let sp, let mp, let flags):
            d.reserveCapacity(31)
            Bin.putU64(epoch, into: &d)
            Bin.putU64(seq, into: &d)
            d.append(cont ? 1 : 0)
            Bin.putI16(dx, into: &d)
            Bin.putI16(dy, into: &d)
            d.append(sp)
            d.append(mp)
            Bin.putU64(flags, into: &d)

        case .reliable(let eventSeq, let ackSeq, let event):
            d.reserveCapacity(42)
            Bin.putU64(eventSeq, into: &d)
            Bin.putU64(ackSeq, into: &d)
            switch event {
            case .enter(let epoch, let x16, let y16):
                d.append(RelTag.enter.rawValue)
                Bin.putU64(epoch, into: &d)
                Bin.putI32(x16, into: &d)
                Bin.putI32(y16, into: &d)
            case .leave(let epoch, let x16, let y16):
                d.append(RelTag.leave.rawValue)
                Bin.putU64(epoch, into: &d)
                Bin.putI32(x16, into: &d)
                Bin.putI32(y16, into: &d)
            case .reclaim(let epoch):
                d.append(RelTag.reclaim.rawValue)
                Bin.putU64(epoch, into: &d)
            case .mouseButton(let epoch, let btn, let down, let clicks, let x16, let y16, let flags):
                d.append(RelTag.mouseButton.rawValue)
                Bin.putU64(epoch, into: &d)
                d.append(btn.rawValue)
                d.append(down ? 1 : 0)
                d.append(clicks)
                Bin.putI32(x16, into: &d)
                Bin.putI32(y16, into: &d)
                Bin.putU64(flags, into: &d)
            case .key(let epoch, let code, let down, let rep, let flags):
                d.append(RelTag.key.rawValue)
                Bin.putU64(epoch, into: &d)
                Bin.putU16(code, into: &d)
                d.append((down ? 1 : 0) | (rep ? 2 : 0))
                Bin.putU64(flags, into: &d)
            case .flagsChanged(let epoch, let code, let flags):
                d.append(RelTag.flagsChanged.rawValue)
                Bin.putU64(epoch, into: &d)
                Bin.putU16(code, into: &d)
                Bin.putU64(flags, into: &d)
            case .setLayout(let ox, let oy, let allowVert, let layoutVersion):
                d.append(RelTag.setLayout.rawValue)
                Bin.putI16(ox, into: &d)
                Bin.putI16(oy, into: &d)
                d.append(allowVert ? 1 : 0)
                Bin.putU64(layoutVersion, into: &d)
            case .setDisplays(let displays):
                let clipped = Array(displays.prefix(8))
                d.append(RelTag.setDisplays.rawValue)
                d.append(UInt8(clipped.count))
                for r in clipped {
                    Bin.putI16(Int16(max(-32768, min(32767, Int(r.x.rounded())))), into: &d)
                    Bin.putI16(Int16(max(-32768, min(32767, Int(r.y.rounded())))), into: &d)
                    Bin.putU16(UInt16(max(320, min(65535, Int(r.width.rounded())))), into: &d)
                    Bin.putU16(UInt16(max(200, min(65535, Int(r.height.rounded())))), into: &d)
                }
            case .toggleInputSource(let epoch):
                d.append(RelTag.toggleInputSource.rawValue)
                Bin.putU64(epoch, into: &d)
            }

        case .ack(let ackSeq, let lastMove, let echoTs):
            d.reserveCapacity(24)
            Bin.putU64(ackSeq, into: &d)
            Bin.putU64(lastMove, into: &d)
            Bin.putU64(echoTs, into: &d)
        }
        return d
    }

    static func decode(kind: PacketKind, body d: Data) -> PeerMessage? {
        let base = d.startIndex
        switch kind {
        case .hello:
            guard d.count == 52,
                  let w = Bin.getU16(d, at: 32), let h = Bin.getU16(d, at: 34),
                  let epoch = Bin.getU64(d, at: 36), let ts = Bin.getU64(d, at: 44) else { return nil }
            let ss = Data(d[base..<(base + 16)])
            let ps = Data(d[(base + 16)..<(base + 32)])
            return .hello(senderSalt: ss, echoedPeerSalt: ps, screenW: w, screenH: h,
                          currentEpoch: epoch, pingTs: ts)

        case .mouseMove:
            guard d.count == 33,
                  let epoch = Bin.getU64(d, at: 0), let seq = Bin.getU64(d, at: 8),
                  let x16 = Bin.getI32(d, at: 16), let y16 = Bin.getI32(d, at: 20),
                  let flags = Bin.getU64(d, at: 25) else { return nil }
            let buttons = d[base + 24]
            return .mouseMove(epoch: epoch, moveSeq: seq, x16: x16, y16: y16,
                              buttonsMask: buttons, flags: flags)

        case .scroll:
            guard d.count == 31,
                  let epoch = Bin.getU64(d, at: 0), let seq = Bin.getU64(d, at: 8),
                  let dx = Bin.getI16(d, at: 17), let dy = Bin.getI16(d, at: 19),
                  let flags = Bin.getU64(d, at: 23) else { return nil }
            let cont = d[base + 16] != 0
            let sp = d[base + 21]
            let mp = d[base + 22]
            return .scroll(epoch: epoch, scrollSeq: seq, isContinuous: cont,
                           deltaX: dx, deltaY: dy, scrollPhase: sp, momentumPhase: mp, flags: flags)

        case .reliable:
            guard d.count >= 17,
                  let eventSeq = Bin.getU64(d, at: 0),
                  let ackSeq = Bin.getU64(d, at: 8),
                  let tag = RelTag(rawValue: d[base + 16]) else { return nil }
            let sub = d.dropFirst(17)
            let sb = sub.startIndex
            switch tag {
            case .enter:
                guard sub.count == 16, let epoch = Bin.getU64(sub, at: 0),
                      let x16 = Bin.getI32(sub, at: 8), let y16 = Bin.getI32(sub, at: 12) else { return nil }
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq, event: .enter(epoch: epoch, x16: x16, y16: y16))
            case .leave:
                guard sub.count == 16, let epoch = Bin.getU64(sub, at: 0),
                      let x16 = Bin.getI32(sub, at: 8), let y16 = Bin.getI32(sub, at: 12) else { return nil }
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq, event: .leave(epoch: epoch, x16: x16, y16: y16))
            case .reclaim:
                guard sub.count == 8, let epoch = Bin.getU64(sub, at: 0) else { return nil }
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq, event: .reclaim(epoch: epoch))
            case .mouseButton:
                guard sub.count == 27,
                      let epoch = Bin.getU64(sub, at: 0),
                      let btn = MouseButton(rawValue: sub[sb + 8]),
                      let x16 = Bin.getI32(sub, at: 11), let y16 = Bin.getI32(sub, at: 15),
                      let flags = Bin.getU64(sub, at: 19) else { return nil }
                let down = sub[sb + 9] != 0
                let clicks = sub[sb + 10]
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq,
                                 event: .mouseButton(epoch: epoch, button: btn, isDown: down,
                                                     clickCount: clicks, x16: x16, y16: y16, flags: flags))
            case .key:
                guard sub.count == 19,
                      let epoch = Bin.getU64(sub, at: 0),
                      let code = Bin.getU16(sub, at: 8),
                      let flags = Bin.getU64(sub, at: 11) else { return nil }
                let bits = sub[sb + 10]
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq,
                                 event: .key(epoch: epoch, keyCode: code, isDown: (bits & 1) != 0,
                                             isRepeat: (bits & 2) != 0, flags: flags))
            case .flagsChanged:
                guard sub.count == 18,
                      let epoch = Bin.getU64(sub, at: 0),
                      let code = Bin.getU16(sub, at: 8),
                      let flags = Bin.getU64(sub, at: 10) else { return nil }
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq,
                                 event: .flagsChanged(epoch: epoch, keyCode: code, flags: flags))
            case .setLayout:
                guard sub.count == 13,
                      let ox = Bin.getI16(sub, at: 0),
                      let oy = Bin.getI16(sub, at: 2),
                      let ver = Bin.getU64(sub, at: 5) else { return nil }
                let allowVert = sub[sb + 4] != 0
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq,
                                 event: .setLayout(peerOffsetX: ox, peerOffsetY: oy,
                                                   allowVerticalCrossing: allowVert, layoutVersion: ver))
            case .setDisplays:
                guard sub.count >= 1 else { return nil }
                let count = Int(sub[sb])
                guard (1...8).contains(count), sub.count == 1 + count * 8 else { return nil }
                var list: [DisplayRect] = []
                list.reserveCapacity(count)
                for i in 0..<count {
                    let off = 1 + i * 8
                    guard let x = Bin.getI16(sub, at: off),
                          let y = Bin.getI16(sub, at: off + 2),
                          let w = Bin.getU16(sub, at: off + 4),
                          let h = Bin.getU16(sub, at: off + 6),
                          w >= 320, h >= 200 else { return nil }
                    list.append(DisplayRect(x: Double(x), y: Double(y), width: Double(w), height: Double(h)))
                }
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq,
                                 event: .setDisplays(displays: list))
            case .toggleInputSource:
                guard sub.count == 8, let epoch = Bin.getU64(sub, at: 0) else { return nil }
                return .reliable(eventSeq: eventSeq, ackEventSeq: ackSeq,
                                 event: .toggleInputSource(epoch: epoch))
            }

        case .ack:
            guard d.count == 24,
                  let ackSeq = Bin.getU64(d, at: 0),
                  let lastMove = Bin.getU64(d, at: 8),
                  let echoTs = Bin.getU64(d, at: 16) else { return nil }
            return .ack(ackEventSeq: ackSeq, lastMoveSeq: lastMove, echoPingTs: echoTs)
        }
    }
}

/// 64-packet sliding anti-replay window.
struct ReplayWindow {
    private(set) var maxSeq: UInt64 = 0
    private var bitmap: UInt64 = 0

    mutating func reset() {
        maxSeq = 0
        bitmap = 0
    }

    mutating func accept(_ seq: UInt64) -> Bool {
        guard seq > 0 else { return false }
        if seq > maxSeq {
            let shift = seq - maxSeq
            bitmap = shift >= 64 ? 1 : ((bitmap << shift) | 1)
            maxSeq = seq
            return true
        }
        let delta = maxSeq - seq
        guard delta < 64 else { return false }
        let mask: UInt64 = 1 << delta
        if bitmap & mask != 0 { return false }
        bitmap |= mask
        return true
    }
}

/// Length-prefixed stream frame accumulator (`[UInt16 BE len][frame]`) for BLE L2CAP.
struct StreamFrameBuffer {
    static let maxFrameSize = 4096
    private var buffer = Data()
    private var offset = 0

    mutating func append(_ data: Data) {
        if offset > 0 && offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset > 16 * 1024 {
            buffer = Data(buffer.dropFirst(offset))
            offset = 0
        }
        buffer.append(data)
    }

    enum Next {
        case frame(Data)
        case needMore
        case invalid
    }

    mutating func nextFrame() -> Next {
        let avail = buffer.count - offset
        guard avail >= 2 else { return .needMore }
        let s = buffer.startIndex + offset
        let len = (Int(buffer[s]) << 8) | Int(buffer[s + 1])
        guard len > 0, len <= Self.maxFrameSize else { return .invalid }
        guard avail >= 2 + len else { return .needMore }
        let frame = buffer.subdata(in: (s + 2)..<(s + 2 + len))
        offset += 2 + len
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        }
        return .frame(frame)
    }

    static func wrap(_ frame: Data) -> Data {
        precondition(frame.count > 0 && frame.count <= Self.maxFrameSize)
        var out = Data(capacity: 2 + frame.count)
        let len = UInt16(frame.count)
        out.append(UInt8(len >> 8))
        out.append(UInt8(len & 0xff))
        out.append(frame)
        return out
    }
}
