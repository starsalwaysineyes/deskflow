// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import Foundation

// Both paths are ordered byte streams. A path's first byte has the offset
// negotiated when it joins. Subsequent offsets follow from the byte counts,
// even if TCP and Bluetooth split the same writes in different places.
struct ReceiveWindow {
    private(set) var next: UInt64 = 0

    mutating func accept(_ data: Data, at offset: UInt64) -> Data? {
        guard offset <= next, UInt64(data.count) <= UInt64.max - offset else { return nil }
        let end = offset + UInt64(data.count)
        guard end > next else { return Data() }
        let unseen = data.dropFirst(Int(next - offset))
        next = end
        return unseen
    }
}

struct SendWindow {
    private static let retention = 256 * 1024
    private var bytes = Data()
    private(set) var end: UInt64 = 0

    var start: UInt64 { end - UInt64(bytes.count) }

    mutating func append(_ data: Data) {
        bytes.append(data)
        end += UInt64(data.count)
        if bytes.count > 2 * Self.retention {
            bytes = Data(bytes.suffix(Self.retention))
        }
    }

    func data(from offset: UInt64, limit: Int) -> Data? {
        guard offset >= start, offset <= end else { return nil }
        let first = bytes.startIndex + Int(offset - start)
        // Copy just this write. Retaining a slice of the replay window would
        // force a full copy of it on each append while a send is outstanding.
        return bytes.subdata(in: first..<min(first + limit, bytes.endIndex))
    }
}

enum PathID: UInt8, CaseIterable {
    case wifi = 1
    case bluetooth = 2
}

struct Hello {
    enum Kind: UInt8 {
        case open = 1
        case resume = 2
        case accepted = 3
        case reset = 4
    }

    static let size = 32
    private static let magic = Data("DFDP".utf8)
    let kind: Kind
    let path: PathID
    let session: UUID
    let received: UInt64

    init(_ kind: Kind, path: PathID, session: UUID, received: UInt64) {
        self.kind = kind
        self.path = path
        self.session = session
        self.received = received
    }

    var encoded: Data {
        var data = Self.magic
        data.append(contentsOf: [1, kind.rawValue, path.rawValue, 0])
        withUnsafeBytes(of: session.uuid) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: received.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    init?(_ input: Data) {
        let bytes = [UInt8](input)
        guard bytes.count == Self.size, bytes.starts(with: Self.magic), bytes[4] == 1, bytes[7] == 0,
              let kind = Kind(rawValue: bytes[5]), let path = PathID(rawValue: bytes[6]) else { return nil }
        var id = UUID().uuid
        withUnsafeMutableBytes(of: &id) { $0.copyBytes(from: bytes[8..<24]) }
        self.init(kind, path: path, session: UUID(uuid: id),
                  received: bytes[24...].reduce(0) { ($0 << 8) | UInt64($1) })
    }
}
