// SPDX-License-Identifier: Apache-2.0
// A call's camera, microphone and speaker on this device (docs/VIDEO-CALL.md). One audio engine with voice processing
// (echo cancelling, noise suppression, gain) plays the other side's voice and the Mac's sound, so the canceller hears
// everything that comes out of the speaker. Nothing is recorded: frames go from the encoder to the link and from the
// decoder to the screen and speaker.

import AVFoundation
import CoreMedia
import os
import PortholeCore

/// What went wrong in a call, for Console and `log show` (never what was seen or said).
let callLog = Logger(subsystem: "app.porthole", category: "call")

/// While a call is live, the Mac's sound plays through the call's engine, so the echo canceller hears it.
final class CallAudioRoute: @unchecked Sendable {
    static let shared = CallAudioRoute()
    private let lock = NSLock()
    private var sink: ((AVAudioPCMBuffer) -> Void)?
    var isActive: Bool { lock.withLock { sink != nil } }
    func set(_ s: ((AVAudioPCMBuffer) -> Void)?) { lock.withLock { sink = s } }
    /// True when the buffer went to the call.
    func play(_ b: AVAudioPCMBuffer) -> Bool {
        guard let s = lock.withLock({ sink }) else { return false }
        s(b)
        return true
    }
}

final class CallMedia: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let link: CallLink
    /// The other side's camera. Its layer is left out of screenshots and screen recordings.
    let renderer = VideoRenderer()
    /// A second picture for system picture-in-picture (iOS), fed the same frames.
    var pipRenderer: VideoRenderer?
    private(set) var previewLayer: AVCaptureVideoPreviewLayer?

    private let queue = DispatchQueue(label: "porthole.call", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "porthole.call.audio", qos: .userInteractive)
    private var capture: AVCaptureSession?
    private var encoder: FrameEncoder?
    private var budget = CameraBudget(fps: 24, bitrate: 600_000)
    private var engine: AVAudioEngine?
    private var voice: AVAudioPlayerNode?
    private var macSound: AVAudioPlayerNode?
    private var macSoundFormat: AVAudioFormat?
    private var audioEncoder: CallAudioEncoder?
    private var micConverter: AVAudioConverter?
    private var decoder: CallAudioDecoder?
    private var jitter = JitterBuffer()
    private var held: [AVAudioPCMBuffer] = []
    private var run = 0
    /// `audioQueue`-confined: each problem is logged once per call, not 50 times a second.
    private var loggedMicError = false, loggedFirstSent = false, loggedVoiceDropped = false, loggedFirstPlayed = false
    private var micOn = true
    /// `queue`-confined: the camera may run only between `start` and `stop`.
    private var cameraOn = true
    private var videoActive = false
    /// `audioQueue`-confined: the engine is built only between `start` and `stop`.
    private var audioActive = false
    private var front = true
    /// Each list is touched only on its own queue.
    private var cameraObservers: [NSObjectProtocol] = []
    private var audioObservers: [NSObjectProtocol] = []
    /// Read by the encoder's queue, written on `queue`.
    private let paused = LockedFlag()
    /// How many times the camera was asked to start, inside a call (`queue`-confined; tests read `cameraStartCount`).
    private var cameraStarts = 0
    var cameraStartCount: Int { queue.sync { cameraStarts } }
    /// Camera frames encoded and skipped this second: many skips mean the link carries less than the camera sends.
    private let counts = SkipCounter()

    /// The camera paused by itself (left the screen, slow link), or came back. Main actor not guaranteed.
    var onCameraPause: (@Sendable (CallState.CameraPause?) -> Void)?
    /// The Mac host: the camera's bitrate, to take off the screen's ceiling (0 when it stops).
    var onBudget: (@Sendable (Int) -> Void)?

    init(link: CallLink) {
        self.link = link
        super.init()
        renderer.layer.preventsCapture = true
        renderer.onNeedKeyframe = { [weak link] in link?.requestKeyframe() }
    }

    // MARK: Start and stop

    func start(sendVideo: Bool) {
        audioQueue.async {
            self.audioActive = true
            (self.loggedMicError, self.loggedFirstSent, self.loggedVoiceDropped, self.loggedFirstPlayed) = (false, false, false, false)
            self.startAudio()
        }
        queue.async {
            self.videoActive = true
            self.cameraOn = sendVideo
            // A capture left from before (a camera turned on in a voice call) never outlives what this call sends.
            if sendVideo { self.startCamera() } else { self.stopCamera() }
        }
    }

    func stop() {
        queue.async {
            self.videoActive = false
            self.stopCamera()
        }
        audioQueue.async {
            // On this queue, after any `startAudio` already queued, so the Mac's sound always comes back.
            CallAudioRoute.shared.set(nil)
            self.audioActive = false
            self.audioObservers.forEach(NotificationCenter.default.removeObserver)
            self.audioObservers = []
            self.run += 1
            self.engine?.stop()
            self.engine = nil
            self.voice = nil
            self.macSound = nil
            self.decoder = nil
            self.audioEncoder = nil
            self.held.removeAll()
            #if os(iOS)
            // Back to what the Mac's sound uses on its own.
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            #endif
        }
        renderer.layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    // MARK: Controls

    func setMic(_ on: Bool) { audioQueue.async { self.micOn = on } }

    /// Does nothing outside a call (between `stop` and the next `start`).
    func setCamera(_ on: Bool) {
        queue.async {
            guard self.videoActive else { return }
            self.cameraOn = on
            if on { if self.capture == nil { self.startCamera() } else { self.capture?.startRunning() } } else { self.capture?.stopRunning() }
            self.onBudget?(on ? self.budget.currentBitrate : 0)
        }
    }

    #if os(iOS)
    func flipCamera() {
        queue.async {
            self.front.toggle()
            guard let s = self.capture else { return }
            s.beginConfiguration()
            s.inputs.forEach(s.removeInput)
            if let d = Self.camera(front: self.front), let input = try? AVCaptureDeviceInput(device: d), s.canAddInput(input) { s.addInput(input) }
            s.commitConfiguration()
            self.mirror(s)
            self.encoder?.requestKeyframe()
        }
    }
    #endif

    /// Once a second: whether the screen is cutting (the Mac host), or whether camera frames back up (everywhere).
    func yield(screenCutting: Bool) {
        queue.async {
            let (encoded, skipped) = self.counts.take()
            let behind = screenCutting || (encoded + skipped >= 5 && Double(skipped) > Double(encoded + skipped) * 0.2)
            let wasPaused = self.budget.isPaused
            guard self.budget.update(screenCutting: behind) else { return }
            self.paused.set(self.budget.isPaused)
            self.encoder?.setRate(fps: self.budget.currentFPS, bitrate: self.budget.currentBitrate)
            if self.cameraOn { self.onBudget?(self.budget.isPaused ? 0 : self.budget.currentBitrate) }
            if self.budget.isPaused != wasPaused { self.onCameraPause?(self.budget.isPaused ? .slowConnection : nil) }
        }
    }

    // MARK: Camera

    private static func camera(front: Bool) -> AVCaptureDevice? {
        #if os(iOS)
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back)
        #else
        return AVCaptureDevice.default(for: .video)
        #endif
    }

    private func mirror(_ s: AVCaptureSession) {
        // Your own inset looks like a mirror; what's sent is not mirrored.
        DispatchQueue.main.async {
            if let c = self.previewLayer?.connection, c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = self.front
            }
        }
    }

    private func stopCamera() {
        capture?.stopRunning()
        capture = nil
        encoder?.stop()
        encoder = nil
        cameraObservers.forEach(NotificationCenter.default.removeObserver)
        cameraObservers = []
        onBudget?(0)
    }

    private func startCamera() {
        guard videoActive else { return }
        cameraStarts += 1
        guard capture == nil, let device = Self.camera(front: front), let input = try? AVCaptureDeviceInput(device: device) else { return }
        let s = AVCaptureSession()
        s.beginConfiguration()
        if s.canSetSessionPreset(.vga640x480) { s.sessionPreset = .vga640x480 }
        guard s.canAddInput(input) else { return }
        s.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        out.alwaysDiscardsLateVideoFrames = true
        guard s.canAddOutput(out) else { return }
        s.addOutput(out)
        let enc = FrameEncoder(fps: budget.currentFPS, bitrate: budget.currentBitrate, codec: .h264)
        out.setSampleBufferDelegate(self, queue: enc.queue)
        #if os(iOS)
        if let c = out.connection(with: .video) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }     // upright on a phone held upright
        }
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            enc.setRate(fps: 15, bitrate: budget.currentBitrate)     // a warm phone sends fewer frames
        }
        #endif
        s.commitConfiguration()
        let link = self.link
        let counts = self.counts
        let paused = self.paused
        enc.shouldEncode = {
            guard !paused.value else { return false }
            let ok = link.canSendVideo
            counts.add(ok)
            return ok
        }
        enc.onFormat = { link.sendVideoFormat($0) }
        enc.onFrame = { link.sendVideoFrame($0) }
        enc.start()
        encoder = enc
        capture = s
        let preview = AVCaptureVideoPreviewLayer(session: s)
        preview.videoGravity = .resizeAspectFill
        DispatchQueue.main.async { self.previewLayer = preview; self.mirror(s) }
        #if os(iOS)
        cameraObservers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: s, queue: nil) { [weak self] _ in
            self?.onCameraPause?(.background)
        })
        cameraObservers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: s, queue: nil) { [weak self] _ in
            self?.onCameraPause?(nil)
            self?.keyframeRequested()
        })
        #endif
        s.startRunning()
        onBudget?(budget.currentBitrate)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = sampleBuffer.imageBuffer else { return }
        encoder?.submit(pixels)         // on the encoder's queue
    }

    /// The other side asked for a keyframe.
    func keyframeRequested() { queue.async { self.encoder?.requestKeyframe() } }

    // MARK: Audio

    private func startAudio() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        try? session.setActive(true)
        audioObservers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] n in
            guard (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue else { return }
            self?.audioQueue.async {
                guard let self, self.audioActive else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                self.buildEngine()
            }
        })
        #endif
        audioObservers.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] n in
            guard let self else { return }
            let changed = n.object as? AVAudioEngine
            // Turning on voice processing can post this while the engine keeps running (macOS moves it to an
            // aggregate device). Building again then would post it again, forever, and nothing would ever play.
            // Only an engine that really stopped (headphones, Bluetooth, a new sample rate) is built again.
            self.audioQueue.asyncAfter(deadline: .now() + 0.25) {
                guard changed === self.engine, self.engine?.isRunning != true else { return }
                callLog.notice("audio route changed, rebuilding the engine")
                self.buildEngine()
            }
        })
        audioEncoder = CallAudioEncoder(prefer: .opus)
        if let f = audioEncoder?.format {
            callLog.notice("call audio: sending \(f.codec == .opus ? "Opus" : "AAC-ELD", privacy: .public)")
            link.sendAudioFormat(f)
        } else {
            callLog.error("call audio: no encoder could be made")
        }
        buildEngine()
        CallAudioRoute.shared.set { [weak self] b in self?.audioQueue.async { self?.playMacSound(b) } }
    }

    /// Again after a route change (headphones, Bluetooth).
    private func buildEngine() {
        // A route change or an interruption queued just before `stop` must not build an engine (and a mic) after it.
        guard audioActive else { return }
        engine?.stop()
        run += 1
        held.removeAll()
        jitter = JitterBuffer()
        let e = AVAudioEngine()
        // A Mac mini or Mac Studio may have no microphone at all. Then the input node must not be touched: a tap on it
        // throws an Objective-C exception ("format mismatch") that ends the app, and voice processing can keep the
        // engine from starting, so the other side's voice wouldn't play either. The call goes on without our voice.
        let input: AVAudioInputNode? = Self.hasMicrophone ? e.inputNode : nil
        if let input {
            do { try input.setVoiceProcessingEnabled(true) } catch {
                callLog.error("call audio: voice processing failed: \(error.localizedDescription, privacy: .public)")
            }
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        } else {
            callLog.notice("call audio: no microphone, playing only")
        }
        let voice = AVAudioPlayerNode()
        e.attach(voice)
        if let d = decoder { e.connect(voice, to: e.mainMixerNode, format: d.output) }
        let mac = AVAudioPlayerNode()
        e.attach(mac)
        if let f = macSoundFormat { e.connect(mac, to: e.mainMixerNode, format: f) }
        micConverter = nil
        // The hardware side must have channels too: the output side alone can report a made-up format.
        let hardware = input?.inputFormat(forBus: 0)
        if let input, let enc = audioEncoder, let hardware, hardware.channelCount > 0, hardware.sampleRate > 0,
           let micFormat = Optional(input.outputFormat(forBus: 0)), micFormat.channelCount > 0, micFormat.sampleRate > 0 {
            callLog.notice("call audio: microphone \(micFormat.sampleRate, privacy: .public) Hz, \(micFormat.channelCount, privacy: .public) channels")
            micConverter = AVAudioConverter(from: micFormat, to: enc.input)
            if micConverter == nil { callLog.error("call audio: can't convert the microphone's format") }
            let mine = run
            input.installTap(onBus: 0, bufferSize: 960, format: micFormat) { [weak self] buffer, _ in
                self?.audioQueue.async { if let self, self.run == mine { self.sendMic(buffer) } }
            }
        }
        e.prepare()
        do { try e.start() } catch {
            callLog.error("call audio: the engine didn't start: \(error.localizedDescription, privacy: .public)")
        }
        guard e.isRunning else { engine = nil; return }
        // A player node with nothing connected throws an Objective-C exception on play(): the other side's format may
        // not have come yet (the engine is built again when it does).
        for node in [voice, mac] where !e.outputConnectionPoints(for: node, outputBus: 0).isEmpty { node.play() }
        engine = e
        self.voice = voice
        macSound = mac
    }

    /// The first channel of a float buffer as a mono buffer; the buffer itself when it is already mono.
    static func firstChannel(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let f = b.format
        guard f.channelCount > 1 else { return b }
        guard f.commonFormat == .pcmFormatFloat32, let src = b.floatChannelData,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: f.sampleRate, channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: max(b.frameLength, 1)),
              let dst = out.floatChannelData?[0] else { return nil }
        let n = Int(b.frameLength)
        if f.isInterleaved {
            let stride = Int(f.channelCount)
            for i in 0..<n { dst[i] = src[0][i * stride] }
        } else {
            dst.update(from: src[0], count: n)
        }
        out.frameLength = b.frameLength
        return out
    }

    /// Whether this device has a microphone to send. iPhones and iPads always do; a Mac mini may not.
    static var hasMicrophone: Bool {
        #if os(iOS)
        return true
        #else
        return AVCaptureDevice.default(for: .audio) != nil
        #endif
    }

    private func sendMic(_ tapped: AVAudioPCMBuffer) {
        guard let enc = audioEncoder, link.isLive else { return }
        // A Mac's voice-processed microphone can come as 3 or more channels (the MacBook Air's: 3), which have no
        // standard layout for AVAudioConverter to fold into one, and the iPhone heard nothing from such a Mac. The
        // voice processor puts the cleaned-up voice in the first channel: send that one.
        guard let buffer = Self.firstChannel(tapped) else { return }
        // The tap's buffers can change format with the device (a headset plugged in): convert from what came.
        if micConverter?.inputFormat != buffer.format { micConverter = AVAudioConverter(from: buffer.format, to: enc.input) }
        guard let conv = micConverter else { return }
        let ratio = enc.input.sampleRate / buffer.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: enc.input, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16) else { return }
        var fed = false
        var error: NSError?
        conv.convert(to: out, error: &error) { _, state in
            if fed { state.pointee = .noDataNow; return nil }
            fed = true
            state.pointee = .haveData
            return buffer
        }
        // Muted: send silence-free nothing; the other side shows "muted".
        if let error, !loggedMicError { loggedMicError = true; callLog.error("call audio: microphone conversion failed: \(error.localizedDescription, privacy: .public)") }
        guard micOn, out.frameLength > 0 else { return }
        let packets = enc.encode(out)
        if !packets.isEmpty, !loggedFirstSent { loggedFirstSent = true; callLog.notice("call audio: first microphone packet sent") }
        for p in packets { link.sendAudioPacket(p) }
    }

    /// From the link's reader.
    func receive(_ media: CallLink.Media) {
        switch media {
        case .videoFormat(let f):
            callLog.notice("call video: \(f.width, privacy: .public)x\(f.height, privacy: .public), codec \(f.codec.rawValue, privacy: .public)")
            renderer.setFormat(f)
            pipRenderer?.setFormat(f)
        case .videoFrame(let f):
            renderer.enqueue(f)
            pipRenderer?.enqueue(f)
        case .keyframeRequest:
            keyframeRequested()
        case .audioFormat(let f):
            audioQueue.async {
                self.decoder = CallAudioDecoder(f)
                if self.decoder == nil { callLog.error("call audio: can't decode codec \(f.codec.rawValue, privacy: .public)") }
                if let d = self.decoder, let e = self.engine, let v = self.voice {
                    e.connect(v, to: e.mainMixerNode, format: d.output)
                    if e.isRunning { v.play() }
                }
            }
        case .audioPacket(let p):
            audioQueue.async { self.playVoice(p) }
        }
    }

    private func playVoice(_ packet: Data) {
        guard let decoder, let voice, engine?.isRunning == true else {
            if !loggedVoiceDropped { loggedVoiceDropped = true; callLog.notice("call audio: voice arrived before the player was ready") }
            return
        }
        guard let pcm = decoder.decode(packet) else {
            if !loggedVoiceDropped { loggedVoiceDropped = true; callLog.error("call audio: a voice packet didn't decode") }
            return
        }
        if !loggedFirstPlayed { loggedFirstPlayed = true; callLog.notice("call audio: first voice packet decoded") }
        held.append(pcm)
        switch jitter.arrived(held: held.count) {
        case .hold: return
        case .drop: held.removeAll()
        case .play:
            let mine = run
            for b in held {
                voice.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    self?.audioQueue.async { if let self, self.run == mine { self.jitter.played() } }
                }
            }
            held.removeAll()
        }
    }

    private func playMacSound(_ b: AVAudioPCMBuffer) {
        guard let e = engine, e.isRunning, let node = macSound else { return }
        if macSoundFormat != b.format {
            macSoundFormat = b.format
            e.connect(node, to: e.mainMixerNode, format: b.format)
            node.play()
        }
        node.scheduleBuffer(b)
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set(_ v: Bool) { lock.withLock { on = v } }
}

final class SkipCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var encoded = 0, skipped = 0
    func add(_ ok: Bool) { lock.withLock { if ok { encoded += 1 } else { skipped += 1 } } }
    func take() -> (Int, Int) { lock.withLock { defer { encoded = 0; skipped = 0 }; return (encoded, skipped) } }
}
