// SPDX-License-Identifier: Apache-2.0
// While a device is connected, a small bar stays on screen with who it is, how it is
// connected, and a button to disconnect it.

import AppKit
import PortholeCore
import PortholeHostKit
import SwiftUI

extension SessionInfo {
    var viaName: String { via == .tailscale ? "Tailscale" : "Tailcat" }
    var activity: String { kind == .terminal ? String(localized: "Using the terminal") : String(localized: "Controlling this Mac") }
    var symbol: String { kind == .terminal ? "terminal" : "display" }
    var elapsed: String {
        let s = max(0, Int(Date().timeIntervalSince(startedAt)))
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

struct InUseBar: View {
    let session: SessionInfo
    let disconnect: () -> Void
    /// The session's call, when the device takes calls.
    var call: CallModel?
    var answer: (Bool) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: session.device?.symbol ?? session.symbol).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.peerName).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text("\(session.activity) · \(session.viaName) · \(session.elapsed)")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
            }
            .frame(maxWidth: 300, alignment: .leading)
            if let call { InUseCallRow(call: call, answer: answer) }
            Button("Disconnect", role: .destructive, action: disconnect)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .panelGlass(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.green.opacity(0.6)))
        .fixedSize()
    }
}

@MainActor
final class InUseBarController {
    private var panel: NSPanel?
    private var shown: String?
    /// 0 is the top bar; 1 sits under it, so a device and an AI app can both be shown.
    private let row: Int

    init(row: Int = 0) { self.row = row }

    func update(_ session: SessionInfo?, call: CallModel? = nil, answer: @escaping (Bool) -> Void = { _ in },
                disconnect: @escaping () -> Void) {
        // The call's phase is in the key, so the bar is redrawn at its new size.
        let key = session.map { s in "\(s.id.uuidString)|\(call.map { "\($0.phase)" } ?? "")" }
        show(key: key) { InUseBar(session: session!, disconnect: disconnect, call: call, answer: answer) }
    }

    /// Shows `view` while `key` is set; a new key redraws it.
    func show<V: View>(key: String?, _ view: () -> V) {
        guard key != shown else { return }
        panel?.orderOut(nil)
        panel = nil
        shown = key
        guard key != nil else { return }

        let hosting = NSHostingView(rootView: view())
        let size = hosting.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.contentView = hosting
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        if let f = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.maxY - size.height - 8 - CGFloat(row) * (size.height + 8)))
        }
        p.orderFrontRegardless()
        panel = p
    }
}
