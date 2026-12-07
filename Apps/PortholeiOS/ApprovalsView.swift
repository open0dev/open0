// SPDX-License-Identifier: Apache-2.0
// Questions from Macs that chose this iPhone (docs/PROTOCOL.md › Approve sessions): shown here and on the
// Apple Watch, answered from either. Allow asks for Face ID first; No never asks.

import PortholeCore
import SwiftUI

@MainActor
enum Approvals {
    static let listener: ApprovalListener = {
        let l = ApprovalListener()
        l.pushGrant = { await PushModel.shared.grant(hostID: $0) }
        l.onChange = { added, removed in
            added.forEach { WatchBridge.shared.ask($0.watchRequest) }
            removed.forEach { WatchBridge.shared.settled($0) }
        }
        WatchBridge.shared.answerHandler = { r, allow in await l.answer(r.id, allow: allow) }
        return l
    }()

    /// Allow needs the person, not just the phone: Face ID or the passcode, whatever the app lock says.
    static func answer(_ p: PendingApproval, allow: Bool) async -> Bool {
        if allow, !(await AppLock.shared.confirmOwner(String(localized: "answer \(p.hostName)"))) { return false }
        return await listener.answer(p.id, allow: allow)
    }
}

extension PendingApproval {
    var watchRequest: WatchRequest {
        let kind: WatchRequest.Kind
        switch request.kind {
        case .device: kind = .connect
        case .aiAccess: kind = .consent
        case .question: kind = .confirm
        }
        let text: String
        switch request.kind {
        case .question: text = request.question ?? ""
        case .aiAccess: text = String(localized: "Wants to \(scopePhrase), this time only.")
        case .device: text = String(localized: "New to this Mac. If you allow it, it can see and control the Mac.")
        }
        return WatchRequest(id: id, kind: kind, macID: hostID, macName: hostName, from: request.from, text: text, expires: expires)
    }
}

/// A card per waiting question, over whatever the app shows.
struct ApprovalsView: View {
    @ObservedObject var listener: ApprovalListener

    var body: some View {
        VStack(spacing: 10) {
            ForEach(listener.pending) { ApprovalCard(pending: $0) }
        }
        .animation(.snappy, value: listener.pending.map(\.id))
    }
}

private struct ApprovalCard: View {
    let pending: PendingApproval
    @State private var busy = false
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: icon).foregroundStyle(.orange).accessibilityHidden(true)
                Text(pending.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(timerInterval: Date()...max(Date(), pending.expires), countsDown: true)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            }
            Text(verbatim: pending.detail)
                .font(pending.request.kind == .question ? .body : .callout)
                .foregroundStyle(pending.request.kind == .question ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let note { Text(note).font(.caption).foregroundStyle(.orange) }
            HStack(spacing: 10) {
                Button(role: .cancel) { send(false) } label: { Text(pending.denyLabel).frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                Button { send(true) } label: { Text(pending.allowLabel).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .disabled(busy)
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.orange.opacity(0.6)))
        .accessibilityElement(children: .contain)
    }

    private var icon: String {
        switch pending.request.kind {
        case .device: return "lock.shield"
        case .aiAccess: return "sparkles"
        case .question: return "questionmark.bubble"
        }
    }

    private func send(_ allow: Bool) {
        busy = true
        Task {
            let ok = await Approvals.answer(pending, allow: allow)
            busy = false
            if !ok { note = String(localized: "\(pending.hostName) didn't take this answer. Someone may have answered first, or it timed out.") }
        }
    }
}
