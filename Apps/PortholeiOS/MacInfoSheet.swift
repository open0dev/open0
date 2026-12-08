// SPDX-License-Identifier: Apache-2.0
// What the ⋯ on a Mac's card opens: rename, route, saved password and forget, in one place.

import PortholeCore
import SwiftUI

struct MacInfoSheet: View {
    let host: PairedHost
    @EnvironmentObject var hosts: HostsModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var savingPassword = false
    @State private var confirmForget = false
    @State private var passwordSaved = false
    @State private var autoAnswer = false
    @ObservedObject private var premium = Premium.shared
    @ScaledMetric(relativeTo: .headline) private var iconSide: CGFloat = 52

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: host.symbol)
                            .font(.system(size: iconSide / 2))
                            .foregroundStyle(.tint)
                            .frame(width: iconSide, height: iconSide)
                            .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host.name).font(.headline)
                            if let what = host.device?.summary { Text(verbatim: what).font(.caption).foregroundStyle(.secondary) }
                            Text(used).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .listRowBackground(Color.clear)
                }

                Section {
                    TextField(host.macName ?? host.name, text: $name)
                        .submitLabel(.done)
                        .onSubmit(rename)
                } header: {
                    Text("Name")
                } footer: {
                    Text("Only changes the name in your list. Leave it empty to use the Mac's own name.")
                }

                Section("Connection") {
                    if host.usesTailscale && host.usesTailcat {
                        Picker("Connect using", selection: Binding(get: { host.preferredRoute },
                                                                   set: { hosts.setPreferredRoute($0, for: host) })) {
                            Text("Automatic").tag(ConnectionMode?.none)
                            Text(verbatim: "Tailscale").tag(ConnectionMode?.some(.tailscale))
                            Text(verbatim: "Tailcat").tag(ConnectionMode?.some(.tailcat))
                        }
                    } else {
                        LabeledContent("Connects with", value: host.usesTailscale ? "Tailscale" : (host.usesTailcat ? String(localized: "Tailcat (paired)") : String(localized: "Not paired yet")))
                    }
                    if host.noTerminal == true {
                        LabeledContent("Terminal", value: String(localized: "Not allowed by this Mac"))
                    }
                }

                if host.oneTime != true, host.id != DemoMac.id {
                    Section {
                        Toggle(isOn: Binding(get: { autoAnswer }, set: setAutoAnswer).premium(premium.unlocked)) {
                            HStack { Text("Answer Calls Automatically"); PremiumTag() }
                        }
                        .premiumGate(.autoAnswer)
                    } header: {
                        Text("Calls")
                    } footer: {
                        Text("While Open0 is open on this device and connected to this Mac, its calls start without a tap, with your camera off. Kept on this device only.")
                    }
                }

                if UnlockStore.available, !host.needsPairing {
                    Section {
                        if passwordSaved {
                            Button { savingPassword = true } label: { Label("Change Saved Password…", systemImage: "key") }
                            Button(role: .destructive) { UnlockStore.remove(host.id); passwordSaved = false } label: {
                                Label("Remove Saved Password", systemImage: "key.slash")
                            }
                        } else {
                            Button { savingPassword = true } label: { Label("Log In Automatically…", systemImage: "key") }
                        }
                    } header: {
                        Text("Log in")
                    } footer: {
                        Text("Unlocks this Mac when it is at the login window. Kept on this device only.")
                    }
                }

                Section {
                    ConnectionHistoryList(entries: ConnectionHistory.entries(for: host.id))
                } header: {
                    Text("History")
                } footer: {
                    Text("Sessions from this device, newest first. Kept only here.")
                }

                Section {
                    Button(role: .destructive) { confirmForget = true } label: {
                        Text(hosts.syncOn ? String(localized: "Forget on All Devices") : String(localized: "Forget This Mac"))
                    }
                }
            }
            .navigationTitle("Mac Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { rename(); dismiss() } } }
            .onAppear {
                name = host.name
                passwordSaved = UnlockStore.isSaved(host.id)
                autoAnswer = AutoAnswerStore.isOn(host.id)
            }
            .sheet(isPresented: $savingPassword, onDismiss: { passwordSaved = UnlockStore.isSaved(host.id) }) {
                SavePasswordSheet(host: host).themed()
            }
            .confirmationDialog("Forget \(host.name)?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button(hosts.syncOn ? String(localized: "Forget on All Devices") : String(localized: "Forget This Mac"), role: .destructive) {
                    hosts.remove(host)
                    dismiss()
                }
            } message: {
                Text("To use it again, add it again.")
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var used: String {
        host.lastConnected.map { String(localized: "Used \($0.formatted(.relative(presentation: .named)))") }
            ?? (host.needsPairing ? String(localized: "From iCloud. Pair to connect") : String(localized: "Not used yet"))
    }

    private func setAutoAnswer(_ on: Bool) {
        guard !on || FreeTier.canAutoAnswer(host, premium: premium.unlocked) else { return }
        AutoAnswerStore.set(on, hostID: host.id)
        autoAnswer = on
    }

    private func rename() {
        let new = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard new != host.name else { return }
        hosts.rename(host, to: new)
    }
}
