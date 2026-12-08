// SPDX-License-Identifier: Apache-2.0
// Plays the Mac's sound with a short buffer: enough to ride out uneven arrival, little enough to stay in sync.

import AVFoundation
import PortholeCore

final class AudioPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "porthole.audio.play", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var decoder: AudioDecoder?
    private var held: [AVAudioPCMBuffer] = []
    private var queued = 0                      // buffers the player still has
    private var run = 0
    private static let start = 5, most = 25     // of about 11 ms each

    private var observers: [NSObjectProtocol] = []

    func start(_ format: AudioFormat) {
        queue.async { [self] in
            end()
            guard let d = AudioDecoder(format) else { return }
            #if os(iOS)
            if !CallAudioRoute.shared.isActive {        // a call keeps its own category
                try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
                try? AVAudioSession.sharedInstance().setActive(true)
            }
            #endif
            decoder = d
            observers = [NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] n in
                guard let self else { return }
                let changed = n.object as? AVAudioEngine
                self.queue.async { if changed === self.engine, self.decoder != nil { self.build() } }
            }]
            #if os(iOS)
            observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] n in
                guard (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue else { return }
                self?.queue.async {
                    guard let self, self.decoder != nil else { return }
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self.build()
                }
            })
            #endif
            build()
        }
    }

    /// Again after headphones come or go.
    private func build() {
        guard let decoder else { return }
        node?.stop()
        engine?.stop()
        let e = AVAudioEngine(), n = AVAudioPlayerNode()
        e.attach(n)
        e.connect(n, to: e.mainMixerNode, format: decoder.output)
        run += 1
        queued = 0
        held.removeAll()
        guard (try? e.start()) != nil else { engine = nil; node = nil; return }
        n.play()
        engine = e
        node = n
    }

    func play(_ packet: Data) {
        queue.async { [self] in
            guard let decoder, let pcm = decoder.decode(packet) else { return }
            // During a call the Mac's sound plays through the call's engine, so the echo canceller hears it.
            if CallAudioRoute.shared.play(pcm) { return }
            guard node != nil, engine?.isRunning == true else { return }
            // Behind: skip ahead rather than stay late.
            guard queued < Self.most else { return }
            if queued == 0 {
                held.append(pcm)
                guard held.count >= Self.start else { return }
                held.forEach(schedule)
                held.removeAll()
            } else {
                schedule(pcm)
            }
        }
    }

    private func schedule(_ b: AVAudioPCMBuffer) {
        queued += 1
        let mine = run
        node?.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.queue.async { if let self, self.run == mine { self.queued -= 1 } }
        }
    }

    func stop() { queue.async { self.end() } }

    private func end() {
        guard decoder != nil else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        run += 1
        node?.stop()
        engine?.stop()
        engine = nil
        node = nil
        decoder = nil
        held.removeAll()
        queued = 0
        #if os(iOS)
        if !CallAudioRoute.shared.isActive { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
    }
}
