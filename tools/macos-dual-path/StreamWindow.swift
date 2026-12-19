// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

/// Logical path identifier for metrics and scheduling.
enum PathID: UInt8, CaseIterable, CustomStringConvertible {
    case wifi = 1
    case bluetooth = 2

    var description: String {
        switch self {
        case .wifi: return "wifi"
        case .bluetooth: return "bluetooth"
        }
    }
}

/// Physical transport lane used on the wire.
enum TransportKind: UInt8, CaseIterable, CustomStringConvertible {
    case wifiUDP = 1
    case bluetooth = 2
    case wifiTCP = 3

    var path: PathID {
        switch self {
        case .wifiUDP, .wifiTCP: return .wifi
        case .bluetooth: return .bluetooth
        }
    }

    var isDatagram: Bool { self == .wifiUDP }

    var description: String {
        switch self {
        case .wifiUDP: return "wifi-udp"
        case .bluetooth: return "bluetooth"
        case .wifiTCP: return "wifi-tcp"
        }
    }
}

enum Direction: UInt8 {
    case serverToClient = 1
    case clientToServer = 2
}

/// Ordered byte-stream reassembly window with bounded out-of-order buffering.
/// Supports packet-level racing across UDP and BLE while guaranteeing strict
/// contiguous in-order delivery and exact single-count byte attribution.
struct ReceiveWindow {
    static let maxGap: UInt64 = 256 * 1024
    static let maxSegments = 256

    struct AcceptResult {
        let deliverable: Data
        let unseenCount: Int
        let duplicateCount: Int
        let bufferedFuture: Bool
    }

    private struct Segment {
        var offset: UInt64
        var data: Data
        var end: UInt64 { offset + UInt64(data.count) }
    }

    private(set) var next: UInt64 = 0
    private var segments: [Segment] = []

    var bufferedSegmentCount: Int { segments.count }
    var bufferedByteCount: Int { segments.reduce(0) { $0 + $1.data.count } }

    /// Accepts `data` at stream `offset`.
    /// Returns `nil` only if the range overflows UInt64 or exceeds the bounded future window.
    mutating func accept(_ data: Data, at offset: UInt64) -> AcceptResult? {
        let count = UInt64(data.count)
        guard count <= UInt64.max - offset else { return nil }
        if data.isEmpty {
            return AcceptResult(deliverable: Data(), unseenCount: 0, duplicateCount: 0, bufferedFuture: false)
        }
        let end = offset + count
        if end > next && end - next > Self.maxGap {
            return nil
        }

        // Completely behind contiguous cursor: pure duplicate.
        if end <= next {
            return AcceptResult(deliverable: Data(), unseenCount: 0, duplicateCount: data.count, bufferedFuture: false)
        }

        // Trim prefix already delivered (< next).
        var curStart = max(offset, next)
        var sliceStart = data.startIndex + Int(curStart - offset)
        var unseenCount = 0

        // Subtract any overlap with existing buffered future segments so every
        // byte is counted as unseen at most once and segments remain disjoint.
        var insertions: [Segment] = []
        for seg in segments {
            if seg.end <= curStart { continue }
            if seg.offset >= end { break }
            if seg.offset > curStart {
                let len = Int(seg.offset - curStart)
                let chunk = Data(data[sliceStart..<(sliceStart + len)])
                insertions.append(Segment(offset: curStart, data: chunk))
                unseenCount += len
            }
            let advanceTo = min(end, seg.end)
            sliceStart += Int(advanceTo - curStart)
            curStart = advanceTo
            if curStart >= end { break }
        }
        if curStart < end {
            let len = Int(end - curStart)
            let chunk = Data(data[sliceStart..<(sliceStart + len)])
            insertions.append(Segment(offset: curStart, data: chunk))
            unseenCount += len
        }

        let duplicateCount = data.count - unseenCount
        if unseenCount == 0 {
            return AcceptResult(deliverable: Data(), unseenCount: 0, duplicateCount: duplicateCount, bufferedFuture: false)
        }

        if segments.count + insertions.count > Self.maxSegments && insertions.first?.offset != next {
            // Reject storing excessive fragmented future segments without corrupting state.
            return nil
        }

        // Merge sorted insertions into sorted segments and coalesce adjacent blocks.
        merge(insertions)

        // Drain contiguous prefix starting at `next`.
        var deliverable = Data()
        var drainedCount = 0
        while drainedCount < segments.count && segments[drainedCount].offset == next {
            let seg = segments[drainedCount]
            deliverable.append(seg.data)
            next = seg.end
            drainedCount += 1
        }
        if drainedCount > 0 {
            segments.removeFirst(drainedCount)
        }

        let bufferedFuture = unseenCount > deliverable.count || (deliverable.isEmpty && unseenCount > 0)
        return AcceptResult(
            deliverable: deliverable,
            unseenCount: unseenCount,
            duplicateCount: duplicateCount,
            bufferedFuture: bufferedFuture
        )
    }

    private mutating func merge(_ additions: [Segment]) {
        guard !additions.isEmpty else { return }
        var merged: [Segment] = []
        merged.reserveCapacity(segments.count + additions.count)
        var i = 0
        var j = 0
        func push(_ seg: Segment) {
            if let last = merged.last, last.end == seg.offset {
                merged[merged.count - 1].data.append(seg.data)
            } else {
                merged.append(seg)
            }
        }
        while i < segments.count && j < additions.count {
            if segments[i].offset < additions[j].offset {
                push(segments[i])
                i += 1
            } else {
                push(additions[j])
                j += 1
            }
        }
        while i < segments.count {
            push(segments[i])
            i += 1
        }
        while j < additions.count {
            push(additions[j])
            j += 1
        }
        segments = merged
    }
}

/// Bounded sender replay history supporting both contiguous streaming and
/// FEC tail piggybacking from arbitrary offsets within retention.
struct SendWindow {
    static let retention = 512 * 1024
    static let maxRetained = 1024 * 1024

    private var bytes = Data()
    private(set) var end: UInt64 = 0

    var start: UInt64 { end - UInt64(bytes.count) }

    mutating func append(_ data: Data, keepFrom protectedOffset: UInt64? = nil) {
        bytes.append(data)
        end += UInt64(data.count)
        if bytes.count > Self.maxRetained {
            let defaultKeep = end > UInt64(Self.retention) ? end - UInt64(Self.retention) : 0
            let desiredStart: UInt64
            if let protectedOffset, protectedOffset < defaultKeep, end - protectedOffset <= UInt64(Self.maxRetained) {
                desiredStart = protectedOffset
            } else {
                desiredStart = defaultKeep
            }
            if desiredStart > start {
                let drop = Int(desiredStart - start)
                bytes = Data(bytes.dropFirst(drop))
            }
        }
    }

    func data(from offset: UInt64, limit: Int) -> Data? {
        guard limit >= 0, offset >= start, offset <= end else { return nil }
        let first = bytes.startIndex + Int(offset - start)
        return bytes.subdata(in: first..<min(first + limit, bytes.endIndex))
    }

    func slice(from startOffset: UInt64, to endOffset: UInt64) -> Data? {
        guard startOffset >= start, endOffset >= startOffset, endOffset <= end else { return nil }
        let first = bytes.startIndex + Int(startOffset - start)
        let last = bytes.startIndex + Int(endOffset - start)
        return bytes.subdata(in: first..<last)
    }
}

/// WireGuard-style 64-packet sliding anti-replay window for UDP datagrams.
struct ReplayWindow {
    private(set) var maxSeq: UInt64 = 0
    private var bitmap: UInt64 = 0

    mutating func accept(_ seq: UInt64) -> Bool {
        guard seq > 0 else { return false }
        if seq > maxSeq {
            let shift = seq - maxSeq
            if shift >= 64 {
                bitmap = 1
            } else {
                bitmap = (bitmap << shift) | 1
            }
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

/// Strict monotonically increasing sequence validator for ordered TCP/BLE lanes.
struct StrictSequence {
    private(set) var lastSeq: UInt64 = 0

    mutating func accept(_ seq: UInt64) -> Bool {
        guard seq > lastSeq else { return false }
        lastSeq = seq
        return true
    }
}

/// Incremental length-prefixed frame accumulator (`[UInt16 BE len][frame]`) for TCP/BLE lanes.
struct FrameBuffer {
    static let maxFrameSize = 32 * 1024
    private var buffer = Data()
    private var offset = 0

    mutating func append(_ data: Data) {
        if offset > 0 && offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset > 64 * 1024 {
            buffer = Data(buffer.dropFirst(offset))
            offset = 0
        }
        buffer.append(data)
    }

    enum NextResult {
        case frame(Data)
        case needMore
        case invalid
    }

    mutating func nextFrame() -> NextResult {
        let available = buffer.count - offset
        guard available >= 2 else { return .needMore }
        let b0 = buffer[buffer.startIndex + offset]
        let b1 = buffer[buffer.startIndex + offset + 1]
        let length = Int(b0) << 8 | Int(b1)
        guard length > 0, length <= Self.maxFrameSize else { return .invalid }
        guard available >= 2 + length else { return .needMore }
        let start = buffer.startIndex + offset + 2
        let frame = buffer.subdata(in: start..<(start + length))
        offset += 2 + length
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        }
        return .frame(frame)
    }

    static func encode(_ frame: Data) -> Data {
        precondition(frame.count > 0 && frame.count <= Self.maxFrameSize)
        var out = Data(capacity: 2 + frame.count)
        let len = UInt16(frame.count)
        out.append(UInt8(len >> 8))
        out.append(UInt8(len & 0xff))
        out.append(frame)
        return out
    }
}

/// Zero-allocation fixed-bucket inter-arrival latency tracker for active bursts (<250ms).
struct LatencyStats {
    // 0..250 ms at 1ms precision, plus overflow bucket [251] for >=251ms.
    private var buckets = [UInt64](repeating: 0, count: 252)
    private(set) var count: UInt64 = 0
    private(set) var maxMs: Double = 0
    private(set) var over30: UInt64 = 0
    private(set) var over50: UInt64 = 0
    private(set) var over100: UInt64 = 0
    private var lastDeliveryNs: UInt64 = 0

    // RFC 6298 style EWMA SRTT + blackout-resistant base RTT for Wi-Fi (in milliseconds).
    private(set) var wifiSRTTMs: Double = 8.0
    private(set) var wifiBaseRTTMs: Double = 8.0
    private(set) var wifiRTTVarMs: Double = 4.0
    private(set) var hasRTT = false

    mutating func recordDelivery(nowNs: UInt64) {
        defer { lastDeliveryNs = nowNs }
        guard lastDeliveryNs > 0, nowNs >= lastDeliveryNs else { return }
        let gapMs = Double(nowNs - lastDeliveryNs) / 1_000_000.0
        // Ignore idle pauses between separate mouse interactions.
        guard gapMs < 250.0 else { return }
        count += 1
        if gapMs > maxMs { maxMs = gapMs }
        if gapMs > 30.0 { over30 += 1 }
        if gapMs > 50.0 { over50 += 1 }
        if gapMs > 100.0 { over100 += 1 }
        let idx = min(buckets.count - 1, max(0, Int(gapMs.rounded())))
        buckets[idx] += 1
    }

    mutating func recordWiFiRTT(ms: Double) {
        guard ms >= 0.0 && ms < 5000.0 else { return }
        if !hasRTT {
            wifiSRTTMs = ms
            wifiBaseRTTMs = ms
            wifiRTTVarMs = ms / 2.0
            hasRTT = true
        } else {
            // Update blackout-resistant base RTT: snap down fast, drift up very slowly
            // so 75ms AWDL off-channel blackouts do not inflate hedge/TLP timers.
            if ms <= wifiBaseRTTMs {
                wifiBaseRTTMs = ms
            } else {
                let capped = min(ms, wifiBaseRTTMs * 2.0 + 4.0)
                wifiBaseRTTMs = 0.96 * wifiBaseRTTMs + 0.04 * capped
            }
            let err = abs(wifiSRTTMs - ms)
            wifiRTTVarMs = 0.75 * wifiRTTVarMs + 0.25 * err
            wifiSRTTMs = 0.875 * wifiSRTTMs + 0.125 * ms
        }
    }

    func percentile(_ p: Double) -> Int {
        guard count > 0 else { return 0 }
        let target = max(1, UInt64(ceil(Double(count) * p)))
        var seen: UInt64 = 0
        for (ms, n) in buckets.enumerated() {
            seen += n
            if seen >= target { return ms }
        }
        return buckets.count - 1
    }

    func summary() -> String {
        let rttText = hasRTT ? String(format: "%.1fms(base=%.1fms)", wifiSRTTMs, wifiBaseRTTMs) : "n/a"
        guard count > 0 else { return "Burst gaps(n=0) wifi-srtt=\(rttText)" }
        return String(
            format: "Burst gaps(n=%llu): p50=%dms p95=%dms p99=%dms max=%.1fms >30ms=%llu >50ms=%llu >100ms=%llu wifi-srtt=%@",
            count, percentile(0.50), percentile(0.95), percentile(0.99), maxMs, over30, over50, over100, rttText
        )
    }
}
