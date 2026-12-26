// SPDX-License-Identifier: Apache-2.0
// ScreenCaptureKit -> VideoToolbox HEVC (low latency, no B-frames) -> callbacks.
//
// Back-pressure: we never drop *encoded* frames (that would corrupt the P-frame
// chain). Instead, when the network is behind (`shouldEncode` returns false),
// we skip encoding the captured frame and re-encode the latest skipped frame
// once the backlog clears, so the client always converges on the current screen.
// How often that happens also sets the bitrate (BitrateController).

import CoreMedia
import Foundation
import PortholeCore
import ScreenCaptureKit
import VideoToolbox

final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Config {
        var maxWidth = 3024
        var fps = 60
        var bitrate = 20_000_000

        /// The Mac's own settings are the ceiling; a client can only go below them.
        func at(_ level: QualityLevel) -> Config {
            switch level {
            case .high: return self
            case .balanced: return Config(maxWidth: min(maxWidth, 2240), fps: fps, bitrate: max(bitrate / 2, min(bitrate, 2_000_000)))
            case .low: return Config(maxWidth: min(maxWidth, 1600), fps: min(fps, 30), bitrate: max(bitrate / 5, min(bitrate, 1_500_000)))
            }
        }
    }

    let display: SCDisplay
    let width: Int
    let height: Int
    let config: Config

    var onFormat: ((VideoFormat) -> Void)?
    var onFrame: ((VideoFrame) -> Void)?
    /// Capture ended by itself, for example because the display went away.
    var onStopped: (() -> Void)?
    var shouldEncode: () -> Bool = { true }
    /// Once a second, on the capture queue: whether the bitrate controller is cutting (the camera yields then).
    var onSecond: ((_ cutting: Bool) -> Void)?

    private let queue = DispatchQueue(label: "porthole.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var codec: VideoCodec = .hevc
    private var lastFormat: VideoFormat?
    private var forceKeyframe = true                    // queue-confined
    private var skipped: (CVPixelBuffer, CMTime)?       // queue-confined
    private var retryTimer: DispatchSourceTimer?
    private lazy var rate = BitrateController(ceiling: config.bitrate)     // queue-confined
    private var window = (encoded: 0, skipped: 0, ticks: 0)              // queue-confined

    /// The main display, woken first if it is off.
    static func awakeDisplay(_ id: CGDirectDisplayID? = nil) async throws -> SCDisplay {
        var last: Error?
        for attempt in 0..<3 {
            let awake = await Display.ensureAwake()
            do {
                let display = try await find(id)
                if awake || attempt == 2 { return display }
            } catch { last = error }
            try await Task.sleep(for: .milliseconds(700))
        }
        throw last ?? WireError.unexpected("no display to capture")
    }

    /// That display, or the main one when it's gone.
    static func find(_ id: CGDirectDisplayID?) async throws -> SCDisplay {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        if let id, let wanted = content.displays.first(where: { $0.displayID == id }) { return wanted }
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw WireError.unexpected("The Mac's display is off and couldn't be turned on. If its lid is closed, open it or connect a display.")
        }
        return display
    }

    init(display: SCDisplay, config: Config) {
        self.display = display
        self.config = config
        // Native pixel size (Retina), scaled down to maxWidth, kept even for the encoder.
        var w = display.width * 2, h = display.height * 2
        if let mode = CGDisplayCopyDisplayMode(display.displayID) {
            w = mode.pixelWidth
            h = mode.pixelHeight
        }
        if w > config.maxWidth {
            h = Int(Double(h) * Double(config.maxWidth) / Double(w))
            w = config.maxWidth
        }
        self.width = w & ~1
        self.height = h & ~1
        super.init()
    }

    // MARK: Lifecycle

    func start() async throws {
        try makeEncoder()

        let filter = await Self.filter(display)
        let shown = pointerLock.withLock { pointerShown }
        let s = SCStream(filter: filter, configuration: configuration(pointer: shown), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        if pointerLock.withLock({ pointerShown }) != shown { updatePointer() }      // asked for while starting

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        retryTimer = timer
        exclusionsToken = CaptureExclusions.shared.observe { [weak self] in
            await self?.updateFilter().value
        }
        hostLog("Capturing display \(display.displayID) at \(width)x\(height) @\(config.fps)fps, \(codec), \(config.bitrate / 1_000_000) Mbps")
    }

    private func configuration(pointer: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = pointer
        cfg.queueDepth = 5
        return cfg
    }

    private let pointerLock = NSLock()
    private var pointerShown = true
    private var pointerChain: Task<Void, Never>?

    /// Shows the pointer in the picture or leaves it out. Safe from any thread, also before `start`.
    func setPointer(shown: Bool) {
        let changed = pointerLock.withLock { () -> Bool in
            defer { pointerShown = shown }
            return pointerShown != shown
        }
        if changed { updatePointer() }
    }

    /// One after another, each reading the newest wish, so the last one asked for is the one that stays.
    private func updatePointer() {
        pointerLock.withLock {
            let previous = pointerChain
            pointerChain = Task { [weak self] in
                await previous?.value
                guard let self, let stream = self.stream else { return }
                try? await stream.updateConfiguration(self.configuration(pointer: self.pointerLock.withLock { self.pointerShown }))
            }
        }
    }

    /// The display without the windows Open0 keeps out of its own capture (the call window).
    private static func filter(_ display: SCDisplay) async -> SCContentFilter {
        let ids = CaptureExclusions.shared.windowIDs
        guard !ids.isEmpty, let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return SCContentFilter(display: display, excludingWindows: [])
        }
        return SCContentFilter(display: display, excludingWindows: content.windows.filter { ids.contains($0.windowID) })
    }

    private var exclusionsToken: CaptureExclusions.Token?

    private let filterLock = NSLock()
    private var filterChain: Task<Void, Never>?

    /// Filter updates run one after another, each reading the list when it starts, so the latest list always lands
    /// last (two at once could otherwise finish in either order).
    private func updateFilter() -> Task<Void, Never> {
        filterLock.withLock {
            let previous = filterChain
            let t = Task { [weak self] in
                await previous?.value
                guard let self, let stream = self.stream else { return }
                try? await stream.updateContentFilter(await Self.filter(self.display))
            }
            filterChain = t
            return t
        }
    }

    /// During a call the camera's bitrate comes off the top of the screen's.
    func setCallBudget(_ bits: Int) {
        // A camera is sending while the budget is set: keyframes stay small for the call's sake.
        setCallKeyframeCap(bits > 0)
        queue.async {
            if let b = self.rate.setCallBudget(bits) { self.setBitrate(b) }
        }
    }

    func stop() async {
        exclusionsToken = nil
        retryTimer?.cancel()
        retryTimer = nil
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        queue.sync {
            if let e = encoder {
                VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(e)
            }
            encoder = nil
            skipped = nil
        }
    }

    func requestKeyframe() {
        queue.async { self.forceKeyframe = true }
    }

    // MARK: Capture

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        // Only `.complete` frames carry new pixels; `.idle` means nothing changed.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        let pts = sampleBuffer.presentationTimeStamp
        if shouldEncode() {
            skipped = nil
            window.encoded += 1
            encode(pixelBuffer, pts: pts)
        } else {
            skipped = (pixelBuffer, pts)
            window.skipped += 1
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        hostLog("!! Screen capture stopped: \(error.localizedDescription)")
        onStopped?()
    }

    /// Every 100 ms on the capture queue.
    private func tick() {
        retrySkipped()
        window.ticks += 1
        guard window.ticks >= 10 else { return }
        if let bitrate = rate.second(encoded: window.encoded, skipped: window.skipped) { setBitrate(bitrate) }
        window = (0, 0, 0)
        onSecond?(rate.cutting)
    }

    private func retrySkipped() {
        guard let pending = skipped, shouldEncode() else { return }
        let pb = pending.0
        skipped = nil
        // Use "now" as the timestamp so it stays monotonic after the skip.
        encode(pb, pts: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    // MARK: Encoding

    private func makeEncoder() throws {
        var session: VTCompressionSession?
        var chosen: VideoCodec = .hevc
        var status: OSStatus = -1

        let attempts: [(CMVideoCodecType, VideoCodec, Bool)] = [
            (kCMVideoCodecType_HEVC, .hevc, true),   // low-latency rate control
            (kCMVideoCodecType_HEVC, .hevc, false),
            (kCMVideoCodecType_H264, .h264, true),
            (kCMVideoCodecType_H264, .h264, false),
        ]
        for (type, c, lowLatency) in attempts {
            let spec: CFDictionary? = lowLatency
                ? [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as [CFString: Any] as CFDictionary
                : nil
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            if status == noErr, session != nil { chosen = c; break }
        }
        guard status == noErr, let s = session else { throw WireError.unexpected("VTCompressionSessionCreate failed: \(status)") }

        func set(_ key: CFString, _ value: CFTypeRef) {
            let st = VTSessionSetProperty(s, key: key, value: value)
            if st != noErr { hostLog("   (encoder property \(key) not supported: \(st))") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel,
            chosen == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: config.fps))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: config.fps * 10))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 10))
        Self.setRate(s, config.bitrate, keyframeCap: keyframeCap)
        VTCompressionSessionPrepareToEncodeFrames(s)

        encoder = s
        codec = chosen
    }

    /// During a call, no more than this many bytes in any quarter second (or 1.5x the quarter second's average, if
    /// that is more), so a keyframe stays small on a slow link: a sharp picture comes back over the next frames
    /// instead of arriving all at once ahead of the voice. Scaling with the bitrate keeps it from lowering the
    /// average on a fast link, which `BitrateController` wouldn't know about.
    static let callKeyframeCap = 96 * 1024
    /// Queue-confined. Set while a call is live.
    private var keyframeCap: Int?
    private var lastBitrate: Int?

    static func rateLimits(bitrate: Int, keyframeCap: Int?) -> [NSNumber] {
        // Cap bursts at ~1.5x the average over one second, and during a call also over a quarter second.
        var limits = [NSNumber(value: Int(Double(bitrate) * 1.5 / 8)), NSNumber(value: 1)]
        if let keyframeCap { limits += [NSNumber(value: max(keyframeCap, Int(Double(bitrate) * 1.5 / 8 / 4))), NSNumber(value: 0.25)] }
        return limits
    }

    @discardableResult
    static func setRate(_ s: VTCompressionSession, _ bitrate: Int, keyframeCap: Int?) -> OSStatus {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        let st = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                                      value: rateLimits(bitrate: bitrate, keyframeCap: keyframeCap) as CFArray)
        if st != noErr, keyframeCap != nil {
            // An encoder that takes only one pair keeps the one-second cap.
            hostLog("   (two data rate limits not supported: \(st))")
            return VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                                        value: rateLimits(bitrate: bitrate, keyframeCap: nil) as CFArray)
        }
        return st
    }

    /// A call started or ended: cap the size of keyframes while it's live (on the encoder's queue).
    func setCallKeyframeCap(_ on: Bool) {
        queue.async {
            self.keyframeCap = on ? Self.callKeyframeCap : nil
            if let encoder = self.encoder { Self.setRate(encoder, self.lastBitrate ?? self.config.bitrate, keyframeCap: self.keyframeCap) }
        }
    }

    /// Changes the running encoder's bitrate; it applies from the next frame, no keyframe needed.
    private func setBitrate(_ bitrate: Int) {
        guard let encoder else { return }
        lastBitrate = bitrate
        Self.setRate(encoder, bitrate, keyframeCap: keyframeCap)
        hostLog("Bitrate now \(String(format: "%.1f", Double(bitrate) / 1_000_000)) of \(config.bitrate / 1_000_000) Mbps")
    }

    private func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let encoder else { return }
        var props: CFDictionary?
        if forceKeyframe {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as [CFString: Any] as CFDictionary
            forceKeyframe = false
        }
        VTCompressionSessionEncodeFrame(encoder, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample else { return }
            self.handleEncoded(sample)
        }
    }

    private func handleEncoded(_ sample: CMSampleBuffer) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        if isKeyframe, let fd = sample.formatDescription {
            let format = VideoFormat(codec: codec, width: width, height: height, parameterSets: parameterSets(fd))
            if format != lastFormat {
                lastFormat = format
                onFormat?(format)
            }
        }

        guard let block = sample.dataBuffer else { return }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let st = data.withUnsafeMutableBytes { buf in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: buf.baseAddress!)
        }
        guard st == kCMBlockBufferNoErr else { return }

        let seconds = CMTimeGetSeconds(sample.presentationTimeStamp)
        let micros = seconds.isFinite ? UInt64(max(0, seconds) * 1_000_000) : 0
        onFrame?(VideoFrame(ptsMicros: micros, isKeyframe: isKeyframe, sample: data))
    }

    private func parameterSets(_ fd: CMFormatDescription) -> [Data] {
        var count = 0
        var sets: [Data] = []
        switch codec {
        case .hevc:
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
        case .h264:
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
        }
        return sets
    }
}
