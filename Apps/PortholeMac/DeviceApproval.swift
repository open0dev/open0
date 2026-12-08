// SPDX-License-Identifier: Apache-2.0
// The question a Mac asks the first time a device on the tailnet wants to use it.

import AppKit
import PortholeHostKit
import SwiftUI

struct DeviceApprovalView: View {
    let request: HostServer.PairingRequest
    let answer: (Bool) -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var hero: CGFloat = 30

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield").font(.system(size: hero)).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            Text("\(request.name) wants to use this Mac").font(.headline).multilineTextAlignment(.center)
            Text("It's on your tailnet but hasn't connected to this Mac before. If you allow it, it can see and control this Mac until you remove it in Settings › Devices.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Don't Allow", role: .cancel) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity)
                Button("Allow") { answer(true) }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 340)
    }
}

@MainActor
final class DeviceApprovalController {
    private var panel: NSPanel?
    private var shown: UUID?

    /// Answered somewhere else (a device the person chose), or no longer waiting.
    func close(id: String) {
        guard shown?.uuidString == id else { return }
        panel?.orderOut(nil)
        panel = nil
        shown = nil
    }

    /// Nil hides it. The Mac stops waiting after 90 seconds, and so does the panel.
    func show(_ request: HostServer.PairingRequest?, answer: @escaping (HostServer.PairingRequest, Bool) -> Void) {
        guard request?.id != shown else { return }
        panel?.orderOut(nil)
        panel = nil
        shown = request?.id
        guard let request else { return }
        let hosting = NSHostingView(rootView: DeviceApprovalView(request: request) { [weak self] allow in
            answer(request, allow)
            self?.show(nil, answer: answer)
        }.themed())
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.titled, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.contentView = hosting
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.center()
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        panel = p
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            if self?.shown == request.id { self?.show(nil, answer: answer) }
        }
    }
}
