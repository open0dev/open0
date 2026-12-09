// SPDX-License-Identifier: Apache-2.0
// Get Help: show this device's screen to someone, once, view-only.

import PortholeCore
import SwiftUI
import UIKit
import UserNotifications

@available(iOS 27, *)
@MainActor
final class HelpModel: ObservableObject, ScreenSourceDelegate {
    static let shared = HelpModel()

    enum Phase: Equatable {
        case idle, starting, waiting(HelpInvite, Date), asking(String, String), picking(String), viewing(String, Date)
    }
    @Published var phase: Phase = .idle
    @Published var message = ""
    @Published var stats = ""
    @Published var log: [String] = []
    /// A call with the helper, once sharing started and both sides take calls. Always ask-and-approve.
    @Published private(set) var call: CallModel?
    /// A call rings or is live: the sheet stays open (and the home card reopens it), so its controls are never hidden.
    @Published private(set) var callNeedsAttention = false

    private var host: HelpHost?
    private var encoder: FrameEncoder?
    private var source: ScreenSource?
    private let counters = Counters()
    private var ticker: Timer?
    private var startBattery: Float = 0
    private var startDate = Date()
    private var lastStat = Date()
    private var lastLogged = Date.distantPast

    let logURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("porthole-help-log.txt")

    final class Counters: @unchecked Sendable {
        private let lock = NSLock()
        private var frames = 0, bytes = 0
        func add(_ n: Int) { lock.lock(); frames += 1; bytes += n; lock.unlock() }
        func take() -> (Int, Int) { lock.lock(); defer { frames = 0; bytes = 0; lock.unlock() }; return (frames, bytes) }
    }

    private init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        for (name, label) in [(UIApplication.didEnterBackgroundNotification, "app in background"),
                              (UIApplication.willEnterForegroundNotification, "app in foreground"),
                              (UIApplication.protectedDataWillBecomeUnavailableNotification, "device locking"),
                              (UIApplication.didReceiveMemoryWarningNotification, "memory warning")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.note(label) }
            }
        }
    }

    func note(_ text: String) {
        log.append("\(Date().formatted(date: .omitted, time: .standard))  \(text)")
        if log.count > 400 { log.removeFirst(log.count - 400) }
        #if DEBUG
        try? Data(log.joined(separator: "\n").utf8).write(to: logURL, options: .atomic)
        #endif
    }

    func getHelp() {
        guard phase == .idle else { return }
        message = ""
        guard ScreenSource.isAvailable else { message = String(localized: "Screen sharing isn't allowed on this device."); return }
        phase = .starting
        let host = HelpHost(deviceName: UIDevice.current.name, acceptsCalls: true)
        self.host = host
        host.onEvent = { [weak self, weak host] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self, let host, self.host === host { self.handle(event) } } }
        }
        Task {
            do { try await host.start() } catch {
                if self.host === host { self.finish(String(localized: "Couldn't start: \(error.localizedDescription)")) }
            }
        }
    }

    private func handle(_ event: HelpHost.Event) {
        switch event {
        case .waiting(let invite, let until): phase = .waiting(invite, until); note("waiting for a helper")
        case .asking(let name, let code): phase = .asking(name, code); note("a helper is asking")
        case .viewing(let name, let until): phase = .viewing(name, until); note("sharing started")
        case .ended(let reason): finish(reason)
        }
    }

    /// Allow, then Apple's own picker. Nothing is sent until both are done.
    func allow() {
        guard case .asking(let name, _) = phase, let host else { return }
        phase = .picking(name)
        let encoder = FrameEncoder()
        let counters = counters
        encoder.shouldEncode = { [weak host] in host?.canSend ?? false }
        encoder.onFormat = { [weak host] in host?.send($0) }
        encoder.onFrame = { [weak host] in counters.add($0.sample.count); host?.send($0) }
        encoder.onNote = { [weak self] text in DispatchQueue.main.async { MainActor.assumeIsolated { self?.note(text) } } }
        host.onKeyframeRequest = { [weak encoder] in encoder?.requestKeyframe() }
        // Called from `allow()` on this actor, before the helper can invite.
        host.onCall = { [weak self] link in MainActor.assumeIsolated { self?.makeCall(link, name: name) } }
        let source = ScreenSource(encoder: encoder)
        source.delegate = self
        source.onLayout = { [weak host] in host?.send($0) }
        self.encoder = encoder
        self.source = source
        encoder.start()
        source.present()
    }

    func stop(_ reason: String = String(localized: "Stopped on the iPhone.")) {
        if let host { host.end(reason) }
        finish(reason)
    }

    private func makeCall(_ link: CallLink, name: String) {
        let c = CallModel(link: link, peerName: name)
        c.onPhase = { [weak self] phase in
            // The person is usually in another app: the ring reaches them as a notification.
            if case .ringing(let video) = phase, UIApplication.shared.applicationState != .active { Self.notifyCall(from: name, video: video) }
            if case .ringing = phase {} else { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.callNotification]) }
            switch phase {
            case .ringing, .live: self?.callNeedsAttention = true
            case .idle, .calling: self?.callNeedsAttention = false
            }
        }
        call = c
        // Sharing has started and calls are possible: ask now (once), so a ring can reach someone in another app.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private static let callNotification = "help.call"

    private static func notifyCall(from name: String, video: Bool) {
        let content = UNMutableNotificationContent()
        content.title = video ? String(localized: "\(name) wants a video call") : String(localized: "\(name) wants a voice call")
        content.body = String(localized: "Open Open0 to answer.")
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: callNotification, content: content, trigger: nil))
    }

    private func finish(_ reason: String) {
        guard phase != .idle else { return }
        call?.close()
        call = nil
        callNeedsAttention = false
        ticker?.invalidate()
        ticker = nil
        source?.stop()
        encoder?.stop()
        source = nil
        encoder = nil
        host?.end(reason)
        host = nil
        phase = .idle
        message = reason
        stats = ""
        note("ended: \(reason)")
    }

    // MARK: Source

    nonisolated func sourceStarted() { DispatchQueue.main.async { MainActor.assumeIsolated { self.begin() } } }
    nonisolated func sourceCancelled() { DispatchQueue.main.async { MainActor.assumeIsolated { if case .picking = self.phase { self.stop(String(localized: "Screen sharing was cancelled.")) } } } }
    nonisolated func sourceStopped(_ reason: String) { DispatchQueue.main.async { MainActor.assumeIsolated { self.stop(reason) } } }
    nonisolated func sourceNote(_ text: String) { DispatchQueue.main.async { MainActor.assumeIsolated { self.note(text) } } }

    private func begin() {
        guard let host, case .picking = phase else { return }
        startBattery = UIDevice.current.batteryLevel
        startDate = Date()
        lastStat = Date()
        _ = counters.take()
        host.allow()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        let dt = Date().timeIntervalSince(lastStat)
        lastStat = Date()
        if dt > 3 { note(String(format: "app was frozen for %.0f s", dt)) }
        let (frames, bytes) = counters.take()
        let battery = UIDevice.current.batteryLevel
        let heat = ["cool", "warm", "hot", "critical"][min(ProcessInfo.processInfo.thermalState.rawValue, 3)]
        let state = UIApplication.shared.applicationState == .background ? "background" : "foreground"
        stats = String(format: "%.0f fps · %.2f Mbps · battery %.0f%% (%+.0f) · %@ · %@", Double(frames) / dt, Double(bytes) * 8 / dt / 1_000_000,
                       battery * 100, (battery - startBattery) * 100, heat, state)
        if Date().timeIntervalSince(lastLogged) >= 10 { lastLogged = Date(); note(stats) }
    }
}

@available(iOS 27, *)
struct HelpView: View {
    @ScaledMetric(relativeTo: .largeTitle) private var hero: CGFloat = 56
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 64
    @ObservedObject private var model = HelpModel.shared
    @Environment(\.dismiss) private var dismiss

    private var canLeave: Bool {
        switch model.phase {
        case .idle, .viewing: return true
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) { content }
                    .padding()
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
            .navigationTitle("Get Help")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(canLeave ? String(localized: "Close") : String(localized: "Cancel")) {
                        if !canLeave { model.stop(String(localized: "Cancelled.")) }
                        dismiss()
                    }
                    // A ringing or live call keeps its controls on screen; end it first.
                    .disabled(canLeave && model.callNeedsAttention)
                }
            }
            .safeAreaInset(edge: .bottom) { HelpBar() }
            .overlay { if let call = model.call { CallOverlay(call: call, bottomInset: 100) } }
        }
        .interactiveDismissDisabled(!canLeave || model.callNeedsAttention)
    }

    @ViewBuilder private var content: some View {
        if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
        switch model.phase {
        case .idle:
            Image(systemName: "person.2.wave.2").font(.system(size: hero)).accessibilityHidden(true).foregroundStyle(.tint).padding(.top)
            Text("Show your screen to someone you trust").font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text("They see your screen in Open0 on their Mac. They can look, but not touch. Nothing stays connected afterwards.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Make a link") { model.getHelp() }.buttonStyle(.borderedProminent).controlSize(.large)
        case .starting:
            ProgressView("Making a link…")
        case .waiting(let invite, let until):
            Text("Send this link only to the person helping you. It works once.").multilineTextAlignment(.center)
            ShareLink("Send the link", item: invite.text).buttonStyle(.borderedProminent).controlSize(.large)
            Button("Copy the link") {
                UIPasteboard.general.setItems([["public.utf8-plain-text": invite.text]], options: [.expirationDate: until, .localOnly: true])
            }
            Text("On their Mac: Open0 menu, then Help Someone.").font(.footnote).foregroundStyle(.secondary)
            Text("Expires in \(until, style: .relative)").font(.footnote).foregroundStyle(.secondary)
        case .asking(let name, let code):
            Text("\(name) wants to see your screen").font(.title2).multilineTextAlignment(.center)
            Text(code).font(.system(size: codeSize, weight: .bold, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.4)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
            Text("Ask them to read you their code. Allow only if it is the same. They will see everything on your screen, including messages and passwords you show.")
                .multilineTextAlignment(.center)
            Button("Codes match, allow") { model.allow() }.buttonStyle(.borderedProminent).controlSize(.large)
            Button(String(localized: "Don't allow"), role: .destructive) { model.stop(String(localized: "Declined.")) }
        case .picking:
            ProgressView("Choose your whole screen")
        case .viewing:
            Image(systemName: "eye.fill").font(.system(size: hero * 0.86)).accessibilityHidden(true).foregroundStyle(.red).padding(.top)
            Text("Open the app you need help with. Come back here to stop, or use the sharing sign at the top of the screen.")
                .multilineTextAlignment(.center)
            if let call = model.call {
                CallButton(call: call)
                Text("Talk while they look. Their face shows in a small window over your other apps.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        #if DEBUG
        if !model.log.isEmpty {
            DisclosureGroup("Details for testing") {
                VStack(alignment: .leading, spacing: 8) {
                    if !model.stats.isEmpty { Text(model.stats).font(.footnote.monospacedDigit()) }
                    Text(model.log.suffix(30).joined(separator: "\n")).font(.caption2.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ShareLink("Share log", item: model.logURL)
                }
                .padding(.top, 6)
            }
            .font(.footnote)
        }
        #endif
    }
}

/// Shown while someone is looking.
@available(iOS 27, *)
struct HelpBar: View {
    @ObservedObject private var model = HelpModel.shared
    var body: some View {
        if case .viewing(let name, let until) = model.phase {
            HStack {
                VStack(alignment: .leading) {
                    Label("\(name) is viewing your screen", systemImage: "eye.fill").font(.headline)
                    Text("Ends in \(until, style: .relative)").font(.caption)
                }
                Spacer()
                Button("Stop") { model.stop() }.buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.red)
            }
            .padding()
            .foregroundStyle(.white)
            .background(.red)
        }
    }
}

/// The way in, on the home screen.
@available(iOS 27, *)
struct HelpCard: View {
    @State private var open = false
    @Environment(\.appStyle) private var style
    @ObservedObject private var model = HelpModel.shared
    var body: some View {
        if ScreenSource.isAvailable {
            Button { open = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.2.wave.2").font(.title3).foregroundStyle(.tint).frame(width: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Get help").font(.headline).foregroundStyle(.primary)
                        Text("Show this \(UIDevice.current.model)'s screen to someone on a Mac").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                }
                .multilineTextAlignment(.leading)
                .padding(14)
                .background(style.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay { if let b = style.border { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(b, lineWidth: style.borderWidth) } }
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $open) { HelpView() }
            // A Mac is about to open from Siri, a widget or Spotlight.
            .onReceive(OpenRouter.shared.$wanted) { if $0 != nil, model.phase == .idle { open = false } }
            // A call rings after the sheet was closed: bring it back, so Answer and the call's controls are there.
            .onReceive(model.$callNeedsAttention) { if $0 { open = true } }
        }
    }
}
