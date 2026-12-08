// SPDX-License-Identifier: Apache-2.0
// The Mac's sound and call audio formats on the wire. No AVFoundation here, so the fuzz target can build it on Linux.

import Foundation

/// Binary: sampleRate u32 | channels u8 | framesPerPacket u16 | decoder cookie.
public struct AudioFormat: Sendable, Equatable {
    public var sampleRate: UInt32
    public var channels: UInt8
    public var framesPerPacket: UInt16
    public var cookie: Data
    public init(sampleRate: UInt32, channels: UInt8, framesPerPacket: UInt16, cookie: Data) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.framesPerPacket = framesPerPacket
        self.cookie = cookie
    }

    public func encoded() -> Data {
        var d = Data()
        d.appendBE(sampleRate)
        d.append(channels)
        d.appendBE(framesPerPacket)
        d.append(cookie)
        return d
    }

    public init(decoding data: Data) throws {
        var r = ByteReader(data)
        sampleRate = try r.u32()
        channels = try r.u8()
        framesPerPacket = try r.u16()
        cookie = r.rest()
        guard (8_000...96_000).contains(sampleRate), (1...2).contains(channels), (1...4096).contains(framesPerPacket), cookie.count <= 1024 else {
            throw WireError.unexpected("audio format")
        }
    }
}
