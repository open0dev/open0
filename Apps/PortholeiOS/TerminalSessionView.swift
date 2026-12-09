// SPDX-License-Identifier: Apache-2.0
// A terminal on the Mac. No screen is captured while it is open.

import PortholeCore
import SwiftUI

struct TerminalSessionView: View {
    @StateObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.host.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(model.state == .connected ? model.summary : String(localized: "Terminal"))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Menu {
                    Button("Stop the command (Control-C)") { model.type(Data([3])) }
                    Button("End of input (Control-D)") { model.type(Data([4])) }
                    Button("Suspend (Control-Z)") { model.type(Data([26])) }
                    Button("Clear the screen (Control-L)") { model.type(Data([12])) }
                } label: { Text("⌃C").font(.body.weight(.semibold)) } primaryAction: { model.type(Data([3])) }
                    .buttonStyle(.bordered)
                    .disabled(model.state != .connected)
                    .accessibilityLabel("Control C")
                    .accessibilityHint("Touch and hold for more control keys")
                if let call = model.call { CallButton(call: call) }
                Button("Disconnect", role: .destructive) { close() }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)

            ZStack {
                TerminalScreen(model: model)
                    .opacity(model.state == .connected ? 1 : 0.35)
                    .disabled(model.state != .connected)
                overlay
                if let call = model.call { CallOverlay(call: call, bottomInset: 12) }
                if model.terminalQuiet {
                    Text("Nothing yet? The Mac may be asking for permission. Answer on the Mac, or open its Screen from here. Full Disk Access in Open0's Terminal settings on the Mac avoids these questions.")
                        .font(.footnote).padding(12).frame(maxWidth: 420)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding().frame(maxHeight: .infinity, alignment: .top).allowsHitTesting(false)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .liveActivity(model)
        .spokenStatus(model)
        .onAppear {
            model.premium = { Premium.shared.unlocked ? true : nil }
            let host = model.host
            model.autoAnswer = {
                FreeTier.canAutoAnswer(host, premium: Premium.shared.unlocked) && AutoAnswerStore.isOn(host.id)
                    && UIApplication.shared.applicationState == .active
            }
            model.start()
        }
        .onDisappear { model.stop() }
    }

    @ViewBuilder
    private var overlay: some View {
        switch model.state {
        case .connected: EmptyView()
        case .connecting:
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text(model.waitingForApproval ? "Waiting for \(model.host.name) to allow this device…" : "Opening a terminal on \(model.host.name)…")
                    .multilineTextAlignment(.center).frame(maxWidth: 320)
            }
        case .ended(let reason):
            VStack(spacing: 14) {
                Text(reason).multilineTextAlignment(.center).frame(maxWidth: 320)
                HStack(spacing: 12) {
                    if model.canRetry { Button("Reconnect") { model.start() }.buttonStyle(.borderedProminent) }
                    Button("Close") { close() }.buttonStyle(.bordered)
                }
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func close() {
        model.stop()
        dismiss()
    }
}
