// SPDX-License-Identifier: Apache-2.0
// Clipboard, files, sound and displays of one session.

import PortholeCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor
final class SessionExtras: ObservableObject {
    @Published private(set) var hasClipboard = false
    @Published private(set) var hasAudio = false
    @Published private(set) var canFit = false
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var display: UInt32?
    @Published private(set) var fitted = false
    @Published private(set) var soundOn = false
    @Published private(set) var progress: FileTransfers.Progress?
    /// Waiting for the Mac's clipboard.
    @Published private(set) var fetching = false
    @Published var received: [URL] = []
    @Published private(set) var notice: String?

    /// The area the picture has, in points.
    var area: CGSize = .zero

    /// Where clipboard items are remembered, when the history option is on. Set by the session view.
    weak var history: ClipboardHistory?

    private var channel: MessageChannel?
    nonisolated let files = FilesBox()
    nonisolated let player = AudioPlayer()
    private var fetch = 0
    /// The fetch was the shared clipboard's, not a person's: no notice, no files.
    private var quiet = false
    private var noticeTask: Task<Void, Never>?
    private var said: Set<String> = []

    /// A reason the shared clipboard can't work, shown once a session rather than after every copy.
    private func sayOnce(_ why: String) {
        guard said.insert(why).inserted else { return }
        say(why)
    }

    /// The reader hands file frames over without waiting for the main actor.
    final class FilesBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _current: FileTransfers?
        private var expectUntil = Date.distantPast
        private var filesLeft = 0
        private var bytesLeft: Int64 = 0
        var current: FileTransfers? {
            get { lock.withLock { _current } }
            set { lock.withLock { _current = newValue } }
        }
        /// The Mac may send files only after being asked.
        func expect(for seconds: TimeInterval) {
            lock.withLock { (expectUntil, filesLeft, bytesLeft) = (Date().addingTimeInterval(seconds), 100, 3 * FileTransfers.maxFile) }
        }
        func expectNothing() { lock.withLock { expectUntil = .distantPast } }
        /// One request brings a limited number of files.
        func take(_ o: FileOffer) -> Bool {
            lock.withLock {
                guard Date() < expectUntil, filesLeft > 0, o.size <= bytesLeft else { return false }
                filesLeft -= 1
                bytesLeft -= o.size
                return true
            }
        }
        var expecting: Bool { lock.withLock { Date() < expectUntil } }
        func extend() { lock.withLock { if Date() < expectUntil { expectUntil = Date().addingTimeInterval(30) } } }
    }

    func begin(_ channel: MessageChannel, _ ok: AuthOK) {
        self.channel = channel
        hasClipboard = ok.acceptsClipboard == true
        hasAudio = ok.acceptsAudio == true
        canFit = ok.acceptsFit == true && ok.acceptsDisplays == true
        displays = ok.acceptsDisplays == true ? ok.displays : []
        display = ok.display
        let t = FileTransfers(channel: channel)
        let box = files
        let folder = Self.inbox
        t.destination = { offer in
            guard box.take(offer) else { throw WireError.unexpected(String(localized: "This device didn't ask for a file.")) }
            return folder
        }
        #if os(macOS)
        t.prepare = { url in
            var u = url, v = URLResourceValues()
            v.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String, kLSQuarantineAgentNameKey as String: "Open0"]
            try? u.setResourceValues(v)
        }
        #endif
        t.onEvent = { [weak self, weak t] event in
            if case .progress(let p) = event, !p.sending { box.extend() }
            if case .received = event { box.extend() }
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self, let t, self.files.current === t { self.handle(event) } } }
        }
        files.current = t
        #if os(macOS)
        if hasClipboard { startSharing() }
        #endif
    }

    func end() {
        #if os(macOS)
        stopSharing()
        #endif
        let t = files.current
        files.current = nil
        if let t { DispatchQueue.global(qos: .utility).async { t.close() } }
        player.stop()
        channel = nil
        (hasClipboard, hasAudio, canFit, fitted, soundOn, fetching, quiet) = (false, false, false, false, false, false, false)
        displays = []
        display = nil
        progress = nil
        said = []
    }

    // MARK: Files

    #if os(iOS)
    /// Emptied at launch. People keep a file by sharing or saving it.
    static let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("Received", isDirectory: true)
    static func emptyInbox() { try? FileManager.default.removeItem(at: inbox) }
    #else
    static let inbox = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    #endif

    func send(_ urls: [URL]) {
        guard hasClipboard, !urls.isEmpty else { return }
        files.current?.send(urls)
    }

    func cancelFiles() {
        files.expectNothing()
        files.current?.cancel()
    }

    private func handle(_ event: FileTransfers.Event) {
        switch event {
        case .progress(let p):
            fetching = false
            progress = p
        case .received(let url):
            progress = nil
            received.append(url)
            #if os(macOS)
            say(String(localized: "Saved \(url.lastPathComponent) in Downloads"))
            #endif
        case .sent(let name):
            progress = nil
            say(String(localized: "Sent \(name) to the computer's Downloads"))
        case .failed(let name, let why):
            progress = nil
            say("\(name): \(why)")
        }
    }

    // MARK: Clipboard

    func copyFromMac() {
        guard hasClipboard, !fetching else { return }
        fetching = true
        quiet = false
        fetch += 1
        let mine = fetch
        files.expect(for: 60)
        channel?.send(.clipboardRequest)
        Task {
            try? await Task.sleep(for: .seconds(30))
            if fetch == mine, fetching { fetching = false; say(String(localized: "The computer didn't answer. It may be asking for permission.")) }
        }
    }

    func got(_ c: ClipboardContent) {
        // Also for one of several files.
        if case .unavailable(let why) = c, files.expecting { fetching = false; return say(why) }
        // The computer says copy and paste is turned off there (answering the shared clipboard).
        if case .unavailable(let why) = c, !fetching { return sayOnce(why) }
        guard fetching else { return }              // only what was asked for
        fetching = false
        #if os(macOS)
        if quiet { quiet = false; return tookShared(c) }
        #endif
        files.expectNothing()
        switch c {
        case .text(let s):
            #if os(iOS)
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: s]], options: [.localOnly: true])
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
            #endif
            history?.record(c)
            say(String(localized: "Copied from the computer"))
        case .png(let d):
            #if os(iOS)
            UIPasteboard.general.setItems([[UTType.png.identifier: d]], options: [.localOnly: true])
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(d, forType: .png)
            #endif
            history?.record(c)
            say(String(localized: "Copied a picture from the computer"))
        case .unavailable(let why): say(why)
        }
    }

    /// Puts it on the Mac's clipboard, then presses Command-V there.
    func paste(_ c: ClipboardContent) {
        guard hasClipboard, let channel else { return }
        guard let d = c.encoded() else { return say(String(localized: "That is too large to paste.")) }
        channel.send(.clipboard, d)
        history?.record(c)
        for (key, down) in [(UInt16(0xE3), true), (0x19, true), (0x19, false), (0xE3, false)] {
            channel.send(.input, json: InputEvent.key(hidUsage: key, down: down))
        }
    }

    /// Puts an item on the Mac's clipboard without pressing anything — for "copy to both devices".
    func pushClipboard(_ c: ClipboardContent) {
        guard hasClipboard, let channel else { return }
        guard let d = c.encoded() else { return say(String(localized: "That is too large to copy.")) }
        channel.send(.clipboard, d)
        history?.record(c)
        say(String(localized: "Copied here and on the computer"))
    }

    #if os(macOS)
    // MARK: Shared clipboard (Mac to Mac)
    //
    // With "Share the clipboard" on, copying on either Mac is enough: what this Mac copies is put on the other
    // computer's clipboard, and after Command-C or Command-X in the session (or on leaving its window) the other
    // computer's clipboard is brought here. Text and pictures only; files still go through Send Files. Passwords
    // marked by password managers are never sent.

    static let shareKey = "shareClipboard"
    static var shareOn: Bool { UserDefaults.standard.object(forKey: shareKey) as? Bool ?? true }

    private var shareTimer: Timer?
    private var shareChange = 0
    private var shareReading = false
    /// The last item that went either way, so an item doesn't bounce back (Universal Clipboard also carries it).
    private var lastShared: ClipboardContent?

    private func startSharing() {
        stopSharing()
        shareChange = -1        // both start with what this Mac has, so leaving the window doesn't replace it
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.shareTick() } }
        RunLoop.main.add(t, forMode: .common)
        shareTimer = t
    }

    private func stopSharing() {
        shareTimer?.invalidate()
        shareTimer = nil
        lastShared = nil
    }

    private func shareTick() {
        guard Self.shareOn, hasClipboard, let channel, !shareReading else { return }
        shareReading = true
        let last = shareChange
        // Off the main thread: an item from another Mac (Universal Clipboard) is fetched from it when read.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let board = NSPasteboard.general
            let now = board.changeCount
            let found = now == last ? nil : Self.readShareable(board)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.shareReading = false
                    guard now != last, self.shareChange == last, self.channel === channel else { return }
                    self.shareChange = now
                    guard let found, found != self.lastShared, let d = found.encoded() else { return }
                    self.lastShared = found
                    channel.send(.clipboard, d)
                }
            }
        }
    }

    private nonisolated static func readShareable(_ board: NSPasteboard) -> ClipboardContent? {
        guard let types = board.types, !types.isEmpty,
              !types.contains(where: { ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                                        "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"].contains($0.rawValue) }) else { return nil }
        if types.contains(.fileURL) { return nil }
        if let s = board.string(forType: .string), !s.isEmpty { return .text(s) }
        if let d = board.data(forType: .png) { return .png(d) }
        if let t = board.data(forType: .tiff), let d = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) { return .png(d) }
        return nil
    }

    /// Something may have been copied on the other computer: bring its clipboard here, without a notice.
    func otherMayHaveCopied(after delay: Double = 0.4) {
        guard Self.shareOn, hasClipboard, channel != nil else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !self.fetching, let channel = self.channel else { return }
            self.fetching = true
            self.quiet = true
            self.fetch += 1
            let mine = self.fetch
            channel.send(.clipboardRequest)
            try? await Task.sleep(for: .seconds(10))
            if self.fetch == mine, self.fetching, self.quiet { (self.fetching, self.quiet) = (false, false) }
        }
    }

    private func tookShared(_ c: ClipboardContent) {
        guard c != lastShared else { return }
        switch c {
        case .text(let s):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
        case .png(let d):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(d, forType: .png)
        case .unavailable(let why):
            // Locked, turned off there, a password, nothing there: only the setting is worth a word.
            if why.contains("Open0's settings") { sayOnce(why) }
            return
        }
        lastShared = c
        shareChange = NSPasteboard.general.changeCount
        history?.record(c)
    }

    func pasteToMac() {
        // Off the main thread: an item from another Mac (Universal Clipboard) is fetched from it when read.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = Self.readPasteboard()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch found {
                    case .files(let urls): self.send(urls)
                    case .content(let c): self.paste(c)
                    case nil: self.say(String(localized: "There is nothing to paste."))
                    }
                }
            }
        }
    }

    private enum Pasteboard { case files([URL]), content(ClipboardContent) }

    private nonisolated static func readPasteboard() -> Pasteboard? {
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { return .files(urls) }
        if let s = board.string(forType: .string) { return .content(.text(s)) }
        if let d = board.data(forType: .png) { return .content(.png(d)) }
        if let t = board.data(forType: .tiff), let d = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) { return .content(.png(d)) }
        return nil
    }
    #endif

    // MARK: Sound and displays

    func setSound(_ on: Bool) {
        guard hasAudio, on != soundOn else { return }
        soundOn = on
        channel?.send(.audio, json: AudioRequest(on: on))
        if !on { player.stop() }
    }

    func choose(_ id: UInt32) {
        guard id != display else { return }
        channel?.send(.selectDisplay, json: DisplayRequest(id: id))
    }

    func setFitted(_ on: Bool) {
        guard canFit else { return }
        askedFit = on
        channel?.send(.selectDisplay, json: DisplayRequest(fitWidth: on ? area.width : 0, fitHeight: on ? area.height : 0))
    }

    func got(_ list: DisplayList) {
        guard channel != nil else { return }
        let had = fitted
        displays = list.displays
        display = list.current
        fitted = list.fitted
        if askedFit, !list.fitted, !had { say(String(localized: "The computer has no better size for this screen.")) }
        askedFit = false
    }
    private var askedFit = false

    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: text)
        #endif
    }
}

/// What is happening with files and the clipboard, over the picture.
struct ExtrasBanner: View {
    @ObservedObject var extras: SessionExtras
    var body: some View {
        VStack(spacing: 8) {
            if let p = extras.progress {
                HStack(spacing: 10) {
                    ProgressView(value: Double(p.done), total: Double(max(p.size, 1)))
                        .frame(width: 120)
                    Text(p.sending ? String(localized: "Sending \(p.name)") : String(localized: "Getting \(p.name)")).lineLimit(1).truncationMode(.middle)
                    Button { extras.cancelFiles() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel")
                }
                .modifier(Capsuled())
                .accessibilityElement(children: .combine)
            } else if extras.fetching {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Asking the computer…") }.modifier(Capsuled())
            }
            if let n = extras.notice { Text(n).multilineTextAlignment(.center).modifier(Capsuled()) }
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal)
    }

    private struct Capsuled: ViewModifier {
        func body(content: Content) -> some View {
            content.padding(.horizontal, 14).padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .environment(\.colorScheme, .dark)
        }
    }
}
