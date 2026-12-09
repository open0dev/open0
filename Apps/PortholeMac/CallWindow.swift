// SPDX-License-Identifier: Apache-2.0
// The Mac's side of a call (docs/VIDEO-CALL.md): a small floating window, always on top and on every Space, with the
// other side's camera and the controls. It is left out of Open0's own screen capture, so the device never sees its own
// face in a loop. Also the call row of the in-use bar.

import AppKit
import AVFoundation
import PortholeCore
import PortholeHostKit
import SwiftUI
import UserNotifications

/// The other side's camera and your own inset.
struct CallPictureMac: NSViewRepresentable {
    @ObservedObject var call: CallModel

    func makeNSView(context: Context) -> NSView {
        let v = PictureView()
        v.wantsLayer = true
        v.layer?.backgroundColor = .black
        v.picture = call.media.renderer.layer
        call.media.renderer.layer.videoGravity = .resizeAspectFill
        v.layer?.addSublayer(call.media.renderer.layer)
        call.media.renderer.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        guard let v = v as? PictureView else { return }
        let inset = call.sendsVideo && call.cameraOn ? call.preview : nil
        if v.inset !== inset {
            v.inset?.removeFromSuperlayer()
            v.inset = inset
            if let inset {
                inset.cornerRadius = 6
                inset.masksToBounds = true
                v.layer?.addSublayer(inset)
            }
        }
        v.placeLayers()
    }

    static func dismantleNSView(_ v: NSView, coordinator: ()) {
        (v as? PictureView)?.picture?.removeFromSuperlayer()
        (v as? PictureView)?.inset?.removeFromSuperlayer()
    }

    final class PictureView: NSView {
        var picture: CALayer?
        var inset: CALayer?
        // `layout()` alone isn't called when SwiftUI or a window resize changes the frame of a view without
        // constraints, which left the picture at 0x0: decoded, "displayed", and invisible. Lay out on every size change.
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            placeLayers()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            placeLayers()
        }
        override func layout() {
            super.layout()
            placeLayers()
        }
        func placeLayers() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            picture?.frame = bounds
            let w = bounds.width * 0.3
            inset?.frame = CGRect(x: bounds.maxX - w - 6, y: 6, width: w, height: w * 0.75)
            CATransaction.commit()
        }
    }
}

/// What the floating window shows.
struct CallPanelView: View {
    @ObservedObject var call: CallModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                CallPictureMac(call: call)
                if call.peerCameraOff || call.peerCameraPaused != nil {
                    VStack(spacing: 6) {
                        Image(systemName: "video.slash.fill").font(.title2)
                        Text(call.peerCameraPaused == .slowConnection ? "Camera paused: slow connection"
                             : call.peerCameraPaused == .background ? "Camera paused" : "Camera off")
                            .font(.caption)
                    }
                    .foregroundStyle(.white.opacity(0.85))
                }
                if call.peerMuted {
                    Image(systemName: "mic.slash.fill").padding(6).background(.black.opacity(0.5), in: Circle())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(8)
                        .foregroundStyle(.white)
                }
            }
            .frame(minWidth: 220, minHeight: 165)
            CallControlsMac(call: call)
                .padding(8)
        }
        .background(.black)
    }
}

struct CallControlsMac: View {
    @ObservedObject var call: CallModel

    var body: some View {
        HStack(spacing: 10) {
            Text(call.peerName).font(.caption.weight(.semibold)).lineLimit(1).foregroundStyle(.white.opacity(0.9))
            Spacer(minLength: 4)
            button(call.micOn ? "mic.fill" : "mic.slash.fill", call.micOn ? "Mute" : "Unmute") { call.toggleMic() }
            button(call.sendsVideo && call.cameraOn ? "video.fill" : "video.slash.fill",
                   call.sendsVideo && call.cameraOn ? "Camera Off" : "Camera On") { call.toggleCamera() }
            button("phone.down.fill", "End", tint: .red) { call.end() }
        }
    }

    private func button(_ symbol: String, _ name: LocalizedStringKey, tint: Color = .white.opacity(0.2), action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 28, height: 28).background(tint, in: Circle()).foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .help(Text(name))
        .accessibilityLabel(name)
    }
}

/// Shows the call window while a call is live, and keeps it out of the screen capture.
@MainActor
final class CallWindowController {
    private var panel: NSPanel?
    private var closeToken: NSObjectProtocol?

    func show(_ call: CallModel) {
        guard panel == nil else { return }
        let hosting = NSHostingView(rootView: CallPanelView(call: call))
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 270),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.title = String(localized: "Call with \(call.peerName)")
        p.contentView = hosting
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.contentAspectRatio = NSSize(width: 4, height: 4.5)
        // Left out of every screen capture: ours (CaptureExclusions) and, as far as macOS allows, others'.
        p.sharingType = .none
        if let f = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: f.maxX - 320, y: f.minY + 20))
        }
        // Shown only once every running capture leaves it out, so the phone never gets a frame with it.
        let id = UInt32(p.windowNumber)
        Task { @MainActor [weak self] in
            await CaptureExclusions.shared.exclude(id)
            guard self?.panel === p else { return }
            p.orderFrontRegardless()
            await CaptureExclusions.shared.reapply()
        }
        // Closing the window ends the call: it must never keep going unseen.
        closeToken = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak call] _ in
            Task { @MainActor in call?.end() }
        }
        panel = p
    }

    func hide() {
        guard let p = panel else { return }
        panel = nil
        CaptureExclusions.shared.include(UInt32(p.windowNumber))
        if let t = closeToken { NotificationCenter.default.removeObserver(t) }
        closeToken = nil
        p.orderOut(nil)
    }
}

/// The in-use bar's call row: Call while a device is connected, Answer and Decline while it rings, End while live.
struct InUseCallRow: View {
    @ObservedObject var call: CallModel
    let answer: (_ video: Bool) -> Void

    var body: some View {
        switch call.phase {
        case .idle:
            Menu {
                Button("Video Call") { Task { await call.call(video: true) } }
                Button("Voice Only") { Task { await call.call(video: false) } }
            } label: {
                Label("Call", systemImage: "video")
            } primaryAction: {
                Task { await call.call(video: true) }
            }
            .fixedSize()
        case .calling:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Button("Cancel Call") { call.end() }
            }
        case .ringing(let video):
            HStack(spacing: 6) {
                Text(video ? LocalizedStringKey("Wants a video call") : LocalizedStringKey("Wants a voice call")).font(.caption.weight(.semibold))
                Button("Decline", role: .destructive) { call.decline() }
                if video { Button("Voice Only") { answer(false) } }
                Button("Answer") { answer(video) }.buttonStyle(.borderedProminent).tint(.green)
            }
        case .live:
            HStack(spacing: 6) {
                Image(systemName: "phone.fill").foregroundStyle(.green)
                Text("On a call").font(.caption.weight(.semibold))
                Button("End Call", role: .destructive) { call.end() }
            }
        }
    }
}

/// The ring: twice, and a second time only if nobody answered the first (decision 7).
@MainActor
final class CallRinger {
    private var task: Task<Void, Never>?

    func ring() {
        task?.cancel()
        task = Task {
            for _ in 0..<2 {
                NSSound(named: "Submarine")?.play()
                try? await Task.sleep(for: .seconds(8))
                if Task.isCancelled { return }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// Answer and Decline on the call notification.
final class CallNotifications: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = CallNotifications()
    private var action: (@MainActor (String) -> Void)?

    @MainActor
    func install(_ action: @escaping @MainActor (String) -> Void) {
        self.action = action
        let center = UNUserNotificationCenter.current()
        let category = UNNotificationCategory(identifier: HostModel.callCategory, actions: [
            UNNotificationAction(identifier: "answer", title: String(localized: "Answer"), options: [.authenticationRequired]),
            UNNotificationAction(identifier: "answerVoice", title: String(localized: "Answer Without Video"), options: [.authenticationRequired]),
            UNNotificationAction(identifier: "decline", title: String(localized: "Decline"), options: [.destructive]),
        ], intentIdentifiers: [])
        center.setNotificationCategories([category])
        center.delegate = self
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.notification.request.content.categoryIdentifier == HostModel.callCategory else { return }
        let id = response.actionIdentifier
        await MainActor.run { action?(id) }
    }

    /// Other notifications still show while Open0 is in front (the menu bar panel open).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

// MARK: - The Mac as a client (docs/VIDEO-CALL.md, milestone 5)

/// The session window's toolbar: Call (video, or voice only) while idle, End while calling or live.
struct CallToolbarButton: View {
    @ObservedObject var call: CallModel

    var body: some View {
        switch call.phase {
        case .idle, .ringing:
            Menu {
                Button("Video Call") { Task { await call.call(video: true) } }
                Button("Voice Only") { Task { await call.call(video: false) } }
            } label: {
                Label("Call", systemImage: "video")
            } primaryAction: {
                Task { await call.call(video: true) }
            }
            .help("Call \(call.peerName)")
            .disabled(!call.canCall)
        case .calling, .live:
            Button(role: .destructive) { call.end() } label: { Label("End Call", systemImage: "phone.down.fill") }
                .help("End the call with \(call.peerName)")
        }
    }
}

/// Over the session window: calling, ringing (Answer, Voice Only, Decline) and one-time notices. The live call has its
/// own floating window.
struct CallBanner: View {
    @ObservedObject var call: CallModel
    @State private var ringer = CallRinger()
    @State private var window = CallWindowController()

    var body: some View {
        Group {
            switch call.phase {
            case .calling(let video):
                bar {
                    ProgressView().controlSize(.small)
                    Text(video ? LocalizedStringKey("Calling \(call.peerName)…") : LocalizedStringKey("Calling \(call.peerName) (voice only)…"))
                    Button("Cancel Call") { call.end() }
                }
            case .ringing(let video):
                bar {
                    Image(systemName: video ? "video.fill" : "phone.fill").foregroundStyle(.green)
                    Text(video ? LocalizedStringKey("\(call.peerName) wants a video call") : LocalizedStringKey("\(call.peerName) wants a voice call")).font(.headline)
                    Button("Decline", role: .destructive) { call.decline() }
                    if video { Button("Voice Only") { Task { await call.answer(video: false) } } }
                    Button("Answer") { Task { await call.answer(video: video) } }.buttonStyle(.borderedProminent).tint(.green)
                }
            case .idle, .live:
                if let notice = call.notice {
                    bar {
                        Text(notice)
                        if call.needsSettings {
                            Button("Open Settings") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                            }
                        }
                        Button("OK") { call.notice = nil }
                    }
                }
            }
        }
        .onChange(of: call.phase, initial: true) { _, phase in
            if case .ringing = phase { ringer.ring() } else { ringer.stop() }
            if case .live = phase { window.show(call) } else { window.hide() }
        }
        .onDisappear { ringer.stop(); window.hide() }
    }

    private func bar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .panelGlass(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(.white)
    }
}
