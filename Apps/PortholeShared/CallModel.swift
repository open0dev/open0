// SPDX-License-Identifier: Apache-2.0
// What a call looks like to the person, on any side (docs/VIDEO-CALL.md): calling, ringing, live, with mute, camera
// and the other side's state. Permissions are asked here, the first time a call starts or is answered.

import AVFoundation
import Foundation
import PortholeCore

@MainActor
final class CallModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case calling(video: Bool)
        case ringing(video: Bool)
        case live(since: Date)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var micOn = true
    @Published private(set) var cameraOn = true
    @Published private(set) var sendsVideo = false
    @Published private(set) var peerVideo = false
    @Published private(set) var peerMuted = false
    @Published private(set) var peerCameraOff = false
    @Published private(set) var peerCameraPaused: CallState.CameraPause?
    @Published private(set) var ownCameraPaused: CallState.CameraPause?
    /// Something to tell the person once: declined, no answer, no permission.
    @Published var notice: String?
    /// Camera or microphone access was refused in Settings.
    @Published private(set) var needsSettings = false
    @Published private(set) var preview: AVCaptureVideoPreviewLayer?

    let link: CallLink
    let media: CallMedia
    let peerName: String
    /// The calling side has Premium, from the invite. The Mac reads it for auto-answer.
    private(set) var peerPremium = false
    /// Set by the owner: called when the phase changes (a notification, the ring, the in-use bar).
    var onPhase: ((Phase) -> Void)?
    /// Whether this side says it has Premium in its invites (the iPhone and iPad only).
    var premium: () -> Bool? = { nil }
    /// Answer a ringing call by itself, camera off (Premium, docs/VIDEO-CALL.md). Checked when it rings.
    var autoAnswer: () -> Bool = { false }
    /// Set while an automatic answer is on its way, so `.started` can say so.
    private var answeredAutomatically = false

    var isLive: Bool { if case .live = phase { return true } else { return false } }
    var canCall: Bool { link.peerAccepts && phase == .idle }

    /// `observe: false` when the owner already listens to the link (the Mac host's engine does, for its log) and hands
    /// events over with `handle`.
    init(link: CallLink, peerName: String, observe: Bool = true) {
        self.link = link
        self.peerName = peerName
        media = CallMedia(link: link)
        if observe { link.onEvent = { [weak self] e in Task { @MainActor in self?.handle(e) } } }
        // Weak: the media holds the link, so a strong capture would keep both (and the renderer) alive forever.
        link.onMedia = { [weak media] in media?.receive($0) }
        media.onCameraPause = { [weak self] p in Task { @MainActor in self?.cameraPaused(p) } }
    }

    // MARK: Ours

    func call(video: Bool) async {
        guard canCall else { return }
        guard let allowed = await Self.askPermissions(video: video) else {
            needsSettings = true
            notice = String(localized: "Open0 can't use the microphone. Turn it on in Settings.")
            return
        }
        link.invite(video: video && allowed.camera, premium: premium())
    }

    func answer(video: Bool) async {
        guard case .ringing = phase else { return }
        guard let allowed = await Self.askPermissions(video: video) else {
            needsSettings = true
            notice = String(localized: "Open0 can't use the microphone. Turn it on in Settings.")
            link.answer(accept: false, reason: .noPermission)
            return
        }
        // Only the camera was refused: answer with voice only.
        link.answer(accept: true, video: video && allowed.camera)
    }

    func decline() { link.answer(accept: false) }

    /// Ends the call or cancels our invite.
    func end() { link.end() }

    func toggleMic() {
        micOn.toggle()
        media.setMic(micOn)
        sendState()
    }

    func toggleCamera() {
        guard sendsVideo else {
            // A voice call: the camera can still be turned on later.
            Task {
                guard await Self.askPermissions(video: true)?.camera == true else { return }
                // The call may have ended while the person was answering the permission prompt.
                guard isLive, !sendsVideo else { return }
                sendsVideo = true
                cameraOn = true
                media.setCamera(true)
                sendState()
            }
            return
        }
        cameraOn.toggle()
        media.setCamera(cameraOn)
        sendState()
    }

    #if os(iOS)
    func flipCamera() { media.flipCamera() }
    #endif

    private func sendState() {
        link.sendState(mic: micOn, camera: cameraOn && sendsVideo, paused: ownCameraPaused)
    }

    private func cameraPaused(_ p: CallState.CameraPause?) {
        ownCameraPaused = p
        sendState()
    }

    // MARK: Theirs

    func handle(_ e: CallLink.Event) {
        switch e {
        case .calling(let video):
            phase = .calling(video: video)
        case .ringing(let invite):
            peerPremium = invite.premium == true
            phase = .ringing(video: invite.video)
            // Never asks for a permission: without the microphone already allowed, it rings like any call.
            if autoAnswer(), AutoAnswerStore.canAnswerWithoutAsking {
                answeredAutomatically = true
                Task { await answer(video: false) }
            }
        case .started(let send, let peer):
            sendsVideo = send
            cameraOn = send
            micOn = true
            peerVideo = peer
            peerMuted = false
            peerCameraOff = !peer
            peerCameraPaused = nil
            phase = .live(since: Date())
            if answeredAutomatically { notice = String(localized: "Answered automatically. Your camera is off.") }
            answeredAutomatically = false
            media.start(sendVideo: send)
            if !CallMedia.hasMicrophone {
                // Shown as "muted" on the other side, so nobody waits for a voice that can't come.
                micOn = false
                notice = String(localized: "This Mac has no microphone, so \(peerName) can't hear you. Connect one to talk.")
            }
            Task { try? await Task.sleep(for: .milliseconds(600)); preview = media.previewLayer }
            sendState()
        case .declined(let reason):
            phase = .idle
            answeredAutomatically = false
            switch reason {
            case .busy: notice = String(localized: "\(peerName) is already on a call.")
            case .timeout: notice = String(localized: "No answer from \(peerName).")
            case .noPermission: notice = String(localized: "\(peerName) can't use a camera or microphone right now.")
            case .unavailable: notice = String(localized: "\(peerName) can't take calls right now.")
            case .declined: notice = String(localized: "\(peerName) declined the call.")
            case nil: notice = nil
            }
        case .ended:
            phase = .idle
            answeredAutomatically = false
            preview = nil
            media.stop()
        case .peerState(let s):
            peerMuted = !s.mic
            peerCameraOff = !s.camera
            peerCameraPaused = s.cameraPaused
        }
        onPhase?(phase)
    }

    /// The session is over.
    func close() {
        link.close()
        media.stop()
        phase = .idle
    }

    // MARK: Permissions

    /// Nil when the microphone is refused (a call needs it). Asked only the first time.
    static func askPermissions(video: Bool) async -> (mic: Bool, camera: Bool)? {
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard mic else { return nil }
        let camera = video ? await AVCaptureDevice.requestAccess(for: .video) : false
        return (true, camera)
    }
}
