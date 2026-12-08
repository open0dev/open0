// SPDX-License-Identifier: Apache-2.0
// Call audio: Opus through AudioToolbox, AAC-ELD where Opus can't be made (docs/SPIKE.md, "Video calls").
// 48 kHz mono, 20 ms packets. Nothing is kept: packets go from the encoder to the channel and from the decoder to the
// speaker.

import AVFoundation
import Foundation

extension CallAudioCodec {
    var formatID: AudioFormatID { self == .opus ? kAudioFormatOpus : kAudioFormatMPEG4AAC_ELD }
}

/// Use from one queue.
public final class CallAudioEncoder {
    public private(set) var format: CallAudioFormat
    private let converter: AVAudioConverter
    private let compressed: AVAudioFormat
    public let input: AVAudioFormat
    /// PCM waiting for a whole packet.
    private var pending: AVAudioPCMBuffer
    private let framesPerPacket: AVAudioFrameCount

    public static let sampleRate = 48_000.0

    /// `prefer` is the codec to try first; the other one is the fallback.
    public init?(prefer: CallAudioCodec = .opus) {
        guard let pcm = AudioFormat.pcm(Self.sampleRate, 1) else { return nil }
        for codec in prefer == .opus ? [CallAudioCodec.opus, .aacELD] : [.aacELD, .opus] {
            let frames: UInt32 = codec == .opus ? 960 : 480
            var d = AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: codec.formatID, mFormatFlags: 0,
                                                mBytesPerPacket: 0, mFramesPerPacket: frames, mBytesPerFrame: 0,
                                                mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
            guard let out = AVAudioFormat(streamDescription: &d), let c = AVAudioConverter(from: pcm, to: out),
                  let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: frames) else { continue }
            c.bitRate = codec == .opus ? 24_000 : 32_000
            let fpp = c.outputFormat.streamDescription.pointee.mFramesPerPacket
            // The Opus decoder refuses the encoder's cookie; AAC-ELD needs it.
            let cookie = codec == .opus ? Data() : (c.magicCookie ?? Data())
            if codec == .aacELD, cookie.isEmpty { continue }
            converter = c
            compressed = c.outputFormat
            input = pcm
            pending = buffer
            framesPerPacket = fpp
            format = CallAudioFormat(codec: codec, format: AudioFormat(sampleRate: UInt32(Self.sampleRate), channels: 1,
                                                                       framesPerPacket: UInt16(fpp), cookie: cookie))
            return
        }
        return nil
    }

    /// Takes 48 kHz mono float PCM of any length; returns whole packets.
    public func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
        guard buffer.format.sampleRate == input.sampleRate, buffer.format.channelCount == 1,
              let src = buffer.floatChannelData?[0], let dst = pending.floatChannelData?[0] else { return [] }
        var packets: [Data] = []
        var offset = 0
        let total = Int(buffer.frameLength)
        while offset < total {
            let room = Int(framesPerPacket - pending.frameLength)
            let n = min(room, total - offset)
            (dst + Int(pending.frameLength)).update(from: src + offset, count: n)
            pending.frameLength += AVAudioFrameCount(n)
            offset += n
            if pending.frameLength == framesPerPacket {
                packets += encodeWhole(pending)
                pending.frameLength = 0
            }
        }
        return packets
    }

    private func encodeWhole(_ buffer: AVAudioPCMBuffer) -> [Data] {
        var fed = false
        var packets: [Data] = []
        while true {
            let out = AVAudioCompressedBuffer(format: compressed, packetCapacity: 4, maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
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
public final class CallAudioDecoder {
    public let output: AVAudioFormat
    private let compressed: AVAudioFormat
    private let converter: AVAudioConverter

    public init?(_ format: CallAudioFormat) {
        let f = format.format
        guard f.channels == 1 || f.channels == 2 else { return nil }
        var d = AudioStreamBasicDescription(mSampleRate: Double(f.sampleRate), mFormatID: format.codec.formatID, mFormatFlags: 0,
                                            mBytesPerPacket: 0, mFramesPerPacket: UInt32(f.framesPerPacket), mBytesPerFrame: 0,
                                            mChannelsPerFrame: UInt32(f.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let c = AVAudioFormat(streamDescription: &d),
              let pcm = AudioFormat.pcm(Double(f.sampleRate), UInt32(f.channels)) else { return nil }
        if format.codec == .aacELD { c.magicCookie = f.cookie }
        guard let conv = AVAudioConverter(from: c, to: pcm) else { return nil }
        if format.codec == .aacELD { conv.magicCookie = f.cookie }
        compressed = c
        output = pcm
        converter = conv
    }

    public func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard !packet.isEmpty, packet.count <= 4096,
              let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: max(compressed.streamDescription.pointee.mFramesPerPacket, 960) * 2)
        else { return nil }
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

/// Adaptive jitter buffer for call audio: waits for `target` packets before playing, grows the target after an
/// underrun (up to `most`), and skips ahead when more than `most` wait, so voice stays between 40 and 120 ms behind.
public struct JitterBuffer: Sendable, Equatable {
    public private(set) var target: Int
    public let least: Int, most: Int
    /// Packets handed to the player and not played yet.
    public private(set) var queued = 0
    private var started = false
    private var calmPackets = 0

    public init(least: Int = 2, most: Int = 6) {
        self.least = least
        self.most = most
        target = least
    }

    public enum Decision: Sendable, Equatable { case hold, play(count: Int), drop }

    /// A packet arrived. `held` is how many are held back, not yet given to the player.
    public mutating func arrived(held: Int) -> Decision {
        if !started {
            guard held >= target else { return .hold }
            started = true
            queued += held
            return .play(count: held)
        }
        if queued >= most { return .drop }
        queued += 1
        calmPackets += 1
        if calmPackets >= 250, target > least { target -= 1; calmPackets = 0 }      // 5 s without trouble
        return .play(count: 1)
    }

    public mutating func played() {
        queued = max(0, queued - 1)
        if queued == 0, started {
            // Ran dry: wait for a bigger cushion next time.
            started = false
            target = min(most, target + 1)
            calmPackets = 0
        }
    }
}
