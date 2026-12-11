// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// Nothing in builds without sync.
struct SyncSettings: View {
    @ObservedObject var hosts: HostsModel
    @State private var confirming = false

    var body: some View {
        if SyncStore.shared != nil {
            Section {
                Toggle("Sync your computers with iCloud", isOn: Binding(get: { hosts.syncOn }, set: { hosts.setSync($0) }))
                if let problem = hosts.syncProblem { Text(problem).font(.footnote).foregroundStyle(.orange) }
                Button("Remove Synced List from iCloud…", role: .destructive) { confirming = true }
                    .confirmationDialog("Remove the synced list from iCloud?", isPresented: $confirming, titleVisibility: .visible) {
                        Button("Remove and Turn Off Sync", role: .destructive) { hosts.eraseSync() }
                    } message: {
                        Text("Computers already on your devices stay there. Turn sync off on your other devices too, or they add their list again.")
                    }
            } header: {
                Text("iCloud")
            } footer: {
                Text("Names and Tailscale addresses of your computers, end-to-end encrypted in iCloud Keychain, which must be on. Pairings and keys are never shared: each device pairs on its own. Forgetting a computer then forgets it on your other devices too, except where it is paired.")
                    #if os(macOS)
                    .font(.caption).foregroundStyle(.secondary)
                    #endif
            }
        }
    }
}
