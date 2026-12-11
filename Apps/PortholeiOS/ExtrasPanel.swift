// SPDX-License-Identifier: Apache-2.0
// The session's "more" panel: clipboard, files, sound and displays.

import PhotosUI
import PortholeCore
import SwiftUI
import UniformTypeIdentifiers

struct ExtrasPanel: View {
    @ObservedObject var extras: SessionExtras
    let pickFile: () -> Void
    let pickPhoto: () -> Void
    /// Set without Premium: the clipboard and files are offered, and open the paywall.
    var showPremium: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if extras.hasClipboard {
                    // Without Premium the same buttons show, grayed with a badge, and open the paywall.
                    let gate = showPremium.map { show in { dismiss(); show() } }
                    HStack(spacing: 8) {
                        Text("Clipboard").font(.headline).accessibilityAddTraits(.isHeader)
                        PremiumTag(unlocked: gate == nil)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { copyButton; pasteButton }
                        VStack(alignment: .leading, spacing: 10) { copyButton; pasteButton }
                    }
                    .premiumGate(.clipboard, locked: gate != nil, open: gate)
                    Text("Copy gets what is on the computer's clipboard, files included. Paste puts this device's clipboard into what you are typing in on the computer.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Divider()
                    HStack(spacing: 8) {
                        Text("Send to the computer's Downloads").font(.headline).accessibilityAddTraits(.isHeader)
                        PremiumTag(unlocked: gate == nil)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { fileButton; photoButton }
                        VStack(alignment: .leading, spacing: 10) { fileButton; photoButton }
                    }
                    .premiumGate(.clipboard, locked: gate != nil, open: gate)
                }
                if extras.hasAudio {
                    Divider()
                    Toggle(isOn: Binding(get: { extras.soundOn }, set: { extras.setSound($0) })) {
                        Label("Play the computer's sound here", systemImage: "speaker.wave.2")
                    }
                }
                if extras.displays.count > 1 {
                    Divider()
                    Text("Display").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(extras.displays, id: \.id) { d in
                        Button { extras.choose(d.id); dismiss() } label: {
                            HStack {
                                Label(d.name, systemImage: "display")
                                Spacer(minLength: 12)
                                if d.id == extras.display { Image(systemName: "checkmark").accessibilityHidden(true) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 36)
                        .accessibilityAddTraits(d.id == extras.display ? .isSelected : [])
                    }
                }
                if extras.canFit {
                    Divider()
                    Toggle(isOn: Binding(get: { extras.fitted }, set: { extras.setFitted($0); dismiss() })) {
                        Label("Fit the computer to this screen", systemImage: "aspectratio")
                    }
                    Text("Changes the size of the computer's display while you are connected.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(18)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(minWidth: 300, idealWidth: 340, maxWidth: 420)
        .presentationCompactAdaptation(.popover)
        .sessionPopover()
    }

    private var copyButton: some View {
        Button { extras.copyFromMac(); dismiss() } label: { Label("Copy from Computer", systemImage: "doc.on.doc") }
            .buttonStyle(.bordered)
    }

    /// The system's own button, so iOS doesn't ask about pasting.
    @ViewBuilder private var pasteButton: some View {
        if showPremium != nil {     // locked: a look-alike, so it grays with the rest; the system one would paste
            Button {} label: { Label("Paste", systemImage: "doc.on.clipboard") }.buttonStyle(.bordered).buttonBorderShape(.capsule)
        } else {
            systemPasteButton
        }
    }

    private var systemPasteButton: some View {
        PasteButton(supportedContentTypes: [.fileURL, .image, .utf8PlainText, .plainText]) { providers in
            Incoming.take(providers, for: extras, paste: true)
            dismiss()
        }
        .buttonBorderShape(.capsule)
        .accessibilityLabel("Paste to Computer")
    }

    private var fileButton: some View {
        Button { dismiss(); pickFile() } label: { Label("File", systemImage: "doc") }.buttonStyle(.bordered)
    }

    private var photoButton: some View {
        Button { dismiss(); pickPhoto() } label: { Label("Photo or video", systemImage: "photo") }.buttonStyle(.bordered)
    }
}

/// What was pasted, dropped or picked.
enum Incoming {
    /// Copies made to send, emptied at launch.
    static let outbox = FileManager.default.temporaryDirectory.appendingPathComponent("Sending", isDirectory: true)
    static func emptyOutbox() { try? FileManager.default.removeItem(at: outbox) }

    static func copy(_ url: URL, name: String? = nil) throws -> URL {
        let dir = outbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let to = dir.appendingPathComponent(FileName.safe(name ?? url.lastPathComponent))
        try FileManager.default.copyItem(at: url, to: to)
        return to
    }

    @MainActor
    static func take(_ providers: [NSItemProvider], for extras: SessionExtras, paste: Bool) {
        for p in providers.prefix(20) {
            if paste, p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) == false {
                if p.canLoadObject(ofClass: UIImage.self) {
                    _ = p.loadObject(ofClass: UIImage.self) { o, _ in
                        guard let image = o as? UIImage, let d = image.pngData() else { return }
                        DispatchQueue.main.async { extras.paste(.png(d)) }
                    }
                    return
                }
                if p.canLoadObject(ofClass: String.self) {
                    _ = p.loadObject(ofClass: String.self) { s, _ in
                        if let s { DispatchQueue.main.async { extras.paste(.text(s)) } }
                    }
                    return
                }
            }
            let type = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .data) == true && UTType($0)?.conforms(to: .url) != true }
            guard let type else {
                if p.canLoadObject(ofClass: String.self) {
                    _ = p.loadObject(ofClass: String.self) { s, _ in if let s { DispatchQueue.main.async { extras.paste(.text(s)) } } }
                }
                continue
            }
            // Dragged text is typed where the pointer is, not sent as a file.
            if p.suggestedName == nil, UTType(type)?.conforms(to: .text) == true, p.canLoadObject(ofClass: String.self) {
                _ = p.loadObject(ofClass: String.self) { s, _ in if let s { DispatchQueue.main.async { extras.paste(.text(s)) } } }
                continue
            }
            let suggested = p.suggestedName
            p.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                // Only there during this call, so it is copied.
                guard let url, let mine = try? copy(url, name: name(suggested, url)) else { return }
                DispatchQueue.main.async { extras.send([mine]) }
            }
        }
    }

    private static func name(_ suggested: String?, _ url: URL) -> String {
        guard let suggested, !suggested.isEmpty else { return url.lastPathComponent }
        return (suggested as NSString).pathExtension.isEmpty && !url.pathExtension.isEmpty ? "\(suggested).\(url.pathExtension)" : suggested
    }
}

/// A photo or video as the file it is, not as bytes in memory.
struct PickedMedia: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { PickedMedia(url: try Incoming.copy($0.file)) }
        FileRepresentation(importedContentType: .image) { PickedMedia(url: try Incoming.copy($0.file)) }
    }
}

/// Files the Mac sent: keep them by sharing, saving or dragging them out.
struct ReceivedSheet: View {
    @ObservedObject var extras: SessionExtras
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(extras.received, id: \.self) { url in
                HStack(spacing: 12) {
                    Image(systemName: "doc.fill").foregroundStyle(.tint).accessibilityHidden(true)
                    Text(url.lastPathComponent).lineLimit(2)
                    Spacer(minLength: 8)
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Save or share \(url.lastPathComponent)")
                }
                .draggable(url)
            }
            .navigationTitle("From the computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if extras.received.count > 1 {
                    ToolbarItem(placement: .primaryAction) { ShareLink("Save all", items: extras.received) }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("Save what you want to keep. Open0 deletes its copies the next time it opens.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Everything the session view needs for the panel, in one place.
struct ExtrasHooks: ViewModifier {
    @ObservedObject var extras: SessionExtras
    @Binding var pickingFile: Bool
    @Binding var pickingPhoto: Bool
    let done: () -> Void
    @State private var photos: [PhotosPickerItem] = []
    @State private var showReceived = false

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { extras.send(urls) }
                done()
            }
            .photosPicker(isPresented: $pickingPhoto, selection: $photos, maxSelectionCount: 20, matching: .any(of: [.images, .videos]))
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                Task {
                    for item in items {
                        if let m = try? await item.loadTransferable(type: PickedMedia.self) { extras.send([m.url]) }
                        else { extras.say(String(localized: "A photo couldn't be read.")) }
                    }
                    done()
                }
            }
            .onChange(of: extras.received.count) { _, n in if n > 0 { showReceived = true } }
            .sheet(isPresented: $showReceived, onDismiss: { extras.received = []; done() }) { ReceivedSheet(extras: extras) }
    }
}

/// The clipboard history dropdown in the session controls. Choosing an item copies it here and on the Mac.
struct HistoryControlButton: View {
    @ObservedObject var history: ClipboardHistory
    let extras: SessionExtras
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Image(systemName: "list.clipboard")
                .font(.callout.weight(.semibold))
                .frame(width: 34, height: 34)
                .chromeFill(in: Circle())
                .contentShape(Circle().inset(by: -5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clipboard history")
        .popover(isPresented: $open) {
            ClipboardHistoryList(history: history, toBoth: true) { content in
                history.copyLocal(content)
                extras.pushClipboard(content)
            }
            .sessionPopover()
        }
    }
}

/// Shown when the Mac offers anything in the panel.
struct ExtrasButton: View {
    @ObservedObject var extras: SessionExtras
    @Binding var pickingFile: Bool
    @Binding var pickingPhoto: Bool
    var showPremium: (() -> Void)? = nil
    let done: () -> Void
    #if DEBUG
    @State private var open = UserDefaults.standard.bool(forKey: "openExtras")     // `-openExtras YES`, for screenshots
    #else
    @State private var open = false
    #endif

    var body: some View {
        if extras.hasClipboard || extras.hasAudio || extras.canFit || extras.displays.count > 1 {
            Button { open = true } label: {
                Image(systemName: "ellipsis")
                    .font(.callout.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .chromeFill(extras.soundOn || extras.fitted, in: Circle())
                    .contentShape(Circle().inset(by: -5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clipboard, files, sound and displays")
            .popover(isPresented: $open) {
                ExtrasPanel(extras: extras, pickFile: { later { pickingFile = true } }, pickPhoto: { later { pickingPhoto = true } },
                            showPremium: showPremium.map { show in { later(show) } })
            }
            .onChange(of: open) { _, on in if !on { done() } }
        }
    }

    /// A picker can't open while the panel is closing.
    private func later(_ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }
}

extension View {
    /// For panels over a session. The session is always dark, so its panels are too. Glass alone takes its brightness
    /// from the Mac's picture behind it, which made white text sit on a light panel.
    func sessionPopover() -> some View {
        environment(\.colorScheme, .dark)
            .presentationBackground(Color(white: 0.12).opacity(0.96))
    }
}
