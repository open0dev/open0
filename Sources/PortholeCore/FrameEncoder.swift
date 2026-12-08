// SPDX-License-Identifier: Apache-2.0
// Pixel buffers -> HEVC (or H.264 for call cameras), following ScreenStreamer's rules (never drop an
// encoded frame; when behind, skip encoding and send the newest picture later).
// Also rebuilds itself when the size changes or iOS invalidates the hardware session.

import CoreMedia
import Foundation
import VideoToolbox

public final class FrameEncoder: @unchecked Sendable {
    public let queue = DispatchQueue(label: "porthole.encode", qos: .userInteractive)
    public var onFormat: (@Sendable (VideoFormat) -> Void)?
    public var onFrame: (@Sendable (VideoFrame) -> Void)?
    public var onNote: (@Sendable (String) -> Void)?
    public var shouldEncode: @Sendable () -> Bool = { true }

    public let codec: VideoCodec
    private var fps: Int
    private var bitrate: Int
    // Everything below is confined to `queue`.
    private var session: VTCompressionSession?
    private var size = (0, 0)
    private var latest: CVPixelBuffer?
    private var dirty = false
    private var forceKey = true
    private var lastSent = DispatchTime(uptimeNanoseconds: 0)
    private var lastFormat: VideoFormat?
    private var lastErrorNote = DispatchTime(uptimeNanoseconds: 0)
    private var timer: DispatchSourceTimer?

    public init(fps: Int = 30, bitrate: Int = 4_000_000, codec: VideoCodec = .hevc) {
        self.fps = fps
        self.bitrate = bitrate
        self.codec = codec
    }

    /// Changes the frame rate and bitrate without a new keyframe (the camera yielding to the screen).
    public func setRate(fps: Int, bitrate: Int) {
        queue.async {
            guard fps != self.fps || bitrate != self.bitrate else { return }
            self.fps = max(fps, 1)
            self.bitrate = max(bitrate, 50_000)
            if let s = self.session {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: self.bitrate))
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: self.fps))
            }
        }
    }

    public func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(max(1000 / fps / 2, 10)))
        t.setEventHandler { [weak self] in self?.flush() }
        t.resume()
        timer = t
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        queue.async {
            if let s = self.session { VTCompressionSessionInvalidate(s) }
            self.session = nil
            self.latest = nil
        }
    }

    /// Call on `queue`.
    public func submit(_ pixels: CVPixelBuffer) {
        latest = pixels
        dirty = true
        flush()
    }

    /// A still screen produces no new frames, so this re-sends the last one.
    public func requestKeyframe() { queue.async { self.forceKey = true; self.dirty = self.latest != nil; self.flush() } }

    private func flush() {
        guard dirty, let pixels = latest, shouldEncode() else { return }
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds - lastSent.uptimeNanoseconds >= UInt64(1_000_000_000 / fps) * 9 / 10 else { return }
        let newSize = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        if session == nil || newSize != size { rebuild(newSize) }
        guard let session else { return }
        dirty = false
        lastSent = now
        let props = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as [CFString: Any] as CFDictionary : nil
        forceKey = false
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels,
                                                     presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                                     duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            self.queue.async {
                // A late callback from a replaced session must not mix into the new stream.
                guard self.session === session else { return }
                if status == noErr, let sample { self.emit(sample, newSize) } else if status != noErr { self.failed(status) }
            }
        }
        if status != noErr { failed(status) }
    }

    private func failed(_ status: OSStatus) {
        let now = DispatchTime.now()
        if now.uptimeNanoseconds - lastErrorNote.uptimeNanoseconds > 1_000_000_000 {
            lastErrorNote = now
            onNote?("encoder error \(status), rebuilding")
        }
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
        forceKey = true
        dirty = latest != nil
    }

    private func rebuild(_ newSize: (Int, Int)) {
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
        size = newSize
        forceKey = true
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(newSize.0), height: Int32(newSize.1),
                                                codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
                                                encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { lastSent = .now(); failed(status); return }
        func set(_ key: CFString, _ value: CFTypeRef) { VTSessionSetProperty(s, key: key, value: value) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, codec == .h264 ? kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 10))
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        onNote?("encoder \(newSize.0)x\(newSize.1)")
    }

    private func emit(_ sample: CMSampleBuffer, _ size: (Int, Int)) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if key, let fd = sample.formatDescription {
            let sets = codec == .h264 ? Self.h264ParameterSets(fd) : Self.parameterSets(fd)
            let format = VideoFormat(codec: codec, width: size.0, height: size.1, parameterSets: sets)
            if format != lastFormat { lastFormat = format; onFormat?(format) }
        }
        guard let block = sample.dataBuffer else { return }
        var data = Data(count: CMBlockBufferGetDataLength(block))
        let st = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard st == noErr else { return }
        onFrame?(VideoFrame(ptsMicros: UInt64(max(0, CMTimeGetSeconds(sample.presentationTimeStamp)) * 1_000_000), isKeyframe: key, sample: data))
    }

    private static func parameterSets(_ fd: CMFormatDescription) -> [Data] {
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                           parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        return (0..<count).compactMap { i in
            var p: UnsafePointer<UInt8>?
            var n = 0
            let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                                                                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            return st == noErr ? p.map { Data(bytes: $0, count: n) } : nil
        }
    }

    private static func h264ParameterSets(_ fd: CMFormatDescription) -> [Data] {
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                           parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        return (0..<count).compactMap { i in
            var p: UnsafePointer<UInt8>?
            var n = 0
            let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                                                                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            return st == noErr ? p.map { Data(bytes: $0, count: n) } : nil
        }
    }
}
