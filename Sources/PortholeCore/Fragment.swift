// SPDX-License-Identifier: Apache-2.0
// Large frames in pieces (docs/PROTOCOL.md, "Fragments"). One TCP stream carries everything, so a big screen keyframe
// already being written holds up the voice behind it. Split into pieces of about 16 KB, urgent messages (call audio,
// input, pings) go between the pieces. Used only when the other side said `acceptsFragments`.
//
// A fragment's payload: `type u8 · total u32 · offset u32 · bytes`, where `type` and `total` describe the whole
// message and the pieces come in order, one message at a time. Other (unfragmented) messages may come between pieces.

import Foundation

public enum Fragment {
    /// Payload bytes per piece.
    public static let size = 16 * 1024
    static let header = 9

    /// The pieces of one encoded frame (as `Wire.encode` makes it), each an encoded `fragment` frame. A frame no
    /// bigger than `size` is returned as it is.
    public static func split(_ encoded: Data, size: Int = Fragment.size) -> [Data] {
        guard encoded.count > 5 + size, size > 0 else { return [encoded] }
        let base = encoded.startIndex
        let type = encoded[base + 4]
        let body = encoded[(base + 5)...]
        let total = body.count
        var pieces: [Data] = []
        pieces.reserveCapacity(total / size + 1)
        var offset = 0
        while offset < total {
            let n = min(size, total - offset)
            var p = Data(capacity: header + n)
            p.append(type)
            p.appendBE(UInt32(total))
            p.appendBE(UInt32(offset))
            let start = body.startIndex + offset
            p.append(body[start..<(start + n)])
            pieces.append(Wire.encode(.fragment, p))
            offset += n
        }
        return pieces
    }
}

/// Puts fragments back together, on the reading side. Anything out of place is an error that ends the connection:
/// a piece out of order, the start of a second message before the first is whole, a size over the limit.
public struct FragmentAssembler: Sendable {
    private var type: UInt8 = 0
    private var total = 0
    private var buffer = Data()
    private var active = false

    public init() {}

    /// Whether a message is half received.
    public var inProgress: Bool { active }

    /// Takes one `fragment` payload. Returns the whole message once its last piece came, nil before that (and for a
    /// whole message of a type this build doesn't know, which is skipped like any other).
    public mutating func add(_ payload: Data, limit: Int) throws -> Frame? {
        guard payload.count > Fragment.header else { throw WireError.unexpected("fragment too short") }
        let b = payload.startIndex
        let t = payload[b]
        let declared = Int(payload.readBE32(at: b + 1))
        let offset = Int(payload.readBE32(at: b + 5))
        let chunk = payload[(b + Fragment.header)...]
        guard t != MessageType.fragment.rawValue else { throw WireError.unexpected("fragment in a fragment") }
        if active {
            guard t == type, declared == total, offset == buffer.count else { throw WireError.unexpected("fragment out of order") }
        } else {
            guard offset == 0 else { throw WireError.unexpected("fragment out of order") }
            // `limit` is for a whole frame, type byte included.
            guard declared >= 1, declared + 1 <= limit else { throw WireError.frameTooLarge(declared + 1) }
            type = t
            total = declared
            buffer = Data()
            active = true
        }
        guard buffer.count + chunk.count <= total else { throw WireError.unexpected("fragment past its end") }
        buffer.append(chunk)
        guard buffer.count == total else { return nil }
        active = false
        let whole = buffer
        buffer = Data()
        guard let type = MessageType(rawValue: type) else { return nil }
        return Frame(type: type, payload: whole)
    }
}

extension Data {
    func readBE32(at i: Index) -> UInt32 {
        UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
}
