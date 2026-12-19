// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

@main
struct WindowTests {
    static func main() {
        let source = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0) })
        var received = ReceiveWindow()
        var output = Data()
        // One path splits a record where the other path coalesces two.
        for (start, end) in [(0, 12), (0, 4), (4, 15), (12, 29), (15, 29), (29, 40_000), (29, 39_999)] {
            output.append(received.accept(source[start..<end], at: UInt64(start))!)
        }
        precondition(output == source)
        precondition(received.accept(Data([1]), at: received.next + 1) == nil)
        precondition(received.accept(Data([1]), at: UInt64.max) == nil)
        precondition(received.next == UInt64(source.count))

        var history = SendWindow()
        for _ in 0..<50 { history.append(source) }
        precondition(history.end == 2_000_000)
        precondition(history.start > 0 && history.end - history.start <= 512 * 1024)
        precondition(history.data(from: 0, limit: 10) == nil)
        precondition(history.data(from: history.end + 1, limit: 10) == nil)
        precondition(history.data(from: history.end - 111, limit: 200) == source.suffix(111))
        let request = Hello(.resume, path: .wifi, session: UUID(), received: 0x0102030405060708)
        let bytes = request.encoded
        precondition(bytes.suffix(8) == Data([1, 2, 3, 4, 5, 6, 7, 8]))
        precondition(Hello(bytes)?.encoded == bytes)
        precondition(Hello(bytes.dropLast()) == nil)
        for index in [0, 4, 5, 6, 7] {
            var invalid = bytes
            invalid[index] = 255
            precondition(Hello(invalid) == nil)
        }
        print("Overlaps, gaps, bounded replay and handshake framing passed.")
    }
}
