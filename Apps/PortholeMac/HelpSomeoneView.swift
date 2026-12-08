// SPDX-License-Identifier: Apache-2.0
// Help Someone: see an iPhone's screen. Looks only; has no way to send input.

import PortholeCore
import SwiftUI

@MainActor
final class HelpViewerModel: ObservableObject {
    enum Phase: Equatable { case idle, connecting, waiting(String, String), viewing(String) }
    @Published var phase: Phase = .idle
    @Published var message = ""
    @Published var fps = 0
    @Published var layout = VideoLayout.full
    @Published var extraTurns = 0
    @Published var zoom: CGFloat = 1
    @Published var videoSize = CGSize.zero
    @Published var fitRequest = 0
    let renderer = VideoRenderer()
    /// A call with the person, when their phone takes calls. Always ask-and-approve.
    @Published private(set) var call: CallModel?
    private let callWindow = CallWindowController()
    private var client: HelpClient?
    private var task: Task<Void, Never>?
    private var ticker: Timer?

    func connect(_ text: String, name: String) {
        guard let invite = HelpInvite(text: text) else { message = String(localized: "That isn't a help link."); return }
        message = ""
        phase = .connecting
        layout = .full
        extraTurns = 0
        zoom = 1
        videoSize = .zero
        task = Task {
            do {
                let c = try await HelpClient.connect(invite, name: name, acceptsCalls: true)
                if Task.isCancelled { c.close(); return }
                client = c
                phase = .waiting(c.phoneName, c.code)
                renderer.onNeedKeyframe = { [weak c] in c?.channel.send(.requestKeyframe) }
                ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.fps = self.renderer.takeFrameCount()
                        self.client?.channel.send(.ping, json: Ping(t: Ping.nowMicros()))
                    }
                }
                while true {
                    let channel = c.channel
                    let f = try await withTimeout(.seconds(20)) { try await channel.nextFrame() }
                    switch f.type {
                    case .authOK:
                        phase = .viewing(c.phoneName)
                        let started = try? f.decodeJSON(HelpStarted.self)
                        if started?.acceptsFragments == true { c.channel.enableFragments() }
                        if started?.acceptsCalls == true { makeCall(c) }
                    case .videoFormat:
                        renderer.setFormat(try VideoFormat(decoding: f.payload))
                        videoSize = renderer.videoSize
                    case .videoLayout:
                        let l = try f.decodeJSON(VideoLayout.self)
                        layout = l.isValid ? l : .full
                    case .videoFrame: renderer.enqueue(try VideoFrame(decoding: f.payload))
                    case .refused: throw WireError.unexpected(try f.decodeJSON(Refused.self).reason)
                    default: _ = call?.link.handle(f)
                    }
                }
            } catch WireError.unexpected(let why) { stop(why) } catch { stop(String(localized: "The connection ended.")) }
        }
    }

    private func makeCall(_ c: HelpClient) {
        let call = CallModel(link: CallLink(channel: c.channel, peerAccepts: true), peerName: c.phoneName)
        call.onPhase = { [weak self, weak call] phase in
            guard let self, let call else { return }
            if case .live = phase { self.callWindow.show(call) } else { self.callWindow.hide() }
            if case .ringing = phase { NSSound(named: "Submarine")?.play() }
        }
        self.call = call
    }

    func answerCall(video: Bool) {
        guard let call else { return }
        Task { await call.answer(video: video) }
    }

    func setZoom(_ z: CGFloat) { zoom = min(max(z, 1), 6) }

    func stop(_ why: String = "") {
        task?.cancel()
        ticker?.invalidate()
        call?.close()
        call = nil
        callWindow.hide()
        client?.close()
        client = nil
        renderer.layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        message = why
        phase = .idle
    }
}

/// Crops, turns and fits the picture. Pinch or ⌘+ to zoom, scroll to move around.
final class HelpVideoView: NSView {
    private let renderer: VideoRenderer
    var layout_ = VideoLayout.full { didSet { needsLayout = true } }
    var extraTurns = 0 { didSet { needsLayout = true } }
    var zoom: CGFloat = 1 { didSet { if zoom == 1 { pan = .zero }; needsLayout = true } }
    var onZoom: ((CGFloat) -> Void)?
    private var pan = CGPoint.zero

    init(_ r: VideoRenderer) {
        renderer = r
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.masksToBounds = true
        r.layer.videoGravity = .resize
        layer?.addSublayer(r.layer)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    private var total: VideoLayout {
        var l = layout_
        l.turns = (l.turns + extraTurns) % 4
        return l
    }

    override func layout() {
        super.layout()
        let frame = renderer.videoSize
        guard frame.width > 0, frame.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        let l = total
        let upright = l.uprightSize(frame)
        let k = min(bounds.width / upright.width, bounds.height / upright.height) * zoom
        // Never past the picture's edge.
        let roomX = max(0, (upright.width * k - bounds.width) / 2), roomY = max(0, (upright.height * k - bounds.height) / 2)
        pan = CGPoint(x: min(max(pan.x, -roomX), roomX), y: min(max(pan.y, -roomY), roomY))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let v = renderer.layer
        v.setAffineTransform(.identity)
        v.anchorPoint = CGPoint(x: l.x + l.width / 2, y: l.y + l.height / 2)
        v.bounds = CGRect(x: 0, y: 0, width: frame.width * k, height: frame.height * k)
        v.position = CGPoint(x: bounds.midX + pan.x, y: bounds.midY + pan.y)
        v.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(l.turns) * .pi / 2))   // clockwise: the view is flipped
        CATransaction.commit()
    }

    /// Makes the window the picture's shape, as large as fits the screen comfortably.
    func fitWindow() {
        guard let window, !window.styleMask.contains(.fullScreen), let screen = window.screen?.visibleFrame,
              renderer.videoSize.width > 0 else { return }
        let picture = total.uprightSize(renderer.videoSize)
        let chrome = CGSize(width: window.frame.width - bounds.width, height: window.frame.height - bounds.height)
        let k = min((screen.width * 0.9 - chrome.width) / picture.width, (screen.height * 0.9 - chrome.height) / picture.height)
        guard k > 0 else { return }
        let size = CGSize(width: max(picture.width * k + chrome.width, 360), height: max(picture.height * k + chrome.height, 360))
        let x = min(max(window.frame.midX - size.width / 2, screen.minX), screen.maxX - size.width)
        let y = min(max(window.frame.midY - size.height / 2, screen.minY), screen.maxY - size.height)
        window.setFrame(CGRect(origin: CGPoint(x: x, y: y), size: size), display: true, animate: true)
    }

    override func magnify(with e: NSEvent) { onZoom?(zoom * (1 + e.magnification)) }
    override func scrollWheel(with e: NSEvent) {
        let s: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
        pan.x += e.scrollingDeltaX * s
        pan.y += e.scrollingDeltaY * s
        needsLayout = true
    }
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { onZoom?(zoom > 1 ? 1 : 2) } }
    override func mouseDragged(with e: NSEvent) {
        pan.x += e.deltaX
        pan.y += e.deltaY
        needsLayout = true
    }
}

private struct HelpVideo: NSViewRepresentable {
    @ObservedObject var model: HelpViewerModel
    final class Coordinator { var shape: String? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> HelpVideoView {
        let v = HelpVideoView(model.renderer)
        v.onZoom = { [weak model] z in model?.setZoom(z) }
        return v
    }
    func updateNSView(_ v: HelpVideoView, context: Context) {
        v.layout_ = model.layout
        v.extraTurns = model.extraTurns
        v.zoom = model.zoom
        // A new shape (turned, folded, or the first picture) gets a window that fits.
        let shape = "\(model.videoSize) \(model.layout) \(model.extraTurns) \(model.fitRequest)"
        guard model.videoSize.width > 0, context.coordinator.shape != shape else { return }
        context.coordinator.shape = shape
        DispatchQueue.main.async { v.fitWindow() }
    }
}

struct HelpSomeoneView: View {
    @ScaledMetric(relativeTo: .largeTitle) private var hero: CGFloat = 44
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 64
    @StateObject private var model = HelpViewerModel()
    @State private var link = ""
    @State private var name = HelpSomeoneView.defaultName

    private static var defaultName: String {
        #if DEBUG
        if HostModel.sample { return "Sam" }    // screenshots never show the real person's name
        #endif
        return NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
    }

    var body: some View {
        content
            .navigationTitle("Help Someone")
            .onAppear { ClientWindows.appeared() }
            .onDisappear { model.stop(); ClientWindows.disappeared() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle, .connecting:
            VStack(spacing: 14) {
                Image(systemName: "person.2.wave.2").font(.system(size: hero)).foregroundStyle(.tint).accessibilityHidden(true)
                Text("Help someone with their iPhone or iPad").font(.title3.weight(.semibold))
                Text("They open Open0, choose Get Help and send you a link. You see their screen; you can't touch it.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
                TextField("Your name, shown on their iPhone", text: $name)
                TextField("Paste their link", text: $link)
                Button(model.phase == .connecting ? String(localized: "Connecting…") : String(localized: "Connect")) { model.connect(link, name: name); link = "" }
                    .keyboardShortcut(.defaultAction)
                    .disabled(link.isEmpty || name.isEmpty || model.phase == .connecting)
            }
            .textFieldStyle(.roundedBorder).padding(40).frame(minWidth: 360, minHeight: 300)
        case .waiting(let phone, let code):
            VStack(spacing: 14) {
                Text("Read this code to the person with \(phone)").multilineTextAlignment(.center)
                Text(code).font(.system(size: codeSize, weight: .bold, design: .monospaced))
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
                Text("Waiting for them to allow it…").foregroundStyle(.secondary)
                Button("Cancel") { model.stop() }
            }.padding(40).frame(minWidth: 360, minHeight: 300)
        case .viewing(let phone):
            HelpVideo(model: model)
                .frame(minWidth: 300, minHeight: 300)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    HStack(spacing: 12) {
                        Text(String(localized: "\(phone) · \(model.fps > 0 ? "\(model.fps) fps" : "screen is still") · view only")).monospacedDigit().lineLimit(1)
                        Spacer()
                        Group {
                            Button { model.setZoom(model.zoom / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                                .help("Zoom out").accessibilityLabel("Zoom out").keyboardShortcut("-").disabled(model.zoom <= 1)
                            Button { model.setZoom(model.zoom * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                                .help("Zoom in").accessibilityLabel("Zoom in").keyboardShortcut("+")
                            Button { model.zoom = 1; model.fitRequest += 1 } label: { Image(systemName: "arrow.up.left.and.down.right.magnifyingglass") }
                                .help("Fit the window to the picture").accessibilityLabel("Fit window").keyboardShortcut("0")
                            Button { model.extraTurns = (model.extraTurns + 1) % 4 } label: { Image(systemName: "rotate.right") }
                                .help("Turn the picture").accessibilityLabel("Turn the picture").keyboardShortcut("r")
                            Button { NSApp.keyWindow?.toggleFullScreen(nil) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                                .help("Full screen").accessibilityLabel("Full screen")
                        }
                        .buttonStyle(.borderless)
                        if let call = model.call { InUseCallRow(call: call) { model.answerCall(video: $0) } }
                        Button(String(localized: "End")) { model.stop(String(localized: "You ended it.")) }
                    }
                    .padding(8)
                    .background(.bar)
                }
        }
    }
}
