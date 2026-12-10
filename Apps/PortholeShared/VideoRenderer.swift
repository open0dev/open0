// SPDX-License-Identifier: Apache-2.0
// Hardware decode + display: compressed HEVC/H.264 samples go straight into an
// AVSampleBufferDisplayLayer (VideoToolbox decodes on the GPU's media engine).

import AVFoundation
import CoreMedia
import PortholeCore
import QuartzCore

final class VideoRenderer: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()

    /// Called (on any thread) when the decoder needs a fresh keyframe.
    var onNeedKeyframe: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var frames = 0
    private var needsKeyframe = true
    private var lastKeyframeAsk: UInt64 = 0

    private(set) var videoSize: CGSize = .zero

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    /// Frames rendered since the last call (for the fps HUD).
    func takeFrameCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = frames
        frames = 0
        return n
    }

    func setFormat(_ vf: VideoFormat) {
        let arrays = vf.parameterSets.map { [UInt8]($0) }
        let buffers: [UnsafeMutablePointer<UInt8>] = arrays.map { a in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(a.count, 1))
            p.initialize(from: a, count: a.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = arrays.map(\.count)

        var fd: CMVideoFormatDescription?
        let status: OSStatus
        switch vf.codec {
        case .hevc:
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
        case .h264:
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
        }
        guard status == noErr, let fd else { return }

        lock.lock()
        format = fd
        needsKeyframe = true
        videoSize = CGSize(width: vf.width, height: vf.height)
        lock.unlock()
        layer.sampleBufferRenderer.flush()
    }

    func enqueue(_ frame: VideoFrame) {
        lock.lock()
        let fd = format
        let waitingForKey = needsKeyframe
        lock.unlock()

        guard let fd else { onNeedKeyframe?(); return }
        if waitingForKey && !frame.isKeyframe {
            // Can't decode a P-frame yet. The keyframe was lost (or came before its format): ask again, at most
            // once a second, instead of a blank picture until the encoder's next scheduled one.
            let now = DispatchTime.now().uptimeNanoseconds
            let ask: Bool = lock.withLock {
                guard now &- lastKeyframeAsk > 1_000_000_000 else { return false }
                lastKeyframeAsk = now
                return true
            }
            if ask { onNeedKeyframe?() }
            return
        }

        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            lock.lock(); needsKeyframe = true; lock.unlock()
            onNeedKeyframe?()
            if !frame.isKeyframe { return }
        }

        guard let sample = makeSampleBuffer(frame.sample, format: fd) else { return }
        renderer.enqueue(sample)

        lock.lock()
        if frame.isKeyframe { needsKeyframe = false }
        frames += 1
        lock.unlock()
    }

    private func makeSampleBuffer(_ data: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let length = data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: length, flags: 0,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return nil }
        let copied = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var sample: CMSampleBuffer?
        var size = length
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                        sampleBufferOut: &sample) == noErr,
              let sample else { return nil }

        // No clock: show each frame as soon as it is decoded (lowest latency).
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
