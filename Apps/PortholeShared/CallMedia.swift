// SPDX-License-Identifier: Apache-2.0
// A call's camera, microphone and speaker on this device (docs/VIDEO-CALL.md). One audio engine with voice processing
// (echo cancelling, noise suppression, gain) plays the other side's voice and the Mac's sound, so the canceller hears
// everything that comes out of the speaker. Nothing is recorded: frames go from the encoder to the link and from the
// decoder to the screen and speaker.

import AVFoundation
import CoreMedia
import PortholeCore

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
    private var micOn = true
    private var cameraOn = true
    private var front = true
    private var observers: [NSObjectProtocol] = []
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
        cameraOn = sendVideo
        audioQueue.async { self.startAudio() }
        if sendVideo { queue.async { self.startCamera() } }
    }

    func stop() {
        CallAudioRoute.shared.set(nil)
        queue.async {
            self.capture?.stopRunning()
            self.capture = nil
            self.encoder?.stop()
            self.encoder = nil
            self.onBudget?(0)
        }
        audioQueue.async {
            self.observers.forEach(NotificationCenter.default.removeObserver)
            self.observers = []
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

    func setCamera(_ on: Bool) {
        queue.async {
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

    private func startCamera() {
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
        enc.shouldEncode = { [weak self] in
            guard self?.budget.isPaused != true else { return false }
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
        observers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: s, queue: nil) { [weak self] _ in
            self?.onCameraPause?(.background)
        })
        observers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: s, queue: nil) { [weak self] _ in
            self?.onCameraPause?(nil)
            self?.encoder?.requestKeyframe()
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
    func keyframeRequested() { encoder?.requestKeyframe() }

    // MARK: Audio

    private func startAudio() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        try? session.setActive(true)
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] n in
            guard (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue else { return }
            self?.audioQueue.async { try? AVAudioSession.sharedInstance().setActive(true); self?.buildEngine() }
        })
        #endif
        observers.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] n in
            guard let self else { return }
            let changed = n.object as? AVAudioEngine
            self.audioQueue.async { if changed === self.engine { self.buildEngine() } }
        })
        audioEncoder = CallAudioEncoder(prefer: .opus)
        if let f = audioEncoder?.format { link.sendAudioFormat(f) }
        buildEngine()
        CallAudioRoute.shared.set { [weak self] b in self?.audioQueue.async { self?.playMacSound(b) } }
    }

    /// Again after a route change (headphones, Bluetooth).
    private func buildEngine() {
        engine?.stop()
        run += 1
        held.removeAll()
        jitter = JitterBuffer()
        let e = AVAudioEngine()
        let input = e.inputNode
        try? input.setVoiceProcessingEnabled(true)
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        let voice = AVAudioPlayerNode()
        e.attach(voice)
        if let d = decoder { e.connect(voice, to: e.mainMixerNode, format: d.output) }
        let mac = AVAudioPlayerNode()
        e.attach(mac)
        if let f = macSoundFormat { e.connect(mac, to: e.mainMixerNode, format: f) }
        let micFormat = input.outputFormat(forBus: 0)
        if let enc = audioEncoder, micFormat.sampleRate > 0 {
            micConverter = AVAudioConverter(from: micFormat, to: enc.input)
            let mine = run
            input.installTap(onBus: 0, bufferSize: 960, format: micFormat) { [weak self] buffer, _ in
                self?.audioQueue.async { if let self, self.run == mine { self.sendMic(buffer) } }
            }
        }
        e.prepare()
        guard (try? e.start()) != nil, e.isRunning else { engine = nil; return }
        // A player node with nothing connected throws an Objective-C exception on play(): the other side's format may
        // not have come yet (the engine is built again when it does).
        for node in [voice, mac] where !e.outputConnectionPoints(for: node, outputBus: 0).isEmpty { node.play() }
        engine = e
        self.voice = voice
        macSound = mac
    }

    private func sendMic(_ buffer: AVAudioPCMBuffer) {
        guard let enc = audioEncoder, let conv = micConverter, link.isLive else { return }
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
        guard micOn, out.frameLength > 0 else { return }
        for p in enc.encode(out) { link.sendAudioPacket(p) }
    }

    /// From the link's reader.
    func receive(_ media: CallLink.Media) {
        switch media {
        case .videoFormat(let f):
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
        guard let decoder, let voice, engine?.isRunning == true, let pcm = decoder.decode(packet) else { return }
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

final class SkipCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var encoded = 0, skipped = 0
    func add(_ ok: Bool) { lock.withLock { if ok { encoded += 1 } else { skipped += 1 } } }
    func take() -> (Int, Int) { lock.withLock { defer { encoded = 0; skipped = 0 }; return (encoded, skipped) } }
}
