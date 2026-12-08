// SPDX-License-Identifier: Apache-2.0
// The Mac's sound: AAC-ELD, which adds about 20 ms each way.

import AVFoundation
import Foundation

public struct AudioRequest: Codable, Sendable, Equatable {
    public var on: Bool
    public init(on: Bool) { self.on = on }
}

extension AudioFormat {
    var description: AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: Double(sampleRate), mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0,
                                    mFramesPerPacket: UInt32(framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
                                    mBitsPerChannel: 0, mReserved: 0)
    }

    static func pcm(_ rate: Double, _ channels: UInt32) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)
    }
}

/// Use from one queue.
public final class AudioEncoder {
    public private(set) var format: AudioFormat
    private let converter: AVAudioConverter
    private let compressed: AVAudioFormat
    private let input: AVAudioFormat

    public init?(input: AVAudioFormat, bitrate: Int = 128_000) {
        var d = AudioFormat(sampleRate: UInt32(input.sampleRate), channels: UInt8(min(input.channelCount, 2)), framesPerPacket: 512, cookie: Data()).description
        guard let out = AVAudioFormat(streamDescription: &d), let c = AVAudioConverter(from: input, to: out) else { return nil }
        c.bitRate = bitrate
        guard let cookie = c.magicCookie else { return nil }
        self.input = input
        compressed = c.outputFormat
        converter = c
        let frames = c.outputFormat.streamDescription.pointee.mFramesPerPacket
        format = AudioFormat(sampleRate: UInt32(out.sampleRate), channels: UInt8(out.channelCount), framesPerPacket: UInt16(frames), cookie: cookie)
    }

    /// Returns the packets that are ready.
    public func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
        guard buffer.format == input, buffer.frameLength > 0 else { return [] }
        var fed = false
        var packets: [Data] = []
        while true {
            let out = AVAudioCompressedBuffer(format: compressed, packetCapacity: 8, maximumPacketSize: max(converter.maximumOutputPacketSize, 2048))
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, state in
                if fed { state.pointee = .noDataNow; return nil }
                fed = true
                state.pointee = .haveData
                return buffer
            }
            if let descriptions = out.packetDescriptions {
                for i in 0..<Int(out.packetCount) {
                    let p = descriptions[i]
                    packets.append(Data(bytes: out.data + Int(p.mStartOffset), count: Int(p.mDataByteSize)))
                }
            }
            if status != .haveData { return packets }
        }
    }
}

/// Use from one queue.
public final class AudioDecoder {
    public let output: AVAudioFormat
    private let compressed: AVAudioFormat
    private let converter: AVAudioConverter

    public init?(_ format: AudioFormat) {
        var d = format.description
        guard let c = AVAudioFormat(streamDescription: &d),
              let pcm = AudioFormat.pcm(Double(format.sampleRate), UInt32(format.channels)) else { return nil }
        c.magicCookie = format.cookie
        guard let conv = AVAudioConverter(from: c, to: pcm) else { return nil }
        conv.magicCookie = format.cookie
        compressed = c
        output = pcm
        converter = conv
    }

    public func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard !packet.isEmpty, packet.count <= 8192,
              let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: compressed.streamDescription.pointee.mFramesPerPacket * 2) else { return nil }
        let inBuf = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { inBuf.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        inBuf.byteLength = UInt32(packet.count)
        inBuf.packetCount = 1
        inBuf.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            if fed { state.pointee = .noDataNow; return nil }
            fed = true
            state.pointee = .haveData
            return inBuf
        }
        return status == .error || out.frameLength == 0 ? nil : out
    }
}
