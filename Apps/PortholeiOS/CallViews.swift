// SPDX-License-Identifier: Apache-2.0
// Calls in a session on the iPhone and iPad (docs/VIDEO-CALL.md): the Call button, the "Calling…" card, the Answer
// banner, and the picture-in-picture tile over the shared screen. The tile takes its own touches; touches anywhere
// else still go to the Mac. The other side's picture is left out of screenshots and recordings.

import AVFoundation
import AVKit
import PortholeCore
import SwiftUI

/// In the session bar, next to sound and the keyboard. Shown only when the Mac said `acceptsCalls`.
struct CallButton: View {
    @ObservedObject var call: CallModel

    var body: some View {
        switch call.phase {
        case .idle:
            Menu {
                Button { Task { await call.call(video: true) } } label: { Label("Video Call", systemImage: "video") }
                Button { Task { await call.call(video: false) } } label: { Label("Voice Only", systemImage: "phone") }
            } label: {
                icon("video", tint: .white)
            } primaryAction: {
                Task { await call.call(video: true) }
            }
            .accessibilityLabel("Call")
        case .calling, .ringing:
            Button { call.end() } label: { icon("phone.down.fill", tint: .red) }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel call")
        case .live:
            Button { call.end() } label: { icon("phone.down.fill", tint: .red) }
                .buttonStyle(.plain)
                .accessibilityLabel("End call")
        }
    }

    private func icon(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.callout.weight(.semibold))
            .frame(width: 34, height: 34)
            .chromeFill(in: Circle())
            .foregroundStyle(tint)
            .frame(minHeight: 44).contentShape(Rectangle())
    }
}

/// Everything a call puts over the session: the card, the banner, the tile, and short notices.
struct CallOverlay: View {
    @ObservedObject var call: CallModel
    /// Space the session bar takes at the bottom, so the tile snaps clear of it.
    var bottomInset: CGFloat = 90
    @State private var noticeTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            switch call.phase {
            case .calling(let video):
                card(video ? LocalizedStringKey("Calling \(call.peerName)…") : LocalizedStringKey("Calling \(call.peerName) (voice only)…"))
            case .ringing(let video):
                banner(video: video)
            case .live:
                CallTile(call: call, bottomInset: bottomInset)
            case .idle:
                EmptyView()
            }
            if let notice = call.notice {
                VStack {
                    Text(notice)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .onTapGesture { call.notice = nil }
                    if call.needsSettings {
                        Button("Open Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                            .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                }
                .padding(.top, 60)
                .transition(.opacity)
                .onAppear {
                    noticeTask?.cancel()
                    noticeTask = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { call.notice = nil } }
                }
            }
        }
        .animation(.default, value: call.phase)
    }

    private func card(_ text: LocalizedStringKey) -> some View {
        VStack {
            HStack(spacing: 12) {
                ProgressView()
                Text(text).font(.callout.weight(.medium)).lineLimit(2)
                Spacer(minLength: 8)
                Button("Cancel", role: .cancel) { call.end() }
                    .buttonStyle(.bordered)
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .frame(maxWidth: 420)
            .padding(.horizontal, 16)
            Spacer()
        }
        .padding(.top, 60)
    }

    private func banner(video: Bool) -> some View {
        VStack {
            VStack(alignment: .leading, spacing: 12) {
                Label(video ? LocalizedStringKey("\(call.peerName) wants a video call") : LocalizedStringKey("\(call.peerName) wants a voice call"),
                      systemImage: video ? "video.fill" : "phone.fill")
                    .font(.headline)
                HStack(spacing: 10) {
                    Button(role: .destructive) { call.decline() } label: {
                        Label("Decline", systemImage: "phone.down.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered).tint(.red)
                    Button { Task { await call.answer(video: video) } } label: {
                        Label("Answer", systemImage: video ? "video.fill" : "phone.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.green)
                }
                if video {
                    Button("Answer without video") { Task { await call.answer(video: false) } }
                        .font(.footnote)
                }
            }
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .frame(maxWidth: 440)
            .padding(.horizontal, 16)
            Spacer()
        }
        .padding(.top, 50)
        .sensoryFeedback(.impact, trigger: call.phase)
    }
}

/// The other side's camera, dragged to any corner, with your own camera as a small inset.
private struct CallTile: View {
    @ObservedObject var call: CallModel
    var bottomInset: CGFloat
    @State private var corner = Alignment.topTrailing
    @State private var drag = CGSize.zero
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var showControls = false
    @State private var collapsed = false
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var baseWidth: CGFloat { sizeClass == .regular ? 220 : 132 }

    var body: some View {
        GeometryReader { g in
            Group {
                if collapsed { pill } else { tile }
            }
            .offset(drag)
            .gesture(DragGesture()
                .onChanged { drag = $0.translation }
                .onEnded { v in
                    let end = CGPoint(x: v.location.x, y: v.location.y)
                    let left = end.x < g.size.width / 2, top = end.y < g.size.height / 2
                    corner = top ? (left ? .topLeading : .topTrailing) : (left ? .bottomLeading : .bottomTrailing)
                    drag = .zero
                })
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner)
            .padding(.top, 54)
            .padding(.bottom, bottomInset)
            .padding(.horizontal, 12)
            .animation(.spring(duration: 0.3), value: corner)
        }
    }

    private var tile: some View {
        let width = min(max(baseWidth * scale * pinch, 100), 420)
        return ZStack(alignment: .bottomTrailing) {
            CallPicture(call: call)
                .overlay {
                    if call.peerCameraOff || call.peerCameraPaused != nil {
                        VStack(spacing: 6) {
                            Image(systemName: "video.slash.fill").font(.title3)
                            Text(call.peerCameraPaused == .slowConnection ? "Camera paused: slow connection"
                                 : call.peerCameraPaused == .background ? "Camera paused" : "Camera off")
                                .font(.caption2).multilineTextAlignment(.center)
                        }
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(6)
                    }
                }
            if call.sendsVideo, call.cameraOn, let preview = call.preview {
                LayerView(layer: preview)
                    .frame(width: width * 0.3, height: width * 0.4)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(5)
                    .accessibilityHidden(true)
            }
            if call.peerMuted {
                Image(systemName: "mic.slash.fill")
                    .font(.caption).padding(5).background(.black.opacity(0.5), in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(5)
            }
            if showControls { controls }
        }
        .frame(width: width, height: width * 4 / 3)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.25)))
        .shadow(radius: 8)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { collapsed = true; showControls = false }
        .onTapGesture { showControls.toggle() }
        .gesture(MagnificationGesture()
            .updating($pinch) { v, s, _ in s = v }
            .onEnded { scale = min(max(scale * $0, 0.75), 3) })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Call with \(call.peerName)")
        .accessibilityAction(named: "Mute") { call.toggleMic() }
        .accessibilityAction(named: "End call") { call.end() }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            control(call.micOn ? "mic.fill" : "mic.slash.fill", call.micOn ? "Mute" : "Unmute") { call.toggleMic() }
            control(call.sendsVideo && call.cameraOn ? "video.fill" : "video.slash.fill",
                    call.sendsVideo && call.cameraOn ? "Camera off" : "Camera on") { call.toggleCamera() }
            if UIDevice.current.userInterfaceIdiom == .phone, call.sendsVideo {
                control("arrow.triangle.2.circlepath.camera", "Flip camera") { call.flipCamera() }
            }
            control("phone.down.fill", "End", tint: .red) { call.end() }
        }
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule())
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 6)
    }

    private func control(_ symbol: String, _ name: LocalizedStringKey, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.footnote.weight(.semibold))
                .frame(width: 30, height: 30)
                .background(tint == .red ? Color.red : Color.white.opacity(0.2), in: Circle())
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }

    /// Hidden to a pill showing who you're talking to; the call keeps going.
    private var pill: some View {
        HStack(spacing: 6) {
            Image(systemName: call.peerMuted ? "mic.slash.fill" : "waveform")
            Text(call.peerName).lineLimit(1)
            if !call.micOn { Image(systemName: "mic.slash") }
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.green.opacity(0.85), in: Capsule())
        .foregroundStyle(.white)
        .onTapGesture { collapsed = false }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("On a call with \(call.peerName). Show the picture.")
    }
}

/// The other side's camera, plus system picture-in-picture so it stays visible over other apps.
private struct CallPicture: UIViewRepresentable {
    let call: CallModel

    func makeUIView(context: Context) -> CallPictureView { CallPictureView(call: call) }
    func updateUIView(_ view: CallPictureView, context: Context) { view.setNeedsLayout() }
    static func dismantleUIView(_ view: CallPictureView, coordinator: ()) { view.tearDown() }
}

final class CallPictureView: UIView, AVPictureInPictureControllerDelegate {
    private let call: CallModel
    private var pip: AVPictureInPictureController?
    private let pipRenderer = VideoRenderer()

    init(call: CallModel) {
        self.call = call
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(call.media.renderer.layer)
        call.media.renderer.layer.videoGravity = .resizeAspectFill
        setUpPiP()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        call.media.renderer.layer.frame = bounds
        CATransaction.commit()
    }

    /// iOS moves the picture to system PiP when Open0 leaves the screen during the call.
    private func setUpPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = CGSize(width: 480, height: 640)
        pipRenderer.layer.preventsCapture = true
        pipRenderer.layer.videoGravity = .resizeAspectFill
        content.view.layer.addSublayer(pipRenderer.layer)
        pipRenderer.layer.frame = CGRect(origin: .zero, size: content.preferredContentSize)
        call.media.pipRenderer = pipRenderer
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: self, contentViewController: content)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        pip = controller
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        if let v = controller.contentSource?.activeVideoCallContentViewController.view { pipRenderer.layer.frame = v.bounds }
    }

    func tearDown() {
        pip?.stopPictureInPicture()
        pip = nil
        if call.media.pipRenderer === pipRenderer { call.media.pipRenderer = nil }
        call.media.renderer.layer.removeFromSuperlayer()
    }
}

/// Shows a CALayer (your own camera's preview).
private struct LayerView: UIViewRepresentable {
    let layer: CALayer
    func makeUIView(context: Context) -> UIView {
        let v = Holder()
        v.held = layer
        v.layer.addSublayer(layer)
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}

    final class Holder: UIView {
        var held: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            held?.frame = bounds
        }
    }
}
